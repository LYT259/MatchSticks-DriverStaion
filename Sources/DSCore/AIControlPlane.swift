import Foundation

// MARK: - 控制面（AI CLI Phase 2，ADR-0023）
//
// 一个宿主里「让回环仿真机器人动起来」的唯一通道。IPC 宿主把控制类方法交给这里，这里按固定的次序办事：
// 核验目标 → 判策略 → 租约 → 上层使能位 → 控制环快照。
//
// 失能只有一个入口 endControl，次序与桌面端（SnapshotBox.publishStop → DSClient.sendDisableNow）一致：
//   1. 先落上层使能位：之后控制环每一拍取到的快照都是失能；
//   2. 虚拟输入全部归零；
//   3. 撤销租约（租约守卫记账并留事件）；
//   4. 已连接时同步补发 3 帧失能。
// 调用它的代码跑在控制面自己的串行队列上：不持状态锁（sendDisableNow 要回调 snapshotProvider，那里要拿锁），
// 也不在控制环队列上（sendDisableNow 要 sync 进控制环，在控制环队列上调用会自己等自己）。
//
// 控制环每一拍取快照时都重新算「此刻能不能使能」：上层使能位、租约还活着且就是这一份、机器人没报急停、
// 链路还在，缺一样就是失能。所以即使这一层的节拍线程卡住，续约一超时控制环自己就把使能位摘掉。
//
// 目标硬锁：只会拨给字面量回环地址 127.0.0.1。控制环的发送候选只有这一个地址（manualIP 模式，
// 永远不会落到 172.22.11.2），应答也只收这一个主机；策略那一层再按「配置目标 + 解析结果 + 实际对端」核一遍。

/// 判策略的固定次序。宿主的读请求与控制面的控制请求共用同一套，熔断与空闲计时只有一份账。
final class AIPolicyGate: @unchecked Sendable {
    let policy: AIPolicyAuthority
    let leaseGuard: AILeaseGuard?

    init(policy: AIPolicyAuthority, leaseGuard: AILeaseGuard?) {
        self.policy = policy
        self.leaseGuard = leaseGuard
    }

    /// 此刻真正生效的档位：配置档位与守卫生效档位（空闲撤权之后）中较低的那个。
    var effectiveLevel: AIPermissionLevel {
        guard let leaseGuard else { return policy.current.level }
        leaseGuard.pollDue()
        return min(policy.current.level, leaseGuard.effectiveLevel)
    }

    /// 按生效档位的一份策略快照。
    var effectivePolicy: AIPolicy {
        var effective = policy.current
        effective.level = effectiveLevel
        return effective
    }

    /// 熔断冷却期的拒绝；不在冷却期、或者没挂守卫，返回 nil。顺带把守卫的时间推进到此刻。
    func cooldownDenial() -> AIDenial? {
        guard let leaseGuard else { return nil }
        leaseGuard.pollDue()
        guard leaseGuard.summary().breakerCoolingSecondsRemaining != nil else { return nil }
        return AIDenial(code: .rateLimited, reason: "circuit_breaker_cooldown")
    }

    /// 判一次：熔断冷却期内一律 RATE_LIMITED；拒绝交给守卫计一次（熔断器靠它数重试风暴）。
    /// recordsActivity=false 用于后面还有 SafetyGate / 租约步骤的控制请求，成功后由 requestLease 统一记活动。
    func adjudicate(_ action: AIAction, recordsActivity: Bool = true) -> AIDenial? {
        if let denial = cooldownDenial() { return denial }
        if let denial = effectivePolicy.evaluate(action).denial {
            leaseGuard?.noteRejection(denial)
            return denial
        }
        if recordsActivity { leaseGuard?.noteActivity() }
        return nil
    }

    /// 拿不到目标时的判法：只看熔断与档位。请求终究没成，所以放行不记活动。
    func targetlessDenial() -> AIDenial? {
        if let denial = cooldownDenial() { return denial }
        guard let denial = effectivePolicy.evaluate(.read(.status)).denial else { return nil }
        leaseGuard?.noteRejection(denial)
        return denial
    }
}

/// 回环仿真机器人的端点。
public struct AIControlEndpoint: Sendable, Equatable {
    /// 字面量回环地址，目前只认 127.0.0.1
    public let host: String
    /// 机器人侧 UDP 控制端口
    public let controlPort: UInt16
    /// 机器人侧 NT4 端口
    public let ntPort: UInt16
    /// 机器人侧 TCP 慢速通道端口；0 表示没有
    public let tcpPort: UInt16

    public init(host: String, controlPort: UInt16, ntPort: UInt16, tcpPort: UInt16 = 0) {
        self.host = host
        self.controlPort = controlPort
        self.ntPort = ntPort
        self.tcpPort = tcpPort
    }

    public var json: AIJSON {
        ["host": .string(host), "controlPort": .int(Int64(controlPort)), "ntPort": .int(Int64(ntPort)),
         "tcpPort": .int(Int64(tcpPort))]
    }
}

/// 一次使能是怎么结束的。之后的 lease.renew / disable 拿它给出稳定的说法。
public struct AIControlEnding: Sendable, Equatable {
    public let leaseID: Int64?
    public let session: String?
    /// nil 表示持有者自己正常收尾
    public let code: AIErrorCode?
    public let reason: String
    public let at: TimeInterval

    public var json: AIJSON {
        var object: [String: AIJSON] = ["reason": .string(reason), "at": .double(AILeaseGuard.rounded(at))]
        if let leaseID { object["leaseId"] = .int(leaseID) }
        if let code { object["code"] = .string(code.rawValue) }
        return .object(object)
    }
}

/// 已核验目标的盒子。单独一个类型，仲裁器的回调抓它而不抓控制面。
private final class AIControlTargetBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = AIPolicyTarget(host: "")

    var current: AIPolicyTarget {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ value: AIPolicyTarget) {
        lock.lock()
        stored = value
        lock.unlock()
    }
}

/// 一次虚拟输入请求：命令行与 run-step 共用同一套校验。
public struct AIControlInput: Equatable, Sendable {
    /// 认识的键，与 IPC 方法表里 input.set 的参数、run.step 的 input 是同一份。
    private static let allowedKeys: Set<String> = ["slot", "axes", "buttons", "povs"]

    public var slot = 0
    public var axes: [Double] = []
    public var buttons: UInt64 = 0
    public var povs: [Int32] = []

    public init(slot: Int = 0, axes: [Double] = [], buttons: UInt64 = 0, povs: [Int32] = []) {
        self.slot = slot
        self.axes = axes
        self.buttons = buttons
        self.povs = povs
    }

    public var json: AIJSON {
        ["slot": .int(Int64(slot)), "axes": .array(axes.map { .double($0) }), "buttons": .int(Int64(bitPattern: buttons)),
         "povs": .array(povs.map { .int(Int64($0)) })]
    }

    /// 从参数对象读：slot（默认 0）、axes、buttons（位掩码，第 n 位是按钮 n+1）、povs（-1 表示未按）。
    /// 只收对象，键必须都认识：夹带的伪造审批/提权字段不静默忽略，与请求顶层同一个口径（#262）。
    static func parse(_ json: AIJSON) throws -> AIControlInput {
        guard let object = json.objectValue else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_input")
        }
        if let denial = AIControlPlane.unknownParameter(object, allowed: allowedKeys) { throw denial }
        var input = AIControlInput()
        if case .null = json["slot"] {
        } else if let slot = json["slot"].intValue, (0..<Int64(AIVirtualInputState.slotCount)).contains(slot) {
            input.slot = Int(slot)
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_slot")
        }
        if case .null = json["axes"] {
        } else if let axes = json["axes"].arrayValue, axes.count <= AIVirtualJoystick.maximumAxes,
                  case let numbers = axes.compactMap({ $0.intValue.map { Double($0) } ?? $0.doubleValue }),
                  numbers.count == axes.count, numbers.allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }) {
            input.axes = numbers
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_axes")
        }
        if case .null = json["buttons"] {
        } else if let buttons = json["buttons"].intValue {
            // JSON 整数带符号；第 64 号键及其组合用 Int64 的位模式承载 UInt64 最高位。
            input.buttons = UInt64(bitPattern: buttons)
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_buttons")
        }
        if case .null = json["povs"] {
        } else if let povs = json["povs"].arrayValue, povs.count <= AIVirtualJoystick.maximumPOVs,
                  case let angles = povs.compactMap(\.intValue), angles.count == povs.count,
                  angles.allSatisfy({ (-1...359).contains($0) }) {
            input.povs = angles.map { Int32(clamping: $0) }
        } else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_povs")
        }
        return input
    }

    /// 按策略限幅之后实际留下的轴值；给状态与序列里的 axis0 用。
    func clampedAxes(magnitude: Double) -> [Double] {
        axes.map { AIPolicy.clampAxis($0, magnitude: magnitude) }
    }
}

public final class AIControlPlane: @unchecked Sendable {
    /// 控制面唯一会拨给的主机。
    public static let loopbackHost = "127.0.0.1"
    /// 练习赛自动阶段与手控阶段之间固定的过渡时长，与 PracticeSequencer 的默认值一致
    public static let practiceDelaySeconds: TimeInterval = 2
    /// 租约的硬停点比请求的时长晚这么多：正常收尾永远由请求方先到，不会撞上「到达时长上限」
    public static let leaseSlackSeconds: TimeInterval = 1
    public static let practiceCountdownRange: ClosedRange<Double> = 0...30
    public static let practiceAutoRange: ClosedRange<Double> = 0...60
    public static let practiceTeleopRange: ClosedRange<Double> = 1...600
    /// 机器人控制台缓冲的行数上限
    public static let maximumConsoleLines = 400

    public struct Options: Sendable {
        /// false = 不起 20ms 节拍线程，测试自己调 tick()
        public var startClock = true
        public var tickSeconds = AIRunStep.tickSeconds
        public init() {}
    }

    public let options: Options
    private let policy: AIPolicyAuthority
    private let leaseGuard: AILeaseGuard
    private let gate: AIPolicyGate
    private let audit: AIAuditLog?
    private let arbitrator: AIInputArbitrator
    /// 控制面的串行队列：一切改状态并带副作用的操作都在上面
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.ai-control", qos: .userInitiated)
    private let stateLock = NSLock()
    /// 控制环这一路已核验的目标；挂上期间按链路状态更新。仲裁器的回调只抓这个盒子、不抓控制面自己，
    /// 读它也只拿它自己那把锁，不与状态锁嵌套
    private let targetBox = AIControlTargetBox()
    private var timer: DispatchSourceTimer?

    // 以下全部归 stateLock
    private var endpoint: AIControlEndpoint?
    private var simulatorKind: AISimPlantKind?
    private var simulatorSeed: UInt64?
    private var simulatorMode = ""
    private var ds: DSClient?
    private var nt4: NT4Client?
    private var simulator: AISimRobot?
    /// 挂接代际：每挂接、每摘除各加一。控制环的回调带着挂上时的那一代回来，不是当代的一律丢弃（见 receive）
    private var linkGeneration: UInt64 = 0
    /// 上层使能位：对应桌面端快照里的 control.enabled
    private var armed = false
    private var armedLeaseID: Int64?
    private var mode: AIRobotMode = .teleop
    private var practice: PracticeSequencer?
    private var practiceStartedAt: TimeInterval = 0
    private var practiceElapsed: TimeInterval = 0
    private struct RunStepOwner {
        let session: String
        let generation: UInt64
        let linkGeneration: UInt64
        var cancellation: AIDenial?
        /// 本试验自己在 armForRunStep 里拿到的租约号；nil 表示还在准备期，尚未持有本试验的租约
        var armedLeaseID: Int64? = nil
        /// 已使能试验的持有者不带原因自己收尾时，endControl 已完成失能/释放租约/审计，把正常收尾原因留给引擎出终帧
        var ownerWrapUp: String? = nil
    }
    private var runStepOwner: RunStepOwner?
    private var nextRunStepGeneration: UInt64 = 0
    private var commConnected = false
    private var commHost: String?
    private var watchdogTripped = false
    private var remoteEstop = false
    private var robotEnabledReported = false
    private var robotCodePresent = false
    private var brownoutReported = false
    private var batteryVolts: Double?
    private var lastEnding: AIControlEnding?
    private var console: [(text: String, error: Bool)] = []
    private var consoleDropped = 0

    public init(policy: AIPolicyAuthority, leaseGuard: AILeaseGuard, audit: AIAuditLog? = nil, options: Options = Options()) {
        self.options = options
        self.policy = policy
        self.leaseGuard = leaseGuard
        self.audit = audit
        gate = AIPolicyGate(policy: policy, leaseGuard: leaseGuard)
        arbitrator = AIInputArbitrator(
            policy: { [policy, leaseGuard] in
                var effective = policy.current
                effective.level = min(effective.level, leaseGuard.effectiveLevel)
                return effective
            },
            target: { [targetBox] in targetBox.current })
    }

    deinit {
        timer?.cancel()
        ds?.stop()
        nt4?.disconnect()
    }

    // MARK: 目标


    /// 控制环这一路的已核验目标：配置、解析、实际对端三样都是字面量回环才算数。没连上时对端缺位，按真机对待。
    private func verifiedDSTargetLocked() -> AIPolicyTarget {
        guard let endpoint else { return AIPolicyTarget(host: "") }
        return AIPolicyTarget.verify(configuredHost: endpoint.host, resolvedAddresses: [endpoint.host],
                                     peerAddress: commConnected ? commHost : nil)
    }

    private func refreshControlTargetLocked() {
        targetBox.set(verifiedDSTargetLocked())
    }

    /// 只认字面量回环地址。别的一律 DENIED_BY_POLICY non_loopback_target，先于其他任何检查。
    public static func loopbackDefect(_ endpoint: AIControlEndpoint) -> AIDenial? {
        guard endpoint.host == loopbackHost, endpoint.controlPort > 0, endpoint.ntPort > 0 else {
            return AIDenial(code: .deniedByPolicy, reason: "non_loopback_target",
                            data: ["host": .string(AIUntrustedData.sanitizedText(endpoint.host, maximumBytes: 64))])
        }
        return nil
    }

    // MARK: 生命周期

    /// 挂上一个回环仿真机器人：连它的 NT4 端点，起控制环。simulator 是进程内仿真器时由调用方先 start()。
    public func attach(to endpoint: AIControlEndpoint, simulator robot: AISimRobot?, mode simulatorMode: String) throws {
        if let denial = Self.loopbackDefect(endpoint) { throw denial }
        try queue.sync { try attachOnQueue(endpoint, simulator: robot, mode: simulatorMode) }
    }

    private func attachOnQueue(_ endpoint: AIControlEndpoint, simulator robot: AISimRobot?, mode modeName: String) throws {
        stateLock.lock()
        guard self.endpoint == nil else {
            stateLock.unlock()
            throw AIDenial(code: .exceededLimit, reason: "simulator_already_running")
        }
        stateLock.unlock()

        var ntOptions = NT4Client.Options()
        ntOptions.subscribeOnConnect = [""]
        let client = NT4Client(options: ntOptions)
        do {
            try client.connect(host: endpoint.host, port: endpoint.ntPort, policy: policy.current)
        } catch let failure as NT4Client.Failure {
            throw AIDenial(code: Self.connectCode(failure), reason: Self.connectReason(failure))
        }
        let control = DSClient()
        control.updateConfig { config in
            // 发送候选只有这一个地址（manualIP 模式），应答也只收这一个主机；本机应答端口由系统分配，
            // 不占 1150，几次仿真同时跑也不冲突
            config.manualIP = endpoint.host
            config.teamNumber = 0
            config.protocolKind = .ni
            config.controlPort = endpoint.controlPort
            config.responsePort = 0
            config.tcpPort = endpoint.tcpPort
        }
        control.snapshotProvider = { [weak self] in self?.currentSnapshot() ?? DSClient.Snapshot() }

        stateLock.lock()
        linkGeneration &+= 1
        let generation = linkGeneration
        control.eventHandler = { [weak self] in self?.receive($0, generation: generation) }
        self.endpoint = endpoint
        simulator = robot
        simulatorMode = modeName
        simulatorKind = robot?.options.plant
        simulatorSeed = robot?.options.seed
        // 新的一轮从「没有机器人」开始：上一台报过的使能、代码、电压不留给这一台，
        // 新机器人的第一条应答到之前读到的不该是它们。上一台的控制台也一并收走
        resetLinkStateLocked()
        console = []
        consoleDropped = 0
        armed = false
        armedLeaseID = nil
        lastEnding = nil
        ds = control
        nt4 = client
        refreshControlTargetLocked()
        let shouldClock = options.startClock
        stateLock.unlock()
        control.start()
        if shouldClock { startTimer() }
    }

    /// 摘掉目标：先失能归零，再停控制环与 NT4 连接。
    public func detach() {
        queue.sync {
            endControlOnQueue(.abortedByHuman, "simulator_stopping")
            stateLock.lock()
            let control = ds
            let client = nt4
            let embedded = simulator
            ds = nil
            nt4 = nil
            simulator = nil
            endpoint = nil
            simulatorKind = nil
            simulatorSeed = nil
            simulatorMode = ""
            let timer = self.timer
            self.timer = nil
            // DSClient.stop() 只把它自己的 commState 置回 idle，不发事件；链路与机器人报过的状态由这里清（#282）。
            // 必须清：留着的话 status 会一直说机器人连着、使能着，直到下一次挂接
            resetLinkStateLocked()
            targetBox.set(AIPolicyTarget(host: ""))
            // 从这一刻起上一轮控制环的回调一律丢弃：下面 stop() 返回之前，它的队列里可能还有一拍在发事件
            linkGeneration &+= 1
            stateLock.unlock()
            timer?.cancel()
            control?.stop()
            client?.disconnect()
            // 进程内仿真器在这里明着停掉：不等谁来释放最后一个引用
            embedded?.stop()
        }
    }

    /// 链路与机器人报过的一切回到「没有机器人」。在 stateLock 内调用。
    private func resetLinkStateLocked() {
        commConnected = false
        commHost = nil
        remoteEstop = false
        watchdogTripped = false
        robotEnabledReported = false
        robotCodePresent = false
        brownoutReported = false
        batteryVolts = nil
    }

    /// 人工停止由宿主在控制环与控制面队列之外调用，调用时不得持有状态锁。
    /// 返回后宿主可以立即应用新策略，故须先完成失能、撤租和审计，保留原始停机原因（#267）。
    /// 控制环的回调仍走 endForSafety，避免与同步补帧互相等待。
    public func halt(reason: String) {
        queue.sync { endControlOnQueue(.abortedByHuman, reason) }
    }

    private func startTimer() {
        let interval = max(0.005, options.tickSeconds)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        stateLock.lock()
        self.timer = timer
        let attached = endpoint != nil
        stateLock.unlock()
        if attached { timer.resume() } else { timer.cancel() }
    }

    /// 把守卫攒下的租约事件落到状态里（必须已在控制面队列上，调用时未持状态锁）。
    /// 租约可能已经被守卫按时间摘掉，这时结束记录里的租约号取事件带的那个：迟到的续约才对得上号。
    private func settleLeaseEvents() {
        let now = Self.monotonic()
        leaseGuard.pollDue()
        for event in leaseGuard.drainEvents() {
            switch event {
            case .leaseExpired(let leaseID, let session):
                endControlOnQueue(.timeoutAutoDisabled, "lease_renewal_overdue", now: now, leaseID: leaseID, session: session)
            case .leaseMaxDurationReached(let leaseID, let session):
                endControlOnQueue(.timeoutAutoDisabled, "enable_duration_limit_reached", now: now, leaseID: leaseID, session: session)
            case .leaseRevoked(let revokedLeaseID, let revokedSession, let code):
                endControlOnQueue(code, "lease_revoked", now: now, leaseID: revokedLeaseID, session: revokedSession)
            case .leaseReleased, .idleRevoked, .breakerTripped, .breakerCooldownEnded, .breakerReset:
                break
            }
            appendEvent(event)
        }
        stateLock.lock()
        let orphanedControl = leaseGuard.activeLease == nil && (armed || practice != nil)
        stateLock.unlock()
        if orphanedControl { endControlOnQueue(.timeoutAutoDisabled, "lease_not_active", now: now) }
    }

    /// 只读请求也推进到期的租约；事件仍只由控制面这条队列消费。
    func poll() {
        queue.sync { tick() }
    }

    /// 走一拍（控制面自己的队列上）：推进租约守卫、处理租约事件、推进练习赛。
    func tick() {
        settleLeaseEvents()
        let now = Self.monotonic()
        stateLock.lock()
        var events: [PracticeSequencer.Event] = []
        var finished = false
        if practice != nil {
            // 一拍最多追 1 秒：定时器被长时间拖住时分几次追上，不会一口气跨过整个阶段
            let delta = min(max(0, now - practiceStartedAt - practiceElapsed), 1)
            practiceElapsed += delta
            events = practice!.tick(delta)
            applyPracticeEventsLocked(events)
            finished = events.contains { if case .finished = $0 { return true }; return false }
        }
        stateLock.unlock()
        for event in events {
            if case .entered(let phase) = event {
                appendAudit(session: "-", action: "practice.phase", parameters: ["phase": .string(phase.displayName)],
                            decision: .event)
            }
        }
        if finished { endControlOnQueue(nil, "practice_finished", now: now) }
    }

    // MARK: 失能的唯一入口

    /// 失能并收尾。必须在控制面队列上调用，调用时不得持有状态锁。
    /// code 为 nil 表示正常收尾。没有使能、租约、Practice 或待收尾试验时什么都不做（也不覆盖上一次结束的记录）。
    /// trialStop：登记中的试验属于另一个会话、结束的说法又与控制本身不同时（disable 按归属各记各的，见 disable），
    /// 用它取消试验并另记一条审计；nil 表示试验与控制是同一种结束。
    private func endControlOnQueue(_ code: AIErrorCode?, _ reason: String, now: TimeInterval? = nil,
                                   leaseID: Int64? = nil, session: String? = nil,
                                   trialStop: (session: String, denial: AIDenial)? = nil) {
        let at = now ?? Self.monotonic()
        let lease = leaseGuard.activeLease
        let endedLeaseID = lease?.id ?? leaseID
        stateLock.lock()
        let owner = runStepOwner
        let endedSession = lease?.session ?? session ?? owner?.session
        let alreadyEnded = leaseID != nil && lastEnding?.leaseID == leaseID
            && lease?.id != leaseID && armedLeaseID != leaseID
        let active = !alreadyEnded && (armed || lease != nil || practice != nil
                                       || (owner != nil && owner?.cancellation == nil && owner?.ownerWrapUp == nil))
        guard active else {
            stateLock.unlock()
            return
        }
        // 试验的取消说法：只认点名到登记会话、又还没被取消的那一份；其余与控制同一种结束
        let separateTrialStop = trialStop.flatMap { stop in
            owner.flatMap { $0.session == stop.session ? stop : nil }
        }
        if let separateTrialStop, runStepOwner?.cancellation == nil {
            runStepOwner?.cancellation = separateTrialStop.denial
        } else if let code, runStepOwner?.cancellation == nil {
            runStepOwner?.cancellation = AIDenial(code: code, reason: reason)
        }
        if code == nil, runStepOwner?.cancellation == nil, let trialLease = owner?.armedLeaseID,
           trialLease == endedLeaseID {
            runStepOwner?.ownerWrapUp = reason
        }
        armed = false
        armedLeaseID = nil
        practice = nil
        stateLock.unlock()
        // 2. 虚拟输入归零
        arbitrator.clear()
        // 3. 撤销租约：守卫里留一条带原因的事件
        if let lease {
            if let code { leaseGuard.revokeLease(code: code) } else { _ = leaseGuard.release(leaseID: lease.id, session: lease.session) }
        }
        // 4. 同步补发失能（此刻上层使能位已经落下，控制环不会再上「等上层失能」的闩锁）
        stateLock.lock()
        let control = ds
        lastEnding = AIControlEnding(leaseID: endedLeaseID, session: endedSession, code: code, reason: reason, at: at)
        stateLock.unlock()
        control?.sendDisableNow()
        appendAudit(session: endedSession ?? "-", action: "control.disable",
                    parameters: ["reason": .string(reason), "code": code.map { .string($0.rawValue) } ?? .null],
                    decision: .event, errorCode: code, reason: reason)
        // 另一个会话的试验有自己的结束说法：审计里另记一条，会话、原因与错误码都是它自己的
        if let separateTrialStop {
            appendAudit(session: separateTrialStop.session, action: "control.disable",
                        parameters: ["reason": .string(separateTrialStop.denial.reason),
                                     "code": .string(separateTrialStop.denial.code.rawValue)],
                        decision: .event, errorCode: separateTrialStop.denial.code, reason: separateTrialStop.denial.reason)
        }
    }

    private func endForSafety(_ code: AIErrorCode, _ reason: String) {
        queue.async { [weak self] in self?.endControlOnQueue(code, reason) }
    }

    // MARK: 控制环回调（控制环队列上：只改状态，副作用交给控制面队列）

    private func currentSnapshot() -> DSClient.Snapshot {
        // 先把租约守卫推进到此刻：到期的租约在这里就被摘掉，控制环不等控制面的节拍
        leaseGuard.pollDue()
        stateLock.lock()
        defer { stateLock.unlock() }
        var snapshot = DSClient.Snapshot()
        guard endpoint != nil else { return snapshot }
        let lease = leaseGuard.activeLease
        snapshot.control = ControlWord()
        snapshot.control.enabled = isLiveLocked(lease: lease)
        snapshot.control.mode = wireModeLocked()
        if practice != nil { snapshot.matchTime = Float(max(0, practice!.remaining)) }
        if snapshot.control.enabled { snapshot.joysticks = wireJoysticks(arbitrator.current()) }
        return snapshot
    }

    /// 此刻能不能使能：上层使能位、租约还活着且就是这一份、链路还在、机器人没报急停、控制环看门狗没跳。
    private func isLiveLocked(lease: AILeaseGuard.Lease?) -> Bool {
        armed && lease != nil && lease?.id == armedLeaseID && commConnected && !remoteEstop && !watchdogTripped
    }

    private func wireModeLocked() -> NIMode {
        Self.wireMode(for: practice.map { Self.practiceMode($0.phase) } ?? mode)
    }

    static func practiceMode(_ phase: PracticeSequencer.Phase) -> AIRobotMode {
        switch phase {
        case .delayBeforeAuto, .autonomous, .delayBeforeTeleop: return .autonomous
        default: return .teleop
        }
    }

    static func wireMode(for mode: AIRobotMode) -> NIMode {
        switch mode {
        case .teleop, .practice: return .teleoperated
        case .autonomous: return .autonomous
        case .test: return .test
        }
    }

    /// 虚拟输入 → 控制包里的手柄。槽位保持原位（只用空的补齐到最高的非中立槽位），机器人侧看到的序号与 slot 一致。
    private func wireJoysticks(_ input: AIVirtualInputState) -> [JoystickData] {
        var last = -1
        for (index, stick) in input.slots.enumerated() where !stick.isNeutral { last = index }
        guard last >= 0 else { return [] }
        return input.slots[...last].map { stick in
            JoystickData(axes: stick.axes.map { Float($0) },
                         buttonCount: stick.buttons == 0 ? 0 : 64 - stick.buttons.leadingZeroBitCount,
                         buttons: stick.buttons, povs: stick.povs.map { Int16($0) })
        }
    }

    /// 控制环的回调。generation 是这个控制环挂上时的代际；摘除或换了一轮之后它就不是当代，事件整个丢弃——
    /// 不许上一轮的应答、断链、急停改写停止之后或新一轮的状态（#282）。
    private func receive(_ event: DSClient.Event, generation: UInt64) {
        var ending: (AIErrorCode, String)?
        stateLock.lock()
        guard generation == linkGeneration else {
            stateLock.unlock()
            return
        }
        switch event {
        case .commState(let state):
            if case .connected(let host) = state {
                commConnected = true
                commHost = host
            } else {
                commConnected = false
                commHost = nil
                remoteEstop = false
                robotEnabledReported = false
                if armed || practice != nil || runStepOwner != nil || leaseGuard.activeLease != nil { ending = (.notConnected, "robot_connection_lost") }
            }
            refreshControlTargetLocked()
        case .response(let packet):
            remoteEstop = packet.status.estop
            robotEnabledReported = packet.status.enabled
            robotCodePresent = packet.trace.hasRobotCode
            brownoutReported = packet.status.brownout
            batteryVolts = Double(packet.batteryVoltage)
            // 机器人报急停：门禁立即关上，使能中的控制与准备中的试验都马上收尾
            if packet.status.estop, armed || practice != nil || runStepOwner != nil || leaseGuard.activeLease != nil {
                ending = (.blockedBySafetyGate, "robot_reports_estop")
            }
        case .watchdogTripped:
            watchdogTripped = true
            if armed || practice != nil || runStepOwner != nil || leaseGuard.activeLease != nil { ending = (.blockedBySafetyGate, "control_loop_heartbeat") }
        case .watchdogRecovered:
            watchdogTripped = false
        case .autoDisabled:
            // 控制环自己的兜底（失联、绑卡失败、看门狗）：上层必须跟着落下使能位
            if armed || practice != nil || runStepOwner != nil || leaseGuard.activeLease != nil { ending = (.timeoutAutoDisabled, "auto_disabled") }
        case .tcpEvent(.stdout(let message)):
            appendConsoleLocked(message.message, error: false)
        case .tcpEvent(.error(let message)):
            appendConsoleLocked("ERROR \(message.errorCode): \(message.details) \(message.location)", error: true)
        case .tcpEvent, .opModes, .stats, .log:
            break
        }
        stateLock.unlock()
        if let ending { endForSafety(ending.0, ending.1) }
    }

    private func appendConsoleLocked(_ text: String, error: Bool) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            console.append((text: String(line.prefix(2_000)), error: error))
        }
        if console.count > Self.maximumConsoleLines {
            consoleDropped += console.count - Self.maximumConsoleLines
            console.removeFirst(console.count - Self.maximumConsoleLines)
        }
    }

    // MARK: 控制方法（IPC 会话线程调用，串行到控制面队列）

    public func handle(_ method: String, params: AIJSON = [:], session: String) throws -> AIJSON {
        try queue.sync { try handleOnQueue(method, params: params, session: session) }
    }

    private func handleOnQueue(_ method: String, params: AIJSON, session: String) throws -> AIJSON {
        // 租约若是刚被守卫按时间摘掉的，先把它的结束记下来，下面的答复才说得出它是怎么结束的
        settleLeaseEvents()
        switch method {
        case "mode.set": return try setMode(params)
        case "enable": return try enable(params, session: session)
        case "lease.renew": return try renew(params, session: session)
        case "disable": return disable(session: session, reason: params["reason"].stringValue)
        case "input.set": return try setInput(params, session: session)
        case "input.clear": return try clearInput(params)
        case "nt.set": return try writeNT(params, session: session)
        case "practice.start": return try startPractice(params, session: session)
        case "practice.stop": return stopPractice()
        default:
            throw AIDenial(code: .methodNotFound, reason: "unknown_method")
        }
    }

    /// 持有租约或登记了试验的会话断了（进程被杀、IPC 断开）：立即失能归零。原因标识与续约超时分开。
    public func sessionEnded(_ session: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let ownsRun = self.runStepOwner?.session == session
            self.stateLock.unlock()
            let lease = self.leaseGuard.activeLease
            guard ownsRun || lease?.session == session else { return }
            if lease == nil || lease?.session == session {
                self.endControlOnQueue(.timeoutAutoDisabled, "session_ended")
                return
            }
            // 另一个会话的租约先于这份准备登记存在：只取消自己的试验，不能撤别人的控制。
            self.stateLock.lock()
            if self.runStepOwner?.session == session, self.runStepOwner?.cancellation == nil {
                self.runStepOwner?.cancellation = AIDenial(code: .timeoutAutoDisabled, reason: "session_ended")
            }
            self.stateLock.unlock()
            self.appendAudit(session: session, action: "control.disable",
                             parameters: ["reason": "session_ended", "code": "TIMEOUT_AUTO_DISABLED"],
                             decision: .event, errorCode: .timeoutAutoDisabled, reason: "session_ended")
        }
    }

    /// 控制的前提：仿真器挂着、链路是通的。在控制面队列上调用，不持状态锁。
    private func linkDenial() -> AIDenial? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard endpoint != nil else {
            return AIDenial(code: .notConnected, reason: "target_not_attached", data: ["hint": .string("run sim start first")])
        }
        guard commConnected, robotCodePresent else {
            return AIDenial(code: .notConnected, reason: "robot_not_connected")
        }
        return nil
    }

    /// 停机原因只能是短标识：它进审计与状态，不能夹带别的东西。
    public static func stopIdentifier(_ text: String) -> String? {
        guard (1...64).contains(text.utf8.count), text.first.map({ $0.isLowercase && $0.isASCII }) == true,
              text.allSatisfy({ ($0.isLowercase && $0.isASCII) || $0.isNumber || $0 == "_" }) else { return nil }
        return text
    }

    /// 另一个会话的 run-step 进行中：它独占使能、模式、输入与写入。session 为 nil 时任何试验都算冲突。
    private func runStepDenial(session: String?) -> AIDenial? {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let owner = runStepOwner, owner.session != session {
            return AIDenial(code: .exceededLimit, reason: "run_step_in_progress")
        }
        return nil
    }

    private func runStepInactiveDenialLocked(session: String, generation: UInt64) -> AIDenial? {
        guard let owner = runStepOwner, owner.session == session, owner.generation == generation else {
            return AIDenial(code: .abortedByStopRequest, reason: "run_step_not_active")
        }
        if let cancellation = owner.cancellation { return cancellation }
        guard owner.linkGeneration == linkGeneration else {
            return AIDenial(code: .notConnected, reason: "robot_connection_lost")
        }
        return nil
    }

    /// 引擎每一拍都问一次：登记之后任何停止路径都能在这里留下原因，包括尚无租约的准备阶段。
    func runStepCancellation(session: String, generation: UInt64) -> AIDenial? {
        queue.sync {
            stateLock.lock()
            defer { stateLock.unlock() }
            return runStepInactiveDenialLocked(session: session, generation: generation)
        }
    }

    private func safetyStateLocked() -> SafetyGate.State {
        // 无头宿主没有全局急停监听：仿真里没有实体急停的需求，人工停止走 sim stop、守护进程信号与任何会话的 disable
        SafetyGate.State(commConnected: commConnected, watchdogHealthy: !watchdogTripped, estopEngaged: false,
                         currentlyEnabled: armed, globalEstopReady: true, remoteEstopReported: remoteEstop)
    }

    private func setMode(_ params: AIJSON) throws -> AIJSON {
        let mode = try modeParam(params)
        if let denial = linkDenial() { throw denial }
        if let denial = runStepDenial(session: nil) { throw denial }
        stateLock.lock()
        let busy = armed || practice != nil
        let target = verifiedDSTargetLocked()
        stateLock.unlock()
        if busy { throw AIDenial(code: .deniedByPolicy, reason: "mode_change_requires_disabled") }
        if let denial = gate.adjudicate(.setMode(mode: mode, target: target)) { throw denial }
        stateLock.lock()
        self.mode = mode
        stateLock.unlock()
        return statusJSON
    }

    private func enable(_ params: AIJSON, session: String) throws -> AIJSON {
        if let denial = linkDenial() { throw denial }
        if let denial = runStepDenial(session: session) { throw denial }
        let mode = try modeParam(params, default: .teleop)
        let duration = try requestedDuration(params)
        if let lease = leaseGuard.activeLease {
            stateLock.lock()
            let sameRequest = lease.session == session && practice == nil && armed && self.mode == mode
            stateLock.unlock()
            if sameRequest { return statusJSON }
            throw AIDenial(code: lease.session == session ? .deniedByPolicy : .exceededLimit,
                          reason: lease.session == session ? "mode_change_requires_disabled" : "lease_already_active")
        }
        _ = try arm(session: session, mode: mode, duration: duration)
        return statusJSON
    }

    /// 请求时长（秒）：必须是有限的正数。
    private func requestedDuration(_ params: AIJSON) throws -> Double {
        guard let value = Self.number(params["duration"]), value.isFinite, value > 0 else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_duration")
        }
        return value
    }

    /// 策略 → 安全门 → 租约 → 上层使能位。enable、练习赛与 run-step 共用这一条路。
    private func arm(session: String, mode: AIRobotMode, duration: TimeInterval,
                     enableImmediately: Bool = true) throws -> AILeaseGuard.Lease {
        stateLock.lock()
        let target = verifiedDSTargetLocked()
        let safety = safetyStateLocked()
        stateLock.unlock()
        // 先判策略、再判时长：档位本身不让控制时，拒绝说的是档位而不是时长
        if let denial = gate.adjudicate(.enable(mode: mode, target: target, duration: duration), recordsActivity: false) { throw denial }
        let guardrails = gate.effectivePolicy.guardrails
        guard duration <= guardrails.maxEnableDurationSeconds else {
            throw AIDenial(code: .exceededLimit, reason: "enable_duration_exceeds_limit", missing: "maxEnableDurationSeconds")
        }
        let lease: AILeaseGuard.Lease
        switch leaseGuard.requestLease(session: session, mode: mode, target: target,
                                       duration: min(duration + Self.leaseSlackSeconds, guardrails.maxEnableDurationSeconds),
                                       safety: safety) {
        case .success(let granted): lease = granted
        case .failure(let denial): throw denial
        }
        stateLock.lock()
        armed = enableImmediately
        armedLeaseID = enableImmediately ? lease.id : nil
        self.mode = mode
        stateLock.unlock()
        return lease
    }

    private func renew(_ params: AIJSON, session: String) throws -> AIJSON {
        let leaseID = try integer(params, "leaseId", default: 0, range: 1...Int64.max)
        switch leaseGuard.renew(leaseID: leaseID, session: session) {
        case .success:
            return statusJSON
        case .failure(let denial):
            // 租约已经被控制面收走：说清楚它是怎么结束的，而不是一句「不认识这个租约」
            stateLock.lock()
            let ending = lastEnding
            stateLock.unlock()
            if denial.reason == "unknown_lease", let ending, ending.leaseID == leaseID, ending.session == session {
                // 练习赛正常跑完不是错误：租约没了、时序器也结束了，照常回状态
                if ending.code == nil, ending.reason == "practice_finished" { return statusJSON }
                // 正常收尾过的（持有者自己停的）按「租约已经到头」报，原因标识说明它是怎么结束的
                throw AIDenial(code: ending.code ?? .timeoutAutoDisabled, reason: ending.reason)
            }
            throw denial
        }
    }

    /// reason：持有者自己收尾时可以带上原因（stopped_by_signal、caller_exited）。带了就按人工中止记账。
    ///
    /// 租约与登记中的试验各按各的归属记（ADR-0023 第 4 节，#402）：调用方是哪一份的主人，哪一份就按持有者自己收尾记；
    /// 不是它的主人，那一份就是被另一个会话的停机请求中止的。两份属于不同会话时说法可以不一样，
    /// 由 endControlOnQueue 分别落到 lastEnd、审计与试验的取消原因上。
    /// run.step 已使能且租约就是它自己的时不带原因自停按无错误码的 disabled_by_owner 收尾（#427）；
    /// 准备期尚未持有本试验租约的试验取消仍留下取消原因，绝不放行旧使能包（#370）。
    private func disable(session: String, reason: String? = nil) -> AIJSON {
        let lease = leaseGuard.activeLease
        stateLock.lock()
        let owner = runStepOwner
        let active = armed || practice != nil
            || (owner != nil && owner?.cancellation == nil && owner?.ownerWrapUp == nil) || lease != nil
        let ending = lastEnding
        stateLock.unlock()
        guard active else { return ["disabled": false, "lastEnd": ending?.json ?? .null] }

        let ownsLease = lease?.session == session
        let ownsTrial = owner?.session == session
        let byOwner = ownsLease || ownsTrial
        let ownerReason = byOwner ? reason.flatMap { Self.stopIdentifier($0) } : nil
        // 试验正在使能且当前租约就是它自己 arm 的那一份（区别于准备期、准备期借用的同会话先前租约、别人的租约）
        let trialOwnsActiveLease = ownsTrial && owner?.armedLeaseID != nil && lease?.id == owner?.armedLeaseID
        // 准备期试验取消仍须带错误码留下取消原因（#370）；已使能且租约自己的试验由主人不带原因自停走正常收尾
        let ownTrialEnding = AIDenial(code: .abortedByHuman, reason: ownerReason ?? "disabled_by_owner")
        let foreignEnding = AIDenial(code: .abortedByStopRequest, reason: "disabled_by_stop_request")
        // 控制本身（租约、使能位、Practice）怎么结束；trialStop 是登记中试验另有的一种说法（nil = 与控制相同）
        var stopCode: AIErrorCode?
        var stopReason: String
        var trialStop: (session: String, denial: AIDenial)?
        if trialOwnsActiveLease {
            // 租约就是这份已使能试验自己的：试验与租约同一种结束，不带原因是正常收尾（无错误码，#427）
            stopCode = ownerReason != nil ? .abortedByHuman : nil
            stopReason = ownerReason ?? "disabled_by_owner"
            trialStop = nil
        } else if lease == nil {
            // 没有租约、只有一份试验：控制本身的结束就是这份试验的结束
            let choice = ownsTrial ? ownTrialEnding : foreignEnding
            (stopCode, stopReason) = (choice.code, choice.reason)
            trialStop = nil
        } else {
            // 租约按租约归属记、尚未持有本试验租约的试验按试验归属记（#402 / #370）
            if ownsLease {
                stopCode = ownerReason != nil ? .abortedByHuman : nil
                stopReason = ownerReason ?? "disabled_by_owner"
            } else {
                (stopCode, stopReason) = (foreignEnding.code, foreignEnding.reason)
            }
            let trialDenial = ownsTrial ? ownTrialEnding : foreignEnding
            if let owner, trialDenial.code != stopCode || trialDenial.reason != stopReason {
                trialStop = (owner.session, trialDenial)
            } else {
                trialStop = nil
            }
        }
        endControlOnQueue(stopCode, stopReason, trialStop: trialStop)
        stateLock.lock()
        let settled = lastEnding
        stateLock.unlock()
        var result: [String: AIJSON] = ["disabled": true, "byOwner": .bool(byOwner), "lastEnd": settled?.json ?? .null]
        if let lease { result["leaseId"] = .int(lease.id) }
        return .object(result)
    }

    private func setInput(_ params: AIJSON, session: String) throws -> AIJSON {
        if let denial = linkDenial() { throw denial }
        if let denial = runStepDenial(session: session) { throw denial }
        let input = try AIControlInput.parse(params)
        stateLock.lock()
        let target = verifiedDSTargetLocked()
        stateLock.unlock()
        if let denial = gate.adjudicate(.virtualInput(target: target)) { throw denial }
        try applyInput(input)
        return statusJSON
    }

    /// 交给仲裁器：它再按当下的策略裁剪一遍并盖上 TTL。被人工事件打断时全部虚拟输入已经归零。
    private func applyInput(_ input: AIControlInput) throws {
        switch arbitrator.inject(slot: input.slot, axes: input.axes, buttons: input.buttons, povs: input.povs) {
        case .applied:
            break
        case .denied(let denial):
            throw denial
        case .interrupted(let kind):
            throw AIDenial(code: .abortedByHuman, reason: "human_\(Self.identifier(kind.rawValue))")
        }
    }

    private func clearInput(_ params: AIJSON) throws -> AIJSON {
        // 没挂目标时与其余控制方法同一个说法，不留一条「会成功」的控制请求
        if let denial = linkDenial() { throw denial }
        if case .null = params["slot"] {
            arbitrator.clear()
        } else {
            // 清理不是注入：只读或人工打断状态下也必须能归零这个槽位。
            arbitrator.clear(slot: try AIControlInput.parse(params).slot)
        }
        return statusJSON
    }

    func writeNT(_ params: AIJSON, session: String, duringRunStep: Bool = false, generation: UInt64? = nil) throws -> AIJSON {
        if duringRunStep {
            return try queue.sync {
                stateLock.lock()
                let denial = runStepInactiveDenialLocked(session: session, generation: generation ?? 0)
                stateLock.unlock()
                if let denial { throw denial }
                return try writeNTOnQueue(params, session: session, duringRunStep: true)
            }
        }
        return try writeNTOnQueue(params, session: session, duringRunStep: false)
    }

    private func writeNTOnQueue(_ params: AIJSON, session: String, duringRunStep: Bool) throws -> AIJSON {
        guard let topic = params["topic"].stringValue, AIPolicy.isValidTopicName(topic) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_topic")
        }
        guard let type = params["type"].stringValue, NT4Client.Value.writableTypeNames.contains(type) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_type")
        }
        guard let value = NT4Client.Value(typed: ["type": params["type"], "value": params["value"]]) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_value")
        }
        stateLock.lock()
        let client = nt4
        let attached = endpoint != nil
        stateLock.unlock()
        guard attached else {
            throw AIDenial(code: .notConnected, reason: "target_not_attached", data: ["hint": .string("run sim start first")])
        }
        guard let client, client.isConnected, let target = client.currentTarget else {
            throw AIDenial(code: .notConnected, reason: "nt4_not_connected")
        }
        if !duringRunStep, let denial = runStepDenial(session: session) { throw denial }
        if let denial = gate.adjudicate(.nt4Write(topic: topic, target: target)) { throw denial }
        do {
            // NT4Client 里再判一遍同一个策略：两道门，任何一道关着都写不出去
            try client.set(topic: topic, value: value, policy: gate.effectivePolicy)
        } catch let failure as NT4Client.Failure {
            switch failure {
            case .denied(let denial): throw denial
            case .invalidArgument(let reason): throw AIDenial(code: .invalidArgument, reason: reason)
            default: throw AIDenial(code: .notConnected, reason: "nt4_not_connected")
            }
        }
        return ["topic": .string(topic), "type": .string(value.typeName), "value": value.json]
    }

    private func startPractice(_ params: AIJSON, session: String) throws -> AIJSON {
        if let denial = linkDenial() { throw denial }
        if let denial = runStepDenial(session: session) { throw denial }
        let countdown = try seconds(params, "countdown", default: 3, range: Self.practiceCountdownRange)
        let autonomous = try seconds(params, "auto", default: 15, range: Self.practiceAutoRange)
        let teleop = try seconds(params, "teleop", default: 135, range: Self.practiceTeleopRange)
        if leaseGuard.activeLease != nil { throw AIDenial(code: .exceededLimit, reason: "lease_already_active") }
        let total = countdown + autonomous + Self.practiceDelaySeconds + teleop
        stateLock.lock()
        let target = verifiedDSTargetLocked()
        stateLock.unlock()
        // 一份租约覆盖全程：自动与手控两个模式都要在白名单里。先判策略、再判时长
        if let denial = gate.adjudicate(.practice(target: target), recordsActivity: false) { throw denial }
        if let denial = gate.adjudicate(.setMode(mode: .autonomous, target: target), recordsActivity: false) { throw denial }
        if let denial = gate.adjudicate(.setMode(mode: .teleop, target: target), recordsActivity: false) { throw denial }
        guard total <= gate.effectivePolicy.guardrails.maxEnableDurationSeconds else {
            throw AIDenial(code: .exceededLimit, reason: "enable_duration_exceeds_limit", missing: "maxEnableDurationSeconds")
        }
        _ = try arm(session: session, mode: .autonomous, duration: total, enableImmediately: false)
        var sequencer = PracticeSequencer(config: PracticeSequencer.Config(
            autoTime: autonomous, teleopTime: teleop, delayTime: Self.practiceDelaySeconds, startDelay: countdown))
        let started = sequencer.start()
        stateLock.lock()
        practice = sequencer
        practiceStartedAt = Self.monotonic()
        practiceElapsed = 0
        applyPracticeEventsLocked(started)
        stateLock.unlock()
        return statusJSON
    }

    /// 时序器的意图落到上层使能位上。必须在 stateLock 内调用。
    private func applyPracticeEventsLocked(_ events: [PracticeSequencer.Event]) {
        for event in events {
            switch event {
            case .enable:
                armed = true
                if let lease = leaseGuard.activeLease { armedLeaseID = lease.id }
            case .disable, .finished:
                armed = false
            case .entered, .aborted, .endgameWarning, .countdown:
                break
            }
        }
    }

    private func stopPractice() -> AIJSON {
        stateLock.lock()
        let active = practice != nil
        stateLock.unlock()
        guard active else { return ["stopped": false] }
        endControlOnQueue(.abortedByHuman, "practice_stopped")
        return ["stopped": true]
    }

    // MARK: run-step 引擎用的入口

    /// 占住试验位。同一时刻只有一个试验；它进行期间别的会话不能使能、改模式、注入输入、写 NT4。
    @discardableResult
    func reserveRunStep(session: String) throws -> UInt64 {
        try queue.sync {
            if let denial = linkDenial() { throw denial }
            stateLock.lock()
            defer { stateLock.unlock() }
            guard runStepOwner == nil else { throw AIDenial(code: .exceededLimit, reason: "run_step_in_progress") }
            nextRunStepGeneration &+= 1
            let generation = nextRunStepGeneration
            runStepOwner = RunStepOwner(session: session, generation: generation,
                                        linkGeneration: linkGeneration, cancellation: nil)
            return generation
        }
    }

    /// 只判不写：策略此刻允不允许这个试验使能。宿主在解析校验时长上限之前先问它——
    /// 档位本身不让控制时，拒绝说的是档位而不是时长（与 enable 同一条规矩）
    func checkRunStepPolicy(_ params: AIJSON) throws {
        try queue.sync {
            if let denial = linkDenial() { throw denial }
            let mode = try modeParam(params, default: .teleop)
            let duration = try requestedDuration(params)
            stateLock.lock()
            let target = verifiedDSTargetLocked()
            stateLock.unlock()
            if let denial = gate.adjudicate(.enable(mode: mode, target: target, duration: duration), recordsActivity: false) { throw denial }
            stateLock.lock()
            let estop = remoteEstop
            stateLock.unlock()
            if estop {
                let denial = AIDenial(code: .blockedBySafetyGate, reason: "robot_reports_estop")
                leaseGuard.noteRejection(denial)
                throw denial
            }
        }
    }

    /// 试验结束：属于这个会话与代际的使能立即收尾，自有输入无条件归零，试验位放开。幂等。
    /// 如果停止已经落在登记上（或已按持有者收尾走过 endControl），把它交给引擎，正常收尾不能覆盖先到的停止原因。
    @discardableResult
    func finishRunStep(session: String, generation: UInt64, code: AIErrorCode?, reason: String) -> AIDenial? {
        queue.sync {
            stateLock.lock()
            guard let owner = runStepOwner, owner.session == session, owner.generation == generation else {
                stateLock.unlock()
                return nil
            }
            let cancellation = owner.cancellation
            let ownerWrapUp = owner.ownerWrapUp
            stateLock.unlock()
            let lease = leaseGuard.activeLease
            // 外部停止或持有者自己收尾已经走过 endControl；这里不重复撤租、补帧或写审计。尚未收尾的登记在这里收尾。
            if cancellation == nil, ownerWrapUp == nil, lease?.session == session || lease == nil {
                endControlOnQueue(code, reason)
            }
            if lease == nil || lease?.session == session { arbitrator.clear() }
            stateLock.lock()
            if runStepOwner?.session == session, runStepOwner?.generation == generation { runStepOwner = nil }
            stateLock.unlock()
            return cancellation
        }
    }

    func armForRunStep(session: String, generation: UInt64, mode: AIRobotMode, duration: TimeInterval) throws -> AILeaseGuard.Lease {
        try queue.sync {
            stateLock.lock()
            let denial = runStepInactiveDenialLocked(session: session, generation: generation)
            stateLock.unlock()
            if let denial { throw denial }
            let lease = try arm(session: session, mode: mode, duration: duration)
            stateLock.lock()
            if runStepOwner?.session == session, runStepOwner?.generation == generation {
                runStepOwner?.armedLeaseID = lease.id
            }
            stateLock.unlock()
            return lease
        }
    }

    /// 试验已使能且租约是它自己的，持有者不带原因自己收尾：endControl 已做完失能、释放租约与审计，
    /// 把正常收尾原因交给引擎出无错误码的终帧（引擎据此直接 finish，不再走租约丢失分支）。
    func runStepOwnerWrapUp(session: String, generation: UInt64) -> String? {
        queue.sync {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard let owner = runStepOwner, owner.session == session, owner.generation == generation,
                  owner.cancellation == nil else { return nil }
            return owner.ownerWrapUp
        }
    }

    /// 死人开关：续约晚了或租约已经不在，返回它怎么结束的。
    func renewForRunStep(leaseID: Int64, session: String, generation: UInt64) -> AIDenial? {
        queue.sync {
            settleLeaseEvents()
            stateLock.lock()
            let inactive = runStepInactiveDenialLocked(session: session, generation: generation)
            stateLock.unlock()
            if let inactive { return inactive }
            switch leaseGuard.renew(leaseID: leaseID, session: session) {
            case .success:
                return nil
            case .failure(let denial):
                // 租约是被控制面收走的（急停、失联、另一个会话的 disable）：说清楚它是怎么结束的，
                // 而不是守卫那句「不认识这个租约」
                if denial.reason == "unknown_lease", let ending = lastEnding, ending.leaseID == leaseID {
                    return AIDenial(code: ending.code ?? .timeoutAutoDisabled, reason: ending.reason)
                }
                return denial
            }
        }
    }

    func applyRunStepInput(_ input: AIControlInput, session: String, generation: UInt64) throws {
        try queue.sync {
            stateLock.lock()
            let denial = runStepInactiveDenialLocked(session: session, generation: generation)
            let wrappingUp = runStepOwner?.session == session && runStepOwner?.generation == generation
                && runStepOwner?.ownerWrapUp != nil
            stateLock.unlock()
            if let denial { throw denial }
            // 持有者自停已完成失能、清输入与撤租（#427），终帧前收尾窗口内不再接受尾拍写入（#495）
            if wrappingUp { throw AIDenial(code: .abortedByStopRequest, reason: "run_step_not_active") }
            try applyInput(input)
        }
    }

    /// 只判不写：策略此刻允不允许往这个主题写。run-step 在使能之前用它把 t=0 要写的阶跃先过一遍门。
    func checkNTWrite(topic: String) throws {
        guard AIPolicy.isValidTopicName(topic) else { throw AIDenial(code: .invalidArgument, reason: "invalid_topic") }
        stateLock.lock()
        let client = nt4
        stateLock.unlock()
        guard let client, client.isConnected, let target = client.currentTarget else {
            throw AIDenial(code: .notConnected, reason: "nt4_not_connected")
        }
        if let denial = gate.adjudicate(.nt4Write(topic: topic, target: target)) { throw denial }
    }

    /// 几个主题此刻的最新值；没公告过或没收到过值的给 .null。
    func latestNTValues(_ topics: [String]) -> [AIJSON] {
        stateLock.lock()
        let client = nt4
        stateLock.unlock()
        return topics.map { client?.get(topic: $0)?.value.plainJSON ?? .null }
    }

    /// 一个槽位此刻实际送往机器人的第一根轴（已限幅；过期或被打断时为 nil）。
    func appliedAxis(slot: Int) -> Double? {
        let stick = arbitrator.current()[slot]
        return stick.isNeutral ? nil : stick.axes.first
    }

    struct Probe {
        var leaseAlive = false
        var ending: AIControlEnding?
        var connected = false
        var remoteEstop = false
        var robotEnabled = false
        var batteryVolts: Double?
    }

    /// 试验每一拍看一眼的东西：租约还在不在、链路通不通、机器人此刻的状态。
    func probe(leaseID: Int64) -> Probe {
        leaseGuard.pollDue()
        stateLock.lock()
        defer { stateLock.unlock() }
        return Probe(leaseAlive: leaseGuard.activeLease?.id == leaseID, ending: lastEnding, connected: commConnected,
                     remoteEstop: remoteEstop, robotEnabled: robotEnabledReported, batteryVolts: batteryVolts)
    }

    // MARK: 观测

    #if DEBUG
    /// 当前挂接代际（测试用）。
    public var linkGenerationForTest: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return linkGeneration
    }

    /// 冒充某一代控制环送来一个事件（测试用）：上一轮的事件要在这里被丢弃。
    public func receiveForTest(_ event: DSClient.Event, generation: UInt64) {
        receive(event, generation: generation)
    }
    #endif

    public var isAttached: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return endpoint != nil
    }

    public var attachedEndpoint: AIControlEndpoint? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return endpoint
    }

    /// 机器人侧的 NT4 连接：宿主的只读方法（nt.list / get / watch）读的就是它。没挂目标时为 nil。
    public var nt4Client: NT4Client? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return nt4
    }

    /// 挂着的仿真器的被控对象种类；没挂或挂的是外部仿真器时为 nil。
    public var plantKind: AISimPlantKind? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return simulatorKind
    }

    public var embeddedSimulator: AISimRobot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return simulator
    }

    public var ending: AIControlEnding? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastEnding
    }

    /// 此刻送往机器人的使能位（与控制环快照同一个算法）。
    public var isRobotEnabled: Bool {
        leaseGuard.pollDue()
        stateLock.lock()
        defer { stateLock.unlock() }
        return endpoint != nil && isLiveLocked(lease: leaseGuard.activeLease)
    }

    public var statusJSON: AIJSON {
        stateLock.lock()
        defer { stateLock.unlock() }
        return statusLocked()
    }

    private func statusLocked() -> AIJSON {
        let summary = leaseGuard.summary()
        let lease = summary.activeLease
        var object: [String: AIJSON] = [:]
        if let endpoint {
            var simulator: [String: AIJSON] = ["mode": .string(simulatorMode), "endpoint": endpoint.json]
            if let simulatorKind { simulator["plant"] = .string(simulatorKind.rawValue) }
            if let simulatorSeed { simulator["seed"] = .int(Int64(bitPattern: simulatorSeed)) }
            object["simulator"] = .object(simulator)
        } else {
            object["simulator"] = .null
        }
        object["robot"] = [
            "connected": .bool(commConnected),
            "host": commHost.map { .string($0) } ?? .null,
            "batteryVolts": batteryVolts.map { .double(($0 * 100).rounded() / 100) } ?? .null,
            "estopReported": .bool(remoteEstop),
            "brownoutReported": .bool(brownoutReported),
            "enabledReported": .bool(robotEnabledReported),
            "robotCode": .bool(robotCodePresent),
        ]
        object["control"] = [
            "enabled": .bool(endpoint != nil && isLiveLocked(lease: lease)),
            "requested": .bool(armed),
            "mode": .string(Self.modeName(wireModeLocked())),
            "practiceActive": .bool(practice != nil),
            "runStepActive": .bool(runStepOwner != nil),
            "virtualInput": arbitrator.current().json,
        ]
        object["lease"] = lease.map { $0.json } ?? .null
        object["leaseSecondsRemaining"] = summary.leaseSecondsRemaining.map { .double($0) } ?? .null
        object["hardStopSecondsRemaining"] = summary.hardStopSecondsRemaining.map { .double($0) } ?? .null
        if let practice {
            object["practice"] = [
                "phase": .string(practice.phase.displayName),
                "remainingS": .double(AILeaseGuard.rounded(practice.remaining)),
                "elapsedS": .double(AILeaseGuard.rounded(practiceElapsed)),
            ]
        } else {
            object["practice"] = .null
        }
        object["lastEnd"] = lastEnding?.json ?? .null
        return .object(object)
    }

    /// 机器人控制台缓冲的最后 n 行，每行一个 AIUntrustedData。进程内仿真器没有 TCP 控制台，恒为空。
    public func consoleTail(lines: Int) -> [AIJSON] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return console.suffix(max(1, min(lines, console.count))).map {
            AIUntrustedData($0.text, source: $0.error ? .robotConsoleStderr : .robotConsoleStdout).json
        }
    }

    // MARK: 参数与杂项

    private func modeParam(_ params: AIJSON, default fallback: AIRobotMode? = nil) throws -> AIRobotMode {
        let value = params["mode"]
        if case .null = value {
            guard let fallback else { throw AIDenial(code: .invalidArgument, reason: "mode_required") }
            return fallback
        }
        // 练习赛不是一个可以设的模式：它由 practice.start 按时序自己切
        guard let text = value.stringValue, let mode = AIRobotMode(rawValue: text), mode != .practice else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_mode")
        }
        return mode
    }

    private func integer(_ params: AIJSON, _ key: String, default fallback: Int64, range: ClosedRange<Int64>) throws -> Int64 {
        let value = params[key]
        if case .null = value { return fallback }
        guard let number = value.intValue, range.contains(number) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_\(Self.identifier(key))")
        }
        return number
    }

    private func seconds(_ params: AIJSON, _ key: String, default fallback: Double, range: ClosedRange<Double>) throws -> Double {
        let value = params[key]
        if case .null = value { return fallback }
        guard let number = Self.number(value), number.isFinite, range.contains(number) else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_\(Self.identifier(key))")
        }
        return number
    }

    static func number(_ value: AIJSON) -> Double? {
        value.doubleValue ?? value.intValue.map { Double($0) }
    }

    /// 原因标识里的键名：驼峰转下划线、全部小写（durationSeconds → duration_seconds）。
    static func identifier(_ key: String) -> String {
        var result = ""
        for character in key {
            if character.isUppercase, !result.isEmpty { result.append("_") }
            result.append(contentsOf: character.lowercased())
        }
        return result
    }

    /// 嵌套参数对象里第一个不在白名单上的键造成的拒绝；键都认识时为 nil。
    /// 与 IPC 请求顶层（AIIPCProtocol.handle）同一口径：INVALID_ARGUMENT / unknown_parameter，报出的键名转义并截到 128 字节。
    /// 键名排序后取第一个，同一个对象夹带几个键时每次报的都是同一个。
    static func unknownParameter(_ object: [String: AIJSON], allowed: Set<String>) -> AIDenial? {
        guard let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) else { return nil }
        return AIDenial(code: .invalidArgument, reason: "unknown_parameter",
                        data: ["parameter": .string(AIUntrustedData.sanitizedText(unknown, maximumBytes: 128))])
    }

    static func modeName(_ mode: NIMode) -> String {
        switch mode {
        case .teleoperated: return "teleop"
        case .autonomous: return "autonomous"
        case .test: return "test"
        }
    }

    static func monotonic() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private static func connectCode(_ failure: NT4Client.Failure) -> AIErrorCode {
        if case .denied(let denial) = failure { return denial.code }
        return .notConnected
    }

    private static func connectReason(_ failure: NT4Client.Failure) -> String {
        switch failure {
        case .denied(let denial): return denial.reason
        case .invalidArgument(let reason): return reason
        case .timeout(let reason): return reason
        case .transport(let reason): return reason
        default: return "nt4_connect_failed"
        }
    }

    func auditWriteFailed() {
        endForSafety(.unavailable, "audit_log_write_failed")
    }

    private func appendAudit(session: String, action: String, parameters: AIJSON = .null, decision: AIAuditDecision,
                             errorCode: AIErrorCode? = nil, reason: String? = nil) {
        if audit?.append(session: session, action: action, parameters: parameters, decision: decision,
                         errorCode: errorCode, reason: reason) == false {
            auditWriteFailed()
        }
    }

    private func appendEvent(_ event: AILeaseGuard.Event) {
        appendAudit(session: "-", action: "lease.event", parameters: AIIPC.eventJSON(event), decision: .event,
                    errorCode: AIIPC.eventCode(event), reason: AIIPC.eventName(event))
    }
}

extension NT4Client.Value {
    /// nt.set 与 run-step 认得的类型名（与 NT4 的公告类型名一致）。
    public static let writableTypeNames: Set<String> = [
        "boolean", "double", "int", "float", "string", "raw", "boolean[]", "double[]", "int[]", "float[]", "string[]",
    ]
}
