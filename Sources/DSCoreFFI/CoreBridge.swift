// DSCoreFFI — C ABI over DSCore for the Tauri shell (Rust) on macOS / Windows / Linux.
//
// 设计：
// - 一个 CoreBridge 持有一个 DSClient；控制环线程由 DSClient 自带，所有跨线程状态经 lock 保护。
// - 输入：UI 写「控制意图」（使能 / 急停锁存 / 模式 / 联盟）与手柄快照（JSON），DSClient 每个控制周期
//   通过 snapshotProvider 读取。使能门禁复用 DSCore 的 SafetyGate（未连接 / 急停锁存 / 看门狗异常拒绝使能）。
// - 输出：DSClient 的 Event 在桥接层累积成状态对象；Rust 以 50 Hz 轮询 pollJSON 取走 JSON 字符串。
// - 急停：UI 置位 → 锁存（快照 control.estop = 1，直到 clearEstop）；clearEstop = 清锁存 + 发 restartCode 请求脉冲
//   （与现有 App 的 E-Stop 复位语义一致：先清锁存再脉冲，避免同包重锁）。
// - 心跳：UI 存活由 heartbeat() 打点；DSClient 的 heartbeatAge 读取打点时间，超时即看门狗冻结使能输出。
import Foundation
import DSCore

public final class CoreBridge: @unchecked Sendable {
    public static let version = "0.1.0-ffi.0"

    public struct JoystickInput: Decodable {
        public var axes: [Float]
        public var buttons: UInt64
        public var buttonCount: Int
        public var povs: [Int16]?
        public var isXbox: Bool?
        public var type: Int8?
        public var name: String?
        public var axisTypes: [UInt8]?
        public var povCount: Int?
    }

    public struct Status: Codable {
        public var commState = "idle"
        public var host: String?
        public var enabled = false
        public var estopLatched = false
        public var mode: Int = 0
        public var alliance: Int = 0
        public var enableRefused: String?
        public var watchdogTripped = false
        public var autoDisabledReason: String?
        public var lossPercent: Double?
        public var rttMillis: Double?
        public var txCount: UInt64?
        public var rxCount: UInt64?
        public var batteryVoltage: Float?
        public var ramUsedBytes: UInt32?
        public var ramTotalBytes: UInt32?
        public var diskFreeBytes: UInt32?
        public var watchdogFed: Bool?
        public var cpuCores: [[Float]] = []
        public var canUtilizationPercent: Float?
        public var canBusOffCount: UInt32?
        public var canTxFullCount: UInt32?
        public var robot: [String: Bool] = [:]
        public var opModes: [[String: String]] = []
        public var joystickCount = 0
        public struct Practice: Codable {
            public var active = false
            public var phase = "idle"
            public var phaseName = ""
            public var remaining: Double = 0
            public var progress: Double = 0
        }
        public struct Event: Codable {
            public var seq: UInt64
            public var kind: String
            public var value: String
        }
        public var practice = Practice()
        public var events: [Event] = []
        public var logs: [String] = []
        public var logSeq: UInt64 = 0
        // 安全对等状态（ADR-0020）
        public var remoteEstopReported = false
        public var watchdogHealthy = true
        public var globalStopReady = false
        public var globalStopState = "notReported"
        public var stopGateExempt = false
        public var probeSession = false
        public var canEnable = false
        public var enableRefusal: String?
        public var canStartPractice = false
        public var practiceRefusal: String?
        public var configLocked = false
        public var heartbeatAgeMillis: Int?
    }

    public static let wireJoystickSlotCount = 6

    public enum GlobalStopState: Int32, Sendable {
        case ready = 0, permissionRequired = 1, listenerUnavailable = 2, secureInput = 3, notSupported = 4, notReported = 5
        public var name: String {
            switch self {
            case .ready: return "ready"
            case .permissionRequired: return "permissionRequired"
            case .listenerUnavailable: return "listenerUnavailable"
            case .secureInput: return "secureInput"
            case .notSupported: return "notSupported"
            case .notReported: return "notReported"
            }
        }
    }
    public enum LifecycleReason: Int32, Sendable { case appQuit = 0, systemSleep = 1, screenLocked = 2, userSwitch = 3, displaySleep = 4, windowClosed = 5 }
    public enum StopKey: Int32, Sendable { case space = 1, enter = 2, backspace = 3 }
    public enum StopKeySource: Int32, Sendable { case foreground = 0, global = 1 }
    public enum StopKeyAction: String, Sendable { case estop, disable, autonomousStop }
    public enum Refusal: String, Sendable {
        case remoteEstop, estopLatched, notConnected, watchdogUnhealthy, globalStopUnavailable, practiceActive, enabled, configChanging
    }

    private let lock = NSLock()
    private let client: DSClient
    private let now: () -> Date
    private var snapshot = DSClient.Snapshot()
    private var globalStopState: GlobalStopState = .notReported
    private var probeSessionRequested = false
    private var manualIPIsLoopback = false
    private var disableSenderForTest: ((String) -> Void)?

    public static func monotonicNow() -> Date {
        Date(timeIntervalSince1970: ProcessInfo.processInfo.systemUptime)
    }
    private var estopLatched = false
    private var heartbeatAt = Date()
    private var status = Status()
    private var logRing: [String] = []
    private let logLimit = 200
    private var sequencer = PracticeSequencer()
    private var practiceLastTick: Date?
    private var eventSeq: UInt64 = 0
    private var eventRing: [Status.Event] = []
    private let eventLimit = 50

    public init(client: DSClient = DSClient(), now: @escaping () -> Date = CoreBridge.monotonicNow) {
        self.client = client
        self.now = now
        client.snapshotProvider = { [weak self] in self?.currentSnapshot ?? DSClient.Snapshot() }
        client.heartbeatAge = { [weak self] in self?.heartbeatAge() ?? 0 }
        client.eventHandler = { [weak self] event in self?.handleClientEvent(event) }
        client.tickHook = { [weak self] _, _ in self?.practiceTick() }
    }

    // MARK: - 安全对等接缝（ADR-0020）：先立接口，行为由 CoreBridgeSafetyTests 先红后绿

    public func setDisableSenderForTest(_ sender: ((String) -> Void)?) {
        lock.lock(); disableSenderForTest = sender; lock.unlock()
    }

    public var currentSnapshot: DSClient.Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    public func setGlobalStopState(_ state: GlobalStopState) {
        lock.lock(); defer { lock.unlock() }
        globalStopState = state
    }

    public func setProbeSession(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        probeSessionRequested = enabled
    }

    public static func enableRefusal(for gate: SafetyGate.State) -> Refusal? {
        if !gate.commConnected { return .notConnected }
        if !gate.watchdogHealthy { return .watchdogUnhealthy }
        if gate.estopEngaged { return .estopLatched }
        return nil
    }

    public static func stopAction(key: StopKey, source: StopKeySource, enabled: Bool, practice: Bool,
                                  autonomous: Bool, textFocused: Bool, commandModified: Bool) -> StopKeyAction? {
        nil
    }

    public func lifecycleDisable(reason: LifecycleReason) {
        lock.lock(); defer { lock.unlock() }
        snapshot.control.enabled = false
        status.enabled = false
    }

    public func triggerEstop() {
        setControl(enabled: false, estop: true, mode: Int(snapshot.control.mode.rawValue), alliance: Int(snapshot.alliance.rawValue))
    }

    public func triggerDisable() {
        setControl(enabled: false, estop: false, mode: Int(snapshot.control.mode.rawValue), alliance: Int(snapshot.alliance.rawValue))
    }

    public func triggerAutonomousStop() {
        lock.lock(); let autonomous = snapshot.control.enabled && snapshot.control.mode == .autonomous; lock.unlock()
        if autonomous { triggerDisable() }
    }

    @discardableResult
    public func handleStopKey(_ key: StopKey, source: StopKeySource, textFocused: Bool, commandModified: Bool) -> Bool {
        false
    }

    // MARK: - 输入

    @discardableResult
    public func configure(team: Int32, manualIP: String?, protocolKind: Int32) -> Bool {
        let kind: DSClient.ProtocolKind = protocolKind == 1 ? .mrc : .ni
        client.updateConfig { config in
            config.teamNumber = Int(team)
            config.manualIP = (manualIP?.isEmpty == false) ? manualIP : nil
            config.protocolKind = kind
        }
        return true
    }

    public func start() { client.start() }
    public func stop() { client.stop() }
    public func refreshConnection() { client.refreshConnection() }

    /// 控制意图。estop == true 置位并锁存；false 不清除（清除走 clearEstop）。
    public func setControl(enabled: Bool, estop: Bool, mode: Int, alliance: Int) {
        lock.lock(); defer { lock.unlock() }
        if estop { estopLatched = true }
        snapshot.control.estop = estopLatched
        snapshot.control.mode = NIMode(rawValue: UInt8(clamping: mode)) ?? .teleoperated
        snapshot.alliance = AllianceStation(rawValue: UInt8(clamping: alliance)) ?? .red1
        let gate = SafetyGate.State(
            commConnected: status.commState == "connected",
            watchdogHealthy: !status.watchdogTripped,
            estopEngaged: estopLatched,
            currentlyEnabled: snapshot.control.enabled
        )
        if enabled {
            if SafetyGate.canEnableNow(gate) {
                snapshot.control.enabled = true
                status.enableRefused = nil
            } else {
                snapshot.control.enabled = false
                let reason = !gate.commConnected ? "not connected" : (gate.estopEngaged ? "E-Stop latched" : "watchdog tripped")
                status.enableRefused = reason
                appendLog("Enable refused: \(reason)")
            }
        } else {
            snapshot.control.enabled = false
        }
        status.enabled = snapshot.control.enabled
        status.estopLatched = estopLatched
        status.mode = Int(snapshot.control.mode.rawValue)
        status.alliance = Int(snapshot.alliance.rawValue)
    }

    /// E-Stop 复位：清锁存 + 立即刷新快照 + 发 restartCode 请求脉冲（与现有 App 语义一致）。
    public func clearEstop() {
        lock.lock()
        guard estopLatched else { lock.unlock(); return }
        estopLatched = false
        snapshot.control.estop = false
        status.estopLatched = false
        lock.unlock()
        client.sendRequestPulse(RequestWord(rebootRoboRIO: false, restartCode: true))
        lock.lock(); appendLog("E-Stop reset requested (restart code)"); lock.unlock()
    }

    @discardableResult
    public func request(rebootRoboRIO: Bool, restartCode: Bool) -> Bool {
        client.sendRequestPulse(RequestWord(rebootRoboRIO: rebootRoboRIO, restartCode: restartCode))
        return true
    }

    /// 手柄快照（JSON 数组，元素为 JoystickInput）。
    @discardableResult
    public func pushJoysticks(json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let inputs = try? JSONDecoder().decode([JoystickInput].self, from: data) else { return false }
        lock.lock(); defer { lock.unlock() }
        var sticks: [JoystickData] = []
        var descriptors: [NICodec.JoystickDescriptor] = []
        for (index, input) in inputs.enumerated() {
            var stick = JoystickData()
            stick.axes = input.axes
            stick.buttonCount = max(0, input.buttonCount)
            stick.buttons = input.buttons
            stick.povs = input.povs ?? []
            sticks.append(stick)
            var descriptor = NICodec.JoystickDescriptor()
            descriptor.index = index
            descriptor.isXbox = input.isXbox ?? false
            if let type = input.type { descriptor.type = type }
            descriptor.name = input.name ?? ""
            descriptor.axisTypes = input.axisTypes ?? []
            descriptor.buttonCount = max(0, input.buttonCount)
            descriptor.povCount = input.povCount ?? (input.povs?.count ?? 0)
            descriptors.append(descriptor)
        }
        snapshot.joysticks = sticks
        snapshot.joystickDescriptors = descriptors
        return true
    }

    // MARK: - 练习赛（PracticeSequencer 由控制环 tick 推进；事件经状态 JSON 的 events 环交给 UI 放音效 / 显示）

    public struct PracticeConfig: Decodable {
        public var autoTime: Double
        public var teleopTime: Double
        public var delayTime: Double
        public var startDelay: Double?
        public var transitionShift: Double?
        public var allianceShift: Double?
        public var endgame: Double?
        public var warningTime: Double?
    }

    /// 预设年份表（PracticeTimingPreset.all）。
    public static func practicePresetsJSON() -> String {
        struct Preset: Codable { var year: Int; var autoTime: Double; var teleopTime: Double; var teleopDelay: Double; var endgameWarningTime: Double? }
        let presets = PracticeTimingPreset.all.map { Preset(year: $0.year, autoTime: $0.autoTime, teleopTime: $0.teleopTime, teleopDelay: $0.teleopDelay, endgameWarningTime: $0.endgameWarningTime) }
        let data = (try? JSONEncoder().encode(presets)) ?? Data("[]".utf8)
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    @discardableResult
    public func practiceStart(json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let cfg = try? JSONDecoder().decode(PracticeConfig.self, from: data) else { return false }
        lock.lock()
        guard !sequencer.phase.isActive else { lock.unlock(); return false }
        let breakdown: PracticeSequencer.TeleopBreakdown? = (cfg.transitionShift != nil && cfg.allianceShift != nil && cfg.endgame != nil)
            ? .init(transitionShift: cfg.transitionShift ?? 0, allianceShift: cfg.allianceShift ?? 0, endgame: cfg.endgame ?? 0)
            : nil
        let config = PracticeSequencer.Config(
            autoTime: cfg.autoTime, teleopTime: cfg.teleopTime, delayTime: cfg.delayTime,
            startDelay: cfg.startDelay, teleopBreakdown: breakdown, teleopWarningTime: cfg.warningTime)
        sequencer = PracticeSequencer(config: config)
        practiceLastTick = Date()
        status.practice.active = true
        let events = sequencer.start()
        applyPracticeEvents(events)
        lock.unlock()
        return true
    }

    public func practiceStop() {
        lock.lock()
        let events = sequencer.abort()
        applyPracticeEvents(events)
        lock.unlock()
    }

    private func practiceTick() {
        lock.lock(); defer { lock.unlock() }
        guard sequencer.phase.isActive else { practiceLastTick = nil; return }
        let now = Date()
        let dt = practiceLastTick.map { max(0, now.timeIntervalSince($0)) } ?? 0
        practiceLastTick = now
        let events = sequencer.tick(dt)
        applyPracticeEvents(events)
    }

    /// 与 DSModel.applyPracticeEvents 同语义：切模式、使能 / 失能、音效与倒计时事件、结束 / 中止。
    private func applyPracticeEvents(_ events: [PracticeSequencer.Event]) {
        for event in events {
            switch event {
            case .entered(let phase):
                let previous = status.practice.phase
                switch phase {
                case .autonomous: snapshot.control.mode = .autonomous
                case .teleoperated, .transitionShift, .allianceShift1, .allianceShift2, .allianceShift3, .allianceShift4, .endgame:
                    snapshot.control.mode = .teleoperated
                default: break
                }
                if previous == "autonomous" && phase == .teleoperated { pushEvent("sound", "autoEnd") }
                switch phase {
                case .autonomous: pushEvent("sound", "matchStart")
                case .delayBeforeTeleop: pushEvent("sound", "autoEnd")
                case .teleoperated, .transitionShift: pushEvent("sound", "teleopStart")
                case .allianceShift1, .allianceShift2, .allianceShift3, .allianceShift4: pushEvent("sound", "allianceShift")
                case .endgame: pushEvent("sound", "endgame")
                default: break
                }
                status.practice.phase = String(describing: phase)
                status.practice.phaseName = phase.displayName
                if phase.isActive { appendLog("Practice → \(phase.displayName)") }
            case .countdown(let cue):
                pushEvent("countdown", cue.rawValue)
            case .enable:
                let gate = SafetyGate.State(commConnected: status.commState == "connected", watchdogHealthy: !status.watchdogTripped,
                                            estopEngaged: estopLatched, currentlyEnabled: snapshot.control.enabled)
                if SafetyGate.canEnableNow(gate) { snapshot.control.enabled = true; status.enableRefused = nil }
                else { appendLog("Practice enable refused: \(status.enableRefused ?? "gate closed")") }
            case .disable:
                snapshot.control.enabled = false
            case .finished:
                if status.practice.phase != "finished" { pushEvent("sound", "matchEnd") }
                status.practice.phase = "finished"; status.practice.phaseName = PracticeSequencer.Phase.finished.displayName
                status.practice.active = false
                appendLog("Practice finished")
            case .endgameWarning:
                pushEvent("sound", "endgame")
            case .aborted:
                status.practice.phase = "finished"; status.practice.phaseName = PracticeSequencer.Phase.finished.displayName
                status.practice.active = false
                pushEvent("sound", "matchStopped")
                appendLog("A-STOP: Practice aborted")
            }
        }
    }

    private func pushEvent(_ kind: String, _ value: String) {
        eventSeq &+= 1
        eventRing.append(Status.Event(seq: eventSeq, kind: kind, value: value))
        if eventRing.count > eventLimit { eventRing.removeFirst(eventRing.count - eventLimit) }
    }

    /// 前端 UI 线程心跳打点（Tauri 命令；后台线程不得代打）。
    public func heartbeat() {
        lock.lock(); heartbeatAt = now(); lock.unlock()
    }

    // MARK: - 输出

    public func pollJSON() -> String {
        lock.lock(); defer { lock.unlock() }
        var current = status
        current.logs = logRing
        current.enabled = snapshot.control.enabled
        current.estopLatched = estopLatched
        current.mode = Int(snapshot.control.mode.rawValue)
        current.alliance = Int(snapshot.alliance.rawValue)
        current.joystickCount = snapshot.joysticks.count
        current.practice.remaining = max(0, sequencer.remaining)
        // 与 DSModel.practiceDisplay 同口径：进度条表示当前阶段内的进度。
        let phaseDuration = sequencer.phaseDuration
        current.practice.progress = sequencer.phase.isActive && phaseDuration > 0
            ? min(1, max(0, 1 - sequencer.remaining / phaseDuration)) : 0
        current.events = eventRing
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(current), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    // MARK: - DSClient 闭包

    private func heartbeatAge() -> Double {
        lock.lock(); defer { lock.unlock() }
        return now().timeIntervalSince(heartbeatAt)
    }

    public func handleClientEvent(_ event: DSClient.Event) {
        handle(event)
    }

    private func handle(_ event: DSClient.Event) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .commState(let state):
            switch state {
            case .idle: status.commState = "idle"; status.host = nil
            case .searching: status.commState = "searching"; status.host = nil
            case .connected(let host): status.commState = "connected"; status.host = host
            }
        case .response(let packet):
            status.batteryVoltage = packet.batteryVoltage
            status.ramUsedBytes = packet.ramUsedBytes
            status.ramTotalBytes = packet.ramTotalBytes
            status.diskFreeBytes = packet.diskFreeBytesValid ? packet.diskFreeBytes : nil
            status.watchdogFed = packet.watchdogFed
            status.cpuCores = packet.cpu.cores
            status.canUtilizationPercent = packet.can.utilizationPercent
            status.canBusOffCount = packet.can.busOffCount
            status.canTxFullCount = packet.can.txFullCount
            status.robot = [
                "estop": packet.status.estop, "brownout": packet.status.brownout,
                "codeStarting": packet.status.codeStarting, "enabled": packet.status.enabled,
                "hasRobotCode": packet.trace.hasRobotCode, "isRoboRIO": packet.trace.isRoboRIO,
                "testMode": packet.trace.testMode, "autonomousMode": packet.trace.autonomousMode,
                "teleopMode": packet.trace.teleopMode, "disabled": packet.trace.disabled,
            ]
        case .tcpEvent:
            break
        case .opModes(let modes):
            status.opModes = modes.map { ["name": $0.name, "group": $0.group, "description": $0.description] }
        case .stats(let loss, let rtt, let tx, let rx):
            status.lossPercent = loss
            status.rttMillis = rtt
            status.txCount = tx
            status.rxCount = rx
        case .watchdogTripped(let frozen):
            status.watchdogTripped = true
            appendLog("Watchdog tripped: UI frozen \(String(format: "%.2f", frozen)) s — enable output suppressed")
        case .watchdogRecovered:
            status.watchdogTripped = false
            appendLog("Watchdog recovered")
        case .autoDisabled(let reason):
            status.autoDisabledReason = reason
            snapshot.control.enabled = false
            appendLog("Auto disabled: \(reason)")
        case .log(let line):
            appendLog(line)
        }
    }

    private func appendLog(_ line: String) {
        logRing.append(line)
        if logRing.count > logLimit { logRing.removeFirst(logRing.count - logLimit) }
        status.logSeq &+= 1
    }
}
