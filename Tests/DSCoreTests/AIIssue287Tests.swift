import Foundation
#if DEBUG
@testable import DSCore

func runAIIssue287Tests() {
    runTest("aiIssue287RunStepTailStall", aiIssue287RunStepTailStallTests)
}

private func ai287Call(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:]) -> AIJSON {
    (try? client.call(method, params: params)) ?? [:]
}

private func ai287Now() -> TimeInterval {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

private func ai287Spacing(_ times: [Double]) -> String {
    let deltas = zip(times, times.dropFirst()).map { $1 - $0 }
    let tight = deltas.enumerated().filter { $0.element < 0.0099 }.map { "t[\($0.offset)]→t[\($0.offset + 1)] \($0.element)s" }
    let smallest = deltas.min().map { "\($0)s" } ?? "无"
    return "\(times.count) 个样本，t \(times.first ?? -1) … \(times.last ?? -1)，最小间隔 \(smallest)，小于半拍的 [\(tight.joined(separator: "，"))]"
}

private final class AI287Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    func raise() { lock.lock(); raised = true; lock.unlock() }
}

private final class AI287Moment: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval?
    func set(_ moment: TimeInterval) { lock.lock(); value = moment; lock.unlock() }
    var at: TimeInterval? { lock.lock(); defer { lock.unlock() }; return value }
}

/// 受控时钟：读一次走 1µs（当作这一拍的活儿），睡多久走多久。每次读只走 1µs：run() 定完下一拍会再读一次钟算还要睡多久，
/// 步子大了这次读就会把该睡的时间吃掉。可以摆三种东西：
/// - 每次休眠都多走一点：每一拍都醒得迟（空载时普遍晚 5 到 9 毫秒，负载高时更多）；
/// - 第 stallOnSleep 次休眠多走一段：线程被系统抢占；
/// - 第 hookSleep 次休眠睡完之后做一件事：在那一拍开始之前摆进一次中止。
/// settleTicks 为 0 时前三次休眠属于预置、等待与使能那一拍，所以第 n+3 次休眠在第 n 个运行拍之后、第 n+1 拍之前。
private final class AI287ControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    private var sleeps = 0
    private let latenessNanos: UInt64
    private let stallOnSleep: Int
    private let stallNanos: UInt64
    private var hookSleep = 0
    private var hook: (() -> Void)?

    init(latenessMs: UInt64 = 0, stallOnSleep: Int = 0, stallMs: UInt64 = 0) {
        latenessNanos = latenessMs * 1_000_000
        self.stallOnSleep = stallOnSleep
        stallNanos = stallMs * 1_000_000
    }

    func setHook(sleep: Int, _ action: @escaping () -> Void) {
        lock.lock()
        hookSleep = sleep
        hook = action
        lock.unlock()
    }

    var clock: AIRunStepEngine.Clock {
        .init(now: { self.read() }, sleep: { self.advance($0) })
    }

    private func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nanos += 1_000
        return nanos
    }

    private func advance(_ seconds: TimeInterval) {
        lock.lock()
        nanos += UInt64(seconds * 1_000_000_000) + latenessNanos
        sleeps += 1
        if sleeps == stallOnSleep { nanos += stallNanos }
        let fires = sleeps == hookSleep ? hook : nil
        lock.unlock()
        // 钩子里会去控制面的队列上办事，不放在钟的锁里调
        fires?()
    }
}

/// 真时钟：读系统单调钟、真睡。第 stallOnSleep 次（只数两拍之间那次 5 毫秒以上的休眠，引擎补睡的 1 毫秒不算）
/// 休眠先记下时刻，再真睡 stallSeconds。租约守卫用的也是真时间，「停顿超过续约间隔」在这里是真的超过，
/// 不只是在引擎眼里超过。
private final class AI287RealStallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var sleeps = 0
    private let stallOnSleep: Int
    private let stallSeconds: TimeInterval
    private var stallBeganValue: TimeInterval?

    init(stallOnSleep: Int, stallSeconds: TimeInterval) {
        self.stallOnSleep = stallOnSleep
        self.stallSeconds = stallSeconds
    }

    var stallBegan: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return stallBeganValue
    }

    var clock: AIRunStepEngine.Clock {
        .init(now: { DispatchTime.now().uptimeNanoseconds }, sleep: { [self] seconds in
            lock.lock()
            let counts = seconds >= 0.005
            if counts { sleeps += 1 }
            let stalled = counts && sleeps == stallOnSleep
            if stalled { stallBeganValue = ai287Now() }
            lock.unlock()
            if stalled { Thread.sleep(forTimeInterval: stallSeconds) }
            Thread.sleep(forTimeInterval: seconds)
        })
    }
}

/// 休眠按整毫秒截断的时钟（Windows 上 Thread.sleep 的样子）：要睡 9.9 毫秒只走 9 毫秒。每读一次钟走 0.1 毫秒，
/// 相当于一拍里采样前后那一点活。停顿记在第 stallOnSleep 次（只数 5 毫秒以上的）休眠上。
private final class AI287TruncatingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    private var sleeps = 0
    private let stallOnSleep: Int
    private let stallNanos: UInt64

    init(stallOnSleep: Int = 0, stallMs: UInt64 = 0) {
        self.stallOnSleep = stallOnSleep
        stallNanos = stallMs * 1_000_000
    }

    var clock: AIRunStepEngine.Clock {
        .init(now: { self.read() }, sleep: { self.advance($0) })
    }

    private func read() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nanos += 100_000
        return nanos
    }

    private func advance(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        nanos += UInt64(seconds * 1_000) * 1_000_000
        guard seconds >= 0.005 else { return }
        sleeps += 1
        if sleeps == stallOnSleep { nanos += stallNanos }
    }
}

/// 用注入的时钟在引擎上直接跑一次 run-step（不经过 IPC），等到最后一帧。
private func ai287Run(_ rig: AIPhase2Rig, _ clock: AIRunStepEngine.Clock, duration: Double, label: String,
                      beforeLaunch: ((AIRunStepEngine) -> Void)? = nil) -> AIJSON {
    var request = AIRunStepRequest(duration: duration)
    request.settleTicks = 0
    request.topics = ["/Tuning/measurement"]
    let engine = AIRunStepEngine(plane: rig.host.plane, session: "issue-287-\(label)", request: request, clock: clock)
    beforeLaunch?(engine)
    do {
        try engine.launch()
    } catch {
        check(false, "\(label)：能起来（\(error)）")
        return [:]
    }
    defer { engine.abort() }
    var last: AIJSON = [:]
    let deadline = Date(timeIntervalSinceNow: 30)
    while Date() < deadline {
        // 收尾已经开始、最后一帧还没入队的那一小段里 nextFrame 回 nil，回 nil 不算结束
        guard let frame = engine.nextFrame(timeoutMs: 1_000) else {
            Thread.sleep(forTimeInterval: 0.001)
            continue
        }
        last = frame.result
        if frame.final { return last }
    }
    check(false, "\(label)：交出了最后一帧（\(last)）")
    return last
}

private func ai287Times(_ report: AIJSON) -> [Double] {
    report["series"]["t"].arrayValue?.compactMap { $0.doubleValue } ?? []
}

private func ai287TicksWanted(_ duration: Double) -> Int {
    // 时长不是整拍时，多出不满一拍的那一拍也算：向上取整。走整数纳秒，不踩 0.3 / 0.02 这类除法的浮点毛刺
    Int(((duration * 1_000_000_000).rounded() / (AIRunStep.tickSeconds * 1_000_000_000)).rounded(.up))
}

/// 顺延到时长之后的那些拍里，最后一个样本最晚落在哪：抢占结束 + 剩余拍数 × 半拍；并回网格之后不会晚过网格的终点。
private func ai287LatestSample(lateTick: Int, stall: Double, ticks: Int, duration: Double) -> Double {
    max(Double(lateTick) * AIRunStep.tickSeconds + stall + Double(ticks - lateTick) * 0.01, duration) + 0.002
}

/// #287：收尾前被抢占的拍补不回来。引擎按墙钟收尾（elapsed >= duration），顺延到时长之后的拍不再执行，
/// 2.5 秒的试验只采到 120 个样本，而 aiPhase2HeadlessRunStepPID 要求至少 125 个。
/// 这里用受控时钟把抢占摆到确定的拍上，不靠负载碰运气。
private func aiIssue287RunStepTailStallTests() {
    let duration = 2.5
    // 名义：125 拍 + 使能那一拍（t=0）= 126 个样本
    let ticks = ai287TicksWanted(duration)
    check(ticks == 125, "2.5 秒的名义拍数是 125（算出来 \(ticks)）")
    guard let rig = try? AIPhase2Rig(label: "issue-287-tail") else {
        check(false, "能建起 #287 的测试环境")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    _ = ai287Call(rig.client(), "sim.start")

    // A. 不抢占：整齐的 20ms，125 拍 126 个样本
    let calm = ai287Run(rig, AI287ControlledClock().clock, duration: duration, label: "不抢占")
    let calmTimes = ai287Times(calm)
    check(calm["status"].stringValue == "completed" && calm["ticks"].intValue == Int64(ticks) && calmTimes.count == ticks + 1,
          "不抢占：到点收尾，\(ticks) 拍 \(ticks + 1) 个样本（实际 \(calm["status"])，\(calm["ticks"].intValue ?? -1) 拍，\(ai287Spacing(calmTimes))）")
    check(calmTimes.count == ticks + 1 && zip(calmTimes, calmTimes.dropFirst()).allSatisfy { abs($1 - $0 - 0.02) < 0.0001 },
          "不抢占：每拍 20ms（\(ai287Spacing(calmTimes))）")

    // B. 失败那一次的样子：第 118 拍之后被按住 212ms，第 119 拍落在 2.59 秒
    let incident = ai287Run(rig, AI287ControlledClock(stallOnSleep: 121, stallMs: 212).clock, duration: duration, label: "收尾前 212ms")
    let incidentTimes = ai287Times(incident)
    check(incident["status"].stringValue == "completed" && incident["ticks"].intValue == Int64(ticks) && incidentTimes.count == ticks + 1,
          "收尾前 212ms：一拍不丢，\(ticks) 拍 \(ticks + 1) 个样本（实际 \(incident["status"])，\(incident["ticks"].intValue ?? -1) 拍，\(ai287Spacing(incidentTimes))）")
    check(incidentTimes.count == ticks + 1 && (incidentTimes[119] > 2.59 && incidentTimes[119] < 2.595)
          && incidentTimes.filter { $0 >= 2.5 }.count == 7,
          "收尾前 212ms：第 119 拍记下它实际的时刻 2.59 秒，其后 6 拍跟着顺延到时长之后（\(ai287Spacing(incidentTimes))）")
    check(incidentTimes.count == ticks + 1 && zip(incidentTimes.dropFirst(119), incidentTimes.dropFirst(120)).allSatisfy { abs($1 - $0 - 0.01) < 0.0001 },
          "收尾前 212ms：顺延的拍每个隔半拍，不连发（\(ai287Spacing(incidentTimes))）")

    // C. 位置与长度都扫一遍：抢占离收尾越近、越长，顺延到时长之后的拍越多，但一拍都不能丢、不能连发
    var short = [String]()
    var burst = [String]()
    var overdue = [String]()
    for afterTick in [100, 117, 118, 119, 120, 122, 124] {
        for stallMs: UInt64 in [30, 60, 90, 125, 212, 400, 600] {
            let label = "第 \(afterTick) 拍之后被按住 \(stallMs)ms"
            let report = ai287Run(rig, AI287ControlledClock(stallOnSleep: afterTick + 3, stallMs: stallMs).clock,
                                  duration: duration, label: label)
            let times = ai287Times(report)
            let deltas = zip(times, times.dropFirst()).map { $1 - $0 }
            if report["status"].stringValue != "completed" || report["reason"].stringValue != "duration_elapsed"
                || report["ticks"].intValue != Int64(ticks) || times.count != ticks + 1 || times.first != 0
                || zip(times, times.dropFirst()).allSatisfy({ $1 > $0 }) == false {
                short.append("\(label)：\(report["status"]) \(report["reason"])，\(report["ticks"].intValue ?? -1) 拍，\(ai287Spacing(times))")
            }
            if !deltas.allSatisfy({ $0 >= 0.0099 }) { burst.append("\(label)（\(ai287Spacing(times))）") }
            let latest = ai287LatestSample(lateTick: afterTick + 1, stall: Double(stallMs) / 1_000, ticks: ticks, duration: duration)
            if times.last.map({ $0 > latest }) == true { overdue.append("\(label)：最后一个样本在 \(times.last ?? -1) 秒，上限 \(latest)）") }
        }
    }
    check(short.isEmpty, "收尾前被抢占 49 种位置与长度：拍数与样本数一种不少（\(short.count) 种偏少：\(short.joined(separator: "；"))）")
    check(burst.isEmpty, "收尾前被抢占 49 种位置与长度：没有一对样本挨得比半拍近（\(burst.joined(separator: "，"))）")
    check(overdue.isEmpty, "收尾前被抢占 49 种位置与长度：使能拖后的量不超过抢占本身加上剩余拍数各半拍（\(overdue.joined(separator: "；"))）")

    // D. 正常负载：每一拍都晚 7ms（不到半拍），下一拍照旧并回网格，到点时刻不变
    let normal = ai287Run(rig, AI287ControlledClock(latenessMs: 7).clock, duration: duration, label: "每拍晚 7ms")
    let normalTimes = ai287Times(normal)
    check(normal["status"].stringValue == "completed" && normal["ticks"].intValue == Int64(ticks) && normalTimes.count == ticks + 1,
          "每拍晚 7ms：\(ticks) 拍 \(ticks + 1) 个样本（实际 \(normal["status"])，\(normal["ticks"].intValue ?? -1) 拍，\(ai287Spacing(normalTimes))）")
    check(normalTimes.last.map { $0 > duration && $0 < duration + 0.012 } == true,
          "每拍晚 7ms：不到半拍的迟到不累积，最后一个样本仍在 2.5 秒附近（\(normalTimes.last ?? -1) 秒）")

    // E. 高负载：每一拍都晚 12ms（超过半拍），每一拍都顺延
    let loaded = ai287Run(rig, AI287ControlledClock(latenessMs: 12).clock, duration: duration, label: "每拍晚 12ms")
    let loadedTimes = ai287Times(loaded)
    let loadedDeltas = zip(loadedTimes, loadedTimes.dropFirst()).map { $1 - $0 }
    check(loaded["status"].stringValue == "completed" && loaded["ticks"].intValue == Int64(ticks) && loadedTimes.count == ticks + 1,
          "每拍晚 12ms：\(ticks) 拍 \(ticks + 1) 个样本（实际 \(loaded["status"])，\(loaded["ticks"].intValue ?? -1) 拍，\(ai287Spacing(loadedTimes))）")
    check(loadedDeltas.allSatisfy { $0 >= 0.0099 } && loadedTimes.last.map { $0 > duration && $0 < duration + 0.4 } == true,
          "每拍晚 12ms：每拍顺延、不连发，到点时刻被顺延量推后（\(ai287Spacing(loadedTimes))）")

    // F. 主动中止落在补做窗口里：被按住之后、剩余的拍做完之前，另一个会话 disable
    let abortClock = AI287ControlledClock(stallOnSleep: 121, stallMs: 212)
    let aborted = ai287Run(rig, abortClock.clock, duration: duration, label: "补做窗口里中止", beforeLaunch: { engine in
        // 第 124 次休眠在第 121 拍之后：此时第 119 拍已顺延到 2.59 秒，第 120、121 拍已补做，第 122 拍还没开始
        abortClock.setHook(sleep: 124) { [weak engine] in
            engine?.abort(AIDenial(code: .abortedByStopRequest, reason: "disabled_by_stop_request"))
        }
    })
    let abortedTimes = ai287Times(aborted)
    check(aborted["status"].stringValue == "aborted" && aborted["code"].stringValue == "ABORTED_BY_STOP_REQUEST"
          && aborted["reason"].stringValue == "disabled_by_stop_request",
          "补做窗口里中止：以 ABORTED_BY_STOP_REQUEST 收尾（实际 \(aborted["status"]) \(aborted["code"]) \(aborted["reason"])）")
    check(abortedTimes.count == 122 && aborted["ticks"].intValue == Int64(121),
          "补做窗口里中止：中止之后不再有样本，带着已经采到的 122 个（实际 \(abortedTimes.count) 个样本，\(aborted["ticks"].intValue ?? -1) 拍）")
    check(!rig.host.plane.isRobotEnabled, "补做窗口里中止：机器人已失能")

    // G. 补做不会越过租约：停顿 1.6 秒，超过续约间隔（1 秒），也超过硬停点（时长 + 1 秒）。用的是真时钟。
    //    机器人先被控制环按租约失能，引擎醒来时租约已经不在，试验按租约到点失败，不再补做任何一拍。
    guard let robot = rig.host.plane.embeddedSimulator else {
        check(false, "租约上限这一段拿得到仿真机器人")
        return
    }
    let realClock = AI287RealStallClock(stallOnSleep: 121, stallSeconds: 1.6)
    let stalledFor = 1.6
    let disabledAfter = AI287Moment()
    let watching = AI287Flag()
    let stalled = ai287Run(rig, realClock.clock, duration: duration, label: "停顿 1.6 秒", beforeLaunch: { _ in
        // 监视线程在引擎起来之前就位。只看机器人对象，不去问控制面：isEnabledNow 的初始值就是 false，
        // 先见过它为真，之后那次假才是真失能（#270）
        Thread.detachNewThread {
            var sawEnabled = false
            while !watching.isRaised {
                let enabled = robot.isEnabledNow
                if enabled { sawEnabled = true }
                if sawEnabled, let began = realClock.stallBegan, !enabled {
                    disabledAfter.set(ai287Now() - began)
                    return
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
    })
    watching.raise()
    let stalledTimes = ai287Times(stalled)
    let robotOff = disabledAfter.at
    check(stalled["status"].stringValue == "aborted" && stalled["code"].stringValue == "TIMEOUT_AUTO_DISABLED"
          && ["lease_renewal_overdue", "enable_duration_limit_reached"].contains(stalled["reason"].stringValue ?? ""),
          "停顿 1.6 秒：试验按租约到点失败收尾（实际 \(stalled["status"]) \(stalled["code"]) \(stalled["reason"])）")
    check(stalledTimes.count == 119 && stalled["ticks"].intValue == Int64(118),
          "停顿 1.6 秒：醒来之后不再补做任何一拍，带着停顿前采到的 119 个（实际 \(stalledTimes.count) 个样本，\(stalled["ticks"].intValue ?? -1) 拍）")
    check(robotOff.map { $0 < stalledFor - 0.15 } == true,
          "停顿 1.6 秒：机器人在引擎醒来之前就已经失能，离停顿开始 \(robotOff.map { "\($0)s" } ?? "没见到")")
    check(!robot.isEnabledNow && !rig.host.plane.isRobotEnabled && rig.host.plane.statusJSON["lease"] == .null,
          "停顿 1.6 秒：收尾后机器人失能、租约不在（robot \(robot.isEnabledNow)，lease \(rig.host.plane.statusJSON["lease"])）")

    // H. 同一次抢占放到真时钟上：线程真的被按住 212ms，其余节拍走系统定时器。与失败那一次同一种摆法
    let real = ai287Run(rig, AI287RealStallClock(stallOnSleep: 121, stallSeconds: 0.212).clock, duration: duration, label: "真睡 212ms")
    let realTimes = ai287Times(real)
    let realDeltas = zip(realTimes, realTimes.dropFirst()).map { $1 - $0 }
    check(real["status"].stringValue == "completed" && real["ticks"].intValue == Int64(ticks) && realTimes.count == ticks + 1,
          "真睡 212ms：到点收尾，\(ticks) 拍 \(ticks + 1) 个样本（实际 \(real["status"])，\(real["ticks"].intValue ?? -1) 拍，\(ai287Spacing(realTimes))）")
    check(realTimes.count == ticks + 1 && realDeltas.allSatisfy { $0 >= 0.0099 }
          && realTimes.last.map { $0 > duration && $0 < duration + 0.5 } == true,
          "真睡 212ms：顺延的拍每个不小于半拍，使能比请求时长多出的量与抢占同量级（\(ai287Spacing(realTimes))）")

    // I. 休眠按整毫秒截断的时钟（Windows 上 Thread.sleep 就是这样）：要睡 9.9 毫秒只走 9 毫秒。
    //    顺延的那一拍会早于到期点不到 1 毫秒，与上一拍的间隔就不到半拍；拍数与样本数不受影响
    let truncated = ai287Run(rig, AI287TruncatingClock(stallOnSleep: 121, stallMs: 212).clock, duration: duration, label: "整毫秒截断")
    let truncatedTimes = ai287Times(truncated)
    let truncatedDeltas = zip(truncatedTimes, truncatedTimes.dropFirst()).map { $1 - $0 }
    check(truncated["status"].stringValue == "completed" && truncated["ticks"].intValue == Int64(ticks)
          && truncatedTimes.count == ticks + 1,
          "整毫秒截断：到点收尾，\(ticks) 拍 \(ticks + 1) 个样本（实际 \(truncated["status"])，\(truncated["ticks"].intValue ?? -1) 拍，\(ai287Spacing(truncatedTimes))）")
    check(truncatedDeltas.allSatisfy { $0 >= 0.0099 },
          "整毫秒截断：没有一拍早于到期点，相邻两拍仍每个不小于半拍（最小间隔 \(truncatedDeltas.min().map { "\($0)s" } ?? "无")）")
}
#endif
