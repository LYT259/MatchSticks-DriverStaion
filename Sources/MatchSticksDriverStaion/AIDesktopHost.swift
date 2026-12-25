import Foundation
import DSCore

/// 原生 macOS SwiftUI 宿主的 AI 控制与控制快照统一协调器（ADR-0025）。
///
/// 职责与锁纪律：
/// - 与 `DSClient` 的 20ms 控制快照共用同一把互斥锁 `lock`，禁止另起独立使能链；
/// - 锁内只做状态读写与 `AIDesktopControl` / `AIPolicy` / `AILeaseGuard` / `AIInputArbitrator` 短临界区；
/// - 绝不持锁等待 `MainActor`、`DSClient.queue`、IPC、NT4 网络或审计文件 I/O；
/// - `DSClient` 事件（断联、远端急停、看门狗、自动失能）在控制环线程同步进入本协调器并当帧补发失能；
/// - 启动默认 `off`、无监听器、不读无头策略文件、不持久化任何授权。
final class AIDesktopHost: AIDesktopDelegate, @unchecked Sendable {
    struct MainActorSyncResult {
        var enabled: Bool
        var mode: NIMode
        var stopReason: String?
    }

    enum OperatorEnableCommitResult {
        case committed
        case modeMismatch
        case controlOccupied
        case safetyStopped
    }

    struct ClientEventAck: Sendable {
        fileprivate let tracksClientMirror: Bool
        fileprivate let tracksSafetyStop: Bool
        fileprivate let sequence: UInt64
    }

    struct MirrorState {
        var commConnected: Bool
        var peerHost: String?
        var configuredHost: String?
        var watchdogHealthy: Bool
        var estopEngaged: Bool
        var remoteEstopReported: Bool
        var globalStopReady: Bool
        var monitored: Bool
        var robotCode: Bool
        var robotEnabled: Bool
        var practiceActive: Bool
        var timeoutActive: Bool
        var mode: NIMode
        var enabled: Bool
    }

    private let lock = NSLock()
    private let auditOpenLock = NSLock()
    private let auditEventQueue = DispatchQueue(label: "MatchSticksDriverStaion.AI.audit")
    private let configuration: AIDesktopConfiguration
    private let ai: AIDesktopControl

    private var server: AIDesktopServer?
    private var auditLogInstance: AIAuditLog?
    private var starting = false
    private var epoch: UInt64 = 0

    // 权威控制快照（由 lock 保护；虚拟输入只在出帧副本中叠加，不覆盖实体手柄状态）
    private var snapshot = DSClient.Snapshot()
    private var disablesInFlight = 0
    private var pendingDisable: String?

    // 安全与运行态上下文镜像（由 lock 保护；控制环事件与 MainActor 共同维护）
    private var commConnected = false
    private var peerHost: String?
    private var configuredHost: String?
    private var watchdogHealthy = true
    private var estopEngaged = false
    private var remoteEstopReported = false
    private var globalStopReady = false
    private var monitored = false
    private var robotCode = false
    private var robotEnabled = false
    private var practiceActive = false
    private var timeoutActive = false
    private var configChangeInFlight = false
    private var pendingClientEvents = 0
    private var pendingSafetyStopEvents = 0
    private var nextClientEventSequence: UInt64 = 0
    /// 已在控制环线程同步落入本协调器、但 MainActor 尚未处理完对应 DSModel.handle 的安全事件结束原因（按 sequence 索引）。
    /// 供 DSModel 判断「aiHost 已停」背后是哪一个具体安全事件，避免用猜测的上下文抢先收尾会话（#450）。
    private var unacknowledgedLoopEndContexts: [UInt64: (reason: SessionEndReason, detail: String)] = [:]
    /// 记录由 AI 发起但尚未被 MainActor 消费的模式变更，防止 50Hz `pollAndPublishSnapshot` / `refreshAIState`
    /// 携带尚未更新的旧 `mirror.mode` 把 `mode.set` 覆盖回旧值（#307）。
    private var pendingAIModeSync: NIMode?
    /// 宿主侧（AI 使能/失能、租约到期、会话断开、审计失败或安全停机）已接管或落下控制快照使能位；
    /// 在 MainActor 真正确认 `mirror.enabled == false`（或发起一次全新的本地使能）之前，
    /// 禁止 50Hz `syncMainActorTick` 或属性 `didSet` 携带的过期 `mirror.enabled == true` 复活使能（#440）。
    private var awaitingMainActorDisabled = false
    /// 仅当 `awaitingMainActorDisabled` 由 AI 活跃控制停机（或 AI 主动失能/会话断开）触发时记录对应原因，
    /// 避免纯人工使能触发看门狗等安全停机时在 MainActor 误记「AI 控制已停止」日志（#491）。
    private var pendingAIStopReason: String?
    private var pendingNotify = false

    /// 锁外同步补发失能帧（默认接 `DSClient.sendDisableNow()`，测试可注入观察点）。
    var disableFlusher: (() -> Void)?
    /// 测试钩子：锁外、cutOffAI / updatePolicy(off) 调用 releaseAuditLog 前触发（#516）。
    var auditReleaseHookForTest: (() -> Void)?
    /// 测试钩子：锁外、startListening 置 starting 后、打开审计前触发（#516）。
    var auditListenStartHookForTest: (() -> Void)?
    /// 异步通知 MainActor 刷新 `DSModel` 镜像与 UI（绝不在持锁时同步等待主线程）。
    var onStateChange: (() -> Void)?

    init(configuration: AIDesktopConfiguration = AIDesktopConfiguration()) {
        self.configuration = configuration
        self.ai = AIDesktopControl(clock: configuration.clock)
        self.snapshot.joysticks = Array(repeating: JoystickData(), count: AIVirtualInputState.slotCount)
        self.snapshot.joystickDescriptors = (0..<AIVirtualInputState.slotCount).map {
            JoystickSlot.emptyDescriptor(index: $0)
        }
    }

    deinit {
        lock.lock()
        let activeServer = server
        let activeAudit = auditLogInstance
        server = nil
        auditLogInstance = nil
        lock.unlock()
        activeServer?.interrupt()
        activeAudit?.close()
    }

    // MARK: - 轻量只读查询（供 DSModel / ShortcutManager 即时读取）

    var isEngaged: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ai.engaged
    }

    var hasActiveControlOrDisable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ai.engaged || disablesInFlight > 0
    }

    var isOwnerActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ai.owner != nil
    }

    var currentLevel: AIPermissionLevel {
        lock.lock()
        defer { lock.unlock() }
        return ai.level
    }

    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return server?.listening == true
    }

    var isAwaitingMainActorDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return awaitingMainActorDisabled
    }

    var currentSnapshotEnabledAndMode: (enabled: Bool, mode: NIMode, owner: String?, lastStop: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (snapshot.control.enabled, snapshot.control.mode, ai.owner, pendingAIStopReason)
    }

    struct RelaxationGuardSnapshot {
        var currentlyEnabled: Bool
        var robotEnabled: Bool
        var occupied: Bool
        var configChangeInFlight: Bool
        var disablesInFlight: Int
        var practiceActive: Bool
        var timeoutActive: Bool
        var physical: Bool
        var engaged: Bool
        var active: Bool
        var hasOwner: Bool
        var pendingApprovals: Bool
        var globalEstopReady: Bool
        var monitored: Bool
        var watchdogHealthy: Bool
        var estopEngaged: Bool
        var remoteEstopReported: Bool
        var commConnected: Bool
        var paused: Bool
        var blocked: String?
        var pendingClientEvents: Int
        var pendingSafetyStopEvents: Int
    }

    /// 只读诊断快照（#469）：在同一把锁内读取 checkRelaxation 实际看到的上下文与占用计数，
    /// 不调用 pollAILocked、不补发失能帧、不改变任何控制或策略状态。
    func relaxationGuardSnapshot() -> RelaxationGuardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let context = aiContextLocked()
        return RelaxationGuardSnapshot(
            currentlyEnabled: context.safety.currentlyEnabled,
            robotEnabled: context.robotEnabled,
            occupied: context.occupied,
            configChangeInFlight: configChangeInFlight,
            disablesInFlight: disablesInFlight,
            practiceActive: practiceActive,
            timeoutActive: timeoutActive,
            physical: ai.physical,
            engaged: ai.engaged,
            active: ai.active,
            hasOwner: ai.owner != nil,
            pendingApprovals: ai.pending,
            globalEstopReady: context.safety.globalEstopReady,
            monitored: context.monitored,
            watchdogHealthy: context.safety.watchdogHealthy,
            estopEngaged: context.safety.estopEngaged,
            remoteEstopReported: context.safety.remoteEstopReported,
            commConnected: context.safety.commConnected,
            paused: ai.paused,
            blocked: context.blocked,
            pendingClientEvents: pendingClientEvents,
            pendingSafetyStopEvents: pendingSafetyStopEvents
        )
    }

    // MARK: - 控制环接口（DSClient.snapshotProvider / desktopFrameSent / eventHandler）

    /// 控制环每 20ms 读取的最终控制快照。只在副本中叠加 AI 虚拟输入，绝不污染实体手柄缓存。
    func currentControlSnapshot() -> DSClient.Snapshot {
        withAIControl(recheck: false) {
            var result = snapshot
            if ai.owner != nil && result.control.enabled {
                result.desktopVirtual = true
                result.desktopInputIDs = ai.awaitingFrame
                result.joysticks = ai.virtualInput.slots.map { stick in
                    JoystickData(
                        axes: stick.axes.map(Float.init),
                        buttonCount: 64 - stick.buttons.leadingZeroBitCount,
                        buttons: stick.buttons,
                        povs: stick.povs.map { Int16(clamping: $0) }
                    )
                }
            }
            return result
        }
    }

    /// 供现有 UI 测试断言最近一次发布的快照（只读、不触发额外停机副作用）。
    func latestPublishedSnapshot() -> DSClient.Snapshot {
        currentControlSnapshot()
    }

    /// NI UDP 真实发送成功后回调（控制环线程）：回填 `inputHistory[].sent` 为实际线上编解码后的值。
    func recordTransmittedFrame(_ identifiers: [Int: Int64], joysticks: [JoystickData]) {
        lock.lock()
        ai.transmitted(identifiers, joysticks: joysticks)
        lock.unlock()
        scheduleStateChange()
    }

    /// 控制环事件同步安全落点：先在锁内更新安全位并触发当帧失能，再由 `DSModel` 在 MainActor 更新 UI。
    @discardableResult
    func handleClientEventSynchronously(_ event: DSClient.Event, expectMainActorAck: Bool = false) -> ClientEventAck {
        var shouldNotify = false
        lock.lock()
        nextClientEventSequence &+= 1
        let ack = ClientEventAck(
            tracksClientMirror: expectMainActorAck && Self.updatesClientMirror(event),
            tracksSafetyStop: expectMainActorAck && Self.isSafetyStopClientEvent(event),
            sequence: nextClientEventSequence
        )
        if ack.tracksSafetyStop, let context = Self.loopEndContext(for: event) {
            unacknowledgedLoopEndContexts[ack.sequence] = context
            if unacknowledgedLoopEndContexts.count > 256, let oldest = unacknowledgedLoopEndContexts.keys.min() {
                unacknowledgedLoopEndContexts.removeValue(forKey: oldest)
            }
        }
        if ack.tracksClientMirror { pendingClientEvents += 1 }
        if ack.tracksSafetyStop { pendingSafetyStopEvents += 1 }
        switch event {
        case .commState(let state):
            let wasConnected = commConnected
            switch state {
            case .idle, .searching:
                commConnected = false
                peerHost = nil
            case .connected(let host):
                commConnected = true
                peerHost = host
            }
            if wasConnected && !commConnected {
                if ai.engaged || snapshot.control.enabled {
                    stopForSafetyLocked(reason: "link lost")
                    shouldNotify = true
                } else if ai.level != .off {
                    shouldNotify = true
                }
            } else if ai.level != .off {
                shouldNotify = true
            }
        case .response(let packet):
            let prevCode = robotCode
            let prevEnabled = robotEnabled
            let prevRemote = remoteEstopReported
            robotCode = packet.trace.hasRobotCode
            robotEnabled = packet.status.enabled
            remoteEstopReported = packet.status.estop
            if packet.status.estop && (!prevRemote || snapshot.control.enabled || ai.engaged) {
                stopForSafetyLocked(reason: "remote E-Stop")
                shouldNotify = true
            } else if ai.level != .off && (prevCode != robotCode || prevEnabled != robotEnabled || prevRemote != remoteEstopReported) {
                shouldNotify = true
            }
        case .watchdogTripped:
            watchdogHealthy = false
            if snapshot.control.enabled || ai.engaged {
                stopForSafetyLocked(reason: "watchdog")
                shouldNotify = true
            } else if ai.level != .off {
                shouldNotify = true
            }
        case .watchdogRecovered:
            watchdogHealthy = true
            if ai.level != .off { shouldNotify = true }
        case .autoDisabled(let reason):
            if snapshot.control.enabled || ai.engaged {
                stopForSafetyLocked(reason: "auto-disabled: \(reason)")
                shouldNotify = true
            }
        case .tcpEvent, .opModes, .stats, .log:
            break
        }
        if pollAILocked() { shouldNotify = true }
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        if shouldNotify { scheduleStateChange() }
        return ack
    }

    /// MainActor 完成对应 `DSModel.handle(event)` 后确认，释放对控制环安全位的保护计数。
    func acknowledgeClientEventFromMainActor(_ ack: ClientEventAck) {
        lock.lock()
        if ack.tracksClientMirror && pendingClientEvents > 0 { pendingClientEvents -= 1 }
        if ack.tracksSafetyStop && pendingSafetyStopEvents > 0 { pendingSafetyStopEvents -= 1 }
        unacknowledgedLoopEndContexts.removeValue(forKey: ack.sequence)
        lock.unlock()
    }

    /// 最早一个尚未被 MainActor 消费、且对应明确会话结束原因的循环安全事件上下文。
    func oldestUnacknowledgedLoopEndContext() -> (reason: SessionEndReason, detail: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let key = unacknowledgedLoopEndContexts.keys.min() else { return nil }
        return unacknowledgedLoopEndContexts[key]
    }

    /// 与 DSModel 各事件处理器写入的 sessionEndContext 保持一致；.commState(.searching) 本身不直接结束
    /// 非 AI 会话，其后紧跟的 .autoDisabled 自带精确原因。
    private static func loopEndContext(for event: DSClient.Event) -> (reason: SessionEndReason, detail: String)? {
        switch event {
        case .watchdogTripped:
            return (.watchdog, "UI 冻结 >200ms")
        case .autoDisabled(let reason):
            return (.autoDisable, reason)
        case .response(let packet) where packet.status.estop:
            return (.estop, "robot status")
        default:
            return nil
        }
    }

    private static func updatesClientMirror(_ event: DSClient.Event) -> Bool {
        switch event {
        case .commState, .response, .watchdogTripped, .watchdogRecovered, .autoDisabled:
            return true
        case .tcpEvent, .opModes, .stats, .log:
            return false
        }
    }

    private static func isSafetyStopClientEvent(_ event: DSClient.Event) -> Bool {
        switch event {
        case .commState(let state):
            if case .connected = state { return false }
            return true
        case .response(let packet):
            return packet.status.estop
        case .watchdogTripped, .autoDisabled:
            return true
        case .watchdogRecovered, .tcpEvent, .opModes, .stats, .log:
            return false
        }
    }

    // MARK: - MainActor 同步入口（由 DSModel 调用）

    /// 更新静态上下文镜像（供属性 didSet 及干测试直接赋值后保持一致，不覆盖 AI 活跃控制态或未确认的控制环事件）。
    func updateContextFromMainActor(_ mirror: MirrorState) {
        var shouldNotify = false
        lock.lock()
        let wasOwnedByAI = (ai.owner != nil)
        let trustClientMirror = (pendingClientEvents == 0 && disablesInFlight == 0)
        if trustClientMirror {
            commConnected = mirror.commConnected
            peerHost = mirror.peerHost
            watchdogHealthy = mirror.watchdogHealthy
            remoteEstopReported = mirror.remoteEstopReported
            robotCode = mirror.robotCode
            robotEnabled = mirror.robotEnabled
        }
        configuredHost = mirror.configuredHost
        estopEngaged = mirror.estopEngaged
        globalStopReady = mirror.globalStopReady
        monitored = mirror.monitored
        practiceActive = mirror.practiceActive
        timeoutActive = mirror.timeoutActive
        snapshot.control.estop = mirror.estopEngaged
        if !wasOwnedByAI && ai.owner == nil {
            if !mirror.enabled {
                awaitingMainActorDisabled = false
                pendingAIStopReason = nil
            }
            let staleMirrorEnabled = awaitingMainActorDisabled && mirror.enabled
            if let pendingMode = pendingAIModeSync {
                if mirror.mode == pendingMode {
                    pendingAIModeSync = nil
                }
            } else {
                snapshot.control.mode = mirror.mode
            }
            let modeMatchesMirror = snapshot.control.mode == mirror.mode
                && (pendingAIModeSync == nil || pendingAIModeSync == mirror.mode)
            let desiredEnabled = !awaitingMainActorDisabled && mirror.enabled && modeMatchesMirror && watchdogHealthy
                && commConnected && !estopEngaged && !remoteEstopReported
            if pendingSafetyStopEvents == 0 && disablesInFlight == 0 && !configChangeInFlight {
                snapshot.control.enabled = desiredEnabled
            } else if !desiredEnabled {
                snapshot.control.enabled = false
            }
            if staleMirrorEnabled {
                shouldNotify = true
            }
        } else if !mirror.globalStopReady && ai.engaged {
            stopForSafetyLocked(reason: "global stop lost")
            shouldNotify = true
        }
        if pollAILocked() { shouldNotify = true }
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        if shouldNotify { scheduleStateChange() }
    }

    /// 配置变更锁（包住 `client.updateConfig`）：配置变更期间阻止放权与使能，若 AI 活跃则先同步停机。
    func beginConfigChange(configuredHost host: String?) {
        lock.lock()
        configChangeInFlight = true
        configuredHost = host
        if ai.engaged {
            stopForSafetyLocked(reason: "config_changed")
        }
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
    }

    func endConfigChange(configuredHost host: String?) {
        lock.lock()
        configuredHost = host
        configChangeInFlight = false
        lock.unlock()
    }

    /// 人工（或 Practice 序列器）在 MainActor 显式切模式：立即覆盖任何尚未被主线程消费的 AI `mode.set`（#307）。
    /// 若快照模式确实发生变化，在同一把 `lock` 内原子清零 `snapshot.control.enabled = false` 再写入新模式，
    /// 保证控制环永远不会读取到继承旧模式使能位的新模式（#316）；同模式调用保持幂等、不中断当前使能。
    /// 返回 true 表示本次操作改变了宿主快照模式或清除了不同值的待同步 AI 模式。
    @discardableResult
    func setModeFromMainActor(_ mode: NIMode) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard ai.owner == nil else { return false }
        let modeChanged = snapshot.control.mode != mode
        let replacedPending = pendingAIModeSync != nil && pendingAIModeSync != mode
        pendingAIModeSync = nil
        if modeChanged {
            snapshot.control.enabled = false
            snapshot.control.mode = mode
        }
        return replacedPending || modeChanged
    }

    /// 操作员使能的最终提交点。显示模式、待同步 AI 模式、控制占用与安全事件必须在同一把锁内复核，
    /// 防止操作员依据旧界面点击时在另一个模式使能；拒绝时不等待 MainActor 或控制环队列。
    func commitOperatorEnableFromMainActor(expectedMode: NIMode) -> OperatorEnableCommitResult {
        lock.lock()
        defer { lock.unlock() }
        guard !ai.engaged && disablesInFlight == 0 && !configChangeInFlight && !timeoutActive else {
            return .controlOccupied
        }
        guard pendingSafetyStopEvents == 0 && commConnected && watchdogHealthy
                && !estopEngaged && !remoteEstopReported else {
            snapshot.control.enabled = false
            return .safetyStopped
        }
        let pendingModeMismatch = pendingAIModeSync != nil && pendingAIModeSync != expectedMode
        guard snapshot.control.mode == expectedMode && !pendingModeMismatch else {
            snapshot.control.enabled = false
            return .modeMismatch
        }
        awaitingMainActorDisabled = false
        pendingAIStopReason = nil
        snapshot.control.enabled = true
        return .committed
    }

    /// 50Hz 主线程控制快照发布：同步实体手柄、执行实体手柄优先仲裁，并在 AI 拥有控制时保持单源一致。
    func syncMainActorTick(
        mirror: MirrorState,
        alliance: AllianceStation,
        physicalJoysticks: [JoystickData],
        descriptors: [NICodec.JoystickDescriptor],
        matchTime: Float?,
        gameData: String?,
        matchInfo: DSClient.MatchInfo?
    ) -> MainActorSyncResult {
        var stopReason: String?
        lock.lock()
        let wasOwnedByAI = (ai.owner != nil)
        let trustClientMirror = (pendingClientEvents == 0 && disablesInFlight == 0)
        if trustClientMirror {
            commConnected = mirror.commConnected
            peerHost = mirror.peerHost
            watchdogHealthy = mirror.watchdogHealthy
            remoteEstopReported = mirror.remoteEstopReported
            robotCode = mirror.robotCode
            robotEnabled = mirror.robotEnabled
        }
        configuredHost = mirror.configuredHost
        estopEngaged = mirror.estopEngaged
        globalStopReady = mirror.globalStopReady
        monitored = mirror.monitored
        practiceActive = mirror.practiceActive
        timeoutActive = mirror.timeoutActive

        snapshot.alliance = alliance
        snapshot.joysticks = physicalJoysticks
        snapshot.joystickDescriptors = descriptors
        snapshot.matchTime = matchTime
        snapshot.gameData = gameData
        snapshot.matchInfo = matchInfo
        snapshot.control.estop = mirror.estopEngaged

        // 实体手柄优先仲裁：任意轴/按键/POV 活动立刻中止 AI 并归零虚拟输入
        if ai.observePhysical(physicalJoysticks) {
            stopForSafetyLocked(reason: "physical input")
            stopReason = "physical input"
        }

        if !wasOwnedByAI && ai.owner == nil && stopReason == nil {
            if !mirror.enabled {
                awaitingMainActorDisabled = false
                pendingAIStopReason = nil
            }
            let staleMirrorEnabled = awaitingMainActorDisabled && mirror.enabled
            if let pendingMode = pendingAIModeSync {
                if mirror.mode == pendingMode {
                    pendingAIModeSync = nil
                }
            } else {
                snapshot.control.mode = mirror.mode
            }
            let modeMatchesMirror = snapshot.control.mode == mirror.mode
                && (pendingAIModeSync == nil || pendingAIModeSync == mirror.mode)
            let desiredEnabled = !awaitingMainActorDisabled && mirror.enabled && modeMatchesMirror && watchdogHealthy
                && commConnected && !estopEngaged && !remoteEstopReported
            if pendingSafetyStopEvents == 0 && disablesInFlight == 0 && !configChangeInFlight {
                snapshot.control.enabled = desiredEnabled
            } else if !desiredEnabled {
                snapshot.control.enabled = false
            }
            if staleMirrorEnabled {
                stopReason = pendingAIStopReason
            }
        }

        if let reason = pollAIWithReasonLocked() {
            stopReason = stopReason ?? reason
        }

        let result = MainActorSyncResult(
            enabled: snapshot.control.enabled,
            mode: snapshot.control.mode,
            stopReason: stopReason
        )
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        return result
    }

    /// 同步停机入口（操作员失能、急停、A-Stop、全局急停监听失效、远端急停等）。
    /// 返回 true 表示本次确有 AI 活跃状态被终止。
    @discardableResult
    func stopFromMainActor(reason: String, estop: Bool, pauseAI: Bool = true, flushNow: Bool = false) -> Bool {
        lock.lock()
        let wasEngaged = ai.engaged
        if snapshot.control.enabled || ai.owner != nil {
            awaitingMainActorDisabled = true
            pendingAIStopReason = wasEngaged ? reason : nil
        }
        estopEngaged = estop
        snapshot.control.estop = estop
        snapshot.control.enabled = false
        if ai.level != .off {
            if wasEngaged { recordAILocked("desktop.stop", ["reason": .string(reason)]) }
            ai.invalidateControl(reason, pause: pauseAI)
        }
        if flushNow || wasEngaged {
            pendingDisable = pendingDisable ?? reason
        }
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        if wasEngaged { scheduleStateChange() }
        return wasEngaged
    }

    /// 急停复位只清本地锁存位，绝不使能、绝不恢复 AI。
    func resetEstopFromMainActor() {
        lock.lock()
        estopEngaged = false
        snapshot.control.estop = false
        lock.unlock()
        scheduleStateChange()
    }

    /// 生命周期边界（退出 / 关窗切断监听并回 Off；睡眠 / 锁屏 / 切用户 / 熄屏停机并暂停 AI）。
    /// 统一保证在所有活跃态（含手动/Practice/AI）下至多补发一次同步失能帧。
    func lifecycleBoundary(reason: String, cutOff: Bool, forceDisableFlush: Bool) {
        lock.lock()
        let wasEngaged = ai.engaged
        let wasEnabled = snapshot.control.enabled
        if wasEnabled || wasEngaged {
            awaitingMainActorDisabled = true
            pendingAIStopReason = wasEngaged ? reason : nil
        }
        snapshot.joysticks = Array(repeating: JoystickData(), count: AIVirtualInputState.slotCount)
        snapshot.joystickDescriptors = (0..<AIVirtualInputState.slotCount).map {
            JoystickSlot.emptyDescriptor(index: $0)
        }
        snapshot.matchTime = nil
        snapshot.control.enabled = false
        pendingAIModeSync = nil
        if ai.level != .off {
            if wasEngaged { recordAILocked("desktop.stop", ["reason": .string(reason)]) }
            ai.invalidateControl(reason, pause: !cutOff)
        }
        let closing: AIDesktopServer? = cutOff ? closeServerLocked() : nil
        let logToRelease: AIAuditLog? = cutOff ? auditLogInstance : nil
        if forceDisableFlush || wasEngaged || wasEnabled {
            pendingDisable = pendingDisable ?? reason
        }
        let disable = takeDisableLocked()
        lock.unlock()
        flushDisable(disable)
        closing?.interrupt()
        if cutOff {
            auditEventQueue.sync {}
            releaseAuditLog(logToRelease)
        }
        scheduleStateChange()
    }

    // MARK: - 人工管理操作（仅供桌面「AI 控制与权限」界面，不暴露给 IPC）

    func currentUISnapshot() -> AIControlSnapshot {
        let json = withAIControl {
            ai.snapshot(aiContextLocked(), listening: server?.listening == true)
        }
        return AIControlSnapshot.decode(json)
    }

    func updatePolicy(_ proposed: AIPolicy) throws -> AIControlSnapshot {
        var closing: AIDesktopServer?
        let (json, log, activeServer) = try withAIControl { () -> (AIJSON, AIAuditLog?, AIDesktopServer?) in
            if try ai.update(proposed, context: aiContextLocked()) {
                stopForSafetyLocked(reason: "policy_tightened", pauseAI: false)
            }
            if proposed.level == .off {
                closing = closeServerLocked()
            }
            return (ai.snapshot(aiContextLocked(), listening: server?.listening == true), auditLogInstance, server)
        }
        closing?.interrupt()
        if proposed.level == .off {
            auditEventQueue.sync {}
        }
        defer {
            if proposed.level == .off {
                auditReleaseHookForTest?()
                releaseAuditLog(log)
            }
        }
        try appendDesktopAudit(log: log, server: activeServer, action: "desktop.policy_update", parameters: proposed.json)
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    func startListening() throws -> AIControlSnapshot {
        let startEpoch = try withAIControl { () -> UInt64 in
            guard ai.level != .off, server == nil, !starting else { throw AIDesktopServer.unavailable }
            starting = true
            return epoch
        }
        auditListenStartHookForTest?()
        var openedAudit: AIAuditLog?
        var accepted = false
        defer {
            // 先复位 starting 再判释放，避免失败收尾把本次调用误判为仍在启动而跳过关闭（#516）
            withAIControl { starting = false }
            if !accepted, let openedAudit, !openedAudit.isReadOnly {
                releaseAuditLog(openedAudit)
            }
        }

        let audit = try openAuditLog(create: true)
        openedAudit = audit
        let created = try AIDesktopServer(configuration: configuration, control: ai, audit: audit, delegate: self)
        try created.start()

        let (isAccepted, json, log) = withAIControl { () -> (Bool, AIJSON, AIAuditLog?) in
            guard startEpoch == epoch, ai.level != .off else {
                return (false, ai.snapshot(aiContextLocked(), listening: server?.listening == true), auditLogInstance)
            }
            server = created
            return (true, ai.snapshot(aiContextLocked(), listening: created.listening), auditLogInstance)
        }
        if !isAccepted {
            created.interrupt()
            throw AIDesktopServer.unavailable
        }
        accepted = true
        try appendDesktopAudit(log: log, server: created, action: "desktop.listen", parameters: json["policy"])
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    func pauseAI() throws -> AIControlSnapshot {
        let (json, log, activeServer) = withAIControl { () -> (AIJSON, AIAuditLog?, AIDesktopServer?) in
            stopForSafetyLocked(reason: "pause", pauseAI: true)
            return (ai.snapshot(aiContextLocked(), listening: server?.listening == true), auditLogInstance, server)
        }
        try appendDesktopAudit(log: log, server: activeServer, action: "desktop.pause", parameters: [:])
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    func resumeAI() throws -> AIControlSnapshot {
        let (json, log, activeServer) = try withAIControl { () -> (AIJSON, AIAuditLog?, AIDesktopServer?) in
            try ai.resume(aiContextLocked())
            return (ai.snapshot(aiContextLocked(), listening: server?.listening == true), auditLogInstance, server)
        }
        try appendDesktopAudit(log: log, server: activeServer, action: "desktop.resume", parameters: [:])
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    func cutOffAI() throws -> AIControlSnapshot {
        var closing: AIDesktopServer?
        let (json, log, activeServer) = withAIControl { () -> (AIJSON, AIAuditLog?, AIDesktopServer?) in
            stopForSafetyLocked(reason: "cutoff", pauseAI: false)
            closing = closeServerLocked()
            return (ai.snapshot(aiContextLocked(), listening: false), auditLogInstance, server)
        }
        closing?.interrupt()
        auditEventQueue.sync {}
        defer {
            auditReleaseHookForTest?()
            releaseAuditLog(log)
        }
        try appendDesktopAudit(log: log, server: activeServer, action: "desktop.cutoff", parameters: [:])
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    func decideApproval(id: String, approve: Bool) throws -> AIControlSnapshot {
        let args: AIJSON = ["requestId": .string(id), "approve": .bool(approve)]
        // 与 CoreBridge/ADR-0025 一致：批准前先落盘审批意图，审计失败即切断监听器、绝不签发短令牌。
        if approve, let activeServer = withAIControl({ server }),
           !activeServer.audit.append(session: "-", action: "desktop.approval_intent", parameters: args, decision: .event) {
            aiFailed(activeServer)
            throw AIDesktopServer.unavailable
        }
        let (json, log, activeServer) = try withAIControl { () -> (AIJSON, AIAuditLog?, AIDesktopServer?) in
            try ai.decide(id: id, approve: approve, context: aiContextLocked())
            return (ai.snapshot(aiContextLocked(), listening: server?.listening == true), auditLogInstance, server)
        }
        try appendDesktopAudit(log: log, server: activeServer, action: "desktop.decide", parameters: args)
        scheduleStateChange()
        return AIControlSnapshot.decode(json)
    }

    // MARK: - 审计分页与 JSONL 导出

    func loadAuditPage(before: Int64?, limit: Int) -> AIAuditPageResult {
        do {
            let log = try openAuditLog(create: false)
            let json = try log.desktopPage(before: before, limit: limit, export: false)
            return AIAuditPageResult.decodePage(json)
        } catch AIAuditLog.Failure.notDirectory {
            return AIAuditPageResult(records: [], nextBefore: nil, hasAuditLog: false, errorMessage: nil)
        } catch let denial as AIDenial {
            return AIAuditPageResult(records: [], nextBefore: nil, hasAuditLog: false,
                                     errorMessage: AIControlStrings.denialText(denial))
        } catch {
            return AIAuditPageResult(records: [], nextBefore: nil, hasAuditLog: false,
                                     errorMessage: tr("读取审计日志失败：%@", error.localizedDescription))
        }
    }

    func exportAuditPageJSONL(before: Int64?, limit: Int) throws -> (jsonl: String, nextBefore: Int64?) {
        let log = try openAuditLog(create: false)
        let json = try log.desktopPage(before: before, limit: limit, export: true)
        return (json["jsonl"].stringValue ?? "", json["nextBefore"].intValue)
    }

    // MARK: - CLI 安装 / 卸载 / 健康检查

    func runCLIAction(_ action: AICLIPath.Action) throws -> AICLIHealthReport {
        // 先独立采样本机 IPC 监听、凭据一致性与连接数（ADR-0025 §6 / #276：与 PATH 检查相互独立）
        let current = withAIControl { server }
        let tokenValid = current?.tokenReady == true
        let ipcStatus: (listening: Bool, tokenReady: Bool, sessions: Int) = withAIControl {
            let listening = current === server && current?.listening == true
            return (listening, listening && tokenValid, ai.sessionCount)
        }
        do {
            let reportJSON = try configuration.cliReport(action)
            return AICLIHealthReport.decode(
                reportJSON,
                listening: ipcStatus.listening,
                tokenReady: ipcStatus.tokenReady,
                authenticatedSessions: ipcStatus.sessions
            )
        } catch let denial as AIDenial where action == .health {
            // 只读健康检查降级保留独立 IPC 诊断字段，不整包丢弃监听与凭据状态；install / uninstall 保持严格抛错。
            return AICLIHealthReport(
                binaryAvailable: nil,
                installed: false,
                onPath: false,
                shadowed: false,
                healthy: false,
                listening: ipcStatus.listening,
                tokenReady: ipcStatus.tokenReady,
                authenticatedSessions: ipcStatus.sessions,
                pathIssueReason: denial.reason
            )
        }
    }

    // MARK: - AIDesktopDelegate（仅由 AIDesktopServer 反向调用，无策略/批准/复位旁路）

    func aiAttach(_ server: AIDesktopServer, session: String, client: String) -> Bool {
        let attached = withAIControl {
            self.server === server && ai.attach(session, client: client)
        }
        if attached { scheduleStateChange() }
        return attached
    }

    func aiDetach(_ server: AIDesktopServer, session: String) {
        withAIControl {
            if self.server === server && ai.detach(session) {
                stopForSafetyLocked(reason: "session_closed", fromAI: true)
            }
        }
        scheduleStateChange()
    }

    func aiFailed(_ server: AIDesktopServer) {
        let (closing, failedLog) = withAIControl { () -> (AIDesktopServer?, AIAuditLog?) in
            guard self.server === server else { return (nil, nil) }
            stopForSafetyLocked(reason: "audit_failed")
            let log = (auditLogInstance === server.audit) ? auditLogInstance : nil
            return (closeServerLocked(), log)
        }
        closing?.interrupt()
        releaseAuditLog(failedLog)
        scheduleStateChange()
    }

    func aiStatus(_ server: AIDesktopServer) -> AIJSON {
        withAIControl {
            self.server === server ? ai.status(aiContextLocked()) : .null
        }
    }

    func aiRequest(_ server: AIDesktopServer, session: String, method: String, params: AIJSON,
                   waiting: String?) throws -> AIDesktopReply {
        var belongsToActiveServer = false
        defer {
            if belongsToActiveServer { scheduleStateChange() }
        }
        return try withAIControl { () -> AIDesktopReply in
            guard self.server === server else { throw AIDesktopServer.unavailable }
            belongsToActiveServer = true
            let effect = try ai.authorize(method, params: params, session: session, waiting: waiting,
                                          context: aiContextLocked())
            return applyEffectLocked(effect)
        }
    }

    func aiCanWrite(_ server: AIDesktopServer, write: AIDesktopWrite) -> Bool {
        withAIControl(recheck: false) {
            self.server === server && ai.valid(write) && aiContextLocked().blocked == nil
        }
    }

    func aiWritten(_ server: AIDesktopServer, write: AIDesktopWrite, sent: Bool, previous: AIJSON) {
        withAIControl {
            if self.server === server {
                ai.finish(write, sent: sent, previous: previous)
            }
        }
        scheduleStateChange()
    }

    // MARK: - 内部裁决与锁辅助（全部以 Locked 标注持锁契约）

    private func aiContextLocked() -> AIDesktopContext {
        // AI 永不接受 AUTO_SIM / 探针豁免：globalEstopReady 必须来自真实全局停机监听就绪。
        let gate = SafetyGate.State(
            commConnected: commConnected && !configChangeInFlight,
            watchdogHealthy: watchdogHealthy,
            estopEngaged: estopEngaged,
            currentlyEnabled: snapshot.control.enabled,
            globalEstopReady: globalStopReady,
            remoteEstopReported: commConnected && remoteEstopReported
        )
        return AIDesktopContext(
            safety: gate,
            configuredHost: configuredHost,
            peer: commConnected ? peerHost : nil,
            occupied: configChangeInFlight || disablesInFlight > 0 || practiceActive || timeoutActive,
            monitored: monitored,
            robotCode: commConnected && robotCode,
            robotEnabled: commConnected && robotEnabled,
            mode: snapshot.control.mode
        )
    }

    @discardableResult
    private func pollAILocked() -> Bool {
        pollAIWithReasonLocked() != nil
    }

    private func pollAIWithReasonLocked() -> String? {
        guard ai.level != .off else { return nil }
        guard let reason = ai.stopReason(aiContextLocked(), record: { [weak self] eventJSON in
            self?.recordAILocked("lease.event", eventJSON)
        }) else { return nil }
        stopForSafetyLocked(reason: reason)
        return reason
    }

    private func stopForSafetyLocked(reason: String, pauseAI: Bool = true, fromAI: Bool = false) {
        let wasAIEngaged = ai.engaged || fromAI
        if snapshot.control.enabled || ai.owner != nil || fromAI {
            awaitingMainActorDisabled = true
            pendingAIStopReason = wasAIEngaged ? reason : nil
        }
        if ai.level != .off {
            if ai.engaged { recordAILocked("desktop.stop", ["reason": .string(reason)]) }
            ai.invalidateControl(reason, pause: pauseAI)
        }
        snapshot.control.enabled = false
        pendingDisable = pendingDisable ?? reason
    }

    private func closeServerLocked() -> AIDesktopServer? {
        epoch &+= 1
        ai.cutOff()
        pendingAIModeSync = nil
        let old = server
        server = nil
        return old
    }

    private func applyEffectLocked(_ effect: AIDesktopEffect) -> AIDesktopReply {
        switch effect {
        case .wait(let id):
            return .wait(id)
        case .write(let write):
            return .write(write)
        case .mode(let mode):
            if snapshot.control.mode != mode {
                if snapshot.control.enabled {
                    awaitingMainActorDisabled = true
                }
                snapshot.control.enabled = false
            }
            snapshot.control.mode = mode
            pendingAIModeSync = mode
        case .enable(let mode):
            if snapshot.joysticks.isEmpty {
                snapshot.joysticks = Array(repeating: JoystickData(), count: AIVirtualInputState.slotCount)
                snapshot.joystickDescriptors = (0..<AIVirtualInputState.slotCount).map {
                    JoystickSlot.emptyDescriptor(index: $0)
                }
            }
            snapshot.control.mode = mode
            // 与人工入口共享同一最终安全门（无探针豁免）
            guard ai.owner != nil, aiContextLocked().blocked == nil else {
                stopForSafetyLocked(reason: "ai_enable_refused")
                return .result(["status": ai.status(aiContextLocked())])
            }
            snapshot.control.enabled = true
            awaitingMainActorDisabled = true
            pendingAIStopReason = nil
            pendingAIModeSync = mode
        case .disable(let result):
            if ai.engaged {
                stopForSafetyLocked(reason: result["lastEnd"]["reason"].stringValue ?? "ai_disable", pauseAI: false, fromAI: true)
            }
            return .result(result)
        case .updated:
            break
        }
        _ = pollAILocked()
        return .result(["status": ai.status(aiContextLocked())])
    }

    private func withAIControl<T>(recheck: Bool = true, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        _ = pollAILocked()
        defer {
            if recheck { _ = pollAILocked() }
            let disable = takeDisableLocked()
            lock.unlock()
            if disable != nil { flushDisable(disable) }
        }
        return try body()
    }

    private func takeDisableLocked() -> String? {
        guard let reason = pendingDisable else { return nil }
        disablesInFlight += 1
        pendingDisable = nil
        return reason
    }

    private func flushDisable(_ reason: String?) {
        guard reason != nil else { return }
        disableFlusher?()
        lock.lock()
        disablesInFlight -= 1
        lock.unlock()
    }

    private func openAuditLog(create: Bool) throws -> AIAuditLog {
        auditOpenLock.lock()
        defer { auditOpenLock.unlock() }
        if let existing = withAIControl({ auditLogInstance }), !(create && existing.isReadOnly) { return existing }
        let opened = try configuration.audit(create: create)
        withAIControl { auditLogInstance = opened }
        return opened
    }

    /// 显式关闭并解除本宿主持有的审计日志写所有权。
    /// 即使旧 `AIDesktopServer` 的 `acceptLoop`/`serve` 线程仍在收尾，调用 `log.close()` 后
    /// 操作系统排他文件锁也会同步释放，避免同目录重开监听或后继宿主偶发落入只读失败（#431）。
    /// 仅当无活跃监听且未在启动（server == nil && !starting）时才关闭，避免旧 cutoff/off 尾段误关新监听复用句柄（#516）。
    private func releaseAuditLog(_ log: AIAuditLog?) {
        guard let log else { return }
        auditOpenLock.lock()
        let shouldClose = withAIControl { () -> Bool in
            if auditLogInstance === log && server == nil && !starting {
                auditLogInstance = nil
                return true
            }
            return false
        }
        if shouldClose {
            log.close()
        }
        auditOpenLock.unlock()
    }

    private func appendDesktopAudit(log: AIAuditLog?, server activeServer: AIDesktopServer?,
                                    action: String, parameters: AIJSON) throws {
        guard let log else { return }
        guard log.append(session: "-", action: action, parameters: parameters, decision: .event) else {
            if let activeServer { aiFailed(activeServer) }
            throw AIDesktopServer.unavailable
        }
    }

    /// 控制环与锁内事件异步写审计，不阻塞控制环；写入失败立即切断对应监听实例。
    private func recordAILocked(_ action: String, _ parameters: AIJSON) {
        guard let activeServer = server else { return }
        auditEventQueue.async { [weak self] in
            if !activeServer.audit.append(session: "-", action: action, parameters: parameters, decision: .event) {
                self?.aiFailed(activeServer)
            }
        }
    }

    private func scheduleStateChange() {
        lock.lock()
        guard !pendingNotify else { lock.unlock(); return }
        pendingNotify = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingNotify = false
            self.lock.unlock()
            self.onStateChange?()
        }
    }
}
