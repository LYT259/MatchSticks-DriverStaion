import Foundation
import DSCore

// MARK: 联机练习房间：房主 + 多成员内存回环场景（ADR-0017）
//
// 契约测试：不绑 socket、不启动 App、不接触机器人。覆盖进房、越权拒绝、站位与时长授权、Ready 与开赛快照、
// 非大厅态只读、迟到与重连不补入、过期与伪造帧、心跳超时与房主失联的安全事件、房间关闭与身份保留到期。

private func roomLocal(_ outputs: [MatchRoomOutput]) -> [MatchRoomLocalEvent] {
    outputs.compactMap { output in
        if case .local(let event) = output { return event }
        return nil
    }
}

private func roomSafety(_ outputs: [MatchRoomOutput]) -> [MatchRoomSafetyReason] {
    outputs.compactMap { output in
        if case .disableAndAbort(let reason, _) = output { return reason }
        return nil
    }
}

/// 成员本机事件序列的开头是「为某一局武装，离开赛还有约 lead 秒」，后面跟着 rest。
private func roomArmed(_ outputs: [MatchRoomOutput], matchID: UInt32, lead: TimeInterval,
                       then rest: [MatchRoomLocalEvent]) -> Bool {
    var events = roomLocal(outputs)
    guard let first = events.first, case .matchArmed(let id, let startIn) = first, id.rawValue == matchID,
          abs(startIn - lead) < 0.01 else { return false }
    events.removeFirst()
    return events == rest
}

// MARK: - 建房、入房、站位、心跳

func matchRoomLoopbackLobbyTests() {
    let net = MatchRoomLoopback()
    check(!net.host.isHosting && net.host.snapshot == nil && !net.host.canStart, "a fresh host is not hosting")
    net.hostCall { host, now in host.startMatch(at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notHosting)], "local commands before creating a room are rejected")

    net.createRoom(name: "DS H")
    guard let code = net.host.roomCode else {
        check(false, "creating a room produces a room code")
        return
    }
    check(MatchRoomCode.isValid(code.rawValue), "the generated room code is six ASCII digits")
    check(net.host.isHosting && net.host.roomID?.rawValue != 0 && net.host.revision == 1, "the room is open with revision 1")
    check(net.host.members.map(\.id) == [.host] && net.host.members.first?.station == .red1
          && net.host.members.first?.isReady == false && net.host.members.first?.name == "DS H",
          "the host is member #1 on Red 1, not Ready")
    check(!net.host.canStart && net.host.schedule == MatchRoomSchedule(),
          "the host cannot start before it is Ready; the schedule starts at its defaults")

    net.join("a")
    net.join("b")
    net.join("c")
    let two = MatchRoomMemberID(rawValue: 2), three = MatchRoomMemberID(rawValue: 3), four = MatchRoomMemberID(rawValue: 4)
    check(net.host.members.map(\.id) == [.host, two, three, four], "member IDs are handed out in join order starting at 2")
    check(net.host.members.map(\.station) == [.red1, .red2, .red3, .blue1], "stations are unique: Red 1–3, then Blue 1")
    for key in ["a", "b", "c"] {
        guard let client = net.client(key) else {
            check(false, "\(key) exists")
            continue
        }
        check(client.stage == .inRoom && client.memberID != nil && client.roomCode == code, "\(key) is in the room it asked for")
        check(client.snapshot?.members.count == 4 && client.revision == net.host.revision, "\(key) adopted the authoritative snapshot")
        check(client.roomState == .lobby && !client.isReady && !client.isParticipating, "\(key) starts in the lobby, not Ready")
        check(!client.canEdit(.auto) && !client.canEdit(.transition) && !client.canEdit(.teleop), "\(key) has no duration grant yet")
    }
    check(Set(["a", "b", "c"].map { net.memberID($0) }).count == 3, "every member got a different ID")
    check(roomLocal(net.notices("a")) == [.joined(two)], "joining is confirmed to the member that joined")

    // 同一个凭证重复入房是幂等的：只重发确认，房间状态不变
    guard case .joinRoom(_, _, _, let token)? = net.sentCommands("a").first else {
        check(false, "the first command a member sends is its join")
        net.assertConsistent()
        return
    }
    let revision = net.host.revision
    let membersBefore = net.host.members
    let duplicate = net.wireCommand(from: "a", sender: .unassociated,
                                    .joinRoom(requestID: 500, roomCode: code, name: "DS A", resumeToken: token))
    let acks = duplicate.filter { event in
        if case .joined(_, let memberID, _, 500, _) = event { return memberID == two }
        return false
    }
    check(acks.count == 1, "a duplicate join is answered with the same member ID")
    check(net.host.revision == revision && net.host.members == membersBefore, "a duplicate join does not change the room")

    // 心跳：成员按周期发，房主始终把大家看作在线
    let before = net.heartbeatCount("a")
    net.advance(2.5)
    check(net.heartbeatCount("a") - before >= 2, "a member keeps sending heartbeats while it sits in the lobby")
    check(net.host.members.allSatisfy(\.isConnected), "the host keeps seeing every member as connected")
    check(net.client("a")?.stage == .inRoom, "the member stays in the room while heartbeats flow")

    // 带前导零的房间码在线上原样往返，不会被改写成整数
    let zero = MatchRoomCode("001234") ?? MatchRoomCode("000000")!
    net.join("x", code: zero)
    check(roomLocal(net.notices("x")) == [.joinFailed(.rejected(.roomNotFound))] && net.client("x")?.stage == .entry,
          "a code that matches no open room is refused")
    if case .joinRoom(_, let sentCode, _, _)? = net.sentCommands("x").first {
        check(sentCode.rawValue == zero.rawValue, "a leading-zero room code crosses the wire unchanged")
    } else {
        check(false, "the refused join still sent its join command")
    }
    net.assertConsistent()
}

// MARK: - 越权一律被房主拒绝

func matchRoomLoopbackAuthorizationTests() {
    let net = roomNet(["a", "b", "c"])
    guard let room = net.host.roomID, let baseline = net.host.snapshot else {
        check(false, "the room is open")
        return
    }
    let a = net.memberID("a"), b = net.memberID("b"), c = net.memberID("c")
    let revision = net.host.revision

    // 成员直接向房主发「只有房主能做」的命令
    let hostOnly: [(String, MatchRoomCommand)] = [
        ("station reassignment", .assignStation(roomID: room, memberID: a, requestID: 101, target: b, station: .red1)),
        ("granting an edit grant", .setEditGrant(roomID: room, memberID: a, requestID: 102, target: b, phase: .auto, allowed: true)),
        ("revoking an edit grant", .setEditGrant(roomID: room, memberID: a, requestID: 103, target: b, phase: .teleop, allowed: false)),
        ("starting a match", .startMatch(roomID: room, memberID: a, requestID: 104)),
        ("aborting a match", .abortMatch(roomID: room, memberID: a, requestID: 105)),
        ("returning to the lobby", .returnToLobby(roomID: room, memberID: a, requestID: 106)),
        ("closing the room", .closeRoom(roomID: room, memberID: a, requestID: 107)),
        ("creating a room", .createRoom(requestID: 108, hostName: "rogue")),
    ]
    for (label, command) in hostOnly {
        let events = net.wireCommand(from: "a", command)
        check(roomRejection(events, requestID: command.requestID ?? 0) == .forbidden,
              "a member's \(label) is rejected as forbidden")
        check(net.host.snapshot == baseline && net.host.revision == revision, "the rejected \(label) leaves the room untouched")
    }

    // 冒充：借别人的成员号、借房主的号、或者根本没关联成员
    let impersonations: [(String, MatchRoomSender, MatchRoomCommand, MatchRoomRejectReason)] = [
        ("toggling someone else's Ready", .member(a),
         .setReady(roomID: room, memberID: b, requestID: 120, ready: true), .notAMember),
        ("starting as the host", .member(a), .startMatch(roomID: room, memberID: .host, requestID: 121), .notAMember),
        ("a remote peer mis-associated as the host", .member(.host),
         .startMatch(roomID: room, memberID: .host, requestID: 122), .notAMember),
        ("an unassociated source toggling Ready", .unassociated,
         .setReady(roomID: room, memberID: a, requestID: 123, ready: true), .notAMember),
        ("an unassociated source closing the room", .unassociated,
         .closeRoom(roomID: room, memberID: .host, requestID: 124), .notAMember),
        ("granting as a non-host", .member(b),
         .setEditGrant(roomID: room, memberID: b, requestID: 125, target: c, phase: .auto, allowed: true), .forbidden),
    ]
    for (label, sender, command, reason) in impersonations {
        let events = net.wireCommand(from: "a", sender: sender, command)
        check(roomRejection(events, requestID: command.requestID ?? 0) == reason, "\(label) is rejected with \(reason)")
    }
    check(net.host.snapshot == baseline && net.host.revision == revision, "impersonation attempts leave the room untouched")

    // 别的房间的命令：无从回应，直接忽略
    let foreign = net.wireCommand(from: "a", .setReady(roomID: MatchRoomID(rawValue: 999), memberID: a, requestID: 130, ready: true))
    check(foreign.isEmpty && net.host.members.allSatisfy { !$0.isReady }, "a command for another room is ignored without a reply")
    check(net.wireCommand(from: "a", .heartbeat(roomID: MatchRoomID(rawValue: 999), memberID: a)).isEmpty,
          "a heartbeat for another room is ignored")

    // 时长：没有授权改不了；有了授权也只能改被授权的那个阶段
    let sendsBefore = net.commandCount("a")
    net.setDuration("a", 20, .auto)
    check(roomLocal(net.notices("a")) == [.rejected(.notEditable)], "a member without a grant cannot change a duration")
    check(net.commandCount("a") == sendsBefore + 1, "the unauthorized duration command did reach the host and was judged there")
    check(net.host.schedule.autoSeconds == 2, "the duration is unchanged after the unauthorized attempt")
    net.setDuration("a", 0, .auto)
    check(roomLocal(net.notices("a")) == [.rejected(.invalidDuration)] && net.commandCount("a") == sendsBefore + 1,
          "an out-of-range duration is refused locally and never sent")

    net.hostCall { host, now in host.setEditGrant(true, for: a, phase: .auto, at: now) }
    check(net.host.members.first { $0.id == a }?.editGrants == [.auto], "the host grants Auto to one member")
    check(["a", "b", "c"].allSatisfy { net.client($0)?.snapshot?.members.first { $0.id == a }?.editGrants == [.auto] },
          "every member sees the grant in the authoritative snapshot")
    check(net.client("a")?.canEdit(.auto) == true && net.client("a")?.canEdit(.transition) == false,
          "the granted member can edit Auto only")
    check(net.client("b")?.canEdit(.auto) == false, "another member still cannot edit Auto")

    net.setDuration("a", 20, .auto)
    check(net.host.schedule.autoSeconds == 20 && net.client("b")?.snapshot?.schedule.autoSeconds == 20,
          "an authorized duration edit updates the shared schedule for the whole room")
    check(roomLocal(net.notices("a")).isEmpty, "the accepted edit produces no rejection")
    net.setDuration("a", 9, .transition)
    check(roomLocal(net.notices("a")) == [.rejected(.notEditable)], "the granted member still cannot edit another phase")
    net.hostCall { host, now in host.setEditGrant(false, for: a, phase: .auto, at: now) }
    net.setDuration("a", 21, .auto)
    check(roomLocal(net.notices("a")) == [.rejected(.notEditable)] && net.host.schedule.autoSeconds == 20,
          "revoking the grant takes effect immediately")

    // 房主自己的越界操作
    net.hostCall { host, now in host.setDuration(0, for: .auto, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.invalidDuration)], "the host cannot set a 0-second duration")
    net.hostCall { host, now in host.setDuration(1000, for: .teleop, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.invalidDuration)], "the host cannot set a 1000-second duration")
    net.hostCall { host, now in host.setDuration(999, for: .teleop, at: now) }
    check(roomLocal(net.takeHostNotices()).isEmpty && net.host.schedule.teleopSeconds == 999, "a 999-second duration is accepted")
    net.hostCall { host, now in host.setEditGrant(true, for: .host, phase: .auto, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.forbidden)], "the host cannot grant edit rights to itself")
    net.hostCall { host, now in host.assign(c, to: .red2, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.stationOccupied)] && net.host.members.first { $0.id == c }?.station == .blue1,
          "a station held by another member cannot be assigned")
    net.hostCall { host, now in host.assign(MatchRoomMemberID(rawValue: 99), to: .red3, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.unknownMember)], "an unknown member cannot be reassigned")
    net.hostCall { host, now in host.assign(a, to: .blue2, at: now) }
    net.hostCall { host, now in host.assign(b, to: .red2, at: now) }
    check(roomLocal(net.takeHostNotices()).isEmpty && net.host.members.map(\.station) == [.red1, .blue2, .red2, .blue1],
          "the host moves members into free stations, including the one just vacated")
    check(Set(net.host.members.map(\.station)).count == 4 && ["a", "b"].allSatisfy { net.client($0)?.snapshot == net.host.snapshot },
          "station assignments stay unique and every member sees the new authoritative snapshot")

    // 房主端自己的身份不经命令进入名单：入房、重连、心跳只接受网络来源
    let rosterBefore = net.host.members
    let roomCode = net.host.roomCode ?? MatchRoomCode("000000")!
    let ghost = MatchRoomResumeToken(rawValue: 0x0BAD_F00D)
    net.hostCall { host, now in
        host.receive(.joinRoom(requestID: 201, roomCode: roomCode, name: "ghost", resumeToken: ghost), from: .local, at: now)
    }
    net.hostCall { host, now in
        host.receive(.rejoinRoom(requestID: 202, roomCode: roomCode, resumeToken: ghost), from: .local, at: now)
    }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notAMember), .rejected(.notAMember)],
          "a join or a rejoin submitted as if it came from the host itself is refused")
    net.hostCall { host, now in host.receive(.heartbeat(roomID: room, memberID: .host), from: .local, at: now) }
    check(net.host.members == rosterBefore && roomLocal(net.takeHostNotices()).isEmpty,
          "the roster is untouched, and a local heartbeat is simply ignored")

    // Ready 只能由成员自己切换，而且只在大厅
    net.setReady("b")
    check(net.client("b")?.isReady == true && net.client("a")?.isReady == false, "a member toggles only its own Ready")
    net.setReady("b", false)
    check(net.client("b")?.isReady == false, "a member can unready itself")
    net.assertConsistent()
}

// MARK: - Ready、开赛门禁与参赛名单快照

func matchRoomLoopbackStartSnapshotTests() {
    let net = roomNet(["a", "b", "c"])
    let a = net.memberID("a"), b = net.memberID("b")

    net.startMatch()
    check(roomLocal(net.takeHostNotices()) == [.rejected(.startNotAllowed)], "the host must be Ready before starting a match")
    check(!net.host.canStart, "a match cannot start while the host is not Ready")
    net.hostCall { host, now in host.setReady(true, at: now) }
    check(net.host.canStart, "a Ready host in the lobby may start")
    net.setReady("a")
    net.startMatch()

    check(net.host.currentMatch?.id == roomMatch(1) && net.host.currentMatch?.participants.map(\.id) == [.host, a],
          "the match freezes exactly the Ready members: the host and member a")
    check(!net.host.state.isLobby, "the room leaves the lobby when the match starts")
    check(net.host.members.allSatisfy { !$0.isReady }, "Ready flags are cleared once the participant list is frozen")
    check(!net.host.canStart, "a second start is refused because the room is no longer in the lobby")
    net.startMatch()
    check(roomLocal(net.takeHostNotices()) == [.rejected(.startNotAllowed)], "starting twice is rejected")
    check(roomArmed(net.notices("a"), matchID: 1, lead: 2, then: []),
          "the Ready member is armed for match 1 at the unified start instant, and for nothing else")
    check(net.client("a")?.isParticipating == true && net.client("a")?.currentPhase == nil,
          "the participant waits for the unified start instant")
    for key in ["b", "c"] {
        check(roomLocal(net.notices(key)).isEmpty && net.client(key)?.isParticipating == false,
              "\(key) was not Ready, so it is not armed and does not participate")
        check(net.client(key)?.roomState?.match?.id == roomMatch(1), "\(key) can see the match as a spectator")
    }

    // 开赛后才加入的成员不补入
    net.join("d")
    check(net.client("d")?.stage == .inRoom && net.client("d")?.isParticipating == false, "a late joiner waits in the room")
    check(net.host.currentMatch?.participants.contains { $0.id == net.memberID("d") } == false,
          "the late joiner is not added to the match")
    check(roomLocal(net.notices("d")) == [.joined(net.memberID("d"))], "the late joiner only hears that it joined")

    // 等待开赛期间不能改 Ready、站位、授权、时长
    net.setReady("b")
    check(roomLocal(net.notices("b")) == [.rejected(.notInLobby)], "Ready cannot be toggled while a match is pending")
    net.setDuration("a", 5, .auto)
    check(roomLocal(net.notices("a")) == [.rejected(.notEditable)] && net.host.schedule.autoSeconds == 2,
          "durations are read-only while a match is pending")
    net.hostCall { host, now in host.assign(b, to: .blue1, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notInLobby)], "stations are read-only while a match is pending")

    // 第二局：局次号递增，上一局的人要重新 Ready 才会再进名单
    net.hostCall { host, now in host.abortMatch(at: now) }
    net.hostCall { host, now in host.returnToLobby(at: now) }
    check(net.host.state.isLobby && !net.host.canStart, "back in the lobby the host must Ready again")
    net.setReady("c")
    net.setReady("a")
    net.hostCall { host, now in host.setReady(true, at: now) }
    net.startMatch()
    check(net.host.currentMatch?.id == roomMatch(2), "the second match gets the next match ID")
    check(net.host.currentMatch?.participants.map(\.id) == [.host, a, net.memberID("c")],
          "the second match snapshots whoever is Ready at that moment")
    check(net.client("b")?.isParticipating == false && net.client("d")?.isParticipating == false,
          "unready members stay out of match 2")
    let again = roomLocal(net.notices("a"))
    check(again.count == 2 && again.first == .matchEnded(roomMatch(1), .abortedByHost),
          "the member first hears how match 1 ended")
    if case .matchArmed(let matchID, let startIn)? = again.last {
        check(matchID == roomMatch(2) && abs(startIn - 2) < 0.01, "then it is armed for match 2")
    } else {
        check(false, "the member is armed again for match 2, got \(again)")
    }
    net.assertConsistent()
}

// MARK: - 时间表推进与非大厅态只读

func matchRoomLoopbackTimelineTests() {
    let net = roomNetStarted(ready: ["a"], waiting: ["b", "c"])
    net.advance(2.5)

    check(net.client("a")?.currentPhase == .auto, "the participant enters Auto at the unified start instant")
    check(roomLocal(net.notices("a")) == [.matchStarted(roomMatch(1))], "the participant reports that the match started")
    check(roomLocal(net.takeHostNotices()) == [.matchStarted(roomMatch(1))], "the host drives its own timeline: Auto begins")
    check(net.host.state.match?.id == roomMatch(1), "the host is running the match")

    // 进行中：全员只读，房主也不例外
    net.setReady("b")
    check(roomLocal(net.notices("b")) == [.rejected(.notInLobby)], "Ready is read-only while the match runs")
    net.hostCall { host, now in host.setDuration(30, for: .auto, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notEditable)], "even the host cannot change a duration while the match runs")
    net.hostCall { host, now in host.setEditGrant(true, for: net.memberID("b"), phase: .auto, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notInLobby)], "edit grants are read-only while the match runs")
    net.hostCall { host, now in host.assign(net.memberID("b"), to: .blue2, at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.notInLobby)], "stations are read-only while the match runs")
    net.hostCall { host, now in host.startMatch(at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.startNotAllowed)] && net.host.currentMatch?.id == roomMatch(1),
          "a running match cannot be restarted")

    // 时间表在第 2 秒开赛，2 + 1 + 30 = 33 秒后（第 35 秒）走完
    net.advance(33)
    let expected: [MatchRoomLocalEvent] = [.phaseChanged(roomMatch(1), .transition), .phaseChanged(roomMatch(1), .teleop),
                                           .matchEnded(roomMatch(1), .completed)]
    check(roomLocal(net.notices("a")) == expected, "the participant follows Auto → Transition → Teleop → end on its own clock")
    check(net.client("a")?.isParticipating == false, "the participant leaves the match when the schedule ends")
    check(roomLocal(net.takeHostNotices()) == expected, "the host follows the same timeline")
    if case .finished(_, let reason) = net.host.state {
        check(reason == .completed, "the match ended because the schedule ran out")
    } else {
        check(false, "the room is in the finished state")
    }
    for key in ["b", "c"] {
        check(roomLocal(net.notices(key)).isEmpty && net.client(key)?.isParticipating == false,
              "\(key) never produced a match event: it was not in the participant snapshot")
    }
    check(["a", "b", "c"].allSatisfy { net.client($0)?.roomState?.match?.id == roomMatch(1) },
          "everyone sees the match as finished")

    // 上一局没收尾时不能开下一局；回大厅后全员未 Ready
    net.hostCall { host, now in host.startMatch(at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.startNotAllowed)],
          "a new match cannot start before the previous one is closed out")
    net.hostCall { host, now in host.abortMatch(at: now) }
    check(roomLocal(net.takeHostNotices()) == [.rejected(.noActiveMatch)], "a finished match cannot be aborted")
    net.hostCall { host, now in host.returnToLobby(at: now) }
    check(net.host.state.isLobby && net.host.members.allSatisfy { !$0.isReady }, "returning to the lobby clears every Ready flag")
    check(net.host.schedule == roomTestSchedule, "returning to the lobby keeps the schedule")
    net.assertConsistent()
}

// MARK: - 重连：原身份回来，不补入进行中的局次

func matchRoomLoopbackReconnectTests() {
    let net = roomNet(["a", "b"])
    let a = net.memberID("a")
    net.hostCall { host, now in host.setEditGrant(true, for: a, phase: .auto, at: now) }
    net.hostCall { host, now in host.assign(a, to: .blue3, at: now) }
    net.hostCall { host, now in host.setReady(true, at: now) }
    net.setReady("a")
    net.startMatch()
    net.drainAll()
    net.advance(3)
    check(net.client("a")?.isParticipating == true && net.client("a")?.currentPhase == .auto, "member a is driving in match 1")
    check(roomLocal(net.notices("a")) == [.matchStarted(roomMatch(1))], "member a saw the match start")

    // 让时间表走进 Teleop：之后很长一段时间里没有阶段边界，观察「房主失联」时不会夹杂阶段事件
    net.advance(2.6)
    check(roomLocal(net.notices("a")) == [.phaseChanged(roomMatch(1), .transition), .phaseChanged(roomMatch(1), .teleop)]
          && net.client("a")?.currentPhase == .teleop,
          "member a follows Auto → Transition → Teleop on its own clock")

    net.cut("a", toHost: false, toClient: false)

    // 房主一侧：心跳超时 → 标记失联、移出本局；站位与授权原样保留
    net.advance(4)
    let record = net.host.members.first { $0.id == a }
    check(record?.isConnected == false && record?.isReady == false, "the host marks a silent member as disconnected")
    check(record?.station == .blue3 && record?.editGrants == [.auto], "the disconnected member keeps its station and its grant")
    check(net.host.currentMatch?.participants.map(\.id) == [.host], "the disconnected member is taken out of the running match")
    check(net.client("b")?.snapshot?.members.first { $0.id == a }?.isConnected == false,
          "other members see the disconnect in the snapshot")

    // 成员一侧：房主失联 → 立即要求本机失能并中止本轮
    let lost = net.notices("a")
    check(roomSafety(lost) == [.hostLost], "a member that loses the host is told to disable and abort")
    check(roomLocal(lost) == [.hostLost], "the member reports that the host was lost")
    check(net.client("a")?.stage == .hostLost && net.client("a")?.isParticipating == false,
          "the member stops following the match at once")

    // 链路恢复：凭原身份接回，保持未 Ready，不补入这一局
    net.cut("a", toHost: true, toClient: true)
    net.advance(1.5)
    check(net.client("a")?.stage == .inRoom, "the member reattaches once the host is reachable again")
    check(net.client("a")?.isReady == false && net.client("a")?.isParticipating == false,
          "the returning member is not Ready and not in the match")
    let back = net.notices("a")
    check(roomLocal(back) == [.reattached] && roomSafety(back).isEmpty,
          "the member reports one reattach and no new match output")
    check(net.client("a")?.localMember?.station == .blue3 && net.client("a")?.localMember?.editGrants == [.auto],
          "the returning member keeps its station and its duration grant")
    check(net.host.members.first { $0.id == a }?.isConnected == true, "the host sees the member as connected again")
    check(net.host.currentMatch?.participants.map(\.id) == [.host], "the returning member is not put back into the running match")

    // 重放它离开那一局的开赛帧：不重新武装
    let room = net.host.roomID ?? MatchRoomID(rawValue: 0)
    net.inject("a", raw: roomEventFrame(.matchStarted(
        header: MatchRoomEventHeader(roomID: room, revision: (net.client("a")?.revision ?? 0) + 40, hostNowMs: 900_000,
                                     audience: .broadcast),
        match: MatchRoomMatch(id: roomMatch(1), startAtMs: 900_500, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: a, name: "DS A", station: .blue3),
        ]), schedule: roomTestSchedule)))
    check(net.client("a")?.isParticipating == false && net.client("a")?.stage == .inRoom,
          "a replayed start frame for the match it already left does not re-arm the member")

    // 这一局结束（第 35 秒）：它什么比赛事件都收不到
    net.advance(25)
    check(roomLocal(net.notices("a")).isEmpty && net.client("a")?.isParticipating == false,
          "the returning member hears nothing about the end of the match it is no longer in")
    check(net.client("a")?.roomState?.match?.id == roomMatch(1), "it only sees the finished match in the snapshot")

    // 下一局：重新 Ready 之后照常参赛
    net.hostCall { host, now in host.returnToLobby(at: now) }
    net.setReady("a")
    net.hostCall { host, now in host.setReady(true, at: now) }
    net.startMatch()
    check(net.host.currentMatch?.id == roomMatch(2) && net.host.currentMatch?.participants.map(\.id) == [.host, a],
          "the reattached member joins the next match after Ready is reported again")
    check(roomArmed(net.notices("a"), matchID: 2, lead: 2, then: []), "it is armed for match 2")
    net.advance(2.5)
    check(roomLocal(net.notices("a")) == [.matchStarted(roomMatch(2))] && net.client("a")?.currentPhase == .auto,
          "and it starts match 2 at the unified instant")
    net.assertConsistent()
}

// MARK: - 单向断链：房主与成员各自独立判定

func matchRoomLoopbackOneWayLinkTests() {
    // 成员发得出、收不到：成员判房主失联；房主收得到它的心跳，仍认为它在线
    let deaf = roomNetStarted(ready: ["a"], waiting: ["b"])
    deaf.advance(3)
    check(roomLocal(deaf.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before the link breaks")
    deaf.cut("a", toHost: true, toClient: false)
    deaf.advance(4)
    check(deaf.client("a")?.stage == .hostLost, "a member that hears nothing from the host reports the host as lost")
    check(roomSafety(deaf.notices("a")) == [.hostLost], "losing the host in one direction still demands a local disable")
    check(deaf.host.members.first { $0.id == deaf.memberID("a") }?.isConnected == true,
          "the host still receives that member's heartbeats, so it still lists the member as connected")
    deaf.cut("a", toHost: true, toClient: true)
    deaf.advance(1.5)
    check(deaf.client("a")?.stage == .inRoom && deaf.client("a")?.isReady == false,
          "the member reattaches when the host is audible again")
    check(deaf.host.currentMatch?.participants.map(\.id) == [.host],
          "once the member rejoins, the host takes it out of the match it is no longer following")
    check(roomLocal(deaf.notices("a")) == [.reattached], "the member reports one reattach, not a restart")
    deaf.advance(5)
    check(roomLocal(deaf.notices("a")).isEmpty && deaf.client("a")?.isParticipating == false,
          "no match output is ever resumed for the reattached member")
    deaf.assertConsistent()

    // 成员收得到、发不出：房主判它失联；成员在快照里看到自己掉线
    let mute = roomNetStarted(ready: ["a"], waiting: ["b"])
    mute.advance(3)
    check(roomLocal(mute.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before it goes mute")
    mute.cut("a", toHost: false, toClient: true)
    mute.advance(3.5)
    let muteID = mute.memberID("a")
    check(mute.host.members.first { $0.id == muteID }?.isConnected == false, "the host times out a member whose heartbeats stopped")
    let dropped = mute.notices("a")
    check(roomSafety(dropped) == [.droppedByHost], "a member that sees itself marked offline is told to disable and abort")
    check(mute.client("a")?.isParticipating == false && mute.client("a")?.stage == .rejoining,
          "the member drops out of the match and asks to rejoin with its original identity")
    let muteToken = mute.sentCommands("a").last.flatMap { command -> MatchRoomResumeToken? in
        if case .rejoinRoom(_, _, let token) = command { return token }
        return nil
    }

    // 它还听得见房主，所以每听到一次房主的报文就再请求一次重连；房主听不见它，每次都没有回音。
    // 它始终停在「请求重连 / 等房主」之间，不会自己回到房间里。
    mute.advance(2.5)
    let muteStage = mute.client("a")?.stage
    check(muteStage == .rejoining || muteStage == .hostLost, "an unanswered rejoin never brings the member back into the room")
    check(mute.client("a")?.isReady == false && mute.client("a")?.isParticipating == false,
          "while it waits for the host the member is neither Ready nor participating")
    let rejoins = mute.sentCommands("a").filter { if case .rejoinRoom = $0 { return true }; return false }
    check(rejoins.count >= 2, "the member keeps asking to rejoin while it can still hear the host")
    check(rejoins.allSatisfy { if case .rejoinRoom(_, _, let token) = $0 { return token == muteToken }; return false },
          "every retry presents the same original identity")
    mute.cut("a", toHost: true, toClient: true)
    mute.advance(3)
    check(mute.client("a")?.stage == .inRoom && mute.client("a")?.isReady == false,
          "the member reattaches when it can talk to the host again")
    check(roomLocal(mute.notices("a")) == [.reattached], "the member reports exactly one reattach")
    check(mute.host.currentMatch?.participants.map(\.id) == [.host], "the member is not put back into the running match")
    mute.assertConsistent()
}

// MARK: - 过期、异房间、损坏与伪造的帧

func matchRoomLoopbackStaleFrameTests() {
    let net = roomNet(["a", "b"])
    let room = net.host.roomID ?? MatchRoomID(rawValue: 0)
    let a = net.memberID("a"), b = net.memberID("b")
    guard let stale = net.client("a")?.snapshot, let revision = net.client("a")?.revision else {
        check(false, "member a has a snapshot")
        return
    }
    func header(_ value: UInt64, roomID: MatchRoomID = room) -> MatchRoomEventHeader {
        MatchRoomEventHeader(roomID: roomID, revision: value, hostNowMs: 900_000, audience: .broadcast)
    }
    func snapshotFrame(_ value: UInt64, _ snapshot: MatchRoomSnapshot, roomID: MatchRoomID = room) -> Data {
        roomEventFrame(.snapshot(header: header(value, roomID: roomID), value: snapshot))
    }
    func startFrame(_ value: UInt64, matchID: UInt32, participants: [MatchRoomParticipant]) -> Data {
        roomEventFrame(.matchStarted(header: header(value),
                                     match: MatchRoomMatch(id: roomMatch(matchID), startAtMs: 900_500, participants: participants),
                                     schedule: roomTestSchedule))
    }
    let hostEntry = MatchRoomParticipant(id: .host, name: "DS H", station: .red1)
    let aEntry = MatchRoomParticipant(id: a, name: "DS A", station: .red2)
    let bEntry = MatchRoomParticipant(id: b, name: "DS B", station: .red3)

    net.setReady("b")
    let fresh = net.client("a")?.snapshot
    check(fresh != stale, "a real change produces a new snapshot")

    // 同一房间的旧版本号快照：丢弃，不回退
    net.inject("a", raw: snapshotFrame(revision - 1, stale))
    check(net.client("a")?.revision == revision + 1 && net.client("a")?.snapshot == fresh,
          "a snapshot with a stale revision is dropped")

    // 别的房间的广播：不是给我的
    let elsewhere = MatchRoomID(rawValue: 77)
    net.inject("a", raw: roomEventFrame(.roomClosed(header: header(9_000, roomID: elsewhere), reason: .closedByHost)))
    net.inject("a", raw: snapshotFrame(9_000, stale, roomID: elsewhere))
    check(net.client("a")?.stage == .inRoom && net.client("a")?.roomID == room && roomLocal(net.notices("a")).isEmpty,
          "another room's broadcast never touches this member")

    // 命令不该出现在成员端：出现也不执行
    let command = (try? MatchRoomFrame.encode(.command(.startMatch(roomID: room, memberID: .host, requestID: 1)))) ?? Data()
    net.inject("a", raw: command)
    check(net.client("a")?.isParticipating == false && roomLocal(net.notices("a")).isEmpty, "a member never acts on a command frame")

    // 损坏、错版本、非房间帧：丢弃并上报，不算房主存活，也不把成员踢出房间
    var corrupted = snapshotFrame(revision + 1, fresh ?? stale)
    corrupted[corrupted.count - 6] ^= 0x10
    var future = snapshotFrame(revision + 1, fresh ?? stale)
    future[4] = 9
    net.inject("a", raw: corrupted)
    net.inject("a", raw: future)
    net.inject("a", raw: Data(repeating: 0x5A, count: 40))
    check(roomLocal(net.notices("a")) == [.frameRejected(.checksumMismatch), .frameRejected(.unsupportedVersion(9)),
                                          .frameRejected(.notARoomFrame)],
          "undecodable frames are dropped and reported")
    check(net.client("a")?.stage == .inRoom, "undecodable frames do not end the membership")

    // 伪造的开赛帧：版本号不更新的丢弃；名单里没有本机的忽略。
    // 被忽略的帧不许抬高成员记的版本号或局次号，否则之后房主的真帧会被当成过期帧。
    net.inject("a", raw: startFrame(revision, matchID: 5, participants: [hostEntry, aEntry]))
    net.inject("a", raw: startFrame(revision + 60, matchID: 6, participants: [hostEntry, bEntry]))
    check(net.client("a")?.isParticipating == false && roomLocal(net.notices("a")).isEmpty,
          "a start frame with a stale revision, or one that does not list this member, never arms it")
    check(net.client("a")?.revision == revision + 1, "ignored frames do not advance the member's revision")
    net.hostCall { host, now in host.setReady(true, at: now) }
    net.setReady("a")
    net.startMatch()
    check(net.client("a")?.isParticipating == true && net.host.currentMatch?.id == roomMatch(1),
          "the ignored frames left nothing behind: the real match 1 still arms the member")
    check(roomArmed(net.notices("a"), matchID: 1, lead: 2, then: []), "and it is armed for the real match 1")
    net.abortMatch()
    check(roomLocal(net.notices("a")) == [.matchEnded(roomMatch(1), .abortedByHost)],
          "the real match ended normally for that member")

    // b 一开始就是 Ready 的，所以它参加了第 1 局，也听到了这一局被房主中止
    check(roomArmed(net.notices("b"), matchID: 1, lead: 2, then: [.matchEnded(roomMatch(1), .abortedByHost)]),
          "b was Ready at the start, so it took part in match 1 and saw the match aborted")

    // 房主权威快照自相矛盾：房间状态无法确认 → 立即失能并离开房间
    var inconsistent = net.client("b")?.snapshot ?? stale
    inconsistent.members[1].station = .red1
    net.nodeCall("b") { client, now in
        client.receive(.event(.snapshot(header: header((client.revision ?? 0) + 50), value: inconsistent)), at: now)
    }
    let contradicted = net.notices("b")
    check(roomSafety(contradicted) == [.inconsistentHostState], "a self-contradicting snapshot is a safety event")
    check(roomLocal(contradicted) == [.roomEnded(.inconsistentHostState)] && net.client("b")?.stage == .entry,
          "the member leaves the room instead of trusting a state it cannot confirm")
    check(net.host.isHosting && net.host.currentMatch?.id == roomMatch(1),
          "the host is untouched by a member refusing an impossible snapshot")
    net.assertConsistent()
}

// MARK: - 只回给当事人的帧漏给了别人：请求号撞车也不能冒认

func matchRoomLoopbackLeakedReplyTests() {
    let net = roomNet(["a", "b"])
    let room = net.host.roomID ?? MatchRoomID(rawValue: 0)
    let a = net.memberID("a"), b = net.memberID("b")
    guard let snapshot = net.host.snapshot else {
        check(false, "the room is open")
        return
    }
    func reply(_ event: MatchRoomEvent) -> Data { roomEventFrame(event) }
    func header(_ revision: UInt64) -> MatchRoomEventHeader {
        MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: 0, audience: .sender)
    }

    // 传输层本该把入房确认单播给当事人。假如它漏给了别人：每个成员的请求号都从 1 数起，
    // 正在等入房答复的 y 手里那条请求的号，与别人的确认里的号一模一样。
    net.addNode("y")
    net.cut("y", toHost: false, toClient: false)
    net.join("y")
    guard case .joinRoom(let waiting, _, _, _)? = net.sentCommands("y").first else {
        check(false, "y sent its join and is waiting")
        net.assertConsistent()
        return
    }
    check(net.client("y")?.stage == .joining, "y is waiting for the host's answer")

    // 别人的入房确认：号对得上，但它带的是 b 的身份和 b 的重连凭证
    let foreign = MatchRoomResumeToken(rawValue: 0x5EED_1234_5678_9ABC)
    net.inject("y", raw: reply(.joined(header: header(50), memberID: b, resumeToken: foreign, requestID: waiting,
                                       snapshot: snapshot)))
    check(net.client("y")?.stage == .joining && net.client("y")?.memberID == nil && net.client("y")?.snapshot == nil,
          "another member's join confirmation never makes a waiting member adopt that identity")
    check(net.sentCommands("y").count == 1 && net.host.members.count == 3,
          "the waiting member does not start acting, or showing up, as someone else")

    // 回给在册成员的拒绝带着成员号：漏给 y 也不算 y 的入房被拒
    net.inject("y", raw: reply(.rejected(header: header(50), memberID: b, requestID: waiting, reason: .roomNotFound)))
    check(net.client("y")?.stage == .joining && roomLocal(net.notices("y")).isEmpty,
          "a rejection addressed to a member does not fail a joiner's pending request")

    // a 手里正好有一条同号的请求在等结果。回给 b 的拒绝漏给 a：不是回给 a 的，不上报
    net.setReady("a")
    guard case .setReady(_, _, let pending, _)? = net.sentCommands("a").last else {
        check(false, "a sent a Ready request")
        net.assertConsistent()
        return
    }
    net.inject("a", raw: reply(.rejected(header: header(50), memberID: b, requestID: pending, reason: .notInLobby)))
    check(roomLocal(net.notices("a")).isEmpty && net.client("a")?.isReady == true,
          "a rejection addressed to another member is not reported as this member's")
    // 同一条拒绝写的是 a 的身份：照常上报，而且一条请求只对答一次
    net.inject("a", raw: reply(.rejected(header: header(51), memberID: a, requestID: pending, reason: .notInLobby)))
    check(roomLocal(net.notices("a")) == [.rejected(.notInLobby)], "a rejection addressed to this member is reported")
    net.inject("a", raw: reply(.rejected(header: header(52), memberID: a, requestID: pending, reason: .notInLobby)))
    check(roomLocal(net.notices("a")).isEmpty, "the same rejection delivered twice is reported once")

    // 真正回给 y 的入房拒绝不带成员号：才算数
    net.inject("y", raw: reply(.rejected(header: header(50), memberID: MatchRoomMemberID(rawValue: 0),
                                         requestID: waiting, reason: .roomNotFound)))
    check(roomLocal(net.notices("y")) == [.joinFailed(.rejected(.roomNotFound))] && net.client("y")?.stage == .entry,
          "the rejection that really answers the join ends the attempt")
    net.assertConsistent()
}

// MARK: - 开赛帧丢失：随后的权威快照同样能开始，错过则作废

func matchRoomLoopbackLostStartFrameTests() {
    // 开赛帧丢了，快照照常到达：成员照样按统一时刻开始，不会静默出局
    let lost = roomNet(["a", "b"])
    lost.hostCall { host, now in host.setReady(true, at: now) }
    lost.setReady("a")
    lost.cut("a", toHost: true, toClient: false)
    lost.startMatch()
    lost.advance(0.4)
    check(lost.host.state.match?.id == roomMatch(1) && lost.client("a")?.isParticipating == false,
          "the host is waiting to start while the member has heard nothing")
    lost.dropFrames("a", .start, true)
    lost.cut("a", toHost: true, toClient: true)
    lost.advance(0.3)
    check(lost.client("a")?.isParticipating == true, "the next authoritative snapshot starts the match for the member anyway")
    if case .matchArmed(let matchID, let startIn)? = roomLocal(lost.notices("a")).first {
        check(matchID == roomMatch(1) && startIn > 1 && startIn <= 2
              && abs((lost.client("a")?.match?.startAt ?? 0) - 2) < 0.01,
              "it is armed for the same match at the same unified instant")
    } else {
        check(false, "the member is armed from the snapshot, got \(lost.notices("a"))")
    }
    check(roomSafety(lost.notices("a")).isEmpty, "starting from a snapshot raises no safety event")
    lost.advance(2)
    check(roomLocal(lost.notices("a")) == [.matchStarted(roomMatch(1))] && lost.client("a")?.currentPhase == .auto,
          "it enters Auto at the unified instant like everyone else")
    check(lost.host.currentMatch?.participants.map(\.id) == [.host, lost.memberID("a")],
          "the host and the member agree on who is in the match")
    lost.assertConsistent()

    // 等待开赛期间听不到房主，开赛之后才恢复：房主还把本机列在名单里，但开赛时刻已经过了。
    // 本局作废，并让房主把自己移出——不能让房主以为本机在参赛。
    let deaf = roomNet(["a", "b"])
    deaf.hostCall { host, now in host.setReady(true, at: now) }
    deaf.setReady("a")
    deaf.cut("a", toHost: true, toClient: false)
    deaf.startMatch()
    deaf.advance(2.3)
    check(deaf.host.state.match?.id == roomMatch(1) && deaf.host.currentMatch?.participants.map(\.id) == [.host, deaf.memberID("a")],
          "the host is running the match and still lists the member it has not heard from")
    check(deaf.client("a")?.stage == .inRoom && deaf.client("a")?.isParticipating == false,
          "the member has not timed the host out yet and is not following the match")
    deaf.cut("a", toHost: true, toClient: true)
    deaf.advance(0.3)
    check(roomLocal(deaf.notices("a")) == [.startMissed(roomMatch(1)), .reattached],
          "a member listed in a match whose start instant already passed forfeits it and resyncs")
    check(roomSafety(deaf.notices("a")).isEmpty, "it never started, so there is no disable event")
    check(deaf.client("a")?.stage == .inRoom && deaf.client("a")?.isReady == false && deaf.client("a")?.isParticipating == false,
          "it stays in the room as a spectator")
    check(deaf.host.currentMatch?.participants.map(\.id) == [.host], "the host takes it out of the running match")
    deaf.advance(1)
    check(roomLocal(deaf.notices("a")).isEmpty, "the periodic snapshots about that match trigger nothing further")
    deaf.assertConsistent()

    // 作废之后的重传开赛帧：不重新武装，也不作废第二次
    let room = deaf.host.roomID ?? MatchRoomID(rawValue: 0)
    let sendsBefore = deaf.commandCount("a")
    deaf.inject("a", raw: roomEventFrame(.matchStarted(
        header: MatchRoomEventHeader(roomID: room, revision: (deaf.client("a")?.revision ?? 0) + 40,
                                     hostNowMs: 900_000, audience: .broadcast),
        match: MatchRoomMatch(id: roomMatch(1), startAtMs: 900_500, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: deaf.memberID("a"), name: "DS A", station: .red2),
        ]), schedule: roomTestSchedule)))
    check(roomLocal(deaf.notices("a")).isEmpty && deaf.client("a")?.isParticipating == false
          && deaf.commandCount("a") == sendsBefore,
          "a retransmitted start frame for a match already forfeited changes nothing")
    deaf.assertConsistent()
}

// MARK: - 结束帧丢失：随后的权威快照同样让本机停赛

func matchRoomLoopbackLostEndFrameTests() {
    // 房主中止，结束帧丢了：随后的权威快照说这一局已经结束，本机立刻停，不等自己时间表走完
    let aborted = roomNetStarted(ready: ["a"], waiting: ["b"])
    aborted.advance(3)
    check(roomLocal(aborted.notices("a")) == [.matchStarted(roomMatch(1))]
          && roomLocal(aborted.takeHostNotices()) == [.matchStarted(roomMatch(1))],
          "host and participant are both following the match before the abort")
    aborted.dropFrames("a", .end, true)
    aborted.abortMatch()
    let aOut = aborted.notices("a")
    check(roomLocal(aOut) == [.matchEnded(roomMatch(1), .abortedByHost)] && aborted.client("a")?.isParticipating == false,
          "a participant that loses the end frame stops on the authoritative snapshot that says the match was aborted")
    check(roomSafety(aOut).isEmpty, "a match ended by the host raises no disable event, only the end")
    check(roomLocal(aborted.notices("b")).isEmpty && roomLocal(aborted.takeHostNotices()) == [.matchEnded(roomMatch(1), .abortedByHost)],
          "the host ends its own timeline the same way; a waiting member hears nothing")
    aborted.advance(5)
    check(roomLocal(aborted.notices("a")).isEmpty && aborted.client("a")?.currentPhase == nil,
          "it never produces another match event for the aborted match")
    aborted.assertConsistent()

    // 自然结束：本机的时钟估计比房主慢 1 秒（入房确认和开赛帧都被扣了 1 秒才送到，之前的快照都丢了），
    // 所以它自己的时间表要比房主晚 1 秒才走完。结束帧丢了之后，它该跟着房主停，而不是多跑那 1 秒。
    let natural = MatchRoomLoopback()
    natural.createRoom()
    for (phase, seconds) in [(MatchRoomPhase.auto, 2), (.transition, 1), (.teleop, 30)] {
        natural.hostCall { host, now in host.setDuration(seconds, for: phase, at: now) }
    }
    natural.addNode("a")
    natural.hold("a", true)
    natural.dropFrames("a", .snapshots, true)
    natural.join("a")
    natural.join("b")
    natural.advance(1)
    natural.releaseHeld("a")
    check(natural.client("a")?.stage == .inRoom, "the member is in the room once its delayed confirmation arrives")
    natural.setReady("a")
    natural.hostCall { host, now in host.setReady(true, at: now) }
    natural.hold("a", true)
    natural.startMatch()
    natural.advance(1)
    check(natural.client("a")?.isParticipating == false && natural.host.state.match?.id == roomMatch(1),
          "precondition: the host has started match 1 and the member has not heard yet")
    natural.releaseHeld("a")
    natural.dropFrames("a", .snapshots, false)
    natural.dropFrames("a", .end, true)
    natural.drainAll()
    if let startAt = natural.client("a")?.match?.startAt, let hostStart = natural.host.currentMatch?.startAtMs {
        check(abs(startAt - 4) < 0.05 && abs(Double(hostStart) - 3_000) <= 1,
              "precondition: the member's timeline runs one second behind the host's (host \(hostStart) ms, member \(startAt) s)")
    } else {
        check(false, "precondition: the member is armed for the match")
    }
    natural.advance(34.6)
    let aNatural = roomLocal(natural.notices("a"))
    check(aNatural == [.matchStarted(roomMatch(1)), .phaseChanged(roomMatch(1), .transition), .phaseChanged(roomMatch(1), .teleop),
                       .matchEnded(roomMatch(1), .completed)]
          && natural.client("a")?.isParticipating == false,
          "a participant that loses the end frame stops with the host instead of running on to the end of its own lagging schedule")
    check(natural.host.state.match?.id == roomMatch(1), "the host has finished the match by then")
    natural.assertConsistent()

    // 回大厅的快照：房主已经收尾回到大厅，本机还在跑那一局 → 失能并中止
    let lobby = roomNetStarted(ready: ["a"], waiting: ["b"])
    lobby.advance(5.6)
    check(roomLocal(lobby.notices("a")) == [.matchStarted(roomMatch(1)), .phaseChanged(roomMatch(1), .transition),
                                           .phaseChanged(roomMatch(1), .teleop)],
          "the participant is in Teleop before it stops hearing the host")
    lobby.cut("a", toHost: true, toClient: false)
    lobby.abortMatch()
    lobby.returnToLobby()
    lobby.cut("a", toHost: true, toClient: true)
    lobby.advance(1.2)
    let aLobby = lobby.notices("a")
    check(aLobby == [.disableAndAbort(.droppedByHost, matchID: roomMatch(1))] && lobby.client("a")?.isParticipating == false,
          "a participant that only learns from a lobby snapshot that its match is over is told to disable and abort")
    check(lobby.client("a")?.stage == .inRoom && lobby.client("a")?.roomState?.isLobby == true,
          "it stays in the room, back in the lobby like everyone else")
    lobby.assertConsistent()

    // 名单里已经没有本机，但本机没收到带失联标记的快照（它在线，只是被移出了这一局）
    let removed = roomNetStarted(ready: ["a"], waiting: ["b"])
    removed.advance(3)
    check(roomLocal(removed.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before the host drops it")
    guard var thinner = removed.host.snapshot, case .running(var running) = thinner.state else {
        check(false, "precondition: the host is running the match")
        removed.assertConsistent()
        return
    }
    running.participants.removeAll { $0.id != .host }
    thinner.state = .running(running)
    removed.inject("a", raw: roomEventFrame(.snapshot(
        header: MatchRoomEventHeader(roomID: removed.host.roomID ?? MatchRoomID(rawValue: 0),
                                     revision: (removed.client("a")?.revision ?? 0) + 5,
                                     hostNowMs: UInt64(removed.now * 1000), audience: .broadcast),
        value: thinner)))
    let aRemoved = removed.notices("a")
    check(aRemoved == [.disableAndAbort(.droppedByHost, matchID: roomMatch(1))] && removed.client("a")?.isParticipating == false,
          "a participant missing from the match in the authoritative snapshot is told to disable and abort")
    check(removed.client("a")?.stage == .inRoom, "it stays in the room as a spectator")
    removed.assertConsistent()

    // 房主已经开出了下一局，本机还在跑上一局：上一局按被房主移出收尾（失能并中止），本机在名单里就照常接受新一局
    let next = roomNetStarted(ready: ["a"], waiting: ["b"])
    next.advance(5.6)
    check(roomLocal(next.notices("a")) == [.matchStarted(roomMatch(1)), .phaseChanged(roomMatch(1), .transition),
                                          .phaseChanged(roomMatch(1), .teleop)],
          "the participant is in Teleop before it stops hearing the host")
    next.cut("a", toHost: true, toClient: false)
    next.abortMatch()
    next.returnToLobby()
    // 本机不知道上一局已经结束，照常提交 Ready；房主在大厅里照常接受，并开出第二局
    next.setReady("a")
    next.hostCall { host, now in host.setReady(true, at: now) }
    next.startMatch()
    next.cut("a", toHost: true, toClient: true)
    // 等待开赛期间房主每 0.2 秒重发一次快照：第一份在 0.2–0.3 秒后到，离开赛还有 1.7–1.8 秒
    next.advance(1.2)
    let aNext = next.notices("a")
    if aNext.first == .disableAndAbort(.droppedByHost, matchID: roomMatch(1)),
       case .local(.matchArmed(let matchID, let startIn))? = aNext.last, aNext.count == 2 {
        check(matchID == roomMatch(2) && startIn > 1.5 && startIn <= 1.9,
              "the stale match is closed out as dropped by the host, and the member is armed for the new one (start in \(startIn) s)")
    } else {
        check(false, "the stale match ends in a disable and the new match arms the member, got \(aNext)")
    }
    next.advance(2.2)
    check(roomLocal(next.notices("a")) == [.matchStarted(roomMatch(2))] && next.client("a")?.currentPhase == .auto
          && next.host.currentMatch?.participants.contains { $0.id == next.memberID("a") } == true,
          "it starts the new match at its unified instant")
    next.assertConsistent()
}

// MARK: - 已结束那一局的快照：不能把本机武装起来，也不算错过开赛

func matchRoomLoopbackFinishedSnapshotTests() {
    // 开赛帧与等待开赛期间的快照都没送到，等待期间房主就中止了这一局：
    // 本机对这一局唯一见到的是「它已经结束」的权威快照，而名单里仍有本机。
    let early = roomNet(["a", "b"])
    early.hostCall { host, now in host.setReady(true, at: now) }
    early.setReady("a")
    early.cut("a", toHost: true, toClient: false)
    early.startMatch()
    early.abortMatch()
    early.cut("a", toHost: true, toClient: true)
    early.drainAll()
    early.advance(1.2)
    let aEarly = early.notices("a")
    check(aEarly.isEmpty, "a snapshot of an already-finished match arms nobody: \(aEarly)")
    check(early.client("a")?.isParticipating == false && early.client("a")?.currentPhase == nil,
          "the member is not armed and has not started a match the host already aborted")
    check(early.client("a")?.stage == .inRoom && early.client("a")?.roomState?.match?.id == roomMatch(1),
          "it stays in the room and only sees the finished match")
    check(early.sentCommands("a").allSatisfy { if case .rejoinRoom = $0 { return false }; return true },
          "it never asks to rejoin over a match it was never armed for")
    early.advance(3)
    check(roomLocal(early.notices("a")).isEmpty && early.client("a")?.isParticipating == false,
          "nothing ever starts for that match, not even at its long-passed start instant")
    early.assertConsistent()

    // 同样的快照在统一开赛时刻之后才到：也不算「错过开赛」。本机从未在这一局里，无从作废。
    // 房主超时放宽到 8 秒，成员听不到房主的那 2.5 秒不算失联。
    let patient = MatchRoomTimings(heartbeatInterval: 1, armingInterval: 0.2, memberTimeout: 3, hostTimeout: 8,
                                   roomLostTimeout: 20, reservationRetention: 10, startLead: 2, joinTimeout: 2)
    let late = roomNet(["a", "b"], timings: patient)
    late.hostCall { host, now in host.setReady(true, at: now) }
    late.setReady("a")
    late.cut("a", toHost: true, toClient: false)
    late.startMatch()
    late.advance(1)
    late.abortMatch()
    late.advance(1.5)
    late.cut("a", toHost: true, toClient: true)
    late.drainAll()
    late.advance(1.2)
    check(late.client("a")?.roomState?.match?.id == roomMatch(1) && late.client("a")?.roomState?.isLobby == false,
          "precondition: the member has adopted the finished-match snapshot")
    let aLate = late.notices("a")
    check(aLate.isEmpty, "a finished-match snapshot arriving after the start instant forfeits nothing: \(aLate)")
    check(late.client("a")?.stage == .inRoom && late.client("a")?.isParticipating == false,
          "the member is still in the room as a spectator, not stuck rejoining")
    check(late.sentCommands("a").allSatisfy { if case .rejoinRoom = $0 { return false }; return true },
          "no rejoin is requested")
    late.assertConsistent()
}

// MARK: - 权威版本号：房主每次状态变化都 +1，包括周期推进与关房里的变化

func matchRoomLoopbackRevisionTests() {
    // 成员心跳超时：变化是在 poll() 里发现的。b 两个方向都断：发不出心跳，也收不到快照、无从重连。
    let net = roomNet(["a", "b"])
    let b = net.memberID("b")
    net.cut("b", toHost: false, toClient: false)
    let beforeTimeout = net.host.revision
    net.advance(3.3)
    check(net.host.members.first { $0.id == b }?.isConnected == false, "precondition: the silent member is marked disconnected")
    check(net.host.revision == beforeTimeout + 1, "a member timing out in poll() advances the revision by exactly 1")

    // 身份保留到期：记录是在 poll() 里删除的
    let beforeExpiry = net.host.revision
    net.advance(10.3)
    check(net.host.members.allSatisfy({ $0.id != b }), "precondition: the reservation has expired")
    check(net.host.revision == beforeExpiry + 1, "an expired reservation removed in poll() advances the revision by exactly 1")
    net.assertConsistent()

    // 等待开赛 → 比赛中
    let started = roomNetStarted(ready: ["a"])
    let beforeRunning = started.host.revision
    started.advance(2.3)
    check(started.client("a")?.currentPhase == .auto, "precondition: the match is running")
    check(started.host.revision == beforeRunning + 1, "a match moving from armed to running in poll() advances the revision by exactly 1")
    started.assertConsistent()

    // 关闭房间
    let closed = roomNet(["a"])
    let beforeClose = closed.host.revision
    closed.closeRoom()
    check(!closed.host.isHosting && closed.host.revision == beforeClose + 1, "closing the room advances the revision by exactly 1")
    closed.assertConsistent()

    // 乱序：变化之前的旧快照晚到，不能把已经掉线的成员「拉回在线」
    let reordered = roomNet(["a", "b"])
    let offline = reordered.memberID("b")
    guard let older = reordered.client("a")?.snapshot, let olderRevision = reordered.client("a")?.revision,
          let room = reordered.host.roomID else {
        check(false, "precondition: the room is open and member a has a snapshot")
        reordered.assertConsistent()
        return
    }
    reordered.cut("b", toHost: false, toClient: false)
    reordered.advance(3.3)
    guard let freshRevision = reordered.client("a")?.revision,
          reordered.client("a")?.snapshot?.members.first { $0.id == offline }?.isConnected == false else {
        check(false, "precondition: member a has seen member b drop")
        reordered.assertConsistent()
        return
    }
    check(freshRevision > olderRevision, "the snapshot that reports the disconnect carries a newer revision")
    reordered.inject("a", raw: roomEventFrame(.snapshot(
        header: MatchRoomEventHeader(roomID: room, revision: olderRevision, hostNowMs: UInt64(reordered.now * 1000),
                                     audience: .broadcast),
        value: older)))
    check(reordered.client("a")?.revision == freshRevision
          && reordered.client("a")?.snapshot?.members.first { $0.id == offline }?.isConnected == false,
          "a delayed snapshot from before the change is rejected: the offline member is not rolled back to online")
    reordered.assertConsistent()
}

// MARK: - 房主时钟跳过开赛时刻：直接结束，不补发开赛

func matchRoomLoopbackSkippedMatchTests() {
    // 本机挂起后醒来：统一开赛时刻（第 2 秒）与时间表结束时刻（第 35 秒）都已经过去。
    // 时钟跳变是房主本机的事，成员都在线（跳变后先补一次心跳），场景里只有「跳过整局」这一件事。
    let over = roomNetStarted(ready: ["a"], waiting: ["b"])
    over.drainAll()
    over.clock.time = 40
    let room = over.host.roomID ?? MatchRoomID(rawValue: 0)
    over.wireCommand(from: "a", .heartbeat(roomID: room, memberID: over.memberID("a")))
    over.wireCommand(from: "b", .heartbeat(roomID: room, memberID: over.memberID("b")))
    over.drainAll()
    over.hostCall { host, now in host.poll(at: now) }
    if case .finished(_, let reason) = over.host.state {
        check(reason == .completed, "a match the clock skipped entirely ends as completed")
    } else {
        check(false, "a match the clock skipped entirely is over, but the room is in \(over.host.state)")
    }
    check(roomLocal(over.takeHostNotices()) == [.matchEnded(roomMatch(1), .completed)],
          "the host reports the end of the skipped match and never reports a start for it")
    check(roomLocal(over.notices("a")) == [.matchEnded(roomMatch(1), .completed)] && over.client("a")?.isParticipating == false,
          "the participant is told the match ended and stops following it")
    check(roomLocal(over.notices("b")).isEmpty, "a waiting member hears nothing")
    over.advance(1)
    check(roomLocal(over.notices("a")).isEmpty && roomLocal(over.takeHostNotices()).isEmpty,
          "no start or phase event is ever produced for the skipped match")
    over.assertConsistent()

    // 跳过了统一开赛时刻，但没跳过整局，而且超出了容差（0.5 秒）：本机已不可能按统一时刻开始，这一局作废
    let stalled = roomNetStarted(ready: ["a"], waiting: ["b"])
    stalled.drainAll()
    stalled.clock.time = 2.8
    stalled.hostCall { host, now in host.poll(at: now) }
    if case .finished(_, let reason) = stalled.host.state {
        check(reason == .abortedByHost, "a match whose start instant the host overslept ends as aborted by the host")
    } else {
        check(false, "a match whose start instant the host overslept is over, but the room is in \(stalled.host.state)")
    }
    check(roomLocal(stalled.takeHostNotices()) == [.matchEnded(roomMatch(1), .abortedByHost)],
          "the host reports the end and never a start for a match it overslept")
    check(roomLocal(stalled.notices("a")) == [.matchEnded(roomMatch(1), .abortedByHost)]
          && stalled.client("a")?.isParticipating == false,
          "the participant is told the match was aborted instead of starting it late")
    stalled.assertConsistent()

    // 没超出容差：照常开始（对照组）
    let prompt = roomNetStarted(ready: ["a"], waiting: ["b"])
    prompt.drainAll()
    prompt.clock.time = 2.3
    prompt.hostCall { host, now in host.poll(at: now) }
    check(roomLocal(prompt.takeHostNotices()) == [.matchStarted(roomMatch(1))], "within the tolerance the host starts the match as usual")
    prompt.advance(0.1)
    check(roomLocal(prompt.notices("a")) == [.matchStarted(roomMatch(1))] && prompt.client("a")?.currentPhase == .auto,
          "and so does the participant")
    prompt.assertConsistent()
}

// MARK: - 房主自己的凭证不能被网络上的入房 / 重连拿去用

func matchRoomLoopbackHostTokenTests() {
    // 房主建房时从随机源依次取房间标识、房间码、凭证：同一个种子能复现出房主那一枚（0x1000 是回环夹具的默认种子）。
    let hostSource = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 0x1000))
    _ = hostSource.roomID()
    _ = hostSource.roomCode()
    let hostToken = hostSource.resumeToken()

    // 大厅里：拿房主的凭证来重连。把它认成房主自己的话，房主就成了「失联成员重新接回」——Ready 被清零。
    let lobby = roomNet(["a"])
    lobby.hostCall { host, now in host.setReady(true, at: now) }
    let revision = lobby.host.revision
    let rejoined = lobby.wireCommand(from: "a", sender: .unassociated,
                                     .rejoinRoom(requestID: 700, roomCode: lobby.host.roomCode ?? MatchRoomCode("000000")!,
                                                 resumeToken: hostToken))
    check(roomRejection(rejoined, requestID: 700) == .unknownResumeToken,
          "a rejoin that presents the host's own token is refused as an unknown token")
    check(lobby.host.canStart && lobby.host.revision == revision, "the host's own Ready is untouched")
    lobby.assertConsistent()

    // 比赛中：把它认成房主自己的话，房主会被移出它正在进行的局次，之后的快照都不再自洽
    let running = roomNetStarted(ready: ["a"], waiting: ["b"])
    running.advance(3)
    let before = running.host.revision
    let midmatch = running.wireCommand(from: "a", sender: .unassociated,
                                       .rejoinRoom(requestID: 701, roomCode: running.host.roomCode ?? MatchRoomCode("000000")!,
                                                   resumeToken: hostToken))
    check(roomRejection(midmatch, requestID: 701) == .unknownResumeToken,
          "mid-match, a rejoin that presents the host's own token is refused the same way")
    check(running.host.currentMatch?.participants.first?.id == .host && running.host.revision == before,
          "the host stays in its own match")
    check(running.client("a")?.currentPhase == .auto, "and the running match is undisturbed")
    running.assertConsistent()

    // 入房：把它认成房主自己的话，对方会收到写着「成员 1」——房主身份——的确认
    let joining = roomNet(["a"])
    joining.addNode("x")
    let ack = joining.wireCommand(from: "x", sender: .unassociated,
                                  .joinRoom(requestID: 702, roomCode: joining.host.roomCode ?? MatchRoomCode("000000")!,
                                            name: "rogue", resumeToken: hostToken))
    var granted: MatchRoomMemberID?
    for event in ack {
        if case .joined(_, let memberID, _, 702, _) = event { granted = memberID }
    }
    check(granted != nil && granted != .host,
          "a join that presents the host's own token is never answered with the host's identity (got \(granted?.description ?? "no answer"))")
    check(joining.host.members.filter { $0.isHost }.count == 1 && joining.host.members.first?.id == .host,
          "the room still has exactly one host")
    joining.assertConsistent()
}

// MARK: - 入房 / 重连确认里的房间码对不上：不进这个房间

func matchRoomLoopbackForeignRoomCodeTests() {
    let net = roomNet(["a", "b"])
    let room = net.host.roomID ?? MatchRoomID(rawValue: 0)
    let elsewhere = MatchRoomCode("999991")!

    // 入房：确认回显了本机的凭证与请求号，随附的快照却属于另一个房间
    net.addNode("y")
    net.cut("y", toHost: false, toClient: false)
    net.join("y")
    guard case .joinRoom(let waiting, _, _, let token)? = net.sentCommands("y").first, let snapshot = net.host.snapshot else {
        check(false, "precondition: y sent its join and the room is open")
        net.assertConsistent()
        return
    }
    var foreign = snapshot
    foreign.roomCode = elsewhere
    net.inject("y", raw: roomEventFrame(.joined(
        header: MatchRoomEventHeader(roomID: room, revision: 50, hostNowMs: 0, audience: .sender),
        memberID: net.memberID("b"), resumeToken: token, requestID: waiting, snapshot: foreign)))
    check(roomLocal(net.notices("y")) == [.joinFailed(.inconsistentHost)] && net.client("y")?.stage == .entry
          && net.client("y")?.memberID == nil,
          "a join confirmation carrying another room's code is an inconsistent host, not a way in")
    check(net.commandCount("y") == 1, "the member sends nothing more to that host")
    net.assertConsistent()

    // 重连：同样的确认让一个正在重连的成员「接回」一个陌生的房间
    let mute = roomNet(["a"])
    mute.cut("a", toHost: false, toClient: true)
    mute.advance(3.3)
    check(mute.client("a")?.stage == .rejoining, "precondition: the member is asking to rejoin")
    mute.drainAll()
    guard case .rejoinRoom(let waiting, _, let token)? = mute.sentCommands("a").last, let snapshot = mute.host.snapshot else {
        check(false, "precondition: the member sent a rejoin")
        mute.assertConsistent()
        return
    }
    var stranger = snapshot
    stranger.roomCode = elsewhere
    for index in stranger.members.indices { stranger.members[index].isConnected = true }
    mute.inject("a", raw: roomEventFrame(.joined(
        header: MatchRoomEventHeader(roomID: room, revision: 50, hostNowMs: UInt64(mute.now * 1000), audience: .sender),
        memberID: mute.memberID("a"), resumeToken: token, requestID: waiting, snapshot: stranger)))
    check(roomLocal(mute.notices("a")) == [.roomEnded(.inconsistentHostState)] && mute.client("a")?.stage == .entry
          && mute.client("a")?.snapshot == nil,
          "a rejoin confirmation carrying another room's code ends the membership instead of reattaching it")
    mute.assertConsistent()
}

// MARK: - 时钟滤波：只采信已采纳的帧，过期的坏样本不能卡住门限

func matchRoomLoopbackClockFilterTests() {
    // 过期版本号的伪造快照，hostNowMs 比真值大 1.5 秒（在跳变门限 2 秒之内）。
    // 它本来就该被丢弃；丢弃之前也不许碰时钟估计，否则统一开赛时刻会被整体提前 1.5 秒。
    let forged = roomNet(["a", "b"])
    forged.hostCall { host, now in host.setReady(true, at: now) }
    forged.setReady("a")
    guard let snapshot = forged.client("a")?.snapshot, let revision = forged.client("a")?.revision,
          let room = forged.host.roomID else {
        check(false, "precondition: the room is open and member a has adopted a snapshot")
        forged.assertConsistent()
        return
    }
    forged.inject("a", raw: roomEventFrame(.snapshot(
        header: MatchRoomEventHeader(roomID: room, revision: revision - 1, hostNowMs: 1_500, audience: .broadcast),
        value: snapshot)))
    check(forged.client("a")?.revision == revision, "precondition: the stale-revision frame is dropped")
    forged.drainAll()
    forged.startMatch()
    check(roomArmed(forged.notices("a"), matchID: 1, lead: 2, then: []),
          "a stale-revision frame with a skewed host clock leaves the member's clock estimate alone")
    forged.assertConsistent()

    // 第一帧迟到 3 秒：这个样本偏大 3 秒，之后正常的样本离它超过 2 秒，全被跳变门限挡在外面。
    // 过了 5 秒观察窗口它就该被清掉，估计随之回到正常值。
    // 判跳变若在清样本之前，它就会一直卡在那儿：正常样本进不来，也就没有任何东西去触发清理。
    let patient = MatchRoomTimings(heartbeatInterval: 1, armingInterval: 0.2, memberTimeout: 3, hostTimeout: 3,
                                   roomLostTimeout: 20, reservationRetention: 10, startLead: 2, joinTimeout: 6)
    let late = MatchRoomLoopback(timings: patient)
    late.createRoom()
    for (phase, seconds) in [(MatchRoomPhase.auto, 2), (.transition, 1), (.teleop, 30)] {
        late.hostCall { host, now in host.setDuration(seconds, for: phase, at: now) }
    }
    late.addNode("a")
    late.hold("a", true)
    late.dropFrames("a", .snapshots, true)
    late.join("a")
    late.join("b")
    late.advance(3)
    late.releaseHeld("a")
    late.dropFrames("a", .snapshots, false)
    check(late.client("a")?.stage == .inRoom, "the member is in the room once its 3-second-late confirmation arrives")
    late.hostCall { host, now in host.setReady(true, at: now) }
    late.setReady("a")
    // 坏样本在第 3 秒记下，第 8 秒之后过期；第 9 秒的周期快照是第一份能被采信的正常样本
    late.advance(7.2)
    late.drainAll()
    late.startMatch()
    check(roomArmed(late.notices("a"), matchID: 1, lead: 2, then: []),
          "after the observation window the clock estimate recovers from a first frame that arrived 3 seconds late")
    late.advance(2.2)
    check(roomLocal(late.notices("a")) == [.matchStarted(roomMatch(1))] && late.host.state.match?.id == roomMatch(1)
          && late.client("a")?.currentPhase == .auto,
          "so the member starts together with the host instead of 3 seconds behind");
    late.assertConsistent()
}

// MARK: - 房主失联、房间关闭、房主中止、比赛中途离房

func matchRoomLoopbackHostLostTests() {
    // 房主失联：全员失能；等过上限认定房间结束
    let lost = roomNetStarted(ready: ["a"], waiting: ["b"])
    lost.advance(3)
    check(roomLocal(lost.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before the host disappears")
    // 走进 Teleop 再断，失联判定窗口里没有阶段边界
    lost.advance(2.6)
    check(roomLocal(lost.notices("a")) == [.phaseChanged(roomMatch(1), .transition), .phaseChanged(roomMatch(1), .teleop)],
          "the participant has reached Teleop before the host disappears")
    lost.cut("a", toHost: false, toClient: false)
    lost.cut("b", toHost: false, toClient: false)
    lost.advance(4)
    let aLost = lost.notices("a"), bLost = lost.notices("b")
    check(roomSafety(aLost) == [.hostLost] && lost.client("a")?.stage == .hostLost,
          "a participant that loses the host is told to disable and abort")
    check(roomSafety(bLost) == [.hostLost], "a waiting member is told to disable too: the room state can no longer be confirmed")
    check(roomLocal(aLost) == [.hostLost] && roomLocal(bLost) == [.hostLost], "both members report the host as lost")
    check(lost.client("a")?.isParticipating == false, "the participant stops following the match at once")

    // 链路恢复：以原身份接回，未 Ready，不补入，也没有新的比赛输出
    lost.cut("a", toHost: true, toClient: true)
    lost.cut("b", toHost: true, toClient: true)
    lost.advance(1.5)
    check(lost.client("a")?.stage == .inRoom && lost.client("a")?.isReady == false && lost.client("a")?.isParticipating == false,
          "the participant reattaches without Ready and without rejoining the match")
    let aBack = lost.notices("a"), bBack = lost.notices("b")
    check(roomLocal(aBack) == [.reattached] && roomLocal(bBack) == [.reattached], "both members report one reattach")
    check(roomSafety(aBack).isEmpty && roomSafety(bBack).isEmpty, "reattaching raises no new disable event")

    // 房主彻底失联：再次失能，等过上限后成员离开房间
    lost.cut("a", toHost: false, toClient: false)
    lost.cut("b", toHost: false, toClient: false)
    lost.advance(24)
    let aGone = lost.notices("a")
    check(roomSafety(aGone) == [.hostLost], "losing the host a second time again demands a local disable")
    check(roomLocal(aGone) == [.hostLost, .roomEnded(.hostLost)], "after the waiting limit the member leaves the room")
    check(lost.client("a")?.stage == .entry && lost.client("a")?.isInRoom == false,
          "the member is back at the entry point with no room")
    check(lost.client("a")?.snapshot == nil && lost.client("a")?.roomID == nil && lost.client("a")?.memberID == nil,
          "no trace of the room is left behind")
    lost.cut("a", toHost: true, toClient: true)
    lost.advance(2)
    check(roomLocal(lost.notices("a")).isEmpty && lost.client("a")?.stage == .entry,
          "nothing re-attaches once the room was declared over")
    lost.assertConsistent()

    // 传输层已经确定连接断了（接口掉线、连接被重置）：不等超时，立刻失能
    let abrupt = roomNetStarted(ready: ["a"], waiting: ["b"])
    abrupt.advance(3)
    check(roomLocal(abrupt.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before the link drops")
    abrupt.cut("a", toHost: false, toClient: false)
    abrupt.nodeCall("a") { client, now in client.linkLost(at: now) }
    let aCut = abrupt.notices("a")
    check(roomSafety(aCut) == [.hostLost] && roomLocal(aCut) == [.hostLost],
          "a transport that knows the link is down reports the host as lost at once")
    check(abrupt.client("a")?.stage == .hostLost && abrupt.client("a")?.isParticipating == false,
          "the participant stops following the match the moment the link is known to be down")
    abrupt.nodeCall("a") { client, now in client.linkLost(at: now) }
    check(roomSafety(abrupt.notices("a")).isEmpty, "a repeated link-down notification raises no second disable event")
    abrupt.advance(5)
    check(roomSafety(abrupt.notices("a")).isEmpty && abrupt.client("a")?.stage == .hostLost,
          "the timeout that follows raises no second disable event either")
    abrupt.cut("a", toHost: true, toClient: true)
    abrupt.advance(1.5)
    check(abrupt.client("a")?.stage == .inRoom && abrupt.client("a")?.isReady == false && abrupt.client("a")?.isParticipating == false,
          "after the link returns the member is back in the room, not Ready, not in the match")
    check(roomLocal(abrupt.notices("a")) == [.reattached] && roomSafety(abrupt.notices("a")).isEmpty,
          "recovery reports one reattach and no new match output")
    // 不在房间里时，断线通知无事可做
    abrupt.addNode("c")
    abrupt.nodeCall("c") { client, now in client.linkLost(at: now) }
    check(abrupt.client("c")?.stage == .entry && roomLocal(abrupt.notices("c")).isEmpty && roomSafety(abrupt.notices("c")).isEmpty,
          "a link-down notification outside a room is a no-op")
    abrupt.assertConsistent()

    // 房主关闭房间
    let closed = roomNetStarted(ready: ["a"], waiting: ["b"])
    closed.advance(3)
    check(roomLocal(closed.notices("a")) == [.matchStarted(roomMatch(1))]
          && roomLocal(closed.takeHostNotices()) == [.matchStarted(roomMatch(1))],
          "host and participant are both following the match before the room closes")
    closed.closeRoom()
    check(!closed.host.isHosting && closed.host.isClosed, "closing the room ends it on the host")
    let aClosed = closed.notices("a"), bClosed = closed.notices("b")
    check(roomSafety(aClosed) == [.roomClosed] && roomSafety(bClosed) == [.roomClosed],
          "every member is told to disable and abort when the room closes")
    check(roomLocal(aClosed) == [.roomEnded(.closedByHost)] && roomLocal(bClosed) == [.roomEnded(.closedByHost)],
          "both members leave the room")
    check(closed.client("a")?.stage == .entry && closed.client("b")?.stage == .entry,
          "closing puts every member back at the entry point")
    let hostClosed = closed.takeHostNotices()
    check(roomSafety(hostClosed) == [.roomClosed] && roomLocal(hostClosed) == [.roomEnded(.closedByHost)],
          "the host's own room practice output ends in a disable as well")
    closed.join("c")
    check(roomLocal(closed.notices("c")) == [.joinFailed(.rejected(.notHosting))] && closed.client("c")?.stage == .entry,
          "a closed host refuses new joins")
    closed.assertConsistent()

    // 房主中止比赛
    let aborted = roomNetStarted(ready: ["a"], waiting: ["b"])
    aborted.advance(3)
    check(roomLocal(aborted.notices("a")) == [.matchStarted(roomMatch(1))]
          && roomLocal(aborted.takeHostNotices()) == [.matchStarted(roomMatch(1))],
          "host and participant are both following the match before it is aborted")
    aborted.abortMatch()
    check(roomLocal(aborted.notices("a")) == [.matchEnded(roomMatch(1), .abortedByHost)] && aborted.client("a")?.isParticipating == false,
          "a participant is told the match ended by the host and stops following it")
    check(roomLocal(aborted.takeHostNotices()) == [.matchEnded(roomMatch(1), .abortedByHost)],
          "the host's own timeline ends with it")
    check(roomLocal(aborted.notices("b")).isEmpty, "a waiting member hears no match event")
    if case .finished(_, let reason) = aborted.host.state {
        check(reason == .abortedByHost, "the room records that the match was aborted")
    } else {
        check(false, "the aborted match is in the finished state")
    }
    aborted.abortMatch()
    check(roomLocal(aborted.takeHostNotices()) == [.rejected(.noActiveMatch)], "an already-ended match cannot be aborted again")
    aborted.assertConsistent()

    // 成员在比赛中途主动离房
    let left = roomNetStarted(ready: ["a"], waiting: ["b"])
    left.advance(3)
    check(roomLocal(left.notices("a")) == [.matchStarted(roomMatch(1))], "the participant is in Auto before it leaves")
    let a = left.memberID("a")
    left.nodeCall("a") { client, _ in client.leave() }
    let aLeft = left.notices("a")
    check(roomSafety(aLeft) == [.leftRoom] && roomLocal(aLeft) == [.roomEnded(.left)],
          "leaving mid-match demands a local disable first")
    check(left.client("a")?.stage == .entry && left.client("a")?.snapshot == nil, "the member that left has no room state")
    check(left.host.members.allSatisfy { $0.id != a }, "the host drops the member that left")
    check(left.host.currentMatch?.participants.map(\.id) == [.host], "the host takes it out of the running match")
    let bStays = left.notices("b")
    check(left.client("b")?.snapshot?.members.count == 2 && roomSafety(bStays).isEmpty && roomLocal(bStays).isEmpty,
          "the match goes on for everyone else without any new event")
    check(left.host.currentMatch?.id == roomMatch(1), "the match itself is still running")
    left.assertConsistent()
}

// MARK: - 入房失败与房间满员

func matchRoomLoopbackJoinFailureTests() {
    let net = roomNet(["a"])
    let code = net.host.roomCode ?? MatchRoomCode("000000")!

    net.join("x", code: MatchRoomCode("999991")!)
    check(roomLocal(net.notices("x")) == [.joinFailed(.rejected(.roomNotFound))] && net.client("x")?.stage == .entry,
          "a wrong room code is refused and the member stays at the entry point")
    check(net.host.members.count == 2, "a refused join does not touch the roster")

    net.addNode("y")
    net.cut("y", toHost: false, toClient: false)
    net.join("y")
    check(net.client("y")?.stage == .joining, "joining waits for the host to answer")
    net.advance(2.5)
    check(roomLocal(net.notices("y")) == [.joinFailed(.noResponse)] && net.client("y")?.stage == .entry,
          "no answer within the join timeout fails the join")
    net.cut("y", toHost: true, toClient: true)
    net.advance(1.5)
    check(net.client("y")?.stage == .entry && roomLocal(net.notices("y")).isEmpty,
          "the member does not join by itself once the link returns")
    net.join("y")
    check(net.client("y")?.stage == .inRoom, "the member can try again")

    // 入房请求还没得到答复就放弃：除了那条入房请求，不再向房主发任何东西
    net.addNode("z")
    net.cut("z", toHost: false, toClient: false)
    net.nodeCall("z") { client, now in client.join(code: code, name: "   ", at: now) }
    check(roomLocal(net.notices("z")) == [.joinFailed(.rejected(.invalidName))] && net.commandCount("z") == 0,
          "an invalid display name never leaves the device")
    net.nodeCall("z") { client, now in client.join(code: code, name: "DS Z", at: now) }
    check(net.client("z")?.stage == .joining, "the valid join is waiting for the host's answer")
    net.nodeCall("z") { client, _ in client.leave() }
    check(roomLocal(net.notices("z")) == [.roomEnded(.left)] && net.client("z")?.stage == .entry,
          "giving up while joining leaves nothing behind")
    check(net.commandCount("z") == 1 && net.host.members.count == 3,
          "giving up while joining sends nothing to the host beyond the join it already sent")

    let full = roomNet(["a", "b", "c", "d", "e"])
    check(full.host.members.count == 6 && full.host.members.map(\.station) == AllianceStation.allCases,
          "six members fill all six stations")
    full.join("f")
    check(roomLocal(full.notices("f")) == [.joinFailed(.rejected(.roomFull))] && full.host.members.count == 6,
          "a seventh member is refused: there is no free station")
    // 离开的是编号最大的那位：站位可以让出来，成员号不再发给别人
    full.nodeCall("e") { client, _ in client.leave() }
    full.join("g")
    check(full.client("g")?.stage == .inRoom && full.client("g")?.localMember?.station == .blue3,
          "a freed station can be taken by the next member")
    check(full.memberID("g").rawValue == 7, "the member number of someone who left is never handed out again")
    full.assertConsistent()
    net.assertConsistent()
}

// MARK: - 断线成员的身份保留到期

func matchRoomLoopbackReservationTests() {
    let net = roomNet(["a"])
    let a = net.memberID("a")
    net.cut("a", toHost: false, toClient: false)
    net.advance(4)
    let record = net.host.members.first { $0.id == a }
    check(record?.isConnected == false && record?.station == .red2,
          "a disconnected member keeps its station while its identity is reserved")
    net.join("d")
    check(net.client("d")?.localMember?.station == .red3, "a later joiner does not take a reserved station")

    net.advance(11)
    check(net.host.members.allSatisfy { $0.id != a } && net.client("d")?.snapshot?.members.count == 2,
          "after the retention window the host forgets the disconnected member")
    net.hostCall { host, now in host.assign(net.memberID("d"), to: .red2, at: now) }
    check(roomLocal(net.takeHostNotices()).isEmpty && net.client("d")?.localMember?.station == .red2,
          "the station freed by the expired reservation can be assigned again")

    net.cut("a", toHost: true, toClient: true)
    net.advance(1.5)
    let expired = net.notices("a")
    check(roomLocal(expired) == [.hostLost, .roomEnded(.reservationLost)] && net.client("a")?.stage == .entry,
          "a member whose reservation expired cannot resume its old identity")
    check(roomSafety(expired) == [.hostLost], "the only disable event is the one raised when the host was lost")
    check(net.host.members.count == 2 && net.host.members.allSatisfy { $0.id != a },
          "the expired member does not come back on the host")
    net.assertConsistent()
}

// MARK: - 错过统一开赛时刻：不补入已经开始的局次

func matchRoomLoopbackMissedStartTests() {
    // 开赛帧迟到：收到时统一开赛时刻已经过去
    let late = roomNet(["a", "b"])
    late.hostCall { host, now in host.setReady(true, at: now) }
    late.setReady("a")
    late.hold("a", true)
    late.startMatch()
    late.advance(2.3)
    check(late.client("a")?.isParticipating == false, "while the start frame is held back the member is not armed")
    late.releaseHeld("a")
    let lateOut = late.notices("a")
    check(roomLocal(lateOut) == [.startMissed(roomMatch(1)), .reattached],
          "a start frame that arrives after the unified instant forfeits the match and resyncs with the host")
    check(roomSafety(lateOut).isEmpty, "a missed start never began, so it raises no disable event")
    check(late.client("a")?.stage == .inRoom && late.client("a")?.isParticipating == false && late.client("a")?.isReady == false,
          "the member stays in the room as a spectator")
    check(late.host.currentMatch?.participants.map(\.id) == [.host],
          "the host is told to drop it, instead of listing a member who is not following the match")
    late.advance(3)
    check(roomLocal(late.notices("a")).isEmpty, "no phase or start output ever reaches the member for that match")
    late.assertConsistent()

    // 本机卡顿：开赛时刻在卡顿期间过去，醒来已经晚了
    let stalled = roomNet(["a", "b"])
    stalled.hostCall { host, now in host.setReady(true, at: now) }
    stalled.setReady("a")
    stalled.startMatch()
    stalled.drainAll()
    stalled.advance(1)
    check(stalled.client("a")?.isParticipating == true && stalled.client("a")?.currentPhase == nil,
          "the member is armed, waiting for the unified start instant")
    stalled.pause("a", true)
    stalled.advance(1.8)
    check(stalled.client("a")?.currentPhase == nil, "a stalled member does not advance on its own")
    stalled.pause("a", false)
    stalled.advance(0.1)
    let stalledOut = stalled.notices("a")
    check(roomLocal(stalledOut) == [.startMissed(roomMatch(1)), .reattached],
          "waking after the start instant passed forfeits the match instead of jumping in late")
    check(roomSafety(stalledOut).isEmpty, "a forfeited start raises no disable event")
    check(stalled.client("a")?.isParticipating == false && stalled.client("a")?.stage == .inRoom,
          "the stalled member is back in the room, out of the match")
    check(stalled.host.currentMatch?.participants.map(\.id) == [.host], "the host drops the stalled member from the match")
    stalled.assertConsistent()

    // 没有迟到：在容差内醒来照常开始
    let prompt = roomNet(["a", "b"])
    prompt.hostCall { host, now in host.setReady(true, at: now) }
    prompt.setReady("a")
    prompt.startMatch()
    prompt.drainAll()
    prompt.advance(1.9)
    prompt.pause("a", true)
    prompt.advance(0.2)
    prompt.pause("a", false)
    prompt.advance(0.1)
    check(roomLocal(prompt.notices("a")) == [.matchStarted(roomMatch(1))], "waking within the tolerance starts the match normally")
    check(prompt.client("a")?.currentPhase == .auto && prompt.host.currentMatch?.participants.count == 2,
          "the member is in Auto and the host still counts it as a participant")
    prompt.assertConsistent()
}

// MARK: - 第 1 步评审留下的三处纯核心修正，加上传输层重连要用的 linkRestored

func matchRoomLoopbackRejoinRoomIdentityTests() {
    /// 让成员 a 听得到房主、房主听不到 a：房主把 a 标成失联，a 随后请求重连。
    /// 返回它那条重连的请求号与凭证。
    func askingToRejoin(_ net: MatchRoomLoopback) -> (UInt32, MatchRoomResumeToken)? {
        net.cut("a", toHost: false, toClient: true)
        net.advance(3.3)
        net.drainAll()
        guard net.client("a")?.stage == .rejoining,
              case .rejoinRoom(let requestID, _, let token)? = net.sentCommands("a").last else { return nil }
        return (requestID, token)
    }
    /// 一份重连确认：凭证与请求号原样回显，帧头写 room，随附的快照是房主此刻的真实快照（人人都在线）。
    func confirmation(_ net: MatchRoomLoopback, _ pending: (UInt32, MatchRoomResumeToken), room: MatchRoomID) -> Data {
        var value = net.host.snapshot ?? MatchRoomSnapshot(roomCode: net.host.roomCode ?? MatchRoomCode("000000")!,
                                                           state: .lobby, schedule: roomTestSchedule, members: [])
        for index in value.members.indices { value.members[index].isConnected = true }
        return roomEventFrame(.joined(
            header: MatchRoomEventHeader(roomID: room, revision: 50, hostNowMs: UInt64(net.now * 1000), audience: .sender),
            memberID: net.memberID("a"), resumeToken: pending.1, requestID: pending.0, snapshot: value))
    }

    // 对照：房间标识没变，同样的确认照常接回
    let same = roomNet(["a", "b"])
    guard let pending = askingToRejoin(same), let room = same.host.roomID, let memberID = same.client("a")?.memberID else {
        check(false, "precondition: the member is asking to rejoin")
        same.assertConsistent()
        return
    }
    same.inject("a", raw: confirmation(same, pending, room: room))
    check(roomLocal(same.notices("a")) == [.reattached] && same.client("a")?.stage == .inRoom
          && same.client("a")?.memberID == memberID && same.client("a")?.roomID == room,
          "a rejoin confirmation that still names the same room reattaches the member as before")
    same.assertConsistent()

    // 帧头写着另一间房的标识：房主重开过房间，或者同一场地另一台房主撞了码。
    // 房间码与凭证都对得上，也不能接：接了，之后真房主的帧全被当成别的房间的广播而不理。
    let swapped = roomNet(["a", "b"])
    guard let foreign = askingToRejoin(swapped) else {
        check(false, "precondition: the member is asking to rejoin")
        swapped.assertConsistent()
        return
    }
    swapped.inject("a", raw: confirmation(swapped, foreign, room: MatchRoomID(rawValue: 777)))
    let out = swapped.notices("a")
    check(roomLocal(out) == [.roomEnded(.inconsistentHostState)] && swapped.client("a")?.stage == .entry
          && swapped.client("a")?.snapshot == nil && swapped.client("a")?.roomID == nil && swapped.client("a")?.memberID == nil,
          "a rejoin confirmation whose header names another room ends the membership instead of reattaching it")
    check(roomSafety(out).isEmpty, "it was not following a match, so nothing is asked to disable")
    let sendsBefore = swapped.commandCount("a")
    swapped.advance(2)
    check(swapped.commandCount("a") == sendsBefore && swapped.client("a")?.stage == .entry,
          "the member sends nothing more to that host")
    swapped.assertConsistent()
}

func matchRoomLoopbackNewerMatchSnapshotTests() {
    // a 在跟着第 1 局，此后听不到房主。房主中止了第 1 局、回到大厅、把时长改成最短，又开了第 2 局并让它跑完。
    // a 听觉恢复时收到的是「第 2 局已结束」的快照：第 1 局怎么结束的，a 无从得知。
    // 把第 2 局的原因安在第 1 局头上，等于替房主写了一份假记录（第 1 局明明是被中止的）。
    // 房主超时放宽到 60 秒：听不到房主的这几秒不算失联。
    let patient = MatchRoomTimings(heartbeatInterval: 1, armingInterval: 0.2, memberTimeout: 3, hostTimeout: 60,
                                   roomLostTimeout: 120, reservationRetention: 10, startLead: 2, joinTimeout: 2)
    let deaf = roomNet(["a", "b"], timings: patient)
    deaf.hostCall { host, now in host.setReady(true, at: now) }
    deaf.setReady("a")
    deaf.startMatch()
    deaf.drainAll()
    deaf.advance(3)
    check(deaf.client("a")?.currentPhase == .auto && deaf.host.currentMatch?.id == roomMatch(1),
          "precondition: a is following match 1 in Auto")
    deaf.drainAll()
    deaf.cut("a", toHost: true, toClient: false)
    deaf.abortMatch()
    deaf.returnToLobby()
    for (phase, seconds) in [(MatchRoomPhase.auto, 1), (.transition, 1), (.teleop, 1)] {
        deaf.hostCall { host, now in host.setDuration(seconds, for: phase, at: now) }
    }
    deaf.hostCall { host, now in host.setReady(true, at: now) }
    deaf.setReady("b")
    deaf.startMatch()
    deaf.advance(6)
    if case .finished(let ended, let reason) = deaf.host.state {
        check(ended.id == roomMatch(2) && reason == .completed, "precondition: the host has run match 2 to its natural end")
    } else {
        check(false, "precondition: match 2 is over on the host, but the room is in \(deaf.host.state)")
    }
    check(deaf.client("a")?.isParticipating == true && deaf.client("a")?.match?.id == roomMatch(1)
          && deaf.client("a")?.stage == .inRoom,
          "precondition: a still follows match 1, never having heard it end")
    deaf.cut("a", toHost: true, toClient: true)
    deaf.drainAll()
    deaf.advance(1.2)
    let out = deaf.notices("a")
    check(roomSafety(out) == [.droppedByHost] && roomLocal(out).isEmpty,
          "a snapshot that has already moved past a match this member never saw end asks it to disable, and invents no end for it: \(out)")
    check(deaf.client("a")?.isParticipating == false && deaf.client("a")?.stage == .inRoom
          && deaf.client("a")?.roomState?.match?.id == roomMatch(2),
          "it stops following the stale match and adopts the room as the host has it")
    deaf.advance(1)
    check(deaf.notices("a").isEmpty, "the periodic snapshots about that match trigger nothing further")
    deaf.assertConsistent()
}

func matchRoomLoopbackForgedLeadTests() {
    // 离谱的开赛帧：版本号更高、名单里有本机、距开赛 61 秒（超出 1–60 秒的合理范围）。
    // 这一帧本来就该被丢弃；丢弃之前也不许碰时钟估计：它的 hostNowMs 比真值大 1.9 秒（在 2 秒跳变门限之内），
    // 采信了它，估计就被拉低 1.9 秒，之后真正的开赛会提前 1.9 秒。
    let forged = roomNet(["a", "b"])
    forged.hostCall { host, now in host.setReady(true, at: now) }
    forged.setReady("a")
    guard let revision = forged.client("a")?.revision, let room = forged.host.roomID, let a = forged.client("a")?.memberID else {
        check(false, "precondition: the room is open and member a has adopted a snapshot")
        forged.assertConsistent()
        return
    }
    forged.inject("a", raw: roomEventFrame(.matchStarted(
        header: MatchRoomEventHeader(roomID: room, revision: revision + 60, hostNowMs: 1_900, audience: .broadcast),
        match: MatchRoomMatch(id: roomMatch(1), startAtMs: 62_900, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: a, name: "DS A", station: .red2),
        ]), schedule: roomTestSchedule)))
    check(roomLocal(forged.notices("a")).isEmpty && forged.client("a")?.isParticipating == false
          && forged.client("a")?.revision == revision,
          "a start frame with an absurd lead arms nobody and changes nothing")

    // 修复前这一帧已经把时钟样本记下了：真正的开赛换算到本机只剩 0.1 秒，提前 1.9 秒开始。
    forged.startMatch()
    check(roomArmed(forged.notices("a"), matchID: 1, lead: 2, then: []),
          "the discarded frame leaves the member's clock estimate alone: the real start still arms it 2 seconds ahead")
    check(abs((forged.client("a")?.match?.startAt ?? 0) - 2) < 0.01, "for the same unified instant as the host")
    forged.advance(2.2)
    check(roomLocal(forged.notices("a")) == [.matchStarted(roomMatch(1))] && forged.host.state.match?.id == roomMatch(1)
          && forged.client("a")?.currentPhase == .auto,
          "so it starts together with the host")
    forged.assertConsistent()
}

func matchRoomLoopbackOverflowingLeadTests() {
    // 距开赛的余量大到放不进 Int64 的开赛帧（版本号更高、名单里有本机）：同样该被丢弃，什么都不该变。
    // 修复前它被当成「开赛时刻已经过去」：报 startMissed、把这一局记成已处理并凭原身份重连，
    // 之后房主真正开这一局时，开赛帧就被「这一局已经处理过」挡在门外，本机永远武装不起来。
    let forged = roomNet(["a", "b"])
    forged.hostCall { host, now in host.setReady(true, at: now) }
    forged.setReady("a")
    guard let revision = forged.client("a")?.revision, let room = forged.host.roomID, let a = forged.client("a")?.memberID else {
        check(false, "precondition: the room is open and member a has adopted a snapshot")
        forged.assertConsistent()
        return
    }
    let sentBefore = forged.commandCount("a")
    forged.inject("a", raw: roomEventFrame(.matchStarted(
        header: MatchRoomEventHeader(roomID: room, revision: revision + 60, hostNowMs: 1_900, audience: .broadcast),
        match: MatchRoomMatch(id: roomMatch(1), startAtMs: UInt64.max, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: a, name: "DS A", station: .red2),
        ]), schedule: roomTestSchedule)))
    check(roomLocal(forged.notices("a")).isEmpty && forged.client("a")?.isParticipating == false
          && forged.client("a")?.revision == revision && forged.client("a")?.stage == .inRoom
          && forged.commandCount("a") == sentBefore,
          "a start frame whose lead overflows arms nobody and changes nothing: no startMissed, no rejoin")

    forged.startMatch()
    check(roomArmed(forged.notices("a"), matchID: 1, lead: 2, then: []),
          "the host's real start of that same match still arms the member 2 seconds ahead")
    forged.advance(2.2)
    check(roomLocal(forged.notices("a")) == [.matchStarted(roomMatch(1))] && forged.host.state.match?.id == roomMatch(1)
          && forged.client("a")?.currentPhase == .auto,
          "so it starts together with the host")
    forged.assertConsistent()
}

func matchRoomLoopbackLinkRestoredTests() {
    // 链路断了又接通，传输层叫一声 linkRestored：失联中的成员立刻凭原身份重连，不等房主的下一帧
    //（新连接在房主那里还没关联到成员，房主不会主动发来任何东西）。
    let abrupt = roomNetStarted(ready: ["a"], waiting: ["b"])
    abrupt.advance(3)
    abrupt.cut("a", toHost: false, toClient: false)
    abrupt.nodeCall("a") { client, now in client.linkLost(at: now) }
    check(abrupt.client("a")?.stage == .hostLost, "precondition: the member knows the link is down")
    abrupt.drainAll()
    abrupt.cut("a", toHost: true, toClient: true)
    let sentBefore = abrupt.commandCount("a")
    abrupt.nodeCall("a") { client, now in client.linkRestored(at: now) }
    let out = abrupt.notices("a")
    check(roomLocal(out) == [.reattached] && abrupt.commandCount("a") == sentBefore + 1,
          "one link-restored notification sends exactly one rejoin, and the member is back")
    check(abrupt.client("a")?.stage == .inRoom && abrupt.client("a")?.isReady == false && abrupt.client("a")?.isParticipating == false,
          "it is back as itself, not Ready, and not folded into the running match")
    check(roomSafety(out).isEmpty, "nothing in it enables anything")
    abrupt.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(abrupt.commandCount("a") == sentBefore + 1 && abrupt.client("a")?.stage == .inRoom,
          "a repeated notification outside the host-lost stage does nothing")

    // 房主那头听得到、本机听不到房主：重连照样立刻发出，不会干等
    let deaf = roomNetStarted(ready: ["a"])
    deaf.advance(3)
    deaf.cut("a", toHost: false, toClient: false)
    deaf.nodeCall("a") { client, now in client.linkLost(at: now) }
    deaf.drainAll()
    deaf.cut("a", toHost: true, toClient: false)
    guard case .joinRoom(_, let code, _, let token)? = deaf.sentCommands("a").first else {
        check(false, "precondition: the member joined with a code and a token")
        deaf.assertConsistent()
        return
    }
    let before = deaf.commandCount("a")
    deaf.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(deaf.client("a")?.stage == .rejoining && deaf.commandCount("a") == before + 1,
          "the rejoin goes out at once, without waiting for a host frame")
    if case .rejoinRoom(let requestID, let sentCode, let sentToken)? = deaf.sentCommands("a").last {
        check(requestID != 0 && sentCode == code && sentToken == token, "with the original room code and resume token")
    } else {
        check(false, "the command it sent is a rejoin")
    }
    deaf.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(deaf.commandCount("a") == before + 1 && deaf.client("a")?.stage == .rejoining,
          "a repeated notification while already rejoining sends nothing more")
    // 房主没回应到入房超时：回到失联等待；链路再次接通，再重连一次
    deaf.advance(2.2)
    check(deaf.client("a")?.stage == .hostLost, "precondition: the unanswered rejoin falls back to the host-lost stage")
    deaf.cut("a", toHost: true, toClient: true)
    deaf.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(roomLocal(deaf.notices("a")) == [.reattached] && deaf.client("a")?.stage == .inRoom && deaf.client("a")?.isReady == false && deaf.client("a")?.isParticipating == false,
          "the next notification rejoins again and the member comes back as itself")
    deaf.assertConsistent()

    // 不在失联阶段：无事可做
    abrupt.addNode("c")
    abrupt.nodeCall("c") { client, now in client.linkRestored(at: now) }
    check(abrupt.client("c")?.stage == .entry && abrupt.commandCount("c") == 0 && abrupt.notices("c").isEmpty,
          "a notification outside any room is a no-op")
    abrupt.addNode("x")
    abrupt.cut("x", toHost: false, toClient: false)
    abrupt.join("x")
    abrupt.nodeCall("x") { client, now in client.linkRestored(at: now) }
    check(abrupt.client("x")?.stage == .joining && abrupt.commandCount("x") == 1 && abrupt.notices("x").isEmpty,
          "a notification while a first join is still pending changes nothing")
    abrupt.assertConsistent()
}

// MARK: - #317 临近房间丢失上限的重连：总期限优先于单次请求的超时

/// 成员失联后留在房间里的等待有总期限（roomLostTimeout）。重连请求挂着的时候到点就要结束房间，
/// 不留到「发出时刻 + joinTimeout」；逾期到达的回帧一律不采纳。每一帧都经线上字节。
func matchRoomLoopbackRoomLostDeadlineTests() {
    var timings = MatchRoomLoopback.timings
    // 身份保留拉长：临近上限的重连换到的仍是房主的确认，不是拒绝
    timings.reservationRetention = 60
    /// 断链后推进 4 秒：失联判定 3 秒，成员一定已在失联等待里。
    let lostBy: TimeInterval = 4
    /// 离到点半秒才恢复链路、发出重连。
    let sent: TimeInterval = 22.4
    /// 到点之后、请求超时之前。失联判定在断链后 3 秒处成立，按 0.1 秒步进最晚在 3.1 秒，
    /// 上限 20 秒，到点最晚在 23.1 秒；请求超时 2 秒，最早在 24.4 秒。
    let overdue: TimeInterval = 23.5
    check(timings.hostTimeout + 0.1 + timings.roomLostTimeout < overdue && overdue < sent + timings.joinTimeout,
          "precondition: the probe falls after the room-lost limit and before the request timeout")

    // 周期推进：重连还挂着，到点就结束
    let polled = roomNet(["a"], timings: timings)
    polled.cut("a", toHost: false, toClient: false)
    polled.advance(lostBy)
    check(polled.client("a")?.stage == .hostLost, "precondition: the member is waiting for the host")
    _ = polled.notices("a")
    polled.advance(sent - lostBy)
    polled.cut("a", toHost: true, toClient: false)
    polled.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(polled.client("a")?.stage == .rejoining, "precondition: the rejoin is sent half a second before the limit")
    polled.advance(overdue - sent)
    check(roomLocal(polled.notices("a")) == [.roomEnded(.hostLost)] && polled.client("a")?.stage == .entry,
          "the room-lost limit ends the room while the rejoin request is still pending")
    check(polled.client("a")?.memberID == nil && polled.client("a")?.snapshot == nil && polled.client("a")?.roomID == nil
          && polled.client("a")?.isReady == false,
          "no identity, room state or Ready flag survives the limit")
    polled.advance(timings.joinTimeout + 1)
    check(roomLocal(polled.notices("a")).isEmpty && polled.client("a")?.stage == .entry,
          "the request timeout never produces a second room-ended event")
    polled.assertConsistent()

    // 房主的回帧扣到到点之后才送达，中间成员没有轮询：逾期回帧不采纳
    let held = roomNet(["a"], timings: timings)
    held.cut("a", toHost: false, toClient: false)
    held.advance(lostBy)
    check(held.client("a")?.stage == .hostLost, "precondition: the member is waiting for the host")
    _ = held.notices("a")
    held.advance(sent - lostBy)
    held.hold("a", true)
    held.cut("a", toHost: true, toClient: true)
    held.nodeCall("a") { client, now in client.linkRestored(at: now) }
    check(held.client("a")?.stage == .rejoining, "precondition: the rejoin is sent half a second before the limit")
    held.pause("a", true)
    held.advance(overdue - sent)
    held.releaseHeld("a")
    check(roomLocal(held.notices("a")) == [.roomEnded(.hostLost)] && held.client("a")?.stage == .entry,
          "a host reply that arrives after the limit is not adopted")
    check(held.client("a")?.memberID == nil && held.client("a")?.snapshot == nil && held.client("a")?.isReady == false,
          "the late reply restores no identity, room state or Ready flag")
    held.pause("a", false)
    held.advance(timings.joinTimeout + 1)
    check(roomLocal(held.notices("a")).isEmpty && held.client("a")?.stage == .entry, "nothing re-attaches afterwards")
    held.assertConsistent()
}
