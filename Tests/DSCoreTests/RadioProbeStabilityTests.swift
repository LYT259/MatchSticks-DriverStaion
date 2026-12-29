import Foundation
import DSCore

// MARK: - RadioProbe 确定性回归（#545）
//
// 用虚拟时间驱动整台状态机：节拍器持有虚拟时钟，探测器按脚本返回结局并把时钟推进「这次探测
// 花了多久」。这个文件不靠真实睡眠做断言，三平台跑出来的时间线逐拍相同。时间参数取
// 2026-12-25 roboRIO 2.0 + OM5P 有线直连抓包的实测值：macOS 对同网段主机的 RST 有一次
// ECN SYN-RST 回退，正常探测 1.001s；丢一个包要等第 3 个 SYN，2.0003–2.0030s 才拿到 ECONNREFUSED。

/// 虚拟节拍器：fireNext() 把时钟推进到下一拍，并在 probe queue 上同步执行那一拍。
final class VirtualRadioProbeScheduler: RadioProbeScheduler {
    private let lock = NSLock()
    private var clock: TimeInterval = 0
    private var pending: (delay: TimeInterval, queue: DispatchQueue, fire: () -> Void)?
    private(set) var scheduled: [(delay: TimeInterval, leeway: TimeInterval)] = []
    private(set) var cancellations = 0

    var now: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return clock
    }

    func schedule(after delay: TimeInterval, leeway: TimeInterval, on queue: DispatchQueue,
                  fire: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        scheduled.append((delay, leeway))
        pending = (delay, queue, fire)
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        pending = nil
        cancellations += 1
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        clock += seconds
    }

    var hasPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return pending != nil
    }

    /// 下一拍还要等多久；没有待触发的节拍时为 nil
    var nextTickIn: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return pending?.delay
    }

    /// 推进到下一拍并同步执行；没有待触发的节拍时返回 false
    @discardableResult
    func fireNext() -> Bool {
        lock.lock()
        guard let p = pending else {
            lock.unlock()
            return false
        }
        pending = nil
        clock += max(0, p.delay)
        lock.unlock()
        p.queue.sync(execute: p.fire)
        return true
    }

    /// 连续执行直到没有待触发的节拍（上限 maxTicks 拍），返回执行的拍数
    @discardableResult
    func fireAll(maxTicks: Int = 64) -> Int {
        var fired = 0
        while fired < maxTicks, fireNext() { fired += 1 }
        return fired
    }
}

/// 脚本化探测器：每次按序取一条（结局, 耗时, 探测期间的动作）；脚本用完后一律当作「refused、1.001s」。
final class ScriptedRadioProber {
    struct Step {
        var outcome: RadioProbe.Outcome
        var duration: TimeInterval
        /// 在这次探测「进行中」执行，用来模拟探测期间换目标或停止
        var during: (() -> Void)?

        init(_ outcome: RadioProbe.Outcome, _ duration: TimeInterval, during: (() -> Void)? = nil) {
            self.outcome = outcome
            self.duration = duration
            self.during = during
        }
    }

    private let lock = NSLock()
    private var steps: [Step]
    private let scheduler: VirtualRadioProbeScheduler
    private(set) var calls: [(host: String, port: UInt16, timeout: TimeInterval)] = []

    init(_ steps: [Step], scheduler: VirtualRadioProbeScheduler) {
        self.steps = steps
        self.scheduler = scheduler
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return calls.count
    }

    func call(_ index: Int) -> (host: String, port: UInt16, timeout: TimeInterval)? {
        lock.lock(); defer { lock.unlock() }
        return index < calls.count ? calls[index] : nil
    }

    func prober(_ host: String, _ port: UInt16, _ timeout: TimeInterval) -> RadioProbe.Outcome {
        lock.lock()
        let step = steps.isEmpty ? Step(.refused, 1.001) : steps.removeFirst()
        calls.append((host, port, timeout))
        lock.unlock()
        step.during?()
        scheduler.advance(step.duration)
        return step.outcome
    }
}

private typealias Step = ScriptedRadioProber.Step

/// 让「探测期间的动作」能拿到探测句柄（步骤要先于 RadioProbe 构造）
private final class RadioProbeHolder {
    private let lock = NSLock()
    private var value: RadioProbe?
    func set(_ probe: RadioProbe) { lock.lock(); value = probe; lock.unlock() }
    func get() -> RadioProbe? { lock.lock(); defer { lock.unlock() }; return value }
}

/// 录制 onResult / onVerdict，并记下各自发生时的虚拟时刻。
final class RadioProbeRecorder {
    private let lock = NSLock()
    private let scheduler: VirtualRadioProbeScheduler
    private var storedResults: [(at: TimeInterval, reachable: Bool)] = []
    private var storedVerdicts: [(at: TimeInterval, verdict: RadioProbe.Verdict)] = []

    init(_ scheduler: VirtualRadioProbeScheduler) { self.scheduler = scheduler }

    var resultValues: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return storedResults.map { $0.reachable }
    }

    var verdictList: [RadioProbe.Verdict] {
        lock.lock(); defer { lock.unlock() }
        return storedVerdicts.map { $0.verdict }
    }

    var verdictTimes: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return storedVerdicts.map { $0.at }
    }

    /// 第一次从在线翻成离线的虚拟时刻
    var firstOfflineAt: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        var wasOnline = false
        for item in storedResults {
            if item.reachable {
                wasOnline = true
            } else if wasOnline {
                return item.at
            }
        }
        return nil
    }

    func attach(to probe: RadioProbe) {
        probe.onResult = { [self] reachable in
            lock.lock(); defer { lock.unlock() }
            storedResults.append((scheduler.now, reachable))
        }
        probe.onVerdict = { [self] verdict in
            lock.lock(); defer { lock.unlock() }
            storedVerdicts.append((scheduler.now, verdict))
        }
    }
}

/// 可在探测期间被改掉的目标盒
final class RadioTargetTestBox {
    private let lock = NSLock()
    private var value: RadioProbe.Target?

    init(_ value: RadioProbe.Target?) { self.value = value }
    func set(_ target: RadioProbe.Target?) { lock.lock(); value = target; lock.unlock() }
    func get() -> RadioProbe.Target? { lock.lock(); defer { lock.unlock() }; return value }
}

private let radioA: RadioProbe.Target = (host: "10.88.10.1", port: 80)
private let radioB: RadioProbe.Target = (host: "10.25.90.1", port: 80)

/// 生产默认参数（interval 2.0 / timeout 2.5 / 连续 2 次超时判离线）
private func stabilityConfiguration(timeout: TimeInterval = 2.5, strikes: Int = 2) -> RadioProbe.Configuration {
    RadioProbe.Configuration(interval: 2.0, timeout: timeout, port: 80, offlineTimeoutStrikes: strikes)
}

private func makeStabilityProbe(configuration: RadioProbe.Configuration = stabilityConfiguration(),
                                box: RadioTargetTestBox = RadioTargetTestBox(radioA),
                                steps: [ScriptedRadioProber.Step]) -> (
    probe: RadioProbe, scheduler: VirtualRadioProbeScheduler, prober: ScriptedRadioProber,
    recorder: RadioProbeRecorder, box: RadioTargetTestBox) {
    let scheduler = VirtualRadioProbeScheduler()
    let scripted = ScriptedRadioProber(steps, scheduler: scheduler)
    let recorder = RadioProbeRecorder(scheduler)
    let probe = RadioProbe(configuration: configuration, scheduler: scheduler)
    probe.hostProvider = { box.get() }
    probe.prober = scripted.prober
    recorder.attach(to: probe)
    probe.start()
    probe.waitUntilQueuedWorkCompletes()
    return (probe, scheduler, scripted, recorder, box)
}

private func approx(_ a: TimeInterval, _ b: TimeInterval, tolerance: TimeInterval = 0.0005) -> Bool {
    abs(a - b) <= tolerance
}

private func isUnconfirmedTimeout(_ verdict: RadioProbe.Verdict, strikes: Int? = nil) -> Bool {
    if case .timeoutUnconfirmed(let count) = verdict { return strikes == nil || strikes == count }
    return false
}

// 2026-12-25 台架抓包里 382 组 Radio 10.T.E.1:80 探测，每组折算成「内核最终接受 RST 的时刻」
// （相对该组首个 SYN，秒）。362 组是常规的 1.001s；17 组丢了一个包，结果落到 2.0003–2.0028s——其中 16 组抓到了
// 第 3 个 SYN 的 RST，另 1 组（17:13:07）DS 在 SYN#3 发出前就到了截止、关了套接字，按实测重传间隔 1.0009s 推算；
// 2 组是抓包起止处的半截探测。最后一组（17:22:03 网卡消失）是真断线，不是闪动样本，未列入。
// 重放按最坏情况计：越过截止的组都算超时。当天实际超时的是其中调度输掉赛跑的那部分（会话 0 基本都超时，
// 主会话 368 次只超时 1 次）。
private let issue545AcceptedRSTTimes: [TimeInterval] = [
    0.0003, 1.0016, 1.0011, 1.0007, 1.0008, 1.0017, 1.0006, 1.0016, 2.0014, 1.0015, 1.0008, 1.0009, 1.0011, 1.0011,
    1.0011, 1.0001, 1.0013, 1.0015, 1.0013, 1.0014, 2.0024, 1.0007, 1.0006, 1.0013, 1.0018, 1.0010, 1.0014, 1.0011,
    1.0013, 1.0015, 1.0017, 1.0014, 1.0008, 1.0010, 1.0013, 1.0013, 1.0001, 1.0018, 1.0015, 1.0015, 2.0021, 1.0011,
    1.0011, 1.0009, 1.0012, 1.0002, 1.0010, 1.0000, 1.0003, 1.0004, 1.0003, 1.0005, 1.0001, 1.0000, 1.0012, 1.0013,
    1.0017, 2.0018, 1.0021, 1.0018, 1.0016, 1.0008, 1.0013, 1.0013, 1.0010, 1.0014, 1.0008, 1.0015, 1.0009, 1.0008,
    1.0015, 1.0010, 1.0015, 1.0010, 1.0006, 1.0018, 1.0004, 1.0014, 1.0010, 1.0014, 1.0007, 1.0010, 1.0017, 1.0010,
    1.0018, 1.0014, 1.0013, 1.0009, 1.0012, 1.0009, 1.0015, 1.0017, 1.0016, 1.0012, 1.0016, 1.0001, 1.0015, 1.0009,
    1.0007, 1.0008, 1.0015, 1.0011, 1.0000, 1.0017, 2.0018, 1.0019, 2.0023, 1.0008, 1.0013, 1.0002, 2.0018, 0.9998,
    1.0014, 2.0026, 1.0012, 1.0010, 1.0004, 2.0028, 1.0004, 1.0015, 1.0015, 1.0016, 1.0010, 1.0007, 1.0019, 1.0009,
    1.0014, 1.0013, 1.0011, 1.0017, 1.0013, 1.0011, 1.0016, 1.0016, 1.0016, 1.0015, 1.0010, 1.0014, 1.0005, 1.0010,
    1.0017, 1.0013, 1.0007, 1.0010, 1.0012, 1.0016, 1.0014, 1.0012, 2.0023, 1.0015, 1.0010, 1.0009, 1.0014, 1.0009,
    1.0003, 1.0014, 2.0020, 1.0006, 1.0018, 1.0010, 1.0000, 1.0003, 1.0002, 1.0015, 1.0015, 1.0010, 1.0011, 1.0014,
    1.0004, 1.0009, 1.0008, 1.0012, 1.0009, 0.9995, 1.0003, 1.0007, 1.0012, 1.0004, 1.0017, 1.0008, 2.0003, 1.0016,
    1.0014, 1.0011, 1.0015, 1.0005, 1.0006, 1.0016, 1.0003, 2.0023, 1.0017, 1.0007, 1.0002, 1.0008, 1.0008, 1.0008,
    1.0013, 1.0014, 1.0008, 1.0010, 1.0009, 1.0005, 1.0008, 1.0015, 1.0008, 1.0011, 1.0016, 2.0011, 1.0008, 1.0018,
    1.0008, 1.0011, 1.0010, 1.0008, 1.0010, 1.0005, 1.0005, 1.0014, 1.0004, 1.0010, 1.0006, 1.0006, 1.0013, 1.0008,
    1.0007, 2.0005, 1.0008, 1.0015, 1.0010, 1.0020, 1.0004, 1.0007, 1.0017, 1.0014, 1.0007, 1.0017, 1.0015, 1.0015,
    1.0007, 0.9998, 1.0009, 1.0018, 1.0006, 1.0007, 2.0017, 1.0002, 1.0017, 1.0014, 1.0017, 1.0017, 1.0015, 1.0016,
    0.9998, 1.0012, 1.0012, 1.0015, 1.0007, 1.0007, 1.0006, 1.0017, 1.0017, 1.0015, 1.0006, 1.0011, 1.0016, 1.0014,
    1.0011, 1.0013, 1.0012, 1.0005, 1.0010, 1.0010, 1.0015, 1.0008, 1.0010, 1.0017, 1.0003, 1.0002, 1.0009, 1.0012,
    1.0001, 1.0014, 1.0011, 1.0008, 1.0004, 1.0009, 1.0012, 1.0013, 1.0011, 1.0015, 1.0019, 1.0015, 1.0012, 1.0005,
    1.0015, 1.0005, 1.0012, 1.0011, 1.0015, 1.0018, 1.0015, 1.0013, 1.0014, 1.0019, 1.0018, 1.0016, 1.0013, 1.0008,
    1.0003, 1.0017, 1.0012, 1.0017, 1.0009, 1.0015, 1.0014, 1.0000, 1.0008, 1.0010, 1.0007, 1.0013, 1.0009, 1.0009,
    1.0009, 1.0014, 1.0011, 1.0014, 1.0000, 1.0008, 1.0012, 1.0009, 1.0012, 1.0014, 1.0004, 1.0008, 1.0013, 1.0015,
    1.0010, 1.0011, 1.0008, 1.0018, 1.0009, 1.0007, 1.0011, 1.0010, 1.0017, 1.0012, 1.0010, 2.0026, 1.0011, 1.0013,
    1.0015, 1.0007, 1.0008, 1.0012, 1.0014, 1.0012, 1.0012, 1.0014, 1.0008, 1.0016, 1.0007, 1.0010, 1.0016, 1.0002,
    1.0013, 1.0011, 1.0015, 1.0011, 1.0014, 1.0009, 1.0000, 1.0004, 1.0012, 1.0010, 1.0008, 1.0011, 1.0008, 1.0014,
    1.0005, 1.0009, 1.0010
]

// MARK: 1–2 常规在线；connected 与 refused 都算在线

private func radioProbeStabilitySteadyOnlineTests() {
    let kit = makeStabilityProbe(steps: [
        Step(.connected, 0.0012), Step(.refused, 1.001), Step(.refused, 1.001), Step(.connected, 0.0012), Step(.refused, 1.001),
    ])
    for _ in 0..<5 { kit.scheduler.fireNext() }
    check(kit.probe.probeAttempts == 5, "连续探测 5 次（got \(kit.probe.probeAttempts)）")
    check(kit.probe.isReachable, "有应答即在线")
    check(kit.recorder.resultValues == [true], "常规在线只在第一次有应答时回调一次 true（got \(kit.recorder.resultValues)）")
    check(kit.recorder.verdictList.first == .reachable(.connected), "第一拍判定 connected（got \(String(describing: kit.recorder.verdictList.first))）")
    check(kit.recorder.verdictList.allSatisfy {
        $0 == .reachable(.refused) || $0 == .reachable(.connected)
    }, "每一拍都判在线（OM5P:80 的 refused 与监听端口的 connected 都算）")
    check(kit.recorder.verdictList.filter { $0 == .reachable(.refused) }.count == 3
          && kit.recorder.verdictList.filter { $0 == .reachable(.connected) }.count == 2,
          "判定与脚本一致：3 次 refused、2 次 connected（got \(kit.recorder.verdictList)）")
    check(kit.probe.lastVerdict == .reachable(.refused), "lastVerdict 跟到最新一拍")

    // 节拍：下一拍 = 上一拍起点 + interval，探测耗时从间隔里扣；常规拍带 1s leeway
    let delays = kit.scheduler.scheduled.map { $0.delay }
    check(approx(delays[0], 0) && approx(kit.scheduler.scheduled[0].leeway, 0), "start 后立即探第一拍且不带 leeway")
    check(approx(kit.scheduler.now, 9.001, tolerance: 0.002), "5 拍后虚拟时刻 = 4 个 interval + 1.001s（got \(kit.scheduler.now)）")
    check(approx(kit.scheduler.nextTickIn ?? -1, 2.0 - 1.001), "常规拍之后等 interval − 探测耗时（got \(kit.scheduler.nextTickIn ?? -1)）")
    check(kit.scheduler.scheduled.dropFirst().allSatisfy { approx($0.leeway, 1.0) }, "常规拍保留 1s leeway")
    check(kit.prober.call(0)?.host == radioA.host && kit.prober.call(0)?.port == radioA.port, "探测的是 hostProvider 给出的目标")
    check(kit.prober.call(0)?.timeout == 2.5, "探测器拿到的截止时间 = configuration.timeout（got \(kit.prober.call(0)?.timeout ?? -1)）")
}

// MARK: 3 一次短暂超时后立即恢复：不翻灯，并立刻补测

private func radioProbeStabilitySingleTimeoutTests() {
    let kit = makeStabilityProbe(steps: [
        Step(.refused, 1.001), Step(.refused, 1.001), Step(.timedOut, 2.5), Step(.refused, 1.001), Step(.refused, 1.001),
    ])
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    kit.scheduler.fireNext()                                   // 第 3 拍在 4.0s 起跑
    check(kit.probe.isReachable, "单次静默超时后仍显示在线")
    check(kit.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1), "判定记为未确认超时（got \(kit.probe.lastVerdict)）")
    check(approx(kit.scheduler.now, 4.0 + 2.5), "超时的探测等满 timeout 才返回（got \(kit.scheduler.now)）")
    check(approx(kit.scheduler.nextTickIn ?? -1, 0), "超时后下一拍不等 interval，立刻补测（got \(kit.scheduler.nextTickIn ?? -1)）")
    check(approx(kit.scheduler.scheduled.last?.leeway ?? -1, 0), "补测拍不带 leeway")
    kit.scheduler.fireNext()                                   // 6.5s 起跑的补测
    check(kit.probe.isReachable && kit.probe.lastVerdict == .reachable(.refused), "补测有应答 → 在线")
    check(approx(kit.scheduler.nextTickIn ?? -1, 2.0 - 1.001), "有应答后回到常规节拍")
    kit.scheduler.fireNext()
    check(kit.recorder.resultValues == [true], "全程只回调过一次 true，没有任何 false（got \(kit.recorder.resultValues)）")
    check(kit.recorder.verdictList.filter { isUnconfirmedTimeout($0) }.count == 1, "恰好一次未确认超时")
}

// MARK: 4 连续多轮超时：第 2 次才离线，之后每一拍都补测

private func radioProbeStabilityConsecutiveTimeoutTests() {
    let kit = makeStabilityProbe(steps: (0..<4).map { _ in Step(.timedOut, 2.5) })
    kit.scheduler.fireNext()
    check(!kit.probe.isReachable && kit.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1), "第 1 次超时不判离线")
    check(kit.recorder.resultValues.isEmpty, "第 1 次超时不产生回调（got \(kit.recorder.resultValues)）")
    kit.scheduler.fireNext()
    check(!kit.probe.isReachable && kit.probe.lastVerdict == .offline, "连续第 2 次超时 → 确认离线")
    check(approx(kit.scheduler.now, 5.0), "确认离线发生在第一次静默探测开始后 2 × timeout（got \(kit.scheduler.now)）")
    check(kit.recorder.resultValues.isEmpty, "本来就是离线态，离线判定不重复回调")
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    check(kit.probe.lastVerdict == .offline, "继续超时保持离线")
    check(kit.scheduler.scheduled.dropFirst().allSatisfy { approx($0.delay, 0) && approx($0.leeway, 0) }, "离线期间每拍都立刻补测")

    // 从在线态进入连续超时：只在第 2 次超时那一刻回调一次 false
    let online = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.timedOut, 2.5), Step(.timedOut, 2.5), Step(.timedOut, 2.5)])
    for _ in 0..<4 { online.scheduler.fireNext() }
    check(online.recorder.resultValues == [true, false], "在线 → 连续超时：true 一次、false 一次（got \(online.recorder.resultValues)）")
    check(approx(online.recorder.firstOfflineAt ?? -1, 2.0 + 5.0), "false 回调在第 2 次超时那一刻（got \(online.recorder.firstOfflineAt ?? -1)）")

    // 只要把阈值设成 1，就是旧行为：一次超时即离线
    let legacy = makeStabilityProbe(configuration: stabilityConfiguration(timeout: 2.0, strikes: 1),
                                     steps: [Step(.refused, 1.001), Step(.timedOut, 2.0)])
    for _ in 0..<2 { legacy.scheduler.fireNext() }
    check(legacy.recorder.resultValues == [true, false], "阈值 1 时单次超时即离线，复现旧行为（got \(legacy.recorder.resultValues)）")
    check(approx(legacy.recorder.firstOfflineAt ?? -1, 2.0 + 2.0), "旧行为在 2.0s 后就翻离线")
}

// MARK: 5 明确不可达 / 探测报错：立即离线，不去抖（#221 的严格绑定 .noMatch 走这一类）

private func radioProbeStabilityExplicitFailureTests() {
    // 在线 → unreachable：一拍即离线，恢复也只要一拍
    let kit = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.unreachable, 0.0002), Step(.unreachable, 0.0002), Step(.refused, 1.001)])
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    check(!kit.probe.isReachable, "明确不可达：单次结果立即离线")
    check(kit.probe.lastVerdict == .unreachable, "判定为 unreachable（got \(kit.probe.lastVerdict)）")
    check(kit.recorder.resultValues == [true, false], "回调序列 true → false（got \(kit.recorder.resultValues)）")
    check(approx(kit.recorder.verdictTimes[1], 2.0 + 0.0002), "明确不可达在下一拍拿到结果时立即离线，没有等第二次失败（got \(kit.recorder.verdictTimes[1])）")
    check(approx(kit.scheduler.nextTickIn ?? -1, 2.0 - 0.0002), "不可达不是超时，下一拍照常等一个 interval")
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    check(kit.probe.isReachable && kit.recorder.resultValues == [true, false, true], "接口回来后下一拍有应答即恢复在线")

    // 一次未确认超时之后遇到明确不可达：同样立即离线，不等着凑第 2 次超时
    let mixed = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.timedOut, 2.5), Step(.unreachable, 0.0002)])
    for _ in 0..<3 { mixed.scheduler.fireNext() }
    check(mixed.recorder.resultValues == [true, false], "超时 1 次 + 明确不可达 → 立即离线（got \(mixed.recorder.resultValues)）")
    check(mixed.probe.lastVerdict == .unreachable, "判定为 unreachable（got \(mixed.probe.lastVerdict)）")

    // 探测报错（如套接字创建失败）也是明确失败
    let errored = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.error(errno: 54), 0.0001)])
    for _ in 0..<2 { errored.scheduler.fireNext() }
    check(!errored.probe.isReachable && errored.probe.lastVerdict == .probeFailed(errno: 54), "报错立即离线并带出错误码")
    check(errored.recorder.resultValues == [true, false], "回调 true → false（got \(errored.recorder.resultValues)）")

    // 连续超时只连着算：中间有过应答就清零
    let reset = makeStabilityProbe(steps: [Step(.timedOut, 2.5), Step(.refused, 1.001), Step(.timedOut, 2.5)])
    for _ in 0..<3 { reset.scheduler.fireNext() }
    check(reset.probe.isReachable, "中间有过应答，前后两次超时不连算，仍在线")
    check(reset.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1), "后一次超时重新从 1 计（got \(reset.probe.lastVerdict)）")
}

// MARK: 6–7 静默黑洞（拔线等价物）的检测上界与恢复

/// 先跑 3 拍常规在线，然后在最后一次应答之后 onset 秒断链，量「断链 → 翻离线」用了多久。
private func blackholeDetectionDelay(healthyDuration: TimeInterval, timeout: TimeInterval, strikes: Int,
                                     onset: TimeInterval) -> TimeInterval? {
    var steps = (0..<3).map { _ in Step(.refused, healthyDuration) }
    steps.append(contentsOf: (0..<6).map { _ in Step(.timedOut, timeout) })
    let kit = makeStabilityProbe(configuration: stabilityConfiguration(timeout: timeout, strikes: strikes), steps: steps)
    for _ in 0..<3 { kit.scheduler.fireNext() }
    let lastAnswerAt = kit.scheduler.now
    kit.scheduler.fireAll(maxTicks: 9)
    guard let offlineAt = kit.recorder.firstOfflineAt, offlineAt >= lastAnswerAt else { return nil }
    return offlineAt - (lastAnswerAt + onset)
}

private func radioProbeStabilityBlackholeBoundTests() {
    let interval = 2.0
    // 上界 = 断链到下一次探测起点的空档（≤ interval − 最后一次探测耗时）+ 连续超时次数 × timeout
    for (label, healthy) in [("macOS ECN 回退路径，探测 1.001s", 1.001), ("ECN opt-out 生效，探测 0.001s", 0.001)] {
        var worst = 0.0
        for i in 0...20 {
            let onset = Double(i) * 0.05
            guard let delay = blackholeDetectionDelay(healthyDuration: healthy, timeout: 2.5, strikes: 2, onset: onset) else {
                check(false, "\(label)：onset \(onset)s 的黑洞未被检出")
                continue
            }
            worst = max(worst, delay)
            check(delay <= (interval - healthy) + 2 * 2.5 + 0.001,
                  "\(label)：onset \(onset)s 时断链检测 \(delay)s 没超过 (interval − 探测耗时) + 2 × timeout")
        }
        print("    [radioProbeStabilityBlackholeBound] \(label)：静默黑洞最坏检测时延 \(String(format: "%.3f", worst))s")
    }
    // 旧行为（timeout 2.0s、单次超时即离线）用同一个量法做对照
    var legacyWorst = 0.0
    for i in 0...20 {
        if let delay = blackholeDetectionDelay(healthyDuration: 1.001, timeout: 2.0, strikes: 1, onset: Double(i) * 0.05) {
            legacyWorst = max(legacyWorst, delay)
        }
    }
    check(approx(legacyWorst, 3.0, tolerance: 0.02), "旧行为的静默黑洞检测上界约 3.0s（got \(legacyWorst)）")
    print("    [radioProbeStabilityBlackholeBound] 旧行为（timeout 2.0s、单次超时即离线）：最坏 \(String(format: "%.3f", legacyWorst))s")

    // 恢复：离线期间每 timeout 补测一次，一有应答立即翻回
    var steps = (0..<2).map { _ in Step(.refused, 1.001) }
    steps.append(contentsOf: (0..<3).map { _ in Step(.timedOut, 2.5) })
    steps.append(Step(.refused, 1.001))
    let kit = makeStabilityProbe(steps: steps)
    for _ in 0..<6 { kit.scheduler.fireNext() }
    check(kit.recorder.resultValues == [true, false, true], "在线 → 黑洞离线 → 恢复在线（got \(kit.recorder.resultValues)）")
    // 两拍常规在线到 3.001s；4.0s 起跑的探测超时（6.5s）→ 立刻补测再超时（9.0s，离线）
    // → 再补测超时（11.5s）→ 再补测有应答（12.501s）
    check(approx(kit.recorder.verdictTimes.last ?? -1, 4.0 + 2.5 + 2.5 + 2.5 + 1.001),
          "离线后每个 timeout 节拍补测一次，恢复那次 1.001s 后有应答（got \(kit.recorder.verdictTimes.last ?? -1)）")
    check(approx(kit.scheduler.now, 4.0 + 2.5 + 2.5 + 2.5 + 1.001),
          "第 6 拍结束时的虚拟时刻（got \(kit.scheduler.now)）")
    check(approx(kit.scheduler.nextTickIn ?? -1, 2.0 - 1.001), "恢复后回到常规节拍")
}

// MARK: 8 无目标、目标切换、停止 / 重启、迟到结果

private func radioProbeStabilityTargetLifecycleTests() {
    // 无目标：不探测、离线，每个 interval 再看一次
    let empty = makeStabilityProbe(box: RadioTargetTestBox(nil), steps: [])
    empty.scheduler.fireNext(); empty.scheduler.fireNext()
    check(empty.probe.probeAttempts == 0 && !empty.probe.isReachable, "无目标：不探测、离线")
    check(approx(empty.scheduler.nextTickIn ?? -1, 2.0), "无目标时每个 interval 重新看一次目标")
    check(empty.recorder.resultValues.isEmpty && empty.recorder.verdictList.isEmpty, "一开始就无目标：不产生回调也不刷判定")
    empty.box.set(radioA)
    empty.scheduler.fireNext()
    check(empty.probe.isReachable && empty.probe.probeAttempts == 1, "目标出现 → 下一拍探测并在线")
    check(empty.recorder.verdictList == [.targetChanged, .reachable(.refused)], "无目标 → 有目标记一次目标切换，随后判定来自新目标（got \(empty.recorder.verdictList)）")

    // 空闲时换目标：下一拍先作废旧目标的在线态，再探新目标；连续超时计数不跨目标
    let idle = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.timedOut, 2.5), Step(.timedOut, 2.5)])
    idle.scheduler.fireNext()
    check(idle.probe.isReachable, "旧目标在线")
    idle.box.set(radioB)
    idle.scheduler.fireNext()
    check(idle.recorder.resultValues == [true, false], "换目标：旧目标的在线态立即作废并回调 false（got \(idle.recorder.resultValues)）")
    check(idle.recorder.verdictList == [.reachable(.refused), .targetChanged, .timeoutUnconfirmed(strikes: 1)],
          "判定顺序：旧目标在线 → 目标切换 → 新目标第 1 次超时（got \(idle.recorder.verdictList)）")
    check(idle.prober.call(1)?.host == radioB.host && idle.prober.call(1)?.port == radioB.port, "切换后探的是新目标（got \(idle.prober.call(1)?.host ?? "nil")）")
    idle.scheduler.fireNext()
    check(idle.probe.lastVerdict == .offline, "新目标连续第 2 次超时才离线")

    // 换到无目标：同样作废旧在线态
    let toNil = makeStabilityProbe(steps: [Step(.refused, 1.001)])
    toNil.scheduler.fireNext()
    toNil.box.set(nil)
    toNil.scheduler.fireNext()
    check(toNil.recorder.resultValues == [true, false] && toNil.probe.lastVerdict == .noTarget, "目标清空 → 作废旧在线态，判定 noTarget（got \(toNil.recorder.resultValues)）")
    check(toNil.probe.probeAttempts == 1 && approx(toNil.scheduler.nextTickIn ?? -1, 2.0), "无目标不再探测，按 interval 再看")

    // 旧目标超时 1 次 → 换目标 → 新目标超时 1 次：不得直接离线
    let carry = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.timedOut, 2.5), Step(.refused, 1.001), Step(.timedOut, 2.5)])
    carry.scheduler.fireNext(); carry.scheduler.fireNext()
    check(isUnconfirmedTimeout(carry.probe.lastVerdict, strikes: 1), "旧目标记了 1 次超时")
    carry.box.set(radioB)
    carry.scheduler.fireNext(); carry.scheduler.fireNext()
    check(carry.probe.isReachable && carry.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1),
          "连续超时计数不跨目标：新目标只从 1 计（got \(carry.probe.lastVerdict)）")
    check(carry.recorder.resultValues == [true, false, true], "换目标时 false，新目标有应答后 true（got \(carry.recorder.resultValues)）")
}

private func radioProbeStabilityLateResultTests() {
    // 旧目标的探测在途时换了目标：迟到的「有应答」属于旧目标，不得把新目标写成在线
    let box = RadioTargetTestBox(radioA)
    let kit = makeStabilityProbe(box: box, steps: [
        Step(.refused, 1.001), Step(.refused, 1.001), Step(.refused, 1.001, during: { box.set(radioB) }), Step(.timedOut, 2.5), Step(.timedOut, 2.5),
    ])
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    check(kit.probe.isReachable, "旧目标在线")
    kit.scheduler.fireNext()                                  // 第 3 拍探测期间换目标
    check(!kit.probe.isReachable, "旧目标迟到的有应答不覆盖新目标：新目标仍是离线态")
    check(kit.recorder.resultValues == [true, false], "只作废旧在线态，没有再写 true（got \(kit.recorder.resultValues)）")
    check(kit.probe.lastVerdict == .targetChanged, "判定为目标切换（got \(kit.probe.lastVerdict)）")
    check(approx(kit.scheduler.nextTickIn ?? -1, 0), "发现目标换了就立刻探新目标，不等 interval（got \(kit.scheduler.nextTickIn ?? -1)）")
    kit.scheduler.fireNext(); kit.scheduler.fireNext()
    check(kit.prober.call(3)?.host == radioB.host && kit.prober.call(4)?.host == radioB.host, "之后探的都是新目标")
    check(kit.recorder.verdictList == [.reachable(.refused), .reachable(.refused), .targetChanged,
                                       .timeoutUnconfirmed(strikes: 1), .offline],
          "目标切换只报一次，随后的判定都属于新目标（got \(kit.recorder.verdictList)）")
    check(kit.probe.lastVerdict == .offline && approx(kit.scheduler.now, 4.0 + 1.001 + 2.5 + 2.5, tolerance: 0.002),
          "新目标从零开始计：两次超时才离线（got \(kit.probe.lastVerdict)，\(kit.scheduler.now)）")

    // 迟到的是超时：不能给新目标记一次超时
    let lateBox = RadioTargetTestBox(radioA)
    let late = makeStabilityProbe(box: lateBox, steps: [
        Step(.refused, 1.001), Step(.timedOut, 2.5, during: { lateBox.set(radioB) }), Step(.timedOut, 2.5), Step(.timedOut, 2.5),
    ])
    late.scheduler.fireNext(); late.scheduler.fireNext()
    check(late.probe.lastVerdict == .targetChanged, "迟到的超时同样作废（got \(late.probe.lastVerdict)）")
    late.scheduler.fireNext()
    check(late.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1), "新目标只记了自己的第 1 次超时（got \(late.probe.lastVerdict)）")
    check(late.recorder.verdictList == [.reachable(.refused), .targetChanged, .timeoutUnconfirmed(strikes: 1)],
          "迟到的超时不计入新目标，目标切换只报一次（got \(late.recorder.verdictList)）")
    late.scheduler.fireNext()
    check(late.probe.lastVerdict == .offline, "新目标第 2 次超时才离线")
}

private func radioProbeStabilityStopRestartTests() {
    // 探测在途时 stop()：这次结果作废，可达性回落 false，之后不再有节拍
    let holder = RadioProbeHolder()
    let kit = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.refused, 1.001, during: { holder.get()?.stop() })])
    holder.set(kit.probe)
    kit.scheduler.fireNext()
    check(kit.probe.isReachable, "停止前在线")
    kit.scheduler.fireNext()                                  // 这一拍探测期间 stop()
    kit.probe.waitUntilQueuedWorkCompletes()
    check(!kit.probe.isReachable, "stop() 后可达性回落 false")
    check(kit.recorder.resultValues == [true, false], "在途的有应答没有再写 true（got \(kit.recorder.resultValues)）")
    check(kit.recorder.verdictList.last == .stopped, "最后判定是 stopped（got \(String(describing: kit.recorder.verdictList.last))）")
    check(!kit.scheduler.hasPending && kit.scheduler.cancellations >= 1, "stop() 取消了节拍，不再排新的")
    check(kit.probe.probeAttempts == 2, "在途那次已计入探测次数（got \(kit.probe.probeAttempts)）")
    check(!kit.scheduler.fireNext(), "没有可触发的节拍")

    // 空闲时 stop()：同样回落并回调
    let idle = makeStabilityProbe(steps: [Step(.refused, 1.001)])
    idle.scheduler.fireNext()
    idle.probe.stop()
    idle.probe.waitUntilQueuedWorkCompletes()
    check(!idle.probe.isReachable && idle.recorder.resultValues == [true, false], "空闲 stop() 也回落 false 并回调（got \(idle.recorder.resultValues)）")
    check(!idle.scheduler.hasPending, "空闲 stop() 后没有节拍")

    // 重启清状态：连续超时计数从零开始
    let restarted = makeStabilityProbe(steps: (0..<6).map { _ in Step(.timedOut, 2.5) })
    restarted.scheduler.fireNext(); restarted.scheduler.fireNext()
    check(restarted.probe.lastVerdict == .offline, "先跑到离线")
    restarted.probe.stop()
    restarted.probe.waitUntilQueuedWorkCompletes()
    check(restarted.recorder.verdictList.last == .stopped, "停止判定已回调")
    restarted.probe.start()
    restarted.probe.waitUntilQueuedWorkCompletes()
    check(restarted.scheduler.hasPending && approx(restarted.scheduler.nextTickIn ?? -1, 0), "重启后立即探第一拍")
    restarted.scheduler.fireNext()
    check(restarted.probe.lastVerdict == .timeoutUnconfirmed(strikes: 1), "重启后单次超时不直接离线（got \(restarted.probe.lastVerdict)）")
    check(approx(restarted.scheduler.nextTickIn ?? -1, 0), "未确认超时后立刻补测")

    // 在线态下重启：旧在线态先作废，再按第一拍结果来
    let online = makeStabilityProbe(steps: [Step(.refused, 1.001), Step(.refused, 1.001)])
    online.scheduler.fireNext()
    online.probe.start()
    online.probe.waitUntilQueuedWorkCompletes()
    check(!online.probe.isReachable && online.recorder.resultValues == [true, false], "重启即清掉旧的在线态（got \(online.recorder.resultValues)）")
    online.scheduler.fireNext()
    check(online.probe.isReachable && online.recorder.resultValues == [true, false, true], "重启后第一拍有应答再回在线")
}

// MARK: 9 Radio 状态只来自探测结果，不读机器人通信状态（源码守卫）

private func radioProbeStabilityIgnoresRobotCommTests() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    guard let source = try? String(contentsOf: root.appendingPathComponent("Sources/DSCore/RadioProbe.swift"), encoding: .utf8) else {
        check(false, "RadioProbe.swift is readable")
        return
    }
    let code = source
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { line -> String in
            let s = String(line)
            return s.range(of: "//").map { String(s[..<$0.lowerBound]) } ?? s
        }
        .joined(separator: "\n")
    for forbidden in ["commConnected", "isConnected", "robotStatus", "DSModel", "lastPacketTime", "watchdog"] {
        check(!code.contains(forbidden), "RadioProbe.swift 只凭探测结果判可达，不得引用机器人通信状态 `\(forbidden)`")
    }
    check(!code.contains("sysctl("), "RadioProbe.swift 不得改系统级网络配置")
}

// MARK: 10 单 socket 关闭 TCP ECN 发起（Darwin），以及共享 connect 的钩子只对 Radio 生效

private func radioProbeStabilityECNInitiationTests() {
    let fd = SocketCompat.tcpSocket()
    guard fd >= 0 else {
        check(false, "临时 TCP 套接字创建失败")
        return
    }
    defer { SocketCompat.closeSocket(fd) }
    #if os(macOS)
    check(RadioProbe.disableECNInitiation(fd), "macOS：TCP_ENABLE_ECN 写 0 被内核接受")
    #else
    check(!RadioProbe.disableECNInitiation(fd), "非 macOS 平台不设置该选项（这些平台默认不发起 ECN）")
    #endif

    // socketPreparation 在 connect 之前拿到的是同一个 fd；不传时行为不变
    let live = loopbackListen(backlog: 4)
    defer { SocketCompat.closeSocket(live.fd) }
    var prepared: [Int32] = []
    let hooked = DSClient.boundedTCPConnect(to: "127.0.0.1", port: live.port, timeout: 1.0,
                                            socketPreparation: { prepared.append($0) })
    if case .connected(let connectedFD) = hooked {
        check(prepared == [connectedFD], "钩子在 connect 前收到同一个套接字（got \(prepared) vs \(connectedFD)）")
        SocketCompat.closeSocket(connectedFD)
    } else {
        check(false, "带钩子的回环连接应成功（got \(outcomeTag(hooked))）")
    }
    let plain = DSClient.boundedTCPConnect(to: "127.0.0.1", port: live.port, timeout: 1.0)
    if case .connected(let connectedFD) = plain {
        SocketCompat.closeSocket(connectedFD)
        check(true, "不传钩子照常连接")
    } else {
        check(false, "不传钩子的回环连接应成功（got \(outcomeTag(plain))）")
    }

    // 默认探测器整体走一遍：关闭端口 → refused（OM5P:80 形态），监听端口 → connected。
    // Windows 对被拒的连接请求会先重发 SYN，约 2s 后才报出（ADR-0005），截止要按平台给足。
    #if os(Windows)
    let directTimeout: TimeInterval = 3.0
    #else
    let directTimeout: TimeInterval = 1.0
    #endif
    let dead = loopbackListen(backlog: 4)
    SocketCompat.closeSocket(dead.fd)
    let deadOutcome = RadioProbe.tcpProber("127.0.0.1", dead.port, directTimeout)
    check(deadOutcome == .refused, "默认探测器对关闭端口给 refused（got \(deadOutcome)）")
    let liveOutcome = RadioProbe.tcpProber("127.0.0.1", live.port, directTimeout)
    check(liveOutcome == .connected, "默认探测器对监听端口给 connected（got \(liveOutcome)）")
}

// MARK: 11 重放 #545 的时间序列：优化前后的误报次数

private func replayIssue545(timeout: TimeInterval, strikes: Int) -> (falseTransitions: Int, offlineVerdicts: Int, falseSeconds: TimeInterval) {
    let scheduler = VirtualRadioProbeScheduler()
    let script = RadioReplayScript(issue545AcceptedRSTTimes)
    let lock = NSLock()
    var results: [(at: TimeInterval, value: Bool)] = []
    var offlineVerdicts = 0
    let probe = RadioProbe(configuration: stabilityConfiguration(timeout: timeout, strikes: strikes), scheduler: scheduler)
    probe.hostProvider = { radioA }
    probe.prober = { _, _, deadline in
        // 内核要过 accepted 秒才投递 ECONNREFUSED；截止时间更早的话只能看到超时
        let accepted = script.next()
        if accepted <= deadline {
            scheduler.advance(accepted)
            return .refused
        }
        scheduler.advance(deadline)
        return .timedOut
    }
    probe.onResult = { value in
        lock.lock(); defer { lock.unlock() }
        results.append((scheduler.now, value))
    }
    probe.onVerdict = { verdict in
        lock.lock(); defer { lock.unlock() }
        if verdict == .offline { offlineVerdicts += 1 }
    }
    probe.start()
    probe.waitUntilQueuedWorkCompletes()
    while probe.probeAttempts < issue545AcceptedRSTTimes.count, scheduler.fireNext() {}

    lock.lock(); defer { lock.unlock() }
    // 初始离线态到第一次 true 是启动等待，不算误报；只数之后每次 true → false
    var transitions = 0
    var falseSeconds: TimeInterval = 0
    var online = false
    var falseSince: TimeInterval?
    for item in results {
        if item.value {
            if let since = falseSince {
                falseSeconds += item.at - since
                falseSince = nil
            }
            online = true
        } else if online {
            transitions += 1
            falseSince = item.at
        }
    }
    if let since = falseSince { falseSeconds += scheduler.now - since }
    return (transitions, offlineVerdicts, falseSeconds)
}

/// 依次给出每组探测「内核最终接受 RST」的时刻（相对该组首个 SYN）
private final class RadioReplayScript {
    private let lock = NSLock()
    private var remaining: [TimeInterval]

    init(_ times: [TimeInterval]) { remaining = times }

    func next() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return remaining.isEmpty ? 1.001 : remaining.removeFirst()
    }
}

private func radioProbeStabilityReplayTests() {
    check(issue545AcceptedRSTTimes.count == 381, "重放样本 381 组（got \(issue545AcceptedRSTTimes.count)）")
    let overOld = issue545AcceptedRSTTimes.filter { $0 > 2.0 }.count
    check(overOld == 17, "其中 17 组越过旧的 2.0s 截止（got \(overOld)）")
    check(issue545AcceptedRSTTimes.allSatisfy { $0 <= 2.5 }, "没有一组越过 2.5s（最大 \(issue545AcceptedRSTTimes.max() ?? 0)）")

    let legacy = replayIssue545(timeout: 2.0, strikes: 1)
    print("    [radioProbeStabilityReplay] 优化前（timeout 2.0s、单次超时即离线）：误报 \(legacy.falseTransitions) 次，累计 \(String(format: "%.2f", legacy.falseSeconds))s")
    check(legacy.falseTransitions == 17, "优化前每次单包丢失都是一次误报（got \(legacy.falseTransitions)）")
    check(legacy.offlineVerdicts == 17, "优化前 17 次都判了离线（got \(legacy.offlineVerdicts)）")
    check(legacy.falseSeconds > 16.5 && legacy.falseSeconds < 17.5, "每次误报约 1s（累计 \(legacy.falseSeconds)）")

    let current = replayIssue545(timeout: 2.5, strikes: 2)
    print("    [radioProbeStabilityReplay] 优化后（timeout 2.5s、连续 2 次超时才离线）：误报 \(current.falseTransitions) 次，累计 \(String(format: "%.2f", current.falseSeconds))s")
    check(current.falseTransitions == 0, "优化后整段没有一次误报（got \(current.falseTransitions)）")
    check(current.offlineVerdicts == 0, "优化后没有任何离线判定（got \(current.offlineVerdicts)）")
    check(current.falseSeconds == 0, "优化后 false 累计 0s")
}

// MARK: 12 生产节拍器 + 真实套接字：同一目标从可达变成静默黑洞（隔离回环）

// Winsock 的 accept 积压一满就回 RST 而不是丢弃 SYN，同一个回环目标造不出「静默」；
// Windows 上状态机由前面的虚拟时间用例覆盖。
#if !os(Windows)
private func radioProbeStabilityLoopbackTests() {
    // 缩小时间参数走真实的 GCD 定时器与 TCP 栈（回环上没有 ECN 回退）。积压只留 1 条：第一次探测
    // connected 之后那条连接一直占着队列，之后的 SYN 被内核丢弃——目标地址不变，链路变成黑洞。
    #if os(Linux)
    let live = loopbackListen(backlog: 0)
    #else
    let live = loopbackListen(backlog: 1)
    #endif
    defer { SocketCompat.closeSocket(live.fd) }
    let box = RadioTargetTestBox((host: "127.0.0.1", port: live.port))
    let probe = RadioProbe(configuration: RadioProbe.Configuration(interval: 0.2, timeout: 0.4, port: 80,
                                                                   offlineTimeoutStrikes: 2))
    probe.hostProvider = { box.get() }
    let lock = NSLock()
    var results: [Bool] = []
    probe.onResult = { value in
        lock.lock(); defer { lock.unlock() }
        results.append(value)
    }
    probe.start()
    defer {
        probe.stop()
        probe.waitUntilQueuedWorkCompletes()
    }

    check(waitUntil(5.0) { probe.isReachable }, "生产节拍器：第一次连接被接受 → 在线")

    // 目标不变、链路静默：要等两次超时才确认离线
    let wentDark = Date()
    check(waitUntil(8.0) { !probe.isReachable }, "同一目标变成静默黑洞 → 确认离线")
    let dark = Date().timeIntervalSince(wentDark)
    check(dark >= 2 * 0.4 - 0.05, "离线不早于两次超时（\(String(format: "%.3f", dark))s）")

    // 恢复：把占着队列的连接 accept 掉，下一次探测又能连上
    check(SocketCompat.setNonBlocking(live.fd), "监听口改非阻塞")
    var drained = 0
    for _ in 0..<4 {
        let connection = SocketCompat.acceptSocket(live.fd)
        guard connection >= 0 else { break }
        SocketCompat.closeSocket(connection)
        drained += 1
    }
    check(drained >= 1, "accept 出了占着队列的连接（\(drained)）")
    check(waitUntil(8.0) { probe.isReachable }, "黑洞解除 → 恢复在线")

    probe.stop()
    probe.waitUntilQueuedWorkCompletes()
    check(!probe.isReachable, "stop() 后回落 false")
    lock.lock(); let final = results; lock.unlock()
    check(final == [true, false, true, false], "回调序列 true → false → true → false（got \(final)）")
}
#endif

func runAllRadioProbeStabilityTests() {
    runTest("radioProbeStabilitySteadyOnline", radioProbeStabilitySteadyOnlineTests)
    runTest("radioProbeStabilitySingleTimeout", radioProbeStabilitySingleTimeoutTests)
    runTest("radioProbeStabilityConsecutiveTimeouts", radioProbeStabilityConsecutiveTimeoutTests)
    runTest("radioProbeStabilityExplicitFailure", radioProbeStabilityExplicitFailureTests)
    runTest("radioProbeStabilityBlackholeBound", radioProbeStabilityBlackholeBoundTests)
    runTest("radioProbeStabilityTargetLifecycle", radioProbeStabilityTargetLifecycleTests)
    runTest("radioProbeStabilityLateResult", radioProbeStabilityLateResultTests)
    runTest("radioProbeStabilityStopRestart", radioProbeStabilityStopRestartTests)
    runTest("radioProbeStabilityIgnoresRobotComm", radioProbeStabilityIgnoresRobotCommTests)
    runTest("radioProbeStabilityECNInitiation", radioProbeStabilityECNInitiationTests)
    runTest("radioProbeStabilityReplay", radioProbeStabilityReplayTests)
    #if !os(Windows)
    runTest("radioProbeStabilityLoopback", radioProbeStabilityLoopbackTests)
    #endif
}
