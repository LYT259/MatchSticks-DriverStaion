import Foundation
import DSCore

func runAIAuditSequenceRecovery405Tests() {
    runTest("aiAuditSequenceRecovery405Legacy", aiAuditSequenceRecovery405LegacyTests)
    runTest("aiAuditSequenceRecovery405Edges", aiAuditSequenceRecovery405EdgeTests)
    runTest("aiAuditSequenceRecovery405Limit", aiAuditSequenceRecovery405LimitTests)
    runTest("aiAuditSequenceRecovery405Large", aiAuditSequenceRecovery405LargeTests)
}

private func ai405Line(_ sequence: Int64, _ prefix: String = "event") -> Data {
    let record = AIAuditRecord(sequence: sequence, timestamp: Date(timeIntervalSince1970: 1_000),
                               sessionID: "s", action: "\(prefix)-\(sequence)", parameters: .null,
                               decision: .event, errorCode: nil, reason: nil)
    return AIJSON.encodeLine(record.json)
}

private func ai405Data(_ sequences: any Sequence<Int64>, prefix: String = "event") -> Data {
    var data = Data()
    for sequence in sequences { data.append(ai405Line(sequence, prefix)) }
    return data
}

private func ai405Directory(_ root: URL, _ name: String) throws -> URL {
    let directory = root.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func ai405Record(_ action: String = "next") -> AIAuditRecord {
    AIAuditRecord(sequence: 0, timestamp: Date(timeIntervalSince1970: 0), sessionID: "s", action: action,
                  parameters: .null, decision: .event, errorCode: nil, reason: nil)
}

private func ai405PageActions(_ log: AIAuditLog) throws -> (actions: [String], pages: Int, terminated: Bool) {
    var before: Int64?
    var actions: [String] = []
    var pages = 0
    while true {
        let page = try log.desktopPage(before: before, limit: 100, export: pages % 2 == 1)
        if pages % 2 == 1 {
            for line in (page["jsonl"].stringValue ?? "").split(separator: "\n") {
                if let value = try? AIJSON.decode(Data(line.utf8)), let action = value["action"].stringValue {
                    actions.append(action)
                }
            }
        } else {
            actions.append(contentsOf: page["records"].arrayValue?.compactMap { $0["action"].stringValue } ?? [])
        }
        pages += 1
        guard let next = page["nextBefore"].intValue else { return (actions, pages, true) }
        guard pages <= 100 else { return (actions, pages, false) }
        before = next
    }
}

func aiAuditSequenceRecovery405LegacyTests() {
    do {
        let root = aiTempDirectory("audit-405-legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try ai405Directory(root, "legacy")
        let backup = ai405Data(Array(1...1200).map(Int64.init), prefix: "backup")
        var live = ai405Line(1201, "live-high")
        live.append(ai405Data(Array(1...900).map(Int64.init), prefix: "live"))
        check(live.count > 65_536, "the independent fixture's live file exceeds the old 64 KiB tail window (\(live.count) bytes)")
        try backup.write(to: directory.appendingPathComponent(AIAuditLog.rotatedFileName))
        try live.write(to: directory.appendingPathComponent(AIAuditLog.fileName))

        let log = try AIAuditLog(directory: directory)
        let initial = try log.read(AIAuditLog.Query(newestFirst: false))
        check(initial.count == 2_101 && initial.map(\.sequence).max() == 1_201,
              "opening reads both legacy files and sees the high sequence at the front (\(initial.count) records)")
        var next = ai405Record("after-upgrade")
        check(log.append(&next) && next.sequence == 1_202,
              "the first post-upgrade append takes 1202, not a duplicate 1201 (got \(next.sequence))")
        check(try Data(contentsOf: log.rotatedFileURL) == backup
              && Data(contentsOf: log.fileURL).starts(with: live),
              "upgrade preserves every existing byte and only appends the new record")
        let paged = try ai405PageActions(log)
        let expectedActions = Set(initial.map(\.action) + [next.action])
        check(paged.terminated && paged.actions.count == 2_102 && Set(paged.actions) == expectedActions,
              "desktop paging and alternating export return every old duplicate without renumbering (pages=\(paged.pages), records=\(paged.actions.count))")
        log.close()

        let reopened = try AIAuditLog(directory: directory)
        defer { reopened.close() }
        var afterReopen = ai405Record("after-reopen")
        check(reopened.append(&afterReopen) && afterReopen.sequence == 1_203,
              "reopening retains the recovered high-water mark (got \(afterReopen.sequence))")
        check(try Data(contentsOf: reopened.rotatedFileURL) == backup
              && Data(contentsOf: reopened.fileURL).starts(with: live),
              "reopen does not rewrite, delete, or reorder either legacy file")
    } catch { check(false, "the #405 legacy fixture runs to the end (\(error))") }
}

func aiAuditSequenceRecovery405EdgeTests() {
    do {
        let root = aiTempDirectory("audit-405-edges")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default

        let empty = try ai405Directory(root, "empty")
        try Data().write(to: empty.appendingPathComponent(AIAuditLog.rotatedFileName))
        try Data().write(to: empty.appendingPathComponent(AIAuditLog.fileName))
        let emptyLog = try AIAuditLog(directory: empty)
        var first = ai405Record("first")
        check(emptyLog.append(&first) && first.sequence == 1, "two empty retained files still start at sequence 1")
        emptyLog.close()

        let torn = try ai405Directory(root, "torn")
        var tornLive = ai405Line(7_000, "high")
        tornLive.append(ai405Data(Array(1...1_000).map(Int64.init), prefix: "ordinary"))
        tornLive.append(Data("{\"seq\":9000,\"ti".utf8))
        check(tornLive.count > 65_536, "the malformed-tail fixture exceeds the old tail window")
        try tornLive.write(to: torn.appendingPathComponent(AIAuditLog.fileName))
        let tornLog = try AIAuditLog(directory: torn)
        var afterTorn = ai405Record("after-torn")
        check(tornLog.append(&afterTorn) && afterTorn.sequence == 7_001,
              "a malformed tail does not hide the valid high sequence or donate its own incomplete sequence (got \(afterTorn.sequence))")
        let records = try tornLog.read(AIAuditLog.Query(newestFirst: false))
        check(records.count == 1_002 && records.last?.sequence == 7_001,
              "the torn line remains non-decodable while old and new complete records stay readable")
        tornLog.close()

        let backupHigh = try ai405Directory(root, "backup-high")
        var backup = ai405Line(8_000, "backup-high")
        backup.append(ai405Data(Array(1...1_000).map(Int64.init), prefix: "backup-low"))
        try backup.write(to: backupHigh.appendingPathComponent(AIAuditLog.rotatedFileName))
        try ai405Data(Array(2_000...2_100).map(Int64.init), prefix: "live")
            .write(to: backupHigh.appendingPathComponent(AIAuditLog.fileName))
        let backupLog = try AIAuditLog(directory: backupHigh)
        var afterBackup = ai405Record("after-backup-high")
        check(backupLog.append(&afterBackup) && afterBackup.sequence == 8_001,
              "a high sequence at the front of the rotated file also participates in recovery")
        check(try Data(contentsOf: backupLog.rotatedFileURL) == backup,
              "scanning the rotated file is strictly read-only")
        backupLog.close()

        let missing = try ai405Directory(root, "missing-live")
        try ai405Line(50).write(to: missing.appendingPathComponent(AIAuditLog.rotatedFileName))
        let missingLog = try AIAuditLog(directory: missing)
        var afterMissing = ai405Record()
        check(missingLog.append(&afterMissing) && afterMissing.sequence == 51,
              "a missing current file still resumes after the backup")
        missingLog.close()
        check(manager.fileExists(atPath: missing.appendingPathComponent(AIAuditLog.fileName).path),
              "opening a writer creates only the missing current file")
    } catch { check(false, "the #405 edge fixtures run to the end (\(error))") }
}

func aiAuditSequenceRecovery405LimitTests() {
    do {
        let root = aiTempDirectory("audit-405-limit")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["live", "backup"] {
            let directory = try ai405Directory(root, name)
            var highFirst = ai405Line(Int64.max, "maximum")
            highFirst.append(ai405Data(Array(1...1_000).map(Int64.init), prefix: "low"))
            check(highFirst.count > 65_536, "the \(name) limit fixture exceeds the old tail window")
            if name == "live" {
                try highFirst.write(to: directory.appendingPathComponent(AIAuditLog.fileName))
            } else {
                try highFirst.write(to: directory.appendingPathComponent(AIAuditLog.rotatedFileName))
                try ai405Line(10).write(to: directory.appendingPathComponent(AIAuditLog.fileName))
            }
            let log = try AIAuditLog(directory: directory)
            var refused = ai405Record("must-not-wrap")
            check(!log.isWriteHealthy && log.lastWriteFailure == .cannotWrite("sequence_exhausted")
                  && !log.append(&refused),
                  "Int64.max at the front of the \(name) file exhausts the sequence instead of wrapping")
            if name == "live" {
                check(try Data(contentsOf: log.fileURL) == highFirst, "the exhausted live file remains byte for byte unchanged")
            } else {
                check(try Data(contentsOf: log.rotatedFileURL) == highFirst
                      && Data(contentsOf: log.fileURL) == ai405Line(10),
                      "the exhausted backup and live files remain byte for byte unchanged")
            }
            log.close()
        }
    } catch { check(false, "the #405 sequence-limit fixtures run to the end (\(error))") }
}

func aiAuditSequenceRecovery405LargeTests() {
    do {
        let root = aiTempDirectory("audit-405-large")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try ai405Directory(root, "large")
        var large = ai405Line(9_000_000, "large-high")
        var sequence: Int64 = 1
        while large.count < 8 * 1024 * 1024 {
            large.append(ai405Line(sequence, "bulk"))
            sequence += 1
        }
        try large.write(to: directory.appendingPathComponent(AIAuditLog.fileName))
        let started = DispatchTime.now()
        let log = try AIAuditLog(directory: directory)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        print("  #405 大文件恢复：\(large.count) bytes，\(sequence - 1) 条低号记录，\(elapsed)s")
        var next = ai405Record("after-large")
        check(log.append(&next) && next.sequence == 9_000_001,
              "an 8 MiB legacy file recovers its front high sequence (records scanned=\(sequence - 1), seconds=\(elapsed))")
        check(elapsed < 10, "whole-file recovery is linear and completes within the generous ten-second test budget (\(elapsed)s)")
        check(try Data(contentsOf: log.fileURL).starts(with: large),
              "large-file recovery appends without rewriting the existing payload")
        log.close()
        let reopened = try AIAuditLog(directory: directory)
        var final = ai405Record("after-large-reopen")
        check(reopened.append(&final) && final.sequence == 9_000_002,
              "large-file recovery remains stable across another reopen")
        reopened.close()
    } catch { check(false, "the #405 large-file fixture runs to the end (\(error))") }
}
