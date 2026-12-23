import Foundation

// MARK: - 日志导出（AI CLI Phase 1，ADR-0022）
//
// `logs export <path>` 的实现，宿主与无宿主的 CLI 共用：只读；只认日志目录里面的普通文件，
// 解析完符号链接之后仍然要在目录内；三种格式各出一个结构化摘要。
//
// 文件损坏时回明确的错误码（CORRUPT_FILE），已经读出来的部分附在错误里，任何情况下都不崩溃。
// 这里的扫描器全部自己写、逐字节核对边界，不复用 DSLogFile / WPILogFile 的读取器。
// 那两个读取器是为读回自己写出的文件准备的：WPILogFile 遇到不完整就整份报错，不返回已经读出的部分，
// 其余的损坏察觉不到；DSLogFile 对损坏内容不报错，末尾不足一条的条目直接丢掉。

public enum AILogExport {
    public struct Outcome: Error {
        public let json: AIJSON
        /// 非 nil 表示这是一个结构化错误
        public let errorCode: AIErrorCode?
        public let reason: String
        public var ok: Bool { errorCode == nil }

        /// 失败时随错误码一起给调用方的附加数据（文件信息、已经读出来的那部分、上限等），不含 ok 与 error 本身。
        public var detail: AIJSON {
            guard case .object(let fields) = json else { return [:] }
            return .object(fields.filter { $0.key != "ok" && $0.key != "error" })
        }
    }

    public static let maximumFileBytes: Int = 512 * 1024 * 1024
    public static let maximumEntries = 4096
    public static let maximumListedFiles = 500
    public static let formats: [String] = ["dslog", "wpilog", "dsrec"]

    /// 无宿主时 CLI 自己能读的日志目录：按应用选目录的同一顺序，取第一个已经存在的。不创建、不迁移。
    public static func defaultLogRoot(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        firstLogRoot(under: AppSupportDirectory.applicationSupportBaseURL(fileManager: fileManager, environment: environment))
    }

    /// 同上，环境变量经读取函数取（CLI 的测试可以注入）。
    public static func defaultLogRoot(
        fileManager: FileManager = .default,
        environment read: (String) -> String?
    ) -> URL? {
        if let override = read(AppSupportDirectory.overrideEnvironmentKey), !override.isEmpty {
            return firstLogRoot(under: URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true))
        }
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
        return firstLogRoot(under: base)
    }

    private static func firstLogRoot(under base: URL) -> URL? {
        let names = [AppSupportDirectory.name, AppSupportDirectory.interimName,
                     AppSupportDirectory.dsName, AppSupportDirectory.legacyName]
        for name in names {
            let logs = base.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
            if AISafePath.isDirectory(logs) { return AISafePath.canonicalURL(logs) }
        }
        return nil
    }

    /// 日志目录里的文件清单（不递归，不看符号链接）。
    public static func listing(in root: URL) -> AIJSON {
        let canonicalRoot = AISafePath.canonicalURL(root)
        guard AISafePath.isDirectory(canonicalRoot),
              let names = try? FileManager.default.contentsOfDirectory(atPath: canonicalRoot.path) else {
            return ["directory": .string(canonicalRoot.path), "files": [], "readable": false, "untrusted": true]
        }
        var files: [AIJSON] = []
        for name in names.sorted().prefix(maximumListedFiles) {
            let url = canonicalRoot.appendingPathComponent(name)
            if AISafePath.isRegularFile(url) { files.append(fileReport(url)) }
        }
        return ["directory": .string(canonicalRoot.path), "files": .array(files), "readable": true, "untrusted": true]
    }

    /// 把调用方给的路径解析成日志目录里的一个普通文件。
    /// 不许带 `..`；绝对路径与相对路径都行，但解析完符号链接之后必须仍在目录内。
    public static func resolve(path: String, within root: URL) -> Result<URL, Outcome> {
        guard !path.isEmpty, path.utf8.count <= 4096, !path.utf8.contains(0) else {
            return .failure(failure(.invalidArgument, "invalid_path", file: nil))
        }
        guard !pathComponents(path).contains("..") else {
            return .failure(failure(.invalidArgument, "path_traversal", file: nil))
        }
        let canonicalRoot = AISafePath.canonicalURL(root)
        let candidate = isAbsolutePath(path) ? URL(fileURLWithPath: path) : canonicalRoot.appendingPathComponent(path)
        let canonical = AISafePath.canonicalURL(candidate)
        guard AISafePath.contained(canonical, within: canonicalRoot) else {
            return .failure(failure(.invalidArgument, "path_outside_log_directory", file: nil))
        }
        guard AISafePath.isRegularFile(canonical) else {
            return .failure(failure(.notFound, "no_such_log_file", file: nil))
        }
        guard let size = fileSize(canonical), size <= Int64(maximumFileBytes) else {
            return .failure(failure(.exceededLimit, "file_too_large", file: fileReport(canonical),
                                    extra: ["maximumBytes": .int(Int64(maximumFileBytes))]))
        }
        return .success(canonical)
    }

    /// 读一个日志文件并出结构化摘要。从不抛错：所有失败都是带错误码的 Outcome。
    public static func export(path: String, within root: URL) -> Outcome {
        let url: URL
        switch resolve(path: path, within: root) {
        case .success(let resolved): url = resolved
        case .failure(let outcome): return outcome
        }
        let file = fileReport(url)
        let format = url.pathExtension.lowercased()
        guard formats.contains(format) else {
            return failure(.invalidArgument, "unsupported_extension", file: file,
                           extra: ["supported": .array(formats.map(AIJSON.string))])
        }
        guard let data = try? Data(contentsOf: url) else {
            return failure(.ioError, "cannot_read_file", file: file)
        }
        let scanned: (summary: AIJSON, defect: String?) = data.withUnsafeBytes { raw -> (AIJSON, String?) in
            switch format {
            case "dslog": return summarizeDSLog(raw)
            case "wpilog": return summarizeWPILog(raw)
            default: return summarizeDSRec(raw)
            }
        }
        if let defect = scanned.defect {
            return failure(.corruptFile, defect, file: file, partial: scanned.summary)
        }
        return Outcome(
            json: ["format": .string(format), "file": file, "summary": scanned.summary, "untrusted": true],
            errorCode: nil, reason: "ok")
    }

    // MARK: 内部

    /// 以 / 开头（Windows 上还可以是反斜杠或盘符）的才算绝对路径，其余都按日志目录里的相对路径解释。
    private static func isAbsolutePath(_ path: String) -> Bool {
        #if os(Windows)
        guard let first = path.utf8.first else { return false }
        let second = path.utf8.dropFirst().first
        return first == UInt8(ascii: "/") || first == UInt8(ascii: "\\") || (second == UInt8(ascii: ":") && first != UInt8(ascii: ":"))
        #else
        return path.hasPrefix("/")
        #endif
    }

    private static func pathComponents(_ path: String) -> [String] {
        #if os(Windows)
        return path.components(separatedBy: CharacterSet(charactersIn: "/\\"))
        #else
        return path.components(separatedBy: "/")
        #endif
    }

    private static func fileSize(_ url: URL) -> Int64? {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size]
        if let number = size as? NSNumber { return number.int64Value }
        if let integer = size as? Int { return Int64(integer) }
        return nil
    }

    private static func fileReport(_ url: URL) -> AIJSON {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970
        return [
            "name": AIUntrustedData(url.lastPathComponent, source: .logMetadata).json,
            "byteCount": .int(fileSize(url) ?? 0),
            "modifiedUnixSeconds": modified.map { .double($0) } ?? .null,
        ]
    }

    private static func failure(_ code: AIErrorCode, _ reason: String, file: AIJSON?,
                                partial: AIJSON? = nil, extra: [String: AIJSON] = [:]) -> Outcome {
        var object: [String: AIJSON] = [
            "ok": false,
            "error": ["code": .string(code.rawValue), "message": .string(reason), "summary": .string(code.summary)],
        ]
        if let file { object["file"] = file }
        if let partial { object["partialSummary"] = partial }
        for (key, value) in extra { object[key] = value }
        return Outcome(json: .object(object), errorCode: code, reason: reason)
    }

    /// 1 到 8 字节的无符号整数，先核对边界再读。
    private static func unsigned(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ count: Int,
                                 bigEndian: Bool) -> UInt64? {
        guard count >= 1, count <= 8, offset >= 0, offset + count <= raw.count else { return nil }
        var value: UInt64 = 0
        for index in 0..<count {
            if bigEndian {
                value = value << 8 | UInt64(raw[offset + index])
            } else {
                value |= UInt64(raw[offset + index]) << (8 * UInt64(index))
            }
        }
        return value
    }

    /// 小端整数，宽度可以超过 8 字节（wpilog 的长度字段最多 16 字节）：
    /// 超出 64 位的部分必须全为 0，否则当作损坏返回 nil。
    private static func wideLE(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ count: Int) -> UInt64? {
        guard count >= 1, count <= 16, offset >= 0, offset + count <= raw.count else { return nil }
        var value: UInt64 = 0
        for index in 0..<count {
            let byte = raw[offset + index]
            if index >= 8 {
                if byte != 0 { return nil }
            } else {
                value |= UInt64(byte) << (8 * UInt64(index))
            }
        }
        return value
    }

    private static func stamp(_ value: UInt64) -> Int64 {
        value > UInt64(Int64.max) ? Int64.max : Int64(value)
    }

    private static func hasMagic(_ raw: UnsafeRawBufferPointer, _ magic: String) -> Bool {
        let bytes = Array(magic.utf8)
        guard raw.count >= bytes.count else { return false }
        for (index, byte) in bytes.enumerated() where raw[index] != byte { return false }
        return true
    }

    // MARK: .dslog（NI DS 日志：大端，头 20 字节 + 每条 34 字节）

    private static func summarizeDSLog(_ raw: UnsafeRawBufferPointer) -> (AIJSON, String?) {
        let headerSize = 20
        let entrySize = 34
        guard raw.count >= headerSize else { return (.null, "truncated_header_\(raw.count)_of_\(headerSize)_bytes") }
        let version = unsigned(raw, 0, 4, bigEndian: true) ?? 0
        // .dslog 的时间从 1904 年起算；换成 Unix 秒
        let startUnix = Int64(unsigned(raw, 8, 4, bigEndian: true) ?? 0) - 3_061_152_000 + 978_307_200
            + Int64(Double(raw[12]) / 256)
        let body = raw.count - headerSize
        let count = body / entrySize
        let trailing = body % entrySize

        var minBattery = Double.infinity
        var maxBattery = -Double.infinity
        var batterySum = 0.0
        var maxTrip = 0.0
        var lossSum = 0.0
        var brownouts = 0
        var watchdogs = 0
        var enabled = 0
        var autonomous = 0
        var dsTeleop = 0
        var traceChanges = 0
        var previousTrace: Int?
        for index in 0..<count {
            let base = headerSize + index * entrySize
            maxTrip = Swift.max(maxTrip, Double(raw[base]) / 15)
            lossSum += Double(raw[base + 1]) * 4
            let batteryWord = UInt16(raw[base + 2]) << 8 | UInt16(raw[base + 3])
            let battery = Double(batteryWord >> 8) + Double(batteryWord & 0xFF) / 256
            minBattery = Swift.min(minBattery, battery)
            maxBattery = Swift.max(maxBattery, battery)
            batterySum += battery
            let trace = Int(raw[base + 5])
            if trace & 0x80 != 0 { brownouts += 1 }
            if trace & 0x40 != 0 { watchdogs += 1 }
            if trace & 0x20 != 0 { dsTeleop += 1 }
            if trace & 0x06 != 0 { enabled += 1 }
            if trace & 0x02 != 0 { autonomous += 1 }
            if let last = previousTrace, last != trace { traceChanges += 1 }
            previousTrace = trace
        }
        let samples = Double(count)
        var summary: [String: AIJSON] = [
            "version": .int(Int64(version)),
            "startUnixSeconds": .double(Double(startUnix)),
            // 每条 0.1 秒
            "durationSeconds": .double(Double(count > 0 ? count - 1 : 0) / 10),
            "entryCount": .int(Int64(count)),
            "maxTripTimeMs": .double(maxTrip),
            "meanPacketLossPercent": .double(count > 0 ? lossSum / samples : 0),
            "brownoutEntries": .int(Int64(brownouts)),
            "watchdogEntries": .int(Int64(watchdogs)),
            "robotEnabledEntries": .int(Int64(enabled)),
            "autonomousEntries": .int(Int64(autonomous)),
            "dsTeleopEntries": .int(Int64(dsTeleop)),
            "traceChangeCount": .int(Int64(traceChanges)),
        ]
        if count > 0 {
            summary["minBatteryVolts"] = .double(minBattery)
            summary["maxBatteryVolts"] = .double(maxBattery)
            summary["meanBatteryVolts"] = .double(batterySum / samples)
        }
        return (.object(summary), trailing == 0 ? nil : "truncated_last_entry_\(trailing)_of_\(entrySize)_bytes")
    }

    // MARK: .wpilog（WPILib DataLog：小端变长记录）

    private static func summarizeWPILog(_ raw: UnsafeRawBufferPointer) -> (AIJSON, String?) {
        guard raw.count >= 12 else { return (.null, "truncated_header_\(raw.count)_of_12_bytes") }
        guard hasMagic(raw, "WPILOG") else { return (.null, "bad_magic") }
        guard let extraSize = unsigned(raw, 8, 4, bigEndian: false), 12 + Int(extraSize) <= raw.count else {
            return (.null, "truncated_extra_header")
        }
        struct EntryStats {
            var name = ""
            var type = ""
            var metadataBytes = 0
            var records = 0
            var bytes = 0
            var finished = false
        }
        var entries: [UInt32: EntryStats] = [:]
        var order: [UInt32] = []
        var offset = 12 + Int(extraSize)
        var total = 0
        var dataRecords = 0
        var controlRecords = 0
        var dataBytes = 0
        var minTimestamp: Int64?
        var maxTimestamp: Int64?
        var untrackedEntries = 0
        var defect: String?

        while offset < raw.count {
            let recordStart = offset
            let headerByte = raw[offset]
            let entryLength = Int(headerByte & 0x03) + 1
            let sizeLength = Int((headerByte >> 2) & 0x03) + 1
            let stampLength = Int(headerByte >> 4) + 1
            guard let entry = unsigned(raw, offset + 1, entryLength, bigEndian: false),
                  let size = unsigned(raw, offset + 1 + entryLength, sizeLength, bigEndian: false),
                  let stampValue = wideLE(raw, offset + 1 + entryLength + sizeLength, stampLength) else {
                defect = "truncated_record_header_at_byte_\(recordStart)"
                break
            }
            offset += 1 + entryLength + sizeLength + stampLength
            let length = Int(size)
            guard length <= raw.count - offset else {
                defect = "truncated_record_payload_at_byte_\(offset)"
                break
            }
            let payloadStart = offset
            offset += length
            total += 1
            let entryID = UInt32(truncatingIfNeeded: entry)
            let stamp = stamp(stampValue)
            minTimestamp = minTimestamp.map { Swift.min($0, stamp) } ?? stamp
            maxTimestamp = maxTimestamp.map { Swift.max($0, stamp) } ?? stamp

            if entryID == 0 {
                controlRecords += 1
                guard length >= 1 else { continue }
                let control = raw[payloadStart]
                let identifier = unsigned(raw, payloadStart + 1, 4, bigEndian: false).map { UInt32(truncatingIfNeeded: $0) }
                if control == 0, let identifier, length >= 5 {
                    // START：[id u32][name][type][metadata]，三段都是 u32 前缀字符串
                    let end = payloadStart + length
                    if let (name, afterName) = lengthPrefixed(raw, payloadStart + 5, end),
                       let (type, afterType) = lengthPrefixed(raw, afterName, end),
                       let (metadata, _) = lengthPrefixed(raw, afterType, end) {
                        if entries[identifier] == nil {
                            guard entries.count < maximumEntries else { untrackedEntries += 1; continue }
                            order.append(identifier)
                        }
                        entries[identifier] = EntryStats(name: String(name.prefix(256)), type: String(type.prefix(64)),
                                                         metadataBytes: metadata.utf8.count)
                    }
                } else if control == 1, let identifier {
                    entries[identifier]?.finished = true
                }
            } else {
                dataRecords += 1
                dataBytes += length
                if entries[entryID] == nil {
                    guard entries.count < maximumEntries else { untrackedEntries += 1; continue }
                    order.append(entryID)
                    entries[entryID] = EntryStats()
                }
                entries[entryID]?.records += 1
                entries[entryID]?.bytes += length
            }
        }

        let entryList: [AIJSON] = order.sorted().compactMap { identifier in
            guard let stats = entries[identifier] else { return nil }
            return [
                "id": .int(Int64(identifier)),
                "name": AIUntrustedData(stats.name, source: .logMetadata).json,
                "type": AIUntrustedData(stats.type, source: .logMetadata).json,
                "metadataByteCount": .int(Int64(stats.metadataBytes)),
                "records": .int(Int64(stats.records)),
                "bytes": .int(Int64(stats.bytes)),
                "finished": .bool(stats.finished),
            ]
        }
        var summary: [String: AIJSON] = [
            "version": ["major": .int(Int64(raw[6])), "minor": .int(Int64(raw[7]))],
            "extraHeaderBytes": .int(Int64(extraSize)),
            "recordCount": .int(Int64(total)),
            "dataRecordCount": .int(Int64(dataRecords)),
            "controlRecordCount": .int(Int64(controlRecords)),
            "dataPayloadBytes": .int(Int64(dataBytes)),
            "entryCount": .int(Int64(order.count)),
            "untrackedEntries": .int(Int64(untrackedEntries)),
            "entries": .array(entryList),
        ]
        summary["timestampUnit"] = .string("microseconds")
        summary["firstTimestampUs"] = minTimestamp.map { .int($0) } ?? .null
        summary["lastTimestampUs"] = maxTimestamp.map { .int($0) } ?? .null
        summary["firstTimestampMs"] = minTimestamp.map { .int($0 / 1_000) } ?? .null
        summary["lastTimestampMs"] = maxTimestamp.map { .int($0 / 1_000) } ?? .null
        return (.object(summary), defect)
    }

    /// u32 小端长度前缀的字符串。越界返回 nil；字节不是合法 UTF-8 时按替换字符解码。
    private static func lengthPrefixed(_ raw: UnsafeRawBufferPointer, _ offset: Int,
                                       _ end: Int) -> (String, Int)? {
        guard let length = unsigned(raw, offset, 4, bigEndian: false) else { return nil }
        let start = offset + 4
        guard start <= end, Int(length) <= end - start else { return nil }
        return (String(decoding: raw[start..<start + Int(length)], as: UTF8.self), start + Int(length))
    }

    // MARK: .dsrec（本项目的抓包录制：大端，魔数 GHDSREC1）

    private static func summarizeDSRec(_ raw: UnsafeRawBufferPointer) -> (AIJSON, String?) {
        let headerSize = 8
        guard raw.count >= headerSize else { return (.null, "truncated_header_\(raw.count)_of_\(headerSize)_bytes") }
        guard hasMagic(raw, "GHDSREC1") else { return (.null, "bad_magic") }
        let directionNames = ["controlOut", "responseIn", "tcpOut", "tcpIn"]
        var counts = [Int](repeating: 0, count: 4)
        var payloadBytes = [Int](repeating: 0, count: 4)
        var largestPayload = 0
        var firstTime: Double?
        var lastTime: Double?
        var offset = headerSize
        var defect: String?
        while offset < raw.count {
            let recordStart = offset
            guard let timeBits = unsigned(raw, offset, 4, bigEndian: true),
                  let direction = unsigned(raw, offset + 4, 1, bigEndian: true),
                  let length = unsigned(raw, offset + 5, 4, bigEndian: true) else {
                defect = "truncated_record_header_at_byte_\(recordStart)"
                break
            }
            guard direction < 4 else {
                defect = "unknown_direction_\(direction)_at_byte_\(recordStart)"
                break
            }
            let size = Int(length)
            guard size <= raw.count - (offset + 9) else {
                defect = "truncated_record_payload_at_byte_\(offset + 9)"
                break
            }
            let time = Double(Float(bitPattern: UInt32(timeBits)))
            if time.isFinite {
                firstTime = firstTime.map { Swift.min($0, time) } ?? time
                lastTime = lastTime.map { Swift.max($0, time) } ?? time
            }
            counts[Int(direction)] += 1
            payloadBytes[Int(direction)] += size
            largestPayload = Swift.max(largestPayload, size)
            offset += 9 + size
        }
        var byDirection: [String: AIJSON] = [:]
        for (index, name) in directionNames.enumerated() {
            byDirection[name] = ["records": .int(Int64(counts[index])), "payloadBytes": .int(Int64(payloadBytes[index]))]
        }
        var summary: [String: AIJSON] = [
            "recordCount": .int(Int64(counts.reduce(0, +))),
            "payloadBytes": .int(Int64(payloadBytes.reduce(0, +))),
            "largestPayloadBytes": .int(Int64(largestPayload)),
            "byDirection": .object(byDirection),
        ]
        summary["firstTimeSeconds"] = firstTime.map { .double($0) } ?? .null
        summary["lastTimeSeconds"] = lastTime.map { .double($0) } ?? .null
        return (.object(summary), defect)
    }
}
