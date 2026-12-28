import Foundation

// MARK: - BLE 传输层内部流控分片重组器 BT-SAR（ADR-0030 §4）
//
// 保持 ADR-0017 MSRM v1 帧格式零改动。BLE GATT 单属性硬上限 512 字节、常见 Notify 载荷 244 字节、
// 退化最小 ATT MTU 23 字节（载荷 20 字节），而满员快照 547B、.finished 态 .joined 563B、协议上限 1024B。
// 本文件只在传输层内部包裹 4 字节 BT-SAR 头，完整重组后交给对应版本的严格房间解码器：
//   [0] flags   : bit0 = START (0x01), bit1 = END (0x02), bit2..7 必须为 0
//   [1] msgSeq  : 发送方按每条独立对端链路单调递增（0..255 回绕）
//   [2] fragIdx : 当前片序号（0 起，必须小于 total）
//   [3] total   : 总片数（1..64）
//   [4..] chunk : MSRM 帧切片（每片载荷不超过 writePayloadLimit - 4）
//
// 安全边界：纯内存、仅 import Foundation、零平台依赖、遇到任何异常立即 fail-closed 并标记流已损坏。

public enum MatchRoomBluetoothSAR {
    public static let headerSize = 4
    public static let maxFragments = 64
    public static let startFlag: UInt8 = 0x01
    public static let endFlag: UInt8 = 0x02
    public static let reservedFlagsMask: UInt8 = 0xFC
    public static let defaultReassemblyTimeout: TimeInterval = 5
}

/// BLE GATT 单次写入 / Notify 的有效载荷上限。
/// - 最小退化 ATT MTU 23B：ATT 载荷 20B（净分片数据 16B，1024B 上限正好 64 片）
/// - 典型 DLE 载荷 244B（对应 ATT MTU 247B，净分片数据 240B）
/// - 最大安全写载荷 512B（对应 ATT MTU 517B，净分片数据 508B）
public struct MatchRoomBluetoothMTU: Sendable, Hashable, CustomStringConvertible {
    public static let minAttMTU = 23
    public static let minWritePayload = 20
    public static let maxSafeWritePayload = 512

    public let writePayloadLimit: Int

    public var maxChunkBytes: Int { writePayloadLimit - MatchRoomBluetoothSAR.headerSize }

    public var description: String { "payload=\(writePayloadLimit)B(chunk=\(maxChunkBytes)B)" }

    /// 最小退化 ATT MTU 23B（有效载荷 20B，净数据 16B/片，1024B 需 64 片）。
    public static let minimumDegraded = MatchRoomBluetoothMTU(verifiedPayload: minWritePayload)
    /// 典型 DLE 有效载荷 244B（净数据 240B/片）。
    public static let typicalDLE = MatchRoomBluetoothMTU(verifiedPayload: 244)
    /// 最大安全写有效载荷 512B（净数据 508B/片）。
    public static let maxSafeWrite = MatchRoomBluetoothMTU(verifiedPayload: maxSafeWritePayload)

    private init(verifiedPayload: Int) {
        self.writePayloadLimit = verifiedPayload
    }

    /// 由协商的 ATT MTU（至少 23B）构造；超过 517B 时按 GATT 属性硬上限 512B 截断。
    public init?(attMTU: Int) {
        guard attMTU >= Self.minAttMTU else { return nil }
        let payload = min(attMTU - 3, Self.maxSafeWritePayload)
        guard (Self.minWritePayload...Self.maxSafeWritePayload).contains(payload) else { return nil }
        self.writePayloadLimit = payload
    }

    /// 由单次 GATT 写 / Notify 载荷上限（20...512B）构造。
    public init?(writePayloadLimit: Int) {
        guard (Self.minWritePayload...Self.maxSafeWritePayload).contains(writePayloadLimit) else { return nil }
        self.writePayloadLimit = writePayloadLimit
    }
}

public enum MatchRoomBluetoothSARError: Error, Sendable, Hashable, CustomStringConvertible {
    case emptyFrame
    case frameTooLarge(Int)
    case tooManyFragments(Int)
    case truncatedFragment
    case reservedBitsSet(UInt8)
    case invalidTotal(UInt8)
    case invalidFragmentIndex(index: UInt8, total: UInt8)
    case invalidFlags(expectedStart: Bool, expectedEnd: Bool, actual: UInt8)
    case unexpectedFragmentOrder(expected: UInt8, actual: UInt8)
    case sequenceMismatch(expected: UInt8, actual: UInt8)
    case notARoomFrame(byte: Int)
    case unsupportedVersion(UInt8)
    case oversizedDeclaredPayload(Int)
    case reassemblyLimitExceeded(Int)
    case declaredLengthMismatch(expected: Int, actual: Int)
    case reassemblyTimedOut
    case streamPoisoned

    public var description: String {
        switch self {
        case .emptyFrame: return "empty frame"
        case .frameTooLarge(let size): return "frame too large (\(size) bytes)"
        case .tooManyFragments(let count): return "fragment count \(count) exceeds limit \(MatchRoomBluetoothSAR.maxFragments)"
        case .truncatedFragment: return "truncated BT-SAR fragment"
        case .reservedBitsSet(let flags): return "BT-SAR reserved flags set (0x\(String(flags, radix: 16)))"
        case .invalidTotal(let total): return "invalid BT-SAR total fragments \(total)"
        case .invalidFragmentIndex(let index, let total): return "invalid BT-SAR fragment index \(index) for total \(total)"
        case .invalidFlags(let start, let end, let actual):
            return "invalid BT-SAR flags 0x\(String(actual, radix: 16)) (expected start=\(start), end=\(end))"
        case .unexpectedFragmentOrder(let expected, let actual):
            return "unexpected BT-SAR fragment index \(actual) (expected \(expected))"
        case .sequenceMismatch(let expected, let actual):
            return "BT-SAR sequence mismatch \(actual) (expected \(expected))"
        case .notARoomFrame(let byte): return "BT-SAR payload byte \(byte) is not MSRM magic"
        case .unsupportedVersion(let version): return "BT-SAR payload unsupported protocol version \(version)"
        case .oversizedDeclaredPayload(let declared): return "BT-SAR declared payload \(declared) exceeds limit"
        case .reassemblyLimitExceeded(let total): return "BT-SAR reassembly buffer \(total) exceeds limit"
        case .declaredLengthMismatch(let expected, let actual):
            return "BT-SAR completed length \(actual) does not match declared frame size \(expected)"
        case .reassemblyTimedOut: return "BT-SAR half-frame reassembly timed out"
        case .streamPoisoned: return "BT-SAR reassembler already poisoned"
        }
    }
}

/// 按独立对端链路维护 `msgSeq` 的分片器。每条 BLE 连接必须各自持有一个实例，
/// 避免给某个对端发送单播帧时导致其他对端的 `msgSeq` 发生跳变。
public struct MatchRoomBluetoothFragmenter: Sendable {
    public private(set) var nextSequence: UInt8

    public init(initialSequence: UInt8 = 0) {
        self.nextSequence = initialSequence
    }

    public mutating func fragment(_ frame: Data, mtu: MatchRoomBluetoothMTU) -> Result<[Data], MatchRoomBluetoothSARError> {
        guard !frame.isEmpty else { return .failure(.emptyFrame) }
        guard frame.count <= MatchRoomProtocol.maxFrameSize else { return .failure(.frameTooLarge(frame.count)) }
        let chunkLimit = mtu.maxChunkBytes
        let total = (frame.count + chunkLimit - 1) / chunkLimit
        guard total >= 1, total <= MatchRoomBluetoothSAR.maxFragments else {
            return .failure(.tooManyFragments(total))
        }

        let bytes = [UInt8](frame)
        let seq = nextSequence
        nextSequence &+= 1

        var fragments: [Data] = []
        fragments.reserveCapacity(total)
        for index in 0..<total {
            let start = index * chunkLimit
            let end = min(start + chunkLimit, bytes.count)
            var flags: UInt8 = 0
            if index == 0 { flags |= MatchRoomBluetoothSAR.startFlag }
            if index == total - 1 { flags |= MatchRoomBluetoothSAR.endFlag }
            var packet = Data(capacity: MatchRoomBluetoothSAR.headerSize + (end - start))
            packet.append(flags)
            packet.append(seq)
            packet.append(UInt8(index))
            packet.append(UInt8(total))
            packet.append(contentsOf: bytes[start..<end])
            fragments.append(packet)
        }
        return .success(fragments)
    }
}

/// 严格 fail-closed 的分片重组器。
/// 任何格式错误、顺序错误、序号跳变、超长、首片魔数 / 版本 / 声明长度违规或半帧超时
/// 都会立即丢弃半帧并置为 poisoned 状态，通知调用方按链路损坏处理。
public struct MatchRoomBluetoothReassembler: Sendable {
    public enum Step: Sendable, Hashable {
        case incomplete
        case frame(Data)
    }

    public let timeout: TimeInterval
    public let expectedVersion: UInt8

    private var activeSequence: UInt8?
    private var lastCompletedSequence: UInt8?
    private var expectedIndex: UInt8 = 0
    private var expectedTotal: UInt8 = 0
    private var startedAt: TimeInterval?
    private var expectedFrameLength: Int?
    private var buffer: [UInt8] = []
    private var poisoned = false

    public var isMidFrame: Bool { activeSequence != nil }
    public var bytesBuffered: Int { buffer.count }
    public var isPoisoned: Bool { poisoned }

    public init(timeout: TimeInterval = MatchRoomBluetoothSAR.defaultReassemblyTimeout,
                expectedInitialSequence: UInt8? = nil,
                expectedVersion: UInt8 = MatchRoomProtocol.version) {
        precondition(timeout.isFinite && timeout > 0
                     && (expectedVersion == MatchRoomProtocol.version
                         || expectedVersion == MatchRoomMultilinkProtocol.version),
                     "BT-SAR 重组超时与版本必须有效")
        self.timeout = timeout
        self.expectedVersion = expectedVersion
        if let initial = expectedInitialSequence {
            self.lastCompletedSequence = initial &- 1
        }
    }

    /// 检查半帧是否已超期。若超期则立即丢弃半帧并标记链路损坏。
    public mutating func checkTimeout(at now: TimeInterval) -> MatchRoomBluetoothSARError? {
        guard !poisoned, let started = startedAt, now.isFinite, now - started >= timeout else { return nil }
        _ = poison(.reassemblyTimedOut)
        return .reassemblyTimedOut
    }

    /// 喂入单个 BT-SAR 分片。返回 `.incomplete` 或完整重组后的 MSRM 帧；出错即永久 fail-closed。
    public mutating func receive(_ fragment: Data, at now: TimeInterval) -> Result<Step, MatchRoomBluetoothSARError> {
        guard !poisoned else { return .failure(.streamPoisoned) }
        if let started = startedAt, now.isFinite, now - started >= timeout {
            return poison(.reassemblyTimedOut)
        }
        guard fragment.count > MatchRoomBluetoothSAR.headerSize else {
            return poison(.truncatedFragment)
        }

        let headerBytes = [UInt8](fragment.prefix(MatchRoomBluetoothSAR.headerSize))
        let flags = headerBytes[0]
        let seq = headerBytes[1]
        let fragIdx = headerBytes[2]
        let total = headerBytes[3]

        guard (flags & MatchRoomBluetoothSAR.reservedFlagsMask) == 0 else {
            return poison(.reservedBitsSet(flags))
        }
        guard total >= 1, Int(total) <= MatchRoomBluetoothSAR.maxFragments else {
            return poison(.invalidTotal(total))
        }
        guard fragIdx < total else {
            return poison(.invalidFragmentIndex(index: fragIdx, total: total))
        }

        let wantStart = fragIdx == 0
        let wantEnd = fragIdx == total - 1
        let hasStart = (flags & MatchRoomBluetoothSAR.startFlag) != 0
        let hasEnd = (flags & MatchRoomBluetoothSAR.endFlag) != 0
        guard hasStart == wantStart, hasEnd == wantEnd else {
            return poison(.invalidFlags(expectedStart: wantStart, expectedEnd: wantEnd, actual: flags))
        }

        if let active = activeSequence {
            guard seq == active else {
                return poison(.sequenceMismatch(expected: active, actual: seq))
            }
            guard total == expectedTotal else {
                return poison(.invalidTotal(total))
            }
            guard fragIdx == expectedIndex else {
                return poison(.unexpectedFragmentOrder(expected: expectedIndex, actual: fragIdx))
            }
        } else {
            guard fragIdx == 0 else {
                return poison(.unexpectedFragmentOrder(expected: 0, actual: fragIdx))
            }
            if let previous = lastCompletedSequence {
                let expectedSeq = previous &+ 1
                guard seq == expectedSeq else {
                    return poison(.sequenceMismatch(expected: expectedSeq, actual: seq))
                }
            }
            activeSequence = seq
            expectedIndex = 0
            expectedTotal = total
            startedAt = now.isFinite ? now : 0
            expectedFrameLength = nil
            buffer.removeAll(keepingCapacity: true)
        }

        let chunkCount = fragment.count - MatchRoomBluetoothSAR.headerSize
        let nextCount = buffer.count + chunkCount
        guard nextCount <= MatchRoomProtocol.maxFrameSize else {
            return poison(.reassemblyLimitExceeded(nextCount))
        }
        buffer.append(contentsOf: fragment.dropFirst(MatchRoomBluetoothSAR.headerSize))

        if let headerError = inspectRoomHeader() {
            return poison(headerError)
        }
        if let expectedLen = expectedFrameLength, buffer.count > expectedLen {
            return poison(.reassemblyLimitExceeded(buffer.count))
        }

        if wantEnd {
            let minimumFrame = MatchRoomProtocol.headerSize + MatchRoomProtocol.trailerSize
            guard let expectedLen = expectedFrameLength else {
                return poison(.declaredLengthMismatch(expected: minimumFrame, actual: buffer.count))
            }
            guard buffer.count == expectedLen else {
                return poison(.declaredLengthMismatch(expected: expectedLen, actual: buffer.count))
            }
            let frame = Data(buffer)
            buffer.removeAll(keepingCapacity: true)
            activeSequence = nil
            startedAt = nil
            expectedFrameLength = nil
            expectedIndex = 0
            expectedTotal = 0
            lastCompletedSequence = seq
            return .success(.frame(frame))
        }

        expectedIndex &+= 1
        return .success(.incomplete)
    }

    private mutating func inspectRoomHeader() -> MatchRoomBluetoothSARError? {
        if expectedFrameLength != nil { return nil }
        let magic = MatchRoomProtocol.magic
        for offset in 0..<min(buffer.count, magic.count) where buffer[offset] != magic[offset] {
            return .notARoomFrame(byte: offset)
        }
        if buffer.count > magic.count, buffer[magic.count] != expectedVersion {
            return .unsupportedVersion(buffer[magic.count])
        }
        if buffer.count >= MatchRoomProtocol.headerSize {
            let declared = Int(buffer[8]) << 8 | Int(buffer[9])
            guard declared <= MatchRoomProtocol.maxPayloadSize else {
                return .oversizedDeclaredPayload(declared)
            }
            expectedFrameLength = MatchRoomProtocol.headerSize + declared + MatchRoomProtocol.trailerSize
        }
        return nil
    }

    private mutating func poison(_ error: MatchRoomBluetoothSARError) -> Result<Step, MatchRoomBluetoothSARError> {
        poisoned = true
        activeSequence = nil
        startedAt = nil
        expectedFrameLength = nil
        expectedIndex = 0
        expectedTotal = 0
        buffer.removeAll()
        return .failure(error)
    }
}
