import Foundation
import DSCore

// MARK: - #397：空闲撤权倒计时只在计时器真的在走时下发
//
// pollDue 只在「没有租约、还没降过级、配置档位高于撤权落点」时执行空闲降级。summary() 的
// idleSecondsRemaining 按同一个判据给出：计时器不在走就是 nil——桌面快照省略这个键，IPC 的
// policy / watch 帧写 null。全部用注入时钟推进，没有真实等待，不占端口。

func runAIIssue397Tests() {
    runTest("aiIssue397IdleCountdownMatrix", aiIssue397IdleCountdownMatrixTests)
    runTest("aiIssue397IdleCountdownEdges", aiIssue397IdleCountdownEdgeTests)
    runTest("aiIssue397IdleCountdownTarget", aiIssue397IdleCountdownTargetTests)
    runTest("aiIssue397IdleCountdownSafety", aiIssue397IdleCountdownSafetyTests)
    runTest("aiIssue397DesktopLeaseShape", aiIssue397DesktopLeaseShapeTests)
}

private let ai397Host = "127.0.0.1"

private func ai397Loopback() -> AIPolicyTarget {
    AIPolicyTarget.verify(configuredHost: ai397Host, resolvedAddresses: [ai397Host], peerAddress: ai397Host)
}

private func ai397Gate() -> SafetyGate.State { .init(commConnected: true) }

/// 回环目标、已连接、有机器人代码、没人占着控制权的一份桌面上下文。
private func ai397Context(_ gate: SafetyGate.State) -> AIDesktopContext {
    AIDesktopContext(safety: gate, configuredHost: ai397Host, peer: ai397Host, occupied: false, monitored: true,
                     robotCode: true, robotEnabled: gate.currentlyEnabled, mode: .teleoperated)
}

/// 一份两秒没有被接受的指令就空闲撤权的策略。
private func ai397ShortPolicy(_ level: AIPermissionLevel = .simOnly) -> AIPolicy {
    var policy = AIPolicy.preset(level)
    policy.guardrails.idleRevokeSeconds = 2
    return policy
}

/// lease 对象里 idleSecondsRemaining 的形态：键在不在；在的话读出来是多少（显式 null 读出 nil）。
private func ai397IdleField(_ lease: AIJSON) -> (present: Bool, number: Double?) {
    guard let field = lease.objectValue?["idleSecondsRemaining"] else { return (false, nil) }
    return (true, field.doubleValue)
}

private func ai397Text(_ value: Double?) -> String { value.map { "\($0)" } ?? "nil" }

/// 摘要里的值与快照 JSON 里的键必须说的是同一件事：计时器在走才有键，不在走就是 nil、省略这个键。
private func ai397CheckConsistency(_ state: String, armed: Bool, remaining: Double?, _ summary: AILeaseGuard.Summary) {
    let field = ai397IdleField(summary.json)
    check(armed == (summary.idleSecondsRemaining != nil),
          "#397 \(state)：idleSecondsRemaining 应为\(armed ? "数值" : "nil")（\(ai397Text(summary.idleSecondsRemaining))）")
    check(armed == field.present,
          "#397 \(state)：快照里应当\(armed ? "带" : "省略") idleSecondsRemaining 键（\(AIJSON.encodeToString(summary.json))）")
    check(summary.idleSecondsRemaining == field.number, "#397 \(state)：摘要值与 JSON 值一致")
    if let remaining {
        check(summary.idleSecondsRemaining == remaining,
              "#397 \(state)：倒计时应为 \(remaining) 秒（\(ai397Text(summary.idleSecondsRemaining))）")
    }
}

/// 只有快照 JSON 可查时的同一条对账（桌面宿主）。
private func ai397CheckLeaseJSON(_ state: String, armed: Bool, remaining: Double?, _ lease: AIJSON) {
    let field = ai397IdleField(lease)
    check(armed == field.present,
          "#397 \(state)：快照里应当\(armed ? "带" : "省略") idleSecondsRemaining 键（\(AIJSON.encodeToString(lease))）")
    check(!field.present || field.number != nil, "#397 \(state)：带键时必须是数值")
    if let remaining {
        check(field.number == remaining, "#397 \(state)：倒计时应为 \(remaining) 秒（\(ai397Text(field.number))）")
    }
}

/// 建一个新守卫，拨一段时钟，取这一刻的摘要。
private func ai397Summary(policy: AIPolicy, timing: AILeaseGuard.Timing = .init(),
                          _ advance: (AIManualClock, AILeaseGuard) -> Void) -> AILeaseGuard.Summary {
    let clock = AIManualClock()
    let guardState = AILeaseGuard(policy: policy, clock: clock, timing: timing)
    advance(clock, guardState)
    return guardState.summary()
}

// MARK: 状态矩阵

private func aiIssue397IdleCountdownMatrixTests() {
    let readOnly = AIPolicy.headlessReadOnly
    let short = ai397ShortPolicy()
    // 远长于默认的 600 秒，并且宿主已经推进过
    let longIdle: (AIManualClock, AILeaseGuard) -> Void = { clock, guardState in
        clock.advance(by: 7_200)
        guardState.pollDue()
    }
    let defaultIdle = AIPolicy.preset(.simOnly).guardrails.idleRevokeSeconds
    let rows: [(state: String, armed: Bool, remaining: Double?, summary: AILeaseGuard.Summary)] = [
        ("Off", false, nil, ai397Summary(policy: .default, longIdle)),
        ("Read-Only（默认落点 Read-Only）", false, nil, ai397Summary(policy: readOnly, longIdle)),
        ("Sim-Only 没有租约", true, defaultIdle, ai397Summary(policy: .preset(.simOnly)) { _, _ in }),
        ("Ask-Before-Act 没有租约", true, defaultIdle, ai397Summary(policy: .preset(.askBeforeAct)) { _, _ in }),
        ("Bench-Tuning 没有租约", true, defaultIdle, ai397Summary(policy: .preset(.benchTuning)) { _, _ in }),
        ("Full-Access 没有租约", true, defaultIdle, ai397Summary(policy: .preset(.fullAccess)) { _, _ in }),
        ("持有租约", false, nil, ai397Summary(policy: .preset(.simOnly)) { _, guardState in
            guard case .success = guardState.requestLease(session: "s", mode: .teleop, target: ai397Loopback(), duration: 10,
                                                          safety: ai397Gate()) else {
                check(false, "#397 矩阵：Sim-Only 在回环上拿得到租约")
                return
            }
        }),
        ("即将到点", true, 0.25, ai397Summary(policy: short) { clock, _ in clock.advance(by: 1.75) }),
        ("到点、宿主还没推进", true, 0, ai397Summary(policy: short) { clock, _ in clock.advance(by: 2) }),
        ("已闲置降级", false, nil, ai397Summary(policy: short) { clock, guardState in
            clock.advance(by: 2)
            guardState.pollDue()
        }),
        ("降级之后再过 100 秒", false, nil, ai397Summary(policy: short) { clock, guardState in
            clock.advance(by: 2)
            guardState.pollDue()
            clock.advance(by: 100)
            guardState.pollDue()
        }),
        ("降级后活动", false, nil, ai397Summary(policy: short) { clock, guardState in
            clock.advance(by: 2)
            guardState.pollDue()
            guardState.noteActivity()
        }),
        ("降级后重新应用同一份策略", true, 2, ai397Summary(policy: short) { clock, guardState in
            clock.advance(by: 2)
            guardState.pollDue()
            clock.advance(by: 100)
            guardState.applyPolicy(short)
        }),
        ("收紧到 Read-Only", false, nil, ai397Summary(policy: short) { clock, guardState in
            clock.advance(by: 2)
            guardState.pollDue()
            guardState.applyPolicy(readOnly)
        }),
    ]
    for row in rows {
        ai397CheckConsistency(row.state, armed: row.armed, remaining: row.remaining, row.summary)
    }
    /// 按状态名取一行；名字写错时记一条断言并给一份全 nil 的摘要，后面的断言跟着红。
    func row(_ state: String) -> AILeaseGuard.Summary {
        guard let found = rows.first(where: { $0.state == state }) else {
            check(false, "#397 矩阵里没有「\(state)」这一行")
            return AILeaseGuard.Summary(configuredLevel: .off, effectiveLevel: .off, idleDowngraded: false, activeLease: nil,
                                        leaseSecondsRemaining: nil, hardStopSecondsRemaining: nil, idleSecondsRemaining: nil,
                                        breakerCoolingSecondsRemaining: nil, breakerRejectionsInWindow: 0)
        }
        return found.summary
    }

    // 矩阵里几行的档位与降级标记本身也要对，倒计时只是跟着它们走
    let downgraded = row("已闲置降级")
    check(downgraded.idleDowngraded && downgraded.configuredLevel == .simOnly && downgraded.effectiveLevel == .readOnly,
          "#397 已闲置降级：配置档位不变，生效档位降回 Read-Only")
    let later = row("降级之后再过 100 秒")
    check(later.idleDowngraded && later.effectiveLevel == .readOnly, "#397 降级之后保持降级")
    let afterActivity = row("降级后活动")
    check(afterActivity.idleDowngraded && afterActivity.effectiveLevel == .readOnly, "#397 降级之后的活动不恢复档位")
    let restored = row("降级后重新应用同一份策略")
    check(!restored.idleDowngraded && restored.effectiveLevel == .simOnly, "#397 重新应用策略恢复档位")
    let tightened = row("收紧到 Read-Only")
    check(!tightened.idleDowngraded && tightened.configuredLevel == .readOnly && tightened.effectiveLevel == .readOnly,
          "#397 收紧到 Read-Only：配置与生效都是 Read-Only")
    let held = row("持有租约")
    check(held.activeLease != nil && held.leaseSecondsRemaining != nil && held.hardStopSecondsRemaining != nil,
          "#397 持有租约：续约与硬停倒计时照常下发")
    check(rows.allSatisfy { !$0.summary.idleDowngraded || $0.summary.idleSecondsRemaining == nil },
          "#397 已降级的每一行都不下发倒计时")
    check(rows.filter { !$0.armed }.allSatisfy { $0.summary.idleSecondsRemaining == nil },
          "#397 计时器不在走的每一行都不下发倒计时")

    for item in rows {
        print("  #397 idleSecondsRemaining 矩阵：\(item.state) → \(AIJSON.encodeToString(item.summary.json))")
    }
}

// MARK: 边界：租约进出、活动、到点、恢复

private func aiIssue397IdleCountdownEdgeTests() {
    let clock = AIManualClock()
    let policy = ai397ShortPolicy()
    let guardState = AILeaseGuard(policy: policy, clock: clock)
    let loop = ai397Loopback()
    let healthy = ai397Gate()
    func idle() -> Double? { guardState.summary().idleSecondsRemaining }
    func acquire(_ session: String, duration: TimeInterval = 10) -> AILeaseGuard.Lease? {
        if case .success(let lease) = guardState.requestLease(session: session, mode: .teleop, target: loop,
                                                              duration: duration, safety: healthy) {
            return lease
        }
        return nil
    }
    check(idle() == 2, "#397 边界：刚建好时倒计时是完整的 2 秒（\(ai397Text(idle()))）")

    // 持有租约：空闲计时不走，换成续约与硬停两个倒计时
    guard let lease = acquire("s") else {
        check(false, "#397 边界：拿到一份租约")
        return
    }
    let held = guardState.summary()
    check(held.idleSecondsRemaining == nil && held.leaseSecondsRemaining == 1 && held.hardStopSecondsRemaining == 10
          && held.activeLease?.id == lease.id,
          "#397 边界：持有租约时只有续约与硬停倒计时（\(AIJSON.encodeToString(held.json))）")
    clock.advance(by: 0.5)
    guard case .success(let renewed) = guardState.renew(leaseID: lease.id, session: "s") else {
        check(false, "#397 边界：到期前续约成功")
        return
    }
    check(renewed.renewalDeadline == 1.5 && renewed.hardStopAt == 10 && idle() == nil,
          "#397 边界：续约只推后续约期限，硬停不动，空闲倒计时不出现")

    // 主动释放：空闲计时从释放这一刻重新起算
    clock.advance(by: 0.5)
    check(guardState.release(leaseID: lease.id, session: "s"), "#397 边界：持有者释放")
    check(guardState.drainEvents() == [.leaseReleased(leaseID: lease.id, session: "s")], "#397 边界：释放事件照常上报")
    check(idle() == 2, "#397 边界：释放之后空闲计时从这一刻重新起算（\(ai397Text(idle()))）")

    // 活动恢复：被接受的指令把倒计时拨回满
    clock.advance(by: 1.5)
    check(idle() == 0.5, "#397 边界：没有新指令时倒计时在走（\(ai397Text(idle()))）")
    guardState.noteActivity()
    check(idle() == 2, "#397 边界：一条被接受的指令把空闲倒计时拨回满（\(ai397Text(idle()))）")

    // 快到点：数值照实给，一直是正数
    clock.advance(by: 1.75)
    check(idle() == 0.25, "#397 边界：离到点还有 0.25 秒（\(ai397Text(idle()))）")
    clock.advance(by: 0.125)
    check(idle() == 0.125, "#397 边界：离到点还有 0.125 秒（\(ai397Text(idle()))）")

    // 到点、宿主还没推进：计时器还在走，数值是 0；摘要是只读的，不替宿主降级
    clock.advance(by: 0.125)
    let due = guardState.summary()
    check(due.idleSecondsRemaining == 0 && !due.idleDowngraded && due.effectiveLevel == .simOnly,
          "#397 边界：到点未推进时倒计时为 0，档位还没降（\(AIJSON.encodeToString(due.json))）")
    guardState.pollDue()
    let downgraded = guardState.summary()
    check(downgraded.idleSecondsRemaining == nil && downgraded.idleDowngraded && downgraded.effectiveLevel == .readOnly
          && downgraded.configuredLevel == .simOnly,
          "#397 边界：推进之后降级，不再下发倒计时（\(AIJSON.encodeToString(downgraded.json))）")
    check(guardState.drainEvents() == [.idleRevoked(from: .simOnly, to: .readOnly)], "#397 边界：只报一次降级事件")
    guardState.noteActivity()
    check(idle() == nil && guardState.effectiveLevel == .readOnly,
          "#397 边界：降级之后的活动不恢复档位，也不带回倒计时")

    // 重新授权（人工重新应用策略）：降级标记清掉，计时从头算
    guardState.applyPolicy(policy)
    let restored = guardState.summary()
    check(!restored.idleDowngraded && restored.effectiveLevel == .simOnly && restored.idleSecondsRemaining == 2,
          "#397 边界：重新应用策略恢复档位，倒计时回到满（\(AIJSON.encodeToString(restored.json))）")

    // 续约超时被摘掉：空闲计时重新出现，起点是最后一次活动（申请租约那一刻）
    clock.advance(by: 0.5)
    guard let expiring = acquire("t") else {
        check(false, "#397 边界：再拿一份租约")
        return
    }
    clock.advance(by: 1)
    guardState.pollDue()
    let afterExpiry = guardState.summary()
    check(afterExpiry.activeLease == nil && afterExpiry.leaseSecondsRemaining == nil && afterExpiry.idleSecondsRemaining == 1,
          "#397 边界：租约超时被摘掉后空闲计时回来（\(AIJSON.encodeToString(afterExpiry.json))）")
    check(guardState.drainEvents() == [.leaseExpired(leaseID: expiring.id, session: "t")], "#397 边界：超时事件照常上报")

    // 撤销同理
    clock.advance(by: 0.25)
    guard let revoked = acquire("r") else {
        check(false, "#397 边界：第三份租约")
        return
    }
    guardState.revokeLease(code: .abortedByHuman)
    let afterRevoke = guardState.summary()
    check(afterRevoke.activeLease == nil && afterRevoke.idleSecondsRemaining == 2,
          "#397 边界：撤销租约后空闲计时回来（\(AIJSON.encodeToString(afterRevoke.json))）")
    check(guardState.drainEvents() == [.leaseRevoked(leaseID: revoked.id, session: "r", code: .abortedByHuman)],
          "#397 边界：撤销事件照常上报")
}

// MARK: 撤权落点

private func aiIssue397IdleCountdownTargetTests() {
    var offTiming = AILeaseGuard.Timing()
    offTiming.idleRevokeTarget = .off
    var oddTiming = AILeaseGuard.Timing()
    oddTiming.idleRevokeTarget = .simOnly

    // 落点 Off：Read-Only 也在撤权范围内，倒计时照给
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(.readOnly), clock: clock, timing: offTiming)
        check(guardState.summary().idleSecondsRemaining == 2,
              "#397 落点 Off：Read-Only 档也在空闲撤权范围内，倒计时照给（\(ai397Text(guardState.summary().idleSecondsRemaining))）")
        clock.advance(by: 2)
        guardState.pollDue()
        let after = guardState.summary()
        check(after.idleDowngraded && after.effectiveLevel == .off && after.configuredLevel == .readOnly
              && after.idleSecondsRemaining == nil,
              "#397 落点 Off：降级到 Off 之后不再下发倒计时（\(AIJSON.encodeToString(after.json))）")
        check(guardState.drainEvents() == [.idleRevoked(from: .readOnly, to: .off)], "#397 落点 Off：降级事件的落点是 Off")
    }

    // 落点 Off、配置本来就是 Off：计时器不适用
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: .default, clock: clock, timing: offTiming)
        clock.advance(by: 7_200)
        guardState.pollDue()
        let after = guardState.summary()
        check(after.idleSecondsRemaining == nil && !after.idleDowngraded && after.effectiveLevel == .off
              && guardState.drainEvents().isEmpty,
              "#397 落点 Off、配置 Off：没有倒计时也不降级（\(AIJSON.encodeToString(after.json))）")
    }

    // 对照：同一份 Read-Only 策略换成默认落点，就不在撤权范围内
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(.readOnly), clock: clock)
        clock.advance(by: 7_200)
        guardState.pollDue()
        let after = guardState.summary()
        check(after.configuredLevel == .readOnly && after.idleSecondsRemaining == nil && !after.idleDowngraded
              && guardState.drainEvents().isEmpty,
              "#397 默认落点：Read-Only 没有倒计时也不降级（\(AIJSON.encodeToString(after.json))）")
    }

    // 落点只能是 Off 或 Read-Only：别的值按 Read-Only 算，摘要与降级事件用的是同一个归一化结果
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(), clock: clock, timing: oddTiming)
        check(guardState.summary().idleSecondsRemaining == 2,
              "#397 不合法的落点按 Read-Only 算：Sim-Only 有倒计时（\(ai397Text(guardState.summary().idleSecondsRemaining))）")
        let readOnlyGuard = AILeaseGuard(policy: ai397ShortPolicy(.readOnly), clock: AIManualClock(), timing: oddTiming)
        check(readOnlyGuard.summary().idleSecondsRemaining == nil,
              "#397 不合法的落点按 Read-Only 算：Read-Only 没有倒计时")
        clock.advance(by: 2)
        guardState.pollDue()
        let after = guardState.summary()
        check(after.idleDowngraded && after.effectiveLevel == .readOnly && after.idleSecondsRemaining == nil
              && guardState.drainEvents() == [.idleRevoked(from: .simOnly, to: .readOnly)],
              "#397 不合法的落点按 Read-Only 算：降级落点与事件一致（\(AIJSON.encodeToString(after.json))）")
    }

    // 高于落点的每一档都有倒计时，降级后的生效档位就是那个自定义落点
    for level in [AIPermissionLevel.readOnly, .simOnly, .askBeforeAct, .benchTuning, .fullAccess] {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(level), clock: clock, timing: offTiming)
        ai397CheckConsistency("落点 Off、\(level.rawValue) 没有租约", armed: true, remaining: 2, guardState.summary())
        clock.advance(by: 2)
        guardState.pollDue()
        let after = guardState.summary()
        ai397CheckConsistency("落点 Off、\(level.rawValue) 已降级", armed: false, remaining: nil, after)
        check(after.idleDowngraded && after.effectiveLevel == .off && after.configuredLevel == level,
              "#397 落点 Off：\(level.rawValue) 降级到 Off，配置档位不变（\(AIJSON.encodeToString(after.json))）")
    }
}

// MARK: 权限、租约时限与保护不变

private func aiIssue397IdleCountdownSafetyTests() {
    let loop = ai397Loopback()
    let healthy = ai397Gate()

    // 1. 降级之后的权限没有变大：拿不到租约，活动也恢复不了
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(), clock: clock)
        clock.advance(by: 2)
        guardState.pollDue()
        guard case .failure(let denial) = guardState.requestLease(session: "s", mode: .teleop, target: loop, duration: 5,
                                                                 safety: healthy) else {
            check(false, "#397 安全：降级后拿不到租约")
            return
        }
        check(denial.code == .deniedByPolicy, "#397 安全：降级后申请租约被策略拒绝（\(denial.code.rawValue)）")
        guardState.noteActivity()
        check(guardState.effectiveLevel == .readOnly && guardState.summary().idleSecondsRemaining == nil,
              "#397 安全：降级后的活动不恢复档位")
    }

    // 2. 到期的租约不会被续长
    do {
        let clock = AIManualClock()
        let guardState = AILeaseGuard(policy: ai397ShortPolicy(), clock: clock)
        guard case .success(let lease) = guardState.requestLease(session: "s", mode: .teleop, target: loop, duration: 10,
                                                                 safety: healthy) else {
            check(false, "#397 安全：拿到租约")
            return
        }
        clock.advance(by: 0.5)
        clock.advance(by: 0.5)
        guard case .failure(let late) = guardState.renew(leaseID: lease.id, session: "s") else {
            check(false, "#397 安全：到期的租约续不上")
            return
        }
        check(late.code == .timeoutAutoDisabled && late.reason == "lease_renewal_overdue"
              && guardState.activeLease == nil,
              "#397 安全：到期续约返回 TIMEOUT_AUTO_DISABLED（\(late.code.rawValue):\(late.reason)）")
    }

    // 3. 硬停点不被续约推后；硬停之后空闲计时从最后一次续约起算
    do {
        let clock = AIManualClock()
        let policy = AIPolicy.preset(.askBeforeAct)
        let guardState = AILeaseGuard(policy: policy, clock: clock)
        guard case .success(let lease) = guardState.requestLease(session: "s", mode: .teleop, target: loop, duration: 5,
                                                                 safety: healthy) else {
            check(false, "#397 安全：拿到受硬停约束的租约")
            return
        }
        check(lease.hardStopAt == 5 && lease.renewalDeadline == 1, "#397 安全：硬停点与续约期限照旧")
        var renewals = 0
        for _ in 0..<10 {
            clock.advance(by: 0.5)
            if case .success = guardState.renew(leaseID: lease.id, session: "s") { renewals += 1 }
        }
        let after = guardState.summary()
        check(renewals == 9 && guardState.activeLease == nil, "#397 安全：续约续不过硬停点（\(renewals) 次）")
        check(guardState.drainEvents().contains(.leaseMaxDurationReached(leaseID: lease.id, session: "s")),
              "#397 安全：硬停事件照常上报")
        // 最后一次续约成功在第 4.5 秒，硬停把租约停在 5.0 秒：空闲计时离那一次续约过了 0.5 秒
        check(after.idleSecondsRemaining == policy.guardrails.idleRevokeSeconds - 0.5,
              "#397 安全：硬停之后空闲计时回来，从最后一次续约起算（\(ai397Text(after.idleSecondsRemaining))）")
    }

    // 4. 熔断与空闲是两个独立的计时器，互不遮蔽
    do {
        let clock = AIManualClock()
        let policy = AIPolicy.preset(.simOnly)
        let guardState = AILeaseGuard(policy: policy, clock: clock)
        let real = AIPolicyTarget(host: "10.0.0.2")
        for _ in 0..<6 {
            guard case .failure = guardState.requestLease(session: "storm", mode: .teleop, target: real, duration: 5,
                                                          safety: healthy) else {
                check(false, "#397 安全：真机目标被拒")
                break
            }
        }
        let tripped = guardState.summary()
        check(tripped.breakerCoolingSecondsRemaining == 30 && tripped.breakerRejectionsInWindow == 0
              && tripped.idleSecondsRemaining == policy.guardrails.idleRevokeSeconds,
              "#397 安全：熔断冷却照常下发，空闲计时各走各的（\(AIJSON.encodeToString(tripped.json))）")
        guard case .failure(let cooling) = guardState.requestLease(session: "storm", mode: .teleop, target: loop,
                                                                   duration: 5, safety: healthy) else {
            check(false, "#397 安全：冷却期内的请求被拒")
            return
        }
        check(cooling.code == .rateLimited && cooling.reason == "circuit_breaker_cooldown",
              "#397 安全：冷却期内一律 RATE_LIMITED（\(cooling.code.rawValue)）")
        // 被拒的请求不算活动：冷却还没结束时空闲照样到点降级
        clock.advance(by: policy.guardrails.idleRevokeSeconds)
        guardState.pollDue()
        let after = guardState.summary()
        check(after.idleDowngraded && after.effectiveLevel == .readOnly && after.idleSecondsRemaining == nil
              && after.breakerCoolingSecondsRemaining == nil,
              "#397 安全：空闲到点照样降级，冷却结束后不再下发冷却倒计时（\(AIJSON.encodeToString(after.json))）")
    }

    // 5. 桌面宿主：降级后的停机原因、审批与恢复都要过原样的门
    do {
        let clock = AIManualClock()
        let control = AIDesktopControl(clock: clock)
        var gate = ai397Gate()
        let policy = ai397ShortPolicy(.askBeforeAct)
        _ = try control.update(policy, context: ai397Context(gate))
        check(control.attach("a", client: "fixture"), "#397 安全：模拟会话")
        guard case .wait(let pending) = try control.authorize("enable", params: ["duration": 3], session: "a",
                                                              waiting: nil, context: ai397Context(gate)) else {
            check(false, "#397 安全：使能进入待审批")
            return
        }
        clock.advance(by: 2)
        // 裁决之前宿主先推进守卫：这一条请求自己被降级后的档位拒掉
        _ = try? control.authorize("mode.set", params: ["mode": "teleop"], session: "a", waiting: nil,
                                   context: ai397Context(gate))
        let snapshot = control.snapshot(ai397Context(gate), listening: false)
        check(snapshot["lease"]["idleDowngraded"].boolValue == true && !ai397IdleField(snapshot["lease"]).present,
              "#397 安全：桌面快照已降级、没有倒计时键（\(AIJSON.encodeToString(snapshot["lease"]))）")
        check(control.stopReason(ai397Context(gate)) == "idle_revoked", "#397 安全：降级后宿主的停机原因是 idle_revoked")
        check((try? control.decide(id: pending, approve: true, context: ai397Context(gate))) == nil,
              "#397 安全：降级后旧的待批请求批不下来")
        control.invalidateControl("idle_revoked", pause: true)
        check(control.paused && !control.pending, "#397 安全：宿主停机后清空审批并暂停")
        // 恢复闲置撤销仍然要求空闲：机器人使能中不许重新应用
        try control.resume(ai397Context(gate))
        gate.currentlyEnabled = true
        check((try? control.update(policy, context: ai397Context(gate))) == nil,
              "#397 安全：机器人使能中不能恢复闲置撤销")
        gate.currentlyEnabled = false
        _ = try control.update(policy, context: ai397Context(gate))
        let restored = control.snapshot(ai397Context(gate), listening: false)
        check(restored["lease"]["idleDowngraded"].boolValue == false
              && restored["lease"]["idleSecondsRemaining"].doubleValue == 2
              && restored["lease"]["effectiveLevel"].stringValue == "askBeforeAct",
              "#397 安全：空闲时重新应用策略恢复档位，倒计时回到满（\(AIJSON.encodeToString(restored["lease"]))）")
    } catch {
        check(false, "#397 安全：桌面宿主降级路径（\(error)）")
    }
}

// MARK: 桌面快照与解码

private func aiIssue397DesktopLeaseShapeTests() {
    let clock = AIManualClock()
    let control = AIDesktopControl(clock: clock)
    var gate = ai397Gate()
    var events: [AIJSON] = []
    func lease() -> AIJSON { control.snapshot(ai397Context(gate), listening: false)["lease"] }
    func checkState(_ state: String, armed: Bool, remaining: Double? = nil) {
        ai397CheckLeaseJSON("桌面快照 \(state)", armed: armed, remaining: remaining, lease())
        print("  #397 桌面快照 lease：\(state) → \(AIJSON.encodeToString(lease()))")
    }
    do {
        checkState("启动 Off", armed: false)
        check(lease()["configuredLevel"].stringValue == "off", "#397 桌面快照：启动为 Off")

        // 默认 Read-Only：等再久也不出现
        _ = try control.update(.headlessReadOnly, context: ai397Context(gate))
        clock.advance(by: 7_200)
        check(control.stopReason(ai397Context(gate)) == nil, "#397 桌面快照：Read-Only 空闲再久也没有停机原因")
        checkState("Read-Only（空闲两小时后）", armed: false)
        check(lease()["idleDowngraded"].boolValue == false && lease()["effectiveLevel"].stringValue == "readOnly",
              "#397 桌面快照：Read-Only 没有降级")

        // 高权限、没有租约：倒计时在，数值随时钟走
        var policy = ai397ShortPolicy()
        policy.guardrails.requirePerEnableApproval = false
        _ = try control.update(policy, context: ai397Context(gate))
        checkState("Sim-Only 没有租约", armed: true, remaining: 2)
        clock.advance(by: 0.5)
        checkState("Sim-Only 没有租约（0.5 秒后）", armed: true, remaining: 1.5)

        // 持有租约：换成续约与硬停。宿主拿到 .enable 后落下使能位，上下文里的机器人就是使能中的
        check(control.attach("a", client: "fixture"), "#397 桌面快照：模拟会话")
        guard case .enable = try control.authorize("enable", params: ["duration": 10], session: "a", waiting: nil,
                                                   context: ai397Context(gate)) else {
            check(false, "#397 桌面快照：Sim-Only 直接使能")
            return
        }
        gate.currentlyEnabled = true
        checkState("持有租约", armed: false)
        let held = lease()
        check(held["activeLease"]["id"].intValue != nil && held["leaseSecondsRemaining"].doubleValue == 1
              && held["hardStopSecondsRemaining"].doubleValue == 10,
              "#397 桌面快照：持有租约时续约与硬停倒计时照常（\(AIJSON.encodeToString(held))）")

        // 租约没人续：宿主取快照时停掉它，空闲计时从申请租约那一刻起算
        clock.advance(by: 1)
        check(control.stopReason(ai397Context(gate), record: { events.append($0) }) == "lease_expired",
              "#397 桌面快照：没人续的租约由宿主停掉")
        // 宿主随停机落下使能位，操作员再人工恢复
        gate.currentlyEnabled = false
        control.invalidateControl("lease_expired", pause: true)
        try control.resume(ai397Context(gate))
        checkState("租约结束后", armed: true, remaining: 1)

        // 空闲到点：宿主推进后降级；没有控制在进行时不产生停机原因
        events.removeAll()
        clock.advance(by: 1)
        check(control.stopReason(ai397Context(gate), record: { events.append($0) }) == nil,
              "#397 桌面快照：没有控制在进行时降级不产生停机原因")
        check(events.contains { $0["event"].stringValue == "idleRevoked" && $0["from"].stringValue == "simOnly"
              && $0["to"].stringValue == "readOnly" },
              "#397 桌面快照：降级事件交给宿主记审计（\(AIJSON.encodeToString(.array(events)))）")
        checkState("已闲置降级", armed: false)
        check(lease()["idleDowngraded"].boolValue == true && lease()["effectiveLevel"].stringValue == "readOnly"
              && lease()["configuredLevel"].stringValue == "simOnly",
              "#397 桌面快照：降级后配置不变、生效档位降回 Read-Only")

        // 重新授权：同一份策略再应用一次，倒计时回到满
        _ = try control.update(policy, context: ai397Context(gate))
        checkState("重新应用策略", armed: true, remaining: 2)

        // 快照 JSON 编码再解码后形态不变
        let text = AIJSON.encodeToString(control.snapshot(ai397Context(gate), listening: false))
        let decoded = try AIJSON.decode(text)
        check(AIJSON.encodeToString(decoded["lease"]) == AIJSON.encodeToString(lease()),
              "#397 解码：快照 JSON 往返后 lease 逐字节一致")
        check(decoded["lease"]["idleSecondsRemaining"].doubleValue == 2, "#397 解码：往返后读得到倒计时")
    } catch {
        check(false, "#397 桌面快照（\(error)）")
    }

    // 缺键的兼容性：读取方按「没有这个键 = null」取值，取不到数值；IPC 形态的显式 null 同样读成 nil
    do {
        let withoutKey = try AIJSON.decode(
            #"{"configuredLevel":"off","effectiveLevel":"off","idleDowngraded":false,"breakerRejectionsInWindow":0}"#)
        let nullKey = try AIJSON.decode(
            #"{"configuredLevel":"off","effectiveLevel":"off","idleDowngraded":false,"breakerRejectionsInWindow":0,"idleSecondsRemaining":null}"#)
        let numberKey = try AIJSON.decode(
            #"{"configuredLevel":"simOnly","effectiveLevel":"simOnly","idleDowngraded":false,"breakerRejectionsInWindow":0,"idleSecondsRemaining":1.5}"#)
        check(withoutKey["idleSecondsRemaining"].isNull && withoutKey["idleSecondsRemaining"].doubleValue == nil
              && withoutKey["idleDowngraded"].boolValue == false && withoutKey["configuredLevel"].stringValue == "off",
              "#397 解码：缺键时按 null 读，其余字段照常")
        check(nullKey["idleSecondsRemaining"].isNull && nullKey["idleSecondsRemaining"].doubleValue == nil
              && nullKey.objectValue?["idleSecondsRemaining"] != nil,
              "#397 解码：显式 null（IPC 形态）同样读成 nil")
        check(numberKey["idleSecondsRemaining"].doubleValue == 1.5, "#397 解码：数值照常读出")
        check(!ai397IdleField(withoutKey).present && ai397IdleField(nullKey).present && ai397IdleField(nullKey).number == nil
              && ai397IdleField(numberKey).number == 1.5,
              "#397 解码：三种形态分得清——缺键、null、数值")
    } catch {
        check(false, "#397 解码：兼容性样本（\(error)）")
    }
}
