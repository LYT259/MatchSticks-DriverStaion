// DSCoreFFI — C ABI over DSCore for the Tauri shell (Rust) on macOS / Windows / Linux.
//
// 设计：
// - 一个 CoreBridge 持有一个 DSClient；控制环线程由 DSClient 自带，所有跨线程状态经 lock 保护。
// - 输入：UI 写「控制意图」（使能 / 急停锁存 / 模式 / 联盟）与手柄快照（JSON），DSClient 每个控制周期
//   通过 snapshotProvider 读取。
// - 输出：DSClient 的 Event 在桥接层累积成状态对象；Rust 以 50 Hz 轮询 pollJSON 取走 JSON 字符串。
// - 安全对等（ADR-0021）：本层是 Tauri 壳唯一的使能路径，原生 App 里由 DSModel 承担的门禁与锁在这里
//   后端强制，不依赖前端按钮的禁用态：
//   • 使能门禁 = DSCore SafetyGate 的全量状态（未连接 / 急停锁存 / 看门狗异常 / 全局停机未就绪 /
//     机器人回传急停），与 SafetyGate.evaluateEnable 同真值表、同优先级；
//   • 全局停机未就绪的唯一豁免 = 显式开启的回环探针会话，且手动 IP 与已连接对端都是回环地址；
//   • 机器人回传急停、看门狗触发、失联、自动失能、全局停机失效、生命周期边界（退出 / 关窗 / 睡眠 /
//     熄屏 / 锁屏 / 切用户）：处理该事件的同一刻落下失能位、中止 Practice，并向机器人补发失能帧；
//   • 运行态配置锁与维护操作锁：使能或 Practice 进行中拒绝改配置 / 切站位 / 维护请求；切模式先失能，
//     且同一请求不得把新模式直接使能；
//   • 急停只走显式复位（clearEstop）；estop = false 的控制意图不清锁存；
//   • 心跳只认前端 UI 线程的打点，后台线程不得代打；
//   • 手柄线上恒为 6 槽，空槽 = 中性数据 + type = -1 描述符。
// - 锁序：不得在持有 lock 时调用 client 的同步接口（updateConfig / stop / sendDisableNow 走 queue.sync，
//   而控制环在 snapshotProvider 里要拿 lock）。失能帧在锁外同步补发，由 DSClient 识别自己的队列。
import Foundation
import DSCore

public final class CoreBridge: @unchecked Sendable {
    public static let version = "0.2.0-ffi.0"
    /// 控制包里的手柄槽数（NI / MRC 协议上限；槽号 0–5），与原生 App 的 wireJoystickSlotCount 一致。
    public static let wireJoystickSlotCount = 6

    /// 壳层上报的全局停机监听状态：Space / Enter 在应用未聚焦时能否被只读观察到。
    public enum GlobalStopState: Int32, Sendable {
        /// 监听就绪：权限已授予、监听线程存活、无安全输入拦截
        case ready = 0
        /// 缺少系统权限（macOS 输入监控）
        case permissionRequired = 1
        /// 监听器不可用（创建失败 / 线程退出 / Wayland 等不支持的平台）
        case listenerUnavailable = 2
        /// 系统处于安全输入（密码框等）：事件流读不到停机键
        case secureInput = 3
        case notSupported = 4
        /// 壳层尚未上报（默认值；按未就绪处理）
        case notReported = 5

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

    /// 生命周期边界的原因（壳层上报）。
    public enum LifecycleReason: Int32, Sendable {
        case appQuit = 0, systemSleep = 1, screenLocked = 2, userSwitch = 3, displaySleep = 4, windowClosed = 5

        public var name: String {
            switch self {
            case .appQuit: return "appQuit"
            case .systemSleep: return "systemSleep"
            case .screenLocked: return "screenLocked"
            case .userSwitch: return "userSwitch"
            case .displaySleep: return "displaySleep"
            case .windowClosed: return "windowClosed"
            }
        }
    }

    /// 壳层的生命周期监视器是否在工作（只进状态 JSON 供诊断）。
    public enum LifecycleMonitorState: Int32, Sendable { case active = 0, unavailable = 1 }

    public enum StopKey: Int32, Sendable { case space = 1, enter = 2, backspace = 3 }
    public enum StopKeySource: Int32, Sendable { case foreground = 0, global = 1 }
    public enum StopKeyAction: String, Sendable { case estop, disable, autonomousStop }

    /// 使能 / Practice 被拒的原因码（稳定标识，文案由前端按语言展示）。
    public enum Refusal: String, Sendable {
        case remoteEstop, estopLatched, notConnected, watchdogUnhealthy, globalStopUnavailable
        case practiceActive, enabled, configChanging, modeChanged
        // 联机房间（ADR-0024）：Ready 之后控制权交给联机时间表；房间里的比赛武装或进行中时同理。
        // 后三个只用在 Ready 的前置状态上（不在房间里 / 房主失联 / 房间不在大厅）。
        case roomReady, roomMatchActive, notInRoom, hostLost, notInLobby
    }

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
        /// 最近一次被拒绝的使能请求的原因码（事件性；当前门禁看 enableRefusal）。
        public var enableRefused: String?
        public var watchdogTripped = false
        public var autoDisabledReason: String?
        public var lossPercent: Double?
        public var rttMillis: Double?
        public var txCount: UInt64?
        public var rxCount: UInt64?
        public var batteryVoltage: Float?
        public var ramBlock: UInt32?
        public var ramFreeBytes: UInt32?
        public var ramUsedBytes: UInt32?
        public var ramTotalBytes: UInt32?
        public var diskFreeBytes: UInt32?
        public var watchdogFed: Bool?
        /// 机器人 0x05 遥测：每项为一颗机器人核心的四档负载（0–100 刻度），不是本机 CPU 数据。
        public var cpuCores: [[Float]] = []
        /// 机器人 0x0E 遥测：总线利用率原始比例（0–1 刻度，与 CANMetrics.utilizationPercent 同口径）；非有限值置 nil。
        public var canUtilizationPercent: Float?
        public var canBusOffCount: UInt32?
        public var canTxFullCount: UInt32?
        /// 机器人应答标志位（强类型值结构，替代 50Hz 10 键 `[String: Bool]` 堆字典分配；未收到应答前编码为 `{}`）。
        public struct RobotFlags: Codable, Equatable, Sendable {
            public var estop = false
            public var brownout = false
            public var codeStarting = false
            public var enabled = false
            public var hasRobotCode = false
            public var isRoboRIO = false
            public var testMode = false
            public var autonomousMode = false
            public var teleopMode = false
            public var disabled = false
            public var populated = false

            public init() {}

            private enum CodingKeys: String, CodingKey {
                case estop, brownout, codeStarting, enabled, hasRobotCode
                case isRoboRIO, testMode, autonomousMode, teleopMode, disabled
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let v = try container.decodeIfPresent(Bool.self, forKey: .estop) { estop = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .brownout) { brownout = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .codeStarting) { codeStarting = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .enabled) { enabled = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .hasRobotCode) { hasRobotCode = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .isRoboRIO) { isRoboRIO = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .testMode) { testMode = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .autonomousMode) { autonomousMode = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .teleopMode) { teleopMode = v; populated = true }
                if let v = try container.decodeIfPresent(Bool.self, forKey: .disabled) { disabled = v; populated = true }
            }

            public func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                guard populated else { return }
                try container.encode(estop, forKey: .estop)
                try container.encode(brownout, forKey: .brownout)
                try container.encode(codeStarting, forKey: .codeStarting)
                try container.encode(enabled, forKey: .enabled)
                try container.encode(hasRobotCode, forKey: .hasRobotCode)
                try container.encode(isRoboRIO, forKey: .isRoboRIO)
                try container.encode(testMode, forKey: .testMode)
                try container.encode(autonomousMode, forKey: .autonomousMode)
                try container.encode(teleopMode, forKey: .teleopMode)
                try container.encode(disabled, forKey: .disabled)
            }
        }
        public var robot = RobotFlags()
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
        // 安全对等状态（ADR-0021）。enableRefusal / canEnable 是门禁的实时判定：
        // 前端的按钮可用性应读它们，而不是在本地按 connected / estop / watchdog 另算一套。
        public var remoteEstopReported = false
        public var watchdogHealthy = true
        public var globalStopReady = false
        public var globalStopState = GlobalStopState.notReported.name
        /// 回环探针豁免生效中（全局停机未就绪，但目标是回环探针）
        public var stopGateExempt = false
        public var probeSession = false
        public var canEnable = false
        public var enableRefusal: String?
        public var canStartPractice = false
        public var practiceRefusal: String?
        public var configLocked = false
        public var lifecycleMonitor = "unknown"
        public var heartbeatAgeMillis: Int?
        /// 联机房间的完整状态（ADR-0024 第 4 节）。不在任何房间里时也带着：role = none。
        public var room: RoomStatus?
    }

    let lock = NSLock()
    private let client: DSClient
    let aiConfiguration: AIDesktopConfiguration
    let ai: AIDesktopControl
    var aiServer: AIDesktopServer?
    let aiAuditOpen = NSLock()
    private let aiEvents = DispatchQueue(label: "DSCoreFFI.AI.audit")
    private let aiEventsSpecificKey = DispatchSpecificKey<Bool>()
    var aiAudit: AIAuditLog?
    var aiStarting = false
    var aiEpoch: UInt64 = 0
    /// 测试钩子：锁外、cutoff / policy_update(off) 调用 releaseAIAudit 前触发（#516）。
    var aiAuditReleaseHookForTest: (() -> Void)?
    /// 测试钩子：锁外、aiListen 置 aiStarting 后、打开审计前触发（#516）。
    var aiAuditListenStartHookForTest: (() -> Void)?
    private var aiConfiguredHost: String?
    private var disablesInFlight = 0
    /// 联机房间（ADR-0024）：网络与会话层。使能与否的裁决不在它那里，在本类的 room*Locked 方法里。
    let room: MatchRoomBridge
    // 本机联机局次的控制状态（ADR-0024 第 3 节），全部归 lock 保护。
    var roomRun = RoomRunState()
    /// 操作员的 Ready 意图仍在。联机开赛只在这份同意存续期间才会让本机使能。
    var roomConsent = false
    /// 每收回一次同意加一。Ready 命令发出去的路上若发生过停机（这个数变了），那份 Ready 不算成立。
    var roomConsentGeneration: UInt64 = 0
    /// 本机在这间房里处理过的最高局次号：局次号不比它新的开赛一律不理。
    var roomLastMatchID: UInt32 = 0
    var roomGateOverrideForTest: Refusal?
    var roomCommandObserverForTest: ((MatchRoomCommand, MatchRoomSender) -> Void)?
    private let now: () -> Date
    private var snapshot = DSClient.Snapshot()
    private var estopLatched = false
    /// 本机机器人连接或急停锁存最近变更的毫秒时间戳（ADR-0031 P5 状态契约用，只在实际变更时更新）。
    private var localObservationUpdatedAtMs: UInt64?
    private var hasLocalObservation = false
    private var heartbeatAt: Date
    private var status = Status()
    private var logRing: [String] = []
    private let logLimit = 200
    private var sequencer = PracticeSequencer()
    private var practiceLastTick: Date?
    private var eventSeq: UInt64 = 0
    private var eventRing: [Status.Event] = []
    private let eventLimit = 50
    // 以下状态全部归 lock 保护
    private var watchdogHealthy = true
    private var globalStopState: GlobalStopState = .notReported
    private var probeSessionRequested = false
    private var manualIPIsLoopback = false
    /// configure 的 updateConfig 在途：候选重建期间（已连接时即失联）不得放行使能
    private var configChangeInFlight = false
    private var connectedJoystickCount = 0
    /// 最近一次已应用的手柄 JSON 载荷（归 `lock` 保护；载荷未变时跳过重复解码与 6 槽重装，生命周期归零时清为 nil）。
    private var lastJoysticksJSON: String?
    /// 复用编解码器避免 50Hz 反复构造：`statusEncoder` 仅在持有 `lock` 时使用；`inputDecoder` 归 `inputDecoderLock` 保护。
    private let statusEncoder = JSONEncoder()
    private let inputDecoderLock = NSLock()
    private let inputDecoder = JSONDecoder()
    /// 锁内登记、锁外补发的失能帧原因；nil = 无待补发
    private var pendingDisable: String?
    private var disableSenderForTest: ((String) -> Void)?

    /// 单调时钟，只用来算时间差（心跳年龄）。与 `DSClient` 同源：`DispatchTime` 的运行时间时钟，睡眠期间不走，
    /// 醒来不会凭空多出一段「界面没心跳」。
    public static func monotonicNow() -> Date {
        Date(timeIntervalSince1970: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
    }

    public init(client: DSClient = DSClient(), now: @escaping () -> Date = CoreBridge.monotonicNow,
                room roomConfiguration: MatchRoomConfiguration = .production,
                ai configuration: AIDesktopConfiguration = AIDesktopConfiguration()) {
        aiConfiguration = configuration
        ai = AIDesktopControl(clock: configuration.clock)
        aiEvents.setSpecific(key: aiEventsSpecificKey, value: true)
        self.client = client
        self.now = now
        heartbeatAt = now()
        room = MatchRoomBridge(configuration: roomConfiguration)
        client.snapshotProvider = { [weak self] in self?.currentSnapshot ?? DSClient.Snapshot() }
        // 桥接对象已释放时返回「心跳停滞无穷久」：控制环保持冻结（fail-closed）
        client.heartbeatAge = { [weak self] in self?.heartbeatAge() ?? .infinity }
        client.eventHandler = { [weak self] event in self?.handleClientEvent(event) }
        client.tickHook = { [weak self] _, _ in self?.practiceTick() }
        client.desktopFrameSent = { [weak self] ids, sticks in
            guard let self else { return }
            self.lock.lock()
            self.ai.transmitted(ids, joysticks: sticks)
            self.lock.unlock()
        }
        room.attach(to: self)
    }

    deinit {
        aiServer?.interrupt()
        drainAIEvents()
        let log = aiAudit
        aiAudit = nil
        log?.close()
        // 没有经过 stop() 就被释放（例如宿主直接丢弃桥接对象）：房间的监听与线程照样要收掉。
        // 桥接对象被收尾任务接住，活到收尾做完为止。
        room.requestShutdown()
    }

    // MARK: - 联机房间（ADR-0024）

    /// 房间命令的统一入口（C ABI ds_core_room_call）。返回本次结果的 JSON：{ok, code, detail, room, …}。
    public func roomCall(_ operation: String, jsonArguments: String) -> String {
        room.perform(operation, jsonArguments: jsonArguments)
    }

    /// 房间的完整状态 JSON（与 poll JSON 里的 room 字段同一份）。
    public func roomStatusJSON() -> String {
        roomCall(MatchRoomBridge.Operation.status, jsonArguments: "{}")
    }

    /// ADR-0031 P5 联机房间只读状态契约 JSON（schemaVersion = 2，与 room.view 同一份）。
    public func roomViewJSON() -> String {
        withRoomLock { room.renderViewJSON(self) }
    }

    /// 供 MatchRoomBridge.renderLocked 读取本机机器人与急停观测（只读，锁内调用）。
    func roomLocalObservationLocked(roomUpdatedAtMs: UInt64?) -> RoomLocalObservation {
        RoomLocalObservation(
            robotCommState: status.commState,
            localEstopLatched: estopLatched,
            // 只在尚无本机观测时回退。发生过变更但墙钟无效时，保留 null。
            updatedAtMs: hasLocalObservation ? localObservationUpdatedAtMs : roomUpdatedAtMs
        )
    }

    private func recordLocalObservationChangeLocked() {
        hasLocalObservation = true
        localObservationUpdatedAtMs = room.currentWallClockMillis()
    }

    /// 测试钩子：把一段房间输出直接交给桥接层，等价于传输层 onOutput 交来的那一段。
    public func handleRoomOutputsForTest(_ outputs: [MatchRoomOutput]) {
        room.handle(outputs, from: nil)
    }

    /// 测试钩子：替代本地安全门的判定（nil = 用真实门禁）。用来模拟「Ready 之后、起跑之前」门禁失效的竞态。
    public func setRoomGateOverrideForTest(_ refusal: Refusal?) {
        lock.lock(); roomGateOverrideForTest = refusal; lock.unlock()
    }

    /// 测试钩子：观测房主收到的每一条房间命令（在裁决之后，后台线程）。
    public func setRoomCommandObserverForTest(_ observer: ((MatchRoomCommand, MatchRoomSender) -> Void)?) {
        lock.lock(); roomCommandObserverForTest = observer; lock.unlock()
    }

    /// 测试钩子：观测 `discovery_start` 底层搜索 `start()` 完成与桥接状态提交的窗口（#435）。
    /// 钩子在命令线程同步执行且 `operationLock` 仍被持有，钩子内不得调用同一桥的房间命令（可读 `pollJSON`）。
    public func setDiscoverySearchStartHookForTest(_ hook: (() -> Void)?) {
        room.setAfterDiscoverySearchStartForTest(hook)
    }

    /// 测试钩子：立起操作员的 Ready 同意（尚未被房主确认），等价于「本机对照着还是大厅的快照发出了 Ready」。
    /// 用来复现开赛之后才到房主的那条 Ready。它不经过安全门，也不让任何东西使能——使能仍然只发生在起跑与 Teleop 那两处。
    public func raiseRoomConsentForTest() {
        withRoomLock { room.raiseConsentForTestLocked(self) }
    }

    // MARK: - 联机房间：本机局次的裁决（ADR-0024 第 3 节，全部锁内）
    //
    // 房间协议里没有使能。房间输出到了这里只是「请求」：每到一个会让本机使能的推进点（统一开赛、Teleop 再使能），
    // 都重新过本地 SafetyGate；操作员的 Ready 同意只在按下之后、到起跑那一刻为止有效。
    // 这里没有任何房间网络操作——传输层的方法会阻塞，一律由 MatchRoomBridge 在锁外调用。

    /// 取桥接锁执行一段房间代码（MatchRoomBridge 读写会话与状态用）。
    func withRoomLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// 房间输出的唯一入口（传输层回调线程与测试钩子共用）：锁内逐条裁决，之后照常发布控制状态、锁外补发失能帧。
    func withRoomControl(_ body: (CoreBridge) -> Void) {
        lock.lock()
        body(self)
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 新进入一间房（建房 / 入房）：局次记录从头数，不带上一间房的任何东西。
    func roomResetLocked() {
        roomRun.reset()
        roomLastMatchID = 0
        roomConsent = false
    }

    /// 房间里的比赛武装或进行中（房主权威快照说了算）。本机参不参赛都一样：这一局期间本机运行态被联机赛占着。
    func roomMatchActiveLocked() -> Bool {
        room.roomMatchActiveLocked()
    }

    /// Ready 的门禁（锁内）。先看房间本身的状态，再过与手动使能同一张真值表的本地安全门。
    func roomReadyRefusalLocked() -> Refusal? {
        if ai.engaged || disablesInFlight > 0 { return .enabled }
        if let blocked = room.readyBlockedLocked() { return blocked }
        // 已经同意时再按一次 Ready 是空操作，不算被自己的同意挡住；比起新的一局，房间里的比赛优先
        if roomRun.locksControl || roomMatchActiveLocked() { return .roomMatchActive }
        if snapshot.control.enabled { return .enabled }
        if sequencer.phase.isActive { return .practiceActive }
        if let override = roomGateOverrideForTest { return override }
        return enableRefusalLocked()
    }

    /// 联机起跑与 Teleop 再使能的本地安全门（锁内）：已使能、单机 Practice 进行中，或 SafetyGate 的任何一项不放行。
    func roomGateLocked() -> Refusal? {
        if snapshot.control.enabled { return .enabled }
        if sequencer.phase.isActive { return .practiceActive }
        if let override = roomGateOverrideForTest { return override }
        return enableRefusalLocked()
    }

    /// 采纳同步开赛（锁内）。只在操作员的 Ready 同意存续、局次号比本机处理过的都新、且本机不在别的局次里时成立。
    /// 武装不使能：门禁留到统一开赛那一刻再过。
    func roomNoteMatchArmedLocked(id: MatchRoomMatchID, startAt: TimeInterval, schedule: MatchRoomSchedule,
                                  station: AllianceStation) {
        guard roomConsent else {
            appendLog("Room arming ignored: no Ready consent")
            return
        }
        guard id.rawValue > roomLastMatchID else {
            appendLog("Room arming ignored: stale match \(id.rawValue)")
            return
        }
        let free = roomRun.step == .idle || roomRun.step == .finished || (roomRun.step == .aborted && roomRun.roomMatchOver)
        guard free else {
            appendLog("Room arming ignored: match \(roomRun.matchID ?? 0) still in progress")
            return
        }
        roomLastMatchID = id.rawValue
        roomRun = RoomRunState()
        roomRun.step = .armed
        roomRun.matchID = id.rawValue
        roomRun.startAt = startAt
        roomRun.schedule = schedule
        roomRun.station = station
        roomRun.roomMatchOver = false
        // #217：这里不置 sawRoomMatch——开赛帧与武装快照之间本机快照仍是开赛前的 .lobby，
        // 提前置位会让「两帧间隙中止」被 lobby 快照误解锁。证据只在权威快照真实处于
        // >= 本局局次号的 armed / running（或 .reattached 携带的新快照）时才置位。
        appendLog("Room match \(id.rawValue) armed: \(schedule.autoSeconds)/\(schedule.transitionSeconds)/\(schedule.teleopSeconds) s")
    }

    /// 统一开赛时刻（锁内）：过门禁，以房间分配的站位、Autonomous 起跑。
    func roomStartLocked(id: MatchRoomMatchID) {
        guard roomRun.step == .armed, roomRun.matchID == id.rawValue else { return }
        // #202：武装倒数期间取消 Ready 之后，到点前必须复核同意仍在——不在就不起跑，本局作废。
        // 同意是「到起跑那一刻为止」的：取消 Ready 的同时桥接层已中止本机局次，这里是第二道防线。
        guard roomConsent else {
            appendLog("Room start refused: Ready consent withdrawn")
            roomStoppedLocked(reason: MatchRoomBridge.Abort.startRefused)
            return
        }
        if let refusal = roomGateLocked() {
            status.enableRefused = refusal.rawValue
            roomRun.refusal = refusal.rawValue
            appendLog("Room start refused: \(refusal.rawValue)")
            roomStoppedLocked(reason: MatchRoomBridge.Abort.startRefused)
            return
        }
        roomConsent = false
        snapshot.alliance = roomRun.station
        snapshot.control.mode = .autonomous
        snapshot.control.enabled = true
        status.enableRefused = nil
        roomRun.step = .running
        roomRun.roomPhase = .auto
        appendLog("Room match \(id.rawValue) started as \(roomRun.station)")
        pushEvent("sound", "matchStart")
    }

    /// 阶段推进（锁内）。过渡段只失能不中止；Teleop 再使能前重新过门禁；不经起跑直接来的 Auto 不认。
    func roomNotePhaseChangedLocked(id: MatchRoomMatchID, phase: MatchRoomPhase) {
        guard roomRun.step == .running, roomRun.matchID == id.rawValue, roomRun.roomPhase != phase else { return }
        switch phase {
        case .auto:
            break
        case .transition:
            roomRun.roomPhase = .transition
            if snapshot.control.enabled {
                snapshot.control.enabled = false
                pendingDisable = pendingDisable ?? "room: transition"
            }
            appendLog("Room match \(id.rawValue) → transition")
            pushEvent("sound", "autoEnd")
        case .teleop:
            roomEnterTeleopLocked(id: id)
        }
    }

    func roomEnterTeleopLocked(id: MatchRoomMatchID) {
        if let refusal = roomGateLocked() {
            status.enableRefused = refusal.rawValue
            roomRun.refusal = refusal.rawValue
            appendLog("Room teleop refused: \(refusal.rawValue)")
            roomStoppedLocked(reason: MatchRoomBridge.Abort.teleopRefused)
            return
        }
        roomRun.roomPhase = .teleop
        snapshot.control.mode = .teleoperated
        snapshot.control.enabled = true
        status.enableRefused = nil
        appendLog("Room match \(id.rawValue) → teleop")
        pushEvent("sound", "teleopStart")
    }

    /// 本机错过了统一开赛时刻（房间引擎的判定）：这一局不参加，不补入。
    /// #203：成员端错过开赛时开赛帧直接短路成 startMissed（本机从未武装过），这里也要把这一局记成已中止——
    /// 运行态锁随权威快照对账（MatchRoomBridge.reconcileMatchOverLocked）放到房主那一局结束为止，
    /// 不再只靠 .local(.matchEnded) 放锁。
    func roomNoteStartMissedLocked(id: MatchRoomMatchID) {
        if roomRun.step == .armed, roomRun.matchID == id.rawValue {
            roomStoppedLocked(reason: MatchRoomBridge.Abort.startMissed)
            return
        }
        guard roomRun.step == .idle || roomRun.step == .finished || (roomRun.step == .aborted && roomRun.roomMatchOver) else {
            return
        }
        roomLastMatchID = max(roomLastMatchID, id.rawValue)
        roomRun = RoomRunState()
        roomRun.step = .aborted
        roomRun.matchID = id.rawValue
        roomRun.reason = MatchRoomBridge.Abort.startMissed
        roomRun.roomMatchOver = false
        room.noteStopLocked(reason: MatchRoomBridge.Abort.startMissed)
        appendLog("Room match \(id.rawValue) missed: not participating")
    }

    /// 本局结束（锁内）：当帧失能、补发失能帧、释放运行态锁。本机已中止的那一局等到这里才放开运行态。
    func roomNoteMatchEndedLocked(id: MatchRoomMatchID) {
        guard roomRun.matchID == id.rawValue else { return }
        switch roomRun.step {
        case .armed, .running:
            if snapshot.control.enabled {
                snapshot.control.enabled = false
                pendingDisable = pendingDisable ?? "room: match ended"
            }
            roomRun.step = .finished
            roomRun.reason = nil
            roomRun.refusal = nil
            roomRun.roomMatchOver = true
            roomConsent = false
            appendLog("Room match \(id.rawValue) ended")
            pushEvent("sound", "matchEnd")
        case .aborted:
            // #199：中止路径的失能兜底——Auto 跳过过渡段直接进 Teleop 被拒时机器人仍可能保持使能，
            // 本局结束时（matchEnded）必须当帧落下使能位并补发失能帧，绝不带着使能越过赛终。
            if snapshot.control.enabled {
                snapshot.control.enabled = false
                pendingDisable = pendingDisable ?? "room: match ended"
            }
            roomRun.roomMatchOver = true
        case .idle, .finished:
            break
        }
    }

    /// 安全停机对联机房间的落点（锁内）：进行中的联机局次作废，Ready 同意收回并向房主撤回。
    /// 任何停机入口都经过这里——本机停机绝对优先于房间。
    /// #212：`withdrawReady` 为 false 时只收回本机同意、不登记挂起的撤回——调用方（setReady 的取消路径）
    /// 会紧接着同步发出 setReady(false)，登记会多排一次冗余撤回。
    func roomStoppedLocked(reason code: String, withdrawReady: Bool = true) {
        roomConsentGeneration &+= 1
        // #199：拒绝 / 停机路径的失能兜底——起跑或 Teleop 被本地安全门拒绝的那一刻，机器人仍可能保持使能
        //（Auto 跳过过渡段直接进 Teleop 时就是这样），作废本机局次的同时必须同步落下使能位并补发失能帧。
        if snapshot.control.enabled {
            snapshot.control.enabled = false
            pendingDisable = pendingDisable ?? "room: \(code)"
        }
        roomAbortLocked(reason: code)
        if roomConsent {
            roomConsent = false
            if withdrawReady { room.clearConsentLocked() }
        }
    }

    /// 房间自己要求的安全停机（房主失联、关房、被移出、快照自相矛盾、比赛中途离房）：当帧失能并补发失能帧。
    func roomSafetyStopLocked(_ code: String) {
        stopForSafetyLocked(reason: "room: \(code)")
    }

    /// 本机联机局次作废（锁内）：此后它不再产生任何使能请求。房间里那一局还没结束的，运行态锁留到它结束。
    func roomAbortLocked(reason code: String) {
        guard roomRun.isActive else { return }
        roomRun.step = .aborted
        roomRun.reason = code
        roomRun.roomMatchOver = false
        room.noteStopLocked(reason: code)
    }

    /// 房主失联 / 房间结束：房间状态无从确认，同意作废，本机局次按已结束处理。恢复后不补入进行中的局次。
    func roomNoteHostLostLocked() {
        roomConsent = false
        roomRun.roomMatchOver = true
    }

    func roomNoteRoomEndedLocked() {
        roomNoteHostLostLocked()
    }

    /// 测试钩子：替代 client.sendDisableNow() 的同步观测点（生产路径为 nil）。
    public func setDisableSenderForTest(_ sender: ((String) -> Void)?) {
        lock.lock(); disableSenderForTest = sender; lock.unlock()
    }

    public func setAIAuditReleaseHookForTest(_ hook: (() -> Void)?) {
        aiAuditReleaseHookForTest = hook
    }

    public func setAIAuditListenStartHookForTest(_ hook: (() -> Void)?) {
        aiAuditListenStartHookForTest = hook
    }

    /// 控制环当前读取的快照（只读副本）。
    public var currentSnapshot: DSClient.Snapshot {
        withAIControl(recheck: false) {
            var result = snapshot
            if ai.owner != nil && result.control.enabled {
                result.desktopVirtual = true
                result.desktopInputIDs = ai.awaitingFrame
                result.joysticks = ai.virtualInput.slots.map { stick in
                    JoystickData(axes: stick.axes.map(Float.init),
                                 buttonCount: 64 - stick.buttons.leadingZeroBitCount,
                                 buttons: stick.buttons, povs: stick.povs.map { Int16(clamping: $0) })
                }
            }
            return result
        }
    }

    // MARK: - 输入：连接

    /// 运行态配置锁：机器人使能或 Practice 进行中拒绝（返回 false），不依赖前端禁用按钮。
    @discardableResult
    public func configure(team: Int32, manualIP: String?, protocolKind: Int32) -> Bool {
        let kind: DSClient.ProtocolKind = protocolKind == 1 ? .mrc : .ni
        let ip = (manualIP?.isEmpty == false) ? manualIP : nil
        lock.lock()
        guard !runtimeLockedLocked() else {
            appendLog("Config change refused: robot enabled or Practice in progress")
            lock.unlock()
            return false
        }
        guard !configChangeInFlight else { lock.unlock(); return false }
        configChangeInFlight = true
        aiConfiguredHost = kind == .ni ? ip : nil
        manualIPIsLoopback = ip.map(Self.isLoopbackHost) ?? false
        lock.unlock()
        client.updateConfig { config in
            config.teamNumber = Int(team)
            config.manualIP = ip
            config.protocolKind = kind
        }
        lock.lock(); configChangeInFlight = false; lock.unlock()
        return true
    }

    public func start() { client.start() }

    /// 停止控制环 = 生命周期边界：先失能、中止 Practice、手柄归零并补发失能帧，再停。
    public func stop() {
        lifecycleDisable(reason: .appQuit)
        client.stop()
        lock.lock()
        status.commState = "idle"
        status.host = nil
        clearRotatingTelemetryLocked()
        recordLocalObservationChangeLocked()
        lock.unlock()
    }

    public func refreshConnection() { client.refreshConnection() }

    // MARK: - 输入：控制意图

    /// 控制意图（UI 入口）。estop == true 置位并锁存；false 不清除（清除走 clearEstop）。
    /// enabled == false 是失能指令：机器人使能中就一律失能，即使同一请求里的模式 / 站位被运行态配置锁拒绝。
    /// 前端的「失能」按钮应当走纯失能通道 `triggerDisable`（`ds_core_trigger_disable`），不夹带模式 / 站位。
    public func setControl(enabled: Bool, estop: Bool, mode: Int, alliance: Int) {
        if estop { triggerEstop(); return }
        lock.lock()
        if ai.engaged {
            stopForSafetyLocked(reason: "operator")
            publishControlLocked()
            let disable = takeDisableLocked()
            lock.unlock()
            flushDisable(disable)
            return
        }
        let requestedMode = NIMode(rawValue: UInt8(clamping: mode)) ?? .teleoperated
        let requestedAlliance = AllianceStation(rawValue: UInt8(clamping: alliance)) ?? .red1
        var lockRefused = false
        // 运行态配置锁：切站位在使能 / Practice 中拒绝（原生 setAlliance）
        if requestedAlliance != snapshot.alliance {
            if runtimeLockedLocked() {
                appendLog("Alliance change refused: robot enabled or Practice in progress")
                lockRefused = true
            } else {
                snapshot.alliance = requestedAlliance
            }
        }
        // 切模式：Practice 或联机赛进行中拒绝（原生 setMode）；已使能则先失能再切（ADR-0015）
        var modeChanged = false
        if requestedMode != snapshot.control.mode {
            if sequencer.phase.isActive || roomRun.locksControl || roomMatchActiveLocked() {
                appendLog("Mode change refused: Practice or room match in progress")
                lockRefused = true
            } else {
                if snapshot.control.enabled {
                    appendLog("Mode change: disabling first")
                    snapshot.control.enabled = false
                    pendingDisable = pendingDisable ?? "mode change"
                }
                snapshot.control.mode = requestedMode
                modeChanged = true
            }
        }
        if enabled {
            if modeChanged {
                // 先失能再切模式的同一请求不得把新模式直接使能：操作员须在新模式下重新使能
                status.enableRefused = Refusal.modeChanged.rawValue
                appendLog("Enable refused: mode changed in the same request")
            } else if !snapshot.control.enabled {
                requestEnableLocked()
            }
        } else if snapshot.control.enabled {
            // 失能方向永不被配置锁阻断。前端的「失能」按钮会把缓存里上一帧的 mode / alliance 一起发来：
            // Practice 刚在控制环里从 autonomous 切到 teleoperated、前端还没收到新状态时，这个请求同时带着
            // 被锁拒绝的旧模式。只要机器人此刻使能中，就一律失能；被拒的模式 / 站位照旧不改。
            requestOperatorDisableLocked()
        } else if !lockRefused {
            // 机器人未使能时的失能指令（模式 / 站位没变，或没被锁拒绝）：Practice 延迟阶段同样中止计时器。
            // 被锁拒绝的请求不算失能指令——前端的模式 / 站位按钮也会带着 enabled = false 发来，
            // 那种点击不得顺带中止 Practice。
            requestOperatorDisableLocked()
        }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 急停（UI 按钮 / 前台 Space / 全局监听 Space）：锁存、失能、中止 Practice、补发失能帧。
    /// 已锁存时幂等——重复的急停意图不会复位，复位只走 clearEstop。
    public func triggerEstop() {
        lock.lock()
        guard !estopLatched else { lock.unlock(); return }
        estopLatched = true
        snapshot.control.estop = true
        recordLocalObservationChangeLocked()
        appendLog("E-STOP triggered")
        stopForSafetyLocked(reason: "e-stop")
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 失能（UI 按钮 / 前台或全局 Enter）：已使能则失能；Practice 延迟阶段同样中止计时器。
    public func triggerDisable() {
        lock.lock()
        requestOperatorDisableLocked()
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// A-Stop 控件 / Autonomous 模式下的 Backspace（原生 aStop）：Practice 进行中则中止并放中止音效；
    /// 否则仅在已使能的 Autonomous 模式下失能。
    public func triggerAutonomousStop() {
        lock.lock()
        let wasActive = snapshot.control.enabled || sequencer.phase.isActive
        if ai.engaged && snapshot.control.mode == .autonomous {
            stopForSafetyLocked(reason: "a-stop")
        }
        var inAutonomous = false
        if sequencer.phase.isActive {
            snapshot.control.enabled = false
            abortPracticeLocked(audible: true)
        } else if snapshot.control.enabled && snapshot.control.mode == .autonomous {
            snapshot.control.enabled = false
            // 联机赛的 Auto 段同样是「已使能的 Autonomous」：本机联机局次随之作废，之后的 Teleop 不再使能
            inAutonomous = roomRun.step == .running
        }
        if inAutonomous { roomStoppedLocked(reason: MatchRoomBridge.Abort.autonomousStop) }
        if wasActive { pendingDisable = pendingDisable ?? "a-stop" }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// E-Stop 复位（独立控件 / Esc + I）：清锁存 + 立即刷新快照 + 发 restartCode 请求脉冲。
    /// 先清锁存再脉冲：脉冲窗口内的每个包都已 estop = 0，机器人不会被同包的 estop 位重新锁上。
    public func clearEstop() {
        lock.lock()
        guard estopLatched else { lock.unlock(); return }
        estopLatched = false
        snapshot.control.estop = false
        status.estopLatched = false
        status.enableRefused = nil
        recordLocalObservationChangeLocked()
        lock.unlock()
        client.sendRequestPulse(RequestWord(rebootRoboRIO: false, restartCode: true))
        lock.lock(); appendLog("E-Stop reset requested (restart code)"); lock.unlock()
    }

    /// 维护操作（重启 roboRIO / 重启代码）的维护操作锁：使能或 Practice 进行中、或未连接时拒绝（返回 false）。
    @discardableResult
    public func request(rebootRoboRIO: Bool, restartCode: Bool) -> Bool {
        lock.lock()
        guard !runtimeLockedLocked() else {
            appendLog("Maintenance request refused: robot enabled or Practice in progress")
            lock.unlock()
            return false
        }
        guard status.commState == "connected" else {
            appendLog("Maintenance request refused: not connected")
            lock.unlock()
            return false
        }
        lock.unlock()
        client.sendRequestPulse(RequestWord(rebootRoboRIO: rebootRoboRIO, restartCode: restartCode))
        return true
    }

    /// 手柄快照（JSON 数组，元素为 JoystickInput）。线上恒为 6 槽：多出的手柄按协议上限截断，
    /// 空槽下发中性 JoystickData + type = -1 的空描述符——不占位会把后面的手柄错位到前面的槽号，
    /// 数组随手柄数缩短则机器人侧那一槽收不到任何 tag、缓存里的旧值会一直留着。
    @discardableResult
    public func pushJoysticks(json: String) -> Bool {
        lock.lock()
        if lastJoysticksJSON == json {
            lock.unlock()
            return true
        }
        lock.unlock()
        guard let data = json.data(using: .utf8) else { return false }
        inputDecoderLock.lock()
        let decoded = try? inputDecoder.decode([JoystickInput].self, from: data)
        inputDecoderLock.unlock()
        guard let inputs = decoded else { return false }
        lock.lock()
        var sticks: [JoystickData] = []
        var descriptors: [NICodec.JoystickDescriptor] = []
        sticks.reserveCapacity(Self.wireJoystickSlotCount)
        descriptors.reserveCapacity(Self.wireJoystickSlotCount)
        for (index, input) in inputs.prefix(Self.wireJoystickSlotCount).enumerated() {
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
        connectedJoystickCount = sticks.count
        while sticks.count < Self.wireJoystickSlotCount {
            descriptors.append(Self.emptyDescriptor(index: descriptors.count))
            sticks.append(JoystickData())
        }
        snapshot.joysticks = sticks
        snapshot.joystickDescriptors = descriptors
        lastJoysticksJSON = json
        if ai.observePhysical(sticks) { stopForSafetyLocked(reason: "physical input") }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        return true
    }

    /// 空槽的线上描述符占位：槽号真实、type = -1（无设备），其余字段为空。
    private static func emptyDescriptor(index: Int) -> NICodec.JoystickDescriptor {
        var descriptor = NICodec.JoystickDescriptor()
        descriptor.index = index
        descriptor.type = -1
        return descriptor
    }

    // MARK: - 输入：壳层上报（全局停机监听 / 生命周期）

    /// 壳层上报全局停机监听状态。驾驶途中失去就绪（且不在回环探针豁免内）：立即失能并中止 Practice。
    public func setGlobalStopState(_ state: GlobalStopState) {
        lock.lock()
        let previous = globalStopState
        globalStopState = state
        if state != .ready && ai.engaged { stopForSafetyLocked(reason: "global stop lost") }
        if previous != state { appendLog("Global stop listener: \(state.name)") }
        // #200：联机武装倒数 / 过渡段 / 大厅 Ready 也受全局停机门禁管辖——失去放行条件时，
        // 活跃局次立即中止并失能，仅大厅 Ready（没有局次）时收回同意并向房主撤回 Ready。
        if !stopGateAllowsEnableLocked() {
            if snapshot.control.enabled || sequencer.phase.isActive || roomRun.isActive {
                appendLog("Global stop listener lost while active: disabling")
                stopForSafetyLocked(reason: "global stop lost")
            } else if roomConsent {
                appendLog("Global stop listener lost while Ready: withdrawing consent")
                roomStoppedLocked(reason: MatchRoomBridge.Abort.globalStopLost)
            }
        }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 回环探针会话开关：只有壳层的冒烟驱动使用（目标是本机模拟器、拿不到系统权限的环境），
    /// 不向前端暴露为命令。豁免仍要求手动 IP 与已连接对端都是回环地址（见 stopGateAllowsEnableLocked）。
    public func setProbeSession(_ enabled: Bool) {
        lock.lock()
        probeSessionRequested = enabled
        // #200：与 setGlobalStopState 同一张门禁真值表——探针豁免失效落在联机武装 / 过渡 / 大厅 Ready 上同样要收口。
        if !stopGateAllowsEnableLocked() {
            if snapshot.control.enabled || sequencer.phase.isActive || roomRun.isActive {
                appendLog("Loopback probe exemption lost while active: disabling")
                stopForSafetyLocked(reason: "global stop lost")
            } else if roomConsent {
                appendLog("Loopback probe exemption lost while Ready: withdrawing consent")
                roomStoppedLocked(reason: MatchRoomBridge.Abort.globalStopLost)
            }
        }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    public func setLifecycleMonitor(_ state: LifecycleMonitorState) {
        lock.lock()
        status.lifecycleMonitor = state == .active ? "active" : "unavailable"
        if state != .active && ai.engaged { stopForSafetyLocked(reason: "monitor lost") }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 生命周期边界（退出 / 关窗 / 睡眠 / 熄屏 / 锁屏 / 切用户）：无条件失能、中止 Practice、手柄归零，
    /// 并向机器人补发失能帧。不等待前端状态：界面可能已不在操作员眼前。
    public func lifecycleDisable(reason: LifecycleReason) {
        lock.lock()
        snapshot.joysticks = Array(repeating: JoystickData(), count: Self.wireJoystickSlotCount)
        snapshot.joystickDescriptors = (0..<Self.wireJoystickSlotCount).map { Self.emptyDescriptor(index: $0) }
        connectedJoystickCount = 0
        lastJoysticksJSON = nil
        stopForSafetyLocked(reason: "lifecycle: \(reason.name)")
        // 退出 / 关窗：房间的监听与连接随后收掉（排在后台，不在这个调用栈上等后台线程）。
        // 睡眠 / 锁屏 / 切用户 / 熄屏只收回 Ready、作废本机局次，人还在房间里。
        var closing: AIDesktopServer?
        if reason == .appQuit || reason == .windowClosed {
            room.noteCloseLocked()
            closing = aiCloseLocked()
        }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        closing?.interrupt()
        if reason == .appQuit || reason == .windowClosed { releaseCurrentAIAudit() }
    }

    /// 停机键上报（前台 webview 或全局只读监听）。返回 true = 已处理。语义见 stopAction；
    /// 处理直接落在桥接层，不经过前端线程。
    @discardableResult
    public func handleStopKey(_ key: StopKey, source: StopKeySource, textFocused: Bool, commandModified: Bool) -> Bool {
        lock.lock()
        // #200：联机局次武装 / 进行中同样算「驾驶中」——武装倒数与过渡段 snapshot.enabled 为假、
        // 单机 sequencer 空闲，漏掉 roomRun.isActive 会把全局 Space / Return 当空闲按键静默丢掉。
        let action = Self.stopAction(key: key, source: source, enabled: snapshot.control.enabled,
                                     practice: sequencer.phase.isActive || roomRun.isActive || ai.engaged,
                                     autonomous: snapshot.control.mode == .autonomous,
                                     textFocused: textFocused, commandModified: commandModified)
        lock.unlock()
        switch action {
        case .estop: triggerEstop()
        case .disable: triggerDisable()
        case .autonomousStop: triggerAutonomousStop()
        case nil: return false
        }
        return true
    }

    /// 停机键判定，与原生 SafetyShortcut.action 同真值表：驾驶中（已使能或 Practice 进行中）修饰键不屏蔽停机；
    /// 空闲时全局监听看到的是别的应用的按键，前台按键在输入框内或带 ⌘ / ⌃ / ⌥ 时归操作员的应用。
    public static func stopAction(key: StopKey, source: StopKeySource, enabled: Bool, practice: Bool,
                                  autonomous: Bool, textFocused: Bool, commandModified: Bool) -> StopKeyAction? {
        if !enabled && !practice && (source == .global || textFocused || commandModified) { return nil }
        switch key {
        case .space: return .estop
        case .enter: return .disable
        case .backspace: return enabled && autonomous ? .autonomousStop : nil
        }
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

    /// 预设年份表（PracticeTimingPreset.all）；使用 `.sortedKeys` 保证三平台输出字节序确定。
    public static func practicePresetsJSON() -> String {
        struct Preset: Codable { var year: Int; var autoTime: Double; var teleopTime: Double; var teleopDelay: Double; var endgameWarningTime: Double? }
        let presets = PracticeTimingPreset.all.map { Preset(year: $0.year, autoTime: $0.autoTime, teleopTime: $0.teleopTime, teleopDelay: $0.teleopDelay, endgameWarningTime: $0.endgameWarningTime) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(presets)) ?? Data("[]".utf8)
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// 开始 Practice。门禁与使能同源（原生 practiceStartRefusal）：须空闲、未使能，且此刻使能门禁放行。
    @discardableResult
    public func practiceStart(json: String) -> Bool {
        guard let data = json.data(using: .utf8) else { return false }
        inputDecoderLock.lock()
        let decoded = try? inputDecoder.decode(PracticeConfig.self, from: data)
        inputDecoderLock.unlock()
        guard let cfg = decoded else { return false }
        lock.lock()
        if let refusal = practiceStartRefusalLocked() {
            status.practiceRefusal = refusal.rawValue
            appendLog("Practice start refused: \(refusal.rawValue)")
            lock.unlock()
            return false
        }
        let breakdown: PracticeSequencer.TeleopBreakdown? = (cfg.transitionShift != nil && cfg.allianceShift != nil && cfg.endgame != nil)
            ? .init(transitionShift: cfg.transitionShift ?? 0, allianceShift: cfg.allianceShift ?? 0, endgame: cfg.endgame ?? 0)
            : nil
        let config = PracticeSequencer.Config(
            autoTime: cfg.autoTime, teleopTime: cfg.teleopTime, delayTime: cfg.delayTime,
            startDelay: cfg.startDelay, teleopBreakdown: breakdown, teleopWarningTime: cfg.warningTime)
        sequencer = PracticeSequencer(config: config)
        practiceLastTick = now()
        status.practice.active = true
        status.practiceRefusal = nil
        applyPracticeEvents(sequencer.start())
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        return true
    }

    /// A-Stop 控件（UI「停止练习」）。
    public func practiceStop() {
        lock.lock()
        let wasEnabled = snapshot.control.enabled
        if ai.engaged { stopForSafetyLocked(reason: "a-stop") }
        snapshot.control.enabled = false
        abortPracticeLocked(audible: true)
        // #199：「停止练习」遇活跃联机局次一并 fail-closed 中止——联机赛占着本机运行态时，
        // 操作员的停止意图不得只停单机 Practice 而放任联机时间表继续推进。
        if roomRun.isActive { roomStoppedLocked(reason: MatchRoomBridge.Abort.localDisable) }
        if wasEnabled { pendingDisable = pendingDisable ?? "a-stop" }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    private func practiceTick() {
        lock.lock()
        guard sequencer.phase.isActive else { practiceLastTick = nil; lock.unlock(); return }
        let current = now()
        let dt = practiceLastTick.map { max(0, current.timeIntervalSince($0)) } ?? 0
        practiceLastTick = current
        applyPracticeEvents(sequencer.tick(dt))
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    /// 与 DSModel.applyPracticeEvents 同语义：切模式、使能 / 失能、音效与倒计时事件、结束 / 中止。
    /// 锁内调用；可能登记失能帧（.enable 被全局停机门禁拒绝时），调用方负责锁外 flushDisable。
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
                // 与原生一致：练习途中全局停机门禁失效 → 强制失能并中止；其余门禁拒绝只记录、保持失能
                guard stopGateAllowsEnableLocked() else {
                    appendLog("Practice aborted: global stop unavailable")
                    stopForSafetyLocked(reason: "global stop lost")
                    return
                }
                if let refusal = enableRefusalLocked() {
                    status.enableRefused = refusal.rawValue
                    appendLog("Practice enable refused: \(refusal.rawValue)")
                } else {
                    snapshot.control.enabled = true
                    status.enableRefused = nil
                }
            case .disable:
                // Practice 自身的阶段失能（.automatic）：不中止练习，也不补发失能帧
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

    func pushEvent(_ kind: String, _ value: String) {
        eventSeq &+= 1
        eventRing.append(Status.Event(seq: eventSeq, kind: kind, value: value))
        if eventRing.count > eventLimit { eventRing.removeFirst(eventRing.count - eventLimit) }
    }

    /// 前端 UI 线程心跳打点（Tauri 命令，由 webview 的定时器调用）。后台线程不得代打：
    /// 看门狗要检测的正是 UI 线程冻结。
    public func heartbeat() {
        lock.lock(); heartbeatAt = now(); lock.unlock()
    }

    // MARK: - 门禁与锁（全部锁内）

    /// 运行态配置锁：机器人使能、Practice 进行中，或联机赛占着本机运行态（ADR-0024）时拒绝（返回 false），
    /// 不依赖前端禁用按钮。
    private func runtimeLockedLocked() -> Bool {
        snapshot.control.enabled || sequencer.phase.isActive || roomRun.locksControl || roomMatchActiveLocked()
            || ai.engaged || disablesInFlight > 0
    }

    /// 全局停机门禁的唯一豁免：显式开启的回环探针会话 + 手动 IP 与已连接对端都是回环地址。
    /// 两端都查：旧回环应答不能给新选中的真实机器人或自动发现授权（与原生 isAutoSimLoopbackDestination 同理）。
    private func stopGateAllowsEnableLocked() -> Bool {
        if globalStopState == .ready { return true }
        return probeSessionRequested && manualIPIsLoopback && status.commState == "connected"
            && (status.host.map(Self.isLoopbackHost) ?? false)
    }

    private func gateStateLocked() -> SafetyGate.State {
        SafetyGate.State(
            commConnected: status.commState == "connected" && !configChangeInFlight,
            watchdogHealthy: watchdogHealthy,
            estopEngaged: estopLatched,
            currentlyEnabled: snapshot.control.enabled,
            globalEstopReady: stopGateAllowsEnableLocked(),
            remoteEstopReported: status.robot.estop
        )
    }

    private func enableRefusalLocked() -> Refusal? {
        if configChangeInFlight || disablesInFlight > 0 || ai.engaged { return .configChanging }
        return Self.enableRefusal(for: gateStateLocked())
    }

    /// 与 SafetyGate.evaluateEnable 同真值表、同优先级的拒绝原因码（原生原因是本地化文案，无法直接比对，
    /// CoreBridgeGateParity 用例守着两者一致）。
    public static func enableRefusal(for gate: SafetyGate.State) -> Refusal? {
        if gate.remoteEstopReported { return .remoteEstop }
        if gate.estopEngaged { return .estopLatched }
        if !gate.commConnected { return .notConnected }
        if !gate.watchdogHealthy { return .watchdogUnhealthy }
        if !gate.globalEstopReady { return .globalStopUnavailable }
        return nil
    }

    /// 开始 Practice 的门禁（原生 practiceStartRefusal）：Practice 进行中 / 已使能 / 联机赛占着本机 / 此刻使能门禁不放行。
    private func practiceStartRefusalLocked() -> Refusal? {
        if sequencer.phase.isActive { return .practiceActive }
        if snapshot.control.enabled { return .enabled }
        if let occupied = roomOccupiesControlLocked() { return occupied }
        return enableRefusalLocked()
    }

    /// 手动使能的门禁（锁内）。联机房间优先：Ready 之后控制权交给联机时间表；房间里的比赛武装或进行中
    /// （本机参不参赛都一样）手动使能一律不放行。其余与 SafetyGate.evaluateEnable 同真值表。
    private func manualEnableRefusalLocked() -> Refusal? {
        if let occupied = roomOccupiesControlLocked() { return occupied }
        return enableRefusalLocked()
    }

    private func roomOccupiesControlLocked() -> Refusal? {
        if roomRun.locksControl || roomMatchActiveLocked() { return .roomMatchActive }
        if roomConsent { return .roomReady }
        return nil
    }

    private func requestEnableLocked(desktopLease: Bool = false) {
        if desktopLease {
            // 与人工入口共享最终置位点。AI 须已有本次租约且满足更严格的门禁（无探针豁免）。
            guard ai.owner != nil, aiContextLocked().blocked == nil else {
                stopForSafetyLocked(reason: "ai_enable_refused")
                return
            }
        } else if let refusal = manualEnableRefusalLocked() {
            status.enableRefused = refusal.rawValue
            appendLog("Enable refused: \(refusal.rawValue)")
            return
        }
        snapshot.control.enabled = true
        status.enableRefused = nil
    }

    /// 操作员失能（原生 setEnabled(false, .operatorAction)）：已使能则失能并补发失能帧；
    /// Practice 延迟阶段（未使能）同样中止计时器。联机赛武装之后（还没使能）同样作废本机局次。
    /// 空闲时是空操作。
    private func requestOperatorDisableLocked() {
        if ai.engaged { stopForSafetyLocked(reason: "operator"); return }
        let inRoomMatch = roomRun.isActive
        guard snapshot.control.enabled || sequencer.phase.isActive || inRoomMatch else { return }
        snapshot.control.enabled = false
        if abortPracticeLocked(audible: false) { appendLog("Practice aborted by operator") }
        // 本机停机绝对优先：联机局次当场作废，此后的阶段事件不再使能；房间网络不在这条路上
        if inRoomMatch { roomStoppedLocked(reason: MatchRoomBridge.Abort.localDisable) }
        pendingDisable = pendingDisable ?? "operator"
    }

    /// 安全停机：落下失能位、静默中止 Practice（原生 cancelPracticeForSafetyStop 不放中止音效）、
    /// 作废本机联机局次并收回 Ready、登记一次失能帧补发。调用方必须在锁外 flushDisable。
    func stopForSafetyLocked(reason: String, pauseAI: Bool = true) {
        if ai.level != .off {
            if ai.engaged { recordAILocked("desktop.stop", ["reason": .string(reason)]) }
            ai.invalidateControl(reason, pause: pauseAI)
        }
        snapshot.control.enabled = false
        if abortPracticeLocked(audible: false) { appendLog("Practice aborted: \(reason)") }
        roomStoppedLocked(reason: MatchRoomBridge.Abort.forStop(reason))
        pendingDisable = pendingDisable ?? reason
    }

    /// 中止 Practice（锁内）。audible = 操作员 A-Stop（matchStopped 音效）；安全停机走静默。
    /// 返回是否确有进行中的 Practice 被中止。
    @discardableResult
    private func abortPracticeLocked(audible: Bool) -> Bool {
        let events = sequencer.abort()
        guard !events.isEmpty else { return false }
        if audible {
            applyPracticeEvents(events)
        } else {
            status.practice.phase = "finished"
            status.practice.phaseName = PracticeSequencer.Phase.finished.displayName
            status.practice.active = false
        }
        return true
    }

    private func publishControlLocked() {
        status.enabled = snapshot.control.enabled
        status.estopLatched = estopLatched
        status.mode = Int(snapshot.control.mode.rawValue)
        status.alliance = Int(snapshot.alliance.rawValue)
        status.joystickCount = connectedJoystickCount
    }

    /// 回环地址，与 Rust `core::is_loopback_target` 同真值表（CoreBridgeSafetyTests 与 tests/shell_safety.rs 各钉一份同样的表）：
    /// localhost、::1、127.0.0.0/8。IPv4 各段 1–3 位 ASCII 数字、取值 0...255、不带前导零；
    /// 不认主机名后缀、端口、IPv4 缩写、IPv4 映射 IPv6（`::ffff:`）与前后空白；只做 ASCII 小写化。
    /// 两端必须一致：回环探针豁免的一端由它判定（手动 IP 与已连接对端）。
    public static func isLoopbackHost(_ host: String) -> Bool {
        // 只做 ASCII 小写化（与 Rust 的 to_ascii_lowercase 一致）：开尔文符号之类不会被折算成 ASCII 字母
        var lowered = ""
        lowered.reserveCapacity(host.utf8.count)
        for scalar in host.unicodeScalars {
            let value = scalar.value
            lowered.unicodeScalars.append((0x41...0x5A).contains(value) ? Unicode.Scalar(UInt8(value + 32)) : scalar)
        }
        var text = Substring(lowered)
        while text.first == "[" || text.first == "]" { text = text.dropFirst() }
        while text.last == "[" || text.last == "]" { text = text.dropLast() }
        if text == "localhost" || text == "::1" { return true }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "127" else { return false }
        return parts.dropFirst().allSatisfy { Self.isIPv4Octet($0) }
    }

    /// IPv4 的一段：1–3 位 ASCII 数字、不带前导零（`0` 本身可以）、取值 0...255。
    private static func isIPv4Octet(_ octet: Substring) -> Bool {
        guard !octet.isEmpty, octet.count <= 3,
              octet.allSatisfy({ $0.isASCII && $0.isNumber }),
              octet.count == 1 || octet.first != "0" else { return false }
        // 先限定 ASCII 数字再转整数：Int(...) 还认得阿拉伯-印度数字等非 ASCII 数码
        return (Int(octet) ?? 256) <= 255
    }

    /// 先完成补帧，退出路径才可关闭连接。调用点一律已经解锁。
    private func flushDisable(_ reason: String?) {
        // 房间侧的挂起事项（收尾、撤回 Ready、回收空闲链路）与失能帧一样排到锁外、后台去做
        room.drainPending()
        guard let reason else { return }
        lock.lock()
        let sender = disableSenderForTest
        lock.unlock()
        if let sender { sender(reason) } else { client.sendDisableNow() }
        lock.lock()
        disablesInFlight -= 1
        lock.unlock()
    }

    // MARK: - 桌面 AI（与操作者、联机赛和控制环共用同一个状态锁）

    private func takeDisableLocked() -> String? {
        guard let reason = pendingDisable else { return nil }
        disablesInFlight += 1
        pendingDisable = nil
        return reason
    }

    func aiContextLocked() -> AIDesktopContext {
        var gate = gateStateLocked()
        // 探针的例外永远不给 AI。配置在途、补帧在途和 Ready 也占用控制权。
        gate.globalEstopReady = globalStopState == .ready
        return AIDesktopContext(safety: gate, configuredHost: aiConfiguredHost, peer: status.host,
            occupied: configChangeInFlight || disablesInFlight > 0 || sequencer.phase.isActive || roomOccupiesControlLocked() != nil,
            monitored: status.lifecycleMonitor == "active", robotCode: status.robot.hasRobotCode,
            robotEnabled: status.robot.enabled, mode: snapshot.control.mode)
    }

    private func pollAILocked() {
        guard ai.level != .off, let reason = ai.stopReason(aiContextLocked(), record: {
            self.recordAILocked("lease.event", $0)
        }) else { return }
        stopForSafetyLocked(reason: reason)
    }

    /// 排空 aiEvents 上已投递的审计写入。在 aiEvents 队列内部调用时不得 sync 自己（防自死锁）。
    func drainAIEvents() {
        if DispatchQueue.getSpecific(key: aiEventsSpecificKey) == nil {
            aiEvents.sync {}
        }
    }

    /// 置空 aiAudit 并显式 close()，同步释放操作系统排他文件锁（#431 / #471）。
    /// 仅当无活跃监听且未在启动（aiServer == nil && !aiStarting）时才关闭，避免旧 cutoff/off 尾段误关新监听复用句柄（#516）。
    /// 锁顺序与 auditLog(create:) 一致：aiAuditOpen → lock；close() 不持 lock 执行。
    func releaseAIAudit(_ log: AIAuditLog?) {
        guard let log else { return }
        aiAuditOpen.lock()
        lock.lock()
        let shouldClose = aiAudit === log && aiServer == nil && !aiStarting
        if shouldClose { aiAudit = nil }
        lock.unlock()
        if shouldClose { log.close() }
        aiAuditOpen.unlock()
    }

    func releaseCurrentAIAudit() {
        drainAIEvents()
        lock.lock()
        let current = aiAudit
        lock.unlock()
        releaseAIAudit(current)
    }

    /// 单向投递。控制环不等审计文件锁；后台写入失败只切断原来的监听实例。
    private func recordAILocked(_ action: String, _ parameters: AIJSON) {
        guard let server = aiServer else { return }
        aiEvents.async { [weak self] in
            if !server.audit.append(session: "-", action: action, parameters: parameters, decision: .event) {
                self?.aiFailed(server)
            }
        }
    }

    /// 外部 I/O 一律在返回锁外后做。失能补帧完成之前阻止另一个线程重新使能。
    func withAIControl<T>(recheck: Bool = true, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        pollAILocked()
        defer {
            if recheck { pollAILocked() }
            publishControlLocked()
            let disable = takeDisableLocked()
            lock.unlock()
            if disable != nil { flushDisable(disable) }
        }
        return try body()
    }

    func aiApplyLocked(_ effect: AIDesktopEffect) -> AIDesktopReply {
        switch effect {
        case .wait(let id): return .wait(id)
        case .write(let write): return .write(write)
        case .mode(let mode): snapshot.control.mode = mode
        case .enable(let mode):
            // 虚拟输入只在出帧副本中叠加。撤销后即使尚未收到实体手柄报告也有六个中性槽。
            if snapshot.joysticks.isEmpty {
                snapshot.joysticks = Array(repeating: JoystickData(), count: Self.wireJoystickSlotCount)
                snapshot.joystickDescriptors = (0..<Self.wireJoystickSlotCount).map { Self.emptyDescriptor(index: $0) }
                lastJoysticksJSON = nil
            }
            snapshot.control.mode = mode
            requestEnableLocked(desktopLease: true)
        case .disable(let result):
            if ai.engaged {
                stopForSafetyLocked(reason: result["lastEnd"]["reason"].stringValue ?? "ai_disable", pauseAI: false)
            }
            return .result(result)
        case .updated: break
        }
        pollAILocked()
        return .result(["status": ai.status(aiContextLocked())])
    }

    // MARK: - 输出

    public func pollJSON() -> String {
        lock.lock(); defer { lock.unlock() }
        var current = status
        current.logs = logRing
        // 真实手柄数（线上恒为 6 槽，槽数不随手柄数变）
        current.joystickCount = connectedJoystickCount
        current.remoteEstopReported = status.robot.estop
        current.watchdogHealthy = watchdogHealthy
        current.globalStopState = globalStopState.name
        current.globalStopReady = globalStopState == .ready
        current.stopGateExempt = !current.globalStopReady && stopGateAllowsEnableLocked()
        current.probeSession = probeSessionRequested
        current.configLocked = runtimeLockedLocked() || configChangeInFlight
        let refusal = manualEnableRefusalLocked()
        current.enableRefusal = refusal?.rawValue
        // 与 SafetyGate.canEnableNow 同语义：已使能时为 false
        current.canEnable = refusal == nil && !snapshot.control.enabled
        let practiceRefusal = practiceStartRefusalLocked()
        current.canStartPractice = practiceRefusal == nil
        current.practiceRefusal = practiceRefusal?.rawValue
        current.heartbeatAgeMillis = Int((now().timeIntervalSince(heartbeatAt) * 1000).rounded())
        current.practice.remaining = max(0, sequencer.remaining)
        // 与 DSModel.practiceDisplay 同口径：进度条表示当前阶段内的进度。
        let phaseDuration = sequencer.phaseDuration
        current.practice.progress = sequencer.phase.isActive && phaseDuration > 0
            ? min(1, max(0, 1 - sequencer.remaining / phaseDuration)) : 0
        current.events = eventRing
        // 联机房间的完整状态（ADR-0024 第 4 节）：不在任何房间里时也带着（role = none）
        current.room = room.renderLocked(self)
        guard let data = try? statusEncoder.encode(current), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    // MARK: - DSClient 闭包

    private func heartbeatAge() -> Double {
        lock.lock(); defer { lock.unlock() }
        return max(0, now().timeIntervalSince(heartbeatAt))
    }

    private func clearRotatingTelemetryLocked() {
        status.ramBlock = nil
        status.ramFreeBytes = nil
        status.ramUsedBytes = nil
        status.ramTotalBytes = nil
        status.diskFreeBytes = nil
        status.cpuCores = []
        status.canUtilizationPercent = nil
        status.canBusOffCount = nil
        status.canTxFullCount = nil
    }

    /// DSClient 事件的唯一入口（生产路径由控制环线程调用；测试直接注入）。需要补发失能帧的事件
    /// 在这里登记、锁外补发：处理返回时快照里的使能位已经落下，即「当帧失能」。
    public func handleClientEvent(_ event: DSClient.Event) {
        lock.lock()
        switch event {
        case .commState(let state):
            let previousCommState = status.commState
            let wasConnected = status.commState == "connected"
            let previousHost = status.host
            switch state {
            case .idle: status.commState = "idle"; status.host = nil
            case .searching: status.commState = "searching"; status.host = nil
            case .connected(let host): status.commState = "connected"; status.host = host
            }
            if previousCommState != status.commState || previousHost != status.host {
                recordLocalObservationChangeLocked()
            }
            if status.host == nil || previousHost != status.host {
                clearRotatingTelemetryLocked()
            }
            if wasConnected && status.commState != "connected" {
                // 失联：当刻失能并中止 Practice；重连后不自动恢复使能（awaitingUpperDisabled 闩锁在 DSClient）
                if snapshot.control.enabled || sequencer.phase.isActive { appendLog("Link lost while active: disabling") }
                stopForSafetyLocked(reason: "link lost")
            }
        case .response(let packet):
            let remoteEstopWasReported = status.robot.estop
            status.batteryVoltage = packet.batteryVoltage
            if packet.presentTags.contains(0x06) {
                status.ramBlock = packet.ramBlock
                status.ramFreeBytes = packet.ramFreeBytes
                status.ramUsedBytes = packet.ramBlock
                status.ramTotalBytes = packet.ramFreeBytes
            }
            if packet.presentTags.contains(0x04) {
                status.diskFreeBytes = packet.diskFreeBytesValid ? packet.diskFreeBytes : nil
            }
            status.watchdogFed = packet.watchdogFed
            if packet.presentTags.contains(0x05) {
                status.cpuCores = packet.cpu.cores
            }
            if packet.presentTags.contains(0x0E) {
                status.canUtilizationPercent = packet.can.utilizationPercent.isFinite ? packet.can.utilizationPercent : nil
                status.canBusOffCount = packet.can.busOffCount
                status.canTxFullCount = packet.can.txFullCount
            }
            status.robot.estop = packet.status.estop
            status.robot.brownout = packet.status.brownout
            status.robot.codeStarting = packet.status.codeStarting
            status.robot.enabled = packet.status.enabled
            status.robot.hasRobotCode = packet.trace.hasRobotCode
            status.robot.isRoboRIO = packet.trace.isRoboRIO
            status.robot.testMode = packet.trace.testMode
            status.robot.autonomousMode = packet.trace.autonomousMode
            status.robot.teleopMode = packet.trace.teleopMode
            status.robot.disabled = packet.trace.disabled
            status.robot.populated = true
            if packet.status.estop {
                // 机器人回传急停：处理该应答的同一刻失能并中止 Practice。
                // 机器人清除急停之前，门禁持续拒绝使能（remoteEstop）。
                if !remoteEstopWasReported { appendLog("Remote E-Stop reported by robot") }
                if !remoteEstopWasReported || snapshot.control.enabled || sequencer.phase.isActive {
                    stopForSafetyLocked(reason: "remote E-Stop")
                }
            }
        case .tcpEvent:
            break
        case .opModes(let modes):
            status.opModes = modes.map { ["name": $0.name, "group": $0.group, "description": $0.description] }
        case .stats(let loss, let rtt, let tx, let rx, _):
            status.lossPercent = loss
            status.rttMillis = rtt
            status.txCount = tx
            status.rxCount = rx
        case .watchdogTripped(let frozen):
            watchdogHealthy = false
            status.watchdogTripped = true
            appendLog("Watchdog tripped: UI thread silent \(String(format: "%.2f", frozen)) s — disabling")
            stopForSafetyLocked(reason: "watchdog")
        case .watchdogRecovered:
            watchdogHealthy = true
            status.watchdogTripped = false
            appendLog("Watchdog recovered")
        case .autoDisabled(let reason):
            status.autoDisabledReason = reason
            appendLog("Auto disabled: \(reason)")
            stopForSafetyLocked(reason: "auto-disabled: \(reason)")
        case .log(let line):
            appendLog(line)
        }
        pollAILocked()
        // 回环探针豁免失效（对端换成非回环）而本机仍使能或 Practice / 联机赛进行中：处理该事件的同一刻失能并中止；
        // #200：大厅 Ready（同意存续、尚无局次）同样要收回同意并撤回房主侧 Ready。
        if !stopGateAllowsEnableLocked() {
            if snapshot.control.enabled || sequencer.phase.isActive || roomRun.isActive {
                appendLog("Loopback probe exemption lost while active: disabling")
                stopForSafetyLocked(reason: "global stop lost")
            } else if roomConsent {
                appendLog("Loopback probe exemption lost while Ready: withdrawing consent")
                roomStoppedLocked(reason: MatchRoomBridge.Abort.globalStopLost)
            }
        }
        publishControlLocked()
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    func appendLog(_ line: String) {
        logRing.append(line)
        if logRing.count > logLimit { logRing.removeFirst(logRing.count - logLimit) }
        status.logSeq &+= 1
    }
}
