import Foundation
import DSCore

private typealias MSRMv2 = MatchRoomMultilinkProtocol

private let aggRoom = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
private let aggMember = MatchRoomMemberID(rawValue: 2)
private let aggOtherMember = MatchRoomMemberID(rawValue: 3)

private func aggMembership(_ index: Int) -> MSRMv2.MembershipID {
    MSRMv2.MembershipID(uuidString: String(format: "20000000-0000-4000-8000-%012x", index))!
}

private func aggTimings() -> MatchRoomMultilinkAggregator.Timings {
    // 仿真参数：心跳周期/证明期限/失联与状态期限只用于确定性测试，不是生产默认值。
    MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                         peerTimeout: 0.8, stateConfirmationTimeout: 0.5)
}

private func aggQueueLimits() -> MatchRoomMultilinkPath.Limits {
    MatchRoomMultilinkPath.Limits(maxFrames: 16, maxBytes: 16_384, maxAge: 2)
}

private func aggKey(_ sender: MatchRoomMemberID = .host, membership: Int = 1,
                    attachment: UInt64 = 1, messageID: UInt64) -> MSRMv2.MessageKey {
    MSRMv2.MessageKey(roomID: aggRoom, senderID: sender, membershipID: aggMembership(membership),
                      attachmentID: attachment, messageID: messageID)
}

private func aggState(ready: Bool = false, match: Bool = false, revision: UInt64 = 1) -> MSRMv2.State {
    var state = MSRMv2.State.initial(memberIDs: [.host, aggMember])!
    state = state.assigning(.host, to: .red1)!
    state = state.assigning(aggMember, to: .red2)!
    if ready {
        state = state.settingReady(true, for: .host)!
        state = state.settingReady(true, for: aggMember)!
    }
    if match {
        state = MSRMv2.State(revision: state.revision + 1, matchID: MatchRoomMatchID(rawValue: 1),
                             assignments: state.assignments, participants: [.host, aggMember], phase: .auto).sealed()!
    }
    state.revision = revision
    return state.sealed()!
}

private func aggMessage(_ kind: MSRMv2.MessageKind, state: MSRMv2.State,
                        attachment: UInt64 = 1, messageID: UInt64) -> MSRMv2.Message {
    MSRMv2.Message(direction: .hostToMember, key: aggKey(attachment: attachment, messageID: messageID),
                   kind: kind, revision: state.revision, stateFingerprint: state.fingerprint,
                   body: .state(state))
}

private func aggLog(messageID: UInt64, text: String = "log") -> MSRMv2.Message {
    MSRMv2.Message(direction: .memberToHost, key: aggKey(aggMember, membership: 2, messageID: messageID),
                   kind: .log, revision: 0, stateFingerprint: 0, body: .data(Data(text.utf8)))
}

private func aggHeartbeat(attachment: UInt64, sequence: UInt64,
                          echoAttachment: UInt64? = nil, echoSequence: UInt64? = nil) -> MSRMv2.Message {
    let heartbeat = MSRMv2.Heartbeat(attachmentID: attachment, sequence: sequence,
                                     echoAttachmentID: echoAttachment, echoSequence: echoSequence,
                                     revision: 0, stateFingerprint: 0)
    return MSRMv2.Message(direction: .hostToMember,
                          key: aggKey(attachment: attachment, messageID: sequence + 100),
                          kind: .heartbeat, revision: 0, stateFingerprint: 0, body: .heartbeat(heartbeat))
}

private func aggIncident(origin: MatchRoomMemberID = aggMember,
                         membership: Int = 2, sequence: UInt64 = 1) -> MSRMv2.Incident {
    MSRMv2.Incident(roomID: aggRoom, originMemberID: origin,
                    originMembershipID: aggMembership(membership), incidentSequence: sequence)
}

private func aggLink(_ kind: MatchRoomMultilinkPath.Kind, member: MatchRoomMemberID = aggMember,
                     instance: UInt64 = 1) -> MatchRoomMultilinkPath.LinkID {
    MatchRoomMultilinkPath.LinkID(memberID: member, kind: kind, instanceID: instance)
}

private func aggHostLink(_ kind: MatchRoomMultilinkPath.Kind) -> MatchRoomMultilinkPath.LinkID {
    aggLink(kind, member: .host)
}

private func aggAggregator(local: MatchRoomMemberID = aggMember,
                           peer: MatchRoomMemberID = .host,
                           dedupWindow: Int = 2) -> MatchRoomMultilinkAggregator {
    var aggregator = MatchRoomMultilinkAggregator(roomID: aggRoom, localMemberID: local,
                                                  localMembershipID: aggMembership(Int(local.rawValue)),
                                                  localAttachmentID: 1, timings: aggTimings(),
                                                  queueLimits: aggQueueLimits(), dedupWindow: dedupWindow)
    _ = aggregator.addPeer(memberID: peer, membershipID: aggMembership(Int(peer.rawValue)),
                           attachmentID: 1, at: 0)
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = aggregator.registerLink(aggLink(kind, member: peer), at: 0)
    }
    return aggregator
}

private func aggEncode(_ frame: MSRMv2.Frame) -> Data {
    (try! MatchRoomMultilinkCodec.encode(frame))
}

private func aggAccepted(_ effects: [MatchRoomMultilinkEffect], id: UInt64) -> Bool {
    effects.contains {
        if case .accepted(let message) = $0 { return message.key.messageID == id }
        return false
    }
}

private func aggCountIncidents(_ effects: [MatchRoomMultilinkEffect]) -> Int {
    effects.filter {
        if case .emergency = $0 { return true }
        return false
    }.count
}

func matchRoomMultilinkAggregatorReplicationTests() {
    var aggregator = aggAggregator()
    let state = aggState(revision: 1)
    let message = aggMessage(.station, state: state, messageID: 1)
    let bytes = aggEncode(.ordinary(message))
    let first = aggregator.receive(bytes, on: aggHostLink(.bluetooth), at: 0.1)
    check(aggAccepted(first, id: 1), "P2 first valid replica applies immediately even on bluetooth")
    check(aggregator.peerSnapshot(for: .host)?.revision == 1,
          "P2 the accepted authoritative revision is readable")
    let duplicate = aggregator.receive(bytes, on: aggHostLink(.wifi), at: 0.2)
    check(!aggAccepted(duplicate, id: 1)
          && duplicate.contains(where: {
              if case .duplicate = $0 { return true }
              return false
          }), "P2 an exact duplicate on another link is not executed twice")

    let older = aggMessage(.station, state: aggState(revision: 0), messageID: 99)
    let late = aggregator.receive(aggEncode(.ordinary(older)), on: aggHostLink(.ethernet), at: 0.3)
    check(!aggAccepted(late, id: 99) && aggregator.peerSnapshot(for: .host)?.revision == 1,
          "P2 a higher messageID with an older revision cannot overwrite newer state")

    var conflicting = aggLog(messageID: 4, text: "first")
    var conflictAggregator = aggAggregator(local: .host, peer: aggMember)
    let firstLog = aggEncode(.ordinary(conflicting))
    _ = conflictAggregator.receive(firstLog, on: aggLink(.ethernet), at: 0.4)
    conflicting.body = .data(Data("different".utf8))
    let conflict = conflictAggregator.receive(aggEncode(.ordinary(conflicting)), on: aggLink(.wifi), at: 0.4)
    check(conflict.contains(where: {
        if case .localDisableAndAbort(.host, let reason) = $0 { return reason == .messageConflict }
        return false
    }), "P2 equal full message key with different payload fails closed")

    var bounded = aggAggregator(local: .host, peer: aggMember, dedupWindow: 2)
    var outOfOrderEffects: [MatchRoomMultilinkEffect] = []
    for id in [1, 3, 2] {
        let effects = bounded.receive(aggEncode(.ordinary(aggLog(messageID: UInt64(id)))), on: aggLink(.ethernet), at: 0)
        if id == 2 { outOfOrderEffects = effects }
    }
    check(aggAccepted(outOfOrderEffects, id: 2), "P2 an out-of-order message inside the window is accepted")
    let evicted = bounded.receive(aggEncode(.ordinary(aggLog(messageID: 1))), on: aggLink(.wifi), at: 0)
    check(evicted.contains(where: {
        if case .late = $0 { return true }
        return false
    }) && !aggAccepted(evicted, id: 1), "P2 an evicted old key is late and cannot execute again")
    check(bounded.peerSnapshot(for: aggMember)?.seenMessageCount == 2,
          "P2 the deduplication window stays bounded")
}

func matchRoomMultilinkAggregatorHeartbeatTests() {
    var aggregator = aggAggregator()
    let initialFreshness = aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt
    _ = aggregator.receive(aggEncode(.ordinary(aggHeartbeat(attachment: 1, sequence: 1))),
                           on: aggHostLink(.ethernet), at: 0.1)
    check(aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt == initialFreshness,
          "P2 a heartbeat without an echo does not refresh online evidence: \(String(describing: aggregator.peerSnapshot(for: .host)))")
    _ = aggregator.makeHeartbeat(messageID: 1, at: 0.2)
    let response = aggHeartbeat(attachment: 1, sequence: 2, echoAttachment: 1, echoSequence: 1)
    _ = aggregator.receive(aggEncode(.ordinary(response)), on: aggHostLink(.wifi), at: 0.3)
    check(aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.3,
          "P2 a current echo refreshes the peer using the local monotonic clock")
    _ = aggregator.receive(aggEncode(.ordinary(response)), on: aggHostLink(.bluetooth), at: 0.4)
    check(aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.3,
          "P2 duplicate heartbeat copies cannot refresh twice")

    aggregator.removeLink(aggHostLink(.ethernet), at: 0.5)
    let singleLoss = aggregator.poll(at: 0.4)
    check(!singleLoss.contains(where: {
        if case .localDisableAndAbort = $0 { return true }
        return false
    }), "P2 one link loss with two healthy links does not abort the session: \(singleLoss)")
    aggregator.removeLink(aggHostLink(.wifi), at: 0.4)
    aggregator.removeLink(aggHostLink(.bluetooth), at: 0.4)
    let lost = aggregator.poll(at: 0.5)
    check(lost.contains(where: {
        if case .localDisableAndAbort(.host, let reason) = $0 { return reason == .allLinksLost }
        return false
    }) && lost.contains(where: {
        if case .clearReady(.host) = $0 { return true }
        return false
    }), "P2 total link loss emits local disable, abort and clear Ready")
}

func matchRoomMultilinkAggregatorEmergencyTests() {
    var host = aggAggregator(local: .host, peer: aggMember)
    let incident = aggIncident()
    let bytes = aggEncode(.emergency(incident))
    let first = host.receive(bytes, on: aggLink(.bluetooth), at: 0.1)
    check(aggCountIncidents(first) == 1, "P2 an unassigned and not Ready member can trigger emergency")
    if let emergencyIndex = first.firstIndex(where: {
        if case .emergency = $0 { return true }
        return false
    }), let sendIndex = first.firstIndex(where: {
        if case .enqueue = $0 { return true }
        return false
    }) {
        check(emergencyIndex < sendIndex, "P2 local emergency notification precedes every relay write")
    } else {
        check(false, "P2 host emits both local emergency notification and relay")
    }
    let duplicate = host.receive(bytes, on: aggLink(.wifi), at: 0.2)
    check(aggCountIncidents(duplicate) == 0, "P2 duplicate emergency does not repeat local application")
    let highOrdinary = aggLog(messageID: 999, text: "later")
    _ = host.receive(aggEncode(.ordinary(highOrdinary)), on: aggLink(.ethernet), at: 0.3)
    check(aggCountIncidents(host.receive(bytes, on: aggLink(.ethernet), at: 0.4)) == 0,
          "P2 higher ordinary message IDs do not suppress the independent incident key")

    var member = aggAggregator()
    member.registerMembership(aggMember, membershipID: aggMembership(2))
    let memberFirst = member.receive(bytes, on: aggHostLink(.bluetooth), at: 0.1)
    check(aggCountIncidents(memberFirst) == 1,
          "P2 a member accepts a host-relayed valid incident with origin membership evidence")
    var wrongOrigin = aggIncident(membership: 3)
    wrongOrigin.originMembershipID = aggMembership(3)
    check(!member.receive(aggEncode(.emergency(wrongOrigin)), on: aggHostLink(.wifi), at: 0.2).contains(where: {
        if case .emergency = $0 { return true }
        return false
    }), "P2 unknown origin membership cannot manufacture emergency")

    let hostIncident = aggIncident(origin: .host, membership: 1, sequence: 9)
    check(aggCountIncidents(member.receive(aggEncode(.emergency(hostIncident)),
                                          on: aggHostLink(.ethernet), at: 0.3)) == 1,
          "P2 a host-originated incident is valid for an unassigned member")
}

func matchRoomMultilinkAggregatorReconnectTests() {
    var aggregator = aggAggregator()
    let match = aggState(ready: true, match: true, revision: 5)
    _ = aggregator.receive(aggEncode(.ordinary(aggMessage(.matchStart, state: match, messageID: 1))),
                           on: aggHostLink(.ethernet), at: 0)
    check(aggregator.peerSnapshot(for: .host)?.participatingMatchID?.rawValue == 1,
          "P2 reconnect fixture starts with local participation")
    let lobby = aggState(revision: 6)
    let accept = MSRMv2.JoinAccept(memberID: aggMember, membershipID: aggMembership(2), attachmentID: 2,
                                   capabilities: .all, state: lobby)
    let acceptMessage = MSRMv2.Message(direction: .hostToMember,
                                       key: aggKey(attachment: 2, messageID: 100),
                                       kind: .joinAccept, revision: lobby.revision,
                                       stateFingerprint: lobby.fingerprint, body: .joinAccept(accept))
    let rejoined = aggregator.receive(aggEncode(.ordinary(acceptMessage)), on: aggHostLink(.wifi), at: 1)
    check(rejoined.contains(where: {
        if case .clearReady(.host) = $0 { return true }
        return false
    }) && aggregator.peerSnapshot(for: .host)?.participatingMatchID == nil
          && aggregator.peerSnapshot(for: .host)?.attachmentID == 2,
          "P2 reconnect preserves membership but increments attachment, clears Ready and aborts the old match")
    let oldStart = aggEncode(.ordinary(aggMessage(.matchStart, state: match, messageID: 101)))
    check(!aggAccepted(aggregator.receive(oldStart, on: aggHostLink(.bluetooth), at: 1.1), id: 101),
          "P2 an old attachment match start cannot resume an aborted match")
    check(aggregator.peerSnapshot(for: .host)?.station == .red2,
          "P2 reconnect retains the authoritative station")
}

func matchRoomMultilinkAggregatorTimeoutTests() {
    var heartbeat = aggAggregator()
    let heartbeatLoss = heartbeat.poll(at: 0.9)
    check(heartbeatLoss.contains(where: {
        if case .localDisableAndAbort(.host, let reason) = $0 { return reason == .heartbeatExpired }
        return false
    }) && heartbeat.availableLinks(for: .host).count == 3,
          "P2 heartbeat silence expires even while every socket remains associated")

    var state = aggAggregator()
    let stateLoss = state.poll(at: 0.5)
    check(stateLoss.contains(where: {
        if case .localDisableAndAbort(.host, let reason) = $0 { return reason == .stateUnconfirmed }
        return false
    }), "P2 state confirmation expiry fails closed independently of link presence")
}
