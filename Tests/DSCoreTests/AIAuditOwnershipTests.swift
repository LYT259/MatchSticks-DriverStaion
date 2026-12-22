import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import DSCore

func runAIAuditOwnershipTests() {
    runTest("aiAuditOwnership", aiAuditOwnershipTests)
    runTest("aiAuditOwnershipConcurrent", aiAuditOwnershipConcurrentTests)
    runTest("aiAuditOwnershipRotationReadOnly", aiAuditOwnershipRotationReadOnlyTests)
    runTest("aiAuditOwnershipLockSafety", aiAuditOwnershipLockSafetyTests)
    runTest("aiAuditOwnershipProcesses", aiAuditOwnershipProcessTests)
    runTest("aiAuditOwnershipProcessRotation", aiAuditOwnershipProcessRotationTests)
    runTest("aiAuditOwnershipProcessRecovery", aiAuditOwnershipProcessRecoveryTests)
}

/// 专用子进程入口。标准输入每行一条命令，标准输出每行一个 JSON 应答。
func aiAuditOwnershipHelperMain() -> Never {
    let arguments = CommandLine.arguments
    guard arguments.count >= 3, let directory = arguments.dropFirst(2).first else { exit(64) }
    func reply(_ value: AIJSON) {
        let data = Data((value.description + "\n").utf8)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
    let log: AIAuditLog
    do {
        var options = AIAuditLog.Options()
        if arguments.count >= 4, let bytes = arguments.dropFirst(3).first.flatMap(Int64.init) {
            options.maximumFileBytes = bytes
        }
        log = try AIAuditLog(directory: URL(fileURLWithPath: directory, isDirectory: true), options: options)
    } catch {
        reply(["event": "open", "ok": false, "error": .string(String(describing: error))])
        exit(65)
    }
    reply(["event": "open", "ok": true, "healthy": .bool(log.isWriteHealthy),
           "failure": log.lastWriteFailure.map { .string($0.description) } ?? .null])
    while let command = readLine(strippingNewline: true) {
        if command == "quit" {
            log.close()
            reply(["event": "quit", "ok": true])
            exit(0)
        }
        if command == "read" {
            do {
                let records = try log.read(AIAuditLog.Query(newestFirst: false))
                reply(["event": "read", "ok": true, "records": .array(records.map {
                    ["seq": .int($0.sequence), "action": .string($0.action)]
                })])
            } catch {
                reply(["event": "read", "ok": false, "error": .string(String(describing: error))])
            }
            continue
        }
        if command == "page" {
            do {
                let page = try log.desktopPage(before: nil, limit: 100, export: false)
                reply(["event": "page", "ok": true, "data": page])
            } catch {
                reply(["event": "page", "ok": false, "error": .string(String(describing: error))])
            }
            continue
        }
        if command == "export" {
            do {
                let data = try log.exportJSONL(AIAuditLog.Query(newestFirst: false))
                reply(["event": "export", "ok": true, "jsonl": .string(String(decoding: data, as: UTF8.self))])
            } catch {
                reply(["event": "export", "ok": false, "error": .string(String(describing: error))])
            }
            continue
        }
        guard command.hasPrefix("append ") else {
            reply(["event": "command", "ok": false])
            continue
        }
        let action = String(command.dropFirst("append ".count))
        var record = AIAuditRecord(sequence: 0, timestamp: Date(timeIntervalSince1970: 0), sessionID: "process",
                                   action: action, parameters: .null, decision: .event, errorCode: nil, reason: nil)
        let written = log.append(&record)
        reply(["event": "append", "ok": .bool(written), "seq": .int(record.sequence),
               "healthy": .bool(log.isWriteHealthy),
               "failure": log.lastWriteFailure.map { .string($0.description) } ?? .null])
    }
    log.close()
    exit(0)
}

private func aiAuditOwnershipBody() throws {
    let directory = aiTempDirectory("audit-owner-alternating")
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try AIAuditLog(directory: directory)
    let second = try AIAuditLog(directory: directory)
    var firstWritten = 0
    var secondWritten = 0
    for index in 1...30 {
        let target = index % 2 == 0 ? second : first
        if target.append(session: "s", action: "event-\(index)", decision: .event) {
            if index % 2 == 0 { secondWritten += 1 } else { firstWritten += 1 }
        }
    }
    check(firstWritten == 15 && secondWritten == 0,
          "only the first same-process writer appends (first=\(firstWritten), second=\(secondWritten))")
    check(first.isWriteHealthy && !second.isWriteHealthy,
          "the second writer is explicitly unhealthy instead of reporting silent success")
    check(second.lastWriteFailure == .cannotWrite("writer_already_active"),
          "writer contention has a stable machine-readable failure (\(String(describing: second.lastWriteFailure)))")
    let read = try second.read(AIAuditLog.Query(newestFirst: false))
    check(read.map(\.action) == (1...30).filter { $0 % 2 == 1 }.map { "event-\($0)" },
          "the contending instance reads the same complete log (\(read.count) records)")
    let raw = try Data(contentsOf: first.fileURL)
    let lines = raw.split(separator: 0x0A)
    let decoded = lines.compactMap { try? AIJSON.decode(Data($0)) }
    check(lines.count == 15 && decoded.count == 15,
          "the original repro leaves fifteen valid JSONL lines rather than one overwritten line (\(lines.count)/\(decoded.count))")
    check(decoded.map { $0["seq"].intValue } == (1...15).map(Int64.init),
          "the surviving records have one contiguous sequence (\(decoded.map { $0["seq"].intValue }))")
    second.close()
    first.close()
    let reopened = try AIAuditLog(directory: directory)
    defer { reopened.close() }
    var next = AIAuditRecord(sequence: 0, timestamp: Date(), sessionID: "s", action: "after-reopen",
                             parameters: .null, decision: .event, errorCode: nil, reason: nil)
    check(reopened.append(&next) && next.sequence == 16,
          "normal close releases ownership and reopening resumes at sequence 16 (got \(next.sequence))")
}

func aiAuditOwnershipTests() {
    do { try aiAuditOwnershipBody() } catch { check(false, "the alternating-writer regression runs to the end (\(error))") }
}

private final class AIAuditOwnershipResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    func add(_ key: String, by amount: Int = 1) {
        lock.lock(); values[key, default: 0] += amount; lock.unlock()
    }
    func value(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return values[key] ?? 0 }
}

func aiAuditOwnershipConcurrentTests() {
    do {
        let directory = aiTempDirectory("audit-owner-concurrent")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try AIAuditLog(directory: directory)
        let second = try AIAuditLog(directory: directory)
        defer { first.close(); second.close() }
        let results = AIAuditOwnershipResults()
        let group = DispatchGroup()
        for index in 0..<200 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let owner = index % 2 == 0 ? "first" : "second"
                let target = index % 2 == 0 ? first : second
                let written = target.append(session: "s", action: "concurrent-\(index)", decision: .event)
                results.add(written ? owner + "-written" : owner + "-refused")
                group.leave()
            }
        }
        check(group.wait(timeout: .now() + 30) == .success, "concurrent appends from two instances all return")
        check(results.value("first-written") == 100 && results.value("first-refused") == 0
              && results.value("second-written") == 0 && results.value("second-refused") == 100,
              "concurrent appends never admit a second writer (\(results.value("first-written"))/\(results.value("second-written")))")
        let records = try second.read(AIAuditLog.Query(newestFirst: false))
        check(records.count == 100 && Set(records.map(\.action)).count == 100
              && Set(records.map(\.sequence)).count == 100,
              "concurrent reads return one intact copy of every accepted record (\(records.count))")
        let raw = try Data(contentsOf: first.fileURL)
        check(raw.split(separator: 0x0A).count == 100, "the file still contains exactly one line per accepted append")
    } catch { check(false, "the concurrent-writer regression runs to the end (\(error))") }
}

func aiAuditOwnershipRotationReadOnlyTests() {
    do {
        let directory = aiTempDirectory("audit-owner-rotation")
        defer { try? FileManager.default.removeItem(at: directory) }
        var options = AIAuditLog.Options()
        options.maximumFileBytes = 900
        let owner = try AIAuditLog(directory: directory, options: options)
        let reader = try AIAuditLog(directory: directory, options: options)
        defer { owner.close(); reader.close() }
        var accepted = 0
        var refused = 0
        for index in 0..<100 {
            if owner.append(session: "s", action: "rotate-\(index)", parameters: ["pad": .string(String(repeating: "p", count: 40))], decision: .event) {
                accepted += 1
            }
            let beforeCurrent = try? Data(contentsOf: owner.fileURL)
            let beforeRotated = try? Data(contentsOf: owner.rotatedFileURL)
            if reader.append(session: "s", action: "forbidden-\(index)", decision: .event) { accepted += 1 } else { refused += 1 }
            check((try? Data(contentsOf: owner.fileURL)) == beforeCurrent
                  && (try? Data(contentsOf: owner.rotatedFileURL)) == beforeRotated,
                  "refused process append \(index) leaves both existing files byte for byte unchanged")
        }
        check(accepted == 100 && refused == 100 && FileManager.default.fileExists(atPath: owner.rotatedFileURL.path),
              "the owner rotates while every contender append is refused (accepted=\(accepted), refused=\(refused))")
        let records = try reader.read(AIAuditLog.Query(newestFirst: false))
        let exported = try reader.exportJSONL(AIAuditLog.Query(newestFirst: false))
        let page = try reader.desktopPage(before: nil, limit: 100, export: false)
        check(records.count > 0 && Set(records.map(\.sequence)).count == records.count
              && records.allSatisfy { $0.action.hasPrefix("rotate-") },
              "read-only access remains consistent across rotations (\(records.count) retained records)")
        check(exported.split(separator: 0x0A).count == records.count
              && exported.split(separator: 0x0A).allSatisfy { (try? AIJSON.decode(Data($0))) != nil },
              "read-only export returns only complete JSONL records")
        check(page["records"].arrayValue?.count == min(100, records.count), "read-only desktop pagination remains available")
        reader.close()
        owner.close()
        let reopened = try AIAuditLog(directory: directory, options: options)
        defer { reopened.close() }
        check(reopened.append(session: "s", action: "after-rotation-reopen", decision: .event),
              "a new writer reopens a rotated log after the owner closes")
    } catch { check(false, "the rotation and read-only regression runs to the end (\(error))") }
}

func aiAuditOwnershipLockSafetyTests() {
    do {
        let root = aiTempDirectory("audit-owner-lock-safety")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let original = Data("{\"seq\":41,\"time\":1,\"session\":\"s\",\"action\":\"existing\",\"params\":null,\"decision\":\"event\"}\n".utf8)

        let blocked = root.appendingPathComponent("blocked-contents-lock", isDirectory: true)
        try manager.createDirectory(at: blocked.appendingPathComponent("ai-audit.contents.lock"), withIntermediateDirectories: true)
        try original.write(to: blocked.appendingPathComponent(AIAuditLog.fileName))
        do {
            _ = try AIAuditLog(directory: blocked)
            check(false, "a non-regular contents lock fails closed")
        } catch {
            if case AIAuditLog.Failure.notRegularFile? = error as? AIAuditLog.Failure {
                check(true, "the contents-lock failure is explicit")
            } else {
                check(false, "the contents-lock failure is explicit (\(error))")
            }
        }
        check(try Data(contentsOf: blocked.appendingPathComponent(AIAuditLog.fileName)) == original,
              "a failed lock open does not clear or rewrite the existing audit file")
        try manager.removeItem(at: blocked.appendingPathComponent("ai-audit.contents.lock"))
        let recovered = try AIAuditLog(directory: blocked)
        var next = AIAuditRecord(sequence: 0, timestamp: Date(), sessionID: "s", action: "after-lock-repair",
                                 parameters: .null, decision: .event, errorCode: nil, reason: nil)
        check(recovered.append(&next) && next.sequence == 42,
              "failed initialization releases its ownership and an existing sequence survives")
        recovered.close()
        check(manager.fileExists(atPath: blocked.appendingPathComponent("ai-audit.writer.lock").path)
              && manager.fileExists(atPath: blocked.appendingPathComponent("ai-audit.contents.lock").path),
              "normal close retains lock metadata and releases handles rather than unlinking shared lock files")

        let linked = root.appendingPathComponent("linked-writer-lock", isDirectory: true)
        try manager.createDirectory(at: linked, withIntermediateDirectories: true)
        try original.write(to: linked.appendingPathComponent(AIAuditLog.fileName))
        let outside = root.appendingPathComponent("outside.jsonl")
        try original.write(to: outside)
        try? manager.createSymbolicLink(at: linked.appendingPathComponent("ai-audit.writer.lock"), withDestinationURL: outside)
        if AISafePath.isSymbolicLink(linked.appendingPathComponent("ai-audit.writer.lock")) {
            check((try? AIAuditLog(directory: linked)) == nil, "a symbolic-link writer lock is rejected")
            check(try Data(contentsOf: linked.appendingPathComponent(AIAuditLog.fileName)) == original
                  && Data(contentsOf: outside) == original,
                  "lock rejection leaves both user files untouched")
        } else {
            check(true, "symbolic links are unavailable; the writer-lock link check is skipped")
        }

        let unreadable = root.appendingPathComponent("unsafe-read", isDirectory: true)
        try manager.createDirectory(at: unreadable, withIntermediateDirectories: true)
        try? manager.createSymbolicLink(at: unreadable.appendingPathComponent(AIAuditLog.rotatedFileName), withDestinationURL: outside)
        if AISafePath.isSymbolicLink(unreadable.appendingPathComponent(AIAuditLog.rotatedFileName)) {
            let owner = try AIAuditLog(directory: unreadable)
            let reader = try AIAuditLog(directory: unreadable)
            defer { owner.close(); reader.close() }
            check(reader.isReadOnly && !reader.isWriteHealthy, "the contending instance is explicitly read-only")
            do {
                _ = try reader.read()
                check(false, "an unsafe retained file is not presented as a valid read-only snapshot")
            } catch {
                check(error as? AIAuditLog.Failure == .symbolicLinkRejected(reader.rotatedFileURL.path),
                      "unsafe read-only access reports the path failure (\(error))")
            }
            check(!reader.append(session: "s", action: "forbidden", decision: .event),
                  "a read failure never re-enables appending")
        } else {
            check(true, "symbolic links are unavailable; the unsafe-read check is skipped")
        }
    } catch { check(false, "the lock-safety regression runs to the end (\(error))") }
}

// MARK: - 真进程夹具

private final class AIAuditChildLines: @unchecked Sendable {
    private let condition = NSCondition()
    private var pending: [AIJSON] = []
    private var partial = Data()
    private var ended = false

    func feed(_ data: Data) {
        condition.lock()
        partial.append(data)
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = partial.prefix(upTo: newline)
            partial.removeSubrange(...newline)
            if let value = try? AIJSON.decode(Data(line)) { pending.append(value) }
        }
        condition.broadcast()
        condition.unlock()
    }

    func finish() {
        condition.lock(); ended = true; condition.broadcast(); condition.unlock()
    }

    func next(timeout: TimeInterval) -> AIJSON? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while pending.isEmpty && !ended && condition.wait(until: deadline) {}
        return pending.isEmpty ? nil : pending.removeFirst()
    }
}

private final class AIAuditChild: @unchecked Sendable {
    let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lines = AIAuditChildLines()
    private let reader: Thread

    init(directory: URL, maximumFileBytes: Int64? = nil) {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        var arguments = ["--ai-audit-ownership-helper", directory.path]
        if let maximumFileBytes { arguments.append(String(maximumFileBytes)) }
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO"] = "1"
        environment["MATCHSTICKS_DRIVER_STAION_TEST_ONLY"] = "helper-entry-only"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        reader = Thread { [output, lines] in
            while true {
                let data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                lines.feed(data)
            }
            lines.finish()
        }
    }

    func start() -> Bool {
        do {
            try process.run()
            try? output.fileHandleForWriting.close()
            try? input.fileHandleForReading.close()
            reader.start()
            return true
        } catch { return false }
    }

    func next(timeout: TimeInterval = 10) -> AIJSON? { lines.next(timeout: timeout) }

    func command(_ command: String) -> AIJSON? {
        guard process.isRunning else { return nil }
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
            return next()
        } catch { return nil }
    }

    func waitForExit(timeout: TimeInterval) -> Int32? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        return process.isRunning ? nil : process.terminationStatus
    }

    func quit() -> Int32? {
        _ = command("quit")
        try? input.fileHandleForWriting.close()
        if let status = waitForExit(timeout: 5) { return status }
        hardKill()
        return waitForExit(timeout: 3)
    }

    func hardKill() {
        guard process.isRunning else { return }
        #if os(Windows)
        process.terminate()
        #else
        _ = kill(process.processIdentifier, SIGKILL)
        #endif
        _ = waitForExit(timeout: 5)
        try? input.fileHandleForWriting.close()
    }

    deinit { hardKill() }
}

private func aiAuditLaunchPair(_ directory: URL, maximumFileBytes: Int64? = nil) -> (AIAuditChild, AIAuditChild, AIJSON, AIJSON)? {
    guard let first = Optional(AIAuditChild(directory: directory, maximumFileBytes: maximumFileBytes)),
          let second = Optional(AIAuditChild(directory: directory, maximumFileBytes: maximumFileBytes)) else { return nil }
    guard first.start(), second.start(), let openedFirst = first.next(), let openedSecond = second.next() else {
        first.hardKill(); second.hardKill(); return nil
    }
    return (first, second, openedFirst, openedSecond)
}

func aiAuditOwnershipProcessTests() {
    do {
        let directory = aiTempDirectory("audit-owner-processes")
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let (first, second, openedFirst, openedSecond) = aiAuditLaunchPair(directory) else {
            check(false, "both audit helper processes open")
            return
        }
        defer { first.hardKill(); second.hardKill() }
        check(openedFirst["ok"] == true && openedSecond["ok"] == true, "both process instances open the same directory")
        let healthy = [openedFirst, openedSecond].filter { $0["healthy"].boolValue == true }.count
        check(healthy == 1, "two processes elect exactly one writer (\(openedFirst), \(openedSecond))")
        let writer = openedFirst["healthy"].boolValue == true ? first : second
        let reader = openedFirst["healthy"].boolValue == true ? second : first
        let results = AIAuditOwnershipResults()
        let group = DispatchGroup()
        for (role, child) in [("writer", writer), ("reader", reader)] {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for index in 0..<40 {
                    let answer = child.command("append \(role)-\(index)")
                    if answer?["ok"] == true { results.add(role + "-written") } else { results.add(role + "-refused") }
                    if role == "reader" {
                        let snapshot = child.command("read")
                        if snapshot?["ok"] == true { results.add("reads") } else { results.add("read-failures") }
                    }
                }
                group.leave()
            }
        }
        check(group.wait(timeout: .now() + 30) == .success, "two process command streams finish concurrent appends and reads")
        check(results.value("writer-written") == 40 && results.value("reader-written") == 0
              && results.value("reader-refused") == 40,
              "the second process never reports an append success (\(results.value("writer-written"))/\(results.value("reader-written")))")
        check(results.value("reads") == 40 && results.value("read-failures") == 0,
              "the second process can read consistent snapshots while the owner writes")
        let page = reader.command("page")
        let exported = reader.command("export")
        check(page?["ok"] == true && page?["data"]["records"].arrayValue?.count == 40,
              "read-only desktop paging works while the first process still owns the log")
        check(exported?["ok"] == true && exported?["jsonl"].stringValue?.split(separator: "\n").count == 40,
              "read-only export works while the first process still owns the log")
        check(reader.quit() == 0 && writer.quit() == 0, "both processes exit normally")
        let raw = try Data(contentsOf: directory.appendingPathComponent(AIAuditLog.fileName))
        let lines = raw.split(separator: 0x0A)
        let records = lines.compactMap { try? AIJSON.decode(Data($0)) }
        check(lines.count == 40 && records.count == 40 && Set(records.map { $0["seq"].intValue }).count == 40,
              "the process regression leaves forty readable, uniquely numbered records (\(lines.count)/\(records.count))")
        guard let recovered = Optional(AIAuditChild(directory: directory)) else { return }
        check(recovered.start(), "a third process starts after normal exits")
        check(recovered.next()?["healthy"] == true, "normal process exit releases writer ownership")
        check(recovered.command("append after-normal-exit")?["ok"] == true, "the next process appends after normal exits")
        check(recovered.quit() == 0, "the recovery process exits normally")
    } catch { check(false, "the cross-process regression runs to the end (\(error))") }
}

func aiAuditOwnershipProcessRotationTests() {
    do {
        let directory = aiTempDirectory("audit-owner-process-rotation")
        defer { try? FileManager.default.removeItem(at: directory) }
        guard let (first, second, openedFirst, _) = aiAuditLaunchPair(directory, maximumFileBytes: 900) else {
            check(false, "the rotating audit helper processes open")
            return
        }
        defer { first.hardKill(); second.hardKill() }
        let writer = openedFirst["healthy"].boolValue == true ? first : second
        let reader = openedFirst["healthy"].boolValue == true ? second : first
        var accepted = 0
        var refused = 0
        var readFailures = 0
        for index in 0..<80 {
            if writer.command("append process-rotate-\(index)")?["ok"] == true { accepted += 1 }
            if reader.command("append forbidden-\(index)")?["ok"] == true { accepted += 1 } else { refused += 1 }
            if index % 4 == 0, reader.command("read")?["ok"] != true { readFailures += 1 }
        }
        check(accepted == 80 && refused == 80 && readFailures == 0
              && FileManager.default.fileExists(atPath: directory.appendingPathComponent(AIAuditLog.rotatedFileName).path),
              "one process rotates and writes while the other only reads (accepted=\(accepted), refused=\(refused), readFailures=\(readFailures))")
        let exported = reader.command("export")
        let jsonl = exported?["jsonl"].stringValue ?? ""
        check(exported?["ok"] == true && !jsonl.contains("forbidden-"),
              "the cross-process read-only export contains no refused record")
        check(reader.command("page")?["ok"] == true, "cross-process read-only paging survives rotation")
        check(reader.quit() == 0 && writer.quit() == 0, "the rotating process pair exits normally")
        var retained: [AIJSON] = []
        for name in [AIAuditLog.rotatedFileName, AIAuditLog.fileName] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            let lines = data.split(separator: 0x0A)
            let decoded = lines.compactMap { try? AIJSON.decode(Data($0)) }
            check(lines.count == decoded.count, "\(name) contains only complete JSONL records after two-process rotation")
            retained.append(contentsOf: decoded)
        }
        check(Set(retained.map { $0["seq"].intValue }).count == retained.count
              && retained.allSatisfy { $0["action"].stringValue?.hasPrefix("process-rotate-") == true },
              "all retained records are unique owner writes after process rotation")
        let reopened = AIAuditChild(directory: directory, maximumFileBytes: 900)
        defer { reopened.hardKill() }
        check(reopened.start() && reopened.next()?["healthy"] == true, "a writer reopens after cross-process rotation")
        let appended = reopened.command("append after-process-rotation")
        check(appended?["ok"] == true && appended?["seq"].intValue == 81,
              "the next process resumes at sequence 81 after rotation (\(String(describing: appended)))")
        check(reopened.quit() == 0, "the post-rotation writer exits normally")
    } catch { check(false, "the cross-process rotation regression runs to the end (\(error))") }
}

func aiAuditOwnershipProcessRecoveryTests() {
    let directory = aiTempDirectory("audit-owner-process-recovery")
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = AIAuditChild(directory: directory)
    defer { owner.hardKill() }
    guard owner.start(), owner.next()?["healthy"] == true else {
        check(false, "the abnormal-exit fixture acquires its first owner")
        return
    }
    check(owner.command("append before-crash")?["seq"].intValue == 1, "the first process writes a record before it is killed")
    owner.hardKill()
    check(owner.waitForExit(timeout: 0) != nil, "the first owner is reaped after its forced exit")

    let recovered = AIAuditChild(directory: directory)
    defer { recovered.hardKill() }
    check(recovered.start(), "a replacement process starts after the owner was killed")
    check(recovered.next()?["healthy"] == true, "forced process exit releases writer ownership without stale-lock cleanup")
    let appended = recovered.command("append after-crash")
    check(appended?["ok"] == true && appended?["seq"].intValue == 2,
          "the replacement appends sequence 2 after an abnormal exit (\(String(describing: appended)))")
    check(recovered.quit() == 0, "the replacement closes normally")

    let final = AIAuditChild(directory: directory)
    defer { final.hardKill() }
    check(final.start() && final.next()?["healthy"] == true, "a final reader-writer opens after both kinds of exit")
    let read = final.command("read")
    let actions = read?["records"].arrayValue?.compactMap { $0["action"].stringValue } ?? []
    check(read?["ok"] == true && actions == ["before-crash", "after-crash"],
          "both records survive forced exit and subsequent ownership recovery (\(actions))")
    check(final.quit() == 0, "the final process exits normally")
}
