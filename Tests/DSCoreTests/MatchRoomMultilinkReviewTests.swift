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
                              dedupWindow: Int = 8,
                              maxFrames: Int = 32) -> MatchRoomMultilinkAggregator {
    var aggregator = MatchRoomMultilinkAggregator(
        roomID: reviewRoom, localMemberID: local, localMembershipID: reviewMembership(local),
        localAttachmentID: localAttachment, timings: reviewTimings(),
        queueLimits: .init(maxFrames: maxFrames, maxBytes: 32_768, maxAge: 2), dedupWindow: dedupWindow)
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
    _ = heartbeatConflict.makeHeartbeat(at: 0.1)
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
    _ = aggregator.makeHeartbeat(at: 0.1)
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

    _ = aggregator.makeHeartbeat(at: 0.1)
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
    _ = aggregator.makeHeartbeat(at: 1)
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
    _ = member.makeHeartbeat(at: 0)
    let match = reviewState(match: true, revision: 5)
    _ = reviewReceive(&member, reviewStateMessage(match, kind: .matchStart,
                                                  attachment: 5, messageID: 1), at: 0.1)
    let lobby = reviewState(revision: 6)
    let accept = reviewJoinAccept(hostAttachment: 5, memberAttachment: 2, state: lobby, messageID: 50)
    let prepared = member.prepareRejoin(attachmentID: 2)
    let rejoinLink = reviewLink(.wifi, instance: 2)
    _ = member.registerLink(rejoinLink, at: 0.9)
    let rejoined = reviewReceive(&member, accept, on: rejoinLink, at: 1)
    check(reviewAccepted(rejoined)
          && prepared.contains(where: {
              if case .localDisableAndAbort(reviewMember, .reconnected) = $0 { return true }; return false
          }) && rejoined.contains(where: {
              if case .clearReady(reviewMember) = $0 { return true }; return false
          }), "P2 review reconnect emits local abort and clear Ready for the member itself")
    check(member.localAttachmentID == 2 && member.peerSnapshot(for: .host)?.attachmentID == 5
          && member.peerSnapshot(for: .host)?.participatingMatchID == nil,
          "P2 review member and host attachments occupy their respective identity domains")

    guard let heartbeat = member.makeHeartbeat(at: 1.05),
          case .heartbeat(let body) = heartbeat.body else {
        check(false, "P2 review reconnected member creates a heartbeat")
        return
    }
    check(heartbeat.key.attachmentID == 2 && body.attachmentID == 2 && body.sequence == 1,
          "P2 review member heartbeat starts at sequence one in the new local attachment")
    let oldProof = reviewHeartbeat(attachment: 5, sequence: 1, echoAttachment: 1, echoSequence: 1,
                                   revision: lobby.revision, fingerprint: lobby.fingerprint, messageID: 49)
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
                                      state: nextLobby, messageID: 1)
    _ = member.prepareRejoin(attachmentID: 3)
    let nextLink = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(nextLink, at: 1.35)
    let nextEffects = reviewReceive(&member, nextAccept, on: nextLink, at: 1.4)
    check(member.localAttachmentID == 3 && member.peerSnapshot(for: .host)?.attachmentID == 6,
          "P2 review host and member attachments may advance independently: \(nextEffects) \(String(describing: member.peerSnapshot(for: .host)))")

    var conflicting = reviewAggregator(peerAttachment: 5)
    let first = reviewJoinAccept(hostAttachment: 5, memberAttachment: 2, state: lobby, messageID: 50)
    _ = conflicting.prepareRejoin(attachmentID: 2)
    let conflictAcceptLink = reviewLink(.ethernet, instance: 2)
    _ = conflicting.registerLink(conflictAcceptLink, at: 0.05)
    _ = reviewReceive(&conflicting, first, on: conflictAcceptLink, at: 0.1)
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
          && host.peerSnapshot(for: reviewMember)?.revision == 0
          && host.peerSnapshot(for: reviewMember)?.stateFingerprint == 0,
          "P2 review host snapshots contain member views and no unearned state acknowledgement")
    check(host.localSnapshot.station == .red1 && host.localSnapshot.isReady == false
          && host.localSnapshot.revision == 7,
          "P2 review host local snapshot is separate from remote member views")
    guard let hostHeartbeat = host.makeHeartbeat(to: reviewMember, at: 0.1) else {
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
    guard let stateMessage = oneHost.makeStateMessage(.ready) else {
        check(false, "P2 review host creates authoritative state")
        return
    }
    let stateOutbounds = oneHost.send(.ordinary(stateMessage), to: reviewMember, at: 0)
    guard let stateBytes = reviewOutbounds(stateOutbounds).first?.encoded else {
        check(false, "P2 review host state has real outbound bytes")
        return
    }
    var member = reviewAggregator()
    let stateEffects = member.receive(stateBytes, on: reviewLink(), at: 0)
    check(reviewAccepted(stateEffects) && member.localSnapshot.station == .red2 && member.localSnapshot.isReady == true
          && member.peerSnapshot(for: .host)?.station == .red1
          && member.peerSnapshot(for: .host)?.isReady == false,
          "P2 review member local and host snapshots use different assignment identities")
    for step in 0..<2 {
        let now = 0.1 + Double(step) * 0.1
        guard let outbound = oneHost.makeHeartbeat(to: reviewMember, at: now) else {
            check(false, "P2 review host heartbeat round-trip fixture")
            return
        }
        _ = reviewReceive(&member, outbound, at: now)
        guard let response = member.makeHeartbeat(at: now) else {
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
    let pendingLink = reviewLink(.ethernet, member: reviewMember, instance: 2)
    let wrongMembership = host.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewOtherMember), attachmentID: 2, only: [pendingLink], at: 1)
    let staleAttachment = host.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 1, only: [pendingLink], at: 1)
    check(wrongMembership.contains(where: {
        if case .rejected("joinAccept") = $0 { return true }; return false
    }) && staleAttachment.contains(where: {
        if case .rejected("joinAccept") = $0 { return true }; return false
    }), "P2 review rejoin rejects wrong membership and stale attachment")
    _ = host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                               attachmentID: 2, links: [pendingLink], at: 0.9)
    _ = host.registerLink(pendingLink, at: 0.95)
    let accepted = host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                     attachmentID: 2, only: [pendingLink], at: 1)
    check(reviewOutbounds(accepted).map(\.link) == [pendingLink]
          && host.peerSnapshot(for: reviewMember)?.attachmentID == 2
          && host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == 1
          && host.peerSnapshot(for: reviewMember)?.isReady == false
          && host.peerSnapshot(for: reviewMember)?.participatingMatchID == nil,
          "P2 review host explicitly advances an existing member attachment and clears old participation")
    guard let heartbeat = host.makeHeartbeat(to: reviewMember, at: 1.1) else {
        check(false, "P2 review rejoined host heartbeat fixture")
        return
    }
    check(heartbeat.key.attachmentID == 4 && heartbeat.revision == state.revision,
          "P2 review rejoined host heartbeat retains the independent host attachment")
    let response = reviewHeartbeat(sender: reviewMember, attachment: 2, sequence: 1,
                                   echoAttachment: 4, echoSequence: 1,
                                   revision: state.revision, fingerprint: state.fingerprint, messageID: 1)
    check(reviewAccepted(reviewReceive(&host, response, on: pendingLink, at: 1.1)),
          "P2 review rejoined member heartbeat is accepted in the new attachment")
    let old = reviewHeartbeat(sender: reviewMember, attachment: 1, sequence: 1,
                              echoAttachment: 4, echoSequence: 1,
                              revision: state.revision, fingerprint: state.fingerprint, messageID: 1)
    let freshBeforeOld = host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt
    _ = reviewReceive(&host, old, on: pendingLink, at: 1.2)
    check(host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == freshBeforeOld,
          "P2 review old member attachment cannot refresh after host accepts rejoin")
    let replay = host.incidentReplayBatch(to: reviewMember, after: nil, at: 1.2).effects
    check(reviewOutbounds(replay).count == 3
          && reviewOutbounds(replay).allSatisfy {
              MatchRoomMultilinkCodec.decode($0.encoded) == .success(.emergency(incident))
          }, "P2 review host can replay retained incidents to all paths after reconnect confirmation")

    check(host.removePeer(memberID: reviewMember)
          && host.peerSnapshot(for: reviewMember) == nil
          && host.availableLinks(for: reviewMember).isEmpty
          && host.poll(at: 2).isEmpty,
          "P2 review explicit departure removes peer snapshots, links and future timeout effects")
    let replacementPath = reviewLink(.ethernet, member: reviewMember, instance: 3)
    check(host.addPeer(memberID: reviewMember, membershipID: reviewMembership(reviewOtherMember),
                       attachmentID: 1, at: 2)
          && host.registerLink(replacementPath, at: 2),
          "P2 review explicit departure permits a new membership with a fresh path generation")
    let oldMembership = reviewLog(sender: reviewMember, messageID: 1, text: "old membership")
    check(!reviewAccepted(reviewReceive(&host, oldMembership, on: replacementPath, at: 2.1)),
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
    guard let recorded = host.recordResult(response, for: command.key) else {
        check(false, "P2 review authoritative command result is retained")
        return
    }
    let duplicate = host.receive(bytes, on: reviewLink(.wifi, member: reviewMember), at: 0.1)
    let replayed = reviewOutbounds(duplicate, member: reviewMember)
    check(!reviewAccepted(duplicate)
          && duplicate.contains(where: { if case .duplicate(command.key) = $0 { return true }; return false })
          && replayed.count == 3
          && Set(replayed.map(\.encoded)) == [try! MatchRoomMultilinkCodec.encode(.ordinary(recorded))],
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
    check(host.recordResult(wrongResponse, for: wrongCommand.key) == nil,
          "P2 review command results cannot target a different member or membership")
    let scoped = host.send(.ordinary(recorded), to: reviewMember, only: [allowed], at: 0.2)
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
    check(origin.incidentReplayBatch(to: .host, after: nil, at: 0.1).effects.count == 3,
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
    _ = member.send(.emergency(reviewIncident(origin: reviewMember)), to: .host, at: 0.05)
    let changed = reviewLog(messageID: 2, text: "changed")
    _ = reviewReceive(&member, changed, on: reviewLink(.wifi), at: 0.1)
    check(!reviewHasLocalAbort(reviewReceive(&member, changed, on: reviewLink(.bluetooth), at: 0.2)),
          "P2 review an already latched conflict does not repeatedly emit local abort")
    check(member.terminatedReason == .messageConflict
          && member.localSnapshot.presence == .protocolConflict
          && member.localSnapshot.participatingMatchID == nil
          && member.pathSnapshots(for: .host).allSatisfy { $0.queuedFrames == 0 },
          "P2 fourth review member conflict terminates the old room object and clears ordinary outbox")
    let lobby = reviewState(revision: 6)
    let accept = reviewJoinAccept(hostAttachment: 2, memberAttachment: 2, state: lobby, messageID: 10)
    let rejoin = member.prepareRejoin(attachmentID: 2)
    check(rejoin.contains(where: {
        if case .rejected("roomTerminated") = $0 { return true }; return false
    }) && member.makeRejoin(roomCode: MatchRoomCode("000123")!, displayName: "Member") == nil,
          "P2 fourth review terminated member cannot create another attachment")
    let recoveryLink = reviewLink(.ethernet, instance: 2)
    check(reviewReceive(&member, accept, on: recoveryLink, at: 0.3).contains(where: {
        if case .rejected("roomTerminated") = $0 { return true }; return false
    }), "P2 fourth review terminated member cannot accept a replacement confirmation")
}

func matchRoomMultilinkLobbyHeartbeatReviewTests() {
    var member = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0)
    _ = member.makeHeartbeat(at: 0.1)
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
    _ = host.makeHeartbeat(to: reviewMember, at: 0.1)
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

private func reviewMatchState(id: UInt32, phase: ReviewMSRM.Phase,
                              revision: UInt64,
                              participants: [MatchRoomMemberID] = [.host, reviewMember]) -> ReviewMSRM.State {
    var state = reviewState(revision: revision)
    state.matchID = MatchRoomMatchID(rawValue: id)
    state.phase = phase
    state.participants = participants
    return state.sealed()!
}

func matchRoomMultilinkStateEndReviewTests() {
    var finished = reviewAggregator()
    _ = reviewReceive(&finished, reviewStateMessage(reviewMatchState(id: 1, phase: .auto, revision: 5),
                                                    kind: .matchStart, messageID: 1), at: 0)
    let finishEffects = reviewReceive(&finished,
        reviewStateMessage(reviewMatchState(id: 1, phase: .finished, revision: 6), messageID: 2), at: 0.1)
    check(finishEffects.contains(where: {
        if case .localDisableAndAbort(reviewMember, .hostAborted) = $0 { return true }; return false
    }) && finishEffects.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }), "P2 second review non-abort finished state emits local disable and clear Ready")
    let revived = reviewReceive(&finished,
        reviewStateMessage(reviewMatchState(id: 1, phase: .auto, revision: 7), kind: .phase, messageID: 3), at: 0.2)
    check(!reviewAccepted(revived) && finished.localSnapshot.participatingMatchID == nil,
          "P2 second review a finished match cannot restart under a newer revision")

    var removed = reviewAggregator()
    _ = reviewReceive(&removed, reviewStateMessage(reviewMatchState(id: 1, phase: .auto, revision: 5),
                                                   kind: .matchStart, messageID: 1), at: 0)
    let removal = reviewMatchState(id: 1, phase: .auto, revision: 6, participants: [.host])
    let removalEffects = reviewReceive(&removed, reviewStateMessage(removal, kind: .phase, messageID: 2), at: 0.1)
    check(reviewHasLocalAbort(removalEffects) && removed.localSnapshot.participatingMatchID == nil,
          "P2 second review authoritative participant removal emits local abort")
    let readded = reviewMatchState(id: 1, phase: .auto, revision: 7)
    let readdEffects = reviewReceive(&removed, reviewStateMessage(readded, kind: .phase, messageID: 3), at: 0.2)
    check(!reviewAccepted(readdEffects) && removed.localSnapshot.participatingMatchID == nil,
          "P2 second review a removed participant cannot be added back into the same match")
}

func matchRoomMultilinkMatchSequenceReviewTests() {
    var member = reviewAggregator()
    for (index, id) in [1, 2].enumerated() {
        let revision = UInt64(10 + index * 2)
        _ = reviewReceive(&member, reviewStateMessage(reviewMatchState(id: UInt32(id), phase: .auto,
                                                                         revision: revision),
                                                       kind: .matchStart, messageID: UInt64(index * 2 + 1)), at: 0)
        _ = reviewReceive(&member, reviewStateMessage(reviewMatchState(id: UInt32(id), phase: .finished,
                                                                         revision: revision + 1),
                                                       kind: .abort, messageID: UInt64(index * 2 + 2)), at: 0.1)
    }
    let old = reviewMatchState(id: 1, phase: .auto, revision: 20)
    let oldEffects = reviewReceive(&member, reviewStateMessage(old, kind: .phase, messageID: 5), at: 0.2)
    check(!reviewAccepted(oldEffects) && member.localSnapshot.participatingMatchID == nil,
          "P2 second review a later match cannot make an earlier match valid again")

    var phase = reviewAggregator()
    _ = reviewReceive(&phase, reviewStateMessage(reviewMatchState(id: 2, phase: .teleop, revision: 10),
                                                 kind: .phase, messageID: 1), at: 0)
    let regressed = reviewMatchState(id: 2, phase: .countdown, revision: 11)
    let phaseEffects = reviewReceive(&phase, reviewStateMessage(regressed, kind: .countdown, messageID: 2), at: 0.1)
    check(phaseEffects.contains(where: {
        if case .localDisableAndAbort(reviewMember, .inconsistentState) = $0 { return true }; return false
    }) && phase.localSnapshot.participatingMatchID == nil,
          "P2 second review phase regression fails closed and aborts local participation")

    var added = reviewAggregator()
    _ = reviewReceive(&added, reviewStateMessage(reviewMatchState(id: 2, phase: .auto, revision: 10,
                                                                    participants: [.host]),
                                                 kind: .matchStart, messageID: 1), at: 0)
    let addition = reviewMatchState(id: 2, phase: .auto, revision: 11)
    let additionEffects = reviewReceive(&added, reviewStateMessage(addition, kind: .phase, messageID: 2), at: 0.1)
    check(additionEffects.contains(where: {
        if case .localDisableAndAbort(reviewMember, .inconsistentState) = $0 { return true }; return false
    }) && added.localSnapshot.participatingMatchID == nil,
          "P2 second review participants cannot be added during an active match")
}

func matchRoomMultilinkAttachmentWindowReviewTests() {
    var member = reviewAggregator(peerAttachment: 5, dedupWindow: 2)
    _ = reviewReceive(&member, reviewLog(attachment: 5, messageID: 50, text: "old high"), at: 0)
    _ = reviewReceive(&member, reviewStateMessage(reviewState(revision: 5), attachment: 5, messageID: 51), at: 0)
    let accept = reviewJoinAccept(hostAttachment: 6, memberAttachment: 2,
                                  state: reviewState(revision: 6), messageID: 1)
    _ = member.prepareRejoin(attachmentID: 2)
    let acceptLink = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(acceptLink, at: 0.05)
    let effects = reviewReceive(&member, accept, on: acceptLink, at: 0.1)
    check(reviewAccepted(effects) && member.peerSnapshot(for: .host)?.attachmentID == 6
          && member.localAttachmentID == 2,
          "P2 second review a new sender attachment starts its message window at one")
}

func matchRoomMultilinkIncidentReplayReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember, maxFrames: 4)
    for sequence in 1...5 {
        let incident = reviewIncident(origin: reviewMember, sequence: UInt64(sequence))
        let received = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(incident)),
                                    on: reviewLink(member: reviewMember), at: TimeInterval(sequence) / 100)
        for outbound in reviewOutbounds(received) { host.completeOutbound(outbound.id, at: 0.1) }
    }
    let first = host.incidentReplayBatch(to: reviewMember, after: nil, at: 1)
    check(first.remaining == 1 && first.cursor?.incidentSequence == 4
          && reviewOutbounds(first.effects).count == 12
          && !first.effects.contains(where: {
              if case .linkDown = $0 { return true }; return false
          }) && host.availableLinks(for: reviewMember).count == 3,
          "P2 second review incident replay stops at capacity without dropping links or queued events")
    for outbound in reviewOutbounds(first.effects) { host.completeOutbound(outbound.id, at: 1.1) }
    let second = host.incidentReplayBatch(to: reviewMember, after: first.cursor, at: 1.2)
    let lastFrames = Set(reviewOutbounds(second.effects).map(\.encoded))
    let lastExpected = try! MatchRoomMultilinkCodec.encode(
        .emergency(reviewIncident(origin: reviewMember, sequence: 5)))
    check(!second.isComplete && second.remaining == 0 && second.cursor?.incidentSequence == 5
          && reviewOutbounds(second.effects).count == 3 && lastFrames == [lastExpected],
          "P2 second review the next batch resumes after the exact cursor and drains all links")
    for outbound in reviewOutbounds(second.effects) { host.completeOutbound(outbound.id, at: 1.3) }
    check(host.incidentReplayBatch(to: reviewMember, after: second.cursor, at: 1.3).isComplete,
          "P2 third review replay is complete only after every outbound completes")

    var invalidOrigin = reviewAggregator(local: reviewOtherMember)
    let invalid = reviewIncident(origin: reviewOtherMember, sequence: 0)
    _ = invalidOrigin.send(.emergency(invalid), to: .host, at: 0)
    let invalidReplay = invalidOrigin.incidentReplayBatch(to: .host, after: nil, at: 0.1)
    check(invalidReplay.isComplete && invalidReplay.effects.isEmpty,
          "P2 second review malformed local incidents never enter replay history")
}

func matchRoomMultilinkOutboundIdentityReviewTests() {
    var member = reviewAggregator()
    var host = reviewAggregator(local: .host, peer: reviewMember)
    guard let log = member.makeMessage(.log, body: .data(Data("first".utf8))) else {
        check(false, "P2 second review outbound factory creates a log")
        return
    }
    let logEffects = member.send(.ordinary(log), to: .host, at: 0)
    guard let logBytes = reviewOutbounds(logEffects).first?.encoded else {
        check(false, "P2 second review outbound log has bytes")
        return
    }
    check(reviewAccepted(host.receive(logBytes, on: reviewLink(member: reviewMember), at: 0)),
          "P2 second review factory log reaches the host")
    guard let heartbeat = member.makeHeartbeat(at: 0.1) else {
        check(false, "P2 second review outbound factory creates a heartbeat")
        return
    }
    check(heartbeat.key.messageID == log.key.messageID + 1,
          "P2 second review heartbeat and ordinary messages share one outgoing sequence")
    let heartbeatEffects = member.send(.ordinary(heartbeat), to: .host, at: 0.1)
    guard let heartbeatBytes = reviewOutbounds(heartbeatEffects).first?.encoded else {
        check(false, "P2 second review outbound heartbeat has bytes")
        return
    }
    let hostHeartbeat = host.receive(heartbeatBytes, on: reviewLink(member: reviewMember), at: 0.1)
    check(!reviewHasLocalAbort(hostHeartbeat)
          && host.peerSnapshot(for: reviewMember)?.presence != .protocolConflict,
          "P2 second review sequential ordinary and heartbeat IDs do not self-conflict")
    var changed = log
    changed.body = .data(Data("changed".utf8))
    check(member.send(.ordinary(changed), to: .host, at: 0.2).contains(where: {
        if case .rejected("messageIDReused") = $0 { return true }; return false
    }), "P2 second review local reuse of an assigned key with different payload is rejected")
}

func matchRoomMultilinkRejoinRequestReviewTests() {
    var member = reviewAggregator(peerAttachment: 5)
    let match = reviewMatchState(id: 1, phase: .auto, revision: 5)
    _ = reviewReceive(&member, reviewStateMessage(match, kind: .matchStart,
                                                  attachment: 5, messageID: 50), at: 0)
    let prepared = member.prepareRejoin(attachmentID: 3)
    check(prepared.contains(where: {
        if case .localDisableAndAbort(reviewMember, .reconnected) = $0 { return true }; return false
    }) && member.localAttachmentID == 1 && member.localSnapshot.participatingMatchID == nil,
          "P2 second review prepareRejoin aborts locally before advancing the confirmed attachment")
    guard let request = member.makeRejoin(roomCode: MatchRoomCode("000123")!, displayName: "Member") else {
        check(false, "P2 second review pending rejoin creates a request")
        return
    }
    check(request.key.attachmentID == 3 && request.key.messageID == 1,
          "P2 second review rejoin uses the requested attachment and its first message ID")
    check(member.send(.ordinary(request), to: .host, at: 0.1).contains(where: {
        if case .rejected("rejoinLink") = $0 { return true }; return false
    }), "P2 second review rejoin cannot send before a pending path is registered")
    check(!member.registerLink(reviewLink(.wifi), at: 0.12),
          "P2 second review an old link instance cannot join the pending set")
    let wrongPath = reviewJoinAccept(hostAttachment: 6, memberAttachment: 3,
                                     state: reviewState(revision: 6), messageID: 1)
    check(reviewReceive(&member, wrongPath, on: reviewLink(.bluetooth), at: 0.15).contains(where: {
        if case .rejected("rejoinLink") = $0 { return true }; return false
    }) && member.localAttachmentID == 1,
          "P2 second review an old-session link cannot confirm the pending rejoin")
    let pendingLink = reviewLink(.wifi, instance: 2)
    _ = member.registerLink(pendingLink, at: 0.16)
    check(!reviewOutbounds(member.send(.ordinary(request), to: .host, at: 0.17)).isEmpty,
          "P2 second review pending rejoin uses the newly registered attachment path")
    let delayed = reviewJoinAccept(hostAttachment: 6, memberAttachment: 2,
                                   state: reviewState(revision: 6), messageID: 1)
    check(!reviewAccepted(reviewReceive(&member, delayed, at: 0.2))
          && member.localAttachmentID == 1,
          "P2 second review a delayed confirmation for an unrequested attachment is rejected")
    let oldState = reviewJoinAccept(hostAttachment: 6, memberAttachment: 3,
                                    state: reviewState(revision: 4), messageID: 1)
    check(!reviewAccepted(reviewReceive(&member, oldState, at: 0.25)),
          "P2 second review JoinAccept cannot roll back authoritative revision")
    let accept = reviewJoinAccept(hostAttachment: 6, memberAttachment: 3,
                                  state: reviewState(revision: 6), messageID: 1)
    check(reviewAccepted(reviewReceive(&member, accept, on: pendingLink, at: 0.3))
          && member.localAttachmentID == 3 && member.peerSnapshot(for: .host)?.attachmentID == 6,
          "P2 second review the exact pending confirmation completes rejoin")
    guard let ordinary = member.makeMessage(.log, body: .data(Data("after".utf8))),
          let heartbeat = member.makeHeartbeat(at: 0.4), case .heartbeat(let pulse) = heartbeat.body else {
        check(false, "P2 second review rejoined outbound factories")
        return
    }
    check(ordinary.key.attachmentID == 3 && ordinary.key.messageID == 2
          && heartbeat.key.attachmentID == 3 && pulse.sequence == 1,
          "P2 second review confirmed rejoin synchronizes ordinary IDs and resets heartbeat sequence")
}

func matchRoomMultilinkHostConfirmReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember, localAttachment: 4)
    let link = reviewLink(.wifi, member: reviewMember, instance: 2)
    _ = host.updateAuthoritativeState(reviewState(ready: true, revision: 6), at: 0)
    check(host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                 attachmentID: 2, links: [link], at: 0),
          "P2 second review host pending fixture registers rejoin")
    _ = host.registerLink(link, at: 0.1)
    let dirty = host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                  attachmentID: 2, only: [link], at: 1)
    check(dirty.contains(where: {
        if case .rejected("joinAcceptState") = $0 { return true }; return false
    }) && reviewOutbounds(dirty).isEmpty && host.peerSnapshot(for: reviewMember)?.attachmentID == 1,
          "P2 second review host cannot confirm rejoin while the member remains Ready")
    let lobby = reviewState(revision: 7)
    _ = host.updateAuthoritativeState(lobby, at: 1)
    let confirmed = host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                      attachmentID: 2, only: [link], at: 1.1)
    let outbounds = reviewOutbounds(confirmed)
    check(outbounds.map(\.link) == [link]
          && host.peerSnapshot(for: reviewMember)?.attachmentID == 2
          && host.peerSnapshot(for: reviewMember)?.presence == .online,
          "P2 second review queued confirmation activates only the pending path and rejoined peer")
    guard let encoded = outbounds.first?.encoded,
          case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(encoded),
          case .joinAccept(let accept) = message.body else {
        check(false, "P2 second review host emits a real JoinAccept")
        return
    }
    check(message.key.attachmentID == 4 && accept.attachmentID == 2
          && accept.state == lobby && accept.membershipID == reviewMembership(reviewMember),
          "P2 second review host confirmation separates envelope and member attachments")
}

func matchRoomMultilinkConflictIsolationReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 0)
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = host.registerLink(reviewLink(kind, member: reviewOtherMember), at: 0)
    }
    var match = reviewMatchState(id: 1, phase: .auto, revision: 8,
                                 participants: [.host, reviewMember, reviewOtherMember])
    match.assignments[2].station = .blue1
    match = match.sealed()!
    _ = host.updateAuthoritativeState(match, at: 0)
    guard let start = host.makeStateMessage(.matchStart) else {
        check(false, "P2 second review conflict fixture creates matchStart")
        return
    }
    let healthyStart = host.send(.ordinary(start), to: reviewOtherMember, at: 0)
    var healthy = reviewAggregator(local: reviewOtherMember)
    guard let startBytes = reviewOutbounds(healthyStart).first?.encoded else {
        check(false, "P2 second review conflict fixture sends matchStart")
        return
    }
    _ = healthy.receive(startBytes, on: reviewLink(), at: 0)
    check(healthy.localSnapshot.participatingMatchID?.rawValue == 1,
          "P2 third review conflict fixture includes the healthy member in the match")

    _ = reviewReceive(&host, reviewLog(sender: reviewMember, messageID: 1, text: "first"),
                      on: reviewLink(member: reviewMember), at: 0.1)
    let conflict = reviewReceive(&host, reviewLog(sender: reviewMember, messageID: 1, text: "changed"),
                                 on: reviewLink(.wifi, member: reviewMember), at: 0.2)
    check(conflict.contains(where: {
        if case .clearReady(reviewMember) = $0 { return true }; return false
    }) && conflict.contains(where: {
        if case .peerOffline(reviewMember, .messageConflict) = $0 { return true }; return false
    }), "P2 second review host conflict clears and isolates the offending member")
    check(host.availableLinks(for: reviewMember).isEmpty
          && host.pathSnapshots(for: reviewMember).allSatisfy { $0.state == .protocolConflict },
          "P2 second review conflict paths become unavailable and retain protocolConflict snapshots")
    let hostLog = reviewLog(messageID: host.nextOutgoingMessageID, text: "host")
    check(host.send(.ordinary(hostLog), to: reviewMember, at: 0.3).contains(where: {
        if case .rejected("roomTerminated") = $0 { return true }; return false
    }), "P2 second review ordinary sends cannot use an invalidated peer")
    check(host.confirmedState?.phase == .finished && host.confirmedState?.revision == 9,
          "P2 second review host conflict advances authoritative state to finished")
    check(host.makeHeartbeat(to: reviewOtherMember, at: 0.4) == nil
          && host.terminatedReason == .messageConflict && host.localSnapshot.lastStateAt == 0.2,
          "P2 third review protocol conflict terminates the room instead of half-recovering")
    let abortFrames = reviewOutbounds(conflict, member: reviewOtherMember)
    check(!abortFrames.isEmpty, "P2 second review conflict broadcasts authoritative abort to healthy members")
    check((abortFrames.allSatisfy { frame in
        host.pathSnapshots(for: reviewOtherMember).contains(where: {
            $0.link == frame.link && $0.queuedFrames > 0
        })
    }), "P2 fourth review terminal abort remains queued for real transport completion")
    let conflictLifecycle = host.poll(at: 0.25)
    let offenderDowns = conflictLifecycle.compactMap { effect -> MatchRoomMultilinkPath.LinkID? in
        if case .linkDown(let id, _) = effect, id.memberID == reviewMember { return id }
        return nil
    }
    check(offenderDowns.count == 3 && Set(offenderDowns).count == 3,
          "P2 fifth review each conflicting LinkID reports at most one down transition")
    check(!host.poll(at: 0.3).contains(where: {
        if case .linkDown(let id, _) = $0, id.memberID == reviewOtherMember { return true }
        return false
    }), "P2 fifth review terminal links stay drainable until their final outbound completes")
    var abortApplications = 0
    for frame in abortFrames {
        let effects = healthy.receive(frame.encoded, on: reviewLink(frame.link.kind), at: 0.4)
        if effects.contains(where: {
            if case .localDisableAndAbort(reviewOtherMember, .hostAborted) = $0 { return true }; return false
        }) { abortApplications += 1 }
        host.completeOutbound(frame.id, at: 0.4)
    }
    check(abortApplications == 1 && healthy.localSnapshot.participatingMatchID == nil,
          "P2 second review healthy member leaves the aborted match")
    check(healthy.terminatedReason == .inconsistentState,
          "P2 fourth review authoritative terminal rejection retires the member room object")
    let drained = host.poll(at: 0.4)
    check(drained.filter {
        if case .linkDown(let id, _) = $0, id.memberID == reviewOtherMember { return true }
        return false
    }.count == 3 && host.pathSnapshots(for: reviewOtherMember).allSatisfy { $0.queuedFrames == 0 },
          "P2 fifth review terminal links emit linkDown only after the final completion")
    var lobby = reviewState(revision: 10)
    lobby = lobby.settingReady(true, for: .host)!
    check(!host.updateAuthoritativeState(lobby, at: 0.5)
          && !host.localSnapshot.isReady && host.localSnapshot.presence == .protocolConflict
          && host.availableLinks(for: reviewOtherMember).isEmpty,
          "P2 second review terminated room rejects state rewrite and healthy path recovery")
}

func matchRoomMultilinkPeerEvidenceReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(reviewState(revision: 7), at: 0)
    _ = host.updateAuthoritativeState(reviewState(revision: 8), at: 1)
    check(host.peerSnapshot(for: reviewMember)?.lastStateAt == 0
          && host.peerSnapshot(for: reviewMember)?.revision == 0,
          "P2 second review local host writes do not count as peer state acknowledgement")
    check(host.poll(at: 0.5).contains(where: {
        if case .peerOffline(reviewMember, .stateUnconfirmed) = $0 { return true }; return false
    }), "P2 second review repeated local state writes cannot suppress state confirmation timeout")

    var member = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0)
    _ = member.makeHeartbeat(at: 0.1)
    let mismatch = reviewHeartbeat(sequence: 1, echoAttachment: 1, echoSequence: 1,
                                   revision: 0, fingerprint: 0, messageID: 3)
    _ = reviewReceive(&member, mismatch, at: 0.2)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .snapshot, messageID: 4), at: 0.3)
    check(member.peerSnapshot(for: .host)?.presence == .unknown
          && member.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.2
          && member.peerSnapshot(for: .host)?.lastStateAt == 0.3,
          "P2 second review ordinary state does not clear unknown presence or fabricate freshness")
    _ = member.makeHeartbeat(at: 0.35)
    let consistent = reviewHeartbeat(sequence: 2, echoAttachment: 1, echoSequence: 2,
                                     revision: ready.revision, fingerprint: ready.fingerprint, messageID: 6)
    _ = reviewReceive(&member, consistent, at: 0.4)
    check(member.peerSnapshot(for: .host)?.presence == .online,
          "P2 second review only fresh consistent heartbeat restores online presence")
}

func matchRoomMultilinkLinkLifecycleReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    let old = reviewLink(.ethernet, member: reviewMember, instance: 1)
    let next = reviewLink(.ethernet, member: reviewMember, instance: 2)
    _ = host.removePeer(memberID: reviewMember)
    _ = host.addPeer(memberID: reviewMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 1)
    check(!host.registerLink(old, at: 1) && host.registerLink(next, at: 1),
          "P2 second review a new membership cannot reuse the old link generation")
    host.removeLink(old, at: 1.1)
    check(host.availableLinks(for: reviewMember) == [next],
          "P2 second review a delayed close from the old generation cannot down the new link")

    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 1, maxBytes: 4_096, maxAge: 2))
    _ = registry.register(old, at: 0)
    check(registry.snapshot(for: reviewMember).first?.lastPacketAt == nil,
          "P2 second review registration time is not receive evidence")
    registry.notePacket(on: old, at: 0.1)
    registry.remove(old, at: 0.2)
    registry.notePacket(on: old, at: 0.3)
    check(registry.snapshot(for: reviewMember).first?.lastPacketAt == 0.1,
          "P2 second review down paths cannot update packet diagnostics")

    var ordered = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 1, maxBytes: 4_096, maxAge: 2))
    for member in [reviewMember, reviewOtherMember] {
        let link = reviewLink(.ethernet, member: member)
        _ = ordered.register(link, at: 0)
        let command = reviewMessage(sender: member, kind: .ready, body: .readyRequest(true), messageID: 1)
        _ = ordered.send(.ordinary(command), to: member, at: 0)
    }
    let stalled = ordered.poll(at: 3)
    let stalledLinks = stalled.compactMap { effect -> MatchRoomMultilinkPath.LinkID? in
        if case .linkDown(let id, _) = effect { return id }
        return nil
    }
    check(stalledLinks == [reviewLink(.ethernet, member: reviewMember),
                           reviewLink(.ethernet, member: reviewOtherMember)],
          "P2 second review simultaneous member queue failures have deterministic full-key ordering")
}

func matchRoomMultilinkHandshakeBoundaryReviewTests() {
    var member = reviewAggregator()
    let join = ReviewMSRM.Join(roomCode: MatchRoomCode("000123")!, displayName: "Member",
                               capabilities: .all, membershipID: reviewMembership(reviewMember), attachmentID: 1)
    let key = ReviewMSRM.MessageKey(roomID: reviewRoom, senderID: MatchRoomMemberID(rawValue: 0),
                                    membershipID: reviewMembership(reviewMember), attachmentID: 1, messageID: 1)
    let message = ReviewMSRM.Message(direction: .memberToHost, key: key, kind: .join,
                                     revision: 0, stateFingerprint: 0, body: .join(join))
    let bytes = try! MatchRoomMultilinkCodec.encode(.ordinary(message))
    check(member.receive(bytes, on: reviewLink(), at: 0).contains(where: {
        if case .rejected("handshakeBoundary") = $0 { return true }; return false
    }), "P2 second review misplaced handshake traffic has an explicit boundary reason")
}

func matchRoomMultilinkFailedRejoinReviewTests() {
    var member = reviewAggregator(peerAttachment: 1)
    _ = member.poll(at: 0.9)
    _ = member.prepareRejoin(attachmentID: 2)
    let link = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(link, at: 1)
    guard let request = member.makeRejoin(roomCode: MatchRoomCode("000123")!, displayName: "Member") else {
        check(false, "P2 third review invalidated member creates rejoin")
        return
    }
    let sent = member.send(.ordinary(request), to: .host, at: 1.1)
    check(reviewOutbounds(sent).map(\.link) == [link],
          "P2 third review invalidated member can actually send rejoin on the pending path")

    let rejection = ReviewMSRM.Rejection(targetMemberID: reviewMember,
                                         targetMembershipID: reviewMembership(reviewMember),
                                         targetAttachmentID: 2, requestMessageID: request.key.messageID,
                                         requestKind: .rejoin, reason: .forbidden)
    let response = reviewMessage(kind: .rejected, body: .rejection(rejection), messageID: 100)
    let rejected = reviewReceive(&member, response, on: link, at: 1.2)
    check(reviewAccepted(rejected), "P2 third review authoritative rejoin rejection is an accepted response: \(rejected)")
    _ = member.prepareRejoin(attachmentID: 3)
    member.cancelRejoin()
    check(member.send(.ordinary(request), to: .host, at: 1.3).contains(where: {
        if case .rejected = $0 { return true }; return false
    }), "P2 third review cancelled rejoin cannot reuse the old pending request")
    let retry = member.prepareRejoin(attachmentID: 4)
    check(!retry.contains(where: {
        if case .rejected("rejoinAttachment") = $0 { return true }; return false
    }), "P2 third review cancellation allows a higher fresh attachment")
}

private func reviewDeliver(_ message: ReviewMSRM.Message,
                           from host: inout MatchRoomMultilinkAggregator,
                           to member: inout MatchRoomMultilinkAggregator,
                           at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
    let outbounds = host.send(.ordinary(message), to: member.localMemberID, at: now)
    guard let bytes = reviewOutbounds(outbounds).first?.encoded else {
        check(false, "P2 third review host delivery has real bytes")
        return []
    }
    return member.receive(bytes, on: reviewLink(), at: now)
}

func matchRoomMultilinkNextMatchReadyReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    var member = reviewAggregator()
    _ = host.updateAuthoritativeState(reviewState(ready: true, revision: 7), at: 0)
    guard let ready = host.makeStateMessage(.ready) else { check(false, "P2 third review ready fixture"); return }
    _ = reviewDeliver(ready, from: &host, to: &member, at: 0)
    _ = host.updateAuthoritativeState(reviewMatchState(id: 1, phase: .auto, revision: 8), at: 0)
    guard let start = host.makeStateMessage(.matchStart) else { check(false, "P2 third review start fixture"); return }
    _ = reviewDeliver(start, from: &host, to: &member, at: 0.1)
    _ = host.updateAuthoritativeState(reviewMatchState(id: 1, phase: .finished, revision: 9), at: 0.1)
    guard let abort = host.makeStateMessage(.abort) else { check(false, "P2 third review abort fixture"); return }
    _ = reviewDeliver(abort, from: &host, to: &member, at: 0.2)
    _ = host.updateAuthoritativeState(reviewState(revision: 10), at: 0.2)
    guard let lobby = host.makeStateMessage(.snapshot) else { check(false, "P2 third review lobby fixture"); return }
    _ = reviewDeliver(lobby, from: &host, to: &member, at: 0.3)
    _ = host.updateAuthoritativeState(reviewState(ready: true, revision: 11), at: 0.3)
    guard let readyAgain = host.makeStateMessage(.ready) else { check(false, "P2 third review ready-again fixture"); return }
    _ = reviewDeliver(readyAgain, from: &host, to: &member, at: 0.4)
    check(!member.localSnapshot.isReady,
          "P2 third review returning to lobby cannot restore Ready without a local explicit action")
    check(member.acknowledgeLocalReady() && member.localSnapshot.isReady,
          "P2 third review an assigned online member can explicitly acknowledge Ready after abort")
    _ = host.updateAuthoritativeState(reviewMatchState(id: 2, phase: .auto, revision: 12), at: 0.4)
    guard let second = host.makeStateMessage(.matchStart) else { check(false, "P2 third review second match fixture"); return }
    _ = reviewDeliver(second, from: &host, to: &member, at: 0.5)
    check(member.localSnapshot.participatingMatchID?.rawValue == 2,
          "P2 third review ordinary host abort does not block the next explicitly prepared match")
}

func matchRoomMultilinkOutboundScopeReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 0)
    _ = host.registerLink(reviewLink(member: reviewOtherMember), at: 0)
    guard let heartbeat = host.makeHeartbeat(to: reviewMember, at: 0.1) else {
        check(false, "P2 third review scoped heartbeat fixture")
        return
    }
    check(host.send(.ordinary(heartbeat), to: reviewOtherMember, at: 0.1).contains(where: {
        if case .rejected("heartbeatTarget") = $0 { return true }; return false
    }), "P2 third review heartbeat cannot be replayed to another member")
    let pulse = ReviewMSRM.Heartbeat(attachmentID: 1, sequence: 999, echoAttachmentID: nil,
                                     echoSequence: nil, revision: 0, stateFingerprint: 0)
    let manualHeartbeat = reviewMessage(kind: .heartbeat, body: .heartbeat(pulse),
                                        messageID: host.nextOutgoingMessageID)
    check(host.send(.ordinary(manualHeartbeat), to: reviewMember, at: 0.2).contains(where: {
        if case .rejected("messageFactoryRequired") = $0 { return true }; return false
    }), "P2 third review hand-built heartbeat cannot bypass the ledger")
    let accept = reviewJoinAccept(hostAttachment: 1, memberAttachment: 2,
                                  state: reviewState(revision: 6), messageID: host.nextOutgoingMessageID)
    check(host.send(.ordinary(accept), to: reviewMember, at: 0.2).contains(where: {
        if case .rejected("messageFactoryRequired") = $0 { return true }; return false
    }) && host.peerSnapshot(for: reviewMember)?.attachmentID == 1,
          "P2 third review hand-built JoinAccept cannot bypass acceptRejoin")

    var failed = reviewAggregator()
    _ = failed.poll(at: 0.9)
    check(failed.makeHeartbeat(at: 1) == nil
          && failed.makeMessage(.log, body: .data(Data("blocked".utf8))) == nil,
          "P2 third review invalidated sessions do not consume new ordinary or heartbeat IDs")
}

func matchRoomMultilinkEmergencyDedupReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    let incident = reviewIncident(origin: reviewMember)
    let bytes = try! MatchRoomMultilinkCodec.encode(.emergency(incident))
    let first = host.receive(bytes, on: reviewLink(.ethernet, member: reviewMember), at: 0.1)
    let second = host.receive(bytes, on: reviewLink(.wifi, member: reviewMember), at: 0.2)
    let third = host.receive(bytes, on: reviewLink(.bluetooth, member: reviewMember), at: 0.3)
    check(reviewOutbounds(first).count == 3 && reviewOutbounds(second).isEmpty
          && reviewOutbounds(third).isEmpty && aggCountIncidentsForReview(first + second + third) == 1
          && host.availableLinks(for: reviewMember).count == 3,
          "P2 third review normal three-link replicas do not amplify emergency relay or queues")
}

func matchRoomMultilinkReadyEvidenceReviewTests() {
    var member = reviewAggregator()
    let ready = reviewState(ready: true, revision: 4)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .ready, messageID: 1), at: 0)
    _ = member.makeHeartbeat(at: 0.1)
    let mismatch = reviewHeartbeat(sequence: 1, echoAttachment: 1, echoSequence: 1,
                                   revision: 0, fingerprint: 0, messageID: 3)
    _ = reviewReceive(&member, mismatch, at: 0.2)
    _ = reviewReceive(&member, reviewStateMessage(ready, kind: .snapshot, messageID: 4), at: 0.3)
    check(!member.localSnapshot.isReady && !member.acknowledgeLocalReady(),
          "P2 third review stale snapshots cannot undo mismatch clear Ready or acknowledge it")
    _ = member.makeHeartbeat(at: 0.35)
    let consistent = reviewHeartbeat(sequence: 2, echoAttachment: 1, echoSequence: 2,
                                     revision: ready.revision, fingerprint: ready.fingerprint, messageID: 6)
    _ = reviewReceive(&member, consistent, at: 0.4)
    check(!member.localSnapshot.isReady && member.acknowledgeLocalReady()
          && member.localSnapshot.isReady,
          "P2 third review consistent heartbeat restores evidence but Ready needs explicit acknowledgement")

    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(ready, at: 0)
    _ = host.makeHeartbeat(to: reviewMember, at: 0.1)
    let memberMismatch = reviewHeartbeat(sender: reviewMember, sequence: 1,
                                         echoAttachment: 1, echoSequence: 1,
                                         revision: 0, fingerprint: 0, messageID: 1)
    _ = reviewReceive(&host, memberMismatch, on: reviewLink(member: reviewMember), at: 0.2)
    _ = host.makeHeartbeat(to: reviewMember, at: 0.3)
    let memberConsistent = reviewHeartbeat(sender: reviewMember, sequence: 2,
                                           echoAttachment: 1, echoSequence: 2,
                                           revision: ready.revision, fingerprint: ready.fingerprint, messageID: 2)
    _ = reviewReceive(&host, memberConsistent, on: reviewLink(member: reviewMember), at: 0.4)
    check(host.peerSnapshot(for: reviewMember)?.presence == .online
          && host.peerSnapshot(for: reviewMember)?.isReady == true,
          "P2 third review host restores presence before applying the authoritative Ready view")
}

func matchRoomMultilinkTimingAdmissionReviewTests() {
    check(!MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                                peerTimeout: 0.8, stateConfirmationTimeout: 0.05).isValid
          && !MatchRoomMultilinkAggregator.Timings(heartbeatInterval: 0.1, proofLifetime: 0.3,
                                                   peerTimeout: 0.8, stateConfirmationTimeout: 0.1).isValid,
          "P2 third review simulation parameters require state confirmation to exceed heartbeat interval")
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(reviewMatchState(id: 1, phase: .auto, revision: 6), at: 0)
    _ = host.removePeer(memberID: reviewMember)
    check(!host.addPeer(memberID: reviewMember, membershipID: reviewMembership(reviewOtherMember),
                        attachmentID: 1, at: 1),
          "P2 third review initial admission cannot inherit Ready or participant membership")
}

func matchRoomMultilinkPollOrderReviewTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 1, maxBytes: 4_096, maxAge: 2))
    let ethernet = reviewLink(.ethernet, member: reviewMember)
    _ = registry.register(ethernet, at: 0)
    _ = registry.register(reviewLink(.bluetooth, member: reviewMember, instance: 1), at: 0)
    _ = registry.register(reviewLink(.bluetooth, member: reviewMember, instance: 2), at: 0.1)
    let command = reviewMessage(sender: reviewMember, kind: .ready, body: .readyRequest(true), messageID: 1)
    _ = registry.send(.ordinary(command), to: reviewMember, at: 0)
    let effects = registry.poll(at: 3)
    let links = effects.compactMap { effect -> MatchRoomMultilinkPath.LinkID? in
        if case .linkDown(let id, _) = effect { return id }
        return nil
    }
    check(links.first == ethernet && links.last?.kind == .bluetooth,
          "P2 third review pending and stalled lifecycle effects share one full-key ordering")
}

func matchRoomMultilinkConfirmAdmissionReviewTests() {
    var member = reviewAggregator()
    _ = member.prepareRejoin(attachmentID: 2)
    let newLink = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(newLink, at: 0)
    let accept = reviewJoinAccept(hostAttachment: 1, memberAttachment: 2,
                                  state: reviewState(revision: 6), messageID: 1)
    let oldPath = reviewReceive(&member, accept, on: reviewLink(.wifi), at: 0.1)
    check(oldPath.contains(where: {
        if case .rejected("rejoinLink") = $0 { return true }; return false
    }), "P2 third review old-path confirmation is rejected before deduplication")
    check(reviewAccepted(reviewReceive(&member, accept, on: newLink, at: 0.2)),
          "P2 third review the same confirmation remains valid on the pending path")

    var early = reviewAggregator()
    let premature = reviewReceive(&early, accept, on: reviewLink(.wifi), at: 0)
    check(!reviewAccepted(premature), "P2 third review unsolicited confirmation is rejected")
    _ = early.prepareRejoin(attachmentID: 2)
    let retryLink = reviewLink(.ethernet, instance: 2)
    _ = early.registerLink(retryLink, at: 0.1)
    check(reviewAccepted(reviewReceive(&early, accept, on: retryLink, at: 0.2)),
          "P2 third review rejected timing does not poison the later valid confirmation")
}

func matchRoomMultilinkRejoinSnapshotReviewTests() {
    var member = reviewAggregator()
    _ = reviewReceive(&member, reviewStateMessage(reviewMatchState(id: 1, phase: .auto, revision: 5),
                                                  kind: .matchStart, messageID: 50), at: 0)
    _ = member.prepareRejoin(attachmentID: 2)
    let link = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(link, at: 0.1)
    let nextMatch = reviewMatchState(id: 2, phase: .auto, revision: 6, participants: [.host])
    let accept = reviewJoinAccept(hostAttachment: 1, memberAttachment: 2,
                                  state: nextMatch, messageID: 51)
    check(reviewAccepted(reviewReceive(&member, accept, on: link, at: 0.2))
          && member.confirmedState?.matchID?.rawValue == 2
          && member.localSnapshot.participatingMatchID == nil,
          "P2 third review reconnect adopts a full newer authoritative snapshot")

    var initial = reviewAggregator(peerAttachment: 1)
    let initialState = reviewState(revision: 1)
    let initialAccept = reviewJoinAccept(hostAttachment: 2, memberAttachment: 1,
                                         state: initialState, messageID: 1)
    _ = reviewReceive(&initial, initialAccept, at: 0)
    _ = initial.makeHeartbeat(at: 0.1)
    let proof = reviewHeartbeat(attachment: 2, sequence: 1, echoAttachment: 1, echoSequence: 1,
                                revision: initialState.revision, fingerprint: initialState.fingerprint,
                                messageID: 2)
    _ = reviewReceive(&initial, proof, at: 0.2)
    check(initial.peerSnapshot(for: .host)?.lastFreshPeerAt == 0.2,
          "P2 third review initial confirmation also advances the peer heartbeat attachment")

    var conflicting = reviewAggregator()
    _ = reviewReceive(&conflicting, reviewStateMessage(reviewState(revision: 5), messageID: 1), at: 0)
    _ = conflicting.prepareRejoin(attachmentID: 2)
    let conflictLink = reviewLink(.ethernet, instance: 2)
    _ = conflicting.registerLink(conflictLink, at: 0.1)
    let changed = reviewJoinAccept(hostAttachment: 1, memberAttachment: 2,
                                   state: reviewState(revision: 5, memberStation: .red3), messageID: 2)
    let effects = reviewReceive(&conflicting, changed, on: conflictLink, at: 0.2)
    check(effects.contains(where: {
        if case .localDisableAndAbort(reviewMember, .inconsistentState) = $0 { return true }; return false
    }) && conflicting.localSnapshot.presence == .protocolConflict,
          "P2 third review equal-revision different-content JoinAccept fails closed")
}

func matchRoomMultilinkHostPendingReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(reviewState(revision: 7), at: 0)
    let oldLink = reviewLink(.ethernet, member: reviewMember, instance: 1)
    let pendingLink = reviewLink(.wifi, member: reviewMember, instance: 2)
    check(!host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                  attachmentID: 2, links: [oldLink], at: 0),
          "P2 third review host pending set rejects an old instance")
    check(host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                 attachmentID: 2, links: [pendingLink], at: 0),
          "P2 third review host registers the requested attachment and new pending link")
    _ = host.registerLink(pendingLink, at: 0.1)
    let wrongAttachment = host.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 3, only: [pendingLink], at: 0.2)
    check(wrongAttachment.contains(where: {
        if case .rejected("rejoinAttachment") = $0 { return true }; return false
    }) && host.peerSnapshot(for: reviewMember)?.attachmentID == 1,
          "P2 third review host confirmation must match the registered request attachment")
    let wrongPath = host.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 2, only: [oldLink], at: 0.2)
    check(wrongPath.contains(where: {
        if case .rejected("rejoinLink") = $0 { return true }; return false
    }) && host.peerSnapshot(for: reviewMember)?.attachmentID == 1,
          "P2 third review host confirmation cannot commit through an old link")
    let confirmed = host.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 2, only: [pendingLink], at: 0.3)
    check(reviewOutbounds(confirmed).map(\.link) == [pendingLink]
          && host.peerSnapshot(for: reviewMember)?.attachmentID == 2
          && host.peerSnapshot(for: reviewMember)?.presence == .online,
          "P2 third review exact request and pending link complete host confirmation")
}

func matchRoomMultilinkIncidentCompletionReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    host.removeLink(reviewLink(.wifi, member: reviewMember), at: 0)
    host.removeLink(reviewLink(.bluetooth, member: reviewMember), at: 0)
    for sequence in 1...2 {
        let incident = reviewIncident(origin: reviewMember, sequence: UInt64(sequence))
        let received = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(incident)),
                                    on: reviewLink(member: reviewMember), at: 0)
        for outbound in reviewOutbounds(received) { host.completeOutbound(outbound.id, at: 0) }
    }
    let batch = host.incidentReplayBatch(to: reviewMember, after: nil, at: 0.1)
    check(batch.remaining == 0 && !batch.isComplete,
          "P2 third review enqueued incidents are not complete before real writes finish")
    guard let failedID = reviewOutbounds(batch.effects).first?.id else {
        check(false, "P2 third review incident completion fixture has an outbound")
        return
    }
    _ = host.failOutbound(failedID, at: 0.2, reason: "writeFailed")
    let stale = host.incidentReplayBatch(to: reviewMember, after: batch.cursor, at: 0.2)
    check(stale.effects.contains(where: {
        if case .rejected("incidentReplayRestart") = $0 { return true }; return false
    }) && !stale.isComplete,
          "P2 third review a discarded replay cursor cannot skip failed incidents")
    _ = host.registerLink(reviewLink(.ethernet, member: reviewMember, instance: 2), at: 0.2)
    let retry = host.incidentReplayBatch(to: reviewMember, after: nil, at: 0.3)
    check(retry.remaining == 0 && !retry.isComplete && reviewOutbounds(retry.effects).count == 2,
          "P2 third review restarting from nil replays the complete incident history")
    for outbound in reviewOutbounds(retry.effects) { host.completeOutbound(outbound.id, at: 0.4) }
    let completed = host.incidentReplayBatch(to: reviewMember, after: retry.cursor, at: 0.4)
    check(completed.isComplete && completed.effects.isEmpty,
          "P2 third review completion requires all replay outbounds to complete")
    let invalid = host.incidentReplayBatch(to: reviewMember, after: nil, at: .infinity)
    check(invalid.effects.contains(where: {
        if case .rejected("invalidTimestamp") = $0 { return true }; return false
    }), "P2 third review invalid replay time has a distinct rejection")
}

func matchRoomMultilinkReplayNewHistoryReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.addPeer(memberID: reviewOtherMember, membershipID: reviewMembership(reviewOtherMember),
                     attachmentID: 1, at: 0)
    _ = host.registerLink(reviewLink(member: reviewOtherMember), at: 0)
    let laterOrigin = reviewIncident(origin: reviewOtherMember)
    _ = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(laterOrigin)),
                     on: reviewLink(member: reviewOtherMember), at: 0)
    let batch = host.incidentReplayBatch(to: reviewOtherMember, after: nil, at: 0.1)
    let earlierOrigin = reviewIncident(origin: reviewMember)
    _ = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(earlierOrigin)),
                     on: reviewLink(member: reviewMember), at: 0.2)
    let stale = host.incidentReplayBatch(to: reviewOtherMember, after: batch.cursor, at: 0.2)
    check(stale.effects.contains(where: {
        if case .rejected("incidentReplayRestart") = $0 { return true }; return false
    }), "P2 third review new history before the old cursor invalidates that cursor")
    let full = host.incidentReplayBatch(to: reviewOtherMember, after: nil, at: 0.3)
    let origins = reviewOutbounds(full.effects).compactMap { outbound -> MatchRoomMemberID? in
        guard case .success(.emergency(let incident)) = MatchRoomMultilinkCodec.decode(outbound.encoded) else {
            return nil
        }
        return incident.originMemberID
    }
    check(origins == [reviewMember, reviewOtherMember],
          "P2 third review resynchronization includes newly inserted history in full-key order")
}

func matchRoomMultilinkFullRejoinReviewTests() {
    var member = reviewAggregator(peerAttachment: 1)
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = member.poll(at: 0.9)
    _ = member.prepareRejoin(attachmentID: 2)
    let memberLink = reviewLink(.ethernet, instance: 2)
    _ = member.registerLink(memberLink, at: 1)
    guard let request = member.makeRejoin(roomCode: MatchRoomCode("000123")!, displayName: "Member") else {
        check(false, "P2 third review full rejoin creates request")
        return
    }
    guard let requestBytes = reviewOutbounds(member.send(.ordinary(request), to: .host, at: 1.1)).first?.encoded else {
        check(false, "P2 third review full rejoin sends request")
        return
    }
    let hostLink = reviewLink(.ethernet, member: reviewMember, instance: 2)
    _ = host.updateAuthoritativeState(reviewState(revision: 6), at: 1.1)
    check(host.preparePeerRejoin(memberID: reviewMember, membershipID: request.key.membershipID,
                                 attachmentID: request.key.attachmentID, links: [hostLink], at: 1.1),
          "P2 third review host registers the actual request attachment")
    _ = host.registerLink(hostLink, at: 1.1)
    let boundary = host.receive(requestBytes, on: hostLink, at: 1.1)
    check(boundary.contains(where: {
        if case .rejected("handshakeBoundary") = $0 { return true }; return false
    }), "P2 third review transport handshake boundary receives the real request")
    guard case .success(.ordinary(let decoded)) = MatchRoomMultilinkCodec.decode(requestBytes),
          case .join(let join) = decoded.body else {
        check(false, "P3 handshake boundary can decode the rejoin request")
        return
    }
    let confirmed = host.acceptRejoin(memberID: reviewMember, membershipID: join.membershipID,
                                      attachmentID: join.attachmentID, only: [hostLink], at: 1.2)
    guard let acceptBytes = reviewOutbounds(confirmed).first?.encoded else {
        check(false, "P2 third review host confirmation has bytes")
        return
    }
    check(reviewAccepted(member.receive(acceptBytes, on: memberLink, at: 1.2))
          && member.localAttachmentID == 2 && host.peerSnapshot(for: reviewMember)?.attachmentID == 2,
          "P2 third review full rejoin completes on both attachment domains")

    guard let first = member.makeHeartbeat(at: 1.3),
          let firstBytes = reviewOutbounds(member.send(.ordinary(first), to: .host, at: 1.3)).first?.encoded else {
        check(false, "P2 third review member heartbeat")
        return
    }
    _ = host.receive(firstBytes, on: hostLink, at: 1.3)
    guard let response = host.makeHeartbeat(to: reviewMember, at: 1.3),
          let responseBytes = reviewOutbounds(host.send(.ordinary(response), to: reviewMember, at: 1.3)).first?.encoded else {
        check(false, "P2 third review host heartbeat")
        return
    }
    _ = member.receive(responseBytes, on: memberLink, at: 1.3)
    guard let proof = member.makeHeartbeat(at: 1.4),
          let proofBytes = reviewOutbounds(member.send(.ordinary(proof), to: .host, at: 1.4)).first?.encoded else {
        check(false, "P2 third review proof heartbeat")
        return
    }
    _ = host.receive(proofBytes, on: hostLink, at: 1.4)
    check(member.peerSnapshot(for: .host)?.lastFreshPeerAt == 1.3
          && host.peerSnapshot(for: reviewMember)?.lastFreshPeerAt == 1.4,
          "P2 third review real rejoin restores bidirectional heartbeat proof")
}

func matchRoomMultilinkPendingAvailabilityReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(reviewState(revision: 7), at: 0)
    let wifi = reviewLink(.wifi, member: reviewMember, instance: 2)
    let bluetooth = reviewLink(.bluetooth, member: reviewMember, instance: 2)
    check(host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                 attachmentID: 3, links: [wifi, bluetooth], at: 0),
          "P2 fourth review host registers a multi-link pending request")
    check(!host.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                  attachmentID: 2, links: [wifi], at: 0.1),
          "P2 fourth review older attachment cannot replace a newer pending request")
    _ = host.registerLink(wifi, at: 0.1)
    let confirmed = host.acceptRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                      attachmentID: 3, only: [wifi], at: 0.2)
    check(reviewOutbounds(confirmed).map(\.link) == [wifi]
          && host.peerSnapshot(for: reviewMember)?.attachmentID == 3,
          "P2 fourth review one healthy pending link is enough even if another is unavailable")
}

func matchRoomMultilinkReplayOverflowReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember, maxFrames: 1)
    host.removeLink(reviewLink(.wifi, member: reviewMember), at: 0)
    host.removeLink(reviewLink(.bluetooth, member: reviewMember), at: 0)
    let incident = reviewIncident(origin: reviewMember)
    let received = host.receive(try! MatchRoomMultilinkCodec.encode(.emergency(incident)),
                                on: reviewLink(member: reviewMember), at: 0)
    for outbound in reviewOutbounds(received) { host.completeOutbound(outbound.id, at: 0) }
    let batch = host.incidentReplayBatch(to: reviewMember, after: nil, at: 0.1)
    guard let outbound = reviewOutbounds(batch.effects).first else {
        check(false, "P2 fourth review overflow fixture has a replay outbound")
        return
    }
    host.completeOutbound(outbound.id, at: .infinity)
    check(host.incidentReplayBatch(to: reviewMember, after: nil, at: 0.1).pendingOutboundCount > 0
          && host.pathSnapshots(for: reviewMember).contains(where: { $0.queuedFrames > 0 }),
          "P2 fourth review invalid completion cannot decrement replay or registry queues")
    _ = host.updateAuthoritativeState(reviewState(revision: 1), at: 0)
    guard let state = host.makeStateMessage(.snapshot) else {
        check(false, "P2 fourth review overflow fixture creates a state")
        return
    }
    _ = host.send(.ordinary(state), to: reviewMember, at: 0.2)
    let afterOverflow = host.incidentReplayBatch(to: reviewMember, after: batch.cursor, at: 0.2)
    check(afterOverflow.effects.contains(where: {
        if case .rejected("incidentReplayRestart") = $0 { return true }; return false
    }), "P2 fourth review direct queue overflow invalidates the replay cursor")
}

func matchRoomMultilinkTerminalMarkerReviewTests() {
    var member = reviewAggregator()
    var host = reviewAggregator(local: .host, peer: reviewMember)
    guard let request = member.makeMessage(.ready, body: .readyRequest(true)),
          let requestBytes = reviewOutbounds(member.send(.ordinary(request), to: .host, at: 0)).first?.encoded else {
        check(false, "P2 fifth review ordinary rejection request fixture")
        return
    }
    _ = host.receive(requestBytes, on: reviewLink(member: reviewMember), at: 0)
    let rejection = ReviewMSRM.Rejection(targetMemberID: reviewMember,
                                         targetMembershipID: reviewMembership(reviewMember),
                                         targetAttachmentID: 1, requestMessageID: request.key.messageID,
                                         requestKind: .ready, reason: .inconsistentState)
    let response = reviewMessage(kind: .rejected, body: .rejection(rejection), messageID: 1)
    guard let recorded = host.recordResult(response, for: request.key),
          let responseBytes = reviewOutbounds(host.send(.ordinary(recorded), to: reviewMember, at: 0.1)).first?.encoded else {
        check(false, "P2 fifth review ordinary rejection response fixture")
        return
    }
    let ordinary = member.receive(responseBytes, on: reviewLink(), at: 0.1)
    check(reviewAccepted(ordinary) && member.terminatedReason == nil
          && member.peerSnapshot(for: .host)?.presence == .online,
          "P2 fifth review ordinary inconsistentState rejection does not terminate the room")

    let terminalRejection = ReviewMSRM.Rejection(targetMemberID: reviewMember,
        targetMembershipID: reviewMembership(reviewMember), targetAttachmentID: 1,
        requestMessageID: request.key.messageID, requestKind: .abort, reason: .inconsistentState)
    let terminalMessage = reviewMessage(kind: .rejected, body: .rejection(terminalRejection),
                                        messageID: host.nextOutgoingMessageID)
    guard let terminalBytes = reviewOutbounds(host.send(.ordinary(terminalMessage), to: reviewMember,
                                                       at: 0.2)).first?.encoded else {
        check(false, "P2 fifth review terminal marker response fixture")
        return
    }
    let terminal = member.receive(terminalBytes, on: reviewLink(), at: 0.2)
    check(terminal.contains(where: {
        if case .roomTerminated(.inconsistentState) = $0 { return true }; return false
    }) && member.terminatedReason == .inconsistentState,
          "P2 fifth review reserved abort rejection is an explicit terminal marker")

    var old = reviewAggregator(dedupWindow: 2)
    _ = reviewReceive(&old, reviewStateMessage(reviewState(ready: true, revision: 4),
                                               kind: .ready, messageID: 100), at: 0)
    let late = reviewReceive(&old, terminalMessage, at: 0.3)
    check(late.contains(where: {
        if case .late(_, "outsideWindow") = $0 { return true }; return false
    }) && old.terminatedReason == nil && old.localSnapshot.isReady && old.acknowledgeLocalReady(),
          "P2 fifth review terminal marker obeys the ordinary message window")
}

private func reviewConflictRegistry() -> (registry: MatchRoomMultilinkPathRegistry,
                                          link: MatchRoomMultilinkPath.LinkID,
                                          outbound: MatchRoomMultilinkPath.Outbound) {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    let link = reviewLink(.ethernet, member: reviewMember)
    _ = registry.register(link, at: 0)
    let message = reviewMessage(sender: reviewMember, kind: .ready, body: .readyRequest(true), messageID: 1)
    let effects = registry.send(.ordinary(message), to: reviewMember, at: 0)
    guard case .enqueue(let outbound)? = effects.first else { preconditionFailure("outbound fixture") }
    registry.markProtocolConflict(for: reviewMember, reason: "messageConflict",
                                  retainOutboundIDs: [outbound.id])
    return (registry, link, outbound)
}

func matchRoomMultilinkConflictDrainReviewTests() {
    var drained = reviewConflictRegistry()
    check(drained.registry.poll(at: 0.1).isEmpty,
          "P2 fifth review retained terminal frames do not report linkDown before draining")
    check(drained.registry.complete(drained.outbound.id, at: 0.1)
          && drained.registry.snapshot(for: reviewMember).first?.queuedFrames == 0
          && drained.registry.snapshot(for: reviewMember).first?.state == .down
          && drained.registry.poll(at: 0.2).contains(where: {
              if case .linkDown(drained.link, _) = $0 { return true }; return false
          }), "P2 fifth review the last terminal completion emits one consistent linkDown")

    var failed = reviewConflictRegistry()
    _ = failed.registry.fail(failed.outbound.id, at: 0.1, reason: "writeFailed")
    check(failed.registry.snapshot(for: reviewMember).first?.state == .down
          && failed.registry.snapshot(for: reviewMember).first?.queuedFrames == 0,
          "P2 fifth review failed terminal write clears remaining queue and marks down")

    var stalled = reviewConflictRegistry()
    _ = stalled.registry.poll(at: 3)
    check(stalled.registry.snapshot(for: reviewMember).first?.state == .down
          && stalled.registry.snapshot(for: reviewMember).first?.queuedFrames == 0,
          "P2 fifth review stalled terminal queue times out and marks down")
}

func matchRoomMultilinkDirectLobbyReadyReviewTests() {
    var member = reviewAggregator()
    _ = reviewReceive(&member, reviewStateMessage(reviewMatchState(id: 1, phase: .auto, revision: 5),
                                                  kind: .matchStart, messageID: 1), at: 0)
    _ = reviewReceive(&member, reviewStateMessage(reviewState(ready: true, revision: 6),
                                                  kind: .snapshot, messageID: 2), at: 0.1)
    check(member.acknowledgeLocalReady() && member.localSnapshot.isReady,
          "P2 fifth review direct match-to-lobby state allows explicit Ready in the same frame")
}

func matchRoomMultilinkJoinAcceptReplayReviewTests() {
    var host = reviewAggregator(local: .host, peer: reviewMember)
    _ = host.updateAuthoritativeState(reviewState(revision: 1), at: 0)
    guard let accepted = host.acceptInitialJoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 1,
        only: [reviewLink(.ethernet, member: reviewMember)], at: 0) else {
        check(false, "P3 JoinAccept replay fixture")
        return
    }
    for revision in UInt64(2)...12 {
        _ = host.updateAuthoritativeState(reviewState(revision: revision), at: 0.1)
        guard let state = host.makeStateMessage(.station) else {
            check(false, "P3 JoinAccept replay state fixture")
            return
        }
        _ = host.send(.ordinary(state), to: reviewMember, at: 0.1)
    }
    var member = reviewAggregator()
    _ = reviewReceive(&member, accepted.0, at: 0)
    for _ in UInt64(2)...12 {
        guard let state = host.makeStateMessage(.station) else {
            check(false, "P3 JoinAccept member state fixture")
            return
        }
        _ = reviewReceive(&member, state, on: reviewLink(.wifi), at: 0.1)
    }
    let replay = host.send(.ordinary(accepted.0), to: reviewMember,
                           only: [reviewLink(.wifi, member: reviewMember)], at: 0.2)
    check(reviewOutbounds(replay).map(\.link) == [reviewLink(.wifi, member: reviewMember)]
          && !replay.contains(where: {
              if case .rejected("messageIDReused") = $0 { return true }; return false
          }), "P3 an evicted JoinAccept can replay only to the same member and attachment")
    let memberReplay = reviewReceive(&member, accepted.0, on: reviewLink(.wifi), at: 0.2)
    check(memberReplay.contains(where: {
        if case .duplicate = $0 { return true }; return false
    }) && !memberReplay.contains(where: {
        if case .rejected("joinAccept") = $0 { return true }; return false
    }), "P3 the member accepts a known confirmation replica after its ordinary window evicts it")
    let changed = reviewJoinAccept(hostAttachment: 1, memberAttachment: 1,
                                   state: reviewState(revision: 99), messageID: accepted.0.key.messageID)
    check(host.send(.ordinary(changed), to: reviewMember, at: 0.3).contains(where: {
        if case .rejected("messageIDReused") = $0 { return true }; return false
    }), "P3 a different payload with the historical JoinAccept key is still a conflict")
    _ = reviewReceive(&member, changed, on: reviewLink(.wifi), at: 0.3)
    check(member.localSnapshot.presence == .protocolConflict,
          "P3 the receiver rejects a different payload with the accepted confirmation key as a conflict")
}

func matchRoomMultilinkJoinAcceptAttachmentReviewTests() {
    func exhaust(_ host: inout MatchRoomMultilinkAggregator) {
        for revision in UInt64(2)...12 {
            _ = host.updateAuthoritativeState(reviewState(revision: revision), at: 0.1)
            guard let message = host.makeStateMessage(.station) else { continue }
            _ = host.send(.ordinary(message), to: reviewMember, at: 0.1)
        }
    }
    var initial = reviewAggregator(local: .host, peer: reviewMember, localAttachment: 4)
    _ = initial.updateAuthoritativeState(reviewState(revision: 1), at: 0)
    guard let accepted = initial.acceptInitialJoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 1,
        only: [reviewLink(.ethernet, member: reviewMember)], at: 0) else {
        check(false, "P3 cross-attachment initial JoinAccept fixture")
        return
    }
    exhaust(&initial)
    check(reviewOutbounds(initial.send(.ordinary(accepted.0), to: reviewMember,
        only: [reviewLink(.wifi, member: reviewMember)], at: 0.2)).map(\.link)
        == [reviewLink(.wifi, member: reviewMember)],
          "P3 initial confirmation replay uses the member attachment, not the host envelope attachment")

    var rejoined = reviewAggregator(local: .host, peer: reviewMember)
    _ = rejoined.updateAuthoritativeState(reviewState(revision: 1), at: 0)
    let pending = reviewLink(.wifi, member: reviewMember, instance: 2)
    _ = rejoined.preparePeerRejoin(memberID: reviewMember, membershipID: reviewMembership(reviewMember),
                                   attachmentID: 2, links: [pending], at: 0)
    _ = rejoined.registerLink(pending, at: 0)
    let confirmation = rejoined.acceptRejoin(memberID: reviewMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 2, only: [pending], at: 0)
    guard let outbound = reviewOutbounds(confirmation).first,
          case .success(.ordinary(let acceptedRejoin)) = MatchRoomMultilinkCodec.decode(outbound.encoded) else {
        check(false, "P3 cross-attachment rejoin confirmation fixture")
        return
    }
    exhaust(&rejoined)
    let newPath = reviewLink(.bluetooth, member: reviewMember, instance: 2)
    _ = rejoined.registerLink(newPath, at: 0.2)
    check(reviewOutbounds(rejoined.send(.ordinary(acceptedRejoin), to: reviewMember,
        only: [newPath], at: 0.2)).map(\.link) == [newPath],
          "P3 rejoin confirmation replay preserves the accepted member attachment")

    var member = reviewAggregator()
    let initialAccept = reviewJoinAccept(hostAttachment: 4, memberAttachment: 1,
                                         state: reviewState(revision: 1), messageID: 1)
    _ = reviewReceive(&member, initialAccept, at: 0)
    for revision in UInt64(2)...12 {
        _ = reviewReceive(&member, reviewStateMessage(reviewState(revision: revision),
                                                     attachment: 4, messageID: revision), at: 0.1)
    }
    let changedMember = ReviewMSRM.JoinAccept(memberID: reviewOtherMember,
        membershipID: reviewMembership(reviewMember), attachmentID: 1,
        capabilities: .all, state: reviewState(revision: 1))
    let changed = reviewMessage(kind: .joinAccept, body: .joinAccept(changedMember),
                                attachment: 4, messageID: 1, revision: 1,
                                fingerprint: reviewState(revision: 1).fingerprint)
    let effects = reviewReceive(&member, changed, on: reviewLink(.wifi), at: 0.2)
    check(member.terminatedReason == .messageConflict && effects.contains(where: {
        if case .localDisableAndAbort(reviewMember, .messageConflict) = $0 { return true }; return false
    }), "P3 a changed target member in a known JoinAccept key remains a protocol conflict")
    let changedMembership = ReviewMSRM.JoinAccept(memberID: reviewMember,
        membershipID: reviewMembership(reviewOtherMember), attachmentID: 1,
        capabilities: .all, state: reviewState(revision: 1))
    let second = reviewMessage(kind: .joinAccept, body: .joinAccept(changedMembership),
                               attachment: 4, messageID: 1, revision: 1,
                               fingerprint: reviewState(revision: 1).fingerprint)
    var other = reviewAggregator()
    _ = reviewReceive(&other, initialAccept, at: 0)
    for revision in UInt64(2)...12 {
        _ = reviewReceive(&other, reviewStateMessage(reviewState(revision: revision),
                                                    attachment: 4, messageID: revision), at: 0.1)
    }
    _ = reviewReceive(&other, second, on: reviewLink(.wifi), at: 0.2)
    check(other.terminatedReason == .messageConflict,
          "P3 a changed membership in a known JoinAccept key remains a protocol conflict")
}
