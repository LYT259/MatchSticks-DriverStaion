import Foundation

public enum MatchRoomEntryVersion: UInt8, Hashable, Sendable {
    case v1 = 1
    case v2 = 2
}

public struct MatchRoomEntryFrameStream: Sendable {
    public enum Step: Sendable, Hashable {
        case frame(Data, version: MatchRoomEntryVersion)
        case violated(MatchRoomFrameStream.Violation)
    }

    public private(set) var lockedVersion: MatchRoomEntryVersion?
    private var buffer: [UInt8] = []
    private var poisoned = false

    public var bytesBuffered: Int { buffer.count }
    public var isMidFrame: Bool { !buffer.isEmpty }

    public init(lockedTo version: MatchRoomEntryVersion? = nil) {
        lockedVersion = version
    }

    public mutating func feed(_ bytes: [UInt8]) -> [Step] {
        var steps: [Step] = []
        guard !poisoned, !bytes.isEmpty else { return steps }
        var index = 0
        while index < bytes.count {
            let headerNeeded = MatchRoomProtocol.headerSize - buffer.count
            if headerNeeded > 0 {
                let take = min(headerNeeded, bytes.count - index)
                buffer.append(contentsOf: bytes[index ..< index + take])
                index += take
                if let violation = validateHeader() {
                    poisoned = true
                    buffer.removeAll()
                    steps.append(.violated(violation))
                    break
                }
                if buffer.count < MatchRoomProtocol.headerSize { break }
            }
            let declared = Int(buffer[8]) << 8 | Int(buffer[9])
            let total = MatchRoomProtocol.headerSize + declared + MatchRoomProtocol.trailerSize
            let bodyNeeded = total - buffer.count
            if bodyNeeded > 0 {
                let take = min(bodyNeeded, bytes.count - index)
                buffer.append(contentsOf: bytes[index ..< index + take])
                index += take
                if buffer.count < total { break }
            }
            guard let lockedVersion else { continue }
            steps.append(.frame(Data(buffer), version: lockedVersion))
            buffer.removeAll()
        }
        return steps
    }

    private mutating func validateHeader() -> MatchRoomFrameStream.Violation? {
        let magic = MatchRoomProtocol.magic
        for offset in 0 ..< min(buffer.count, magic.count) where buffer[offset] != magic[offset] {
            return .notARoomFrame(byte: offset)
        }
        if buffer.count > magic.count {
            let raw = buffer[magic.count]
            guard let detected = MatchRoomEntryVersion(rawValue: raw) else { return .unsupportedVersion(raw) }
            if let lockedVersion, lockedVersion != detected { return .unsupportedVersion(raw) }
            lockedVersion = detected
        }
        if buffer.count >= MatchRoomProtocol.headerSize {
            let declared = Int(buffer[8]) << 8 | Int(buffer[9])
            if declared > MatchRoomProtocol.maxPayloadSize { return .oversized(declaredPayload: declared) }
        }
        return nil
    }
}
