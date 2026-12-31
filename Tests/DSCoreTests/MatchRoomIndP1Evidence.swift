import Foundation
import DSCore
import DSCoreRoomBenchEvidence

// P1 独立测试证据格式与离线复核：证据文件与测试进程解耦，离线复核只从磁盘读取记录，
// 按 catalogID + seed 重新生成测试计划（防删行/缩容/换输入），并用生产解码器和独立参考模型逐条重算。

enum P1IndJSON {
    static func line(_ object: [String: Any]) -> Data {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        var out = data
        out.append(10)
        return out
    }

    static func makeJSONL(_ rows: [[String: Any]]) -> Data {
        var out = Data()
        for row in rows { out.append(line(row)) }
        return out
    }

    static func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    static func parseJSONLStrict(_ data: Data) -> (rows: [[String: Any]]?, problem: String?) {
        guard !data.isEmpty, data.last == 10 else { return (nil, "jsonl empty or missing trailing newline") }
        if let fast = indFastParseJSONLObjects(data) {
            return (fast, nil)
        }
        var body = data
        body.removeLast()
        let lines = body.split(separator: 10, omittingEmptySubsequences: false)
        var rows: [[String: Any]] = []
        for (i, sub) in lines.enumerated() {
            guard !sub.isEmpty else { return (nil, "empty jsonl line \(i + 1)") }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(sub)) as? [String: Any] else {
                return (nil, "unparseable jsonl line \(i + 1)")
            }
            rows.append(obj)
        }
        return (rows, nil)
    }

    static func canonicalPlanDigest(_ tokens: [String]) -> String {
        // FNV-1a 64-bit 双通道摘要，仅作防误改一致性绑定（安全对抗篡改由离线逐行重算兜底）。
        var h1: UInt64 = 0xCBF2_9CE4_8422_2325
        var h2: UInt64 = 0x8422_2325_CBF2_9CE4
        for token in tokens {
            for b in token.utf8 {
                h1 ^= UInt64(b); h1 = h1 &* 0x0000_0100_0000_01B3
                h2 &+= UInt64(b); h2 = (h2 ^ 0x9E37_79B9_7F4A_7C15) &* 0xBF58_476D_1CE4_E5B9
            }
            h1 ^= 0xFF; h1 = h1 &* 0x0000_0100_0000_01B3
            h2 &+= 0xFF
        }
        return String(format: "%016llx%016llx", h1, h2)
    }

    static func uint(_ obj: [String: Any], _ key: String) -> UInt64? { EvidenceValue.unsignedInteger(obj[key]) }
    static func int(_ obj: [String: Any], _ key: String) -> Int? {
        guard let u = EvidenceValue.unsignedInteger(obj[key]), u <= UInt64(Int.max) else { return nil }
        return Int(u)
    }
    static func bool(_ obj: [String: Any], _ key: String) -> Bool? { EvidenceValue.flag(obj[key]) }
    static func string(_ obj: [String: Any], _ key: String) -> String? { EvidenceValue.text(obj[key]) }

    static func optionalTimeString(_ value: TimeInterval?) -> String {
        guard let v = value, v.isFinite else { return "nil" }
        return String(format: "%.9f", v)
    }
}

struct P1IndBundleReport {
    enum Verdict: String { case pass, fail, unverified }
    var verdict: Verdict
    var problems: [String]
    var checkedCount: Int
    var failedCount: Int
    var partial: Bool
    var targetKind: String
    var runSHA: String

    func allowsClaimingProductionPass(expectedTargetKind: String) -> Bool {
        verdict == .pass && !partial && problems.isEmpty && failedCount == 0
            && targetKind == expectedTargetKind && runSHA.count == 40
            && runSHA.allSatisfy { $0.isHexDigit }
    }
}

enum P1IndBundleWriter {
    static func write(dir: String, manifest: [String: Any], records: [[String: Any]],
                      summary: [String: Any], cleanup: [String: Any]) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let writeData: (Data, String) throws -> Void = { data, name in
            try data.write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name)))
        }
        try writeData(try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]), "manifest.json")
        try writeData(P1IndJSON.makeJSONL(records), "records.jsonl")
        try writeData(try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]), "summary.json")
        try writeData(try JSONSerialization.data(withJSONObject: cleanup, options: [.sortedKeys]), "cleanup.json")
    }
}

enum P1IndBundleLoader {
    struct RawBundle {
        var manifest: [String: Any]
        var rows: [[String: Any]]
        var summary: [String: Any]
        var cleanup: [String: Any]
    }

    static func load(dir: String) -> (RawBundle?, [String]) {
        let fm = FileManager.default
        var problems: [String] = []
        func readJSON(_ name: String) -> [String: Any]? {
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
        let manifest = readJSON("manifest.json")
        let summary = readJSON("summary.json")
        let cleanup = readJSON("cleanup.json")
        var rows: [[String: Any]]?
        let recPath = (dir as NSString).appendingPathComponent("records.jsonl")
        if let data = try? Data(contentsOf: URL(fileURLWithPath: recPath)) {
            let parsed = P1IndJSON.parseJSONLStrict(data)
            if let problem = parsed.problem { problems.append(problem) } else { rows = parsed.rows }
        } else {
            problems.append("missing file records.jsonl")
        }
        guard let m = manifest, let s = summary, let c = cleanup, let r = rows, problems.isEmpty else {
            return (nil, problems)
        }
        if P1IndJSON.string(m, "format") != "matchsticks-ind-p1-evidence-v1" { problems.append("bad manifest format") }
        if P1IndJSON.bool(c, "completed") != true || P1IndJSON.int(c, "tempFilesLeft") != 0 || P1IndJSON.int(c, "processesLeft") != 0 {
            problems.append("cleanup record not clean")
        }
        return (RawBundle(manifest: m, rows: r, summary: s, cleanup: c), problems)
    }

    static func headerChecks(_ bundle: RawBundle, expectedSuiteKind: String) -> (problems: [String], partial: Bool, targetKind: String, runSHA: String, seed: UInt64) {
        var problems: [String] = []
        let m = bundle.manifest
        let suiteKind = P1IndJSON.string(m, "suiteKind") ?? ""
        if suiteKind != expectedSuiteKind { problems.append("suiteKind \(suiteKind) != \(expectedSuiteKind)") }
        let partial = P1IndJSON.bool(m, "partial")
        if partial == nil { problems.append("partial must be bool") }
        let targetKind = P1IndJSON.string(m, "targetKind") ?? ""
        if targetKind.isEmpty { problems.append("targetKind missing") }
        let runSHA = P1IndJSON.string(m, "runSHA") ?? ""
        if runSHA.count != 40 || !runSHA.allSatisfy({ $0.isHexDigit }) || runSHA.allSatisfy({ $0 == "0" }) {
            problems.append("runSHA invalid or all-zero placeholder")
        }
        let seedOpt = P1IndJSON.uint(m, "seed")
        if seedOpt == nil { problems.append("seed missing or wrong type") }
        let verdictRaw = P1IndJSON.string(m, "verdict") ?? ""
        if !["pass", "fail", "unverified"].contains(verdictRaw) { problems.append("manifest verdict invalid") }
        let summaryVerdict = P1IndJSON.string(bundle.summary, "verdict") ?? ""
        if summaryVerdict != verdictRaw { problems.append("summary verdict disagrees with manifest") }
        return (problems, partial ?? true, targetKind, runSHA, seedOpt ?? 0)
    }
}

enum P1IndCodecEvidence {
    static func verify(dir: String,
                       regeneratePlan: (_ catalogID: String, _ seed: UInt64) -> [String]?) -> P1IndBundleReport {
        let (loaded, loadProblems) = P1IndBundleLoader.load(dir: dir)
        guard let bundle = loaded else {
            return P1IndBundleReport(verdict: .fail, problems: loadProblems, checkedCount: 0,
                                     failedCount: 0, partial: true, targetKind: "", runSHA: "")
        }
        let h = P1IndBundleLoader.headerChecks(bundle, expectedSuiteKind: "codec-diff")
        var problems = loadProblems + h.problems
        let m = bundle.manifest
        let catalogID = P1IndJSON.string(m, "catalogID") ?? ""
        guard let plan = regeneratePlan(catalogID, h.seed) else {
            problems.append("unknown catalogID \(catalogID)")
            return P1IndBundleReport(verdict: .fail, problems: problems, checkedCount: 0,
                                     failedCount: 0, partial: h.partial, targetKind: h.targetKind, runSHA: h.runSHA)
        }
        if P1IndJSON.string(m, "planDigest") != P1IndJSON.canonicalPlanDigest(plan) {
            problems.append("planDigest does not match regenerated plan")
        }
        if P1IndJSON.int(m, "caseCount") != plan.count {
            problems.append("manifest caseCount != regenerated plan count")
        }
        if bundle.rows.count != plan.count {
            problems.append("records.jsonl line count \(bundle.rows.count) != plan \(plan.count)")
        }

        var recomputedFailed = 0
        var recomputedPassed = 0
        var checked = 0
        var unverifiedMarked = 0
        for i in 0..<min(bundle.rows.count, plan.count) {
            let row = bundle.rows[i]
            guard P1IndJSON.int(row, "index") == i else {
                problems.append("row \(i) index mismatch")
                continue
            }
            guard let token = P1IndJSON.string(row, "token"), token == plan[i] else {
                problems.append("row \(i) token != regenerated plan token")
                continue
            }
            let parts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { problems.append("bad token at \(i)"); continue }
            let wire = String(parts[0])
            let bytes = P1IndHex.bytes(String(parts[1]))
            if P1IndHex.hex(bytes) != String(parts[1]) {
                problems.append("row \(i) inputHex not canonical lowercase hex")
            }
            let refAccept: Bool
            let prodAccept: Bool
            var semanticOK = true
            switch wire {
            case "msrm":
                let refFrame = P1RWire.decode(bytes)
                refAccept = refFrame != nil
                let prodDecoded = MatchRoomMultilinkCodec.decode(Data(bytes))
                var prodFrame: MatchRoomMultilinkProtocol.Frame?
                if case .success(let f) = prodDecoded { prodFrame = f; prodAccept = true } else { prodAccept = false }
                if let rf = refFrame, let pf = prodFrame {
                    if P1RFrame.fromProd(pf) != rf { semanticOK = false }
                    if let reEncoded = try? MatchRoomMultilinkCodec.encode(pf), Array(reEncoded) != bytes { semanticOK = false }
                    if P1RWire.encode(rf) != bytes { semanticOK = false }
                }
            case "msrd":
                let refD = P1RDiscovery.decode(bytes)
                refAccept = refD != nil
                let prodD = MatchRoomMultilinkDiscoveryPacket.decode(Data(bytes))
                var prodPacket: MatchRoomMultilinkDiscoveryPacket?
                if case .success(let p) = prodD { prodPacket = p; prodAccept = true } else { prodAccept = false }
                if let rd = refD, let pp = prodPacket {
                    if P1RDiscovery.fromProd(pp) != rd { semanticOK = false }
                    if let reEncoded = try? pp.encode(), Array(reEncoded) != bytes { semanticOK = false }
                    if rd.encode() != bytes { semanticOK = false }
                }
            case "blemeta":
                let refB = P1RBLEMeta.decode(bytes)
                refAccept = refB != nil
                let prodB = MatchRoomMultilinkBluetoothMeta.decode(Data(bytes))
                var prodMeta: MatchRoomMultilinkBluetoothMeta?
                if case .success(let m) = prodB { prodMeta = m; prodAccept = true } else { prodAccept = false }
                if let rb = refB, let pm = prodMeta {
                    if P1RBLEMeta.fromProd(pm) != rb { semanticOK = false }
                    if let reEncoded = try? pm.encode(), Array(reEncoded) != bytes { semanticOK = false }
                    if rb.encode() != bytes { semanticOK = false }
                }
            default:
                problems.append("row \(i) unknown wire \(wire)")
                continue
            }
            checked += 1
            if P1IndJSON.bool(row, "unverified") == true { unverifiedMarked += 1 }
            let exp = P1IndJSON.bool(row, "expectAccept")
            let act = P1IndJSON.bool(row, "actualAccept")
            let ok = P1IndJSON.bool(row, "ok")
            guard let exp, let act, let ok else {
                problems.append("row \(i) missing strict bool fields")
                continue
            }
            let expectedOK = (refAccept == prodAccept) && semanticOK
            let recordConsistent = exp == refAccept && act == prodAccept && ok == expectedOK
            if !recordConsistent {
                problems.append("row \(i) recorded outcome inconsistent with offline recompute")
            }
            if !expectedOK {
                recomputedFailed += 1
                if refAccept != prodAccept {
                    problems.append("row \(i) production decode disagrees with independent spec oracle (wire=\(wire), ref=\(refAccept), prod=\(prodAccept))")
                } else {
                    problems.append("row \(i) decoded value or canonical re-encoding mismatch (wire=\(wire))")
                }
            } else if ok && exp == refAccept && act == prodAccept && P1IndJSON.bool(row, "unverified") != true {
                recomputedPassed += 1
            }
        }

        let s = bundle.summary
        let totalCount = P1IndJSON.int(s, "total")
        let passedCount = P1IndJSON.int(s, "passed")
        let failedCountField = P1IndJSON.int(s, "failed")
        if totalCount != plan.count || passedCount != recomputedPassed || failedCountField != recomputedFailed {
            problems.append("summary counts mismatch recomputed (total/passed/failed)")
        }
        let manifestVerdict = P1IndJSON.string(m, "verdict") ?? ""
        if manifestVerdict == "pass" && (failedCountField != 0 || recomputedFailed > 0 || unverifiedMarked > 0) {
            problems.append("summary/manifest claims pass but recompute found failures or unverified rows")
        }

        let integrityOK = problems.isEmpty && recomputedFailed == 0 && totalCount == plan.count && failedCountField == 0
        let verdict: P1IndBundleReport.Verdict
        if !integrityOK {
            verdict = .fail
        } else if manifestVerdict == "unverified" || h.partial || unverifiedMarked > 0 {
            verdict = .unverified
        } else if manifestVerdict == "pass" {
            verdict = .pass
        } else {
            verdict = .fail
        }
        return P1IndBundleReport(verdict: verdict, problems: problems, checkedCount: checked,
                                 failedCount: recomputedFailed, partial: h.partial,
                                 targetKind: h.targetKind, runSHA: h.runSHA)
    }
}
