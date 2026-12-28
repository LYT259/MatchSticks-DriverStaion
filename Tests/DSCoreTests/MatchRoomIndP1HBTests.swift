import Foundation
import DSCore

// P1 心跳故障在线测试、磁盘离线重放验证，以及证据/Oracle/目标范围负例。

private func hbFileURL(_ dir: String, _ name: String) -> URL {
    URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name))
}

private func readObjFile(_ dir: String, _ name: String) -> [String: Any]? {
    guard let d = try? Data(contentsOf: hbFileURL(dir, name)) else { return nil }
    return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
}

private func writeObjFile(_ dir: String, _ name: String, _ obj: [String: Any]) {
    let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    try! d.write(to: hbFileURL(dir, name))
}

private func readRowsFile(_ dir: String) -> [[String: Any]]? {
    guard let d = try? Data(contentsOf: hbFileURL(dir, "records.jsonl")) else { return nil }
    let parsed = P1IndJSON.parseJSONLStrict(d)
    guard parsed.problem == nil, let rows = parsed.rows else { return nil }
    return rows
}

private func writeRowsFile(_ dir: String, _ rows: [[String: Any]]) {
    try! P1IndJSON.makeJSONL(rows).write(to: hbFileURL(dir, "records.jsonl"))
}

private func copyEvidenceDir(_ src: String, _ label: String) -> String {
    let dst = p1TempEvidenceRoot("neg-\(label)")
    try? FileManager.default.removeItem(atPath: dst)
    try! FileManager.default.copyItem(atPath: src, toPath: dst)
    return dst
}

func indP1HeartbeatFaultAndOfflineReplay() {
    let sha = P1IndSHA.evidenceSHA()
    check(sha.count == 40 && sha != String(repeating: "0", count: 40), "P1 heartbeat run SHA valid (origin=\(P1IndSHA.originLabel(for: sha)))")
    let keys = P1HBScriptGenerator.scenarioKeys
    check(keys.count >= 15 && Set(keys).count == keys.count, "P1 heartbeat scenario catalog has 15 distinct scenarios")

    let rootDir = p1TempEvidenceRoot("hb-matrix")
    try? FileManager.default.removeItem(atPath: rootDir)
    var totalSteps = 0
    var totalOfflineChecked = 0
    var aggregateFaults: [String: Int] = [:]
    var scenarioPassCount = 0
    var secondSeedPassCount = 0

    for (idx, key) in keys.enumerated() {
        let cID = P1HBScriptGenerator.catalogID(for: key)
        let seed = 0xB10B_2026_0000 &+ UInt64(idx) &* 65_537
        guard let plan = P1HBScriptGenerator.regenerate(catalogID: cID, seed: seed) else {
            check(false, "P1 HB plan missing for \(key)")
            continue
        }
        totalSteps += plan.steps.count
        let out = P1HBRunAndVerify.run(plan, runSHA: sha)

        // 在线严格核对：所有步骤 ADR 不变量 + 生产与 Ref 一致 + 非空故障条件全部满足
        if out.naturalVerdict != "pass" {
            let badRows = out.records.filter { ($0["ok"] as? Bool) == false }.prefix(3)
            print("    [P1-HB-ONLINE-FAIL] \(key) verdict=\(out.naturalVerdict) unmet=\(out.unmetRequirements)")
            for r in badRows { print("      bad row: \(r)") }
        }
        check(out.naturalVerdict == "pass" && out.unmetRequirements.isEmpty && out.records.count == plan.steps.count,
              "P1 HB online production pass and non-vacuity for \(key) (steps=\(plan.steps.count), natural=\(out.naturalVerdict), unmet=\(out.unmetRequirements.count))")

        // 在线两次运行逐字节一致（可重复性）
        let out2 = P1HBRunAndVerify.run(plan, runSHA: sha)
        check(P1IndJSON.makeJSONL(out.records) == P1IndJSON.makeJSONL(out2.records),
              "P1 HB deterministic repeat produces byte-identical records for \(key)")

        // 写入磁盘并从磁盘离线重放生产 HeartbeatLedger + Codec 验证
        let subDir = (rootDir as NSString).appendingPathComponent(key)
        do {
            try P1IndBundleWriter.write(dir: subDir, manifest: out.manifest, records: out.records,
                                        summary: out.summary, cleanup: out.cleanup)
            let report = P1HBRunAndVerify.verify(dir: subDir, regeneratePlan: P1HBScriptGenerator.regenerate)
            for p in report.problems.prefix(5) { print("    [P1-HB-OFFLINE-PROB] \(key): \(p)") }
            if report.verdict == .pass && report.problems.isEmpty && report.failedCount == 0
                && report.checkedCount == plan.steps.count {
                scenarioPassCount += 1
                totalOfflineChecked += report.checkedCount
            } else {
                check(false, "P1 HB offline replay verification failed for \(key) (verdict=\(report.verdict.rawValue), failed=\(report.failedCount))")
            }
            check(report.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
                  "P1 HB evidence allows production P1 protocol pass claim for \(key)")
        } catch {
            check(false, "P1 HB write bundle failed for \(key): \(error)")
        }

        if let faults = out.manifest["faults"] as? [String: Int] {
            for (k, v) in faults { aggregateFaults[k, default: 0] += v }
        }

        // 第二组独立种子在内存中再跑一遍（不针对单一 lucky seed 调参）
        let seed2 = seed &* 31 &+ 7
        if let plan2 = P1HBScriptGenerator.regenerate(catalogID: cID, seed: seed2) {
            let outSeed2 = P1HBRunAndVerify.run(plan2, runSHA: sha)
            if outSeed2.naturalVerdict != "pass" {
                let badRows2 = outSeed2.records.filter { ($0["ok"] as? Bool) == false }.prefix(2)
                print("    [P1-HB-SEED2-FAIL] \(key) unmet=\(outSeed2.unmetRequirements)")
                for r in badRows2 { print("      seed2 bad row: \(r)") }
            }
            if outSeed2.naturalVerdict == "pass" && outSeed2.unmetRequirements.isEmpty {
                secondSeedPassCount += 1
            }
        }
    }

    if let exp = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_P1_EVIDENCE_DIR"], !exp.isEmpty {
        let dst = (exp as NSString).appendingPathComponent("heartbeat-matrix")
        try? FileManager.default.removeItem(atPath: dst)
        try? FileManager.default.createDirectory(atPath: exp, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: rootDir, toPath: dst)
        var allThere = true
        for key in keys {
            if !FileManager.default.fileExists(atPath: (dst as NSString).appendingPathComponent("\(key)/records.jsonl")) { allThere = false }
        }
        check(allThere, "P1 explicit heartbeat matrix evidence export persisted all 15 scenario bundles")
    }
    try? FileManager.default.removeItem(atPath: rootDir)

    check(scenarioPassCount == keys.count, "P1 HB all \(keys.count) scenarios pass offline production replay (\(scenarioPassCount)/\(keys.count))")
    check(secondSeedPassCount == keys.count, "P1 HB all scenarios also pass on independent second seeds (\(secondSeedPassCount)/\(keys.count))")
    check(totalSteps >= 500 && totalOfflineChecked == totalSteps, "P1 HB non-trivial total steps and offline checked count (steps=\(totalSteps), checked=\(totalOfflineChecked))")

    // 全矩阵聚合非空覆盖指标（每项必须大于阈值，证明不是空跑）
    check((aggregateFaults["outcome:fresh"] ?? 0) >= 30, "P1 HB aggregate fresh proofs >= 30 (got \(aggregateFaults["outcome:fresh"] ?? 0))")
    check((aggregateFaults["outcome:duplicate"] ?? 0) >= 10, "P1 HB aggregate duplicates exercised")
    check((aggregateFaults["outcome:stale"] ?? 0) >= 8, "P1 HB aggregate stale sequences exercised")
    check((aggregateFaults["outcome:wrongAttachment"] ?? 0) >= 4, "P1 HB aggregate wrong attachment exercised (count=\(aggregateFaults["outcome:wrongAttachment"] ?? 0))")
    check((aggregateFaults["outcome:unknownProof"] ?? 0) >= 3, "P1 HB aggregate unknown proof exercised")
    check((aggregateFaults["outcome:expiredProof"] ?? 0) >= 1, "P1 HB expired echo proof exercised")
    check((aggregateFaults["outcome:futureProof"] ?? 0) >= 1, "P1 HB future proof (clock reversal) exercised")
    check((aggregateFaults["outcome:decodeRejected"] ?? 0) >= 3, "P1 HB malformed wire frames rejected before ledger")
    check((aggregateFaults["presence_offline"] ?? 0) >= 10 && (aggregateFaults["presence_online"] ?? 0) >= 20,
          "P1 HB both offline timeout and online proof states exercised (offline=\(aggregateFaults["presence_offline"] ?? 0), online=\(aggregateFaults["presence_online"] ?? 0))")
    print("  [indP1HB] scenarios \(scenarioPassCount)/\(keys.count), seed2 \(secondSeedPassCount)/\(keys.count), total steps \(totalSteps), fresh=\(aggregateFaults["outcome:fresh"] ?? 0), stale=\(aggregateFaults["outcome:stale"] ?? 0), dup=\(aggregateFaults["outcome:duplicate"] ?? 0)")
}

func indP1EvidenceAndOracleNegativeControls() {
    let sha = P1IndSHA.evidenceSHA()
    let codecRegen: (String, UInt64) -> [String]? = { cID, s in P1CodecPlanCatalog.tokensFor(catalogID: cID, seed: s) }
    let expectedProdKind = P1CodecOnline.productionTargetKind

    // A. 编解码证据负例基线
    let smallSeed: UInt64 = 77_777
    guard let smallPlan = P1CodecPlanCatalog.plan(catalogID: P1CodecPlanCatalog.smallCatalogID, seed: smallSeed) else {
        check(false, "small codec plan failed")
        return
    }
    let baseCodecDir = p1TempEvidenceRoot("neg-codec-base")
    let baseCodec = P1CodecOnline.buildBundleTokens(tokens: smallPlan.tokens, mustReject: smallPlan.mustReject,
                                                    runSHA: sha, catalogID: P1CodecPlanCatalog.smallCatalogID, seed: smallSeed)
    try! P1IndBundleWriter.write(dir: baseCodecDir, manifest: baseCodec.manifest, records: baseCodec.rows,
                                 summary: baseCodec.summary, cleanup: baseCodec.cleanup)
    let baseReport = P1IndCodecEvidence.verify(dir: baseCodecDir, regeneratePlan: codecRegen)
    check(baseReport.verdict == .pass && baseReport.problems.isEmpty
          && baseReport.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind),
          "negative controls codec baseline is clean .pass and allows production claim")

    var tempDirsToClean: [String] = [baseCodecDir]

    func runCodecMutation(_ label: String, expectVerdict: String, mutate: (String) -> Void) {
        let dir = copyEvidenceDir(baseCodecDir, "codec-\(label)")
        tempDirsToClean.append(dir)
        mutate(dir)
        let r = P1IndCodecEvidence.verify(dir: dir, regeneratePlan: codecRegen)
        check(r.verdict.rawValue == expectVerdict && !r.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind),
              "codec negative control '\(label)' must yield \(expectVerdict) and never allow pass claim (got \(r.verdict.rawValue), allows=\(r.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind)), problems=\(r.problems.prefix(2)))")
    }

    runCodecMutation("missing-summary", expectVerdict: "fail") { d in
        try? FileManager.default.removeItem(atPath: hbFileURL(d, "summary.json").path)
    }
    runCodecMutation("missing-manifest", expectVerdict: "fail") { d in
        try? FileManager.default.removeItem(atPath: hbFileURL(d, "manifest.json").path)
    }
    runCodecMutation("truncated-last-line", expectVerdict: "fail") { d in
        let url = hbFileURL(d, "records.jsonl")
        var data = try! Data(contentsOf: url)
        data.removeLast()
        try! data.write(to: url)
    }
    runCodecMutation("delete-5-middle-lines", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows.removeSubrange(50..<55)
        writeRowsFile(d, rows)
    }
    runCodecMutation("duplicate-line", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows.insert(rows[30], at: 31)
        writeRowsFile(d, rows)
    }
    runCodecMutation("flip-expect-with-self-consistent-ok", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        var r = rows[10]
        let newExp = !(r["expectAccept"] as! Bool)
        let act = r["actualAccept"] as! Bool
        r["expectAccept"] = newExp
        r["ok"] = (newExp == act)
        rows[10] = r
        writeRowsFile(d, rows)
    }
    runCodecMutation("flip-actual-accept", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        var r = rows[11]
        r["actualAccept"] = !(r["actualAccept"] as! Bool)
        rows[11] = r
        writeRowsFile(d, rows)
    }
    runCodecMutation("swap-token-with-honest-labels", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows[12]["token"] = rows[40]["token"]
        writeRowsFile(d, rows)
    }
    runCodecMutation("shrink-plan-recompute-digest", expectVerdict: "fail") { d in
        let keep = 80
        var m = readObjFile(d, "manifest.json")!
        let allTokens = (0..<keep).compactMap { readRowsFile(d)?[$0]["token"] as? String }
        var rows = readRowsFile(d)!
        rows = Array(rows.prefix(keep))
        for i in 0..<rows.count { rows[i]["index"] = i }
        let passed = rows.filter { $0["ok"] as? Bool == true }.count
        writeRowsFile(d, rows)
        m["caseCount"] = keep
        m["planDigest"] = P1IndJSON.canonicalPlanDigest(allTokens)
        writeObjFile(d, "manifest.json", m)
        var s = readObjFile(d, "summary.json")!
        s["total"] = keep; s["passed"] = passed; s["failed"] = keep - passed
        writeObjFile(d, "summary.json", s)
    }
    runCodecMutation("string-bool-type-confusion", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows[0]["actualAccept"] = "true"
        writeRowsFile(d, rows)
    }
    runCodecMutation("string-index-type-confusion", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows[0]["index"] = "0"
        writeRowsFile(d, rows)
    }
    runCodecMutation("change-seed-in-manifest", expectVerdict: "fail") { d in
        var m = readObjFile(d, "manifest.json")!
        m["seed"] = smallSeed + 1
        writeObjFile(d, "manifest.json", m)
    }
    runCodecMutation("self-consistent-unverified-row", expectVerdict: "unverified") { d in
        var rows = readRowsFile(d)!
        rows[0]["unverified"] = true
        writeRowsFile(d, rows)
        var s = readObjFile(d, "summary.json")!
        let passed = rows.filter { ($0["ok"] as? Bool == true) && ($0["unverified"] == nil || ($0["unverified"] as? Bool) != true) }.count
        s["passed"] = passed; s["verdict"] = "unverified"
        writeObjFile(d, "summary.json", s)
        var m = readObjFile(d, "manifest.json")!
        m["verdict"] = "unverified"
        writeObjFile(d, "manifest.json", m)
    }
    runCodecMutation("dirty-cleanup", expectVerdict: "fail") { d in
        var c = readObjFile(d, "cleanup.json")!
        c["tempFilesLeft"] = 2
        writeObjFile(d, "cleanup.json", c)
    }
    runCodecMutation("unknown-run-sha", expectVerdict: "fail") { d in
        var m = readObjFile(d, "manifest.json")!
        m["runSHA"] = "unknown"
        writeObjFile(d, "manifest.json", m)
    }
    runCodecMutation("short-run-sha", expectVerdict: "fail") { d in
        var m = readObjFile(d, "manifest.json")!
        m["runSHA"] = "123456"
        writeObjFile(d, "manifest.json", m)
    }
    runCodecMutation("all-zero-run-sha", expectVerdict: "fail") { d in
        var m = readObjFile(d, "manifest.json")!
        m["runSHA"] = String(repeating: "0", count: 40)
        writeObjFile(d, "manifest.json", m)
    }

    // 自洽 partial（manifest.partial = true 且 verdict 自洽标 unverified）：必须 exit unverified 而非 pass
    do {
        let partialDir = p1TempEvidenceRoot("neg-codec-partial")
        tempDirsToClean.append(partialDir)
        let b = P1CodecOnline.buildBundleTokens(tokens: smallPlan.tokens, runSHA: sha,
                                                catalogID: P1CodecPlanCatalog.smallCatalogID, seed: smallSeed, partial: true)
        try! P1IndBundleWriter.write(dir: partialDir, manifest: b.manifest, records: b.rows, summary: b.summary, cleanup: b.cleanup)
        let r = P1IndCodecEvidence.verify(dir: partialDir, regeneratePlan: codecRegen)
        check(r.verdict == .unverified && r.problems.isEmpty && !r.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind),
              "codec self-consistent partial run yields clean unverified and never allows pass")
    }

    // 模型目标证据：自身范围复核可过，但绝不能冒领生产 P1 通过
    do {
        let modelDir = p1TempEvidenceRoot("neg-codec-model-target")
        tempDirsToClean.append(modelDir)
        let b = P1CodecOnline.buildBundleTokens(tokens: smallPlan.tokens, runSHA: sha,
                                                catalogID: P1CodecPlanCatalog.smallCatalogID, seed: smallSeed,
                                                targetKind: "p0-simulation-model")
        try! P1IndBundleWriter.write(dir: modelDir, manifest: b.manifest, records: b.rows, summary: b.summary, cleanup: b.cleanup)
        let r = P1IndCodecEvidence.verify(dir: modelDir, regeneratePlan: codecRegen)
        check(r.verdict == .pass
              && !r.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind)
              && r.allowsClaimingProductionPass(expectedTargetKind: "p0-simulation-model"),
              "simulation model evidence can never claim production P1 protocol pass")
    }

    // B. 坏解码器行为负例：3 种典型生产解码 bug 在线差分即抓出，且试图报 pass 时离线重放也判 fail
    let badCatalogID = "p1-custom-bad-decoder-catalog"
    let badSeed: UInt64 = 8888
    let msrmTokens = smallPlan.tokens.filter { $0.hasPrefix("msrm:") }
    let baseValidTokens = Array(msrmTokens.prefix(20))
    let badCRCTokens: [String] = (20..<50).compactMap { idx in
        guard idx < msrmTokens.count else { return nil }
        var b = P1IndHex.bytes(String(msrmTokens[idx].dropFirst(5)))
        b[b.count - 1] ^= 0xFF
        return "msrm:" + P1IndHex.hex(b)
    }
    let wrongVerTokens: [String] = (50..<80).compactMap { idx in
        guard idx < msrmTokens.count else { return nil }
        var b = P1IndHex.bytes(String(msrmTokens[idx].dropFirst(5)))
        b[4] = 1
        b = P1RawByte.recomputedCRC(b)
        return "msrm:" + P1IndHex.hex(b)
    }
    let badTokens = baseValidTokens + badCRCTokens + wrongVerTokens
    let customRegen: (String, UInt64) -> [String]? = { cID, s in
        (cID == badCatalogID && s == badSeed) ? badTokens : nil
    }

    func runBadDecoderCase(_ label: String, decodeFn: (Data) -> MatchRoomMultilinkProtocol.Frame?) {
        // 在线差分（使用测试给定的被测解码器函数，Ref 仍为独立参考模型）
        var onlineFailed = 0
        var rows: [[String: Any]] = []
        for (i, token) in badTokens.enumerated() {
            let hexPart = String(token.dropFirst("msrm:".count))
            let bytes = P1IndHex.bytes(hexPart)
            let refAccept = P1RWire.decode(bytes) != nil
            let prodOpt = decodeFn(Data(bytes))
            let actAccept = prodOpt != nil
            var semOK = true
            if let rf = P1RWire.decode(bytes), let pf = prodOpt {
                if P1RFrame.fromProd(pf) != rf { semOK = false }
            }
            let ok = (refAccept == actAccept) && semOK
            if !ok { onlineFailed += 1 }
            rows.append(["index": i, "token": token, "expectAccept": refAccept, "actualAccept": actAccept, "ok": ok])
        }
        check(onlineFailed > 0 && badTokens.count > 0,
              "bad decoder '\(label)' is caught by online differential oracle (online mismatches=\(onlineFailed))")

        // 构造一份在线谎报 pass 的证据包，离线复核必须用真实生产解码器重放并判 fail
        let dir = p1TempEvidenceRoot("neg-bad-decoder-\(label)")
        tempDirsToClean.append(dir)
        var rowsForLie = rows
        for i in 0..<rowsForLie.count { rowsForLie[i]["ok"] = true }
        let manifest: [String: Any] = [
            "format": "matchsticks-ind-p1-evidence-v1", "suiteKind": "codec-diff", "catalogID": badCatalogID,
            "seed": NSNumber(value: badSeed), "targetKind": expectedProdKind, "runSHA": sha, "partial": false,
            "caseCount": badTokens.count, "planDigest": P1IndJSON.canonicalPlanDigest(badTokens), "verdict": "pass",
        ]
        let summary: [String: Any] = [
            "total": badTokens.count, "passed": badTokens.count, "failed": 0, "verdict": "pass",
        ]
        let cleanup: [String: Any] = ["completed": true, "tempFilesLeft": 0, "processesLeft": 0]
        try! P1IndBundleWriter.write(dir: dir, manifest: manifest, records: rowsForLie, summary: summary, cleanup: cleanup)
        let r = P1IndCodecEvidence.verify(dir: dir, regeneratePlan: customRegen)
        check(r.verdict == .fail && !r.allowsClaimingProductionPass(expectedTargetKind: expectedProdKind),
              "offline verifier catches lying pass bundle from bad decoder '\(label)' (got \(r.verdict.rawValue))")
    }

    // B1: 忽略 CRC 校验的解码器（重算 CRC 后再调真实解码器）
    runBadDecoderCase("crc-ignoring-decoder") { data in
        let b = Array(data)
        guard b.count >= 14 else { return nil }
        var patched = Array(b[0..<(b.count - 4)])
        patched += P1RawByte.u32(P1IndCRC.checksum(patched))
        if case .success(let f) = MatchRoomMultilinkCodec.decode(Data(patched)) { return f }
        return nil
    }
    // B2: 全拒解码器（永远返回 nil，把合法帧也丢掉）
    runBadDecoderCase("reject-everything-decoder") { _ in nil }
    // B3: 版本检查旁路解码器（把非 2 版本头改成 2 再尝试解码）
    runBadDecoderCase("version-bypass-decoder") { data in
        var b = Array(data)
        guard b.count >= 14, Array(b[0..<4]) == [0x4D, 0x53, 0x52, 0x4D] else { return nil }
        b[4] = 2
        var patched = Array(b[0..<(b.count - 4)])
        patched += P1RawByte.u32(P1IndCRC.checksum(patched))
        if case .success(let f) = MatchRoomMultilinkCodec.decode(Data(patched)) { return f }
        return nil
    }

    // C. 心跳故障证据负例基线
    let hbCatalog = P1HBScriptGenerator.catalogID(for: "delay_jitter_reorder")
    let hbSeed: UInt64 = 42_4242
    guard let hbPlan = P1HBScriptGenerator.regenerate(catalogID: hbCatalog, seed: hbSeed) else {
        check(false, "HB negative baseline plan failed")
        return
    }
    let regenClosure: (String, UInt64) -> P1HBPlan? = { cID, s in P1HBScriptGenerator.regenerate(catalogID: cID, seed: s) }
    let baseHBDir = p1TempEvidenceRoot("neg-hb-base")
    tempDirsToClean.append(baseHBDir)
    let baseHB = P1HBRunAndVerify.run(hbPlan, runSHA: sha)
    try! P1IndBundleWriter.write(dir: baseHBDir, manifest: baseHB.manifest, records: baseHB.records,
                                 summary: baseHB.summary, cleanup: baseHB.cleanup)
    let baseHBReport = P1HBRunAndVerify.verify(dir: baseHBDir, regeneratePlan: regenClosure)
    check(baseHBReport.verdict == .pass && baseHBReport.problems.isEmpty
          && baseHBReport.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
          "HB negative controls baseline is clean .pass and allows production claim")

    func runHBMutation(_ label: String, expectVerdict: String, mutate: (String) -> Void) {
        let dir = copyEvidenceDir(baseHBDir, "hb-\(label)")
        tempDirsToClean.append(dir)
        mutate(dir)
        let r = P1HBRunAndVerify.verify(dir: dir, regeneratePlan: regenClosure)
        check(r.verdict.rawValue == expectVerdict && !r.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
              "HB negative control '\(label)' must yield \(expectVerdict) and never allow pass (got \(r.verdict.rawValue), problems=\(r.problems.prefix(2)))")
    }

    runHBMutation("delete-middle-steps", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows.removeSubrange(5..<10)
        writeRowsFile(d, rows)
    }
    runHBMutation("tamper-fresh-outcome-to-stale", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        guard let idx = rows.firstIndex(where: { $0["outcome"] as? String == "fresh" }) else {
            check(false, "HB baseline must contain at least one fresh verdict row for tamper test")
            return
        }
        rows[idx]["outcome"] = "stale"
        writeRowsFile(d, rows)
    }
    runHBMutation("tamper-lastFreshNs", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        let oldNs = (rows[3]["lastFreshNs"] as? NSNumber)?.uint64Value ?? 0
        rows[3]["lastFreshNs"] = NSNumber(value: oldNs + 5_000_000_000)
        rows[3]["hasLastFresh"] = true
        writeRowsFile(d, rows)
    }
    runHBMutation("tamper-stepHash", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows[4]["stepHash"] = "0000000000000000"
        writeRowsFile(d, rows)
    }
    runHBMutation("change-hb-seed", expectVerdict: "fail") { d in
        var m = readObjFile(d, "manifest.json")!
        m["seed"] = NSNumber(value: hbSeed + 9)
        writeObjFile(d, "manifest.json", m)
    }
    runHBMutation("shrink-hb-steps-recompute-manifest", expectVerdict: "fail") { d in
        guard let plan = P1HBScriptGenerator.regenerate(catalogID: hbCatalog, seed: hbSeed) else { return }
        let keep = max(5, plan.steps.count / 2)
        var rows = readRowsFile(d)!
        rows = Array(rows.prefix(keep))
        writeRowsFile(d, rows)
        var m = readObjFile(d, "manifest.json")!
        m["stepCount"] = keep
        m["planDigest"] = P1IndJSON.canonicalPlanDigest(plan.steps.prefix(keep).map { $0.hashToken })
        writeObjFile(d, "manifest.json", m)
        var s = readObjFile(d, "summary.json")!
        s["total"] = keep
        let okCount = rows.filter { $0["ok"] as? Bool == true }.count
        s["passed"] = okCount; s["failed"] = keep - okCount
        writeObjFile(d, "summary.json", s)
    }
    runHBMutation("dirty-hb-cleanup", expectVerdict: "fail") { d in
        var c = readObjFile(d, "cleanup.json")!
        c["processesLeft"] = 1
        writeObjFile(d, "cleanup.json", c)
    }
    runHBMutation("non-strict-row-type", expectVerdict: "fail") { d in
        var rows = readRowsFile(d)!
        rows[2]["hasLastFresh"] = "false"
        writeRowsFile(d, rows)
    }

    // 自洽 unverified：非空故障要求未满足时在线自然判 unverified，离线也给 unverified 且不允许通过
    do {
        var unmetPlan = hbPlan
        unmetPlan.catalogID = "p1hb-custom-unmet-nonvacuity-v1"
        unmetPlan.requirements = ["fault-that-never-happens": 3]
        for i in 0..<unmetPlan.steps.count { unmetPlan.steps[i].scenario = unmetPlan.catalogID }
        let unmetRegen: (String, UInt64) -> P1HBPlan? = { cID, s in
            cID == unmetPlan.catalogID && s == unmetPlan.seed ? unmetPlan : nil
        }
        let unmetDir = p1TempEvidenceRoot("neg-hb-unmet")
        tempDirsToClean.append(unmetDir)
        let out = P1HBRunAndVerify.run(unmetPlan, runSHA: sha)
        check(out.naturalVerdict == "unverified", "HB non-vacuity unmet online run marks unverified, not pass")
        try! P1IndBundleWriter.write(dir: unmetDir, manifest: out.manifest, records: out.records,
                                     summary: out.summary, cleanup: out.cleanup)
        let r = P1HBRunAndVerify.verify(dir: unmetDir, regeneratePlan: unmetRegen)
        check(r.verdict == .unverified && !r.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
              "HB offline verifier yields unverified for unexercised fault condition")

        // 谎报 unverified 为 pass → fail
        var lieM = out.manifest; lieM["verdict"] = "pass"
        var lieS = out.summary; lieS["verdict"] = "pass"
        let lieDir = p1TempEvidenceRoot("neg-hb-unmet-lie")
        tempDirsToClean.append(lieDir)
        try! P1IndBundleWriter.write(dir: lieDir, manifest: lieM, records: out.records, summary: lieS, cleanup: out.cleanup)
        let rLie = P1HBRunAndVerify.verify(dir: lieDir, regeneratePlan: unmetRegen)
        check(rLie.verdict == .fail && !rLie.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
              "HB claiming pass while fault non-vacuity unmet is rejected as fail")
    }

    // 自洽 partial HB 与模型目标 HB
    do {
        let pDir = p1TempEvidenceRoot("neg-hb-partial")
        tempDirsToClean.append(pDir)
        let out = P1HBRunAndVerify.run(hbPlan, runSHA: sha, partial: true)
        try! P1IndBundleWriter.write(dir: pDir, manifest: out.manifest, records: out.records,
                                     summary: out.summary, cleanup: out.cleanup)
        let r = P1HBRunAndVerify.verify(dir: pDir, regeneratePlan: regenClosure)
        check(r.verdict == .unverified && r.problems.isEmpty
              && !r.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
              "HB self-consistent partial bundle gives unverified and never pass")

        let mDir = p1TempEvidenceRoot("neg-hb-model")
        tempDirsToClean.append(mDir)
        let mOut = P1HBRunAndVerify.run(hbPlan, runSHA: sha, targetKind: "p1-model-simulation")
        try! P1IndBundleWriter.write(dir: mDir, manifest: mOut.manifest, records: mOut.records,
                                     summary: mOut.summary, cleanup: mOut.cleanup)
        let rM = P1HBRunAndVerify.verify(dir: mDir, regeneratePlan: regenClosure)
        check(rM.verdict == .pass && !rM.allowsClaimingProductionPass(expectedTargetKind: P1HBRunAndVerify.targetKindProduction),
              "HB model-scope evidence never allows production target pass claim")
    }

    for d in tempDirsToClean { try? FileManager.default.removeItem(atPath: d) }
    let fm = FileManager.default
    var leftoverCount = 0
    for d in tempDirsToClean where fm.fileExists(atPath: d) { leftoverCount += 1 }
    check(leftoverCount == 0, "P1 negative control temp evidence directories cleaned up (leftover=\(leftoverCount))")
}
