import Foundation
import DSCore

// ADR-0031 P0：测试目录专用的确定性多路房间仿真。生产协议、UI 与机器人控制不接线。

private func multilinkID(_ value: Int) -> MatchRoomMemberID {
    MatchRoomMemberID(rawValue: UInt32(value))
}

private func multilinkPackets(_ fixture: MatchRoomMultilinkSixNodeFixture,
                              _ body: () -> Void) -> [MatchRoomMultilinkPacket] {
    fixture.network.packetsSent.removeAll(keepingCapacity: true)
    body()
    return fixture.network.packetsSent
}

func matchRoomMultilinkRoutingTests() {
    let fixture = MatchRoomMultilinkSixNodeFixture(seed: 7)
    fixture.deliverAll()
    check(fixture.nodes.count == 6, "P0 fixture contains one host and five members")
    check(fixture.nodes.map(\.memberID) == (1...6).map { MatchRoomMemberID(rawValue: UInt32($0)) },
          "member identities are stable and ordered")
    check(fixture.nodes.allSatisfy { $0.station == nil && !$0.isReady },
          "host and every first join begin unassigned and not Ready")
    check(fixture.nodes.allSatisfy { $0.stage == .inRoom },
          "all six nodes accepted the room before the scenario starts")
    check(fixture.node(1).isHost && fixture.nodes.dropFirst().allSatisfy { !$0.isHost },
          "host identity comes from room membership")
    check(fixture.node(2).device.os.family == "windows" && fixture.node(2).device.os.version == "10.0.19045",
          "Windows 10 report retains its measured version")
    check(fixture.node(3).device.os.version == "10.0.26200",
          "Windows version is not inferred from a marketing name")
    check(fixture.node(4).device.os.distribution == "Ubuntu", "Linux distribution remains explicit")

    for member in 2...6 {
        let id = MatchRoomMemberID(rawValue: UInt32(member))
        check(fixture.availableLinks(for: id) == Set(MatchRoomMultilinkLinkKind.allCases),
              "member \(member) keeps ethernet, wifi and bluetooth online together")
    }

    for kind in MatchRoomMultilinkMessageKind.allCases where kind.isCritical {
        let packets = multilinkPackets(fixture) {
            fixture.send(kind, from: .host, to: MatchRoomMemberID(rawValue: 2), at: 1)
        }
        check(packets.count == 3, "critical \(kind) uses all three available links")
        check(Set(packets.map(\.linkKind)) == Set(MatchRoomMultilinkLinkKind.allCases),
              "critical \(kind) has one copy per physical room link")
        check(Set(packets.map(\.message.key)).count == 1,
              "critical \(kind) copies share one message identity")
    }

    fixture.setLink(.ethernet, for: multilinkID(2), available: false)
    let twoLinkPackets = multilinkPackets(fixture) {
        fixture.send(.heartbeat, from: .host, to: multilinkID(2), at: 2)
    }
    check(Set(twoLinkPackets.map(\.linkKind)) == [.wifi, .bluetooth],
          "two remaining links are both used after ethernet exits")
    check(fixture.node(2).localAbortReason == nil && fixture.node(2).participatingMatchID == fixture.node(1).participatingMatchID,
          "single-link loss alone does not abort the local match")

    fixture.setLink(.wifi, for: multilinkID(2), available: false)
    let oneLinkPackets = multilinkPackets(fixture) {
        fixture.send(.ready, from: multilinkID(2), to: .host, at: 3)
    }
    check(oneLinkPackets.map(\.linkKind) == [.bluetooth], "the sole remaining bluetooth link is used")

    fixture.setLink(.ethernet, for: multilinkID(2), available: true)
    fixture.setLink(.wifi, for: multilinkID(2), available: true)
    for (offline, expected) in [(Set<MatchRoomMultilinkLinkKind>(), MatchRoomMultilinkLinkKind.ethernet),
                                ([.ethernet], .wifi), ([.ethernet, .wifi], .bluetooth)] {
        for kind in offline { fixture.setLink(kind, for: multilinkID(2), available: false) }
        let logs = multilinkPackets(fixture) {
            fixture.send(.log, from: .host, to: multilinkID(2), at: 4)
            fixture.send(.diagnostic, from: .host, to: multilinkID(2), at: 4)
        }
        check(logs.count == 2 && logs.allSatisfy { $0.linkKind == expected },
              "noncritical traffic selects \(expected) when \(offline) are unavailable")
    }

    let robotBefore = fixture.node(2).robot
    check(robotBefore.connection == .unknown && robotBefore.linkKind == .unknown,
          "unknown robot state is explicit rather than inferred from room links")
    fixture.setRobotReport(for: multilinkID(2), connection: .connected, linkKind: .wifi)
    check(fixture.availableLinks(for: multilinkID(2)) == [.bluetooth],
          "robot wifi report does not recreate a room wifi link")
    fixture.setLink(.bluetooth, for: multilinkID(2), available: false)
    check(fixture.node(2).robot.connection == .connected && fixture.node(2).robot.linkKind == .wifi,
          "room link loss does not overwrite the independent robot report")

    let replayA = MatchRoomMultilinkSixNodeFixture(seed: 0xBEEF)
    let replayB = MatchRoomMultilinkSixNodeFixture(seed: 0xBEEF)
    check(replayA.network.queuedPackets == replayB.network.queuedPackets,
          "the same seed reproduces every initial packet, identity, link and delivery deadline")
    let different = MatchRoomMultilinkSixNodeFixture(seed: 0xF00D)
    check(replayA.network.queuedPackets != different.network.queuedPackets,
          "the injected seed actually controls the simulated schedule")
}


private func multilinkState(_ host: MatchRoomMultilinkNode, kind: MatchRoomMultilinkMessageKind = .station,
                            revision: UInt64, fingerprint: String,
                            matchID: MatchRoomMatchID? = nil) -> MatchRoomMultilinkMessage {
    var message = host.makeMessage(kind)
    message.revision = revision
    message.stateFingerprint = fingerprint
    message.matchID = matchID
    let assignments = (1...6).map {
        MatchRoomMultilinkStationAssignment(memberID: multilinkID($0), station: nil)
    }
    message.payload = .state(MatchRoomMultilinkStatePayload(revision: revision, fingerprint: fingerprint,
                                                             matchID: matchID, assignments: assignments,
                                                             readyMembers: []))
    return message
}

func matchRoomMultilinkReplicationTests() {
    let fixture = MatchRoomMultilinkSixNodeFixture(seed: 11)
    fixture.deliverAll()
    let host = fixture.node(1)
    let member = fixture.node(2)
    let joinFreshness = member.lastFreshPeerAt[.host]
    let duplicateBaseline = member.duplicateMessageCount
    let old = multilinkState(host, revision: 1, fingerprint: "1:lobby")
    let new = multilinkState(host, revision: 2, fingerprint: "2:armed",
                             matchID: MatchRoomMatchID(rawValue: 1))
    fixture.network.send(old, from: .host, to: member.memberID, at: 1)
    fixture.network.send(new, from: .host, to: member.memberID, at: 1)

    check(fixture.deliverFirst(where: { $0.message.key == new.key && $0.linkKind == .ethernet }, at: 1.1) != nil,
          "the newest valid replica arrives first")
    check(member.revision == 2 && member.stateFingerprint == "2:armed",
          "first valid newer state is applied immediately")
    let applications = member.stateApplicationCount
    check(fixture.deliverFirst(where: { $0.message.key == new.key && $0.linkKind == .wifi }, at: 1.2) != nil,
          "a duplicate arrives on another link")
    check(member.duplicateMessageCount == duplicateBaseline + 1 && member.stateApplicationCount == applications,
          "an exact duplicate does not execute the state twice")
    check(fixture.deliverFirst(where: { $0.message.key == old.key && $0.linkKind == .bluetooth }, at: 1.3) != nil,
          "the delayed old state arrives after the new state")
    check(member.revision == 2 && member.staleMessageCount == 1,
          "late old revision is classified stale and cannot overwrite current state")
    check(member.lastFreshPeerAt[.host] == joinFreshness,
          "ordinary valid state traffic does not refresh peer presence")

    var foreign = multilinkState(host, revision: 3, fingerprint: "3:foreign")
    foreign.key.roomID = MatchRoomID(rawValue: 99)
    fixture.network.send(foreign, from: .host, to: member.memberID, at: 2)
    _ = fixture.deliverFirst(where: { $0.message.key == foreign.key }, at: 2.1)
    check(member.revision == 2 && member.rejectedMessageCount == 1,
          "a foreign room frame is rejected before duplicate or revision handling")

    var conflict = new
    conflict.stateFingerprint = "2:conflict"
    if case .state(var payload) = conflict.payload {
        payload.fingerprint = "2:conflict"
        conflict.payload = .state(payload)
    }
    fixture.network.send(conflict, from: .host, to: member.memberID, at: 3)
    _ = fixture.deliverFirst(where: { $0.message.key == conflict.key && $0.message.stateFingerprint == "2:conflict" }, at: 3.1)
    check(member.localAbortReason == "inconsistentState" && member.stage == .waitingReconnect,
          "the same message key with different content fails closed")
    check(member.stateApplicationCount == applications,
          "conflicting content never overwrites the accepted state")
}

func matchRoomMultilinkFreshnessTests() {
    let fixture = MatchRoomMultilinkSixNodeFixture(seed: 13)
    fixture.deliverAll()
    let host = fixture.node(1)
    let member = fixture.node(2)
    let initialFreshness = member.lastFreshPeerAt[.host]

    fixture.send(.heartbeat, from: .host, to: member.memberID, at: 1)
    _ = fixture.deliverFirst(where: { $0.message.kind == .heartbeat && $0.linkKind == .ethernet }, at: 1.0)
    check(member.lastFreshPeerAt[.host] == initialFreshness,
          "a first heartbeat without an echo does not refresh presence")

    fixture.send(.heartbeat, from: member.memberID, to: .host, at: 1.1)
    _ = fixture.deliverFirst(where: { $0.message.kind == .heartbeat && $0.linkKind == .wifi
        && $0.from == member.memberID && $0.to == .host }, at: 1.1)
    check(host.lastFreshPeerAt[member.memberID] == 1.1,
          "a current echo refreshes the host's proof for this member")

    fixture.send(.heartbeat, from: .host, to: member.memberID, at: 1.2)
    let fresh = fixture.network.packetsSent.last { $0.message.kind == .heartbeat }!.message
    _ = fixture.deliverFirst(where: { $0.message.key == fresh.key && $0.linkKind == .ethernet }, at: 1.2)
    check(member.lastFreshPeerAt[.host] == 1.2,
          "the round-trip echo refreshes the member using its own monotonic clock")
    let freshCount = member.freshHeartbeatCount

    _ = fixture.deliverFirst(where: { $0.message.key == fresh.key && $0.linkKind == .wifi }, at: 1.3)
    check(member.lastFreshPeerAt[.host] == 1.2 && member.freshHeartbeatCount == freshCount,
          "the same heartbeat on a second link cannot refresh presence twice")

    fixture.send(.heartbeat, from: .host, to: member.memberID, at: 1.4)
    let newer = fixture.network.packetsSent.last { $0.message.kind == .heartbeat }!.message
    _ = fixture.deliverFirst(where: { $0.message.key == newer.key }, at: 1.4)
    _ = fixture.deliverFirst(where: { $0.message.key == fresh.key && $0.linkKind == .bluetooth }, at: 1.5)
    check(member.lastFreshPeerAt[.host] == 1.4,
          "a lower delayed heartbeat cannot refresh after a newer sequence")

    fixture.send(.heartbeat, from: .host, to: member.memberID, at: 4.0)
    let expired = fixture.network.packetsSent.last { $0.message.kind == .heartbeat }!.message
    _ = fixture.deliverFirst(where: { $0.message.key == expired.key }, at: 4.0)
    check(member.lastFreshPeerAt[.host] == 1.4,
          "a new sequence carrying an expired echo is still not fresh")

    var wrongAttachment = fresh
    wrongAttachment.key.attachmentID = 99
    if case .heartbeat(var heartbeat) = wrongAttachment.payload {
        heartbeat.attachmentID = 99
        wrongAttachment.payload = .heartbeat(heartbeat)
    }
    fixture.network.send(wrongAttachment, from: .host, to: member.memberID, at: 4.1)
    _ = fixture.deliverFirst(where: { $0.message.key == wrongAttachment.key }, at: 4.1)
    check(member.lastFreshPeerAt[.host] == 1.4,
          "an old or foreign attachment cannot refresh presence")
}


func matchRoomMultilinkEmergencyTests() {
    for originIndex in [1, 2, 6] {
        let fixture = MatchRoomMultilinkSixNodeFixture(seed: UInt64(100 + originIndex))
        fixture.deliverAll()
        fixture.network.packetsSent.removeAll()
        fixture.network.events.removeAll()
        let origin = fixture.node(originIndex)
        check(origin.station == nil && !origin.isReady,
              "origin \(originIndex) needs neither station nor Ready for room emergency")

        fixture.triggerEmergency(from: origin.memberID, at: 5)
        check(origin.emergencyLatched && origin.localAbortReason == "roomEmergency",
              "origin \(originIndex) disables, aborts and latches locally without waiting for delivery")
        check(origin.emergencyApplyCount == 1, "origin \(originIndex) applies its incident once")
        check(fixture.network.events.first == .localLatch(origin.memberID),
              "origin \(originIndex) local latch precedes every network operation")
        let expectedInitialPackets = originIndex == 1 ? 15 : 3
        check(fixture.network.packetsSent.count == expectedInitialPackets,
              "origin \(originIndex) emits only over available star-topology room links")
        if originIndex != 1 {
            check(fixture.nodes.dropFirst().filter { $0.memberID != origin.memberID }.allSatisfy { !$0.emergencyLatched },
                  "members cannot latch each other before the host receives and relays the incident")
        }

        if originIndex != 1 {
            _ = fixture.deliverFirst(where: {
                $0.message.kind == .emergency && $0.from == origin.memberID
                    && $0.to == .host && $0.linkKind == .bluetooth
            }, at: 5.2)
            check(fixture.node(1).emergencyLatched && fixture.node(1).emergencyApplyCount == 1,
                  "origin \(originIndex) uses its first valid bluetooth copy without waiting for ethernet or wifi")
        }
        fixture.deliverAll()
        check(fixture.nodes.allSatisfy { $0.emergencyLatched && $0.emergencyApplyCount == 1 },
              "origin \(originIndex) reaches all six nodes with exactly one local application each")
        check(fixture.nodes.allSatisfy { $0.localAbortReason == "roomEmergency" },
              "origin \(originIndex) aborts every local match through the emergency semantics")

        let member = fixture.node(2)
        guard let relay = fixture.network.packetsSent.last(where: {
            $0.message.kind == .emergency && $0.from == .host && $0.to == member.memberID
        })?.message else {
            check(false, "origin \(originIndex) produced a host relay for duplicate testing")
            continue
        }
        fixture.network.send(relay, from: .host, to: member.memberID, at: 6)
        fixture.deliverAll()
        check(member.emergencyLatched && member.emergencyApplyCount == 1,
              "origin \(originIndex) duplicate relay neither unlocks nor reapplies the latch")
    }

    let ordered = MatchRoomMultilinkSixNodeFixture(seed: 201)
    ordered.deliverAll()
    let member = ordered.node(6)
    for step in 0..<5 {
        ordered.send(.ready, from: member.memberID, to: .host, at: TimeInterval(step))
        ordered.deliverAll()
    }
    ordered.triggerEmergency(from: member.memberID, at: 6)
    ordered.deliverAll()
    check(ordered.nodes.allSatisfy { $0.emergencyLatched },
          "ordinary higher message IDs cannot suppress an independent emergency incident")

    let foreign = MatchRoomMultilinkSixNodeFixture(seed: 202)
    foreign.deliverAll()
    foreign.triggerEmergency(from: multilinkID(2), at: 1)
    guard var forged = foreign.network.packetsSent.first(where: { $0.message.kind == .emergency })?.message,
          case .incident(var incident) = forged.payload else {
        check(false, "foreign-room fixture has an incident")
        return
    }
    incident.roomID = MatchRoomID(rawValue: 0xFFFF)
    forged.payload = .incident(incident)
    foreign.network.send(forged, from: multilinkID(2), to: .host, at: 2)
    _ = foreign.deliverFirst(where: {
        if $0.message.key != forged.key { return false }
        if case .incident(let candidate) = $0.message.payload { return candidate.roomID.rawValue == 0xFFFF }
        return false
    }, at: 2)
    check(!foreign.node(1).emergencyLatched,
          "an incident whose payload names another room is invalid even on a valid room link")

    check(!MatchRoomMultilinkMessageKind.allCases.contains {
        ["remoteReset", "clearEmergency", "forceEnable", "setEnabled"].contains($0.rawValue)
    }, "the protocol vocabulary contains no remote reset, clear or force-enable operation")
}


func matchRoomMultilinkFailureTests() {
    let single = MatchRoomMultilinkSixNodeFixture(seed: 301)
    single.prepareMatch()
    single.startMatch(at: 1)
    single.deliverAll()
    single.exchangeHeartbeat(for: multilinkID(2), at: 2)
    single.setLink(.ethernet, for: multilinkID(2), available: false)
    single.advancePhase("transition", at: 2.5)
    single.deliverAll()
    single.exchangeHeartbeat(for: multilinkID(2), at: 3)
    check(single.node(2).participatingMatchID?.rawValue == 1 && single.node(2).localAbortReason == nil,
          "single-link exit preserves the match while remaining links prove fresh consistent state")
    check(single.node(2).currentPhase == "transition" && single.availableLinks(for: multilinkID(2)) == [.wifi, .bluetooth],
          "phase updates continue over wifi and bluetooth after ethernet disappears")

    single.setLink(.wifi, for: multilinkID(3), available: false)
    single.setLink(.ethernet, for: multilinkID(3), available: false)
    single.setLink(.bluetooth, for: multilinkID(3), available: false)
    check(single.node(3).localAbortReason == "allLinksLost" && single.node(3).stage == .waitingReconnect,
          "losing the last room link immediately disables and aborts the affected member")
    check(!single.node(3).isReady && single.node(3).participatingMatchID == nil,
          "all-link loss clears Ready and local participation")
    check(single.node(1).presenceByPeer[multilinkID(3)] == .offline,
          "host marks the fully disconnected member offline")
    check(single.node(2).participatingMatchID?.rawValue == 1 && single.node(2).localAbortReason == nil,
          "one member's total loss does not magically interrupt a healthy peer")

    let silent = MatchRoomMultilinkSixNodeFixture(seed: 302)
    silent.deliverAll()
    let silentMember = silent.node(4)
    silent.send(.heartbeat, from: .host, to: silentMember.memberID, at: 1)
    let replay = silent.network.packetsSent.last { $0.message.kind == .heartbeat }!.message
    silent.poll(at: 6)
    check(silentMember.localAbortReason == "heartbeatExpired" && silentMember.stage == .waitingReconnect,
          "a silent room with no fresh proof disables and aborts at the injected deadline")
    let expiredFreshness = silentMember.lastFreshPeerAt[.host]
    silent.network.send(replay, from: .host, to: silentMember.memberID, at: 6)
    silent.deliverAll()
    check(silentMember.lastFreshPeerAt[.host] == expiredFreshness && silentMember.stage == .waitingReconnect,
          "a heartbeat replay after expiry cannot revive presence or the aborted match")

    let inconsistent = MatchRoomMultilinkSixNodeFixture(seed: 306)
    inconsistent.prepareMatch()
    inconsistent.startMatch(at: 1)
    inconsistent.deliverAll()
    inconsistent.exchangeHeartbeat(for: multilinkID(2), at: 2)
    inconsistent.advancePhase("transition", at: 2.5)
    inconsistent.send(.heartbeat, from: .host, to: multilinkID(2), at: 2.6)
    _ = inconsistent.deliverFirst(where: {
        $0.message.kind == .heartbeat && $0.to == multilinkID(2) && $0.linkKind == .ethernet
    }, at: 2.6)
    check(inconsistent.node(2).localAbortReason == "inconsistentState"
          && inconsistent.node(2).stage == .waitingReconnect,
          "a fresh heartbeat confirming a different active-match state fails closed despite available links")

    let rejoined = MatchRoomMultilinkSixNodeFixture(seed: 303)
    rejoined.prepareMatch()
    rejoined.startMatch(at: 1)
    rejoined.deliverAll()
    let oldStart = rejoined.network.packetsSent.last {
        $0.message.kind == .matchStart && $0.to == multilinkID(2)
    }!.message
    let oldAttachment = rejoined.node(2).attachmentID
    for link in MatchRoomMultilinkLinkKind.allCases {
        rejoined.setLink(link, for: multilinkID(2), available: false)
    }
    check(rejoined.reconnect(multilinkID(2), links: [.wifi, .bluetooth], at: 10),
          "a member can explicitly reconnect over the remaining links")
    rejoined.deliverAll()
    check(rejoined.node(2).stage == .inRoom && rejoined.node(2).attachmentID != oldAttachment,
          "reconnect creates a fresh attachment")
    check(!rejoined.node(2).isReady && rejoined.node(2).participatingMatchID == nil,
          "reconnect clears Ready and never resumes the running match")
    check(rejoined.node(2).station == .red2,
          "reconnect retains the authoritative station")
    rejoined.network.send(oldStart, from: .host, to: multilinkID(2), at: 11)
    rejoined.deliverAll()
    check(rejoined.node(2).participatingMatchID == nil && !rejoined.node(2).isReady,
          "a delayed old match-start frame cannot rejoin the match after reconnect")

    let partition = MatchRoomMultilinkSixNodeFixture(seed: 304)
    partition.deliverAll()
    for link in MatchRoomMultilinkLinkKind.allCases {
        partition.setLink(link, for: multilinkID(6), available: false)
    }
    partition.triggerEmergency(from: multilinkID(6), at: 5)
    partition.deliverAll()
    check(partition.node(6).emergencyLatched,
          "a fully partitioned origin still guarantees its own local latch")
    check(partition.nodes.filter { $0.memberID != multilinkID(6) }.allSatisfy { !$0.emergencyLatched },
          "total partition makes no false claim that remote nodes received the incident")
    check(partition.reconnect(multilinkID(6), links: [.bluetooth], at: 6),
          "the partitioned member reconnects over bluetooth alone")
    partition.deliverAll()
    check(partition.nodes.allSatisfy { $0.emergencyLatched },
          "stored emergency history propagates only after connectivity returns")

    let crashed = MatchRoomMultilinkSixNodeFixture(seed: 305)
    crashed.prepareMatch()
    crashed.startMatch(at: 1)
    crashed.deliverAll()
    crashed.network.packetsSent.removeAll()
    crashed.crashHost(at: 8)
    crashed.deliverAll()
    check(crashed.nodes.dropFirst().allSatisfy {
        $0.localAbortReason == "allLinksLost" && $0.stage == .waitingReconnect && !$0.emergencyLatched
    }, "host crash without a close frame still fails every member closed without inventing an emergency")
    check(crashed.network.packetsSent.isEmpty, "a crashed host emits no close, abort or other frame")
    check(!crashed.reconnect(multilinkID(2), links: [.wifi], at: 9),
          "members do not migrate authority or reconnect to a dead host")
}

func matchRoomMultilinkSessionTests() {
    let fixture = MatchRoomMultilinkSixNodeFixture(seed: 401)
    fixture.deliverAll()
    let member = fixture.node(2)
    check(!fixture.requestReady(member.memberID, ready: true, at: 1),
          "an unassigned member cannot become Ready")
    check(fixture.assign(member.memberID, to: .red2, at: 1.1), "host can explicitly assign an unassigned member")
    fixture.deliverAll()
    check(member.station == .red2 && !member.isReady, "station assignment alone does not set Ready")
    check(!fixture.requestReady(member.memberID, ready: true, at: 1.2),
          "unknown robot connection cannot satisfy the local Ready gate")
    fixture.setRobotReport(for: member.memberID, connection: .connected, linkKind: .unknown)
    check(fixture.requestReady(member.memberID, ready: true, at: 1.3),
          "direct robot evidence and an assigned station allow a Ready request")
    check(!member.isReady, "member Ready remains unconfirmed before the host snapshot")
    fixture.deliverAll()
    check(member.isReady, "host-authoritative state confirms Ready")
    check(fixture.assign(member.memberID, to: .blue1, at: 1.4), "host can move a member in the lobby")
    fixture.deliverAll()
    check(member.station == .blue1 && !member.isReady,
          "changing station revokes prior Ready consent")
    check(!fixture.startMatch(at: 2), "an unassigned and unready host cannot start a match")

    fixture.prepareMatch()
    check(fixture.startMatch(at: 3), "assigned Ready host and members can start a synchronized match")
    fixture.deliverAll()
    check(fixture.nodes.allSatisfy { $0.participatingMatchID?.rawValue == 1 && !$0.isReady },
          "start freezes participants and consumes Ready consent")

    fixture.returnDisable(member.memberID, at: 4)
    fixture.deliverAll()
    check(member.localAbortReason == "localDisable" && !member.emergencyLatched,
          "Return aborts only the local match without latching emergency")
    check(member.stage == .inRoom && fixture.node(3).participatingMatchID?.rawValue == 1,
          "Return keeps the member in the room and does not abort another car")

    fixture.abortMatch(at: 5)
    fixture.deliverAll()
    check(fixture.nodes.allSatisfy { $0.localAbortReason == "abortedByHost" && !$0.emergencyLatched },
          "host abort ends the room match without manufacturing an emergency latch")

    let stopped = MatchRoomMultilinkSixNodeFixture(seed: 402)
    stopped.prepareMatch()
    stopped.startMatch(at: 1)
    stopped.deliverAll()
    stopped.triggerEmergency(from: .host, at: 2)
    stopped.deliverAll()
    check(stopped.nodes.allSatisfy { $0.localAbortReason == "roomEmergency" && $0.emergencyLatched },
          "emergency remains semantically distinct from Return and host abort")
    check(!stopped.requestReady(multilinkID(2), ready: true, at: 3),
          "an emergency-latched member cannot become Ready")
}
