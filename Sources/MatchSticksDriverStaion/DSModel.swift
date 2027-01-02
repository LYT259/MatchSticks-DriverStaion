import SwiftUI
import DSCore
import Darwin

// MARK: - 线程安全盒子：测试失能回调（主线程写、控制环/IPC 线程读，避免跨 actor 访问）

final class DisableSenderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sender: (() -> Void)?

    func set(_ value: (() -> Void)?) {
        lock.lock(); sender = value; lock.unlock()
    }

    func get() -> (() -> Void)? {
        lock.lock(); defer { lock.unlock() }
        return sender
    }
}

final class HeartbeatBox: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: () -> TimeInterval
    private var lastBeat: TimeInterval
    private var lastStallAt: TimeInterval = -.infinity

    static func defaultMonotonicClock() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    init(clock: @escaping () -> TimeInterval = HeartbeatBox.defaultMonotonicClock) {
        self.clock = clock
        self.lastBeat = clock()
    }

    func beat() {
        var stallMS: Int?
        let now = clock()
        lock.lock()
        // 主线程停滞探针（Diag 输出开启时生效）：心跳本应 10ms 一跳，
        // 间隔超过 100ms 说明主队列/主线程被阻塞过——记录实际停滞毫秒数。
        // 使用单调时钟，避免系统墙钟回拨/校时触发虚假停顿或误触看门狗。
        let gap = now - lastBeat
        if gap > 0.1 {
            stallMS = Int(gap * 1000)
            lastStallAt = now
        }
        lastBeat = now
        lock.unlock()
        // 探针写盘在锁外执行：持锁做文件 I/O 会拖住 ageSeconds()——控制环 20ms
        // 队列每个控制包都在读它，锁内写盘等于把 UI 停滞转嫁给控制环。
        if let stallMS, Diag.enabled {
            Diag.write("UI stall \(stallMS)ms")
        }
    }

    func ageSeconds() -> Double {
        let now = clock()
        lock.lock(); defer { lock.unlock() }
        return max(0, now - lastBeat)
    }

    /// 主线程平稳度只读快照（仅供 E2E 使能探针避开冷启动/负载尖峰；看门狗仍只看 ageSeconds()）。
    func quietState() -> (beatAge: TimeInterval, sinceLastStall: TimeInterval) {
        let now = clock()
        lock.lock()
        defer { lock.unlock() }
        let sinceStall = lastStallAt.isFinite ? max(0, now - lastStallAt) : .infinity
        return (max(0, now - lastBeat), sinceStall)
    }
}

/// 逐包发送时序的双缓冲后台写器（仅显式设置 `MATCHSTICKS_DRIVER_STAION_PACKET_TRACE_FILE` 时启用）。
/// 控制环线程只做 O(1) 内存追加，每秒在 `.utility` 队列交换缓冲并落盘，绝不在控制环线程做文件 I/O。
final class PacketTimingTraceWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var front: [DSClient.PacketTiming] = []
    private var back: [DSClient.PacketTiming] = []
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.tx-trace", qos: .utility)
    private var handle: FileHandle?
    private var timer: DispatchSourceTimer?
    private var closed = false

    init?(path: String) {
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: path) else { return nil }
        self.handle = handle
        front.reserveCapacity(128)
        back.reserveCapacity(128)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in self?.drainOnQueue() }
        timer.resume()
        self.timer = timer
    }

    func record(_ timing: DSClient.PacketTiming) {
        lock.lock()
        if !closed && front.count < 4096 {
            front.append(timing)
        }
        lock.unlock()
    }

    func flushAndClose() {
        queue.sync {
            timer?.cancel()
            timer = nil
            drainOnQueue()
            lock.lock()
            closed = true
            front.removeAll(keepingCapacity: false)
            lock.unlock()
            try? handle?.close()
            handle = nil
        }
    }

    private func drainOnQueue() {
        lock.lock()
        swap(&front, &back)
        lock.unlock()
        guard !back.isEmpty, let handle else {
            back.removeAll(keepingCapacity: true)
            return
        }
        var output = ""
        output.reserveCapacity(back.count * 160)
        for item in back {
            output += String(
                format: "{\"seq\":%u,\"tickStart\":%.6f,\"beforeSend\":%.6f,\"afterSend\":%.6f,\"tickEnd\":%.6f,\"snapshotWaitMs\":%.3f,\"bindMs\":%.3f,\"heartbeatAgeMs\":%.3f}\n",
                item.seq, item.tickStart, item.beforeSend, item.afterSend, item.tickEnd,
                item.snapshotWaitMs, item.bindMs, item.heartbeatAgeMs
            )
        }
        back.removeAll(keepingCapacity: true)
        do {
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data(output.utf8))
        } catch {
            lock.lock()
            closed = true
            front.removeAll(keepingCapacity: false)
            lock.unlock()
            timer?.cancel()
            timer = nil
            try? handle.close()
            self.handle = nil
        }
    }

    deinit {
        timer?.cancel()
        try? handle?.close()
    }
}

// MARK: 诊断输出（log() 在 MainActor、心跳探针在主队列、测试线程均可能调用；写器自身线程安全）
enum Diag {
    /// 事件日志镜像到 stderr（性能测量 / E2E 验证用；默认关闭，行为零差异）
    static let toStderr = DSEnvironment.isEnabled("LOG_STDERR")
    /// 写入指定文件（open 启动的 GUI 无 stderr 可读时用；常驻 O_APPEND 句柄，懒打开）
    static let filePath = DSEnvironment.string("LOG_FILE")
    static var enabled: Bool { toStderr || ensureFileOutput() }

    private static let writerLock = NSLock()
    private static var fileFD: Int32 = -1
    private static var bootstrapped = false

    /// 切换输出文件为常驻 O_APPEND 句柄（每行一次原子 write(2)，不再逐行 open/seek/close）。
    /// 返回 false = 打开失败（输出保持原目标不变）。
    @discardableResult
    static func setFileOutput(path: String) -> Bool {
        writerLock.lock(); defer { writerLock.unlock() }
        return openFileOutputLocked(path)
    }

    /// 测试收尾：关闭测试注入的诊断文件句柄，避免影响后续用例。
    static func clearFileOutputForTest() {
        writerLock.lock(); defer { writerLock.unlock() }
        if fileFD >= 0 {
            close(fileFD)
            fileFD = -1
        }
        bootstrapped = false
    }

    /// 环境变量目标只在首次查询时打开一次（失败不逐行重试）
    private static func ensureFileOutput() -> Bool {
        writerLock.lock(); defer { writerLock.unlock() }
        if !bootstrapped {
            bootstrapped = true
            if let path = filePath { _ = openFileOutputLocked(path) }
        }
        return fileFD >= 0
    }

    private static func openFileOutputLocked(_ path: String) -> Bool {
        if fileFD >= 0 {
            close(fileFD)
            fileFD = -1
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        guard fd >= 0 else { return false }
        fileFD = fd
        return true
    }

    static func write(_ line: String) {
        if toStderr {
            try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
        }
        guard ensureFileOutput() else { return }
        writerLock.lock()
        defer { writerLock.unlock() }
        let fd = fileFD
        guard fd >= 0 else { return }
        let data = Data((line + "\n").utf8)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 { offset += n }
                else if errno == EINTR { continue }
                else { break }
            }
        }
    }
}

// MARK: radio 探测目标盒（主线程写目标，probe 队列读——hostProvider 不跨线程读 MainActor 状态）

final class RadioTargetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var target: (host: String, port: UInt16)?
    func set(_ target: (host: String, port: UInt16)?) { lock.lock(); self.target = target; lock.unlock() }
    func get() -> (host: String, port: UInt16)? { lock.lock(); defer { lock.unlock() }; return target }
}

// MARK: - DSModel：应用层唯一状态源（@MainActor + @Observable）

@MainActor
@Observable
final class DSModel {
    static let isAutoSim = DSEnvironment.isEnabled("AUTO_SIM")
    /// 安全链级后台活动断言（#400）：仅传 `.latencyCritical`（0xFF00000000）不包含防 App Nap 的
    /// 用户主动位（0x00FFFFFF），窗口隐藏约 24 秒后 macOS 仍会把整个进程压到 Background 优先级（PRI=4T）。
    /// 组合 `.userInitiatedAllowingIdleSystemSleep` 与 `.latencyCritical` 既保持正常空闲睡眠能力，
    /// 又彻底阻止后台降权与定时器合并。
    static let controlLoopActivityOptions: ProcessInfo.ActivityOptions = [
        .userInitiatedAllowingIdleSystemSleep,
        .latencyCritical,
    ]
    let shortcuts: ShortcutManager
    var globalEstopReady: Bool { shortcuts.isReady }
    /// log() 时间戳 formatter：创建一次复用（每次新建 DateFormatter 约 1ms，
    /// 消息高峰期会放大主线程负担）
    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// 设置域解析：非空有效的 `MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE`
    /// （旧 `MATCHSTICKS_DRIVER_STATION_` / `MATCHSTICKS_DS_` / `GHDS_` 前缀兼容）
    /// → 独立 UserDefaults suite（测试 / 并行会话隔离），否则标准域。
    /// 无效名字（UserDefaults 拒绝创建）同样回退标准域。
    nonisolated static func resolvedSettingsDefaults(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UserDefaults {
        let name = (DSEnvironment.string("SETTINGS_SUITE", environment: environment) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let defaults = UserDefaults(suiteName: name) else {
            return .standard
        }
        return defaults
    }

    /// `DSModel()` 保持原行为（环境变量解析设置域，AUTO_SIM 禁用持久化）。
    /// 测试可注入临时 suite 与持久化开关；manualIP 等写入必须真实经过 didSet。
    init(
        settingsDefaults: UserDefaults? = nil,
        persistenceEnabled: Bool? = nil,
        globalStopTap: GlobalStopTap? = nil,
        configureAppIcon: ((AppIconCenter) -> Void)? = nil,
        transportStartedForTest: Bool = false,
        nt4Server: NT4Server = NT4Server(port: 6767),
        nt4ServerStartForTest: (() -> Void)? = nil,
        client: DSClient = DSClient(),
        aiConfiguration: AIDesktopConfiguration? = nil,
        builtInSimulator: BuiltInSimulatorController? = nil
    ) {
        self.client = client
        self.aiHost = AIDesktopHost(configuration: aiConfiguration ?? AIDesktopConfiguration())
        self.builtInSimulator = builtInSimulator ?? BuiltInSimulatorController()
        shortcuts = ShortcutManager(tap: globalStopTap ?? SessionStopTap())
        settings = SettingsStore(defaults: settingsDefaults ?? Self.resolvedSettingsDefaults())
        persistenceAllowed = persistenceEnabled ?? !Self.isAutoSim
        started = transportStartedForTest
        self.nt4Server = nt4Server
        self.nt4ServerStartForTest = nt4ServerStartForTest
        configureAppIcon?(appIconCenter)
        restoreIconPreferences()
        shortcuts.model = self
        wireBuiltInSimulator()
        wireAIHostAndClient()
    }

    deinit {
        estopAudioWorker.invalidate()
    }

    private func wireClientControlCallbacks() {
        client.snapshotProvider = { [weak aiHost] in aiHost?.currentControlSnapshot() ?? DSClient.Snapshot() }
        client.desktopFrameSent = { [weak aiHost] ids, sticks in aiHost?.recordTransmittedFrame(ids, joysticks: sticks) }
        client.heartbeatAge = { [heartbeatBox] in heartbeatBox.ageSeconds() }
        client.eventHandler = { [weak self, weak aiHost] event in
            let model = self
            let ack = aiHost?.handleClientEventSynchronously(event, expectMainActorAck: model != nil)
            guard let model else { return }
            Task { @MainActor in
                model.handle(event)
                if let ack { aiHost?.acknowledgeClientEventFromMainActor(ack) }
            }
        }
    }

    private func wireAIHostAndClient() {
        let clientRef = client
        let senderBox = disableSenderBox
        aiHost.disableFlusher = { [weak clientRef] in
            if let sender = senderBox.get() {
                sender()
            } else {
                clientRef?.sendDisableNow()
            }
        }
        aiHost.onStateChange = { [weak self] in
            Task { @MainActor in
                self?.syncStateFromAIHost()
            }
        }
        wireClientControlCallbacks()
        aiHost.updateContextFromMainActor(aiMirrorState)
        aiState = aiHost.currentUISnapshot()
    }

    // MARK: 连接与配置

    let builtInSimulator: BuiltInSimulatorController
    @ObservationIgnored private var isBatchUpdatingConnectionSettings = false
    @ObservationIgnored private var isLoadingPersistedSettings = false

    var effectiveManualIP: String { builtInSimulator.targetOverride?.manualIP ?? manualIP }
    var effectiveProtocolKind: DSClient.ProtocolKind { builtInSimulator.targetOverride?.protocolKind ?? protocolKind }
    var simulatorRunning: Bool { builtInSimulator.isRunning }
    var simulatorTargetOverrideActive: Bool { builtInSimulator.targetOverride != nil }
    var effectiveClientConfigurationForTest: DSClient.Configuration { client.configurationSnapshot }

    private func wireBuiltInSimulator() {
        builtInSimulator.onBeforeRestoreTarget = { [weak self] reason in
            self?.disarmBeforeSimulatorTargetRestore(reason: reason)
        }
        builtInSimulator.onEffectiveTargetChanged = { [weak self] in
            self?.applyEffectiveConnectionTargetChange()
        }
        builtInSimulator.onLog = { [weak self] line in
            self?.log(line)
        }
    }

    @discardableResult
    func startBuiltInSimulator() -> BuiltInSimulatorStartResult {
        builtInSimulator.start(
            connectionEditingLocked: uiConnectionEditingLocked,
            savedManualIP: manualIP,
            savedProtocolKind: protocolKind
        )
    }

    @discardableResult
    func stopBuiltInSimulator() -> BuiltInSimulatorStopResult {
        builtInSimulator.stop(connectionEditingLocked: uiConnectionEditingLocked)
    }

    /// 原子应用连接页面设置：遵守安全编辑锁；若仅修改 Radio IP，不误把模拟器临时 127.0.0.1 写入持久化。
    @discardableResult
    func applyConnectionSettings(
        target: ConnectionDraft.Target,
        protocolKind nextProtocolKind: DSClient.ProtocolKind,
        radioTarget: ConnectionDraft.RadioTarget
    ) -> Bool {
        guard !uiConnectionEditingLocked else { return false }

        let activeManualIP = effectiveManualIP
        let targetChanged: Bool
        switch target {
        case .team(let team):
            targetChanged = team != teamNumber || !activeManualIP.isEmpty
        case .manualIP(let ip):
            targetChanged = ip != activeManualIP
        }
        let protocolChanged = nextProtocolKind != effectiveProtocolKind

        isBatchUpdatingConnectionSettings = true
        defer { isBatchUpdatingConnectionSettings = false }

        var clientNeedsSync = false
        var protocolNeedsUpdate = false

        if targetChanged || protocolChanged {
            if builtInSimulator.relinquishTargetOverride() {
                clientNeedsSync = true
                protocolNeedsUpdate = true
            }
            switch target {
            case .team(let team):
                if teamNumber != team {
                    teamNumber = team
                    clientNeedsSync = true
                }
                if !manualIP.isEmpty {
                    manualIP = ""
                    clientNeedsSync = true
                }
            case .manualIP(let ip):
                if manualIP != ip {
                    manualIP = ip
                    clientNeedsSync = true
                }
            }
            if protocolKind != nextProtocolKind {
                protocolKind = nextProtocolKind
                clientNeedsSync = true
                protocolNeedsUpdate = true
            }
        }

        switch radioTarget {
        case .automatic:
            if !manualRadioIP.isEmpty { manualRadioIP = "" }
        case .manualIP(let ip):
            if manualRadioIP != ip { manualRadioIP = ip }
        }

        if clientNeedsSync {
            syncClientConfig()
        }
        if protocolNeedsUpdate && started {
            configureMRCTransportIfNeeded()
        }
        return true
    }

    /// 从内置模拟器临时目标切回机器人目标前的安全清场：
    /// 先失能、中止练习与 AI 控制并发布失能快照，再清除模拟器陈旧连接/遥测状态，绝不继承到真实目标。
    private func disarmBeforeSimulatorTargetRestore(reason: String) {
        let wasRunning = enabled || practiceActive
        let wasAI = aiEngaged
        if wasAI {
            aiHost.stopFromMainActor(reason: reason, estop: estopEngaged, pauseAI: true, flushNow: true)
        }
        if practiceActive {
            cancelPracticeForSafetyStop()
        }
        if enabled {
            setEnabled(false, soundSource: .automatic, endContext: (.autoDisable, reason))
        } else if wasRunning || wasAI {
            pollAndPublishSnapshot()
        }
        if commConnected {
            robotStatus.enabled = false
            commState = .searching
            clearRotatingTelemetry()
            permissionMonitor.record(commState: .searching)
            recordSessionLink(.searching)
        }
        if wasAI {
            refreshAIState()
        }
    }

    private func applyEffectiveConnectionTargetChange() {
        e2eSessionGeneration &+= 1
        protectActiveStopGate()
        syncClientConfig()
        if started { configureMRCTransportIfNeeded() }
    }

    var teamNumber: Int = 0 {
        didSet {
            settings.set("teamNumber", teamNumber)
            updateRadioTarget()
            guard !isBatchUpdatingConnectionSettings else { return }
            if !isLoadingPersistedSettings {
                _ = builtInSimulator.relinquishTargetOverride()
            }
            syncClientConfig()
        }
    }
    var manualIP: String = "" {
        didSet {
            e2eSessionGeneration &+= 1
            // A probe's enable must never follow a reconfiguration, even if TCC is granted.
            if (enabled || practiceActive), oldValue != manualIP,
               Self.isAutoSimLoopbackDestination(autoSim: Self.isAutoSim, configuredHost: oldValue, link: commState) {
                setEnabled(false)
            }
            protectActiveStopGate()
            // AUTO_SIM / 禁用持久化的会话仍更新内存与 client 配置，仅跳过落盘
            if persistenceEnabled {
                settings.set("manualIP", manualIP.isEmpty ? nil : manualIP)
            }
            guard !isBatchUpdatingConnectionSettings else { return }
            if !isLoadingPersistedSettings {
                _ = builtInSimulator.relinquishTargetOverride()
            }
            syncClientConfig()
        }
    }
    var manualRadioIP: String = "" {
        didSet {
            if persistenceEnabled {
                settings.set("manualRadioIP", manualRadioIP.isEmpty ? nil : manualRadioIP)
            }
            updateRadioTarget()
        }
    }
    var currentRadioTarget: (host: String, port: UInt16)? {
        RadioProbe.autoTarget(autoSim: Self.isAutoSim, teamNumber: teamNumber, manualIP: manualRadioIP)
    }
    private func updateRadioTarget() {
        radioTargetBox.set(currentRadioTarget)
    }
    /// 已应用手动地址的提示（读 model，不读编辑中的草稿）。
    /// 普通手动地址：自动发现已关闭，仅向该地址发送；
    /// 合法 127/8 且已设队号：明确提示这是本机回环地址，不是真实机器人。
    var appliedManualIPWarning: String? {
        let address = effectiveManualIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        if teamNumber > 0, Self.isLoopbackIPv4(address) {
            return tr("已应用手动地址 %@：该地址指向本机，而非真实机器人；自动发现已关闭，仅向该地址发送。", address)
        }
        return tr("已应用手动地址 %@：自动发现已关闭，仅向该地址发送。", address)
    }

    static func isLoopbackIPv4(_ address: String) -> Bool {
        var addr = in_addr()
        guard !address.utf8.contains(0), inet_pton(AF_INET, address, &addr) == 1 else { return false }
        return UInt32(bigEndian: addr.s_addr) >> 24 == 127
    }

    static func e2eQuitProbeDelay(environment: [String: String], autoSim: Bool, host: String) -> TimeInterval? {
        guard autoSim, isLoopbackIPv4(host),
              let raw = DSEnvironment.currentString("E2E_QUIT_PROBE", environment: environment),
              let seconds = Double(raw), seconds.isFinite, seconds > 2, seconds <= 120 else { return nil }
        return seconds
    }
    var radioReachable = false
    var opModes: [MRCOpModeInfo] = []
    var selectedOpModeHash: UInt64 = 0
    var protocolKind: DSClient.ProtocolKind = .ni {
        didSet {
            settings.set("protocolKind", protocolKind.rawValue)
            guard !isBatchUpdatingConnectionSettings else { return }
            if !isLoadingPersistedSettings {
                _ = builtInSimulator.relinquishTargetOverride()
            }
            syncClientConfig()
            if started { configureMRCTransportIfNeeded() }
        }
    }
    @ObservationIgnored private var started = false
    @ObservationIgnored private var mrcTransportConfigured = false
    @ObservationIgnored private var startInvoked = false   // start() 幂等：多窗口/状态恢复会让 .task 再跑一次
    /// App Nap 抑制令牌（见 start()）：随模型常驻，进程退出即失效，故不调 endActivity
    @ObservationIgnored private var latencyToken: NSObjectProtocol?
    private(set) var watchdogNotFed = false
    @ObservationIgnored private var watchdogMissCount = 0
    var macStatus = MacStatusSnapshot(systemCPUPercent: 0, processMemoryMB: 0)
    var macCPUHistory: [MacCPUHistorySample] = []
    var macGPUHistory: [MacGPUHistorySample] = []
    var macTemperatureHistory: [MacTemperatureHistorySample] = []
    var macBatteryHistory: [MacBatteryHistorySample] = []
    var localNetworkSummary = tr("检测中…")
    let permissionMonitor = PermissionRuntimeMonitor()
    @ObservationIgnored private let networkMonitor = NetworkPathMonitor()
    @ObservationIgnored private let macStatusSampler = MacStatusMonitor.BackgroundSampler()
    @ObservationIgnored private var wpilogWriter: WPILogWriter?
    var commState: DSClient.CommState = .idle {
        didSet {
            e2eSessionGeneration &+= 1
            protectActiveStopGate()
            syncAIContextMirror()
        }
    }
    var watchdogHealthy = true {
        didSet { syncAIContextMirror() }
    }

    /// 遥测显示合并（性能修复 2026-09-27）：应答包 50Hz 到达，逐包写 @Observable 属性
    /// 会让状态栏/安全栏/驾驶页每 20ms 失效重建一次。这里只暂存最新载荷，至少间隔
    /// 100ms 才发布到可观察属性（显示 10Hz 足够）。控制路径不受影响：控制环读的是
    /// snapshotBox（仅操作员意图），看门狗喂狗核算与电池历史采样仍逐应答执行。
    @ObservationIgnored private var pendingResponse: NICodec.ResponsePacket?
    @ObservationIgnored private var lastTelemetryPublishAt: TimeInterval = 0

    // MARK: 控制状态（操作员意图）

    private(set) var mode: NIMode = .teleoperated
    private(set) var alliance: AllianceStation = .red1 {
        didSet { settings.set("alliance", String(alliance.rawValue)) }
    }
    private(set) var enabled = false {
        didSet {
            if enabled { windowCloseFlushedDisable = false }
            // 使能诊断记录的唯一挂钩点：任何路径翻转使能状态都在这里被看到，不逐处补钩子
            if oldValue != enabled { enabledChangedForSession(enabled) }
        }
    }
    private(set) var estopEngaged = false
    var estopSoundPlayer: (() -> Void)?
    @ObservationIgnored private let estopAudioWorker = SoundPlaybackWorker(label: "matchsticks.driverstaion.estop-audio")
    var enabledSince: Date?
    var enabledElapsed: TimeInterval = 0

    // MARK: 机器人回传

    var robotStatus = RobotStatus() {
        didSet { syncAIContextMirror() }
    }
    var robotTrace = RobotTrace() {
        didSet { syncAIContextMirror() }
    }
    var batteryVolts: Float = 0
    var batteryHistory: [Float] = []
    var cpuCores: [[Float]] = []
    var ramBlock: UInt32 = 0
    var ramFreeBytes: UInt32 = 0
    // 首个 0x06 到达之前，默认值 0 不能作为空闲内存读数。
    private(set) var hasRAMSample = false
    var ramUsed: UInt32 = 0
    var ramTotal: UInt32 = 0
    var diskFree: UInt32?
    var can = CANMetrics()
    // 首个 0x0E 到达之前，默认值 0 不能作为总线利用率或计数器读数。
    private(set) var hasCANSample = false
    var canHistory: [CANHistorySample] = []
    var joystickOutputs: [JoystickOutput] = []
    var lossPercent: Double = 0
    var txCount: UInt64 = 0
    var rxCount: UInt64 = 0

    // MARK: TCP 通道数据

    var versionEntries: [NICodec.VersionEntry] = []
    var errorMessages: [NICodec.ErrorMessage] = []
    var stdoutLines: [LogLine] = []
    var disableFaults: (comms: UInt16, twelveV: UInt16) = (0, 0)
    var railFaults: (sixV: UInt16, fiveV: UInt16, threeV: UInt16) = (0, 0, 0)

    // MARK: 手柄

    /// UI 可见槽位镜像（@Observable）：结构变化（增删/移动）立即发布；轴/按键
    /// 实时值由 publishVisibleSlotsIfDue 以 ≥100ms 节流刷新——50Hz 逐 tick 写
    /// @Observable 数组会让 USB 页每 20ms 整页失效重建。控制路径不读它（见 controlSlots）。
    var joystickSlots: [JoystickSlot] = []
    var lastHIDScanAt: Date?
    /// 手柄造型手动覆盖（uniqueID → 造型；缺键 = 自动识别）。@Observable：写入即让读取
    /// 造型 / 型号标题 / 覆盖值的界面失效重画——下拉改型号后不必等轴/按键变化就换图。
    private(set) var gamepadSkinOverrides: [String: GamepadSkin] = [:]
    /// 控制槽位（非 UI 发布）：50Hz 每 tick 刷新最新手柄值并进控制快照。结构真值在此，
    /// rebuildSlots/moveSlot 先改它，再按需发布到 joystickSlots。紧凑数组按 slot.index 升序，
    /// 空洞不在其中，只在 wireJoysticks 输出时占位。
    @ObservationIgnored private var controlSlots: [JoystickSlot] = []
    @ObservationIgnored private var lastSlotsPublishAt: TimeInterval = 0
    /// HID 轮询源（默认真实 IOKit 主线程轮询；测试注入假设备流）。
    /// 50Hz 调用、保持主线程——IOKit 路径未在其他线程验证过，不擅自迁移。
    var hidPoller: @MainActor () -> [HIDDeviceSnapshot] = { GamepadInputManager.shared.pollAll() }

    // MARK: 慢速设置（比赛信息；空串视为清除，不落盘）

    var gameData: String = "" {
        didSet {
            if persistenceEnabled {
                settings.set("gameData", gameData.isEmpty ? nil : gameData)
            }
        }
    }
    var competition: String = "" {
        didSet {
            if persistenceEnabled {
                settings.set("competition", competition.isEmpty ? nil : competition)
            }
        }
    }
    var matchType: UInt8 = 0 {
        didSet {
            if persistenceEnabled { settings.set("matchType", Int(matchType)) }
        }
    }
    // MARK: Dashboard 选择（多选 0–3 个；空选择只禁用 Launch）

    /// 真源：多选集合（无序）。展示与启动一律走 `selectedDashboards`（字母序），
    /// didSet 即时落盘；重启时优先读 `dashboards`，缺失则回退旧版单选键。
    var dashboardSelection: Set<DashboardKind> = [.advantageScope] {
        didSet { persistDashboardSelection() }
    }
    /// 规范顺序（AdvantageScope、Elastic、Shuffleboard）：UI 左中右与启动顺序同源。
    var selectedDashboards: [DashboardKind] {
        DashboardKind.allCases.filter { dashboardSelection.contains($0) }
    }
    /// 旧版单选设置 / WebUI 旧键的兼容视图：读首个选中项（无选中为 nil），写等于只选该项。
    var dashboardKind: DashboardKind? {
        get { selectedDashboards.first }
        set {
            if let newValue { dashboardSelection = [newValue] } else { dashboardSelection = [] }
        }
    }
    /// 启动器：默认真实 `open -a`；测试注入记录闭包，绝不打开外部 App。
    var dashboardLauncher = DashboardLauncher()

    // MARK: Practice 时序

    enum PracticePhase: String, Sendable {
        case idle, delayBeforeAuto, autonomous, delayBeforeTeleop, teleoperated
        case transitionShift, allianceShift1, allianceShift2, allianceShift3, allianceShift4, endgame
        case finished
    }
    var practicePhase: PracticePhase = .idle {
        didSet { syncAIContextMirror() }
    }
    /// 上次 tick 时的阶段剩余（随 tick 更新）；界面显示用 practiceDisplay(at:) 按时钟逐帧外推。
    var practiceRemaining: TimeInterval = 0
    /// Practice 单项时长上限（秒）：拦截 NaN / ±∞ 与极端数值污染配置和计时器。
    static let maxPracticeDuration: TimeInterval = 3600

    static func isValidPracticeDuration(_ value: Double, min minimum: Double) -> Bool {
        value.isFinite && value >= minimum && value <= maxPracticeDuration
    }

    var practiceAutoTime: TimeInterval = 15 {
        didSet { settings.set("practiceAutoTime", practiceAutoTime) }
    }
    var practiceTeleopTime: TimeInterval = 135 {
        didSet { settings.set("practiceTeleopTime", practiceTeleopTime) }
    }
    var practiceDelayTime: TimeInterval = 2 {
        didSet { settings.set("practiceDelayTime", practiceDelayTime) }
    }
    var practiceStartDelay: TimeInterval = PracticeCountdownPlan.minimumStartDelay {
        didSet {
            if practiceStartDelay > 0 && practiceStartDelay < PracticeCountdownPlan.minimumStartDelay {
                practiceStartDelay = PracticeCountdownPlan.minimumStartDelay
            } else {
                settings.set("practiceStartDelay", practiceStartDelay)
            }
        }
    }
    var practicePreparationIsValid: Bool {
        practiceStartDelay == 0 || practiceStartDelay >= PracticeCountdownPlan.minimumStartDelay
    }
    var practiceSeasonYear = 2026 {
        didSet {
            settings.set("practiceSeasonYear", practiceSeasonYear)
            if timeoutActive { cancelTimeout() }
        }
    }
    /// 年份下拉的展示顺序：新 → 旧（2026、2025、…）。
    /// 只改 UI 顺序；`PracticeTimingPreset.all` 的事实顺序保持原样。
    var practiceSeasonYearChoices: [Int] {
        PracticeTimingPreset.all.map(\.year).sorted(by: >)
    }
    var practiceTransitionShiftTime: TimeInterval = 10 {
        didSet { settings.set("practiceTransitionShiftTime", practiceTransitionShiftTime) }
    }
    var practiceAllianceShiftTime: TimeInterval = 25 {
        didSet { settings.set("practiceAllianceShiftTime", practiceAllianceShiftTime) }
    }
    var practiceEndgameTime: TimeInterval = 30 {
        didSet { settings.set("practiceEndgameTime", practiceEndgameTime) }
    }
    var effectivePracticeTeleopTime: TimeInterval {
        guard practiceSeasonYear >= 2026 else { return practiceTeleopTime }
        return practiceTransitionShiftTime + practiceAllianceShiftTime * 4 + practiceEndgameTime
    }
    var currentPracticePhaseDuration: TimeInterval { sequencer.phaseDuration }
    /// Practice 计时时钟（单调秒，默认系统 uptime）。定时器只负责唤醒，推进量按两次 tick 的
    /// 真实差值计算；测试注入确定性时钟，不靠睡眠证明时序。
    /// systemUptime 单调但**不含系统睡眠**：睡眠期间练习计时随之暂停，醒来后从原处继续，
    /// 不把睡眠时间一次性扣除。
    var practiceClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// 显示用剩余时间与进度条比例（同一时间源，文本与进度条共用）。
    struct PracticeDisplay: Equatable {
        var remaining: TimeInterval
        var progress: Double
    }
    /// 自上次 tick 按同一时钟外推到 `now`，夹在当前阶段 [0, 时长] 内；不推进状态机。
    func practiceDisplay(at now: TimeInterval) -> PracticeDisplay {
        let total = currentPracticePhaseDuration
        guard practiceActive, total > 0 else { return PracticeDisplay(remaining: 0, progress: 0) }
        let remaining = min(max(0, sequencer.remaining - practiceElapsed(at: now)), total)
        return PracticeDisplay(remaining: remaining, progress: 1 - remaining / total)
    }
    /// 此刻的显示值（TimelineView 等显示驱动逐帧读取）
    var livePracticeDisplay: PracticeDisplay { practiceDisplay(at: practiceClock()) }
    var soundsEnabled = true {
        didSet {
            settings.set("soundsEnabled", soundsEnabled)
            if !soundsEnabled { practiceCountdownSpeech.stop() }
        }
    }
    var enableDisableSoundsEnabled = true {
        didSet { settings.set("enableDisableSoundsEnabled", enableDisableSoundsEnabled) }
    }
    var timeoutDuration: TimeInterval = 480
    var timeoutRemaining: TimeInterval = 0
    var timeoutActive: Bool { timeoutSequencer.phase == .running }

    // MARK: 界面语言（中英双语：默认跟随系统，可手动覆盖；查找逻辑在 DSCore/Localization.swift）

    var languageMode = LanguageMode.system {
        didSet {
            settings.set("language", languageMode.rawValue)
            LanguageManager.shared.setMode(languageMode)
        }
    }

    // MARK: 界面外观（跟随系统 / 浅色 / 深色；与语言同属 UI 偏好，经 NSApp.appearance 全局生效）

    var appearanceMode = AppearanceMode.system {
        didSet {
            settings.set("appearance", appearanceMode.rawValue)
            NSApplication.shared.appearance = appearanceMode.nsAppearance
        }
    }

    var miniReferenceStyle = MiniReferenceStyle.niClassic {
        didSet { settings.set("miniReferenceStyle", miniReferenceStyle.rawValue) }
    }

    // MARK: 应用图标（运行中 Dock 图标；独立两维偏好：样式 × 外观，与界面主题互不影响）

    var iconStyle = IconStyle.color {
        didSet {
            settings.set("appIconStyle", iconStyle.rawValue)
            guard !isRestoringIconPreferences else { return }
            appIconCenter.update(style: iconStyle, mode: iconAppearance)
        }
    }
    var iconAppearance = AppearanceMode.system {
        didSet {
            settings.set("appIconAppearance", iconAppearance.rawValue)
            guard !isRestoringIconPreferences else { return }
            appIconCenter.update(style: iconStyle, mode: iconAppearance)
        }
    }
    let appIconCenter = AppIconCenter()
    @ObservationIgnored private var isRestoringIconPreferences = false

    // MARK: 更新渠道（stable / beta；UpdateCenter 映射为 Sparkle allowedChannels）

    /// 渠道偏好：didSet 即时落盘（键 updateChannel，新旧键规则由 SettingsStore 统一处理）；
    /// 真实变化时通知 UpdateCenter（attach 注入），由其在 GitHub 可达时重新检查。
    var onUpdateChannelChange: ((UpdateChannel) -> Void)?
    var updateChannel: UpdateChannel = .stable {
        didSet {
            guard updateChannel != oldValue else { return }
            settings.set("updateChannel", updateChannel.rawValue)
            onUpdateChannelChange?(updateChannel)
        }
    }

    // MARK: 事件日志

    var dsEvents: [LogLine] = []

    // MARK: 抓包录制（设置页开关；报告 §6 决策 3。重启按上次偏好恢复：true 即按开关原义开始录制）

    var recording = false {
        didSet {
            if persistenceEnabled { settings.set("recording", recording) }
            updateRecorder()
        }
    }
    @ObservationIgnored private let recorderBox = RecorderBox()

    // MARK: .dslog 会话日志（NI DS 习惯：全程记录，AdvantageScope/dslog viewer 可读）

    var dslogEnabled = true {
        didSet {
            settings.set("dslogEnabled", dslogEnabled)
            updateDSLogWriter()
        }
    }
    @ObservationIgnored private var dslogWriter: DSLogWriter?
    @ObservationIgnored private let sessionLogIOQueue = DispatchQueue(label: "matchsticks.driverstaion.dslog-io", qos: .utility)
    @ObservationIgnored private var packetTimingTraceWriter: PacketTimingTraceWriter?

    // MARK: 图表历史（1Hz 采样，机器人页历史曲线的真实时间序列）

    var cpuHistory: [CPUPoint] = []
    var lossHistory: [LossPoint] = []

    // MARK: AI 桌面控制与权限（ADR-0025：与控制环共用同一互斥快照，重启不恢复旧授权）

    private(set) var aiState: AIControlSnapshot = .initial
    private(set) var aiAuditPage: AIAuditPageResult = AIAuditPageResult()
    private(set) var aiCLIHealth: AICLIHealthReport? = nil
    private(set) var aiLastError: String? = nil
    private(set) var aiLastDenialReason: String? = nil
    var aiLifecycleMonitorOverrideForTest: Bool? = nil {
        didSet { syncAIContextMirror() }
    }

    var aiEngaged: Bool { aiHost.isEngaged }
    var aiControlLocked: Bool { aiHost.hasActiveControlOrDisable }
    var aiRelaxationGuardSnapshot: AIDesktopHost.RelaxationGuardSnapshot { aiHost.relaxationGuardSnapshot() }
    var aiBadge: AIBadgePresentation { AIBadgePresentation.resolve(from: aiState) }
    var aiLifecycleMonitored: Bool { aiLifecycleMonitorOverrideForTest ?? !sessionObservers.isEmpty }

    private var aiConfiguredHost: String? {
        let host = effectiveManualIP
        guard effectiveProtocolKind == .ni, !host.isEmpty else { return nil }
        return host
    }

    private var aiMirrorState: AIDesktopHost.MirrorState {
        let peer: String? = {
            if case .connected(let host) = commState { return host }
            return nil
        }()
        return AIDesktopHost.MirrorState(
            commConnected: commConnected,
            peerHost: peer,
            configuredHost: aiConfiguredHost,
            watchdogHealthy: watchdogHealthy,
            estopEngaged: estopEngaged,
            remoteEstopReported: remoteEstopReported,
            globalStopReady: globalEstopReady,
            monitored: aiLifecycleMonitored,
            // AI 安全上下文取最新到达的逐包遥测（pendingResponse 优先），不能用 100ms 显示节流的
            // robotStatus / robotTrace 把旧值回填给 aiHost，覆盖宿主已同步的最新逐包状态（#469）。
            robotCode: commConnected && (pendingResponse?.trace.hasRobotCode ?? robotTrace.hasRobotCode),
            robotEnabled: commConnected && (pendingResponse?.status.enabled ?? robotStatus.enabled),
            practiceActive: practiceActive,
            timeoutActive: timeoutActive,
            mode: mode,
            enabled: enabled
        )
    }

    // MARK: 内部

    @ObservationIgnored private let client: DSClient
    @ObservationIgnored private let aiHost: AIDesktopHost
    @ObservationIgnored private let disableSenderBox = DisableSenderBox()
    @ObservationIgnored private let heartbeatBox = HeartbeatBox()
    @ObservationIgnored private let radioTargetBox = RadioTargetBox()
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private var appSupportDirectory: AppSupportDirectory?
    @ObservationIgnored private let persistenceAllowed: Bool
    @ObservationIgnored private var lastBatterySampleAt: TimeInterval = 0
    @ObservationIgnored private var radioProbe: RadioProbe?
    /// NI 服务发现（`_ni._tcp` Bonjour 浏览，start() 启动）：默认真实 NWBrowser，测试注入假浏览器（无套接字）。
    @ObservationIgnored var makeLocalNetworkDiscovery: @MainActor () -> LocalNetworkDiscovery = { LocalNetworkDiscovery() }
    @ObservationIgnored private var localNetworkDiscovery: LocalNetworkDiscovery?
    @ObservationIgnored private let nt4Server: NT4Server
    @ObservationIgnored private let nt4ServerStartForTest: (() -> Void)?
    @ObservationIgnored private var webUI: WebUIServer?
    @ObservationIgnored private let opModeHashBox = OpModeHashBox()
    private var sequencer = PracticeSequencer()
    let practiceAudio = PracticeAudioPlayer()
    var practiceCountdownSpeech: any PracticeCountdownSpeaking = PracticeCountdownSpeech()
    @ObservationIgnored private var practiceTimer: Timer?
    var practiceTimerScheduledForTest: Bool { practiceTimer != nil }
    /// 上一次有效 practiceTick 的时钟读数（nil = 尚无有效读数）：显示外推与真实 elapsed 的
    /// 共同基点。只前进不后退，非有限读数不写入。
    @ObservationIgnored private var practiceLastTickAt: TimeInterval?

    /// 有效时钟读数：非有限值（NaN/±∞）返回 nil——既不推进，也不写入基点。
    /// NaN 一旦成为基点，此后 elapsed 恒为 0，比赛永久冻结。
    private func practiceClockReading() -> TimeInterval? {
        let now = practiceClock()
        return now.isFinite ? now : nil
    }

    /// 自上次有效 tick 到 `now` 的经过时间，夹到 ≥ 0（systemUptime 单调，回退只是防御）；
    /// 非有限 `now` 不外推，显示停在最后一次有效读数。
    private func practiceElapsed(at now: TimeInterval) -> TimeInterval {
        guard now.isFinite else { return 0 }
        return max(0, now - (practiceLastTickAt ?? now))
    }
    private var timeoutSequencer = TimeoutSequencer()
    @ObservationIgnored private var timeoutTimer: Timer?
    @ObservationIgnored private var timeoutLastTickAt: TimeInterval?
    @ObservationIgnored private var pollTimer: DispatchSourceTimer?
    @ObservationIgnored private var heartbeatTimer: DispatchSourceTimer?
    @ObservationIgnored private var tickers: [Timer] = []
    // 吞吐汇总行状态（打包版 E2E 判活断言用；Diag 镜像，不进 UI 日志）
    @ObservationIgnored private var throughputTracker = ControlLoopThroughputTracker()

    // MARK: 生命周期

    var persistenceEnabled: Bool { persistenceAllowed }

    private func restoreIconPreferences() {
        let storedStyle = settings.string("appIconStyle").flatMap(IconStyle.init(rawValue:))
        let storedAppearance = settings.string("appIconAppearance").flatMap(AppearanceMode.init(rawValue:))
        isRestoringIconPreferences = true
        if let storedStyle { iconStyle = storedStyle }
        if let storedAppearance { iconAppearance = storedAppearance }
        isRestoringIconPreferences = false
        appIconCenter.update(style: iconStyle, mode: iconAppearance)
    }

    func loadPersistedSettings() {
        // 语言 / 外观不受 AUTO_SIM 门控影响：模拟器会话同样按上次选择显示（写入侧 didSet 本就不设门控）
        if let raw = settings.string("language"), let mode = LanguageMode(rawValue: raw) {
            languageMode = mode
        }
        if let raw = settings.string("appearance"), let mode = AppearanceMode(rawValue: raw) {
            appearanceMode = mode
        }
        if let raw = settings.string("miniReferenceStyle"), let style = MiniReferenceStyle(rawValue: raw) {
            miniReferenceStyle = style
        }
        // 更新渠道与语言 / 外观 / 图标同属偏好：门控前恢复（AUTO_SIM 会话同样按上次选择检查更新）
        if let raw = settings.string("updateChannel"), let channel = UpdateChannel(rawValue: raw) {
            updateChannel = channel
        }
        guard persistenceEnabled else { return }
        isLoadingPersistedSettings = true
        defer { isLoadingPersistedSettings = false }
        if let t = settings.integer("teamNumber"), t > 0 { teamNumber = t }
        if let ip = settings.string("manualIP") { manualIP = ip }
        if let ip = settings.string("manualRadioIP") { manualRadioIP = ip }
        if let raw = settings.string("alliance"), let a = AllianceStation(rawValue: UInt8(raw) ?? 255) { alliance = a }
        // 新多选键优先；缺失或损坏时回退旧版单选键（空串 = 全部取消，属合法值）
        if let stored = settings.string("dashboards").flatMap(DashboardKind.selection(from:)) {
            dashboardSelection = stored
        } else if let kind = settings.string("dashboardKind").flatMap(DashboardKind.init(rawValue:)) {
            dashboardSelection = [kind]
        }
        if let v = settings.double("practiceAutoTime"), Self.isValidPracticeDuration(v, min: 1) { practiceAutoTime = v }
        if let v = settings.double("practiceTeleopTime"), Self.isValidPracticeDuration(v, min: 15) { practiceTeleopTime = v }
        if let v = settings.double("practiceDelayTime"), Self.isValidPracticeDuration(v, min: 0) { practiceDelayTime = v }
        if let v = settings.double("practiceStartDelay"), Self.isValidPracticeDuration(v, min: 0) {
            practiceStartDelay = v > 0 && v < PracticeCountdownPlan.minimumStartDelay
                ? PracticeCountdownPlan.minimumStartDelay : v
        }
        if let year = settings.integer("practiceSeasonYear"), PracticeTimingPreset.forYear(year) != nil {
            practiceSeasonYear = year
        }
        if let v = settings.double("practiceTransitionShiftTime"), Self.isValidPracticeDuration(v, min: 0) { practiceTransitionShiftTime = v }
        if let v = settings.double("practiceAllianceShiftTime"), Self.isValidPracticeDuration(v, min: 1) { practiceAllianceShiftTime = v }
        if let v = settings.double("practiceEndgameTime"), Self.isValidPracticeDuration(v, min: 0) { practiceEndgameTime = v }
        if let b = settings.bool("soundsEnabled") { soundsEnabled = b }
        if let b = settings.bool("enableDisableSoundsEnabled") { enableDisableSoundsEnabled = b }
        if let b = settings.bool("dslogEnabled") { dslogEnabled = b }
        if let b = settings.bool("diagnosticsSharing") { diagnosticsSharing = b }
        // 比赛信息：空串不落盘（见 didSet），恢复时只在有值时赋值；场次类型只接受 0...3
        if let v = settings.string("competition") { competition = v }
        if let v = settings.string("gameData") { gameData = v }
        if let v = settings.integer("matchType"), (0...3).contains(v) { matchType = UInt8(v) }
        if let b = settings.bool("recording") { recording = b }
        if let raw = settings.string("protocolKind"), let kind = DSClient.ProtocolKind(rawValue: raw) {
            protocolKind = kind
        }
    }

    /// 多选即时落盘：新键存规范顺序的逗号列表（空串 = 全不选），旧单选键同步为首选项。
    private func persistDashboardSelection() {
        guard persistenceEnabled else { return }
        settings.set("dashboards", selectedDashboards.map(\.rawValue).joined(separator: ","))
        settings.set("dashboardKind", dashboardKind?.rawValue)
    }

    /// 数据目录首次使用时解析（DSModel 初始化不触碰用户目录；UI 干测试不产生副作用）。
    /// 旧目录补齐由 AppSupportDirectory 在后台队列执行，不阻塞主线程；
    /// WebUI 日志列表、dslog、抓包录制全部由此返回的同一实例派生。
    /// 测试可用 `MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT` 覆盖 Application Support 根。
    private func appSupport() -> AppSupportDirectory {
        if let appSupportDirectory { return appSupportDirectory }
        let resolved = AppSupportDirectory()
        appSupportDirectory = resolved
        return resolved
    }

    func start() {
        // 幂等：installTimers 创建多个常驻定时器且从不清理，
        // 重复执行（多窗口 / 状态恢复再跑一次 .task）会叠加定时器与心跳源
        guard !startInvoked else { return }
        startInvoked = true
        permissionMonitor.beginNewLaunch(autoSim: Self.isAutoSim)

        // 安全链级：控制环 20ms 与 UI 心跳看门狗都是延迟敏感的常驻活动。应用进入
        // 后台/窗口隐藏约 24 秒后，仅靠 Info.plist NSAppSleepDisabled 或单独 [.latencyCritical]
        // 无法阻止 macOS 把进程压到 Background 优先级（PRI=4T，#400 实测复现）。
        // 必须附带 .userInitiatedAllowingIdleSystemSleep 才会真正抑制后台降权与定时器合并。
        latencyToken = ProcessInfo.processInfo.beginActivity(
            options: Self.controlLoopActivityOptions,
            reason: "MatchSticks Driver Station 控制环 20ms 与安全看门狗：停发控制包即触发机器人看门狗失能")
        loadPersistedSettings()
        // 启动时重推一次，覆盖 init → start 期间的系统深浅变化，
        // 并开始监听后续系统切换（跟随系统模式随系统重推；固定模式不受影响）
        appIconCenter.update(style: iconStyle, mode: iconAppearance)
        appIconCenter.startObservingSystemAppearance()
        if Self.e2eSharingHookActive(environment: ProcessInfo.processInfo.environment, autoSim: Self.isAutoSim) {
            diagnosticsSharing = true
        }
        installTimers()
        networkMonitor.start()
        macStatusSampler.start()
        installLifecycleObservers()
        startSessionRecording()
        GamepadInputManager.shared.onDevicesChanged = { [weak self] in
            Task { @MainActor in self?.rescanJoysticks() }
        }
        GamepadInputManager.shared.onError = { [weak self] message in
            Task { @MainActor in self?.log(message) }
        }
        GamepadInputManager.shared.start()
        rescanJoysticks()

        wireClientControlCallbacks()
        syncClientConfig()
        // 冷启动伪触发修复：HeartbeatBox 的 lastBeat 在模型创建时初始化，而 beat 定时器
        // 要到 runloop 下一轮才首跳——控制环在 client.start() 后 20ms 内读到的心跳年龄
        // 实为「应用启动耗时」（实测 0.3–1s），必然 >200ms 误判冻结并强清使能。
        // 这里在控制环启动前同步喂一次，把年龄归零；定时器随即接管（真冻结仍会触发）。
        heartbeatBox.beat()
        client.recordSink = { [recorderBox] dir, data in recorderBox.record(dir, data) }
        if let tracePath = DSEnvironment.currentString("PACKET_TRACE_FILE"),
           !tracePath.isEmpty,
           let traceWriter = PacketTimingTraceWriter(path: tracePath) {
            packetTimingTraceWriter = traceWriter
            client.packetTimingObserver = { [traceWriter] timing in traceWriter.record(timing) }
        }
        // radio 选址（root cause ②，2026-10-31 真机确认）：
        // - 普通自动 = 队号派生 10.T.E.1:80；manualRadioIP 可独立指定 Cudy 等第三方 radio，
        //   roboRIO manualIP 始终不参与（旧实现曾让 radio 灯亮来自 roboRIO:80）；
        // - AUTO_SIM 保持 127.0.0.1 + 模拟 radio 端口 8080；
        // - hostProvider 只捕获已解析目标值盒，不跨线程读 MainActor 属性。
        updateRadioTarget()
        let probe = RadioProbe(configuration: RadioProbe.Configuration())
        probe.hostProvider = { [radioTargetBox] in radioTargetBox.get() }
        probe.onResult = { [weak self] ok in
            Task { @MainActor in self?.applyRadioResult(ok) }
        }
        probe.start()
        radioProbe = probe

        started = true
        nt4Server.onLog = { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        // MRC：NT4 server（6767）与 ControlData hook 在启动及运行时协议切换中共用同一配置。
        configureMRCTransportIfNeeded()

        startLocalNetworkDiscovery()
        permissionMonitor.startFirewallVerification(autoSim: Self.isAutoSim)
        startWebUI()
        client.start()
        log(tr("MatchSticks Driver Station 控制环已启动（20ms）"))

        if DSModel.isAutoSim {
            manualIP = "127.0.0.1"
            log(tr("MATCHSTICKS_DRIVER_STAION_AUTO_SIM=1：自动连接本机模拟器 127.0.0.1"))
        }
        if DSEnvironment.isEnabled("AUTO_MRC") {
            protocolKind = .mrc
            log(tr("MATCHSTICKS_DRIVER_STAION_AUTO_MRC=1：切换 MRC V2 协议（SystemCore）"))
        }
    }

    var mrcTickHookInstalledForTest: Bool { client.tickHook != nil }
    var mrcNT4IsRunningForTest: Bool { nt4Server.isRunning }
    var mrcTickHookForTest: ((DSClient.Snapshot, ControlWord) -> Void)? { client.tickHook }

    func configureMRCTransportIfNeeded() {
        guard effectiveProtocolKind == .mrc else {
            mrcTransportConfigured = false
            client.tickHook = nil
            nt4Server.onValue = nil
            nt4Server.stop()
            return
        }
        guard !mrcTransportConfigured else { return }
        mrcTransportConfigured = true
        if let nt4ServerStartForTest {
            nt4ServerStartForTest()
        } else {
            nt4Server.start(loopbackOnly: Self.isAutoSim)
        }
        nt4Server.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
        let firstWriteLock = NSLock()
        var loggedFirstWrite = false
        nt4Server.onValue = { [weak self, weak nt4Server] name, _ in
            firstWriteLock.lock()
            let isFirst = !loggedFirstWrite
            if isFirst { loggedFirstWrite = true }
            firstWriteLock.unlock()
            guard isFirst else { return }
            nt4Server?.onValue = nil
            Task { @MainActor [weak self] in
                self?.log(tr("NT4 首个机器人写入：%@", name))
            }
        }
        client.tickHook = { [opModeHashBox, nt4Server] snap, control in
            let data = Self.makeMRCControlData(snapshot: snap, control: control,
                                               opModeHash: opModeHashBox.get())
            nt4Server.set(name: "/Dscomm/Control/ControlData", .raw(data))
        }
    }

    private func syncClientConfig() {
        let host = aiConfiguredHost
        let activeManualIP = effectiveManualIP
        let activeProtocolKind = effectiveProtocolKind
        aiHost.beginConfigChange(configuredHost: host)
        client.updateConfig { cfg in
            cfg.teamNumber = self.teamNumber
            cfg.manualIP = activeManualIP.isEmpty ? nil : activeManualIP
            cfg.protocolKind = activeProtocolKind
        }
        aiHost.endConfigChange(configuredHost: host)
        syncStateFromAIHost()
    }

    /// 机器人重搜动作：默认走真实 DSClient.refreshConnection()；测试注入记录闭包。
    var robotConnectionRefresher: (() -> Void)?
    var requestPulseSenderForTest: ((RequestWord) -> Void)?
    var synchronousDisableSenderForTest: (() -> Void)? {
        didSet { disableSenderBox.set(synchronousDisableSenderForTest) }
    }

    /// 手动刷新机器人连接（迷你驾驶台刷新按钮）：未连接时执行真重搜
    /// （清 mDNS 解析节流/缓存、清 UDP 网卡缓存、重建发送候选）；已连接时拒绝——不打断活跃控制链路
    /// （重建候选会触发 autoDisabled，等于误失能）。返回是否真的执行了重搜。
    @discardableResult
    func refreshRobotConnection() -> Bool {
        guard !commConnected else {
            log(tr("已连接机器人，无需刷新；刷新仅在未连接时重新搜索。"))
            return false
        }
        if let robotConnectionRefresher {
            robotConnectionRefresher()
        } else {
            client.refreshConnection()
        }
        log(tr("已请求重新搜索机器人"))
        return true
    }

    /// Radio 探测结果落库：仅真实翻转时写日志。
    /// RadioProbe.onResult 本身只在值变化时回调；这里再守一次，重复回调与直接调用都不刷。
    func applyRadioResult(_ reachable: Bool) {
        guard reachable != radioReachable else { return }
        radioReachable = reachable
        log(reachable ? tr("Radio 状态：已响应") : tr("Radio 状态：无响应"))
    }

    /// 本机网络摘要落库：从「检测中…」进入实际状态、以及实际状态变化时各记一条；
    /// 相同摘要重复上报不刷日志（NWPathMonitor 回调可能很频繁）。
    @discardableResult
    func applyLocalNetworkSummary(_ summary: String) -> Bool {
        guard summary != localNetworkSummary else { return false }
        localNetworkSummary = summary
        guard summary != tr("检测中…") else { return false }
        log(tr("本机网络状态：%@", summary))
        return true
    }

    /// 手动重新检查权限证据：只重置验证流程，不刷新或中断机器人控制链路。
    func restartPermissionVerification() {
        permissionMonitor.beginNewLaunch(autoSim: Self.isAutoSim)
        permissionMonitor.record(commState: commState)
        localNetworkDiscovery?.cancel()
        localNetworkDiscovery = nil
        startLocalNetworkDiscovery()
        permissionMonitor.startFirewallVerification(autoSim: Self.isAutoSim)
    }

    /// 启动一次 NI 服务发现（幂等；仅 AUTO_SIM 跳过——E2E 不浏览网络上无关的机器人；
    /// autoSim 缺省跟随会话 AUTO_SIM 标志，测试显式传入）。
    /// 不看 teamNumber / manualIP：默认队号 0、空手动地址同样启动，首次 start() 即触发系统本地网络
    /// 授权询问。浏览结果只写日志：不进发送轮转、不自动连接（控制客户端的 mDNS 解析独立于此）。
    func startLocalNetworkDiscovery(autoSim: Bool? = nil) {
        guard !(autoSim ?? DSModel.isAutoSim), localNetworkDiscovery == nil else { return }
        let discovery = makeLocalNetworkDiscovery()
        discovery.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handleLocalNetworkDiscovery(event) }
        }
        discovery.start()
        localNetworkDiscovery = discovery
    }

    private func handleLocalNetworkDiscovery(_ event: LocalNetworkDiscoveryEvent) {
        permissionMonitor.applyDiscovery(event)
        switch event {
        case .policyDenied:
            log(tr("本地网络授权被拒绝：请在「系统设置 → 隐私与安全性 → 本地网络」中允许 MatchSticks Driver Station，然后重新打开应用。"))
        case .nonLoopbackService(let name):
            log(tr("NI 非回环接口服务发现：%@", name))
        case .failed(let reason):
            log(tr("NI 服务发现失败：%@", reason))
        case .services(let names):
            log(names.isEmpty ? tr("NI 服务发现：当前没有 NI 设备")
                              : tr("NI 服务发现：%@", names.joined(separator: ", ")))
        case .waiting(let reason):
            Diag.write(tr("NI 服务发现等待：%@", reason))
        case .ready:
            Diag.write(tr("NI 服务发现已就绪"))
        }
    }

    // MARK: 主线程 50Hz：轮询 HID → 刷新槽位 → 填快照盒子
    // 快照与心跳使用严格主队列定时器，避免窗口隐藏时系统把它们合并到低频。
    // 回调直接 MainActor.assumeIsolated，不逐 tick 创建 Task；HID 仍只留在主线程。

    func installTimers() {
        updateDSLogWriter()
        let dslog = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.appendDSLogEntry() }
        }
        RunLoop.main.add(dslog, forMode: .common)
        tickers.append(dslog)
        let poll = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        poll.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .microseconds(200))
        poll.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.pollAndPublishSnapshot() }
        }
        poll.resume()
        pollTimer = poll

        let beat = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        beat.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .microseconds(200))
        beat.setEventHandler { [heartbeatBox] in heartbeatBox.beat() }
        beat.resume()
        heartbeatTimer = beat

        let elapsed = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.enabled || self.practiceActive || self.aiEngaged { self.shortcuts.checkWhileDriving() }
                _ = self.runAIPeriodicTick()
                guard let since = self.enabledSince else { return }
                self.enabledElapsed = Date().timeIntervalSince(since)
            }
        }
        RunLoop.main.add(elapsed, forMode: .common)
        tickers.append(elapsed)
    }

    @ObservationIgnored private var lastRescan = Date.distantPast

    func pollAndPublishSnapshot() {
        if enabled || practiceActive || aiEngaged { shortcuts.checkSecureInputWhileDriving() }
        // 控制路径（50Hz）：掉线槽当帧归零并重建；只有稳定在线时才使用 0.5s 周期防抖。
        let devices = hidPoller()
        var removedDevice = false
        for (i, slot) in controlSlots.enumerated() {
            guard let device = devices.first(where: { $0.uniqueID == slot.uniqueID }) else {
                controlSlots[i].axes = []
                controlSlots[i].buttons = 0
                controlSlots[i].buttonCount = 0
                controlSlots[i].povs = []
                removedDevice = true
                continue
            }
            controlSlots[i].apply(device)
        }
        var needsRebuild = removedDevice
        if !needsRebuild {
            if devices.isEmpty && controlSlots.isEmpty {
                needsRebuild = false
            } else {
                var presentIDs = Set<String>()
                for device in devices { presentIDs.insert(device.uniqueID) }
                if presentIDs.count != controlSlots.count {
                    needsRebuild = true
                } else {
                    for slot in controlSlots where !presentIDs.contains(slot.uniqueID) {
                        needsRebuild = true
                        break
                    }
                }
            }
        }
        if needsRebuild {
            lastRescan = Date()
            rebuildSlots(from: devices)
        }

        let wire = wireJoysticks
        let matchInfo: DSClient.MatchInfo? = (!competition.isEmpty || matchType != 0)
            ? .init(competition: competition, type: matchType) : nil
        let syncResult = aiHost.syncMainActorTick(
            mirror: aiMirrorState,
            alliance: alliance,
            physicalJoysticks: wire.data,
            descriptors: wire.descriptors,
            matchTime: practiceTimeTag,
            gameData: gameData.isEmpty ? nil : gameData,
            matchInfo: matchInfo
        )
        applyAIHostControlSync(enabled: syncResult.enabled, mode: syncResult.mode, stopReason: syncResult.stopReason)
        // UI 路径：可见手柄值 ~10Hz 节流发布（控制快照在上面已每 tick 发布）
        publishVisibleSlotsIfDue()
    }

    /// 线上恒为 6 槽：每槽要么是该槽手柄的数据 + 描述符，要么是中性 JoystickData + 空描述符占位。
    /// NI 0x0C、MRC 手柄 tag 与描述符 tag 都按数组顺序对号入座（WPILib JoystickDataCache/TcpCache
    /// 同样按 count 顺序存数组），不占位会把空洞后面的手柄错位到前面的槽号。
    /// 长度也不随手柄数缩短：控制包没有手柄计数字节，末位手柄拔出后数组若跟着变短，机器人侧那一槽
    /// 收不到任何 tag，缓存里的旧值会一直留着——拔线后照样显式下发空槽（2026-12-05 安全审计 P1）。
    private var wireJoysticks: (data: [JoystickData], descriptors: [NICodec.JoystickDescriptor]) {
        var data: [JoystickData] = []
        var descriptors: [NICodec.JoystickDescriptor] = []
        data.reserveCapacity(Self.wireJoystickSlotCount)
        descriptors.reserveCapacity(Self.wireJoystickSlotCount)
        for seat in 0..<Self.wireJoystickSlotCount {
            if let slot = controlSlots.first(where: { $0.index == seat }) {
                data.append(slot.data)
                descriptors.append(slot.descriptor)
            } else {
                data.append(JoystickData())
                descriptors.append(JoystickSlot.emptyDescriptor(index: seat))
            }
        }
        return (data, descriptors)
    }

    /// 控制包里的手柄槽数（NI / MRC 协议上限；槽号 0–5）。
    static let wireJoystickSlotCount = 6

    /// 可见手柄值节流发布（≥100ms 一次；结构变化走 publishVisibleSlotsNow 立即发布）。
    /// 值未变化时跳过写入，避免 0 手柄或静止状态下每 100ms 触发 SwiftUI @Observable 整树重排（#400）。
    private func publishVisibleSlotsIfDue() {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastSlotsPublishAt >= 0.1 else { return }
        lastSlotsPublishAt = now
        if joystickSlots != controlSlots {
            joystickSlots = controlSlots
        }
    }

    private func publishVisibleSlotsNow() {
        lastSlotsPublishAt = Date().timeIntervalSinceReferenceDate
        if joystickSlots != controlSlots {
            joystickSlots = controlSlots
        }
    }

    private var practiceTimeTag: Float? {
        guard practiceActive else { return nil }
        return Float(livePracticeDisplay.remaining)
    }

    var commConnected: Bool {
        if case .connected = commState { return true }
        return false
    }

    // MARK: 更新安全门状态映射（UpdateCenter 读取；点击重启时刻现场求值，不缓存）
    var updateGateState: UpdateSafetyGate.State {
        UpdateSafetyGate.State(
            enabled: enabled,
            commConnected: commConnected,
            estopEngaged: estopEngaged
        )
    }

    // MARK: WebUI（localhost:6768；报告 §6/§7——日志列表/下载、设置查看覆盖、状态）

    private func startWebUI() {
        guard webUI == nil else { return }
        let logsDirectory = appSupport().subdirectory("Logs")
        let env = WebUIServer.Environment(
            logsDirectory: { logsDirectory },
            listSettings: { [weak self] in
                guard let self else { return [:] }
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.webSettingsSnapshot() }
                }
            },
            applySetting: { [weak self] key, value in
                guard let self else { return tr("应用未就绪") }
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.applyWebSetting(key: key, value: value) }
                }
            },
            status: { [weak self] in
                guard let self else { return [:] }
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.webStatusSnapshot() }
                }
            }
        )
        let server = WebUIServer(port: 6768, environment: env)
        server.onLog = { [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
        server.start()
        webUI = server
    }

    /// 设置快照（字符串值；白名单与 applyWebSetting 一致）
    func webSettingsSnapshot() -> [String: String] {
        [
            "teamNumber": String(teamNumber),
            "manualIP": effectiveManualIP,
            "protocolKind": effectiveProtocolKind.rawValue,
            "alliance": String(alliance.rawValue),
            // 旧单选键保留（首个选中项；无选中为空串），新客户端读 dashboards 拿完整多选
            "dashboardKind": dashboardKind?.rawValue ?? "",
            "dashboards": selectedDashboards.map(\.rawValue).joined(separator: ","),
            "practiceAutoTime": String(practiceAutoTime),
            "practiceTeleopTime": String(practiceTeleopTime),
            "practiceDelayTime": String(practiceDelayTime),
            "soundsEnabled": soundsEnabled ? "true" : "false",
            "enableDisableSoundsEnabled": enableDisableSoundsEnabled ? "true" : "false",
            "dslogEnabled": dslogEnabled ? "true" : "false",
            "language": languageMode.rawValue,
        ]
    }

    /// 设置覆盖（逐键校验；范围与 loadPersistedSettings 同源）。返回 nil = 应用成功。
    func applyWebSetting(key: String, value: String) -> String? {
        let runtimeLockedKeys: Set<String> = [
            "teamNumber", "manualIP", "protocolKind", "alliance",
            "practiceAutoTime", "practiceTeleopTime", "practiceDelayTime",
        ]
        if runtimeLockedKeys.contains(key), uiConnectionEditingLocked {
            return tr("机器人使能或 Practice 进行中，不能修改运行配置；请先失能并停止 Practice。")
        }
        switch key {
        case "teamNumber":
            guard let t = Int(value), (0...99999).contains(t) else { return tr("队伍号须为 0–99999 的整数") }
            teamNumber = t
        case "manualIP":
            guard value.count <= 45 else { return tr("地址过长") }
            manualIP = value
        case "protocolKind":
            guard let kind = DSClient.ProtocolKind(rawValue: value) else { return tr("未知协议：%@", value) }
            protocolKind = kind
        case "alliance":
            guard let raw = UInt8(value), let a = AllianceStation(rawValue: raw) else { return tr("非法站位值") }
            alliance = a
        case "dashboardKind":
            // 旧键 = 单选语义（WebUI 旧客户端兼容）；空串 = 全部取消（与快照可往返）
            if value.isEmpty {
                dashboardSelection = []
            } else if let d = DashboardKind(rawValue: value) {
                dashboardKind = d
            } else {
                return tr("未知 Dashboard：%@", value)
            }
        case "dashboards":
            // 新键 = 逗号分隔多选；空串 = 全部取消
            guard let selection = DashboardKind.selection(from: value) else {
                return tr("Dashboard 须为 AdvantageScope / Elastic / Shuffleboard 的逗号分隔列表")
            }
            dashboardSelection = selection
        case "practiceAutoTime":
            guard let v = Double(value), Self.isValidPracticeDuration(v, min: 1) else { return tr("自动阶段时长须 ≥1 秒") }
            practiceAutoTime = v
        case "practiceTeleopTime":
            guard let v = Double(value), Self.isValidPracticeDuration(v, min: 15) else { return tr("遥控阶段时长须 ≥15 秒") }
            practiceTeleopTime = v
        case "practiceDelayTime":
            guard let v = Double(value), Self.isValidPracticeDuration(v, min: 0) else { return tr("延迟须 ≥0 秒") }
            practiceDelayTime = v
        case "soundsEnabled":
            guard value == "true" || value == "false" else { return tr("须为 true/false") }
            soundsEnabled = (value == "true")
        case "enableDisableSoundsEnabled":
            guard value == "true" || value == "false" else { return tr("须为 true/false") }
            enableDisableSoundsEnabled = (value == "true")
        case "dslogEnabled":
            guard value == "true" || value == "false" else { return tr("须为 true/false") }
            dslogEnabled = (value == "true")
        case "language":
            // system / chinese / english（LanguageMode.rawValue）；改动经 didSet 即时生效并落盘
            guard let mode = LanguageMode(rawValue: value) else { return tr("语言须为 system/chinese/english") }
            languageMode = mode
        default:
            return tr("未知设置项：%@", key)
        }
        log(tr("WebUI 设置覆盖：%@ = %@", key, value))
        return nil
    }

    /// 状态快照（P5 打包 E2E 经 /api/status 断言；含更新门现场求值）
    func webStatusSnapshot() -> [String: String] {
        let gate = UpdateSafetyGate.evaluate(updateGateState)
        let comm: String
        switch commState {
        case .idle: comm = "idle"
        case .searching: comm = "searching"
        case .connected(let host): comm = "connected(\(host))"
        }
        var dict: [String: String] = [
            "commState": comm,
            "enabled": enabled ? "true" : "false",
            "estopEngaged": estopEngaged ? "true" : "false",
            "teamNumber": String(teamNumber),
            "updateGateAllowed": gate == UpdateSafetyGate.Decision.allow ? "true" : "false",
        ]
        if case .blocked(let reason) = gate { dict["updateGateReason"] = reason }
        if let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            dict["appVersion"] = v
        }
        return dict
    }

    static func isAutoSimLoopbackDestination(autoSim: Bool, configuredHost: String, link: DSClient.CommState) -> Bool {
        guard autoSim, case .connected(let peer) = link else { return false }
        // Check both ends of asynchronous reconfiguration. An old loopback reply cannot
        // authorize a newly selected robot or automatic discovery.
        return LocalNetworkEvidence.isLoopbackHost(configuredHost) && LocalNetworkEvidence.isLoopbackHost(peer)
    }

    private var autoSimLoopbackDestination: Bool {
        Self.isAutoSimLoopbackDestination(autoSim: Self.isAutoSim, configuredHost: effectiveManualIP, link: commState)
    }

    var stopGateAllowsEnable: Bool { autoSimLoopbackDestination || globalEstopReady }

    private var enableState: SafetyGate.State {
        .init(commConnected: commConnected, watchdogHealthy: watchdogHealthy, estopEngaged: estopEngaged,
              currentlyEnabled: enabled, globalEstopReady: stopGateAllowsEnable,
              remoteEstopReported: remoteEstopReported)
    }

    var canEnable: Bool { !timeoutActive && !aiControlLocked && SafetyGate.canEnableNow(enableState) }

    private func protectActiveStopGate() {
        guard enabled || practiceActive || aiEngaged else { return }
        if !stopGateAllowsEnable || (aiEngaged && !globalEstopReady) { stopForGlobalEstopLoss() }
    }

    func stopForGlobalEstopLoss() {
        guard enabled || practiceActive || aiEngaged else { return }
        let stoppedAI = aiHost.stopFromMainActor(reason: "global stop lost", estop: estopEngaged, pauseAI: true, flushNow: aiEngaged)
        cancelPracticeForSafetyStop()
        if enabled {
            setEnabled(false, soundSource: .globalStopLoss)
        } else if stoppedAI {
            refreshAIState()
        }
        log(tr("全局急停监听失效：已强制失能并中止练习。请在「权限与帮助」重新检测。"))
    }

    var latestPublishedSnapshotEnabled: Bool { aiHost.latestPublishedSnapshot().control.enabled }

    /// 最近一次发布到控制环快照的 estop 位（UI 状态回归用：
    /// 验证急停触发/复位后快照同步刷新，不再依赖 50Hz 定时器时序）
    var latestPublishedSnapshotEstop: Bool { aiHost.latestPublishedSnapshot().control.estop }

    var latestPublishedSnapshotMode: NIMode { aiHost.latestPublishedSnapshot().control.mode }

    /// 最近一次发布到控制环快照的手柄数据（控制路径行为回归用）
    var latestPublishedJoysticks: [JoystickData] { aiHost.latestPublishedSnapshot().joysticks }

    /// 最近一次发布到控制环快照的手柄描述符（与数据同序、同占位；回归用）
    var latestPublishedJoystickDescriptors: [NICodec.JoystickDescriptor] { aiHost.latestPublishedSnapshot().joystickDescriptors }

    /// 最近一次发布到控制环快照的 matchTime（Practice 剩余秒，与界面显示同一时间源）
    var latestPublishedMatchTime: Float? { aiHost.latestPublishedSnapshot().matchTime }

    // MARK: 操作员指令（安全门全部集中在这里）

    private enum EnableSoundSource { case operatorAction, automatic, globalStopLoss, lifecycleBoundary }

    func setEnabled(_ on: Bool) {
        if !on && practiceActive {
            aiHost.stopFromMainActor(reason: "operator", estop: estopEngaged, pauseAI: true)
            cancelPracticeForSafetyStop()
            log(tr("Practice 已由操作员中止"))
        }
        setEnabled(on, soundSource: .operatorAction)
    }

    private func setEnabled(_ on: Bool, soundSource: EnableSoundSource,
                            endContext: (reason: SessionEndReason, detail: String)? = nil) {
        // 幂等：与当前状态相同则不动作——否则重复点 Enable 会把 enabledSince
        // 计时器复位并重复写日志（迷你视图 ENABLE 曾因此可被误点）
        if on && enabled {
            shortcuts.checkWhileDriving()
            protectActiveStopGate()
            return
        }
        if !on && soundSource == .operatorAction && aiEngaged {
            aiHost.stopFromMainActor(reason: "operator", estop: estopEngaged, pauseAI: true, flushNow: true)
            if !enabled {
                log(tr("操作员停机：已中止 AI 控制并清空待审批请求"))
                refreshAIState()
                return
            }
        }
        let cancelsPracticeForLifecycle = !on && soundSource == .lifecycleBoundary && practiceActive
        if cancelsPracticeForLifecycle {
            cancelPracticeForSafetyStop()
        }
        // 重复失能在 Practice 延迟阶段仍须中止计时器；其他重复指令保持幂等。
        if on == enabled {
            if !on && soundSource == .operatorAction && practiceActive { aStop() }
            if cancelsPracticeForLifecycle { pollAndPublishSnapshot() }
            return
        }
        let abortsPractice = !on && soundSource == .operatorAction && practiceActive
        if on {
            if aiControlLocked {
                if aiEngaged {
                    aiHost.stopFromMainActor(reason: "operator", estop: estopEngaged, pauseAI: true, flushNow: true)
                    refreshAIState()
                }
                log(tr("拒绝使能：%@", tr("AI 控制或待审批进行中，请先暂停或切断 AI 后再手动使能。")))
                return
            }
            guard !timeoutActive else {
                log(tr("拒绝使能：%@", tr("Timeout 进行中")))
                return
            }
            let decision = SafetyGate.evaluateEnable(enableState)
            guard case .allow = decision else {
                if case .deny(let reason) = decision {
                    let detail = reason == SafetyGate.globalEstopUnavailableReason
                        && shortcuts.currentEvidence == .secureInput ? GlobalStopEvidence.secureInputReason : reason
                    log(tr("拒绝使能：%@", detail))
                }
                return
            }
            if soundSource == .operatorAction {
                switch aiHost.commitOperatorEnableFromMainActor(expectedMode: mode) {
                case .committed:
                    break
                case .modeMismatch:
                    syncStateFromAIHost()
                    log(AIControlStrings.operatorEnableDenialText(.modeMismatch, mode: mode))
                    return
                case .controlOccupied:
                    if aiEngaged {
                        aiHost.stopFromMainActor(reason: "operator", estop: estopEngaged, pauseAI: true, flushNow: true)
                        refreshAIState()
                        log(tr("拒绝使能：%@", tr("AI 控制或待审批进行中，请先暂停或切断 AI 后再手动使能。")))
                    } else {
                        syncStateFromAIHost()
                        log(AIControlStrings.operatorEnableDenialText(.controlOccupied, mode: mode))
                    }
                    return
                case .safetyStopped:
                    syncStateFromAIHost()
                    log(AIControlStrings.operatorEnableDenialText(.safetyStopped, mode: mode))
                    return
                }
            }
        }
        if on {
            sessionBeginIsPractice = soundSource == .automatic
        } else {
            if soundSource != .lifecycleBoundary {
                aiHost.stopFromMainActor(
                    reason: soundSource == .globalStopLoss ? "global stop lost" : "operator",
                    estop: estopEngaged,
                    pauseAI: soundSource != .automatic
                )
            }
            switch soundSource {
            case .operatorAction:
                sessionEndContext = endContext ?? (.operatorDisable, "")
            case .automatic:
                sessionEndContext = endContext ?? (.practiceDisable, "practice sequencer")
            case .globalStopLoss:
                sessionEndContext = endContext ?? (.autoDisable, "global E-Stop listener unavailable")
            case .lifecycleBoundary:
                sessionEndContext = endContext ?? (.operatorDisable, "")
            }
            // 若控制环在这次 MainActor 失能执行之前已经触发看门狗 / 自动失能 / 远端急停（事件 Task 仍在排队），
            // 会话真实结束原因早已是那次安全事件——按源端先后记真实原因，不写成 operatorDisable 掩盖（#450）。
            if let loopContext = aiHost.oldestUnacknowledgedLoopEndContext() {
                sessionEndContext = (loopContext.reason, loopContext.detail)
            }
        }
        if on && soundSource != .operatorAction {
            // MainActor 在自动使能（Practice）前处于失能态：同步消费可能残留的 AI 停机闩锁，
            // 仍保留在途安全事件门禁。
            aiHost.updateContextFromMainActor(aiMirrorState)
        }
        enabled = on
        enabledSince = on ? Date() : nil
        if !on { enabledElapsed = 0 }
        if on { aiHost.updateContextFromMainActor(aiMirrorState) }
        log(on ? "ENABLED（\(mode.displayName)）" : "Disabled")
        if soundSource == .operatorAction { playEnableDisableSound() }
        if !on {
            if abortsPractice { aStop() } else { pollAndPublishSnapshot() }
        }
        if aiHost.currentLevel != .off { refreshAIState() }
    }

    enum EstopTriggerSource: String, Sendable {
        case direct = "direct"
        case localShortcut = "localKey"
        case globalShortcut = "sessionTap"
        case uiButton = "uiButton"
    }

    func triggerEstop() {
        triggerEstop(source: .direct)
    }

    func triggerEstop(source: EstopTriggerSource) {
        guard !estopEngaged else { return }
        let wasEnabled = enabled
        let wasPracticing = practiceActive
        let wasAIEngaged = aiEngaged
        aiHost.stopFromMainActor(reason: "e-stop", estop: true, pauseAI: true, flushNow: wasAIEngaged)
        estopEngaged = true
        if wasPracticing {
            cancelPracticeForSafetyStop()
        } else {
            practiceCountdownSpeech.stop()
        }
        sessionEndContext = (.estop, "Space")
        enabled = false
        enabledSince = nil
        enabledElapsed = 0
        cancelTimeout()
        pollAndPublishSnapshot()
        // A-Stop 的音效不能覆盖急停雾号；先清空 Practice 音频再播放急停。
        practiceAudio.stop()
        playEstopSound()
        log(tr("E-STOP 触发（Space）"))
        if Diag.enabled {
            let appActive = NSApp?.isActive ?? false
            Diag.write(
                "E-STOP 来源诊断：source=\(source.rawValue) appActive=\(appActive) "
                + "globalStopReady=\(globalEstopReady) enabledBefore=\(wasEnabled) practiceBefore=\(wasPracticing)"
            )
        }
        // 急停位上线之后的记录动作；记录器把失能瞬间 0.5 秒内的急停标记归到这次使能
        sessionRecorder.noteMark(.estop)
        if aiHost.currentLevel != .off { refreshAIState() }
    }

    private func sendRequestPulse(_ request: RequestWord) {
        if let requestPulseSenderForTest {
            requestPulseSenderForTest(request)
        } else {
            client.sendRequestPulse(request)
        }
    }

    /// FDS 语义复位：重启 robot code 解除 E-Stop 锁存
    func resetEstop() {
        guard estopEngaged else { return }
        estopEngaged = false
        aiHost.resetEstopFromMainActor()
        // 竞态修复（2026-09-27 E2E 发现）：请求脉冲持续 ~120ms，期间若快照盒仍是旧值
        // （estop=1），发出的包会同时带 restartCode 请求与 estop 位——模拟器/机器人
        // 先清锁存又被同包 estop 位重新锁上，复位永久失效。控制环与脉冲都排在本
        // MainActor 回合之后，此处同步刷新保证脉冲窗口内的每个包都已是 estop=0。
        pollAndPublishSnapshot()
        sendRequestPulse(RequestWord(rebootRoboRIO: false, restartCode: true))
        log(tr("E-Stop 复位请求已发送（重启 robot code）"))
        if aiHost.currentLevel != .off { refreshAIState() }
    }

    func rebootRoboRIO() {
        guard !enabled && !practiceActive && !aiControlLocked else {
            log(tr("使能或 Practice 期间拒绝机器人维护操作"))
            return
        }
        guard commConnected else { log(tr("Reboot 拒绝：无连接")); return }
        sendRequestPulse(RequestWord(rebootRoboRIO: true, restartCode: false))
        log(tr("已请求 roboRIO 重启"))
    }

    func restartRobotCode() {
        guard !enabled && !practiceActive && !aiControlLocked else {
            log(tr("使能或 Practice 期间拒绝机器人维护操作"))
            return
        }
        guard commConnected else { log(tr("Restart Code 拒绝：无连接")); return }
        sendRequestPulse(RequestWord(rebootRoboRIO: false, restartCode: true))
        log(tr("已请求重启 robot code"))
    }

    // MARK: 模式与站位

    func setAlliance(_ station: AllianceStation) {
        guard alliance != station else { return }
        guard !enabled && !practiceActive && !aiControlLocked else {
            log(tr("使能或 Practice 期间拒绝切换联盟站位"))
            return
        }
        alliance = station
        pollAndPublishSnapshot()
    }

    func setMode(_ m: NIMode) {
        guard !practiceActive && !aiControlLocked else {
            if mode != m {
                log(tr("Practice 进行中，拒绝操作员切换模式"))
            }
            return
        }
        let wasEnabled = enabled
        // 先于宿主模式切换完成失能，避免控制环在中间窗口读到新模式继承旧使能位（#316）；
        // 同模式点击保持幂等，不中断当前使能。
        if wasEnabled && mode != m {
            setEnabled(false)
        }
        let hostChanged = aiHost.setModeFromMainActor(m)
        guard mode != m || hostChanged else { return }
        if enabled {
            setEnabled(false)
        }
        mode = m
        pollAndPublishSnapshot()
        log(wasEnabled ? tr("模式切换：已先失能，再切换为 %@", m.displayName)
                       : tr("模式切换：%@", m.displayName))
    }

    private func applyPracticeMode(_ m: NIMode) {
        if enabled && mode != m {
            setEnabled(false, soundSource: .automatic)
        }
        let hostChanged = aiHost.setModeFromMainActor(m)
        guard mode != m || hostChanged else { return }
        if enabled {
            setEnabled(false, soundSource: .automatic)
        }
        mode = m
        pollAndPublishSnapshot()
    }

    static func packPOVs(_ povs: [Int16]) -> UInt32 {
        // u32 打包前两个 POV（低 16 位 = POV0），未按 = 0xFFFF
        let p0 = povs.first.map { UInt32(UInt16(bitPattern: $0)) } ?? 0xFFFF
        let p1 = povs.dropFirst().first.map { UInt32(UInt16(bitPattern: $0)) } ?? 0xFFFF
        return p0 | (p1 << 16)
    }

    static func makeMRCControlData(snapshot: DSClient.Snapshot, control: ControlWord, opModeHash: UInt64) -> Data {
        var cw: UInt32 = 0
        if control.enabled { cw |= 1 }
        if control.mode == .autonomous { cw |= 2 }
        if control.mode == .test { cw |= 4 }
        if control.fmsAttached { cw |= 8 }
        if control.estop { cw |= 128 }
        let joysticks = snapshot.joysticks.map {
            ProtobufLite.JoystickWire(buttons: $0.buttons, buttonCount: $0.buttonCount,
                                      axes: $0.axes, povsPacked: packPOVs($0.povs))
        }
        return ProtobufLite.mrcControlData(
            controlWord: cw,
            matchTimeSec: Int32(snapshot.matchTime ?? 0),
            joysticks: joysticks,
            currentOpMode: control.enabled ? opModeHash : 0,
            gameData: snapshot.gameData ?? ""
        )
    }

    func selectOpMode(_ op: MRCOpModeInfo) {
        guard selectedOpModeHash != op.hash else { return }
        guard !enabled && !practiceActive && !aiControlLocked else {
            log(tr("使能或 Practice 期间拒绝切换 OpMode"))
            return
        }
        selectedOpModeHash = op.hash
        opModeHashBox.set(op.hash)
        log(tr("OpMode 选择：%@（hash 0x%@）", op.name, String(op.hash, radix: 16)))
    }

    // MARK: Dashboard 启动

    /// 一次启动全部选中项（空选择 = 无动作）；返回实际提交给系统的项，便于测试。
    /// 启动失败逐项记录，不因一项失败中断其余项。
    @discardableResult
    func launchSelectedDashboards() -> [DashboardKind] {
        let outcome = dashboardLauncher.launch(selectedDashboards)
        for kind in outcome.launched {
            log(tr("尝试启动 Dashboard：%@", kind.rawValue))
        }
        for kind in DashboardKind.allCases {
            guard let reason = outcome.failures[kind] else { continue }
            log(tr("启动 Dashboard 失败：%@（%@）——请确认已安装该应用", kind.rawValue, reason))
        }
        return outcome.launched
    }

    // MARK: Practice 时序

    func applyPracticeTimingPreset() {
        guard let preset = PracticeTimingPreset.forYear(practiceSeasonYear) else { return }
        practiceAutoTime = preset.autoTime
        practiceTeleopTime = preset.teleopTime
        practiceDelayTime = preset.teleopDelay
        practiceStartDelay = 0
        practiceTransitionShiftTime = 10
        practiceAllianceShiftTime = 25
        practiceEndgameTime = 30
    }

    /// 开始练习走与使能同一道安全门（Practice 的自动使能必须放得行），任何一条不满足都拒绝并写出
    /// 真实原因——过去未连接 / 远端急停 / 心跳异常时照常进入时序，到自动使能那一步才被静默挡掉。
    func startPractice() {
        let refusal = practiceStartRefusal
        guard refusal.isEmpty else {
            log(tr("拒绝开始练习：%@", refusal))
            return
        }
        practiceAudio.stop()
        practiceCountdownSpeech.stop()
        let breakdown: PracticeSequencer.TeleopBreakdown? = practiceSeasonYear >= 2026
            ? .init(transitionShift: practiceTransitionShiftTime, allianceShift: practiceAllianceShiftTime,
                    endgame: practiceEndgameTime)
            : nil
        sequencer = PracticeSequencer(config: .init(
            autoTime: practiceAutoTime, teleopTime: effectivePracticeTeleopTime, delayTime: practiceDelayTime,
            startDelay: practiceStartDelay, teleopBreakdown: breakdown,
            teleopWarningTime: PracticeTimingPreset.forYear(practiceSeasonYear)?.endgameWarningTime
        ))
        practiceLastTickAt = practiceClockReading()
        applyPracticeEvents(sequencer.start())
        schedulePracticeTick()
    }

    // E-Stop and Disable must cancel the timer even in a disabled inter-period delay.
    // Do not emit the sequencer's match-stopped sound over the E-Stop alarm.
    private func cancelPracticeForSafetyStop() {
        guard practiceActive else { return }
        _ = sequencer.abort()
        practiceTimer?.invalidate()
        practiceTimer = nil
        practiceRemaining = 0
        practicePhase = .finished
        practiceAudio.stop()
        practiceCountdownSpeech.stop()
    }

    func aStop() {
        if aiEngaged && mode == .autonomous {
            aiHost.stopFromMainActor(reason: "a-stop", estop: estopEngaged, pauseAI: true, flushNow: true)
            if enabled { setEnabled(false) }
            refreshAIState()
            return
        }
        guard practiceActive else {
            if enabled && mode == .autonomous { setEnabled(false) }
            return
        }
        aiHost.stopFromMainActor(reason: "a-stop", estop: estopEngaged, pauseAI: true)
        practiceCountdownSpeech.stop()
        guard practiceActive else {
            practiceTimer?.invalidate()
            practiceTimer = nil
            return
        }
        applyPracticeEvents(sequencer.abort())
        practiceTimer?.invalidate()
        practiceTimer = nil
        pollAndPublishSnapshot()
    }

    /// 排程下一次 tick：与阶段截止时间对齐（最迟 0.1s），进度条在阶段边界不会停在满格等定时器。
    /// Practice 的 NSTimer 使用 .common 模式，避免拖窗口/跟踪菜单期间不触发。
    /// 定时器只负责唤醒，不假定准时。
    private func schedulePracticeTick() {
        practiceTimer?.invalidate()
        let t = Timer(timeInterval: min(0.1, max(0, sequencer.remaining)), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.practiceTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        practiceTimer = t
    }

    func startTimeout() {
        guard practiceSeasonYear == 2022, !timeoutActive, !practiceActive, !estopEngaged, !aiControlLocked else { return }
        setEnabled(false, soundSource: .automatic)
        practiceAudio.stop()
        timeoutSequencer = TimeoutSequencer(duration: timeoutDuration)
        timeoutLastTickAt = practiceClockReading()
        applyTimeoutEvents(timeoutSequencer.start())
        guard timeoutActive else {
            timeoutLastTickAt = nil
            return
        }
        timeoutTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.timeoutTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        timeoutTimer = timer
    }

    func cancelTimeout() {
        let wasActive = timeoutActive
        timeoutSequencer.cancel()
        timeoutRemaining = 0
        timeoutLastTickAt = nil
        timeoutTimer?.invalidate()
        timeoutTimer = nil
        if wasActive {
            practiceAudio.stop()
            log("Timeout cancelled")
        }
    }

    func timeoutTick() {
        if let now = practiceClockReading() {
            let elapsed = max(0, now - (timeoutLastTickAt ?? now))
            timeoutLastTickAt = max(timeoutLastTickAt ?? now, now)
            applyTimeoutEvents(timeoutSequencer.tick(elapsed))
            timeoutRemaining = timeoutSequencer.remaining
        }
        if !timeoutActive {
            timeoutLastTickAt = nil
            timeoutTimer?.invalidate()
            timeoutTimer = nil
        }
    }

    private func applyTimeoutEvents(_ events: [TimeoutSequencer.Event]) {
        for event in events {
            switch event {
            case .started:
                timeoutRemaining = timeoutSequencer.remaining
                log("Timeout started")
            case .warning:
                playPracticeSound(.timeoutWarning)
                log("Timeout warning: 1:00 remaining")
            case .finished:
                timeoutRemaining = 0
                setEnabled(false, soundSource: .automatic)
                playPracticeSound(.timeoutEnd)
                log("Timeout ended")
            }
        }
    }

    /// 定时器唤醒：dt = 两次 tick 的真实差值，主 runloop 停顿后由 PracticeSequencer.tick 一次追上。
    /// 非有限读数不推进、不写入基点，但照常排程下一次 tick（练习不因此冻结）。
    /// 内部可见：测试注入 practiceClock 后直接调用，不依赖真实定时器。
    func practiceTick() {
        if let now = practiceClockReading() {
            let elapsed = practiceElapsed(at: now)
            // 基点只前进不后退（systemUptime 单调，回退只是防御）：回退的读数不作下一次 tick 的起点，
            // 否则时钟恢复后回退的差值会被当作经过时间一次性扣掉，比赛时序跳变。
            practiceLastTickAt = max(practiceLastTickAt ?? now, now)
            applyPracticeEvents(sequencer.tick(elapsed))
            practiceRemaining = max(0, sequencer.remaining)
        }
        if sequencer.phase.isActive {
            schedulePracticeTick()
        } else {
            practiceTimer?.invalidate()
            practiceTimer = nil
        }
    }

    private func applyPracticeEvents(_ events: [PracticeSequencer.Event]) {
        for event in events {
            switch event {
            case .entered(let phase):
                let previousPhase = practicePhase
                practicePhase = mapPhase(phase)
                practiceRemaining = sequencer.remaining
                switch phase {
                case .autonomous: applyPracticeMode(.autonomous)
                case .teleoperated, .transitionShift, .allianceShift1, .allianceShift2,
                     .allianceShift3, .allianceShift4, .endgame: applyPracticeMode(.teleoperated)
                default: break
                }
                if previousPhase == .autonomous && phase == .teleoperated {
                    playPracticeSound(.autoEnd)
                }
                switch phase {
                case .autonomous: playPracticeSound(.matchStart)
                case .delayBeforeTeleop: playPracticeSound(.autoEnd)
                case .teleoperated, .transitionShift: playPracticeSound(.teleopStart)
                case .allianceShift1, .allianceShift2, .allianceShift3, .allianceShift4:
                    playPracticeSound(.allianceShift)
                case .endgame: playPracticeSound(.endgame)
                default: break
                }
                if phase.isActive { log("Practice → \(phase.displayName)") }
            case .countdown(let cue): playPracticeCountdownCue(cue)
            case .enable:
                guard stopGateAllowsEnable else {
                    stopForGlobalEstopLoss()
                    return
                }
                setEnabled(true, soundSource: .automatic)
            case .disable: setEnabled(false, soundSource: .automatic)
            case .finished:
                if practicePhase != .finished { playPracticeSound(.matchEnd) }
                practicePhase = .finished
                log(tr("Practice 结束"))
            case .endgameWarning:
                playPracticeSound(.endgame)
            case .aborted:
                practicePhase = .finished
                playPracticeSoundImmediately(.matchStopped)
                log(tr("A-STOP：Practice 中止"))
            }
        }
    }

    private func mapPhase(_ phase: PracticeSequencer.Phase) -> PracticePhase {
        switch phase {
        case .idle: return .idle
        case .delayBeforeAuto: return .delayBeforeAuto
        case .autonomous: return .autonomous
        case .delayBeforeTeleop: return .delayBeforeTeleop
        case .teleoperated: return .teleoperated
        case .transitionShift: return .transitionShift
        case .allianceShift1: return .allianceShift1
        case .allianceShift2: return .allianceShift2
        case .allianceShift3: return .allianceShift3
        case .allianceShift4: return .allianceShift4
        case .endgame: return .endgame
        case .finished: return .finished
        }
    }

    private func playEstopSound() {
        guard enableDisableSoundsEnabled else { return }
        if let estopSoundPlayer {
            estopSoundPlayer()
            return
        }
        guard let url = Bundle.module.url(forResource: "FOGHORN", withExtension: "wav") else { return }
        let environment = ProcessInfo.processInfo.environment
        let token = estopAudioWorker.advanceToken()
        estopAudioWorker.play(token: token, url: url, muteEnvironment: environment) { _ in }
    }

    private func playPracticeCountdownCue(_ cue: PracticeCountdownCue) {
        guard soundsEnabled, !estopEngaged else { return }
        practiceCountdownSpeech.speak(cue)
    }

    private func playPracticeSound(_ event: PracticeSoundEvent) {
        guard soundsEnabled,
              let filename = PracticeSoundCatalog.fileName(for: event, year: practiceSeasonYear) else { return }
        practiceAudio.enqueue(filename)
    }

    private func playPracticeSoundImmediately(_ event: PracticeSoundEvent) {
        let filename = soundsEnabled ? PracticeSoundCatalog.fileName(for: event, year: practiceSeasonYear) : nil
        practiceAudio.playImmediately(filename)
    }

    static func enableDisableSoundFileName(mode: NIMode, enabled: Bool, year: Int) -> String? {
        let event: PracticeSoundEvent
        switch (mode, enabled) {
        case (.teleoperated, true): event = .teleopStart
        case (.teleoperated, false): event = .matchEnd
        case (.autonomous, true): event = .matchStart
        case (.autonomous, false): event = .autoEnd
        case (.test, _): return nil
        }
        return PracticeSoundCatalog.fileName(for: event, year: year)
    }

    private func playEnableDisableSound() {
        guard enableDisableSoundsEnabled,
              let filename = Self.enableDisableSoundFileName(
                  mode: mode, enabled: enabled, year: practiceSeasonYear
              ) else { return }
        practiceAudio.enqueue(filename)
    }

    private func clearRotatingTelemetry() {
        pendingResponse = nil
        cpuCores = []
        ramBlock = 0
        ramFreeBytes = 0
        hasRAMSample = false
        ramUsed = 0
        ramTotal = 0
        diskFree = nil
        can = CANMetrics()
        hasCANSample = false
    }

    // MARK: 事件处理（client 事件 → 主线程状态）

    /// 测试入口：走与 client.eventHandler 相同的处理路径（干测试不启动控制环，事件由测试直接投递）
    func handleClientEventForTest(_ event: DSClient.Event) {
        let ack = aiHost.handleClientEventSynchronously(event, expectMainActorAck: true)
        handle(event)
        aiHost.acknowledgeClientEventFromMainActor(ack)
    }

    @ObservationIgnored private var loopAcksPendingOnMainForTest: [AIDesktopHost.ClientEventAck] = []

    /// 测试入口：对应 client.eventHandler 在控制环队列上的前半段（同步进 aiHost，MainActor 的 handle 尚未执行）。
    func deliverLoopEventToHostOnlyForTest(_ event: DSClient.Event) {
        let ack = aiHost.handleClientEventSynchronously(event, expectMainActorAck: true)
        loopAcksPendingOnMainForTest.append(ack)
    }

    /// 测试入口：对应随后轮到 MainActor 执行的后半段（model.handle(event) + acknowledge）。
    func deliverMainActorEventFromLoopForTest(_ event: DSClient.Event) {
        handle(event)
        if !loopAcksPendingOnMainForTest.isEmpty {
            let ack = loopAcksPendingOnMainForTest.removeFirst()
            aiHost.acknowledgeClientEventFromMainActor(ack)
        }
    }

    var sessionEndContextReasonForTest: SessionEndReason? { sessionEndContext?.reason }

    private func handle(_ event: DSClient.Event) {
        switch event {
        case .commState(let s):
            let previousHost: String? = { if case .connected(let host) = commState { return host }; return nil }()
            let nextHost: String? = { if case .connected(let host) = s { return host }; return nil }()
            commState = s
            if nextHost == nil, aiHost.currentLevel != .off {
                let hostState = aiHost.currentSnapshotEnabledAndMode
                if !hostState.enabled && enabled {
                    applyAIHostControlSync(enabled: false, mode: hostState.mode, stopReason: hostState.lastStop)
                }
            }
            if nextHost == nil || previousHost != nextHost {
                clearRotatingTelemetry()
            }
            permissionMonitor.record(commState: s)
            recordSessionLink(s)
        case .response(let p):
            // 逐应答执行（不随显示节流）：喂狗核算 + 电池历史采样（5Hz 内部节流）
            if p.watchdogFed {
                watchdogMissCount = 0
                if watchdogNotFed { watchdogNotFed = false; log(tr("Watchdog 恢复喂狗")) }
            } else {
                watchdogMissCount += 1
                if watchdogMissCount == 5 {
                    watchdogNotFed = true
                    log(tr("⚠️ Watchdog Not Fed（连续 5 应答未喂狗）"))
                }
            }
            appendBattery(p.batteryVoltage)
            var staged = p
            if let pending = pendingResponse {
                if !staged.presentTags.contains(0x06), pending.presentTags.contains(0x06) {
                    staged.ramBlock = pending.ramBlock
                    staged.ramFreeBytes = pending.ramFreeBytes
                    staged.presentTags.insert(0x06)
                }
                if !staged.presentTags.contains(0x04), pending.presentTags.contains(0x04) {
                    staged.diskFreeBytes = pending.diskFreeBytes
                    staged.diskFreeBytesValid = pending.diskFreeBytesValid
                    staged.presentTags.insert(0x04)
                }
                if !staged.presentTags.contains(0x05), pending.presentTags.contains(0x05) {
                    staged.cpu = pending.cpu
                    staged.presentTags.insert(0x05)
                }
                if !staged.presentTags.contains(0x0E), pending.presentTags.contains(0x0E) {
                    staged.can = pending.can
                    staged.presentTags.insert(0x0E)
                }
            }
            pendingResponse = staged
            // 机器人回传急停：安全位不等遥测节流，当帧处置
            if staged.status.estop, !robotStatus.estop || enabled || practiceActive {
                stopForRemoteEstop()
            }
            publishTelemetryIfDue()
        case .tcpEvent(let e):
            handleTCP(e)
        case .opModes(let list):
            if list != opModes {
                opModes = list
                log(tr("收到 OpMode 列表（%d 项）", list.count))
            }
        case .stats(let loss, _, let tx, let rx, let statsAt):
            if lossPercent != loss { lossPercent = loss }
            txCount = tx
            rxCount = rx
            // 控制环吞吐汇总行（每 5 个统计区间一条）：打包版 E2E 判活依据——
            // 分母用控制环生成统计时的单调时刻差，主线程积压不会把分母压成毫秒级算出假超高值（#433）。
            let receivedMono = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
            if let report = throughputTracker.ingest(tx: tx, rx: rx, loss: loss, at: statsAt, receivedAt: receivedMono) {
                Diag.write(report.logLine)
            }
            lossHistory.append(LossPoint(t: Date(), loss: loss))
            if lossHistory.count > 300 { lossHistory.removeFirst(lossHistory.count - 300) }
            if !cpuCores.isEmpty {
                let loads = cpuCores.map { $0.reduce(0, +) }
                cpuHistory.append(CPUPoint(t: Date(), loads: loads))
                if cpuHistory.count > 300 { cpuHistory.removeFirst(cpuHistory.count - 300) }
            }
        case .watchdogTripped(let frozenSeconds):
            watchdogHealthy = false
            sessionEndContext = (.watchdog, "UI 冻结 >200ms")
            enabled = false
            enabledSince = nil
            sessionRecorder.noteMark(.uiStall, milliseconds: Int((frozenSeconds * 1000).rounded()))
            if practiceActive { aStop() } else { pollAndPublishSnapshot() }
            log(tr("看门狗触发：UI 冻结 >200ms，已冻结使能输出"))
        case .watchdogRecovered:
            watchdogHealthy = true
            log(tr("看门狗恢复：控制环心跳正常"))
        case .autoDisabled(let reason):
            sessionEndContext = (.autoDisable, reason)
            enabled = false
            enabledSince = nil
            if practiceActive { aStop() } else { pollAndPublishSnapshot() }
            log(tr("自动失能：%@", reason))
        case .log(let line):
            log(line)
        }
    }

    /// 机器人回传急停（远端 E-Stop）。安全位不等 100ms 遥测节流：当帧同步失能并中止 Practice，
    /// 并把 robotStatus.estop 立即发布——remoteEstopReported 门禁零延迟生效。
    /// 与本地急停同一处置强度，但不锁存本地急停位、不播音效：急停来自机器人，解除也靠机器人。
    private func stopForRemoteEstop() {
        let wasRunning = enabled || practiceActive
        let wasAIEngaged = aiEngaged
        aiHost.stopFromMainActor(reason: "remote E-Stop", estop: estopEngaged, pauseAI: true, flushNow: wasAIEngaged)
        cancelPracticeForSafetyStop()
        robotStatus.estop = true
        if wasRunning {
            setEnabled(false, soundSource: .automatic, endContext: (.estop, "robot status"))
        }
        pollAndPublishSnapshot()
        // 本地急停被机器人回显时不再重复记录——「E-STOP 触发」那一行已经说明来龙去脉。
        if wasRunning {
            log(tr("机器人回传 E-Stop：已当帧失能并中止练习，机器人解除急停前使能保持锁定。"))
        } else if !estopEngaged {
            log(tr("机器人回传 E-Stop：机器人解除急停前使能保持锁定。"))
        }
        if aiHost.currentLevel != .off { refreshAIState() }
    }

    /// 发布暂存的遥测到可观察属性（≥100ms 一次；见 pendingResponse 注释）。
    /// 仅在值实际变化时写入 @Observable 属性，避免稳定状态下触发无效 SwiftUI 重排和重复 didSet 锁争用（#400）。
    private func publishTelemetryIfDue() {
        guard let p = pendingResponse else { return }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastTelemetryPublishAt >= 0.1 else { return }
        pendingResponse = nil
        lastTelemetryPublishAt = now
        if robotStatus != p.status { robotStatus = p.status }
        if robotTrace != p.trace { robotTrace = p.trace }
        if batteryVolts != p.batteryVoltage { batteryVolts = p.batteryVoltage }
        if p.presentTags.contains(0x05), cpuCores != p.cpu.cores { cpuCores = p.cpu.cores }
        if p.presentTags.contains(0x06) {
            if ramBlock != p.ramBlock { ramBlock = p.ramBlock }
            if ramFreeBytes != p.ramFreeBytes { ramFreeBytes = p.ramFreeBytes }
            if !hasRAMSample { hasRAMSample = true }
            if ramUsed != p.ramBlock { ramUsed = p.ramBlock }
            if ramTotal != p.ramFreeBytes { ramTotal = p.ramFreeBytes }
        }
        if p.presentTags.contains(0x04) {
            let nextDisk = p.diskFreeBytesValid ? p.diskFreeBytes : nil
            if diskFree != nextDisk { diskFree = nextDisk }
        }
        if p.presentTags.contains(0x0E) {
            if can != p.can { can = p.can }
            if !hasCANSample { hasCANSample = true }
        }
        if !p.joystickOutputs.isEmpty, joystickOutputs != p.joystickOutputs {
            joystickOutputs = p.joystickOutputs
        }
    }

    private func handleTCP(_ e: NICodec.TCPEvent) {
        switch e {
        case .versions(let v):
            if v != versionEntries {
                versionEntries = v
                log(tr("收到版本信息（%d 项）", v.count))
            }
        case .error(var m):
            m.rowID = nextRowID()          // 协议 seq 会回绕，行身份由 DS 侧分配
            errorMessages.insert(m, at: 0)
            if errorMessages.count > 500 { errorMessages.removeLast() }
        case .stdout(let m):
            stdoutLines.append(LogLine(id: nextRowID(), text: m.message))
            if stdoutLines.count > 2000 { stdoutLines.removeFirst(1000) }
        case .disableFaults(let comms, let twelve):
            disableFaults = (comms, twelve)
        case .railFaults(let six, let five, let three):
            railFaults = (six, five, three)
        case .unknown:
            break
        }
    }

    // MARK: 手柄槽位（手动座次权威：按绝对槽号记忆，重扫/插拔回原槽，新手柄追加到末尾）

    /// 座次记忆：全部见过的设备按座次记录（在场在前、离线在后）。封顶防频繁插拔无限增长。
    @ObservationIgnored private var seatMemory: [String] = []
    /// 绝对槽号记忆：uniqueID → slot.index。槽号是座次唯一真值——重扫/插拔按它回座，拖放留下的
    /// 空洞不被压缩；离线设备保留槽号（重连回原位），槽号被在场设备占用时让到首个空位。
    @ObservationIgnored private var seatPositions: [String: Int] = [:]

    func rescanJoysticks() {
        rebuildSlots(from: hidPoller())
    }

    private func rebuildSlots(from snapshots: [HIDDeviceSnapshot]) {
        // 多接口共享 uniqueID；先去重，避免同一键在座次算法中被重复分配新槽。
        var seen = Set<String>()
        let snapshots = snapshots.filter { seen.insert($0.uniqueID).inserted }
        let seats = resolvedSeatPositions(for: snapshots)
        seatPositions = seats
        // 紧凑数组按物理槽号排序；空洞不在数组里，只在输出层占位
        controlSlots = snapshots
            .map { JoystickSlot(index: seats[$0.uniqueID] ?? 0, device: $0) }
            .sorted { $0.index < $1.index }
        rememberNewcomers(snapshots)
        lastHIDScanAt = Date()
        // 结构变化不等节流窗口：立即发布到可见槽位
        publishVisibleSlotsNow()
    }

    /// 重扫落座：已记忆的设备回原槽；新面孔追加到所有已记忆槽位（含离线设备预留的）之后，
    /// 不填拖放留下的空洞；记忆撞号时后来者让到下一个空位。新面孔彼此按 uniqueID 定先后
    /// （快照序不稳定）。同批新面孔的先后只在首扫时决定一次，之后由槽号记忆保持。
    private func resolvedSeatPositions(for snapshots: [HIDDeviceSnapshot]) -> [String: Int] {
        var positions = seatPositions
        var next = (positions.values.max() ?? -1) + 1
        var taken = Set<Int>()
        let ordered = snapshots.sorted { lhs, rhs in
            let l = positions[lhs.uniqueID] ?? Int.max
            let r = positions[rhs.uniqueID] ?? Int.max
            return l != r ? l < r : lhs.uniqueID < rhs.uniqueID
        }
        for device in ordered {
            if let seat = positions[device.uniqueID], !taken.contains(seat) {
                taken.insert(seat)
                continue
            }
            positions[device.uniqueID] = next
            taken.insert(next)
            next += 1
        }
        return positions
    }

    /// 相邻步进（旧入口，等价于拖到前一个/后一个槽号）。拖放排序请用 moveSlot(from:to:)。
    func moveSlot(_ index: Int, up: Bool) {
        moveSlot(from: index, to: up ? index - 1 : index + 1)
    }

    /// 任意 source→destination 座次调整（摘要卡/详情卡拖放）；source 与 destination 都是物理槽号
    /// （slot.index），落点 0–5 是摘要卡，>6 时另允许已有槽号与「落点 == 数量」的末位。
    /// 目标被占用：被拖手柄占用目标槽位，其余顺延（结果与旧版一致）；目标为空：被拖手柄落座该槽，
    /// 原槽位真正留洞，其余卡片不动。源槽位为空洞、落点越界、原地不动，或末位拖到末尾（结果位置
    /// 不变）一律忽略——不重写座次记忆，离线设备记住的槽位不受无效果操作影响。
    func moveSlot(from source: Int, to destination: Int) {
        guard !enabled && !practiceActive && !aiControlLocked else {
            log(tr("使能或 Practice 期间手柄槽位已锁定"))
            return
        }
        guard let offset = controlSlots.firstIndex(where: { $0.index == source }) else { return }
        let count = controlSlots.count
        let lastIndex = controlSlots[count - 1].index
        guard destination >= 0, destination <= max(5, count, lastIndex) else { return }
        // 落点 == 数量且不是任何已有槽号/摘要卡：表示移到末位
        let toEnd = destination == count && destination > 5 && destination > lastIndex
        guard !toEnd || source != lastIndex else { return }
        let target = toEnd ? lastIndex : destination
        guard source != target else { return }

        var dragged = controlSlots.remove(at: offset)
        if controlSlots.contains(where: { $0.index == target }) {
            // 目标被占用：先合上源槽（上方整体下移一位），再在目标槽撑开一位
            for i in controlSlots.indices where controlSlots[i].index > source {
                controlSlots[i].index -= 1
            }
            for i in controlSlots.indices where controlSlots[i].index >= target {
                controlSlots[i].index += 1
            }
        }
        dragged.index = target
        controlSlots.append(dragged)
        controlSlots.sort { $0.index < $1.index }
        rewriteSeats()
        publishVisibleSlotsNow()
    }

    // MARK: 手柄造型（VID/PID 自动识别 + 手动覆盖；覆盖按 uniqueID 持久化）

    /// 生效造型：覆盖优先，否则按 VID/PID/名称识别（GamepadProfile.detect）。
    func gamepadSkin(for slot: JoystickSlot) -> GamepadSkin {
        GamepadProfile.effectiveSkin(
            sample: GamepadSample(slot: slot),
            override: gamepadSkinOverride(for: slot))
    }

    /// 槽位标题型号显示名：跟随当前生效造型/配置（手动选型号 / 自动识别具体型号 / 未知保留真实名）。
    func gamepadDisplayName(for slot: JoystickSlot) -> String {
        GamepadProfile.displayName(vendorID: slot.vendorID, productID: slot.productID,
                                   name: slot.name, override: gamepadSkinOverride(for: slot))
    }

    /// 手动覆盖（nil = 回自动识别）。key 含 uniqueID：同款两只手柄可分别指定。
    /// 本会话改过的设备以内存表为准；没改过的回落到已持久化的值。
    func gamepadSkinOverride(for slot: JoystickSlot) -> GamepadSkin? {
        if let skin = gamepadSkinOverrides[slot.uniqueID] { return skin }
        return settings.string("gamepadSkin." + slot.uniqueID).flatMap(GamepadSkin.init(rawValue:))
    }

    func setGamepadSkinOverride(_ skin: GamepadSkin?, for slot: JoystickSlot) {
        gamepadSkinOverrides[slot.uniqueID] = skin
        settings.set("gamepadSkin." + slot.uniqueID, skin?.rawValue)
    }

    /// 结构变化只追加新面孔；离线设备留在原槽（重连回原位），不打乱他人。
    /// 记忆封顶后裁掉最旧的离线设备，连同其槽号预留。
    private func rememberNewcomers(_ snapshots: [HIDDeviceSnapshot]) {
        for d in snapshots where !seatMemory.contains(d.uniqueID) {
            seatMemory.append(d.uniqueID)
        }
        if seatMemory.count > 16 { seatMemory.removeFirst(seatMemory.count - 16) }
        pruneSeatPositions(present: Set(snapshots.map(\.uniqueID)))
    }

    /// 手动调整座次：在场设备记录当前绝对槽号；离线设备无冲突时保留原槽，槽号被在场设备
    /// 占用时让到首个空位。记忆仍按在场座次在前、离线在后的顺序记录。
    private func rewriteSeats() {
        let present = controlSlots.map(\.uniqueID)
        let presentSet = Set(present)
        var used = Set<Int>()
        for slot in controlSlots {
            seatPositions[slot.uniqueID] = slot.index
            used.insert(slot.index)
        }
        let offline = seatMemory.filter { !presentSet.contains($0) }
        for id in offline {
            if let seat = seatPositions[id], !used.contains(seat) {
                used.insert(seat)
                continue
            }
            var free = 0
            while used.contains(free) { free += 1 }
            seatPositions[id] = free
            used.insert(free)
        }
        seatMemory = Array((present + offline).prefix(16))
        pruneSeatPositions(present: presentSet)
    }

    /// 只保留仍在记忆中或当前在场的设备的槽号，避免频繁插拔时字典无限增长
    private func pruneSeatPositions(present: Set<String>) {
        seatPositions = seatPositions.filter { present.contains($0.key) || seatMemory.contains($0.key) }
    }

    // MARK: 本机监控历史与 .dslog 采样（1Hz）

    func updateDSLogWriter(in directory: URL? = nil) {
        if dslogEnabled {
            guard dslogWriter == nil else { return }
            let dir = directory ?? appSupport().subdirectory("Logs")
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy_MM_dd HH_mm_ss"
            let base = formatter.string(from: Date())
            do {
                dslogWriter = try DSLogWriter(fileURL: dir.appendingPathComponent(base + ".dslog"))
                wpilogWriter = try WPILogWriter(fileURL: dir.appendingPathComponent(base + ".wpilog"))
                startWPILogEntries()
                log(tr("会话日志记录开始（.dslog + .wpilog）"))
            } catch {
                log(tr("日志启动失败：%@", error.localizedDescription))
                dslogEnabled = false
            }
        } else {
            sessionLogIOQueue.sync {}
            dslogWriter?.close(); dslogWriter = nil
            finishWPILogEntries()
            wpilogWriter?.close(); wpilogWriter = nil
        }
    }

    private func trimHistoryInPlace<T>(
        _ values: inout [T],
        at now: Date,
        window: TimeInterval = MacHardwareMath.historyWindow,
        timestamp: (T) -> Date
    ) {
        guard !values.isEmpty else { return }
        let cutoff = now.addingTimeInterval(-window)
        guard values.contains(where: {
            let t = timestamp($0)
            return t > now || t < cutoff
        }) else { return }
        values.removeAll {
            let t = timestamp($0)
            return t > now || t < cutoff
        }
    }

    func recordMacStatusSample(_ sample: MacStatusSnapshot) {
        let now = sample.sampledAt
        guard now != .distantPast else { return }
        trimHistoryInPlace(&macCPUHistory, at: now, timestamp: \.timestamp)
        trimHistoryInPlace(&macGPUHistory, at: now, timestamp: \.timestamp)
        trimHistoryInPlace(&macTemperatureHistory, at: now, timestamp: \.timestamp)
        trimHistoryInPlace(&macBatteryHistory, at: now, timestamp: \.timestamp)
        macCPUHistory.append(MacCPUHistorySample(timestamp: now, systemPercent: sample.systemCPUPercent,
                                                 loads: sample.coreCPUPercentages))
        if let gpu = sample.gpu {
            macGPUHistory.append(MacGPUHistorySample(timestamp: now, deviceUtilization: gpu.deviceUtilization,
                                                     rendererUtilization: gpu.rendererUtilization,
                                                     tilerUtilization: gpu.tilerUtilization))
        }
        if !sample.temperatures.isEmpty {
            macTemperatureHistory.append(MacTemperatureHistorySample(timestamp: now, readings: sample.temperatures))
        }
        if let percent = sample.batteryPercent {
            macBatteryHistory.append(MacBatteryHistorySample(timestamp: now, percent: percent,
                                                             onAC: sample.onAC ?? false, charging: sample.isCharging))
        }
    }

    /// 记录 0x0E CAN 总线利用率的 0–1 原始比例，统一换算为 0–100 百分数写入历史。
    @discardableResult
    func recordCANSample(utilization: Float?, connected: Bool, at now: Date = Date()) -> RobotCANUtilization? {
        trimHistoryInPlace(&canHistory, at: now, window: 3_600, timestamp: \.timestamp)
        guard connected, let ratio = utilization,
              let reading = RobotCANUtilization(ratio: ratio) else { return nil }
        canHistory.append(CANHistorySample(timestamp: now, utilization: reading.percent))
        return reading
    }

    func appendDSLogEntry() {
        // 读后台采样缓存（IOKit/mach 重采样已移出主线程）；.dslog / .wpilog 磁盘写也排入私有串行后台队列，
        // 避免主线程 1Hz 同步文件 write(2) 在磁盘/负载抖动时拖滞心跳看门狗（#400）。
        if let sampled = macStatusSampler.latest, sampled.sampledAt != macStatus.sampledAt {
            macStatus = sampled
            recordMacStatusSample(sampled)
        }
        let reading = recordCANSample(utilization: hasCANSample ? can.utilizationPercent : nil, connected: commConnected)
        let canPercent = reading.map { Float($0.percent) }
        applyLocalNetworkSummary(networkMonitor.summary)
        let rioCPUMax = cpuCores.isEmpty ? nil : cpuCores.map { $0.reduce(0, +) }.max()
        let wpiWriter = wpilogWriter
        let ids = wpilogIDs
        let batterySnapshot = batteryVolts
        let lossSnapshot = lossPercent
        let cpuSnapshot = Double(rioCPUMax ?? 0)
        let enabledSnapshot = enabled
        let modeNameSnapshot = mode.displayName
        let radioSnapshot = radioReachable
        let wpiTimestampUs = Int64(Date().timeIntervalSince1970 * 1_000_000)

        var dsEntry: DSLogEntry?
        let dsWriter = commConnected ? dslogWriter : nil
        if dsWriter != nil {
            var entry = DSLogEntry()
            entry.packetLossPercent = lossSnapshot
            entry.batteryVolts = batterySnapshot
            entry.cpuPercent = rioCPUMax
            entry.brownout = robotStatus.brownout
            entry.watchdog = !watchdogHealthy
            entry.dsTeleop = mode == .teleoperated
            entry.dsDisabled = !enabledSnapshot
            entry.robotTeleop = robotTrace.teleopMode
            entry.robotAuton = robotTrace.autonomousMode
            entry.robotDisabled = robotTrace.disabled
            entry.canPercent = canPercent
            dsEntry = entry
        }

        if wpiWriter != nil || dsWriter != nil {
            sessionLogIOQueue.async {
                if let w = wpiWriter, let ids {
                    w.appendDouble(ids.battery, Double(batterySnapshot), timestampUs: wpiTimestampUs)
                    w.appendDouble(ids.loss, lossSnapshot, timestampUs: wpiTimestampUs)
                    w.appendDouble(ids.cpu, cpuSnapshot, timestampUs: wpiTimestampUs)
                    // /DS/CAN Util 自首次发布就写 0–1 的 double。缺测时只跳过本字段。
                    if let reading { w.appendDouble(ids.can, reading.ratio, timestampUs: wpiTimestampUs) }
                    w.appendBoolean(ids.enabled, enabledSnapshot, timestampUs: wpiTimestampUs)
                    w.appendString(ids.mode, modeNameSnapshot, timestampUs: wpiTimestampUs)
                    w.appendBoolean(ids.radio, radioSnapshot, timestampUs: wpiTimestampUs)
                }
                if let w = dsWriter, let entry = dsEntry {
                    w.append(entry)
                }
            }
        }
        sessionRecorder.noteSample(
            SessionSample(lossPercent: lossSnapshot, txCount: txCount, rxCount: rxCount, batteryVolts: batterySnapshot,
                          rioCPUPercent: rioCPUMax,
                          canUtilizationPercent: canPercent,
                          macCPUPercent: macStatus.systemCPUPercent, macMemoryMB: macStatus.processMemoryMB,
                          robotWatchdogNotFed: watchdogNotFed, brownout: robotStatus.brownout,
                          radioReachable: radioSnapshot, hasRobotCode: robotTrace.hasRobotCode),
            dsEnabled: enabledSnapshot)
    }

    // MARK: WPILog 条目

    @ObservationIgnored private var wpilogIDs: (battery: UInt32, loss: UInt32, cpu: UInt32, can: UInt32, enabled: UInt32, mode: UInt32, radio: UInt32)?

    private func startWPILogEntries() {
        guard let w = wpilogWriter else { return }
        wpilogIDs = (
            w.startEntry(name: "/DS/Battery", type: "double"),
            w.startEntry(name: "/DS/Loss", type: "double"),
            w.startEntry(name: "/DS/RoboRIO CPU", type: "double"),
            w.startEntry(name: "/DS/CAN Util", type: "double"),
            w.startEntry(name: "/DS/Enabled", type: "boolean"),
            w.startEntry(name: "/DS/Mode", type: "string"),
            w.startEntry(name: "/DS/Radio Reachable", type: "boolean")
        )
    }

    private func finishWPILogEntries() {
        guard let ids = wpilogIDs, let w = wpilogWriter else { return }
        w.finishEntry(ids.battery); w.finishEntry(ids.loss); w.finishEntry(ids.cpu)
        w.finishEntry(ids.can); w.finishEntry(ids.enabled); w.finishEntry(ids.mode)
        w.finishEntry(ids.radio)
    }

    // MARK: 使能诊断记录（每次使能一份；记录本身不受共享开关控制，ADR-0011）
    //
    // 挂钩点只有四处：enabled 的 didSet（开始 / 结束）、commState 转换（链路）、log()（事件）、
    // appendDSLogEntry（1Hz 采样）；20ms 收发时序由控制环的只读探针直接喂给记录器，不经主线程。

    @ObservationIgnored private let sessionRecorder = SessionRecorder()
    private var sessionObservers: [NSObjectProtocol] = []
    private var diagnosticsUploader: DiagnosticsUploader?

    /// 共享诊断数据（ADR-0011）：默认关闭；打开后每次使能结束自动上传一份记录。
    var diagnosticsSharing = false {
        didSet {
            if persistenceEnabled {
                settings.set("diagnosticsSharing", diagnosticsSharing)
            }
            diagnosticsUploader?.setSharing(diagnosticsSharing)
        }
    }
    /// 上传地址配置了这个构建才有开关；没有时开关置灰并说明原因
    var diagnosticsSharingAvailable: Bool { diagnosticsUploader?.endpoints.isEmpty == false }
    var diagnosticsPendingCount: Int { diagnosticsUploader?.pendingCount ?? 0 }
    var diagnosticsUploadedCount: Int { diagnosticsUploader?.uploadedCount ?? 0 }
    /// 使能 / 失能瞬间的上下文：enabled 的 didSet 拿不到调用方参数，由触发路径在翻转前填写
    @ObservationIgnored private var sessionBeginIsPractice = false
    @ObservationIgnored private var sessionEndContext: (reason: SessionEndReason, detail: String)?
    @ObservationIgnored private var e2eSessionGeneration: UInt64 = 0
    @ObservationIgnored private var e2eEnableProbeArmed = false
    @ObservationIgnored private var e2eEnableProbeCompleted = false
    @ObservationIgnored private var terminationHandled = false
    @ObservationIgnored private var windowCloseFlushedDisable = false
    var e2eMainThreadQuietForTest: (() -> Bool)?
    var e2eScheduleAfterForTest: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)?
    var e2eTerminateForTest: (() -> Void)?

    private static let compileArchitecture: String = {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }()

    /// 上传地址队列：打包版读 Info.plist 的 MSDiagnosticsEndpoint（build-app.sh 写入）；
    /// 测试可用 MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT 覆盖；
    /// 两处都可以给多个地址，用空格或逗号分隔。MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_UPLOAD=0 整体关闭上传。
    /// 只认最新前缀。返回的顺序就是尝试顺序；不合法或重复的条目直接丢掉。
    static func diagnosticsEndpoints(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     bundle: Bundle = .main) -> [URL] {
        if environment["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_UPLOAD"] == "0" { return [] }
        let raw = environment["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT"]
            ?? (bundle.object(forInfoDictionaryKey: "MSDiagnosticsEndpoint") as? String)
        guard let raw else { return [] }
        var seen: Set<String> = []
        var urls: [URL] = []
        for piece in raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            guard let url = URL(string: String(piece)),
                  let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host != nil,
                  seen.insert(url.absoluteString).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    /// 上传地址队列里的第一个；nil = 这个构建没有可用的上传地址。
    static func diagnosticsEndpoint(environment: [String: String] = ProcessInfo.processInfo.environment,
                                    bundle: Bundle = .main) -> URL? {
        diagnosticsEndpoints(environment: environment, bundle: bundle).first
    }

    /// E2E 专用（`MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING=1`）：AUTO_SIM 会话按设计不读持久化设置，
    /// 共享开关靠这个钩子打开。三重闸门：AUTO_SIM 会话、钩子为 1、上传地址来自显式的环境变量——
    /// 最后一条保证测试数据只会发往测试自己指定的地址，永远到不了正式接收端。
    static func e2eSharingHookActive(environment: [String: String], autoSim: Bool) -> Bool {
        guard autoSim,
              environment["MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING"] == "1",
              environment["MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT"] != nil else { return false }
        return diagnosticsEndpoint(environment: environment) != nil
    }

    @discardableResult
    private func disableForLifecycleBoundary(endReason: SessionEndReason? = nil,
                                             reason: String = "lifecycle",
                                             cutOffAI: Bool = false,
                                             ensureConnectedDisableFlush: Bool = false) -> Bool {
        let wasActive = enabled || practiceActive
        let wasEngaged = aiEngaged
        let wasAI = wasEngaged || aiHost.currentLevel != .off || aiHost.isListening
        if wasActive {
            let context = endReason.map { (reason: $0, detail: "") }
            if practiceActive { cancelPracticeForSafetyStop() }
            if enabled {
                sessionEndContext = context ?? (.operatorDisable, "")
                enabled = false
                enabledSince = nil
                enabledElapsed = 0
                log("Disabled")
            }
        }
        let shouldFlushDisable = wasActive || ensureConnectedDisableFlush
        if wasActive || wasAI || shouldFlushDisable {
            aiHost.lifecycleBoundary(reason: reason, cutOff: cutOffAI, forceDisableFlush: shouldFlushDisable)
            refreshAIState()
            return shouldFlushDisable || wasEngaged
        }
        return false
    }

    func handleAppWillTerminate() {
        let alreadyTerminated = terminationHandled
        terminationHandled = true
        let shouldEnsureDisableFlush = !alreadyTerminated && commConnected && !windowCloseFlushedDisable
        if Diag.enabled {
            Diag.write(
                "应用退出收尾开始：alreadyTerminated=\(alreadyTerminated) enabled=\(enabled) "
                + "practice=\(practiceActive) estop=\(estopEngaged) commConnected=\(commConnected) "
                + "ensureFlush=\(shouldEnsureDisableFlush)"
            )
        }
        if !alreadyTerminated {
            _ = disableForLifecycleBoundary(
                endReason: .appQuit,
                reason: "lifecycle: appQuit",
                cutOffAI: true,
                ensureConnectedDisableFlush: shouldEnsureDisableFlush
            )
            // 先完成同步 3 帧失能补发，再显式停掉控制环与周期任务，最后关闭日志与抓包器，
            // 确保 .dsrec 末尾即为线上最后发出的 3 帧失能，并及时释放本地端口与后台采样器（#578 / #598）。
            client.stop()
            pollTimer?.cancel(); pollTimer = nil
            heartbeatTimer?.cancel(); heartbeatTimer = nil
            for timer in tickers { timer.invalidate() }
            tickers.removeAll()
            practiceTimer?.invalidate(); practiceTimer = nil
            timeoutTimer?.invalidate(); timeoutTimer = nil
            radioProbe?.stop(); radioProbe = nil
            localNetworkDiscovery?.cancel(); localNetworkDiscovery = nil
            networkMonitor.stop()
            macStatusSampler.stop()
            diagnosticsUploader?.stop()
            nt4Server.stop()
            webUI?.stop(); webUI = nil
        }
        builtInSimulator.terminateForAppQuit()
        sessionLogIOQueue.sync {}
        dslogWriter?.close(); dslogWriter = nil
        finishWPILogEntries()
        wpilogWriter?.close(); wpilogWriter = nil
        packetTimingTraceWriter?.flushAndClose()
        packetTimingTraceWriter = nil
        recorderBox.stop()
        sessionRecorder.finishForAppQuit()
        if Diag.enabled {
            Diag.write("应用退出收尾完成：alreadyTerminated=\(alreadyTerminated)")
        }
    }

    /// 主窗口关闭（不含切换 Mini 时的隐藏 orderOut）：按 ADR-0025 切断 AI 监听并归零为 Off。
    func handleMainWindowWillClose() {
        let flushed = disableForLifecycleBoundary(endReason: .appQuit, reason: "lifecycle: windowClosed", cutOffAI: true)
        if flushed { windowCloseFlushedDisable = true }
    }

    func handleWorkspaceWillSleep() {
        disableForLifecycleBoundary(reason: "lifecycle: systemSleep", cutOffAI: false)
        sessionRecorder.noteMark(.sleep)
    }

    func handleWorkspaceDidWake() {
        sessionRecorder.noteMark(.wake)
    }

    /// 锁定 / 切换用户 / 熄屏：与睡眠同一处置——界面可能已不在操作员眼前，输出不能保持使能。
    func handleSessionResignedActive() { disableForLifecycleBoundary(reason: "lifecycle: userSwitch", cutOffAI: false) }

    func handleScreensDidSleep() { disableForLifecycleBoundary(reason: "lifecycle: displaySleep", cutOffAI: false) }

    func handleScreenLocked() { disableForLifecycleBoundary(reason: "lifecycle: screenLocked", cutOffAI: false) }

    /// 会话边界通知表：收到即失能（红线 3）。installLifecycleObservers 按这张表注册；
    /// 测试据此核对登记项，并直接驱动各处理函数。
    struct SessionBoundaryObserver {
        let name: Notification.Name
        /// true = loginwindow 发出的分布式通知（跨进程）；false = NSWorkspace 通知中心
        let distributed: Bool
        let handle: @MainActor (DSModel) -> Void
    }

    static let sessionBoundaryObservers: [SessionBoundaryObserver] = [
        SessionBoundaryObserver(name: NSWorkspace.willSleepNotification, distributed: false) {
            $0.handleWorkspaceWillSleep()
        },
        SessionBoundaryObserver(name: NSWorkspace.sessionDidResignActiveNotification, distributed: false) {
            $0.handleSessionResignedActive()
        },
        SessionBoundaryObserver(name: NSWorkspace.screensDidSleepNotification, distributed: false) {
            $0.handleScreensDidSleep()
        },
        SessionBoundaryObserver(name: Notification.Name("com.apple.screenIsLocked"), distributed: true) {
            $0.handleScreenLocked()
        },
    ]

    /// 内部可见：通知路径的行为回归直接调用它注册观察者（测试从不调用 start()）。
    func installLifecycleObservers() {
        guard sessionObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        var observers = [NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleAppWillTerminate() }
            }]
        for boundary in Self.sessionBoundaryObservers {
            let center: NotificationCenter = boundary.distributed ? distributed : workspace
            observers.append(center.addObserver(forName: boundary.name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    boundary.handle(self)
                }
            })
        }
        // 唤醒只记标记，不改变输出（睡眠时已经失能，醒来不会自动恢复）
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWorkspaceDidWake() }
        })
        sessionObservers = observers
        syncAIContextMirror()
    }

    // MARK: AI 桌面控制与权限（人工入口 + 宿主状态同步，ADR-0025）

    private func syncAIContextMirror() {
        aiHost.updateContextFromMainActor(aiMirrorState)
        if aiHost.currentLevel != .off || aiState.configuredLevel != .off || aiState.listening {
            refreshAIState()
        }
    }

    private func applyAIHostControlSync(enabled hostEnabled: Bool, mode hostMode: NIMode, stopReason: String?) {
        if mode != hostMode {
            mode = hostMode
        }
        if hostEnabled && !enabled {
            sessionBeginIsPractice = false
            enabled = true
            enabledSince = Date()
            log(tr("AI 已使能（%@）", hostMode.displayName))
        } else if !hostEnabled && enabled {
            // #306 要求 fail-closed：安全事件在途时本次 50Hz poll 立即把 enabled 拉回 false（线上早已在控制环
            // 与 aiHost 停输出，这里同步上层状态，绝不能等 handle 才失能）。但会话结束原因不能再猜兜底
            // .autoDisable（detail 甚至是 "AI"）——优先取 aiHost 已同步收到、尚未在 MainActor handle 完的
            // 最早循环安全事件真实上下文（看门狗→watchdog，失联→autoDisable+原 reason，急停→estop）（#450）。
            if practiceActive { cancelPracticeForSafetyStop() }
            if let loopContext = aiHost.oldestUnacknowledgedLoopEndContext() {
                sessionEndContext = (loopContext.reason, loopContext.detail)
            } else if sessionEndContext == nil {
                sessionEndContext = (.autoDisable, stopReason ?? "AI")
            }
            enabled = false
            enabledSince = nil
            enabledElapsed = 0
            if let stopReason {
                log(tr("AI 控制已停止：%@", AIControlStrings.stopReasonText(stopReason)))
            }
        }
        if stopReason != nil {
            refreshAIState()
        }
    }

    /// 是否需要在 0.25s 周期定时器里拉取 AI 宿主状态（#397）。
    /// 仅在存在活动倒计时（租约、硬停、有效空闲撤权、熔断冷却、待审批）或活跃控制/待审批时拉取；
    /// Off、默认 Read-Only 与已闲置降级后不再空转轮询，状态变更由宿主事件推送。
    var shouldPollAIStateOnTick: Bool {
        aiState.hasActiveCountdown || aiHost.isEngaged
    }

    @discardableResult
    func runAIPeriodicTick() -> Bool {
        guard shouldPollAIStateOnTick else { return false }
        syncStateFromAIHost()
        return true
    }

    func syncStateFromAIHost() {
        let state = aiHost.currentSnapshotEnabledAndMode
        applyAIHostControlSync(enabled: state.enabled, mode: state.mode, stopReason: state.enabled ? nil : state.lastStop)
        refreshAIState()
    }

    func refreshAIState() {
        if aiHost.currentLevel != .off || aiHost.isAwaitingMainActorDisabled {
            let preState = aiHost.currentSnapshotEnabledAndMode
            if preState.mode != mode {
                mode = preState.mode
            }
            if !preState.enabled && enabled {
                applyAIHostControlSync(enabled: false, mode: preState.mode, stopReason: preState.lastStop)
            }
        }
        aiHost.updateContextFromMainActor(aiMirrorState)
        let latest = aiHost.currentUISnapshot()
        if latest != aiState {
            aiState = latest
        }
    }

    func clearAILastError() {
        aiLastError = nil
    }

    @discardableResult
    func applyAIPolicy(_ proposed: AIPolicy) -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.updatePolicy(proposed)
            aiLastError = nil
            aiLastDenialReason = nil
            let hostState = aiHost.currentSnapshotEnabledAndMode
            applyAIHostControlSync(enabled: hostState.enabled, mode: hostState.mode,
                                   stopReason: hostState.enabled ? nil : hostState.lastStop)
            aiState = latest
            log(tr("AI 权限策略已更新为 %@", AIControlStrings.shortLevelName(latest.configuredLevel)))
            return true
        } catch let denial as AIDenial {
            aiLastDenialReason = denial.reason
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastDenialReason = "non_denial:\(type(of: error))"
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    @discardableResult
    func startAIListening() -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.startListening()
            aiLastError = nil
            aiState = latest
            log(tr("AI 本机 IPC 监听已启动"))
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    @discardableResult
    func pauseAI() -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.pauseAI()
            aiLastError = nil
            if practiceActive { cancelPracticeForSafetyStop() }
            if enabled {
                sessionEndContext = (.operatorDisable, "AI pause")
                enabled = false
                enabledSince = nil
                enabledElapsed = 0
            }
            aiState = latest
            log(tr("已暂停 AI 控制"))
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    @discardableResult
    func resumeAI() -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.resumeAI()
            aiLastError = nil
            aiState = latest
            log(tr("已恢复 AI 权限（不会重放旧指令）"))
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    @discardableResult
    func cutOffAI() -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.cutOffAI()
            aiLastError = nil
            if practiceActive { cancelPracticeForSafetyStop() }
            if enabled {
                sessionEndContext = (.operatorDisable, "AI cutoff")
                enabled = false
                enabledSince = nil
                enabledElapsed = 0
            }
            aiState = latest
            log(tr("已紧急切断 AI：连接已关闭，权限已归零为 Off"))
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    @discardableResult
    func decideAIApproval(id: String, approve: Bool) -> Bool {
        aiHost.updateContextFromMainActor(aiMirrorState)
        do {
            let latest = try aiHost.decideApproval(id: id, approve: approve)
            aiLastError = nil
            aiState = latest
            log(approve ? tr("已批准 AI 审批请求") : tr("已拒绝 AI 审批请求"))
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            refreshAIState()
            return false
        } catch {
            aiLastError = error.localizedDescription
            refreshAIState()
            return false
        }
    }

    func loadAIAuditPage(before: Int64? = nil, limit: Int = 50) {
        aiAuditPage = aiHost.loadAuditPage(before: before, limit: limit)
    }

    func exportAIAuditPageJSONL(before: Int64? = nil, limit: Int = 50) -> Result<(jsonl: String, nextBefore: Int64?), AIUserMessageError> {
        do {
            let result = try aiHost.exportAuditPageJSONL(before: before, limit: limit)
            return .success(result)
        } catch let denial as AIDenial {
            return .failure(.init(message: AIControlStrings.denialText(denial)))
        } catch AIAuditLog.Failure.notDirectory {
            return .failure(.init(message: tr("尚未生成审计日志，暂无可导出内容。")))
        } catch {
            return .failure(.init(message: tr("导出审计日志失败：%@", error.localizedDescription)))
        }
    }

    /// 锚定当前展示的审计页面执行导出，并在交付文件前逐条核对数量、顺序与行身份（#348）。
    func exportDisplayedAIAuditPage(_ page: AIAuditPageResult? = nil) -> Result<AIAuditExportPayload, AIUserMessageError> {
        let displayed = page ?? aiAuditPage
        let request: AIAuditPageExport.Request
        switch AIAuditPageExport.plan(for: displayed) {
        case .success(let planned):
            request = planned
        case .failure(let error):
            return .failure(error)
        }
        switch exportAIAuditPageJSONL(before: request.before, limit: request.limit) {
        case .failure(let error):
            return .failure(error)
        case .success(let exported):
            switch AIAuditPageExport.verify(jsonl: exported.jsonl, matches: displayed.records) {
            case .success:
                return .success(AIAuditExportPayload(
                    jsonl: exported.jsonl,
                    recordCount: displayed.records.count,
                    nextBefore: exported.nextBefore,
                    request: request
                ))
            case .failure(let error):
                return .failure(error)
            }
        }
    }

    @discardableResult
    func runAICLIAction(_ action: AICLIPath.Action) -> Bool {
        do {
            let report = try aiHost.runCLIAction(action)
            aiCLIHealth = report
            aiLastError = nil
            if action == .install { log(tr("已安装 CLI 链接（~/.local/bin/msds-ai-cli）")) }
            if action == .uninstall { log(tr("已卸载 CLI 链接（~/.local/bin/msds-ai-cli）")) }
            return true
        } catch let denial as AIDenial {
            aiLastError = AIControlStrings.denialText(denial)
            if action != .health {
                aiCLIHealth = try? aiHost.runCLIAction(.health)
            }
            return false
        } catch {
            aiLastError = error.localizedDescription
            if action != .health {
                aiCLIHealth = try? aiHost.runCLIAction(.health)
            }
            return false
        }
    }

    /// 供回环集成测试直接启动/停止 `DSClient`（不拉起 WebUI/RadioProbe/IOKit，端口完全隔离）。
    func startClientForAITest() {
        heartbeatBox.beat()
        syncClientConfig()
        client.start()
    }

    func stopClientForAITest() {
        handleAppWillTerminate()
        client.stop()
    }

    nonisolated func beatHeartbeatForAITest() {
        heartbeatBox.beat()
    }

    /// 诊断记录启动：建目录、补上次异常退出的标记、清理过期文件并接控制环探针，
    /// 并建好上传队列（共享开关打开时才会上传）。不启动控制环，测试可直接调用并指定目录与传输层。
    func startSessionRecording(directory sessionsDirectory: URL? = nil, outboxDirectory: URL? = nil,
                               transport: (any DiagnosticsTransport)? = nil, endpoints: [URL]? = nil,
                               monitorsSystemPath: Bool = true) {
        guard !SessionLogFormat.disabledByEnvironment() else { return }
        sessionRecorder.onDiagnostic = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.log(self.sessionDiagnosticText(message))
            }
        }
        sessionRecorder.start(directory: sessionsDirectory ?? appSupport().subdirectory("Sessions"))
        sessionRecorder.onFinish = { [weak self] url, _, _ in
            // 记录队列上回调；入队的压缩与读盘在上传器里走后台
            Task { @MainActor in self?.diagnosticsUploader?.enqueue(sessionFile: url) }
        }
        client.tickObserver = { [sessionRecorder] trace in sessionRecorder.noteTick(trace) }
        let uploader = DiagnosticsUploader(endpoints: endpoints ?? Self.diagnosticsEndpoints(),
                                           outboxDirectory: outboxDirectory ?? appSupport().subdirectory("Outbox"),
                                           transport: transport ?? URLSessionDiagnosticsTransport(),
                                           monitorsSystemPath: monitorsSystemPath)
        uploader.onEvent = { [weak self] event in
            guard let self else { return }
            self.log(self.diagnosticsEventText(event))
        }
        // 安全门：使能期间绝不上传
        uploader.mayUpload = { [weak self] in !(self?.enabled ?? true) }
        diagnosticsUploader = uploader
        uploader.setSharing(diagnosticsSharing)
    }

    private func enabledChangedForSession(_ isOn: Bool) {
        if isOn {
            // 新会话不继承空闲期迟到事件留下的结束原因上下文（#450）
            sessionEndContext = nil
            // 先停下在途的上传，再做别的：使能期间控制环与网络都不该被上传打扰
            diagnosticsUploader?.pause()
            sessionRecorder.begin(manifest: sessionManifest(practice: sessionBeginIsPractice))
        } else {
            let context = sessionEndContext ?? (.operatorDisable, "")
            sessionEndContext = nil
            sessionRecorder.end(reason: context.reason, detail: context.detail)
            if context.reason != .appQuit { diagnosticsUploader?.resume() }
        }
        sessionBeginIsPractice = false
    }

    func recordSessionLink(_ state: DSClient.CommState) {
        switch state {
        case .connected(let host):
            sessionRecorder.noteLink(connected: true, host: host)
            armE2EEnableProbeIfEligible()
        case .searching, .idle:
            sessionRecorder.noteLink(connected: false)
        }
    }

    /// 运行环境快照（begin 行）。不含主机名、用户名、文件路径；队伍号与机器人地址按 ADR-0011 保留。
    func sessionManifest(practice: Bool) -> SessionManifest {
        var manifest = SessionManifest()
        let info = Bundle.main.infoDictionary
        let process = ProcessInfo.processInfo
        manifest.appVersion = info?["CFBundleShortVersionString"] as? String ?? ""
        manifest.build = info?["CFBundleVersion"] as? String ?? ""
        manifest.osVersion = process.operatingSystemVersionString
        manifest.architecture = Self.compileArchitecture
        manifest.cpuCores = process.processorCount
        manifest.memoryGB = Int((Double(process.physicalMemory) / 1_073_741_824).rounded())
        manifest.language = languageMode.rawValue
        manifest.protocolKind = effectiveProtocolKind.rawValue
        if case .connected(let host) = commState {
            manifest.connectedHost = host
            manifest.simulator = Self.isLoopbackIPv4(host)
        }
        manifest.teamNumber = teamNumber
        manifest.manualIP = effectiveManualIP.trimmingCharacters(in: .whitespaces)
        manifest.candidates = DSClient.sendCandidates(
            manualIP: manifest.manualIP.isEmpty ? nil : manifest.manualIP, teamNumber: teamNumber)
        manifest.mode = "\(mode)"
        manifest.alliance = "\(alliance)"
        manifest.practice = practice
        let configuration = client.configurationSnapshot
        manifest.controlPeriodMS = Int((configuration.controlPeriod * 1000).rounded())
        manifest.silenceLimitMS = Int((configuration.silenceLimit * 1000).rounded())
        manifest.heartbeatLimitMS = Int((configuration.heartbeatLimit * 1000).rounded())
        return manifest
    }

    /// E2E 专用（`MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE=<秒>`）：连上**本机模拟器** 1 秒后开始检查主线程平稳度，
    /// 等距上次主线程 >100ms 间隔满 1.5s 且当前心跳年龄 <50ms 时再使能一次，从实际使能起计时 `seconds` 秒后自动失能，
    /// 用来在打包版里端到端验证使能诊断记录与共享上传。三重闸门——AUTO_SIM 会话、已连接、对端是回环地址——任一
    /// 不满足即忽略，绝不会对真实机器人生效。首次检查后最多顺延 11s，仍不平稳则保持失能放弃使能（fail-closed）；
    /// 使能期间 200ms 看门狗阈值与全部安全门原样生效，普通用户不设该环境变量时完全不进入本路径。
    private func armE2EEnableProbeIfEligible() {
        guard case .connected(let host) = commState else { return }
        guard !e2eEnableProbeArmed, autoSimLoopbackDestination,
              let raw = DSEnvironment.currentString("E2E_ENABLE_PROBE"),
              let seconds = Double(raw), seconds > 0, seconds <= 60 else { return }
        e2eEnableProbeArmed = true
        let generation = e2eSessionGeneration
        log(tr("E2E 使能探针：1 秒后检查主线程平稳度，平稳后使能 %.1f 秒（仅本机模拟器）", seconds))
        scheduleE2ECallback(after: 1.0) { [weak self] in
            self?.runE2EEnableProbeAttempt(generation: generation, enableSeconds: seconds, waited: 0)
        }
        if let quitDelay = Self.e2eQuitProbeDelay(environment: ProcessInfo.processInfo.environment,
                                                  autoSim: Self.isAutoSim, host: host) {
            recording = true
            log(tr("E2E 退出探针：%.1f 秒后使能并正常退出（仅本机模拟器）", quitDelay))
            scheduleE2ECallback(after: quitDelay) { [weak self] in
                guard let self else { return }
                if let blockReason = self.e2eQuitProbeBlockReason(expectedGeneration: generation) {
                    self.log(tr("E2E 退出探针：触发阶段被拦截（%@），取消正常退出（仅本机模拟器）", blockReason))
                    return
                }
                self.log(tr("E2E 退出探针：已到达触发时间，准备使能并在 1.0 秒后正常退出（仅本机模拟器）"))
                self.setEnabled(true)
                guard self.enabled else {
                    self.log(tr("E2E 退出探针：安全门拒绝使能，取消正常退出（仅本机模拟器）"))
                    return
                }
                self.scheduleE2ECallback(after: 1.0) { [weak self] in
                    guard let self else { return }
                    // 退出前 1s 内若已失能（例如人工失能或看门狗已 fail-closed 失能），正常退出仍须执行——
                    // NSApp.terminate 的 willTerminate 钩子会走完整生命周期失能与抓包收尾；急停/换目标/重连照旧拦截。
                    if let blockReason = self.e2eQuitProbeBlockReason(expectedGeneration: generation) {
                        self.log(tr("E2E 退出探针：终止阶段被拦截（%@），取消正常退出（仅本机模拟器）", blockReason))
                        return
                    }
                    self.log(tr("E2E 退出探针：即将调用 NSApp.terminate 正常退出（enabled=%@，仅本机模拟器）",
                                self.enabled ? "true" : "false"))
                    self.performE2EProbeTermination()
                }
            }
        }
    }

    private func e2eQuitProbeBlockReason(expectedGeneration: UInt64) -> String? {
        if estopEngaged { return "estopEngaged" }
        if e2eSessionGeneration != expectedGeneration { return "sessionGenerationChanged" }
        if !autoSimLoopbackDestination { return "nonLoopbackDestination" }
        return nil
    }

    private func runE2EEnableProbeAttempt(generation: UInt64, enableSeconds: TimeInterval, waited: TimeInterval) {
        guard !e2eEnableProbeCompleted else { return }
        guard e2eSessionGeneration == generation, autoSimLoopbackDestination, !estopEngaged else {
            e2eEnableProbeCompleted = true
            return
        }
        let quiet: Bool
        if let e2eMainThreadQuietForTest {
            quiet = e2eMainThreadQuietForTest()
        } else {
            let state = heartbeatBox.quietState()
            quiet = state.beatAge < 0.05 && state.sinceLastStall >= 1.5
        }
        if !quiet {
            let nextWaited = waited + 0.25
            guard nextWaited <= 11.0 else {
                e2eEnableProbeCompleted = true
                log(tr("E2E 使能探针：主线程持续未平稳，放弃本次自动使能（保持失能，仅本机模拟器）"))
                return
            }
            log(tr("E2E 使能探针：主线程未平稳，0.25 秒后重查（已顺延 %.1f 秒，仅本机模拟器）", nextWaited))
            scheduleE2ECallback(after: 0.25) { [weak self] in
                self?.runE2EEnableProbeAttempt(generation: generation, enableSeconds: enableSeconds, waited: nextWaited)
            }
            return
        }
        e2eEnableProbeCompleted = true
        applyE2EProbeCommand(true, sessionGeneration: generation)
        guard enabled else {
            log(tr("E2E 使能探针：安全门拒绝本次使能（保持失能，仅本机模拟器）"))
            return
        }
        scheduleE2ECallback(after: enableSeconds) { [weak self] in
            self?.applyE2EProbeCommand(false, sessionGeneration: generation)
        }
    }

    func applyE2EProbeCommand(_ enable: Bool, sessionGeneration: UInt64? = nil) {
        // The operator may have changed the destination since the timer was armed.
        guard autoSimLoopbackDestination else { return }
        if let sessionGeneration, sessionGeneration != e2eSessionGeneration { return }
        setEnabled(enable)
    }

    private func scheduleE2ECallback(after delay: TimeInterval, operation: @MainActor @escaping () -> Void) {
        if let e2eScheduleAfterForTest {
            e2eScheduleAfterForTest(delay, operation)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { operation() }
            }
        }
    }

    private func performE2EProbeTermination() {
        if let e2eTerminateForTest { e2eTerminateForTest() } else { NSApp.terminate(nil) }
    }

    private func sessionDiagnosticText(_ message: SessionRecorder.Diagnostic) -> String {
        switch message {
        case .saved(let name): return tr("诊断记录已保存：%@", name)
        case .startFailed(let name): return tr("诊断记录无法创建（%@），本次使能没有记录", name)
        case .writeFailed(let name): return tr("诊断记录写入中断（%@），本次使能的记录不完整", name)
        }
    }

    private func diagnosticsEventText(_ event: DiagnosticsUploaderEvent) -> String {
        switch event {
        case .enqueued(let name): return tr("诊断记录已加入上传队列：%@", name)
        case .uploaded(let name): return tr("诊断记录已上传：%@", name)
        case .retryScheduled(let name, let attempts, let error):
            return tr("诊断记录暂未发出（第 %d 次：%@），稍后重试：%@", attempts, error, name)
        case .rejected(let name, let status): return tr("接收端拒收了诊断记录（HTTP %d）：%@", status, name)
        case .prepareFailed(let name): return tr("诊断记录无法打包上传：%@", name)
        case .dropped(let count): return tr("待发送的诊断记录超过上限，丢弃最旧的 %d 份", count)
        case .sharingDisabled(let removed): return tr("已关闭共享，删除 %d 份待发送的诊断记录", removed)
        }
    }

    /// 测试入口：拿到底层的上传器（注入时钟、模拟网络变化）。
    var diagnosticsUploaderForTest: DiagnosticsUploader? { diagnosticsUploader }

    /// 测试同步点：等此前提交的记录操作执行完，再推进一拍（取 tick 落盘、检查尾段到期）。
    func pumpSessionRecording() {
        sessionRecorder.flush()
        sessionRecorder.pump()
    }

    /// 测试同步点：立即收尾正在进行的记录（保留已登记的结束原因），不等待尾段。
    func finishSessionRecordingNow() {
        sessionRecorder.finishForAppQuit()
    }

    // MARK: 日志

    private func appendBattery(_ v: Float) {
        // 5Hz 节流：应答 50Hz 全量入列会造成 12s 窗口与 50Hz UI 失效
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastBatterySampleAt >= 0.2 else { return }
        lastBatterySampleAt = now
        batteryHistory.append(v)
        if batteryHistory.count > 600 { batteryHistory.removeFirst(batteryHistory.count - 600) }
    }

    func log(_ line: String) {
        let text = "[\(Self.logTimeFormatter.string(from: Date()))] \(line)"
        if Diag.enabled {
            Diag.write(text)
        }
        dsEvents.append(LogLine(id: nextRowID(), text: text))
        if dsEvents.count > 1000 { dsEvents.removeFirst(500) }
        sessionRecorder.noteEvent(line)
    }

    /// 列表行身份发号器：滑窗截断（removeFirst）会让 `id: \.offset` 的全部行身份
    /// 整体漂移，SwiftUI diff 与 proxy.scrollTo 都会错位
    private func nextRowID() -> Int {
        rowIDCounter += 1
        return rowIDCounter
    }
    @ObservationIgnored private var rowIDCounter = 0
}

// MARK: - 手柄槽位模型

struct JoystickSlot: Identifiable, Equatable {
    var id: String { uniqueID }
    /// 物理槽号——座次唯一真值。紧凑数组按它排序，但编号可不连续（拖放留下的空洞不在数组里）。
    var index: Int {
        didSet {
            if index != oldValue { cachedDescriptor.index = index }
        }
    }
    var uniqueID: String
    var name: String {
        didSet {
            if name != oldValue { cachedDescriptor.name = String(name.prefix(60)) }
        }
    }
    var vendorID: Int
    var productID: Int
    var axes: [Float] {
        didSet {
            if axes.count != oldValue.count {
                cachedDescriptor.axisTypes = Self.makeAxisTypes(axisCount: axes.count, axisUsages: axisUsages)
            }
        }
    }
    /// 与 axes 对齐的 HID usage（皮肤语义映射用；XInput 归一设备为重排后的 usage）。
    var axisUsages: [UInt32] {
        didSet {
            if axisUsages != oldValue {
                cachedDescriptor.axisTypes = Self.makeAxisTypes(axisCount: axes.count, axisUsages: axisUsages)
            }
        }
    }
    var buttons: UInt64
    var buttonCount: Int {
        didSet {
            if buttonCount != oldValue { cachedDescriptor.buttonCount = buttonCount }
        }
    }
    var povs: [Int16] {
        didSet {
            if povs.count != oldValue.count { cachedDescriptor.povCount = povs.count }
        }
    }
    var isXbox: Bool {
        didSet {
            if isXbox != oldValue {
                cachedDescriptor.isXbox = isXbox
                cachedDescriptor.type = isXbox ? 1 : 20
            }
        }
    }
    var mode: GamepadInputMode
    var polarity: GamepadStickPolarity
    var usbLocationID: UInt32?
    var triggerAxisRange: GamepadTriggerRange
    private var cachedDescriptor: NICodec.JoystickDescriptor

    var data: JoystickData {
        JoystickData(axes: axes, buttonCount: buttonCount, buttons: buttons, povs: povs)
    }

    /// 空槽的线上描述符占位：槽号真实、type = -1（无设备），其余字段为空。
    static func emptyDescriptor(index: Int) -> NICodec.JoystickDescriptor {
        var d = NICodec.JoystickDescriptor()
        d.index = index
        d.type = -1
        return d
    }

    private static func makeAxisTypes(axisCount: Int, axisUsages: [UInt32]) -> [UInt8] {
        (0 ..< axisCount).map { index in
            let usage = index < axisUsages.count ? axisUsages[index] : 0
            switch usage {
            case 0x30, 0x33: return 0 // X / Rx
            case 0x31, 0x34: return 1 // Y / Ry
            case 0x32: return 2       // Z
            case 0x35: return 3       // Rz / Twist
            case 0x36, 0x37: return 4 // Slider / Dial / Throttle
            default: return 0
            }
        }
    }

    private static func buildDescriptor(
        index: Int,
        name: String,
        isXbox: Bool,
        axisCount: Int,
        axisUsages: [UInt32],
        buttonCount: Int,
        povCount: Int
    ) -> NICodec.JoystickDescriptor {
        var d = NICodec.JoystickDescriptor()
        d.index = index
        d.isXbox = isXbox
        d.type = isXbox ? 1 : 20 // XInput Gamepad / HID Joystick
        d.name = String(name.prefix(60))
        d.axisTypes = makeAxisTypes(axisCount: axisCount, axisUsages: axisUsages)
        d.buttonCount = buttonCount
        d.povCount = povCount
        return d
    }

    var descriptor: NICodec.JoystickDescriptor { cachedDescriptor }

    init(index: Int, device: HIDDeviceSnapshot) {
        self.index = index
        self.uniqueID = device.uniqueID
        self.name = device.name
        self.vendorID = device.vendorID
        self.productID = device.productID
        self.axes = device.axes
        self.axisUsages = device.axisUsages
        self.buttons = device.buttons
        self.buttonCount = device.buttonCount
        self.povs = device.povs
        self.isXbox = device.isXbox
        self.mode = device.mode
        self.polarity = device.polarity
        self.usbLocationID = device.usbLocationID
        self.triggerAxisRange = device.triggerAxisRange
        self.cachedDescriptor = Self.buildDescriptor(
            index: index, name: device.name, isXbox: device.isXbox,
            axisCount: device.axes.count, axisUsages: device.axisUsages,
            buttonCount: device.buttonCount, povCount: device.povs.count
        )
    }

    mutating func apply(_ device: HIDDeviceSnapshot) {
        let usagesChanged = axisUsages != device.axisUsages
        axes = device.axes
        if usagesChanged { axisUsages = device.axisUsages }
        buttons = device.buttons
        if buttonCount != device.buttonCount { buttonCount = device.buttonCount }
        povs = device.povs
        if name != device.name { name = device.name }
        if isXbox != device.isXbox { isXbox = device.isXbox }
        mode = device.mode
        polarity = device.polarity
        usbLocationID = device.usbLocationID
        triggerAxisRange = device.triggerAxisRange
    }
}

extension GamepadSample {
    /// 槽位 → 皮肤映射输入样本（纯转换，无状态）。
    init(slot: JoystickSlot) {
        self.init(name: slot.name, vendorID: slot.vendorID, productID: slot.productID,
                  axes: slot.axes, axisUsages: slot.axisUsages,
                  buttons: slot.buttons, povs: slot.povs,
                  mode: slot.mode, polarity: slot.polarity,
                  triggerAxisRange: slot.triggerAxisRange)
    }
}

// MARK: OpMode hash 盒（主线程写、控制环读）

final class OpModeHashBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func set(_ v: UInt64) { lock.lock(); value = v; lock.unlock() }
    func get() -> UInt64 { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - 录制开关（线程安全）

extension DSModel {
    fileprivate func updateRecorder() {
        if recording {
            recorderBox.start(directory: appSupport().subdirectory("captures")) { url in
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd-HHmmss"
                return url.appendingPathComponent("capture-\(formatter.string(from: Date())).dsrec")
            }
            if let name = recorderBox.currentFileName { log(tr("抓包录制开始：%@", name)) }
        } else {
            recorderBox.stop()
        }
    }
}

final class RecorderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: PacketRecorder?
    private(set) var currentFileName: String?

    func record(_ dir: RecordedDirection, _ data: Data) {
        lock.lock(); defer { lock.unlock() }
        recorder?.record(dir, data)
    }

    func start(directory: URL, naming: @escaping (URL) -> URL) {
        lock.lock(); defer { lock.unlock() }
        guard recorder == nil else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = naming(directory)
        do {
            recorder = try PacketRecorder(fileURL: url)
            currentFileName = url.lastPathComponent
        } catch {
            currentFileName = nil
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        recorder?.close()
        recorder = nil
        currentFileName = nil
    }
}

/// 带稳定身份的单行日志（Console / DS 事件列表用）
struct LogLine: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
}

struct CPUPoint: Sendable {
    var t: Date
    var loads: [Float]
}

struct LossPoint: Sendable {
    var t: Date
    var loss: Double
}

// MARK: - Dashboard

/// 声明顺序即展示与启动顺序（字母序：AdvantageScope、Elastic、Shuffleboard）。
/// rawValue 是持久化值与 WebUI 旧键取值，改名属契约变更，不顺手改。
enum DashboardKind: String, CaseIterable, Identifiable {
    case advantageScope = "AdvantageScope"
    case elastic = "Elastic"
    case shuffleboard = "Shuffleboard"

    var id: String { rawValue }

    /// `open -a` 的应用名：与既有启动逻辑逐项一致（Shuffleboard 安装名是小写）。
    var applicationName: String {
        switch self {
        case .advantageScope: return "AdvantageScope"
        case .elastic: return "Elastic"
        case .shuffleboard: return "shuffleboard"
        }
    }

    /// 逗号分隔列表解析（持久化新键与 WebUI 新键共用）。
    /// 空串 = 全部取消（合法）；含未知项 = 非法（nil），由调用方决定回退或报错。
    static func selection(from raw: String) -> Set<DashboardKind>? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        var result: Set<DashboardKind> = []
        for token in trimmed.split(separator: ",") {
            let name = token.trimmingCharacters(in: .whitespaces)
            guard let kind = DashboardKind(rawValue: name) else { return nil }
            result.insert(kind)
        }
        return result
    }
}

/// Dashboard 启动（一次启动所有选中项）。
/// `open` 可注入：单元测试只记录调用，绝不真正打开外部 App。
struct DashboardLauncher {
    /// 默认实现：`/usr/bin/open -a <应用名>`，等待 `/usr/bin/open` 退出并检查退出码，未安装或启动失败时抛错。
    static func openApplication(named appName: String) throws {
        let process = Process()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", appName]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.availableData
            try? stderrPipe.fileHandleForReading.close()
            let detail = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = detail.isEmpty
                ? "open -a \(appName) exited with status \(process.terminationStatus)"
                : detail
            throw NSError(domain: "MatchSticksDriverStaion.DashboardLauncher",
                          code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        try? stderrPipe.fileHandleForReading.close()
    }

    static func openWithSystem(_ kind: DashboardKind) throws {
        try openApplication(named: kind.applicationName)
    }

    var open: (DashboardKind) throws -> Void = DashboardLauncher.openWithSystem

    /// 按字母序启动；单项失败不阻断其余项。返回成功提交给系统的项与失败原因。
    func launch(_ kinds: [DashboardKind]) -> (launched: [DashboardKind], failures: [DashboardKind: String]) {
        let ordered = DashboardKind.allCases.filter { kinds.contains($0) }
        var launched: [DashboardKind] = []
        var failures: [DashboardKind: String] = [:]
        for kind in ordered {
            do {
                try open(kind)
                launched.append(kind)
            } catch {
                failures[kind] = error.localizedDescription
            }
        }
        return (launched, failures)
    }
}
