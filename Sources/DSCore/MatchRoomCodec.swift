import Foundation

// MARK: - 房间协议编解码（ADR-0017 §1）
//
// 整帧 = 帧头 10 字节 + 负载 + CRC32C 4 字节：
//   [0..<4]  魔数 "MSRM"
//   [4]      协议版本（在 CRC 之前判定）
//   [5]      方向：0 命令（成员 → 房主）/ 1 事件（房主 → 成员）
//   [6]      消息类型
//   [7]      保留位，必须为 0
//   [8..<10] 负载长度（u16 BE）
//   [10..<n] 负载，全部大端
//   末 4 字节 CRC32C，覆盖它之前的全部字节
//
// 解码只认「不多不少」：负载里每个字段读完必须正好到头，多一个字节都算损坏。

public enum MatchRoomDecodeError: Error, Sendable, Hashable, CustomStringConvertible {
    case notARoomFrame
    case truncated
    /// 帧头声明的负载长度超过上限。解码不会按它分配内存。
    case tooLarge(declaredPayload: Int)
    case trailingBytes
    case checksumMismatch
    case unsupportedVersion(UInt8)
    case reservedBitsSet
    case unknownMessageType(kind: UInt8, type: UInt8)
    /// 字段取值不合法，或这条消息内部自相矛盾。
    case invalidField(String)

    public var description: String {
        switch self {
        case .notARoomFrame: return "not a room frame"
        case .truncated: return "truncated"
        case .tooLarge(let declared): return "payload too large (\(declared) bytes)"
        case .trailingBytes: return "trailing bytes"
        case .checksumMismatch: return "checksum mismatch"
        case .unsupportedVersion(let version): return "unsupported protocol version \(version)"
        case .reservedBitsSet: return "reserved bits set"
        case .unknownMessageType(let kind, let type): return "unknown message type (kind \(kind), type \(type))"
        case .invalidField(let field): return "invalid field: \(field)"
        }
    }
}

public enum MatchRoomEncodeError: Error, Sendable, Hashable {
    /// 本机要发的消息字段不合法。这只可能是调用方的程序错误。
    case malformed
    case tooLarge
}

public enum MatchRoomFrame {
    /// 把一条消息编成完整的一帧。
    public static func encode(_ message: MatchRoomMessage) throws -> Data {
        guard message.isWellFormed else { throw MatchRoomEncodeError.malformed }
        var writer = ByteWriter()
        writer.bytes(MatchRoomProtocol.magic)
        writer.u8(MatchRoomProtocol.version)
        let payload: Data
        switch message {
        case .command(let command):
            writer.u8(MatchRoomProtocol.commandKind)
            writer.u8(command.typeCode)
            payload = command.encodedPayload()
        case .event(let event):
            writer.u8(MatchRoomProtocol.eventKind)
            writer.u8(event.typeCode)
            payload = event.encodedPayload()
        }
        writer.u8(0)
        guard payload.count <= MatchRoomProtocol.maxPayloadSize else { throw MatchRoomEncodeError.tooLarge }
        writer.u16be(UInt16(payload.count))
        writer.bytes(payload)
        writer.u32be(CRC32C.checksum(writer.data))
        return writer.data
    }

    /// 把外部收到的一段字节解成一条消息。任何畸形输入都返回明确的错误。
    public static func decode(_ data: Data) -> Result<MatchRoomMessage, MatchRoomDecodeError> {
        // 只看任何合法帧都不可能超过的长度：再长的缓冲区一定带多余字节，不必整段读进来。
        let bytes = [UInt8](data.prefix(MatchRoomProtocol.maxFrameSize + 1))
        let headerSize = MatchRoomProtocol.headerSize
        let minimum = headerSize + MatchRoomProtocol.trailerSize
        guard bytes.count >= minimum else { return .failure(.truncated) }
        guard Array(bytes[0..<4]) == MatchRoomProtocol.magic else { return .failure(.notARoomFrame) }
        let version = bytes[4]
        guard version == MatchRoomProtocol.version else { return .failure(.unsupportedVersion(version)) }
        let declared = Int(bytes[8]) << 8 | Int(bytes[9])
        guard declared <= MatchRoomProtocol.maxPayloadSize else { return .failure(.tooLarge(declaredPayload: declared)) }
        let body = headerSize + declared
        let total = body + MatchRoomProtocol.trailerSize
        guard bytes.count >= total else { return .failure(.truncated) }
        guard bytes.count == total else { return .failure(.trailingBytes) }
        let expected = UInt32(bytes[body]) << 24 | UInt32(bytes[body + 1]) << 16
            | UInt32(bytes[body + 2]) << 8 | UInt32(bytes[body + 3])
        guard CRC32C.checksum(Array(bytes[0..<body])) == expected else { return .failure(.checksumMismatch) }
        guard bytes[7] == 0 else { return .failure(.reservedBitsSet) }

        do {
            return .success(try MatchRoomMessage.decode(kind: bytes[5], type: bytes[6],
                                                        payload: Array(bytes[headerSize..<body])))
        } catch let error as MatchRoomDecodeError {
            return .failure(error)
        } catch {
            return .failure(.invalidField("payload"))
        }
    }
}

// MARK: - 负载读取（每一步都带边界检查；读到头 = truncated，取值不合法 = invalidField）

private struct PayloadReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ payload: [UInt8]) { bytes = payload }

    var isExhausted: Bool { offset >= bytes.count }

    mutating func u8() throws -> UInt8 {
        guard offset < bytes.count else { throw MatchRoomDecodeError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16be() throws -> UInt16 {
        let high = try u8(), low = try u8()
        return UInt16(high) << 8 | UInt16(low)
    }

    mutating func u32be() throws -> UInt32 {
        let high = try u16be(), low = try u16be()
        return UInt32(high) << 16 | UInt32(low)
    }

    mutating func u64be() throws -> UInt64 {
        let high = try u32be(), low = try u32be()
        return UInt64(high) << 32 | UInt64(low)
    }
}

private func roomBool(_ reader: inout PayloadReader, _ field: String) throws -> Bool {
    let raw = try reader.u8()
    guard raw <= 1 else { throw MatchRoomDecodeError.invalidField(field) }
    return raw == 1
}

private func roomID(_ reader: inout PayloadReader, _ field: String) throws -> UInt64 {
    let raw = try reader.u64be()
    guard raw != 0 else { throw MatchRoomDecodeError.invalidField(field) }
    return raw
}

private func roomNumber(_ reader: inout PayloadReader, _ field: String) throws -> UInt32 {
    let raw = try reader.u32be()
    guard raw != 0 else { throw MatchRoomDecodeError.invalidField(field) }
    return raw
}

private func roomRequestID(_ reader: inout PayloadReader) throws -> UInt32 {
    let raw = try reader.u32be()
    guard raw != MatchRoomCommand.heartbeatRequestID else { throw MatchRoomDecodeError.invalidField("requestID") }
    return raw
}

private func roomCode(_ reader: inout PayloadReader) throws -> MatchRoomCode {
    var raw: [UInt8] = []
    for _ in 0..<6 { raw.append(try reader.u8()) }
    guard let code = MatchRoomCode(String(decoding: raw, as: UTF8.self)) else {
        throw MatchRoomDecodeError.invalidField("roomCode")
    }
    return code
}

private func roomName(_ reader: inout PayloadReader, _ field: String) throws -> String {
    let count = Int(try reader.u8())
    guard (1...MatchRoomText.maxNameBytes).contains(count) else { throw MatchRoomDecodeError.invalidField(field) }
    var raw: [UInt8] = []
    for _ in 0..<count { raw.append(try reader.u8()) }
    guard let text = MatchRoomText.decodeName(raw), MatchRoomText.isValidName(text) else {
        throw MatchRoomDecodeError.invalidField(field)
    }
    return text
}

private func roomStation(_ reader: inout PayloadReader, _ field: String) throws -> AllianceStation {
    guard let station = AllianceStation(rawValue: try reader.u8()) else {
        throw MatchRoomDecodeError.invalidField(field)
    }
    return station
}

private func roomPhase(_ reader: inout PayloadReader, _ field: String) throws -> MatchRoomPhase {
    guard let phase = MatchRoomPhase(rawValue: try reader.u8()) else {
        throw MatchRoomDecodeError.invalidField(field)
    }
    return phase
}

private func roomSchedule(_ reader: inout PayloadReader) throws -> MatchRoomSchedule {
    let auto = Int(try reader.u16be()), transition = Int(try reader.u16be()), teleop = Int(try reader.u16be())
    let schedule = MatchRoomSchedule(autoSeconds: auto, transitionSeconds: transition, teleopSeconds: teleop)
    guard schedule.isValid else { throw MatchRoomDecodeError.invalidField("schedule") }
    return schedule
}

private func roomEditGrants(_ reader: inout PayloadReader, _ field: String) throws -> Set<MatchRoomPhase> {
    let raw = try reader.u8()
    guard raw <= 0b111 else { throw MatchRoomDecodeError.invalidField(field) }
    return Set(MatchRoomPhase.allCases.filter { raw & $0.wireBit != 0 })
}

private func roomEnvelope(_ reader: inout PayloadReader) throws -> (roomID: MatchRoomID, memberID: MatchRoomMemberID,
                                                                    requestID: UInt32) {
    let room = MatchRoomID(rawValue: try roomID(&reader, "roomID"))
    let member = MatchRoomMemberID(rawValue: try roomNumber(&reader, "memberID"))
    return (room, member, try roomRequestID(&reader))
}

private func roomMatch(_ reader: inout PayloadReader) throws -> MatchRoomMatch {
    let matchID = try roomNumber(&reader, "match.id")
    let startAtMs = try reader.u64be()
    let count = Int(try reader.u8())
    guard count <= MatchRoomProtocol.maxMembers else { throw MatchRoomDecodeError.invalidField("match.participants") }
    var participants: [MatchRoomParticipant] = []
    for index in 0..<count {
        let field = "match.participants[\(index)]"
        let id = try roomNumber(&reader, field + ".id")
        let name = try roomName(&reader, field + ".name")
        let station = try roomStation(&reader, field + ".station")
        participants.append(MatchRoomParticipant(id: MatchRoomMemberID(rawValue: id), name: name, station: station))
    }
    let match = MatchRoomMatch(id: MatchRoomMatchID(rawValue: matchID), startAtMs: startAtMs, participants: participants)
    guard match.isValid else { throw MatchRoomDecodeError.invalidField("match") }
    return match
}

private func roomSnapshot(_ reader: inout PayloadReader) throws -> MatchRoomSnapshot {
    let code = try roomCode(&reader)
    let stateRaw = try reader.u8()
    let schedule = try roomSchedule(&reader)
    let count = Int(try reader.u8())
    guard count <= MatchRoomProtocol.maxMembers else { throw MatchRoomDecodeError.invalidField("members") }
    var members: [MatchRoomMemberInfo] = []
    for index in 0..<count {
        let field = "members[\(index)]"
        members.append(MatchRoomMemberInfo(
            id: MatchRoomMemberID(rawValue: try roomNumber(&reader, field + ".id")),
            name: try roomName(&reader, field + ".name"),
            station: try roomStation(&reader, field + ".station"),
            isHost: try roomBool(&reader, field + ".isHost"),
            isReady: try roomBool(&reader, field + ".isReady"),
            editGrants: try roomEditGrants(&reader, field + ".editGrants"),
            isConnected: try roomBool(&reader, field + ".isConnected")
        ))
    }
    let state: MatchRoomRoomState
    switch stateRaw {
    case 0:
        state = .lobby
    case 1:
        state = .armed(try roomMatch(&reader))
    case 2:
        state = .running(try roomMatch(&reader))
    case 3:
        let ended = try roomMatch(&reader)
        guard let reason = MatchRoomMatchEndReason(rawValue: try reader.u8()) else {
            throw MatchRoomDecodeError.invalidField("endReason")
        }
        state = .finished(ended, endReason: reason)
    default:
        throw MatchRoomDecodeError.invalidField("state")
    }
    return MatchRoomSnapshot(roomCode: code, state: state, schedule: schedule, members: members)
}

// MARK: - 负载写入（只在本机消息已通过 isWellFormed 之后调用）

private extension ByteWriter {
    mutating func roomBool(_ value: Bool) { u8(value ? 1 : 0) }

    mutating func roomU64(_ value: UInt64) {
        u32be(UInt32(truncatingIfNeeded: value >> 32))
        u32be(UInt32(truncatingIfNeeded: value))
    }

    mutating func roomCode(_ code: MatchRoomCode) { bytes(Array(code.rawValue.utf8)) }

    mutating func roomName(_ name: String) {
        let utf8 = Array(name.utf8)
        u8(UInt8(utf8.count))
        bytes(utf8)
    }

    mutating func roomSchedule(_ schedule: MatchRoomSchedule) {
        u16be(UInt16(schedule.autoSeconds))
        u16be(UInt16(schedule.transitionSeconds))
        u16be(UInt16(schedule.teleopSeconds))
    }

    mutating func roomHeader(_ header: MatchRoomEventHeader) {
        roomU64(header.roomID.rawValue)
        roomU64(header.revision)
        roomU64(header.hostNowMs)
        switch header.audience {
        case .sender: u8(0)
        case .broadcast: u8(2)
        }
    }

    mutating func roomEnvelope(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32) {
        roomU64(roomID.rawValue)
        u32be(memberID.rawValue)
        u32be(requestID)
    }

    mutating func roomParticipant(_ participant: MatchRoomParticipant) {
        u32be(participant.id.rawValue)
        roomName(participant.name)
        u8(participant.station.rawValue)
    }

    mutating func roomMatch(_ match: MatchRoomMatch) {
        u32be(match.id.rawValue)
        roomU64(match.startAtMs)
        u8(UInt8(match.participants.count))
        for participant in match.participants { roomParticipant(participant) }
    }

    mutating func roomSnapshot(_ snapshot: MatchRoomSnapshot) {
        roomCode(snapshot.roomCode)
        let stateCode: UInt8
        switch snapshot.state {
        case .lobby: stateCode = 0
        case .armed: stateCode = 1
        case .running: stateCode = 2
        case .finished: stateCode = 3
        }
        u8(stateCode)
        roomSchedule(snapshot.schedule)
        u8(UInt8(snapshot.members.count))
        for member in snapshot.members {
            u32be(member.id.rawValue)
            roomName(member.name)
            u8(member.station.rawValue)
            roomBool(member.isHost)
            roomBool(member.isReady)
            u8(member.editGrants.reduce(0) { $0 | $1.wireBit })
            roomBool(member.isConnected)
        }
        if let match = snapshot.state.match { roomMatch(match) }
        if case .finished(_, let reason) = snapshot.state { u8(reason.rawValue) }
    }
}

// MARK: - 消息 → 负载 / 负载 → 消息

extension MatchRoomMessage {
    static func decode(kind: UInt8, type: UInt8, payload: [UInt8]) throws -> MatchRoomMessage {
        var reader = PayloadReader(payload)
        let message: MatchRoomMessage
        switch kind {
        case MatchRoomProtocol.commandKind:
            message = .command(try MatchRoomCommand.decode(type, reader: &reader))
        case MatchRoomProtocol.eventKind:
            message = .event(try MatchRoomEvent.decode(type, reader: &reader))
        default:
            throw MatchRoomDecodeError.invalidField("kind")
        }
        guard reader.isExhausted else { throw MatchRoomDecodeError.trailingBytes }
        guard message.isWellFormed else { throw MatchRoomDecodeError.invalidField("message") }
        return message
    }
}

extension MatchRoomCommand {
    var typeCode: UInt8 {
        switch self {
        case .createRoom: return 1
        case .joinRoom: return 2
        case .rejoinRoom: return 3
        case .leaveRoom: return 4
        case .setReady: return 5
        case .assignStation: return 6
        case .setEditGrant: return 7
        case .setDuration: return 8
        case .startMatch: return 9
        case .abortMatch: return 10
        case .returnToLobby: return 11
        case .closeRoom: return 12
        case .heartbeat: return 13
        }
    }

    func encodedPayload() -> Data {
        var writer = ByteWriter()
        switch self {
        case .createRoom(let requestID, let hostName):
            writer.u32be(requestID)
            writer.roomName(hostName)
        case .joinRoom(let requestID, let roomCode, let name, let token):
            writer.u32be(requestID)
            writer.roomCode(roomCode)
            writer.roomName(name)
            writer.roomU64(token.rawValue)
        case .rejoinRoom(let requestID, let roomCode, let token):
            writer.u32be(requestID)
            writer.roomCode(roomCode)
            writer.roomU64(token.rawValue)
        case .leaveRoom(let roomID, let memberID, let requestID),
             .startMatch(let roomID, let memberID, let requestID),
             .abortMatch(let roomID, let memberID, let requestID),
             .returnToLobby(let roomID, let memberID, let requestID),
             .closeRoom(let roomID, let memberID, let requestID):
            writer.roomEnvelope(roomID: roomID, memberID: memberID, requestID: requestID)
        case .setReady(let roomID, let memberID, let requestID, let ready):
            writer.roomEnvelope(roomID: roomID, memberID: memberID, requestID: requestID)
            writer.roomBool(ready)
        case .assignStation(let roomID, let memberID, let requestID, let target, let station):
            writer.roomEnvelope(roomID: roomID, memberID: memberID, requestID: requestID)
            writer.u32be(target.rawValue)
            writer.u8(station.rawValue)
        case .setEditGrant(let roomID, let memberID, let requestID, let target, let phase, let allowed):
            writer.roomEnvelope(roomID: roomID, memberID: memberID, requestID: requestID)
            writer.u32be(target.rawValue)
            writer.u8(phase.rawValue)
            writer.roomBool(allowed)
        case .setDuration(let roomID, let memberID, let requestID, let phase, let seconds):
            writer.roomEnvelope(roomID: roomID, memberID: memberID, requestID: requestID)
            writer.u8(phase.rawValue)
            writer.u16be(UInt16(seconds))
        case .heartbeat(let roomID, let memberID):
            writer.roomU64(roomID.rawValue)
            writer.u32be(memberID.rawValue)
        }
        return writer.data
    }

    fileprivate static func decode(_ type: UInt8, reader: inout PayloadReader) throws -> MatchRoomCommand {
        switch type {
        case 1:
            let request = try roomRequestID(&reader)
            return .createRoom(requestID: request, hostName: try roomName(&reader, "hostName"))
        case 2:
            let request = try roomRequestID(&reader)
            let code = try roomCode(&reader)
            let name = try roomName(&reader, "name")
            let token = try roomID(&reader, "resumeToken")
            return .joinRoom(requestID: request, roomCode: code, name: name,
                             resumeToken: MatchRoomResumeToken(rawValue: token))
        case 3:
            let request = try roomRequestID(&reader)
            let code = try roomCode(&reader)
            let token = try roomID(&reader, "resumeToken")
            return .rejoinRoom(requestID: request, roomCode: code, resumeToken: MatchRoomResumeToken(rawValue: token))
        case 4:
            let envelope = try roomEnvelope(&reader)
            return .leaveRoom(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID)
        case 5:
            let envelope = try roomEnvelope(&reader)
            return .setReady(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID,
                             ready: try roomBool(&reader, "ready"))
        case 6:
            let envelope = try roomEnvelope(&reader)
            let target = try roomNumber(&reader, "target")
            let station = try roomStation(&reader, "station")
            return .assignStation(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID,
                                  target: MatchRoomMemberID(rawValue: target), station: station)
        case 7:
            let envelope = try roomEnvelope(&reader)
            let target = try roomNumber(&reader, "target")
            let phase = try roomPhase(&reader, "phase")
            let allowed = try roomBool(&reader, "allowed")
            return .setEditGrant(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID,
                                 target: MatchRoomMemberID(rawValue: target), phase: phase, allowed: allowed)
        case 8:
            let envelope = try roomEnvelope(&reader)
            let phase = try roomPhase(&reader, "phase")
            let seconds = Int(try reader.u16be())
            guard MatchRoomSchedule.allowedSeconds.contains(seconds) else {
                throw MatchRoomDecodeError.invalidField("seconds")
            }
            return .setDuration(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID,
                                phase: phase, seconds: seconds)
        case 9:
            let envelope = try roomEnvelope(&reader)
            return .startMatch(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID)
        case 10:
            let envelope = try roomEnvelope(&reader)
            return .abortMatch(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID)
        case 11:
            let envelope = try roomEnvelope(&reader)
            return .returnToLobby(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID)
        case 12:
            let envelope = try roomEnvelope(&reader)
            return .closeRoom(roomID: envelope.roomID, memberID: envelope.memberID, requestID: envelope.requestID)
        case 13:
            let room = try roomID(&reader, "roomID")
            let member = try roomNumber(&reader, "memberID")
            return .heartbeat(roomID: MatchRoomID(rawValue: room), memberID: MatchRoomMemberID(rawValue: member))
        default:
            throw MatchRoomDecodeError.unknownMessageType(kind: MatchRoomProtocol.commandKind, type: type)
        }
    }
}

extension MatchRoomEvent {
    var typeCode: UInt8 {
        switch self {
        case .joined: return 1
        case .snapshot: return 2
        case .rejected: return 3
        case .matchStarted: return 4
        case .matchEnded: return 5
        case .roomClosed: return 6
        }
    }

    func encodedPayload() -> Data {
        var writer = ByteWriter()
        writer.roomHeader(header)
        switch self {
        case .joined(_, let memberID, let token, let requestID, let snapshot):
            writer.u32be(memberID.rawValue)
            writer.roomU64(token.rawValue)
            writer.u32be(requestID)
            writer.roomSnapshot(snapshot)
        case .snapshot(_, let snapshot):
            writer.roomSnapshot(snapshot)
        case .rejected(_, let memberID, let requestID, let reason):
            writer.u32be(memberID.rawValue)
            writer.u32be(requestID)
            writer.u8(reason.rawValue)
        case .matchStarted(_, let match, let schedule):
            writer.roomMatch(match)
            writer.roomSchedule(schedule)
        case .matchEnded(_, let matchID, let reason):
            writer.u32be(matchID.rawValue)
            writer.u8(reason.rawValue)
        case .roomClosed(_, let reason):
            writer.u8(reason.rawValue)
        }
        return writer.data
    }

    fileprivate static func decode(_ type: UInt8, reader: inout PayloadReader) throws -> MatchRoomEvent {
        // 「房主未开放房间」的拒绝帧没有房间可标识，roomID 允许为 0。
        let roomRaw = try reader.u64be()
        let revision = try reader.u64be()
        let hostNowMs = try reader.u64be()
        let audience: MatchRoomAudience
        switch try reader.u8() {
        case 0: audience = .sender
        case 2: audience = .broadcast
        default: throw MatchRoomDecodeError.invalidField("audience")
        }
        let header = MatchRoomEventHeader(roomID: MatchRoomID(rawValue: roomRaw), revision: revision,
                                          hostNowMs: hostNowMs, audience: audience)
        switch type {
        case 1:
            let memberID = try roomNumber(&reader, "memberID")
            let token = try roomID(&reader, "resumeToken")
            let request = try roomRequestID(&reader)
            let joinedSnapshot = try roomSnapshot(&reader)
            guard joinedSnapshot.isValid else { throw MatchRoomDecodeError.invalidField("snapshot") }
            return .joined(header: header, memberID: MatchRoomMemberID(rawValue: memberID),
                           resumeToken: MatchRoomResumeToken(rawValue: token), requestID: request,
                           snapshot: joinedSnapshot)
        case 2:
            let value = try roomSnapshot(&reader)
            guard value.isValid else { throw MatchRoomDecodeError.invalidField("snapshot") }
            return .snapshot(header: header, value: value)
        case 3:
            // 回给入房 / 重连发送者的拒绝没有成员身份，memberID 允许为 0。
            let memberRaw = try reader.u32be()
            let request = try roomRequestID(&reader)
            guard let reason = MatchRoomRejectReason(rawValue: try reader.u8()) else {
                throw MatchRoomDecodeError.invalidField("reason")
            }
            return .rejected(header: header, memberID: MatchRoomMemberID(rawValue: memberRaw),
                             requestID: request, reason: reason)
        case 4:
            let match = try roomMatch(&reader)
            return .matchStarted(header: header, match: match, schedule: try roomSchedule(&reader))
        case 5:
            let matchID = try roomNumber(&reader, "matchID")
            guard let reason = MatchRoomMatchEndReason(rawValue: try reader.u8()) else {
                throw MatchRoomDecodeError.invalidField("reason")
            }
            return .matchEnded(header: header, matchID: MatchRoomMatchID(rawValue: matchID), reason: reason)
        case 6:
            guard let reason = MatchRoomCloseReason(rawValue: try reader.u8()) else {
                throw MatchRoomDecodeError.invalidField("reason")
            }
            return .roomClosed(header: header, reason: reason)
        default:
            throw MatchRoomDecodeError.unknownMessageType(kind: MatchRoomProtocol.eventKind, type: type)
        }
    }
}
