import AppKit
import ImageIO
import SwiftUI
import DSCore

// MARK: - AI CLI Phase 3 原生 macOS 宿主与界面完整回归（ADR-0025）

private struct AITestCLIFS: AICLIFileSystem {
    let binary: Bool
    let shadowed: Bool
    func available(_ executable: URL) -> Bool { binary }
    func occupied(_ url: URL) -> Bool { shadowed }
    func update(home: URL, executable: URL, action: AICLIPath.Action) throws -> Bool {
        action != .uninstall
    }
}

private final class AIPhysicalStickFeed {
    var axis: Float = 0
    var buttons: UInt64 = 0
    var present = false

    var devices: [HIDDeviceSnapshot] {
        guard present else { return [] }
        return [
            HIDDeviceSnapshot(
                uniqueID: "ai-phys:1:s",
                name: "AI Priority Stick",
                vendorID: 0x045E,
                productID: 0x028E,
                axes: [axis],
                axisUsages: [0x30],
                buttons: buttons,
                buttonCount: 4,
                povs: [-1],
                isXbox: true,
                mode: .directInput,
                polarity: GamepadStickPolarity(xRightIsNegative: false, yUpIsNegative: false),
                usbLocationID: nil
            )
        ]
    }
}

private func makeShortTempDir(_ prefix: String) -> URL? {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
    let dir = root.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    } catch {
        return nil
    }
}

@MainActor
private func callIPC(
    _ ipc: AIIPCClient,
    model: DSModel,
    method: String,
    params: AIJSON = [:],
    timeout: TimeInterval = 5.0
) throws -> AIJSON {
    final class ResultBox: @unchecked Sendable {
        let lock = NSLock()
        var result: Result<AIJSON, Error>?
        func set(_ r: Result<AIJSON, Error>) { lock.lock(); result = r; lock.unlock() }
        func get() -> Result<AIJSON, Error>? { lock.lock(); defer { lock.unlock() }; return result }
    }
    let box = ResultBox()
    let semaphore = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        do {
            let reply = try ipc.call(method, params: params)
            box.set(.success(reply))
        } catch {
            box.set(.failure(error))
        }
        semaphore.signal()
    }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        model.beatHeartbeatForAITest()
        model.pollAndPublishSnapshot()
        if semaphore.wait(timeout: .now()) == .success { break }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    model.beatHeartbeatForAITest()
    model.refreshAIState()
    if let resolved = box.get() {
        return try resolved.get()
    }
    throw AIDenial(code: .timeout, reason: "test_ipc_timeout")
}

@MainActor
private func pumpMainRunLoop(_ model: DSModel, timeout: TimeInterval = 3.0, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        model.beatHeartbeatForAITest()
        model.pollAndPublishSnapshot()
        model.refreshAIState()
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
    }
    model.beatHeartbeatForAITest()
    model.pollAndPublishSnapshot()
    model.refreshAIState()
    return condition()
}

@MainActor
private func makeTestAIModel(
    dir: URL,
    client: DSClient = DSClient(),
    clock: any AIMonotonicClock = AISystemMonotonicClock(),
    ntPort: UInt16 = 5810,
    cli: AICLIPath? = nil,
    tap: TestStopTap? = nil,
    defaults: UserDefaults? = nil,
    persistenceEnabled: Bool = false
) -> DSModel {
    let resolvedTap = tap ?? TestStopTap()
    let socket = AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path)
    let token = dir.appendingPathComponent("ai-cli.token").path
    let cliPath = cli ?? AICLIPath(
        home: dir,
        executable: dir.appendingPathComponent("MatchSticksDriverStaionCLI"),
        searchPath: "",
        fileSystem: AITestCLIFS(binary: false, shadowed: false)
    )
    let config = AIDesktopConfiguration(
        endpoint: socket,
        tokenFile: token,
        auditDirectory: dir,
        ntPort: ntPort,
        clock: clock,
        cli: cliPath
    )
    let suite = defaults ?? {
        let name = TestSettingsSuite.register("org.ghfrc.driverstation.test.ai")
        return UserDefaults(suiteName: name)!
    }()
    let model = DSModel(
        settingsDefaults: suite,
        persistenceEnabled: persistenceEnabled,
        globalStopTap: resolvedTap,
        client: client,
        aiConfiguration: config
    )
    model.enableDisableSoundsEnabled = false
    model.soundsEnabled = false
    model.dslogEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.practiceAudio.playHandler = { _ in }
    model.practiceAudio.finishHandler = {}
    model.estopSoundPlayer = {}
    model.hidPoller = { [] }
    return model
}

private func makeAIResponsePacket(estop: Bool = false, enabled: Bool = false, hasRobotCode: Bool = true) -> NICodec.ResponsePacket? {
    var status = RobotStatus()
    status.estop = estop
    status.enabled = enabled
    var trace = RobotTrace()
    trace.hasRobotCode = hasRobotCode
    var w = ByteWriter()
    w.u16be(1)
    w.u8(NICodec.commVersion)
    w.u8(status.raw)
    w.u8(trace.raw)
    w.u16be(UInt16(12 * 256))
    w.u8(0)
    return NICodec.decodeResponse(w.data)
}

/// 仅用于无主消息循环的回环测试夹具（#440 / #451，与 DSCoreTests #342 同理）：
/// 测试二进制不调用 `DSModel.start()` / `installTimers()`，主线程在 `ipc.connect()`、
/// 阻塞等待或高负载调度期间无法持续调用 `beatHeartbeatForAITest()`，会导致 `DSClient`
/// 真实的 200ms 看门狗误触发。生产看门狗与安全门逻辑原样不动，夹具退出时同步停表。
private final class AITestHeartbeatKeeper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.uitest.ai-heartbeat", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    init(model: DSModel) {
        model.beatHeartbeatForAITest()
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        source.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        source.setEventHandler { [weak model] in
            model?.beatHeartbeatForAITest()
        }
        timer = source
        source.resume()
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    deinit {
        stop()
    }
}

private final class AITestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor
private func aiLoopbackSafetyReady(_ model: DSModel) -> Bool {
    let safety = model.aiState.safety
    return model.commConnected && model.robotTrace.hasRobotCode && model.watchdogHealthy
        && safety.connected && safety.loopback && safety.watchdogHealthy
        && safety.globalStopReady && safety.monitored && !safety.estop && !safety.remoteEstop
}

@MainActor
private func withLoopbackAISession(
    policy: AIPolicy,
    _ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
    label: String,
    beforePolicyDelay: TimeInterval = 0,
    body: @MainActor (DSModel, AIIPCClient, AISimRobot, TestStopTap, URL) throws -> Void
) {
    guard let dir = makeShortTempDir("msai") else {
        check(false, "AI \(label): 创建私有临时目录")
        return
    }
    defer { try? FileManager.default.removeItem(at: dir) }

    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else {
            check(false, "AI \(label): 仿真端点不可用")
            return
        }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let tap = TestStopTap()
        let model = makeTestAIModel(dir: dir, client: client, ntPort: endpoint.ntPort, tap: tap)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        let heartbeatKeeper = AITestHeartbeatKeeper(model: model)
        model.startClientForAITest()
        defer {
            heartbeatKeeper.stop()
            model.stopClientForAITest()
        }

        guard pumpMainRunLoop(model, timeout: 3.0, until: {
            aiLoopbackSafetyReady(model)
        }) else {
            check(false, "AI \(label): 本机仿真机器人建链并满足安全前置（\(aiDiagnosticDetail(model))）")
            return
        }
        if beforePolicyDelay > 0 {
            Thread.sleep(forTimeInterval: beforePolicyDelay)
            _ = pumpMainRunLoop(model, timeout: 1.5, until: {
                aiLoopbackSafetyReady(model)
            })
        }
        guard model.applyAIPolicy(policy) else {
            check(false, "AI \(label): 应用策略失败（\(aiDiagnosticDetail(model))）")
            return
        }
        guard model.startAIListening() else {
            check(false, "AI \(label): 启动 IPC 监听失败（\(aiDiagnosticDetail(model))）")
            return
        }
        var ipcOptions = AIIPCClient.Options()
        ipcOptions.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: ipcOptions
        )
        try ipc.connect()
        defer { ipc.close() }
        _ = pumpMainRunLoop(model, timeout: 1.5, until: { model.aiState.sessions.count == 1 })
        try body(model, ipc, robot, tap, dir)
    } catch {
        check(false, "AI \(label): 回环夹具异常 \(error)")
    }
}

@MainActor
private func aiDiagnosticDetail(_ model: DSModel) -> String {
    let safety = model.aiState.safety
    return "aiLastError=\(model.aiLastError ?? "nil"), level=\(model.aiState.configuredLevel.rawValue)/\(model.aiState.effectiveLevel.rawValue), listening=\(model.aiState.listening), paused=\(model.aiState.paused), arb=\(model.aiState.arbitration.rawValue), robotEnabled=\(model.robotStatus.enabled), lastStop=\(model.aiState.lastStop ?? "nil"), safety(conn=\(safety.connected), loopback=\(safety.loopback), wd=\(safety.watchdogHealthy), stop=\(safety.globalStopReady), mon=\(safety.monitored), estop=\(safety.estop), remoteEstop=\(safety.remoteEstop), enabled=\(safety.enabled))"
}

/// checkRelaxation 实际看到的守卫分量（#469 诊断）：与 DSModel 显示镜像分开列出，直接定位哪一道守卫拒绝。
@MainActor
private func aiRelaxationGuardDetail(_ model: DSModel) -> String {
    let g = model.aiRelaxationGuardSnapshot
    return "aiLastError=\(model.aiLastError ?? "nil"), aiLastDenialReason=\(model.aiLastDenialReason ?? "nil"), guards(curEnabled=\(g.currentlyEnabled), robotEnabled=\(g.robotEnabled), occupied=\(g.occupied), configChange=\(g.configChangeInFlight), disablesInFlight=\(g.disablesInFlight), practice=\(g.practiceActive), timeout=\(g.timeoutActive), physical=\(g.physical), engaged=\(g.engaged), globalEstopReady=\(g.globalEstopReady), monitored=\(g.monitored), wdHealthy=\(g.watchdogHealthy), estop=\(g.estopEngaged), remoteEstop=\(g.remoteEstopReported), comm=\(g.commConnected), active=\(g.active), owner=\(g.hasOwner), pendingAppr=\(g.pendingApprovals), blocked=\(g.blocked ?? "nil"), pendingCliEv=\(g.pendingClientEvents), pendingSafetyEv=\(g.pendingSafetyStopEvents)), modelEnabled=\(model.enabled), modelRobotEnabled=\(model.robotStatus.enabled)"
}

/// 与 checkRelaxation(context, control: true) 完全同集合的只读前置（不放宽任一条件，只用于等待具体就绪条件）。
@MainActor
private func aiRelaxationGuardReady(_ model: DSModel) -> Bool {
    let g = model.aiRelaxationGuardSnapshot
    return !g.currentlyEnabled && !g.robotEnabled && !g.occupied && !g.physical && !g.engaged
        && g.globalEstopReady && g.monitored && g.watchdogHealthy && !g.estopEngaged && !g.remoteEstopReported
}

@MainActor
private func applyPolicyAndStartAIListening(
    _ model: DSModel,
    policy: AIPolicy
) -> String? {
    guard model.applyAIPolicy(policy) else {
        return "应用策略失败（\(aiDiagnosticDetail(model))）"
    }
    guard model.startAIListening() else {
        return "启动本机监听失败（\(aiDiagnosticDetail(model))）"
    }
    return nil
}

@MainActor
func aiControlPhase3Tests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    if let only = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_AI_SUITE_ONLY"] {
        switch only {
        case "issue516": aiIssue516AuditLockConcurrencyTests(check); return
        case "issue431": aiIssue431HostLifecycleAndAuditLockTests(check); return
        case "issue367": aiIssue367PendingModeEnableTests(check); return
        default: break
        }
    }
    aiStartupAndPersistenceTests(check)
    aiPolicyCeilingAndDraftTests(check)
    aiSafetyGateAndTargetTests(check)
    aiLoopbackSimOnlyTests(check)
    aiLoopbackApprovalQueueTests(check)
    aiPhysicalPriorityAndStopPathsTests(check)
    aiLeaseTimersAndCircuitBreakerTests(check)
    aiDisableInFlightBarrierTests(check)
    aiIssue306InFlightClientEventsTests(check)
    aiIssue307ModeSetRaceTests(check)
    aiIssue316ModeSwitchAtomicityTests(check)
    aiIssue367PendingModeEnableTests(check)
    aiIssue431HostLifecycleAndAuditLockTests(check)
    aiIssue440DisableResurrectionTests(check)
    aiIssue440And451WatchdogSyncTests(check)
    aiIssue348AuditExportTests(check)
    aiIssue403EnableDenialLocalizationTests(check)
    aiIssue454ErrorBannerDismissLabelTests(check)
    aiIssue397IdleCountdownUITests(check)
    aiIssue469PolicyRelaxationMirrorTests(check)
    aiCLIInstallAndHealthTests(check)
    aiBilingualAndOffscreenViewTests(check)
    aiSnapshotIntegrityTests(check)
    aiIssue516AuditLockConcurrencyTests(check)
}

// MARK: 1. 默认状态与重启不恢复旧授权

@MainActor
private func aiStartupAndPersistenceTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-init") else { check(false, "AI 启动夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let suiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.ai.persist")
    let suite = UserDefaults(suiteName: suiteName)!
    let first = makeTestAIModel(dir: dir, defaults: suite, persistenceEnabled: true)
    first.aiLifecycleMonitorOverrideForTest = true
    first.manualIP = "127.0.0.1"
    first.commState = .connected(host: "127.0.0.1")
    first.robotTrace.hasRobotCode = true

    check(first.aiState.configuredLevel == .off && first.aiState.effectiveLevel == .off,
          "AI 启动默认 Off")
    check(!first.aiState.listening && !first.aiState.paused && !first.aiEngaged && !first.aiControlLocked,
          "AI 启动默认不监听、不暂停、无活跃锁")
    check(first.aiBadge.tone == .neutral && first.aiBadge.pendingCount == 0,
          "AI 全局徽章默认中性且无待审批")

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false
    let persistStartErr = applyPolicyAndStartAIListening(first, policy: simPolicy)
    check(persistStartErr == nil, "AI 开启 Sim-Only 并监听成功（\(persistStartErr ?? "ok")）")
    check(first.aiState.configuredLevel == .simOnly && first.aiState.listening,
          "AI 已进入 Sim-Only 监听态")

    // 模拟重启：同一 UserDefaults 域重新实例化并加载持久化设置，绝不恢复旧授权
    let second = makeTestAIModel(dir: dir, defaults: suite, persistenceEnabled: true)
    second.loadPersistedSettings()
    check(second.aiState.configuredLevel == .off && second.aiState.effectiveLevel == .off,
          "AI 程序重启后不恢复旧授权（仍为 Off）")
    check(!second.aiState.listening && second.aiState.sessions.isEmpty,
          "AI 程序重启后不自动启动 IPC 监听")
    _ = first.cutOffAI()
}

// MARK: 2. ADR-0025 权限上限与草稿校验

@MainActor
private func aiPolicyCeilingAndDraftTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    check(AIPolicyDraft.desktopAllowedLevels == [.off, .readOnly, .simOnly, .askBeforeAct],
          "ADR-0025 仅允许选择 Off / Read-Only / Sim-Only / Ask-Before-Act")
    check(!AIPolicyDraft.desktopAllowedLevels.contains(.benchTuning)
          && !AIPolicyDraft.desktopAllowedLevels.contains(.fullAccess),
          "ADR-0025 锁定 Bench-Tuning 与 Full-Access 未来档位")
    check(!AIPolicyDraft.desktopAllowedModes.contains(.practice),
          "ADR-0025 锁定 Practice 模式不可选")

    var lockedDraft = AIPolicyDraft(policy: .default)
    lockedDraft.level = .benchTuning
    if case .failure = lockedDraft.buildPolicy() { check(true, "草稿拒绝构建 Bench-Tuning") }
    else { check(false, "草稿拒绝构建 Bench-Tuning") }
    lockedDraft.level = .fullAccess
    if case .failure = lockedDraft.buildPolicy() { check(true, "草稿拒绝构建 Full-Access") }
    else { check(false, "草稿拒绝构建 Full-Access") }
    lockedDraft.selectLevel(.fullAccess)
    check(lockedDraft.level == .fullAccess, "selectLevel 忽略不可选未来档位不改写草稿")

    var badStick = AIPolicyDraft(policy: .preset(.simOnly))
    badStick.maxStickPercent = 125
    if case .failure = badStick.buildPolicy() { check(true, "草稿拒绝超范围摇杆限幅") }
    else { check(false, "草稿拒绝超范围摇杆限幅") }

    var badLease = AIPolicyDraft(policy: .preset(.simOnly))
    badLease.leaseIntervalText = "120"
    if case .failure = badLease.buildPolicy() { check(true, "草稿拒绝超范围续租间隔") }
    else { check(false, "草稿拒绝超范围续租间隔") }

    var badEnable = AIPolicyDraft(policy: .preset(.simOnly))
    badEnable.maxEnableDurationText = "9999"
    if case .failure = badEnable.buildPolicy() { check(true, "草稿拒绝超范围单次使能上限") }
    else { check(false, "草稿拒绝超范围单次使能上限") }

    var badPrefix = AIPolicyDraft(policy: .preset(.simOnly))
    badPrefix.allowNT4Write = true
    badPrefix.nt4PrefixesText = "Tuning/"
    if case .failure = badPrefix.buildPolicy() { check(true, "草稿拒绝不以 / 开头的 NT4 前缀") }
    else { check(false, "草稿拒绝不以 / 开头的 NT4 前缀") }

    var baseSim = AIPolicy.preset(.simOnly)
    baseSim.guardrails.maxStickMagnitude = 0.25
    var relaxed = AIPolicyDraft(policy: baseSim)
    relaxed.maxStickPercent = 80
    check(relaxed.changeSummary(against: baseSim, effectiveLevel: .simOnly)?.requiresIdle == true,
          "草稿识别限幅放宽须在空闲态提交")
    var tightened = AIPolicyDraft(policy: baseSim)
    tightened.maxStickPercent = 10
    let tightSummary = tightened.changeSummary(against: baseSim, effectiveLevel: .simOnly)
    check(tightSummary?.requiresIdle == false && tightSummary?.isTightening == true,
          "草稿识别限幅收紧可即时生效")
    var addApproval = AIPolicyDraft(policy: baseSim)
    addApproval.selectLevel(.askBeforeAct)
    let askSummary = addApproval.changeSummary(against: baseSim, effectiveLevel: .simOnly)
    check(askSummary?.hasChanges == true && askSummary?.isTightening == true,
          "Sim-Only 切到 Ask-Before-Act 标记收紧停机")

    guard let dir = makeShortTempDir("msai-ceil") else { check(false, "AI 上限夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = makeTestAIModel(dir: dir)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true

    for forbidden in [
        AIPolicy.preset(.benchTuning),
        AIPolicy.preset(.fullAccess),
        { var p = AIPolicy.preset(.simOnly); p.guardrails.allowRealRobot = true; return p }(),
        { var p = AIPolicy.preset(.simOnly); p.guardrails.allowRestartRobotCode = true; return p }(),
        { var p = AIPolicy.preset(.simOnly); p.guardrails.allowRebootRoboRIO = true; return p }(),
    ] {
        check(!model.applyAIPolicy(forbidden), "宿主拒绝越权策略 \(forbidden.level.rawValue)")
    }
    check(model.aiState.configuredLevel == .off, "越权策略被拒后仍保持 Off")

    // Practice 模式永不可构建进策略
    var practiceDraft = AIPolicyDraft(policy: .preset(.simOnly))
    practiceDraft.allowedModes.insert(.practice)
    if case .success(let built) = practiceDraft.buildPolicy() {
        check(!built.guardrails.allowedModes.contains(.practice), "策略草稿构建时始终过滤掉 Practice 模式")
    } else {
        check(false, "合法 Sim-Only 草稿应可构建")
    }
}

// MARK: 3. 安全门、禁用 AUTO_SIM 豁免与严格回环目标门禁

@MainActor
private func aiSafetyGateAndTargetTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-gate") else { check(false, "AI 安全门夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    // 全局急停监听不可用：即使连着 127.0.0.1 也绝不放权（无 AUTO_SIM 豁免）
    let brokenTap = TestStopTap(enabled: false)
    brokenTap.canEnable = false
    let noGlobal = makeTestAIModel(dir: dir, tap: brokenTap)
    noGlobal.aiLifecycleMonitorOverrideForTest = true
    noGlobal.manualIP = "127.0.0.1"
    noGlobal.commState = .connected(host: "127.0.0.1")
    noGlobal.robotTrace.hasRobotCode = true
    check(!noGlobal.applyAIPolicy(.preset(.simOnly)), "全局急停不可用时拒绝放宽到 Sim-Only")
    check(noGlobal.aiLastError != nil && !noGlobal.aiState.safety.globalStopReady, "全局急停缺失给出可读原因")

    // Secure Event Input 阻断全局急停监听：同样拒绝
    let secureTap = TestStopTap()
    secureTap.secureInputActive = true
    let secureModel = makeTestAIModel(dir: dir, tap: secureTap)
    secureModel.shortcuts.refresh()
    secureModel.aiLifecycleMonitorOverrideForTest = true
    secureModel.manualIP = "127.0.0.1"
    secureModel.commState = .connected(host: "127.0.0.1")
    secureModel.robotTrace.hasRobotCode = true
    check(!secureModel.applyAIPolicy(.preset(.simOnly)), "Secure Input 激活时拒绝放宽 AI 权限")

    // 生命周期监听未激活：拒绝放宽
    let unmonitored = makeTestAIModel(dir: dir)
    unmonitored.aiLifecycleMonitorOverrideForTest = false
    unmonitored.manualIP = "127.0.0.1"
    unmonitored.commState = .connected(host: "127.0.0.1")
    unmonitored.robotTrace.hasRobotCode = true
    check(!unmonitored.applyAIPolicy(.preset(.simOnly)), "生命周期监听未就绪时拒绝放宽")

    // 看门狗异常 / 本地急停 / 远端急停：拒绝放宽
    let gated = makeTestAIModel(dir: dir)
    gated.aiLifecycleMonitorOverrideForTest = true
    gated.manualIP = "127.0.0.1"
    gated.commState = .connected(host: "127.0.0.1")
    gated.robotTrace.hasRobotCode = true
    gated.watchdogHealthy = false
    check(!gated.applyAIPolicy(.preset(.simOnly)), "看门狗异常时拒绝放宽")
    gated.watchdogHealthy = true
    gated.triggerEstop()
    check(!gated.applyAIPolicy(.preset(.simOnly)), "本地急停锁存时拒绝放宽")
    gated.resetEstop()
    gated.robotStatus.estop = true
    check(!gated.applyAIPolicy(.preset(.simOnly)), "远端急停未解除时拒绝放宽")
    gated.robotStatus.estop = false

    // 严格回环与 NI 协议检查
    check(gated.applyAIPolicy(.preset(.simOnly)), "安全前置全部满足时允许进入 Sim-Only")
    check(gated.aiState.safety.loopback && gated.aiState.target == "127.0.0.1",
          "NI + 127.0.0.1 识别为合法本机回环仿真目标")

    gated.manualIP = "10.12.34.2"
    gated.commState = .connected(host: "10.12.34.2")
    check(!gated.aiState.safety.loopback, "真机网段 IP 被严格阻塞")

    gated.manualIP = "localhost"
    gated.commState = .connected(host: "127.0.0.1")
    check(!gated.aiState.safety.loopback, "主机名 localhost 不通过显式回环 IP 校验")

    gated.manualIP = ""
    gated.commState = .connected(host: "127.0.0.1")
    check(!gated.aiState.safety.loopback, "未显式配置回环地址时拒绝 AI 控制")

    gated.manualIP = "127.0.0.1"
    gated.protocolKind = .mrc
    check(!gated.aiState.safety.loopback, "MRC 协议下阻断 AI 控制")
    gated.protocolKind = .ni
    check(gated.aiState.safety.loopback && gated.aiState.target == "127.0.0.1", "恢复 NI + 127.0.0.1 后回环验证通过")
}

// MARK: 4. 真实回环 Sim-Only 全链路（租约、限幅/线上量化对照、NT4 前后值、运行态锁、收紧停机、审计分页导出）

@MainActor
private func aiLoopbackSimOnlyTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var policy = AIPolicy.preset(.simOnly)
    policy.guardrails.maxStickMagnitude = 0.25
    policy.guardrails.requirePerEnableApproval = false
    policy.guardrails.allowVirtualInput = true
    policy.guardrails.allowNT4Write = true

    withLoopbackAISession(policy: policy, check, label: "Sim-Only") { model, ipc, robot, _, _ in
        // IPC 无策略、急停复位、审批旁路
        for forbidden in ["policy_set", "estop_reset", "approval.approve", "ai_pause", "ai_cutoff"] {
            check((try? callIPC(ipc, model: model, method: forbidden)) == nil, "IPC 不存在越权接口 \(forbidden)")
        }
        check((try? callIPC(ipc, model: model, method: "enable", params: ["duration": 2, "approved": true])) == nil,
              "IPC 伪造 approved 字段被拒绝")

        // 真实 NT4 前后值记录
        _ = try callIPC(ipc, model: model, method: "nt.set", params: ["topic": "/Tuning/kP", "type": "double", "value": 1])
        _ = try callIPC(ipc, model: model, method: "nt.set", params: ["topic": "/Tuning/kP", "type": "double", "value": 2])
        check(pumpMainRunLoop(model, timeout: 1.5, until: { model.aiState.ntWrites.count == 2 }),
              "桌面快照收到 2 条 NT4 写入记录")
        let lastWrite = model.aiState.ntWrites.last
        check(lastWrite?.topic == "/Tuning/kP"
              && lastWrite?.beforeText?.contains("1") == true
              && lastWrite?.afterText.contains("2") == true,
              "NT4 写入记录完整展示前后值 1 → 2")

        // 模式切换与使能租约 + 续租
        _ = try callIPC(ipc, model: model, method: "mode.set", params: ["mode": "autonomous"])
        check(pumpMainRunLoop(model, timeout: 1.0, until: { model.mode == .autonomous }),
              "mode.set 同步切到 Autonomous")
        let armed = try callIPC(ipc, model: model, method: "enable", params: ["mode": "autonomous", "duration": 3])
        guard let leaseID = armed["status"]["lease"]["id"].intValue else {
            check(false, "AI 使能返回有效 leaseId")
            return
        }
        let renewed = try callIPC(ipc, model: model, method: "lease.renew", params: ["leaseId": .int(leaseID)])
        check(renewed["status"]["lease"]["id"].intValue == leaseID, "lease.renew 保留同一租约 ID")

        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            model.enabled && model.mode == .autonomous && robot.isEnabledNow
        }), "AI 使能复用主控制环并驱动仿真机器人进入 Autonomous 使能")

        // 运行态互斥锁：手动使能、Practice、改站位/模式、维护脉冲、WebUI 配置均被锁定
        check(model.aiEngaged && model.aiControlLocked, "AI 持有租约期间运行态锁生效")
        check(!model.canEnable && !model.canStartPractice && model.uiConnectionEditingLocked,
              "AI 活跃期间手动使能、Practice 与连接编辑全部锁定")
        var maintenancePulses: [RequestWord] = []
        model.requestPulseSenderForTest = { maintenancePulses.append($0) }
        let oldAlliance = model.alliance
        model.setAlliance(.blue1)
        model.setMode(.teleoperated)
        model.rebootRoboRIO()
        model.restartRobotCode()
        check(model.alliance == oldAlliance && model.mode == .autonomous && maintenancePulses.isEmpty,
              "AI 活跃期间禁止切换站位/模式及发送维护请求")
        check(model.applyWebSetting(key: "teamNumber", value: "2590") != nil,
              "AI 活跃期间 WebUI 配置修改被锁拒绝")

        // 活跃期间拒绝放宽限幅
        var wider = policy
        wider.guardrails.maxStickMagnitude = 0.8
        check(!model.applyAIPolicy(wider) && model.enabled, "AI 控制期间拒绝放宽限幅且不中断当前状态")

        // 虚拟输入三列对照：请求 0.9 → 限幅 0.25 → 实际 NI 线上量化值
        _ = try callIPC(ipc, model: model, method: "input.set", params: ["axes": [0.9, -0.8], "buttons": 3, "povs": [90]])
        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            robot.joysticks.first?.axes.first.map { $0 > 0 && $0 <= 0.26 } == true
                && model.aiState.inputHistory.last?.sent != nil
        }), "仿真端收到限幅虚拟输入且桌面端回填真实线上发送值")

        let entry = model.aiState.inputHistory.last
        let wireAxis = robot.joysticks.first?.axes.first.map(Double.init)
        check(entry?.requested.axes.first == 0.9 && entry?.applied.axes.first == 0.25,
              "虚拟输入历史保留请求值 0.9 与限幅值 0.25")
        check(entry?.sent?.axes.first == wireAxis && wireAxis != nil,
              "实际发送值与仿真端收到的 NI 量化值逐位一致")
        check(model.aiState.leaseSecondsRemaining != nil
              && model.aiState.hardStopSecondsRemaining != nil,
              "运行期实时展示租约与硬停倒计时")
        check(model.aiBadge.tone == .warning && model.aiBadge.prominent,
              "AI 控车中全局状态徽章为醒目警示态")

        // 运行期收紧到 Read-Only：立即同步停机并归零虚拟输入
        check(model.applyAIPolicy(.headlessReadOnly), "运行期允许收紧至 Read-Only")
        check(!model.enabled && !model.aiEngaged && model.aiState.virtualInputNeutral,
              "收紧策略同步失能、撤租并归零虚拟输入")
        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            !robot.isEnabledNow && robot.joysticks.allSatisfy { $0.buttons == 0 && $0.axes.allSatisfy { $0 == 0 } }
        }), "仿真机器人确认失能且虚拟输入全部归零")

        // 审计倒序分页与 JSONL 导出（不含凭据或本机套接字路径）
        model.loadAIAuditPage(before: nil, limit: 3)
        check(model.aiAuditPage.hasAuditLog && model.aiAuditPage.records.count == 3,
              "审计分页读取最新 3 条记录")
        let seqs = model.aiAuditPage.records.map(\.seq)
        check(seqs == seqs.sorted(by: >), "审计分页按 seq 严格倒序")
        if let nextBefore = model.aiAuditPage.nextBefore {
            switch model.exportAIAuditPageJSONL(before: nextBefore, limit: 3) {
            case .success(let exported):
                let lines = exported.jsonl.split(separator: "\n")
                check(!lines.isEmpty && !exported.jsonl.contains("ai-cli.token") && !exported.jsonl.contains("ai-cli.sock"),
                      "JSONL 导出有效且不泄露凭据或本机端点")
            case .failure(let err):
                check(false, "JSONL 导出不应失败：\(err.message)")
            }
        } else {
            check(false, "审计记录数超过 3 条时应提供下一页游标")
        }
    }
}

// MARK: 5. Ask-Before-Act 人工审批队列（拒绝、批准单次消费、暂停作废、切断作废、超时）

@MainActor
private func aiLoopbackApprovalQueueTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var policy = AIPolicy.preset(.askBeforeAct)
    policy.guardrails.allowVirtualInput = true
    policy.guardrails.allowNT4Write = true

    withLoopbackAISession(policy: policy, check, label: "Ask-Before-Act") { model, ipc, robot, _, _ in
        for action in ["reject", "approve", "pause", "cutoff"] {
            let finished = AITestFlag()
            let succeeded = AITestFlag()
            DispatchQueue.global().async {
                if (try? ipc.call("enable", params: ["duration": 3])) != nil {
                    succeeded.set()
                }
                finished.set()
            }
            var requestID = ""
            check(pumpMainRunLoop(model, timeout: 2.0, until: {
                if let first = model.aiState.pendingApprovals.first {
                    requestID = first.id
                    return true
                }
                return false
            }), "Ask-Before-Act \(action): enable 请求进入待审批队列（\(aiDiagnosticDetail(model))）")
            check(!model.enabled && !robot.isEnabledNow && model.aiBadge.pendingCount == 1,
                  "Ask-Before-Act \(action): 批准前保持失能且全局徽章提示待审批数")

            switch action {
            case "reject":
                check(model.decideAIApproval(id: requestID, approve: false), "人工拒绝审批成功")
                check(!model.decideAIApproval(id: requestID, approve: true), "已拒绝卡片不可二次批准")
            case "approve":
                check(model.decideAIApproval(id: requestID, approve: true), "人工批准审批成功")
                check(!model.decideAIApproval(id: requestID, approve: true), "已批准卡片不可重放签发")
            case "pause":
                check(model.pauseAI(), "暂停 AI 立即作废待审批队列")
            default:
                check(model.cutOffAI(), "紧急切断 AI 立即作废待审批队列")
            }

            check(pumpMainRunLoop(model, timeout: 2.5, until: { finished.isSet }),
                  "Ask-Before-Act \(action): 等待中的 IPC 立即结束（\(aiDiagnosticDetail(model))）")
            let didSucceed = succeeded.isSet
            check(didSucceed == (action == "approve"), "Ask-Before-Act \(action): 仅批准分支放行一次")

            if action == "approve" {
                check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && robot.isEnabledNow && model.robotStatus.enabled }),
                      "Ask-Before-Act 批准后落到主控制环并使能")
                let disableReply = try callIPC(ipc, model: model, method: "disable")
                check(disableReply["disabled"] == true, "IPC disable 正常释放批准后的租约")
                check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.enabled && !robot.isEnabledNow && !model.robotStatus.enabled }),
                      "IPC disable 后机器人确认失能")
            }
            _ = pumpMainRunLoop(model, timeout: 1.5, until: {
                model.aiState.pendingApprovals.isEmpty
                    && (action != "pause" || (aiLoopbackSafetyReady(model) && !model.enabled && !robot.isEnabledNow && !model.robotStatus.enabled))
            })
            check(model.aiState.pendingApprovals.isEmpty, "Ask-Before-Act \(action): 决策或停机后无残留审批卡")
            if action == "pause" {
                check(model.resumeAI(), "暂停后安全门就绪允许恢复（\(aiDiagnosticDetail(model))）")
            }
        }
    }

    // 审批超时与手工时钟验证
    let clock = AIManualClock()
    let control = AIDesktopControl(clock: clock)
    let gate = SafetyGate.State(commConnected: true)
    let ctx = AIDesktopContext(
        safety: gate, configuredHost: "127.0.0.1", peer: "127.0.0.1",
        occupied: false, monitored: true, robotCode: true, robotEnabled: false, mode: .teleoperated
    )
    do {
        _ = try control.update(policy, context: ctx)
        _ = control.attach("timeout-s", client: "fixture")
        if case .wait(let id) = try control.authorize("enable", params: ["duration": 2], session: "timeout-s", waiting: nil, context: ctx) {
            check(control.pending, "审批超时测试：请求已入队")
            clock.advance(by: AIApprovalQueue.pendingTTL + 0.1)
            check((try? control.decide(id: id, approve: true, context: ctx)) == nil,
                  "审批卡片超时后自动失效且拒绝批准")
            check(!control.pending, "超时后待审批队列为空")
        } else {
            check(false, "Ask-Before-Act 应返回 wait")
        }
    } catch {
        check(false, "审批超时测试异常：\(error)")
    }
}

// MARK: 6. 实体手柄优先仲裁、快捷键与全路径安全停机

@MainActor
private func aiPhysicalPriorityAndStopPathsTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false
    simPolicy.guardrails.allowVirtualInput = true

    // 6a. 实体手柄优先仲裁 + 暂停/恢复 + 切断不复位急停
    withLoopbackAISession(policy: simPolicy, check, label: "PhysicalPriority") { model, ipc, robot, _, _ in
        let physFeed = AIPhysicalStickFeed()
        physFeed.present = true
        physFeed.axis = 0
        model.hidPoller = { physFeed.devices }
        model.rescanJoysticks()
        model.pollAndPublishSnapshot()

        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        _ = try callIPC(ipc, model: model, method: "input.set", params: ["axes": [0.4], "buttons": 1])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && robot.isEnabledNow && model.robotStatus.enabled }),
              "实体仲裁前置：AI 已使能并输出虚拟输入（\(aiDiagnosticDetail(model))）")

        var flushCount = 0
        model.synchronousDisableSenderForTest = { flushCount += 1 }
        physFeed.axis = 0.65
        model.pollAndPublishSnapshot()
        model.refreshAIState()

        check(!model.enabled && !model.aiEngaged && flushCount >= 1,
              "实体手柄介入立即停机并同步补发失能帧")
        check(model.aiState.arbitration == .physical && model.aiState.paused && model.aiState.virtualInputNeutral,
              "实体手柄介入切换仲裁为实体优先、暂停 AI 并归零虚拟输入")
        check(!model.resumeAI(), "实体手柄仍非中性时禁止恢复 AI")

        physFeed.axis = 0
        model.pollAndPublishSnapshot()
        model.refreshAIState()
        model.synchronousDisableSenderForTest = nil
        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            !robot.isEnabledNow && !model.robotStatus.enabled && aiLoopbackSafetyReady(model)
                && model.aiState.arbitration == .neutral
        }), "实体手柄回中后机器人确认失能且安全门就绪（\(aiDiagnosticDetail(model))）")
        check(model.resumeAI() && !model.aiState.paused, "实体手柄回中后可恢复 AI（且不重放旧指令，\(aiDiagnosticDetail(model))）")
        check(!model.enabled, "恢复 AI 绝不自动重新使能")

        // 本地急停 + 切断永不复位急停
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled }), "急停前置：AI 再次使能")
        model.triggerEstop()
        check(!model.enabled && model.estopEngaged && !model.aiEngaged, "急停立即中止 AI 并锁存急停")
        check(model.cutOffAI() && model.estopEngaged && model.aiState.configuredLevel == .off && !model.aiState.listening,
              "紧急切断回到 Off 且绝不解除本地急停")
        model.resetEstop()
        check(!model.enabled && model.aiState.configuredLevel == .off, "急停复位绝不恢复 AI 或重新使能")
    }

    // 6b. 全局快捷键、操作员停机、远端急停、断联、看门狗、全局监听丢失、生命周期边界
    let scenarios: [(String, Bool, @MainActor (DSModel, TestStopTap) -> Void)] = [
        ("globalSpace", false, { model, _ in
            _ = model.shortcuts.handleSafetyKey(code: 49, timestamp: 101, source: .session,
                                                textFocused: true, commandModified: true)
        }),
        ("globalReturn", false, { model, _ in
            _ = model.shortcuts.handleSafetyKey(code: 36, timestamp: 102, source: .session,
                                                textFocused: true, commandModified: true)
        }),
        ("operatorDisable", false, { model, _ in
            model.setEnabled(false)
        }),
        ("remoteEstop", false, { model, _ in
            if let pkt = makeAIResponsePacket(estop: true, enabled: false, hasRobotCode: true) {
                model.handleClientEventForTest(.response(pkt))
            }
        }),
        ("linkLost", false, { model, _ in
            model.handleClientEventForTest(.commState(.searching))
        }),
        ("watchdog", false, { model, _ in
            model.handleClientEventForTest(.watchdogTripped(frozenSeconds: 0.35))
        }),
        ("globalStopLost", false, { model, tap in
            tap.canEnable = false
            tap.isEnabled = false
            model.shortcuts.refresh()
            model.pollAndPublishSnapshot()
        }),
        ("systemSleep", false, { model, _ in
            model.handleWorkspaceWillSleep()
        }),
        ("screenLocked", false, { model, _ in
            model.handleScreenLocked()
        }),
        ("userSwitch", false, { model, _ in
            model.handleSessionResignedActive()
        }),
        ("displaySleep", false, { model, _ in
            model.handleScreensDidSleep()
        }),
        ("windowClosed", true, { model, _ in
            model.handleMainWindowWillClose()
        }),
        ("appQuit", true, { model, _ in
            model.handleAppWillTerminate()
        }),
    ]

    for (name, expectsCutOff, trigger) in scenarios {
        withLoopbackAISession(policy: simPolicy, check, label: "Stop-\(name)") { model, ipc, _, tap, _ in
            _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
            _ = try callIPC(ipc, model: model, method: "input.set", params: ["axes": [0.5], "buttons": 1])
            check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && model.aiEngaged }),
                  "停机场景 \(name): 前置已使能")

            var syncFlushes = 0
            model.synchronousDisableSenderForTest = { syncFlushes += 1 }
            trigger(model, tap)
            model.refreshAIState()

            check(!model.enabled && !model.latestPublishedSnapshotEnabled && !model.aiEngaged,
                  "停机场景 \(name): 同步失能并清 AI 控制态")
            check(model.aiState.virtualInputNeutral && model.aiState.pendingApprovals.isEmpty,
                  "停机场景 \(name): 虚拟输入归零且审批队列为空")
            if name == "systemSleep" || name == "screenLocked" || name == "userSwitch"
                || name == "displaySleep" || name == "windowClosed" || name == "appQuit" {
                check(syncFlushes == 1, "停机场景 \(name): 生命周期边界恰好同步补发一次失能帧（实际 \(syncFlushes)）")
            } else {
                check(syncFlushes >= 1, "停机场景 \(name): 同步触发失能补帧")
            }
            if expectsCutOff {
                check(model.aiState.configuredLevel == .off && !model.aiState.listening,
                      "停机场景 \(name): 退出/关窗切断监听并归零为 Off")
            } else {
                check(model.aiState.paused, "停机场景 \(name): 暂停 AI 待人工检查恢复")
            }
            model.synchronousDisableSenderForTest = nil
        }
    }

    // 6c. 仅存在待审批卡（尚未使能）时，全局 Return 快捷键与手动点 Enable 同样能拦住/清空审批
    var askPolicy = AIPolicy.preset(.askBeforeAct)
    askPolicy.guardrails.allowVirtualInput = true
    withLoopbackAISession(policy: askPolicy, check, label: "PendingGlobalStop") { model, ipc, _, _, _ in
        let done = AITestFlag()
        DispatchQueue.global().async {
            _ = try? ipc.call("enable", params: ["duration": 2])
            done.set()
        }
        check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.aiState.pendingApprovals.isEmpty }),
              "待审批阶段全局停机前置：审批卡已入队")
        check(model.aiEngaged && !model.canEnable, "待审批阶段 AI 持有运行态锁且手动 Enable 不可用")
        // 手动误调用 setEnabled(true) 被拒绝并立即作废待审批
        model.setEnabled(true)
        check(!model.enabled && !model.aiEngaged && model.aiState.pendingApprovals.isEmpty,
              "待审批阶段手动使能被拒绝并清掉待审批队列")
        check(pumpMainRunLoop(model, timeout: 2.0, until: { done.isSet }), "待审批 IPC 随之返回")
    }
}

// MARK: 7. 租约到期、闲置自动降级与熔断冷却（手动时钟）

@MainActor
private func aiLeaseTimersAndCircuitBreakerTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-clk") else { check(false, "AI 时钟夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let clock = AIManualClock()
    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else { check(false, "AI 时钟测试仿真端点"); return }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let model = makeTestAIModel(dir: dir, client: client, clock: clock, ntPort: endpoint.ntPort)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        let heartbeatKeeper = AITestHeartbeatKeeper(model: model)
        model.startClientForAITest()
        defer {
            heartbeatKeeper.stop()
            model.stopClientForAITest()
        }
        guard pumpMainRunLoop(model, timeout: 3.0, until: { aiLoopbackSafetyReady(model) }) else {
            check(false, "AI 时钟测试本机仿真就绪（\(aiDiagnosticDetail(model))）")
            return
        }
        var policy = AIPolicy.preset(.simOnly)
        policy.guardrails.requirePerEnableApproval = false
        policy.guardrails.leaseIntervalSeconds = 1.0
        policy.guardrails.idleRevokeSeconds = 10.0
        policy.guardrails.nt4WritePrefixAllowlist = ["/Tuning/"]
        let clockStartErr = applyPolicyAndStartAIListening(model, policy: policy)
        check(clockStartErr == nil, "AI 时钟测试启动监听（\(clockStartErr ?? "ok")）")

        var ipcOptions = AIIPCClient.Options()
        ipcOptions.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: ipcOptions
        )
        try ipc.connect()
        defer { ipc.close() }

        // 租约到期自动停机
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && model.aiEngaged && robot.isEnabledNow && model.robotStatus.enabled }),
              "租约到期前置已使能（\(aiDiagnosticDetail(model))）")
        clock.advance(by: 1.1)
        model.pollAndPublishSnapshot()
        model.refreshAIState()
        check(!model.enabled && !model.aiEngaged, "租约超时后控制快照立即失能")
        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            !robot.isEnabledNow && !model.robotStatus.enabled && aiLoopbackSafetyReady(model)
        }), "租约超时后机器人确认失能且安全门就绪（\(aiDiagnosticDetail(model))）")
        check(model.resumeAI(), "租约超时暂停后可人工恢复（\(aiDiagnosticDetail(model))）")

        // 连续拒绝触发熔断冷却（超过默认阈值 5 次拒绝后进入 30s 冷却）
        for _ in 0..<6 {
            _ = try? callIPC(ipc, model: model, method: "nt.set", params: ["topic": "/Forbidden/x", "type": "double", "value": 1])
        }
        model.refreshAIState()
        check((model.aiState.breakerCoolingSecondsRemaining ?? 0) > 0, "连续拒绝触发熔断冷却倒计时")
        clock.advance(by: 31.0)
        model.refreshAIState()
        check(model.aiState.breakerCoolingSecondsRemaining == nil, "冷却期满后熔断解除")

        // 闲置自动降级到 Read-Only
        clock.advance(by: 11.0)
        model.pollAndPublishSnapshot()
        model.refreshAIState()
        check(model.aiState.configuredLevel == .simOnly && model.aiState.effectiveLevel == .readOnly
              && model.aiState.idleDowngraded,
              "超过闲置时限后自动降级为 Read-Only")
    } catch {
        check(false, "AI 时钟测试异常：\(error)")
    }
}

// MARK: 8. 补帧在途互斥屏障（无锁环、在途不可放权或再使能）

@MainActor
private func aiDisableInFlightBarrierTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-bar") else { check(false, "AI 屏障夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)

    let client = DSClient()
    let barModel = makeTestAIModel(dir: dir, client: client)
    barModel.aiLifecycleMonitorOverrideForTest = true
    barModel.manualIP = "127.0.0.1"
    barModel.commState = .connected(host: "127.0.0.1")
    barModel.robotTrace.hasRobotCode = true
    check(barModel.applyAIPolicy(simPolicy), "并发屏障模型进入 Sim-Only")
    barModel.setEnabled(true)
    barModel.synchronousDisableSenderForTest = {
        entered.signal()
        _ = release.wait(timeout: .now() + 3)
    }
    let eventHandler = client.eventHandler
    DispatchQueue.global().async {
        eventHandler(.watchdogTripped(frozenSeconds: 0.4))
        returned.signal()
    }
    check(entered.wait(timeout: .now() + 2) == .success, "并发补帧进入发送屏障")
    check(returned.wait(timeout: .now()) == .timedOut, "补帧完成前同步停机不提前返回")
    check(barModel.aiControlLocked, "补帧在途期间 aiControlLocked 保持锁定")
    var widerPolicy = simPolicy
    widerPolicy.guardrails.maxStickMagnitude = 1.0
    if simPolicy.guardrails.maxStickMagnitude >= 1.0 {
        widerPolicy.guardrails.maxEnableDurationSeconds = simPolicy.guardrails.maxEnableDurationSeconds + 10
    }
    check(!barModel.applyAIPolicy(widerPolicy), "补帧在途禁止放宽策略")
    barModel.setEnabled(true)
    check(!barModel.latestPublishedSnapshotEnabled, "补帧在途禁止再次置位使能")
    release.signal()
    check(returned.wait(timeout: .now() + 2) == .success, "补帧释放后无死锁正常完成")
    barModel.synchronousDisableSenderForTest = nil
}

// MARK: 8b. #306 常规 50Hz 事件在途不得误杀人工使能，安全停机事件在途保持 fail-closed

@MainActor
private func aiIssue306InFlightClientEventsTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-306") else { check(false, "#306 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1) 常规非停机事件在途（AI 为 Off）：人工使能与 50Hz poll 不得被误判为 autoDisable
    let benignEvents: [(String, DSClient.Event)] = {
        var list: [(String, DSClient.Event)] = [
            ("connected", .commState(.connected(host: "127.0.0.1"))),
            ("stats", .stats(lossPercent: 0, rttMillis: 1.0, txCount: 10, rxCount: 10)),
            ("log", .log("routine heartbeat")),
            ("watchdogRecovered", .watchdogRecovered),
        ]
        if let normalPkt = makeAIResponsePacket(estop: false, enabled: false, hasRobotCode: true) {
            list.insert(("response", .response(normalPkt)), at: 0)
        }
        return list
    }()

    for (label, event) in benignEvents {
        let sessionDir = dir.appendingPathComponent("benign-\(label)", isDirectory: true)
        let client = DSClient()
        let model = makeTestAIModel(dir: dir, client: client)
        model.startSessionRecording(directory: sessionDir)
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true

        // 同步注入事件但不让出 MainActor：模拟控制环线程已进 handleClientEventSynchronously、
        // MainActor 的 Task 尚未确认的真实在途窗口。
        client.eventHandler(event)
        model.setEnabled(true)
        check(model.enabled && model.latestPublishedSnapshotEnabled,
              "#306(\(label)): 常规事件在途时 setEnabled(true) 立即置位控制快照")
        model.pollAndPublishSnapshot()
        check(model.enabled && model.latestPublishedSnapshotEnabled,
              "#306(\(label)): 常规事件在途时 50Hz pollAndPublishSnapshot 不得误杀人工使能")
        model.setEnabled(false)
        model.finishSessionRecordingNow()

        let sessionFiles = ((try? FileManager.default.contentsOfDirectory(at: sessionDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SessionLogFormat.fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let rows = sessionFiles.first.map { SessionLogReader.lines(in: (try? Data(contentsOf: $0)) ?? Data()) } ?? []
        let endReason = rows.last?["reason"] as? String
        check(endReason == "operatorDisable",
              "#306(\(label)): 人工失能会话结束原因应为 operatorDisable（实际 \(endReason ?? "nil")）")

        // 排空排队中的 MainActor 确认任务，保证计数器归零
        _ = pumpMainRunLoop(model, timeout: 0.2, until: { false })
    }

    // 2) 真实安全停机事件在途（哪怕紧随恢复事件、MainActor 尚未处理停机事件）：
    //    绝不允许过期 mirror.enabled == true 复活控制快照使能位
    let safetyStopRaces: [(String, [DSClient.Event])] = {
        var list: [(String, [DSClient.Event])] = [
            ("linkLostThenReconnected", [.commState(.searching), .commState(.connected(host: "127.0.0.1"))]),
            ("watchdogTrippedThenRecovered", [.watchdogTripped(frozenSeconds: 0.35), .watchdogRecovered]),
            ("autoDisabled", [.autoDisabled(reason: "connection target changed")]),
        ]
        if let estopPkt = makeAIResponsePacket(estop: true, enabled: false, hasRobotCode: true),
           let clearPkt = makeAIResponsePacket(estop: false, enabled: false, hasRobotCode: true) {
            list.append(("remoteEstopThenCleared", [.response(estopPkt), .response(clearPkt)]))
        }
        return list
    }()

    for (label, events) in safetyStopRaces {
        let client = DSClient()
        let model = makeTestAIModel(dir: dir, client: client)
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true
        model.setEnabled(true)
        model.pollAndPublishSnapshot()
        check(model.enabled && model.latestPublishedSnapshotEnabled,
              "#306(\(label)): 前置人工已使能")

        var syncFlushes = 0
        model.synchronousDisableSenderForTest = { syncFlushes += 1 }
        for event in events {
            client.eventHandler(event)
        }
        check(syncFlushes >= 1, "#306(\(label)): 安全停机事件在途当帧同步补发失能")
        check(!model.latestPublishedSnapshotEnabled,
              "#306(\(label)): 安全停机事件未确认前控制快照保持失能")
        // MainActor 此时尚未运行 self.handle(event)，model.enabled 仍为过期 true；
        // 紧接着的 50Hz poll 绝不得把过期 true 写回控制快照，并须把 model.enabled 拉回 false。
        model.pollAndPublishSnapshot()
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#306(\(label)): 安全停机事件在途期间 50Hz poll 保持 fail-closed 不复活使能")
        _ = pumpMainRunLoop(model, timeout: 0.2, until: { false })
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#306(\(label)): MainActor 排空事件后仍保持失能不自启")
        model.synchronousDisableSenderForTest = nil
    }
}

// MARK: 8c. #307 回归：AI 未持有租约时 mode.set 不得被 MainActor 50Hz 旧 mirror.mode 覆盖

@MainActor
private func aiIssue307ModeSetRaceTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-307") else { check(false, "#307 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    let model = makeTestAIModel(dir: dir)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.protocolKind = .ni
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true
    model.setMode(.teleoperated)
    if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
        check(false, "#307: \(err)")
        return
    }
    defer { _ = model.cutOffAI() }

    var opts = AIIPCClient.Options()
    opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
    let ipc = AIIPCClient(
        endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
        options: opts
    )
    do {
        try ipc.connect()
    } catch {
        check(false, "#307 IPC 连接失败：\(error)")
        return
    }
    defer { ipc.close() }

    func callWithoutDrainingMainActor(_ method: String, params: AIJSON) -> Bool {
        let done = DispatchSemaphore(value: 0)
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ok = false
            func set(_ v: Bool) { lock.lock(); ok = v; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return ok }
        }
        let flag = FlagBox()
        DispatchQueue.global().async {
            if (try? ipc.call(method, params: params)) != nil {
                flag.set(true)
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + 3.0) == .success else { return false }
        return flag.get()
    }

    // 路径 1：mode.set(autonomous) 后尚未排空 MainActor 异步通知前立即执行 50Hz pollAndPublishSnapshot()
    check(callWithoutDrainingMainActor("mode.set", params: ["mode": "autonomous"]),
          "#307(poll): IPC mode.set(autonomous) 返回成功")
    model.pollAndPublishSnapshot()
    check(model.mode == .autonomous, "#307(poll): pollAndPublishSnapshot 立即同步到 Autonomous（实际 \(model.mode)）")
    check(model.latestPublishedSnapshotMode == .autonomous,
          "#307(poll): 控制快照保持 Autonomous 未被旧 mirror.mode 覆盖")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(model.mode == .autonomous && model.latestPublishedSnapshotMode == .autonomous,
          "#307(poll): 异步通知排空后仍保持 Autonomous")

    // 路径 2：mode.set(test) 后尚未排空 MainActor 异步通知前立即执行 refreshAIState()
    check(callWithoutDrainingMainActor("mode.set", params: ["mode": "test"]),
          "#307(refresh): IPC mode.set(test) 返回成功")
    model.refreshAIState()
    check(model.mode == .test, "#307(refresh): refreshAIState 立即同步到 Test（实际 \(model.mode)）")
    check(model.latestPublishedSnapshotMode == .test,
          "#307(refresh): 控制快照保持 Test 未被旧 mirror.mode 覆盖")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(model.mode == .test && model.latestPublishedSnapshotMode == .test,
          "#307(refresh): 异步通知排空后仍保持 Test")

    // 路径 3：AI 刚写入 mode.set(autonomous) 尚未排空前，操作员显式 setMode(.teleoperated) 立即胜出
    check(callWithoutDrainingMainActor("mode.set", params: ["mode": "autonomous"]),
          "#307(human-diff): IPC mode.set(autonomous) 返回成功")
    model.setMode(.teleoperated)
    check(model.mode == .teleoperated && model.latestPublishedSnapshotMode == .teleoperated,
          "#307(human-diff): 人工显式 setMode(.teleoperated) 立即覆盖未消费的 AI 模式")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(model.mode == .teleoperated && model.latestPublishedSnapshotMode == .teleoperated,
          "#307(human-diff): 异步通知到达后不再翻回 Autonomous")

    // 路径 4：model.mode 已是 .teleoperated，AI 刚写入 mode.set(autonomous) 尚未排空前，
    // 操作员再次显式 setMode(.teleoperated) 也必须清掉待同步 AI 模式
    check(callWithoutDrainingMainActor("mode.set", params: ["mode": "autonomous"]),
          "#307(human-same): IPC mode.set(autonomous) 返回成功")
    model.setMode(.teleoperated)
    check(model.mode == .teleoperated && model.latestPublishedSnapshotMode == .teleoperated,
          "#307(human-same): 人工显式重选当前模式同样覆盖未消费的 AI 模式")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    check(model.mode == .teleoperated && model.latestPublishedSnapshotMode == .teleoperated,
          "#307(human-same): 异步通知到达后保持 Teleoperated")
}

// MARK: 8d. #316 回归：人工/Practice 模式切换原子性（绝不允许控制环读到继承旧使能位的新模式）

@MainActor
private func aiIssue316ModeSwitchAtomicityTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-316") else { check(false, "#316 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    final class ConcurrentSnapshotMonitor: @unchecked Sendable {
        private let lock = NSLock()
        private var stopFlag = false
        private var totalReads = 0
        private var targetEnabledReads = 0
        private var sourceEnabledReads = 0
        private let done = DispatchSemaphore(value: 0)

        func start(provider: @escaping @Sendable () -> DSClient.Snapshot, source: NIMode, target: NIMode) {
            DispatchQueue.global(qos: .userInteractive).async {
                while true {
                    self.lock.lock()
                    let stopped = self.stopFlag
                    self.lock.unlock()
                    if stopped { break }
                    let snap = provider()
                    self.lock.lock()
                    self.totalReads += 1
                    if snap.control.enabled {
                        if snap.control.mode == target {
                            self.targetEnabledReads += 1
                        } else if snap.control.mode == source {
                            self.sourceEnabledReads += 1
                        }
                    }
                    self.lock.unlock()
                }
                self.done.signal()
            }
        }

        func stop() -> (total: Int, sourceEnabled: Int, targetEnabled: Int) {
            lock.lock()
            stopFlag = true
            lock.unlock()
            _ = done.wait(timeout: .now() + 3.0)
            lock.lock()
            defer { lock.unlock() }
            return (totalReads, sourceEnabledReads, targetEnabledReads)
        }
    }

    // 1) 宿主级原子不变量：AIDesktopHost.setModeFromMainActor 在快照已使能时切换模式，
    //    必须在同一锁临界区内先清零 snapshot.control.enabled，再写入新模式。
    let directHost = AIDesktopHost(configuration: AIDesktopConfiguration(
        endpoint: AILocalEndpoint(address: dir.appendingPathComponent("host316.sock").path),
        tokenFile: dir.appendingPathComponent("host316.token").path,
        auditDirectory: dir
    ))
    let enabledMirror = AIDesktopHost.MirrorState(
        commConnected: true, peerHost: "127.0.0.1", configuredHost: "127.0.0.1",
        watchdogHealthy: true, estopEngaged: false, remoteEstopReported: false,
        globalStopReady: true, monitored: true, robotCode: true, robotEnabled: true,
        practiceActive: false, timeoutActive: false, mode: .teleoperated, enabled: true
    )
    directHost.updateContextFromMainActor(enabledMirror)
    let beforeSnap = directHost.currentControlSnapshot()
    check(beforeSnap.control.mode == .teleoperated && beforeSnap.control.enabled,
          "#316(host): 前置快照处于 Teleoperated + enabled=true")
    _ = directHost.setModeFromMainActor(.autonomous)
    let afterSnap = directHost.currentControlSnapshot()
    check(afterSnap.control.mode == .autonomous && !afterSnap.control.enabled,
          "#316(host): setModeFromMainActor 切换模式后快照必须原子失能（mode=\(afterSnap.control.mode), enabled=\(afterSnap.control.enabled)）")
    // 同模式幂等：不误杀当前使能
    var autoEnabledMirror = enabledMirror
    autoEnabledMirror.mode = .autonomous
    directHost.updateContextFromMainActor(autoEnabledMirror)
    let sameModeChanged = directHost.setModeFromMainActor(.autonomous)
    let sameModeSnap = directHost.currentControlSnapshot()
    check(!sameModeChanged && sameModeSnap.control.mode == .autonomous && sameModeSnap.control.enabled,
          "#316(host): 同模式幂等调用不误杀当前使能")

    // 2) 三种模式全部 6 组双向切换（已使能 + 未使能 + 同模式幂等），并发高频率读取控制快照
    let allPairs: [(NIMode, NIMode)] = [
        (.teleoperated, .autonomous), (.autonomous, .teleoperated),
        (.autonomous, .test), (.test, .autonomous),
        (.test, .teleoperated), (.teleoperated, .test),
    ]
    let stressClient = DSClient()
    let stressModel = makeTestAIModel(dir: dir, client: stressClient)
    stressModel.manualIP = "127.0.0.1"
    stressModel.commState = .connected(host: "127.0.0.1")
    stressModel.robotTrace.hasRobotCode = true

    var totalRaceReads = 0
    var totalRaceSourceEnabled = 0
    var totalRaceTargetEnabled = 0
    for (from, to) in allPairs {
        // 2a) 未使能状态双向切换
        stressModel.setMode(from)
        check(!stressModel.enabled && stressModel.mode == from && stressModel.latestPublishedSnapshotMode == from,
              "#316(disabled \(from)->\(to)): 前置处于未使能 \(from)")
        stressModel.setMode(to)
        check(!stressModel.enabled && !stressModel.latestPublishedSnapshotEnabled
              && stressModel.mode == to && stressModel.latestPublishedSnapshotMode == to,
              "#316(disabled \(from)->\(to)): 未使能切换后模式为 \(to) 且保持失能")

        // 2b) 已使能状态下重选同一模式必须保持幂等（不误失能）
        stressModel.setMode(from)
        stressModel.setEnabled(true)
        stressModel.setMode(from)
        check(stressModel.enabled && stressModel.latestPublishedSnapshotEnabled && stressModel.mode == from,
              "#316(idempotent \(from)): 已使能状态下点击当前模式保持使能不误杀")
        stressModel.setEnabled(false)

        // 2c) 已使能状态高频并发切换压力测试：复现 mode-race 竞态窗口
        let monitor = ConcurrentSnapshotMonitor()
        let provider = stressClient.snapshotProvider
        monitor.start(provider: provider, source: from, target: to)
        for _ in 0..<200 {
            stressModel.setMode(from)
            stressModel.setEnabled(true)
            stressModel.setMode(to)
        }
        let counts = monitor.stop()
        totalRaceReads += counts.total
        totalRaceSourceEnabled += counts.sourceEnabled
        totalRaceTargetEnabled += counts.targetEnabled
        check(counts.total > 0 && counts.targetEnabled == 0,
              "#316(race \(from)->\(to)): 200 次切换期间并发读取 \(counts.total) 次（源模式使能 \(counts.sourceEnabled) 次），目标模式使能必须为 0（实际 \(counts.targetEnabled)）")
        check(!stressModel.enabled && !stressModel.latestPublishedSnapshotEnabled
              && stressModel.mode == to && stressModel.latestPublishedSnapshotMode == to,
              "#316(race \(from)->\(to)): 切换完成后保持 \(to) 且失能")
    }
    print("[#316-diag] manual-6-pairs reads=\(totalRaceReads) sourceEnabled=\(totalRaceSourceEnabled) targetEnabled=\(totalRaceTargetEnabled)")

    // 3) Practice 模式自动阶段转换（applyPracticeMode，含 delayTime == 0 无间隔 Auto → Teleop）
    //    通过 playHandler 在 .entered(.teleoperated) 之后、.enable 之前关闭全局急停使能门，
    //    使 .enable 无法合法置位 Teleop；因此并发读线程若观察到 (teleoperated, enabled=true) 必为 applyPracticeMode 竞态。
    let practiceClient = DSClient()
    let practiceTap = TestStopTap()
    let practiceModel = makeTestAIModel(dir: dir, client: practiceClient, tap: practiceTap)
    practiceModel.manualIP = "127.0.0.1"
    practiceModel.commState = .connected(host: "127.0.0.1")
    practiceModel.robotTrace.hasRobotCode = true
    practiceModel.practiceSeasonYear = 2022
    practiceModel.practiceStartDelay = 0
    practiceModel.practiceAutoTime = 1
    practiceModel.practiceDelayTime = 0
    practiceModel.practiceTeleopTime = 15
    practiceModel.soundsEnabled = true

    let practiceMonitor = ConcurrentSnapshotMonitor()
    practiceMonitor.start(provider: practiceClient.snapshotProvider, source: .autonomous, target: .teleoperated)
    var practiceClockNow: TimeInterval = 100.0
    practiceModel.practiceClock = { practiceClockNow }
    var sawDisabledBetweenModeAndEnable = true
    for _ in 0..<120 {
        practiceTap.isEnabled = true
        practiceTap.canEnable = true
        practiceModel.shortcuts.refresh()
        practiceModel.practiceAudio.playHandler = { _ in }
        practiceModel.startPractice()
        guard practiceModel.enabled && practiceModel.mode == .autonomous else {
            sawDisabledBetweenModeAndEnable = false
            break
        }
        practiceModel.practiceAudio.stop()
        practiceModel.practiceAudio.playHandler = { _ in
            // 此回调位于 applyPracticeMode(.teleoperated) 之后、.enable 之前
            if practiceModel.latestPublishedSnapshotMode == .teleoperated && practiceModel.latestPublishedSnapshotEnabled {
                sawDisabledBetweenModeAndEnable = false
            }
            practiceTap.canEnable = false
            practiceTap.isEnabled = false
            practiceModel.shortcuts.refresh()
        }
        practiceClockNow += 1.1
        practiceModel.practiceTick()
        if practiceModel.practiceActive { practiceModel.aStop() }
    }
    let practiceCounts = practiceMonitor.stop()
    print("[#316-diag] practice-delay0 reads=\(practiceCounts.total) sourceEnabled=\(practiceCounts.sourceEnabled) targetEnabled=\(practiceCounts.targetEnabled)")
    check(sawDisabledBetweenModeAndEnable && practiceCounts.total > 0 && practiceCounts.targetEnabled == 0,
          "#316(practice delay=0): 120 次 Auto->Teleop 阶段转换并发读取 \(practiceCounts.total) 次，applyPracticeMode 中间态不得出现 Teleop+enabled=true（实际 \(practiceCounts.targetEnabled)）")
    // 正常 delay=0 Practice 仍能顺利从 Auto 过渡到 Teleop 使能
    practiceTap.isEnabled = true
    practiceTap.canEnable = true
    practiceModel.shortcuts.refresh()
    practiceModel.practiceAudio.playHandler = { _ in }
    practiceModel.startPractice()
    practiceClockNow += 1.1
    practiceModel.practiceTick()
    check(practiceModel.practiceActive && practiceModel.mode == .teleoperated && practiceModel.enabled,
          "#316(practice delay=0 normal): 正常 Practice 无间隔过渡仍可进入 Teleop 并使能")
    practiceModel.aStop()

    // 4) AI 状态覆盖：待同步 AI 模式 (#307 联动) 与 AI 活跃持有租约锁定
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false
    withLoopbackAISession(policy: simPolicy, check, label: "Issue316-AI") { model, ipc, _, _, _ in
        // 4a) 存在待同步 AI 模式（未持有租约）：人工切模式同时覆盖待同步 AI 模式且绝不泄漏新模式使能态
        model.setMode(.teleoperated)
        _ = try callIPC(ipc, model: model, method: "mode.set", params: ["mode": "autonomous"])
        model.setMode(.test)
        check(!model.enabled && !model.latestPublishedSnapshotEnabled
              && model.mode == .test && model.latestPublishedSnapshotMode == .test,
              "#316(ai-pending): 存在待同步 AI 模式时人工切到 Test 生效且保持失能")

        // 4b) AI 活跃持有租约时：人工 setMode 被 aiControlLocked 拒绝，不影响 AI 控制态
        _ = try callIPC(ipc, model: model, method: "enable", params: ["mode": "teleop", "duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && model.aiEngaged }),
              "#316(ai-active): 前置 AI 已在 Teleop 使能")
        model.setMode(.autonomous)
        check(model.aiEngaged && model.enabled && model.mode == .teleoperated
              && model.latestPublishedSnapshotMode == .teleoperated,
              "#316(ai-active): AI 活跃期间人工切模式被锁定拒绝，不改变模式")
        _ = try callIPC(ipc, model: model, method: "disable")
        _ = pumpMainRunLoop(model, timeout: 1.5, until: { !model.enabled && !model.aiEngaged })
    }

    // 5) 断联、看门狗、远端急停、本地急停事件与人工切模式并发交错
    let interleaveClient = DSClient()
    let interleaveModel = makeTestAIModel(dir: dir, client: interleaveClient)
    interleaveModel.manualIP = "127.0.0.1"
    let interleaveMonitor = ConcurrentSnapshotMonitor()
    interleaveMonitor.start(provider: interleaveClient.snapshotProvider, source: .teleoperated, target: .autonomous)
    let safetyStopDone = DispatchSemaphore(value: 0)
    let eventHandler = interleaveClient.eventHandler
    DispatchQueue.global(qos: .userInitiated).async {
        for i in 0..<80 {
            switch i % 3 {
            case 0: eventHandler(.commState(.searching))
            case 1: eventHandler(.watchdogTripped(frozenSeconds: 0.35))
            default:
                if let pkt = makeAIResponsePacket(estop: true, enabled: false, hasRobotCode: true) {
                    eventHandler(.response(pkt))
                }
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
        safetyStopDone.signal()
    }
    for i in 0..<80 {
        interleaveModel.commState = .connected(host: "127.0.0.1")
        interleaveModel.watchdogHealthy = true
        interleaveModel.robotStatus.estop = false
        interleaveModel.robotTrace.hasRobotCode = true
        if interleaveModel.estopEngaged { interleaveModel.resetEstop() }
        interleaveModel.setMode(.teleoperated)
        interleaveModel.setEnabled(true)
        if i % 7 == 0 { interleaveModel.triggerEstop() }
        interleaveModel.setMode(.autonomous)
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
    }
    check(safetyStopDone.wait(timeout: .now() + 5.0) == .success,
          "#316(interleave): 断联/看门狗/急停与切模式并发交错无死锁完成")
    let interleaveCounts = interleaveMonitor.stop()
    print("[#316-diag] interleave reads=\(interleaveCounts.total) sourceEnabled=\(interleaveCounts.sourceEnabled) targetEnabled=\(interleaveCounts.targetEnabled)")
    check(interleaveCounts.total > 0 && interleaveCounts.targetEnabled == 0,
          "#316(interleave): 并发安全事件交错期间读取 \(interleaveCounts.total) 次，Autonomous+enabled=true 必须为 0（实际 \(interleaveCounts.targetEnabled)）")
    if interleaveModel.estopEngaged { interleaveModel.resetEstop() }
    interleaveModel.handleClientEventForTest(.commState(.searching))
    check(!interleaveModel.enabled && !interleaveModel.latestPublishedSnapshotEnabled,
          "#316(interleave): 断联后保持 fail-closed 失能")

    // 6) 本机回环模拟器实际 UDP 控制包验证：逐包解码 .controlOut，确认线上永不发出继承旧使能位的新模式包
    let simRobot = AISimRobot()
    do {
        try simRobot.start()
        defer { simRobot.stop() }
        guard let endpoint = simRobot.endpoint else {
            check(false, "#316(udp): 仿真端点不可用")
            return
        }
        let udpClient = DSClient()
        udpClient.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        final class PacketAuditBox: @unchecked Sendable {
            private let lock = NSLock()
            private var forbiddenMode: NIMode? = nil
            private var totalControlPackets = 0
            private var enabledSourcePackets = 0
            private var forbiddenEnabledPackets = 0
            func setForbidden(_ mode: NIMode?) {
                lock.lock(); forbiddenMode = mode; lock.unlock()
            }
            func record(_ dir: RecordedDirection, _ data: Data) {
                guard dir == .controlOut, let pkt = NICodec.decodeControl(data) else { return }
                lock.lock()
                totalControlPackets += 1
                if pkt.control.enabled {
                    if pkt.control.mode == forbiddenMode {
                        forbiddenEnabledPackets += 1
                    } else {
                        enabledSourcePackets += 1
                    }
                }
                lock.unlock()
            }
            func stats() -> (total: Int, enabledSource: Int, forbiddenEnabled: Int) {
                lock.lock(); defer { lock.unlock() }
                return (totalControlPackets, enabledSourcePackets, forbiddenEnabledPackets)
            }
        }
        let packetAudit = PacketAuditBox()
        udpClient.recordSink = { dir, data in packetAudit.record(dir, data) }
        let udpModel = makeTestAIModel(dir: dir, client: udpClient, ntPort: endpoint.ntPort)
        udpModel.manualIP = "127.0.0.1"
        udpModel.protocolKind = .ni
        let heartbeatKeeper = AITestHeartbeatKeeper(model: udpModel)
        udpModel.startClientForAITest()
        defer {
            heartbeatKeeper.stop()
            udpModel.stopClientForAITest()
        }

        guard pumpMainRunLoop(udpModel, timeout: 3.0, until: {
            udpModel.commConnected && udpModel.robotTrace.hasRobotCode && udpModel.watchdogHealthy
        }) else {
            check(false, "#316(udp): 本机仿真机器人建链")
            return
        }

        // 只在 Teleop 使能，然后反复切到 Autonomous，绝不请求 Autonomous 使能
        packetAudit.setForbidden(.autonomous)
        for _ in 0..<25 {
            udpModel.setMode(.teleoperated)
            udpModel.setEnabled(true)
            _ = pumpMainRunLoop(udpModel, timeout: 0.08, until: { simRobot.isEnabledNow })
            udpModel.setMode(.autonomous)
            _ = pumpMainRunLoop(udpModel, timeout: 0.06, until: { !simRobot.isEnabledNow })
        }
        let udpStats = packetAudit.stats()
        print("[#316-diag] udp-loopback total=\(udpStats.total) enabledSource=\(udpStats.enabledSource) forbiddenEnabled=\(udpStats.forbiddenEnabled)")
        check(udpStats.total > 20 && udpStats.enabledSource > 0 && udpStats.forbiddenEnabled == 0,
              "#316(udp): 本机回环实测控制包 \(udpStats.total) 帧（源模式使能 \(udpStats.enabledSource) 帧），Autonomous+enabled=true 必须为 0（实际 \(udpStats.forbiddenEnabled)）")
    } catch {
        check(false, "#316(udp): 回环模拟器异常 \(error)")
    }
}

// MARK: 8e. #367 旧界面模式下的人工使能必须拒绝，看到新模式后重新确认

@MainActor
private func aiIssue367PendingModeEnableTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-367") else { check(false, "#367 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    var ipcModel: DSModel?
    func callWithoutDrainingMainActor(_ ipc: AIIPCClient, method: String, params: AIJSON) -> Bool {
        if let model = ipcModel, model.aiState.paused {
            // #507：恢复前按 checkRelaxation 同集合守卫有界等待最新逐包遥测落地，不吞掉 resumeAI 失败直接发后续 IPC
            let resumed = pumpMainRunLoop(model, timeout: 2.0, until: {
                aiRelaxationGuardReady(model) && model.resumeAI()
            })
            if !resumed { return false }
        }
        let done = DispatchSemaphore(value: 0)
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ok = false
            func set(_ value: Bool) { lock.lock(); ok = value; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return ok }
        }
        let flag = FlagBox()
        DispatchQueue.global().async {
            if (try? ipc.call(method, params: params)) != nil { flag.set(true) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 3.0) == .success else { return false }
        return flag.get()
    }

    final class SnapshotProviderBox: @unchecked Sendable {
        let read: () -> DSClient.Snapshot
        init(_ read: @escaping () -> DSClient.Snapshot) { self.read = read }
    }

    final class ConcurrentSnapshotMonitor: @unchecked Sendable {
        private let lock = NSLock()
        private var stopFlag = false
        private var totalReads = 0
        private var forbiddenEnabledReads = 0
        private let done = DispatchSemaphore(value: 0)

        func start(provider: SnapshotProviderBox, forbiddenMode: NIMode) {
            DispatchQueue.global(qos: .userInteractive).async {
                while true {
                    self.lock.lock()
                    let stopped = self.stopFlag
                    self.lock.unlock()
                    if stopped { break }
                    let snap = provider.read()
                    self.lock.lock()
                    self.totalReads += 1
                    if snap.control.enabled && snap.control.mode == forbiddenMode {
                        self.forbiddenEnabledReads += 1
                    }
                    self.lock.unlock()
                }
                self.done.signal()
            }
        }

        func stop() -> (total: Int, forbiddenEnabled: Int, terminated: Bool) {
            lock.lock()
            stopFlag = true
            lock.unlock()
            let terminated = done.wait(timeout: .now() + 3.0) == .success
            lock.lock()
            defer { lock.unlock() }
            return (totalReads, forbiddenEnabledReads, terminated)
        }
    }

    final class PacketAuditBox: @unchecked Sendable {
        private let lock = NSLock()
        private var forbiddenMode: NIMode?
        private var totalPackets = 0
        private var forbiddenEnabledPackets = 0

        func reset(forbiddenMode: NIMode) {
            lock.lock()
            self.forbiddenMode = forbiddenMode
            totalPackets = 0
            forbiddenEnabledPackets = 0
            lock.unlock()
        }

        func record(_ direction: RecordedDirection, _ data: Data) {
            guard direction == .controlOut, let packet = NICodec.decodeControl(data) else { return }
            lock.lock()
            totalPackets += 1
            if packet.control.enabled && packet.control.mode == forbiddenMode {
                forbiddenEnabledPackets += 1
            }
            lock.unlock()
        }

        func stats() -> (total: Int, forbiddenEnabled: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (totalPackets, forbiddenEnabledPackets)
        }
    }

    let allPairs: [(NIMode, NIMode)] = [
        (.teleoperated, .autonomous), (.autonomous, .teleoperated),
        (.autonomous, .test), (.test, .autonomous),
        (.test, .teleoperated), (.teleoperated, .test),
    ]
    func ipcMode(_ mode: NIMode) -> String {
        switch mode {
        case .teleoperated: return "teleop"
        case .autonomous: return "autonomous"
        case .test: return "test"
        @unknown default: return "teleop"
        }
    }
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    do {
        let client = DSClient()
        let model = makeTestAIModel(dir: dir, client: client)
        ipcModel = model
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true
        model.setMode(.teleoperated)
        if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
            check(false, "#367: \(err)")
            return
        }
        defer { _ = model.cutOffAI() }

        var options = AIIPCClient.Options()
        options.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: options
        )
        do {
            try ipc.connect()
        } catch {
            check(false, "#367 IPC 连接失败：\(error)")
            return
        }
        defer { ipc.close() }

        for (from, to) in allPairs {
            model.setMode(from)
            model.setEnabled(false)
            let monitor = ConcurrentSnapshotMonitor()
            monitor.start(provider: SnapshotProviderBox(client.snapshotProvider), forbiddenMode: to)

            check(callWithoutDrainingMainActor(ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#367(pending \(from)->\(to)): IPC mode.set 成功")
            check(model.mode == from && !model.enabled && model.canEnable && !model.aiControlLocked
                  && model.latestPublishedSnapshotMode == to && !model.latestPublishedSnapshotEnabled,
                  "#367(pending \(from)->\(to)): 界面仍为 \(from)，快照已是 \(to) 且失能")

            model.setEnabled(true)
            check(!model.enabled && !model.latestPublishedSnapshotEnabled,
                  "#367(pending \(from)->\(to)): 首次使能必须被拒绝且控制快照保持失能")
            check(model.mode == to && model.latestPublishedSnapshotMode == to,
                  "#367(pending \(from)->\(to)): 拒绝后界面同步到实际模式 \(to)")
            _ = pumpMainRunLoop(model, timeout: 0.06, until: { false })
            let rejectedReads = monitor.stop()
            check(rejectedReads.terminated && rejectedReads.total > 0 && rejectedReads.forbiddenEnabled == 0,
                  "#367(race \(from)->\(to)): 并发读取 \(rejectedReads.total) 次，未同步模式使能必须为 0（实际 \(rejectedReads.forbiddenEnabled)）")

            model.setEnabled(true)
            check(model.enabled && model.latestPublishedSnapshotEnabled
                  && model.mode == to && model.latestPublishedSnapshotMode == to,
                  "#367(retry \(from)->\(to)): 看到 \(to) 后重新点击才允许使能")
            model.setEnabled(false)

            model.setMode(from)
            check(callWithoutDrainingMainActor(ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#367(poll \(from)->\(to)): IPC mode.set 成功")
            model.pollAndPublishSnapshot()
            check(model.mode == to && model.latestPublishedSnapshotMode == to,
                  "#367(poll \(from)->\(to)): 50Hz 同步过程中界面已追到 \(to)")
            model.setEnabled(true)
            check(model.enabled && model.latestPublishedSnapshotEnabled && model.mode == to,
                  "#367(poll \(from)->\(to)): 已看到同步模式时首次点击可使能")
            model.setEnabled(false)

            model.setMode(from)
            check(callWithoutDrainingMainActor(ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#367(synced \(from)->\(to)): IPC mode.set 成功")
            model.refreshAIState()
            check(model.mode == to && model.latestPublishedSnapshotMode == to,
                  "#367(synced \(from)->\(to)): refreshAIState 完成后界面为 \(to)")
            model.setEnabled(true)
            check(model.enabled && model.latestPublishedSnapshotEnabled && model.mode == to,
                  "#367(synced \(from)->\(to)): 同步完成后人工使能保持正常")
            model.setEnabled(false)

            model.setMode(from)
            check(callWithoutDrainingMainActor(ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#367(reselect \(from)->\(to)): IPC mode.set 成功")
            model.setMode(from)
            model.setEnabled(true)
            check(model.enabled && model.latestPublishedSnapshotEnabled
                  && model.mode == from && model.latestPublishedSnapshotMode == from,
                  "#367(reselect \(from)->\(to)): 人工重选 \(from) 后可在该模式使能")
            _ = pumpMainRunLoop(model, timeout: 0.03, until: { false })
            check(model.enabled && model.mode == from && model.latestPublishedSnapshotMode == from,
                  "#367(reselect \(from)->\(to)): 异步通知到达后不翻回 \(to)")
            model.setEnabled(false)
        }
    }

    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else {
            check(false, "#367(udp): 仿真端点不可用")
            return
        }
        let client = DSClient()
        client.updateConfig { config in
            config.controlPort = endpoint.controlPort
            config.responsePort = 0
            config.tcpPort = 0
        }
        let packetAudit = PacketAuditBox()
        client.recordSink = { direction, data in packetAudit.record(direction, data) }
        let model = makeTestAIModel(dir: dir, client: client, ntPort: endpoint.ntPort)
        ipcModel = model
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        let heartbeatKeeper = AITestHeartbeatKeeper(model: model)
        model.startClientForAITest()
        defer {
            _ = model.cutOffAI()
            model.setEnabled(false)
            heartbeatKeeper.stop()
            model.stopClientForAITest()
        }
        guard pumpMainRunLoop(model, timeout: 3.0, until: {
            aiLoopbackSafetyReady(model)
        }) else {
            check(false, "#367(udp): 本机仿真机器人建链（\(aiDiagnosticDetail(model))）")
            return
        }
        if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
            check(false, "#367(udp): \(err)")
            return
        }

        var options = AIIPCClient.Options()
        options.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: options
        )
        try ipc.connect()
        defer { ipc.close() }

        for (from, to) in allPairs {
            model.setEnabled(false)
            model.setMode(from)
            // #507：不用受 100ms 显示节流影响的 model.robotStatus.enabled 判失能，改按真实宿主放宽守卫与在途安全事件清零等待
            // #514：50Hz 普通 .response 会让 pendingClientEvents 瞬时在 0↔1 抖动；普通遥测不计入 pendingSafetyStopEvents，改核它既不等瞬时清零也不漏在途安全事件
            let settled367 = pumpMainRunLoop(model, timeout: 2.0, until: {
                !model.enabled && !robot.isEnabledNow && aiRelaxationGuardReady(model)
                    && model.aiRelaxationGuardSnapshot.pendingSafetyStopEvents == 0
            })
            check(settled367, "#367(udp \(from)->\(to)): mode.set 前失能与遥测守卫稳定（\(aiRelaxationGuardDetail(model)), robotNow=\(robot.isEnabledNow)）")
            packetAudit.reset(forbiddenMode: to)
            check(callWithoutDrainingMainActor(ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#367(udp \(from)->\(to)): IPC mode.set 成功")
            check(model.mode == from && model.latestPublishedSnapshotMode == to
                  && !model.latestPublishedSnapshotEnabled,
                  "#367(udp \(from)->\(to)): 发包前界面与控制快照处于待同步交错")

            model.setEnabled(true)
            _ = pumpMainRunLoop(model, timeout: 0.08, until: { false })
            let rejected = packetAudit.stats()
            check(rejected.total > 0 && rejected.forbiddenEnabled == 0,
                  "#367(udp \(from)->\(to)): 拒绝期间实发 \(rejected.total) 帧，\(to)+enabled 必须为 0（实际 \(rejected.forbiddenEnabled)）")
            check(!model.enabled && !robot.isEnabledNow && model.mode == to,
                  "#367(udp \(from)->\(to)): 拒绝后模型与仿真端保持失能，界面已同步")

            model.setEnabled(true)
            check(pumpMainRunLoop(model, timeout: 1.0, until: {
                model.enabled && model.latestPublishedSnapshotEnabled && robot.isEnabledNow
            }), "#367(udp retry \(from)->\(to)): 重新确认后仿真端进入 \(to) 使能")
            let intentional = packetAudit.stats()
            check(intentional.forbiddenEnabled > 0,
                  "#367(udp retry \(from)->\(to)): 阳性对照实际发出 \(to)+enabled 包")
            model.setEnabled(false)
            check(pumpMainRunLoop(model, timeout: 1.0, until: {
                !model.enabled && !model.robotStatus.enabled && !robot.isEnabledNow
            }), "#367(udp retry \(from)->\(to)): 清理后仿真端失能")
        }
    } catch {
        check(false, "#367(udp): 回环模拟器异常 \(error)")
    }
}

// MARK: 8e-2. #431 宿主对象回收、切断/停机审计写锁即时释放与 startAIListening 失败诊断保留

@MainActor
private func aiIssue431HostLifecycleAndAuditLockTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let root = makeShortTempDir("msai-431") else { check(false, "#431 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: root) }

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    func makeReadyModel(in dir: URL, client: DSClient = DSClient()) -> DSModel {
        let model = makeTestAIModel(dir: dir, client: client)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true
        return model
    }

    func writerLockIsFree(in dir: URL) -> Bool {
        guard let probe = try? AIAuditLog(directory: dir) else { return false }
        let writable = !probe.isReadOnly && probe.isWriteHealthy
        probe.close()
        return writable
    }

    // 1) DSModel 与 DSClient 之间不得存在强引用环：释放 DSModel 后 DSClient 与 AIDesktopHost 必须同步回收
    do {
        let dir = root.appendingPathComponent("dealloc", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        weak var weakModel: DSModel?
        weak var weakClient: DSClient?
        autoreleasepool {
            let client = DSClient()
            let model = makeReadyModel(in: dir, client: client)
            weakClient = client
            weakModel = model
            let deallocStartErr = applyPolicyAndStartAIListening(model, policy: simPolicy)
            check(deallocStartErr == nil, "#431(dealloc): 初始宿主启动监听（\(deallocStartErr ?? "ok")）")
            _ = model.cutOffAI()
        }
        check(weakModel == nil && weakClient == nil,
              "#431(dealloc): DSModel 释放后不得经 aiHost<->client 循环引用泄漏（modelNil=\(weakModel == nil), clientNil=\(weakClient == nil)）")
    } catch {
        check(false, "#431(dealloc): 异常 \(error)")
    }

    // 2) 策略切回 Off、主窗口关闭与退出生命周期边界：关闭监听同时必须立即释放审计写锁，不阻挡后继宿主监听
    let shutdownPaths: [(String, @MainActor (DSModel) -> Void)] = [
        ("policyOff", { model in _ = model.applyAIPolicy(.default) }),
        ("windowClosed", { model in model.handleMainWindowWillClose() }),
        ("appQuit", { model in model.handleAppWillTerminate() }),
    ]
    for (label, shutdown) in shutdownPaths {
        do {
            let dir = root.appendingPathComponent("shutdown-\(label)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let first = makeReadyModel(in: dir)
            let firstStartErr = applyPolicyAndStartAIListening(first, policy: simPolicy)
            check(firstStartErr == nil, "#431(\(label)): 首个宿主启动监听（\(firstStartErr ?? "ok")）")
            shutdown(first)
            check(!first.aiState.listening && first.aiState.configuredLevel == .off,
                  "#431(\(label)): 关闭后已停监听并归零为 Off")
            check(writerLockIsFree(in: dir),
                  "#431(\(label)): 关闭后审计目录写锁立即释放（即使原宿主对象仍存活）")

            let second = makeReadyModel(in: dir)
            let secondStartErr = applyPolicyAndStartAIListening(second, policy: simPolicy)
            check(secondStartErr == nil, "#431(\(label)): 后继宿主同目录立即启动监听成功（\(secondStartErr ?? "ok")）")
            _ = second.cutOffAI()
            _ = first // 明确让首个宿主在后继宿主接管期间保持存活
        } catch {
            check(false, "#431(\(label)): 异常 \(error)")
        }
    }

    // 3) 存在活跃 IPC 会话并刚触发异步审计写入时调用 cutOffAI()：即使旧 serve/accept 线程仍在收尾，
    //    写锁也必须同步释放，保证同宿主重开与后继宿主接管（与 #367 -> #367(udp) 同目录交接同形）连续稳定成功
    do {
        let dir = root.appendingPathComponent("handoff-active", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var retainedPrevious: [DSModel] = []
        for round in 1...8 {
            let host = makeReadyModel(in: dir)
            if let err = applyPolicyAndStartAIListening(host, policy: simPolicy) {
                check(false, "#431(handoff-\(round)): \(err)")
                break
            }
            var opts = AIIPCClient.Options()
            opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
            let ipc = AIIPCClient(
                endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
                options: opts
            )
            try ipc.connect()
            _ = try? callIPC(ipc, model: host, method: "mode.set", params: ["mode": "autonomous"])
            // 保持对端连接在线的情况下直接触发 cutOffAI()，复现 serve() 退场与 auditEventQueue 仍持旧引用的竞态窗口
            check(host.cutOffAI(), "#431(handoff-\(round)): 在线会话切断成功（\(aiDiagnosticDetail(host))）")
            ipc.close()
            check(writerLockIsFree(in: dir),
                  "#431(handoff-\(round)): cutOffAI 返回瞬间审计目录写锁即已释放")
            retainedPrevious.append(host)
        }
        // 同一宿主切断后立即重开监听也必须成功
        if let last = retainedPrevious.last {
            let relistenErr = applyPolicyAndStartAIListening(last, policy: simPolicy)
            check(relistenErr == nil, "#431(relisten-same): 同宿主切断后立即重开监听成功（\(relistenErr ?? "ok")）")
            _ = last.cutOffAI()
        }
        // 待审批阻塞期间（serve 线程正停在 20ms 轮询等待审批）直接 cutOffAI：返回瞬间写锁即释放，不等待对端关闭
        let askHost = makeReadyModel(in: dir)
        let askStartErr = applyPolicyAndStartAIListening(askHost, policy: .preset(.askBeforeAct))
        check(askStartErr == nil, "#431(pending-cutoff): 待审批切断前置监听（\(askStartErr ?? "ok")）")
        var askOpts = AIIPCClient.Options()
        askOpts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let askIPC = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: askOpts
        )
        try askIPC.connect()
        let pendingDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? askIPC.call("enable", params: ["duration": 2])
            pendingDone.signal()
        }
        check(pumpMainRunLoop(askHost, timeout: 2.0, until: { !askHost.aiState.pendingApprovals.isEmpty }),
              "#431(pending-cutoff): enable 已进入待审批队列")
        check(askHost.cutOffAI(), "#431(pending-cutoff): 待审批期间 cutOffAI 成功")
        check(writerLockIsFree(in: dir), "#431(pending-cutoff): 待审批期间 cutOffAI 返回瞬间审计写锁即已释放")
        let nextAfterPending = makeReadyModel(in: dir)
        let nextStartErr = applyPolicyAndStartAIListening(nextAfterPending, policy: simPolicy)
        check(nextStartErr == nil, "#431(pending-cutoff): 后继宿主立即接管监听成功（\(nextStartErr ?? "ok")）")
        _ = nextAfterPending.cutOffAI()
        askIPC.close()
        _ = pendingDone.wait(timeout: .now() + 2.0)
        _ = retainedPrevious.count
    } catch {
        check(false, "#431(handoff): 异常 \(error)")
    }

    // 4) 失败诊断回归：当目录确被其他活跃写入者占用时，失败断言必须保留底层 aiLastError（不丢失错误原因）
    do {
        let dir = root.appendingPathComponent("busy-diag", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let owner = try AIAuditLog(directory: dir)
        defer { owner.close() }
        let blocked = makeReadyModel(in: dir)
        let diagError = applyPolicyAndStartAIListening(blocked, policy: simPolicy)
        check(diagError != nil, "#431(busy-diag): 审计目录被另一写入者占用时拒绝启动监听")
        check(blocked.aiLastError != nil && !blocked.aiLastError!.isEmpty,
              "#431(busy-diag): startAIListening 失败后保留非空 aiLastError")
        check(diagError?.contains("启动本机监听失败") == true
              && diagError?.contains("aiLastError=\(blocked.aiLastError ?? "")") == true,
              "#431(busy-diag): 失败诊断信息完整包含底层 aiLastError（实际：\(diagError ?? "nil")）")
        _ = blocked.cutOffAI()
    } catch {
        check(false, "#431(busy-diag): 异常 \(error)")
    }
}

// MARK: 8e-3. #440 回归：AI 失能/撤租/断会话后，过期 MainActor enabled=true 不得复活控制快照使能位

@MainActor
private func aiIssue440DisableResurrectionTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let root = makeShortTempDir("msai-440-latch") else { check(false, "#440(latch) 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: root) }

    func callWithoutDrainingMainActor(_ ipc: AIIPCClient, method: String, params: AIJSON = [:]) -> AIJSON? {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var value: AIJSON?
            func set(_ v: AIJSON?) { lock.lock(); value = v; lock.unlock() }
            func get() -> AIJSON? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.set(try? ipc.call(method, params: params))
            done.signal()
        }
        guard done.wait(timeout: .now() + 3.0) == .success else { return nil }
        return box.get()
    }

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false
    simPolicy.guardrails.leaseIntervalSeconds = 1.0

    // 1) IPC disable 后在异步 syncStateFromAIHost 到达前触发 50Hz pollAndPublishSnapshot 与遥测 didSet
    do {
        let dir = root.appendingPathComponent("ipc-disable", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let robot = AISimRobot()
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else { check(false, "#440(latch): 仿真端点不可用"); return }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let model = makeTestAIModel(dir: dir, client: client, ntPort: endpoint.ntPort)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        let heartbeatKeeper = AITestHeartbeatKeeper(model: model)
        model.startClientForAITest()
        defer {
            _ = model.cutOffAI()
            heartbeatKeeper.stop()
            model.stopClientForAITest()
        }
        guard pumpMainRunLoop(model, timeout: 3.0, until: {
            aiLoopbackSafetyReady(model)
        }) else {
            check(false, "#440(latch): 回环仿真建链失败（\(aiDiagnosticDetail(model))）")
            return
        }
        if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
            check(false, "#440(latch): \(err)")
            return
        }
        var opts = AIIPCClient.Options()
        opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path), options: opts)
        try ipc.connect()
        defer { ipc.close() }

        // 1a) IPC disable 后未排空主线程通知时立即 50Hz pollAndPublishSnapshot（复现 #440 6 项连锁失败首因）
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && robot.isEnabledNow && model.robotStatus.enabled }),
              "#440(poll): 前置 AI 已使能且仿真端确认")
        let disableReply = callWithoutDrainingMainActor(ipc, method: "disable")
        check(disableReply?["disabled"] == true, "#440(poll): IPC disable 已在宿主侧完成撤租")
        check(model.enabled, "#440(poll): 主线程尚未排空异步通知，model.enabled 仍为过期 true")
        model.pollAndPublishSnapshot()
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#440(poll): 50Hz poll 不得把过期 model.enabled=true 写回控制快照（snap=\(model.latestPublishedSnapshotEnabled), model=\(model.enabled)）")
        check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.enabled && !robot.isEnabledNow && !model.robotStatus.enabled }),
              "#440(poll): 仿真机器人确认失能")

        // 1b) IPC disable 后未排空主线程通知时立即触发遥测 didSet（syncAIContextMirror -> updateContextFromMainActor）
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && robot.isEnabledNow && model.robotStatus.enabled }),
              "#440(didSet): 前置 AI 再次使能")
        let disableReply2 = callWithoutDrainingMainActor(ipc, method: "disable")
        check(disableReply2?["disabled"] == true, "#440(didSet): IPC disable 已完成撤租")
        check(model.enabled, "#440(didSet): 主线程仍持过期 model.enabled=true")
        model.robotStatus.enabled = true
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#440(didSet): 遥测 didSet 不得把过期 model.enabled=true 写回控制快照（snap=\(model.latestPublishedSnapshotEnabled), model=\(model.enabled)）")
        check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.enabled && !robot.isEnabledNow && !model.robotStatus.enabled }),
              "#440(didSet): 仿真机器人确认失能")
    } catch {
        check(false, "#440(ipc-disable): 异常 \(error)")
    }

    // 2) 租约到期与 IPC 会话断开后，未排空主线程通知前触发 50Hz poll 不得复活使能；同步失能后人工与 Practice 使能照常可用
    do {
        let dir = root.appendingPathComponent("lease-and-detach", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let clock = AIManualClock()
        let client = DSClient()
        let model = makeTestAIModel(dir: dir, client: client, clock: clock)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true
        if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
            check(false, "#440(lease-detach): \(err)")
            return
        }
        defer { _ = model.cutOffAI() }

        var opts = AIIPCClient.Options()
        opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc1 = AIIPCClient(endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path), options: opts)
        try ipc1.connect()
        defer { ipc1.close() }

        // 2a) 租约到期由控制环 snapshotProvider 发现并停机，主线程仍持过期 enabled=true 时 50Hz poll 不得复活使能
        _ = try callIPC(ipc1, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 1.5, until: { model.enabled && model.aiEngaged }),
              "#440(lease-expired): 前置 AI 使能已同步到主线程")
        clock.advance(by: 1.1)
        let expiredSnap = client.snapshotProvider()
        check(!expiredSnap.control.enabled && !model.aiEngaged, "#440(lease-expired): 控制环读快照时立即触发租约到期失能")
        check(model.enabled, "#440(lease-expired): 主线程尚未排空通知，model.enabled 仍为过期 true")
        model.pollAndPublishSnapshot()
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#440(lease-expired): 租约到期后 50Hz poll 保持失能不复活（snap=\(model.latestPublishedSnapshotEnabled), model=\(model.enabled)）")
        check(model.resumeAI(), "#440(lease-expired): 租约到期后允许恢复 AI（\(aiDiagnosticDetail(model))）")

        // 2b) AI 会话异常断开触发 aiDetach 后，主线程仍持过期 enabled=true 时 50Hz poll 不得复活使能
        _ = try callIPC(ipc1, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 1.5, until: { model.enabled && model.aiEngaged }),
              "#440(session-closed): 前置 AI 再次使能")
        ipc1.close()
        let detachDeadline = Date().addingTimeInterval(2.0)
        while model.aiEngaged && Date() < detachDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        check(!model.aiEngaged, "#440(session-closed): 宿主已检测到对端断开并撤租")
        check(model.enabled, "#440(session-closed): 主线程尚未排空通知，model.enabled 仍为过期 true")
        model.pollAndPublishSnapshot()
        check(!model.latestPublishedSnapshotEnabled && !model.enabled,
              "#440(session-closed): 会话断开后 50Hz poll 保持失能不复活（snap=\(model.latestPublishedSnapshotEnabled), model=\(model.enabled)）")
        check(model.resumeAI(), "#440(session-closed): 会话断开清理后允许恢复 AI（\(aiDiagnosticDetail(model))）")

        // 2c) 阳性对照：AI 快速 enable+disable（主线程全程未见 enabled=true）后，人工与 Practice 使能均不被闩锁误伤
        let ipc2 = AIIPCClient(endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path), options: opts)
        try ipc2.connect()
        defer { ipc2.close() }
        check(callWithoutDrainingMainActor(ipc2, method: "enable", params: ["duration": 3]) != nil,
              "#440(positive): AI 快速使能成功")
        check(callWithoutDrainingMainActor(ipc2, method: "disable")?["disabled"] == true,
              "#440(positive): AI 立即失能成功")
        check(!model.enabled, "#440(positive): 主线程期间保持 enabled=false")
        model.setEnabled(true)
        check(model.enabled && model.latestPublishedSnapshotEnabled,
              "#440(positive): 人工显式使能照常放行")
        model.setEnabled(false)
        check(model.resumeAI(), "#440(positive): 操作员失能暂停 AI 后恢复供 Practice 对照")

        // Practice 自动使能（soundSource == .automatic）在 AI 快速 enable+disable 后同样正常放行
        check(callWithoutDrainingMainActor(ipc2, method: "enable", params: ["duration": 3]) != nil,
              "#440(positive-practice): AI 快速使能成功")
        check(callWithoutDrainingMainActor(ipc2, method: "disable")?["disabled"] == true,
              "#440(positive-practice): AI 立即失能成功")
        model.practiceSeasonYear = 2025
        model.practiceStartDelay = 0
        model.practiceAutoTime = 2
        model.startPractice()
        check(model.practiceActive && model.enabled && model.latestPublishedSnapshotEnabled,
              "#440(positive-practice): Practice 自动使能照常放行")
        model.aStop()
    } catch {
        check(false, "#440(lease-detach): 异常 \(error)")
    }

    // 3) #491：AI 为 Off 或曾切断后，纯人工使能触发看门狗等安全停机时，闩锁保持 fail-closed，
    //    但不得输出不相关的「AI 控制已停止」日志（也不得泄漏更早历史 AI 会话的 lastStop）
    do {
        let dir = root.appendingPathComponent("non-ai-watchdog", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let client = DSClient()
        let model = makeTestAIModel(dir: dir, client: client)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true

        // 3a) AI 从未开启（Off），纯人工使能后控制环发生看门狗停机
        model.setEnabled(true)
        check(model.enabled && model.latestPublishedSnapshotEnabled, "#491(off): 纯人工使能成功")
        let beforeOffLogs = model.dsEvents.count
        model.deliverLoopEventToHostOnlyForTest(.watchdogTripped(frozenSeconds: 0.3))
        model.pollAndPublishSnapshot()
        let offNewLogs = model.dsEvents.dropFirst(beforeOffLogs).map(\.text)
        check(!model.enabled && !model.latestPublishedSnapshotEnabled, "#491(off): 闩锁仍立即 fail-closed 失能")
        check(!offNewLogs.contains(where: { $0.contains("AI 控制已停止") || $0.contains("AI control stopped") }),
              "#491(off): AI 关闭时纯人工看门狗停机不得误记 AI 停止日志（实际新增：\(offNewLogs)）")
        model.deliverMainActorEventFromLoopForTest(.watchdogTripped(frozenSeconds: 0.3))
        model.handleClientEventForTest(.watchdogRecovered)

        // 3b) 历史曾开过 AI 并紧急切断（ai.lastStop == "cutoff"），切回 Off 后纯人工使能再触发看门狗
        check(applyPolicyAndStartAIListening(model, policy: simPolicy) == nil, "#491(history): 历史 AI 监听启动")
        check(model.cutOffAI(), "#491(history): 紧急切断留下历史 lastStop")
        model.setEnabled(true)
        check(model.enabled && model.latestPublishedSnapshotEnabled, "#491(history): 切断回 Off 后纯人工使能成功")
        let beforeHistLogs = model.dsEvents.count
        model.deliverLoopEventToHostOnlyForTest(.watchdogTripped(frozenSeconds: 0.3))
        model.pollAndPublishSnapshot()
        let histNewLogs = model.dsEvents.dropFirst(beforeHistLogs).map(\.text)
        check(!model.enabled && !model.latestPublishedSnapshotEnabled, "#491(history): 闩锁仍立即 fail-closed 失能")
        check(!histNewLogs.contains(where: { $0.contains("AI 控制已停止") || $0.contains("AI control stopped") }),
              "#491(history): 历史切断后纯人工看门狗停机不得泄漏旧 lastStop 日志（实际新增：\(histNewLogs)）")
        model.deliverMainActorEventFromLoopForTest(.watchdogTripped(frozenSeconds: 0.3))
        model.handleClientEventForTest(.watchdogRecovered)
    } catch {
        check(false, "#491: 异常 \(error)")
    }
}

// MARK: 8e-4. #440 / #451 回归：回环测试夹具心跳替身与看门狗真触发对照（不削弱生产 200ms 看门狗）

@MainActor
private func aiIssue440And451WatchdogSyncTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var askPolicy = AIPolicy.preset(.askBeforeAct)
    askPolicy.guardrails.allowVirtualInput = true

    // 1) 复现 #451：withLoopbackAISession 在建链后、applyAIPolicy 前发生 >200ms 调度停顿时，
    //    夹具心跳替身与安全前置就绪等待可防止误触发看门狗导致 PendingGlobalStop 的 applyAIPolicy 拒绝
    var entered451Body = false
    withLoopbackAISession(policy: askPolicy, check, label: "#451-StallBeforePolicy", beforePolicyDelay: 0.35) { model, _, _, _, _ in
        entered451Body = true
        check(model.aiState.configuredLevel == .askBeforeAct && model.watchdogHealthy && model.aiState.safety.watchdogHealthy,
              "#451(keeper): 超过 200ms 停顿后安全前置与看门狗仍健康并成功进入 Ask-Before-Act（\(aiDiagnosticDetail(model))）")
    }
    check(entered451Body, "#451(keeper): 成功通过 applyAIPolicy 进入回环会话体")

    // 2) 复现 #440（3 项连锁波动）：Ask-Before-Act 暂停后主线程在等待窗口阻塞 >200ms，
    //    夹具心跳替身保证看门狗不误触发，resumeAI 成功且随后的 enable 正常进入待审批队列
    withLoopbackAISession(policy: askPolicy, check, label: "#440-PauseResumeStall") { model, ipc, _, _, _ in
        let done1 = AITestFlag()
        DispatchQueue.global().async {
            _ = try? ipc.call("enable", params: ["duration": 2])
            done1.set()
        }
        check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.aiState.pendingApprovals.isEmpty }),
              "#440(keeper): 首次 enable 进入待审批")
        check(model.pauseAI(), "#440(keeper): pauseAI 成功")
        // 模拟高负载下阻塞等待 >200ms（大于 DSClient 200ms heartbeatLimit）
        Thread.sleep(forTimeInterval: 0.35)
        check(pumpMainRunLoop(model, timeout: 2.0, until: { done1.isSet }), "#440(keeper): 暂停后原 IPC 返回")
        _ = pumpMainRunLoop(model, timeout: 1.5, until: {
            model.aiState.pendingApprovals.isEmpty && aiLoopbackSafetyReady(model)
        })
        check(model.resumeAI(), "#440(keeper): 暂停后安全门就绪允许恢复（\(aiDiagnosticDetail(model))）")

        let done2 = AITestFlag()
        DispatchQueue.global().async {
            _ = try? ipc.call("enable", params: ["duration": 2])
            done2.set()
        }
        check(pumpMainRunLoop(model, timeout: 2.0, until: { !model.aiState.pendingApprovals.isEmpty }),
              "#440(keeper): 恢复后后续 enable 正常进入待审批队列（\(aiDiagnosticDetail(model))）")
        _ = model.cutOffAI()
        _ = pumpMainRunLoop(model, timeout: 2.0, until: { done2.isSet })
    }

    // 3) 负对照（证明生产 200ms 看门狗与安全门丝毫未削弱）：不启动夹具心跳替身，同样 0.35s 阻塞必须触发真实看门狗、
    //    暂停活跃 AI，并在看门狗未恢复前拒绝 applyAIPolicy / resumeAI（报 desktop_safety_unavailable）
    guard let dir = makeShortTempDir("msai-451-neg") else { check(false, "#451(neg) 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }
    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else { check(false, "#451(neg): 仿真端点不可用"); return }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let model = makeTestAIModel(dir: dir, client: client, ntPort: endpoint.ntPort)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        model.startClientForAITest()
        defer {
            _ = model.cutOffAI()
            model.stopClientForAITest()
        }
        guard pumpMainRunLoop(model, timeout: 3.0, until: {
            model.commConnected && model.robotTrace.hasRobotCode && model.watchdogHealthy
        }) else {
            check(false, "#451(neg): 负对照回环建链失败")
            return
        }
        var simPolicy = AIPolicy.preset(.simOnly)
        simPolicy.guardrails.requirePerEnableApproval = false
        if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
            check(false, "#451(neg): \(err)")
            return
        }
        var opts = AIIPCClient.Options()
        opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path), options: opts)
        try ipc.connect()
        defer { ipc.close() }
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 3])
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.enabled && robot.isEnabledNow && model.robotStatus.enabled }),
              "#451(neg): 负对照前置 AI 已使能")

        // 无心跳替身：主线程停顿 0.35s > 0.2s heartbeatLimit，必须触发真实生产看门狗停机并暂停 AI
        Thread.sleep(forTimeInterval: 0.35)
        // 先不调用 beatHeartbeatForAITest，只读当前宿主状态确认看门狗已真触发且拦截 resumeAI
        check(!model.latestPublishedSnapshotEnabled, "#451(neg): 无心跳替身停顿 >200ms 真实看门狗立即清控制快照使能")
        model.refreshAIState()
        check(!model.aiState.safety.watchdogHealthy && model.aiState.paused && model.aiState.lastStop == "watchdog",
              "#451(neg): 真实看门狗触发并暂停 AI（\(aiDiagnosticDetail(model))）")
        check(!model.resumeAI(), "#451(neg): 看门狗异常期间 resumeAI 仍被安全门拒绝")
        check(model.aiLastError == AIControlStrings.denialText(AIDenial(code: .blockedBySafetyGate, reason: "desktop_safety_unavailable")),
              "#451(neg): 看门狗异常拒绝返回精确的 desktop_safety_unavailable 文案（实际：\(model.aiLastError ?? "nil")）")
        // 恢复心跳并等待真实 DSClient 发出 watchdogRecovered 后，安全门才放行恢复
        check(pumpMainRunLoop(model, timeout: 2.0, until: {
            model.watchdogHealthy && model.aiState.safety.watchdogHealthy && !robot.isEnabledNow && !model.robotStatus.enabled
        }), "#451(neg): 恢复心跳后真实看门狗恢复健康且机器人确认失能")
        check(model.resumeAI() && !model.aiState.paused, "#451(neg): 看门狗恢复健康后才允许恢复 AI")
    } catch {
        check(false, "#451(neg): 异常 \(error)")
    }
}

// MARK: 8f. #348 审计日志当前页锚定导出、重号身份、游标边界、轮转阻断与快速切页

@MainActor
func aiIssue348AuditExportTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let root = makeShortTempDir("msai-348") else { check(false, "#348 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: root) }

    func makeAuditLine(
        seq: Int64,
        time: Double,
        session: String = "s1",
        action: String,
        params: AIJSON = [:],
        decision: AIAuditDecision = .allowed,
        errorCode: String? = nil,
        reason: String? = nil
    ) -> String {
        var obj: [String: AIJSON] = [
            "seq": .int(seq),
            "time": .double((time * 1000).rounded() / 1000),
            "session": .string(session),
            "action": .string(action),
            "params": params,
            "decision": .string(decision.rawValue),
        ]
        if let errorCode { obj["errorCode"] = .string(errorCode) }
        if let reason { obj["reason"] = .string(reason) }
        return AIJSON.encodeToString(.object(obj)) + "\n"
    }

    func appendRawLines(_ lines: [String], to fileURL: URL) throws {
        let data = Data(lines.joined().utf8)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: fileURL, options: .atomic)
        }
    }

    func verifyExportMatchesDisplayed(
        _ model: DSModel,
        label: String,
        expectedBefore: Int64? = nil,
        checkBefore: Bool = false,
        expectedLimit: Int? = nil
    ) {
        let displayed = model.aiAuditPage.records
        switch model.exportDisplayedAIAuditPage() {
        case .failure(let err):
            check(false, "#348(\(label)): 导出失败 \(err.message)")
        case .success(let payload):
            if checkBefore {
                check(payload.request.before == expectedBefore,
                      "#348(\(label)): 锚定 before 应为 \(String(describing: expectedBefore))（实际 \(String(describing: payload.request.before))）")
            }
            if let expectedLimit {
                check(payload.request.limit == expectedLimit,
                      "#348(\(label)): 锚定 limit 应为 \(expectedLimit)（实际 \(payload.request.limit)）")
            }
            check(payload.recordCount == displayed.count,
                  "#348(\(label)): 导出记录数 \(payload.recordCount) 与展示数 \(displayed.count) 一致")
            let parsed = AIAuditPageExport.parseExportedJSONL(payload.jsonl)
            check(parsed != nil && parsed?.count == displayed.count,
                  "#348(\(label)): 导出 JSONL 行数与结构合法")
            if let parsed {
                let allMatch = zip(parsed, displayed).allSatisfy { $0.matchesExported($1) }
                check(allMatch, "#348(\(label)): 导出记录顺序、序号、同号次序与全部字段与展示一致")
            }
        }
    }

    // 1) 第 1 页加载后新增 1 条与多条日志不漂移；后续页、末页、刷新后、不同页长（20/50/100）与快速切页
    do {
        let dir = root.appendingPathComponent("drift-and-pages", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = try AIAuditLog(directory: dir)
        for i in 1...130 {
            _ = log.append(session: "cli-\(i % 4)", action: "cmd.\(i)", parameters: ["idx": .int(Int64(i))], decision: .allowed)
        }
        let model = makeTestAIModel(dir: dir)
        var pagination = AIAuditPaginationState()

        // 1a. 第 1 页（limit 20）：展示 130...111，新增 1 条（131）后导出仍为 130...111
        let req1 = pagination.selectPageSize(20)
        model.loadAIAuditPage(before: req1.before, limit: req1.limit)
        check(model.aiAuditPage.records.map(\.seq) == Array(stride(from: Int64(130), through: 111, by: -1)),
              "#348(page1-init): 第 1 页展示 130...111")
        _ = log.append(session: "cli-new", action: "cmd.131", parameters: ["idx": 131], decision: .event)
        verifyExportMatchesDisplayed(model, label: "page1-after-1-append", expectedBefore: 131, checkBefore: true, expectedLimit: 20)

        // 1b. 继续新增 25 条（132...156），未刷新前导出第 1 页仍严格锁定 130...111
        for i in 132...156 {
            _ = log.append(session: "cli-burst", action: "cmd.\(i)", parameters: ["idx": .int(Int64(i))], decision: .allowed)
        }
        verifyExportMatchesDisplayed(model, label: "page1-after-many-appends", expectedBefore: 131, checkBefore: true, expectedLimit: 20)

        // 1c. 刷新后第 1 页更新为 156...137；再新增 157 后导出严格锁定 156...137
        let refreshReq = pagination.resetToFirstPage()
        model.loadAIAuditPage(before: refreshReq.before, limit: refreshReq.limit)
        check(model.aiAuditPage.records.first?.seq == 156 && model.aiAuditPage.records.last?.seq == 137,
              "#348(refreshed): 刷新后第 1 页为 156...137")
        _ = log.append(session: "cli-after-refresh", action: "cmd.157", parameters: ["idx": 157], decision: .event)
        verifyExportMatchesDisplayed(model, label: "refreshed-page1", expectedBefore: 157, checkBefore: true, expectedLimit: 20)

        // 1d. 翻页至第 2 页与末页，期间持续写入新记录，验证后续页与末页导出一致
        for size in [20, 50, 100] {
            let first = pagination.selectPageSize(size)
            model.loadAIAuditPage(before: first.before, limit: first.limit)
            check(pagination.pageNumber == 1 && pagination.pageSize == size,
                  "#348(size-\(size)): 切页长回到第 1 页")
            verifyExportMatchesDisplayed(model, label: "size-\(size)-p1")
            var guardSteps = 0
            while let next = pagination.stepNext(from: model.aiAuditPage), guardSteps < 20 {
                guardSteps += 1
                model.loadAIAuditPage(before: next.before, limit: next.limit)
                _ = log.append(session: "cli-page", action: "while.p\(pagination.pageNumber)", parameters: ["size": .int(Int64(size))], decision: .event)
                verifyExportMatchesDisplayed(model, label: "size-\(size)-p\(pagination.pageNumber)")
            }
            check(model.aiAuditPage.nextBefore == nil && !model.aiAuditPage.records.isEmpty,
                  "#348(size-\(size)): 到达非空末页")
            verifyExportMatchesDisplayed(model, label: "size-\(size)-last")
        }

        // 1e. 快速切页（Next -> Next -> Prev -> ChangeSize -> Next -> Prev -> Refresh）与导出状态清理
        pagination.setExportStatus(message: "old-status", isError: true)
        let r0 = pagination.selectPageSize(20)
        model.loadAIAuditPage(before: r0.before, limit: r0.limit)
        check(pagination.exportMessage == nil && !pagination.exportIsError,
              "#348(rapid): 切换页长清除过期导出提示")
        if let n1 = pagination.stepNext(from: model.aiAuditPage) { model.loadAIAuditPage(before: n1.before, limit: n1.limit) }
        if let n2 = pagination.stepNext(from: model.aiAuditPage) { model.loadAIAuditPage(before: n2.before, limit: n2.limit) }
        check(pagination.pageNumber == 3, "#348(rapid): 连翻两页到达第 3 页")
        pagination.setExportStatus(message: "p3-msg", isError: false)
        if let p2 = pagination.stepPrevious() { model.loadAIAuditPage(before: p2.before, limit: p2.limit) }
        check(pagination.pageNumber == 2 && pagination.exportMessage == nil,
              "#348(rapid): 返回上一页清除旧提示并保持页码同步")
        _ = log.append(session: "cli-rapid", action: "rapid.append", parameters: [:], decision: .event)
        verifyExportMatchesDisplayed(model, label: "rapid-p2")
        if let p1 = pagination.stepPrevious() { model.loadAIAuditPage(before: p1.before, limit: p1.limit) }
        check(pagination.pageNumber == 1 && !pagination.canGoPrevious, "#348(rapid): 回到第 1 页")
        _ = log.append(session: "cli-rapid", action: "rapid.append2", parameters: [:], decision: .event)
        verifyExportMatchesDisplayed(model, label: "rapid-back-p1")
    } catch {
        check(false, "#348(drift-and-pages): 异常 \(error)")
    }

    // 2) 空页、无日志目录、错误页均拒绝错误导出
    do {
        let missingDir = root.appendingPathComponent("missing-audit-dir", isDirectory: true)
        let missingModel = makeTestAIModel(dir: missingDir)
        missingModel.loadAIAuditPage(before: nil, limit: 20)
        if case .failure(let err) = missingModel.exportDisplayedAIAuditPage() {
            check(!err.message.isEmpty, "#348(no-dir): 无审计目录拒绝导出并给提示")
        } else {
            check(false, "#348(no-dir): 无审计目录不应导出成功")
        }

        let emptyDir = root.appendingPathComponent("empty-audit-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let emptyLog = try AIAuditLog(directory: emptyDir)
        let emptyModel = makeTestAIModel(dir: emptyDir)
        emptyModel.loadAIAuditPage(before: nil, limit: 20)
        check(emptyModel.aiAuditPage.hasAuditLog && emptyModel.aiAuditPage.records.isEmpty,
              "#348(empty-page): 空日志文件加载为空页")
        // 即使之后新增了日志，也不得把未展示的记录当成空页导出
        _ = emptyLog.append(session: "s", action: "late.write", parameters: [:], decision: .event)
        if case .failure = emptyModel.exportDisplayedAIAuditPage() {
            check(true, "#348(empty-page): 空页展示后新增日志仍拒绝导出")
        } else {
            check(false, "#348(empty-page): 空页展示后不应导出新增日志")
        }

        let errorPage = AIAuditPageResult(records: [], nextBefore: nil, hasAuditLog: false, errorMessage: "simulated error")
        if case .failure = emptyModel.exportDisplayedAIAuditPage(errorPage) {
            check(true, "#348(error-page): 加载失败页拒绝导出")
        } else {
            check(false, "#348(error-page): 加载失败页不应导出")
        }
    } catch {
        check(false, "#348(empty-pages): 异常 \(error)")
    }

    // 3) #368 旧历史日志重复序号：同号行身份唯一、补齐超页长（含 >100 条）、同号内容篡改拦截
    do {
        // 3a. 备份与当前文件存在同序号 1...5，逐页遍历并核对每条身份
        let dupDir = root.appendingPathComponent("dup-seq", isDirectory: true)
        try FileManager.default.createDirectory(at: dupDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let backupURL = dupDir.appendingPathComponent(AIAuditLog.rotatedFileName)
        let currentURL = dupDir.appendingPathComponent(AIAuditLog.fileName)
        try appendRawLines((1...5).map { i in
            makeAuditLine(seq: Int64(i), time: 1_700_000_000 + Double(i), action: "backup.\(i)", params: ["src": "backup"])
        }, to: backupURL)
        try appendRawLines((1...5).map { i in
            makeAuditLine(seq: Int64(i), time: 1_700_000_100 + Double(i), action: "current.\(i)", params: ["src": "current"])
        }, to: currentURL)

        let dupModel = makeTestAIModel(dir: dupDir)
        dupModel.loadAIAuditPage(before: nil, limit: 3)
        // limit=3 命中的第 3 条是 seq=4(current)，后端按 #368 补齐同号 seq=4(backup)，返回 4 条
        check(dupModel.aiAuditPage.records.count == 4, "#348(dup-expand): 同号补齐返回 4 条超出 limit=3")
        check(Set(dupModel.aiAuditPage.records.map(\.id)).count == 4,
              "#348(dup-id): 重复序号行拥有唯一 RowID（seq + occurrence）")
        check(dupModel.aiAuditPage.records.map(\.action) == ["current.5", "backup.5", "current.4", "backup.4"],
              "#348(dup-order): 同号按写入先后倒序展示")

        // 展示后追加新序号 6，导出仍锚定这 4 条且 limit 合法（firstTailIndex+1 == 3）
        let writer = try AIAuditLog(directory: dupDir)
        _ = writer.append(session: "s-new", action: "after.dup", parameters: [:], decision: .event)
        verifyExportMatchesDisplayed(dupModel, label: "dup-p1-expanded", expectedBefore: 6, checkBefore: true, expectedLimit: 3)

        // 篡改其中一条同序号记录的 action（数量和 seq 列表完全不变，但行身份已变）必须拦截
        let displayedSnapshot = dupModel.aiAuditPage
        let tampered = try String(contentsOf: backupURL, encoding: .utf8)
            .replacingOccurrences(of: "\"backup.4\"", with: "\"tampered.4\"")
        try Data(tampered.utf8).write(to: backupURL, options: .atomic)
        if case .failure = dupModel.exportDisplayedAIAuditPage(displayedSnapshot) {
            check(true, "#348(dup-tamper): 同序号记录内容被篡改时阻止导出")
        } else {
            check(false, "#348(dup-tamper): 同序号记录内容变化时不应放行导出")
        }

        // 3b. 单页因末段重号补齐超过 100 条（105 条）：锚定 limit 仍须合法（<=100）且完整导出 105 条
        let over100Dir = root.appendingPathComponent("dup-over-100", isDirectory: true)
        try FileManager.default.createDirectory(at: over100Dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var overLines: [String] = []
        for idx in 1...6 {
            overLines.append(makeAuditLine(seq: 1, time: 1_700_000_000 + Double(idx), action: "dup1.\(idx)", params: ["copy": .int(Int64(idx))]))
        }
        for seq in 2...100 {
            overLines.append(makeAuditLine(seq: Int64(seq), time: 1_700_000_100 + Double(seq), action: "seq.\(seq)"))
        }
        try appendRawLines(overLines, to: over100Dir.appendingPathComponent(AIAuditLog.fileName))
        let over100Model = makeTestAIModel(dir: over100Dir)
        over100Model.loadAIAuditPage(before: nil, limit: 100)
        check(over100Model.aiAuditPage.records.count == 105, "#348(over100): 同号补齐展示 105 条")
        check(Set(over100Model.aiAuditPage.records.map(\.id)).count == 105, "#348(over100): 105 条记录 RowID 全部唯一")
        let over100Log = try AIAuditLog(directory: over100Dir)
        _ = over100Log.append(session: "s", action: "seq.101", parameters: [:], decision: .event)
        verifyExportMatchesDisplayed(over100Model, label: "dup-over-100", expectedBefore: 101, checkBefore: true, expectedLimit: 100)

        // 3c. 120 条全部同为 seq=1：limit 锚定为 1（<=100），完整导出 120 条
        let allSameDir = root.appendingPathComponent("dup-all-same", isDirectory: true)
        try FileManager.default.createDirectory(at: allSameDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let sameLines = (1...120).map { idx in
            makeAuditLine(seq: 1, time: 1_700_000_000 + Double(idx), action: "same.\(idx)", params: ["k": .int(Int64(idx))])
        }
        try appendRawLines(sameLines, to: allSameDir.appendingPathComponent(AIAuditLog.fileName))
        let allSameModel = makeTestAIModel(dir: allSameDir)
        allSameModel.loadAIAuditPage(before: nil, limit: 100)
        check(allSameModel.aiAuditPage.records.count == 120, "#348(all-same): 全部同号展示 120 条")
        verifyExportMatchesDisplayed(allSameModel, label: "dup-all-120", expectedBefore: 2, checkBefore: true, expectedLimit: 1)
    } catch {
        check(false, "#348(dup-seq): 异常 \(error)")
    }

    // 4) 游标上限与序号边界：Int64.max - 1、Int64.max、seq == 0、负 seq、超范围页与畸形 JSONL
    do {
        let maxDir = root.appendingPathComponent("seq-bounds", isDirectory: true)
        try FileManager.default.createDirectory(at: maxDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fileURL = maxDir.appendingPathComponent(AIAuditLog.fileName)
        try appendRawLines([
            makeAuditLine(seq: Int64.max - 2, time: 1_700_001_000, action: "near.max.1"),
            makeAuditLine(seq: Int64.max - 1, time: 1_700_001_001, action: "near.max.2"),
        ], to: fileURL)
        let boundModel = makeTestAIModel(dir: maxDir)
        boundModel.loadAIAuditPage(before: nil, limit: 20)
        // 新增 Int64.max 后，原展示页（顶条 Int64.max - 1）应以 before = Int64.max 精确导出、不溢出
        try appendRawLines([makeAuditLine(seq: Int64.max, time: 1_700_001_002, action: "at.max")], to: fileURL)
        verifyExportMatchesDisplayed(boundModel, label: "near-int64-max", expectedBefore: Int64.max, checkBefore: true, expectedLimit: 2)

        // 刷新后顶条为 Int64.max：before 必须使用 nil 而不溢出，且完整导出含 Int64.max 的页面
        boundModel.loadAIAuditPage(before: nil, limit: 20)
        check(boundModel.aiAuditPage.records.first?.seq == Int64.max, "#348(int64-max): 刷新后顶条为 Int64.max")
        verifyExportMatchesDisplayed(boundModel, label: "at-int64-max", expectedBefore: nil, checkBefore: true, expectedLimit: 3)

        // seq == 0 与负 seq 边界：游标下限钳到最小合法正值 1
        let zeroDir = root.appendingPathComponent("seq-nonpositive", isDirectory: true)
        try FileManager.default.createDirectory(at: zeroDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let zeroFile = zeroDir.appendingPathComponent(AIAuditLog.fileName)
        try appendRawLines([
            makeAuditLine(seq: -5, time: 1_700_002_000, action: "neg.seq"),
            makeAuditLine(seq: 0, time: 1_700_002_001, action: "zero.seq"),
        ], to: zeroFile)
        let zeroModel = makeTestAIModel(dir: zeroDir)
        zeroModel.loadAIAuditPage(before: nil, limit: 20)
        try appendRawLines([makeAuditLine(seq: 1, time: 1_700_002_002, action: "pos.seq")], to: zeroFile)
        verifyExportMatchesDisplayed(zeroModel, label: "zero-and-neg-seq", expectedBefore: 1, checkBefore: true, expectedLimit: 2)

        // 纯负 seq（无 0）：before 仍取最小合法正值 1，导出成功；若期间写入 seq=0 则被一致性核验拦截
        let negOnlyDir = root.appendingPathComponent("seq-neg-only", isDirectory: true)
        try FileManager.default.createDirectory(at: negOnlyDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let negFile = negOnlyDir.appendingPathComponent(AIAuditLog.fileName)
        try appendRawLines([makeAuditLine(seq: -5, time: 1_700_002_100, action: "only.neg")], to: negFile)
        let negModel = makeTestAIModel(dir: negOnlyDir)
        negModel.loadAIAuditPage(before: nil, limit: 20)
        verifyExportMatchesDisplayed(negModel, label: "neg-only-seq", expectedBefore: 1, checkBefore: true, expectedLimit: 1)
        try appendRawLines([makeAuditLine(seq: 0, time: 1_700_002_101, action: "intruding.zero")], to: negFile)
        if case .failure = negModel.exportDisplayedAIAuditPage() {
            check(true, "#348(neg-intrude): 负序号页期间插入 seq=0 时阻止错误导出")
        } else {
            check(false, "#348(neg-intrude): 负序号页期间插入 seq=0 不应放行导出")
        }

        // 合成异常页：顺序错乱、超过 100 个不同序号、空行/坏 JSONL
        let unsorted = AIAuditPageResult(
            records: [
                AIAuditEntry(seq: 1, time: Date(timeIntervalSince1970: 1), session: "s", action: "a", paramsText: "", decision: .allowed),
                AIAuditEntry(seq: 2, time: Date(timeIntervalSince1970: 2), session: "s", action: "b", paramsText: "", decision: .allowed),
            ],
            nextBefore: nil, hasAuditLog: true, errorMessage: nil
        )
        if case .failure = AIAuditPageExport.plan(for: unsorted) {
            check(true, "#348(unsorted): 顺序异常的展示页拒绝规划导出")
        } else {
            check(false, "#348(unsorted): 顺序异常的展示页不应规划成功")
        }

        let tooManyDistinct = AIAuditPageResult(
            records: (1...101).reversed().map { i in
                AIAuditEntry(seq: Int64(i), time: Date(timeIntervalSince1970: Double(i)), session: "s", action: "a\(i)", paramsText: "", decision: .allowed)
            },
            nextBefore: nil, hasAuditLog: true, errorMessage: nil
        )
        if case .failure = AIAuditPageExport.plan(for: tooManyDistinct) {
            check(true, "#348(over-distinct-limit): 超过 100 个不同序号的非法页拒绝导出")
        } else {
            check(false, "#348(over-distinct-limit): 超过 100 个不同序号不应规划成功")
        }

        let validLine = makeAuditLine(seq: 1, time: 1_700_000_000, action: "ok")
        let singleEntry = AIAuditPageExport.parseExportedJSONL(validLine) ?? []
        check(singleEntry.count == 1, "#348(parse-valid): 单行合法 JSONL 解析成功")
        if case .failure = AIAuditPageExport.verify(jsonl: validLine + "\n" + validLine, matches: singleEntry) {
            check(true, "#348(verify-blank-line): 含空行的 JSONL 被拒绝")
        } else {
            check(false, "#348(verify-blank-line): 含空行的 JSONL 不应通过核验")
        }
        if case .failure = AIAuditPageExport.verify(jsonl: "{not-json}\n", matches: singleEntry) {
            check(true, "#348(verify-corrupt): 畸形 JSONL 被拒绝")
        } else {
            check(false, "#348(verify-corrupt): 畸形 JSONL 不应通过核验")
        }
    } catch {
        check(false, "#348(seq-bounds): 异常 \(error)")
    }

    // 5) 真实日志轮转：单次轮转保留在备份文件时仍可精确导出；二次轮转驱逐展示记录时明确报错并阻止导出
    do {
        let rotDir = root.appendingPathComponent("rotation", isDirectory: true)
        try FileManager.default.createDirectory(at: rotDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var opts = AIAuditLog.Options()
        opts.maximumFileBytes = 1536
        let rotLog = try AIAuditLog(directory: rotDir, options: opts)
        let pad = String(repeating: "x", count: 140)
        for i in 1...6 {
            _ = rotLog.append(session: "rot", action: "phase1.\(i)", parameters: ["pad": .string(pad)], decision: .allowed)
        }
        let rotModel = makeTestAIModel(dir: rotDir)
        rotModel.loadAIAuditPage(before: nil, limit: 20)
        check(rotModel.aiAuditPage.records.count == 6, "#348(rot): 初始加载 6 条记录")

        // 触发第 1 次轮转：原 6 条整体移入 ai-audit.1.jsonl，仍可读回并精确导出
        var rotatedOnce = false
        for i in 7...30 {
            _ = rotLog.append(session: "rot", action: "phase2.\(i)", parameters: ["pad": .string(pad)], decision: .allowed)
            if FileManager.default.fileExists(atPath: rotLog.rotatedFileURL.path) {
                rotatedOnce = true
                break
            }
        }
        check(rotatedOnce, "#348(rot-1): 已触发首次文件轮转")
        verifyExportMatchesDisplayed(rotModel, label: "after-first-rotation", expectedBefore: 7, checkBefore: true, expectedLimit: 6)

        // 继续写入直到再次轮转、将原 ai-audit.1.jsonl 驱逐：此时必须阻止导出并给出明确提示
        for i in 31...80 {
            _ = rotLog.append(session: "rot", action: "phase3.\(i)", parameters: ["pad": .string(pad)], decision: .allowed)
        }
        let previousMode = LanguageManager.shared.mode
        defer { LanguageManager.shared.setMode(previousMode) }

        LanguageManager.shared.setMode(.chinese)
        if case .failure(let zhErr) = rotModel.exportDisplayedAIAuditPage() {
            check(zhErr.message == "当前展示的审计日志已因轮转或并发写入发生变化，已阻止导出；请刷新后重试。",
                  "#348(rot-evict-zh): 轮转驱逐后中文阻断提示准确（实际：\(zhErr.message)）")
        } else {
            check(false, "#348(rot-evict-zh): 展示记录已被轮转驱逐时必须阻止导出")
        }

        LanguageManager.shared.setMode(.english)
        let englishTableLoaded = tr("AI 控制与权限") == "AI Control & Permissions"
        check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
              "#348(rot-evict-en): 指定 DSCORE_RESOURCE_BUNDLE 时必须加载真实英文资源")
        if case .failure(let enErr) = rotModel.exportDisplayedAIAuditPage() {
            if englishTableLoaded {
                check(enErr.message == "Displayed audit records changed due to log rotation or concurrent writes. Export was blocked; refresh and try again.",
                      "#348(rot-evict-en): 轮转驱逐后真实英文阻断提示准确（实际：\(enErr.message)）")
                check(!enErr.message.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }),
                      "#348(rot-evict-en): 英文阻断提示不含中文字符")
            } else {
                check(!enErr.message.isEmpty, "#348(rot-evict-en-fallback): 无英文包时阻断提示非空")
            }
        } else {
            check(false, "#348(rot-evict-en): 展示记录已被轮转驱逐时必须阻止导出")
        }
    } catch {
        check(false, "#348(rotation): 异常 \(error)")
    }
}

// MARK: 8g. #403 模式切换/状态变化拒绝使能原因双语回归（含真实英文资源与 #367 再确认保留）

@MainActor
func aiIssue403EnableDenialLocalizationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-403") else { check(false, "#403 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }

    LanguageManager.shared.setMode(.english)
    let englishTableLoaded = tr("AI 控制与权限") == "AI Control & Permissions"
    check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
          "#403: 指定 DSCORE_RESOURCE_BUNDLE 后必须加载真实英文资源表")

    func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3000...0x303F).contains($0.value) }
    }

    func ipcMode(_ mode: NIMode) -> String {
        switch mode {
        case .teleoperated: return "teleop"
        case .autonomous: return "autonomous"
        case .test: return "test"
        @unknown default: return "teleop"
        }
    }

    func expectedModeLabel(_ mode: NIMode, english: Bool) -> String {
        switch mode {
        case .teleoperated: return english ? "Teleoperated" : "遥控"
        case .autonomous: return english ? "Autonomous" : "自动"
        case .test: return english ? "Test" : "测试"
        @unknown default: return mode.displayName
        }
    }

    func stripLogTimestamp(_ line: String) -> String {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return line }
        let after = line.index(after: close)
        if after < line.endIndex && line[after] == " " {
            return String(line[line.index(after: after)...])
        }
        return String(line[after...])
    }

    func callWithoutDrainingMainActor(_ model: DSModel, _ ipc: AIIPCClient, method: String, params: AIJSON) -> Bool {
        if model.aiState.paused { _ = model.resumeAI() }
        let done = DispatchSemaphore(value: 0)
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ok = false
            func set(_ v: Bool) { lock.lock(); ok = v; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return ok }
        }
        let flag = FlagBox()
        DispatchQueue.global().async {
            if (try? ipc.call(method, params: params)) != nil { flag.set(true) }
            done.signal()
        }
        guard done.wait(timeout: .now() + 3.0) == .success else { return false }
        return flag.get()
    }

    let client = DSClient()
    let model = makeTestAIModel(dir: dir, client: client)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.protocolKind = .ni
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false
    if let err = applyPolicyAndStartAIListening(model, policy: simPolicy) {
        check(false, "#403: \(err)")
        return
    }
    defer { _ = model.cutOffAI() }

    var opts = AIIPCClient.Options()
    opts.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
    let ipc = AIIPCClient(
        endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
        options: opts
    )
    do {
        try ipc.connect()
    } catch {
        check(false, "#403: IPC 连接失败 \(error)")
        return
    }
    defer { ipc.close() }

    let pairs: [(NIMode, NIMode)] = [
        (.teleoperated, .autonomous),
        (.autonomous, .teleoperated),
        (.teleoperated, .test),
        (.test, .autonomous),
        (.autonomous, .test),
        (.test, .teleoperated),
    ]

    for lang in [LanguageMode.chinese, LanguageMode.english] {
        LanguageManager.shared.setMode(lang)
        let isRealEnglish = (lang == .english && englishTableLoaded)
        let tag = lang == .chinese ? "zh" : (isRealEnglish ? "en" : "en-fallback")

        // 1) modeMismatch：6 组方向全部复现 #367 未同步使能拒绝，验证 dsEvents 最后一行双语和模式名本地化
        for (from, to) in pairs {
            model.setEnabled(false)
            model.setMode(from)
            check(callWithoutDrainingMainActor(model, ipc, method: "mode.set", params: ["mode": .string(ipcMode(to))]),
                  "#403(\(tag) \(from)->\(to)): IPC mode.set 成功")
            check(model.mode == from && !model.enabled && model.latestPublishedSnapshotMode == to,
                  "#403(\(tag) \(from)->\(to)): 点击前界面保持 \(from)，快照已切至 \(to)")

            model.setEnabled(true)
            check(!model.enabled && !model.latestPublishedSnapshotEnabled,
                  "#403(\(tag) \(from)->\(to)): 首次使能继续被拒绝（保留 #367）")
            check(model.mode == to && model.latestPublishedSnapshotMode == to,
                  "#403(\(tag) \(from)->\(to)): 拒绝后同步至实际模式 \(to)")

            let lastEvent = stripLogTimestamp(model.dsEvents.last?.text ?? "")
            let expected: String
            if isRealEnglish {
                expected = "Enable denied: Control mode switched to \(expectedModeLabel(to, english: true)). Confirm and enable again."
                check(!containsCJK(lastEvent), "#403(\(tag) \(from)->\(to)): 英文界面拒绝原因不得含中文（实际：\(lastEvent)）")
            } else {
                expected = "拒绝使能：控制模式已切换为\(expectedModeLabel(to, english: false))，请确认后重新使能。"
            }
            check(lastEvent == expected,
                  "#403(\(tag) \(from)->\(to)): dsEvents 最后一行匹配预期（期望：\(expected)；实际：\(lastEvent)）")

            // 状态同步后由操作员重新确认才能使能（保留 #367）
            model.setEnabled(true)
            check(model.enabled && model.latestPublishedSnapshotEnabled && model.mode == to,
                  "#403(\(tag) \(from)->\(to)): 同步后重新确认允许使能")
            model.setEnabled(false)
            _ = pumpMainRunLoop(model, timeout: 0.03, until: { false })
        }

        // 2) safetyStopped：控制环安全停机事件已进入宿主但主线程尚未处理时点击使能
        model.commState = .connected(host: "127.0.0.1")
        model.watchdogHealthy = true
        model.robotStatus.estop = false
        model.robotTrace.hasRobotCode = true
        if model.estopEngaged { model.resetEstop() }
        model.setEnabled(false)
        client.eventHandler(.commState(.searching))
        model.setEnabled(true)
        check(!model.enabled && !model.latestPublishedSnapshotEnabled,
              "#403(\(tag) safetyStopped): 安全事件在途时拒绝使能")
        let safetyEvent = stripLogTimestamp(model.dsEvents.last?.text ?? "")
        let expectedSafety = isRealEnglish
            ? "Enable denied: Safety state changed. Confirm and try again."
            : "拒绝使能：安全状态已变化，请重新确认。"
        check(safetyEvent == expectedSafety,
              "#403(\(tag) safetyStopped): safetyStopped 文案准确（期望：\(expectedSafety)；实际：\(safetyEvent)）")
        if isRealEnglish {
            check(!containsCJK(safetyEvent), "#403(\(tag) safetyStopped): 英文提示不含中文")
        }
        _ = pumpMainRunLoop(model, timeout: 0.05, until: { false })
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true

        // 3) controlOccupied（非 AI 活跃分支）文案核验
        let occupiedText = AIControlStrings.operatorEnableDenialText(.controlOccupied, mode: .autonomous)
        let expectedOccupied = isRealEnglish
            ? "Enable denied: Control state is changing. Confirm and try again."
            : "拒绝使能：控制状态正在变化，请重新确认。"
        check(occupiedText == expectedOccupied,
              "#403(\(tag) controlOccupied): controlOccupied 文案准确（期望：\(expectedOccupied)；实际：\(occupiedText)）")
        if isRealEnglish {
            check(!containsCJK(occupiedText), "#403(\(tag) controlOccupied): 英文提示不含中文")
        }
    }
}

// MARK: 8g. #397 空闲撤权倒计时真实宿主契约、自定义落点、旧快照兼容与 0.25s 刷新次数回归

@MainActor
private func ai397AXAttribute(_ element: AnyObject, _ getter: String) -> Any? {
    let selector = NSSelectorFromString(getter)
    guard element.responds(to: selector) else { return nil }
    return element.perform(selector)?.takeUnretainedValue()
}

@MainActor
private func collectAccessibilityTexts(from root: Any) -> [String] {
    var out: [String] = []
    var visited = Set<ObjectIdentifier>()
    func visit(_ node: Any, depth: Int) {
        guard depth < 32 else { return }
        let obj = node as AnyObject
        let oid = ObjectIdentifier(obj)
        if visited.contains(oid) { return }
        visited.insert(oid)
        for getter in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
            if let text = ai397AXAttribute(obj, getter) as? String, !text.isEmpty {
                out.append(text)
            }
        }
        if let children = ai397AXAttribute(obj, "accessibilityChildren") as? [Any] {
            for child in children { visit(child, depth: depth + 1) }
        }
        if let view = node as? NSView {
            for sub in view.subviews { visit(sub, depth: depth + 1) }
        }
    }
    visit(root, depth: 0)
    return out
}

@MainActor
private func inspectAIControlViewTexts(model: DSModel, language: LanguageMode, scheme: ColorScheme, size: CGSize) -> [String] {
    let previous = LanguageManager.shared.mode
    LanguageManager.shared.setMode(language)
    defer { LanguageManager.shared.setMode(previous) }
    NSApplication.shared.finishLaunching()
    NSApplication.shared.setActivationPolicy(.accessory)
    let axSelector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    if NSApp.responds(to: axSelector) {
        _ = NSApp.perform(axSelector, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }
    model.beatHeartbeatForAITest()
    let view = AIControlView(model: model, openPermissions: {}, skipInitialAuditReload: true)
        .environment(\.colorScheme, scheme)
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    model.beatHeartbeatForAITest()
    window.contentView = hosting
    model.beatHeartbeatForAITest()
    window.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    model.beatHeartbeatForAITest()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    model.beatHeartbeatForAITest()
    hosting.layoutSubtreeIfNeeded()
    let texts = collectAccessibilityTexts(from: hosting)
    model.beatHeartbeatForAITest()
    window.contentView = nil
    window.close()
    model.beatHeartbeatForAITest()
    return texts
}

@MainActor
func aiIssue397IdleCountdownUITests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    // 1) 真实 AILeaseGuard（含自定义 idleRevokeTarget = .off）与旧快照多余数值的解码契约核对
    do {
        func wrapLease(_ leaseJSON: AIJSON, policy: AIPolicy) -> AIControlSnapshot {
            let root: AIJSON = [
                "policy": policy.json,
                "lease": leaseJSON,
                "paused": .bool(false),
                "sessions": .array([]),
                "listening": .bool(policy.level != .off),
                "owner": .null,
                "lastCommand": .null,
                "lastStop": .null,
                "pending": .array([]),
                "target": .string("127.0.0.1"),
                "safety": [
                    "enabled": .bool(false),
                    "connected": .bool(true),
                    "mode": .int(0),
                    "lease": .null,
                    "lastEnd": .null,
                    "virtualInput": ["neutral": .bool(true), "activeSlots": .array([])],
                    "globalStopReady": .bool(true),
                    "estop": .bool(false),
                    "remoteEstop": .bool(false),
                    "watchdogHealthy": .bool(true),
                    "monitored": .bool(true),
                    "loopback": .bool(true),
                    "paused": .bool(false),
                ],
                "virtualInput": ["neutral": .bool(true), "activeSlots": .array([])],
                "inputHistory": .array([]),
                "ntWrites": .array([]),
                "arbitration": .string("neutral"),
            ]
            return AIControlSnapshot.decode(root)
        }

        // 1a) 自定义 idleRevokeTarget = .off：Read-Only 档存在真实倒计时，不得被写死的 configuredLevel > .readOnly 误隐藏
        var offTiming = AILeaseGuard.Timing()
        offTiming.idleRevokeTarget = .off
        var shortRO = AIPolicy.headlessReadOnly
        shortRO.guardrails.idleRevokeSeconds = 2
        let customClock = AIManualClock()
        let customGuard = AILeaseGuard(policy: shortRO, clock: customClock, timing: offTiming)
        let armedRO = wrapLease(customGuard.summary().json, policy: shortRO)
        check(armedRO.configuredLevel == .readOnly && armedRO.effectiveLevel == .readOnly && !armedRO.idleDowngraded,
              "#397 自定义落点 Off：Read-Only 解码档位正确")
        check(armedRO.idleSecondsRemaining == 2.0 && armedRO.activeIdleSecondsRemaining == 2.0 && armedRO.hasActiveCountdown,
              "#397 自定义落点 Off：Read-Only 真实空闲倒计时必须保留并计入 hasActiveCountdown")
        customClock.advance(by: 2.0)
        customGuard.pollDue()
        let downgradedRO = wrapLease(customGuard.summary().json, policy: shortRO)
        check(downgradedRO.idleDowngraded && downgradedRO.effectiveLevel == .off
              && downgradedRO.idleSecondsRemaining == nil && downgradedRO.activeIdleSecondsRemaining == nil
              && !downgradedRO.hasActiveCountdown,
              "#397 自定义落点 Off：降级到 Off 后倒计时清零且 hasActiveCountdown=false")

        // 1b) 旧快照带多余 idleSecondsRemaining 的兼容兜底（Off / 已闲置降级 / 持有租约 / 熔断 0.0）
        let legacyOffLease: AIJSON = [
            "configuredLevel": .string("off"),
            "effectiveLevel": .string("off"),
            "idleDowngraded": .bool(false),
            "breakerRejectionsInWindow": .int(0),
            "idleSecondsRemaining": .double(600),
        ]
        let legacyOff = wrapLease(legacyOffLease, policy: .default)
        check(legacyOff.activeIdleSecondsRemaining == nil && !legacyOff.hasActiveCountdown,
              "#397 旧快照兼容：Off 带多余 600s 时不展示也不触发倒计时刷新")

        let legacyDowngradedLease: AIJSON = [
            "configuredLevel": .string("simOnly"),
            "effectiveLevel": .string("readOnly"),
            "idleDowngraded": .bool(true),
            "breakerRejectionsInWindow": .int(0),
            "idleSecondsRemaining": .double(0),
        ]
        let legacyDowngraded = wrapLease(legacyDowngradedLease, policy: .preset(.simOnly))
        check(legacyDowngraded.activeIdleSecondsRemaining == nil && !legacyDowngraded.hasActiveCountdown,
              "#397 旧快照兼容：已闲置降级带多余 0.0s 时不展示也不触发倒计时刷新")

        let legacyDowngradedOffLease: AIJSON = [
            "configuredLevel": .string("readOnly"),
            "effectiveLevel": .string("off"),
            "idleDowngraded": .bool(true),
            "breakerRejectionsInWindow": .int(0),
            "idleSecondsRemaining": .double(0),
        ]
        let legacyDowngradedOff = wrapLease(legacyDowngradedOffLease, policy: shortRO)
        check(legacyDowngradedOff.activeIdleSecondsRemaining == nil && !legacyDowngradedOff.hasActiveCountdown,
              "#397 旧快照兼容：自定义落点已降级到 Off 带 0.0s 时不展示也不触发刷新")

        let legacyLeasedWithIdle: AIJSON = [
            "configuredLevel": .string("simOnly"),
            "effectiveLevel": .string("simOnly"),
            "idleDowngraded": .bool(false),
            "breakerRejectionsInWindow": .int(0),
            "activeLease": [
                "id": .int(1), "mode": .string("teleop"), "target": .string("127.0.0.1"),
                "startedAt": .double(0), "renewalDeadline": .double(1), "hardStopAt": .double(5), "requestedDuration": .double(5),
            ],
            "leaseSecondsRemaining": .double(0.8),
            "hardStopSecondsRemaining": .double(4.8),
            "idleSecondsRemaining": .double(600),
        ]
        let legacyLeased = wrapLease(legacyLeasedWithIdle, policy: .preset(.simOnly))
        check(legacyLeased.activeIdleSecondsRemaining == nil && legacyLeased.hasActiveCountdown,
              "#397 旧快照兼容：持有租约带多余空闲值时屏蔽空闲倒计时但保留租约倒计时")

        let zeroBreakerLease: AIJSON = [
            "configuredLevel": .string("readOnly"),
            "effectiveLevel": .string("readOnly"),
            "idleDowngraded": .bool(false),
            "breakerRejectionsInWindow": .int(0),
            "breakerCoolingSecondsRemaining": .double(0),
        ]
        let zeroBreaker = wrapLease(zeroBreakerLease, policy: .headlessReadOnly)
        check(zeroBreaker.activeBreakerCoolingSecondsRemaining == nil && !zeroBreaker.hasActiveCountdown,
              "#397 边界：熔断冷却为 0.0 时不再维持活动倒计时刷新")
    }

    // 2) 真实 DSModel + AIDesktopHost + AISimRobot 回环 + AIManualClock 全生命周期与周期刷新次数验证
    guard let dir = makeShortTempDir("msai-397") else { check(false, "#397 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let clock = AIManualClock()
    let robot = AISimRobot()
    do {
        try robot.start()
        defer { robot.stop() }
        guard let endpoint = robot.endpoint else { check(false, "#397 仿真端点"); return }
        let client = DSClient()
        client.updateConfig { c in
            c.controlPort = endpoint.controlPort
            c.responsePort = 0
            c.tcpPort = 0
        }
        let model = makeTestAIModel(dir: dir, client: client, clock: clock, ntPort: endpoint.ntPort)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        let heartbeatKeeper = AITestHeartbeatKeeper(model: model)
        model.startClientForAITest()
        defer {
            heartbeatKeeper.stop()
            model.stopClientForAITest()
        }
        guard pumpMainRunLoop(model, timeout: 3.0, until: { aiLoopbackSafetyReady(model) }) else {
            check(false, "#397 本机回环仿真就绪（\(aiDiagnosticDetail(model))）")
            return
        }

        func countPeriodicRefreshes(_ ticks: Int) -> Int {
            var count = 0
            for _ in 0..<ticks {
                if model.runAIPeriodicTick() { count += 1 }
            }
            return count
        }

        // 2a) Off：无空闲倒计时、0 次周期刷新、真实视图显示无活跃使能租约
        check(model.aiState.configuredLevel == .off
              && model.aiState.idleSecondsRemaining == nil
              && model.aiState.activeIdleSecondsRemaining == nil
              && !model.aiState.hasActiveCountdown
              && !model.shouldPollAIStateOnTick,
              "#397 Off：无空闲倒计时且无需周期轮询")
        let offTicks = countPeriodicRefreshes(8)
        check(offTicks == 0, "#397 Off：8 拍周期定时器刷新次数为 0（实测 \(offTicks)）")
        let offTextsZh = inspectAIControlViewTexts(model: model, language: .chinese, scheme: .light, size: CGSize(width: 1040, height: 740))
        check(offTextsZh.contains(where: { $0.contains("当前无活跃使能租约") })
              && !offTextsZh.contains(where: { $0.contains("空闲自动撤权倒计时") }),
              "#397 Off 视图：显示无活跃使能租约且不显示空闲倒计时")

        // 2b) 默认 Read-Only：推进 2 小时仍无倒计时、0 次周期刷新；但事件推送（会话接入、拒绝触发熔断）仍即时更新
        let roStartErr = applyPolicyAndStartAIListening(model, policy: .headlessReadOnly)
        check(roStartErr == nil, "#397 默认 Read-Only 启动监听（\(roStartErr ?? "ok")）")
        clock.advance(by: 7_200)
        model.pollAndPublishSnapshot()
        let roTicks = countPeriodicRefreshes(8)
        check(model.aiState.configuredLevel == .readOnly && model.aiState.effectiveLevel == .readOnly
              && !model.aiState.idleDowngraded && model.aiState.idleSecondsRemaining == nil
              && model.aiState.activeIdleSecondsRemaining == nil && !model.aiState.hasActiveCountdown
              && roTicks == 0,
              "#397 默认 Read-Only：空闲 2 小时仍无倒计时、8 拍周期刷新为 0（实测 \(roTicks)）")
        let roTextsZh = inspectAIControlViewTexts(model: model, language: .chinese, scheme: .dark, size: CGSize(width: 1040, height: 740))
        check(roTextsZh.contains(where: { $0.contains("当前无活跃使能租约") })
              && !roTextsZh.contains(where: { $0.contains("空闲自动撤权倒计时") }),
              "#397 默认 Read-Only 视图：显示无活跃使能租约且不显示空闲倒计时")

        var ipcOptions = AIIPCClient.Options()
        ipcOptions.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(
            endpoint: AILocalEndpoint(address: dir.appendingPathComponent("ai-cli.sock").path),
            options: ipcOptions
        )
        try ipc.connect()
        defer { ipc.close() }
        check(pumpMainRunLoop(model, timeout: 1.5, until: { model.aiState.sessions.count == 1 }),
              "#397 默认 Read-Only 停轮询后 CLI 接入仍经事件推送实时同步")
        // 连续 6 次被拒触发熔断冷却（即使此前在 Read-Only 下 0 周期轮询，拒绝推送也能立即唤醒熔断冷却计时）
        for _ in 0..<6 {
            _ = try? callIPC(ipc, model: model, method: "nt.set", params: ["topic": "/Forbidden/x", "type": "double", "value": 1])
        }
        check(pumpMainRunLoop(model, timeout: 1.5, until: { (model.aiState.activeBreakerCoolingSecondsRemaining ?? 0) > 0 }),
              "#397 熔断冷却经拒绝事件推送唤醒并开启倒计时")
        check(model.aiState.hasActiveCountdown && model.shouldPollAIStateOnTick, "#397 熔断冷却期间周期刷新激活")
        clock.advance(by: 1.0)
        let breakerTicks = countPeriodicRefreshes(4)
        check(breakerTicks == 4 && (model.aiState.activeBreakerCoolingSecondsRemaining ?? 0) == 29.0,
              "#397 熔断冷却 4 拍全部刷新并递减到 29.0s（ticks=\(breakerTicks), rem=\(String(describing: model.aiState.activeBreakerCoolingSecondsRemaining))）")
        clock.advance(by: 30.0)
        _ = model.runAIPeriodicTick()
        check(model.aiState.activeBreakerCoolingSecondsRemaining == nil && !model.aiState.hasActiveCountdown
              && countPeriodicRefreshes(8) == 0,
              "#397 熔断冷却结束后恢复 0 周期刷新")

        // 2c) 高权限空闲（Sim-Only，idleRevokeSeconds=2s）：有效空闲倒计时显示并正常刷新递减
        var simPolicy = AIPolicy.preset(.simOnly)
        simPolicy.guardrails.requirePerEnableApproval = false
        simPolicy.guardrails.leaseIntervalSeconds = 1.0
        simPolicy.guardrails.idleRevokeSeconds = 2.0
        check(model.applyAIPolicy(simPolicy), "#397 切到 Sim-Only")
        check(model.aiState.activeIdleSecondsRemaining == 2.0 && model.aiState.hasActiveCountdown && model.shouldPollAIStateOnTick,
              "#397 Sim-Only 高权限空闲启用 2.0s 空闲撤权倒计时")
        clock.advance(by: 0.5)
        let simIdleTicks = countPeriodicRefreshes(4)
        check(simIdleTicks == 4 && model.aiState.activeIdleSecondsRemaining == 1.5,
              "#397 Sim-Only 空闲 4 拍均刷新且倒计时推进到 1.5s（ticks=\(simIdleTicks)）")
        let simIdleTextsZh = inspectAIControlViewTexts(model: model, language: .chinese, scheme: .light, size: CGSize(width: 1040, height: 740))
        check(simIdleTextsZh.contains(where: { $0.contains("空闲自动撤权倒计时") })
              && !simIdleTextsZh.contains(where: { $0.contains("当前无活跃使能租约") }),
              "#397 Sim-Only 空闲视图：显示真实空闲自动撤权倒计时")

        // 2d) 持有租约：续约与硬停倒计时正常刷新，不显示空闲倒计时；释放后回到空闲倒计时
        _ = try callIPC(ipc, model: model, method: "enable", params: ["duration": 5])
        check(pumpMainRunLoop(model, timeout: 1.5, until: { model.enabled && model.aiState.activeLease != nil }),
              "#397 持有租约使能成功")
        check(model.aiState.activeIdleSecondsRemaining == nil && model.aiState.hasActiveCountdown && model.shouldPollAIStateOnTick,
              "#397 持有租约时空闲倒计时不出现、租约倒计时激活")
        clock.advance(by: 0.4)
        let leaseTicks = countPeriodicRefreshes(4)
        check(leaseTicks == 4 && (model.aiState.leaseSecondsRemaining ?? 0) == 0.6
              && (model.aiState.hardStopSecondsRemaining ?? 0) == 4.6,
              "#397 持有租约 4 拍均刷新，续约 0.6s / 硬停 4.6s（ticks=\(leaseTicks)）")
        if let leaseID = model.aiState.activeLease?.id {
            _ = try callIPC(ipc, model: model, method: "lease.renew", params: ["leaseId": .int(leaseID)])
            model.refreshAIState()
            check((model.aiState.leaseSecondsRemaining ?? 0) == 1.0, "#397 续约后心跳续约倒计时重置为 1.0s")
        }
        _ = try callIPC(ipc, model: model, method: "disable")
        check(pumpMainRunLoop(model, timeout: 1.5, until: { !model.enabled && model.aiState.activeLease == nil }),
              "#397 失能释放租约完成")
        check(model.aiState.activeIdleSecondsRemaining != nil && model.aiState.hasActiveCountdown,
              "#397 释放租约后回到 Sim-Only 空闲撤权倒计时")

        // 2e) 刚闲置降级：推进到 2.0s 触发降级 -> 倒计时消失、不停留 0.0 s、显示无活跃使能租约与降级横幅、0 周期刷新
        clock.advance(by: 2.0)
        // 这一拍由运行中的倒计时触发宿主推进完成降级
        check(model.runAIPeriodicTick(), "#397 闲置到点首拍完成宿主动静推进")
        check(model.aiState.configuredLevel == .simOnly && model.aiState.effectiveLevel == .readOnly
              && model.aiState.idleDowngraded && model.aiState.idleSecondsRemaining == nil
              && model.aiState.activeIdleSecondsRemaining == nil && !model.aiState.hasActiveCountdown
              && !model.shouldPollAIStateOnTick,
              "#397 刚闲置降级：无空闲倒计时且撤销周期刷新")
        let downgradedTicks = countPeriodicRefreshes(8)
        check(downgradedTicks == 0, "#397 刚闲置降级后 8 拍周期刷新次数必须为 0（实测 \(downgradedTicks)）")
        let downgradedTextsZh = inspectAIControlViewTexts(model: model, language: .chinese, scheme: .light, size: CGSize(width: 1040, height: 740))
        check(downgradedTextsZh.contains(where: { $0.contains("当前无活跃使能租约") })
              && downgradedTextsZh.contains(where: { $0.contains("长时间无指令已触发空闲自动撤权") })
              && !downgradedTextsZh.contains(where: { $0.contains("空闲自动撤权倒计时") })
              && !downgradedTextsZh.contains(where: { $0 == "0.0 s" }),
              "#397 已闲置降级视图：显示降级横幅与无活跃使能租约，不显示假倒计时或 0.0 s")

        // 2f) 断联与恢复：降级态断联再重连不恢复权限也不空转刷新
        model.handleClientEventForTest(.commState(.searching))
        check(!model.aiState.safety.connected && model.aiState.idleDowngraded && countPeriodicRefreshes(4) == 0,
              "#397 断联后同步更新未连接状态且保持 0 刷新")
        model.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
        model.handleClientEventForTest(.response(makeAIResponsePacket(hasRobotCode: true)!))
        check(model.aiState.safety.connected && model.aiState.idleDowngraded && countPeriodicRefreshes(4) == 0,
              "#397 断联恢复后仍维持降级与 0 刷新")

        // 2g) 重新授权：重新应用同一份 Sim-Only 策略 -> 清除降级、倒计时从 2.0s 重起、周期刷新恢复
        check(model.applyAIPolicy(simPolicy), "#397 重新授权应用 Sim-Only")
        check(!model.aiState.idleDowngraded && model.aiState.effectiveLevel == .simOnly
              && model.aiState.activeIdleSecondsRemaining == 2.0 && model.aiState.hasActiveCountdown
              && model.shouldPollAIStateOnTick,
              "#397 重新授权后恢复 2.0s 空闲倒计时并重启周期刷新")
        clock.advance(by: 0.5)
        let reauthTicks = countPeriodicRefreshes(4)
        check(reauthTicks == 4 && model.aiState.activeIdleSecondsRemaining == 1.5,
              "#397 重新授权后 4 拍正常推进到 1.5s（ticks=\(reauthTicks)）")

        // 2h) 审批到期计时器：Ask-Before-Act 待审批期间保持周期刷新，拒绝后仍受有效空闲倒计时驱动，切回 Read-Only 后立刻停刷新
        var askPolicy = AIPolicy.preset(.askBeforeAct)
        askPolicy.guardrails.idleRevokeSeconds = 10.0
        check(model.applyAIPolicy(askPolicy), "#397 切到 Ask-Before-Act")
        let pendingDone = AITestFlag()
        DispatchQueue.global().async {
            _ = try? ipc.call("enable", params: ["duration": 3])
            pendingDone.set()
        }
        check(pumpMainRunLoop(model, timeout: 2.0, until: { model.aiState.pendingApprovals.count == 1 }),
              "#397 Ask-Before-Act 产生待审批请求（\(aiRelaxationGuardDetail(model)), pendingDone=\(pendingDone.isSet), pendingCount=\(model.aiState.pendingApprovals.count)）")
        check(model.aiState.hasActiveCountdown && model.shouldPollAIStateOnTick, "#397 待审批激活周期刷新")
        clock.advance(by: 1.0)
        check(countPeriodicRefreshes(2) == 2 && (model.aiState.pendingApprovals.first?.secondsRemaining ?? 30) <= 29.0,
              "#397 待审批倒计时正常刷新递减")
        if let reqID = model.aiState.pendingApprovals.first?.id {
            check(model.decideAIApproval(id: reqID, approve: false), "#397 拒绝待审批请求")
        }
        let step2hSettled = pumpMainRunLoop(model, timeout: 2.5, until: {
            pendingDone.isSet && model.aiState.pendingApprovals.isEmpty && aiRelaxationGuardReady(model)
        })
        check(step2hSettled, "#397 2h 收尾就绪：拒绝审批已返回且放宽守卫就绪（\(aiRelaxationGuardDetail(model))）")

        // 2i) 快速切换状态（Sim-Only → Read-Only → Sim-Only → Off）：每步刷新门控精确
        check(model.applyAIPolicy(.headlessReadOnly) && !model.shouldPollAIStateOnTick && countPeriodicRefreshes(4) == 0,
              "#397 快速切到 Read-Only 立刻撤销刷新（\(aiRelaxationGuardDetail(model))）")
        let relaxReady = pumpMainRunLoop(model, timeout: 2.0, until: { aiRelaxationGuardReady(model) })
        let quickSimApplied = model.applyAIPolicy(simPolicy)
        let quickSimShouldPoll = model.shouldPollAIStateOnTick
        let quickSimTicks = countPeriodicRefreshes(2)
        check(relaxReady && quickSimApplied && quickSimShouldPoll && quickSimTicks == 2,
              "#397 快速切回 Sim-Only 立刻恢复刷新（applied=\(quickSimApplied), shouldPoll=\(quickSimShouldPoll), ticks=\(quickSimTicks), activeIdle=\(String(describing: model.aiState.activeIdleSecondsRemaining)), downgraded=\(model.aiState.idleDowngraded), relaxReady=\(relaxReady), step2hSettled=\(step2hSettled), \(aiRelaxationGuardDetail(model))）")
        check(model.cutOffAI() && !model.shouldPollAIStateOnTick && countPeriodicRefreshes(4) == 0,
              "#397 紧急切断回 Off 立刻撤销刷新")

        print("  #397 SwiftUI 周期刷新对照：Off=\(offTicks)/8, Read-Only=\(roTicks)/8, Sim-Only空闲=\(simIdleTicks)/4, 活跃租约=\(leaseTicks)/4, 熔断冷却=\(breakerTicks)/4, 刚降级=\(downgradedTicks)/8, 重新授权=\(reauthTicks)/4")
    } catch {
        check(false, "#397 SwiftUI 真实宿主回归异常：\(error)")
    }
}

/// #469：DSModel 显示遥测 robotStatus/robotTrace 有 100ms 发布节流，AI 上下文镜像不能用节流显示值
/// 覆盖宿主已同步的最新逐包状态。双向验证：新失能不被旧显示 true 拖住，新使能不被旧显示 false 掩盖。
@MainActor
func aiIssue469PolicyRelaxationMirrorTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    // A) 机器人已回传最新 enabled=false（宿主逐包已收），但 100ms 显示节流让 model.robotStatus.enabled 仍为 true：
    //    从 Read-Only 放宽到 Sim-Only 应按最新应答放行，不被节流显示镜像拖住。
    guard let dirA = makeShortTempDir("msai469a") else {
        check(false, "#469(A) 夹具目录")
        return
    }
    defer { try? FileManager.default.removeItem(at: dirA) }
    let modelA = makeTestAIModel(dir: dirA, clock: AIManualClock())
    modelA.aiLifecycleMonitorOverrideForTest = true
    modelA.manualIP = "127.0.0.1"
    modelA.protocolKind = .ni
    modelA.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    if let p0 = makeAIResponsePacket(enabled: false, hasRobotCode: true) {
        modelA.handleClientEventForTest(.response(p0))
    }
    check(!modelA.robotStatus.enabled && modelA.applyAIPolicy(.headlessReadOnly),
          "#469(A) 前置：Read-Only 就绪（\(aiRelaxationGuardDetail(modelA))）")

    // 令显示层 robotStatus.enabled=true 且刚发布过（节流窗口内 lastTelemetryPublishAt 新鲜），再送达更新的 enabled=false
    var staleEnabledStatus = modelA.robotStatus
    staleEnabledStatus.enabled = true
    modelA.robotStatus = staleEnabledStatus
    if let freshDisabled = makeAIResponsePacket(enabled: false, hasRobotCode: true) {
        modelA.handleClientEventForTest(.response(freshDisabled))
    }
    check(modelA.robotStatus.enabled && !modelA.aiRelaxationGuardSnapshot.robotEnabled
          && modelA.aiRelaxationGuardSnapshot.pendingClientEvents == 0,
          "#469(A) 夹具确认：节流窗口内 model.robotStatus.enabled 仍为旧 true，宿主逐包 robotEnabled 已为 false")

    let appliedA = modelA.applyAIPolicy(simPolicy)
    check(appliedA && modelA.aiState.configuredLevel == .simOnly && modelA.shouldPollAIStateOnTick
          && modelA.aiLastDenialReason == nil,
          "#469(A) 最新应答已失能时放宽不被节流旧镜像拒绝（applied=\(appliedA), \(aiRelaxationGuardDetail(modelA))）")

    // B) 反向安全门（「稳定前仍拒绝放宽策略」负向断言）：机器人最新应答 enabled=true 仍在节流暂存里，
    //    显示层 model.robotStatus.enabled 还是 false；放宽策略必须按最新 true 拒绝，绝不能被旧显示 false 放行。
    guard let dirB = makeShortTempDir("msai469b") else {
        check(false, "#469(B) 夹具目录")
        return
    }
    defer { try? FileManager.default.removeItem(at: dirB) }
    let modelB = makeTestAIModel(dir: dirB, clock: AIManualClock())
    modelB.aiLifecycleMonitorOverrideForTest = true
    modelB.manualIP = "127.0.0.1"
    modelB.protocolKind = .ni
    modelB.handleClientEventForTest(.commState(.connected(host: "127.0.0.1")))
    if let p0 = makeAIResponsePacket(enabled: false, hasRobotCode: true) {
        modelB.handleClientEventForTest(.response(p0))
    }
    check(!modelB.robotStatus.enabled && modelB.applyAIPolicy(.headlessReadOnly) && aiRelaxationGuardReady(modelB),
          "#469(B) 前置：Read-Only 且放宽守卫就绪（\(aiRelaxationGuardDetail(modelB))）")

    if let freshEnabled = makeAIResponsePacket(enabled: true, hasRobotCode: true) {
        modelB.handleClientEventForTest(.response(freshEnabled))
    }
    check(!modelB.robotStatus.enabled && modelB.aiRelaxationGuardSnapshot.robotEnabled
          && modelB.aiRelaxationGuardSnapshot.pendingClientEvents == 0,
          "#469(B) 夹具确认：节流窗口内 model.robotStatus.enabled 仍为旧 false，宿主逐包 robotEnabled 已为 true")

    let appliedB = modelB.applyAIPolicy(simPolicy)
    check(!appliedB && modelB.aiLastDenialReason == "policy_relaxation_requires_disabled"
          && modelB.aiState.configuredLevel == .readOnly && modelB.aiState.effectiveLevel == .readOnly
          && !modelB.shouldPollAIStateOnTick,
          "#469(B) 最新应答仍使能时拒绝放宽到 Sim-Only（applied=\(appliedB), \(aiRelaxationGuardDetail(modelB))）")
}

@MainActor
func aiIssue397IdleCountdownLocalizationTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-397-l10n") else { check(false, "#397 双语夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let hasRealEnglish = ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] != nil
    let previous = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previous) }

    let clock = AIManualClock()
    let model = makeTestAIModel(dir: dir, clock: clock)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true

    LanguageManager.shared.setMode(.english)
    if hasRealEnglish {
        check(tr("当前无活跃使能租约") == "No active enable lease"
              && tr("空闲自动撤权倒计时") == "Idle Auto-Revoke Countdown",
              "#397 双语：真实英文表已加载")
    }
    let expectedNoLease = hasRealEnglish ? "No active enable lease" : "当前无活跃使能租约"
    let expectedIdleTitle = hasRealEnglish ? "Idle Auto-Revoke Countdown" : "空闲自动撤权倒计时"
    let expectedDowngraded = hasRealEnglish ? "Idle auto-revoke downgraded access" : "长时间无指令已触发空闲自动撤权"

    // Off
    let offTexts = inspectAIControlViewTexts(model: model, language: .english, scheme: .light, size: CGSize(width: 1040, height: 740))
    check(offTexts.contains(where: { $0.contains(expectedNoLease) })
          && !offTexts.contains(where: { $0.contains(expectedIdleTitle) }),
          "#397 英文最小窗口 Off：显示无活跃租约、不显示空闲倒计时")

    // Default Read-Only
    check(model.applyAIPolicy(.headlessReadOnly), "#397 双语切到 Read-Only")
    let roTexts = inspectAIControlViewTexts(model: model, language: .english, scheme: .dark, size: CGSize(width: 1040, height: 740))
    check(roTexts.contains(where: { $0.contains(expectedNoLease) })
          && !roTexts.contains(where: { $0.contains(expectedIdleTitle) }),
          "#397 英文深色最小窗口 Read-Only：显示无活跃租约、不显示空闲倒计时")

    // High-permission Sim-Only idle
    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.idleRevokeSeconds = 2.0
    check(model.applyAIPolicy(simPolicy), "#397 双语切到 Sim-Only")
    let simTexts = inspectAIControlViewTexts(model: model, language: .english, scheme: .light, size: CGSize(width: 1040, height: 740))
    check(simTexts.contains(where: { $0.contains(expectedIdleTitle) })
          && !simTexts.contains(where: { $0.contains(expectedNoLease) }),
          "#397 英文 Sim-Only 空闲：显示真实空闲倒计时")

    // Idle-Downgraded
    clock.advance(by: 2.0)
    _ = model.runAIPeriodicTick()
    let dgTexts = inspectAIControlViewTexts(model: model, language: .english, scheme: .dark, size: CGSize(width: 1040, height: 740))
    check(dgTexts.contains(where: { $0.contains(expectedNoLease) })
          && dgTexts.contains(where: { $0.contains(expectedDowngraded) })
          && !dgTexts.contains(where: { $0.contains(expectedIdleTitle) })
          && !dgTexts.contains(where: { $0 == "0.0 s" }),
          "#397 英文深色最小窗口已闲置降级：显示降级横幅与无活跃租约，不显示假倒计时或 0.0 s")
}

// MARK: #454 错误提示条关闭按钮独立文案键（英文 Dismiss，不占用 Off 档位键）

@MainActor
private func ai454CollectBannerButtons(
    root: Any,
    errorText: String
) -> (texts: [String], bannerButton: String?, context: [String], allButtons: [String]) {
    struct NodeSummary {
        var nodeCount = 1
        var texts: Set<String> = []
        var buttons: [String] = []
        var summaryLabel = ""
    }
    var collectedTexts = Set<String>()
    var bestMatch: (size: Int, button: String?, context: [String])? = nil
    var allButtonLabels: [String] = []

    func firstNonEmpty(_ values: [Any?]) -> String {
        for v in values {
            if let s = v as? String, !s.isEmpty { return s }
        }
        return ""
    }

    func visit(_ node: Any, depth: Int, ancestors: Set<ObjectIdentifier>) -> NodeSummary {
        guard depth < 30 else { return NodeSummary() }
        let obj = node as AnyObject
        let oid = ObjectIdentifier(obj)
        if ancestors.contains(oid) { return NodeSummary() }
        var nextAncestors = ancestors
        nextAncestors.insert(oid)

        let role = (ai397AXAttribute(obj, "accessibilityRole") as? String) ?? ""
        let isButton = role == NSAccessibility.Role.button.rawValue
        let ownText = firstNonEmpty([
            ai397AXAttribute(obj, "accessibilityLabel"),
            ai397AXAttribute(obj, "accessibilityTitle"),
            ai397AXAttribute(obj, "accessibilityValue"),
        ])

        var summary = NodeSummary()
        summary.summaryLabel = ownText.isEmpty ? role : ownText
        if !ownText.isEmpty {
            summary.texts.insert(ownText)
            collectedTexts.insert(ownText)
        }

        let children = ai397AXAttribute(obj, "accessibilityChildren") as? [Any] ?? []
        var childSummaries: [NodeSummary] = []
        for child in children {
            let cs = visit(child, depth: depth + 1, ancestors: nextAncestors)
            childSummaries.append(cs)
            summary.nodeCount += cs.nodeCount
            summary.texts.formUnion(cs.texts)
            summary.buttons.append(contentsOf: cs.buttons)
        }

        if isButton {
            summary.buttons = ownText.isEmpty ? [] : [ownText]
            allButtonLabels.append(ownText)
        } else {
            for idx in childSummaries.indices {
                let cs = childSummaries[idx]
                guard cs.buttons.isEmpty, cs.texts.contains(where: { $0.contains(errorText) }) else { continue }
                var following: [String] = []
                var foundButton: String? = nil
                for nextIdx in childSummaries.indices where nextIdx > idx {
                    let ns = childSummaries[nextIdx]
                    if let firstBtn = ns.buttons.first, foundButton == nil {
                        foundButton = firstBtn
                    }
                    if following.count < 4 {
                        following.append(ns.summaryLabel)
                    }
                }
                if bestMatch == nil || summary.nodeCount < bestMatch!.size {
                    bestMatch = (summary.nodeCount, foundButton, [cs.summaryLabel] + following)
                }
                break
            }
        }
        return summary
    }

    _ = visit(root, depth: 0, ancestors: [])
    return (Array(collectedTexts).sorted(), bestMatch?.button, bestMatch?.context ?? [], allButtonLabels)
}

@MainActor
private func ai454InspectErrorBanner(
    model: DSModel,
    language: LanguageMode,
    scheme: ColorScheme,
    errorText: String
) -> (texts: [String], bannerButton: String?, context: [String], allButtons: [String]) {
    let previous = LanguageManager.shared.mode
    LanguageManager.shared.setMode(language)
    defer { LanguageManager.shared.setMode(previous) }
    NSApplication.shared.finishLaunching()
    NSApplication.shared.setActivationPolicy(.accessory)
    let axSelector = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    if NSApp.responds(to: axSelector) {
        _ = NSApp.perform(axSelector, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
    }
    model.beatHeartbeatForAITest()
    let view = AIControlView(model: model, openPermissions: {}, skipInitialAuditReload: true)
        .environment(\.colorScheme, scheme)
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(origin: .zero, size: CGSize(width: 1100, height: 900))
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: CGSize(width: 1100, height: 900)),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    model.beatHeartbeatForAITest()
    window.contentView = hosting
    model.beatHeartbeatForAITest()
    window.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    model.beatHeartbeatForAITest()
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    model.beatHeartbeatForAITest()
    hosting.layoutSubtreeIfNeeded()

    let result = ai454CollectBannerButtons(root: hosting, errorText: errorText)

    window.contentView = nil
    window.close()
    model.beatHeartbeatForAITest()
    return result
}

@MainActor
func aiIssue454ErrorBannerDismissLabelTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-454-l10n") else { check(false, "#454 夹具目录创建失败"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }

    LanguageManager.shared.setMode(.english)
    let englishTableLoaded = tr("AI 控制与权限") == "AI Control & Permissions"
    check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
          "#454: 指定 DSCORE_RESOURCE_BUNDLE 时必须加载真实英文表")
    if englishTableLoaded {
        check(tr("关闭") == "Off", "#454(英): AI 档位「关闭」译文保持 Off")
        check(tr("关闭提示") == "Dismiss", "#454(英): 独立关闭键译为 Dismiss（实际：\(tr("关闭提示"))）")
        check(tr("关闭提示") != tr("关闭"), "#454(英): 错误条关闭按钮译文与 Off 档位分离")
    }
    check(AIControlStrings.shortLevelName(.off) == "Off", "#454: shortLevelName(.off) 保持 Off")

    let brokenTap = TestStopTap(enabled: false)
    brokenTap.canEnable = false
    let model = makeTestAIModel(dir: dir, tap: brokenTap)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true
    check(model.runAICLIAction(.health) && model.aiCLIHealth != nil && model.aiLastError == nil,
          "#454: 预置 CLI 健康报告（实际 aiLastError=\(model.aiLastError ?? "nil")）")

    let expectedEnButton = englishTableLoaded ? "Dismiss" : "关闭提示"
    let cases: [(String, LanguageMode, ColorScheme, String)] = [
        ("en-light", .english, .light, expectedEnButton),
        ("en-dark", .english, .dark, expectedEnButton),
        ("zh-light", .chinese, .light, "关闭提示"),
    ]
    for (tag, lang, scheme, expectedButton) in cases {
        LanguageManager.shared.setMode(lang)
        model.clearAILastError()
        check(!model.applyAIPolicy(.preset(.simOnly)), "#454(\(tag)): 全局急停未就绪时切 Sim-Only 被拒绝并产生 aiLastError")
        guard let err = model.aiLastError, !err.isEmpty else {
            check(false, "#454(\(tag)): aiLastError 非空")
            continue
        }
        let result = ai454InspectErrorBanner(model: model, language: lang, scheme: scheme, errorText: err)
        check(model.aiLastError == err, "#454(\(tag)): SwiftUI 宿主 onAppear 后错误提示仍在（未被意外清除）")
        check(result.texts.contains(where: { $0.contains(err) }), "#454(\(tag)): 错误提示正文在可访问性树中可见")
        let diag = "context=\(result.context), bannerButton=\(result.bannerButton ?? "nil"), allButtons=\(result.allButtons)"
        check(result.bannerButton != nil, "#454(\(tag)): 定位到错误正文之后的关闭按钮（\(diag)）")
        if let btnLabel = result.bannerButton {
            check(btnLabel == expectedButton, "#454(\(tag)): 错误条按钮文案应为 \(expectedButton)，实际 \(btnLabel)")
            if lang == .english && englishTableLoaded {
                check(btnLabel != "Off", "#454(\(tag)): 英文错误条按钮不得显示 Off")
            }
        }
        model.clearAILastError()
        check(model.aiLastError == nil, "#454(\(tag)): clearAILastError 清除 aiLastError")
    }
}

// MARK: 9. CLI 安装、卸载、健康检查与 PATH 异常隔离（含 #276 降级语义）

@MainActor
private func aiCLIInstallAndHealthTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let fixture = makeShortTempDir("msai-cli") else { check(false, "AI CLI 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: fixture) }

    let fm = FileManager.default
    let home = fixture.appendingPathComponent("home", isDirectory: true)
    let cliBinary = home.appendingPathComponent("MatchSticksDriverStaionCLI")
    let binDir = home.appendingPathComponent(".local/bin", isDirectory: true)
    let link = binDir.appendingPathComponent("msds-ai-cli")
    let shadowDir = fixture.appendingPathComponent("shadow", isDirectory: true)
    let shadowBin = shadowDir.appendingPathComponent("msds-ai-cli")

    do {
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        // 1) 缺随包 CLI 二进制
        let missingCLI = AICLIPath(home: home, executable: cliBinary, searchPath: binDir.path)
        let missingModel = makeTestAIModel(dir: fixture, cli: missingCLI)
        check(!missingModel.runAICLIAction(.install), "缺少随包 CLI 时拒绝安装")
        check(missingModel.runAICLIAction(.health), "缺少随包 CLI 时健康检查仍可返回诊断")
        check(missingModel.aiCLIHealth?.healthy == false && missingModel.aiCLIHealth?.installed == false,
              "缺少随包 CLI 时健康状态为未就绪")

        // 2) 正常随包 CLI：安装 → 健康 → 卸载
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cliBinary)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cliBinary.path)

        let cliPath = AICLIPath(home: home, executable: cliBinary, searchPath: binDir.path)
        let model = makeTestAIModel(dir: fixture, cli: cliPath)
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.commState = .connected(host: "127.0.0.1")
        model.robotTrace.hasRobotCode = true
        let cliStartErr = applyPolicyAndStartAIListening(model, policy: .headlessReadOnly)
        check(cliStartErr == nil, "CLI 测试开启只读监听（\(cliStartErr ?? "ok")）")

        check(model.runAICLIAction(.install), "安装受控 CLI 软链接成功")
        check(model.aiCLIHealth?.installed == true && model.aiCLIHealth?.onPath == true
              && model.aiCLIHealth?.healthy == true && model.aiCLIHealth?.listening == true
              && model.aiCLIHealth?.tokenReady == true,
              "安装后健康检查同时汇报 CLI 就绪与 IPC 监听/凭据就绪")

        // 3) 同名遮蔽检测
        try fm.createDirectory(at: shadowDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: shadowBin)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shadowBin.path)
        let shadowedCLI = AICLIPath(home: home, executable: cliBinary, searchPath: shadowDir.path + ":" + binDir.path)
        let shadowedModel = makeTestAIModel(dir: fixture, cli: shadowedCLI)
        check(shadowedModel.runAICLIAction(.health), "遮蔽路径健康检查成功")
        check(shadowedModel.aiCLIHealth?.shadowed == true && shadowedModel.aiCLIHealth?.healthy == false,
              "健康检查识别优先 PATH 同名遮蔽")

        // 4) 卸载自己的链接
        check(model.runAICLIAction(.uninstall) && model.aiCLIHealth?.installed == false,
              "卸载仅移除受控软链接")

        // 5) 非受控普通文件 / 外来符号链接 / 宽权限目录：不覆盖，且 #276 健康检查保留全部诊断与独立 IPC 状态
        try Data("occupied".utf8).write(to: link)
        check(!model.runAICLIAction(.install) && fm.fileExists(atPath: link.path),
              "不覆盖用户普通文件")
        check(model.runAICLIAction(.health), "普通文件占位下只读健康检查仍返回诊断对象")
        check(model.aiCLIHealth?.pathIssueReason == "occupied_by_file"
              && model.aiCLIHealth?.binaryAvailable == true
              && model.aiCLIHealth?.onPath == true
              && model.aiCLIHealth?.listening == true
              && model.aiCLIHealth?.tokenReady == true
              && model.aiCLIHealth?.healthy == false,
              "#276 联调：普通文件占位汇报 occupied_by_file 并保留随包 CLI、PATH 与本机 IPC 诊断")
        try fm.removeItem(at: link)

        let foreignTarget = fixture.appendingPathComponent("foreign-bin")
        try Data("other".utf8).write(to: foreignTarget)
        try fm.createSymbolicLink(at: link, withDestinationURL: foreignTarget)
        check(!model.runAICLIAction(.uninstall) && fm.fileExists(atPath: link.path),
              "卸载不移除外来符号链接")
        check(model.runAICLIAction(.health)
              && model.aiCLIHealth?.pathIssueReason == "stale_or_foreign_symlink"
              && model.aiCLIHealth?.listening == true && model.aiCLIHealth?.tokenReady == true,
              "#276 联调：外来链接汇报 stale_or_foreign_symlink 并保留 IPC 诊断")
        try fm.removeItem(at: link)

        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: binDir.path)
        check(model.runAICLIAction(.health)
              && model.aiCLIHealth?.pathIssueReason == "insecure_directory_permissions"
              && model.aiCLIHealth?.listening == true && model.aiCLIHealth?.tokenReady == true,
              "#276 联调：组可写目录汇报 insecure_directory_permissions 并保留 IPC 诊断")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binDir.path)
        check(!AIControlStrings.cliPathIssueText("occupied_by_file").isEmpty
              && !AIControlStrings.cliPathIssueText("stale_or_foreign_symlink").isEmpty
              && !AIControlStrings.cliPathIssueText("insecure_directory_permissions").isEmpty,
              "#276 联调：全部路径异常码具备可读双语文案")

        // 尚未创建审计目录时首次打开无报错（平滑空状态）
        let freshAuditDir = fixture.appendingPathComponent("no-audit-yet", isDirectory: true)
        let emptyModel = makeTestAIModel(dir: freshAuditDir)
        emptyModel.loadAIAuditPage(before: nil, limit: 20)
        check(!emptyModel.aiAuditPage.hasAuditLog && emptyModel.aiAuditPage.records.isEmpty
              && emptyModel.aiAuditPage.errorMessage == nil,
              "未生成审计日志时展示平滑空状态而非错误")

        _ = model.cutOffAI()
    } catch {
        check(false, "AI CLI 路径测试异常：\(error)")
    }
}

// MARK: 10. 中英双语与浅色/深色/小窗口离屏渲染验证

@MainActor
private func aiBilingualAndOffscreenViewTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let dir = makeShortTempDir("msai-ui") else { check(false, "AI 界面夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: dir) }

    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }

    let model = makeTestAIModel(dir: dir)
    model.aiLifecycleMonitorOverrideForTest = true
    model.manualIP = "127.0.0.1"
    model.commState = .connected(host: "127.0.0.1")
    model.robotTrace.hasRobotCode = true
    _ = model.applyAIPolicy(.preset(.askBeforeAct))

    LanguageManager.shared.setMode(.chinese)
    check(AIControlStrings.levelTitle(.askBeforeAct).contains("Ask-Before-Act"), "中文档位名完整")
    check(model.aiBadge.detail == "Ask-Before-Act", "中文全局状态徽章显示档位")

    LanguageManager.shared.setMode(.english)
    check(!AIControlStrings.stopReasonText("physical input").isEmpty, "英文停机原因可读")
    check(!AIControlStrings.denialText(AIDenial(code: .blockedBySafetyGate, reason: "non_loopback_target")).isEmpty,
          "英文拒绝原因可读")

    // 真实 SwiftUI 离屏渲染：浅色 1100×720、深色 1100×720、小窗口 1040×740
    _ = NSApplication.shared
    let previousSkipChrome = ProcessInfo.processInfo.environment["MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY"]
    setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1)
    defer {
        if let previousSkipChrome {
            setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", previousSkipChrome, 1)
        } else {
            unsetenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY")
        }
    }
    let renders: [(String, CGSize, ColorScheme, LanguageMode)] = [
        ("light-standard-zh", CGSize(width: 1100, height: 720), .light, .chinese),
        ("dark-standard-zh", CGSize(width: 1100, height: 720), .dark, .chinese),
        ("light-small-en", CGSize(width: 1040, height: 740), .light, .english),
    ]
    for (label, size, scheme, lang) in renders {
        LanguageManager.shared.setMode(lang)
        let view = RootView(model: model, updates: UpdateCenter(), windowFlow: DriverStationWindowFlow(), initialPage: .ai)
            .environment(\.colorScheme, scheme)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        if let rep, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.scaleBy(x: 2, y: 2)
            hosting.displayIgnoringOpacity(hosting.bounds, in: ctx)
            NSGraphicsContext.restoreGraphicsState()
            let png = rep.representation(using: .png, properties: [:])
            check((png?.count ?? 0) > 4_000, "AI 页面离屏渲染 \(label) 生成有效图像")
        } else {
            check(false, "AI 页面离屏渲染 \(label) 位图初始化")
        }
        window.contentView = nil
        window.close()
    }
}

// MARK: - #321 真实 2x 离屏截图

private struct AISnapshotError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct AISnapshot {
    enum Group: CaseIterable { case off, active, approval }
    let name: String
    let group: Group
    let size: CGSize
    let scheme: ColorScheme
    let language: LanguageMode
    let page: RootView.Page
    let fullPage: Bool
    var file: String { "\(name)@2x.png" }

    init(_ name: String, _ group: Group, _ width: CGFloat, _ height: CGFloat,
         _ scheme: ColorScheme, _ language: LanguageMode, page: RootView.Page = .ai, fullPage: Bool = false) {
        self.name = name
        self.group = group
        size = CGSize(width: width, height: height)
        self.scheme = scheme
        self.language = language
        self.page = page
        self.fullPage = fullPage
    }

    static let expected: [AISnapshot] = [
        .init("ai-off-light-zh", .off, 1120, 820, .light, .chinese),
        .init("ai-off-dark-zh", .off, 1120, 820, .dark, .chinese),
        .init("ai-active-full-light-zh", .active, 920, 3350, .light, .chinese, fullPage: true),
        .init("ai-active-full-dark-zh", .active, 920, 3350, .dark, .chinese, fullPage: true),
        .init("ai-active-small-en", .active, 1040, 740, .light, .english),
        .init("drive-badge-active-light-zh", .active, 1100, 720, .light, .chinese, page: .operation),
        .init("ai-approval-light-zh", .approval, 1120, 960, .light, .chinese),
        .init("ai-approval-dark-en", .approval, 1040, 740, .dark, .english)
    ]

    func validate(_ data: Data) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw AISnapshotError("PNG 损坏或无法解码")
        }
        guard image.width == Int(size.width * 2), image.height == Int(size.height * 2) else {
            throw AISnapshotError("PNG 尺寸错误：\(image.width)×\(image.height)，预期 \(Int(size.width * 2))×\(Int(size.height * 2))")
        }
    }

    @MainActor
    func render(_ model: DSModel) throws -> NSBitmapImageRep {
        LanguageManager.shared.setMode(language)
        if language == .english && (tr("AI 控制与权限") != "AI Control & Permissions"
            || tr("人工审批队列") != "Human Approval Queue") {
            throw AISnapshotError("DSCore 英文资源未加载")
        }
        let content = fullPage
            ? AnyView(AIControlView(model: model, openPermissions: {}).background(DSTheme.canvas))
            : AnyView(RootView(model: model, updates: UpdateCenter(), windowFlow: DriverStationWindowFlow(), initialPage: page))
        let hosting = NSHostingView(rootView: content.environment(\.colorScheme, scheme))
        hosting.sizingOptions = []
        let rect = NSRect(origin: NSPoint(x: -20000, y: -20000), size: size)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        model.beatHeartbeatForAITest()
        window.contentView = hosting
        model.beatHeartbeatForAITest()
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        model.beatHeartbeatForAITest()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
        if group == .approval {
            func findScrollView(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.contentSize.width > size.width / 2 { return scroll }
                for child in view.subviews {
                    if let scroll = findScrollView(child) { return scroll }
                }
                return nil
            }
            guard let scroll = findScrollView(hosting), let document = scroll.documentView else {
                throw AISnapshotError("未找到审批队列滚动区域")
            }
            // 两种视口均保留全局徽章，让审批卡及批准、拒绝和切断按钮完整落在滚动区内。
            document.scroll(NSPoint(x: 0, y: 460))
            hosting.layoutSubtreeIfNeeded()
        }
        guard !window.isVisible, hosting.bounds.size == size else {
            throw AISnapshotError("窗口未保持离屏或布局尺寸不符：\(hosting.bounds)")
        }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            throw AISnapshotError("创建位图失败")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.cgContext.scaleBy(x: 2, y: 2)
        // 大图整张绘制会阻塞主线程超过看门狗预算。按条带绘制同一帧，只有主线程取得进展才更新心跳。
        for y in stride(from: CGFloat.zero, to: size.height, by: 100) {
            model.beatHeartbeatForAITest()
            let strip = NSRect(x: 0, y: y, width: size.width, height: min(100, size.height - y))
            ctx.cgContext.saveGState()
            if hosting.isFlipped {
                ctx.cgContext.translateBy(x: 0, y: size.height - strip.maxY - strip.minY)
            }
            ctx.cgContext.clip(to: strip)
            hosting.displayIgnoringOpacity(strip, in: ctx)
            ctx.cgContext.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

struct AISnapshotResult {
    var written = 0
    var failed: [String] = []
    static let requiredCount = 8
    var complete: Bool { written == Self.requiredCount && failed.isEmpty }
}

// 只认本轮排他写出的字节。最后统一从磁盘回读，避免计数掩盖丢图、旧图或文件被替换。
private struct AISnapshotOutput {
    let directory: URL
    private var generated: [String: Data] = [:]

    init(_ directory: URL) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = try fm.contentsOfDirectory(atPath: directory.path)
        guard existing.isEmpty else { throw AISnapshotError("输出目录非空，请使用新目录；已保留原文件") }
    }

    mutating func write(_ png: Data, for scene: AISnapshot) throws {
        try png.write(to: directory.appendingPathComponent(scene.file), options: .withoutOverwriting)
        generated[scene.file] = png
    }

    func verify(_ scenes: [AISnapshot], failures: [String: String]) -> AISnapshotResult {
        var result = AISnapshotResult()
        var decoded = Set<String>()
        for scene in scenes {
            do {
                if let reason = failures[scene.name] { throw AISnapshotError(reason) }
                guard let original = generated[scene.file] else { throw AISnapshotError("本轮未写入") }
                let file = directory.appendingPathComponent(scene.file)
                guard FileManager.default.fileExists(atPath: file.path) else { throw AISnapshotError("文件缺失") }
                let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
                guard type == .typeRegular else { throw AISnapshotError("不是普通文件") }
                let data = try Data(contentsOf: file)
                guard data == original else { throw AISnapshotError("文件与本轮输出不符") }
                try scene.validate(data)
                decoded.insert(scene.file)
            } catch {
                result.failed.append("\(scene.file): \(error)")
            }
        }
        do {
            let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
            result.written = decoded.intersection(names).count
            for missing in decoded.subtracting(names).sorted() {
                result.failed.append("\(missing): 核对期间文件丢失")
            }
            let extra = names.subtracting(scenes.map(\.file))
            if !extra.isEmpty { result.failed.append("出现计划外文件：\(extra.sorted())") }
        } catch { result.failed.append("核对输出目录失败：\(error)") }
        return result
    }
}

private final class AISnapshotApproval: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: Result<AIJSON, Error>?
    var result: Result<AIJSON, Error>? { lock.withLock { reply } }

    init(_ ipc: AIIPCClient) {
        DispatchQueue.global().async {
            let value = Result { try ipc.call("enable", params: ["duration": 5]) }
            self.lock.withLock { self.reply = value }
        }
    }
}

@MainActor
private final class AISnapshotRun {
    private var failures: [String: String] = [:]
    private var cleanupErrors: [String] = []
    private var output: AISnapshotOutput

    init(directory: URL) throws { output = try AISnapshotOutput(directory) }

    func run() -> AISnapshotResult {
        for group in AISnapshot.Group.allCases {
            let scenes = AISnapshot.expected.filter { $0.group == group }
            do {
                // 先结束控制与 IPC，再编码大图。渲染期间只有主线程更新心跳。
                let frames = try collect(group, scenes: scenes)
                for (scene, rep) in frames {
                    do {
                        guard let png = rep.representation(using: .png, properties: [:]) else {
                            throw AISnapshotError("PNG 编码失败")
                        }
                        try output.write(png, for: scene)
                    } catch { failures[scene.name] = "写图失败：\(error)" }
                }
            } catch {
                for scene in scenes where failures[scene.name] == nil { failures[scene.name] = "\(error)" }
            }
        }
        cleanupErrors += TestSettingsSuite.deleteAll().map { "测试设置未释放：\($0)" }
        var result = output.verify(AISnapshot.expected, failures: failures)
        result.failed += cleanupErrors
        return result
    }

    private func collect(_ group: AISnapshot.Group, scenes: [AISnapshot]) throws -> [(AISnapshot, NSBitmapImageRep)] {
        guard let dir = makeShortTempDir("msai-snap") else { throw AISnapshotError("创建夹具目录失败") }
        defer {
            do { try FileManager.default.removeItem(at: dir) }
            catch { cleanupErrors.append("\(group) 清理夹具目录失败：\(error)") }
        }
        let robot = AISimRobot()
        do { try robot.start() }
        catch { throw AISnapshotError("模拟器启动失败：\(error)") }
        defer {
            robot.stop()
            if robot.isRunning || robot.isEnabledNow { cleanupErrors.append("\(group) 模拟器未停止") }
        }
        guard let endpoint = robot.endpoint else { throw AISnapshotError("模拟器未提供回环端点") }
        let client = DSClient()
        client.updateConfig {
            $0.controlPort = endpoint.controlPort
            $0.responsePort = 0
            $0.tcpPort = 0
        }
        let cli = group == .active ? try makeCLI(in: dir) : nil
        let model = makeTestAIModel(dir: dir, client: client, ntPort: endpoint.ntPort, cli: cli)
        let icons = Bundle.module.bundleURL.appendingPathComponent("Contents/Resources/AppIcons")
        model.appIconCenter.artworkLoader = { NSImage(contentsOf: icons.appendingPathComponent("\($0).png")) }
        model.appIconCenter.applier = { _ in }
        model.appIconCenter.reapply()
        model.aiLifecycleMonitorOverrideForTest = true
        model.manualIP = "127.0.0.1"
        model.protocolKind = .ni
        let socket = dir.appendingPathComponent("ai-cli.sock")
        var options = AIIPCClient.Options()
        options.tokenFilePath = dir.appendingPathComponent("ai-cli.token").path
        let ipc = AIIPCClient(endpoint: AILocalEndpoint(address: socket.path), options: options)
        var approval: AISnapshotApproval?

        func disabled() -> Bool {
            !model.enabled && !model.latestPublishedSnapshotEnabled && !model.robotStatus.enabled
                && !robot.isEnabledNow && model.aiState.owner == nil && model.aiState.activeLease == nil
                && model.aiState.virtualInputNeutral
        }
        func idle() -> Bool {
            disabled() && !model.aiControlLocked && !model.aiEngaged && model.aiState.pendingApprovals.isEmpty
                && !model.practiceActive && !model.timeoutActive && model.aiState.arbitration != .physical
        }
        func ready() -> Bool {
            let safety = model.aiState.safety
            return model.commConnected && model.robotTrace.hasRobotCode && safety.connected && safety.loopback
                && safety.watchdogHealthy && safety.monitored && safety.globalStopReady && !safety.estop && !safety.remoteEstop
        }
        model.startClientForAITest()
        defer {
            // 异常时先切断控制并唤醒等待审批的 IPC，再关客户端、回环和模拟器。
            if model.aiState.configuredLevel != .off || model.aiState.listening || model.aiEngaged {
                if !model.cutOffAI() { cleanupErrors.append("\(group) 切断 AI 失败：\(model.aiLastError ?? "未知")") }
            }
            ipc.close()
            if !pumpMainRunLoop(model, until: {
                idle() && !model.aiState.listening && model.aiState.sessions.isEmpty
                    && (approval == nil || approval?.result != nil) && !FileManager.default.fileExists(atPath: socket.path)
            }) { cleanupErrors.append("\(group) 失能、撤租、审批或 IPC 清理超时") }
            model.stopClientForAITest()
            client.eventHandler = { _ in }
            client.desktopFrameSent = nil
            client.snapshotProvider = { .init() }
            if client.localUDPPortForTest != nil { cleanupErrors.append("\(group) UDP 端口未释放") }
        }
        guard pumpMainRunLoop(model, until: { ready() && idle() }) else {
            throw AISnapshotError("等待回环连接、机器人代码、安全门就绪与失能超时：\(model.aiState.safety)")
        }

        let level: AIPermissionLevel
        switch group {
        case .off:
            level = .off
        case .active:
            level = .simOnly
            var policy = AIPolicy.preset(level)
            policy.guardrails.maxStickMagnitude = 0.25
            policy.guardrails.leaseIntervalSeconds = 5
            policy.guardrails.requirePerEnableApproval = false
            try connect(model, ipc, policy: policy)
            try startControl(model, ipc)
        case .approval:
            level = .askBeforeAct
            try connect(model, ipc, policy: .preset(level))
            approval = AISnapshotApproval(ipc)
        }

        func matches() -> Bool {
            let state = model.aiState
            guard ready(), state.configuredLevel == level, state.effectiveLevel == level else { return false }
            if group == .off { return idle() && !state.listening && state.sessions.isEmpty }
            guard state.listening, state.sessions.count == 1 else { return false }
            if group == .approval {
                return disabled() && state.pendingApprovals.count == 1 && state.pendingApprovals.first?.method == "enable"
                    && model.aiBadge.pendingCount == 1 && approval?.result == nil
            }
            return model.enabled && model.latestPublishedSnapshotEnabled && model.robotStatus.enabled && robot.isEnabledNow
                && state.owner != nil && state.activeLease != nil && state.inputHistory.last?.sent != nil
                && state.ntWrites.count == 2 && model.aiBadge.prominent && model.aiBadge.tone == .warning
        }
        guard pumpMainRunLoop(model, until: { matches() || approval?.result != nil }), matches() else {
            if let result = approval?.result { throw AISnapshotError("审批请求提前结束：\(result)") }
            throw AISnapshotError("等待 \(level) \(group == .approval ? "待审批队列" : "控制状态同步")超时：\(model.aiState.safety)")
        }
        print("[AI 截图] \(group) 就绪，UDP \(endpoint.controlPort) / \(client.localUDPPortForTest ?? 0)，NT4 \(endpoint.ntPort)，待审批 \(model.aiState.pendingApprovals.count)")
        var frames: [(AISnapshot, NSBitmapImageRep)] = []
        for scene in scenes {
            do {
                model.beatHeartbeatForAITest()
                model.refreshAIState()
                guard matches() else { throw AISnapshotError("渲染前 \(level) 状态不符") }
                if group == .active, let lease = model.aiState.activeLease {
                    let reply = try callIPC(ipc, model: model, method: "lease.renew", params: ["leaseId": .int(lease.id)])
                    guard reply["status"]["lease"]["id"].intValue == lease.id else {
                        throw AISnapshotError("活动租约续租失败")
                    }
                }
                let frame = try scene.render(model)
                model.beatHeartbeatForAITest()
                model.refreshAIState()
                guard matches() else { throw AISnapshotError("渲染期间 \(level) 状态失效：\(model.aiState.lastStop ?? "未知")") }
                frames.append((scene, frame))
            } catch { failures[scene.name] = "\(error)" }
        }
        if group == .active {
            // 宿主已撤租、主线程尚未收到通知时，不能把上一拍 enabled 又发布回去。
            let reply = try ipc.call("disable")
            model.syncStateFromAIHost()
            guard reply["disabled"] == true, pumpMainRunLoop(model, until: { ready() && idle() }) else {
                throw AISnapshotError("失能、租约释放或机器人状态同步失败")
            }
        } else if let approval {
            guard let id = model.aiState.pendingApprovals.first?.id, model.decideAIApproval(id: id, approve: false),
                  pumpMainRunLoop(model, until: { approval.result != nil && idle() }),
                  case .failure(AIIPCClient.Failure.host(let denial))? = approval.result,
                  denial.code == .rejectedByApproval else {
                throw AISnapshotError("拒绝待审批请求或等待 IPC 拒绝回包失败")
            }
        }
        return frames
    }

    private func connect(_ model: DSModel, _ ipc: AIIPCClient, policy: AIPolicy) throws {
        guard model.applyAIPolicy(policy) else {
            throw AISnapshotError("应用 \(policy.level) 策略失败：\(model.aiLastError ?? "未知")")
        }
        guard pumpMainRunLoop(model, until: {
            model.aiState.policy == policy && model.aiState.effectiveLevel == policy.level
        }) else { throw AISnapshotError("等待 \(policy.level) 策略生效超时") }
        guard model.startAIListening() else { throw AISnapshotError("IPC 监听失败：\(model.aiLastError ?? "未知")") }
        do { try ipc.connect() } catch { throw AISnapshotError("IPC 连接失败：\(error)") }
        guard pumpMainRunLoop(model, until: { model.aiState.listening && model.aiState.sessions.count == 1 }) else {
            throw AISnapshotError("等待 IPC 会话同步超时")
        }
    }

    private func startControl(_ model: DSModel, _ ipc: AIIPCClient) throws {
        guard model.runAICLIAction(.install) else { throw AISnapshotError("安装临时 CLI 失败：\(model.aiLastError ?? "未知")") }
        func request(_ method: String, _ params: AIJSON) throws {
            do { _ = try callIPC(ipc, model: model, method: method, params: params) }
            catch { throw AISnapshotError("IPC \(method) 失败：\(error)") }
        }
        for value: AIJSON in [1, 2.5] {
            try request("nt.set", ["topic": "/Tuning/kP", "type": "double", "value": value])
        }
        try request("enable", ["duration": 15])
        try request("input.set", ["axes": [0.9, -0.8], "buttons": 5, "povs": [90]])
        model.loadAIAuditPage(before: nil, limit: 20)
        guard !model.aiAuditPage.records.isEmpty, model.runAICLIAction(.health), model.aiCLIHealth?.healthy == true else {
            throw AISnapshotError("审计记录或 CLI 诊断未就绪：\(model.aiLastError ?? model.aiCLIHealth?.pathIssueReason ?? "未知")")
        }
    }

    private func makeCLI(in dir: URL) throws -> AICLIPath {
        let home = dir.appendingPathComponent("home", isDirectory: true)
        let binary = home.appendingPathComponent("MatchSticksDriverStaionCLI")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return AICLIPath(home: home, executable: binary, searchPath: home.appendingPathComponent(".local/bin").path)
    }
}

/// 仅从独立的截图进程入口调用。在任何模型、日志或本地化表初始化前设置隔离环境。
@MainActor
func renderAIPhase3VisualSnapshots(into directory: URL) -> AISnapshotResult {
    guard let root = makeShortTempDir("msai-snap-run") else {
        return AISnapshotResult(failed: AISnapshot.expected.map { "\($0.file): 无法创建截图测试数据目录" })
    }
    var result = AISnapshotResult()
    do {
        let suite = TestSettingsSuite.register("org.ghfrc.driverstation.test.ai.snapshots")
        let bundle = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("uitest/DSCoreResources/MatchSticksDriverStaion_DSCore.bundle")
        guard setenv(AppSupportDirectory.overrideEnvironmentKey, root.path, 1) == 0,
              setenv("MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE", suite, 1) == 0,
              setenv("MATCHSTICKS_DRIVER_STAION_LOG_FILE", root.appendingPathComponent("snapshot.log").path, 1) == 0,
              setenv("MATCHSTICKS_DS_SKIP_CHROME_ACCESSORY", "1", 1) == 0,
              setenv("DSCORE_RESOURCE_BUNDLE", bundle.path, 0) == 0 else {
            throw AISnapshotError("设置截图测试环境失败")
        }
        guard AppSupportDirectory.applicationSupportBaseURL().standardizedFileURL.path == root.standardizedFileURL.path else {
            throw AISnapshotError("Application Support 隔离失败")
        }
        let run = try AISnapshotRun(directory: directory)
        _ = NSApplication.shared
        let previousLang = LanguageManager.shared.mode
        defer { LanguageManager.shared.setMode(previousLang) }
        result = run.run()
    } catch {
        result.failed = AISnapshot.expected.map { "\($0.file): \(error)" }
        result.failed += TestSettingsSuite.deleteAll().map { "测试设置未释放：\($0)" }
    }
    do { try FileManager.default.removeItem(at: root) }
    catch { result.failed.append("清理截图测试目录失败：\(error)") }
    return result
}

// 用小位图走与命令行相同的写入、回读与退出判据，负对照不需要启动第二套模拟器。
@MainActor
private func aiSnapshotIntegrityTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let scenes = AISnapshot.expected
    check(scenes.count == 8 && Set(scenes.map(\.file)).count == 8, "AI 截图清单包含 8 个独立目标")
    check(!AISnapshotResult(written: 6).complete, "AI 截图即使未记录异常也不能以 6 张通过")
    guard let dir = makeShortTempDir("msai-integrity") else {
        check(false, "创建 AI 截图负对照目录")
        return
    }
    defer { try? FileManager.default.removeItem(at: dir) }
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let png = bitmap.representation(using: .png, properties: [:]) else {
        check(false, "AI 截图负对照初始化")
        return
    }
    do {
        let small = AISnapshot("probe", .off, 2, 2, .light, .chinese)
        var output = try AISnapshotOutput(dir)
        let denied = output.verify(scenes, failures: ["ai-approval-dark-en": "策略拒绝"])
        check(!denied.complete && denied.failed.contains(where: { $0.contains("ai-approval-dark-en") && $0.contains("策略拒绝") }),
              "AI 截图报告审批前置条件失败及受影响场景")
        let file = dir.appendingPathComponent(small.file)
        try png.write(to: file)
        check((try? AISnapshotOutput(dir)) == nil && output.verify([small], failures: [:]).written == 0,
              "AI 截图拒绝旧目录和未由本轮写出的有效 PNG")
        try FileManager.default.removeItem(at: file)
        try output.write(png, for: small)
        check(output.verify([small], failures: [:]).written == 1, "AI 截图回读本轮写出的正确尺寸 PNG")
        check((try? small.validate(Data("bad png".utf8))) == nil && (try? scenes.first?.validate(png)) == nil,
              "AI 截图拒绝损坏文件和错误尺寸")
        try Data("replaced".utf8).write(to: file)
        check(output.verify([small], failures: [:]).written == 0, "AI 截图拒绝被替换的文件")
        try FileManager.default.removeItem(at: file)
        let missing = output.verify([small], failures: [:])
        check(!missing.complete && missing.written == 0 && missing.failed.first?.contains(small.file) == true,
              "AI 截图写完丢失时列出缺图并失败")
    } catch { check(false, "AI 截图负对照异常：\(error)") }
}


// MARK: 8e-4. #516 原生 AIDesktopHost 审计写锁并发边缘与失败释放

private final class Audit516OnceState: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

private final class Audit516BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return stored }
}

private func audit516WriterLockIsFree(in dir: URL) -> Bool {
    guard let probe = try? AIAuditLog(directory: dir) else { return false }
    let free = !probe.isReadOnly && probe.isWriteHealthy
    probe.close()
    return free
}

private func audit516WriterLockHeld(in dir: URL) -> Bool {
    guard let probe = try? AIAuditLog(directory: dir) else { return false }
    let held = probe.isReadOnly
    probe.close()
    return held
}

@MainActor
private func aiIssue516AuditLockConcurrencyTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    guard let root = makeShortTempDir("msai-516") else { check(false, "#516 夹具目录"); return }
    defer { try? FileManager.default.removeItem(at: root) }

    var simPolicy = AIPolicy.preset(.simOnly)
    simPolicy.guardrails.requirePerEnableApproval = false

    func makeHost(auditDir: URL, endpoint: AILocalEndpoint, tokenPath: String) -> AIDesktopHost {
        let host = AIDesktopHost(configuration: AIDesktopConfiguration(
            endpoint: endpoint, tokenFile: tokenPath, auditDirectory: auditDir))
        host.updateContextFromMainActor(AIDesktopHost.MirrorState(
            commConnected: true, peerHost: "127.0.0.1", configuredHost: "127.0.0.1",
            watchdogHealthy: true, estopEngaged: false, remoteEstopReported: false,
            globalStopReady: true, monitored: true, robotCode: true, robotEnabled: false,
            practiceActive: false, timeoutActive: false, mode: .teleoperated, enabled: false))
        return host
    }

    func makeSubdir(_ name: String) -> URL? {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return dir
        } catch {
            check(false, "#516(native) 建子目录 \(name) 失败 \(error)")
            return nil
        }
    }

    // 1) 问题 1：并发 cutoff / policy_update(off) 尾段与新 policy_update(sim)+startListening 复用同一 log 交错
    for isPolicyOff in [false, true] {
        let label = isPolicyOff ? "policy-off" : "cutoff"
        guard let dir = makeSubdir(label) else { continue }
        let tag = isPolicyOff ? "po" : "co"
        let endpoint = AILocalEndpoint(address: dir.appendingPathComponent("\(tag).sock").path)
        let tokenPath = dir.appendingPathComponent("\(tag).token").path
        let host = makeHost(auditDir: dir, endpoint: endpoint, tokenPath: tokenPath)

        _ = host.loadAuditPage(before: nil, limit: 5)
        check(audit516WriterLockHeld(in: dir) && !host.isListening,
              "#516(native \(label)): 前置条件为持有审计写锁且无监听")

        let once = Audit516OnceState()
        let parked = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let outcome = Audit516BoolBox()
        host.auditReleaseHookForTest = {
            if once.take() {
                parked.signal()
                _ = proceed.wait(timeout: .now() + 10)
            }
        }

        DispatchQueue.global().async {
            do {
                if isPolicyOff {
                    _ = try host.updatePolicy(AIPolicy.default)
                } else {
                    _ = try host.cutOffAI()
                }
                outcome.set(true)
            } catch {
                outcome.set(false)
            }
            done.signal()
        }

        guard parked.wait(timeout: .now() + 5) == .success else {
            check(false, "#516(native \(label)): 旧 \(label) 尾段未按预期进入释放前钩子")
            proceed.signal()
            _ = done.wait(timeout: .now() + 5)
            host.auditReleaseHookForTest = nil
            _ = try? host.cutOffAI()
            continue
        }

        var interleaveError: String?
        var newListenOK = false
        do {
            _ = try host.updatePolicy(simPolicy)
            let snap = try host.startListening()
            newListenOK = snap.listening && host.isListening
        } catch {
            interleaveError = "\(error)"
        }
        host.auditReleaseHookForTest = nil
        proceed.signal()
        let tailFinished = done.wait(timeout: .now() + 5) == .success

        check(interleaveError == nil && newListenOK && tailFinished && outcome.get(),
              "#516(native \(label)): 旧收尾尾段交错新 updatePolicy(sim)+startListening 均成功（err=\(interleaveError ?? "nil"), listen=\(newListenOK)）")
        check(audit516WriterLockHeld(in: dir),
              "#516(native \(label)): 旧收尾尾段未误关新监听复用的审计句柄（目录写所有权仍由本宿主持有）")
        check(host.isListening, "#516(native \(label)): 旧收尾返回后新监听仍在监听")

        var opts = AIIPCClient.Options()
        opts.tokenFilePath = tokenPath
        opts.requestTimeoutMs = 2_000
        let ipc = AIIPCClient(endpoint: endpoint, options: opts)
        let connected = (try? ipc.connect()) != nil
        let statusReply: AIJSON? = connected ? (try? ipc.call("status")) : nil
        ipc.close()
        check(statusReply != nil, "#516(native \(label)): 新监听后续 IPC status 请求成功（审计写入正常）")
        check(host.isListening, "#516(native \(label)): 新监听后续审计写入后未被切断")

        let allRecords = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
        let listenSeq = allRecords.filter { $0.action == "desktop.listen" }.map(\.sequence).max() ?? 0
        check(listenSeq > 0 && allRecords.contains { $0.action == "status" && $0.sequence > listenSeq },
              "#516(native \(label)): 审计落盘包含旧收尾之后新监听写入的记录")

        _ = try? host.cutOffAI()
        check(audit516WriterLockIsFree(in: dir), "#516(native \(label)): 测试收尾后审计写锁正常交还")
    }

    // 2) 问题 2a：openAuditLog(create: true) 新开写锁后 startListening 抛错（tokenFile 指向已存在目录）
    if let dir = makeSubdir("native-start-fail") {
        let tokenDir = dir.appendingPathComponent("token-is-dir", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tokenDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            check(false, "#516(native start-fail): 建占位目录失败 \(error)")
        }
        let endpoint = AILocalEndpoint(address: dir.appendingPathComponent("sf.sock").path)
        let host = makeHost(auditDir: dir, endpoint: endpoint, tokenPath: tokenDir.path)
        do {
            _ = try host.updatePolicy(simPolicy)
        } catch {
            check(false, "#516(native start-fail): 前置策略失败 \(error)")
        }
        var startThrew = false
        do {
            _ = try host.startListening()
        } catch {
            startThrew = true
        }
        check(startThrew && !host.isListening, "#516(native start-fail): startListening 启动失败抛错")
        let records = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
        check(records.contains { $0.action == "desktop.start" },
              "#516(native start-fail): 失败发生在已新开写锁审计并执行 server.start 写入之后")
        check(audit516WriterLockIsFree(in: dir),
              "#516(native start-fail): startListening 抛错后同步交还本次新打开的审计写锁")

        let nextEndpoint = AILocalEndpoint(address: dir.appendingPathComponent("sf-nx.sock").path)
        let nextToken = dir.appendingPathComponent("next.token").path
        let next = makeHost(auditDir: dir, endpoint: nextEndpoint, tokenPath: nextToken)
        var nextOK = false
        do {
            _ = try next.updatePolicy(simPolicy)
            _ = try next.startListening()
            nextOK = next.isListening
        } catch {
            nextOK = false
        }
        check(nextOK, "#516(native start-fail): 同目录后继宿主立即取得写所有权并监听成功")
        _ = try? next.cutOffAI()
    }

    // 3) 问题 2b：startListening 捕获 startEpoch 后被并发 cutOffAI 推进 epoch，落入 !accepted 分支
    if let dir = makeSubdir("native-preempted") {
        let endpoint = AILocalEndpoint(address: dir.appendingPathComponent("pre.sock").path)
        let tokenPath = dir.appendingPathComponent("pre.token").path
        let host = makeHost(auditDir: dir, endpoint: endpoint, tokenPath: tokenPath)
        do {
            _ = try host.updatePolicy(simPolicy)
        } catch {
            check(false, "#516(native !accepted): 前置策略失败 \(error)")
        }
        check(audit516WriterLockIsFree(in: dir), "#516(native !accepted): 前置尚未持有审计写锁")

        let once = Audit516OnceState()
        let parked = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let outcome = Audit516BoolBox()
        host.auditListenStartHookForTest = {
            if once.take() {
                parked.signal()
                _ = proceed.wait(timeout: .now() + 10)
            }
        }

        DispatchQueue.global().async {
            do {
                _ = try host.startListening()
                outcome.set(true)
            } catch {
                outcome.set(false)
            }
            done.signal()
        }

        if parked.wait(timeout: .now() + 5) != .success {
            check(false, "#516(native !accepted): startListening 未按预期进入启动前钩子")
            proceed.signal()
            _ = done.wait(timeout: .now() + 5)
            host.auditListenStartHookForTest = nil
            _ = try? host.cutOffAI()
        } else {
            var cutOK = false
            do {
                _ = try host.cutOffAI()
                cutOK = true
            } catch {
                cutOK = false
            }
            host.auditListenStartHookForTest = nil
            proceed.signal()
            let listenFinished = done.wait(timeout: .now() + 10) == .success

            check(cutOK && listenFinished && !outcome.get(),
                  "#516(native !accepted): 并发 cutOffAI 推进 epoch 后 startListening 落入 !accepted 并抛错")
            let records = (try? AIAuditLog(directory: dir).read(AIAuditLog.Query(newestFirst: false))) ?? []
            check(records.contains { $0.action == "desktop.start" },
                  "#516(native !accepted): startListening 实际完成了 server.start 审计写入（确认走 !accepted 而非启动抛错）")
            check(audit516WriterLockIsFree(in: dir),
                  "#516(native !accepted): !accepted 路径同步交还本次新打开的审计写锁")

            let nextEndpoint = AILocalEndpoint(address: dir.appendingPathComponent("pre-nx.sock").path)
            let nextToken = dir.appendingPathComponent("next.token").path
            let next = makeHost(auditDir: dir, endpoint: nextEndpoint, tokenPath: nextToken)
            var nextOK = false
            do {
                _ = try next.updatePolicy(simPolicy)
                _ = try next.startListening()
                nextOK = next.isListening
            } catch {
                nextOK = false
            }
            check(nextOK, "#516(native !accepted): 同目录后继宿主立即取得写所有权并监听成功")
            _ = try? next.cutOffAI()
        }
    }
}
