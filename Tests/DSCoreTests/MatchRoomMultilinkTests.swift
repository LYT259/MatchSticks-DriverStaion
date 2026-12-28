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

/// #562 定向用：一对已互认 membership / attachment 的房主与成员，窗口与命令结果容量可调
private func multilinkReplayPair(replayWindow: Int, commandResults: Int, receivedRanges: Int = 256,
                                 memberIndex: Int = 2)
    -> (host: MatchRoomMultilinkNode, member: MatchRoomMultilinkNode) {
    let roomID = MatchRoomID(rawValue: 0x6162_6364_6566_6768)
    let device = MatchRoomMultilinkDevice(deviceID: "replay-window", displayName: "Replay Window",
                                          os: MatchRoomMultilinkOS(family: "sim", version: "1", distribution: nil))
    let host = MatchRoomMultilinkNode(roomID: roomID, memberID: .host, membershipID: "host-membership", device: device,
                                      stage: .inRoom, replayWindowCapacity: replayWindow,
                                      commandResultCapacity: commandResults, receivedRangeCapacity: receivedRanges)
    let member = MatchRoomMultilinkNode(roomID: roomID, memberID: multilinkID(memberIndex),
                                        membershipID: "member-\(memberIndex)-membership",
                                        device: device, stage: .inRoom, replayWindowCapacity: replayWindow,
                                        commandResultCapacity: commandResults, receivedRangeCapacity: receivedRanges)
    host.membershipByPeer[member.memberID] = member.membershipID
    host.attachmentByPeer[member.memberID] = member.attachmentID
    member.membershipByPeer[.host] = host.membershipID
    member.attachmentByPeer[.host] = host.attachmentID
    return (host, member)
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

    // #562：ADR-0031 §2 有界滑动窗口。按（发送者、membership、attachment）隔离，随高水位前移；
    // 窗口内重复键返回首次结果，窗口外旧消息不执行。这里用容量 4 / 2 把每种情形钉死。
    do {
        let pair = multilinkReplayPair(replayWindow: 4, commandResults: 2)
        let host = pair.host
        let member = pair.member
        var clock: TimeInterval = 10
        func deliver(_ message: MatchRoomMultilinkMessage, to node: MatchRoomMultilinkNode) {
            clock += 0.01
            node.receive(message, from: message.key.senderID, on: .ethernet, at: clock)
        }
        func readyCommand(_ ready: Bool, from sender: MatchRoomMultilinkNode) -> MatchRoomMultilinkMessage {
            var message = sender.makeMessage(.ready)
            message.payload = .readyRequest(ready)
            return message
        }
        func result(_ id: UInt64, _ outcome: MatchRoomMultilinkCommandResult.Outcome, _ revision: UInt64) -> MatchRoomMultilinkCommandResult {
            MatchRoomMultilinkCommandResult(messageID: id, outcome: outcome, revision: revision, stateFingerprint: "\(revision)")
        }
        let peer = member.memberID

        // 两条 Ready 命令按序到达并执行，各自留下当时的权威处理结果
        let readyOn = readyCommand(true, from: member)
        let readyOff = readyCommand(false, from: member)
        deliver(readyOn, to: host)
        host.revision = 7
        host.stateFingerprint = "7"
        host.settleCommandResult(from: peer, messageID: readyOn.key.messageID)
        deliver(readyOff, to: host)
        host.revision = 8
        host.stateFingerprint = "8"
        host.settleCommandResult(from: peer, messageID: readyOff.key.messageID)
        check(host.acceptedMessageCount == 2 && host.staleMessageCount == 0,
              "first copies of two ready commands execute once each")
        check(host.replayWindowState(for: peer)?.retainedCommands[1]?.commandResult == result(1, .applied, 7)
              && host.replayWindowState(for: peer)?.retainedCommands[2]?.commandResult == result(2, .applied, 8),
              "each command keeps the authoritative result of its first processing")

        // 窗口内重复：不执行，返回首次结果
        deliver(readyOn, to: host)
        check(host.acceptedMessageCount == 2 && host.duplicateMessageCount == 1
              && host.lastReplayedCommandResult == result(1, .applied, 7),
              "in-window duplicate command is not executed again and returns its first result")

        // 窗口内合法乱序（4 先到、3 后到）：两条都进入业务门禁并执行
        let third = member.makeMessage(.safetyState)
        let fourth = member.makeMessage(.safetyState)
        deliver(fourth, to: host)
        deliver(third, to: host)
        check(host.acceptedMessageCount == 4 && host.staleMessageCount == 0
              && host.replayWindowState(for: peer)?.highWaterMessageID == 4,
              "legitimate in-window reordering still reaches the business gates")

        // 推进到高水位 10：窗口 (6, 10]，只留最后 4 份副本；6 号留在途不发
        var inFlight: MatchRoomMultilinkMessage?
        for _ in 0..<6 {
            let message = member.makeMessage(.safetyState)
            if message.key.messageID == 6 { inFlight = message } else { deliver(message, to: host) }
        }
        let slid = host.replayWindowState(for: peer)
        let slidKeys = slid?.entries.keys.sorted() ?? []
        check(slid?.highWaterMessageID == 10 && slid?.entries.count == 4 && slidKeys == [7, 8, 9, 10],
              "window slides with the high-water mark and keeps only the last 4 copies (\(slidKeys))")

        let accepted = host.acceptedMessageCount
        // 出窗、此前到达过的命令重放：不执行，返回首次结果
        deliver(readyOn, to: host)
        check(host.acceptedMessageCount == accepted && host.duplicateMessageCount == 2
              && host.lastReplayedCommandResult == result(1, .applied, 7),
              "evicted ready command replayed outside the window returns its first result and does not execute")
        // 出窗、此前到达过的普通消息副本：按重复处理，不执行，也没有结果可返回
        deliver(third, to: host)
        check(host.acceptedMessageCount == accepted && host.duplicateMessageCount == 3
              && host.lastReplayedCommandResult == nil,
              "evicted ordinary copy outside the window is a duplicate, never a new message")
        // 出窗、从未到达的旧消息：只记迟到
        if let inFlight {
            deliver(inFlight, to: host)
            check(host.acceptedMessageCount == accepted && host.staleMessageCount == 1 && host.outsideWindowCount == 1,
                  "old message that never arrived is recorded late and is not executed")
            // 同一条迟到消息经另一条链路再到：它已经到达过，按重复处理
            deliver(inFlight, to: host)
            check(host.acceptedMessageCount == accepted && host.staleMessageCount == 1 && host.duplicateMessageCount == 4,
                  "a second copy of a message already recorded late is a duplicate, not late again")
        } else {
            check(false, "in-flight message 6 was kept back")
        }

        // 命令结果也淘汰后（容量 2）：旧命令重放仍不执行，只是不再附带结果
        deliver(readyCommand(true, from: member), to: host)
        deliver(readyCommand(false, from: member), to: host)
        check(host.replayWindowState(for: peer)?.retainedCommands.count == 2
              && host.replayWindowState(for: peer)?.retainedCommands[11]?.commandResult?.messageID == 11,
              "retained command results stay bounded and drop the oldest first")
        let acceptedAfterMore = host.acceptedMessageCount
        deliver(readyOn, to: host)
        check(host.acceptedMessageCount == acceptedAfterMore && host.lastReplayedCommandResult == nil
              && host.duplicateMessageCount == 5,
              "command whose result was also evicted is still never executed again")
        let staleSoFar = host.staleMessageCount

        // 不同发送者互不挤占：成员 3 的一条命令不会被成员 2 的 150 条消息挤出窗口
        let other = multilinkReplayPair(replayWindow: 4, commandResults: 2, memberIndex: 3).member
        host.membershipByPeer[other.memberID] = other.membershipID
        host.attachmentByPeer[other.memberID] = other.attachmentID
        host.revision = 20
        host.stateFingerprint = "20"
        let otherCommand = readyCommand(true, from: other)
        deliver(otherCommand, to: host)
        host.settleCommandResult(from: other.memberID, messageID: otherCommand.key.messageID)
        let acceptedBeforeFlood = host.acceptedMessageCount
        let duplicatesBeforeFlood = host.duplicateMessageCount
        for _ in 0..<150 { deliver(member.makeMessage(.safetyState), to: host) }
        deliver(otherCommand, to: host)
        check(host.acceptedMessageCount == acceptedBeforeFlood + 150 && host.duplicateMessageCount == duplicatesBeforeFlood + 1
              && host.staleMessageCount == staleSoFar && host.lastReplayedCommandResult == result(1, .applied, 20),
              "another member's traffic never evicts this member's command from its own window")

        // 同一成员换 attachment（重连）：旧序列的记录不带入新序列，新序列从 1 号重新开始
        let oldAttachmentFrame = third
        member.beginAttachment()
        host.attachmentByPeer[peer] = member.attachmentID
        let acceptedBeforeRejoin = host.acceptedMessageCount
        let rejectedBeforeRejoin = host.rejectedMessageCount
        deliver(member.makeMessage(.safetyState), to: host)
        check(host.acceptedMessageCount == acceptedBeforeRejoin + 1 && host.staleMessageCount == staleSoFar
              && host.replayWindowState(for: peer)?.attachmentID == member.attachmentID
              && host.replayWindowState(for: peer)?.highWaterMessageID == 1,
              "a new attachment starts a fresh window instead of inheriting the old high-water mark")
        deliver(oldAttachmentFrame, to: host)
        check(host.rejectedMessageCount == rejectedBeforeRejoin + 1 && host.acceptedMessageCount == acceptedBeforeRejoin + 1,
              "a frame from the previous attachment is rejected before any replay handling")
    }

    // #562：同键不同载荷在窗口内外都失能中止；重复的开赛 / 中止命令不重复产生副作用
    do {
        var clock: TimeInterval = 20
        func deliver(_ message: MatchRoomMultilinkMessage, to node: MatchRoomMultilinkNode) {
            clock += 0.01
            node.receive(message, from: message.key.senderID, on: .ethernet, at: clock)
        }

        let conflict = multilinkReplayPair(replayWindow: 4, commandResults: 2)
        let original = conflict.member.makeMessage(.ready)
        var altered = original
        altered.revision &+= 1
        deliver(original, to: conflict.host)
        deliver(altered, to: conflict.host)
        check(conflict.host.localAbortReason == "inconsistentState" && conflict.host.acceptedMessageCount == 1,
              "same key with different content inside the window fails closed")
        for _ in 0..<6 { deliver(conflict.member.makeMessage(.safetyState), to: conflict.host) }
        conflict.host.localAbortReason = nil
        deliver(altered, to: conflict.host)
        check(conflict.host.localAbortReason == "inconsistentState" && conflict.host.acceptedMessageCount == 7,
              "same key with different content is still caught outside the window while the command result is retained")

        let stop = multilinkReplayPair(replayWindow: 4, commandResults: 2)
        let stopHost = stop.host
        let stopMember = stop.member
        stopMember.participatingMatchID = MatchRoomMatchID(rawValue: 1)
        stopMember.currentPhase = "countdown"
        var start = stopHost.makeMessage(.matchStart)
        start.matchID = MatchRoomMatchID(rawValue: 1)
        let abort = stopHost.makeMessage(.abort)
        deliver(start, to: stopMember)
        check(stopMember.currentPhase == "auto", "first match start advances the member's phase")
        stopMember.currentPhase = "countdown"
        deliver(start, to: stopMember)
        check(stopMember.currentPhase == "countdown", "duplicate match start does not act twice")
        deliver(abort, to: stopMember)
        check(stopMember.localAbortReason == "abortedByHost" && stopMember.participatingMatchID == nil,
              "first abort disables and aborts the member's match")
        stopMember.localAbortReason = nil
        stopMember.isReady = true
        deliver(abort, to: stopMember)
        check(stopMember.localAbortReason == nil && stopMember.isReady, "in-window duplicate abort has no side effect")
        for _ in 0..<6 { deliver(stopHost.makeMessage(.phase), to: stopMember) }
        deliver(abort, to: stopMember)
        check(stopMember.localAbortReason == nil && stopMember.isReady
              && stopMember.lastReplayedCommandResult?.outcome == .applied,
              "abort replayed outside the window returns its first result and never re-aborts")
    }

    // #562：有界性与乱序恢复——3000 条消息、确定性丢掉 899 条、夹着命令流量之后，
    // 窗口、命令结果与已到达区间都不越界；早已出窗的旧消息重放从不执行、也不误判冲突；
    // 仍在窗口内、此前丢失的消息迟到到达时照常进入业务门禁。
    do {
        let stress = multilinkReplayPair(replayWindow: 8, commandResults: 4, receivedRanges: 16)
        let host = stress.host
        let member = stress.member
        var clock: TimeInterval = 30
        // 确定性的伪随机丢弃，约三成在途丢失
        func dropped(_ messageID: UInt64) -> Bool { ((messageID &* 0x9E37_79B9) >> 13) % 10 < 3 }
        func deliver(_ message: MatchRoomMultilinkMessage) {
            clock += 0.001
            host.receive(message, from: member.memberID, on: .ethernet, at: clock)
        }
        var sent: [MatchRoomMultilinkMessage] = []
        for id in 1...3000 {
            var message = member.makeMessage(id % 50 == 0 ? .ready : .safetyState)
            if id % 50 == 0 { message.payload = .readyRequest(true) }
            sent.append(message)
            if !dropped(UInt64(id)) { deliver(message) }
        }
        check(sent.count == 3000 && sent.last?.key.messageID == 3000, "stress run sent 3000 distinct messages")
        check(host.acceptedMessageCount == 2101,
              "stress run dropped 899 of 3000 on the way (accepted \(host.acceptedMessageCount))")
        let highWater = host.replayWindowState(for: member.memberID)?.highWaterMessageID ?? 0
        check(highWater == 2999, "high-water mark is the highest messageID that actually arrived (got \(highWater); 3000 was dropped)")

        // 早已出窗的旧消息重放（其中 127 条从未到达）：从不执行、也不误判冲突
        let acceptedBeforeReplay = host.acceptedMessageCount
        let outsideBeforeReplay = host.outsideWindowCount
        let replayed = sent.filter { $0.key.messageID % 7 == 0 && $0.key.messageID <= highWater - 8 }
        for message in replayed { deliver(message) }
        check(replayed.count == 427 && host.acceptedMessageCount == acceptedBeforeReplay && host.localAbortReason == nil,
              "replaying \(replayed.count) long-evicted messages never executes or conflicts anything")
        // 三成丢包下缺口远多于 16 段，区间表合并时忘掉了大部分缺口：仍记得的记迟到，忘掉的按「收过」当重复处理，两者都不执行
        let lateRecorded = host.outsideWindowCount - outsideBeforeReplay
        check(lateRecorded > 0 && host.replayWindowState(for: member.memberID)?.received.ranges.count == 16,
              "never-arrived replays are recorded late while their gap is still remembered (\(lateRecorded) of 127; the 16-segment bound merged the rest away as received-before duplicates)")

        // 仍在窗口内、此前在途丢失的消息现在到了：合法乱序，照常进入业务门禁执行
        let acceptedBeforeRecovery = host.acceptedMessageCount
        let lateInWindow = host.staleMessageCount
        if let recovered = sent.first(where: { dropped($0.key.messageID) && $0.key.messageID > highWater - 8 }) {
            deliver(recovered)
            check(host.acceptedMessageCount == acceptedBeforeRecovery + 1 && host.staleMessageCount == lateInWindow,
                  "a lost message that still fits inside the window is accepted when it finally arrives (message \(recovered.key.messageID))")
        } else {
            check(false, "stress pattern leaves no dropped message inside the final window")
        }

        let window = host.replayWindowState(for: member.memberID)
        check((window?.entries.count ?? .max) <= 8 && (window?.retainedCommands.count ?? .max) <= 4
              && (window?.received.ranges.count ?? .max) <= 16,
              "replay bookkeeping stays within its bounds after 3000 messages with 899 lost (entries \(window?.entries.count ?? -1)/8, results \(window?.retainedCommands.count ?? -1)/4, ranges \(window?.received.ranges.count ?? -1)/16)")

        // 丢包稀疏、区间表不合并时（400 条丢 39 条，40 段 < 256）：分类是精确的——
        // 从未到达的旧消息重放全部记迟到，到达过的全部按重复处理，没有一条执行。
        let sparse = multilinkReplayPair(replayWindow: 8, commandResults: 4, receivedRanges: 256)
        let sparseHost = sparse.host
        let sparseMember = sparse.member
        var sparseSent: [MatchRoomMultilinkMessage] = []
        for id in 1...400 {
            let message = sparseMember.makeMessage(id % 50 == 0 ? .ready : .safetyState)
            sparseSent.append(message)
            if ((UInt64(id) &* 0x9E37_79B9) >> 13) % 10 != 0 {
                clock += 0.001
                sparseHost.receive(message, from: sparseMember.memberID, on: .ethernet, at: clock)
            }
        }
        let sparseWindow = sparseHost.replayWindowState(for: sparseMember.memberID)
        let sparseHighWater = sparseWindow?.highWaterMessageID ?? 0
        check(sparseHost.acceptedMessageCount == 361 && sparseHighWater == 400 && sparseWindow?.received.ranges.count == 40,
              "sparse-loss run accepted 361 of 400 with 40 received segments and no merging (\(sparseHost.acceptedMessageCount), high-water \(sparseHighWater), \(sparseWindow?.received.ranges.count ?? -1) segments)")
        let sparseReplayed = sparseSent.filter { $0.key.messageID <= sparseHighWater - 8 }
        let sparseAccepted = sparseHost.acceptedMessageCount
        let sparseDuplicates = sparseHost.duplicateMessageCount
        let sparseOutside = sparseHost.outsideWindowCount
        for message in sparseReplayed {
            clock += 0.001
            sparseHost.receive(message, from: sparseMember.memberID, on: .ethernet, at: clock)
        }
        check(sparseReplayed.count == 392 && sparseHost.acceptedMessageCount == sparseAccepted
              && sparseHost.outsideWindowCount == sparseOutside + 38 && sparseHost.duplicateMessageCount == sparseDuplicates + 354,
              "with every gap remembered, the 38 never-arrived replays are all late and the 354 received ones are all duplicates (\(sparseHost.outsideWindowCount - sparseOutside) late, \(sparseHost.duplicateMessageCount - sparseDuplicates) duplicates, accepted \(sparseHost.acceptedMessageCount - sparseAccepted))")
    }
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

    // #561：心跳里的 revision / 指纹是「发送者当前确认的状态」，核对方向有别。
    // 房主收到成员心跳：成员带的是它上次采纳的版本，落后一拍属正常在途，只记诊断、不停房主本局；
    // 成员收到房主心跳：房主是权威，确认的状态与已采纳的不一致就失能中止。
    func laggingHeartbeatFixture(_ seed: UInt64) -> (fixture: MatchRoomMultilinkSixNodeFixture, revision: UInt64)? {
        let fixture = MatchRoomMultilinkSixNodeFixture(seed: seed)
        fixture.prepareMatch()
        fixture.startMatch(at: 1)
        fixture.deliverAll()
        fixture.exchangeHeartbeat(for: multilinkID(2), at: 2)
        // 房主推进一拍、成员还没采纳；成员此刻发出的心跳带着上一次采纳的 revision，回显指向房主刚发的那份
        fixture.advancePhase("transition", at: 2.5)
        fixture.send(.heartbeat, from: multilinkID(2), to: .host, at: 2.6)
        guard let heartbeat = fixture.network.queuedPackets.last(where: {
            $0.message.kind == .heartbeat && $0.from == multilinkID(2) && $0.to == .host
        })?.message, case .heartbeat(let body) = heartbeat.payload,
            body.revision == fixture.node(2).revision, body.revision < fixture.node(1).revision else { return nil }
        return (fixture, body.revision)
    }

    if let (lagging, laggingRevision) = laggingHeartbeatFixture(17) {
        let host = lagging.node(1)
        let member = lagging.node(2)
        let freshBefore = host.freshHeartbeatCount
        _ = lagging.deliverFirst(where: { $0.message.kind == .heartbeat && $0.from == member.memberID && $0.to == .host }, at: 2.6)
        check(host.freshHeartbeatCount == freshBefore + 1 && host.lastFreshPeerAt[member.memberID] == 2.6,
              "host still accepts the member's lagging heartbeat as a fresh proof (freshness checks unchanged)")
        check(host.peerConfirmedState[member.memberID]?.revision == laggingRevision
              && laggingRevision < host.revision,
              "host records the member's confirmed revision as diagnostic information only")
        check(host.localAbortReason == nil && host.participatingMatchID != nil
              && host.presenceByPeer[member.memberID] == .online,
              "host does not stop its own match over a member's in-flight lagging heartbeat (#561)")

        // 成员方向不变：成员收到确认另一份状态的新鲜房主心跳，照样失能中止
        lagging.send(.heartbeat, from: .host, to: member.memberID, at: 2.8)
        let memberFreshBefore = member.freshHeartbeatCount
        _ = lagging.deliverFirst(where: { $0.message.kind == .heartbeat && $0.to == member.memberID && $0.from == .host }, at: 2.8)
        check(member.freshHeartbeatCount == memberFreshBefore + 1 && member.localAbortReason == "inconsistentState"
              && member.stage == .waitingReconnect && member.participatingMatchID == nil,
              "member still fails closed on a fresh host heartbeat confirming a different state")
    } else {
        check(false, "lagging heartbeat fixture produced a member heartbeat behind the host revision")
    }

    // 负对照：把旧行为打开，同一类落后心跳就让房主误停
    if let (regressed, _) = laggingHeartbeatFixture(18) {
        let host = regressed.node(1)
        host.reintroducesHostHeartbeatJudgeBug = true
        _ = regressed.deliverFirst(where: { $0.message.kind == .heartbeat && $0.from == multilinkID(2) && $0.to == .host }, at: 2.6)
        check(host.localAbortReason == "inconsistentState" && host.participatingMatchID == nil,
              "negative control: with the old behavior switched back on, the same heartbeat stops the host")
    } else {
        check(false, "negative-control fixture produced a lagging heartbeat")
    }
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
