import AppKit
import SwiftUI
import DSCore

// MARK: Practice 进度真实时间推进（2026-11-23）
//
// 覆盖：主 runloop 停顿后按真实 elapsed 追赶到正确阶段（定时器只负责唤醒，不假定准时）；
// 显示用剩余时间与进度条共用同一时钟外推；时钟可注入，确定性问题不靠睡眠证明。

@MainActor
func practiceProgressTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let suiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.uitests.practice-progress")
    let suite = UserDefaults(suiteName: suiteName)!
    defer { TestSettingsSuite.delete(suiteName) }

    // ===== A. 主线程停顿跨越阶段边界：恢复后进入正确阶段 =====
    // 定时器是挂在 .common 模式的单次 Timer（间隔 0.1s，每次 tick 后重排）。主线程停顿 5.2s 跨过 5s
    // 开始等待后，已到期定时器只负责唤醒一次；若状态机按固定步进而非真实 elapsed 推进，会停在开始等待。
    // 等待策略：在有界超时内循环跑 runloop，直到定时器实际触发并离开开始等待（替代固定 20ms 单趟窗口，
    // 防止主线程被抢占 / 定时器未对齐时误判），剩余时间按该次 tick 的真实单调时钟读数精确核对（#448）。
    let stalled = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    stalled.practiceStartDelay = 5   // 开始等待 5s，跨过它的主线程停顿为 5.2s；Auto 时长取模型 practiceAutoTime
    stalled.practiceCountdownSpeech = CountdownSpeechSpy()
    stalled.commState = .connected(host: "127.0.0.1")
    var aClockReads: [TimeInterval] = []
    stalled.practiceClock = {
        let now = ProcessInfo.processInfo.systemUptime
        aClockReads.append(now)
        return now
    }
    stalled.startPractice()
    let aStartClock = aClockReads.first ?? 0
    check(stalled.practicePhase == .delayBeforeAuto, "练习从开始等待进入（开始等待 5s）")
    check(stalled.practiceTimerScheduledForTest, "练习定时器已挂到主 RunLoop")
    let aReadsBeforeSleep = aClockReads.count
    Thread.sleep(forTimeInterval: 5.2)   // 主线程真实阻塞 5.2s，跨过 5s 开始等待（模拟拖窗口/菜单等同步工作）
    let aWaitDeadline = ProcessInfo.processInfo.systemUptime + 3.0
    while stalled.practicePhase == .delayBeforeAuto, ProcessInfo.processInfo.systemUptime < aWaitDeadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    let aTimerFiredAfterStall = aClockReads.count > aReadsBeforeSleep
    // 停顿结束后首个时钟读数即本次恢复 tick 在 practiceTick() 入口读到的 now（停顿期间主线程未跑代码）
    let aTickClock = aTimerFiredAfterStall ? aClockReads[aReadsBeforeSleep] : aStartClock
    let aElapsedAtResume = max(0, aTickClock - aStartClock)
    let aExpectedRemaining = max(0, stalled.practiceAutoTime - max(0, aElapsedAtResume - stalled.practiceStartDelay))
    check(aTimerFiredAfterStall && stalled.practicePhase == .autonomous,
          "主线程停顿 5.2s 跨过 5s 开始等待后，有界等待定时器实际触发恢复并按真实时间进入自动阶段（实际 \(stalled.practicePhase.rawValue)，停顿后定时器已触发 \(aTimerFiredAfterStall)）")
    check(aElapsedAtResume >= 5.19 && aElapsedAtResume < stalled.practiceStartDelay + stalled.practiceAutoTime &&
          abs(stalled.practiceRemaining - aExpectedRemaining) < 0.05,
          "恢复后的剩余时间按真实经过时间扣减（开始等待 5s、Auto \(stalled.practiceAutoTime)s，tick 距开始 \(String(format: "%.3f", aElapsedAtResume))s 应剩 \(String(format: "%.3f", aExpectedRemaining))，实际 \(stalled.practiceRemaining)）")
    stalled.aStop()
    check(!stalled.practiceActive && !stalled.enabled, "A-Stop 结束练习且不使能")

    // ===== B. 注入时钟：显示外推、真实 elapsed 追赶、A-Stop =====
    let model = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    var now: TimeInterval = 1_000
    model.practiceClock = { now }
    model.practiceSeasonYear = 2025   // 旧赛季：等待 2 → Auto 15 → 过渡 3 → Teleop 135
    model.practiceStartDelay = 5
    model.practiceAutoTime = 15
    model.practiceDelayTime = 3
    model.practiceTeleopTime = 135
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.commState = .connected(host: "127.0.0.1")
    model.startPractice()
    check(model.practicePhase == .delayBeforeAuto && model.practiceRemaining == 5, "开始练习：进入开始等待，剩余 5")
    let start = model.practiceDisplay(at: now)
    check(start.remaining == 5 && start.progress == 0, "开始瞬间显示剩余 5.0、进度 0")
    now += 0.75
    let midway = model.practiceDisplay(at: now)
    check(abs(midway.remaining - 4.25) < 1e-9,
          "两次 tick 之间显示按同一时钟外推：0.75s 后剩 4.25（实际 \(midway.remaining)）")
    check(abs(midway.progress - 0.15) < 1e-9, "进度与剩余同源：1 − 4.25/5 = 0.15（实际 \(midway.progress)）")
    check(model.practiceRemaining == 5 && model.practicePhase == .delayBeforeAuto, "显示外推不推进状态机")
    model.pollAndPublishSnapshot()
    check(abs((model.latestPublishedMatchTime ?? -1) - 4.25) < 1e-4,
          "控制快照 matchTime 与界面剩余同源（实际 \(model.latestPublishedMatchTime.map { "\($0)" } ?? "nil")）")
    now = 1_005.5
    let atDeadline = model.practiceDisplay(at: now)
    check(atDeadline.remaining == 0 && atDeadline.progress == 1, "截止后、下一次 tick 前显示夹在 0 / 100%，不出现负数")
    model.practiceTick()
    check(model.practicePhase == .autonomous, "tick 按真实 elapsed 2.5s 进入自动阶段")
    check(abs(model.practiceRemaining - 14.5) < 1e-9,
          "跨阶段余量带入：Auto 剩余 14.5 而非满 15（实际 \(model.practiceRemaining)）")
    check(abs(model.practiceDisplay(at: now).progress - 0.5 / 15) < 1e-9,
          "进入新阶段时进度从余量对应位置开始（0.5/15），实际 \(model.practiceDisplay(at: now).progress)")
    now += 0.25
    check(abs(model.livePracticeDisplay.remaining - 14.25) < 1e-9, "livePracticeDisplay 读取注入时钟")
    // 再停顿 20s（自上次 tick 共 20.25s）：Auto 剩 14.5 → 过渡 3 → Teleop 已进行 2.75s
    now += 20
    model.practiceTick()
    check(model.practicePhase == .teleoperated && abs(model.practiceRemaining - 132.25) < 1e-9,
          "停顿跨过 Auto 与过渡后追到 Teleop 并带入余量（实际 \(model.practicePhase.rawValue) \(model.practiceRemaining)）")
    check(model.mode == .teleoperated, "模式随追赶后的阶段切换")
    // 时钟回退（防御：systemUptime 本身单调）：不推进，基点保持最后有效读数（1022.75），
    // 下一次 tick 从该读数起算，不把回退的 5s 算进比赛。
    now -= 5
    model.practiceTick()
    check(model.practicePhase == .teleoperated && abs(model.practiceRemaining - 132.25) < 1e-9, "时钟倒退不推进状态机")
    now += 5.5
    model.practiceTick()
    check(abs(model.practiceRemaining - 131.75) < 1e-9,
          "回退后下一次 tick 从最后有效读数起算：只扣 0.5s，不多扣回退的 5s（实际 \(model.practiceRemaining)）")
    // A-Stop：显示归零、不再活动、不使能
    model.aStop()
    let stopped = model.livePracticeDisplay
    check(!model.practiceActive && model.practicePhase == .finished && stopped.remaining == 0 && stopped.progress == 0,
          "A-Stop 后显示归零且不再活动")
    check(!model.enabled, "A-Stop 不使能")
    model.pollAndPublishSnapshot()
    check(model.latestPublishedMatchTime == nil, "结束后控制快照不再携带 matchTime")
    now += 100
    model.practiceTick()
    check(model.practicePhase == .finished && model.practiceRemaining == 0, "结束后 tick 空转")

    // ===== C. 时钟加固：非有限读数不推进、不污染基点；之后仍能推进而非冻结 =====
    let hardened = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    var clock: TimeInterval = 2_000
    hardened.practiceClock = { clock }
    hardened.practiceSeasonYear = 2025
    hardened.practiceStartDelay = 0
    hardened.practiceAutoTime = 15
    hardened.practiceDelayTime = 3
    hardened.practiceTeleopTime = 135
    hardened.practiceCountdownSpeech = CountdownSpeechSpy()
    hardened.commState = .connected(host: "127.0.0.1")
    hardened.startPractice()
    check(hardened.practicePhase == .autonomous && hardened.practiceRemaining == 15, "0 秒开始等待直接进入 Auto")
    for bad in [Double.nan, .infinity, -.infinity] {
        clock = bad
        hardened.practiceTick()
        check(hardened.practicePhase == .autonomous && hardened.practiceRemaining == 15,
              "非有限时钟读数 \(bad) 不推进状态机（实际 \(hardened.practicePhase.rawValue) \(hardened.practiceRemaining)）")
        check(hardened.livePracticeDisplay.remaining == 15,
              "非有限读数下显示保持上次 tick 的剩余（读数 \(bad)，实际 \(hardened.livePracticeDisplay.remaining)）")
    }
    clock = 2_000.5
    hardened.practiceTick()
    check(hardened.practicePhase == .autonomous && abs(hardened.practiceRemaining - 14.5) < 1e-9,
          "非有限读数之后仍以最后有效读数为基点推进，不冻结、不跳变（实际 \(hardened.practiceRemaining)）")
    hardened.aStop()

    // 开始时读到非有限值：首个有效读数只建立基点，不把开机以来的 uptime 当成经过时间
    let badStart = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    var startClock: TimeInterval = .nan
    badStart.practiceClock = { startClock }
    badStart.practiceStartDelay = 0
    badStart.practiceCountdownSpeech = CountdownSpeechSpy()
    badStart.commState = .connected(host: "127.0.0.1")
    badStart.startPractice()
    startClock = 2_000
    badStart.practiceTick()
    check(badStart.practicePhase == .autonomous && badStart.practiceRemaining == 15,
          "开始时非有限读数：首个有效 tick 只建立基点（实际 \(badStart.practiceRemaining)）")
    startClock = 2_000.5
    badStart.practiceTick()
    check(abs(badStart.practiceRemaining - 14.5) < 1e-9, "基点建立后正常推进")
    badStart.aStop()

    // ===== C2. #709：Practice 时长 isFinite 与上限校验、单调时钟 timeoutTick、Dashboard 未安装检错、MRC→NI 停 NT4 =====
    let validated = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    for badValue in ["inf", "-inf", "nan", "Infinity", "3601", "1e9"] {
        check(validated.applyWebSetting(key: "practiceAutoTime", value: badValue) != nil,
              "#709 WebUI 拒绝非法 practiceAutoTime=\(badValue)")
        check(validated.applyWebSetting(key: "practiceTeleopTime", value: badValue) != nil,
              "#709 WebUI 拒绝非法 practiceTeleopTime=\(badValue)")
        check(validated.applyWebSetting(key: "practiceDelayTime", value: badValue) != nil,
              "#709 WebUI 拒绝非法 practiceDelayTime=\(badValue)")
    }
    check(validated.practiceAutoTime == 15 && validated.practiceTeleopTime == 135 && validated.practiceDelayTime == 2,
          "#709 拒绝非法值后 Practice 时长保持原值")
    check(validated.applyWebSetting(key: "practiceAutoTime", value: "3600") == nil
          && validated.practiceAutoTime == 3600,
          "#709 Practice 时长上限边界 3600 秒允许通过")

    let dirtySuiteName = TestSettingsSuite.register("org.ghfrc.driverstation.test.uitests.practice-bounds-709")
    let dirtySuite = UserDefaults(suiteName: dirtySuiteName)!
    defer { TestSettingsSuite.delete(dirtySuiteName) }
    dirtySuite.set(Double.infinity, forKey: "matchsticks.practiceAutoTime")
    dirtySuite.set(Double.nan, forKey: "matchsticks.practiceTeleopTime")
    dirtySuite.set(99_999.0, forKey: "matchsticks.practiceDelayTime")
    dirtySuite.set(Double.infinity, forKey: "matchsticks.practiceStartDelay")
    dirtySuite.set(Double.nan, forKey: "matchsticks.practiceTransitionShiftTime")
    dirtySuite.set(99_999.0, forKey: "matchsticks.practiceAllianceShiftTime")
    dirtySuite.set(Double.infinity, forKey: "matchsticks.practiceEndgameTime")
    let restoredBounds = DSModel(settingsDefaults: dirtySuite, persistenceEnabled: true, globalStopTap: TestStopTap())
    restoredBounds.loadPersistedSettings()
    check(restoredBounds.practiceAutoTime == 15
          && restoredBounds.practiceTeleopTime == 135
          && restoredBounds.practiceDelayTime == 2
          && restoredBounds.practiceStartDelay == PracticeCountdownPlan.minimumStartDelay
          && restoredBounds.practiceTransitionShiftTime == 10
          && restoredBounds.practiceAllianceShiftTime == 25
          && restoredBounds.practiceEndgameTime == 30,
          "#709 持久化读取忽略 NaN / ∞ / 超上限 Practice 时长")

    // Monotonic clock-driven timeoutTick
    let timeoutModel = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    var timeoutNow: TimeInterval = 5_000
    timeoutModel.practiceClock = { timeoutNow }
    timeoutModel.soundsEnabled = false
    timeoutModel.practiceSeasonYear = 2022
    timeoutModel.timeoutDuration = 480
    timeoutModel.startTimeout()
    check(timeoutModel.timeoutActive && abs(timeoutModel.timeoutRemaining - 480) < 1e-6,
          "#709 Timeout 启动时剩余 480s")
    timeoutNow += 60
    timeoutModel.timeoutTick()
    check(abs(timeoutModel.timeoutRemaining - 420) < 1e-6,
          "#709 timeoutTick 按单调时钟差推进 60s（实得 \(timeoutModel.timeoutRemaining)）")
    timeoutNow = .nan
    timeoutModel.timeoutTick()
    check(abs(timeoutModel.timeoutRemaining - 420) < 1e-6,
          "#709 timeoutTick 遇到非有限时钟读数不破坏剩余时间")
    timeoutNow = 5_421 // 累计 421s，剩余 59s（触发 1:00 warning）
    timeoutModel.timeoutTick()
    check(timeoutModel.timeoutActive && abs(timeoutModel.timeoutRemaining - 59) < 1e-6,
          "#709 timeoutTick 跨越警告线后仍按真实经过时间推进（实得 \(timeoutModel.timeoutRemaining)）")
    timeoutNow = 5_481 // 累计 481s，结束
    timeoutModel.timeoutTick()
    check(!timeoutModel.timeoutActive && timeoutModel.timeoutRemaining == 0,
          "#709 timeoutTick 到达终点后自动结束并清零")

    // DashboardLauncher detects missing application / non-zero exit
    var missingAppThrew = false
    do {
        try DashboardLauncher.openApplication(named: "__MatchSticksNonExistentDashboardApp709__")
    } catch {
        missingAppThrew = true
    }
    check(missingAppThrew, "#709 DashboardLauncher.openApplication 对不存在应用明确抛错")
    let dashModel = DSModel(settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap())
    dashModel.dashboardSelection = [.elastic]
    dashModel.dashboardLauncher = DashboardLauncher(open: { _ in
        try DashboardLauncher.openApplication(named: "__MatchSticksNonExistentDashboardApp709__")
    })
    let launchedDashboards = dashModel.launchSelectedDashboards()
    check(launchedDashboards.isEmpty && dashModel.dsEvents.contains { $0.text.contains("Elastic") },
          "#709 Dashboard 启动失败记录用户可见日志而非静默成功")

    // MRC -> NI switch stops NT4Server and clears tickHook
    let mrcSwitchServer = NT4Server(port: 0)
    let mrcSwitchModel = DSModel(
        settingsDefaults: suite, persistenceEnabled: false, globalStopTap: TestStopTap(),
        transportStartedForTest: true, nt4Server: mrcSwitchServer
    )
    mrcSwitchModel.protocolKind = .mrc
    let mrcStartDeadline = Date().addingTimeInterval(2.0)
    while !mrcSwitchModel.mrcNT4IsRunningForTest && Date() < mrcStartDeadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    check(mrcSwitchModel.mrcNT4IsRunningForTest && mrcSwitchModel.mrcTickHookInstalledForTest,
          "#709 切到 MRC 后启动 NT4Server 并安装控制钩子")
    mrcSwitchModel.protocolKind = .ni
    check(!mrcSwitchModel.mrcNT4IsRunningForTest && !mrcSwitchModel.mrcTickHookInstalledForTest,
          "#709 从 MRC 切回 NI 后立即停止 NT4Server 并移除控制钩子")
    mrcSwitchServer.stop()

    // PacketTimingTraceWriter normal write + flushAndClose
    let traceURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-trace-709-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: traceURL) }
    if let traceWriter = PacketTimingTraceWriter(path: traceURL.path) {
        traceWriter.record(DSClient.PacketTiming(
            seq: 7, tickStart: 1.0, beforeSend: 1.001, afterSend: 1.002, tickEnd: 1.003,
            snapshotWaitMs: 0.2, bindMs: 0.1, heartbeatAgeMs: 4.0
        ))
        traceWriter.flushAndClose()
        let content = (try? String(contentsOf: traceURL, encoding: .utf8)) ?? ""
        check(content.contains("\"seq\":7"), "#709 PacketTimingTraceWriter 通过 throwing write(contentsOf:) 正常写盘")
    } else {
        check(false, "#709 PacketTimingTraceWriter 初始化失败")
    }

// ===== D. 真实窗口：进度条必须跟着显示帧读取与 Practice 相同的单调时钟连续推进 =====
hostedPracticeFrameTests(check, settings: suite)
}

// MARK: - 托管窗口里的显示帧观测
//
// 观测方式（2026-12-17，#323）：直接记录进度条（原生 NSProgressIndicator）每次被 SwiftUI 写入的时刻和数值，
// 并排在同一个宿主里放一个探针 TimelineView(.animation) 记录显示帧的交付。原来的做法是让 8ms 定时器去读指示器的值
// 当「采样」：测试二进制是未优化构建，逐帧重绘把主线程占到九成，Timer 只能在帧间缝隙里被服务（实测 8ms 定时器
// 中位 33ms 才进一次），进度条真实更新了几十次却只数到个位数样本，健康的逐帧动画因此被判成 10Hz。
// 窗口全程离屏、不上屏（#324）：离屏窗口照样收到 TimelineView(.animation) 的显示帧，所以不占任何屏幕，也不激活应用。
// 阳性对照：同一进程里另放一根只跟 10Hz 定时器走的进度条，下面的逐帧判据必须把它判成「不是逐帧推进」。

private struct HostedPracticeFrameLog {
    /// 进度条每次被写入：写入值，以及写入那一刻模型的显示值（同一时钟域）。
    var barWrites: [(at: TimeInterval, progress: Double, model: Double)] = []
    /// 探针 TimelineView 每次收到显示帧。
    var frames: [TimeInterval] = []
    /// 对照进度条每次被写入。
    var controlWrites: [(at: TimeInterval, progress: Double)] = []
    /// 4ms 心跳定时器每次被服务：相邻间隔反映 Timer 在主线程上的实际可用性。只记录，不参与判定。
    var heartbeats: [TimeInterval] = []
    /// 观测窗口内主运行循环睡过的次数与总时长。只记录。
    var loopSleepCount = 0
    var loopIdleSeconds: TimeInterval = 0
    var loopSleptAt: TimeInterval = 0
}

/// 探针：和产品进度条同在一个宿主里的 TimelineView，每收到一帧记一次时刻。
private struct HostedFramePulse: View {
    let model: DSModel
    let onFrame: (TimeInterval) -> Void
    var body: some View {
        TimelineView(.animation(paused: !model.practiceActive)) { _ in
            onFrame(ProcessInfo.processInfo.systemUptime)
            return Color.clear.frame(width: 1, height: 1)
        }
    }
}

/// 阳性对照：数值只由 0.1s 定时器更新，等于「进度条只跟 Practice tick 走」的退化形态。
private final class HostedControlBox: ObservableObject {
    @Published var value = 0.0
}

private struct HostedControlBar: View {
    @ObservedObject var box: HostedControlBox
    var body: some View { ProgressView(value: box.value).frame(width: 300) }
}

/// 逐帧推进判据，进度条和对照进度条用同一套：推进次数（数值比上一次大 0.001 以上）、推进频率、相邻推进间隔。
private struct HostedAdvanceStats {
    let advances: Int
    let rate: Double
    let hasClosePair: Bool

    init(_ samples: [(at: TimeInterval, progress: Double)]) {
        var times: [TimeInterval] = []
        for (previous, current) in zip(samples, samples.dropFirst()) where current.progress > previous.progress + 0.001 {
            times.append(current.at)
        }
        advances = times.count
        let elapsed = (samples.last?.at ?? 0) - (samples.first?.at ?? 0)
        rate = elapsed > 0 ? Double(times.count) / elapsed : 0
        hasClosePair = zip(times, times.dropFirst()).contains { $1 - $0 < 0.09 }
    }

    /// 推进频率大于 12Hz，且存在相隔不到 90ms 的相邻两次推进。
    var isFrameDriven: Bool { rate > 12 && hasClosePair }
}

private func hostedMedian(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
}

private func hostedIntervalSummary(_ times: [TimeInterval]) -> String {
    let intervals = zip(times, times.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
    guard !intervals.isEmpty else { return "\(times.count) 次" }
    return String(format: "%d 次，间隔 ms 最小 %.1f 中位 %.1f 最大 %.1f",
                  times.count, intervals[0], hostedMedian(intervals), intervals[intervals.count - 1])
}

/// 调用线程（主线程）累计消耗的 CPU 时间（用户态 + 内核态）。
private func hostedMainThreadCPUSeconds() -> TimeInterval {
    var data = thread_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &data) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(mach_thread_self(), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return 0 }
    return Double(data.user_time.seconds) + Double(data.user_time.microseconds) / 1e6
        + Double(data.system_time.seconds) + Double(data.system_time.microseconds) / 1e6
}

@MainActor
private func hostedPracticeFrameTests(
    _ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
    settings: UserDefaults
) {
    NSApplication.shared.finishLaunching()
    let model = DSModel(settingsDefaults: settings, persistenceEnabled: false, globalStopTap: TestStopTap())
    model.practiceSeasonYear = 2025
    model.practiceStartDelay = 2
    model.soundsEnabled = false
    model.enableDisableSoundsEnabled = false
    model.practiceCountdownSpeech = CountdownSpeechSpy()
    model.commState = .connected(host: "127.0.0.1")

    var log = HostedPracticeFrameLog()
    let width = 1_200
    let height = 360
    let pulse = HostedFramePulse(model: model) { log.frames.append($0) }
    let host = NSHostingView(rootView: OperationView(model: model)
        .frame(width: CGFloat(width), height: CGFloat(height))
        .background(DSTheme.canvas)
        .overlay(alignment: .topLeading) { pulse.frame(width: 1, height: 1) })
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = host
    window.isReleasedWhenClosed = false

    let controlBox = HostedControlBox()
    let controlHost = NSHostingView(rootView: HostedControlBar(box: controlBox))
    controlHost.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
    let controlWindow = NSWindow(contentRect: controlHost.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    controlWindow.isReleasedWhenClosed = false
    controlWindow.contentView = controlHost

    var observations: [NSKeyValueObservation] = []
    var heartbeatTimer: Timer?
    var controlTimer: Timer?
    var loopObserver: CFRunLoopObserver?
    defer {
        observations.forEach { $0.invalidate() }
        heartbeatTimer?.invalidate()
        controlTimer?.invalidate()
        model.aStop()
        if let loopObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), loopObserver, .commonModes) }
        window.orderOut(nil)
        window.close()
        controlWindow.orderOut(nil)
        controlWindow.close()
    }

    func snapshot() -> NSBitmapImageRep? {
        NSApplication.shared.updateWindows()
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        host.cacheDisplay(in: host.bounds, to: bitmap)
        NSGraphicsContext.current = nil
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    window.layoutIfNeeded()
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    // 开赛前先确认真实渲染得出时长卡片那一行：后面的帧观测不靠截图，但视图必须真的画得出来。
    guard let initial = snapshot(), hostedPracticeGeometry(in: initial) != nil else {
        check(false, "hosted Practice view exposes its real duration-card and progress-bar geometry")
        return
    }
    // 对照进度条先布局好：它的原生指示器开赛前就该在视图树里。
    controlWindow.layoutIfNeeded()
    controlHost.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    let controlIndicators = descendants(controlHost).compactMap { $0 as? NSProgressIndicator }
    // 进度条的原生指示器要等 SwiftUI 提交第一帧后才出现在视图树里。等它出现（最多 1s）并记下等了多久；
    // 等不到就明确失败，不悄悄换一条采样路径。
    let startedAt = ProcessInfo.processInfo.systemUptime
    model.startPractice()
    var barIndicators: [NSProgressIndicator] = []
    repeat {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        barIndicators = descendants(host).compactMap { $0 as? NSProgressIndicator }
    } while barIndicators.isEmpty && ProcessInfo.processInfo.systemUptime - startedAt < 1
    let indicatorWaitMilliseconds = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
    guard barIndicators.count == 1, controlIndicators.count == 1 else {
        check(false, "hosted Practice view exposes exactly one native progress indicator each for the bar and the control "
              + "(found \(barIndicators.count) and \(controlIndicators.count); the bar's took "
              + "\(String(format: "%.0f", indicatorWaitMilliseconds))ms)")
        return
    }

    observations.append(barIndicators[0].observe(\.doubleValue, options: [.new]) { indicator, _ in
        MainActor.assumeIsolated {
            let now = ProcessInfo.processInfo.systemUptime
            log.barWrites.append((now, indicator.doubleValue, model.livePracticeDisplay.progress))
        }
    })
    observations.append(controlIndicators[0].observe(\.doubleValue, options: [.new]) { indicator, _ in
        MainActor.assumeIsolated {
            log.controlWrites.append((ProcessInfo.processInfo.systemUptime, indicator.doubleValue))
        }
    })
    let heartbeat = Timer(timeInterval: 0.004, repeats: true) { _ in
        MainActor.assumeIsolated { log.heartbeats.append(ProcessInfo.processInfo.systemUptime) }
    }
    RunLoop.main.add(heartbeat, forMode: .common)
    heartbeatTimer = heartbeat
    let controlStartedAt = ProcessInfo.processInfo.systemUptime
    let controlTick = Timer(timeInterval: 0.1, repeats: true) { _ in
        MainActor.assumeIsolated {
            controlBox.value = min(1, (ProcessInfo.processInfo.systemUptime - controlStartedAt) / model.practiceStartDelay)
        }
    }
    RunLoop.main.add(controlTick, forMode: .common)
    controlTimer = controlTick
    let stopTimer = Timer(timeInterval: 0.6, repeats: false) { _ in
        MainActor.assumeIsolated {
            NSApplication.shared.stop(nil)
            let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                           modifierFlags: [], timestamp: 0, windowNumber: 0,
                                           context: nil, subtype: 0, data1: 0, data2: 0)
            if let event { NSApplication.shared.postEvent(event, atStart: true) }
        }
    }
    RunLoop.main.add(stopTimer, forMode: .common)
    let observer = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault,
        CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, 0
    ) { _, activity in
        let now = ProcessInfo.processInfo.systemUptime
        if activity == .beforeWaiting {
            log.loopSleptAt = now
        } else if log.loopSleptAt > 0 {
            log.loopSleepCount += 1
            log.loopIdleSeconds += now - log.loopSleptAt
        }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    loopObserver = observer

    let samplingStart = ProcessInfo.processInfo.systemUptime
    let cpuBefore = hostedMainThreadCPUSeconds()
    NSApplication.shared.run()
    let stoppedAt = ProcessInfo.processInfo.systemUptime
    let cpuUsed = hostedMainThreadCPUSeconds() - cpuBefore
    stopTimer.invalidate()
    observations.forEach { $0.invalidate() }
    observations.removeAll()
    heartbeatTimer?.invalidate()
    heartbeatTimer = nil
    controlTimer?.invalidate()
    controlTimer = nil
    if let finalBitmap = snapshot() { saveHostedPracticeReview(finalBitmap, name: "practice-last") }

    let samples = log.barWrites.map { (at: $0.at, progress: $0.progress) }
    let bar = HostedAdvanceStats(samples)
    let control = HostedAdvanceStats(log.controlWrites.map { (at: $0.at, progress: $0.progress) })
    let frameCount = log.frames.count
    let barLags = log.barWrites.map { abs($0.progress - $0.model) * model.currentPracticePhaseDuration * 1000 }
    let wall = stoppedAt - samplingStart
    let description = samples.map { String(format: "%.3f@%.3fs", $0.progress, $0.at - samplingStart) }
        .joined(separator: ", ")

    // 每次运行都留下可核对的帧时间记录：进度条写入、显示帧交付、对照、Timer 可用性、主线程 CPU。
    print("[practice-frames] 进度条的原生指示器开赛后 \(String(format: "%.0f", indicatorWaitMilliseconds))ms 出现；"
          + "进度条写入 \(hostedIntervalSummary(log.barWrites.map(\.at)))，推进 \(bar.advances) 次 "
          + "\(String(format: "%.1f", bar.rate)) Hz；探针显示帧 \(hostedIntervalSummary(log.frames))；"
          + "对照进度条推进 \(control.advances) 次 \(String(format: "%.1f", control.rate)) Hz；"
          + "写入值与模型显示值之差 ms 中位 \(String(format: "%.2f", hostedMedian(barLags))) "
          + "最大 \(String(format: "%.2f", barLags.max() ?? 0))；4ms 心跳 \(hostedIntervalSummary(log.heartbeats))；"
          + "主线程 CPU \(String(format: "%.0f", wall > 0 ? cpuUsed / wall * 100 : 0))%，"
          + "主运行循环睡过 \(log.loopSleepCount) 次，合计 \(String(format: "%.0f", log.loopIdleSeconds * 1000)) ms")
    print("Hosted Practice progress samples: \(description)")

    guard let first = samples.first, let last = samples.last else {
        check(false, "hosted Practice view produces real frame samples")
        return
    }
    let regresses = zip(samples, samples.dropFirst()).contains { $1.progress + 0.02 < $0.progress }

    check(frameCount >= 8,
          "display frames reach the hosted Practice view while practice is running (actual \(frameCount) frames)")
    check(samples.count >= 8, "real TimelineView frames are sampled during the hosted Practice run")
    check(first.at - samplingStart < 0.3 && first.progress < 0.5,
          "hosted Practice's first sample is early and does not jump to full (actual \(first.progress) at \(first.at - samplingStart)s)")
    check(last.progress > first.progress,
          "hosted Practice visibly advances during real display-frame sampling (actual \(first.progress) → \(last.progress))")
    check(bar.isFrameDriven,
          "hosted Practice progress advances on display frames, not only the 10 Hz Practice tick (actual \(String(format: "%.1f", bar.rate)) Hz)")
    check(!regresses, "hosted Practice progress remains monotonic between display frames")
    check(abs(last.progress - model.livePracticeDisplay.progress) < 0.12,
          "hosted native indicator uses the model's real systemUptime clock domain (rendered \(last.progress), model \(model.livePracticeDisplay.progress))")
    // 逐帧的时间一致性：每一帧写入的值都该是「写入那一刻」模型的显示值；只跟 tick 取值的进度条会落后 0–100ms。
    check(hostedMedian(barLags) <= 1000 * 0.1 / 8,
          "each frame is rendered from the same clock reading as the model (median lag \(String(format: "%.2f", hostedMedian(barLags))) ms)")
    // 进度条跟着交付的显示帧走：推进次数不应明显少于同一宿主收到的帧数。
    check(Double(bar.advances) >= 0.5 * Double(frameCount),
          "hosted Practice progress keeps up with the delivered display frames (actual \(bar.advances) advances / \(frameCount) frames)")
    // 对照：同一套判据必须把只跟 10Hz tick 走的进度条判成「不是逐帧推进」，否则上面的逐帧断言没有牙口。
    check(!control.isFrameDriven,
          "the same frame criteria reject the tick-only control bar (actual \(String(format: "%.1f", control.rate)) Hz, \(control.advances) advances)")
}

private struct HostedPracticeGeometry {
    let columns: Range<Int>
    let contentWidth: Double
}

private func saveHostedPracticeReview(_ bitmap: NSBitmapImageRep, name: String) {
    guard let directory = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_RENDER_REVIEW"],
          let data = bitmap.representation(using: .png, properties: [:]) else { return }
    let root = URL(fileURLWithPath: directory, isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try? data.write(to: root.appendingPathComponent("\(name).png"))
}

private func hostedPracticeGeometry(in bitmap: NSBitmapImageRep) -> HostedPracticeGeometry? {
    for y in 0..<bitmap.pixelsHigh {
        var navyColumns: [Int] = []
        var blueColumns: [Int] = []
        var hasRed = false
        var hasYellow = false
        for x in (bitmap.pixelsWide / 2)..<bitmap.pixelsWide {
            if hostedPracticePixel(bitmap, x: x, y: y, hex: 0x131F25) { navyColumns.append(x) }
            if hostedPracticePixel(bitmap, x: x, y: y, hex: 0x007BC0) { blueColumns.append(x) }
            if hostedPracticePixel(bitmap, x: x, y: y, hex: 0xC81623) { hasRed = true }
            if hostedPracticePixel(bitmap, x: x, y: y, hex: 0xF2D14B) { hasYellow = true }
        }
        if navyColumns.count > 30, blueColumns.count > 30, !hasRed, !hasYellow,
           let left = navyColumns.min(), let right = blueColumns.max(), right - left > 200 {
            return HostedPracticeGeometry(columns: left..<(right + 1), contentWidth: Double(right - left + 1))
        }
    }
    return nil
}

private func hostedPracticePixel(_ bitmap: NSBitmapImageRep, x: Int, y: Int, hex: UInt32) -> Bool {
    guard let bytes = bitmap.bitmapData else { return false }
    let offset = y * bitmap.bytesPerRow + x * 4
    let red = Int((hex >> 16) & 0xFF)
    let green = Int((hex >> 8) & 0xFF)
    let blue = Int(hex & 0xFF)
    return abs(Int(bytes[offset]) - red) <= 6 &&
        abs(Int(bytes[offset + 1]) - green) <= 6 &&
        abs(Int(bytes[offset + 2]) - blue) <= 6
}
