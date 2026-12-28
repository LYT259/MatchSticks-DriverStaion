import Foundation
import DSCore
import DSCoreFFI

private final class MultilinkSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var emergencies = 0

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        MatchRoomLocalControlSnapshot(commConnected: true, watchdogHealthy: true,
                                      currentlyEnabled: false, globalEstopReady: true)
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        lock.lock()
        emergencies += 1
        lock.unlock()
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {}
    func applyLocalAutonomousStop() {}
    func clearLocalEmergencyLatch() {}

    var emergencyCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return emergencies
    }
}

private func safetyIncident(host: MatchRoomMultilinkHostAdapter, origin: MatchRoomMemberID,
                            membership: UInt32, sequence: UInt64) -> MatchRoomMultilinkProtocol.Incident {
    MatchRoomMultilinkProtocol.Incident(roomID: host.roomID, originMemberID: origin,
        originMembershipID: transportTestMembership(membership), incidentSequence: sequence)
}

func matchRoomMultilinkReviewSafetyPortTests() {
    let host = transportTestHost()
    let origin = transportTestMemberAdapter()
    let recipient = transportTestThirdMember()
    _ = transportTestAttach(host, origin, .ethernet)
    let recipientLink = transportTestAttach(host, recipient, .ethernet)
    let recipientID = MatchRoomMemberID(rawValue: 3)
    let hostSink = MultilinkSafetySink()
    let recipientSink = MultilinkSafetySink()
    let hostSafety = MatchRoomSafetyAdapter(sink: hostSink,
        transportPort: MatchRoomMultilinkSafetyPort(host: host), dispatchMode: .synchronousAfterLocalSafety)
    let recipientSafety = MatchRoomSafetyAdapter(sink: recipientSink,
        transportPort: MatchRoomMultilinkSafetyPort(member: recipient), dispatchMode: .synchronousAfterLocalSafety)
    let hostMembership = MatchRoomMembershipID(transportTestMembership(1))
    hostSafety.activateHostRoom(roomID: host.roomID, membershipID: hostMembership)
    hostSafety.registerPeer(memberID: transportTestMember,
                            membershipID: MatchRoomMembershipID(transportTestMembership(2)))
    hostSafety.registerPeer(memberID: recipientID,
                            membershipID: MatchRoomMembershipID(transportTestMembership(3)))
    recipientSafety.activateMemberRoom(roomID: host.roomID, memberID: recipientID,
        membershipID: MatchRoomMembershipID(transportTestMembership(3)), hostMembershipID: hostMembership)
    host.onEffects = { effects in
        for case .emergency(let incident) in effects {
            _ = hostSafety.receiveMSRMv2EmergencyIncident(incident, receivedVia: .ethernet,
                deliveredByMemberID: incident.originMemberID, deliveredByMembershipID: incident.originMembershipID)
        }
    }
    recipient.onEffects = { effects in
        for case .emergency(let incident) in effects {
            _ = recipientSafety.receiveMSRMv2EmergencyIncident(incident, receivedVia: .ethernet,
                deliveredByMemberID: .host, deliveredByMembershipID: transportTestMembership(1))
        }
    }
    check(origin.sendEmergency(safetyIncident(host: host, origin: transportTestMember,
                                               membership: 2, sequence: 1), at: 0.1),
          "P3 P4 fixture sends the member incident")
    check(hostSink.emergencyCallCount == 1 && recipientSink.emergencyCallCount == 1
          && recipientLink.server.writes.filter {
              if case .success(.emergency) = MatchRoomMultilinkCodec.decode($0) { return true }
              return false
          }.count == 1,
          "P3 a real P4 relay uses the aggregator's existing fanout without a second authoritative broadcast")
    _ = hostSafety.triggerLocalRoomEmergency()
    check(hostSink.emergencyCallCount == 2 && recipientSink.emergencyCallCount == 2,
          "P3 a host-originated P4 intent is emitted through the same transport port")
}

func matchRoomMultilinkReviewIncidentBatchingTests() {
    let host = transportTestHost(maxFrames: 2)
    let origin = transportTestMemberAdapter()
    let member = transportTestThirdMember()
    let memberID = MatchRoomMemberID(rawValue: 3)
    _ = transportTestAttach(host, origin, .ethernet)
    let original = transportTestAttach(host, member, .ethernet)
    let memberEvents = MultilinkEffectLog()
    member.onEffects = { memberEvents.append($0) }
    original.client.drop()
    for sequence in UInt64(1)...4 {
        check(origin.sendEmergency(safetyIncident(host: host, origin: transportTestMember,
                                                   membership: 2, sequence: sequence), at: 0.1),
              "P3 replay history incident \(sequence)")
    }
    let rejoinedClient = MultilinkMemoryConnection()
    let rejoinedServer = MultilinkMemoryConnection()
    rejoinedClient.peer = rejoinedServer
    rejoinedServer.peer = rejoinedClient
    rejoinedServer.holdWrites = true
    host.attach(rejoinedServer, kind: .ethernet, instanceID: 2, at: 0.2)
    member.attach(rejoinedClient, kind: .ethernet, instanceID: 2, at: 0.2)
    let rejoined = (client: rejoinedClient, server: rejoinedServer)
    check(rejoined.server.messages().contains { $0.kind == .joinAccept },
          "P3 a small queue holds the rejoin confirmation for controlled completion")
    guard let lobby = host.confirmedState.flatMap({ state in
        MatchRoomMultilinkProtocol.State(revision: state.revision + 1, matchID: nil,
                                        assignments: state.assignments, phase: nil).sealed()
    }) else {
        check(false, "P3 replay lobby fixture")
        return
    }
    check(host.update(lobby, kind: .snapshot, at: 0.2)
          && member.confirmedState?.revision != lobby.revision,
          "P3 ordinary state does not overtake an incomplete incident replay")
    var completions = 0
    while !rejoined.server.pendingCompletions.isEmpty && completions < 32 {
        rejoined.server.completeNext(.completed)
        completions += 1
    }
    let incidents = memberEvents.all.compactMap { effect -> MatchRoomMultilinkProtocol.Incident? in
        if case .emergency(let incident) = effect { return incident }
        return nil
    }
    let status = host.replayIncidents(to: memberID, after: nil, at: 0.3)
    check(completions < 32 && Set(incidents).count == 4 && incidents.count == 4,
          "P3 write completion drives every replay batch exactly once: \(incidents)")
    check(status.isComplete && !status.requiresRestart
          && memberEvents.all.filter {
              if case .emergency = $0 { return true }
              return false
          }.count == incidents.count,
          "P3 replay reports completion only after all batches have actually finished without restarting on a status read")
    check(member.confirmedState?.revision == lobby.revision
          && member.localSnapshot?.isReady == false && member.localSnapshot?.participatingMatchID == nil,
          "P3 current lobby state follows the completed replay without restoring Ready or an old match")
}

func matchRoomMultilinkReviewTerminalReplayTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let link = transportTestAttach(host, member, .ethernet)
    guard let assigned = host.confirmedState?.assigning(transportTestMember, to: .red2) else {
        check(false, "P3 terminal replay station fixture")
        return
    }
    _ = host.update(assigned, kind: .station, at: 0.1)
    _ = member.send(.ready, body: .readyRequest(true), at: 0.1)
    guard var conflict = link.client.messages().last(where: { $0.kind == .ready }) else {
        check(false, "P3 terminal replay command fixture")
        return
    }
    conflict.body = .readyRequest(false)
    link.server.onFrame?(try! MatchRoomMultilinkCodec.encode(.ordinary(conflict)))
    let replay = host.replayIncidents(to: MatchRoomMemberID(rawValue: 6), after: nil, at: 0.2)
    check(replay.requiresRestart && !replay.isComplete
          && replay.effects.contains(where: {
              if case .rejected("roomTerminated") = $0 { return true }
              return false
          }), "P3 a terminated room never reports a rejected incident replay as complete")
}
