import Foundation
import DSCore

final class MultilinkMemoryConnection: MatchRoomMultilinkLinkConnection {
    var onFrame: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    var peer: MultilinkMemoryConnection?
    var writes: [Data] = []
    var failWrites = false
    var holdWrites = false
    private(set) var closeCount = 0
    private(set) var pendingCompletions: [(data: Data, completion: (MatchRoomMultilinkWriteOutcome) -> Void)] = []

    func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        writes.append(data)
        if holdWrites {
            pendingCompletions.append((data, completion))
            return
        }
        if failWrites {
            completion(.failed("injectedWriteFailure"))
        } else {
            peer?.onFrame?(data)
            completion(.completed)
        }
    }

    func close() { closeCount += 1 }

    func drop() {
        onClose?("injectedLinkLoss")
        peer?.onClose?("injectedLinkLoss")
    }

    func resetTranscript() { writes = [] }

    func completeNext(_ outcome: MatchRoomMultilinkWriteOutcome) {
        guard !pendingCompletions.isEmpty else { return }
        let next = pendingCompletions.removeFirst()
        if outcome == .completed { peer?.onFrame?(next.data) }
        next.completion(outcome)
    }

    func messages() -> [MatchRoomMultilinkProtocol.Message] {
        writes.compactMap { data in
            guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(data) else { return nil }
            return message
        }
    }
}

final class MultilinkEffectLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MatchRoomMultilinkEffect] = []
    func append(_ effects: [MatchRoomMultilinkEffect]) {
        lock.lock()
        stored += effects
        lock.unlock()
    }
    var all: [MatchRoomMultilinkEffect] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

let transportTestMember = MatchRoomMemberID(rawValue: 2)
let transportTestClock = MatchRoomLoopbackClock()

@discardableResult
func transportTestAt<T>(_ now: TimeInterval, _ body: () -> T) -> T {
    transportTestClock.time = now
    return body()
}

func transportTestMembership(_ id: UInt32) -> MatchRoomMultilinkProtocol.MembershipID {
    .init(uuidString: String(format: "20000000-0000-4000-8000-%012x", id))!
}

func transportTestHost(maxFrames: Int = 16, dedupWindow: Int = 8) -> MatchRoomMultilinkHostAdapter {
    transportTestClock.time = 0
    return MatchRoomMultilinkHostAdapter(
        roomID: MatchRoomID(rawValue: 0x1234_5678), roomCode: MatchRoomCode("000123")!,
        localMembershipID: transportTestMembership(1),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: maxFrames, maxBytes: 16_384, maxAge: 2), dedupWindow: dedupWindow, clock: transportTestClock)
}

func transportTestMemberAdapter() -> MatchRoomMultilinkMemberAdapter {
    MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("000123")!, displayName: "Member",
        localMembershipID: transportTestMembership(2),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8, clock: transportTestClock)
}

@discardableResult
func transportTestAttach(_ host: MatchRoomMultilinkHostAdapter,
                                 _ member: MatchRoomMultilinkMemberAdapter,
                                 _ kind: MatchRoomMultilinkPath.Kind,
                                 instance: UInt64 = 1) -> (client: MultilinkMemoryConnection, server: MultilinkMemoryConnection) {
    let client = MultilinkMemoryConnection()
    let server = MultilinkMemoryConnection()
    client.peer = server
    server.peer = client
    host.attach(server, kind: kind, instanceID: instance, at: transportTestClock.time)
    member.attach(client, kind: kind, instanceID: instance, at: transportTestClock.time)
    return (client, server)
}

private func transportTestUpdate(_ host: MatchRoomMultilinkHostAdapter,
                                 _ state: MatchRoomMultilinkProtocol.State,
                                 kind: MatchRoomMultilinkProtocol.MessageKind,
                                 at now: TimeInterval) -> Bool {
    transportTestAt(now) { host.update(state, kind: kind, at: now) }
}

private func transportTestReadyMatch(_ host: MatchRoomMultilinkHostAdapter,
                                     _ member: MatchRoomMultilinkMemberAdapter) -> MatchRoomMultilinkProtocol.State {
    guard let initial = host.confirmedState,
          let memberStation = initial.assigning(transportTestMember, to: .red2),
          let hostStation = memberStation.assigning(.host, to: .red1) else {
        check(false, "P3 station fixture")
        return .init()
    }
    check(transportTestUpdate(host, memberStation, kind: .station, at: 0.1), "P3 member station update")
    check(transportTestUpdate(host, hostStation, kind: .station, at: 0.1), "P3 host station update")
    check(transportTestAt(0.1, { member.send(.ready, body: .readyRequest(true), at: 0.1) }),
          "P3 member Ready request")
    guard let memberReady = host.confirmedState,
          let hostReady = memberReady.settingReady(true, for: .host) else {
        check(false, "P3 member Ready was not acknowledged by the host")
        return .init()
    }
    check(memberReady.readyMembers.contains(transportTestMember), "P3 host records member Ready")
    check(transportTestUpdate(host, hostReady, kind: .ready, at: 0.1), "P3 host Ready update")
    let hostAcknowledged = host.acknowledgeLocalReady()
    let memberAcknowledged = member.acknowledgeLocalReady()
    check(hostAcknowledged, "P3 host acknowledges its own assigned station: \(host.localSnapshot as Any)")
    check(memberAcknowledged, "P3 member acknowledges its assigned station: \(member.localSnapshot as Any)")
    guard hostAcknowledged, memberAcknowledged else { return .init() }
    return MatchRoomMultilinkProtocol.State(
        revision: hostReady.revision + 1, matchID: MatchRoomMatchID(rawValue: 1),
        assignments: hostReady.assignments, participants: [.host, transportTestMember], phase: .auto).sealed()!
}

func matchRoomMultilinkAdapterJoinRoutingTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let ethernet = transportTestAttach(host, member, .ethernet)
    let wifi = transportTestAttach(host, member, .wifi)
    let bluetooth = transportTestAttach(host, member, .bluetooth)
    check(member.localMemberID == transportTestMember && member.localSnapshot?.station == nil
          && member.localSnapshot?.isReady == false && host.confirmedState?.assignments.count == 2,
          "P3 first join allocates identity after the handshake and remains unassigned and not Ready")
    check(host.pathSnapshots(for: transportTestMember).filter { $0.state == .available }.count == 3
          && member.pathSnapshots().filter { $0.state == .available }.count == 3,
          "P3 real adapter registration preserves Ethernet, Wi-Fi and Bluetooth paths simultaneously")
    for path in [ethernet, wifi, bluetooth] { path.client.resetTranscript(); path.server.resetTranscript() }
    check(transportTestAt(0.1) { host.sendLog("ordinary", to: transportTestMember, at: 0.1) },
          "P3 adapter sends a noncritical message")
    check(ethernet.server.messages().contains { $0.kind == .log }
          && !wifi.server.messages().contains { $0.kind == .log }
          && !bluetooth.server.messages().contains { $0.kind == .log },
          "P3 noncritical traffic uses only the Ethernet path while all three remain available")
    guard let state = host.confirmedState, let assigned = state.assigning(transportTestMember, to: .red2) else {
        check(false, "P3 station fixture")
        return
    }
    check(transportTestUpdate(host, assigned, kind: .station, at: 0.2), "P3 station update reaches the authoritative core")
    let copies = [ethernet, wifi, bluetooth].map { $0.server.messages().filter { $0.kind == .station } }
    check(copies.allSatisfy { $0.count == 1 } && Set(copies.compactMap { $0.first?.key }).count == 1
          && member.localSnapshot?.station == .red2,
          "P3 critical state uses the same message identity on all three real adapter paths")
}

func matchRoomMultilinkAdapterLossRejoinTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let effects = MultilinkEffectLog()
    member.onEffects = { effects.append($0) }
    let ethernet = transportTestAttach(host, member, .ethernet)
    let wifi = transportTestAttach(host, member, .wifi)
    let bluetooth = transportTestAttach(host, member, .bluetooth)
    let match = transportTestReadyMatch(host, member)
    check(transportTestUpdate(host, match, kind: .matchStart, at: 0.2)
          && member.localSnapshot?.participatingMatchID == match.matchID,
          "P3 match fixture reaches the member through the adapter")
    let oldStart = ethernet.server.writes.compactMap { data -> Data? in
        guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(data), message.kind == .matchStart else {
            return nil
        }
        return data
    }.last
    wifi.client.drop()
    transportTestAt(0.3) { member.poll(at: 0.3) }
    transportTestAt(0.3) { host.poll(at: 0.3) }
    check(member.localSnapshot?.participatingMatchID == match.matchID
          && !effects.all.contains(where: {
              if case .localDisableAndAbort = $0 { return true }; return false
          }), "P3 losing Wi-Fi alone does not abort a match with two healthy paths")
    ethernet.client.drop()
    bluetooth.client.drop()
    transportTestAt(0.4) { member.poll(at: 0.4) }
    transportTestAt(0.4) { host.poll(at: 0.4) }
    check(member.localSnapshot?.participatingMatchID == nil && member.localSnapshot?.isReady == false
          && effects.all.contains(where: {
              if case .localDisableAndAbort(transportTestMember, .allLinksLost) = $0 { return true }; return false
          }) && effects.all.contains(where: {
              if case .clearReady(transportTestMember) = $0 { return true }; return false
          }), "P3 losing every path emits local abort and clear Ready exactly from the aggregator")

    let rejoined = transportTestAttach(host, member, .ethernet, instance: 2)
    check(member.localMemberID == transportTestMember && member.localSnapshot?.attachmentID == 2
          && member.localSnapshot?.station == .red2 && member.localSnapshot?.isReady == false
          && member.localSnapshot?.participatingMatchID == nil,
          "P3 rejoin preserves identity and station but clears Ready and old participation")
    if let oldStart {
        rejoined.server.onFrame?(oldStart)
    }
    check(member.localSnapshot?.participatingMatchID == nil && member.localSnapshot?.attachmentID == 2,
          "P3 a replayed old matchStart cannot revive the reconnected session")
}

func transportTestThirdMember() -> MatchRoomMultilinkMemberAdapter {
    MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("000123")!, displayName: "Member 3",
        localMembershipID: transportTestMembership(3),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
        clock: transportTestClock)
}

private func transportTestJoin(_ membership: MatchRoomMultilinkProtocol.MembershipID,
                               roomCode: MatchRoomCode = MatchRoomCode("000123")!) -> Data {
    let join = MatchRoomMultilinkProtocol.Join(roomCode: roomCode, displayName: "Other",
                                               capabilities: .all, membershipID: membership, attachmentID: 1)
    let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0),
        senderID: MatchRoomMemberID(rawValue: 0), membershipID: membership, attachmentID: 1, messageID: 1)
    return try! MatchRoomMultilinkCodec.encode(.ordinary(.init(direction: .memberToHost, key: key,
        kind: .join, revision: 0, stateFingerprint: 0, body: .join(join))))
}

func matchRoomMultilinkReviewStateAuthorityTests() {
    let host = transportTestHost()
    let second = transportTestMemberAdapter()
    let third = transportTestThirdMember()
    let secondLink = transportTestAttach(host, second, .ethernet)
    _ = transportTestAttach(host, third, .ethernet)
    let members: [(member: MatchRoomMultilinkMemberAdapter, id: MatchRoomMemberID, station: AllianceStation)] = [
        (second, transportTestMember, .red2), (third, MatchRoomMemberID(rawValue: 3), .red3)
    ]
    for entry in members {
        guard let assigned = host.confirmedState?.assigning(entry.id, to: entry.station) else {
            check(false, "P3 review member assignment")
            return
        }
        _ = transportTestUpdate(host, assigned, kind: .station, at: 0.1)
    }
    guard let hostStation = host.confirmedState?.assigning(.host, to: .red1) else {
        check(false, "P3 review host assignment")
        return
    }
    _ = transportTestUpdate(host, hostStation, kind: .station, at: 0.1)
    for entry in members {
        _ = transportTestAt(0.1) { entry.member.send(.ready, body: .readyRequest(true), at: 0.1) }
    }
    guard let ready = host.confirmedState?.settingReady(true, for: .host),
          let match = MatchRoomMultilinkProtocol.State(revision: ready.revision + 1,
              matchID: MatchRoomMatchID(rawValue: 1), assignments: ready.assignments,
              participants: [.host, transportTestMember, MatchRoomMemberID(rawValue: 3)], phase: .auto).sealed() else {
        check(false, "P3 review two-member match fixture")
        return
    }
    _ = transportTestUpdate(host, ready, kind: .ready, at: 0.1)
    for entry in members { _ = entry.member.acknowledgeLocalReady() }
    _ = host.acknowledgeLocalReady()
    _ = transportTestUpdate(host, match, kind: .matchStart, at: 0.2)
    let effects = MultilinkEffectLog()
    third.onEffects = { effects.append($0) }
    secondLink.client.drop()
    _ = transportTestAttach(host, second, .ethernet, instance: 2)
    check(third.confirmedState?.revision == host.confirmedState?.revision
          && third.confirmedState?.fingerprint == host.confirmedState?.fingerprint
          && third.localSnapshot?.participatingMatchID == match.matchID,
          "P3 review a healthy member receives the new authority snapshot before the next heartbeat")
    transportTestAt(0.3) { host.poll(at: 0.3) }
    transportTestAt(0.3) { third.poll(at: 0.3) }
    check(!effects.all.contains(where: {
        switch $0 {
        case .localDisableAndAbort, .roomTerminated: return true
        case .rejected("inconsistentState"): return true
        default: return false
        }
    }) && third.localSnapshot?.presence == .online,
          "P3 review another member's rejoin never terminates the healthy member")
}

func matchRoomMultilinkReviewUpdateAndRemovalTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    _ = transportTestAttach(host, member, .ethernet)
    let match = transportTestReadyMatch(host, member)
    let before = host.confirmedState
    let effects = MultilinkEffectLog()
    host.onEffects = { effects.append($0) }
    check(!host.update(match, kind: .station, at: 0.2)
          && host.confirmedState?.canonicalEncoding() == before?.canonicalEncoding()
          && effects.all.isEmpty,
          "P3 review an incompatible state message kind neither commits nor emits")
    check(!host.update(match, kind: .heartbeat, at: 0.2)
          && host.confirmedState?.canonicalEncoding() == before?.canonicalEncoding(),
          "P3 review heartbeat is not a valid authority update kind")

    let removalHost = transportTestHost()
    let removed = transportTestMemberAdapter()
    _ = transportTestAttach(removalHost, removed, .ethernet)
    let third = transportTestThirdMember()
    _ = transportTestAttach(removalHost, third, .ethernet)
    guard let thirdStation = removalHost.confirmedState?.assigning(MatchRoomMemberID(rawValue: 3), to: .red3) else {
        check(false, "P3 review removal fixture")
        return
    }
    _ = transportTestUpdate(removalHost, thirdStation, kind: .station, at: 0.2)
    let oldRevision = removalHost.confirmedState?.revision
    let removalEvents = MultilinkEffectLog()
    removalHost.onEffects = { removalEvents.append($0) }
    removalHost.removePeer(transportTestMember)
    check(removalHost.confirmedState?.assignments.map(\.memberID) == [.host, MatchRoomMemberID(rawValue: 3)]
          && removalHost.confirmedState?.revision ?? 0 > oldRevision ?? 0
          && third.confirmedState?.assignments.map(\.memberID) == [.host, MatchRoomMemberID(rawValue: 3)],
          "P3 review removal releases assignment and broadcasts the remaining roster: \(removalEvents.all) peer=\(removalHost.peerSnapshot(for: transportTestMember) as Any)")
    let replacement = MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("000123")!, displayName: "Member 4",
        localMembershipID: transportTestMembership(4),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
        clock: transportTestClock)
    _ = transportTestAttach(removalHost, replacement, .ethernet, instance: 2)
    check(replacement.localMemberID == transportTestMember
          && removalHost.confirmedState?.assignments.map(\.memberID) == [.host, transportTestMember, MatchRoomMemberID(rawValue: 3)]
          && replacement.localSnapshot?.station == nil && replacement.localSnapshot?.isReady == false,
          "P3 review a removed member ID can be reused with sorted assignments and clean state")
}

func matchRoomMultilinkReviewConnectionIdentityTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let ethernet = transportTestAttach(host, member, .ethernet)
    _ = transportTestAttach(host, member, .wifi)
    ethernet.server.onFrame?(transportTestJoin(transportTestMembership(3)))
    check(ethernet.server.closeCount == 1 && host.confirmedState?.assignments.count == 2
          && host.pathSnapshots(for: transportTestMember).contains {
              $0.link.kind == .wifi && $0.state == .available
          }, "P3 review an associated connection cannot join a second identity")

    let candidate = MultilinkMemoryConnection()
    member.attach(candidate, kind: .ethernet, instanceID: 2, at: 0)
    check(member.pathSnapshots().contains {
        $0.link.kind == .ethernet && $0.link.instanceID == 1 && $0.state == .available
    } && !member.pathSnapshots().contains {
        $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.state == .available
    }, "P3 review an unconfirmed candidate cannot replace a healthy same-kind path")
    let invalid = MultilinkMemoryConnection()
    member.attach(invalid, kind: .ethernet, instanceID: 1, at: 0)
    check(invalid.closeCount == 1, "P3 review a non-increasing candidate instance is closed and detached")

    let reusedHost = transportTestHost()
    let previous = transportTestMemberAdapter()
    _ = transportTestAttach(reusedHost, previous, .ethernet)
    reusedHost.removePeer(transportTestMember)
    let assignments = reusedHost.confirmedState?.assignments
    let stale = transportTestMemberAdapter()
    _ = transportTestAttach(reusedHost, stale, .ethernet)
    check(stale.localMemberID == nil && reusedHost.confirmedState?.assignments == assignments,
          "P3 review an old instance cannot create a ghost membership after removal")
}

func matchRoomMultilinkReviewRoomFullTests() {
    let host = transportTestHost()
    for rawID in UInt32(2)...6 {
        let member = MatchRoomMultilinkMemberAdapter(
            roomCode: MatchRoomCode("000123")!, displayName: "Member \(rawID)",
            localMembershipID: transportTestMembership(rawID),
            timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                           stateConfirmationTimeout: 0.5),
            queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
            clock: transportTestClock)
        _ = transportTestAttach(host, member, .ethernet)
    }
    let effects = MultilinkEffectLog()
    host.onEffects = { effects.append($0) }
    let extra = MatchRoomMultilinkMemberAdapter(
        roomCode: MatchRoomCode("000123")!, displayName: "Member 7",
        localMembershipID: transportTestMembership(7),
        timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                       stateConfirmationTimeout: 0.5),
        queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
        clock: transportTestClock)
    let pair = transportTestAttach(host, extra, .ethernet)
    check(effects.all.contains(where: {
        if case .rejected("roomFull") = $0 { return true }; return false
    }) && pair.server.messages().contains(where: {
        if case .rejection(let rejection) = $0.body { return rejection.reason == .roomFull }
        return false
    }) && pair.server.closeCount == 1,
          "P3 review the seventh member receives roomFull and the pending connection closes")
}

func matchRoomMultilinkReviewBoundedRejectionTests() {
    let host = transportTestHost()
    let connection = MultilinkMemoryConnection()
    connection.holdWrites = true
    host.attach(connection, kind: .ethernet, instanceID: 1, at: 0)
    let invalid = transportTestJoin(transportTestMembership(2), roomCode: MatchRoomCode("000999")!)
    for _ in 0..<100 { connection.onFrame?(invalid) }
    check(connection.writes.count == 1 && connection.pendingCompletions.count == 1,
          "P3 review a pending terminal rejection suppresses further unbounded writes")
    connection.completeNext(.failed("writeTimedOut"))
    check(connection.closeCount == 1 && connection.pendingCompletions.isEmpty,
          "P3 review failed terminal write closes the connection without draining more input")
}

func matchRoomMultilinkReviewDeliveryOrderTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    _ = transportTestAttach(host, member, .ethernet)
    let firstEntered = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let secondFinished = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    let lock = NSLock()
    var first = true
    host.onEffects = { _ in
        lock.lock()
        let isFirst = first
        first = false
        lock.unlock()
        if isFirst {
            firstEntered.signal()
            _ = releaseFirst.wait(timeout: .now() + 2)
        } else {
            secondFinished.signal()
        }
    }
    guard let initial = host.confirmedState,
          let firstState = initial.assigning(transportTestMember, to: .red2),
          let secondState = firstState.assigning(.host, to: .red1) else {
        check(false, "P3 review delivery fixture")
        return
    }
    group.enter()
    DispatchQueue.global().async {
        _ = host.update(firstState, kind: .station, at: 0.1)
        group.leave()
    }
    _ = firstEntered.wait(timeout: .now() + 2)
    group.enter()
    DispatchQueue.global().async {
        _ = host.update(secondState, kind: .station, at: 0.1)
        group.leave()
    }
    check(secondFinished.wait(timeout: .now() + 0.1) == .timedOut,
          "P3 review a later state cannot overtake the effects and network actions of an earlier commit")
    releaseFirst.signal()
    _ = group.wait(timeout: .now() + 2)
}

func matchRoomMultilinkReviewIncidentTests() {
    let host = transportTestHost()
    let origin = transportTestMemberAdapter()
    let recipient = transportTestThirdMember()
    _ = transportTestAttach(host, origin, .ethernet)
    _ = transportTestAttach(host, origin, .wifi)
    _ = transportTestAttach(host, origin, .bluetooth)
    _ = transportTestAttach(host, recipient, .ethernet)
    _ = transportTestAttach(host, recipient, .wifi)
    _ = transportTestAttach(host, recipient, .bluetooth)
    let hostEffects = MultilinkEffectLog()
    let recipientEffects = MultilinkEffectLog()
    host.onEffects = { hostEffects.append($0) }
    recipient.onEffects = { recipientEffects.append($0) }
    let incident = MatchRoomMultilinkProtocol.Incident(roomID: host.roomID,
        originMemberID: transportTestMember, originMembershipID: transportTestMembership(2), incidentSequence: 1)
    check(origin.sendEmergency(incident, at: 0.1),
          "P3 an unassigned and not-Ready member can originate an incident through the adapter")
    let firstEmergency = hostEffects.all.firstIndex(where: {
        if case .emergency = $0 { return true }; return false
    })
    let firstWrite = hostEffects.all.firstIndex(where: {
        if case .enqueue = $0 { return true }; return false
    })
    check(firstEmergency != nil && firstWrite != nil && firstEmergency! < firstWrite!
          && recipientEffects.all.filter {
              if case .emergency = $0 { return true }; return false
          }.count == 1,
          "P3 host applies an incident before relaying and deduplicates the three recipient copies")
    let replay = host.replayIncidents(to: transportTestMember, after: nil, at: 0.2)
    check(replay.isComplete,
          "P3 incident replay drains through the real adapter write-completion path")
    let forged = MatchRoomMultilinkProtocol.Incident(roomID: host.roomID,
        originMemberID: .host, originMembershipID: transportTestMembership(2), incidentSequence: 99)
    let recipientLink = MultilinkMemoryConnection()
    recipient.attach(recipientLink, kind: .bluetooth, instanceID: 2, at: 0.2)
    recipientLink.onFrame?(try! MatchRoomMultilinkCodec.encode(.emergency(forged)))
    check(!recipientEffects.all.contains(where: {
        if case .emergency(let event) = $0 { return event.incidentSequence == 99 }
        return false
    }), "P3 a forged host incident with the wrong membership is rejected")
}

func matchRoomMultilinkAdapterRejectedRejoinTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let initial = transportTestAttach(host, member, .ethernet)
    initial.client.drop()
    let candidate = MultilinkMemoryConnection()
    member.attach(candidate, kind: .ethernet, instanceID: 2, at: 0.1)
    guard let request = candidate.messages().first(where: { $0.kind == .rejoin }),
          case .join(let join) = request.body else {
        check(false, "P3 rejected-rejoin request fixture")
        return
    }
    let rejection = MatchRoomMultilinkProtocol.Rejection(targetMemberID: transportTestMember,
        targetMembershipID: request.key.membershipID, targetAttachmentID: join.attachmentID,
        requestMessageID: request.key.messageID, requestKind: .rejoin, reason: .unknownMembership)
    let response = MatchRoomMultilinkProtocol.Message(direction: .hostToMember,
        key: .init(roomID: host.roomID, senderID: .host, membershipID: transportTestMembership(1),
                   attachmentID: 1, messageID: 100),
        kind: .rejected, revision: 0, stateFingerprint: 0, body: .rejection(rejection))
    let rejectionEvents = MultilinkEffectLog()
    member.onEffects = { rejectionEvents.append($0) }
    candidate.onFrame?(try! MatchRoomMultilinkCodec.encode(.ordinary(response)))
    let retry = MultilinkMemoryConnection()
    member.attach(retry, kind: .wifi, instanceID: 2, at: 0.2)
    let next = retry.messages().first(where: { $0.kind == .rejoin })
    guard case .join(let nextJoin)? = next?.body else {
        check(false, "P3 a rejected rejoin must permit a fresh higher-attachment request")
        return
    }
    check(nextJoin.attachmentID == join.attachmentID + 1
          && member.localSnapshot?.isReady == false && member.localSnapshot?.participatingMatchID == nil,
          "P3 rejected rejoin neither restores Ready nor reuses the rejected attachment: expected=\(join.attachmentID + 1) next=\(nextJoin.attachmentID) events=\(rejectionEvents.all)")
}

func matchRoomMultilinkAdapterFaultIsolationTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let ethernet = transportTestAttach(host, member, .ethernet)
    let wifi = transportTestAttach(host, member, .wifi)
    let bluetooth = transportTestAttach(host, member, .bluetooth)
    let match = transportTestReadyMatch(host, member)
    check(transportTestUpdate(host, match, kind: .matchStart, at: 0.2)
          && member.localSnapshot?.participatingMatchID == match.matchID,
          "P3 fault-injection match fixture")
    wifi.server.failWrites = true
    let phase = MatchRoomMultilinkProtocol.State(revision: match.revision + 1, matchID: match.matchID,
        assignments: match.assignments, participants: match.participants, phase: .transition).sealed()!
    check(transportTestUpdate(host, phase, kind: .phase, at: 0.3)
          && host.pathSnapshots(for: transportTestMember).contains {
              $0.link.kind == .wifi && $0.state == .down
          } && member.localSnapshot?.participatingMatchID == match.matchID,
          "P3 one real write failure downs only that path and preserves healthy copies")

    let replacement = transportTestAttach(host, member, .ethernet, instance: 2)
    ethernet.client.drop()
    check(member.localSnapshot?.participatingMatchID == match.matchID
          && host.pathSnapshots(for: transportTestMember).contains {
              $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.state == .available
          }, "P3 a stale connection callback cannot down its healthy replacement")
    check(bluetooth.server.messages().contains { $0.kind == .phase }
          && replacement.server.messages().contains { $0.kind == .joinAccept }
          && member.pathSnapshots().contains {
              $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.lastPacketAt != nil
          }, "P3 healthy Bluetooth and replacement Ethernet complete their respective protocol roles")
}

func matchRoomMultilinkAdapterSixNodeTests() {
    let host = transportTestHost()
    var members: [MatchRoomMultilinkMemberAdapter] = []
    var paths: [(client: MultilinkMemoryConnection, server: MultilinkMemoryConnection)] = []
    for rawID in UInt32(2)...6 {
        let member = MatchRoomMultilinkMemberAdapter(
            roomCode: MatchRoomCode("000123")!, displayName: "Member \(rawID)",
            localMembershipID: transportTestMembership(rawID),
            timings: .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8,
                           stateConfirmationTimeout: 0.5),
            queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
            clock: transportTestClock)
        members.append(member)
        for kind in MatchRoomMultilinkPath.Kind.allCases {
            paths.append(transportTestAttach(host, member, kind))
        }
    }
    check(host.confirmedState?.assignments.count == MatchRoomProtocol.maxMembers
          && members.allSatisfy { $0.localSnapshot?.station == nil && $0.localSnapshot?.isReady == false },
          "P3 six software nodes join with unique identities and no inherited station or Ready")
    let stations: [AllianceStation] = [.red1, .red2, .red3, .blue1, .blue2, .blue3]
    for (index, station) in stations.enumerated() {
        let memberID = MatchRoomMemberID(rawValue: UInt32(index + 1))
        guard let state = host.confirmedState, let assigned = state.assigning(memberID, to: station) else {
            check(false, "P3 six-node station fixture")
            return
        }
        check(transportTestUpdate(host, assigned, kind: .station, at: 0.1),
              "P3 six-node station update \(memberID.rawValue)")
    }
    for path in paths { path.server.resetTranscript() }
    for member in members {
        guard let memberID = member.localMemberID else {
            check(false, "P3 six-node member identity")
            return
        }
        check(host.sendLog("status", to: memberID, at: 0.2), "P3 six-node noncritical send")
    }
    let ethernetLogs = paths.filter { $0.server.messages().contains { $0.kind == .log } }
    check(ethernetLogs.count == members.count
          && ethernetLogs.allSatisfy { $0.server.messages().contains { $0.kind == .log } },
          "P3 six-node logs use each member's preferred path without cross-member fanout")
    check(members.allSatisfy { $0.localSnapshot?.station != nil && $0.localSnapshot?.isReady == false }
          && host.pathSnapshots(for: transportTestMember).filter { $0.state == .available }.count == 3,
          "P3 six-node critical updates keep all fifteen software paths independent")
}

func matchRoomMultilinkReviewRejoinRollbackTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let original = transportTestAttach(host, member, .ethernet)
    var match = transportTestReadyMatch(host, member)
    match.revision = .max
    guard let terminal = match.sealed() else {
        check(false, "P3 rejoin rollback state fixture")
        return
    }
    check(transportTestUpdate(host, terminal, kind: .matchStart, at: 0.2),
          "P3 rejoin rollback reaches a participating maximum-revision match")
    original.client.onClose?("injectedOneWayLoss")
    let paths = host.pathSnapshots(for: transportTestMember)
    let state = host.confirmedState?.canonicalEncoding()
    let rejected = transportTestAttach(host, member, .ethernet, instance: 2)
    check(original.server.closeCount == 0
          && host.pathSnapshots(for: transportTestMember) == paths
          && host.confirmedState?.canonicalEncoding() == state,
          "P3 failed rejoin rolls back endpoint replacement as well as aggregator state: close=\(original.server.closeCount) before=\(paths) after=\(host.pathSnapshots(for: transportTestMember)) stateEqual=\(host.confirmedState?.canonicalEncoding() == state)")
    check(rejected.server.messages().contains(where: {
        if case .rejection = $0.body { return true }
        return false
    }), "P3 failed rejoin writes its Rejection before closing the candidate")
}

func matchRoomMultilinkReviewCandidateConfirmationTests() {
    let pendingHost = transportTestHost()
    let pendingMember = transportTestMemberAdapter()
    let initial = transportTestAttach(pendingHost, pendingMember, .ethernet)
    initial.client.drop()
    let pending = MultilinkMemoryConnection()
    pendingMember.attach(pending, kind: .bluetooth, instanceID: 2, at: 0.1)
    check(pending.messages().contains { $0.kind == .rejoin }
          && !pendingMember.pathSnapshots().contains {
              $0.link.kind == .bluetooth && $0.link.instanceID == 2 && $0.state == .available
          }, "P3 a rejoin candidate is unavailable until a valid JoinAccept arrives")

    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let ethernet = transportTestAttach(host, member, .ethernet)
    let wifiClient = MultilinkMemoryConnection()
    let wifiServer = MultilinkMemoryConnection()
    host.attach(wifiServer, kind: .wifi, instanceID: 1, at: 0)
    member.attach(wifiClient, kind: .wifi, instanceID: 1, at: 0)
    guard let delayedRequest = wifiClient.writes.first else {
        check(false, "P3 delayed candidate request fixture")
        return
    }
    wifiServer.onFrame?(delayedRequest)
    guard let delayedAccept = wifiServer.writes.first(where: {
        guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode($0) else { return false }
        return message.kind == .joinAccept
    }) else {
        check(false, "P3 delayed candidate confirmation fixture")
        return
    }
    ethernet.client.drop()
    _ = transportTestAttach(host, member, .ethernet, instance: 2)
    check(member.localSnapshot?.attachmentID == 2, "P3 delayed candidate fixture completes the newer rejoin")
    wifiClient.onFrame?(delayedAccept)
    check(wifiClient.closeCount == 1 && !member.pathSnapshots().contains {
        $0.link.kind == .wifi && $0.state == .available
    }, "P3 an old confirmation cannot register a stale candidate or displace a healthy path: close=\(wifiClient.closeCount) paths=\(member.pathSnapshots()) effects=\(member.localSnapshot as Any)")
    let writes = wifiClient.writes.count
    transportTestAt(0.4) { member.poll(at: 0.4) }
    check(wifiClient.writes.count == writes,
          "P3 a rejected old candidate cannot carry fresh heartbeat proofs")
}

func matchRoomMultilinkReviewHandshakeHistoryTests() {
    let host = transportTestHost(dedupWindow: 1)
    let member = transportTestMemberAdapter()
    let other = transportTestThirdMember()
    _ = transportTestAttach(host, member, .ethernet)
    var otherLink = transportTestAttach(host, other, .ethernet)
    for instance in UInt64(2)...9 {
        otherLink.client.drop()
        otherLink = transportTestAttach(host, other, .ethernet, instance: instance)
    }
    _ = transportTestAttach(host, member, .wifi)
    check(member.pathSnapshots().contains {
        $0.link.kind == .wifi && $0.state == .available
    }, "P3 another member's reconnects cannot evict the current attachment's confirmation history")
}

func matchRoomMultilinkReviewStopTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    _ = transportTestAttach(host, member, .ethernet)
    host.stop()
    let hostCandidate = MultilinkMemoryConnection()
    host.attach(hostCandidate, kind: .wifi, instanceID: 2, at: 0.1)
    let state = host.confirmedState!.assigning(transportTestMember, to: .red2)!
    let incident = MatchRoomMultilinkProtocol.Incident(roomID: host.roomID, originMemberID: .host,
        originMembershipID: transportTestMembership(1), incidentSequence: 1)
    check(hostCandidate.closeCount == 1 && host.activeConnectionCount == 0
          && !host.update(state, kind: .station, at: 0.1)
          && !host.sendLog("stopped", to: transportTestMember, at: 0.1)
          && !host.sendEmergency(incident, at: 0.1),
          "P3 host stop is terminal for updates, sends and new endpoints")
    member.stop()
    let memberCandidate = MultilinkMemoryConnection()
    member.attach(memberCandidate, kind: .wifi, instanceID: 2, at: 0.1)
    let memberIncident = MatchRoomMultilinkProtocol.Incident(roomID: host.roomID,
        originMemberID: transportTestMember, originMembershipID: transportTestMembership(2), incidentSequence: 1)
    check(memberCandidate.closeCount == 1 && member.activeConnectionCount == 0
          && !member.send(.log, body: .data(Data("stopped".utf8)), at: 0.1)
          && !member.sendEmergency(memberIncident, at: 0.1),
          "P3 member stop is terminal for ordinary sends, incidents and new endpoints")
}

func matchRoomMultilinkAdapterRevisionLimitTests() {
    let host = transportTestHost()
    guard var state = host.confirmedState else {
        check(false, "P3 revision-limit state fixture")
        return
    }
    state.revision = .max
    guard let sealed = state.sealed() else {
        check(false, "P3 revision-limit seal fixture")
        return
    }
    check(host.update(sealed, kind: .snapshot, at: 0), "P3 accepts a sealed maximum revision snapshot")
    let member = transportTestMemberAdapter()
    transportTestAttach(host, member, .ethernet)
    check(member.localMemberID == nil && host.confirmedState?.revision == .max,
          "P3 a full revision sequence rejects new membership without overflowing")

    let removalHost = transportTestHost()
    let removed = transportTestMemberAdapter()
    let original = transportTestAttach(removalHost, removed, .ethernet)
    guard var full = removalHost.confirmedState else {
        check(false, "P3 revision-limit removal fixture")
        return
    }
    full.revision = .max
    guard let sealed = full.sealed() else {
        check(false, "P3 revision-limit removal seal fixture")
        return
    }
    _ = removalHost.update(sealed, kind: .snapshot, at: 0.1)
    removalHost.removePeer(transportTestMember)
    check(original.server.closeCount == 0
          && removalHost.peerSnapshot(for: transportTestMember) != nil
          && removalHost.confirmedState?.assignments.contains(where: { $0.memberID == transportTestMember }) == true,
          "P3 revision exhaustion rejects member removal without half-committing connections or roster")
}

func matchRoomMultilinkAdapterLifecycleTests() {
    let host = transportTestHost()
    let member = transportTestMemberAdapter()
    let paths = MatchRoomMultilinkPath.Kind.allCases.map { transportTestAttach(host, member, $0) }
    host.removePeer(transportTestMember)
    check(paths.allSatisfy { $0.server.closeCount == 1 }
          && host.pathSnapshots(for: transportTestMember).isEmpty,
          "P3 explicit member removal closes every registered connection")

    let malformedHost = transportTestHost()
    let malformedMember = transportTestMemberAdapter()
    let ethernet = transportTestAttach(malformedHost, malformedMember, .ethernet)
    let wifi = transportTestAttach(malformedHost, malformedMember, .wifi)
    _ = transportTestAttach(malformedHost, malformedMember, .bluetooth)
    guard var corrupted = wifi.server.writes.first else {
        check(false, "P3 malformed frame fixture")
        return
    }
    corrupted[corrupted.count - 1] ^= 1
    wifi.server.onFrame?(corrupted)
    check(wifi.server.closeCount == 1 && ethernet.server.closeCount == 0
          && malformedHost.pathSnapshots(for: transportTestMember).filter { $0.state == .available }.count == 2,
          "P3 a malformed associated frame closes only its own path")

    let unassociated = MultilinkMemoryConnection()
    malformedHost.attach(unassociated, kind: .ethernet, instanceID: 9, at: 0)
    let message = MatchRoomMultilinkProtocol.Message(direction: .memberToHost,
        key: .init(roomID: malformedHost.roomID, senderID: transportTestMember,
                   membershipID: transportTestMembership(2), attachmentID: 1, messageID: 1),
        kind: .log, revision: 0, stateFingerprint: 0, body: .data(Data("not-a-handshake".utf8)))
    let data = try! MatchRoomMultilinkCodec.encode(.ordinary(message))
    unassociated.onFrame?(data)
    check(unassociated.closeCount == 1,
          "P3 ordinary traffic before handshake cannot leave an unbounded pending connection")
}
