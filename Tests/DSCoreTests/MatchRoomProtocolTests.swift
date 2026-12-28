import Foundation
import DSCore

// MARK: 联机练习房间协议 v1（ADR-0017）
//
// 编解码正常路径、畸形输入容错、快照语义校验与安全边界守卫。
// 外部输入一律不可信：任何畸形、越界、错版本的字节串都必须得到明确错误，不能崩溃，也不能被「猜」成别的消息。

// MARK: - 夹具

private let roomFixtureID = MatchRoomID(rawValue: 0x0123_4567_89AB_CDEF)
private let roomFixtureMember = MatchRoomMemberID(rawValue: 2)
private let roomFixtureToken = MatchRoomResumeToken(rawValue: 0xDEAD_BEEF_0000_0001)
private let roomFixtureCode = MatchRoomCode("004207")!

private func roomFixtureSchedule() -> MatchRoomSchedule {
    MatchRoomSchedule(autoSeconds: 20, transitionSeconds: 3, teleopSeconds: 135)
}

private func roomFixtureMembers() -> [MatchRoomMemberInfo] {
    [
        MatchRoomMemberInfo(id: .host, name: "DS H", station: .red1, isHost: true, isReady: false),
        MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 2), name: "DS A", station: .blue1, isHost: false,
                            isReady: true, editGrants: [.auto, .transition]),
        MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 3), name: "DS 零", station: .red3, isHost: false,
                            isReady: false, isConnected: false),
    ]
}

private func roomFixtureMatch() -> MatchRoomMatch {
    MatchRoomMatch(id: MatchRoomMatchID(rawValue: 4), startAtMs: 52_000, participants: [
        MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
        MatchRoomParticipant(id: roomFixtureMember, name: "DS A", station: .blue1),
    ])
}

private func roomFixtureSnapshot(_ state: MatchRoomRoomState) -> MatchRoomSnapshot {
    MatchRoomSnapshot(roomCode: roomFixtureCode, state: state, schedule: roomFixtureSchedule(),
                      members: roomFixtureMembers())
}

private func roomFixtureHeader(revision: UInt64 = 9, hostNowMs: UInt64 = 50_000,
                               audience: MatchRoomAudience = .broadcast,
                               roomID: MatchRoomID = roomFixtureID) -> MatchRoomEventHeader {
    MatchRoomEventHeader(roomID: roomID, revision: revision, hostNowMs: hostNowMs, audience: audience)
}

private func roomFrameData(_ message: MatchRoomMessage) -> Data {
    (try? MatchRoomFrame.encode(message)) ?? Data()
}

/// 去掉帧头与 CRC，只留负载。
private func roomPayloadBytes(_ message: MatchRoomMessage) -> [UInt8] {
    Array(roomFrameData(message).dropFirst(10).dropLast(4))
}

/// 不经 isWellFormed 门禁，直接拼一帧（CRC 正确），用来构造字段不合法的输入。
private func roomRawFrame(kind: UInt8, type: UInt8, payload: [UInt8], flags: UInt8 = 0,
                          version: UInt8 = MatchRoomProtocol.version) -> Data {
    var data = Data([0x4D, 0x53, 0x52, 0x4D, version, kind, type, flags,
                     UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
    data.append(contentsOf: payload)
    var crc = CRC32C.checksum(data)
    var trailer: [UInt8] = []
    for _ in 0..<4 {
        trailer.insert(UInt8(crc & 0xFF), at: 0)
        crc >>= 8
    }
    data.append(contentsOf: trailer)
    return data
}

/// 取一条真实消息的负载，改掉若干字节后重新拼帧。
private func roomPatchedFrame(_ message: MatchRoomMessage, _ patch: (inout [UInt8]) -> Void) -> Data {
    let full = [UInt8](roomFrameData(message))
    var payload = Array(full[10 ..< full.count - 4])
    patch(&payload)
    return roomRawFrame(kind: full[5], type: full[6], payload: payload)
}

private func roomExpect(_ data: Data, _ error: MatchRoomDecodeError, _ label: String) {
    switch MatchRoomFrame.decode(data) {
    case .failure(let actual):
        check(actual == error, "\(label) — expected \(error), got \(actual)")
    case .success(let message):
        check(false, "\(label) — expected \(error), but decoded as \(message)")
    }
}

private func roomExpectSuccess(_ data: Data, _ message: MatchRoomMessage, _ label: String) {
    check(MatchRoomFrame.decode(data) == .success(message), label)
}

private func roomExpectFailure(_ data: Data, _ label: String) {
    if case .success(let message) = MatchRoomFrame.decode(data) {
        check(false, "\(label) — must not decode, but produced \(message)")
    } else {
        check(true, label)
    }
}

// MARK: - 正常路径

func matchRoomCodecRoundTripTests() {
    let room = roomFixtureID
    let me = roomFixtureMember
    let token = roomFixtureToken
    let code = roomFixtureCode

    let commands: [MatchRoomCommand] = [
        .createRoom(requestID: 1, hostName: "DS H"),
        .joinRoom(requestID: 1, roomCode: code, name: "DS A", resumeToken: token),
        .rejoinRoom(requestID: 2, roomCode: code, resumeToken: token),
        .leaveRoom(roomID: room, memberID: me, requestID: 3),
        .setReady(roomID: room, memberID: me, requestID: 4, ready: true),
        .setReady(roomID: room, memberID: me, requestID: 5, ready: false),
        .assignStation(roomID: room, memberID: .host, requestID: 6, target: me, station: .blue3),
        .setEditGrant(roomID: room, memberID: .host, requestID: 7, target: me, phase: .teleop, allowed: true),
        .setEditGrant(roomID: room, memberID: .host, requestID: 8, target: me, phase: .auto, allowed: false),
        .setDuration(roomID: room, memberID: me, requestID: 9, phase: .auto, seconds: 1),
        .setDuration(roomID: room, memberID: me, requestID: 10, phase: .transition, seconds: 999),
        .startMatch(roomID: room, memberID: .host, requestID: 11),
        .abortMatch(roomID: room, memberID: .host, requestID: 12),
        .returnToLobby(roomID: room, memberID: .host, requestID: 13),
        .closeRoom(roomID: room, memberID: .host, requestID: 14),
        .heartbeat(roomID: room, memberID: me),
    ]
    check(Set(commands.map { roomFrameData(.command($0))[6] }).count == 13,
          "every one of the 13 command types has its own type code")

    var events: [MatchRoomEvent] = [
        .joined(header: roomFixtureHeader(audience: .sender), memberID: me, resumeToken: token, requestID: 1,
                snapshot: roomFixtureSnapshot(.lobby)),
        .snapshot(header: roomFixtureHeader(), value: roomFixtureSnapshot(.lobby)),
        .snapshot(header: roomFixtureHeader(), value: roomFixtureSnapshot(.armed(roomFixtureMatch()))),
        .snapshot(header: roomFixtureHeader(), value: roomFixtureSnapshot(.running(roomFixtureMatch()))),
        .snapshot(header: roomFixtureHeader(), value: roomFixtureSnapshot(.finished(roomFixtureMatch(), endReason: .completed))),
        .snapshot(header: roomFixtureHeader(), value: roomFixtureSnapshot(.finished(roomFixtureMatch(), endReason: .abortedByHost))),
        .matchStarted(header: roomFixtureHeader(), match: roomFixtureMatch(), schedule: roomFixtureSchedule()),
        .matchEnded(header: roomFixtureHeader(), matchID: roomFixtureMatch().id, reason: .completed),
        .matchEnded(header: roomFixtureHeader(), matchID: roomFixtureMatch().id, reason: .abortedByHost),
        .roomClosed(header: roomFixtureHeader(), reason: .closedByHost),
        // 房主没有开放房间时的拒绝：roomID 为 0 是唯一允许的例外；回给入房发送者的拒绝还没有成员身份
        .rejected(header: roomFixtureHeader(audience: .sender, roomID: MatchRoomID(rawValue: 0)),
                  memberID: MatchRoomMemberID(rawValue: 0), requestID: 1, reason: .notHosting),
    ]
    for (index, reason) in MatchRoomRejectReason.allCases.enumerated() {
        events.append(.rejected(header: roomFixtureHeader(audience: .sender), memberID: me, requestID: 3, reason: reason))
        check(reason.rawValue == UInt8(index), "reject reason raw values stay stable in declaration order")
    }
    check(Set(events.map { roomFrameData(.event($0))[6] }).count == 6, "every event has its own type code")

    for command in commands {
        let frame = roomFrameData(.command(command))
        check(!frame.isEmpty, "command \(frame[6]) encodes")
        check(MatchRoomFrame.decode(frame) == .success(.command(command)), "command \(frame[6]) round trip")
        check(MatchRoomFrame.decode(frame + Data([0])) == .failure(.trailingBytes),
              "command \(frame[6]) rejects one trailing byte")
    }
    for event in events {
        let frame = roomFrameData(.event(event))
        check(!frame.isEmpty, "event \(frame[6]) encodes")
        check(MatchRoomFrame.decode(frame) == .success(.event(event)), "event \(frame[6]) round trip")
        check(frame == roomFrameData(.event(event)), "event \(frame[6]) encodes deterministically")
    }

    // 帧布局金样本：魔数、版本、方向、类型、保留位、负载长度
    let heartbeat = [UInt8](roomFrameData(.command(.heartbeat(roomID: room, memberID: me))))
    check(Array(heartbeat[0..<10]) == [0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x0D, 0x00, 0x00, 0x0C],
          "frame header golden bytes (magic, version, kind, type, reserved, length)")
    check(heartbeat.count == 26, "heartbeat frame is 10 header + 12 payload + 4 CRC")

    // 满员 6 人的进行中快照是最大的合法帧
    var full = roomFixtureSnapshot(.running(roomFixtureMatch()))
    full.members = (1...6).map { index in
        MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: UInt32(index)), name: "DS \(index)",
                            station: AllianceStation.allCases[index - 1], isHost: index == 1, isReady: false)
    }
    full.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000,
                                         participants: full.members.map { MatchRoomParticipant(id: $0.id, name: $0.name, station: $0.station) }))
    let fullFrame = roomFrameData(.event(.snapshot(header: roomFixtureHeader(), value: full)))
    check(fullFrame.count < 512 && fullFrame.count <= MatchRoomProtocol.maxFrameSize,
          "a full six-member running snapshot stays far below the frame limit (\(fullFrame.count) bytes)")
    check(MatchRoomFrame.decode(fullFrame) == .success(.event(.snapshot(header: roomFixtureHeader(), value: full))),
          "full six-member running snapshot round trip")

    // 前导零与非 ASCII 名字在线上原样保留
    let leadingZero = MatchRoomCommand.joinRoom(requestID: 1, roomCode: roomFixtureCode, name: "DS 零",
                                                resumeToken: token)
    check(MatchRoomFrame.decode(roomFrameData(.command(leadingZero))) == .success(.command(leadingZero)),
          "leading-zero room code and non-ASCII name survive the wire")

    // 本机发出的不合法消息在编码处就被挡下，不会上线
    let malformed: [MatchRoomMessage] = [
        .command(.joinRoom(requestID: 1, roomCode: roomFixtureCode, name: "", resumeToken: token)),
        .command(.joinRoom(requestID: 1, roomCode: roomFixtureCode, name: "DS A", resumeToken: MatchRoomResumeToken(rawValue: 0))),
        .command(.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: 0)),
        .command(.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: 1000)),
        .command(.heartbeat(roomID: MatchRoomID(rawValue: 0), memberID: me)),
        .event(.snapshot(header: roomFixtureHeader(), value: MatchRoomSnapshot(
            roomCode: roomFixtureCode, state: .lobby, schedule: roomFixtureSchedule(), members: []))),
        .event(.snapshot(header: roomFixtureHeader(roomID: MatchRoomID(rawValue: 0)), value: roomFixtureSnapshot(.lobby))),
    ]
    for message in malformed {
        do {
            _ = try MatchRoomFrame.encode(message)
            check(false, "malformed message must refuse to encode: \(message)")
        } catch let error as MatchRoomEncodeError {
            check(error == .malformed, "malformed message reports .malformed")
        } catch {
            check(false, "unexpected encode error \(error)")
        }
    }
}

// MARK: - 畸形输入

func matchRoomCodecMalformedInputTests() {
    let code = roomFixtureCode
    let token = roomFixtureToken
    let me = roomFixtureMember
    let lobby = roomFixtureSnapshot(.lobby)
    let snapshotFrame = roomFrameData(.event(.snapshot(header: roomFixtureHeader(), value: lobby)))

    // 空串、太短、不是房间帧
    roomExpect(Data(), .truncated, "empty input")
    roomExpect(Data([0x00]), .truncated, "one byte")
    roomExpect(Data(repeating: 0xFF, count: 64), .notARoomFrame, "64 bytes of 0xFF")
    roomExpect(Data(repeating: 0x00, count: 1024), .notARoomFrame, "1 KiB of zeros")
    var wrongMagic = snapshotFrame
    wrongMagic[0] = 0x4E
    roomExpect(wrongMagic, .notARoomFrame, "wrong magic")

    // 版本在 CRC 之前判定：版本字节不同就报版本不支持，而不是校验和错误
    var futureVersion = snapshotFrame
    futureVersion[4] = 2
    roomExpect(futureVersion, .unsupportedVersion(2), "version 2")
    futureVersion[4] = 0
    roomExpect(futureVersion, .unsupportedVersion(0), "version 0")
    futureVersion[4] = 255
    roomExpect(futureVersion, .unsupportedVersion(255), "version 255")

    // 负载上限：帧头声明的长度超限时直接拒绝
    var oversized = snapshotFrame
    oversized[8] = 0xFF
    oversized[9] = 0xFF
    roomExpect(oversized, .tooLarge(declaredPayload: 65_535), "declared 64 KiB payload")
    oversized[8] = UInt8(MatchRoomProtocol.maxPayloadSize >> 8)
    oversized[9] = UInt8((MatchRoomProtocol.maxPayloadSize + 1) & 0xFF)
    roomExpect(oversized, .tooLarge(declaredPayload: MatchRoomProtocol.maxPayloadSize + 1), "declared one byte over limit")

    // 截断、多余字节、损坏
    roomExpect(snapshotFrame.dropLast(), .truncated, "one byte short")
    roomExpect(snapshotFrame.prefix(13), .truncated, "header plus three CRC bytes")
    roomExpect(snapshotFrame + Data([0x00]), .trailingBytes, "one trailing byte")
    // 远超任何合法帧长度的缓冲区：不必读完整段就能判定
    roomExpect(snapshotFrame + Data(repeating: 0x00, count: 1 << 20), .trailingBytes, "a valid frame inside a 1 MiB buffer")
    roomExpect(Data(repeating: 0x5A, count: 1 << 20), .notARoomFrame, "1 MiB of junk")
    var flipped = snapshotFrame
    flipped[flipped.count - 5] ^= 0x01
    roomExpect(flipped, .checksumMismatch, "one flipped payload bit")
    flipped = snapshotFrame
    flipped[flipped.count - 1] ^= 0x80
    roomExpect(flipped, .checksumMismatch, "one flipped CRC bit")

    // 保留位与方向
    let heartbeat = MatchRoomMessage.command(.heartbeat(roomID: roomFixtureID, memberID: me))
    roomExpectSuccess(roomPatchedFrame(heartbeat) { _ in }, heartbeat, "rebuilding a frame with a correct CRC still decodes")
    var reserved = roomFrameData(heartbeat)
    reserved[7] = 0x01
    roomExpect(reserved, .checksumMismatch, "reserved bit without re-signing is caught by the CRC first")
    reserved[7] = 0x80
    roomResign(&reserved)
    roomExpect(reserved, .reservedBitsSet, "reserved bits set (CRC valid)")

    let setReady = MatchRoomMessage.command(.setReady(roomID: roomFixtureID, memberID: me, requestID: 4, ready: true))
    let roomClosed = MatchRoomMessage.event(.roomClosed(header: roomFixtureHeader(), reason: .closedByHost))
    roomExpect(roomRawFrame(kind: 2, type: 5, payload: roomPayloadBytes(setReady)), .invalidField("kind"), "unknown kind")
    roomExpect(roomRawFrame(kind: 0, type: 99, payload: roomPayloadBytes(setReady)), .unknownMessageType(kind: 0, type: 99),
               "unknown command type")
    roomExpect(roomRawFrame(kind: 1, type: 0, payload: roomPayloadBytes(roomClosed)), .unknownMessageType(kind: 1, type: 0),
               "event type 0 is never valid")
    roomExpect(roomRawFrame(kind: 1, type: 7, payload: roomPayloadBytes(roomClosed)), .unknownMessageType(kind: 1, type: 7),
               "unknown event type")

    // 字段取值。命令信封：roomID 0–7、memberID 8–11、requestID 12–15，其后是各自的字段。
    roomExpect(roomPatchedFrame(setReady) { $0[16] = 2 }, .invalidField("ready"), "bool encoded as 2")
    let assign = MatchRoomMessage.command(.assignStation(roomID: roomFixtureID, memberID: .host, requestID: 6, target: me, station: .blue3))
    roomExpect(roomPatchedFrame(assign) { $0[20] = 6 }, .invalidField("station"), "station raw value 6")
    roomExpect(roomPatchedFrame(assign) { $0[20] = 255 }, .invalidField("station"), "station raw value 255")
    let duration = MatchRoomMessage.command(.setDuration(roomID: roomFixtureID, memberID: me, requestID: 9, phase: .auto, seconds: 20))
    roomExpect(roomPatchedFrame(duration) { $0[16] = 3 }, .invalidField("phase"), "phase raw value 3")
    roomExpect(roomPatchedFrame(duration) { $0[17] = 0; $0[18] = 0 }, .invalidField("seconds"), "duration 0 seconds")
    roomExpect(roomPatchedFrame(duration) { $0[17] = 0x03; $0[18] = 0xE8 }, .invalidField("seconds"), "duration 1000 seconds")
    roomExpect(roomPatchedFrame(duration) { $0[17] = 0xFF; $0[18] = 0xFF }, .invalidField("seconds"), "duration 65535 seconds")
    roomExpectSuccess(roomPatchedFrame(duration) { $0[17] = 0; $0[18] = 1 },
                      .command(.setDuration(roomID: roomFixtureID, memberID: me, requestID: 9, phase: .auto, seconds: 1)),
                      "duration 1 second is accepted")
    roomExpectSuccess(roomPatchedFrame(duration) { $0[17] = 0x03; $0[18] = 0xE7 },
                      .command(.setDuration(roomID: roomFixtureID, memberID: me, requestID: 9, phase: .auto, seconds: 999)),
                      "duration 999 seconds is accepted")

    // joinRoom：requestID 0–3、roomCode 4–9、名字长度 10、"DS A" 11–14、凭证 15–22
    let join = MatchRoomMessage.command(.joinRoom(requestID: 1, roomCode: code, name: "DS A", resumeToken: token))
    roomExpect(roomPatchedFrame(join) { $0[10] = 0 }, .invalidField("name"), "empty name")
    roomExpect(roomPatchedFrame(join) { $0[10] = 33 }, .invalidField("name"), "33-byte name length")
    roomExpect(roomPatchedFrame(join) { $0[11] = 0xFF }, .invalidField("name"), "invalid UTF-8 in name")
    roomExpect(roomPatchedFrame(join) { $0[11] = 0xC0; $0[12] = 0x80 }, .invalidField("name"), "overlong UTF-8 encoding in name")
    roomExpect(roomPatchedFrame(join) { $0[11] = 0x0A }, .invalidField("name"), "newline in name")
    roomExpect(roomPatchedFrame(join) { $0[11] = 0x20; $0[12] = 0x53; $0[13] = 0x20 }, .invalidField("name"), "leading and trailing whitespace in name")
    roomExpect(roomPatchedFrame(join) { for i in 15...22 { $0[i] = 0 } }, .invalidField("resumeToken"), "zero resume token")
    roomExpect(roomPatchedFrame(join) { $0[9] = 0x61 }, .invalidField("roomCode"), "room code with a letter")
    let fullWidth = Array("１２３４５６".utf8)
    var fullWidthPayload = roomPayloadBytes(join)
    for i in 0..<6 { fullWidthPayload[4 + i] = fullWidth[i] }
    roomExpect(roomRawFrame(kind: 0, type: 2, payload: fullWidthPayload), .invalidField("roomCode"), "full-width digits in room code")

    roomExpect(roomPatchedFrame(heartbeat) { for i in 0..<8 { $0[i] = 0 } }, .invalidField("roomID"), "zero room ID in a command")
    roomExpect(roomPatchedFrame(heartbeat) { for i in 8..<12 { $0[i] = 0 } }, .invalidField("memberID"), "zero member ID in a command")
    roomExpect(roomPatchedFrame(setReady) { for i in 12..<16 { $0[i] = 0 } }, .invalidField("requestID"), "zero request ID")
    let grant = MatchRoomMessage.command(.setEditGrant(roomID: roomFixtureID, memberID: .host, requestID: 7, target: me, phase: .teleop, allowed: true))
    roomExpect(roomPatchedFrame(grant) { for i in 16..<20 { $0[i] = 0 } }, .invalidField("target"), "zero target member ID")
    roomExpect(roomPatchedFrame(grant) { $0[20] = 7 }, .invalidField("phase"), "grant for phase raw value 7")
    roomExpect(roomPatchedFrame(grant) { $0[21] = 5 }, .invalidField("allowed"), "allowed encoded as 5")

    // 事件头：roomID 0–7、revision 8–15、hostNowMs 16–23、audience 24；其后是各自字段
    let closed = MatchRoomMessage.event(.roomClosed(header: roomFixtureHeader(), reason: .closedByHost))
    roomExpect(roomPatchedFrame(closed) { $0[24] = 1 }, .invalidField("audience"), "audience raw value 1 is reserved")
    roomExpect(roomPatchedFrame(closed) { $0[24] = 255 }, .invalidField("audience"), "audience raw value 255")
    roomExpect(roomPatchedFrame(closed) { $0[25] = 1 }, .invalidField("reason"), "unknown close reason")
    roomExpect(roomPatchedFrame(closed) { for i in 0..<8 { $0[i] = 0 } }, .invalidField("message"), "roomClosed without a room")
    let ended = MatchRoomMessage.event(.matchEnded(header: roomFixtureHeader(), matchID: roomFixtureMatch().id, reason: .completed))
    roomExpect(roomPatchedFrame(ended) { $0[29] = 9 }, .invalidField("reason"), "unknown match end reason")
    roomExpect(roomPatchedFrame(ended) { for i in 25..<29 { $0[i] = 0 } }, .invalidField("matchID"), "zero match ID")
    // 拒绝帧：事件头之后是 memberID 25–28（入房 / 重连的发送者为 0）、requestID 29–32、reason 33
    let rejected = MatchRoomMessage.event(.rejected(header: roomFixtureHeader(audience: .sender), memberID: me,
                                                    requestID: 3, reason: .roomFull))
    roomExpect(roomPatchedFrame(rejected) { $0[33] = 0xFF }, .invalidField("reason"), "unknown reject reason")
    roomExpect(roomPatchedFrame(rejected) { for i in 29..<33 { $0[i] = 0 } }, .invalidField("requestID"), "rejection without a request ID")
    roomExpectSuccess(roomPatchedFrame(rejected) { for i in 25..<29 { $0[i] = 0 } },
                      .event(.rejected(header: roomFixtureHeader(audience: .sender), memberID: MatchRoomMemberID(rawValue: 0),
                                       requestID: 3, reason: .roomFull)),
                      "a rejection addressed to a sender that has no member identity yet")
    let joined = MatchRoomMessage.event(.joined(header: roomFixtureHeader(audience: .sender), memberID: me, resumeToken: token,
                                                requestID: 1, snapshot: lobby))
    roomExpect(roomPatchedFrame(joined) { for i in 25..<29 { $0[i] = 0 } }, .invalidField("memberID"), "joined with zero member ID")
    roomExpect(roomPatchedFrame(joined) { for i in 29..<37 { $0[i] = 0 } }, .invalidField("resumeToken"), "joined with zero token")
    roomExpect(roomPatchedFrame(joined) { for i in 37..<41 { $0[i] = 0 } }, .invalidField("requestID"), "joined with zero request ID")

    // 快照：事件头 25 字节之后是 roomCode 25–30、state 31、时间表 32–37、人数 38、成员从 39 起。
    // 成员 0 = id(4) + "DS H"(5) + 站位/房主/Ready/授权/在线(5) = 14 字节；成员 1 从 53 起，成员 2 从 67 起。
    let snapshotMessage = MatchRoomMessage.event(.snapshot(header: roomFixtureHeader(), value: lobby))
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[31] = 9 }, .invalidField("state"), "unknown room state")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[32] = 0; $0[33] = 0 }, .invalidField("schedule"), "snapshot with a 0-second phase")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[38] = 7 }, .invalidField("members"), "snapshot claiming seven members")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[65] = 0x08 }, .invalidField("members[1].editGrants"),
               "edit grant bits outside the three phases")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[66] = 2 }, .invalidField("members[1].isConnected"),
               "member connection flag encoded as 2")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[63] = 1 }, .invalidField("snapshot"), "two hosts in one snapshot")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[62] = 0 }, .invalidField("snapshot"), "two members on Red 1")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[80] = 1 }, .invalidField("snapshot"), "disconnected member marked Ready")
    roomExpect(roomPatchedFrame(snapshotMessage) { for i in 53..<57 { $0[i] = 1 } }, .invalidField("snapshot"), "duplicate member IDs")
    roomExpect(roomPatchedFrame(snapshotMessage) { $0[57] = 33 }, .invalidField("members[1].name"), "member name length beyond the limit")
    check(roomPayloadBytes(snapshotMessage).count == 83, "snapshot payload layout matches the offsets this test patches")

    // 开赛帧：局次 25–28、开赛时刻 29–36、人数 37、参赛者从 38 起（id 4 + 名字 5 + 站位 1 = 10 字节一个）
    let started = MatchRoomMessage.event(.matchStarted(header: roomFixtureHeader(), match: roomFixtureMatch(), schedule: roomFixtureSchedule()))
    roomExpect(roomPatchedFrame(started) { for i in 38..<42 { $0[i] = 5 } }, .invalidField("match"),
               "matchStarted whose participant list has no host")
    roomExpect(roomPatchedFrame(started) { for i in 38..<42 { $0[i] = 0 } }, .invalidField("match.participants[0].id"),
               "zero participant ID")
    roomExpect(roomPatchedFrame(started) { $0[37] = 7 }, .invalidField("match.participants"),
               "seven participants in a matchStarted frame")
    roomExpect(roomPatchedFrame(started) { $0[43] = 0xFF }, .invalidField("match.participants[0].name"),
               "invalid UTF-8 in a participant name")

    // 截断与多余字节（CRC 正确，所以全靠逐字段的边界检查）
    for command in [setReady, assign, grant, duration, join] {
        let payload = roomPayloadBytes(command)
        let kind = [UInt8](roomFrameData(command))[5], type = [UInt8](roomFrameData(command))[6]
        for cut in 1...payload.count {
            roomExpect(roomRawFrame(kind: kind, type: type, payload: Array(payload.dropLast(cut))), .truncated,
                       "command type \(type) truncated by \(cut) byte(s)")
        }
        roomExpect(roomRawFrame(kind: kind, type: type, payload: payload + [0x00]), .trailingBytes,
                   "command type \(type) with one extra payload byte")
    }
    for message in [MatchRoomMessage.event(.snapshot(header: roomFixtureHeader(), value: lobby)), started, joined] {
        let payload = roomPayloadBytes(message)
        let type = [UInt8](roomFrameData(message))[6]
        for cut in stride(from: 1, through: payload.count, by: 7) {
            roomExpect(roomRawFrame(kind: 1, type: type, payload: Array(payload.dropLast(cut))), .truncated,
                       "event type \(type) truncated by \(cut) byte(s)")
        }
        roomExpect(roomRawFrame(kind: 1, type: type, payload: payload + [0x00]), .trailingBytes,
                   "event type \(type) with one extra payload byte")
    }

    // 任意前缀都不能解出消息；任意单比特翻转都会被 CRC 抓住
    for length in 0..<snapshotFrame.count {
        roomExpectFailure(Data(snapshotFrame.prefix(length)), "prefix of length \(length)")
    }
    for byte in 0..<snapshotFrame.count {
        for bit in 0..<8 {
            var corrupted = snapshotFrame
            corrupted[byte] ^= UInt8(1 << bit)
            roomExpectFailure(corrupted, "bit \(bit) of byte \(byte) flipped")
        }
    }

    // 种子固定的随机字节串：不崩溃，全部报错
    var generator = MatchRoomSeededGenerator(seed: 0x5EED_1234)
    var decodedSomething = false
    for _ in 0..<3000 {
        let length = Int(generator.next() % 48)
        let bytes = (0..<length).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
        if case .success = MatchRoomFrame.decode(Data(bytes)) { decodedSomething = true }
    }
    check(!decodedSomething, "3000 seeded random byte strings never decode into a room message")
}

private func roomResign(_ data: inout Data) {
    let crc = CRC32C.checksum(data.prefix(data.count - 4))
    var trailer: [UInt8] = []
    var value = crc
    for _ in 0..<4 {
        trailer.insert(UInt8(value & 0xFF), at: 0)
        value >>= 8
    }
    data.replaceSubrange((data.count - 4)..<data.count, with: trailer)
}

// MARK: - 快照与命令的语义校验

func matchRoomSnapshotValidationTests() {
    let code = roomFixtureCode
    let me = roomFixtureMember
    let third = MatchRoomMemberID(rawValue: 3)

    check(roomFixtureSnapshot(.lobby).isValid, "lobby snapshot is consistent")
    check(roomFixtureSnapshot(.armed(roomFixtureMatch())).isValid, "armed snapshot is consistent")
    check(roomFixtureSnapshot(.running(roomFixtureMatch())).isValid, "running snapshot is consistent")
    check(roomFixtureSnapshot(.finished(roomFixtureMatch(), endReason: .completed)).isValid, "finished snapshot is consistent")

    func inconsistent(_ label: String, _ mutate: (inout MatchRoomSnapshot) -> Void) {
        var snapshot = roomFixtureSnapshot(.running(roomFixtureMatch()))
        mutate(&snapshot)
        check(!snapshot.isValid, "inconsistent snapshot is rejected: \(label)")
    }
    inconsistent("duplicate stations") { $0.members[1].station = .red1 }
    inconsistent("two hosts") { $0.members[1].isHost = true }
    inconsistent("host is not first") { $0.members.swapAt(0, 1) }
    inconsistent("disconnected member marked Ready") { $0.members[2].isReady = true }
    inconsistent("member order is not by ID") {
        $0.members[0] = MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: 9), name: "DS X", station: .blue2,
                                            isHost: false, isReady: false)
        $0.members[1].isHost = true
    }
    inconsistent("empty roster") { $0.members = [] }
    inconsistent("seven members") {
        $0.members = (1...7).map {
            MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: UInt32($0)), name: "DS \($0)", station: .red1,
                                isHost: $0 == 1, isReady: false)
        }
    }
    inconsistent("blank member name") { $0.members[1].name = " " }
    inconsistent("member name with a newline") { $0.members[1].name = "DS\nA" }
    inconsistent("zero-second phase") { $0.schedule.autoSeconds = 0 }
    inconsistent("1000-second phase") { $0.schedule.teleopSeconds = 1000 }
    inconsistent("participant missing from the roster") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: MatchRoomMemberID(rawValue: 9), name: "DS X", station: .blue1),
        ]))
    }
    inconsistent("participant is disconnected") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: third, name: "DS 零", station: .red3),
        ]))
    }
    inconsistent("participant name differs from the roster") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: me, name: "DS B", station: .blue1),
        ]))
    }
    inconsistent("participant station differs from the roster") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: me, name: "DS A", station: .blue3),
        ]))
    }
    inconsistent("match without the host") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: me, name: "DS A", station: .blue1),
        ]))
    }
    inconsistent("participants out of order") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: me, name: "DS A", station: .blue1),
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
        ]))
    }
    inconsistent("duplicate participants") {
        $0.state = .running(MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
            MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
        ]))
    }

    // 命令的字段合法性
    let room = roomFixtureID
    check(MatchRoomCommand.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: 999).wellFormedIssue == nil,
          "999-second duration command is well formed")
    check(MatchRoomCommand.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: 0).wellFormedIssue == .invalidDuration,
          "0-second duration command reports invalidDuration")
    check(MatchRoomCommand.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: -5).wellFormedIssue == .invalidDuration,
          "negative duration command reports invalidDuration")
    check(MatchRoomCommand.createRoom(requestID: 0, hostName: "DS H").wellFormedIssue == .invalidRequest,
          "request ID 0 is reserved for heartbeats")
    check(MatchRoomCommand.createRoom(requestID: 1, hostName: "").wellFormedIssue == .invalidName, "empty host name is invalid")
    check(MatchRoomCommand.createRoom(requestID: 1, hostName: "DS H").wellFormedIssue == nil, "host name is well formed")
    check(MatchRoomCommand.joinRoom(requestID: 1, roomCode: code, name: "DS A", resumeToken: MatchRoomResumeToken(rawValue: 0)).wellFormedIssue == .invalidRequest,
          "zero resume token is invalid")
    check(MatchRoomCommand.assignStation(roomID: room, memberID: .host, requestID: 1, target: MatchRoomMemberID(rawValue: 0), station: .red1).wellFormedIssue == .invalidRequest,
          "zero target member is invalid")
    check(MatchRoomCommand.setReady(roomID: MatchRoomID(rawValue: 0), memberID: me, requestID: 1, ready: true).wellFormedIssue == .invalidRequest,
          "zero room ID is invalid")
    check(MatchRoomCommand.heartbeat(roomID: room, memberID: .host).wellFormedIssue == nil, "heartbeat is well formed")
    // 心跳没有请求号，房主无从回应：字段不合法的心跳必须在构造成命令这一步就不成立
    check(MatchRoomCommand.heartbeat(roomID: MatchRoomID(rawValue: 0), memberID: me).wellFormedIssue == .invalidRequest,
          "a heartbeat that names no room is not a well-formed command")
    check(MatchRoomCommand.heartbeat(roomID: room, memberID: MatchRoomMemberID(rawValue: 0)).wellFormedIssue == .invalidRequest,
          "a heartbeat that names no member is not a well-formed command")
    check(MatchRoomCommand.rejoinRoom(requestID: 1, roomCode: MatchRoomCode("100000")!, resumeToken: MatchRoomResumeToken(rawValue: 0)).wellFormedIssue == .invalidRequest,
          "rejoin without a resume token is invalid")
    check(MatchRoomCommand.startMatch(roomID: room, memberID: .host, requestID: 1).isHostOnly, "startMatch is host-only")
    check(MatchRoomCommand.assignStation(roomID: room, memberID: .host, requestID: 1, target: me, station: .red1).isHostOnly, "assignStation is host-only")
    check(MatchRoomCommand.setEditGrant(roomID: room, memberID: .host, requestID: 1, target: me, phase: .auto, allowed: true).isHostOnly, "setEditGrant is host-only")
    check(MatchRoomCommand.abortMatch(roomID: room, memberID: .host, requestID: 1).isHostOnly, "abortMatch is host-only")
    check(MatchRoomCommand.returnToLobby(roomID: room, memberID: .host, requestID: 1).isHostOnly, "returnToLobby is host-only")
    check(MatchRoomCommand.closeRoom(roomID: room, memberID: .host, requestID: 1).isHostOnly, "closeRoom is host-only")
    check(MatchRoomCommand.createRoom(requestID: 1, hostName: "DS H").isHostOnly, "createRoom is host-only")
    check(!MatchRoomCommand.setReady(roomID: room, memberID: me, requestID: 1, ready: true).isHostOnly
          && !MatchRoomCommand.setDuration(roomID: room, memberID: me, requestID: 1, phase: .auto, seconds: 20).isHostOnly
          && !MatchRoomCommand.leaveRoom(roomID: room, memberID: me, requestID: 1).isHostOnly
          && !MatchRoomCommand.joinRoom(requestID: 1, roomCode: code, name: "DS A", resumeToken: roomFixtureToken).isHostOnly
          && !MatchRoomCommand.rejoinRoom(requestID: 1, roomCode: code, resumeToken: roomFixtureToken).isHostOnly
          && !MatchRoomCommand.heartbeat(roomID: room, memberID: me).isHostOnly,
          "join, rejoin, leave, ready, duration and heartbeat are member commands")

    // 时间表
    let schedule = MatchRoomSchedule(autoSeconds: 2, transitionSeconds: 1, teleopSeconds: 2)
    check(schedule.phase(at: -1) == nil, "schedule has no phase before the start")
    check(schedule.phase(at: 0) == .auto && schedule.phase(at: 1.9) == .auto, "schedule stays in Auto until 2 s")
    check(schedule.phase(at: 2) == .transition && schedule.phase(at: 2.9) == .transition, "schedule is in Transition from 2 s to 3 s")
    check(schedule.phase(at: 3) == .teleop && schedule.phase(at: 4.9) == .teleop, "schedule is in Teleop from 3 s to 5 s")
    check(schedule.phase(at: 5) == nil, "schedule ends at 5 s")
    check(!MatchRoomSchedule(autoSeconds: 0, transitionSeconds: 1, teleopSeconds: 1).isValid, "schedule with a 0-second phase is invalid")
    check(!MatchRoomSchedule(autoSeconds: 1000, transitionSeconds: 1, teleopSeconds: 1).isValid, "schedule with a 1000-second phase is invalid")
    check(MatchRoomSchedule().isValid && MatchRoomSchedule().totalSeconds == 153, "default schedule is Auto 15 / Transition 3 / Teleop 135")
    check(MatchRoomSchedule(autoSeconds: 999, transitionSeconds: 999, teleopSeconds: 999).isValid, "every phase may be 999 seconds")

    // 最大的快照帧：满员 6 人、名字都取上限 32 字节、带三段授权、带着已结束的局次。
    let longName = String(repeating: "W", count: MatchRoomText.maxNameBytes)
    let fullRoster = AllianceStation.allCases.enumerated().map { index, station in
        MatchRoomMemberInfo(id: MatchRoomMemberID(rawValue: UInt32(index + 1)), name: longName, station: station,
                            isHost: index == 0, isReady: false, editGrants: Set(MatchRoomPhase.allCases), isConnected: true)
    }
    let fullMatch = MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000,
                                   participants: fullRoster.map { MatchRoomParticipant(id: $0.id, name: $0.name, station: $0.station) })
    let fullest = MatchRoomSnapshot(roomCode: code, state: .finished(fullMatch, endReason: .abortedByHost),
                                    schedule: MatchRoomSchedule(), members: fullRoster)
    check(fullest.isValid, "a full room with the longest allowed names is a valid snapshot")
    if let frame = try? MatchRoomFrame.encode(.event(.snapshot(header: roomFixtureHeader(), value: fullest))) {
        check(frame.count == 547, "the largest snapshot frame is \(frame.count) bytes, well under the 1024-byte limit")
        check(MatchRoomFrame.decode(frame) == .success(.event(.snapshot(header: roomFixtureHeader(), value: fullest))),
              "the largest snapshot frame still round trips")
    } else {
        check(false, "the largest snapshot frame still encodes")
    }
}

// MARK: - 事件语义：参赛名单与入房确认

func matchRoomEventSemanticsTests() {
    let me = roomFixtureMember

    // 一局的参赛名单：站位互不重复。快照里靠与成员名单交叉核对还拦得住，单独一帧开赛帧只能靠它自己。
    let twins = MatchRoomMatch(id: roomFixtureMatch().id, startAtMs: 52_000, participants: [
        MatchRoomParticipant(id: .host, name: "DS H", station: .red1),
        MatchRoomParticipant(id: me, name: "DS A", station: .red1),
    ])
    check(!twins.isValid, "a match with two participants on the same station is not valid")
    check(roomFixtureMatch().isValid, "the same participant list with distinct stations is valid")
    let started = MatchRoomMessage.event(.matchStarted(header: roomFixtureHeader(), match: roomFixtureMatch(),
                                                       schedule: roomFixtureSchedule()))
    // 参赛者 0 的站位在第 47 字节，参赛者 1 的在第 57 字节
    roomExpect(roomPatchedFrame(started) { $0[57] = $0[47] }, .invalidField("match"),
               "matchStarted with two participants on the same station")

    // 入房 / 重连确认：它认下的成员必须在随附的权威快照里，不是房主，而且在线。
    // 对不上就等于房主确认了一个自己名单里没有的身份。
    func confirmation(_ memberID: UInt32) -> MatchRoomMessage {
        .event(.joined(header: roomFixtureHeader(audience: .sender), memberID: MatchRoomMemberID(rawValue: memberID),
                       resumeToken: roomFixtureToken, requestID: 1, snapshot: roomFixtureSnapshot(.lobby)))
    }
    let legit = confirmation(2)
    check(legit.isWellFormed, "a confirmation naming a connected member is well formed")
    for (memberID, label) in [(UInt32(1), "the host"), (3, "a member the snapshot lists as disconnected"), (9, "an ID not in the snapshot")] {
        check(!confirmation(memberID).isWellFormed, "a confirmation naming \(label) is not well formed")
    }
    // 成员号在负载第 25–28 字节（大端）
    roomExpect(roomPatchedFrame(legit) { $0[28] = 1 }, .invalidField("message"), "confirmation naming the host")
    roomExpect(roomPatchedFrame(legit) { $0[28] = 3 }, .invalidField("message"), "confirmation naming a disconnected member")
    roomExpect(roomPatchedFrame(legit) { $0[28] = 9 }, .invalidField("message"), "confirmation naming an unknown member")
    roomExpectSuccess(roomPatchedFrame(legit) { _ in }, legit, "rebuilding the legitimate confirmation still decodes")
}

// MARK: - 请求号：回绕时跳过 0

func matchRoomRequestIDTests() {
    // 回绕规则本身：0 固定属于心跳，任何一圈都落不到它上面。
    check(MatchRoomCommand.nextRequestID(after: 1) == 2, "request IDs count up")
    check(MatchRoomCommand.nextRequestID(after: UInt32.max - 1) == UInt32.max, "the last value of the range is handed out")
    check(MatchRoomCommand.nextRequestID(after: UInt32.max) == 1, "wrapping around skips 0 and lands on 1")
    check(MatchRoomCommand.nextRequestID(after: 0) == 1, "a counter caught on 0 moves off it")

    // 房主与成员端的请求号计数都走同一条回绕规则。两份状态机里不许再有裸的 +1：
    // 数到 UInt32.max 时它会溢出——调试构建直接崩溃，发布构建回绕到 0，而 0 固定属于心跳。
    let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Tests/DSCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 包根
        .appendingPathComponent("Sources/DSCore")
    for file in ["MatchRoomHost.swift", "MatchRoomClient.swift"] {
        guard let text = try? String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8) else {
            check(false, "\(file) is readable")
            continue
        }
        let code = roomSourceLines(text).map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
        check(!code.contains { $0.contains("nextRequestValue +=") }, "\(file) never steps its request counter with plain +1")
        check(code.contains { $0.contains("MatchRoomCommand.nextRequestID(after:") },
              "\(file) steps its request counter through the wrap-safe rule")
    }
}

// MARK: - 安全边界守卫（静态）

// 房间协议只同步时间表与协作状态。这条守卫把 ADR-0017 的安全边界变成三平台都能执行的断言：
// 房间的纯核心只能 import Foundation，不得出现任何控制字、机器人客户端、Radio 或安全门的符号，也不碰套接字与线程；
// 传输层与局域网发现（ADR-0020）经 SocketCompat 碰套接字，但控制符号同样一个都不许有——
// 从源头上保证房间代码碰不到使能、急停、模式与 Radio 配置。

/// 纯核心：只在内存里跑，由传输层驱动。
private let roomCoreFiles = ["MatchRoomClient.swift", "MatchRoomCode.swift", "MatchRoomCodec.swift",
                             "MatchRoomHost.swift", "MatchRoomProtocol.swift", "MatchRoomSupport.swift"]
/// 传输层与局域网发现（ADR-0020）：只做搬运，裁决仍全在纯核心。
private let roomTransportFiles = ["MatchRoomDiscovery.swift", "MatchRoomMultilinkAdapter.swift",
                                  "MatchRoomMultilinkBLETransport.swift", "MatchRoomMultilinkTCPTransport.swift",
                                  "MatchRoomMultilinkTransport.swift", "MatchRoomTransport.swift"]
/// 蓝牙 Stage P0 纯 Swift 协议仿真核心（ADR-0030）：零平台依赖，只允许 import Foundation。
private let roomBluetoothCoreFiles = ["MatchRoomBluetoothEngine.swift", "MatchRoomBluetoothSAR.swift"]
/// 蓝牙 Stage P0 发现编码与 RoomMeta（ADR-0030）：只允许 import Foundation，且额外禁止重连凭证、房间标识与任何帧/状态机。
private let roomBluetoothDiscoveryFiles = ["MatchRoomBluetoothDiscovery.swift"]
/// 多路全场急停纯协议域状态机（ADR-0031 Stage P4）：只允许 import Foundation，禁止控制符号/线程/套接字，且禁止远程复位与强制使能。
private let roomEmergencyFiles = ["MatchRoomSafetyIncident.swift"]
/// MSRM v2 纯协议核心（ADR-0031 P1）：急停只有独立事件，没有远程清除、复位或使能入口。
private let roomMultilinkCoreFiles = ["MatchRoomMultilinkAggregator.swift", "MatchRoomMultilinkCodec.swift",
                                      "MatchRoomMultilinkFreshness.swift", "MatchRoomMultilinkPathRegistry.swift",
                                      "MatchRoomMultilinkProtocol.swift"]
private let roomMultilinkDiscoveryFiles = ["MatchRoomMultilinkDiscovery.swift"]
private let roomMultilinkForbiddenSymbols = ["resetEmergency", "clearEmergency", "remoteReset", "remoteEnable",
                                             "forceEnable", "setEnabled", "resetEstop", "clearEstop", "enable"]
/// 传输层与发现文件允许的 import：Foundation 与三平台的 C 模块。Network.framework、AppKit、SwiftUI 一概不许。
private let roomTransportAllowedImports: Set<String> = ["import Foundation", "import Darwin", "import Glibc",
                                                        "import Musl", "import WinSDK"]
private let roomMultilinkFFIFiles = ["MatchRoomMultilinkSafetyPort.swift"]

/// 源码里不许出现的符号。只看代码，注释里提到不算。
private let roomForbiddenSymbols = ["ControlWord", "MRCControlWord", "NIMode", "MRCMode", "RequestWord", "MRCRequestWord",
                                    "JoystickData", "DSClient", "RadioProbe", "PracticeSequencer", "SafetyGate",
                                    "UpdateSafetyGate", "snapshotProvider", "manualIP", "teamNumber"]
private let roomForbiddenWords = ["estop", "enabled", "fmsattached"]
/// 纯核心额外不许出现：套接字、接口、线程与传输层。核心只做状态机，I/O 与并发都留给传输层。
private let roomCoreForbiddenSymbols = ["SocketCompat", "DirectInterface", "sockaddr", "recv", "sendto", "waitReadable",
                                        "NSCondition", "DispatchQueue", "Thread", "MatchRoomTransport", "MatchRoomDiscovery"]
/// 蓝牙 P0 纯 Swift 文件额外不许出现任何平台蓝牙或网络框架符号（系统蓝牙 I/O 留给未来独立 Rust crate）。
private let roomBluetoothPlatformForbiddenSymbols = ["CoreBluetooth", "IOBluetooth", "CBPeripheral", "CBCentral",
                                                     "CBManager", "Network", "zbus", "WinRT"]
/// 局域网发现额外不许出现：重连凭证，以及任何房间帧、命令、事件与状态机。
/// 发现只负责定位房间入口，入房仍然走房主的权威流程。
private let roomDiscoveryForbiddenSymbols = ["ResumeToken", "MatchRoomFrame", "MatchRoomCommand", "MatchRoomEvent",
                                             "MatchRoomHost", "MatchRoomClient", "MatchRoomSender"]
/// 蓝牙发现层（ADR-0030 §5）除既有发现禁词外，还禁止接触房间标识（广播包与 RoomMeta 绝不含 roomID 与 resumeToken）。
private let roomBluetoothDiscoveryForbiddenSymbols = roomDiscoveryForbiddenSymbols + ["MatchRoomID", "roomID"]
/// 全场急停语义层（ADR-0031 P4）除控制/线程/套接字禁词外，额外禁止远程复位、清除急停、远程解除锁存与强制使能入口。
private let roomEmergencyForbiddenRemoteControlSymbols = ["remoteReset", "clearEmergency", "resetEmergency",
                                                          "unlockEmergency", "remoteUnlock", "clearLatch",
                                                          "forceEnable", "remoteEnable", "setEnabled"]
/// 传输层与发现里不许直接写出 C 类型名。套接字地址这类类型要用 `SocketCompat` 的公开别名。
/// Foundation 在 macOS / Linux 上顺带导出系统模块，`sockaddr_in` 写得出来也编得过；Windows 上它由 WinSDK 提供，
/// 只 import Foundation 的文件编不过。这样的问题本机发现不了，只有 Windows runner 会红
///（2026-12-06 PR #141 的第一次 Windows run 就是这么红的）。
private let roomTransportForbiddenSymbols = ["sockaddr"]

/// 把源码按行切开，LF、CRLF、CR 三种换行都认。
/// Windows 上检出的源码是 CRLF，而 Swift 把「\r\n」当成一个字符：按字符找「\n」找不到，整份文件会算成一行
/// （2026-12-06 首次 Windows 运行实测）。按字素簇同时认这三种换行，三平台切出来的行才一样。
private func roomSourceLines(_ text: String) -> [String] {
    text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).map(String.init)
}

/// 扫描一份源码，返回行数与越界之处。
private func roomBoundaryScan(_ text: String, file: String, allowedImports: Set<String> = ["import Foundation"],
                              extraSymbols: [String] = []) -> (lines: Int, violations: [String]) {
    var violations: [String] = []
    let lines = roomSourceLines(text)
    let allowed = allowedImports.sorted().joined(separator: ", ")
    for (index, line) in lines.enumerated() {
        let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("import"), !allowedImports.contains(trimmed) {
            violations.append("\(file):\(index + 1): only \(allowed) may be imported, found \(trimmed)")
        }
        for word in roomForbiddenSymbols + extraSymbols where code.contains(word) {
            violations.append("\(file):\(index + 1): references \(word)")
        }
        let lower = code.lowercased()
        for word in roomForbiddenWords where lower.contains(word) {
            violations.append("\(file):\(index + 1): mentions \(word)")
        }
    }
    return (lines.count, violations)
}

func matchRoomSafetyBoundaryTests() {
    // 守卫自检：三种换行下切出来的行一样多，越界的 import 与控制字符号抓得到，注释里提到的不算。
    let sample = ["import Foundation", "", "// DSClient estop enabled", "import Dispatch", "let gate = SafetyGate()"]
    let expected = ["Sample.swift:4: only import Foundation may be imported, found import Dispatch",
                    "Sample.swift:5: references SafetyGate"]
    for (label, newline) in [("LF", "\n"), ("CRLF", "\r\n"), ("CR", "\r")] {
        let scan = roomBoundaryScan(sample.joined(separator: newline), file: "Sample.swift")
        check(scan.lines == 5 && scan.violations == expected,
              "the guard reads source the same way with \(label) line endings and catches what crosses the line")
    }
    // 传输层与发现的 import 白名单：三平台的 C 模块放行，Network.framework、Dispatch 与 Swift 并发库拦下。
    // 发现层的额外禁词：重连凭证与房间帧都抓得到，注释里提到的不算。
    let wide = roomBoundaryScan("import Foundation\nimport Darwin\nimport WinSDK\nimport Network\nlet x = 1 // ResumeToken",
                                file: "Wide.swift", allowedImports: roomTransportAllowedImports,
                                extraSymbols: roomDiscoveryForbiddenSymbols)
    check(wide.violations == ["Wide.swift:4: only import Darwin, import Foundation, import Glibc, import Musl, import WinSDK may be imported, found import Network"],
          "the wider import list for the transport files admits platform C modules and still rejects Network.framework")
    let discovery = roomBoundaryScan("let token = MatchRoomResumeToken(rawValue: 1)\nlet frame = MatchRoomFrame.decode(Data())\nlet x = 1",
                                     file: "D.swift", allowedImports: roomTransportAllowedImports,
                                     extraSymbols: roomDiscoveryForbiddenSymbols)
    check(discovery.violations == ["D.swift:1: references ResumeToken", "D.swift:2: references MatchRoomFrame"],
          "the discovery guard catches a resume token and a room frame in code, but not in a comment")
    let cType = roomBoundaryScan("var peer: sockaddr_in = sockaddr_in()\nlet x = 1",
                                 file: "T.swift", allowedImports: roomTransportAllowedImports,
                                 extraSymbols: roomTransportForbiddenSymbols)
    check(cType.violations == ["T.swift:1: references sockaddr"],
          "the transport guard catches a C socket type named directly, which would only fail to compile on Windows")
    let btGuard = roomBoundaryScan("import Foundation\nimport CoreBluetooth\nlet id = roomID // ResumeToken",
                                   file: "BT.swift",
                                   extraSymbols: roomCoreForbiddenSymbols + roomBluetoothPlatformForbiddenSymbols
                                       + roomBluetoothDiscoveryForbiddenSymbols)
    check(btGuard.violations == [
        "BT.swift:2: only import Foundation may be imported, found import CoreBluetooth",
        "BT.swift:2: references CoreBluetooth",
        "BT.swift:3: references roomID",
    ], "the bluetooth discovery guard catches CoreBluetooth and roomID in code, while ignoring comments")
    // 急停语义层负样本自检（ADR-0031）：任何远程清除/复位/强制使能与真实控制符号都必须被守卫拦住。
    let emergencyNeg = roomBoundaryScan(
        "import Foundation\nfunc clearEmergency() {}\nfunc forceEnable() {}\nlet c = ControlWord()\n// clearEmergency ControlWord",
        file: "E.swift",
        extraSymbols: roomCoreForbiddenSymbols + roomEmergencyForbiddenRemoteControlSymbols
    )
    check(emergencyNeg.violations == [
        "E.swift:2: references clearEmergency",
        "E.swift:3: references forceEnable",
        "E.swift:4: references ControlWord",
    ], "the room emergency guard catches remote clear/reset, force-enable and real control symbols while ignoring comments")
    let multilinkGuard = roomBoundaryScan("let first = resetEmergency\nlet second = forceEnable\nlet third = DSClient()",
                                          file: "V2.swift", extraSymbols: roomMultilinkForbiddenSymbols)
    check(multilinkGuard.violations == [
        "V2.swift:1: references resetEmergency",
        "V2.swift:2: references forceEnable",
        "V2.swift:3: references DSClient",
    ], "the MSRM v2 guard catches remote emergency reset, force-enable and real robot-control symbols")
    for symbol in roomMultilinkForbiddenSymbols {
        let scan = roomBoundaryScan("let value = \(symbol)", file: "V2.swift",
                                    extraSymbols: roomMultilinkForbiddenSymbols)
        check(scan.violations.contains("V2.swift:1: references \(symbol)"),
              "the MSRM v2 guard rejects the forbidden operation \(symbol)")
    }

    let transportRemoteGuard = roomBoundaryScan("let first = forceEnable\nlet second = clearEmergency",
        file: "V2Transport.swift", allowedImports: roomTransportAllowedImports,
        extraSymbols: roomTransportForbiddenSymbols + roomMultilinkForbiddenSymbols)
    check(transportRemoteGuard.violations == [
        "V2Transport.swift:1: references forceEnable",
        "V2Transport.swift:2: references clearEmergency",
    ], "the MSRM v2 transport guard catches force-enable and emergency clear operations")

    let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Tests/DSCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 包根
        .appendingPathComponent("Sources/DSCore")
    let present = ((try? FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.lastPathComponent.hasPrefix("MatchRoom") && $0.pathExtension == "swift" }
        .map(\.lastPathComponent)
        .sorted()
    let expectedFiles = Set(roomCoreFiles)
        .union(roomTransportFiles)
        .union(roomBluetoothCoreFiles)
        .union(roomBluetoothDiscoveryFiles)
        .union(roomEmergencyFiles)
        .union(roomMultilinkCoreFiles)
        .union(roomMultilinkDiscoveryFiles)
        .sorted()
    check(present == expectedFiles,
          "the room sources are exactly the explicitly registered files (found \(present))")

    // 纯核心：只 import Foundation，不碰套接字与线程，没有任何控制相关符号。这一条不因传输层的加入而放宽。
    var coreViolations: [String] = []
    var coreLines = 0
    for name in roomCoreFiles {
        guard let text = try? String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8) else {
            coreViolations.append("\(name): unreadable")
            continue
        }
        let scan = roomBoundaryScan(text, file: name, extraSymbols: roomCoreForbiddenSymbols)
        coreLines += scan.lines
        coreViolations += scan.violations
    }
    check(coreLines > 1500, "all six room core files were actually scanned (\(coreLines) lines)")
    check(coreViolations.isEmpty,
          coreViolations.isEmpty ? "the room core imports only Foundation and never touches sockets, threads, control words, the robot client, Radio or the safety gate"
                                 : "the room core crossed the safety boundary: \(coreViolations.prefix(6))")

    // 传输层与局域网发现：可以用 SocketCompat，但同样不得出现任何控制相关符号，也不得直接写出 C 类型名；
    // 发现层除此之外还不得出现重连凭证与房间帧。
    var transportViolations: [String] = []
    var transportLines = 0
    for name in roomTransportFiles + roomMultilinkFFIFiles {
        let directory = roomMultilinkFFIFiles.contains(name)
            ? sources.deletingLastPathComponent().appendingPathComponent("DSCoreFFI")
            : sources
        guard let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) else {
            transportViolations.append("\(name): unreadable")
            continue
        }
        let extra = roomTransportForbiddenSymbols + roomMultilinkForbiddenSymbols
            + (name == "MatchRoomDiscovery.swift" ? roomDiscoveryForbiddenSymbols : [])
        let allowed = roomMultilinkFFIFiles.contains(name)
            ? roomTransportAllowedImports.union(["import DSCore"])
            : roomTransportAllowedImports
        let scan = roomBoundaryScan(text, file: name, allowedImports: allowed, extraSymbols: extra)
        transportLines += scan.lines
        transportViolations += scan.violations
    }
    check(transportLines > 500, "all registered room transport files were actually scanned (\(transportLines) lines)")
    check(transportViolations.isEmpty,
          transportViolations.isEmpty ? "the room transport and discovery never touch control words, the robot client, Radio or the safety gate, and never import Network.framework or any UI framework"
                                      : "the room transport crossed the safety boundary: \(transportViolations.prefix(6))")

    // 蓝牙 Stage P0 纯 Swift 协议仿真文件（ADR-0030）：只允许 import Foundation，不碰任何控制/安全门/套接字/线程/平台蓝牙框架；
    // 蓝牙发现文件额外禁止重连凭证、房间标识以及任何房间帧与状态机符号。
    var bluetoothViolations: [String] = []
    var bluetoothLines = 0
    for name in roomBluetoothCoreFiles + roomBluetoothDiscoveryFiles {
        guard let text = try? String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8) else {
            bluetoothViolations.append("\(name): unreadable")
            continue
        }
        let isDiscovery = roomBluetoothDiscoveryFiles.contains(name)
        let extra = roomCoreForbiddenSymbols
            + roomBluetoothPlatformForbiddenSymbols
            + (isDiscovery ? roomBluetoothDiscoveryForbiddenSymbols : [])
        let scan = roomBoundaryScan(text, file: name, allowedImports: ["import Foundation"], extraSymbols: extra)
        bluetoothLines += scan.lines
        bluetoothViolations += scan.violations
    }
    check(bluetoothLines > 500, "all three Bluetooth P0 files were actually scanned (\(bluetoothLines) lines)")
    check(bluetoothViolations.isEmpty,
          bluetoothViolations.isEmpty ? "the Bluetooth P0 sources import only Foundation, never touch platform Bluetooth/network/control/safety symbols, and discovery never references resumeToken or roomID"
                                      : "the Bluetooth P0 sources crossed the safety boundary: \(bluetoothViolations.prefix(6))")

    // 全场急停语义层（ADR-0031 Stage P4）：只允许 import Foundation，禁止控制符号/线程/套接字，
    // 且严禁任何远程复位、清除急停或强制使能入口。
    var emergencyViolations: [String] = []
    var emergencyLines = 0
    for name in roomEmergencyFiles {
        guard let text = try? String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8) else {
            emergencyViolations.append("\(name): unreadable")
            continue
        }
        let scan = roomBoundaryScan(text, file: name, allowedImports: ["import Foundation"],
                                    extraSymbols: roomCoreForbiddenSymbols + roomEmergencyForbiddenRemoteControlSymbols)
        emergencyLines += scan.lines
        emergencyViolations += scan.violations
    }
    check(emergencyLines > 200, "the room emergency incident source was actually scanned (\(emergencyLines) lines)")
    check(emergencyViolations.isEmpty,
          emergencyViolations.isEmpty ? "the room emergency source imports only Foundation, touches no control/socket/thread symbols, and exposes no remote reset, clear or force-enable API"
                                      : "the room emergency source crossed the safety boundary: \(emergencyViolations.prefix(6))")

    var multilinkViolations: [String] = []
    var multilinkLines = 0
    for name in roomMultilinkCoreFiles + roomMultilinkDiscoveryFiles {
        guard let text = try? String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8) else {
            multilinkViolations.append("\(name): unreadable")
            continue
        }
        let isDiscovery = roomMultilinkDiscoveryFiles.contains(name)
        let extra = roomCoreForbiddenSymbols + roomMultilinkForbiddenSymbols
            + (isDiscovery ? roomBluetoothPlatformForbiddenSymbols + roomBluetoothDiscoveryForbiddenSymbols : [])
        let scan = roomBoundaryScan(text, file: name, allowedImports: ["import Foundation"], extraSymbols: extra)
        multilinkLines += scan.lines
        multilinkViolations += scan.violations
    }
    check(multilinkLines > 1_000, "all registered MSRM v2 P1/P2 sources were actually scanned (\(multilinkLines) lines)")
    check(multilinkViolations.isEmpty,
          multilinkViolations.isEmpty ? "MSRM v2 imports only Foundation and contains no robot control, remote reset, remote clear or force-enable entry"
                                      : "MSRM v2 crossed the safety boundary: \(multilinkViolations.prefix(6))")

    // 蓝牙 Stage P1 原型 C ABI（Sources/DSCoreBluetoothProtoFFI）：只允许 import Foundation 与 import DSCore，
    // 绝不接触机器人控制、安全门、CoreBridge、套接字或平台蓝牙框架。
    let protoFFIDir = sources.deletingLastPathComponent().appendingPathComponent("DSCoreBluetoothProtoFFI")
    let protoFFIFiles = ((try? FileManager.default.contentsOfDirectory(at: protoFFIDir, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension == "swift" }
        .map(\.lastPathComponent)
        .sorted()
    check(protoFFIFiles == ["BluetoothProtoCABI.swift"],
          "DSCoreBluetoothProtoFFI contains exactly BluetoothProtoCABI.swift (found \(protoFFIFiles))")
    var protoFFIViolations: [String] = []
    var protoFFILines = 0
    for name in protoFFIFiles {
        guard let text = try? String(contentsOf: protoFFIDir.appendingPathComponent(name), encoding: .utf8) else {
            protoFFIViolations.append("\(name): unreadable")
            continue
        }
        let extra = roomCoreForbiddenSymbols + roomBluetoothPlatformForbiddenSymbols + ["CoreBridge", "DSCoreFFI"]
        let scan = roomBoundaryScan(text, file: name,
                                    allowedImports: ["import Foundation", "import DSCore"],
                                    extraSymbols: extra)
        protoFFILines += scan.lines
        protoFFIViolations += scan.violations
    }
    check(protoFFILines > 200, "DSCoreBluetoothProtoFFI was scanned (\(protoFFILines) lines)")
    check(protoFFIViolations.isEmpty,
          protoFFIViolations.isEmpty ? "DSCoreBluetoothProtoFFI never touches robot control, safety gate, CoreBridge or platform Bluetooth frameworks"
                                     : "DSCoreBluetoothProtoFFI crossed the safety boundary: \(protoFFIViolations.prefix(6))")
}
