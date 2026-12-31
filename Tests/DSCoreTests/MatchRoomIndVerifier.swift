import Foundation
import DSCoreRoomBenchEvidence

// 离线证据复核器：只读证据目录，不起进程、不连网络、不信 summary/assertions 自报结论。
// 退出码语义对齐 5A：0 = 全部通过且无未验证；1 = 有失败或证据损坏/篡改/遗漏；2 = 核心文件缺失/无法分析；3 = 无失败但有未验证。

enum IndVerifyVerdict: String {
    case pass = "pass"
    case fail = "fail"
    case unverified = "unverified"
    case cannotAnalyze = "cannotAnalyze"

    var exitCode: Int {
        switch self {
        case .pass: return 0
        case .fail: return 1
        case .cannotAnalyze: return 2
        case .unverified: return 3
        }
    }
}

struct IndVerifyProblem {
    var damaged: Bool
    var rule: String
    var detail: String
}

struct IndVerifyReport {
    var verdict: IndVerifyVerdict
    var problems: [IndVerifyProblem]
    var recomputedAssertions: [IndAssertionRecord]
    var scenarioStatuses: [String: String]
    var assertionTotal: Int
    var passedCount: Int
    var failedCount: Int
    var unverifiedCount: Int
    var targetKind: String
    var baselineSHA: String
    var partial: Bool
    var negativeControl: String
    var shaSource: String = ""

    var damagedProblems: [IndVerifyProblem] { problems.filter(\.damaged) }
    var unverifiedProblems: [IndVerifyProblem] { problems.filter { !$0.damaged } }

    /// 是否允许宣称“某指定生产范围已验证通过”。model-only 跨 target / partial / negativeControl / 缺 SHA / 非可信 shaSource 一律 false。
    func allowsClaimingPass(targetKind requiredKind: String) -> Bool {
        verdict == .pass && targetKind == requiredKind && !partial && negativeControl.isEmpty
            && baselineSHA != "unknown" && !baselineSHA.isEmpty
            && IndRunIdentity.isTrustedEvidenceSource(shaSource)
    }

    /// 调用方把“未验证”与“部分通过”直接判失败时的严格门禁。
    var requiresRejectionAsCleanPass: Bool { verdict != .pass }
    var exitCode: Int { verdict.exitCode }

    func jsonReportObject() -> [String: Any] {
        [
            "schemaVersion": NSNumber(value: 1),
            "verdict": verdict.rawValue,
            "exitCode": NSNumber(value: exitCode),
            "assertionTotal": NSNumber(value: assertionTotal),
            "passed": NSNumber(value: passedCount),
            "failed": NSNumber(value: failedCount),
            "unverified": NSNumber(value: unverifiedCount),
            "targetKind": targetKind,
            "baselineSHA": baselineSHA,
            "shaSource": shaSource,
            "allowsClaimingPass": allowsClaimingPass(targetKind: targetKind),
            "partial": partial,
            "negativeControl": negativeControl,
            "problems": problems.map { ["severity": $0.damaged ? "damaged" : "unverified", "rule": $0.rule, "detail": $0.detail] },
            "scenarioStatuses": scenarioStatuses,
        ]
    }
}

enum IndEvidenceVerifier {
    static func verify(directory: String, writeReportTo outDir: String? = nil) -> IndVerifyReport {
        if let outDir {
            let src = (directory as NSString).standardizingPath
            let dst = (outDir as NSString).standardizingPath
            if src == dst || dst.hasPrefix(src + "/") || FileManager.default.fileExists(atPath: dst) && !((try? FileManager.default.contentsOfDirectory(atPath: dst)) ?? []).isEmpty {
                return IndVerifyReport(verdict: .cannotAnalyze, problems: [IndVerifyProblem(damaged: true, rule: "EVIDENCE-OUT-DIR-INVALID", detail: "report output dir invalid, non-empty or inside read-only evidence dir")],
                                       recomputedAssertions: [], scenarioStatuses: [:], assertionTotal: 0, passedCount: 0, failedCount: 0,
                                       unverifiedCount: 0, targetKind: "", baselineSHA: "", partial: false, negativeControl: "")
            }
        }

        var report = verifyReadOnly(directory: directory)
        if let outDir, report.verdict != .cannotAnalyze || FileManager.default.fileExists(atPath: outDir) == false {
            do {
                try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
                try IndEvidenceWriter.writeJSON(report.jsonReportObject(), name: "verification-report.json", into: outDir)
            } catch {
                report.verdict = .cannotAnalyze
                report.problems.append(IndVerifyProblem(damaged: true, rule: "EVIDENCE-REPORT-WRITE-FAILED", detail: "\(error)"))
            }
        }
        return report
    }

    private static func verifyReadOnly(directory: String) -> IndVerifyReport {
        func path(_ name: String) -> String { (directory as NSString).appendingPathComponent(name) }
        var problems: [IndVerifyProblem] = []
        func damaged(_ rule: String, _ detail: String) { problems.append(IndVerifyProblem(damaged: true, rule: rule, detail: detail)) }
        func unverified(_ rule: String, _ detail: String) { problems.append(IndVerifyProblem(damaged: false, rule: rule, detail: detail)) }

        var fileData: [String: Data] = [:]
        var missing: [String] = []
        for name in indEvidenceRequiredFiles {
            if let d = try? Data(contentsOf: URL(fileURLWithPath: path(name)), options: [.mappedIfSafe]) {
                fileData[name] = d
            } else {
                missing.append(name)
            }
        }

        func parseJSONObject(_ name: String) -> [String: Any]? {
            guard let data = fileData[name] else { return nil }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }

        guard let manifestData = fileData["manifest.json"], let manifest = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
              let eventsData = fileData["events.jsonl"] else {
            return IndVerifyReport(verdict: .cannotAnalyze,
                                   problems: [IndVerifyProblem(damaged: true, rule: "EVIDENCE-CORE-FILE-MISSING", detail: "missing or unparseable manifest.json/events.jsonl: \(missing)")],
                                   recomputedAssertions: [], scenarioStatuses: [:], assertionTotal: 0, passedCount: 0, failedCount: 0,
                                   unverifiedCount: 0, targetKind: "", baselineSHA: "", partial: false, negativeControl: "")
        }
        for name in missing {
            damaged("EVIDENCE-REQUIRED-FILE-OMITTED", "required evidence file missing: \(name)")
        }

        // manifest 基本字段
        guard let schemaVersion = IndStrict.int(manifest, "schemaVersion"), schemaVersion == indEvidenceSchemaVersion,
              let catalogID = IndStrict.text(manifest, "catalogID"),
              let partial = IndStrict.flag(manifest, "partial"),
              let baselineSHA = IndStrict.text(manifest, "baselineSHA"),
              let negativeControl = IndStrict.text(manifest, "negativeControl"),
              let targetObj = IndStrict.object(manifest, "target"),
              let targetKind = IndStrict.text(targetObj, "kind"),
              let targetAdapter = IndStrict.text(targetObj, "adapter"),
              let planRaw = IndStrict.array(manifest, "scenarioPlan"), !planRaw.isEmpty else {
            return IndVerifyReport(verdict: .cannotAnalyze,
                                   problems: [IndVerifyProblem(damaged: true, rule: "EVIDENCE-MANIFEST-SCHEMA", detail: "manifest.json missing required typed fields")],
                                   recomputedAssertions: [], scenarioStatuses: [:], assertionTotal: 0, passedCount: 0, failedCount: 0,
                                   unverifiedCount: 0, targetKind: "", baselineSHA: "", partial: false, negativeControl: "")
        }
        _ = targetAdapter
        let shaSource = (manifest["shaSource"] as? String) ?? "missing"

        guard let canonicalSpecs = IndScenarioCatalog.specs(forCatalog: catalogID) else {
            return IndVerifyReport(verdict: .cannotAnalyze,
                                   problems: [IndVerifyProblem(damaged: true, rule: "EVIDENCE-UNKNOWN-CATALOG", detail: "catalogID \(catalogID) not registered in verifier code")],
                                   recomputedAssertions: [], scenarioStatuses: [:], assertionTotal: 0, passedCount: 0, failedCount: 0,
                                   unverifiedCount: 0, targetKind: targetKind, baselineSHA: baselineSHA, partial: partial, negativeControl: negativeControl, shaSource: shaSource)
        }
        let canonicalByID = Dictionary(uniqueKeysWithValues: canonicalSpecs.map { ($0.id, $0) })

        if partial {
            unverified("EVIDENCE-PARTIAL-RUN", "partial/filtered run evidence never counts as full pass")
        }
        if !negativeControl.isEmpty {
            damaged("EVIDENCE-NEGATIVE-CONTROL-TAGGED", "evidence explicitly marked negativeControl='\(negativeControl)' — cannot be a clean pass")
        }
        if !IndRunIdentity.isTrustedEvidenceSource(shaSource) {
            unverified("EVIDENCE-UNTRUSTED-SHA-SOURCE", "manifest shaSource '\(shaSource)' is not a trusted identity (cwd fallback, post-build HEAD drift, dirty worktree or unavailable SHA cannot claim pass)")
        }

        // 解析 scenarioPlan 并与代码目录逐项核对
        var planOrder: [String] = []
        var planIDs: Set<String> = []
        var planTimingsByID: [String: IndSimTimings] = [:]
        for item in planRaw {
            guard let entry = item as? [String: Any], let id = IndStrict.text(entry, "id"),
                  let category = IndStrict.text(entry, "category"), let seed = IndStrict.uint(entry, "seed"),
                  let timingsLabel = IndStrict.text(entry, "timingsLabel"),
                  let timingObj = IndStrict.object(entry, "timings"),
                  let timings = IndSimTimings.fromJSON(timingObj),
                  let params = IndStrict.object(entry, "params"),
                  let ruleIDsRaw = IndStrict.array(entry, "expectedRuleIDs") else {
                damaged("EVIDENCE-PLAN-ENTRY-SCHEMA", "scenarioPlan contains malformed entry")
                continue
            }
            _ = timingsLabel
            if planIDs.contains(id) { damaged("EVIDENCE-SCENARIO-DUPLICATE", "duplicate scenarioID in scenarioPlan: \(id)") }
            planIDs.insert(id)
            planOrder.append(id)
            planTimingsByID[id] = timings

            guard let spec = canonicalByID[id] else {
                damaged("EVIDENCE-SCENARIO-UNREGISTERED", "scenario \(id) not in canonical catalog \(catalogID)")
                continue
            }
            if category != spec.category || seed != spec.seed {
                damaged("EVIDENCE-PLAN-METADATA-TAMPERED", "scenario \(id) category/seed differs from canonical spec")
            }
            if timings != spec.timings {
                damaged("EVIDENCE-TIMINGS-TAMPERED", "scenario \(id) timings differ from canonical injected spec")
            }
            if indCanonicalJSONString(params) != indCanonicalJSONString(spec.params) {
                damaged("EVIDENCE-PARAMS-TAMPERED", "scenario \(id) params differ from canonical expected params")
            }
            var expectedSet: Set<String> = []
            for r in ruleIDsRaw {
                guard let rs = r as? String else { damaged("EVIDENCE-PLAN-RULES-TAMPERED", "non-string ruleID in plan \(id)"); continue }
                expectedSet.insert(rs)
            }
            let canonicalRules = Set(spec.allRuleIDs)
            if expectedSet != canonicalRules || ruleIDsRaw.count != canonicalRules.count {
                damaged("EVIDENCE-PLAN-RULES-TAMPERED", "scenario \(id) expectedRuleIDs differ from canonical rule set")
            }
        }
        if !partial {
            for spec in canonicalSpecs where !planIDs.contains(spec.id) {
                damaged("EVIDENCE-SCENARIO-OMITTED", "canonical scenario \(spec.id) missing from scenarioPlan (cannot hide by shrinking plan)")
            }
        }

        // 解析 events.jsonl 与行号连续性
        let parsedEvents = IndEventJSONL.parse(eventsData)
        for p in parsedEvents.problems.prefix(50) {
            damaged(p.rule, p.detail)
        }
        if parsedEvents.problems.count > 50 {
            damaged("EVIDENCE-MORE-EVENT-PROBLEMS", "\(parsedEvents.problems.count - 50) additional event parse problems")
        }
        let events = parsedEvents.events
        var headerSeqBad = 0
        for (index, e) in events.enumerated() where e.seq != index {
            headerSeqBad += 1
        }
        if headerSeqBad > 0 || parsedEvents.problems.contains(where: { $0.rule.hasPrefix("EVIDENCE-EVENT") || $0.rule.hasPrefix("EVIDENCE-JSONL") || $0.rule == "EVIDENCE-TRAILING-LINE-INCOMPLETE" }) {
            // seq 不连续（包括中间删行导致后续 seq 偏移或解析失败少行）直接判损坏
        }
        if headerSeqBad > 0 {
            damaged("EVIDENCE-SEQ-NOT-CONTIGUOUS", "\(headerSeqBad) events have seq != file line index (deleted/reordered lines?)")
        }
        let knownScenarioIDs = Set(canonicalSpecs.map(\.id)).union(["setup"])
        for e in events where !knownScenarioIDs.contains(e.scenario) {
            damaged("EVIDENCE-EVENT-UNKNOWN-SCENARIO", "event seq \(e.seq) has scenario '\(e.scenario)' outside catalog")
            break
        }

        // 解析 assertions.jsonl
        var recordedByPair: [String: IndAssertionRecord] = [:]
        var recordedCounts: (passed: Int, failed: Int, unverified: Int) = (0, 0, 0)
        if let assertionsData = fileData["assertions.jsonl"] {
            let parsed = IndAssertionRecord.parseJSONL(assertionsData, expectedLineCountHint: nil)
            for p in parsed.problems.prefix(50) { damaged(p.0, p.1) }
            if let records = parsed.records {
                for record in records {
                    let pair = "\(record.scenario)|\(record.result.ruleID)"
                    if recordedByPair[pair] != nil {
                        damaged("EVIDENCE-DUPLICATE-ASSERTION", "duplicate assertion entry for \(pair)")
                    }
                    recordedByPair[pair] = record
                    switch record.result.status {
                    case "passed": recordedCounts.passed += 1
                    case "failed": recordedCounts.failed += 1
                    default: recordedCounts.unverified += 1
                    }
                    if let seqsMax = record.result.evidenceSeqs.max(), seqsMax >= events.count || record.result.evidenceSeqs.min() ?? 0 < 0 {
                        damaged("EVIDENCE-ASSERTION-SEQ-OUT-OF-RANGE", "assertion \(pair) cites evidenceSeq outside events.jsonl range")
                    }
                }
            }
        }

        // 防遗漏：非 partial 按完整目录核对；partial 只核对它声明包含的子集，且 partial 本身永远不给整包 pass
        let activeSpecs = partial ? canonicalSpecs.filter { planIDs.contains($0.id) } : canonicalSpecs
        for spec in activeSpecs {
            for ruleID in spec.allRuleIDs {
                let pair = "\(spec.id)|\(ruleID)"
                if recordedByPair[pair] == nil {
                    damaged("EVIDENCE-MISSING-ASSERTION", "missing registered assertion \(pair)")
                }
            }
        }
        let totalExpectedAssertions = activeSpecs.reduce(0) { $0 + $1.allRuleIDs.count }
        if recordedByPair.count != totalExpectedAssertions {
            damaged("EVIDENCE-ASSERTION-TOTAL-MISMATCH", "recorded assertion count \(recordedByPair.count) != canonical total \(totalExpectedAssertions)")
        }

        // 离线独立重算每条断言（用代码目录钉死的 params/seed/timings，不信被改过的 manifest 期望）
        var recomputed: [IndAssertionRecord] = []
        var recomputedByPair: [String: IndRuleResult] = [:]
        var scenarioStatuses: [String: String] = [:]
        var eventsByScenario: [String: [IndTraceEvent]] = [:]
        for e in events { eventsByScenario[e.scenario, default: []].append(e) }
        for spec in activeSpecs {
            let slice = eventsByScenario[spec.id] ?? []
            let view = IndSliceView(events: slice)
            let ctx = IndRuleContextFactory.make(spec: spec, targetKind: targetKind, slice: slice)
            var scenarioFailed = false
            var scenarioUnverified = false
            for ruleID in spec.allRuleIDs {
                let result = IndScenarioRules.evaluate(ruleID, view: view, ctx: ctx)
                let pair = "\(spec.id)|\(ruleID)"
                recomputed.append(IndAssertionRecord(scenario: spec.id, result: result))
                recomputedByPair[pair] = result
                if result.status == "failed" { scenarioFailed = true }
                if result.status == "unverified" { scenarioUnverified = true }
                if let recorded = recordedByPair[pair] {
                    if recorded.result.status != result.status || recorded.result.detail != result.detail
                        || recorded.result.evidenceSeqs != result.evidenceSeqs {
                        damaged("EVIDENCE-ASSERTION-CONTRADICTS-TRACE", "assertion \(pair) recorded (\(recorded.result.status), seqs \(recorded.result.evidenceSeqs.count)) != recomputed (\(result.status))")
                    }
                }
            }
            scenarioStatuses[spec.id] = scenarioFailed ? "failed" : (scenarioUnverified ? "unverified" : "passed")
        }

        // 交叉核对 fault-timeline.json 与事件流
        if let ftData = fileData["fault-timeline.json"] {
            guard let ftObj = try? JSONSerialization.jsonObject(with: ftData) as? [String: Any],
                  let faults = IndStrict.array(ftObj, "faults") else {
                damaged("EVIDENCE-FAULT-TIMELINE-SCHEMA", "fault-timeline.json missing faults array")
                return finalizeEarlyFail(problems: problems, recomputed: recomputed, scenarioStatuses: scenarioStatuses,
                                         targetKind: targetKind, baselineSHA: baselineSHA, partial: partial, negativeControl: negativeControl)
            }
            var entriesByID: [String: [String: Any]] = [:]
            for item in faults {
                guard let entry = item as? [String: Any], let fid = IndStrict.text(entry, "faultID"),
                      IndStrict.text(entry, "scenario") != nil, IndStrict.text(entry, "kind") != nil,
                      IndStrict.uint(entry, "startSeq") != nil, IndStrict.uint(entry, "startSimTimeNs") != nil,
                      IndStrict.flag(entry, "cleared") != nil else {
                    damaged("EVIDENCE-FAULT-TIMELINE-SCHEMA", "fault entry missing typed fields")
                    continue
                }
                if entriesByID[fid] != nil { damaged("EVIDENCE-FAULT-ID-DUPLICATE", "duplicate faultID \(fid) in fault-timeline.json") }
                entriesByID[fid] = entry
            }
            var injectedEventsByID: [String: IndTraceEvent] = [:]
            var clearedSeqByID: [String: Int] = [:]
            for e in events {
                if e.type == "faultInjected", let fid = e.text("faultID") { injectedEventsByID[fid] = e }
                if e.type == "faultCleared", let fid = e.text("faultID") { clearedSeqByID[fid] = e.seq }
            }
            if entriesByID.count != injectedEventsByID.count {
                damaged("EVIDENCE-FAULT-INJECT-COUNT-MISMATCH", "fault-timeline entries \(entriesByID.count) != faultInjected events \(injectedEventsByID.count)")
            }
            for (fid, entry) in entriesByID {
                guard let event = injectedEventsByID[fid] else {
                    damaged("EVIDENCE-FAULT-PHANTOM-ENTRY", "fault-timeline entry \(fid) has no faultInjected event")
                    continue
                }
                if IndStrict.uint(entry, "startSeq") != UInt64(event.seq) {
                    damaged("EVIDENCE-FAULT-SEQ-MISMATCH", "fault \(fid) startSeq mismatch")
                }
                if IndStrict.uint(entry, "startSimTimeNs") != event.simTimeNs || entry["scenario"] as? String != event.scenario {
                    damaged("EVIDENCE-FAULT-META-MISMATCH", "fault \(fid) scenario/startSimTime mismatch with event")
                }
                let cleared = IndStrict.flag(entry, "cleared") ?? false
                if cleared {
                    if let endSeq = IndStrict.uint(entry, "endSeq"), let clearedSeq = clearedSeqByID[fid], UInt64(clearedSeq) == endSeq {
                        if endSeq <= UInt64(event.seq) { damaged("EVIDENCE-FAULT-END-ORDER", "fault \(fid) endSeq <= startSeq") }
                    } else {
                        damaged("EVIDENCE-FAULT-END-MISSING", "fault \(fid) marked cleared but matching faultCleared event missing")
                    }
                }
            }
            for fid in injectedEventsByID.keys where entriesByID[fid] == nil {
                damaged("EVIDENCE-FAULT-ENTRY-OMITTED", "faultInjected \(fid) missing from fault-timeline.json")
            }
        }

        // cleanup.json 与 summary.cleanup 必须一致且无泄漏
        var cleanupObj: [String: Any]?
        if let cleanupData = fileData["cleanup.json"] {
            guard let obj = try? JSONSerialization.jsonObject(with: cleanupData) as? [String: Any] else {
                damaged("EVIDENCE-CLEANUP-UNPARSEABLE", "cleanup.json not a JSON object")
                return finalizeEarlyFail(problems: problems, recomputed: recomputed, scenarioStatuses: scenarioStatuses,
                                         targetKind: targetKind, baselineSHA: baselineSHA, partial: partial, negativeControl: negativeControl)
            }
            cleanupObj = obj
        }

        // summary.json 核对：摘要计数/结论/digest 与重算结果一致
        let recompPassed = recomputed.filter { $0.result.status == "passed" }.count
        let recompFailed = recomputed.filter { $0.result.status == "failed" }.count
        let recompUnverified = recomputed.filter { $0.result.status == "unverified" }.count

        // 先算出不含 summary 自身比对的期望 verdict
        let structuralDamagedSoFar = problems.contains(where: \.damaged)
        let expectedVerdictBeforeSummary: IndVerifyVerdict = (structuralDamagedSoFar || recompFailed > 0)
            ? .fail : ((problems.contains { !$0.damaged } || recompUnverified > 0) ? .unverified : .pass)

        if let summaryData = fileData["summary.json"] {
            guard let summary = try? JSONSerialization.jsonObject(with: summaryData) as? [String: Any] else {
                return IndVerifyReport(verdict: .cannotAnalyze,
                                       problems: [IndVerifyProblem(damaged: true, rule: "EVIDENCE-SUMMARY-UNPARSEABLE", detail: "summary.json unreadable")],
                                       recomputedAssertions: recomputed, scenarioStatuses: scenarioStatuses,
                                       assertionTotal: recomputed.count, passedCount: recompPassed, failedCount: recompFailed,
                                       unverifiedCount: recompUnverified, targetKind: targetKind, baselineSHA: baselineSHA,
                                       partial: partial, negativeControl: negativeControl)
            }
            if IndStrict.text(summary, "verdict") != expectedVerdictBeforeSummary.rawValue {
                damaged("EVIDENCE-SUMMARY-VERDICT-MISMATCH", "summary verdict \(String(describing: summary["verdict"])) != recomputed \(expectedVerdictBeforeSummary.rawValue)")
            }
            let summaryMatchesRecordedOrRecomputed: Bool = {
                let sFailed = IndStrict.uint(summary, "failed")
                let sPassed = IndStrict.uint(summary, "passed")
                let sUnv = IndStrict.uint(summary, "unverified")
                let matchesRecomp = sFailed == UInt64(recompFailed) && sPassed == UInt64(recompPassed) && sUnv == UInt64(recompUnverified)
                let matchesRecorded = sFailed == UInt64(recordedCounts.failed) && sPassed == UInt64(recordedCounts.passed) && sUnv == UInt64(recordedCounts.unverified)
                return matchesRecomp && matchesRecorded
            }()
            if !summaryMatchesRecordedOrRecomputed || IndStrict.uint(summary, "assertionCount") != UInt64(totalExpectedAssertions) {
                damaged("EVIDENCE-SUMMARY-COUNT-MISMATCH", "summary counts disagree with recorded or recomputed assertion counts")
            }
            if IndStrict.uint(summary, "eventCount") != UInt64(events.count) {
                damaged("EVIDENCE-SUMMARY-EVENT-COUNT-MISMATCH", "summary eventCount != parsed event count")
            }
            if IndStrict.text(summary, "baselineSHA") != baselineSHA || IndStrict.text(summary, "catalogID") != catalogID {
                damaged("EVIDENCE-SUMMARY-MANIFEST-MISMATCH", "summary baselineSHA/catalogID differs from manifest")
            }
            if let recordedEventsDigest = IndStrict.text(summary, "eventsDigest"), recordedEventsDigest != indBulkDigest(eventsData) {
                damaged("EVIDENCE-DIGEST-MISMATCH", "events.jsonl digest mismatch with summary (trace edited after summary)")
            }
            if let assertionsData = fileData["assertions.jsonl"],
               let recordedAssertionsDigest = IndStrict.text(summary, "assertionsDigest"),
               recordedAssertionsDigest != indBulkDigest(assertionsData) {
                damaged("EVIDENCE-DIGEST-MISMATCH", "assertions.jsonl digest mismatch with summary")
            }
            if let summaryCleanup = IndStrict.object(summary, "cleanup"), let cleanupObj {
                if indCanonicalJSONString(summaryCleanup) != indCanonicalJSONString(cleanupObj) {
                    damaged("EVIDENCE-CLEANUP-SUMMARY-DISAGREE", "summary.cleanup differs from cleanup.json")
                }
            } else {
                damaged("EVIDENCE-CLEANUP-SUMMARY-MISSING", "summary.cleanup missing or not object")
            }
            if IndStrict.uint(summary, "scenarioCount") != UInt64(activeSpecs.count) {
                damaged("EVIDENCE-SUMMARY-SCENARIO-COUNT", "summary scenarioCount != canonical scenario count")
            }
        }

        if let cleanupObj {
            if IndStrict.flag(cleanupObj, "completed") != true
                || IndStrict.uint(cleanupObj, "processesLeft") != 0
                || IndStrict.uint(cleanupObj, "socketsLeaked") != 0
                || IndStrict.uint(cleanupObj, "threadsLeaked") != 0
                || IndStrict.uint(cleanupObj, "openTraceScopes") != 0
                || IndStrict.uint(cleanupObj, "enabledDevicesAfterCleanup") != 0 {
                damaged("EVIDENCE-CLEANUP-FAILED", "cleanup incomplete or leaked processes/sockets/threads/enabled devices/open scopes")
            }
        } else {
            damaged("EVIDENCE-CLEANUP-MISSING", "cleanup.json missing")
        }

        let hasDamaged = problems.contains(where: \.damaged) || recompFailed > 0
        let hasUnverified = !hasDamaged && (problems.contains(where: { !$0.damaged }) || recompUnverified > 0)
        let finalVerdict: IndVerifyVerdict = hasDamaged ? .fail : (hasUnverified ? .unverified : .pass)

        return IndVerifyReport(verdict: finalVerdict, problems: problems, recomputedAssertions: recomputed,
                               scenarioStatuses: scenarioStatuses, assertionTotal: recomputed.count,
                               passedCount: recompPassed, failedCount: recompFailed, unverifiedCount: recompUnverified,
                               targetKind: targetKind, baselineSHA: baselineSHA, partial: partial, negativeControl: negativeControl, shaSource: shaSource)
    }

    private static func finalizeEarlyFail(problems: [IndVerifyProblem], recomputed: [IndAssertionRecord],
                                          scenarioStatuses: [String: String], targetKind: String,
                                          baselineSHA: String, partial: Bool, negativeControl: String,
                                          shaSource: String = "") -> IndVerifyReport {
        var copy = problems
        if !copy.contains(where: \.damaged) {
            copy.append(IndVerifyProblem(damaged: true, rule: "EVIDENCE-REQUIRED-STRUCTURE-INVALID", detail: "required structured evidence invalid"))
        }
        let failed = recomputed.filter { $0.result.status == "failed" }.count
        let passed = recomputed.filter { $0.result.status == "passed" }.count
        let unv = recomputed.filter { $0.result.status == "unverified" }.count
        return IndVerifyReport(verdict: .fail, problems: copy, recomputedAssertions: recomputed,
                               scenarioStatuses: scenarioStatuses, assertionTotal: recomputed.count,
                               passedCount: passed, failedCount: failed, unverifiedCount: unv,
                               targetKind: targetKind, baselineSHA: baselineSHA, partial: partial, negativeControl: negativeControl, shaSource: shaSource)
    }

}
