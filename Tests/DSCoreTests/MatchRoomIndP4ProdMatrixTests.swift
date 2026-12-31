import Foundation
import DSCore
import DSCoreFFI

// Stage C 正式生产矩阵证据测试：直接驱动 beta 上合并后的 MatchRoomSafetyAdapter（DSCoreFFI），
// 证据写入磁盘后由 IndEvidenceVerifier 离线重算全部规则，且允许宣称通过的范围严格限定在 P4 本机安全适配层。

private func p4ProdTempDir(_ label: String) -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("p4-prod-ev-\(label)-\(UUID().uuidString)")
}

private func p4ProdSnapshotDirBytes(_ dir: String) -> [String: Data] {
    var out: [String: Data] = [:]
    for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name))) {
            out[name] = d
        }
    }
    return out
}

private func makeP4ProductionBundle(catalogID: String, dispatchMode: MatchRoomSafetyDispatchMode) -> IndEvidenceBundleData {
    let specs = IndP4ProductionCatalog.specs()
    let modeName = dispatchMode == .asyncBackground ? "asyncBackground" : "synchronousAfterLocalSafety"
    return IndMatrixRunner.buildBundle(
        specs: specs, catalogID: catalogID,
        target: [
            "kind": IndP4ProductionCatalog.targetKind,
            "adapter": "MatchRoomSafetyAdapter",
            "dispatchMode": modeName,
            "scope": "P4 local safety state machine and adapter with local safety sink; excludes P2/P3 router/transport integration and P7 hardware",
        ],
        partial: false,
        baselineSHAOverride: p4ProductionSHAOverride()
    ) { context in
        P4SafetyNodeAdapter(context: context, dispatchMode: dispatchMode)
    }
}

@discardableResult
private func verifyAndWriteP4ProductionBundle(_ bundle: IndEvidenceBundleData, label: String) -> IndVerifyReport {
    let onlineFailed = bundle.assertions.filter { $0.result.status != "passed" }
    if !onlineFailed.isEmpty {
        for r in onlineFailed.prefix(6) {
            print("  [P4-PROD-ONLINE-FAIL] \(label) \(r.scenario) \(r.result.ruleID): \(r.result.detail.prefix(160))")
        }
    }
    check(onlineFailed.isEmpty && bundle.assertions.allSatisfy { $0.result.status == "passed" },
          "P4 production online rules all pass (\(label), \(bundle.assertions.count) assertions, failed=\(onlineFailed.count))")

    let dir = p4ProdTempDir(label)
    var cleaned = false
    defer {
        if !cleaned { try? FileManager.default.removeItem(atPath: dir) }
    }
    do {
        try IndEvidenceWriter.writeBundle(dir: dir, manifest: bundle.manifest, eventsData: bundle.eventsData,
                                          assertionsData: bundle.assertionsData, faultTimeline: bundle.faultTimeline,
                                          summary: bundle.summary, cleanup: bundle.cleanup)
    } catch {
        check(false, "P4 production evidence write failed (\(label)): \(error)")
        return IndEvidenceVerifier.verify(directory: dir)
    }
    let beforeBytes = p4ProdSnapshotDirBytes(dir)
    let report = IndEvidenceVerifier.verify(directory: dir)
    for p in report.problems.prefix(6) {
        print("  [P4-PROD-OFFLINE-PROB] \(label) \(p.rule): \(p.detail.prefix(160))")
    }
    check(report.verdict == .pass && report.exitCode == 0 && report.problems.isEmpty
          && report.failedCount == 0 && report.unverifiedCount == 0
          && report.assertionTotal == bundle.assertions.count && report.passedCount == bundle.assertions.count,
          "P4 production evidence passes full offline recompute from disk (\(label), verdict=\(report.verdict.rawValue), assertions=\(report.assertionTotal), problems=\(report.problems.count))")
    let canP4 = report.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind)
    let canBroadProd = report.allowsClaimingPass(targetKind: "production")
    let canP0 = report.allowsClaimingPass(targetKind: "p0-simulation-model")
    let canP1 = report.allowsClaimingPass(targetKind: "production-p1-protocol")
    check(canP4 && !canBroadProd && !canP0 && !canP1,
          "P4 production evidence allows claiming ONLY its exact P4 adapter scope, never broad production or other layers (\(label))")
    check(p4ProdSnapshotDirBytes(dir) == beforeBytes,
          "P4 offline verification never mutates evidence directory (\(label))")

    if let exportRoot = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_P4_EVIDENCE_DIR"], !exportRoot.isEmpty {
        let dst = (exportRoot as NSString).appendingPathComponent(label)
        try? FileManager.default.removeItem(atPath: dst)
        try? FileManager.default.createDirectory(atPath: exportRoot, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: dir, toPath: dst)
        check(FileManager.default.fileExists(atPath: (dst as NSString).appendingPathComponent("verification-report.json")) == false
              && FileManager.default.fileExists(atPath: (dst as NSString).appendingPathComponent("events.jsonl")),
              "P4 explicit evidence export persisted clean raw bundle (\(label))")
        let reportOut = ((exportRoot as NSString).appendingPathComponent("offline-reports") as NSString).appendingPathComponent(label)
        let archivedReport = IndEvidenceVerifier.verify(directory: dst, writeReportTo: reportOut)
        check(archivedReport.verdict == .pass && archivedReport.problems.isEmpty
              && archivedReport.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind),
              "archived P4 evidence copy re-verifies .pass at archive location (\(label))")
    }
    try? FileManager.default.removeItem(atPath: dir)
    cleaned = true
    return report
}

func indP4ProdSyncMatrixTests() {
    let bundle = makeP4ProductionBundle(catalogID: IndP4ProductionCatalog.syncCatalogID,
                                        dispatchMode: .synchronousAfterLocalSafety)
    verifyAndWriteP4ProductionBundle(bundle, label: "sync-main")

    // 同步模式两次独立运行：trace 与断言文件逐字节一致（可重复性）
    let again = makeP4ProductionBundle(catalogID: IndP4ProductionCatalog.syncCatalogID,
                                       dispatchMode: .synchronousAfterLocalSafety)
    check(bundle.eventsData == again.eventsData && bundle.assertionsData == again.assertionsData,
          "P4 production synchronous runs produce byte-identical events and assertions")
    verifyAndWriteP4ProductionBundle(again, label: "sync-repeat")
}

func indP4ProdAsyncMatrixTests() {
    // 默认生产 dispatch 模式（.asyncBackground）连续 3 轮独立矩阵 + 磁盘离线重算
    for round in 0..<3 {
        let bundle = makeP4ProductionBundle(catalogID: IndP4ProductionCatalog.asyncCatalogID,
                                            dispatchMode: .asyncBackground)
        verifyAndWriteP4ProductionBundle(bundle, label: "async-round-\(round + 1)")
    }
}

// MARK: - 生产矩阵证据与行为变异负例

private final class P4BuggySafetyWrapper: IndSUTNodeAdapter {
    enum BugMode { case originNetBeforeSafety, inboundNetBeforeSafety }
    let inner: P4SafetyNodeAdapter
    let context: IndNodeContext
    let mode: BugMode

    init(inner: P4SafetyNodeAdapter, mode: BugMode) {
        self.inner = inner
        self.context = inner.context
        self.mode = mode
    }

    var memberID: UInt32 { inner.memberID }
    var isAlive: Bool { inner.isAlive }

    private func injectEarlyNetworkWrite() {
        let peer: UInt32 = memberID == 1 ? 2 : 1
        guard let link = context.availableLinks(to: peer).first else { return }
        let env = IndEnvelope(version: 2, kind: .log,
                              key: context.makeKey(attachmentID: 1, messageID: 8_000_000 &+ UInt64(memberID) &+ UInt64(context.trace.events.count)),
                              revision: 0, stateFingerprint: 0, matchID: nil, payload: .none)
        _ = context.sendEnvelope(env, to: peer, link: link, isCriticalHint: true)
    }

    func createHostRoom() { inner.createHostRoom() }
    func startJoinSession(links: [IndLinkKind]) { inner.startJoinSession(links: links) }
    func startReconnect(links: [IndLinkKind]) { inner.startReconnect(links: links) }
    func triggerLocalEmergency() {
        if mode == .originNetBeforeSafety { injectEarlyNetworkWrite() }
        inner.triggerLocalEmergency()
    }
    func triggerLocalReturn() { inner.triggerLocalReturn() }
    func triggerLocalLifecycleStop(_ reason: String) { inner.triggerLocalLifecycleStop(reason) }
    func triggerLocalManualEstopReset() { inner.triggerLocalManualEstopReset() }
    func setLocalReadyRequest(_ ready: Bool) { inner.setLocalReadyRequest(ready) }
    func hostAssignStation(_ target: UInt32, station: Int?) { inner.hostAssignStation(target, station: station) }
    func hostStartMatch() { inner.hostStartMatch() }
    func hostAbortMatch() { inner.hostAbortMatch() }
    func hostAdvancePhaseForScenario(_ newPhase: String) { inner.hostAdvancePhaseForScenario(newPhase) }
    func hostReturnToLobby() { inner.hostReturnToLobby() }
    func hostRemoveMember(_ target: UInt32) { inner.hostRemoveMember(target) }
    func leaveGracefully() { inner.leaveGracefully() }
    func simulateCrash() { inner.simulateCrash() }
    func handleInboundBytes(_ bytes: [UInt8], from: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64) {
        if mode == .inboundNetBeforeSafety, !context.safety.estopLatched,
           case .success(let env) = IndEnvelopeCodec.decode(bytes), env.kind == .emergency {
            // 在本机处理前先转发相同急停内容的出站（早于本机锁存），离线复核必须抓住
            let peer: UInt32 = memberID == 1 ? 2 : 1
            if let link = context.availableLinks(to: peer).first {
                let earlyEnv = IndEnvelope(version: 2, kind: .emergency,
                                           key: context.makeKey(attachmentID: 1, messageID: 7_000_000 &+ UInt64(context.trace.events.count)),
                                           revision: 0, stateFingerprint: 0, matchID: nil, payload: env.payload)
                _ = context.sendEnvelope(earlyEnv, to: peer, link: link, isCriticalHint: true)
            }
        }
        inner.handleInboundBytes(bytes, from: from, linkKind: linkKind, linkInstanceID: linkInstanceID)
    }
    func handleLinkNotification(_ event: IndLinkNotification, linkPeer: UInt32) { inner.handleLinkNotification(event, linkPeer: linkPeer) }
    func poll() { inner.poll() }
    func setLocalRobotLink(connected: Bool, kind: String) { inner.setLocalRobotLink(connected: connected, kind: kind) }
    func broadcastNonCriticalTraffic(_ kind: IndMessageKind, to peer: UInt32) { inner.broadcastNonCriticalTraffic(kind, to: peer) }
    func sendRoomMessage(_ kind: IndMessageKind, to peer: UInt32) { inner.sendRoomMessage(kind, to: peer) }
    func snapshot() -> IndNodeSnapshot { inner.snapshot() }
    func shutdownSimulation() { inner.shutdownSimulation() }
}

func indP4ProdMatrixNegativeControls() {
    let catalogID = IndP4ProductionCatalog.syncCatalogID
    let baseDir = p4ProdTempDir("neg-base")
    let cleanBundle = makeP4ProductionBundle(catalogID: catalogID, dispatchMode: .synchronousAfterLocalSafety)
    do {
        try IndEvidenceWriter.writeBundle(dir: baseDir, manifest: cleanBundle.manifest, eventsData: cleanBundle.eventsData,
                                          assertionsData: cleanBundle.assertionsData, faultTimeline: cleanBundle.faultTimeline,
                                          summary: cleanBundle.summary, cleanup: cleanBundle.cleanup)
    } catch {
        check(false, "P4 negative baseline write failed: \(error)")
        return
    }
    defer { try? FileManager.default.removeItem(atPath: baseDir) }
    var dirsToClean: [String] = []
    defer { for d in dirsToClean { try? FileManager.default.removeItem(atPath: d) } }

    let baseReport = IndEvidenceVerifier.verify(directory: baseDir)
    check(baseReport.verdict == .pass && baseReport.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind),
          "P4 negative controls baseline clean evidence passes and allows exact scope")

    func mutateCase(_ name: String, expectUnverified: Bool = false, mutate: (String) -> Void) {
        let dir = p4ProdTempDir("neg-\(name)")
        try? FileManager.default.removeItem(atPath: dir)
        try! FileManager.default.copyItem(atPath: baseDir, toPath: dir)
        dirsToClean.append(dir)
        mutate(dir)
        let r = IndEvidenceVerifier.verify(directory: dir)
        check(r.verdict != .pass && !r.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind) && !r.allowsClaimingPass(targetKind: "production"),
              "P4 evidence negative '\(name)' must not verify pass or allow claiming pass (got \(r.verdict.rawValue), allows=\(r.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind)))")
        if expectUnverified {
            check(r.verdict == .unverified, "P4 partial evidence negative '\(name)' explicitly unverified rather than pass")
        }
    }

    func readLines(_ p: String) -> [String] {
        (try! String(contentsOfFile: p, encoding: .utf8)).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
    func writeLines(_ p: String, _ lines: [String]) {
        let text = lines.joined(separator: "\n") + "\n"
        try! text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    mutateCase("missing-assertions-file") { dir in
        try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent("assertions.jsonl"))
    }
    mutateCase("deleted-assertion-lines") { dir in
        let p = (dir as NSString).appendingPathComponent("assertions.jsonl")
        var lines = readLines(p)
        lines.removeSubrange(20..<24)
        writeLines(p, lines)
    }
    mutateCase("flipped-assertion-status-lie") { dir in
        let p = (dir as NSString).appendingPathComponent("assertions.jsonl")
        var lines = readLines(p)
        if let line = lines.first {
            var obj = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            obj["status"] = "failed"
            lines[0] = String(data: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), encoding: .utf8)!
            writeLines(p, lines)
        }
    }
    mutateCase("deleted-estop-latch-safety-event") { dir in
        let p = (dir as NSString).appendingPathComponent("events.jsonl")
        let lines = readLines(p)
        var removed = 0
        let kept = lines.filter { line -> Bool in
            guard removed == 0, let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["type"] as? String == "safetyOutput", obj["kind"] as? String == "estopLatch" else { return true }
            removed += 1
            return false
        }
        check(removed == 1, "P4 negative tamper located one estopLatch line to remove")
        writeLines(p, kept)
    }
    mutateCase("removed-plan-entry") { dir in
        let p = (dir as NSString).appendingPathComponent("manifest.json")
        var m = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
        var plan = m["scenarioPlan"] as! [[String: Any]]
        plan.remove(at: 0)
        m["scenarioPlan"] = plan
        try! JSONSerialization.data(withJSONObject: m, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
    }
    mutateCase("tampered-plan-seed") { dir in
        let p = (dir as NSString).appendingPathComponent("manifest.json")
        var m = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
        var plan = m["scenarioPlan"] as! [[String: Any]]
        plan[1]["seed"] = 999_999_999
        m["scenarioPlan"] = plan
        try! JSONSerialization.data(withJSONObject: m, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
    }
    mutateCase("tagged-negative-control") { dir in
        let p = (dir as NSString).appendingPathComponent("manifest.json")
        var m = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
        m["negativeControl"] = "deliberate"
        try! JSONSerialization.data(withJSONObject: m, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
    }
    mutateCase("baseline-sha-mismatch-summary") { dir in
        let p = (dir as NSString).appendingPathComponent("manifest.json")
        var m = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
        m["baselineSHA"] = "unknown"
        try! JSONSerialization.data(withJSONObject: m, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
    }
    do {
        // baselineSHA 两侧一致改为 unknown：证据内容仍自洽可复核，但 allowsClaimingPass 必须拒绝
        let dir = p4ProdTempDir("neg-sha-unknown-both")
        try? FileManager.default.removeItem(atPath: dir)
        try! FileManager.default.copyItem(atPath: baseDir, toPath: dir)
        dirsToClean.append(dir)
        for name in ["manifest.json", "summary.json"] {
            let p = (dir as NSString).appendingPathComponent(name)
            var o = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
            o["baselineSHA"] = "unknown"
            try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
        }
        let r = IndEvidenceVerifier.verify(directory: dir)
        check(!r.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind),
              "P4 evidence with unknown baselineSHA never allows claiming pass even if self-consistent")
    }
    mutateCase("dirty-cleanup-enabled-device") { dir in
        let p = (dir as NSString).appendingPathComponent("cleanup.json")
        var c = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [String: Any]
        c["enabledDevicesAfterCleanup"] = 1
        try! JSONSerialization.data(withJSONObject: c, options: [.sortedKeys]).write(to: URL(fileURLWithPath: p))
    }
    mutateCase("non-strict-bool-string-in-events") { dir in
        let p = (dir as NSString).appendingPathComponent("events.jsonl")
        var lines = readLines(p)
        for i in 0..<lines.count where lines[i].contains("\"type\":\"nodeState\"") || lines[i].contains("\"type\" : \"nodeState\"") {
            var obj = try! JSONSerialization.jsonObject(with: Data(lines[i].utf8)) as! [String: Any]
            obj["localEnabled"] = "false"
            lines[i] = String(data: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), encoding: .utf8)!
            break
        }
        writeLines(p, lines)
    }
    do {
        // 完整自洽的 partial=true 证据包：verdict 必须为 unverified 且不允许宣称任何通过
        let partialDir = p4ProdTempDir("neg-self-consistent-partial")
        defer { try? FileManager.default.removeItem(atPath: partialDir) }
        let partialBundle = IndMatrixRunner.buildBundle(
            specs: IndP4ProductionCatalog.specs(), catalogID: catalogID,
            target: ["kind": IndP4ProductionCatalog.targetKind, "adapter": "MatchRoomSafetyAdapter"],
            partial: true, baselineSHAOverride: p4ProductionSHAOverride()
        ) { context in
            P4SafetyNodeAdapter(context: context, dispatchMode: .synchronousAfterLocalSafety)
        }
        try! IndEvidenceWriter.writeBundle(dir: partialDir, manifest: partialBundle.manifest, eventsData: partialBundle.eventsData,
                                           assertionsData: partialBundle.assertionsData, faultTimeline: partialBundle.faultTimeline,
                                           summary: partialBundle.summary, cleanup: partialBundle.cleanup)
        let pr = IndEvidenceVerifier.verify(directory: partialDir)
        check(pr.verdict == .unverified && !pr.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind),
              "P4 self-consistent partial evidence yields unverified and never allows pass (got \(pr.verdict.rawValue))")
    }

    // 行为变异负例：模拟生产出现「本机安全完成前先写网络」的缺陷，在线与离线都必须抓住
    check(IndP4ProductionCatalog.specs().contains { $0.id == "estop.origin.normalReadyMember" }, "P4 behavioral negative scenarios present in catalog")

    // 1) 发起端在 triggerLocalEmergency 先写网络再做本机安全（完整目录跑 28 场景避免 partial 口径）
    for (mode, label, expectedRules) in [
        (P4BuggySafetyWrapper.BugMode.originNetBeforeSafety, "origin-network-before-local-safety",
         ["G-ESTOP-SAFETY-FIRST", "G-ESTOP-INCIDENT-WRITE-AFTER-LATCH"]),
        (P4BuggySafetyWrapper.BugMode.inboundNetBeforeSafety, "inbound-relay-before-local-safety",
         ["G-ESTOP-INCIDENT-WRITE-AFTER-LATCH", "G-ESTOP-SAFETY-FIRST"]),
    ] {
        let specs = IndP4ProductionCatalog.specs()
        let dir = p4ProdTempDir("neg-behavior-\(mode)")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let badBundle = IndMatrixRunner.buildBundle(
            specs: specs, catalogID: IndP4ProductionCatalog.syncCatalogID,
            target: ["kind": IndP4ProductionCatalog.targetKind, "adapter": "P4BuggySafetyWrapper", "bugMode": label],
            partial: false,
            baselineSHAOverride: p4ProductionSHAOverride()
        ) { context in
            P4BuggySafetyWrapper(inner: P4SafetyNodeAdapter(context: context, dispatchMode: .synchronousAfterLocalSafety), mode: mode)
        }
        do {
            try IndEvidenceWriter.writeBundle(dir: dir, manifest: badBundle.manifest, eventsData: badBundle.eventsData,
                                              assertionsData: badBundle.assertionsData, faultTimeline: badBundle.faultTimeline,
                                              summary: badBundle.summary, cleanup: badBundle.cleanup)
            let report = IndEvidenceVerifier.verify(directory: dir)
            let onlineHit = badBundle.assertions.contains { $0.result.status == "failed" && expectedRules.contains($0.result.ruleID) }
            let offlineHit = report.recomputedAssertions.contains { $0.result.status == "failed" && expectedRules.contains($0.result.ruleID) }
            check(onlineHit && offlineHit && report.verdict != .pass
                  && !report.allowsClaimingPass(targetKind: IndP4ProductionCatalog.targetKind),
                  "P4 safety-first mutation '\(label)' caught online and offline (onlineHit=\(onlineHit), offlineHit=\(offlineHit), verdict=\(report.verdict.rawValue))")
        } catch {
            check(false, "P4 behavioral negative write failed: \(error)")
        }
    }
}

func runMultilinkP4ProductionRegressionTests() {
    inPureLane {
        runTest("indP4ProdSyncMatrix", indP4ProdSyncMatrixTests)
        runTest("indP4ProdAsyncMatrix", indP4ProdAsyncMatrixTests)
        runTest("indP4ProdMatrixNegativeControls", indP4ProdMatrixNegativeControls)
    }
    runTest("indP4ProdWireBytesAndSafetyReport", indP4ProdWireBytesAndSafetyReport)
    runTest("indP4ProdStopKeyAndGates", indP4ProdStopKeyAndGates)
    runTest("indP4ProdConcurrencyAndCoreBridge", indP4ProdConcurrencyAndCoreBridge)
}
