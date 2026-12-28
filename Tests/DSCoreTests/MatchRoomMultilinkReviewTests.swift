import Foundation
import DSCore

private typealias ReviewMSRM = MatchRoomMultilinkProtocol
private let reviewRoom = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
private let reviewMember = MatchRoomMemberID(rawValue: 2)
private let reviewOtherMember = MatchRoomMemberID(rawValue: 3)

private func reviewMembership(_ member: MatchRoomMemberID) -> ReviewMSRM.MembershipID {
    ReviewMSRM.MembershipID(uuidString: String(format: "20000000-0000-4000-8000-%012x", member.rawValue))!
}

private func reviewTimings() -> MatchRoomMultilinkAggregator.Timings {
    // 仿真参数：所有期限只用于确定性测试，不是生产默认值。
    MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                         peerTimeout: 0.8, stateConfirmationTimeout: 0.5)
}

private func reviewLink(_ kind: MatchRoomMultilinkPath.Kind = .ethernet,
                        member: MatchRoomMemberID = .host,
                        instance: UInt64 = 1) -> MatchRoomMultilinkPath.LinkID {
    MatchRoomMultilinkPath.LinkID(memberID: member, kind: kind, instanceID: instance)
}

private func reviewAggregator(local: MatchRoomMemberID = reviewMember,
                              peer: MatchRoomMemberID = .host,
                              localAttachment: UInt64 = 1,
                              peerAttachment: UInt64 = 1,
                              dedupWindow: Int = 8) -> MatchRoomMultilinkAggregator {
    var aggregator = MatchRoomMultilinkAggregator(
        roomID: reviewRoom, localMemberID: local, localMembershipID: reviewMembership(local),
        localAttachmentID: localAttachment, timings: reviewTimings(),
        queueLimits: .init(maxFrames: 32, maxBytes: 32_768, maxAge: 2), dedupWindow: dedupWindow)
    check(aggregator.addPeer(memberID: peer, membershipID: reviewMembership(peer), attachmentID: peerAttachment, at: 0),
          "P2 review fixture admits the initial peer")
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = aggregator.registerLink(reviewLink(kind, member: peer), at: 0)
    }
    return aggregator
}

private func reviewState(ready: Bool = false, match: Bool = false, finished: Bool = false,
                         revision: UInt64 = 1, member: MatchRoomMemberID = reviewMember,
                         memberStation: AllianceStation? = .red2) -> ReviewMSRM.State {
    var state = ReviewMSRM.State.initial(memberIDs: [.host, member, reviewOtherMember])!
    state = state.assigning(.host, to: .red1)!
    state = state.assigning(member, to: memberStation)!
    if ready { state = state.settingReady(true, for: member)! }
    if match {
        state = ReviewMSRM.State(revision: revision, matchID: MatchRoomMatchID(rawValue: 1),
                                 assignments: state.assignments, participants: [.host, member],
                                 phase: finished ? .finished : .auto).sealed()!
    } else {
        state.revision = revision
        state = state.sealed()!
    }
    return state
}

private func reviewMessage(sender: MatchRoomMemberID = .host,
                           kind: ReviewMSRM.MessageKind,
                           body: ReviewMSRM.Body,
                           attachment: UInt64 = 1,
                           messageID: UInt64,
                           revision: UInt64 = 0,
                           fingerprint: UInt32 = 0) -> ReviewMSRM.Message {
    ReviewMSRM.Message(direction: sender == .host ? .hostToMember : .memberToHost,
                       key: .init(roomID: reviewRoom, senderID: sender,
                                  membershipID: reviewMembership(sender), attachmentID: attachment,
                                  messageID: messageID),
                       kind: kind, revision: revision, stateFingerprint: fingerprint, body: body)
}

private func reviewStateMessage(_ state: ReviewMSRM.State,
                                kind: ReviewMSRM.MessageKind = .snapshot,
                                attachment: UInt64 = 1,
                                messageID: UInt64) -> ReviewMSRM.Message {
    reviewMessage(kind: kind, body: .state(state), attachment: attachment, messageID: messageID,
                  revision: state.revision, fingerprint: state.fingerprint)
}

private func reviewLog(sender: MatchRoomMemberID = .host,
                       attachment: UInt64 = 1,
                       messageID: UInt64, text: String) -> ReviewMSRM.Message {
    reviewMessage(sender: sender, kind: .log, body: .data(Data(text.utf8)),
                  attachment: attachment, messageID: messageID)
}

private func reviewHeartbeat(sender: MatchRoomMemberID = .host,
                             attachment: UInt64 = 1,
                             sequence: UInt64,
                             echoAttachment: UInt64? = nil,
                             echoSequence: UInt64? = nil,
                             revision: UInt64,
                             fingerprint: UInt32,
                             messageID: UInt64) -> ReviewMSRM.Message {
    let heartbeat = ReviewMSRM.Heartbeat(attachmentID: attachment, sequence: sequence,
                                         echoAttachmentID: echoAttachment, echoSequence: echoSequence,
                                         revision: revision, stateFingerprint: fingerprint)
    return reviewMessage(sender: sender, kind: .heartbeat, body: .heartbeat(heartbeat),
                         attachment: attachment, messageID: messageID,
                         revision: revision, fingerprint: fingerprint)
}

private func reviewReceive(_ aggregator: inout MatchRoomMultilinkAggregator,
                           _ message: ReviewMSRM.Message,
                           on link: MatchRoomMultilinkPath.LinkID = reviewLink(),
                           at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
    let bytes = try! MatchRoomMultilinkCodec.encode(.ordinary(message))
    return aggregator.receive(bytes, on: link, at: now)
}

private func reviewAccepted(_ effects: [MatchRoomMultilinkEffect]) -> Bool {
    effects.contains { if case .accepted = $0 { return true }; return false }
}

private func reviewHasLocalAbort(_ effects: [MatchRoomMultilinkEffect]) -> Bool {
    effects.contains { if case .localDisableAndAbort = $0 { return true }; return false }
}

func matchRoomMultilinkConflictReviewTests() {
    var ordinary = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&ordinary, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0.1)
    _ = reviewReceive(&ordinary, reviewLog(messageID: 2, text: "first"), at: 0.1)
    let conflict = reviewReceive(&ordinary, reviewLog(messageID: 2, text: "changed"),
                                 on: reviewLink(.wifi), at: 0.2)
    check(reviewHasLocalAbort(conflict)
          && ordinary.peerSnapshot(for: .host)?.presence == .protocolConflict
          && ordinary.localSnapshot.isReady == false,
          "P2 review ordinary conflict persists protocolConflict and clears local Ready")
    let afterConflict = reviewReceive(&ordinary, reviewLog(messageID: 3, text: "later"), at: 0.3)
    check(!reviewAccepted(afterConflict)
          && ordinary.peerSnapshot(for: .host)?.presence == .protocolConflict,
          "P2 review a conflict cannot be cleared by a later ordinary message")

    var stateConflict = reviewAggregator()
    _ = reviewReceive(&stateConflict, reviewStateMessage(reviewState(match: true, revision: 5),
                                                         kind: .matchStart, messageID: 1), at: 0.1)
    let changed = reviewState(match: true, revision: 5, memberStation: .red3)
    _ = reviewReceive(&stateConflict, reviewStateMessage(changed, kind: .phase, messageID: 2), at: 0.2)
    check(stateConflict.peerSnapshot(for: .host)?.presence == .protocolConflict
          && stateConflict.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review equal revision with different authoritative content remains latched")

    var heartbeatConflict = reviewAggregator()
    let match = reviewState(match: true, revision: 6)
    _ = reviewReceive(&heartbeatConflict, reviewStateMessage(match, kind: .matchStart, messageID: 1), at: 0.1)
    _ = heartbeatConflict.makeHeartbeat(messageID: 2, at: 0.1)
    let inconsistent = reviewHeartbeat(sequence: 1, echoAttachment: 1, echoSequence: 1,
                                       revision: 0, fingerprint: 0, messageID: 3)
    _ = reviewReceive(&heartbeatConflict, inconsistent, at: 0.2)
    check(heartbeatConflict.peerSnapshot(for: .host)?.presence == .protocolConflict
          && heartbeatConflict.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review fresh inconsistent heartbeat latches abort and protocolConflict")
}

func matchRoomMultilinkHeartbeatReviewTests() {
    var aggregator = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&aggregator, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0)
    _ = aggregator.makeHeartbeat(messageID: 2, at: 0.1)
    let fresh = reviewHeartbeat(sequence: 10, echoAttachment: 1, echoSequence: 1,
                                revision: ready.revision, fingerprint: ready.fingerprint, messageID: 3)
    _ = reviewReceive(&aggregator, fresh, at: 0.2)
    let stale = reviewHeartbeat(sequence: 9, echoAttachment: 1, echoSequence: 1,
                                revision: 0, fingerprint: 0, messageID: 4)
    let staleEffects = reviewReceive(&aggregator, stale, at: 0.25)
    check(!reviewAccepted(staleEffects) && !reviewHasLocalAbort(staleEffects)
          && aggregator.localSnapshot.isReady == true
          && aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.2
          && aggregator.peerSnapshot(for: .host)?.presence == .online,
          "P2 review stale heartbeat neither refreshes nor punishes authoritative state")

    _ = aggregator.makeHeartbeat(messageID: 5, at: 0.1)
    let duplicate = reviewHeartbeat(sequence: 10, echoAttachment: 1, echoSequence: 1,
                                    revision: ready.revision, fingerprint: ready.fingerprint, messageID: 6)
    check(!reviewAccepted(reviewReceive(&aggregator, duplicate, at: 0.26)),
          "P2 review a new envelope ID cannot make a duplicate heartbeat accepted")
    let expired = reviewHeartbeat(sequence: 11, echoAttachment: 1, echoSequence: 2,
                                  revision: ready.revision, fingerprint: ready.fingerprint, messageID: 7)
    check(!reviewAccepted(reviewReceive(&aggregator, expired, at: 0.5)),
          "P2 review expired proof is not an accepted heartbeat")
    let unknown = reviewHeartbeat(sequence: 12, echoAttachment: 1, echoSequence: 99,
                                  revision: ready.revision, fingerprint: ready.fingerprint, messageID: 8)
    check(!reviewAccepted(reviewReceive(&aggregator, unknown, at: 0.51)),
          "P2 review unknown proof is not an accepted heartbeat")
    _ = aggregator.makeHeartbeat(messageID: 9, at: 1)
    let future = reviewHeartbeat(sequence: 13, echoAttachment: 1, echoSequence: 3,
                                 revision: ready.revision, fingerprint: ready.fingerprint, messageID: 10)
    check(!reviewAccepted(reviewReceive(&aggregator, future, at: 0.6)),
          "P2 review proof from the future is not accepted")
    let missing = reviewHeartbeat(sequence: 14, revision: ready.revision,
                                  fingerprint: ready.fingerprint, messageID: 11)
    check(!reviewAccepted(reviewReceive(&aggregator, missing, at: 0.61))
          && aggregator.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.2,
          "P2 review missing proof only supplies echo material and never refreshes freshness")
}

func matchRoomMultilinkDedupReviewTests() {
    var aggregator = reviewAggregator(local: .host, peer: reviewMember, dedupWindow: 2)
    for id in [2, 1, 3] as [UInt64] {
        _ = reviewReceive(&aggregator, reviewLog(sender: reviewMember, messageID: id, text: "payload"),
                          on: reviewLink(member: reviewMember), at: 0)
    }
    let replay = reviewReceive(&aggregator, reviewLog(sender: reviewMember, messageID: 2, text: "payload"),
                               on: reviewLink(.wifi, member: reviewMember), at: 0.1)
    check(!reviewAccepted(replay)
          && replay.contains(where: { if case .duplicate = $0 { return true }; return false })
          && aggregator.peerSnapshot(for: reviewMember)?.seenMessageCount == 2,
          "P2 review interval eviction retains an in-window out-of-order replica")
}

func matchRoomMultilinkTimeoutReviewTests() {
    var aggregator = reviewAggregator()
    _ = reviewReceive(&aggregator, reviewStateMessage(reviewState(match: true, revision: 5),
                                                       kind: .matchStart, messageID: 1), at: 0)
    let lost = aggregator.poll(at: 0.9)
    check(reviewHasLocalAbort(lost)
          && aggregator.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review heartbeat timeout aborts local participation")
    _ = reviewReceive(&aggregator, reviewStateMessage(reviewState(match: true, revision: 6),
                                                       kind: .phase, messageID: 2), at: 0.95)
    check(aggregator.peerSnapshot(for: .host)?.participatingMatchID == nil
          && aggregator.peerSnapshot(for: .host)?.presence == .offline,
          "P2 review same-attachment state cannot revive an aborted old match")
    check(!reviewHasLocalAbort(aggregator.poll(at: 1)),
          "P2 review an already offline peer does not repeat abort effects on every poll")

    var aborted = reviewAggregator()
    _ = reviewReceive(&aborted, reviewStateMessage(reviewState(match: true, revision: 5),
                                                    kind: .matchStart, messageID: 1), at: 0)
    _ = reviewReceive(&aborted, reviewStateMessage(reviewState(match: true, finished: true, revision: 6),
                                                    kind: .abort, messageID: 2), at: 0.1)
    check(aborted.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review finished authoritative state clears participation even with stale participant IDs")
}

func matchRoomMultilinkTimingReviewTests() {
    let values: [TimeInterval] = [.infinity, -.infinity, .nan]
    for value in values {
        check(!MatchRoomMultilinkAggregator.Timings(heartbeatInterval: value, proofLifetime: 0.3,
                                                    peerTimeout: 0.8, stateConfirmationTimeout: 0.5).isValid,
              "P2 review nonfinite heartbeat interval is rejected: \(value)")
        check(!MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: value,
                                                    peerTimeout: 0.8, stateConfirmationTimeout: 0.5).isValid,
              "P2 review nonfinite proof lifetime is rejected: \(value)")
        check(!MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                                    peerTimeout: value, stateConfirmationTimeout: 0.5).isValid,
              "P2 review nonfinite peer timeout is rejected: \(value)")
        check(!MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                                    peerTimeout: 0.8, stateConfirmationTimeout: value).isValid,
              "P2 review nonfinite state timeout is rejected: \(value)")
    }
    var aggregator = reviewAggregator()
    check(aggregator.send(.ordinary(reviewLog(messageID: 1, text: "payload")), to: .host, at: .infinity).contains(where: {
        if case .rejected("invalidTimestamp") = $0 { return true }; return false
    }), "P2 review invalid send time is an explicit rejection")
}

private func reviewJoinAccept(hostAttachment: UInt64,
                              memberAttachment: UInt64,
                              state: ReviewMSRM.State,
                              messageID: UInt64) -> ReviewMSRM.Message {
    let accept = ReviewMSRM.JoinAccept(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                       attachmentID: memberAttachment, capabilities: .all, state: state)
    return reviewMessage(kind: .joinAccept, body: .joinAccept(accept), attachment: hostAttachment,
                         messageID: messageID, revision: state.revision, fingerprint: state.fingerprint)
}

func matchRoomMultilinkReconnectReviewTests() {
    var member = reviewAggregator(peerAttachment: 5)
    _ = member.makeHeartbeat(messageID: 1, at: 0)
    let match = reviewState(match: true, revision: 5)
    _ = reviewReceive(&member, reviewStateMessage(match, kind: .matchStart,
                                                  attachment: 5, messageID: 1), at: 0.1)
    let lobby = reviewState(revision: 6)
    let accept = reviewJoinAccept(hostAttachment: 5, memberAttachment: 2, state: lobby, messageID: 50)
    let rejoined = reviewReceive(&member, accept, on: reviewLink(.wifi), at: 1)
    check(reviewAccepted(rejoined)
          && rejoined.contains(where: {
              if case .localDisableAndAbort(reviewMember, .reconnected) = $0 { return true }; return false
          }) && rejoined.contains(where: {
              if case .clearReady(reviewMember) = $0 { return true }; return false
          }), "P2 review reconnect emits local abort and clear Ready for the member itself")
    check(member.localAttachmentID == 2 && member.peerSnapshot(for: .host)?.attachmentID == 5
          && member.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review member and host attachments occupy their respective identity domains")

    guard let heartbeat = member.makeHeartbeat(messageID: 1, at: 1.05),
          case .heartbeat(let body) = heartbeat.body else {
        check(false, "P2 review reconnected member creates a heartbeat")
        return
    }
    check(heartbeat.key.attachmentID == 2 && body.attachmentID == 2 && body.sequence == 1,
          "P2 review member heartbeat starts at sequence one in the new local attachment")
    let oldProof = reviewHeartbeat(attachment: 5, sequence: 1, echoAttachment: 1, echoSequence: 1,
                                   revision: lobby.revision, fingerprint: lobby.fingerprint, messageID: 51)
    _ = reviewReceive(&member, oldProof, at: 1.1)
    check(member.peerSnapshot(for: .host)?.lastFreshPeerAt == 1,
          "P2 review an echo from the prior local attachment cannot refresh reconnected freshness")
    let newProof = reviewHeartbeat(attachment: 5, sequence: 2, echoAttachment: 2, echoSequence: 1,
                                   revision: lobby.revision, fingerprint: lobby.fingerprint, messageID: 52)
    _ = reviewReceive(&member, newProof, at: 1.2)
    check(member.peerSnapshot(for: .host)?.lastFreshPeerAt == 1.2,
          "P2 review a proof in the new local attachment refreshes freshness")
    let oldHost = reviewLog(attachment: 4, messageID: 60, text: "old host")
    check(!reviewAccepted(reviewReceive(&member, oldHost, at: 1.25)),
          "P2 review an older host attachment stays rejected after member reconnection")

    let duplicate = reviewReceive(&member, accept, on: reviewLink(.bluetooth), at: 1.3)
    check(duplicate.contains(where: {
        if case .duplicate(accept.key) = $0 { return true }; return false
    }) && !reviewHasLocalAbort(duplicate),
          "P2 review a replicated JoinAccept is deduplicated without repeating reconnect effects")

    let nextLobby = reviewState(revision: 7)
    let nextAccept = reviewJoinAccept(hostAttachment: 6, memberAttachment: 3,
                                      state: nextLobby, messageID: 61)
    let nextEffects = reviewReceive(&member, nextAccept, at: 1.4)
    check(member.localAttachmentID == 3 && member.peerSnapshot(for: .host)?.attachmentID == 6,
          "P2 review host and member attachments may advance independently: \(nextEffects) \(String(describing: member.peerSnapshot(for: .host)))")

    var conflicting = reviewAggregator(peerAttachment: 5)
    let first = reviewJoinAccept(hostAttachment: 5, memberAttachment: 2, state: lobby, messageID: 50)
    _ = reviewReceive(&conflicting, first, at: 0.1)
    let changed = reviewJoinAccept(hostAttachment: 5, memberAttachment: 2,
                                   state: reviewState(revision: 8), messageID: 50)
    let conflict = reviewReceive(&conflicting, changed, on: reviewLink(.wifi), at: 0.2)
    check(reviewHasLocalAbort(conflict)
          && conflicting.peerSnapshot(for: .host)?.presence == .protocolConflict,
          "P2 review JoinAccept passes through equal-key different-payload conflict handling")
}

private func reviewIncident(origin: MatchRoomMemberID,
                            membership: ReviewMSRM.MembershipID? = nil,
                            sequence: UInt64 = 1) -> ReviewMSRM.Incident {
    ReviewMSRM.Incident(roomID: reviewRoom, originMemberID: origin,
                        originMembershipID: membership ?? reviewMembership(origin), incidentSequence: sequence)
}

private func reviewOutbounds(_ effects: [MatchRoomMultilinkEffect],
                             member: MatchRoomMemberID? = nil) -> [MatchRoomMultilinkPath.Outbound] {
    effects.compactMap {
        guard case .enqueue(let outbound) = $0 else { return nil }
        if let member, outbound.link.memberID != member { return nil }
        return outbound
    }
}

func matchRoomMultilinkEmergencyRelayReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    check(host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                       attachmentID: 1, at: 0), "P2 review relay fixture admits the second member")
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = host.registerLink(reviewLink(kind, member: reviewOtherMember), at: 0)
    }
    var recipient = reviewAggregator(local: reviewOtherMember)
    let incident = reviewIncident(origin: reviewMember)
    let encoded = try! MatchRoomMultilinkCodec.encode(.emergency(incident))
    let hostEffects = host.receive(encoded, on: reviewLink(.bluetooth, member: reviewMember), at: 0.1)
    check(aggCountIncidentsForReview(hostEffects) == 1,
          "P2 review host validates and applies the origin member incident once")
    let relayed = reviewOutbounds(hostEffects, member: reviewOtherMember)
    check(relayed.count == 3, "P2 review host relays the same incident to every recipient path")
    var recipientApplications = 0
    for outbound in relayed {
        let effects = recipient.receive(outbound.encoded, on: reviewLink(outbound.link.kind), at: 0.2)
        recipientApplications += aggCountIncidentsForReview(effects)
    }
    check(recipientApplications == 1,
          "P2 review a member accepts host-relayed third-party incidents without membership injection")
    let wrongHost = reviewIncident(origin: .host, membership: reviewMembership(reviewMember), sequence: 8)
    let forged = try! MatchRoomMultilinkCodec.encode(.emergency(wrongHost))
    check(aggCountIncidentsForReview(recipient.receive(forged, on: reviewLink(.wifi), at: 0.3)) == 0,
          "P2 review host-originated incidents still require the associated host membership")
    let direct = recipient.receive(encoded, on: reviewLink(.ethernet, member: reviewMember), at: 0.3)
    check(direct.contains(where: {
        if case .rejected("unassociatedLink") = $0 { return true }; return false
    }) && aggCountIncidentsForReview(direct) == 0,
          "P2 review another member cannot bypass the host relay path")
}

private func aggCountIncidentsForReview(_ effects: [MatchRoomMultilinkEffect]) -> Int {
    effects.filter { if case .emergency = $0 { return true }; return false }.count
}

private func reviewRegistryLog(member: MatchRoomMemberID = reviewMember,
                               messageID: UInt64 = 1) -> ReviewMSRM.Message {
    reviewLog(sender: member, messageID: messageID, text: "registry")
}

func matchRoomMultilinkPathGenerationReviewTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 4, maxBytes: 4_096, maxAge: 2))
    let old = reviewLink(.ethernet, member: reviewMember, instance: 1)
    let next = reviewLink(.ethernet, member: reviewMember, instance: 2)
    _ = registry.register(old, at: 0)
    _ = registry.send(.ordinary(reviewRegistryLog()), to: reviewMember, at: 0)
    check(registry.registerConnecting(next, at: 0.1)
          && registry.availableLinks(for: reviewMember) == [old],
          "P2 review a connecting replacement leaves the healthy associated path routable")
    check(registry.markAvailable(next, at: 0.2)
          && registry.availableLinks(for: reviewMember) == [next],
          "P2 review source association atomically activates only the new same-kind instance")
    let snapshots = registry.snapshot(for: reviewMember)
    check(snapshots.contains(where: { $0.link == old && $0.state == .down && $0.queuedFrames == 0 })
          && snapshots.contains(where: { $0.link == next && $0.state == .available }),
          "P2 review replaced links retain a down snapshot and release their queues")
    check(registry.poll(at: 0.2).contains(where: {
        if case .linkDown(old, "replaced") = $0 { return true }; return false
    }), "P2 review replacement reports the complete old LinkID and structured reason")

    registry.remove(next, at: 0.3)
    check(!registry.register(old, at: 0.4) && !registry.registerConnecting(old, at: 0.4)
          && !registry.markAvailable(old, at: 0.4)
          && registry.availableLinks(for: reviewMember).isEmpty,
          "P2 review removing the newer instance does not permit an old generation to resurrect")
    check(registry.snapshot(for: reviewMember).contains(where: {
        $0.link == next && $0.state == .down
    }), "P2 review explicit removal exposes a down state")
}

func matchRoomMultilinkPathStateReviewTests() {
    var failed = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    let link = reviewLink(.wifi, member: reviewMember)
    _ = failed.register(link, at: 0)
    let sent = failed.send(.ordinary(reviewRegistryLog()), to: reviewMember, at: 0)
    guard case .enqueue(let outbound)? = sent.first else {
        check(false, "P2 review failed-path fixture has an outbound")
        return
    }
    _ = failed.fail(outbound.id, at: 0.1, reason: "writeFailed")
    check(failed.snapshot(for: reviewMember).contains(where: {
        $0.link == link && $0.state == .down && $0.queuedFrames == 0 && $0.queuedBytes == 0
    }), "P2 review a failed write leaves an inspectable down path with no retained queue")

    var stalled = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    _ = stalled.register(link, at: 0)
    _ = stalled.send(.ordinary(reviewRegistryLog()), to: reviewMember, at: 0)
    _ = stalled.poll(at: 3)
    check(stalled.snapshot(for: reviewMember).contains(where: {
        $0.link == link && $0.state == .down && $0.queuedFrames == 0
    }), "P2 review a stalled queue leaves a down snapshot after isolation")
}

func matchRoomMultilinkHostStateReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 0)
    let state = reviewState(ready: true, revision: 7)
    check(host.updateAuthoritativeState(state, at: 0) && host.confirmedState == state,
          "P2 review host installs a sealed authoritative state")
    check(host.peerSnapshot(for: reviewMember)?.station == .red2
          && host.peerSnapshot(for: reviewMember)?.isReady == true
          && host.peerSnapshot(for: reviewOtherMember)?.station == nil
          && host.peerSnapshot(for: reviewOtherMember)?.isReady == false
          && host.peerSnapshot(for: reviewMember)?.revision == 7
          && host.peerSnapshot(for: reviewMember)?.stateFingerprint == state.fingerprint,
          "P2 review host snapshots contain each remote member's own station and Ready")
    check(host.localSnapshot.station == .red1 && host.localSnapshot.isReady == false
          && host.localSnapshot.revision == 7,
          "P2 review host local snapshot is separate from remote member views")
    guard let hostHeartbeat = host.makeHeartbeat(messageID: 1, to: reviewMember, at: 0.1) else {
        check(false, "P2 review host creates a heartbeat")
        return
    }
    check(hostHeartbeat.revision == 7 && hostHeartbeat.stateFingerprint == state.fingerprint,
          "P2 review host heartbeat carries its current authoritative revision and fingerprint")
    let conflicting = reviewState(ready: false, revision: 7)
    check(!host.updateAuthoritativeState(conflicting, at: 0.1) && host.confirmedState == state,
          "P2 review equal revision with different local authoritative content is rejected")

    var oneHost = reviewAggregator(local: .host, peer: reviewMember)
    _ = oneHost.updateAuthoritativeState(state, at: 0)
    var member = reviewAggregator()
    _ = reviewReceive(&member, reviewStateMessage(state, kind: .ready, messageID: 1), at: 0)
    check(member.localSnapshot.station == .red2 && member.localSnapshot.isReady == true
          && member.peerSnapshot(for: .host)?.station == .red1
          && member.peerSnapshot(for: .host)?.isReady == false,
          "P2 review member local and host snapshots use different assignment identities")
    for step in 0..<2 {
        let now = 0.1 + Double(step) * 0.1
        guard let outbound = oneHost.makeHeartbeat(messageID: UInt64(step + 2), to: reviewMember, at: now) else {
            check(false, "P2 review host heartbeat round-trip fixture")
            return
        }
        _ = reviewReceive(&member, outbound, at: now)
        guard let response = member.makeHeartbeat(messageID: UInt64(step + 1), at: now) else {
            check(false, "P2 review member heartbeat round-trip fixture")
            return
        }
        let accepted = reviewReceive(&oneHost, response, on: reviewLink(member: reviewMember), at: now)
        check(reviewAccepted(accepted), "P2 review host accepts a fresh consistent member heartbeat: \(accepted) \(String(describing: oneHost.peerSnapshot(for: reviewMember)))")
    }
    check(oneHost.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == 0.2
          && member.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.2
          && !reviewHasLocalAbort(oneHost.poll(at: 0.6))
          && !reviewHasLocalAbort(member.poll(at: 0.6)),
          "P2 review real bidirectional heartbeats maintain state confirmation beyond the injected timeout")
}

func matchRoomMultilinkHostLossReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 0)
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = host.registerLink(reviewLink(kind, member: reviewOtherMember), at: 0)
    }
    _ = host.updateAuthoritativeState(reviewState(match: true, revision: 8), at: 0)
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        host.removeLink(reviewLink(kind, member: reviewMember), at: 0)
    }
    let singleLoss = host.poll(at: 0.1)
    check(singleLoss.contains(where: {
        if case .peerOffline(reviewMember, .allLinksLost) = $0 { return true }; return false
    }) && singleLoss.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }) && singleLoss.contains(where: {
        if case .removePeerFromMatch(reviewMember, MatchRoomMatchID(rawValue: 1)) = $0 { return true }; return false
    }) && !reviewHasLocalAbort(singleLoss) && host.localSnapshot.participatingMatchID?.rawValue == 1,
          "P2 review one lost member is removed without aborting the healthy host")
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        host.removeLink(reviewLink(kind, member: reviewOtherMember), at: 0.1)
    }
    let totalLoss = host.poll(at: 0.2)
    check(totalLoss.contains(where: {
        if case .localDisableAndAbort(.host, .allLinksLost) = $0 { return true }; return false
    }) && totalLoss.contains(where: {
        if case .clearReady(.host) = $0 { return true }; return false
    }) && host.localSnapshot.participatingMatchID == nil,
          "P2 review loss of every member link aborts the host's active match")
    _ = host.updateAuthoritativeState(reviewState(match: true, revision: 9), at: 0.3)
    check(host.localSnapshot.participatingMatchID == nil,
          "P2 review a same-match authoritative update cannot revive a locally aborted host")

    var member = reviewAggregator()
    _ = reviewReceive(&member, reviewStateMessage(reviewState(match: true, revision: 8),
                                                  kind: .matchStart, messageID: 1), at: 0)
    for kind in MatchRoomMultilinkPath.Kind.allCases { member.removeLink(reviewLink(kind), at: 0) }
    let memberLoss = member.poll(at: 0.1)
    check(memberLoss.contains(where: {
        if case .localDisableAndAbort(reviewMember, .allLinksLost) = $0 { return true }; return false
    }) && memberLoss.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }) && member.localSnapshot.participatingMatchID == nil,
          "P2 review member loss events target the local member and clear local participation: \(memberLoss) \(member.localSnapshot)")
}

func matchRoomMultilinkLifecycleReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember, localAttachment: 4)
    let state = reviewState(revision: 6)
    _ = host.updateAuthoritativeState(state, at: 0)
    let incident = reviewIncident(origin: reviewMember)
    _ = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(incident)),
                     on: reviewLink(member: reviewMember), at: 0.1)
    check(!host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewOtherMember),
                             attachmentID: 2, at: 1)
          && !host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                attachmentID: 1, at: 1), "P2 review rejoin rejects wrong membership and stale attachment")
    check(host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                            attachmentID: 2, at: 1)
          && host.peerSnapshot(for: reviewMember)?.attachmentID == 2
          && host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == 1
          && host.peerSnapshot(for: reviewMember)?.isReady == false
          && host.peerSnapshot(for: reviewMember)?.participatingMatchID == nil,
          "P2 review host explicitly advances an existing member attachment and clears old participation")
    guard let heartbeat = host.makeHeartbeat(messageID: 1, to: reviewMember, at: 1.1) else {
        check(false, "P2 review rejoined host heartbeat fixture")
        return
    }
    check(heartbeat.key.attachmentID == 4 && heartbeat.revision == state.revision,
          "P2 review rejoined host heartbeat retains the independent host attachment")
    let response = reviewHeartbeat(sender: reviewMember, attachment: 2, sequence: 1,
                                   echoAttachment: 4, echoSequence: 1,
                                   revision: state.revision, fingerprint: state.fingerprint, messageID: 1)
    check(reviewAccepted(reviewReceive(&host, response, on: reviewLink(member: reviewMember), at: 1.1)),
          "P2 review rejoined member heartbeat is accepted in the new attachment")
    let old = reviewHeartbeat(sender: reviewMember, attachment: 1, sequence: 1,
                              echoAttachment: 4, echoSequence: 1,
                              revision: state.revision, fingerprint: state.fingerprint, messageID: 1)
    let freshBeforeOld = host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt
    _ = reviewReceive(&host, old, on: reviewLink(member: reviewMember), at: 1.2)
    check(host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == freshBeforeOld,
          "P2 review old member attachment cannot refresh after host accepts rejoin")
    let replay = host.replayIncidents(to: reviewMember, at: 1.2)
    check(reviewOutbounds(replay).count == 3
          && reviewOutbounds(replay).allSatisfy {
              MatchRoomMultilinkCodec.decode($0.encoded) == .success(.emergency(incident))
          }, "P2 review host can replay retained incidents to all paths after reconnect confirmation")

    check(host.removePeer(memberID: reviewMember)
          && host.peerSnapshot(for: reviewMember) == nil
          && host.availableLinks(for: reviewMember).isEmpty
          && host.poll(at: 2).isEmpty,
          "P2 review explicit departure removes peer snapshots, links and future timeout effects")
    check(host.addPeer(memberID: reviewMember, membershipID: reviewMembership(reviewOtherMember),
                       attachmentID: 1, at: 2)
          && host.registerLink(reviewLink(member: reviewMember), at: 2),
          "P2 review explicit departure permits a new membership and resets path generations")
    let oldMembership = reviewLog(sender: reviewMember, messageID: 1, text: "old membership")
    check(!reviewAccepted(reviewReceive(&host, oldMembership, on: reviewLink(member: reviewMember), at: 2.1)),
          "P2 review old membership cannot send into the replacement lifecycle")
}

func matchRoomMultilinkCommandResultReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember, dedupWindow: 2)
    let command = reviewMessage(sender: reviewMember, kind: .ready, body: .readyRequest(true), messageID: 1)
    let bytes = try! MatchRoomMultilinkCodec.encode(.ordinary(command))
    check(reviewAccepted(host.receive(bytes, on: reviewLink(member: reviewMember), at: 0)),
          "P2 review first member command executes once")
    let rejection = ReviewMSRM.Rejection(targetMemberID: reviewMember,
                                         targetMembershipID: reviewMembership(reviewMember),
                                         targetAttachmentID: 1, requestMessageID: 1,
                                         requestKind: .ready, reason: .stationRequired)
    let response = reviewMessage(kind: .rejected, body: .rejection(rejection), messageID: 100)
    check(host.recordResult(response, for: command.key), "P2 review authoritative command result is retained")
    let duplicate = host.receive(bytes, on: reviewLink(.wifi, member: reviewMember), at: 0.1)
    let replayed = reviewOutbounds(duplicate, member: reviewMember)
    check(!reviewAccepted(duplicate)
          && duplicate.contains(where: { if case .duplicate(command.key) = $0 { return true }; return false })
          && replayed.count == 3
          && Set(replayed.map(\.encoded)) == [try! MatchRoomMultilinkCodec.encode(.ordinary(response))],
          "P2 review duplicate command returns identical authoritative bytes without re-execution")
    let allowed = reviewLink(.wifi, member: reviewMember)
    let wrongCommand = reviewMessage(sender: reviewMember, kind: .ready, body: .readyRequest(true), messageID: 2)
    _ = host.receive(try! MatchRoomMultilinkCodec.encode(.ordinary(wrongCommand)),
                     on: reviewLink(member: reviewMember), at: 0.15)
    let wrongRejection = ReviewMSRM.Rejection(targetMemberID: reviewOtherMember,
                                              targetMembershipID: reviewMembership(reviewOtherMember),
                                              targetAttachmentID: 1, requestMessageID: 2,
                                              requestKind: .ready, reason: .stationRequired)
    let wrongResponse = reviewMessage(kind: .rejected, body: .rejection(wrongRejection), messageID: 101)
    check(!host.recordResult(wrongResponse, for: wrongCommand.key),
          "P2 review command results cannot target a different member or membership")
    let scoped = host.send(.ordinary(response), to: reviewMember, only: [allowed], at: 0.2)
    check(reviewOutbounds(scoped).map(\.link) == [allowed],
          "P2 review pending-session responses are restricted to the selected path set")
}

func matchRoomMultilinkPathContractReviewTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    let link = reviewLink(.ethernet, member: reviewMember)
    _ = registry.register(link, at: 0)
    check(registry.send(.ordinary(reviewRegistryLog()), to: reviewMember, at: .infinity).contains(where: {
        if case .rejected("invalidTimestamp") = $0 { return true }; return false
    }), "P2 review registry rejects nonfinite send time")
    let oversized = reviewLog(sender: reviewMember, messageID: 2, text: String(repeating: "x", count: 2_000))
    check(registry.send(.ordinary(oversized), to: reviewMember, at: 0).contains(where: {
        if case .rejected("malformedFrame") = $0 { return true }; return false
    }), "P2 review registry reports frame encoding rejection")
    _ = registry.send(.ordinary(reviewRegistryLog()), to: reviewMember, at: 0)
    registry.markProtocolConflict(for: reviewMember, reason: "messageConflict")
    check(registry.snapshot(for: reviewMember).contains(where: {
        $0.link == link && $0.state == .protocolConflict && $0.queuedFrames == 0
    }) && registry.poll(at: 0.1).contains(where: {
        if case .linkDown(link, "messageConflict") = $0 { return true }; return false
    }), "P2 review protocol conflict is visible in path snapshots and structured events")
}

func matchRoomMultilinkLocalIncidentReviewTests() {
    var origin = reviewAggregator(local: reviewOtherMember)
    let incident = reviewIncident(origin: reviewOtherMember, sequence: 4)
    _ = origin.send(.emergency(incident), to: .host, at: 0)
    check(origin.replayIncidents(to: .host, at: 0.1).count == 3,
          "P2 review locally initiated incidents are retained for reconnect replay")
    var host = reviewAggregator(local: .host, peer: reviewOtherMember)
    let received = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(incident)),
                                on: reviewLink(member: reviewOtherMember), at: 0.2)
    guard let echoed = reviewOutbounds(received, member: reviewOtherMember).first else {
        check(false, "P2 review local incident echo fixture has a relay")
        return
    }
    check(aggCountIncidentsForReview(origin.receive(echoed.encoded, on: reviewLink(echoed.link.kind),
                                                   at: 0.3)) == 0,
          "P2 review a host echo of a locally initiated incident cannot apply it twice")
}

func matchRoomMultilinkConflictRecoveryReviewTests() {
    var member = reviewAggregator(peerAttachment: 1)
    let match = reviewState(match: true, revision: 5)
    _ = reviewReceive(&member, reviewStateMessage(match, kind: .matchStart, messageID: 1), at: 0)
    _ = reviewReceive(&member, reviewLog(messageID: 2, text: "first"), at: 0)
    let changed = reviewLog(messageID: 2, text: "changed")
    _ = reviewReceive(&member, changed, on: reviewLink(.wifi), at: 0.1)
    check(!reviewHasLocalAbort(reviewReceive(&member, changed, on: reviewLink(.bluetooth), at: 0.2)),
          "P2 review an already latched conflict does not repeatedly emit local abort")
    let lobby = reviewState(revision: 6)
    let accept = reviewJoinAccept(hostAttachment: 2, memberAttachment: 2, state: lobby, messageID: 10)
    _ = reviewReceive(&member, accept, at: 0.3)
    check(member.localSnapshot.presence == .online && member.localSnapshot.isReady == false
          && member.localSnapshot.participatingMatchID == nil,
          "P2 review a valid new attachment clears conflict presence without restoring Ready or match")
    let oldMatch = reviewStateMessage(reviewState(match: true, revision: 7),
                                      kind: .phase, attachment: 2, messageID: 11)
    _ = reviewReceive(&member, oldMatch, at: 0.4)
    check(member.localSnapshot.participatingMatchID == nil,
          "P2 review conflict recovery cannot restore the aborted match with a newer same-match state")
}

func matchRoomMultilinkLobbyHeartbeatReviewTests() {
    var member = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0)
    _ = member.makeHeartbeat(messageID: 2, at: 0.1)
    let mismatch = reviewHeartbeat(sequence: 1, echoAttachment: 1, echoSequence: 1,
                                   revision: 0, fingerprint: 0, messageID: 3)
    let effects = reviewReceive(&member, mismatch, at: 0.2)
    check(effects.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }) && effects.contains(where: {
        if case .requestSnapshot(.host) = $0 { return true }; return false
    }) && !reviewHasLocalAbort(effects) && member.localSnapshot.isReady == false
          && member.peerSnapshot(for: .host)?.presence == .unknown,
          "P2 review member lobby mismatch clears local Ready and requests a host snapshot")

    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(ready, at: 0)
    _ = host.makeHeartbeat(messageID: 1, to: reviewMember, at: 0.1)
    let memberMismatch = reviewHeartbeat(sender: reviewMember, sequence: 1,
                                         echoAttachment: 1, echoSequence: 1,
                                         revision: 0, fingerprint: 0, messageID: 1)
    let hostEffects = reviewReceive(&host, memberMismatch, on: reviewLink(member: reviewMember), at: 0.2)
    check(hostEffects.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }) && !reviewHasLocalAbort(hostEffects)
          && host.peerSnapshot(for: reviewMember)?.isReady == false
          && host.peerSnapshot(for: reviewMember)?.presence == .unknown,
          "P2 review host lobby mismatch clears only the inconsistent member Ready")
}
