import Foundation

// MARK: - 虚拟手柄输入仲裁（AI CLI Phase 1 内核安全引擎，ADR-0022）
//
// AI 注入的摇杆轴、按键、POV 先进这里，宿主每一帧都从 current() 取「此刻可以送往 DSClient 的值」：
// - 每次读取都按生效中的策略重新硬裁剪；策略收紧后，之前注入的值立即按新限幅甚至归零；
// - 每次注入都带一个很短的 TTL，到期自动归零，AI 卡住不会留下一直压着的轴；
// - 人工优先：实体手柄有有效输入、人工暂停、急停或切断，任一发生就立即归零全部 AI 虚拟输入，
//   之后 AI 的注入一律被拒绝，直到宿主报告干扰消失。急停与切断是锁存的，只有宿主确认后才解除。

/// 一个手柄槽位的虚拟状态。
public struct AIVirtualJoystick: Sendable, Equatable {
    public static let maximumAxes = 12
    public static let maximumPOVs = 12
    public static let neutral = AIVirtualJoystick()

    public var axes: [Double]
    /// 第 n 位是按钮 n+1，最多 64 个
    public var buttons: UInt64
    /// 角度 0...359，-1 表示未按
    public var povs: [Int32]

    public init(axes: [Double] = [], buttons: UInt64 = 0, povs: [Int32] = []) {
        self.axes = axes
        self.buttons = buttons
        self.povs = povs
    }

    public var isNeutral: Bool {
        buttons == 0 && axes.allSatisfy { $0 == 0 } && povs.allSatisfy { $0 == -1 }
    }

    /// 合法的 POV 角度原样保留，其余（包括越界值）一律当作未按。
    public static func sanitizedPOV(_ value: Int32) -> Int32 {
        (0...359).contains(value) ? value : -1
    }
}

/// 六个槽位的整体虚拟输入状态。
public struct AIVirtualInputState: Sendable, Equatable {
    public static let slotCount = 6
    public static let neutral = AIVirtualInputState()

    public private(set) var slots: [AIVirtualJoystick]

    public init(slots: [AIVirtualJoystick] = []) {
        var padded = Array(slots.prefix(AIVirtualInputState.slotCount))
        while padded.count < AIVirtualInputState.slotCount { padded.append(.neutral) }
        self.slots = padded
    }

    public subscript(slot: Int) -> AIVirtualJoystick {
        slots.indices.contains(slot) ? slots[slot] : .neutral
    }

    public var isNeutral: Bool { slots.allSatisfy { $0.isNeutral } }

    public var json: AIJSON {
        var items: [AIJSON] = []
        for (index, joystick) in slots.enumerated() where !joystick.isNeutral {
            items.append([
                "slot": .int(Int64(index)),
                "axes": .array(joystick.axes.map { .double($0) }),
                "buttons": .string(String(joystick.buttons, radix: 16)),
                "povs": .array(joystick.povs.map { .int(Int64($0)) }),
            ])
        }
        return ["neutral": .bool(isNeutral), "activeSlots": .array(items)]
    }
}

public final class AIInputArbitrator: @unchecked Sendable {
    /// 打断 AI 输入的人工事件。
    public enum HumanInterruptionKind: String, Sendable, CaseIterable {
        /// 实体手柄产生了有效输入
        case physicalInput
        /// 人工暂停
        case humanPause
        /// 人工急停：置位即锁存
        case estop
        /// 一键切断 AI：置位即锁存
        case cutOff

        /// 锁存型事件不会因为信号消失而自动解除，必须由宿主确认后清除。
        public var isLatched: Bool { self == .estop || self == .cutOff }

        /// 多个事件同时存在时报告哪一个。急停最先。
        public static let priorityOrder: [HumanInterruptionKind] = [.estop, .cutOff, .humanPause, .physicalInput]
    }

    /// 一次注入请求的结果。
    public enum Outcome: Sendable, Equatable {
        case applied
        case denied(AIDenial)
        /// 被人工事件打断：没有注入，全部 AI 虚拟输入已归零
        case interrupted(HumanInterruptionKind)
    }

    /// 当前生效的人工打断。
    public struct Interruption: Sendable, Equatable {
        public var kind: HumanInterruptionKind
        public var since: TimeInterval
    }

    public static let defaultInputTTL: TimeInterval = 0.5
    /// TTL 再怎么配置也不会超过这个值
    public static let maximumInputTTL: TimeInterval = 2

    private let lock = NSLock()
    private let policyProvider: () -> AIPolicy
    private let targetProvider: () -> AIPolicyTarget
    private let clock: any AIMonotonicClock
    private let inputTTL: TimeInterval
    private var tracker = AIMonotonicTracker()
    /// AI 注入的原始值（未裁剪），读取时才按当下的策略裁剪
    private var stored: [AIVirtualJoystick?]
    private var expiresAt: [TimeInterval?]
    private var activeKinds: [HumanInterruptionKind] = []
    private var since: [HumanInterruptionKind: TimeInterval] = [:]

    /// - policyProvider: 返回此刻生效的策略。
    /// - targetProvider: 返回 DS 当前连接目标的核验结果。没有连接时返回空主机名，注入会被拒绝。
    ///   两个闭包由宿主保证线程安全，且不得回头调用本对象。
    public init(policy: @escaping () -> AIPolicy, target: @escaping () -> AIPolicyTarget,
                clock: any AIMonotonicClock = AISystemMonotonicClock(), inputTTL: TimeInterval = AIInputArbitrator.defaultInputTTL) {
        policyProvider = policy
        targetProvider = target
        self.clock = clock
        self.inputTTL = inputTTL.isFinite ? min(max(0.05, inputTTL), AIInputArbitrator.maximumInputTTL)
            : AIInputArbitrator.defaultInputTTL
        stored = Array(repeating: nil, count: AIVirtualInputState.slotCount)
        expiresAt = Array(repeating: nil, count: AIVirtualInputState.slotCount)
    }

    /// 注入一个槽位。值先原样记下并盖上 TTL；真正送往 DSClient 前由 current() 裁剪。
    public func inject(slot: Int, axes: [Double], buttons: UInt64 = 0, povs: [Int32] = []) -> Outcome {
        guard (0..<AIVirtualInputState.slotCount).contains(slot) else {
            return .denied(AIDenial(code: .invalidArgument, reason: "invalid_slot"))
        }
        return inject(AIVirtualJoystick(axes: axes, buttons: buttons, povs: povs), into: slot)
    }

    public func inject(_ joystick: AIVirtualJoystick, into slot: Int) -> Outcome {
        guard (0..<AIVirtualInputState.slotCount).contains(slot) else {
            return .denied(AIDenial(code: .invalidArgument, reason: "invalid_slot"))
        }
        lock.lock()
        defer { lock.unlock() }
        if let kind = firstActiveLocked() {
            clearLocked()
            return .interrupted(kind)
        }
        switch policyProvider().evaluate(.virtualInput(target: targetProvider())) {
        case .denied(let denial):
            return .denied(denial)
        case .requiresApproval(let request):
            return .denied(AIDenial(code: .rejectedByApproval, reason: request.reason))
        case .allowed:
            break
        }
        stored[slot] = AIVirtualJoystick(axes: Array(joystick.axes.prefix(AIVirtualJoystick.maximumAxes)),
                                         buttons: joystick.buttons,
                                         povs: Array(joystick.povs.prefix(AIVirtualJoystick.maximumPOVs)))
        expiresAt[slot] = tracker.read(clock) + inputTTL
        return .applied
    }

    /// 此刻可以送往 DSClient 的虚拟输入。每读取一次都按当下的策略裁剪一遍。
    public func current() -> AIVirtualInputState {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        if firstActiveLocked() != nil {
            clearLocked()
            return .neutral
        }
        let allowed = policyProvider().evaluate(.virtualInput(target: targetProvider())).isAllowed
        var slots = [AIVirtualJoystick](repeating: .neutral, count: AIVirtualInputState.slotCount)
        guard allowed else {
            // 策略已经不允许虚拟输入：读的时候也归零，收紧立即生效
            clearLocked()
            return AIVirtualInputState(slots: slots)
        }
        let magnitude = policyProvider().guardrails.maxStickMagnitude
        for index in 0..<AIVirtualInputState.slotCount {
            guard let raw = stored[index], let deadline = expiresAt[index], now < deadline else {
                stored[index] = nil
                expiresAt[index] = nil
                continue
            }
            slots[index] = AIVirtualJoystick(axes: raw.axes.map { AIPolicy.clampAxis($0, magnitude: magnitude) },
                                             buttons: raw.buttons,
                                             povs: raw.povs.map(AIVirtualJoystick.sanitizedPOV))
        }
        return AIVirtualInputState(slots: slots)
    }

    /// 人工清零全部 AI 虚拟输入。返回之前是否有未归零的值。
    @discardableResult
    public func clear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let hadValues = stored.contains { $0 != nil }
        clearLocked()
        return hadValues
    }

    /// 清零一个槽位。安全清理不经过输入注入的策略与人工打断判定。
    @discardableResult
    public func clear(slot: Int) -> Bool {
        guard (0..<AIVirtualInputState.slotCount).contains(slot) else { return false }
        lock.lock()
        defer { lock.unlock() }
        let hadValue = stored[slot] != nil
        stored[slot] = nil
        expiresAt[slot] = nil
        return hadValue
    }

    /// 宿主报告一个人工事件。
    ///
    /// - active 为真：记下这个事件，并立即归零全部 AI 虚拟输入。
    /// - active 为假：只对非锁存事件生效（实体手柄回到中立、人工暂停解除）。急停与切断忽略假值，
    ///   必须走 clearLatch。
    /// 返回更新后仍然生效的事件集合。
    @discardableResult
    public func setHuman(_ kind: HumanInterruptionKind, active: Bool) -> Set<HumanInterruptionKind> {
        lock.lock()
        defer { lock.unlock() }
        let now = tracker.read(clock)
        if active {
            if !activeKinds.contains(kind) {
                activeKinds.append(kind)
                since[kind] = now
            }
            clearLocked()
        } else if !kind.isLatched {
            activeKinds.removeAll { $0 == kind }
            since[kind] = nil
        }
        return Set(activeKinds)
    }

    /// 宿主确认急停或切断已经按既有安全流程处理完毕，解除对应锁存。
    public func clearLatch(_ kind: HumanInterruptionKind) {
        guard kind.isLatched else { return }
        lock.lock()
        defer { lock.unlock() }
        activeKinds.removeAll { $0 == kind }
        since[kind] = nil
    }

    /// 此刻生效的人工打断。没有则返回 nil。
    public var interruption: Interruption? {
        lock.lock()
        defer { lock.unlock() }
        guard let kind = firstActiveLocked() else { return nil }
        return Interruption(kind: kind, since: since[kind] ?? 0)
    }

    public var isInterrupted: Bool {
        interruption != nil
    }

    private func firstActiveLocked() -> HumanInterruptionKind? {
        HumanInterruptionKind.priorityOrder.first { activeKinds.contains($0) }
    }

    private func clearLocked() {
        for index in 0..<AIVirtualInputState.slotCount {
            stored[index] = nil
            expiresAt[index] = nil
        }
    }
}
