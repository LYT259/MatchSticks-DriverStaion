import Foundation
import DSCore

// MARK: - 日志导出（AI CLI Phase 1，ADR-0022）
//
// 三种格式各出结构化摘要。文件被改坏、截短、逐字节翻改都只能得到带错误码的结果，不能崩：
// 这里的扫描器面对的是不可信输入。

func runAILogExportTests() {
    runTest("aiLogExportRoots", aiLogExportRootTests)
    runTest("aiLogExportListing", aiLogExportListingTests)
    runTest("aiLogExportDSLog", aiLogExportDSLogTests)
    runTest("aiLogExportWPILog", aiLogExportWPILogTests)
    runTest("aiLogExportDSRec", aiLogExportDSRecTests)
    runTest("aiLogExportDamaged", aiLogExportDamagedTests)
}

private func aiLogOutcome(_ outcome: AILogExport.Outcome) -> (code: String, reason: String) {
    (outcome.errorCode?.rawValue ?? "OK", outcome.reason)
}

private func aiLogFiles(_ root: URL) -> [String] {
    (AILogExport.listing(in: root)["files"].arrayValue ?? []).compactMap { $0["name"]["text"].stringValue }
}

/// 一份正常的 .dslog（5 条）。
func aiSampleDSLog() -> Data {
    let root = aiTempDirectory("logsample")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("sample.dslog")
    do {
        let writer = try DSLogWriter(fileURL: url)
        for index in 0..<5 {
            writer.append(DSLogEntry(tripTimeMs: Double(index), batteryVolts: Float(11 + index), dsTeleop: index > 0,
                                     dsDisabled: index == 0, robotTeleop: index > 0, robotDisabled: index == 0))
        }
        writer.close()
    } catch {
        check(false, "a sample .dslog is written (\(error))")
    }
    return (try? Data(contentsOf: url)) ?? Data()
}

/// 一份正常的 .wpilog：两个条目，三次取值，其中一个条目已经结束。
func aiSampleWPILog() -> Data {
    let root = aiTempDirectory("logsample")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("sample.wpilog")
    do {
        let writer = try WPILogWriter(fileURL: url, timestampProvider: { 1_000 })
        let x = writer.startEntry(name: "/X", type: "double")
        let label = writer.startEntry(name: "/Label", type: "string", metadata: "note")
        writer.appendDouble(x, 1.5)
        writer.appendDouble(x, 2.5)
        writer.appendString(label, "hi")
        writer.finishEntry(label)
        writer.close()
    } catch {
        check(false, "a sample .wpilog is written (\(error))")
    }
    return (try? Data(contentsOf: url)) ?? Data()
}

/// 一份正常的 .dsrec：三个方向各一条记录。
private func aiSampleDSRec() -> Data {
    let root = aiTempDirectory("logsample")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("sample.dsrec")
    do {
        let recorder = try PacketRecorder(fileURL: url)
        recorder.record(.controlOut, Data([1, 2, 3]))
        recorder.record(.responseIn, Data([4]))
        recorder.record(.tcpIn, Data([5, 6]))
        recorder.close()
    } catch {
        check(false, "a sample .dsrec is written (\(error))")
    }
    return (try? Data(contentsOf: url)) ?? Data()
}

// MARK: 日志目录

func aiLogExportRootTests() {
    check(AILogExport.formats == ["dslog", "wpilog", "dsrec"], "three formats are recognised")
    let base = aiTempDirectory("logroot")
    defer { try? FileManager.default.removeItem(at: base) }
    let key = AppSupportDirectory.overrideEnvironmentKey
    func root(_ override: String) -> URL? {
        AILogExport.defaultLogRoot(environment: { $0 == key ? override : nil })
    }
    check(root(base.path) == nil, "no log directory under the override, no root")
    let later = base.appendingPathComponent(AppSupportDirectory.dsName, isDirectory: true).appendingPathComponent("Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
    check(root(base.path) == AISafePath.canonicalURL(later), "an existing candidate is used")
    let earlier = base.appendingPathComponent(AppSupportDirectory.name, isDirectory: true).appendingPathComponent("Logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
    check(root(base.path) == AISafePath.canonicalURL(earlier), "the first name in the application's order wins")
    check(root("") != AISafePath.canonicalURL(earlier), "an empty override is ignored")
    check(AILogExport.defaultLogRoot(environment: [key: base.path]) == AISafePath.canonicalURL(earlier),
          "the dictionary-taking overload reads the same override")
    check(AILogExport.maximumFileBytes == 512 * 1024 * 1024, "the file size ceiling is half a gigabyte")
}

// MARK: 清单与路径解析

func aiLogExportListingTests() {
    let root = aiTempDirectory("loglist")
    defer { try? FileManager.default.removeItem(at: root) }
    func plant(_ name: String, _ bytes: [UInt8]) {
        check(FileManager.default.createFile(atPath: root.path + "/" + name, contents: Data(bytes)),
              "\(name) is planted")
    }
    plant("b.wpilog", [0])
    plant("a.dslog", [0])
    plant("notes.txt", Array("not a log".utf8))
    try? FileManager.default.createDirectory(at: root.appendingPathComponent("sub", isDirectory: true),
                                             withIntermediateDirectories: false)

    let listing = AILogExport.listing(in: root)
    check(listing["directory"].stringValue == AISafePath.canonicalURL(root).path && listing["readable"].boolValue == true,
          "listing names the directory and says it could be read")
    check(aiLogFiles(root) == ["a.dslog", "b.wpilog", "notes.txt"], "listing holds the regular files, sorted, without directories")
    let first = listing["files"][0]
    check(first["name"]["untrusted"].boolValue == true && first["byteCount"].intValue == 1
          && first["modifiedUnixSeconds"].doubleValue != nil, "each listed file reports its size and modification time")
    let nowhere = AILogExport.listing(in: root.appendingPathComponent("missing", isDirectory: true))
    check(nowhere["readable"].boolValue == false && (nowhere["files"].arrayValue ?? []).isEmpty,
          "a directory that cannot be read is reported as such")
    plant("c.dsrec", [0, 0, 0, 0, 0, 0, 0, 0, 0])
    check(aiLogFiles(root).first == "a.dslog" && aiLogFiles(root).last == "notes.txt", "listing is re-read on every call (\(aiLogFiles(root)))")

    func resolved(_ path: String) -> String {
        switch AILogExport.resolve(path: path, within: root) {
        case .success(let url): return "OK:" + url.lastPathComponent
        case .failure(let outcome): return aiLogOutcome(outcome).code + ":" + aiLogOutcome(outcome).reason
        }
    }
    let here = AISafePath.canonicalURL(root).path
    check(resolved("a.dslog") == "OK:a.dslog", "a relative path resolves inside the directory")
    check(resolved("./a.dslog") == "OK:a.dslog", "a dot prefix is harmless")
    check(resolved(here + "/a.dslog") == "OK:a.dslog", "an absolute path inside the directory resolves")
    check(resolved("sub/inner.dslog") == "NOT_FOUND:no_such_log_file", "a file that is missing is NOT_FOUND")
    check(resolved("sub") == "NOT_FOUND:no_such_log_file", "a directory is not a log file")
    check(resolved("../a.dslog") == "INVALID_ARGUMENT:path_traversal", ".. is refused before anything is read")
    check(resolved("sub/../../a.dslog") == "INVALID_ARGUMENT:path_traversal", ".. hidden deeper is refused too")
    check(resolved("/definitely/not/here.dslog") == "INVALID_ARGUMENT:path_outside_log_directory",
          "an absolute path outside the directory is refused")
    check(resolved("") == "INVALID_ARGUMENT:invalid_path", "an empty path is refused")
    check(resolved("a\u{0}.dslog") == "INVALID_ARGUMENT:invalid_path", "a NUL in the path is refused")
    check(resolved(String(repeating: "a", count: 5_000)) == "INVALID_ARGUMENT:invalid_path", "an absurdly long path is refused")
    check(resolved("sub/") == "NOT_FOUND:no_such_log_file", "a trailing slash does not crash anything")

    #if !os(Windows)
    // 符号链接：指向目录外的拒绝，指向目录内的可以
    let outside = aiTempDirectory("loglist-outside")
    defer { try? FileManager.default.removeItem(at: outside) }
    _ = FileManager.default.createFile(atPath: outside.path + "/secret.dslog", contents: Data(repeating: 7, count: 40))
    do {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape.dslog"),
                                                   withDestinationURL: outside.appendingPathComponent("secret.dslog"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.dslog"),
                                                   withDestinationURL: root.appendingPathComponent("a.dslog"))
        check(resolved("escape.dslog") == "INVALID_ARGUMENT:path_outside_log_directory", "a link out of the directory is refused")
        check(resolved("alias.dslog") == "OK:a.dslog", "a link to a file inside the directory resolves to the file")
        check(!aiLogFiles(root).contains("escape.dslog") && !aiLogFiles(root).contains("alias.dslog"),
              "listing does not follow symbolic links")
        // 指向目录的链接用来做跳板：解析之后仍在目录外
        try FileManager.default.createSymbolicLink(atPath: root.path + "/hop",
                                                   withDestinationPath: outside.path)
        check(resolved("hop/secret.dslog") == "INVALID_ARGUMENT:path_outside_log_directory", "a linked directory cannot be used to climb out")
    } catch {
        check(false, "symbolic links are planted for the test (\(error))")
    }
    // 超过大小上限：稀疏文件，不占磁盘
    let big = root.path + "/big.dslog"
    check(FileManager.default.createFile(atPath: big, contents: nil), "an empty file is created for the size test")
    if let handle = FileHandle(forWritingAtPath: big) {
        do {
            try handle.truncate(atOffset: UInt64(AILogExport.maximumFileBytes) + 1)
        } catch {
            check(false, "the sparse file is stretched (\(error))")
        }
        try? handle.close()
        let outcome = AILogExport.export(path: "big.dslog", within: root)
        check(aiLogOutcome(outcome).code == "EXCEEDED_LIMIT" && outcome.reason == "file_too_large"
              && outcome.detail["maximumBytes"].intValue == Int64(AILogExport.maximumFileBytes),
              "a file over the ceiling is refused before it is read (\(outcome.reason))")
        try? FileManager.default.removeItem(atPath: big)
    }
    #endif
}

// MARK: 三种格式

func aiLogExportDSLogTests() {
    let root = aiTempDirectory("logdslog")
    defer { try? FileManager.default.removeItem(at: root) }
    let sample = aiSampleDSLog()
    check(sample.count == 20 + 5 * 34, "the sample has a 20-byte header and five 34-byte entries (\(sample.count))")
    _ = FileManager.default.createFile(atPath: root.path + "/session.dslog", contents: sample)

    let outcome = AILogExport.export(path: "session.dslog", within: root)
    check(outcome.ok, "a healthy .dslog exports (\(outcome.reason))")
    check(outcome.json["format"].stringValue == "dslog" && outcome.json["file"]["name"]["text"].stringValue == "session.dslog",
          "the summary names the format and the file")
    check(outcome.json["untrusted"].boolValue == true, "the summary is marked untrusted")
    let summary = outcome.json["summary"]
    check(summary["version"].intValue == 2 && summary["entryCount"].intValue == 5, "entry count and version (\(summary["entryCount"]))")
    check(summary["durationSeconds"].doubleValue == 0.4, "duration counts the gaps between entries")
    check(summary["minBatteryVolts"].doubleValue == 11 && summary["maxBatteryVolts"].doubleValue == 15
          && summary["meanBatteryVolts"].doubleValue == 13, "battery statistics are decoded")
    check(summary["dsTeleopEntries"].intValue == 4, "teleop entries are counted")
    check(summary["startUnixSeconds"].doubleValue.map { $0 > 1_500_000_000 } == true, "the 1904-based timestamp is converted to Unix time")
    check(outcome.json["ok"] == .null, "the result carries no nested ok")
    check(outcome.json["error"] == .null, "a successful outcome carries no error")

    // 末尾多出半条记录：报 CORRUPT_FILE，已经读出来的部分附在错误里
    var trailing = sample
    trailing.append(Data(repeating: 0, count: 10))
    _ = FileManager.default.createFile(atPath: root.path + "/trailing.dslog", contents: trailing)
    let cut = AILogExport.export(path: "trailing.dslog", within: root)
    check(aiLogOutcome(cut).code == "CORRUPT_FILE" && cut.reason == "truncated_last_entry_10_of_34_bytes",
          "a partial last entry is reported precisely (\(cut.reason))")
    check(cut.detail["partialSummary"]["entryCount"].intValue == 5 && cut.detail["file"]["name"]["text"].stringValue == "trailing.dslog",
          "the refusal carries what could be read and the file it refers to")

    // 头都不全
    _ = FileManager.default.createFile(atPath: root.path + "/short.dslog", contents: sample.prefix(10))
    let short = AILogExport.export(path: "short.dslog", within: root)
    check(aiLogOutcome(short).code == "CORRUPT_FILE" && short.reason == "truncated_header_10_of_20_bytes",
          "a truncated header is reported (\(short.reason))")
    check(short.detail["partialSummary"] == .null, "nothing could be read from a truncated header")
}

func aiLogExportWPILogTests() {
    let root = aiTempDirectory("logwpilog")
    defer { try? FileManager.default.removeItem(at: root) }
    let sample = aiSampleWPILog()
    _ = FileManager.default.createFile(atPath: root.path + "/run.wpilog", contents: sample)

    let outcome = AILogExport.export(path: "run.wpilog", within: root)
    check(outcome.ok, "a healthy .wpilog exports (\(outcome.reason))")
    let summary = outcome.json["summary"]
    check(summary["version"]["major"].intValue == 0 && summary["version"]["minor"].intValue == 1, "version is decoded")
    check(summary["recordCount"].intValue == 6 && summary["dataRecordCount"].intValue == 3
          && summary["controlRecordCount"].intValue == 3, "records are split into data and control (\(summary["recordCount"]))")
    check(summary["entryCount"].intValue == 2, "two entries were started")
    check(summary["timestampUnit"].stringValue == "microseconds", "the on-disk timestamp unit is explicit")
    check(summary["firstTimestampMs"].intValue == 1_000 && summary["lastTimestampMs"].intValue == 1_000,
          "millisecond summary fields keep millisecond semantics")
    check(summary["firstTimestampUs"].intValue == 1_000_000 && summary["lastTimestampUs"].intValue == 1_000_000,
          "standard microsecond timestamps are collected")
    let entries = summary["entries"].arrayValue ?? []
    check(entries.map { $0["id"].intValue } == [1, 2], "entries are listed by id")
    check(entries[0]["name"]["text"].stringValue == "/X" && entries[0]["type"]["text"].stringValue == "double"
          && entries[0]["records"].intValue == 2 && entries[0]["finished"].boolValue == false, "the first entry is described")
    check(entries[1]["name"]["text"].stringValue == "/Label" && entries[1]["metadataByteCount"].intValue == 4
          && entries[1]["finished"].boolValue == true, "the finished entry is described")
    check(entries.allSatisfy { $0["name"]["untrusted"].boolValue == true && $0["type"]["untrusted"].boolValue == true },
          "entry names and types are untrusted data")

    // 条目名里带终端转义与控制字符：摘要里只能看到转义后的写法
    let hostile = aiTempDirectory("logwpilog-hostile")
    defer { try? FileManager.default.removeItem(at: hostile) }
    let hostileURL = hostile.appendingPathComponent("hostile.wpilog")
    do {
        let writer = try WPILogWriter(fileURL: hostileURL, timestampProvider: { 5 })
        let id = writer.startEntry(name: "/bad\r\n\u{1B}[31m\u{202E}", type: "string\u{7F}")
        writer.appendString(id, "payload")
        writer.close()
        let data = try Data(contentsOf: hostileURL)
        check(data.count > 12, "the hostile sample is written (\(data.count) bytes)")
        let scanned = AILogExport.export(path: "hostile.wpilog", within: hostile)
        check(scanned.ok, "a log with hostile names still exports (\(scanned.reason))")
        let name = scanned.json["summary"]["entries"][0]["name"]["text"].stringValue ?? ""
        let type = scanned.json["summary"]["entries"][0]["type"]["text"].stringValue ?? ""
        // 终端转义、双向控制、DEL 转成可见写法；换行留着当数据，上 JSON 线时由编码器转义（见 CLI 用例）
        check(!name.utf8.contains(0x1B) && !name.unicodeScalars.contains { $0.value == 0x202E },
              "escape and bidi control characters are escaped in names (\(name.debugDescription))")
        check(name.contains("\n") && !name.contains("\r"), "a line break inside a name stays data, CRLF is normalised (\(name.debugDescription))")
        check(!type.utf8.contains(0x7F), "DEL is escaped in types (\(type.debugDescription))")
    } catch {
        check(false, "the hostile sample is written (\(error))")
    }
}

func aiLogExportDSRecTests() {
    let root = aiTempDirectory("logdsrec")
    defer { try? FileManager.default.removeItem(at: root) }
    let sample = aiSampleDSRec()
    check(sample.count == 8 + (9 + 3) + (9 + 1) + (9 + 2), "the sample has a header and three records (\(sample.count))")
    _ = FileManager.default.createFile(atPath: root.path + "/match.dsrec", contents: sample)

    let outcome = AILogExport.export(path: "match.dsrec", within: root)
    check(outcome.ok, "a healthy .dsrec exports (\(outcome.reason))")
    let summary = outcome.json["summary"]
    check(summary["recordCount"].intValue == 3 && summary["payloadBytes"].intValue == 6
          && summary["largestPayloadBytes"].intValue == 3, "records and payload sizes are summed")
    check(summary["byDirection"]["controlOut"]["records"].intValue == 1
          && summary["byDirection"]["responseIn"]["records"].intValue == 1
          && summary["byDirection"]["tcpIn"]["records"].intValue == 1
          && summary["byDirection"]["tcpOut"]["records"].intValue == 0, "records are counted per direction")
    check(summary["firstTimeSeconds"].doubleValue != nil && summary["lastTimeSeconds"].doubleValue != nil,
          "the time range is reported")

    // 手工拼的记录：方向值越界、长度越界、头不全
    func record(_ time: Float, _ direction: UInt8, _ length: UInt32, _ payload: [UInt8]) -> Data {
        var out = Data()
        out.append(contentsOf: withUnsafeBytes(of: time.bitPattern.bigEndian) { Array($0) })
        out.append(direction)
        out.append(contentsOf: withUnsafeBytes(of: length.bigEndian) { Array($0) })
        out.append(contentsOf: payload)
        return out
    }
    func scan(_ name: String, _ body: Data) -> String {
        _ = FileManager.default.createFile(atPath: root.path + "/" + name, contents: Data("GHDSREC1".utf8) + body)
        return aiLogOutcome(AILogExport.export(path: name, within: root)).reason
    }
    check(scan("direction.dsrec", record(1, 9, 1, [0])) == "unknown_direction_9_at_byte_8", "an unknown direction is reported")
    check(scan("length.dsrec", record(1, 0, 5, [0, 0])).hasPrefix("truncated_record_payload_at_byte_"), "a length past the end is reported")
    check(scan("header.dsrec", Data([0, 0, 0])).hasPrefix("truncated_record_header_at_byte_"), "a partial record header is reported")
    _ = FileManager.default.createFile(atPath: root.path + "/magic.dsrec", contents: Data("GHDSREC2".utf8) + record(1, 0, 0, []))
    check(aiLogOutcome(AILogExport.export(path: "magic.dsrec", within: root)).reason == "bad_magic", "a wrong magic is reported")
    _ = FileManager.default.createFile(atPath: root.path + "/tiny.dsrec", contents: Data("GHDS".utf8))
    check(aiLogOutcome(AILogExport.export(path: "tiny.dsrec", within: root)).reason == "truncated_header_4_of_8_bytes",
          "a file shorter than its header is reported")
}

// MARK: 改坏的文件

func aiLogExportDamagedTests() {
    let root = aiTempDirectory("logdamage")
    defer { try? FileManager.default.removeItem(at: root) }
    let samples = ["dslog": aiSampleDSLog(), "wpilog": aiSampleWPILog(), "dsrec": aiSampleDSRec()]
    check(samples.values.allSatisfy { !$0.isEmpty }, "the three samples are written")

    /// 任何一次导出都只能成功或报 CORRUPT_FILE；这里到不了就说明进程还活着
    func survive(_ label: String, _ format: String, _ outcome: AILogExport.Outcome) -> Bool {
        let (code, reason) = aiLogOutcome(outcome)
        let acceptable = outcome.ok || outcome.errorCode == .corruptFile
        if !acceptable { check(false, "\(label) \(format): \(code) \(reason)") }
        if !outcome.ok {
            check(outcome.detail["file"]["name"]["text"].stringValue != nil,
                  "\(label) \(format): the refusal names the file (\(reason))")
        }
        return acceptable
    }

    for (format, sample) in samples.sorted(by: { $0.key < $1.key }) {
        _ = FileManager.default.createFile(atPath: root.path + "/sample." + format, contents: sample)
        // 整份文件：成功
        let healthy = AILogExport.export(path: "sample." + format, within: root)
        check(healthy.ok, "the untouched \(format) sample exports (\(healthy.reason))")
        // 每一个前缀长度：截在记录中间是损坏，截在边界上仍然是合法的短文件
        var damagedCount = 0
        for length in 0...sample.count {
            _ = FileManager.default.createFile(atPath: root.path + "/cut." + format, contents: sample.prefix(length))
            let outcome = AILogExport.export(path: "cut." + format, within: root)
            guard survive("prefix \(length)", format, outcome) else { continue }
            if !outcome.ok { damagedCount += 1 }
            if outcome.ok, length == 0 { check(false, "\(format): an empty file is not a healthy log") }
        }
        check(damagedCount > 0, "\(format): some truncations are reported as damaged (\(damagedCount))")
        // 逐字节翻改：值只在扫描器读得到的地方有意义，但哪一种都不能崩
        var mutations = 0
        for index in sample.indices {
            for replacement: UInt8 in [0x00, 0xFF, 0x7F] where sample[index] != replacement {
                var mutated = sample
                mutated[index] = replacement
                _ = FileManager.default.createFile(atPath: root.path + "/flip." + format, contents: mutated)
                let outcome = AILogExport.export(path: "flip." + format, within: root)
                mutations += 1
                guard survive("byte \(index)", format, outcome) else { continue }
            }
        }
        check(mutations > sample.count, "\(format): every byte was flipped (\(mutations) mutations)")
    }

    // 专挑会让长度字段变大的写法：声明 16 字节时间戳、4 字节长度、长度值取最大
    let header = Data("WPILOG".utf8) + Data([0x00, 0x01, 0, 0, 0, 0])
    var greedy = header
    greedy.append(0xFF)
    greedy.append(contentsOf: [UInt8](repeating: 0xFF, count: 9))
    _ = FileManager.default.createFile(atPath: root.path + "/greedy.wpilog", contents: greedy)
    let outcome = AILogExport.export(path: "greedy.wpilog", within: root)
    check(survive("greedy header", "wpilog", outcome) && outcome.errorCode == .corruptFile,
          "a record header claiming maximal field widths is refused (\(outcome.reason))")
    // 长度字段声明得比整个文件还大
    var huge = header
    huge.append(0x00)
    huge.append(contentsOf: [0x00, 1, 64, 0])   // 记录头：entry 1、载荷 64 字节、时间戳 0
    huge.append(contentsOf: [UInt8](repeating: 0xA5, count: 3))
    _ = FileManager.default.createFile(atPath: root.path + "/huge.wpilog", contents: huge)
    let blown = AILogExport.export(path: "huge.wpilog", within: root)
    check(survive("huge length", "wpilog", blown) && blown.errorCode == .corruptFile, "a payload longer than the file is refused")

    // 扩展头长度声明得比文件大
    var extra = Data("WPILOG".utf8) + Data([0x00, 0x01, 0xFF, 0xFF, 0xFF, 0xFF])
    extra.append(Data(repeating: 0, count: 16))
    _ = FileManager.default.createFile(atPath: root.path + "/extra.wpilog", contents: extra)
    check(aiLogOutcome(AILogExport.export(path: "extra.wpilog", within: root)).reason == "truncated_extra_header",
          "an extra header longer than the file is reported")

    // 不支持的扩展名、读不出来的路径
    _ = FileManager.default.createFile(atPath: root.path + "/notes.txt", contents: Data("x".utf8))
    let unsupported = AILogExport.export(path: "notes.txt", within: root)
    check(aiLogOutcome(unsupported).code == "INVALID_ARGUMENT" && unsupported.reason == "unsupported_extension"
          && unsupported.detail["supported"].arrayValue == AILogExport.formats.map(AIJSON.string),
          "an unsupported extension lists what is supported")
    check(aiLogOutcome(AILogExport.export(path: "sample.doesnotexist", within: root)).code == "NOT_FOUND",
          "a file that does not exist is NOT_FOUND whatever its extension")
    _ = FileManager.default.createFile(atPath: root.path + "/odd.doesnotexist", contents: Data("x".utf8))
    check(aiLogOutcome(AILogExport.export(path: "odd.doesnotexist", within: root)).code == "INVALID_ARGUMENT",
          "an unknown extension is refused before anything is read")
    // 大小写不敏感的扩展名
    _ = FileManager.default.createFile(atPath: root.path + "/UPPER.DSLOG", contents: samples["dslog"] ?? Data())
    check(AILogExport.export(path: "UPPER.DSLOG", within: root).ok, "the extension match ignores case")
}
