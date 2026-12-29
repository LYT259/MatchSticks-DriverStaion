import AppKit
import SwiftUI
import DSCore

/// 可控内置模拟器进程替身：支持模拟启动成功/失败、自然退出、崩溃与迟到退出回调。
private final class FakeSimulatorProcess: BuiltInSimulatorProcessHandle, @unchecked Sendable {
    struct LaunchError: LocalizedError {
        let errorDescription: String?
    }

    private let lock = NSLock()
    private var _isRunning = false
    private var _terminationStatus: Int32 = 0
    private var _onTerminate: (@Sendable (Int32) -> Void)?
    private(set) var launchCount = 0
    private(set) var terminateCount = 0
    var failLaunchWith: Error?
    /// 为 true 时，`terminate()` 自动模拟进程立即结束并触发 `onTerminate`；
    /// 为 false 时保留挂起的退出回调，供测试模拟「旧进程回调迟到」。
    var autoFireTerminationOnTerminate = false

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isRunning
    }

    var terminationStatus: Int32 {
        lock.lock(); defer { lock.unlock() }
        return _terminationStatus
    }

    var onTerminate: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _onTerminate
        }
        set {
            lock.lock()
            _onTerminate = newValue
            lock.unlock()
        }
    }

    func launch() throws {
        lock.lock()
        launchCount += 1
        let error = failLaunchWith
        if error == nil {
            _isRunning = true
        }
        lock.unlock()
        if let error {
            throw error
        }
    }

    func terminate() {
        var callback: (@Sendable (Int32) -> Void)?
        lock.lock()
        terminateCount += 1
        if autoFireTerminationOnTerminate, _isRunning {
            _isRunning = false
            _terminationStatus = 15
            callback = _onTerminate
        }
        lock.unlock()
        callback?(15)
    }

    func simulateExit(status: Int32) {
        let callback: (@Sendable (Int32) -> Void)? = {
            lock.lock(); defer { lock.unlock() }
            _isRunning = false
            _terminationStatus = status
            return _onTerminate
        }()
        callback?(status)
    }
}

@MainActor
private final class QueuedTerminationDispatcher: @unchecked Sendable {
    var autoFlush = true
    private var pending: [@MainActor @Sendable () -> Void] = []

    var dispatcher: BuiltInSimulatorController.TerminationDispatcher {
        { [weak self] block in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    if self.autoFlush {
                        block()
                    } else {
                        self.pending.append(block)
                    }
                }
            } else {
                Task { @MainActor in
                    if self.autoFlush {
                        block()
                    } else {
                        self.pending.append(block)
                    }
                }
            }
        }
    }

    func flushAll() {
        let items = pending
        pending.removeAll()
        for item in items {
            item()
        }
    }
}

@MainActor
func builtInSimulatorConnectionTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    func makeTempSuite(_ tag: String) -> (name: String, defaults: UserDefaults) {
        let name = TestSettingsSuite.register("sim-conn-\(tag)-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    let fakeURL = URL(fileURLWithPath: "/Applications/MatchSticks Driver Station.app/Contents/MacOS/MatchSticksDriverStaionSim")

    // MARK: 1. 自动队号模式 → 启动模拟器 → 停止 → 恢复自动模式（含 protocolKind = .mrc 无持久化副作用）
    do {
        let (_, suite) = makeTempSuite("auto-team")
        var spawned: [FakeSimulatorProcess] = []
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in
                let p = FakeSimulatorProcess()
                spawned.append(p)
                return p
            },
            dispatchTermination: dispatcher.dispatcher
        )
        var mrcStartCount = 0
        let nt4 = NT4Server(port: 0)
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            transportStartedForTest: true,
            nt4Server: nt4,
            nt4ServerStartForTest: { mrcStartCount += 1 },
            builtInSimulator: controller
        )
        model.teamNumber = 2590
        model.protocolKind = .mrc
        let draft = ConnectionDraft()
        draft.load(from: model)

        check(draft.targetText == "2590" && draft.protocolKind == .mrc,
              "#543(1): 启动前草稿显示队号 2590 与 SystemCore 协议")
        check(suite.integer(forKey: "matchsticks.teamNumber") == 2590 &&
              suite.object(forKey: "matchsticks.manualIP") == nil &&
              suite.string(forKey: "matchsticks.protocolKind") == "mrc",
              "#543(1): 启动前持久化保存队号与 mrc 且无 manualIP")
        check(model.mrcTickHookInstalledForTest && mrcStartCount == 1,
              "#543(1): 启动前 MRC tickHook 已安装")

        let startResult = model.startBuiltInSimulator()
        draft.load(from: model)
        check(startResult == .started(appliedTemporaryOverride: true),
              "#543(1): 自动队号模式启动模拟器进入临时覆盖")
        check(model.simulatorRunning && model.simulatorTargetOverrideActive,
              "#543(1): 模拟器运行态与临时覆盖态激活")
        check(model.effectiveManualIP == "127.0.0.1" && model.effectiveProtocolKind == .ni,
              "#543(1): 生效目标临时切换为 127.0.0.1 + NI")
        check(model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1" &&
              model.effectiveClientConfigurationForTest.protocolKind == .ni,
              "#543(1): DSClient 配置已切换为 127.0.0.1 + NI")
        check(!model.mrcTickHookInstalledForTest,
              "#543(1): NI 模拟器运行期间临时停用 MRC tickHook")
        check(draft.targetText == "127.0.0.1" && draft.protocolKind == .ni && !draft.hasChanges(comparedTo: model),
              "#543(1): 连接页草稿同步显示临时目标 127.0.0.1 + NI")
        check(model.manualIP.isEmpty && model.protocolKind == .mrc &&
              suite.object(forKey: "matchsticks.manualIP") == nil &&
              suite.string(forKey: "matchsticks.protocolKind") == "mrc",
              "#543(1): 模拟器临时切换绝不把 127.0.0.1 或 ni 写入持久化设置")
        check(!model.enabled && !model.latestPublishedSnapshotEnabled,
              "#543(1): 启动模拟器不自动使能")

        let stopResult = model.stopBuiltInSimulator()
        draft.load(from: model)
        check(stopResult == .stopped(restoredTemporaryOverride: true),
              "#543(1): 停止模拟器恢复临时覆盖")
        check(!model.simulatorRunning && !model.simulatorTargetOverrideActive,
              "#543(1): 停止后模拟器与临时覆盖标志归零")
        check(spawned.count == 1 && spawned[0].terminateCount == 1,
              "#543(1): 停止时向模拟器子进程发送终止信号")
        check(model.teamNumber == 2590 && model.manualIP.isEmpty &&
              model.effectiveManualIP.isEmpty && model.effectiveProtocolKind == .mrc,
              "#543(1): 停止后恢复队号 2590 自动发现与原 mrc 协议")
        check(model.effectiveClientConfigurationForTest.teamNumber == 2590 &&
              model.effectiveClientConfigurationForTest.manualIP == nil &&
              model.effectiveClientConfigurationForTest.protocolKind == .mrc,
              "#543(1): DSClient 配置恢复队号 2590 自动模式与 mrc")
        check(model.mrcTickHookInstalledForTest,
              "#543(1): 停止后恢复 MRC tickHook")
        check(draft.targetText == "2590" && draft.protocolKind == .mrc && !draft.hasChanges(comparedTo: model),
              "#543(1): 连接页输入框恢复为 2590 与 mrc")
        check(suite.object(forKey: "matchsticks.manualIP") == nil &&
              suite.string(forKey: "matchsticks.protocolKind") == "mrc",
              "#543(1): 停止后持久化设置仍保持队号自动与 mrc")
        check(!model.enabled && !model.latestPublishedSnapshotEnabled,
              "#543(1): 停止模拟器恢复目标不自动使能")

        // 队伍号 0（仅 USB 自动发现）同样在停止后恢复为 0 与空 manualIP
        model.teamNumber = 0
        model.protocolKind = .ni
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(1b): 队伍号 0 模式启动模拟器进入临时覆盖")
        check(model.effectiveManualIP == "127.0.0.1" && suite.object(forKey: "matchsticks.manualIP") == nil,
              "#543(1b): 队伍号 0 模式下临时覆盖不落盘")
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true) &&
              model.teamNumber == 0 && model.manualIP.isEmpty && model.effectiveManualIP.isEmpty &&
              model.effectiveClientConfigurationForTest.teamNumber == 0 &&
              model.effectiveClientConfigurationForTest.manualIP == nil,
              "#543(1b): 队伍号 0 模式停止后恢复仅 USB 配置")
    }

    // MARK: 2. 手动 IP → 启动模拟器 → 停止 → 恢复原 IP
    do {
        let (_, suite) = makeTempSuite("manual-ip")
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in FakeSimulatorProcess() },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 2590
        model.manualIP = "10.25.90.2"
        let draft = ConnectionDraft()
        draft.load(from: model)

        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(2): 自定义 IP 模式启动模拟器进入临时覆盖")
        draft.load(from: model)
        check(model.effectiveManualIP == "127.0.0.1" &&
              model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1" &&
              draft.targetText == "127.0.0.1",
              "#543(2): 运行期间生效目标与输入框为 127.0.0.1")
        check(suite.string(forKey: "matchsticks.manualIP") == "10.25.90.2",
              "#543(2): 运行期间持久化仍保持原自定义 IP 10.25.90.2")

        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
              "#543(2): 停止模拟器恢复原自定义 IP")
        draft.load(from: model)
        check(model.manualIP == "10.25.90.2" &&
              model.effectiveManualIP == "10.25.90.2" &&
              model.effectiveClientConfigurationForTest.manualIP == "10.25.90.2" &&
              draft.targetText == "10.25.90.2" &&
              suite.string(forKey: "matchsticks.manualIP") == "10.25.90.2",
              "#543(2): 停止后内存、DSClient、草稿与持久化全部保持 10.25.90.2")
    }

    // MARK: 3. 用户原本主动使用回环 IP（含历史持久化 127.0.0.1 不得误删）
    do {
        let (_, suite) = makeTempSuite("user-loopback")
        suite.set(2590, forKey: "matchsticks.teamNumber")
        suite.set("127.0.0.1", forKey: "matchsticks.manualIP")

        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in FakeSimulatorProcess() },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.loadPersistedSettings()
        check(model.manualIP == "127.0.0.1" && suite.string(forKey: "matchsticks.manualIP") == "127.0.0.1",
              "#543(3): 历史持久化的 127.0.0.1 启动时不被擅自清除")

        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: false),
              "#543(3): 用户原本就是 127.0.0.1 + NI 时不创建临时覆盖")
        check(model.simulatorRunning && !model.simulatorTargetOverrideActive,
              "#543(3): 无覆盖所有权但模拟器正常处于运行态")

        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: false),
              "#543(3): 停止模拟器不修改用户原本的 127.0.0.1")
        check(model.manualIP == "127.0.0.1" &&
              model.effectiveManualIP == "127.0.0.1" &&
              model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1" &&
              suite.string(forKey: "matchsticks.manualIP") == "127.0.0.1",
              "#543(3): 停止后用户主动配置的 127.0.0.1 完整保留")

        // 用户原本使用 127.0.0.1 + MRC：仅临时切协议为 NI，停止后恢复 MRC 且保留 127.0.0.1
        model.protocolKind = .mrc
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(3b): 127.0.0.1 + MRC 启动模拟器仅接管协议覆盖")
        check(controller.targetOverride == SimulatorTargetOverride(manualIP: nil, protocolKind: .ni),
              "#543(3b): 仅拥有 protocolKind 覆盖，不接管用户原本的 manualIP")
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
              "#543(3b): 停止后恢复 MRC 协议")
        check(model.manualIP == "127.0.0.1" && model.effectiveProtocolKind == .mrc &&
              suite.string(forKey: "matchsticks.manualIP") == "127.0.0.1" &&
              suite.string(forKey: "matchsticks.protocolKind") == "mrc",
              "#543(3b): 恢复 MRC 协议同时完整保留用户 127.0.0.1")
    }

    // MARK: 4. 模拟器启动失败（无目录 / 缺少二进制 / launch 抛错）
    do {
        let (_, suite) = makeTempSuite("launch-fail")
        var resolverResult: Result<URL, BuiltInSimulatorLocatorError> = .failure(.missingExecutableDirectory)
        let failingProcess = FakeSimulatorProcess()
        failingProcess.failLaunchWith = FakeSimulatorProcess.LaunchError(errorDescription: "permission denied")
        let controller = BuiltInSimulatorController(
            executableResolver: { resolverResult },
            processFactory: { _ in failingProcess }
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 1234
        model.manualIP = "10.12.34.2"
        model.protocolKind = .mrc
        let draft = ConnectionDraft()
        draft.load(from: model)

        check(model.startBuiltInSimulator() == .missingExecutableDirectory,
              "#543(4a): 缺少可执行目录返回明确失败")
        check(!model.simulatorRunning && !model.simulatorTargetOverrideActive &&
              model.effectiveManualIP == "10.12.34.2" && model.effectiveProtocolKind == .mrc &&
              model.effectiveClientConfigurationForTest.manualIP == "10.12.34.2",
              "#543(4a): 缺少目录时原设置与 DSClient 配置不变")

        resolverResult = .failure(.simulatorNotBundled("/tmp/missing/MatchSticksDriverStaionSim"))
        check(model.startBuiltInSimulator() == .simulatorNotBundled,
              "#543(4b): 应用包不含模拟器返回明确失败")
        check(!model.simulatorRunning && model.effectiveManualIP == "10.12.34.2" &&
              model.effectiveProtocolKind == .mrc,
              "#543(4b): 缺少模拟器二进制时原设置不变")

        resolverResult = .success(fakeURL)
        check(model.startBuiltInSimulator() == .launchFailed,
              "#543(4c): 进程启动抛错返回 launchFailed")
        check(failingProcess.launchCount == 1 && !model.simulatorRunning && !model.simulatorTargetOverrideActive &&
              model.manualIP == "10.12.34.2" && model.effectiveManualIP == "10.12.34.2" &&
              model.effectiveProtocolKind == .mrc && draft.targetText == "10.12.34.2" &&
              suite.string(forKey: "matchsticks.manualIP") == "10.12.34.2" &&
              suite.string(forKey: "matchsticks.protocolKind") == "mrc",
              "#543(4c): 启动失败时界面草稿、内存、DSClient 与持久化设置全部不变")
    }

    // MARK: 5. 模拟器异常结束（含运行中使能 / Practice 下的安全清场）
    do {
        let (_, suite) = makeTempSuite("unexpected-exit")
        let proc = FakeSimulatorProcess()
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in proc },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.practiceCountdownSpeech = CountdownSpeechSpy()
        model.teamNumber = 2590
        let draft = ConnectionDraft()
        draft.load(from: model)

        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(5): 启动模拟器进入临时回环目标")
        model.commState = .connected(host: "127.0.0.1")
        model.robotStatus.enabled = true
        model.setEnabled(true)
        check(model.enabled && model.latestPublishedSnapshotEnabled,
              "#543(5): 模拟器会话已使能（模拟崩溃前最坏工况）")

        proc.simulateExit(status: 9)
        draft.load(from: model)

        check(!model.simulatorRunning && !model.simulatorTargetOverrideActive,
              "#543(5): 模拟器异常退出后立即更新运行与覆盖状态")
        check(!model.enabled && !model.latestPublishedSnapshotEnabled && !model.practiceActive,
              "#543(5): 模拟器异常退出切回真实目标前先强制失能并发布失能快照")
        check(!model.commConnected && !model.robotStatus.enabled,
              "#543(5): 切回真实目标前清除模拟器陈旧连接与使能遥测")
        check(model.effectiveManualIP.isEmpty &&
              model.effectiveClientConfigurationForTest.manualIP == nil &&
              model.effectiveClientConfigurationForTest.teamNumber == 2590 &&
              draft.targetText == "2590" &&
              suite.object(forKey: "matchsticks.manualIP") == nil,
              "#543(5): 模拟器异常退出后自动恢复队号 2590 且无 127.0.0.1 残留")
        check(controller.statusMessage == tx("模拟器已退出，已恢复原连接设置。"),
              "#543(5): 状态提示明确反映异常退出与设置恢复")
    }

    // MARK: 6. 模拟器运行时正常退出应用（及崩溃重启）并重新启动
    do {
        let (suiteName, suite) = makeTempSuite("app-quit-relaunch")
        let proc = FakeSimulatorProcess()
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in proc },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 4321
        model.protocolKind = .mrc
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(6): 启动模拟器进入临时回环目标")
        check(model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1",
              "#543(6): 退出前 DSClient 目标为 127.0.0.1")

        // 退出应用：只终止模拟器与清理内存，绝不调用 DSClient 切去搜索真实机器人
        model.handleAppWillTerminate()
        check(proc.terminateCount == 1 && !model.simulatorRunning && !model.simulatorTargetOverrideActive,
              "#543(6): 应用退出时终止内置模拟器并释放会话")
        check(model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1",
              "#543(6): 应用退出期间不启动新的真实机器人连接")
        // 退出后迟到的进程回调也必须被忽略
        proc.simulateExit(status: 15)
        check(model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1",
              "#543(6): 应用退出后迟到的模拟器回调不触发新连接")

        // 模拟重新启动应用：新 DSModel 读取同一个 UserDefaults suite
        let relaunchedSuite = UserDefaults(suiteName: suiteName)!
        let relaunchedModel = DSModel(
            settingsDefaults: relaunchedSuite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap()
        )
        relaunchedModel.loadPersistedSettings()
        let relaunchedDraft = ConnectionDraft()
        relaunchedDraft.load(from: relaunchedModel)
        check(relaunchedModel.teamNumber == 4321 &&
              relaunchedModel.manualIP.isEmpty &&
              relaunchedModel.effectiveManualIP.isEmpty &&
              relaunchedModel.protocolKind == .mrc &&
              relaunchedDraft.targetText == "4321" &&
              relaunchedDraft.protocolKind == .mrc &&
              relaunchedModel.effectiveClientConfigurationForTest.manualIP == nil &&
              relaunchedModel.effectiveClientConfigurationForTest.teamNumber == 4321,
              "#543(6): 重启应用后自动恢复原队号 4321 与 mrc，无任何 127.0.0.1 残留")
    }

    // MARK: 7. 用户在模拟器运行时主动修改并应用连接设置（含切回原队号、仅改 Radio IP、WebUI 修改）
    do {
        let (_, suite) = makeTempSuite("user-override")
        var spawned: [FakeSimulatorProcess] = []
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in
                let p = FakeSimulatorProcess()
                spawned.append(p)
                return p
            },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 2590
        model.manualIP = ""
        let draft = ConnectionDraft()

        // 7a: 仅修改 Radio IP 不误把 127.0.0.1 写入持久化，也不剥夺模拟器临时目标所有权
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(7a): 启动模拟器")
        draft.load(from: model)
        draft.radioIPText = "192.168.10.1"
        check(draft.hasChanges(comparedTo: model) && draft.apply(to: model),
              "#543(7a): 仅改 Radio IP 应用成功")
        check(model.simulatorTargetOverrideActive && model.effectiveManualIP == "127.0.0.1" &&
              model.manualIP.isEmpty && suite.object(forKey: "matchsticks.manualIP") == nil &&
              model.manualRadioIP == "192.168.10.1",
              "#543(7a): 仅改 Radio IP 时不误持久化 127.0.0.1 且保留模拟器临时目标")

        // 7b: 用户输入新的机器人 IP 并应用 → 模拟器停止时不得覆盖用户新选择
        draft.load(from: model)
        draft.targetText = "10.99.88.2"
        check(draft.hasChanges(comparedTo: model) && draft.apply(to: model),
              "#543(7b): 模拟器运行期间应用新机器人 IP 成功")
        check(!model.simulatorTargetOverrideActive && model.simulatorRunning &&
              model.manualIP == "10.99.88.2" && model.effectiveManualIP == "10.99.88.2" &&
              model.effectiveClientConfigurationForTest.manualIP == "10.99.88.2" &&
              suite.string(forKey: "matchsticks.manualIP") == "10.99.88.2",
              "#543(7b): 用户新目标立即接管并持久化")
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: false),
              "#543(7b): 停止模拟器时不覆盖用户新目标")
        check(model.manualIP == "10.99.88.2" && model.effectiveManualIP == "10.99.88.2" &&
              model.effectiveClientConfigurationForTest.manualIP == "10.99.88.2" &&
              suite.string(forKey: "matchsticks.manualIP") == "10.99.88.2",
              "#543(7b): 停止后完整保留用户主动应用的 10.99.88.2")

        // 7c: 模拟器运行期间用户显式切回自己原本的队号（2590）并应用
        model.manualIP = ""
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(7c): 再次以队号 2590 启动模拟器")
        draft.load(from: model)
        draft.targetText = "2590"
        check(draft.hasChanges(comparedTo: model),
              "#543(7c): 模拟器运行中输入原队号 2590 仍识别为变更")
        check(draft.apply(to: model), "#543(7c): 应用原队号 2590 成功")
        check(!model.simulatorTargetOverrideActive && model.effectiveManualIP.isEmpty &&
              model.effectiveClientConfigurationForTest.manualIP == nil &&
              model.effectiveClientConfigurationForTest.teamNumber == 2590,
              "#543(7c): 立即退出模拟器临时目标并切回队号 2590 自动模式")
        // 此时后台未使用的模拟器进程若自行退出，不得干扰已切回的真实机器人使能状态
        model.commState = .connected(host: "10.25.90.2")
        model.setEnabled(true)
        spawned.last?.simulateExit(status: 0)
        check(!model.simulatorRunning && model.enabled && model.commConnected &&
              model.effectiveManualIP.isEmpty,
              "#543(7c): 失去覆盖所有权的后台模拟器退出不干扰当前真实机器人会话")
        model.setEnabled(false)
        model.commState = .searching

        // 7d: WebUI 写入 manualIP 同样接管所有权
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(7d): 启动模拟器用于 WebUI 覆盖测试")
        check(model.applyWebSetting(key: "manualIP", value: "10.77.66.2") == nil,
              "#543(7d): WebUI 写入新 manualIP 成功")
        check(!model.simulatorTargetOverrideActive && model.effectiveManualIP == "10.77.66.2",
              "#543(7d): WebUI 写入释放模拟器临时覆盖")
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: false) &&
              model.effectiveManualIP == "10.77.66.2",
              "#543(7d): 停止模拟器保留 WebUI 写入的 10.77.66.2")
    }

    // MARK: 8. 连续多次启动/停止与重复点击幂等
    do {
        let (_, suite) = makeTempSuite("rapid-toggle")
        var spawned: [FakeSimulatorProcess] = []
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in
                let p = FakeSimulatorProcess()
                spawned.append(p)
                return p
            },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 3456

        check(model.stopBuiltInSimulator() == .notRunning,
              "#543(8): 未启动时重复停止安全空操作")
        for cycle in 1...5 {
            check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
                  "#543(8): 第 \(cycle) 轮启动成功")
            check(model.startBuiltInSimulator() == .alreadyRunning,
                  "#543(8): 第 \(cycle) 轮重复点击启动不重复拉起进程")
            check(model.effectiveManualIP == "127.0.0.1" && suite.object(forKey: "matchsticks.manualIP") == nil,
                  "#543(8): 第 \(cycle) 轮临时目标生效且持久化干净")
            check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
                  "#543(8): 第 \(cycle) 轮停止成功")
            check(model.stopBuiltInSimulator() == .notRunning,
                  "#543(8): 第 \(cycle) 轮重复点击停止安全空操作")
            check(model.effectiveManualIP.isEmpty && model.teamNumber == 3456 &&
                  model.effectiveClientConfigurationForTest.manualIP == nil,
                  "#543(8): 第 \(cycle) 轮停止后准确恢复队号 3456 自动模式")
        }
        check(spawned.count == 5 && spawned.allSatisfy { $0.launchCount == 1 && $0.terminateCount == 1 },
              "#543(8): 5 轮快速切换精确启停 5 个进程无泄漏")
    }

    // MARK: 9. 页面切换后的状态一致性与 SwiftUI 布局渲染（窄窗 / 正常窗 / 双语）
    do {
        let (_, suite) = makeTempSuite("nav-consistency")
        let proc = FakeSimulatorProcess()
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in proc },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 2590
        let draft = ConnectionDraft()
        draft.load(from: model)

        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(9): 启动模拟器")
        // 模拟切去别的页面时未编辑的草稿自动跟上，编辑中的草稿保持不丢
        draft.load(from: model)
        check(draft.targetText == "127.0.0.1" && !draft.userEdited,
              "#543(9): 返回连接页时未编辑草稿显示 127.0.0.1")
        // 在别页期间模拟器自然退出
        proc.simulateExit(status: 0)
        if !draft.userEdited { draft.load(from: model) }
        check(!model.simulatorRunning && draft.targetText == "2590" &&
              model.builtInSimulator.statusMessage == tx("模拟器已退出，已恢复原连接设置。"),
              "#543(9): 在其他页面期间模拟器退出，返回连接页时状态、输入框与反馈全部一致")

        // 用户未应用的输入在切页返回后继续保留
        draft.targetText = "10.1.2.3"
        check(draft.userEdited && draft.hasChanges(comparedTo: model),
              "#543(9): 未应用草稿保持 userEdited 标记")
        if !draft.userEdited { draft.load(from: model) }
        check(draft.targetText == "10.1.2.3",
              "#543(9): 页面返回时不覆盖用户正在编辑的未应用草稿")

        // 窄窗（最小尺寸 1040×740）与正常窗（1280×840）中英文真实离屏布局验证（覆盖空闲与模拟器运行中双态）
        let updates = UpdateCenter()
        let windowFlow = DriverStationWindowFlow()
        let setupBefore = RootView(model: model, updates: updates, windowFlow: windowFlow, initialPage: .setup)
        check(windowRenderedBitmap(setupBefore, width: 1040, height: 740) != nil,
              "#543(9): 窄窗口 1040×740 连接页（空闲态）正常渲染")
        check(windowRenderedBitmap(setupBefore, width: 1280, height: 840) != nil,
              "#543(9): 正常窗口 1280×840 连接页（空闲态）正常渲染")

        let runningController = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in FakeSimulatorProcess() },
            dispatchTermination: dispatcher.dispatcher
        )
        let runningModel = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: false,
            globalStopTap: TestStopTap(),
            builtInSimulator: runningController
        )
        runningModel.teamNumber = 2590
        _ = runningModel.startBuiltInSimulator()
        runningModel.commState = .connected(host: "127.0.0.1")
        let setupRunning = RootView(model: runningModel, updates: updates, windowFlow: windowFlow, initialPage: .setup)
        check(windowRenderedBitmap(setupRunning, width: 1040, height: 740) != nil,
              "#543(9): 窄窗口 1040×740 连接页（模拟器运行中）正常渲染")
        check(windowRenderedBitmap(setupRunning, width: 1280, height: 840) != nil,
              "#543(9): 正常窗口 1280×840 连接页（模拟器运行中）正常渲染")

        let prevLang = LanguageManager.shared.mode
        defer { LanguageManager.shared.setMode(prevLang) }
        LanguageManager.shared.setMode(.english)
        check(windowRenderedBitmap(setupBefore, width: 1040, height: 740) != nil,
              "#543(9): 英文窄窗口 1040×740 连接页（空闲态）正常渲染")
        check(windowRenderedBitmap(setupRunning, width: 1040, height: 740) != nil,
              "#543(9): 英文窄窗口 1040×740 连接页（模拟器运行中）正常渲染")
        _ = runningModel.stopBuiltInSimulator()
    }

    // MARK: 10. 旧进程退出回调迟到不得覆盖新模拟器会话
    do {
        let (_, suite) = makeTempSuite("stale-callback")
        var spawned: [FakeSimulatorProcess] = []
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in
                let p = FakeSimulatorProcess()
                spawned.append(p)
                return p
            },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.teamNumber = 2590

        // 启动会话 1 → 停止（旧进程尚未回传退出）→ 立即启动会话 2
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(10): 启动会话 1")
        let proc1 = spawned[0]
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
              "#543(10): 停止会话 1（旧回调尚未到达）")
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(10): 立即启动会话 2")
        let proc2 = spawned[1]
        let session2Message = controller.statusMessage

        // 此时会话 1 的退出回调迟到
        proc1.simulateExit(status: 15)

        check(model.simulatorRunning && model.simulatorTargetOverrideActive &&
              proc2.terminateCount == 0 && proc2.isRunning,
              "#543(10): 旧进程迟到回调不得关闭新会话或清除新会话的临时覆盖")
        check(model.effectiveManualIP == "127.0.0.1" &&
              model.effectiveClientConfigurationForTest.manualIP == "127.0.0.1" &&
              controller.statusMessage == session2Message,
              "#543(10): 旧进程迟到回调不得篡改新会话目标或状态提示")

        // 会话 2 真正退出时照常恢复
        proc2.simulateExit(status: 0)
        check(!model.simulatorRunning && !model.simulatorTargetOverrideActive &&
              model.effectiveManualIP.isEmpty &&
              model.effectiveClientConfigurationForTest.manualIP == nil,
              "#543(10): 会话 2 正常退出时准确恢复队号 2590")
    }

    // MARK: 11. 连接设置被安全锁定时不能绕过限制（使能 / 远端使能回传 / Practice / AI 锁定 + 急停不解）
    do {
        let (_, suite) = makeTempSuite("safety-lock")
        var spawned: [FakeSimulatorProcess] = []
        let dispatcher = QueuedTerminationDispatcher()
        let controller = BuiltInSimulatorController(
            executableResolver: { .success(fakeURL) },
            processFactory: { _ in
                let p = FakeSimulatorProcess()
                spawned.append(p)
                return p
            },
            dispatchTermination: dispatcher.dispatcher
        )
        let model = DSModel(
            settingsDefaults: suite,
            persistenceEnabled: true,
            globalStopTap: TestStopTap(),
            builtInSimulator: controller
        )
        model.practiceCountdownSpeech = CountdownSpeechSpy()
        model.teamNumber = 2590
        let draft = ConnectionDraft()
        draft.load(from: model)
        draft.targetText = "10.1.1.2"

        // 11a: 本地使能锁定启动与应用
        model.commState = .connected(host: "10.25.90.2")
        model.setEnabled(true)
        check(model.uiConnectionEditingLocked, "#543(11a): 本地使能触发连接编辑锁")
        check(model.startBuiltInSimulator() == .blockedBySafetyLock && spawned.isEmpty,
              "#543(11a): 使能状态下禁止启动模拟器")
        check(!draft.apply(to: model) && model.manualIP.isEmpty,
              "#543(11a): 使能状态下 ConnectionDraft.apply 不可绕过安全锁")
        model.setEnabled(false)

        // 11b: 机器人回传 enabled=true 锁定启动与应用
        model.robotStatus.enabled = true
        check(model.uiConnectionEditingLocked, "#543(11b): 远端使能回传触发连接编辑锁")
        check(model.startBuiltInSimulator() == .blockedBySafetyLock && spawned.isEmpty,
              "#543(11b): 远端使能回传下禁止启动模拟器")
        check(!draft.apply(to: model), "#543(11b): 远端使能回传下禁止应用连接设置")
        model.robotStatus.enabled = false

        // 11c: Practice 期间锁定启动与应用
        model.startPractice()
        check(model.practiceActive && model.uiConnectionEditingLocked,
              "#543(11c): Practice 期间触发连接编辑锁")
        check(model.startBuiltInSimulator() == .blockedBySafetyLock && spawned.isEmpty,
              "#543(11c): Practice 期间禁止启动模拟器")
        check(!draft.apply(to: model), "#543(11c): Practice 期间禁止应用连接设置")
        model.aStop()

        // 11d: 模拟器运行中使能时锁定停止模拟器
        model.commState = .searching
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(11d): 未锁定时允许启动模拟器")
        model.commState = .connected(host: "127.0.0.1")
        model.setEnabled(true)
        check(model.stopBuiltInSimulator() == .blockedBySafetyLock &&
              model.simulatorRunning && spawned[0].terminateCount == 0,
              "#543(11d): 模拟器使能中禁止手动停止模拟器并切换目标")
        model.setEnabled(false)
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
              "#543(11d): 失能解锁后允许正常停止模拟器")

        // 11e: 急停锁存状态在启停模拟器与目标恢复后不得被静默解除，也不得自动使能
        model.triggerEstop()
        check(model.estopEngaged && !model.canEnable, "#543(11e): 急停已锁存")
        check(model.startBuiltInSimulator() == .started(appliedTemporaryOverride: true),
              "#543(11e): 失能状态下启动模拟器")
        check(model.estopEngaged && !model.enabled && !model.canEnable,
              "#543(11e): 启动模拟器不解除急停且不使能")
        check(model.stopBuiltInSimulator() == .stopped(restoredTemporaryOverride: true),
              "#543(11e): 停止模拟器恢复目标")
        check(model.estopEngaged && !model.enabled && !model.canEnable &&
              !model.latestPublishedSnapshotEnabled,
              "#543(11e): 恢复目标不解除急停且不产生自动使能")
    }

    // MARK: 12. SetupView 源码结构守卫（无旧 simProcess 绑定残留，使用 DSModel 统一所有权）
    do {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let setupSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
            "Sources/MatchSticksDriverStaion/Views/SetupView.swift"), encoding: .utf8)) ?? ""
        let appSource = (try? String(contentsOf: repositoryRoot.appendingPathComponent(
            "Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift"), encoding: .utf8)) ?? ""
        check(!setupSource.contains("simProcess") && !appSource.contains("simProcess"),
              "#543(12): 模拟器进程所有权已从视图层迁出至 DSModel / BuiltInSimulatorController")
        check(setupSource.contains("model.startBuiltInSimulator()") &&
              setupSource.contains("model.stopBuiltInSimulator()") &&
              setupSource.contains("model.effectiveManualIP") &&
              setupSource.contains("model.effectiveProtocolKind"),
              "#543(12): SetupView 通过统一模型接口控制模拟器并同步生效目标")
    }
}
