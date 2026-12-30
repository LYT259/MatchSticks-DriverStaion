import DSCoreRoomBenchEvidence
import Foundation

// 独立证据机制：文件格式、严格 JSONL 解析、运行 SHA 解析与原子落盘。
// 格式对齐 5A 经验：证据目录只写新目录/空目录，离线复核只读证据目录、结果写另一个目录。

let indEvidenceSchemaVersion = 1
let indEvidenceDigestAlgorithm = "fnv1a64-bytes-v1"
let indEvidenceRequiredFiles = ["manifest.json", "events.jsonl", "assertions.jsonl",
                                "fault-timeline.json", "summary.json", "cleanup.json"]

let indKnownTraceEventTypes: Set<String> = [
    "scopeBegin", "scopeEnd", "traceStructureError",
    "scenarioBegin", "nodeCreated", "nodeCrashed", "nodeState",
    "linkChanged", "linkDownObserved",
    "faultInjected", "faultCleared",
    "netWrite", "netWriteOutcome", "netBlockStart", "netBlockEnd", "netDrop", "netDeliver", "netInject", "queueSnapshot",
    "msgDecision",
    "safetyOutput", "safetyStopTrigger",
    "estopMilestone", "blockProbe",
    "protocolVersionRejected",
    "memberTimeoutByHost",
    "checkpoint",
]

struct IndScenarioSpec {
    var id: String
    var category: String
    var seed: UInt64
    var timings: IndSimTimings
    var timingsLabel: String
    var params: [String: Any]
    var specificRules: [String]
    var runnerKey: String

    var allRuleIDs: [String] {
        specificRules + IndGlobalRules.allIDs
    }

    func paramStr(_ key: String) -> String? { params[key] as? String }
    func paramInt(_ key: String) -> Int? {
        if let n = params[key] as? NSNumber { return n.intValue }
        return params[key] as? Int
    }
    func paramInts(_ key: String) -> [Int] {
        if let a = params[key] as? [Int] { return a }
        return []
    }
    func paramStrings(_ key: String) -> [String] {
        if let a = params[key] as? [String] { return a }
        return []
    }

    var planJSON: [String: Any] {
        [
            "id": id, "category": category, "seed": NSNumber(value: seed),
            "timingsLabel": timingsLabel, "timings": timings.jsonObject,
            "params": params, "expectedRuleIDs": allRuleIDs,
        ]
    }
}

enum IndScenarioCatalog {
    static let fullMatrixCatalogID = "adr0031-independent-matrix-v1"
    static let cohortCatalogID = "ind-passing-cohort-v1"

    static func specs(forCatalog catalogID: String) -> [IndScenarioSpec]? {
        switch catalogID {
        case fullMatrixCatalogID: return IndMatrixCatalog.fullSpecs()
        case cohortCatalogID: return IndMatrixCatalog.cohortSpecs()
        case IndP4ProductionCatalog.syncCatalogID: return IndP4ProductionCatalog.specs()
        case IndP4ProductionCatalog.asyncCatalogID: return IndP4ProductionCatalog.specs()
        default: return nil
        }
    }
}

struct IndAssertionRecord {
    var scenario: String
    var result: IndRuleResult

    var jsonObject: [String: Any] {
        var obj = result.jsonObject
        obj["scenario"] = scenario
        return obj
    }

    static func makeJSONL(_ records: [IndAssertionRecord]) -> Data {
        var data = Data()
        for record in records {
            data.append(indCanonicalJSONLine(record.jsonObject))
            data.append(10)
        }
        return data
    }

    static func parseJSONL(_ data: Data, expectedLineCountHint: Int?) -> (records: [IndAssertionRecord]?, problems: [(String, String)]) {
        var problems: [(String, String)] = []
        guard !data.isEmpty, data.last == 10 else {
            return (nil, [("EVIDENCE-JSONL-INCOMPLETE", "assertions.jsonl empty or missing trailing newline")])
        }
        var body = data
        body.removeLast()
        let rawLines = body.split(separator: 10, omittingEmptySubsequences: false)
        var records: [IndAssertionRecord] = []
        for (index, lineSub) in rawLines.enumerated() {
            if lineSub.isEmpty {
                problems.append(("EVIDENCE-JSONL-EMPTY-LINE", "assertions.jsonl line \(index + 1) is empty"))
                continue
            }
            let lineData = Data(lineSub)
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let scenario = IndStrict.text(obj, "scenario"),
                  let ruleID = IndStrict.text(obj, "ruleID"),
                  let status = IndStrict.text(obj, "status"),
                  ["passed", "failed", "unverified"].contains(status),
                  let detail = IndStrict.text(obj, "detail"),
                  let seqArr = IndStrict.array(obj, "evidenceSeqs") else {
                problems.append(("EVIDENCE-ASSERTION-FIELDS", "assertions.jsonl line \(index + 1) has invalid or missing typed fields"))
                continue
            }
            var seqs: [Int] = []
            var seqOK = true
            for item in seqArr {
                guard let u = EvidenceValue.unsignedInteger(item), u <= UInt64(Int.max) else { seqOK = false; break }
                seqs.append(Int(u))
            }
            if !seqOK {
                problems.append(("EVIDENCE-ASSERTION-SEQ-TYPE", "assertions.jsonl line \(index + 1) evidenceSeqs has non-uint"))
                continue
            }
            records.append(IndAssertionRecord(scenario: scenario, result: IndRuleResult(ruleID, status: status, detail: detail, evidenceSeqs: seqs)))
        }
        if let hint = expectedLineCountHint, rawLines.count != hint {
            problems.append(("EVIDENCE-ASSERTION-COUNT-MISMATCH", "assertions.jsonl line count \(rawLines.count) != expected hint \(hint)"))
        }
        return (problems.isEmpty ? records : nil, problems)
    }
}

enum IndEventSchema {
    // 每种事件必须存在的字段及读取类型，证据字段被改成字符串/布尔/负数时在这里就拦下
    static func validate(_ e: IndTraceEvent, lineIndex: Int) -> String? {
        switch e.type {
        case "scopeBegin":
            guard e.int("scopeID") != nil, e.int("parentScope") != nil, e.text("kind") != nil, e.text("label") != nil else { return "scopeBegin fields" }
        case "scopeEnd":
            guard e.int("closedScope") != nil else { return "scopeEnd fields" }
        case "nodeCreated":
            guard e.uint("node") != nil, e.text("membershipID") != nil, e.signed("deviceClockOffsetNs") != nil else { return "nodeCreated fields" }
        case "nodeState":
            guard e.uint("node") != nil, e.text("stage") != nil, e.flag("localEnabled") != nil,
                  e.flag("estopLatched") != nil, e.uint("revision") != nil else { return "nodeState basic fields" }
        case "linkChanged":
            guard e.uint("member") != nil, let lk = e.text("linkKind"), IndLinkKind(rawValue: lk) != nil,
                  e.uint("instanceID") != nil, e.flag("available") != nil, e.flag("physicalUp") != nil else { return "linkChanged fields" }
        case "faultInjected":
            guard e.text("faultID") != nil, e.text("faultKind") != nil, e.text("target") != nil,
                  e.fields["parameters"] is [String: Any] else { return "faultInjected fields" }
        case "faultCleared":
            guard e.text("faultKind") != nil else { return "faultCleared fields" }
            if let fid = e.fields["faultID"], !(fid is String) { return "faultCleared faultID type" }
        case "netWrite":
            guard e.int("itemID") != nil, e.uint("node") != nil, e.uint("to") != nil,
                  e.text("linkKind") != nil, e.uint("linkInstanceID") != nil,
                  e.text("bytesHex") != nil, e.uint("byteCount") != nil, e.text("payloadDigest") != nil,
                  e.text("msgKind") != nil, e.flag("criticalHint") != nil, e.uint("deviceClockNs") != nil else { return "netWrite fields" }
        case "netWriteOutcome":
            guard e.int("itemID") != nil, e.flag("acceptedByLink") != nil, e.flag("held") != nil,
                  e.uint("scheduledCopies") != nil, e.flag("queueOverflow") != nil else { return "netWriteOutcome fields" }
            if let v = e.fields["immediateDrop"], !(v is NSNull) && !(v is String) { return "netWriteOutcome immediateDrop type" }
        case "netBlockStart":
            guard e.uint("node") != nil, e.uint("to") != nil, e.text("linkKind") != nil,
                  e.uint("linkInstanceID") != nil, e.text("mode") != nil, e.uint("deviceClockNs") != nil else { return "netBlockStart fields" }
        case "netBlockEnd":
            guard e.uint("node") != nil, e.text("linkKind") != nil, e.flag("released") != nil else { return "netBlockEnd fields" }
        case "netDrop":
            guard e.int("itemID") != nil, e.text("reason") != nil else { return "netDrop fields" }
        case "netDeliver":
            guard e.int("itemID") != nil, e.uint("copyIndex") != nil, e.uint("from") != nil, e.uint("to") != nil,
                  e.text("linkKind") != nil, e.uint("linkInstanceID") != nil, e.text("payloadDigest") != nil,
                  e.uint("sentSimTimeNs") != nil, e.uint("recvSimTimeNs") != nil,
                  e.uint("sentDeviceClockNs") != nil, e.uint("recvDeviceClockNs") != nil,
                  e.text("sourceKind") != nil else { return "netDeliver fields" }
        case "netInject":
            guard e.int("itemID") != nil, e.uint("node") != nil, e.uint("target") != nil,
                  e.text("linkKind") != nil, e.uint("linkInstanceID") != nil, e.text("bytesHex") != nil else { return "netInject fields" }
        case "queueSnapshot":
            guard e.int("pendingCopies") != nil else { return "queueSnapshot fields" }
        case "msgDecision":
            guard e.uint("node") != nil, e.text("decision") != nil, e.text("msgKind") != nil, e.text("reason") != nil,
                  e.uint("deviceClockNs") != nil else { return "msgDecision fields" }
            if let mk = e.fields["messageKey"], !(mk is NSNull) && !(mk is String) { return "msgDecision messageKey type" }
        case "safetyOutput":
            guard e.uint("node") != nil, e.text("kind") != nil, e.text("reason") != nil,
                  e.uint("deviceClockNs") != nil, e.flag("enabledAfter") != nil, e.flag("latchedAfter") != nil else { return "safetyOutput fields" }
        case "estopMilestone":
            guard e.uint("node") != nil, e.text("stage") != nil, e.text("incidentID") != nil,
                  e.uint("deviceClockNs") != nil else { return "estopMilestone fields" }
            if let v = e.fields["isNew"], !(v is NSNull) && EvidenceValue.flag(v) == nil { return "estopMilestone isNew type" }
        case "checkpoint":
            guard e.text("checkpoint") != nil else { return "checkpoint fields" }
        case "blockProbe":
            guard e.uint("writer") != nil, e.flag("latched") != nil, e.flag("enabled") != nil, e.flag("aborted") != nil else { return "blockProbe fields" }
        case "protocolVersionRejected":
            guard e.uint("node") != nil, e.uint("peer") != nil, e.uint("receivedVersion") != nil else { return "protocolVersionRejected fields" }
        case "safetyStopTrigger", "linkDownObserved", "inboundInstanceInfo", "nodeCrashed", "memberTimeoutByHost", "scenarioBegin":
            break
        case "traceStructureError":
            break
        default:
            return "unknown event type '\(e.type)' at line \(lineIndex)"
        }
        if !indKnownTraceEventTypes.contains(e.type) {
            return "unregistered event type \(e.type) at line \(lineIndex)"
        }
        return nil
    }
}

enum IndEventJSONL {
    static func serialize(_ events: [IndTraceEvent]) -> Data {
        var data = Data()
        data.reserveCapacity(events.count * 320)
        for event in events {
            data.append(indCanonicalJSONLine(event.jsonObject()))
            data.append(10)
        }
        return data
    }

    static func parse(_ data: Data) -> (events: [IndTraceEvent], problems: [(rule: String, detail: String)]) {
        var problems: [(String, String)] = []
        var events: [IndTraceEvent] = []
        guard !data.isEmpty else { return ([], [("EVIDENCE-EVENTS-EMPTY", "events.jsonl is empty")]) }
        guard data.last == 10 else {
            return ([], [("EVIDENCE-TRAILING-LINE-INCOMPLETE", "events.jsonl does not end with newline (partial last line)")])
        }
        var body = data
        body.removeLast()
        let rawLines = body.split(separator: 10, omittingEmptySubsequences: false)
        for (index, lineSub) in rawLines.enumerated() {
            if lineSub.isEmpty {
                problems.append(("EVIDENCE-JSONL-EMPTY-LINE", "events.jsonl line \(index + 1) is empty"))
                continue
            }
            let lineData = Data(lineSub)
            guard let raw = try? JSONSerialization.jsonObject(with: lineData), let obj = raw as? [String: Any] else {
                problems.append(("EVIDENCE-JSONL-UNPARSEABLE", "events.jsonl line \(index + 1) is not a JSON object"))
                continue
            }
            guard let seq = IndStrict.int(obj, "seq"), let scenario = IndStrict.text(obj, "scenario"),
                  let scope = IndStrict.int(obj, "scope"), let simTime = EvidenceValue.timestamp(obj["simTimeNs"]),
                  let type = IndStrict.text(obj, "type") else {
                problems.append(("EVIDENCE-EVENT-HEADER-FIELDS", "events.jsonl line \(index + 1) header fields invalid/missing"))
                continue
            }
            var fields = obj
            for k in indTraceReservedKeys { fields.removeValue(forKey: k) }
            let event = IndTraceEvent(seq: seq, scenario: scenario, scope: scope, simTimeNs: simTime, type: type, fields: fields)
            if let schemaErr = IndEventSchema.validate(event, lineIndex: index + 1) {
                problems.append(("EVIDENCE-EVENT-SCHEMA", schemaErr))
            }
            events.append(event)
        }
        if let problem = problems.first, events.isEmpty {
            _ = problem
        }
        return (events, problems)
    }
}

func indCanonicalJSONString(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let str = String(data: data, encoding: .utf8) else { return "<invalid-json>" }
    return str
}

enum IndRunIdentity {
    static func gitSHA() -> (sha: String, source: String) {
        // #filePath 必须在词法上写在证据实现文件里，默认参数放在调用点展开会拿到调用方文件
        resolveGitSHA(sourceFilePath: #filePath,
                      cwd: FileManager.default.currentDirectoryPath,
                      env: ProcessInfo.processInfo.environment)
    }

    /// 证据提交身份：显式 MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA 与 GITHUB_SHA 仍最高优先；
    /// git 身份先看源码树（sourceFilePath 所在目录逐级上溯），再退到进程工作目录（cwd 逐级上溯）。
    /// 两处都读不到可靠提交时返回 ("unknown", "unavailable")——绝不伪造，也不把 cwd 所在工作树的提交记成源码提交。
    static func resolveGitSHA(sourceFilePath: String, cwd: String, env: [String: String]) -> (sha: String, source: String) {
        if let forced = env["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA"], isHexSHA(forced) {
            return (forced.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "env-explicit")
        }
        if let gh = env["GITHUB_SHA"], isHexSHA(gh) {
            return (gh.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "github-actions-env")
        }
        var fileDir = URL(fileURLWithPath: sourceFilePath, isDirectory: false).deletingLastPathComponent()
        for _ in 0..<10 {
            if let sha = readGitSHA(atWorkTree: fileDir.path) { return (sha, "git-source-tree") }
            let parent = fileDir.deletingLastPathComponent()
            if parent.path == fileDir.path { break }
            fileDir = parent
        }
        var dir = URL(fileURLWithPath: cwd, isDirectory: true)
        for _ in 0..<10 {
            if let sha = readGitSHA(atWorkTree: dir.path) { return (sha, "git-worktree") }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return ("unknown", "unavailable")
    }

    private static func isHexSHA(_ s: String) -> Bool {
        let chars = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (chars.count == 40 || chars.count == 64) && chars.allSatisfy { $0.isHexDigit }
    }

    /// 只读文件解析工作树的 HEAD（不执行 git 命令）：支持 .git 目录、gitdir: 指针文件（绝对或相对路径）、
    /// commondir 公共目录、松散 ref 与 packed-refs。解析失败返回 nil，由调用方决定上溯或回退。
    static func readGitSHA(atWorkTree root: String) -> String? {
        let gitPath = (root as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir) else { return nil }
        let gitDir: String
        if isDir.boolValue {
            gitDir = gitPath
        } else {
            guard let text = try? String(contentsOfFile: gitPath, encoding: .utf8),
                  text.hasPrefix("gitdir:") else { return nil }
            var path = String(text.dropFirst("gitdir:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.hasPrefix("/") {
                path = (root as NSString).appendingPathComponent(path)
            }
            gitDir = (path as NSString).standardizingPath
        }
        var commonDir = gitDir
        let commonFile = (gitDir as NSString).appendingPathComponent("commondir")
        if let common = try? String(contentsOfFile: commonFile, encoding: .utf8) {
            var commonPath = common.trimmingCharacters(in: .whitespacesAndNewlines)
            if !commonPath.hasPrefix("/") { commonPath = ((gitDir as NSString).appendingPathComponent(commonPath) as NSString).standardizingPath }
            commonDir = commonPath
        }
        guard let headRaw = try? String(contentsOfFile: (gitDir as NSString).appendingPathComponent("HEAD"), encoding: .utf8) else { return nil }
        let head = headRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isHexSHA(head) { return head.lowercased() }
        guard head.hasPrefix("ref: ") else { return nil }
        let refName = String(head.dropFirst("ref: ".count))
        for baseDir in [gitDir, commonDir] {
            let looseRef = (baseDir as NSString).appendingPathComponent(refName)
            if let shaText = try? String(contentsOfFile: looseRef, encoding: .utf8) {
                let candidate = shaText.trimmingCharacters(in: .whitespacesAndNewlines)
                if isHexSHA(candidate) { return candidate.lowercased() }
            }
        }
        for packedDir in [commonDir, gitDir] {
            let packedPath = (packedDir as NSString).appendingPathComponent("packed-refs")
            if let packed = try? String(contentsOfFile: packedPath, encoding: .utf8) {
                for line in packed.split(separator: "\n") where !line.hasPrefix("#") && !line.hasPrefix("^") {
                    let parts = line.split(separator: " ")
                    if parts.count == 2, String(parts[1]) == refName, isHexSHA(String(parts[0])) {
                        return String(parts[0]).lowercased()
                    }
                }
            }
        }
        return nil
    }

    static func platformName() -> String {
        #if os(macOS)
        return "macOS"
        #elseif os(Linux)
        return "linux"
        #elseif os(Windows)
        return "windows"
        #else
        return "other"
        #endif
    }

    static func buildConfig() -> String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }
}

enum IndEvidenceWriter {
    static func writeFile(_ data: Data, name: String, into dir: String) throws {
        let path = (dir as NSString).appendingPathComponent(name)
        try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
    }

    static func writeJSON(_ object: Any, name: String, into dir: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try writeFile(data, name: name, into: dir)
    }

    static func prepareFreshDirectory(_ dir: String) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? ["<unreadable>"]
            if !contents.isEmpty {
                throw NSError(domain: "IndEvidence", code: 1, userInfo: [NSLocalizedDescriptionKey: "evidence directory not empty: \(dir)"])
            }
        } else {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
    }

    static func writeBundle(dir: String,
                            manifest: [String: Any],
                            eventsData: Data,
                            assertionsData: Data,
                            faultTimeline: [String: Any],
                            summary: [String: Any],
                            cleanup: [String: Any]) throws {
        try prepareFreshDirectory(dir)
        try writeJSON(manifest, name: "manifest.json", into: dir)
        try writeFile(eventsData, name: "events.jsonl", into: dir)
        try writeFile(assertionsData, name: "assertions.jsonl", into: dir)
        try writeJSON(faultTimeline, name: "fault-timeline.json", into: dir)
        try writeJSON(cleanup, name: "cleanup.json", into: dir)
        try writeJSON(summary, name: "summary.json", into: dir)
    }
}
