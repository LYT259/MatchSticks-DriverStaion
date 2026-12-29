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
    let frames = recipientLink.server.writes.compactMap { data -> MatchRoomMultilinkProtocol.Incident? in
        if case .success(.emergency(let incident)) = MatchRoomMultilinkCodec.decode(data) { return incident }
        return nil
    }
    check(hostSink.emergencyCallCount == 2 && recipientSink.emergencyCallCount == 2
          && frames.count == 2 && frames.filter { $0.originMemberID == .host }.count == 1,
          "P3 a host-originated P4 intent is emitted once without replaying history or an extra snapshot: \(frames)")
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

func matchRoomMultilinkReviewThirdPartyReplayGateTests() {
    let host = transportTestHost(maxFrames: 2)
    let origin = transportTestMemberAdapter()
    let member = transportTestThirdMember()
    let memberEvents = MultilinkEffectLog()
    member.onEffects = { memberEvents.append($0) }
    let originLink = transportTestAttach(host, origin, .ethernet)
    let memberLink = transportTestAttach(host, member, .ethernet)
    let memberID = MatchRoomMemberID(rawValue: 3)
    guard let originStation = host.confirmedState?.assigning(transportTestMember, to: .red2),
          let stations = originStation.assigning(memberID, to: .red3) else {
        check(false, "P3 third-party replay station fixture")
        return
    }
    _ = host.update(stations, kind: .station, at: 0.1)
    memberLink.client.drop()
    for sequence in UInt64(1)...4 {
        _ = origin.sendEmergency(safetyIncident(host: host, origin: transportTestMember,
                                                 membership: 2, sequence: sequence), at: 0.1)
    }
    let client = MultilinkMemoryConnection()
    let server = MultilinkMemoryConnection()
    client.peer = server
    server.peer = client
    server.holdWrites = true
    host.attach(server, kind: .ethernet, instanceID: 2, at: 0.2)
    member.attach(client, kind: .ethernet, instanceID: 2, at: 0.2)
    server.completeNext(.completed)
    check(!member.send(.log, body: .data(Data("blocked".utf8)), at: 0.2)
          && !member.acknowledgeLocalReady(), "P3 replay initially blocks ordinary traffic and Ready")
    _ = origin.send(.ready, body: .readyRequest(true), at: 0.2)
    check(!member.send(.log, body: .data(Data("still-blocked".utf8)), at: 0.2),
          "P3 another member's Ready broadcast cannot unlock an incomplete replay")
    originLink.client.drop()
    _ = transportTestAttach(host, origin, .ethernet, instance: 2)
    check(!member.send(.log, body: .data(Data("still-blocked".utf8)), at: 0.2),
          "P3 another member's rejoin snapshot cannot unlock an incomplete replay")
    let fourth = MatchRoomMultilinkMemberAdapter(roomCode: MatchRoomCode("000123")!, displayName: "Member 4",
        localMembershipID: transportTestMembership(4),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
        clock: transportTestClock)
    _ = transportTestAttach(host, fourth, .ethernet)
    check(!member.send(.log, body: .data(Data("still-blocked".utf8)), at: 0.2)
          && !member.acknowledgeLocalReady(),
          "P3 another member's initial join snapshot cannot unlock an incomplete replay")
    var completions = 1
    var midLoopChecks = 0
    func acceptedSnapshotCount() -> Int {
        memberEvents.all.filter {
            if case .accepted(let message) = $0, message.kind == .snapshot { return true }
            return false
        }.count
    }
    let initialSnapshots = acceptedSnapshotCount()
    while !server.pendingCompletions.isEmpty && completions < 32 {
        if acceptedSnapshotCount() == initialSnapshots {
            midLoopChecks += 1
            check(!member.send(.log, body: .data(Data("still-blocked".utf8)), at: 0.2)
                  && !member.acknowledgeLocalReady(),
                  "P3 replay remains gated until the final authoritative snapshot")
        }
        server.completeNext(.completed)
        completions += 1
    }
    check(midLoopChecks > 1, "P3 replay gate assertions execute during multiple intermediate writes")
    check(member.confirmedState?.revision == host.confirmedState?.revision
          && member.send(.log, body: .data(Data("allowed".utf8)), at: 0.3)
          && member.localSnapshot?.isReady == false,
          "P3 the final snapshot restores ordinary traffic without restoring Ready")
}

func matchRoomMultilinkReviewRetirementChainTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let initial = transportTestAttach(host, member, .ethernet)
    let hostEvents = MultilinkEffectLog()
    let memberEvents = MultilinkEffectLog()
    host.onEffects = { hostEvents.append($0) }
    member.onEffects = { memberEvents.append($0) }
    func stage(_ instance: UInt64) -> (client: MultilinkMemoryConnection, server: MultilinkMemoryConnection) {
        let client = MultilinkMemoryConnection()
        let server = MultilinkMemoryConnection()
        client.peer = server
        server.peer = client
        server.holdWrites = true
        host.attach(server, kind: .ethernet, instanceID: instance, at: 0)
        member.attach(client, kind: .ethernet, instanceID: instance, at: 0)
        return (client, server)
    }
    let second = stage(2)
    let third = stage(3)
    third.server.completeNext(.completed)
    third.server.holdWrites = false
    check(member.send(.log, body: .data(Data("confirmed".utf8)), at: 0.1),
          "P3 the newest associated endpoint produces an accepted frame")
    check(initial.server.closeCount == 1 && second.server.closeCount == 1
          && third.server.closeCount == 0 && host.activeConnectionCount == 1,
          "P3 consecutive same-kind replacements retire every superseded endpoint exactly once: first=\(initial.server.closeCount) second=\(second.server.closeCount) third=\(third.server.closeCount) active=\(host.activeConnectionCount) host=\(hostEvents.all) member=\(memberEvents.all)")
    host.removePeer(transportTestMember)
    check(third.server.closeCount == 1 && host.activeConnectionCount == 0,
          "P3 removing a member also closes the surviving endpoint without orphaned retirement groups")
}

func matchRoomMultilinkReviewStaleSnapshotGateTests() {
    let host = transportTestHost(maxFrames: 2)
    let member = transportTestMemberAdapter()
    let initial = transportTestAttach(host, member, .ethernet)
    _ = member.sendEmergency(MatchRoomMultilinkProtocol.Incident(roomID: host.roomID,
        originMemberID: transportTestMember, originMembershipID: transportTestMembership(2), incidentSequence: 1), at: 0.1)
    guard var state = host.confirmedState else {
        check(false, "P3 stale snapshot state fixture")
        return
    }
    state = MatchRoomMultilinkProtocol.State(revision: state.revision + 1, matchID: nil,
        assignments: state.assignments, phase: nil).sealed()!
    initial.server.holdWrites = true
    _ = host.update(state, kind: .snapshot, at: 0.1)
    guard let delayed = initial.server.writes.last(where: {
        guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode($0) else { return false }
        return message.kind == .snapshot
    }) else {
        check(false, "P3 delayed snapshot fixture")
        return
    }
    initial.client.drop()
    let client = MultilinkMemoryConnection()
    let server = MultilinkMemoryConnection()
    client.peer = server
    server.peer = client
    server.holdWrites = true
    host.attach(server, kind: .ethernet, instanceID: 2, at: 0.2)
    member.attach(client, kind: .ethernet, instanceID: 2, at: 0.2)
    server.completeNext(.completed)
    check(member.localSnapshot?.attachmentID == 2, "P3 stale snapshot rejoin fixture completes")
    client.onFrame?(delayed)
    check(!member.send(.log, body: .data(Data("blocked-old-snapshot".utf8)), at: 0.2),
          "P3 a delayed pre-rejoin snapshot cannot unlock ordinary traffic during replay")
    var completions = 1
    while !server.pendingCompletions.isEmpty && completions < 16 {
        server.completeNext(.completed)
        completions += 1
    }
    check(member.send(.log, body: .data(Data("allowed-completion".utf8)), at: 0.3),
          "P3 the actual post-rejoin completion snapshot unlocks ordinary traffic")
}
