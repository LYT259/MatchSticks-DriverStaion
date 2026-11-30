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
        public var logs: [String] = []
        public var logSeq: UInt64 = 0
    }

    private let lock = NSLock()
    private let client = DSClient()
    private var snapshot = DSClient.Snapshot()
    private var estopLatched = false
    private var heartbeatAt = Date()
    private var status = Status()
    private var logRing: [String] = []
    private let logLimit = 200

    public init() {
        client.snapshotProvider = { [weak self] in self?.currentSnapshot() ?? DSClient.Snapshot() }
        client.heartbeatAge = { [weak self] in self?.heartbeatAge() ?? 0 }
        client.eventHandler = { [weak self] event in self?.handle(event) }
    }

    // MARK: - 输入

    public func configure(team: Int32, manualIP: String?, protocolKind: Int32) {
        let kind: DSClient.ProtocolKind = protocolKind == 1 ? .mrc : .ni
        client.updateConfig { config in
            config.teamNumber = Int(team)
            config.manualIP = (manualIP?.isEmpty == false) ? manualIP : nil
            config.protocolKind = kind
        }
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

    public func request(rebootRoboRIO: Bool, restartCode: Bool) {
        client.sendRequestPulse(RequestWord(rebootRoboRIO: rebootRoboRIO, restartCode: restartCode))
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

    /// UI 心跳打点。
    public func heartbeat() {
        lock.lock(); heartbeatAt = Date(); lock.unlock()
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
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(current), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    // MARK: - DSClient 闭包

    private func currentSnapshot() -> DSClient.Snapshot {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    private func heartbeatAge() -> Double {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(heartbeatAt)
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
            status.diskFreeBytes = packet.diskFreeBytes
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
