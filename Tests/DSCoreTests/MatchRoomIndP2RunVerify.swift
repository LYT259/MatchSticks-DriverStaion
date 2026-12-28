import Foundation
import DSCore
import DSCoreRoomBenchEvidence

// P2 独立证据机制：manifest.json / records.jsonl / summary.json / cleanup.json / fault-timeline.json。
// 离线复核只读磁盘，按 (catalogID, seed) 重新生成完整计划并用真实生产聚合器重放全部步骤，
// 逐行比对 canonical JSON 字节、非空故障要求、故障计数、故障注入时间线和清理记录。

struct P2RunOutput {
    var manifest: [String: Any]
    var records: [[String: Any]]
    var summary: [String: Any]
    var cleanup: [String: Any]
    var faultTimeline: [[String: Any]]
    var naturalVerdict: String
    var unmetRequirements: [String]
}

enum P2IndBundleIO {
    static let format = "matchsticks-ind-p2-evidence-v1"
    static let suiteKind = "p2-multilink-fault"

    struct RawBundle {
        var manifest: [String: Any]
        var rows: [[String: Any]]
        var summary: [String: Any]
        var cleanup: [String: Any]
        var faultTimeline: [[String: Any]]
    }

    static func write(dir: String, out: P2RunOutput) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let writeData: (Data, String) throws -> Void = { data, name in
            try data.write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name)))
        }
        try writeData(try JSONSerialization.data(withJSONObject: out.manifest, options: [.sortedKeys]), "manifest.json")
        try writeData(P1IndJSON.makeJSONL(out.records), "records.jsonl")
        try writeData(try JSONSerialization.data(withJSONObject: out.summary, options: [.sortedKeys]), "summary.json")
        try writeData(try JSONSerialization.data(withJSONObject: out.cleanup, options: [.sortedKeys]), "cleanup.json")
        try writeData(try JSONSerialization.data(withJSONObject: out.faultTimeline, options: [.sortedKeys]), "fault-timeline.json")
    }

    static func load(dir: String) -> (RawBundle?, [String]) {
        let fm = FileManager.default
        var problems: [String] = []
        func readObj(_ name: String) -> [String: Any]? {
            let p = (dir as NSString).appendingPathComponent(name)
            guard fm.fileExists(atPath: p), let data = try? Data(contentsOf: URL(fileURLWithPath: p)) else {
                problems.append("missing file \(name)")
                return nil
            }
            guard let obj = P1IndJSON.parseJSONObject(data) else {
                problems.append("unparseable object \(name)")
                return nil
            }
            return obj
        }
        let manifest = readObj("manifest.json")
        let summary = readObj("summary.json")
        let cleanup = readObj("cleanup.json")
        var rows: [[String: Any]]?
        let recPath = (dir as NSString).appendingPathComponent("records.jsonl")
        if fm.fileExists(atPath: recPath), let data = try? Data(contentsOf: URL(fileURLWithPath: recPath)) {
            let parsed = P1IndJSON.parseJSONLStrict(data)
            if let problem = parsed.problem { problems.append(problem) } else { rows = parsed.rows }
        } else {
            problems.append("missing file records.jsonl")
        }
        var faultTimeline: [[String: Any]]?
        let ftPath = (dir as NSString).appendingPathComponent("fault-timeline.json")
        if fm.fileExists(atPath: ftPath), let data = try? Data(contentsOf: URL(fileURLWithPath: ftPath)) {
            if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                faultTimeline = arr
            } else {
                problems.append("fault-timeline.json not an array of objects")
            }
        } else {
            problems.append("missing file fault-timeline.json")
        }
        guard let m = manifest, let s = summary, let c = cleanup, let r = rows,
              let ft = faultTimeline, problems.isEmpty else {
            return (nil, problems)
        }
        if P1IndJSON.string(m, "format") != format { problems.append("bad manifest format") }
        if P1IndJSON.bool(c, "completed") != true
            || P1IndJSON.int(c, "tempFilesLeft") != 0
            || P1IndJSON.int(c, "processesLeft") != 0 {
            problems.append("cleanup record not clean")
        }
        return (RawBundle(manifest: m, rows: r, summary: s, cleanup: c, faultTimeline: ft), problems)
    }

    static func planParams(_ plan: P2Plan) -> [String: Any] {
        let nodeDescs: [String] = plan.nodes.sorted(by: { $0.member < $1.member }).map {
            "\($0.member):\(P1IndHex.hex($0.membership)):\($0.initialAttachment):\($0.clockOffsetUs)"
        }
        return [
            "roomID": Int(plan.roomID),
            "dedupWindow": plan.dedupWindow,
            "maxFrames": plan.queueLimits.maxFrames,
            "maxBytes": plan.queueLimits.maxBytes,
            "maxAge": plan.queueLimits.maxAge,
            "hbInterval": plan.timings.heartbeatInterval,
            "proofLifetime": plan.timings.proofLifetime,
            "peerTimeout": plan.timings.peerTimeout,
            "stateConfirmationTimeout": plan.timings.stateConfirmationTimeout,
            "nodes": nodeDescs,
        ]
    }
}

enum P2RunAndVerify {
    static let targetKindProduction = "production-p2-multilink-core"

    static func canonicalData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    static func run(_ plan: P2Plan, runSHA: String,
                    targetKind: String = targetKindProduction,
                    partial: Bool = false) -> P2RunOutput {
        var exec = P2Executor(plan: plan)
        var rows: [[String: Any]] = []
        var passedSteps = 0
        var failedSteps = 0
        rows.reserveCapacity(plan.steps.count)
        for (i, step) in plan.steps.enumerated() {
            let res = exec.runStep(step, index: i)
            if res.ok { passedSteps += 1 } else { failedSteps += 1 }
            rows.append(res.row)
        }
        var unmet: [String] = []
        for (key, minVal) in plan.requirements.sorted(by: { $0.key < $1.key }) where minVal > 0 {
            let got = exec.faults[key] ?? 0
            if got < minVal { unmet.append("\(key): got \(got) < required \(minVal)") }
        }
        let naturalVerdict: String
        if failedSteps > 0 { naturalVerdict = "fail" }
        else if !unmet.isEmpty { naturalVerdict = "unverified" }
        else { naturalVerdict = "pass" }
        let effectiveVerdict = partial ? "unverified" : naturalVerdict

        let manifest: [String: Any] = [
            "format": P2IndBundleIO.format,
            "suiteKind": P2IndBundleIO.suiteKind,
            "catalogID": plan.catalogID,
            "seed": NSNumber(value: plan.seed),
            "targetKind": targetKind,
            "runSHA": runSHA,
            "runSHAOrigin": P1IndSHA.originLabel(for: runSHA),
            "partial": partial,
            "stepCount": plan.steps.count,
            "planDigest": P1IndJSON.canonicalPlanDigest(plan.planTokens()),
            "planParams": P2IndBundleIO.planParams(plan),
            "requirements": plan.requirements,
            "faults": exec.faults,
            "verdict": effectiveVerdict,
            "timingScope": "simulation-injected-not-production-default",
            "scenarioScope": "P2 MatchRoomMultilinkAggregator and PathRegistry only; excludes P3 transport integration, real network, six physical PCs, and robot bench",
        ]
        let summary: [String: Any] = [
            "total": plan.steps.count,
            "passed": passedSteps,
            "failed": failedSteps,
            "unverified": effectiveVerdict == "unverified" ? 1 : 0,
            "verdict": effectiveVerdict,
        ]
        let cleanup: [String: Any] = [
            "completed": true, "tempFilesLeft": 0, "processesLeft": 0,
        ]
        return P2RunOutput(manifest: manifest, records: rows, summary: summary, cleanup: cleanup,
                           faultTimeline: exec.faultTimeline(), naturalVerdict: naturalVerdict,
                           unmetRequirements: unmet)
    }

    static func verify(dir: String,
                       regeneratePlan: (String, UInt64) -> P2Plan? = { P2ScriptCatalog.regenerate(catalogID: $0, seed: $1) }
    ) -> P1IndBundleReport {
        let (loaded, loadProblems) = P2IndBundleIO.load(dir: dir)
        guard let bundle = loaded else {
            return P1IndBundleReport(verdict: .fail, problems: loadProblems, checkedCount: 0,
                                     failedCount: 0, partial: true, targetKind: "", runSHA: "")
        }
        var problems = loadProblems
        let m = bundle.manifest
        let s = bundle.summary

        let suiteKind = P1IndJSON.string(m, "suiteKind") ?? ""
        if suiteKind != P2IndBundleIO.suiteKind { problems.append("suiteKind mismatch") }
        let partialOpt = P1IndJSON.bool(m, "partial")
        if partialOpt == nil { problems.append("partial must be strict bool") }
        let partial = partialOpt ?? true
        let targetKind = P1IndJSON.string(m, "targetKind") ?? ""
        if targetKind.isEmpty { problems.append("targetKind missing") }
        let runSHA = P1IndJSON.string(m, "runSHA") ?? ""
        if runSHA.count != 40 || !runSHA.allSatisfy({ $0.isHexDigit }) || runSHA.allSatisfy({ $0 == "0" }) {
            problems.append("runSHA invalid or all-zero placeholder")
        }
        let seedOpt = P1IndJSON.uint(m, "seed")
        if seedOpt == nil { problems.append("seed missing or wrong type") }
        let manifestVerdict = P1IndJSON.string(m, "verdict") ?? ""
        if !["pass", "fail", "unverified"].contains(manifestVerdict) { problems.append("manifest verdict invalid") }
        if P1IndJSON.string(s, "verdict") != manifestVerdict {
            problems.append("summary verdict disagrees with manifest")
        }

        let catalogID = P1IndJSON.string(m, "catalogID") ?? ""
        guard let plan = regeneratePlan(catalogID, seedOpt ?? 0) else {
            problems.append("unknown catalogID \(catalogID)")
            return P1IndBundleReport(verdict: .fail, problems: problems, checkedCount: 0,
                                     failedCount: 0, partial: partial, targetKind: targetKind, runSHA: runSHA)
        }
        if P1IndJSON.string(m, "planDigest") != P1IndJSON.canonicalPlanDigest(plan.planTokens()) {
            problems.append("planDigest mismatch with regenerated plan")
        }
        if P1IndJSON.int(m, "stepCount") != plan.steps.count {
            problems.append("manifest stepCount != regenerated plan steps")
        }
        if let reqObj = m["requirements"] as? [String: Any] {
            if canonicalData(reqObj) != canonicalData(plan.requirements) {
                problems.append("manifest requirements differ from catalog requirements")
            }
        } else {
            problems.append("manifest requirements missing or wrong type")
        }
        if let ppObj = m["planParams"] as? [String: Any] {
            if canonicalData(ppObj) != canonicalData(P2IndBundleIO.planParams(plan)) {
                problems.append("manifest planParams differ from catalog plan")
            }
        } else {
            problems.append("manifest planParams missing")
        }

        let recomputed = run(plan, runSHA: runSHA, targetKind: targetKind, partial: partial)
        if bundle.rows.count != recomputed.records.count {
            problems.append("records line count \(bundle.rows.count) != expected \(recomputed.records.count)")
        }
        var checked = 0
        for i in 0..<Swift.min(bundle.rows.count, recomputed.records.count) {
            let row = bundle.rows[i]
            let expectedRow = recomputed.records[i]
            if P1IndJSON.bool(row, "ok") == nil || P1IndJSON.bool(row, "boolResult") == nil {
                problems.append("row \(i) ok/boolResult not strict bool")
            }
            if canonicalData(row) != canonicalData(expectedRow) {
                problems.append("row \(i) does not match offline production replay")
            }
            if P1IndJSON.string(row, "scenario") != plan.catalogID {
                problems.append("row \(i) scenario tag mismatch")
            }
            checked += 1
        }

        if let recordedFaults = m["faults"] as? [String: Any] {
            if canonicalData(recordedFaults) != canonicalData(recomputed.manifest["faults"] as Any) {
                problems.append("manifest faults counters differ from offline replay")
            }
        } else {
            problems.append("manifest faults missing")
        }
        if canonicalData(bundle.faultTimeline) != canonicalData(recomputed.faultTimeline) {
            problems.append("fault-timeline.json does not match offline replay fault timeline")
        }

        if P1IndJSON.int(s, "total") != plan.steps.count
            || P1IndJSON.int(s, "passed") != P1IndJSON.int(recomputed.summary, "passed")
            || P1IndJSON.int(s, "failed") != P1IndJSON.int(recomputed.summary, "failed")
            || P1IndJSON.int(s, "unverified") != P1IndJSON.int(recomputed.summary, "unverified") {
            problems.append("summary counts do not match offline replay")
        }

        let recomputedFailed = P1IndJSON.int(recomputed.summary, "failed") ?? 0
        let recomputedUnmet = !recomputed.unmetRequirements.isEmpty
        if manifestVerdict == "pass" && (recomputedFailed > 0 || recomputedUnmet || partial || !problems.isEmpty) {
            problems.append("manifest claims pass but offline replay found failures, partial, unmet non-vacuity, or integrity problems")
        }

        let integrityOK = problems.isEmpty && recomputedFailed == 0
        let verdict: P1IndBundleReport.Verdict
        if !integrityOK {
            verdict = .fail
        } else if manifestVerdict == "unverified" || partial || recomputedUnmet {
            verdict = .unverified
        } else if manifestVerdict == "pass" {
            verdict = .pass
        } else {
            verdict = .fail
        }
        return P1IndBundleReport(verdict: verdict, problems: problems, checkedCount: checked,
                                 failedCount: recomputedFailed, partial: partial,
                                 targetKind: targetKind, runSHA: runSHA)
    }
}
