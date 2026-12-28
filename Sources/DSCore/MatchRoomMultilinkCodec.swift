import Foundation

private typealias MSRMv2Wire = MatchRoomMultilinkProtocol

private struct MSRMv2PayloadReader {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var isExhausted: Bool { offset == bytes.count }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, offset + count <= bytes.count else { throw MatchRoomDecodeError.truncated }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func u8() throws -> UInt8 {
        guard let value = try take(1).first else { throw MatchRoomDecodeError.truncated }
        return value
    }

    mutating func u16() throws -> UInt16 {
        let high = try u8(), low = try u8()
        return UInt16(high) << 8 | UInt16(low)
    }

    mutating func u32() throws -> UInt32 {
        let high = try u16(), low = try u16()
        return UInt32(high) << 16 | UInt32(low)
    }

    mutating func u64() throws -> UInt64 {
        let high = try u32(), low = try u32()
        return UInt64(high) << 32 | UInt64(low)
    }

    mutating func membership() throws -> MSRMv2Wire.MembershipID {
        guard let value = MSRMv2Wire.MembershipID(bytes: try take(16)) else {
            throw MatchRoomDecodeError.invalidField("membershipID")
        }
        return value
    }

    mutating func capabilities() throws -> MSRMv2Wire.Capabilities {
        let value = MSRMv2Wire.Capabilities(rawValue: try u8())
        guard value.isKnown else { throw MatchRoomDecodeError.invalidField("capabilities") }
        return value
    }

    mutating func name() throws -> String {
        let count = Int(try u8())
        guard (1...MatchRoomText.maxNameBytes).contains(count),
              let text = MatchRoomText.decodeName(try take(count)), MatchRoomText.isValidName(text) else {
            throw MatchRoomDecodeError.invalidField("displayName")
        }
        return text
    }

    mutating func state() throws -> MSRMv2Wire.State {
        let revision = try u64()
        let fingerprint = try u32()
        let matchRaw = try u32()
        let assignmentCount = Int(try u8())
        guard assignmentCount <= MatchRoomProtocol.maxMembers else {
            throw MatchRoomDecodeError.invalidField("assignments")
        }
        var assignments: [MSRMv2Wire.StationAssignment] = []
        for _ in 0..<assignmentCount {
            let member = MatchRoomMemberID(rawValue: try u32())
            let rawStation = try u8()
            let station: AllianceStation?
            if rawStation == 0xFF {
                station = nil
            } else if let decoded = AllianceStation(rawValue: rawStation) {
                station = decoded
            } else {
                throw MatchRoomDecodeError.invalidField("station")
            }
            assignments.append(MSRMv2Wire.StationAssignment(memberID: member, station: station))
        }
        let ready = try members()
        let participants = try members()
        let rawPhase = try u8()
        let phase: MSRMv2Wire.Phase?
        if rawPhase == 0xFF {
            phase = nil
        } else if let decoded = MSRMv2Wire.Phase(rawValue: rawPhase) {
            phase = decoded
        } else {
            throw MatchRoomDecodeError.invalidField("phase")
        }
        return MSRMv2Wire.State(revision: revision, fingerprint: fingerprint,
                                matchID: matchRaw == 0 ? nil : MatchRoomMatchID(rawValue: matchRaw),
                                assignments: assignments, readyMembers: ready,
                                participants: participants, phase: phase)
    }

    private mutating func members() throws -> [MatchRoomMemberID] {
        let count = Int(try u8())
        guard count <= MatchRoomProtocol.maxMembers else {
            throw MatchRoomDecodeError.invalidField("members")
        }
        var values: [MatchRoomMemberID] = []
        for _ in 0..<count { values.append(MatchRoomMemberID(rawValue: try u32())) }
        return values
    }
}

public enum MatchRoomMultilinkCodec {
    private static let magic = Array("MSRM".utf8)
    private static let headerSize = 10
    private static let trailerSize = 4
    private static let emergencyChannel: UInt8 = 2
    private static let emergencyType: UInt8 = 1

    public static func version(of data: Data) -> UInt8? {
        guard data.count >= 5, Array(data.prefix(4)) == magic else { return nil }
        return data[4]
    }

    public static func encode(_ frame: MatchRoomMultilinkProtocol.Frame) throws -> Data {
        var writer = ByteWriter()
        writer.bytes(magic)
        writer.u8(MSRMv2Wire.version)
        let payload: Data
        switch frame {
        case .ordinary(let message):
            guard message.isWellFormed else { throw MatchRoomEncodeError.malformed }
            writer.u8(message.direction.rawValue)
            writer.u8(message.kind.rawValue)
            payload = encode(message)
        case .emergency(let incident):
            guard incident.isWellFormed else { throw MatchRoomEncodeError.malformed }
            writer.u8(emergencyChannel)
            writer.u8(emergencyType)
            var body = ByteWriter()
            body.msrmV2U64(incident.roomID.rawValue)
            body.u32be(incident.originMemberID.rawValue)
            body.bytes(incident.originMembershipID.bytes)
            body.msrmV2U64(incident.incidentSequence)
            payload = body.data
        }
        writer.u8(0)
        guard payload.count <= MSRMv2Wire.maxPayloadSize else { throw MatchRoomEncodeError.tooLarge }
        writer.u16be(UInt16(payload.count))
        writer.bytes(payload)
        writer.u32be(CRC32C.checksum(writer.data))
        return writer.data
    }

    private static func encode(_ message: MSRMv2Wire.Message) -> Data {
        var writer = ByteWriter()
        writer.msrmV2U64(message.key.roomID.rawValue)
        writer.u32be(message.key.senderID.rawValue)
        writer.bytes(message.key.membershipID.bytes)
        writer.msrmV2U64(message.key.attachmentID)
        writer.msrmV2U64(message.key.messageID)
        writer.msrmV2U64(message.revision)
        writer.u32be(message.stateFingerprint)
        switch message.body {
        case .join(let join):
            writer.bytes(Array(join.roomCode.rawValue.utf8))
            let name = Array(join.displayName.utf8)
            writer.u8(UInt8(name.count))
            writer.bytes(name)
            writer.u8(join.capabilities.rawValue)
            writer.bytes(join.membershipID.bytes)
            writer.msrmV2U64(join.attachmentID)
        case .joinAccept(let accept):
            writer.u32be(accept.memberID.rawValue)
            writer.bytes(accept.membershipID.bytes)
            writer.msrmV2U64(accept.attachmentID)
            writer.u8(accept.capabilities.rawValue)
            encode(accept.state, into: &writer)
        case .rejection(let rejection):
            writer.u32be(rejection.targetMemberID.rawValue)
            writer.bytes(rejection.targetMembershipID.bytes)
            writer.msrmV2U64(rejection.targetAttachmentID)
            writer.msrmV2U64(rejection.requestMessageID)
            writer.u8(rejection.requestKind.rawValue)
            writer.u8(rejection.reason.rawValue)
        case .heartbeat(let heartbeat):
            writer.msrmV2U64(heartbeat.attachmentID)
            writer.msrmV2U64(heartbeat.sequence)
            writer.msrmV2U64(heartbeat.echoAttachmentID ?? 0)
            writer.msrmV2U64(heartbeat.echoSequence ?? 0)
            writer.msrmV2U64(heartbeat.revision)
            writer.u32be(heartbeat.stateFingerprint)
        case .state(let state):
            encode(state, into: &writer)
        case .readyRequest(let ready):
            writer.u8(ready ? 1 : 0)
        case .safetyReport(let report):
            writer.u8(report.robotConnection.rawValue)
            writer.u8(report.robotLinkKind.rawValue)
            writer.u8(report.emergency.rawValue)
        case .data(let data):
            writer.bytes(data)
        }
        return writer.data
    }

    private static func encode(_ state: MSRMv2Wire.State, into writer: inout ByteWriter) {
        writer.msrmV2U64(state.revision)
        writer.u32be(state.fingerprint)
        writer.msrmV2StateContent(state)
    }

    public static func decode(_ data: Data) -> Result<MatchRoomMultilinkProtocol.Frame, MatchRoomDecodeError> {
        let bytes = [UInt8](data.prefix(MSRMv2Wire.maxFrameSize + 1))
        guard bytes.count >= headerSize + trailerSize else { return .failure(.truncated) }
        guard Array(bytes[0..<4]) == magic else { return .failure(.notARoomFrame) }
        guard bytes[4] == MSRMv2Wire.version else { return .failure(.unsupportedVersion(bytes[4])) }
        let declared = Int(bytes[8]) << 8 | Int(bytes[9])
        guard declared <= MSRMv2Wire.maxPayloadSize else { return .failure(.tooLarge(declaredPayload: declared)) }
        let bodyEnd = headerSize + declared
        let total = bodyEnd + trailerSize
        guard bytes.count >= total else { return .failure(.truncated) }
        guard bytes.count == total else { return .failure(.trailingBytes) }
        let expected = UInt32(bytes[bodyEnd]) << 24 | UInt32(bytes[bodyEnd + 1]) << 16
            | UInt32(bytes[bodyEnd + 2]) << 8 | UInt32(bytes[bodyEnd + 3])
        guard CRC32C.checksum(Array(bytes[0..<bodyEnd])) == expected else { return .failure(.checksumMismatch) }
        guard bytes[7] == 0 else { return .failure(.reservedBitsSet) }

        do {
            var reader = MSRMv2PayloadReader(Array(bytes[headerSize..<bodyEnd]))
            switch bytes[5] {
            case MSRMv2Wire.Direction.memberToHost.rawValue, MSRMv2Wire.Direction.hostToMember.rawValue:
                guard let direction = MSRMv2Wire.Direction(rawValue: bytes[5]) else {
                    throw MatchRoomDecodeError.invalidField("direction")
                }
                guard let kind = MSRMv2Wire.MessageKind(rawValue: bytes[6]) else {
                    throw MatchRoomDecodeError.unknownMessageType(kind: bytes[5], type: bytes[6])
                }
                let key = MSRMv2Wire.MessageKey(roomID: MatchRoomID(rawValue: try reader.u64()),
                                                senderID: MatchRoomMemberID(rawValue: try reader.u32()),
                                                membershipID: try reader.membership(),
                                                attachmentID: try reader.u64(), messageID: try reader.u64())
                let revision = try reader.u64()
                let fingerprint = try reader.u32()
                let body = try decodeBody(kind: kind, direction: direction, reader: &reader)
                guard reader.isExhausted else { throw MatchRoomDecodeError.trailingBytes }
                let message = MSRMv2Wire.Message(direction: direction, key: key, kind: kind,
                                                 revision: revision, stateFingerprint: fingerprint, body: body)
                guard message.isWellFormed else { throw MatchRoomDecodeError.invalidField("message") }
                return .success(.ordinary(message))
            case emergencyChannel:
                guard bytes[6] == emergencyType else {
                    throw MatchRoomDecodeError.unknownMessageType(kind: bytes[5], type: bytes[6])
                }
                let incident = MSRMv2Wire.Incident(roomID: MatchRoomID(rawValue: try reader.u64()),
                                                   originMemberID: MatchRoomMemberID(rawValue: try reader.u32()),
                                                   originMembershipID: try reader.membership(),
                                                   incidentSequence: try reader.u64())
                guard reader.isExhausted else { throw MatchRoomDecodeError.trailingBytes }
                guard incident.isWellFormed else { throw MatchRoomDecodeError.invalidField("incident") }
                return .success(.emergency(incident))
            default:
                throw MatchRoomDecodeError.unknownMessageType(kind: bytes[5], type: bytes[6])
            }
        } catch let error as MatchRoomDecodeError {
            return .failure(error)
        } catch {
            return .failure(.invalidField("payload"))
        }
    }

    private static func decodeBody(kind: MSRMv2Wire.MessageKind, direction: MSRMv2Wire.Direction,
                                   reader: inout MSRMv2PayloadReader) throws -> MSRMv2Wire.Body {
        switch kind {
        case .join, .rejoin:
            let codeBytes = try reader.take(6)
            guard let code = MatchRoomCode(String(decoding: codeBytes, as: UTF8.self)) else {
                throw MatchRoomDecodeError.invalidField("roomCode")
            }
            let name = try reader.name()
            let capabilities = try reader.capabilities()
            return .join(MSRMv2Wire.Join(roomCode: code, displayName: name, capabilities: capabilities,
                                         membershipID: try reader.membership(), attachmentID: try reader.u64()))
        case .joinAccept:
            let member = MatchRoomMemberID(rawValue: try reader.u32())
            let membership = try reader.membership()
            let attachment = try reader.u64()
            let capabilities = try reader.capabilities()
            return .joinAccept(MSRMv2Wire.JoinAccept(memberID: member, membershipID: membership,
                                                     attachmentID: attachment, capabilities: capabilities,
                                                     state: try reader.state()))
        case .rejected:
            let targetMember = MatchRoomMemberID(rawValue: try reader.u32())
            let targetMembership = try reader.membership()
            let targetAttachment = try reader.u64()
            let request = try reader.u64()
            guard let requestKind = MSRMv2Wire.MessageKind(rawValue: try reader.u8()),
                  let reason = MSRMv2Wire.RejectReason(rawValue: try reader.u8()) else {
                throw MatchRoomDecodeError.invalidField("rejection")
            }
            return .rejection(MSRMv2Wire.Rejection(targetMemberID: targetMember,
                                                   targetMembershipID: targetMembership,
                                                   targetAttachmentID: targetAttachment,
                                                   requestMessageID: request,
                                                   requestKind: requestKind, reason: reason))
        case .heartbeat:
            let attachment = try reader.u64()
            let sequence = try reader.u64()
            let echoAttachment = try reader.u64()
            let echoSequence = try reader.u64()
            return .heartbeat(MSRMv2Wire.Heartbeat(attachmentID: attachment, sequence: sequence,
                                                   echoAttachmentID: echoAttachment == 0 ? nil : echoAttachment,
                                                   echoSequence: echoSequence == 0 ? nil : echoSequence,
                                                   revision: try reader.u64(), stateFingerprint: try reader.u32()))
        case .safetyState:
            if direction == .memberToHost {
                guard reader.bytes.count - reader.offset == 3 else {
                    throw MatchRoomDecodeError.invalidField("safetyReport")
                }
                guard let connection = MSRMv2Wire.RobotConnection(rawValue: try reader.u8()),
                      let link = MSRMv2Wire.RobotLinkKind(rawValue: try reader.u8()),
                      let emergency = MSRMv2Wire.EmergencyState(rawValue: try reader.u8()) else {
                    throw MatchRoomDecodeError.invalidField("safetyReport")
                }
                return .safetyReport(MSRMv2Wire.SafetyReport(robotConnection: connection,
                                                             robotLinkKind: link, emergency: emergency))
            }
            return .state(try reader.state())
        case .station, .countdown, .matchStart, .phase, .abort, .snapshot:
            return .state(try reader.state())
        case .ready:
            if direction == .memberToHost {
                guard reader.bytes.count - reader.offset == 1 else {
                    throw MatchRoomDecodeError.invalidField("ready")
                }
                let raw = try reader.u8()
                guard raw <= 1 else { throw MatchRoomDecodeError.invalidField("ready") }
                return .readyRequest(raw == 1)
            }
            return .state(try reader.state())
        case .log, .diagnostic:
            return .data(Data(try reader.take(reader.bytes.count - reader.offset)))
        }
    }
}
