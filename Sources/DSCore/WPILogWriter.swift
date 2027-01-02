import Foundation

// MARK: - WPILog（.wpilog）编码器/读取器——WPILib DataLog 格式（2027 版 VarInt 布局）
// 依据：allwpilib datalog 模块 DataLog.cpp/DataLog.hpp（2026-09-16 核查，读参考不复制）：
//   头部："WPILOG"(6B) + {0x00,0x01}(版本 1.0) + extraHeader 长度 u32 LE + extraHeader
//   记录：[headerLen u8]（= ((tsLen-1)<<4)|((payloadLen-1)<<2)|(entryLen-1)）
//         + entry 变长 LE + payloadSize 变长 LE + timestamp 变长 LE（微秒）+ payload
//   控制记录（entry 字段=0）：payload[0]=0 START（[id u32LE][name][type][metadata]，三段
//         u32 LE 前缀字符串）；payload[0]=1 FINISH（[id u32LE]）；2 = SET_METADATA
//   数据记录：entry≥1；double=8B LE、boolean=1B、string=u32 LE 前缀、int64=8B LE

public enum WPILogFormat {
    public static let magic = "WPILOG"

    /// 定长「变长整数」：小端字节序，字节数由外部控制字节记录（非 LEB128）
    public static func fixedVarInt(_ value: UInt64, length: Int) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        for _ in 0..<max(length, 1) {
            out.append(UInt8(v & 0xFF))
            v >>= 8
        }
        return out
    }

    public static func varintLength(_ value: UInt64) -> Int {
        var v = value
        var len = 1
        while v >= 256 { v >>= 8; len += 1 }
        return len
    }

    public static func recordHeader(entry: UInt32, timestampMs: Int64, payloadSize: Int) -> [UInt8] {
        recordHeader(entry: entry, timestampUs: microseconds(fromMilliseconds: timestampMs), payloadSize: payloadSize)
    }

    public static func recordHeader(entry: UInt32, timestampUs: Int64, payloadSize: Int) -> [UInt8] {
        let entryLen = varintLength(UInt64(entry))
        let payloadLen = varintLength(UInt64(payloadSize))
        let tsLen = varintLength(UInt64(max(0, timestampUs)))
        var out: [UInt8] = [UInt8(((tsLen - 1) << 4) | ((payloadLen - 1) << 2) | (entryLen - 1))]
        out += fixedVarInt(UInt64(entry), length: entryLen)
        out += fixedVarInt(UInt64(payloadSize), length: payloadLen)
        out += fixedVarInt(UInt64(max(0, timestampUs)), length: tsLen)
        return out
    }

    static func microseconds(fromMilliseconds timestampMs: Int64) -> Int64 {
        let converted = timestampMs.multipliedReportingOverflow(by: 1_000)
        if !converted.overflow { return converted.partialValue }
        return timestampMs >= 0 ? Int64.max : Int64.min
    }

    public static func lengthPrefixedString(_ s: String) -> [UInt8] {
        let utf8 = Array(s.utf8.prefix(Int(UInt32.max)))
        var out: [UInt8] = []
        var len = UInt32(utf8.count).littleEndian
        for _ in 0..<4 { out.append(UInt8(len & 0xFF)); len >>= 8 }
        out += utf8
        return out
    }
}

// MARK: 写入器

public final class WPILogWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var closed = false
    private var nextEntryID: UInt32 = 1
    private let timestampUsProvider: () -> Int64

    public convenience init(fileURL: URL, extraHeader: Data = Data()) throws {
        try self.init(fileURL: fileURL, extraHeader: extraHeader, timestampUsProvider: {
            Int64(Date().timeIntervalSince1970 * 1_000_000)
        })
    }

    public convenience init(fileURL: URL, extraHeader: Data = Data(),
                            timestampProvider: @escaping () -> Int64) throws {
        try self.init(fileURL: fileURL, extraHeader: extraHeader, timestampUsProvider: {
            WPILogFormat.microseconds(fromMilliseconds: timestampProvider())
        })
    }

    public init(fileURL: URL, extraHeader: Data = Data(),
                timestampUsProvider: @escaping () -> Int64) throws {
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: fileURL) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: fileURL.path])
        }
        var header: [UInt8] = Array(WPILogFormat.magic.utf8)
        header += [0x00, 0x01] // 版本 1.0
        var size = UInt32(extraHeader.count).littleEndian
        for _ in 0..<4 { header.append(UInt8(size & 0xFF)); size >>= 8 }
        header += extraHeader
        try? handle.write(contentsOf: Data(header))
        self.handle = handle
        self.timestampUsProvider = timestampUsProvider
    }

    private func write(recordEntry: UInt32, payload: [UInt8], timestampUs: Int64? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        let ts = timestampUs ?? timestampUsProvider()
        var data = Data(WPILogFormat.recordHeader(entry: recordEntry, timestampUs: ts, payloadSize: payload.count))
        data.append(Data(payload))
        try? handle.write(contentsOf: data)
    }

    /// 注册并发出 START 记录，返回 entry id（从 1 起，0 保留给控制记录）
    @discardableResult
    public func startEntry(name: String, type: String, metadata: String = "") -> UInt32 {
        lock.lock()
        let id = nextEntryID
        nextEntryID += 1
        lock.unlock()

        var payload: [UInt8] = [0x00] // CONTROL_START
        var idLE = id.littleEndian
        for _ in 0..<4 { payload.append(UInt8(idLE & 0xFF)); idLE >>= 8 }
        payload += WPILogFormat.lengthPrefixedString(name)
        payload += WPILogFormat.lengthPrefixedString(type)
        payload += WPILogFormat.lengthPrefixedString(metadata)
        write(recordEntry: 0, payload: payload)
        return id
    }

    public func finishEntry(_ id: UInt32) {
        var payload: [UInt8] = [0x01] // CONTROL_FINISH
        var idLE = id.littleEndian
        for _ in 0..<4 { payload.append(UInt8(idLE & 0xFF)); idLE >>= 8 }
        write(recordEntry: 0, payload: payload)
    }

    public func appendDouble(_ id: UInt32, _ value: Double, timestampUs: Int64? = nil) {
        var bits = value.bitPattern.littleEndian
        var payload: [UInt8] = []
        for _ in 0..<8 { payload.append(UInt8(bits & 0xFF)); bits >>= 8 }
        write(recordEntry: id, payload: payload, timestampUs: timestampUs)
    }

    public func appendBoolean(_ id: UInt32, _ value: Bool, timestampUs: Int64? = nil) {
        write(recordEntry: id, payload: [value ? 1 : 0], timestampUs: timestampUs)
    }

    public func appendString(_ id: UInt32, _ value: String, timestampUs: Int64? = nil) {
        write(recordEntry: id, payload: WPILogFormat.lengthPrefixedString(value), timestampUs: timestampUs)
    }

    public func appendInt64(_ id: UInt32, _ value: Int64, timestampUs: Int64? = nil) {
        var bits = UInt64(bitPattern: value).littleEndian
        var payload: [UInt8] = []
        for _ in 0..<8 { payload.append(UInt8(bits & 0xFF)); bits >>= 8 }
        write(recordEntry: id, payload: payload, timestampUs: timestampUs)
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? handle.close()
    }

    deinit { close() }
}

// MARK: 读取器（回归验证 + 用户检查）

public struct WPILogRecord: Sendable, Equatable {
    public var timestampMs: Int64
    public var timestampUs: Int64
    public var entry: UInt32
    public var payload: Data
}

public enum WPILogTimestampEncoding: Sendable, Equatable {
    case microseconds
    case legacyMilliseconds
}

public struct WPILogEntryInfo: Sendable, Equatable {
    public var id: UInt32
    public var name: String
    public var type: String
    public var metadata: String
}

public enum WPILogDecodeError: Error, Equatable {
    case badMagic
    case truncated
    case timestampOutOfRange
}

public struct WPILogFile {
    public var extraHeader: Data
    public var records: [WPILogRecord]
    public var entries: [WPILogEntryInfo] // START 记录解码结果
    public var timestampEncoding: WPILogTimestampEncoding

    public init(data: Data, timestampEncoding: WPILogTimestampEncoding = .microseconds) throws {
        self.timestampEncoding = timestampEncoding
        var r = ByteReader(data)
        guard let magicBytes = r.bytes(6), String(decoding: magicBytes, as: UTF8.self) == WPILogFormat.magic else {
            throw WPILogDecodeError.badMagic
        }
        guard r.bytes(2) != nil, let extraSize = r.u32le(),
              let extraBytes = r.bytes(Int(extraSize)) else {
            throw WPILogDecodeError.truncated
        }
        extraHeader = Data(extraBytes)

        records = []
        entries = []
        while r.remaining > 0 {
            guard let headerLenByte = r.u8() else { throw WPILogDecodeError.truncated }
            let entryLen = Int(headerLenByte & 0x03) + 1          // bits 0-1 (1–4B)
            let payloadLen = Int((headerLenByte >> 2) & 0x03) + 1 // bits 2-3 (1–4B)
            let tsLen = Int((headerLenByte >> 4) & 0x07) + 1      // bits 4-6 (1–8B; bit 7 保留)
            guard let entryBytes = r.bytes(entryLen), let payloadBytes = r.bytes(payloadLen),
                  let tsBytes = r.bytes(tsLen) else { throw WPILogDecodeError.truncated }
            var e: UInt32 = 0
            for (i, b) in entryBytes.enumerated() { e |= UInt32(b) << (8 * i) }
            var size: UInt32 = 0
            for (i, b) in payloadBytes.enumerated() { size |= UInt32(b) << (8 * i) }
            var tsRaw: UInt64 = 0
            for (i, b) in tsBytes.enumerated() { tsRaw |= UInt64(b) << UInt64(8 * i) }
            let ts = Int64(bitPattern: tsRaw)
            guard let payload = r.bytes(Int(size)) else { throw WPILogDecodeError.truncated }

            let timestampMs: Int64
            let timestampUs: Int64
            switch timestampEncoding {
            case .microseconds:
                timestampMs = ts / 1_000
                timestampUs = ts
            case .legacyMilliseconds:
                timestampMs = ts
                timestampUs = WPILogFormat.microseconds(fromMilliseconds: ts)
            }
            records.append(WPILogRecord(timestampMs: timestampMs, timestampUs: timestampUs,
                                        entry: e, payload: Data(payload)))

            if e == 0, payload.count >= 5 {
                let control = payload[0]
                var pr = ByteReader(Data(payload[1...]))
                if control == 0, let id = pr.u32le(), let name = pr.string32le(),
                   let type = pr.string32le(), let metadata = pr.string32le() {
                    entries.append(WPILogEntryInfo(id: id, name: name, type: type, metadata: metadata))
                }
            }
        }
    }

    /// 把明确由旧版本项目写出的毫秒数据迁移成标准微秒；返回新数据，不修改原文件。
    public static func migratingLegacyMillisecondsToMicroseconds(data: Data) throws -> Data {
        let legacy = try WPILogFile(data: data, timestampEncoding: .legacyMilliseconds)
        let headerSize = 12 + legacy.extraHeader.count
        guard headerSize <= data.count else { throw WPILogDecodeError.truncated }
        var migrated = Data(data.prefix(headerSize))
        for record in legacy.records {
            guard record.timestampMs >= 0 else { throw WPILogDecodeError.timestampOutOfRange }
            let timestamp = record.timestampMs.multipliedReportingOverflow(by: 1_000)
            guard !timestamp.overflow else { throw WPILogDecodeError.timestampOutOfRange }
            migrated.append(contentsOf: WPILogFormat.recordHeader(entry: record.entry, timestampUs: timestamp.partialValue,
                                                                  payloadSize: record.payload.count))
            migrated.append(record.payload)
        }
        return migrated
    }

    public init(fileURL: URL, timestampEncoding: WPILogTimestampEncoding = .microseconds) throws {
        try self.init(data: try Data(contentsOf: fileURL), timestampEncoding: timestampEncoding)
    }
}

extension ByteReader {
    mutating func u32le() -> UInt32? {
        guard let a = u8(), let b = u8(), let c = u8(), let d = u8() else { return nil }
        return UInt32(a) | UInt32(b) << 8 | UInt32(c) << 16 | UInt32(d) << 24
    }
    mutating func string32le() -> String? {
        guard let n = u32le(), let raw = bytes(Int(n)) else { return nil }
        return String(decoding: raw, as: UTF8.self)
    }
}
