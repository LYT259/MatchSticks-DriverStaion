import Foundation
import DSCore

// ADR-0031 独立故障仿真与证据复核：基础类型、确定性随机、独立测试信封编解码。
// 这里只写测试目录代码，不修改生产协议与安全实现。SimEnvelopeCodec 是独立测试线缆编码，不冒充对话 10 的生产 v2 编解码。

enum IndLinkKind: String, CaseIterable, Hashable, Sendable {
    case ethernet
    case wifi
    case bluetooth

    var priority: Int {
        switch self {
        case .ethernet: return 0
        case .wifi: return 1
        case .bluetooth: return 2
        }
    }

    static func fromPriorityOrder(_ kinds: Set<IndLinkKind>) -> [IndLinkKind] {
        kinds.sorted { $0.priority < $1.priority }
    }

    static func parse(_ raw: String) -> IndLinkKind? { IndLinkKind(rawValue: raw) }
}

enum IndCapability {
    static let multilink: UInt32 = 1 << 0
    static let roomEmergency: UInt32 = 1 << 1
    static let optionalStation: UInt32 = 1 << 2
    static let knownMask: UInt32 = multilink | roomEmergency | optionalStation
    static let requiredV2Mask: UInt32 = multilink | roomEmergency | optionalStation
}

enum IndMessageKind: UInt8, CaseIterable, Hashable, Sendable {
    case joinAccept = 1
    case heartbeat = 2
    case safetyState = 3
    case station = 4
    case ready = 5
    case countdown = 6
    case matchStart = 7
    case phase = 8
    case abort = 9
    case emergency = 10
    case log = 11
    case diagnostic = 12
    case joinRequest = 13
    case reconnectRequest = 14
    case returnToLobby = 15

    var isCritical: Bool {
        switch self {
        case .log, .diagnostic: return false
        default: return true
        }
    }

    var label: String { "\(self)" }
}

struct IndMessageKey: Hashable, Sendable, CustomStringConvertible {
    var roomID: UInt64
    var senderID: UInt32
    var membershipID: String
    var attachmentID: UInt64
    var messageID: UInt64

    var canonicalString: String {
        "\(roomID):\(senderID):\(membershipID):\(attachmentID):\(messageID)"
    }

    var description: String { canonicalString }
}

struct IndIncidentKey: Hashable, Sendable, CustomStringConvertible {
    var roomID: UInt64
    var originMemberID: UInt32
    var originMembershipID: String
    var incidentSequence: UInt64

    var canonicalString: String {
        "\(roomID):\(originMemberID):\(originMembershipID):\(incidentSequence)"
    }

    var description: String { canonicalString }
}

struct IndHeartbeat: Hashable, Sendable {
    var attachmentID: UInt64
    var sequence: UInt64
    var echoAttachmentID: UInt64?
    var echoSequence: UInt64?
}

struct IndStationAssignment: Hashable, Sendable {
    var memberID: UInt32
    var station: Int?
}

struct IndMembershipEntry: Hashable, Sendable {
    var memberID: UInt32
    var membershipID: String
}

struct IndStatePayload: Hashable, Sendable {
    var revision: UInt64
    var fingerprint: UInt32
    var matchID: UInt32?
    var roomPhase: String
    var assignments: [IndStationAssignment]
    var readyMembers: [UInt32]
    var participants: [UInt32]
    var emergencyDisplay: UInt8 = 0
    var membershipRoster: [IndMembershipEntry] = []
}

enum IndPayload: Hashable, Sendable {
    case none
    case heartbeat(IndHeartbeat)
    case incident(IndIncidentKey, incidentRoomID: UInt64)
    case state(IndStatePayload)
    case readyBool(Bool)
    case bytes([UInt8])

    var tag: UInt8 {
        switch self {
        case .none: return 0
        case .heartbeat: return 1
        case .incident: return 2
        case .state: return 3
        case .readyBool: return 4
        case .bytes: return 5
        }
    }
}

struct IndEnvelope: Hashable, Sendable {
    var version: UInt8 = 2
    var kind: IndMessageKind
    var key: IndMessageKey
    var revision: UInt64
    var stateFingerprint: UInt32
    var matchID: UInt32?
    var capabilities: UInt32 = IndCapability.requiredV2Mask
    var unicastOnly: Bool = false
    var payload: IndPayload = .none

    func sameKeyPayload(_ other: IndEnvelope) -> Bool {
        key == other.key && IndEnvelopeCodec.bodyPayloadBytes(kind: kind, payload: payload) == IndEnvelopeCodec.bodyPayloadBytes(kind: other.kind, payload: other.payload)
            && revision == other.revision && stateFingerprint == other.stateFingerprint && matchID == other.matchID
    }
}

enum IndEnvelopeDecodeError: Error, Equatable, CustomStringConvertible {
    case truncated
    case notRoomMagic
    case unsupportedVersion(UInt8)
    case payloadTooLarge(Int)
    case trailingBytes
    case checksumMismatch
    case reservedOrFlags
    case unknownKind(UInt8)
    case unknownCapabilities(UInt32)
    case missingCapabilities(UInt32)
    case malformedPayload(String)

    var description: String {
        switch self {
        case .truncated: return "truncated"
        case .notRoomMagic: return "notRoomMagic"
        case .unsupportedVersion(let v): return "unsupportedVersion(\(v))"
        case .payloadTooLarge(let n): return "payloadTooLarge(\(n))"
        case .trailingBytes: return "trailingBytes"
        case .checksumMismatch: return "checksumMismatch"
        case .reservedOrFlags: return "reservedOrFlags"
        case .unknownKind(let k): return "unknownKind(\(k))"
        case .unknownCapabilities(let c): return "unknownCapabilities(\(c))"
        case .missingCapabilities(let c): return "missingCapabilities(\(c))"
        case .malformedPayload(let why): return "malformedPayload(\(why))"
        }
    }
}

struct IndByteWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ value: UInt8) { bytes.append(value) }
    mutating func u16(_ value: UInt16) {
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8(value & 0xFF))
    }
    mutating func u32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }
    mutating func u64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
    }
    mutating func raw(_ raw: [UInt8]) { bytes.append(contentsOf: raw) }
    mutating func str16(_ text: String) {
        raw16(Array(text.utf8))
    }
    mutating func raw16(_ raw: [UInt8]) {
        u16(UInt16(min(raw.count, Int(UInt16.max))))
        bytes.append(contentsOf: raw.prefix(Int(UInt16.max)))
    }
    mutating func uuid16(_ hex: String) { raw(indHexToBytes(hex)) }
}

struct IndByteReader {
    let bytes: [UInt8]
    var offset: Int = 0

    var remaining: Int { max(0, bytes.count - offset) }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw IndEnvelopeDecodeError.malformedPayload("truncated u8 at \(offset)") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() throws -> UInt16 {
        guard remaining >= 2 else { throw IndEnvelopeDecodeError.malformedPayload("truncated u16 at \(offset)") }
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw IndEnvelopeDecodeError.malformedPayload("truncated u32 at \(offset)") }
        defer { offset += 4 }
        var value: UInt32 = 0
        for i in 0..<4 { value = (value << 8) | UInt32(bytes[offset + i]) }
        return value
    }

    mutating func u64() throws -> UInt64 {
        guard remaining >= 8 else { throw IndEnvelopeDecodeError.malformedPayload("truncated u64 at \(offset)") }
        defer { offset += 8 }
        var value: UInt64 = 0
        for i in 0..<8 { value = (value << 8) | UInt64(bytes[offset + i]) }
        return value
    }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw IndEnvelopeDecodeError.malformedPayload("truncated take \(count) at \(offset)") }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    mutating func uuid16() throws -> String {
        let raw = try take(16)
        return indBytesToHex(raw)
    }
}

private let indHexChars: [Character] = Array("0123456789abcdef")
private let indHexUTF8: [UInt8] = Array("0123456789abcdef".utf8)
private let indHexNibbleTable: [UInt8] = {
    var t = [UInt8](repeating: 255, count: 256)
    for i in 0..<10 { t[48 + i] = UInt8(i) }
    for i in 0..<6 { t[97 + i] = UInt8(10 + i); t[65 + i] = UInt8(10 + i) }
    return t
}()

func indHexDigit(_ n: UInt8) -> Character {
    indHexChars[Int(n & 0x0F)]
}

func indBytesToHex(_ bytes: [UInt8]) -> String {
    if bytes.isEmpty { return "" }
    var out = [UInt8](repeating: 0, count: bytes.count &* 2)
    indHexUTF8.withUnsafeBufferPointer { tbl in
        bytes.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let tp = tbl.baseAddress, let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                var i = 0
                let n = src.count
                while i < n {
                    let b = Int(sp[i])
                    let o = i &* 2
                    dp[o] = tp[b >> 4]
                    dp[o &+ 1] = tp[b & 0x0F]
                    i &+= 1
                }
            }
        }
    }
    return String(decoding: out, as: UTF8.self)
}

func indHexString(_ value: UInt64, width: Int = 0) -> String {
    if value == 0 { return String(repeating: "0", count: max(1, width)) }
    var v = value
    var rev = [UInt8]()
    rev.reserveCapacity(max(16, width))
    while v > 0 {
        rev.append(indHexUTF8[Int(v & 0xF)])
        v >>= 4
    }
    while rev.count < width { rev.append(48) }
    rev.reverse()
    return String(decoding: rev, as: UTF8.self)
}

func indHexToBytes(_ hex: String) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(hex.utf8.count / 2)
    var hasHi = false
    var hiNib: UInt8 = 0
    for b in hex.utf8 {
        if b == 45 || b == 32 { continue }
        let nib = indHexNibbleTable[Int(b)]
        if nib == 255 { return [] }
        if !hasHi {
            hiNib = nib
            hasHi = true
        } else {
            out.append((hiNib << 4) | nib)
            hasHi = false
        }
    }
    return hasHi ? [] : out
}

func indDigest(_ bytes: [UInt8]) -> String {
    let crc = CRC32C.checksum(bytes)
    var fnv: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in bytes {
        fnv ^= UInt64(b)
        fnv = fnv &* 0x100_0000_01b3
    }
    return "\(indHexString(UInt64(crc), width: 8))\(indHexString(fnv, width: 16)):\(bytes.count)"
}

struct IndMembershipGenerator {
    static func membershipID(_ seed: UInt64, member: UInt32, lifecycle: UInt64 = 1) -> String {
        var prng = IndSplitMix64(seed: seed ^ (UInt64(member) &* 0x9E37_79B9_7F4A_7C15) ^ (lifecycle &* 0xD1B5_4A32_D192_ED03))
        let a = prng.next()
        let b = prng.next()
        return indHexString(a, width: 16) + indHexString(b, width: 16)
    }
}

struct IndSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double {
        Double(next() >> 11) / 9_007_199_254_740_992.0
    }

    mutating func int(_ upperExclusive: Int) -> Int {
        guard upperExclusive > 1 else { return 0 }
        return Int(next() % UInt64(upperExclusive))
    }

    mutating func chance(_ probability: Double) -> Bool {
        guard probability > 0 else { return false }
        if probability >= 1 { return true }
        return unit() < probability
    }

    mutating func shuffled<T>(_ array: [T]) -> [T] {
        var copy = array
        guard copy.count > 1 else { return copy }
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            let j = int(i + 1)
            copy.swapAt(i, j)
        }
        return copy
    }
}

enum IndEnvelopeCodec {
    static let magic: [UInt8] = Array("MSRM".utf8)
    static let maxBodySize = 1010
    static let headerSize = 10
    static let trailerSize = 4

    static func bodyPayloadBytes(kind: IndMessageKind, payload: IndPayload) -> [UInt8] {
        var w = IndByteWriter()
        encodePayload(&w, payload: payload)
        return w.bytes
    }

    static func encode(_ envelope: IndEnvelope) throws -> [UInt8] {
        var body = IndByteWriter()
        body.u64(envelope.key.roomID)
        body.u32(envelope.key.senderID)
        body.uuid16(envelope.key.membershipID)
        body.u64(envelope.key.attachmentID)
        body.u64(envelope.key.messageID)
        body.u64(envelope.revision)
        body.u32(envelope.stateFingerprint)
        body.u32(envelope.capabilities)
        body.u32(envelope.matchID ?? 0)
        body.u8(envelope.payload.tag)
        encodePayload(&body, payload: envelope.payload)
        guard body.bytes.count <= maxBodySize else { throw IndEnvelopeDecodeError.payloadTooLarge(body.bytes.count) }

        var frame = IndByteWriter()
        frame.raw(magic)
        frame.u8(envelope.version)
        frame.u8(envelope.kind.rawValue)
        frame.u8(envelope.unicastOnly ? 1 : 0)
        frame.u8(0)
        frame.u16(UInt16(body.bytes.count))
        frame.raw(body.bytes)
        frame.u32(CRC32C.checksum(frame.bytes))
        return frame.bytes
    }

    private static func encodePayload(_ w: inout IndByteWriter, payload: IndPayload) {
        switch payload {
        case .none:
            break
        case .heartbeat(let hb):
            w.u64(hb.attachmentID)
            w.u64(hb.sequence)
            if let ea = hb.echoAttachmentID, let es = hb.echoSequence {
                w.u8(1)
                w.u64(ea)
                w.u64(es)
            } else {
                w.u8(0)
            }
        case .incident(let incident, let incidentRoomID):
            w.u64(incidentRoomID)
            w.u32(incident.originMemberID)
            w.uuid16(incident.originMembershipID)
            w.u64(incident.incidentSequence)
        case .state(let state):
            w.u64(state.revision)
            w.u32(state.fingerprint)
            w.u32(state.matchID ?? 0)
            w.str16(state.roomPhase)
            w.u8(UInt8(min(state.assignments.count, 255)))
            for assignment in state.assignments {
                w.u32(assignment.memberID)
                if let station = assignment.station {
                    w.u8(UInt8(station))
                } else {
                    w.u8(0xFF)
                }
            }
            w.u8(UInt8(min(state.readyMembers.count, 255)))
            for member in state.readyMembers { w.u32(member) }
            w.u8(UInt8(min(state.participants.count, 255)))
            for participant in state.participants { w.u32(participant) }
            w.u8(state.emergencyDisplay)
            w.u8(UInt8(min(state.membershipRoster.count, 32)))
            for entry in state.membershipRoster {
                w.u32(entry.memberID)
                w.uuid16(entry.membershipID)
            }
        case .readyBool(let value):
            w.u8(value ? 1 : 0)
        case .bytes(let raw):
            w.u16(UInt16(min(raw.count, Int(UInt16.max))))
            w.raw(Array(raw.prefix(Int(UInt16.max))))
        }
    }

    static func decode(_ frame: [UInt8]) -> Result<IndEnvelope, IndEnvelopeDecodeError> {
        guard frame.count >= headerSize + trailerSize else { return .failure(.truncated) }
        guard Array(frame[0..<4]) == magic else { return .failure(.notRoomMagic) }
        let version = frame[4]
        guard version == 2 else { return .failure(.unsupportedVersion(version)) }
        let declared = Int(frame[8]) << 8 | Int(frame[9])
        guard declared <= maxBodySize else { return .failure(.payloadTooLarge(declared)) }
        let bodyEnd = headerSize + declared
        let total = bodyEnd + trailerSize
        guard frame.count >= total else { return .failure(.truncated) }
        guard frame.count == total else { return .failure(.trailingBytes) }
        let expectedCRC = UInt32(frame[bodyEnd]) << 24 | UInt32(frame[bodyEnd + 1]) << 16
            | UInt32(frame[bodyEnd + 2]) << 8 | UInt32(frame[bodyEnd + 3])
        guard CRC32C.checksum(Array(frame[0..<bodyEnd])) == expectedCRC else { return .failure(.checksumMismatch) }
        let flags = frame[6]
        guard frame[7] == 0, flags & ~0x01 == 0 else { return .failure(.reservedOrFlags) }
        guard let kind = IndMessageKind(rawValue: frame[5]) else { return .failure(.unknownKind(frame[5])) }

        do {
            var r = IndByteReader(bytes: Array(frame[headerSize..<bodyEnd]))
            let roomID = try r.u64()
            let senderID = try r.u32()
            let membershipID = try r.uuid16()
            guard membershipID.count == 32 else { throw IndEnvelopeDecodeError.malformedPayload("membership hex length") }
            let attachmentID = try r.u64()
            let messageID = try r.u64()
            let revision = try r.u64()
            let fingerprint = try r.u32()
            let capabilities = try r.u32()
            guard capabilities & ~IndCapability.knownMask == 0 else {
                return .failure(.unknownCapabilities(capabilities))
            }
            guard capabilities & IndCapability.requiredV2Mask == IndCapability.requiredV2Mask else {
                return .failure(.missingCapabilities(capabilities))
            }
            let matchRaw = try r.u32()
            let matchID: UInt32? = matchRaw == 0 ? nil : matchRaw
            let tag = try r.u8()
            let payload = try decodePayload(&r, tag: tag)
            guard r.remaining == 0 else { return .failure(.trailingBytes) }
            let key = IndMessageKey(roomID: roomID, senderID: senderID, membershipID: membershipID,
                                    attachmentID: attachmentID, messageID: messageID)
            return .success(IndEnvelope(version: version, kind: kind, key: key, revision: revision,
                                        stateFingerprint: fingerprint, matchID: matchID,
                                        capabilities: capabilities, unicastOnly: flags & 1 != 0, payload: payload))
        } catch let error as IndEnvelopeDecodeError {
            return .failure(error)
        } catch {
            return .failure(.malformedPayload("unexpected decode error"))
        }
    }

    private static func decodePayload(_ r: inout IndByteReader, tag: UInt8) throws -> IndPayload {
        switch tag {
        case 0:
            return .none
        case 1:
            let hbAttachment = try r.u64()
            let seq = try r.u64()
            let hasEcho = try r.u8()
            guard hasEcho == 0 || hasEcho == 1 else { throw IndEnvelopeDecodeError.malformedPayload("echo flag \(hasEcho)") }
            var echoA: UInt64?
            var echoS: UInt64?
            if hasEcho == 1 {
                echoA = try r.u64()
                echoS = try r.u64()
            }
            return .heartbeat(IndHeartbeat(attachmentID: hbAttachment, sequence: seq,
                                           echoAttachmentID: echoA, echoSequence: echoS))
        case 2:
            let incidentRoom = try r.u64()
            let origin = try r.u32()
            let membership = try r.uuid16()
            let seq = try r.u64()
            guard origin >= 1, seq >= 1 else { throw IndEnvelopeDecodeError.malformedPayload("incident origin/seq") }
            let incident = IndIncidentKey(roomID: incidentRoom, originMemberID: origin,
                                          originMembershipID: membership, incidentSequence: seq)
            return .incident(incident, incidentRoomID: incidentRoom)
        case 3:
            let rev = try r.u64()
            let fp = try r.u32()
            let midRaw = try r.u32()
            let mid: UInt32? = midRaw == 0 ? nil : midRaw
            let phaseBytes = try r.take(Int(try r.u16()))
            guard phaseBytes.count <= 32, let phase = String(bytes: phaseBytes, encoding: .utf8) else {
                throw IndEnvelopeDecodeError.malformedPayload("roomPhase utf8/length")
            }
            let assignmentCount = Int(try r.u8())
            guard assignmentCount <= 32 else { throw IndEnvelopeDecodeError.malformedPayload("assignment count") }
            var assignments: [IndStationAssignment] = []
            for _ in 0..<assignmentCount {
                let member = try r.u32()
                let stationRaw = try r.u8()
                let station: Int?
                if stationRaw == 0xFF {
                    station = nil
                } else if stationRaw <= 5 {
                    station = Int(stationRaw)
                } else {
                    throw IndEnvelopeDecodeError.malformedPayload("station \(stationRaw)")
                }
                assignments.append(IndStationAssignment(memberID: member, station: station))
            }
            let readyCount = Int(try r.u8())
            guard readyCount <= 32 else { throw IndEnvelopeDecodeError.malformedPayload("ready count") }
            var readyMembers: [UInt32] = []
            for _ in 0..<readyCount { readyMembers.append(try r.u32()) }
            let participantCount = Int(try r.u8())
            guard participantCount <= 32 else { throw IndEnvelopeDecodeError.malformedPayload("participant count") }
            var participants: [UInt32] = []
            for _ in 0..<participantCount { participants.append(try r.u32()) }
            let emergencyDisplay = try r.u8()
            guard emergencyDisplay <= 2 else { throw IndEnvelopeDecodeError.malformedPayload("emergency display") }
            let rosterCount = Int(try r.u8())
            guard rosterCount <= 32 else { throw IndEnvelopeDecodeError.malformedPayload("roster count") }
            var roster: [IndMembershipEntry] = []
            for _ in 0..<rosterCount {
                roster.append(IndMembershipEntry(memberID: try r.u32(), membershipID: try r.uuid16()))
            }
            let state = IndStatePayload(revision: rev, fingerprint: fp, matchID: mid, roomPhase: phase,
                                        assignments: assignments, readyMembers: readyMembers,
                                        participants: participants, emergencyDisplay: emergencyDisplay,
                                        membershipRoster: roster)
            return .state(state)
        case 4:
            let raw = try r.u8()
            guard raw == 0 || raw == 1 else { throw IndEnvelopeDecodeError.malformedPayload("ready bool \(raw)") }
            return .readyBool(raw == 1)
        case 5:
            let count = Int(try r.u16())
            guard count <= 1010 else { throw IndEnvelopeDecodeError.malformedPayload("bytes length \(count)") }
            return .bytes(try r.take(count))
        default:
            throw IndEnvelopeDecodeError.malformedPayload("payload tag \(tag)")
        }
    }

    static func encodeDiscoveryHello(version: UInt8, capabilities: UInt32, port: UInt16, roomCode: String) -> [UInt8] {
        var w = IndByteWriter()
        w.raw(Array("MSRD".utf8))
        w.u8(version)
        w.u32(capabilities)
        w.u16(port)
        let codeBytes = Array(roomCode.utf8)
        w.u8(UInt8(min(codeBytes.count, 255)))
        w.raw(Array(codeBytes.prefix(255)))
        var out = w.bytes
        let crc = CRC32C.checksum(out)
        out.append(UInt8((crc >> 24) & 0xFF))
        out.append(UInt8((crc >> 16) & 0xFF))
        out.append(UInt8((crc >> 8) & 0xFF))
        out.append(UInt8(crc & 0xFF))
        return out
    }

    static func decodeDiscoveryHello(_ bytes: [UInt8]) -> Result<(version: UInt8, capabilities: UInt32, port: UInt16, roomCode: String), IndEnvelopeDecodeError> {
        guard bytes.count >= 4 + 1 + 4 + 2 + 1 + 4 else { return .failure(.truncated) }
        guard Array(bytes[0..<4]) == Array("MSRD".utf8) else { return .failure(.notRoomMagic) }
        let version = bytes[4]
        guard version == 2 else { return .failure(.unsupportedVersion(version)) }
        guard bytes.count >= 9 else { return .failure(.truncated) }
        let bodyEnd = bytes.count - 4
        let expected = UInt32(bytes[bodyEnd]) << 24 | UInt32(bytes[bodyEnd + 1]) << 16
            | UInt32(bytes[bodyEnd + 2]) << 8 | UInt32(bytes[bodyEnd + 3])
        guard CRC32C.checksum(Array(bytes[0..<bodyEnd])) == expected else { return .failure(.checksumMismatch) }
        do {
            var r = IndByteReader(bytes: Array(bytes[5..<bodyEnd]))
            let caps = try r.u32()
            let port = try r.u16()
            let nameLen = Int(try r.u8())
            let nameBytes = try r.take(nameLen)
            guard r.remaining == 0, nameLen == 6, nameBytes.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let code = String(bytes: nameBytes, encoding: .utf8) else {
                return .failure(.malformedPayload("roomCode"))
            }
            guard caps & ~IndCapability.knownMask == 0 else { return .failure(.unknownCapabilities(caps)) }
            guard caps & IndCapability.requiredV2Mask == IndCapability.requiredV2Mask else { return .failure(.missingCapabilities(caps)) }
            return .success((version, caps, port, code))
        } catch {
            return .failure(.malformedPayload("discovery decode"))
        }
    }
}

func indBulkDigest(_ data: Data) -> String {
    var fnv: UInt64 = 0xcbf2_9ce4_8422_2325
    data.withUnsafeBytes { raw in
        if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
            for i in 0..<raw.count {
                fnv ^= UInt64(base[i])
                fnv = fnv &* 0x100_0000_01b3
            }
        }
    }
    return "\(indHexString(fnv, width: 16)):\(data.count)"
}
