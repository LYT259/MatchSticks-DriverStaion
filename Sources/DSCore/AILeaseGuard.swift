import Foundation

// MARK: - 租约、空闲撤权与重试熔断（AI CLI Phase 1 内核安全引擎，ADR-0022）
//
// 使能不是「点一下就一直开」，而是一份有期限的租约：
// - AI 必须周期性续约（死人开关），续晚了自动失能；
// - 单次使能到时长上限自动结束；
// - 长时间没有任何指令，权限自动降回 Read-Only 或 Off；
// - 短时间内反复撞权限或安全门会触发熔断，冷却期内一律 RATE_LIMITED。
//
// 这一层的全部时间都来自注入的单调时钟。测试用手动时钟推进，没有任何真实等待。
// 本层只做判定并把事件排队；「立刻发失能帧」由宿主取出事件后完成，这里不接触 DSClient。

/// 单调时钟：只读秒数，只增不减。
public protocol AIMonotonicClock: Sendable {
    func now() -> TimeInterval
}

/// 系统单调时钟，生产用。
public struct AISystemMonotonicClock: AIMonotonicClock {
    public init() {}

    public func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}

/// 手动时钟，测试用：推进多少走多少。
public final class AIManualClock: AIMonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval

    public init(startAt: TimeInterval = 0) {
        value = startAt
    }

    public func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    public func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard seconds.isFinite, seconds > 0 else { return }
        value += seconds
    }
}

/// 把注入时钟的读数钳成只增不减：时钟回退或返回非有限值时沿用上一次的读数。
struct AIMonotonicTracker {
    private var last: TimeInterval?

    mutating func read(_ clock: any AIMonotonicClock) -> TimeInterval {
        let value = clock.now()
        guard value.isFinite else { return last ?? 0 }
        if let last, value < last { return last }
        last = value
        return value
    }
}

public final class AILeaseGuard: @unchecked Sendable {
    /// 熔断与空闲撤权的可调参数，测试里可以缩短。
    public struct Timing: Sendable, Equatable {
        /// 重试风暴的统计窗口，秒
        public var breakerWindow: TimeInterval = 10
        /// 窗口内超过这么多次拒绝就熔断
        public var breakerThreshold: Int = 5
        /// 熔断后的冷却时长，秒
        public var breakerCooldown: TimeInterval = 30
        /// 空闲撤权降到哪一档，只能是 Off 或 Read-Only
        public var idleRevokeTarget: AIPermissionLevel = .readOnly
        public init() {}

        var normalized: Timing {
            var copy = self
            copy.breakerWindow = AIGuardrails.sanitized(breakerWindow, fallback: 10, within: 0.1...3_600)
            copy.breakerCooldown = AIGuardrails.sanitized(breakerCooldown, fallback: 30, within: 0.1...86_400)
            copy.breakerThreshold = max(1, breakerThreshold)
            copy.idleRevokeTarget = (idleRevokeTarget == .off || idleRevokeTarget == .readOnly) ? idleRevokeTarget : .readOnly
            return copy
        }
    }

    /// 一份使能租约。
    public struct Lease: Sendable, Equatable {
        public let id: Int64
        public let session: String
        public let mode: AIRobotMode
        public let target: String
        public let targetLoopback: Bool
        public let startedAt: TimeInterval
        public var renewalDeadline: TimeInterval
        public let hardStopAt: TimeInterval
        public let requestedDuration: TimeInterval

        public var json: AIJSON {
            return [
                "id": .int(id),
                "mode": .string(mode.rawValue),
                "target": .string(target),
                "startedAt": .double(AILeaseGuard.rounded(startedAt)),
                "renewalDeadline": .double(AILeaseGuard.rounded(renewalDeadline)),
                "hardStopAt": .double(AILeaseGuard.rounded(hardStopAt)),
                "requestedDuration": .double(requestedDuration),
            ]
        }
    }

    /// 宿主需要响应的状态变化。三种租约结束事件都意味着「立即失能」。
    public enum Event: Sendable, Equatable {
        /// 续约超时（死人开关）
        case leaseExpired(leaseID: Int64, session: String)
        /// 单次使能到达时长上限
        case leaseMaxDurationReached(leaseID: Int64, session: String)
        /// 租约被主动释放
        case leaseReleased(leaseID: Int64, session: String)
        /// 租约被撤销：人工收紧策略、暂停、切断，或新策略不再允许这次使能
        case leaseRevoked(leaseID: Int64, session: String, code: AIErrorCode)
        case idleRevoked(from: AIPermissionLevel, to: AIPermissionLevel)
        case breakerTripped(until: TimeInterval, rejections: Int)
        case breakerCooldownEnded
        case breakerReset
    }

    /// 给 status 与桌面端看的租约摘要。
    public struct Summary: Sendable, Equatable {
        public var configuredLevel: AIPermissionLevel
        public var effectiveLevel: AIPermissionLevel
        public var idleDowngraded: Bool
        public var activeLease: Lease?
        public var leaseSecondsRemaining: Double?
        public var hardStopSecondsRemaining: Double?
        /// 空闲撤权倒计时。计时器不在走时为 nil，json 里省略这个键（ADR-0025：缺少倒计时表示该计时器未启用）。
        public var idleSecondsRemaining: Double?
        public var breakerCoolingSecondsRemaining: Double?
        public var breakerRejectionsInWindow: Int

        public init(configuredLevel: AIPermissionLevel, effectiveLevel: AIPermissionLevel, idleDowngraded: Bool,
                    activeLease: Lease?, leaseSecondsRemaining: Double?, hardStopSecondsRemaining: Double?,
                    idleSecondsRemaining: Double?, breakerCoolingSecondsRemaining: Double?, breakerRejectionsInWindow: Int) {
            self.configuredLevel = configuredLevel
            self.effectiveLevel = effectiveLevel
            self.idleDowngraded = idleDowngraded
            self.activeLease = activeLease
            self.leaseSecondsRemaining = leaseSecondsRemaining
            self.hardStopSecondsRemaining = hardStopSecondsRemaining
            self.idleSecondsRemaining = idleSecondsRemaining
            self.breakerCoolingSecondsRemaining = breakerCoolingSecondsRemaining
            self.breakerRejectionsInWindow = breakerRejectionsInWindow
        }

        public var json: AIJSON {
            var object: [String: AIJSON] = [
                "configuredLevel": .string(configuredLevel.rawValue),
                "effectiveLevel": .string(effectiveLevel.rawValue),
                "idleDowngraded": .bool(idleDowngraded),
                "breakerRejectionsInWindow": .int(Int64(breakerRejectionsInWindow)),
            ]
            if let activeLease { object["activeLease"] = activeLease.json }
            if let leaseSecondsRemaining { object["leaseSecondsRemaining"] = .double(leaseSecondsRemaining) }
            if let hardStopSecondsRemaining { object["hardStopSecondsRemaining"] = .double(hardStopSecondsRemaining) }
            if let idleSecondsRemaining { object["idleSecondsRemaining"] = .double(idleSecondsRemaining) }
            if let breakerCoolingSecondsRemaining {
                object["breakerCoolingSecondsRemaining"] = .double(breakerCoolingSecondsRemaining)
            }
            return .object(object)
        }
    }

    private let lock = NSLock()
    private let clock: any AIMonotonicClock
    private let timing: Timing
    private var tracker = AIMonotonicTracker()
    private var policy: AIPolicy
    private var lease: Lease?
    private var nextLeaseID: Int64 = 1
    private var lastActivityAt: TimeInterval
    private var idleDowngraded = false
    private var rejectionTimes: [TimeInterval] = []
    private var coolingUntil: TimeInterval?
    /// 熔断过一次之后置位，直到出现一条被接受的指令才复位：半开期间再被拒一次就立刻重新熔断
    private var breakerArmed = false
    private var pendingEvents: [Event] = []

    public init(policy: AIPolicy = .default, clock: any AIMonotonicClock = AISystemMonotonicClock(),
                timing: Timing = Timing()) {
        self.policy = policy
        self.clock = clock
        self.timing = timing.normalized
        let start = self.tracker.read(clock)
        lastActivityAt = start
    }

    public var configuredLevel: AIPermissionLevel {
        lock.lock()
        defer { lock.unlock() }
        return policy.level
    }

    /// 空闲撤权之后实际生效的档位。
    public var effectiveLevel: AIPermissionLevel {
        lock.lock()
        defer { lock.unlock() }
        return effectiveLevelLocked
    }

    public var activeLease: Lease? {
        lock.lock()
        defer { lock.unlock() }
        return lease
    }

    // MARK: 申请、续约、释放

    /// 申请一份使能租约。策略判定、人工审批、现有 SafetyGate 三道门都过才发。
    ///
    /// - approved: 人工审批已经通过（Phase 3 的审批队列接入后才有真值）。
    /// - safety: 此刻的安全门状态，判定仍以 SafetyGate.evaluateEnable 为准。
    public func requestLease(session: String, mode: AIRobotMode, target: AIPolicyTarget, duration: TimeInterval,
                             approved: Bool = false, safety: SafetyGate.State) -> Result<Lease, AIDenial> {
        guard !session.isEmpty, session.utf8.count <= 128 else {
            return .failure(AIDenial(code: .invalidArgument, reason: "invalid_session"))
        }
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        if let until = coolingUntil, now < until {
            return .failure(AIDenial(code: .rateLimited, reason: "circuit_breaker_cooldown"))
        }
        _ = expireLeaseLocked(now)
        switch effectivePolicyLocked().evaluate(.enable(mode: mode, target: target, duration: duration)) {
        case .denied(let denial):
            pendingEvents += recordRejectionLocked(now, denial: denial)
            return .failure(denial)
        case .requiresApproval(let request):
            guard approved else {
                return .failure(AIDenial(code: .rejectedByApproval, reason: request.reason))
            }
        case .allowed:
            break
        }
        if case .deny = SafetyGate.evaluateEnable(safety) {
            let denial = AIDenial(code: .blockedBySafetyGate,
                                  reason: AILeaseGuard.safetyGateReason(safety) ?? "safety_gate")
            pendingEvents += recordRejectionLocked(now, denial: denial)
            return .failure(denial)
        }
        if lease != nil {
            return .failure(AIDenial(code: .exceededLimit, reason: "lease_already_active"))
        }
        let guardrails = effectivePolicyLocked().guardrails
        let hardStop = now + min(duration, guardrails.maxEnableDurationSeconds)
        let granted = Lease(id: nextLeaseID, session: session, mode: mode, target: target.host,
                            targetLoopback: target.verifiedLoopback, startedAt: now,
                            renewalDeadline: min(now + guardrails.leaseIntervalSeconds, hardStop),
                            hardStopAt: hardStop, requestedDuration: duration)
        nextLeaseID += 1
        lease = granted
        noteActivityLocked(now)
        return .success(granted)
    }

    /// 续约（死人开关）。续晚了或已经到时长上限，租约当场结束并返回 TIMEOUT_AUTO_DISABLED。
    public func renew(leaseID: Int64, session: String) -> Result<Lease, AIDenial> {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        guard let current = lease, current.id == leaseID, current.session == session else {
            return .failure(AIDenial(code: .invalidArgument, reason: "unknown_lease"))
        }
        if let denial = expireLeaseLocked(now) { return .failure(denial) }
        var renewed = current
        renewed.renewalDeadline = min(now + effectivePolicyLocked().guardrails.leaseIntervalSeconds, current.hardStopAt)
        lease = renewed
        noteActivityLocked(now)
        return .success(renewed)
    }

    /// 主动释放租约。只有持有它的会话能释放。
    @discardableResult
    public func release(leaseID: Int64, session: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        guard let current = lease, current.id == leaseID, current.session == session else { return false }
        lease = nil
        pendingEvents.append(.leaseReleased(leaseID: current.id, session: current.session))
        noteActivityLocked(now)
        return true
    }

    /// 撤销当前租约：人工暂停、切断或收紧策略时由宿主调用。
    public func revokeLease(code: AIErrorCode = .abortedByHuman) {
        lock.lock()
        defer { lock.unlock() }
        revokeLeaseLocked(code: code)
    }

    // MARK: 时间推进

    /// 时间驱动的状态推进，宿主定期调用：租约到期、到达时长上限、空闲撤权、熔断冷却结束。
    public func pollDue() {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        _ = expireLeaseLocked(now)
        if let until = coolingUntil, now >= until {
            coolingUntil = nil
            pendingEvents.append(.breakerCooldownEnded)
        }
        if idleRevokeArmedLocked, now - lastActivityAt >= policy.guardrails.idleRevokeSeconds {
            idleDowngraded = true
            pendingEvents.append(.idleRevoked(from: policy.level, to: timing.idleRevokeTarget))
        }
    }

    /// 取出走这一刻以来积压的事件。
    public func drainEvents() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        let events = pendingEvents
        pendingEvents.removeAll()
        return events
    }

    // MARK: 熔断与空闲

    /// 任意一条被接受的指令。刷新空闲计时；熔断器半开期间的第一条成功指令让它复位。
    public func noteActivity() {
        lock.lock()
        defer { lock.unlock() }
        noteActivityLocked(tracker.read(clock))
    }

    /// 记一次拒绝。只有权限拒绝与安全门拒绝计入重试风暴。
    public func noteRejection(_ denial: AIDenial) {
        guard denial.code == .deniedByPolicy || denial.code == .blockedBySafetyGate else { return }
        lock.lock()
        defer { lock.unlock() }
        pendingEvents += recordRejectionLocked(tracker.read(clock), denial: denial)
    }

    /// 宿主应用人工策略更新的结果。空闲降级标记同时清掉，空闲计时从头算。
    public func applyPolicy(_ newPolicy: AIPolicy, requiredActions: [AIPolicyRequiredAction] = []) {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        policy = newPolicy
        idleDowngraded = false
        lastActivityAt = now
        if requiredActions.contains(.revokeLeases) {
            revokeLeaseLocked(code: .deniedByPolicy)
        } else if let current = lease {
            // 更新后的策略不再允许这次使能：同样撤销
            let target = AIPolicyTarget(host: current.target, verifiedLoopback: current.targetLoopback, rejection: nil)
            let again = newPolicy.evaluate(.enable(mode: current.mode, target: target, duration: current.requestedDuration))
            if again.denial != nil { revokeLeaseLocked(code: .deniedByPolicy) }
        }
    }

    /// 只读摘要。不改变任何状态；到期的租约由 pollDue 处理。
    /// idleSecondsRemaining 只在空闲撤权计时器真的在走时才有值（#397）：Off、Read-Only 这类不高于撤权落点的档位，
    /// 持有租约或已经降级时都是 nil，快照里不出现这个键，宿主与界面不该凭空画一个倒计时。
    public func summary() -> Summary {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        var leaseRemaining: Double?
        var hardStopRemaining: Double?
        var idleRemaining: Double?
        if let current = lease {
            leaseRemaining = Self.rounded(current.renewalDeadline - now)
            hardStopRemaining = Self.rounded(current.hardStopAt - now)
        } else if idleRevokeArmedLocked {
            idleRemaining = Self.rounded(policy.guardrails.idleRevokeSeconds - (now - lastActivityAt))
        }
        let coolingRemaining = coolingUntil.map { Self.rounded($0 - now) }
        let inWindow = rejectionTimes.filter { now - $0 <= timing.breakerWindow }.count
        return Summary(configuredLevel: policy.level, effectiveLevel: effectiveLevelLocked, idleDowngraded: idleDowngraded,
                       activeLease: lease, leaseSecondsRemaining: leaseRemaining,
                       hardStopSecondsRemaining: hardStopRemaining, idleSecondsRemaining: idleRemaining,
                       breakerCoolingSecondsRemaining: coolingRemaining, breakerRejectionsInWindow: inWindow)
    }

    // MARK: 内部

    /// 与 SafetyGate.evaluateEnable 同序，把安全门的拒绝映射成稳定的机器标识。判定本身仍以 SafetyGate 为准。
    public static func safetyGateReason(_ state: SafetyGate.State) -> String? {
        if state.remoteEstopReported { return "robot_reports_estop" }
        if state.estopEngaged { return "estop_engaged" }
        if !state.commConnected { return "not_connected" }
        if !state.watchdogHealthy { return "watchdog_unhealthy" }
        if !state.globalEstopReady { return "global_estop_not_ready" }
        return nil
    }

    static func rounded(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (max(0, value) * 1000).rounded() / 1000
    }

    private var effectiveLevelLocked: AIPermissionLevel {
        if idleDowngraded, timing.idleRevokeTarget < policy.level { return timing.idleRevokeTarget }
        return policy.level
    }

    /// 空闲撤权计时器此刻在不在走：没有租约、还没降过级、配置档位高于撤权落点。
    /// pollDue 按它决定要不要降级，summary 按它决定要不要下发 idleSecondsRemaining（#397），两处共用这一个判据。
    /// 落点按 timing.idleRevokeTarget 的真实值比，不写死成 Read-Only：落点是 Off 时 Read-Only 档同样在撤权范围内。
    private var idleRevokeArmedLocked: Bool {
        lease == nil && !idleDowngraded && policy.level > timing.idleRevokeTarget
    }

    private func effectivePolicyLocked() -> AIPolicy {
        var effective = policy
        effective.level = effectiveLevelLocked
        return effective
    }

    /// 租约到点了就结束它，返回给调用方的拒绝原因。
    private func expireLeaseLocked(_ now: TimeInterval) -> AIDenial? {
        guard let current = lease else { return nil }
        if now >= current.hardStopAt {
            lease = nil
            pendingEvents.append(.leaseMaxDurationReached(leaseID: current.id, session: current.session))
            return AIDenial(code: .timeoutAutoDisabled, reason: "enable_duration_limit_reached")
        }
        if now >= current.renewalDeadline {
            lease = nil
            pendingEvents.append(.leaseExpired(leaseID: current.id, session: current.session))
            return AIDenial(code: .timeoutAutoDisabled, reason: "lease_renewal_overdue")
        }
        return nil
    }

    private func revokeLeaseLocked(code: AIErrorCode) {
        guard let current = lease else { return }
        lease = nil
        pendingEvents.append(.leaseRevoked(leaseID: current.id, session: current.session, code: code))
    }

    private func noteActivityLocked(_ now: TimeInterval) {
        lastActivityAt = now
        // 冷却期还没结束时收到成功指令，不算熔断器恢复的证据
        if breakerArmed, coolingUntil.map({ now >= $0 }) ?? true {
            breakerArmed = false
            rejectionTimes.removeAll()
            pendingEvents.append(.breakerReset)
        }
    }

    private func recordRejectionLocked(_ now: TimeInterval, denial: AIDenial) -> [Event] {
        // 冷却期内的拒绝不再累计，也不顺延冷却
        if let until = coolingUntil {
            if now < until { return [] }
            // 冷却到点但 pollDue 还没跑：在这里收尾，状态与事件保持一致
            coolingUntil = nil
            pendingEvents.append(.breakerCooldownEnded)
        }
        guard denial.code.isCountedByBreaker else { return [] }
        if breakerArmed {
            // 半开：冷却结束后的第一条请求又被拒，立刻重新熔断
            return [tripBreakerLocked(now, rejections: 1)]
        }
        rejectionTimes.append(now)
        rejectionTimes.removeAll { now - $0 > timing.breakerWindow }
        if rejectionTimes.count > timing.breakerThreshold {
            return [tripBreakerLocked(now, rejections: rejectionTimes.count)]
        }
        return []
    }

    private func tripBreakerLocked(_ now: TimeInterval, rejections: Int) -> Event {
        coolingUntil = now + timing.breakerCooldown
        breakerArmed = true
        rejectionTimes.removeAll()
        return .breakerTripped(until: coolingUntil ?? now, rejections: rejections)
    }
}

extension AIErrorCode {
    /// 重试风暴只统计这两类拒绝：它们说明 AI 在反复要求它没有的权限。
    var isCountedByBreaker: Bool {
        self == .deniedByPolicy || self == .blockedBySafetyGate
    }
}
