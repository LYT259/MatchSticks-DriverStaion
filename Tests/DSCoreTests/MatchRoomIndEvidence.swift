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
    /// 可信证据来源白名单：干净且 HEAD 未在构建后移动的源码树、显式受信环境变量、测试代码显式注入的夹具。
    /// cwd 所在仓库（git-worktree）、构建后 HEAD 漂移（stale-after-build）、脏工作树（dirty-worktree）与不可用（unavailable）一律不可信。
    static let trustedEvidenceSources: Set<String> = [
        "git-source-tree", "env-explicit", "github-actions-env", "explicit-test-fixture",
    ]

    static func isTrustedEvidenceSource(_ source: String) -> Bool {
        trustedEvidenceSources.contains(source)
    }

    static func gitSHA() -> (sha: String, source: String) {
        // #filePath 必须在词法上写在证据实现文件里，默认参数放在调用点展开会拿到调用方文件
        liveIdentity
    }

    private static let liveIdentity: (sha: String, source: String) = resolveGitSHA(
        sourceFilePath: #filePath,
        cwd: FileManager.default.currentDirectoryPath,
        env: ProcessInfo.processInfo.environment
    )

    /// 证据提交身份：显式 MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA 与 GITHUB_SHA 最高优先；否则只看源码树（sourceFilePath 上溯）。
    /// cwd 形参仅为兼容既有调用签名保留，绝不用于查找 Git 工作树或借用其提交；找不到可靠归属时返回 ("unknown", "unavailable")。
    /// 源码树 HEAD / 松散 ref / packed-refs 在可执行文件构建后被移动时返回 ("unknown", "stale-after-build")；
    /// 源码树存在未提交跟踪文件改动（或 index 无法核验）时返回 ("unknown", "dirty-worktree")。
    static func resolveGitSHA(sourceFilePath: String, cwd: String, env: [String: String],
                              executablePath: String? = nil) -> (sha: String, source: String) {
        if let forced = env["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA"], isHexSHA(forced) {
            return (forced.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "env-explicit")
        }
        if let gh = env["GITHUB_SHA"], isHexSHA(gh) {
            return (gh.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), "github-actions-env")
        }
        return resolveSourceTreeGitSHA(sourceFilePath: sourceFilePath, executablePath: executablePath)
    }

    /// 仅依据源码树归属提交（不读 env、不读 cwd）。只有 HEAD/ref 未在二进制构建后移动、index 可解析且跟踪文件内容与 index 一致时返回 git-source-tree。
    static func resolveSourceTreeGitSHA(sourceFilePath: String, executablePath: String? = nil) -> (sha: String, source: String) {
        let fm = FileManager.default
        var fileDir = URL(fileURLWithPath: sourceFilePath, isDirectory: false)
            .deletingLastPathComponent().standardizedFileURL
        var dirIsDir: ObjCBool = false
        guard fm.fileExists(atPath: fileDir.path, isDirectory: &dirIsDir), dirIsDir.boolValue else {
            return ("unknown", "unavailable")
        }
        var root: String?
        var layout: (gitDir: String, commonDir: String)?
        for _ in 0..<10 {
            if let l = gitLayout(atWorkTree: fileDir.path) {
                root = fileDir.path
                layout = l
                break
            }
            let parent = fileDir.deletingLastPathComponent()
            if parent.path == fileDir.path { break }
            fileDir = parent
        }
        guard let workTreeRoot = root, let git = layout,
              let binaryMtime = executableModificationDate(executablePath: executablePath),
              let headInfo = readHeadInfo(atWorkTree: workTreeRoot, layout: git),
              isHexSHA(headInfo.sha) else {
            return ("unknown", "unavailable")
        }
        let tolerance: TimeInterval = 0.05
        if headInfo.headMtime.timeIntervalSince(binaryMtime) > tolerance
            || headInfo.refMtime.timeIntervalSince(binaryMtime) > tolerance {
            return ("unknown", "stale-after-build")
        }
        if workTreeHasUncommittedChanges(workTreeRoot: workTreeRoot, gitDir: git.gitDir) {
            return ("unknown", "dirty-worktree")
        }
        return (headInfo.sha, "git-source-tree")
    }

    private static func isHexSHA(_ s: String) -> Bool {
        let chars = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (chars.count == 40 || chars.count == 64) && chars.allSatisfy { $0.isHexDigit }
    }

    private static func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private static func executableModificationDate(executablePath: String?) -> Date? {
        let fm = FileManager.default
        if let explicit = executablePath, !explicit.isEmpty {
            return resolvedFileURLPath(explicit, fm: fm).flatMap { modificationDate(of: $0) }
        }
        var candidates: [String] = []
        if let p = Bundle.main.executablePath, !p.isEmpty { candidates.append(p) }
        #if os(Linux)
        if let p = try? fm.destinationOfSymbolicLink(atPath: "/proc/self/exe"), !p.isEmpty {
            candidates.insert(p, at: 0)
        }
        #endif
        if let p = CommandLine.arguments.first, !p.isEmpty { candidates.append(p) }
        for candidate in candidates {
            if let resolved = resolvedFileURLPath(candidate, fm: fm), let d = modificationDate(of: resolved) {
                return d
            }
        }
        return nil
    }

    private static func resolvedFileURLPath(_ rawPath: String, fm: FileManager) -> String? {
        var path = rawPath
        if !(path as NSString).isAbsolutePath {
            if path.contains("/") || path.contains("\\") {
                path = (fm.currentDirectoryPath as NSString).appendingPathComponent(path)
            } else if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
                for dir in pathEnv.split(separator: ":").map(String.init) where !dir.isEmpty {
                    let full = (dir as NSString).appendingPathComponent(path)
                    if fm.isExecutableFile(atPath: full) {
                        path = full
                        break
                    }
                }
            }
        }
        guard fm.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func gitLayout(atWorkTree root: String) -> (gitDir: String, commonDir: String)? {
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
            if !(path as NSString).isAbsolutePath {
                path = (root as NSString).appendingPathComponent(path)
            }
            gitDir = (path as NSString).standardizingPath
        }
        var commonDir = gitDir
        let commonFile = (gitDir as NSString).appendingPathComponent("commondir")
        if let common = try? String(contentsOfFile: commonFile, encoding: .utf8) {
            var commonPath = common.trimmingCharacters(in: .whitespacesAndNewlines)
            if !(commonPath as NSString).isAbsolutePath {
                commonPath = ((gitDir as NSString).appendingPathComponent(commonPath) as NSString).standardizingPath
            }
            commonDir = commonPath
        }
        return (gitDir, commonDir)
    }

    private struct HeadInfo {
        let sha: String
        let headMtime: Date
        let refMtime: Date
    }

    private static func readHeadInfo(atWorkTree root: String, layout: (gitDir: String, commonDir: String)) -> HeadInfo? {
        let headPath = (layout.gitDir as NSString).appendingPathComponent("HEAD")
        guard let headRaw = try? String(contentsOfFile: headPath, encoding: .utf8),
              let headMtime = modificationDate(of: headPath) else { return nil }
        let head = headRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isHexSHA(head) {
            return HeadInfo(sha: head.lowercased(), headMtime: headMtime, refMtime: headMtime)
        }
        guard head.hasPrefix("ref: ") else { return nil }
        let refName = String(head.dropFirst("ref: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refName.isEmpty, !refName.hasPrefix("/"), !refName.contains(".."), !refName.contains("\\") else { return nil }
        for baseDir in [layout.gitDir, layout.commonDir] {
            let looseRef = (baseDir as NSString).appendingPathComponent(refName)
            if let shaText = try? String(contentsOfFile: looseRef, encoding: .utf8) {
                let candidate = shaText.trimmingCharacters(in: .whitespacesAndNewlines)
                if isHexSHA(candidate), let mtime = modificationDate(of: looseRef) {
                    return HeadInfo(sha: candidate.lowercased(), headMtime: headMtime, refMtime: mtime)
                }
            }
        }
        for packedDir in [layout.commonDir, layout.gitDir] {
            let packedPath = (packedDir as NSString).appendingPathComponent("packed-refs")
            if let packed = try? String(contentsOfFile: packedPath, encoding: .utf8),
               let mtime = modificationDate(of: packedPath) {
                for line in packed.split(separator: "\n") where !line.hasPrefix("#") && !line.hasPrefix("^") {
                    let parts = line.split(separator: " ")
                    if parts.count == 2, String(parts[1]) == refName, isHexSHA(String(parts[0])) {
                        return HeadInfo(sha: String(parts[0]).lowercased(), headMtime: headMtime, refMtime: mtime)
                    }
                }
            }
        }
        return nil
    }

    /// 只读文件解析工作树的 HEAD（不执行 git 命令）：支持 .git 目录、gitdir: 指针文件（绝对或相对路径）、
    /// commondir 公共目录、松散 ref 与 packed-refs。解析失败返回 nil，由调用方决定上溯。
    static func readGitSHA(atWorkTree root: String) -> String? {
        guard let layout = gitLayout(atWorkTree: root) else { return nil }
        let headPath = (layout.gitDir as NSString).appendingPathComponent("HEAD")
        guard let headRaw = try? String(contentsOfFile: headPath, encoding: .utf8) else { return nil }
        let head = headRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isHexSHA(head) { return head.lowercased() }
        guard head.hasPrefix("ref: ") else { return nil }
        let refName = String(head.dropFirst("ref: ".count))
        for baseDir in [layout.gitDir, layout.commonDir] {
            let looseRef = (baseDir as NSString).appendingPathComponent(refName)
            if let shaText = try? String(contentsOfFile: looseRef, encoding: .utf8) {
                let candidate = shaText.trimmingCharacters(in: .whitespacesAndNewlines)
                if isHexSHA(candidate) { return candidate.lowercased() }
            }
        }
        for packedDir in [layout.commonDir, layout.gitDir] {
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

    private struct IndIndexEntry {
        let path: String
        let size: UInt32
        let mode: UInt32
        let blobSHA1: [UInt8]
        let stage: Int
        let skipWorktree: Bool
        let intentToAdd: Bool
    }

    private static func u16BE(_ data: Data, at offset: Int) -> UInt16? {
        let i = data.startIndex + offset
        guard offset >= 0, i + 2 <= data.endIndex else { return nil }
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func u32BE(_ data: Data, at offset: Int) -> UInt32? {
        let i = data.startIndex + offset
        guard offset >= 0, i + 4 <= data.endIndex else { return nil }
        return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16) | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
    }

    /// git index v4 路径压缩前缀长度使用的 git varint（与 git varint.c decode_varint 一致）。
    private static func decodeGitVarint(_ data: Data, start: Int) -> (value: UInt64, next: Int)? {
        var idx = data.startIndex + start
        guard idx < data.endIndex else { return nil }
        var byte = data[idx]
        var value = UInt64(byte & 0x7F)
        while byte & 0x80 != 0 {
            idx += 1
            guard idx < data.endIndex else { return nil }
            value &+= 1
            if value == 0 || (value >> 57) != 0 { return nil }
            byte = data[idx]
            value = (value << 7) | UInt64(byte & 0x7F)
        }
        return (value, (idx - data.startIndex) + 1)
    }

    private static func parseIndexEntries(at indexPath: String) -> [IndIndexEntry]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: indexPath), options: [.mappedIfSafe]),
              data.count >= 32 else { return nil }
        let base = data.startIndex
        guard data[base] == 0x44, data[base + 1] == 0x49, data[base + 2] == 0x52, data[base + 3] == 0x43,
              let version = u32BE(data, at: 4), (2...4).contains(version),
              let count32 = u32BE(data, at: 8) else { return nil }
        let count = Int(count32)
        guard count <= 2_000_000, Int64(count) * 62 <= Int64(data.count - 32) else { return nil }

        var cursor = 12
        var previousPath: [UInt8] = []
        var entries: [IndIndexEntry] = []
        entries.reserveCapacity(count)
        for _ in 0..<count {
            let entryStart = cursor
            guard entryStart + 62 <= data.count - 20,
                  let mode = u32BE(data, at: entryStart + 24),
                  let size = u32BE(data, at: entryStart + 36),
                  let flags = u16BE(data, at: entryStart + 60) else { return nil }
            let blobSHA1 = Array(data[(base + entryStart + 40)..<(base + entryStart + 60)])
            var baseLen = 62
            var skipWorktree = false
            var intentToAdd = false
            if flags & 0x4000 != 0 {
                guard entryStart + 64 <= data.count - 20,
                      let flags2 = u16BE(data, at: entryStart + 62) else { return nil }
                baseLen = 64
                intentToAdd = (flags2 & 0x2000) != 0
                skipWorktree = (flags2 & 0x4000) != 0
            }
            let stage = Int((flags & 0x3000) >> 12)
            let pathStart = entryStart + baseLen
            guard pathStart < data.count else { return nil }

            let pathBytes: [UInt8]
            if version < 4 {
                let searchRange = (base + pathStart)..<data.endIndex
                guard let nulIdx = data[searchRange].firstIndex(of: 0) else { return nil }
                let nameLen = nulIdx - (base + pathStart)
                let entryLen = ((baseLen + nameLen + 8) & ~7)
                let nextCursor = entryStart + entryLen
                guard entryLen >= baseLen + 1, nextCursor <= data.count - 20 else { return nil }
                pathBytes = Array(data[(base + pathStart)..<(base + pathStart + nameLen)])
                cursor = nextCursor
            } else {
                guard let (stripRaw, nextPos) = decodeGitVarint(data, start: pathStart),
                      stripRaw <= UInt64(previousPath.count) else { return nil }
                let suffixStart = nextPos
                guard suffixStart < data.count else { return nil }
                let searchRange = (base + suffixStart)..<data.endIndex
                guard let nulIdx = data[searchRange].firstIndex(of: 0) else { return nil }
                let nulOffset = nulIdx - base
                guard nulOffset + 1 <= data.count - 20 else { return nil }
                let prefixCount = previousPath.count - Int(stripRaw)
                pathBytes = Array(previousPath[0..<prefixCount]) + Array(data[(base + suffixStart)..<(base + nulOffset)])
                previousPath = pathBytes
                cursor = nulOffset + 1
            }
            guard !pathBytes.isEmpty, let path = String(bytes: pathBytes, encoding: .utf8) else { return nil }
            entries.append(IndIndexEntry(path: path, size: size, mode: mode, blobSHA1: blobSHA1,
                                         stage: stage, skipWorktree: skipWorktree, intentToAdd: intentToAdd))
        }
        guard cursor <= data.count - 20 else { return nil }
        return entries
    }

    /// 不调用 git 命令的跟踪文件脏改动检测：解析 .git/index，比对未合并项、文件缺失、尺寸与 git blob SHA-1。
    /// index 缺失或解析失败按不可信（脏）处理，绝不伪造干净工作树。
    private static func workTreeHasUncommittedChanges(workTreeRoot: String, gitDir: String) -> Bool {
        let indexPath = (gitDir as NSString).appendingPathComponent("index")
        guard let entries = parseIndexEntries(at: indexPath) else { return true }
        let fm = FileManager.default
        for entry in entries {
            if entry.skipWorktree || entry.intentToAdd { continue }
            if entry.stage != 0 { return true }
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !entry.path.isEmpty, !entry.path.hasPrefix("/"), !components.contains("..") else { return true }
            let fullPath = (workTreeRoot as NSString).appendingPathComponent(entry.path)
            let kind = entry.mode & 0o170000
            if kind == 0o160000 { continue } // gitlink/submodule 指针不以文件 blob 存储
            guard let attrs = try? fm.attributesOfItem(atPath: fullPath) else { return true }
            if kind == 0o120000 || (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                guard let target = try? fm.destinationOfSymbolicLink(atPath: fullPath) else { return true }
                let linkData = Data(Array(target.utf8))
                if gitBlobSHA1(ofData: linkData) != entry.blobSHA1 { return true }
                continue
            }
            guard let fileSize = (attrs[.size] as? NSNumber)?.uint32Value, fileSize == entry.size else { return true }
            guard let content = try? Data(contentsOf: URL(fileURLWithPath: fullPath), options: [.mappedIfSafe]),
                  content.count == Int(entry.size) else { return true }
            if gitBlobSHA1(ofData: content) != entry.blobSHA1 { return true }
        }
        return false
    }

    private static func gitBlobSHA1(ofData data: Data) -> [UInt8] {
        var hasher = IndPureSHA1()
        hasher.update(Data("blob \(data.count)\0".utf8))
        hasher.update(data)
        return hasher.finalize()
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

/// 零依赖纯 Swift SHA-1（RFC 3174），仅用于离线比对 git blob 哈希，避免引入平台 CryptoKit / 外部 git 进程依赖。
private struct IndPureSHA1 {
    private var state: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
    private var pending: [UInt8] = []
    private var byteCount: UInt64 = 0

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            updateBytes(base.assumingMemoryBound(to: UInt8.self), count: raw.count)
        }
    }

    private mutating func updateBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
        byteCount &+= UInt64(count)
        var offset = 0
        if !pending.isEmpty {
            let take = min(64 - pending.count, count)
            pending.append(contentsOf: UnsafeBufferPointer(start: ptr, count: take))
            offset += take
            if pending.count == 64 {
                let block = pending
                compress(block)
                pending.removeAll(keepingCapacity: true)
            }
        }
        while offset + 64 <= count {
            let block = Array(UnsafeBufferPointer(start: ptr.advanced(by: offset), count: 64))
            compress(block)
            offset += 64
        }
        if offset < count {
            pending.append(contentsOf: UnsafeBufferPointer(start: ptr.advanced(by: offset), count: count - offset))
        }
    }

    mutating func finalize() -> [UInt8] {
        let bitLength = byteCount &* 8
        pending.append(0x80)
        if pending.count > 56 {
            pending.append(contentsOf: [UInt8](repeating: 0, count: 64 - pending.count))
            let block = pending
            compress(block)
            pending.removeAll(keepingCapacity: true)
        }
        pending.append(contentsOf: [UInt8](repeating: 0, count: 56 - pending.count))
        var lenBE = bitLength.bigEndian
        withUnsafeBytes(of: &lenBE) { pending.append(contentsOf: $0) }
        let lastBlock = pending
        compress(lastBlock)
        pending.removeAll(keepingCapacity: true)
        var out: [UInt8] = []
        out.reserveCapacity(20)
        for word in state {
            out.append(UInt8((word >> 24) & 0xFF))
            out.append(UInt8((word >> 16) & 0xFF))
            out.append(UInt8((word >> 8) & 0xFF))
            out.append(UInt8(word & 0xFF))
        }
        return out
    }

    private mutating func compress(_ block: [UInt8]) {
        var w = [UInt32](repeating: 0, count: 80)
        for i in 0..<16 {
            let b = i * 4
            w[i] = (UInt32(block[b]) << 24) | (UInt32(block[b + 1]) << 16) | (UInt32(block[b + 2]) << 8) | UInt32(block[b + 3])
        }
        for i in 16..<80 {
            w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
        }
        var a = state[0], b = state[1], c = state[2], d = state[3], e = state[4]
        for i in 0..<80 {
            let f: UInt32, k: UInt32
            switch i {
            case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
            case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
            case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
            default: f = b ^ c ^ d; k = 0xCA62C1D6
            }
            let temp = rotl(a, 5) &+ f &+ e &+ k &+ w[i]
            e = d; d = c; c = rotl(b, 30); b = a; a = temp
        }
        state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d; state[4] &+= e
    }

    private func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x << n) | (x >> (32 - n))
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
        // 身份来源不可信时，落盘 summary 自身也不能把干净断言谎报为整包 pass（离线复核按同一规则给出 unverified）。
        var summaryOut = summary
        let shaSource = (manifest["shaSource"] as? String) ?? "missing"
        let baselineSHA = (manifest["baselineSHA"] as? String) ?? ""
        let identityTrusted = IndRunIdentity.isTrustedEvidenceSource(shaSource)
            && !baselineSHA.isEmpty && baselineSHA != "unknown"
        if !identityTrusted, (summaryOut["verdict"] as? String) == IndVerifyVerdict.pass.rawValue {
            summaryOut["verdict"] = IndVerifyVerdict.unverified.rawValue
        }
        try writeJSON(manifest, name: "manifest.json", into: dir)
        try writeFile(eventsData, name: "events.jsonl", into: dir)
        try writeFile(assertionsData, name: "assertions.jsonl", into: dir)
        try writeJSON(faultTimeline, name: "fault-timeline.json", into: dir)
        try writeJSON(cleanup, name: "cleanup.json", into: dir)
        try writeJSON(summaryOut, name: "summary.json", into: dir)
    }
}
