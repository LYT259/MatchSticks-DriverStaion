import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

// MARK: - DS 客户端：UDP 控制环 + TCP 慢速通道 + 连接管理 + 看门狗
//
// 安全设计（报告 §6 决策 2）：
// - 控制包固定 20ms 周期；UI/主线程心跳停滞 >200ms 时冻结使能（robot 因失包自动 disable）；
// - 通信中断 >1.25s 判定失联（发 .autoDisabled 事件，由上层落 enabled=false）；
// - E-Stop 位随每个控制包发送，本类不做任何使能侧「优化」；请求位（重启/重启代码）脉冲 6 周期；
// - 传输层 fail-closed 兜底（不单靠上层自觉）：未建链或急停位时强制失能；断链（失联 / 绑卡失败 /
//   候选重建）与看门狗触发都置 awaitingUpperDisabled 闩锁，观察到上层真正落下 enabled=false 之前
//   不恢复使能输出——上层快照可能来自任何调用方，解冻与事件处理之间也有竞态窗口。

public final class DSClient {
    public struct Snapshot: Sendable {
        public var control = ControlWord()
        public var alliance = AllianceStation.red1
        public var joysticks: [JoystickData] = []
        /// 桌面 AI 值不能随旧快照进入失能帧、候选轮询或非仿真目标。
        public var desktopVirtual = false
        public var desktopInputIDs: [Int: Int64] = [:]
        public var matchTime: Float?
        public var joystickDescriptors: [NICodec.JoystickDescriptor] = []
        public var gameData: String?
        public var matchInfo: MatchInfo?

        public init() {}
    }

    public struct MatchInfo: Sendable, Equatable {
        public var competition: String
        public var type: UInt8
        public init(competition: String, type: UInt8) {
            self.competition = competition
            self.type = type
        }
    }

    public enum CommState: Sendable, Equatable {
        case idle
        case searching
        case connected(host: String)
    }

    /// 控制环只读探针的数据（tick 末尾、loop queue 上交给 tickObserver）：每个 20ms tick 一份收发快照。
    /// 只读，不改控制环状态；用途是使能诊断记录（SessionRecorder），与 recordSink / tickHook 互不相干。
    public struct TickTrace: Equatable, Sendable {
        /// 本 tick 是否成功发出一个控制包
        public var sent: Bool
        /// 本 tick 收到并通过来源校验的应答数
        public var responses: Int
        /// 本 tick 结束时是否处于已连接
        public var connected: Bool
        /// 本 tick 结束时的发送目标（搜索态轮换中可能为空串）
        public var target: String
        /// 本 tick 的时刻：单调秒，与统计窗口同一时钟
        public var at: Double

        public init(sent: Bool, responses: Int, connected: Bool, target: String, at: Double) {
            self.sent = sent
            self.responses = responses
            self.connected = connected
            self.target = target
            self.at = at
        }
    }

    /// 控制包发送时序只读探针（默认 nil = 零额外开销；性能排查与回归用）。
    /// 所有时刻均取控制环同一单调时钟（DispatchTime uptime 秒），可按 seq 与模拟器收包时刻对齐。
    public struct PacketTiming: Equatable, Sendable {
        public var seq: UInt16
        public var tickStart: Double
        public var beforeSend: Double
        public var afterSend: Double
        public var tickEnd: Double
        public var snapshotWaitMs: Double
        public var bindMs: Double
        public var heartbeatAgeMs: Double

        public init(seq: UInt16, tickStart: Double, beforeSend: Double, afterSend: Double,
                    tickEnd: Double, snapshotWaitMs: Double, bindMs: Double, heartbeatAgeMs: Double) {
            self.seq = seq
            self.tickStart = tickStart
            self.beforeSend = beforeSend
            self.afterSend = afterSend
            self.tickEnd = tickEnd
            self.snapshotWaitMs = snapshotWaitMs
            self.bindMs = bindMs
            self.heartbeatAgeMs = heartbeatAgeMs
        }
    }

    /// UDP 接收路径的诊断计数（#544）：把「零应答」拆成能分辨的几段——套接字根本没收到数据
    /// （datagramsSeen 不涨）、收到但被来源校验拒绝、解码失败、收发调用报错、接收循环没推进
    /// （drainTicks 不涨）。只增不减，归 loop queue 所有；对外经 udpReceiveDiagnostics 读每秒发布的
    /// 快照，不排在控制环节拍后面。
    public struct UDPReceiveDiagnostics: Equatable, Sendable {
        /// drainUDPLocked 带着有效套接字跑过的 tick 数
        public var drainTicks: UInt64 = 0
        /// recvfrom 返回 n > 0 的数据报总数（来源校验之前，即内核真正投递给本套接字的数）
        public var datagramsSeen: UInt64 = 0
        /// 通过来源校验并解码成功的应答数（等于 rxCount）
        public var accepted: UInt64 = 0
        /// 被来源校验拒绝的数据报数
        public var rejectedBySource: UInt64 = 0
        /// 最近一次被来源校验拒绝的来源 IP；没有则为空串
        public var lastRejectedSource: String = ""
        /// 过了来源校验却解不出应答的数据报数
        public var undecodable: UInt64 = 0
        /// recvfrom 返回错误且不是 EAGAIN / EWOULDBLOCK 的次数
        public var receiveErrors: UInt64 = 0
        /// 最近一次接收错误码；没有则为 0
        public var lastReceiveError: Int32 = 0
        /// 控制包 sendto 失败次数与最近一次错误码
        public var sendFailures: UInt64 = 0
        public var lastSendError: Int32 = 0

        public init() {}
    }

    /// 搜索态「套接字静默」诊断行的模式。
    public enum UDPSilenceDiagnosticsMode: Equatable, Sendable {
        case off
        /// 静默满 first 秒出第一行，之后每 every 秒一行
        case timed(first: Double, every: Double)
    }

    /// 环境变量 MATCHSTICKS_DRIVER_STAION_UDP_RX_DIAGNOSTICS 的取值（纯函数，可测）：
    /// 未设 = 默认（10 秒首发、30 秒重复）；"0" = 关闭；正数 = 首发与重复都用它（秒）；其余按默认。
    public static func udpSilenceDiagnosticsMode(_ raw: String?) -> UDPSilenceDiagnosticsMode {
        guard let raw else { return .timed(first: udpSilenceDefaultFirstInterval, every: udpSilenceDefaultRepeatInterval) }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed == "0" { return .off }
        if let seconds = Double(trimmed), seconds.isFinite, seconds > 0 {
            return .timed(first: seconds, every: seconds)
        }
        return .timed(first: udpSilenceDefaultFirstInterval, every: udpSilenceDefaultRepeatInterval)
    }

    public enum Event: Sendable {
        case commState(CommState)
        case response(NICodec.ResponsePacket)
        case tcpEvent(NICodec.TCPEvent)
        case opModes([MRCOpModeInfo])
        /// at = 控制环生成该统计时的单调时刻（秒，DispatchTime uptime，与 TickTrace.at 同源）；默认值为调用处单调时刻。
        case stats(lossPercent: Double, rttMillis: Double?, txCount: UInt64, rxCount: UInt64, at: Double = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000)
        case watchdogTripped(frozenSeconds: Double)
        case watchdogRecovered
        case autoDisabled(reason: String)
        case log(String)
    }

    public enum ProtocolKind: String, Sendable, CaseIterable {
        case ni      // roboRIO 1.0/2.0（comm version 0x01）
        case mrc     // SystemCore / MrcComm（comm version 0x02，CRC32C 应答）
    }

    public struct Configuration: Sendable {
        public var teamNumber = 0
        public var manualIP: String?
        public var protocolKind: ProtocolKind = .ni
        /// 控制周期，秒（协议 20ms）
        public var controlPeriod = 0.02
        /// 心跳停滞判定阈值（报告 §6：200ms）
        public var heartbeatLimit = 0.2
        /// 通信失联判定阈值
        public var silenceLimit = 1.25
        /// 控制通道端口：协议默认 1110（FMS 下 1115，档案「待实测」项）；
        /// 做成配置项是为了场景测试可与实机/模拟器隔离（见 DSCoreTests 端口污染事故 2026-09-16）
        public var controlPort: UInt16 = NICodec.udpControlPort
        /// robot→DS 应答端口：真机固定 1150；仅隔离测试覆盖，避免并行会话争抢同一 UDP 端口。
        public var responsePort: UInt16 = NICodec.udpResponsePort
        /// 慢速通道端口（协议 1740）
        public var tcpPort: UInt16 = NICodec.tcpPort

        public init() {}
    }

    // 注入（须在 start() 前设置；start 后仅供 loop queue 读取）
    public var snapshotProvider: () -> Snapshot = { Snapshot() }
    public var eventHandler: (Event) -> Void = { _ in }
    /// 返回主线程心跳停滞秒数（UI 冻结检测）
    public var heartbeatAge: () -> Double = { 0 }
    /// 抓包录制 sink（报告 §6 决策 3「录制即测试」；loop queue 上调用，须自行保证线程安全）
    public var recordSink: ((RecordedDirection, Data) -> Void)?
    /// 每 20ms tick 回调（MRC 模式下发 NT4 ControlData 用；loop queue）。
    /// 参数为原始快照与经过看门狗/失联/闩锁/绑卡失败裁剪的最终控制字，调用方不得重读原始使能位覆盖它。
    public var desktopFrameSent: (([Int: Int64], [JoystickData]) -> Void)?
    public var tickHook: ((Snapshot, ControlWord) -> Void)?
    /// 控制环只读探针（tick 末尾、loop queue 上调用，每个 20ms tick 一次）。
    /// 实现方不得阻塞、不得做 I/O、不得回读本类；默认 nil = 零开销。
    public var tickObserver: ((TickTrace) -> Void)?
    /// 逐包发送时序只读探针（默认 nil = 零开销；仅在成功发出控制包的 tick 末尾于 loop queue 调用）。
    /// 实现方不得阻塞或做同步磁盘 I/O。
    public var packetTimingObserver: ((PacketTiming) -> Void)?
    /// UDP 直连绑定注入（测试用；start 前设置）
    public var udpBindProviderForTest: (Int32, String) -> DirectInterface.BindResult = DirectInterface.bind
    /// 搜索态「套接字静默」诊断行的模式（start 前设置；start 后仅供 loop queue 读取）。
    /// 默认取环境变量 MATCHSTICKS_DRIVER_STAION_UDP_RX_DIAGNOSTICS（见 udpSilenceDiagnosticsMode）。
    public var udpSilenceDiagnostics: UDPSilenceDiagnosticsMode =
        DSClient.udpSilenceDiagnosticsMode(DSEnvironment.currentString("UDP_RX_DIAGNOSTICS"))
    /// 首连日期 tag 的来源
    public var dateProvider: () -> Date = { Date() }
    public var timeZoneProvider: () -> String = { TimeZone.current.identifier }
    /// mDNS 解析测试注入点（生产为 nil，默认走 SocketCompat.resolveIPv4Hosts）
    public var mdnsHostResolverForTest: (@Sendable (String) -> [String])?

    public var resolvedMDNSForTest: [String] {
        queue.sync { resolvedMDNS }
    }

    public private(set) var config = Configuration()
    private let configLock = NSLock()
    private var configSnapshotStorage = Configuration()

    /// 当前配置的线程安全快照：config 本体归 loop queue 所有，这里读由 updateConfig 同步维护的短锁副本，
    /// 不在主线程用 queue.sync 排在控制环节拍与 I/O 后面（#494）。
    public var configurationSnapshot: Configuration {
        configLock.lock()
        defer { configLock.unlock() }
        return configSnapshotStorage
    }

    // MARK: 内部状态（全部归 loop queue 所有）

    /// 20ms 控制环是最高优先级安全活动，使用 .userInteractive 与 UI 主线程同级，避免在中等/高负载下被普通后台任务饥饿。
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.control-loop", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var running = false

    private var udpSock: Int32 = -1
    /// UDP 直连绑定缓存（目标/结果/时刻），只在目标切换或约 2s 刷新时重绑
    private var udpBindTarget: String?
    private var udpBindResult: DirectInterface.BindResult?
    private var udpBindAt: Double = 0
    private var udpBindLogState: [String: (at: Double, line: String)] = [:]
    private static let udpBindRefreshInterval = 2.0
    private static let udpBindFailureRetryInterval = 0.1
    private static let udpBindLogWindow = 10.0
    private static let udpBindLogMaxTargets = 16
    private var tcpSock: Int32 = -1
    private var tcpBuffer = Data()
    private var tcpConnected = false
    private var tcpConnectInFlight = false
    private var tcpRetryAfter: Double = 0
    /// TCP 连接尝试次数（测试用：stop() 后读取）
    public private(set) var tcpConnectAttempts = 0

    private var candidates: [String] = []
    private var candidateIndex = 0
    private var currentTarget: String?
    private var candidateSwitchAt: Double = 0

    private var commState: CommState = .idle
    private var lastResponseAt: Double = 0
    private var txSeq: UInt16 = 0
    private var txCount: UInt64 = 0
    private var rxCount: UInt64 = 0
    private var rxCountAtStats: UInt64 = 0
    private var txCountAtStats: UInt64 = 0
    private var lastStatsAt: Double = 0

    private var pendingRequest = RequestWord()
    private var requestPulseTicks = 0

    private var dateTagPending = false
    private var dateTagSent = false
    private var lastSentDescriptors: [NICodec.JoystickDescriptor]?
    private var lastGameData: String?
    private var lastMatchInfo: MatchInfo?
    private var lastKeepAliveAt: Double = 0

    private var watchdogTripped = false
    private var watchdogTripStart: Double = 0
    private var statsWindowConnected = false
    /// 自动失能后等待上层实际落 enabled=false 的安全闩锁
    private var awaitingUpperDisabled = false
    /// 当前连续绑定失败 episode 是否已上报 autoDisabled
    private var bindFailureNotified = false

    /// 坏应答限流状态（loop queue 所有；按来源 IP 一份）
    private var malformedLogState: [String: (at: Double, suppressed: Int)] = [:]
    private static let malformedLogWindow = 10.0
    private static let malformedLogMaxSources = 32

    /// UDP 接收路径诊断计数（loop queue 所有）；每秒发布一份到 udpDiagnosticsSnapshot 供主线程读
    private var udpDiagnostics = UDPReceiveDiagnostics()
    private let udpDiagnosticsLock = NSLock()
    private var udpDiagnosticsSnapshot = UDPReceiveDiagnostics()
    /// 搜索态「套接字静默」跟踪（loop queue 所有）：起点、下一行时刻、起点处的收发计数、是否已报过
    private var udpSilentSince: Double?
    private var udpSilenceNextLogAt: Double = 0
    private var udpSilenceTxAtStart: UInt64 = 0
    private var udpSilenceSeenAtStart: UInt64 = 0
    private var udpSilenceAcceptedAtStart: UInt64 = 0
    private var udpSilenceReported = false
    private var lastDiagnosticsPublishAt: Double = 0
    private static let udpSilenceDefaultFirstInterval = 10.0
    private static let udpSilenceDefaultRepeatInterval = 30.0

    private let resolverQueue = DispatchQueue(label: "matchsticks.driverstaion.resolver", qos: .utility)
    private let mdnsResolverQueue = DispatchQueue(label: "matchsticks.driverstaion.mdns-resolver", qos: .utility)
    private var resolvedMDNS: [String] = []
    private var lastResolveAt: Double = 0
    private var mdnsResolveInFlight = false
    private var configGeneration: UInt64 = 0
    private var udpRecvBuffer = [UInt8](repeating: 0, count: 4096)
    private var tcpRecvBuffer = [UInt8](repeating: 0, count: 16384)

    private let loopKey = DispatchSpecificKey<Bool>()
    private var sendingDisable = false

    public init() {
        queue.setSpecific(key: loopKey, value: true)
    }

    // MARK: 对外控制（线程安全）

    public func updateConfig(_ mutate: (inout Configuration) -> Void) {
        queue.sync {
            mutate(&config)
            configLock.lock()
            configSnapshotStorage = config
            configLock.unlock()
            rebuildCandidatesLocked()
        }
    }

    /// 请求位脉冲（重启 roboRIO / 重启代码）：连续发送约 120ms。
    public func sendRequestPulse(_ request: RequestWord) {
        queue.async {
            self.pendingRequest = request
            self.requestPulseTicks = 6
        }
    }

    /// 手动刷新决策（纯函数，可测）：仅在控制环已启动且未连接时执行真重搜。
    /// 已连接时 rebuild 候选会强制 autoDisabled——刷新绝不能变成误失能。
    public static func shouldRefreshConnection(running: Bool, connected: Bool) -> Bool {
        running && !connected
    }

    /// 手动机器人刷新（Mini Driver Station 刷新按钮的真实动作）：
    /// 清 mDNS 解析缓存与 2s 节流、清 UDP 网卡缓存、重建发送候选并宣告搜索态——等价一次全新搜索，
    /// 不只是视觉反馈。已连接/未启动时为空操作（见 shouldRefreshConnection）。
    public func refreshConnection() {
        queue.async {
            guard Self.shouldRefreshConnection(running: self.running, connected: self.isConnectedLocked) else { return }
            self.lastResolveAt = 0
            self.resetUDPBindCacheLocked()
            self.rebuildCandidatesLocked()
            guard self.commState != .searching else { return }
            self.commState = .searching
            self.emit(.commState(.searching))
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.running else { return }
            self.running = true
            self.rebuildCandidatesLocked()
            self.openUDPLocked()
            // 启动即宣告搜索态：否则无应答时 UI 停在 idle，看不出正在找机器人（root cause ④）
            if !self.isConnectedLocked {
                self.commState = .searching
                self.emit(.commState(.searching))
            }
            // 20ms 控制节拍是安全边界，不接受 UI 隐藏时的系统级定时器合并延迟。
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
            t.schedule(deadline: .now(), repeating: self.config.controlPeriod, leeway: .microseconds(200))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
            self.emit(.log("control loop started, period \(Int(self.config.controlPeriod * 1000))ms"))
        }
    }

    public func stop() {
        queue.sync {
            guard running else { return }
            running = false
            timer?.cancel(); timer = nil
            closeTCPLocked()
            closeUDPLocked()
            resetDateTagsLocked()
            resetUDPSilenceTrackingLocked()
            commState = .idle
        }
    }

    /// 调用者先解开上层锁。控制环事件在本队列直接补帧，其余线程等补帧完成后才返回。
    public func sendDisableNow() {
        if DispatchQueue.getSpecific(key: loopKey) == true {
            sendDisableLocked()
        } else {
            queue.sync { sendDisableLocked() }
        }
    }

    private func sendDisableLocked() {
        guard !sendingDisable else { return }
        sendingDisable = true
        defer { sendingDisable = false }
        var snapshot = snapshotProvider()
        if snapshot.desktopVirtual {
            snapshot.joysticks = Array(repeating: JoystickData(), count: AIVirtualInputState.slotCount)
        }
        var control = snapshot.control
        control.enabled = false
        if snapshot.control.enabled { awaitingUpperDisabled = true }
        defer { tickHook?(snapshot, control) }
        guard running, udpSock >= 0, isConnectedLocked, let target = currentTarget,
              var addr = sockaddrFor(target, port: config.controlPort) else { return }
        for _ in 0..<3 {
            sendEncodedControlPacketLocked(snapshot: snapshot, control: control, request: RequestWord(),
                                           addr: &addr, date: nil, timeZone: nil)
        }
    }

    // MARK: Loop queue 内部

    private func emit(_ event: Event) { eventHandler(event) }

    private var isConnectedLocked: Bool {
        if case .connected = commState { return true }
        return false
    }

    private func isConnectedLocked(to host: String) -> Bool {
        if case .connected(let h) = commState, h == host { return true }
        return false
    }

    private func monotonicNow() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func resetDateTagsLocked() {
        dateTagPending = false
        dateTagSent = false
    }

    private func rebuildCandidatesLocked() {
        configGeneration &+= 1
        resetDateTagsLocked()
        candidates = Self.sendCandidates(manualIP: config.manualIP, teamNumber: config.teamNumber)
        resolvedMDNS = []
        lastResolveAt = 0
        currentTarget = nil
        candidateIndex = 0
        if tcpConnected { closeTCPLocked() }
        if isConnectedLocked {
            commState = .searching
            // 断链闩锁：与失联 / 绑卡失败同一语义——重连后不因旧快照自动恢复使能
            awaitingUpperDisabled = true
            emit(.commState(.searching))
            emit(.autoDisabled(reason: "connection target changed"))
        }
    }

    /// 发送候选构造（纯函数，可测）：手动模式只发 manualIP；自动模式 = 队号 .2 + USB。
    /// mDNS 主机名（roboRIO-<team>-FRC.local）只作解析输入（scheduleMDNSResolveLocked），
    /// 不进发送轮换——sockaddrFor 只收数字 IP，.local 槽位等于整窗空发（root cause ③，
    /// 每 3 槽一窗 500ms 全废，发包速率天花板 ~33Hz）。
    public static func sendCandidates(manualIP: String?, teamNumber: Int) -> [String] {
        var list: [String] = []
        if let manual = manualIP, !manual.isEmpty {
            list.append(manual)
        } else {
            let team = max(teamNumber, 0)
            if team > 0 {
                list.append(String(format: "10.%d.%d.2", team / 100, team % 100))
            }
            list.append("172.22.11.2") // USB
        }
        return list
    }

    /// 发送轮换 = 静态候选 + mDNS 解析结果（可测纯函数；保持顺序、去重）。
    public static func sendRotation(staticCandidates: [String], resolvedMDNS: [String]) -> [String] {
        var seen = Set<String>()
        var rotation: [String] = []
        for candidate in staticCandidates + resolvedMDNS where seen.insert(candidate).inserted {
            rotation.append(candidate)
        }
        return rotation
    }

    // MARK: UDP

    private func resetUDPBindCacheLocked() {
        udpBindTarget = nil
        udpBindResult = nil
        udpBindAt = 0
        udpBindLogState.removeAll()
        bindFailureNotified = false
    }

    private func refreshUDPBindLocked(target: String, now: Double) -> (result: DirectInterface.BindResult, attempted: Bool) {
        if target == udpBindTarget, let cached = udpBindResult {
            let interval: Double
            if case .failed = cached {
                interval = Self.udpBindFailureRetryInterval
            } else {
                interval = Self.udpBindRefreshInterval
            }
            if now - udpBindAt < interval { return (cached, false) }
        }
        let result = udpBindProviderForTest(udpSock, target)
        udpBindTarget = target
        udpBindResult = result
        udpBindAt = now
        logUDPBindLocked(target: target, result: result, now: now)
        return (result, true)
    }

    private func logUDPBindLocked(target: String, result: DirectInterface.BindResult, now: Double) {
        let line: String
        switch result {
        case .bound(let name, let index):
            line = tr("UDP 机器人直连：%@ → 网卡 %@（索引 %d）", target, name, Int(index))
        case .noMatch:
            line = tr("UDP 未匹配机器人网卡：%@，暂按系统路由发送", target)
        case .failed(let code):
            line = tr("UDP 机器人网卡绑定失败：%@（errno %d）", target, Int(code))
        }
        if let last = udpBindLogState[target], last.line == line {
            switch result {
            case .bound, .noMatch:
                return
            case .failed:
                if now - last.at < Self.udpBindLogWindow { return }
            }
        }
        if udpBindLogState.count >= Self.udpBindLogMaxTargets { udpBindLogState.removeAll() }
        udpBindLogState[target] = (at: now, line: line)
        emit(.log(line))
    }

    private func openUDPLocked() {
        closeUDPLocked()
        let fd = SocketCompat.udpSocket()
        guard fd >= 0 else { emit(.log("UDP socket create failed")); return }
        _ = SocketCompat.setNonBlocking(fd)
        _ = SocketCompat.setReuseAddress(fd)
        // 2026-11-14 roboRIO 2.0 真机验证：应答固定发往 DS UDP 1150。
        // 旧实现不 bind，内核分配临时端口，真机应答因此全部收不到。
        var local = SocketCompat.anyAddress(port: config.responsePort)
        guard SocketCompat.bindSocket(fd, &local) == 0 else {
            emit(.log("UDP bind \(config.responsePort) failed: errno \(SocketCompat.lastError)"))
            SocketCompat.closeSocket(fd)
            return
        }
        udpSock = fd
        flushStaleUDPPacketsLocked()
    }

    private func flushStaleUDPPacketsLocked() {
        guard udpSock >= 0 else { return }
        while true {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(udpSock, &udpRecvBuffer, udpRecvBuffer.count, &src)
            if n <= 0 { break }
        }
    }

    public var localUDPPortForTest: UInt16? {
        queue.sync {
            guard udpSock >= 0, let addr = SocketCompat.localAddress(udpSock) else { return nil }
            return SocketCompat.port(of: addr)
        }
    }

    public var localUDPBoundInterfaceIndexForTest: UInt32? {
        queue.sync { DirectInterface.boundInterfaceIndex(fd: udpSock) }
    }

    /// 最近一次发布的 UDP 接收诊断计数（控制环每秒发布一次；短锁读，不经 loop queue）。
    public var udpReceiveDiagnostics: UDPReceiveDiagnostics {
        udpDiagnosticsLock.lock()
        defer { udpDiagnosticsLock.unlock() }
        return udpDiagnosticsSnapshot
    }

    /// 测试用：立刻读 loop queue 上的最新计数。
    public var udpReceiveDiagnosticsNowForTest: UDPReceiveDiagnostics {
        queue.sync { udpDiagnostics }
    }

    /// 同端口具体地址占用探测（#544 的待证机制之一）：macOS 上别的套接字带 SO_REUSEADDR 绑了
    /// 「本机地址:应答口」时，内核把发往该地址的单播投给它而不是本类的通配套接字——通配持有者
    /// 自己查不出来。这里用一次性套接字（带 SO_REUSEADDR）逐个去绑候选本机 IPv4 与应答口：
    /// EADDRINUSE = 该地址已被别的套接字占用。返回被占用的地址列表。
    ///
    /// 只在静默诊断行发出时调用，探完即关；绑定存活的几微秒里发往该地址的数据报会落到探测套接字上，
    /// 所以只在已经静默的搜索态调用（此时没有可丢的应答，机器人侧每 20ms 重发）。
    /// 只在 macOS 上有意义：Windows 本类用独占绑定、Linux 本类的通配套接字不带 SO_REUSEADDR，
    /// 别的套接字根本绑不上同一端口，两者恒返回空。
    public static func udpSpecificAddressHolders(port: UInt16, loopback: Bool) -> [String] {
        var holders: [String] = []
        #if os(macOS)
        for candidate in DirectInterface.ipv4Candidates() where candidate.isUp && candidate.isLoopback == loopback {
            let ip = SocketCompat.ipv4AddressString(candidate.address)
            let fd = SocketCompat.udpSocket()
            guard fd >= 0 else { continue }
            defer { SocketCompat.closeSocket(fd) }
            _ = SocketCompat.setReuseAddress(fd)
            guard var local = SocketCompat.address(ip, port: port) else { continue }
            let rc = SocketCompat.bindSocket(fd, &local)
            let code = SocketCompat.lastError
            if rc != 0, code == SocketCompat.eaddrinuse { holders.append(ip) }
        }
        #else
        _ = port
        _ = loopback
        #endif
        return holders
    }

    private func closeUDPLocked() {
        resetUDPBindCacheLocked()
        guard udpSock >= 0 else { return }
        SocketCompat.closeSocket(udpSock)
        udpSock = -1
    }

    private func sockaddrFor(_ ip: String, port: UInt16) -> sockaddr_in? {
        SocketCompat.address(ip, port: port)
    }

    private func drainUDPLocked(now: Double) {
        guard udpSock >= 0 else { return }
        udpDiagnostics.drainTicks += 1
        var count = 0
        while count < 12 {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(udpSock, &udpRecvBuffer, udpRecvBuffer.count, &src)
            let receiveError = n < 0 ? SocketCompat.lastError : 0
            guard n > 0 else {
                // EAGAIN / EWOULDBLOCK 是「暂时没数据」；别的错误码按诊断计数留痕（#544）
                if n < 0, !SocketCompat.wouldBlock(receiveError) {
                    udpDiagnostics.receiveErrors += 1
                    udpDiagnostics.lastReceiveError = receiveError
                }
                break
            }
            count += 1
            udpDiagnostics.datagramsSeen += 1

            let srcIP = SocketCompat.ipString(of: &src)
            let connectedHost: String? = { if case .connected(let h) = commState { return h }; return nil }()
            let allowedHosts: [String]? = (connectedHost == nil && config.manualIP == nil)
                ? Self.sendRotation(staticCandidates: candidates, resolvedMDNS: resolvedMDNS)
                : nil
            guard Self.shouldAcceptResponse(srcIP: srcIP, connectedHost: connectedHost,
                                            manualIP: config.manualIP, allowedHosts: allowedHosts) else {
                udpDiagnostics.rejectedBySource += 1
                udpDiagnostics.lastRejectedSource = srcIP
                continue
            }
            let rawPacket = Data(udpRecvBuffer[0 ..< n])
            let decoded: NICodec.ResponsePacket?
            switch config.protocolKind {
            case .ni:
                decoded = NICodec.decodeResponse(rawPacket)
            case .mrc:
                if let errorCode = MRCPackets.decodeErrorPacket(rawPacket) {
                    udpDiagnostics.undecodable += 1
                    emit(.log(tr("MRC 错误包：code %d（版本不匹配？）", Int(errorCode))))
                    continue
                }
                decoded = MRCPackets.decodeReply(rawPacket).map { reply in
                    var np = NICodec.ResponsePacket()
                    np.seq = reply.seq
                    np.status.estop = reply.estop
                    np.status.enabled = reply.enabled
                    switch reply.mode {
                    case .autonomous: np.status.mode = .autonomous
                    case .test: np.status.mode = .test
                    case .teleoperated, .unknown: np.status.mode = .teleoperated
                    }
                    np.status.codeStarting = !(reply.hasCode || reply.hasUserCode)
                    np.trace.hasRobotCode = reply.hasCode || reply.hasUserCode
                    np.trace.isRoboRIO = true // SystemCore 等价指示
                    np.trace.teleopMode = reply.mode == .teleoperated
                    np.trace.autonomousMode = reply.mode == .autonomous
                    np.trace.testMode = reply.mode == .test
                    np.trace.disabled = !reply.enabled
                    np.batteryVoltage = reply.batteryVoltage
                    np.watchdogFed = reply.watchdogFed
                    np.joystickOutputs = reply.slotOutputs.map { slot in
                        var j = JoystickOutput()
                        j.leftRumble = slot.leftRumble
                        j.rightRumble = slot.rightRumble
                        j.ledRGB = UInt32(slot.ledR) << 16 | UInt32(slot.ledG) << 8 | UInt32(slot.ledB)
                        j.leftTriggerRumble = slot.leftTriggerRumble
                        j.rightTriggerRumble = slot.rightTriggerRumble
                        return j
                    }
                    return np
                }
            }
            guard let packet = decoded else {
                udpDiagnostics.undecodable += 1
                // 坏包留痕但按源限流（root cause ⑤）：真实「零应答」台架排查要能区分
                // 「链路静默」与「协议版本漂移」；证据含来源 IP、字节数与前缀 hex。
                // 坏包不建链、不进录制流（.dsrec 方向/schema 不变）。
                if malformedLogState.count > Self.malformedLogMaxSources { malformedLogState.removeAll() }
                var entry = malformedLogState[srcIP] ?? (at: -Self.malformedLogWindow, suppressed: 0)
                if now - entry.at >= Self.malformedLogWindow {
                    let prefix = udpRecvBuffer[0 ..< min(n, 8)].map { String(format: "%02x", $0) }.joined()
                    var line = tr("无法解码应答（来自 %@，%d 字节，前缀 %@）——已丢弃，不建立连接", srcIP, Int(n), prefix)
                    if entry.suppressed > 0 { line += tr("（本窗口另抑制 %d 条同类包）", entry.suppressed) }
                    emit(.log(line))
                    malformedLogState[srcIP] = (at: now, suppressed: 0)
                } else {
                    entry.suppressed += 1
                    malformedLogState[srcIP] = entry
                }
                continue
            }

            rxCount += 1
            udpDiagnostics.accepted += 1
            let previousHost: String? = { if case .connected(let h) = commState { return h }; return nil }()
            if previousHost != srcIP {
                resetDateTagsLocked()
                dateTagPending = true
                commState = .connected(host: srcIP)
                currentTarget = srcIP
                emit(.commState(commState))
                if previousHost == nil { emit(.log("link established with \(srcIP)")) }
            }
            lastResponseAt = now

            recordSink?(.responseIn, rawPacket)

            if packet.requestDate, !dateTagSent {
                dateTagPending = true
            }
            emit(.response(packet))
        }
    }

    /// 已连接时只收当前主机；手动 IP 模式只收指定主机；自动发现才接受其他合法来源。
    public static func shouldAcceptResponse(srcIP: String, connectedHost: String?, manualIP: String?,
                                             allowedHosts: [String]? = nil) -> Bool {
        if let connectedHost { return srcIP == connectedHost }
        if let manualIP { return srcIP == manualIP }
        if let allowedHosts { return allowedHosts.contains(srcIP) }
        return true
    }

    /// 传输层兜底裁剪（纯函数，可测）：未建链或急停位时强制失能，其余位原样。
    /// 上层快照由调用方提供（FFI、外部调用方都可能是它），控制环不能指望上层一定先检查：
    /// 搜索态的包会发往每个候选地址，急停位与使能位同包发出会让对端状态不确定。
    public static func failClosedControl(_ raw: ControlWord, connected: Bool) -> ControlWord {
        var control = raw
        if !connected || control.estop { control.enabled = false }
        return control
    }

    // MARK: UDP 接收诊断（#544）

    private func resetUDPSilenceTrackingLocked() {
        udpSilentSince = nil
        udpSilenceNextLogAt = 0
        udpSilenceReported = false
    }

    private func publishUDPDiagnosticsLocked() {
        udpDiagnosticsLock.lock()
        udpDiagnosticsSnapshot = udpDiagnostics
        udpDiagnosticsLock.unlock()
    }

    /// 搜索态「发着控制包却一直没有可用应答」的限流留痕：让下次现场能分清「内核没往本套接字投递」
    ///（期间收到 0 个数据报）与「投递了但被来源校验拒绝 / 解不出 / 收发报错 / 接收循环没推进」。
    /// 只读计数、只写日志，不改动任何收发行为；恢复收到可用应答时补一行，把静默窗口两端钉在日志里。
    private func trackUDPSilenceLocked(now: Double) {
        let mode = udpSilenceDiagnostics
        if udpSilentSince != nil, udpDiagnostics.accepted != udpSilenceAcceptedAtStart {
            if udpSilenceReported {
                emit(.log(tr("UDP 接收恢复：静默 %.0f 秒后套接字重新收到可用应答", now - (udpSilentSince ?? now))))
            }
            resetUDPSilenceTrackingLocked()
        }
        guard mode != .off else { return }
        // 静默的前提：在搜、套接字在、有候选、确实在发包（没在发是别的问题，已有各自的日志）
        guard !isConnectedLocked, udpSock >= 0, !candidates.isEmpty, txCount > 0 else {
            resetUDPSilenceTrackingLocked()
            return
        }
        if udpSilentSince == nil {
            udpSilentSince = now
            udpSilenceAcceptedAtStart = udpDiagnostics.accepted
            udpSilenceSeenAtStart = udpDiagnostics.datagramsSeen
            udpSilenceTxAtStart = txCount
            if case .timed(let first, _) = mode { udpSilenceNextLogAt = now + first }
        }
        guard now >= udpSilenceNextLogAt else { return }
        if case .timed(_, let every) = mode { udpSilenceNextLogAt = now + every }
        udpSilenceReported = true
        emit(.log(udpSilenceDiagnosticLineLocked(now: now)))
    }

    private func udpSilenceDiagnosticLineLocked(now: Double) -> String {
        let d = udpDiagnostics
        let since = udpSilentSince ?? now
        var line = tr("UDP 接收诊断：搜索中已连续 %.0f 秒没有收到可用应答（目标 %@，期间已发 %llu 个控制包、套接字收到 %llu 个数据报）",
                      now - since, currentTarget ?? "", txCount - udpSilenceTxAtStart, d.datagramsSeen - udpSilenceSeenAtStart)
        line += tr("；累计来源校验拒绝 %llu、解码失败 %llu、接收错误 %llu（最近 errno %d）、发送失败 %llu（最近 errno %d）、接收循环 %llu 拍",
                   d.rejectedBySource, d.undecodable, d.receiveErrors, Int(d.lastReceiveError),
                   d.sendFailures, Int(d.lastSendError), d.drainTicks)
        if !d.lastRejectedSource.isEmpty { line += tr("，最近被拒来源 %@", d.lastRejectedSource) }
        line += tr("；本地 %@，出口接口索引 %@", udpLocalDescriptionLocked(), udpBoundInterfaceDescriptionLocked())
        // 同端口具体地址占用只在 macOS 上可能发生（见 udpSpecificAddressHolders）；探测取套接字实际端口
        let target = currentTarget ?? ""
        var actualPort: UInt16 = config.responsePort
        if udpSock >= 0, let local = SocketCompat.localAddress(udpSock) { actualPort = SocketCompat.port(of: local) }
        let holders = Self.udpSpecificAddressHolders(port: actualPort, loopback: DirectInterface.isLoopbackTarget(target))
        if holders.isEmpty {
            line += tr("；同端口具体地址占用：无")
        } else {
            line += tr("；同端口具体地址占用：%@（会截走发往该地址的应答）", holders.joined(separator: ", "))
        }
        return line
    }

    private func udpLocalDescriptionLocked() -> String {
        guard udpSock >= 0, var local = SocketCompat.localAddress(udpSock) else {
            return tr("无套接字（绑定失败或未打开）")
        }
        return "\(SocketCompat.ipString(of: &local)):\(SocketCompat.port(of: local))"
    }

    private func udpBoundInterfaceDescriptionLocked() -> String {
        guard let index = DirectInterface.boundInterfaceIndex(fd: udpSock) else { return tr("未绑定") }
        if case .bound(let name, _)? = udpBindResult { return "\(index)(\(name))" }
        return "\(index)"
    }

    private struct SendTimingSample {
        var sentSeq: UInt16?
        var beforeSend: Double = 0
        var afterSend: Double = 0
        var snapshotWaitMs: Double = 0
        var bindMs: Double = 0
        var heartbeatAgeMs: Double = 0
    }

    private func sendControlPacketLocked(now: Double, measureTiming: Bool) -> (snapshot: Snapshot, control: ControlWord, timing: SendTimingSample) {
        var timing = SendTimingSample()
        let beforeSnap = measureTiming ? monotonicNow() : 0
        var snapshot = snapshotProvider()
        if measureTiming { timing.snapshotWaitMs = max(0, (monotonicNow() - beforeSnap) * 1000) }
        var control = Self.failClosedControl(snapshot.control, connected: isConnectedLocked)
        guard udpSock >= 0, !candidates.isEmpty else {
            control.enabled = false
            return (snapshot, control, timing)
        }

        // 目标轮换：搜索态每 500ms 换下一个候选
        if !isConnectedLocked {
            if now >= candidateSwitchAt {
                candidateSwitchAt = now + 0.5
                scheduleMDNSResolveLocked(now: now)
                currentTarget = nextCandidateLocked()
            }
        }
        guard let target = currentTarget,
              var addr = sockaddrFor(target, port: config.controlPort) else {
            control.enabled = false
            return (snapshot, control, timing)
        }

        let beforeBind = measureTiming ? monotonicNow() : 0
        let bind = refreshUDPBindLocked(target: target, now: now)
        if measureTiming { timing.bindMs = max(0, (monotonicNow() - beforeBind) * 1000) }
        let bindFailure: Int32?
        if case .failed(let code) = bind.result {
            bindFailure = code
        } else {
            bindFailure = nil
            bindFailureNotified = false
        }

        if awaitingUpperDisabled, !snapshot.control.enabled {
            awaitingUpperDisabled = false
        }

        // 看门狗：主线程冻结 → 冻结使能（estop 状态保持透传）
        let beatAge = heartbeatAge()
        if measureTiming { timing.heartbeatAgeMs = max(0, beatAge * 1000) }
        if beatAge > config.heartbeatLimit {
            control.enabled = false
            if !watchdogTripped {
                watchdogTripped = true
                watchdogTripStart = now
                // 闩锁：解冻后心跳恢复与上层处理 watchdogTripped 事件之间有竞态窗口。
                // 触发即上锁，上层真正落下 enabled=false 之前不恢复使能输出。
                awaitingUpperDisabled = true
                emit(.watchdogTripped(frozenSeconds: beatAge))
            }
        } else if watchdogTripped {
            watchdogTripped = false
            emit(.watchdogRecovered)
        }

        // 失联自动 disable（只发事件，状态由上层落盘，避免双写）
        if isConnectedLocked, now - lastResponseAt > config.silenceLimit {
            commState = .searching
            closeTCPLocked()
            emit(.commState(.searching))
            emit(.autoDisabled(reason: "communication lost (> \(Int(config.silenceLimit * 1000))ms silence)"))
            resetDateTagsLocked()
            awaitingUpperDisabled = true
        }

        if let code = bindFailure {
            if bind.attempted, isConnectedLocked {
                commState = .searching
                closeTCPLocked()
                emit(.commState(.searching))
                if !bindFailureNotified {
                    emit(.autoDisabled(reason: "direct interface bind failed for \(target) (errno \(code))"))
                    bindFailureNotified = true
                }
                resetDateTagsLocked()
            }
            if bind.attempted {
                awaitingUpperDisabled = true
                control.enabled = false
                return (snapshot, control, timing)
            }
            control.enabled = false
        } else if awaitingUpperDisabled {
            control.enabled = false
        }

        var request = RequestWord()
        if requestPulseTicks > 0 {
            request = pendingRequest
            requestPulseTicks -= 1
        }

        var date: Date?
        var timeZone: String?
        if dateTagPending, isConnectedLocked, config.protocolKind == .ni {
            date = dateProvider()
            timeZone = timeZoneProvider()
        }

        if snapshot.desktopVirtual && (!control.enabled || config.protocolKind != .ni ||
            config.manualIP != AIControlPlane.loopbackHost || target != AIControlPlane.loopbackHost) {
            control.enabled = false
            snapshot.joysticks = Array(repeating: JoystickData(), count: AIVirtualInputState.slotCount)
        }
        let seqForPacket = txSeq
        let sendResult = sendEncodedControlPacketLocked(snapshot: snapshot, control: control, request: request,
                                                        addr: &addr, date: date, timeZone: timeZone,
                                                        measureTiming: measureTiming)
        if sendResult.didSend {
            timing.sentSeq = seqForPacket
            timing.beforeSend = sendResult.beforeSend
            timing.afterSend = sendResult.afterSend
            if date != nil {
                dateTagPending = false
                dateTagSent = true
            }
        }
        return (snapshot, control, timing)
    }

    @discardableResult
    private func sendEncodedControlPacketLocked(snapshot: Snapshot, control: ControlWord, request: RequestWord,
                                                 addr: inout sockaddr_in, date: Date?, timeZone: String?,
                                                 measureTiming: Bool = false) -> (didSend: Bool, beforeSend: Double, afterSend: Double) {
        let packet: Data
        switch config.protocolKind {
        case .ni:
            packet = NICodec.controlPacket(
                seq: txSeq, control: control, request: request, alliance: snapshot.alliance,
                joysticks: snapshot.joysticks, matchTime: snapshot.matchTime,
                date: date, timeZone: timeZone
            )
        case .mrc:
            // NI 抽象控制字 → MRC 独立位（request 仅 RequestNormal；重启/重启代码走 NT4，Phase 3 后续）
            var mrcControl = MRCControlWord()
            mrcControl.test = control.mode == .test
            mrcControl.autonomous = control.mode == .autonomous
            mrcControl.enabled = control.enabled
            mrcControl.fmsAttached = control.fmsAttached
            mrcControl.estop = control.estop
            packet = MRCPackets.controlPacket(
                seq: txSeq, control: mrcControl, alliance: snapshot.alliance,
                joysticks: snapshot.joysticks, matchTime: snapshot.matchTime
            )
        }

        let beforeSend = measureTiming ? monotonicNow() : 0
        let sent = SocketCompat.sendDatagram(udpSock, packet, &addr)
        let sendError = sent < 0 ? SocketCompat.lastError : 0
        let afterSend = measureTiming ? monotonicNow() : 0
        guard sent >= 0 else {
            // 发送失败只进诊断计数（#544）：控制环不因此停摆，下一拍照常重试
            udpDiagnostics.sendFailures += 1
            udpDiagnostics.lastSendError = sendError
            return (false, beforeSend, afterSend)
        }
        txSeq &+= 1; txCount += 1
        if control.enabled, snapshot.desktopVirtual, !snapshot.desktopInputIDs.isEmpty,
           let actual = NICodec.decodeControl(packet) {
            desktopFrameSent?(snapshot.desktopInputIDs, actual.joysticks)
        }
        recordSink?(.controlOut, packet)
        return (true, beforeSend, afterSend)
    }

    private func nextCandidateLocked() -> String {
        let rotation = Self.sendRotation(staticCandidates: candidates, resolvedMDNS: resolvedMDNS)
        guard !rotation.isEmpty else { return "" }
        let target = rotation[candidateIndex % rotation.count]
        candidateIndex += 1
        return target
    }

    private func scheduleMDNSResolveLocked(now: Double) {
        guard !mdnsResolveInFlight, now - lastResolveAt > 2.0 else { return }
        let team = config.teamNumber
        guard team > 0, config.manualIP == nil else { return }
        lastResolveAt = now
        mdnsResolveInFlight = true
        let generation = configGeneration
        let resolve = mdnsHostResolverForTest ?? SocketCompat.resolveIPv4Hosts
        mdnsResolverQueue.async { [weak self] in
            let name = "roboRIO-\(team)-FRC.local"
            // 名字解析是 Winsock API：可能先于任何套接字创建走到这里，Winsock 初始化由 resolveIPv4Hosts 负责
            let ips = resolve(name)
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.mdnsResolveInFlight = false
                guard self.running,
                      !ips.isEmpty,
                      self.configGeneration == generation,
                      self.config.teamNumber == team,
                      self.config.manualIP == nil else { return }
                self.resolvedMDNS = ips
            }
        }
    }

    // MARK: TCP 1740

    private func ensureTCPLocked(now: Double, snapshot: Snapshot) {
        guard isConnectedLocked, let host = currentTarget else { return }
        if tcpConnected { drainTCPLocked(); serviceTCPTagsLocked(now: now, snapshot: snapshot); return }
        // 后台有界连接（2s 截止，与 RadioProbe 同一 boundedTCPConnect）；in-flight 守卫 +
        // 失败 1s 退避，防止未建立期间每 tick 排队新连接（连接风暴）
        guard tcpSock < 0, !tcpConnectInFlight, now >= tcpRetryAfter else { return }
        tcpConnectInFlight = true
        tcpConnectAttempts += 1
        let target = host
        let port = config.tcpPort
        resolverQueue.async { [weak self] in
            guard let self else { return }
            let outcome = Self.boundedTCPConnect(to: target, port: port, timeout: 2.0)
            self.queue.async {
                self.tcpConnectInFlight = false
                guard self.running, self.isConnectedLocked(to: target), self.currentTarget == target else {
                    // 丢弃连接结果：套接字必须经 SocketCompat 关闭（Windows 上 C close() 不能关套接字）
                    if case .connected(let fd) = outcome { SocketCompat.closeSocket(fd) }
                    self.tcpRetryAfter = self.monotonicNow() + 1.0
                    return
                }
                guard case .connected(let fd) = outcome else {
                    self.tcpRetryAfter = self.monotonicNow() + 1.0
                    return
                }
                self.tcpSock = fd // boundedTCPConnect 返回的 fd 已是非阻塞
                self.tcpConnected = true
                self.tcpBuffer = Data()
                self.lastSentDescriptors = nil // 触发描述符重发
                self.emit(.log("tcp channel open (\(target):\(port))"))
            }
        }
    }

    /// 有界 TCP 连接的结局分类：
    /// - connected：已建立（fd 已是非阻塞，归调用者所有，用毕须关闭）
    /// - refused：ECONNREFUSED——主机在线但端口关（2026-10-31 实测 OM5P:80 形态）
    /// - timedOut：等待截止时间到（黑洞链路/物理断线；阻塞式 connect 会挂到内核超时，
    ///   回环实测 ~7.8s、真机 en4 实测 ~75s）
    /// - unreachable：ENETUNREACH / EHOSTUNREACH
    /// - error：其余错误（含非数字 IP 的 EINVAL、直连绑定失败）
    /// 非 connected 路径均已关闭 fd。
    public enum TCPConnectOutcome: Equatable, Sendable {
        case connected(fd: Int32)
        case refused
        case timedOut
        case unreachable
        case error(errno: Int32)
    }

    /// 非阻塞 connect + 有界等待（SocketCompat：Darwin select / Linux poll / Windows WSAPoll）
    /// + SO_ERROR 分类。旧实现（blockingTCPConnect，已移除）设 SO_SNDTIMEO/RCVTIMEO 后直接阻塞
    /// connect——这两个选项不约束 connect 本身，黑洞链路会挂到内核 TCP 超时（~75s），且把
    /// ECONNREFUSED 与其他失败一并吞成 -1，OM5P 在线时的 RST 被误判离线
    /// （engineering-log/2026.10.31.md root cause ①）。
    ///
    /// `socketPreparation`：绑定与 connect 之前对新套接字的附加设置，默认 nil。只有 Radio 探测用它
    /// 关闭 TCP ECN 发起（#545）；机器人 TCP 建链、NT4 等调用方不传，行为不变。
    public static func boundedTCPConnect(
        to ip: String, port: UInt16, timeout: Double,
        strictInterfaceBinding: Bool = false,
        bindProvider: (Int32, String) -> DirectInterface.BindResult = DirectInterface.bind,
        socketPreparation: ((Int32) -> Void)? = nil
    ) -> TCPConnectOutcome {
        guard var addr = SocketCompat.address(ip, port: port) else {
            return .error(errno: SocketCompat.einval)
        }

        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return .error(errno: SocketCompat.lastError) }
        guard SocketCompat.setNonBlocking(fd) else {
            let e = SocketCompat.lastError
            SocketCompat.closeSocket(fd)
            return .error(errno: e)
        }
        socketPreparation?(fd)
        switch bindProvider(fd, ip) {
        case .bound:
            break
        case .noMatch:
            if strictInterfaceBinding && SocketCompat.supportsInterfaceBinding
                && !DirectInterface.isLoopbackTarget(ip) {
                SocketCompat.closeSocket(fd)
                return .unreachable
            }
        case .failed(let code):
            SocketCompat.closeSocket(fd)
            return .error(errno: code)
        }

        let rc = SocketCompat.connectSocket(fd, &addr)
        if rc == 0 { return .connected(fd: fd) } // 回环可立即完成
        let pending = SocketCompat.lastError
        guard SocketCompat.connectPending(pending) else {
            SocketCompat.closeSocket(fd)
            switch pending {
            case SocketCompat.econnrefused: return .refused
            case SocketCompat.enetunreach, SocketCompat.ehostunreach: return .unreachable
            default: return .error(errno: pending)
            }
        }

        switch SocketCompat.waitForConnect(fd, timeoutMs: max(1, Int(timeout * 1000))) {
        case .ready:
            break
        case .timedOut:
            SocketCompat.closeSocket(fd)
            return .timedOut
        case .failed(let code):
            // 等待阶段拿到的就是套接字错误码：与 connect 同步失败走同一套分类
            SocketCompat.closeSocket(fd)
            switch code {
            case SocketCompat.econnrefused: return .refused
            case SocketCompat.enetunreach, SocketCompat.ehostunreach: return .unreachable
            case SocketCompat.etimedout: return .timedOut
            default: return .error(errno: code)
            }
        }
        guard let soError = SocketCompat.getSocketError(fd) else {
            let e = SocketCompat.lastError
            SocketCompat.closeSocket(fd)
            return .error(errno: e)
        }
        switch soError {
        case 0:
            return .connected(fd: fd)
        case SocketCompat.econnrefused:
            SocketCompat.closeSocket(fd); return .refused
        case SocketCompat.etimedout:
            SocketCompat.closeSocket(fd); return .timedOut
        case SocketCompat.enetunreach, SocketCompat.ehostunreach:
            SocketCompat.closeSocket(fd); return .unreachable
        default:
            SocketCompat.closeSocket(fd); return .error(errno: soError)
        }
    }

    private func closeTCPLocked() {
        if tcpSock >= 0 { SocketCompat.closeSocket(tcpSock) }
        tcpSock = -1
        tcpConnected = false
        tcpBuffer = Data()
    }

    private func drainTCPLocked() {
        guard tcpSock >= 0 else { return }
        while true {
            let n = SocketCompat.receive(tcpSock, &tcpRecvBuffer, tcpRecvBuffer.count)
            if n > 0 {
                tcpBuffer.append(contentsOf: tcpRecvBuffer[0 ..< n])
                if n < tcpRecvBuffer.count { break }
            } else if n == 0 {
                emit(.log("tcp channel closed by robot"))
                closeTCPLocked()
                return
            } else {
                if SocketCompat.wouldBlock(SocketCompat.lastError) { break }
                closeTCPLocked()
                return
            }
        }
        let (frames, remainder) = NICodec.extractTCPFrames(from: tcpBuffer)
        tcpBuffer = remainder
        for frame in frames where frame.id != 0 {
            recordSink?(.tcpIn, NICodec.tcpFrame(id: frame.id, payload: frame.payload))
            // MRC：0x13 = OpMode 列表（自定义大端二进制）
            if config.protocolKind == .mrc, frame.id == 0x13 {
                emit(.opModes(MRCPackets.decodeOpModes(frame.payload)))
                continue
            }
            if let event = NICodec.decodeTCPEvent(id: frame.id, payload: frame.payload) {
                emit(.tcpEvent(event))
            }
        }
    }

    private func serviceTCPTagsLocked(now: Double, snapshot: Snapshot) {
        // keepalive
        if now - lastKeepAliveAt > 0.25 {
            _ = tcpSend(NICodec.tcpKeepAlive)
            lastKeepAliveAt = now
        }
        // 手柄描述符（变化时）：直接用 Equatable 比较，避免 50Hz 在控制环线程里走 String(describing:) 反射与符号反修饰
        if lastSentDescriptors != snapshot.joystickDescriptors {
            let hadSentBefore = lastSentDescriptors != nil
            lastSentDescriptors = snapshot.joystickDescriptors
            if !snapshot.joystickDescriptors.isEmpty || hadSentBefore {
                _ = tcpSend(NICodec.joystickDescriptorTag(snapshot.joystickDescriptors))
            }
        }
        // Game Data（变化时）
        if snapshot.gameData != lastGameData {
            lastGameData = snapshot.gameData
            if let gd = snapshot.gameData { _ = tcpSend(NICodec.gameDataTag(gd)) }
        }
        // 比赛信息（变化时）
        if snapshot.matchInfo != lastMatchInfo {
            lastMatchInfo = snapshot.matchInfo
            if let mi = snapshot.matchInfo {
                _ = tcpSend(NICodec.matchInfoTag(competition: mi.competition, matchType: mi.type))
            }
        }
    }

    private func tcpSend(_ data: Data) -> Bool {
        guard tcpSock >= 0, tcpConnected else { return false }
        recordSink?(.tcpOut, data)
        let ok = SocketCompat.sendData(tcpSock, data) == data.count
        if !ok {
            emit(.log("tcp send failed, channel closed"))
            closeTCPLocked()
        }
        return ok
    }

    // MARK: 主循环

    private func tick() {
        guard running else { return }
        let now = monotonicNow()
        let timingObserver = packetTimingObserver
        let measureTiming = timingObserver != nil
        // 只读探针的基准：tx / rx 计数在一个 tick 内只增不减，前后相减即本 tick 的发出数与应答数
        let txBefore = txCount
        let rxBefore = rxCount
        drainUDPLocked(now: now)
        let responses = rxCount >= rxBefore ? Int(rxCount - rxBefore) : 0
        let effective = sendControlPacketLocked(now: now, measureTiming: measureTiming)
        ensureTCPLocked(now: now, snapshot: effective.snapshot)
        tickHook?(effective.snapshot, effective.control)
        trackUDPSilenceLocked(now: now)
        if let tickObserver {
            tickObserver(TickTrace(sent: txCount != txBefore, responses: responses,
                                   connected: isConnectedLocked, target: currentTarget ?? "", at: now))
        }
        if let timingObserver, let sentSeq = effective.timing.sentSeq {
            let tickEnd = monotonicNow()
            timingObserver(PacketTiming(
                seq: sentSeq,
                tickStart: now,
                beforeSend: effective.timing.beforeSend,
                afterSend: effective.timing.afterSend,
                tickEnd: tickEnd,
                snapshotWaitMs: effective.timing.snapshotWaitMs,
                bindMs: effective.timing.bindMs,
                heartbeatAgeMs: effective.timing.heartbeatAgeMs
            ))
        }

        // 每秒发一次统计；窗口起点未连接（含连接瞬间的半窗）不计，
        // 否则连接初期会出现 100% 丢包伪影
        if now - lastStatsAt > 1.0 {
            let wasConnected = statsWindowConnected
            statsWindowConnected = isConnectedLocked
            lastStatsAt = now
            if wasConnected {
                let txWindow = txCount - txCountAtStats
                let rxWindow = rxCount - rxCountAtStats
                // 必须先在带符号/浮点域里相减：窗口内 rx > tx 是**真实可达**的
                // （sendto 因漫游或缓冲满失败则本包不计数，而更早发出的应答仍在途；
                //  机器人/中继对同一请求重复应答同样会超发）。UInt64 直接相减会
                // 下溢并触发 `Swift runtime failure: arithmetic overflow`——
                // 崩溃点在控制环线程上 = 立刻停发控制包 = 机器人看门狗自动失能。
                // 2026-09-19 崩溃报告（DSClient.tick）实锤，回归测试见 statsUnderflowScenario。
                let loss = txWindow == 0
                    ? 0.0
                    : (Double(txWindow) - Double(rxWindow)) / Double(txWindow) * 100
                emit(.stats(lossPercent: min(100, max(0, loss)), rttMillis: nil,
                            txCount: txCount, rxCount: rxCount, at: now))
            }
            txCountAtStats = txCount
            rxCountAtStats = rxCount
        }
        // 接收路径诊断计数每秒发布一次（不论是否连接），主线程读快照不排在本队列后面
        if now - lastDiagnosticsPublishAt >= 1.0 {
            lastDiagnosticsPublishAt = now
            publishUDPDiagnosticsLocked()
        }
    }
}
