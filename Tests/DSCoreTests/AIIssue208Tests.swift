import Foundation
#if DEBUG
@testable import DSCore

func runAIIssue208Tests() {
    runTest("aiIssue208RunStepOwnership", aiIssue208RunStepOwnershipTests)
    runTest("aiIssue208RunStepSignalReturn", aiIssue208RunStepSignalReturnTests)
    runTest("aiIssue208RunStepCadence", aiIssue208RunStepCadenceTests)
    runTest("aiIssue208RunStepBudget", aiIssue208RunStepBudgetTests)
}

private func ai208Call(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:]) -> AIJSON {
    (try? client.call(method, params: params)) ?? [:]
}

private final class AI208Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    func raise() { lock.lock(); raised = true; lock.unlock() }
}

private func ai208Wait(_ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: 2)
    while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    return condition()
}

private func ai208ExpectInactiveRun(_ label: String, _ body: () throws -> Void) {
    do {
        try body()
        check(false, "\(label): a finished run cannot perform control")
    } catch let denial as AIDenial {
        check(denial.code == .abortedByStopRequest && denial.reason == "run_step_not_active",
              "\(label): the stale run is refused (got \(denial))")
    } catch {
        check(false, "\(label): unexpected error \(error)")
    }
}

private func aiIssue208RunStepOwnershipTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-208-owner") else {
        check(false, "the run-step ownership rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    let client = rig.client()
    defer { client.close() }
    _ = ai208Call(client, "sim.start")
    let plane = rig.host.plane

    // 竞态 A：abort 已经把试验收掉，随后才到的 arm 不得重新使能。
    do {
        let generation = try plane.reserveRunStep(session: "stale-arm")
        defer { plane.finishRunStep(session: "stale-arm", generation: generation, code: .timeoutAutoDisabled, reason: "session_ended") }
        plane.finishRunStep(session: "stale-arm", generation: generation, code: .timeoutAutoDisabled, reason: "session_ended")
        ai208ExpectInactiveRun("arm after abort") {
            _ = try plane.armForRunStep(session: "stale-arm", generation: generation, mode: .teleop, duration: 5)
        }
        check(!plane.isRobotEnabled, "arm after abort never enables the robot")
    } catch {
        check(false, "the arm-after-abort fixture runs (\(error))")
    }

    // 竞态 B：finish 已经归零，迟到的输入与 NT 写入不得再落到机器人。
    do {
        let generation = try plane.reserveRunStep(session: "stale-input")
        defer { plane.finishRunStep(session: "stale-input", generation: generation, code: .timeoutAutoDisabled, reason: "session_ended") }
        _ = try plane.armForRunStep(session: "stale-input", generation: generation, mode: .teleop, duration: 5)
        try plane.applyRunStepInput(AIControlInput(slot: 0, axes: [0.75]), session: "stale-input", generation: generation)
        check(plane.appliedAxis(slot: 0) == 0.75, "the active run can inject its input")
        plane.finishRunStep(session: "stale-input", generation: generation, code: .timeoutAutoDisabled, reason: "session_ended")
        ai208ExpectInactiveRun("input after finish") {
            try plane.applyRunStepInput(AIControlInput(slot: 0, axes: [0.75]), session: "stale-input", generation: generation)
        }
        ai208ExpectInactiveRun("NT write after finish") {
            _ = try plane.writeNT(["topic": "/Tuning/kP", "type": "double", "value": .double(9)],
                                  session: "stale-input", duringRunStep: true, generation: generation)
        }
        check(plane.appliedAxis(slot: 0) == nil, "late input cannot resurrect the cleared slot")
    } catch {
        check(false, "the stale-input fixture runs (\(error))")
    }

    // 租约已被别的会话收走时，自己的 finish 仍必须无条件清掉本试验的输入。
    do {
        let generation = try plane.reserveRunStep(session: "owner-cleanup")
        defer { plane.finishRunStep(session: "owner-cleanup", generation: generation, code: .abortedByStopRequest, reason: "disabled_by_stop_request") }
        _ = try plane.armForRunStep(session: "owner-cleanup", generation: generation, mode: .teleop, duration: 5)
        try plane.applyRunStepInput(AIControlInput(slot: 1, axes: [0.5]), session: "owner-cleanup", generation: generation)
        _ = try plane.handle("disable", session: "another-session")
        do {
            try plane.applyRunStepInput(AIControlInput(slot: 1, axes: [0.5]), session: "owner-cleanup", generation: generation)
            check(false, "a run cancelled by another session cannot inject more input")
        } catch let denial as AIDenial {
            check(denial.code == .abortedByStopRequest && denial.reason == "disabled_by_stop_request",
                  "input after the stop request carries the original stop reason (\(denial))")
        }
        let ending = plane.finishRunStep(session: "owner-cleanup", generation: generation, code: nil, reason: "duration_elapsed")
        check(ending?.code == .abortedByStopRequest && ending?.reason == "disabled_by_stop_request",
              "a normal finish cannot overwrite a stop that arrived first (\(String(describing: ending)))")
        check(plane.appliedAxis(slot: 1) == nil && !plane.isRobotEnabled,
              "finishRunStep clears its own input even when the lease is already gone")
    } catch {
        check(false, "the owner-cleanup fixture runs (\(error))")
    }

    // 同一会话也不行：旧代际不能控制或清掉后来占位的试验。
    do {
        let stale = try plane.reserveRunStep(session: "same-session")
        plane.finishRunStep(session: "same-session", generation: stale, code: .timeoutAutoDisabled, reason: "session_ended")
        let current = try plane.reserveRunStep(session: "same-session")
        defer { plane.finishRunStep(session: "same-session", generation: current, code: .timeoutAutoDisabled, reason: "session_ended") }
        check(stale != current, "each reservation receives a new generation")
        ai208ExpectInactiveRun("stale generation arm") {
            _ = try plane.armForRunStep(session: "same-session", generation: stale, mode: .teleop, duration: 5)
        }
        ai208ExpectInactiveRun("stale generation input") {
            try plane.applyRunStepInput(AIControlInput(slot: 2, axes: [0.5]), session: "same-session", generation: stale)
        }
        ai208ExpectInactiveRun("stale generation NT write") {
            _ = try plane.writeNT(["topic": "/Tuning/kP", "type": "double", "value": .double(7)],
                                  session: "same-session", duringRunStep: true, generation: stale)
        }
        plane.finishRunStep(session: "same-session", generation: stale, code: .timeoutAutoDisabled, reason: "session_ended")
        check(plane.statusJSON["control"]["runStepActive"].boolValue == true,
              "a stale finish cannot release the current generation")
    } catch {
        check(false, "the stale-generation fixture runs (\(error))")
    }
    // 一个会话的准备中试验结束，不得撤掉另一会话早已持有的租约或清空它的输入。
    do {
        _ = try plane.handle("enable", params: ["duration": .double(5)], session: "other-control")
        _ = try plane.handle("input.set", params: ["axes": [.double(0.5)]], session: "other-control")
        let generation = try plane.reserveRunStep(session: "ended-preparation")
        plane.sessionEnded("ended-preparation")
        check(ai208Wait {
            plane.runStepCancellation(session: "ended-preparation", generation: generation)?.reason == "session_ended"
        }, "sessionEnded records a cancellation for its registered preparation")
        plane.finishRunStep(session: "ended-preparation", generation: generation, code: .timeoutAutoDisabled, reason: "session_ended")
        check(plane.isRobotEnabled && plane.statusJSON["lease"] != .null && plane.appliedAxis(slot: 0) == 0.5,
              "an unrelated lease and its input survive another session's preparation ending")
        _ = try plane.handle("disable", session: "other-control")
    } catch {
        check(false, "the unrelated-lease fixture runs (\(error))")
    }
}


private func aiIssue208RunStepSignalReturnTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-208-signal-return") else {
        check(false, "the run-step signal-return rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    _ = ai208Call(rig.client(), "sim.start")
    let stop = AI208Flag()
    let out = AICLISink()
    let err = AICLISink()
    var context = AICLI.Context(
        arguments: ["run-step", "--duration", "0.1", "--settle-ms", "0", "--sample", "/Tuning/measurement"],
        environment: { rig.environment[$0] },
        stdout: { line in
            if line.contains("\"final\":true") { stop.raise() }
            out.append(line)
        },
        stderr: { err.append($0) }
    )
    context.stopRequested = { stop.isRaised }
    context.callerGone = { false }
    let code = AICLI.run(context)
    check(code == AIErrorCode.abortedByHuman.exitCode && err.all.contains { $0.contains("stopped_by_signal") },
          "a stop observed at the final frame is rechecked on the normal return path (code \(code))")
    check(ai208Wait { !rig.host.plane.isRobotEnabled && rig.host.plane.statusJSON["control"]["runStepActive"].boolValue == false },
          "the signalled final-frame run is disabled and its slot is released")
}


/// 受控时钟：读一次走一小步（当作这一拍的活儿），睡多久走多久；可以在第几次休眠上多走一段，当作线程被系统抢占。
/// 每次读只走 1µs：run() 定完下一拍会再读一次钟算还要睡多久，步子大了这次读就会把该睡的时间吃掉。
private final class AI208ControlledClock: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    private var sleeps = 0
    /// 第几次休眠上被抢占；0 表示不抢占
    private let stallOnSleep: Int
    private let stallNanos: UInt64

    init(stallOnSleep: Int, stallNanos: UInt64) {
        self.stallOnSleep = stallOnSleep
        self.stallNanos = stallNanos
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
        defer { lock.unlock() }
        nanos += UInt64(seconds * 1_000_000_000)
        sleeps += 1
        if sleeps == stallOnSleep { nanos += stallNanos }
    }
}

/// 用受控时钟在引擎上直接跑一次 run-step（不经过 IPC），返回最后一帧。
private func ai208ControlledRun(_ rig: AIPhase2Rig, _ clock: AI208ControlledClock, label: String) -> AIJSON {
    var request = AIRunStepRequest(duration: 0.3)
    request.settleTicks = 0
    request.topics = ["/Tuning/measurement"]
    let engine = AIRunStepEngine(plane: rig.host.plane, session: "issue-254-\(label)", request: request, clock: clock.clock)
    do {
        try engine.launch()
    } catch {
        check(false, "the controlled-clock run \(label) launches (\(error))")
        return [:]
    }
    defer { engine.abort() }
    var last: AIJSON = [:]
    let deadline = Date(timeIntervalSinceNow: 20)
    while Date() < deadline {
        // 收尾已经开始、最后一帧还没入队的那一小段里 nextFrame 也回 nil（宿主的转发循环遇到 nil 只是再看一眼对端），回 nil 不算结束
        guard let frame = engine.nextFrame(timeoutMs: 1_000) else {
            Thread.sleep(forTimeInterval: 0.001)
            continue
        }
        last = frame.result
        if frame.final { return last }
    }
    check(false, "the controlled-clock run \(label) delivers a final frame (\(last))")
    return last
}

/// 逐拍推演 run() 的节拍循环，返回每一拍的起始时刻（采样就在这一拍里）和第一次「due 已过期」的现场。
/// 干完活定下一拍：due 在未来就睡到 due，已经过期就不休眠、立刻走下一拍；一拍的活儿算 0.2ms。
/// stall 加在第 stallTick 拍：afterSample 为真是采样之后被系统抢占，否则是这一拍醒得迟。stallTick 为负表示不抢占。
private func ai208WalkCadence(ticks: Int, stallAt stallTick: Int, stall: UInt64, afterSample: Bool) -> (starts: [UInt64], overdue: String?) {
    let origin: UInt64 = 1_000_000_000
    var cadence = AIRunStepCadence(startNanos: origin)
    var finished: UInt64 = origin
    var starts: [UInt64] = []
    var overdue: String?
    for index in 0..<max(ticks, 0) {
        let due = cadence.nextDue(reset: index == 0, now: finished)
        if due <= finished, overdue == nil { overdue = "tick \(index): due \(due), now \(finished)" }
        var started = max(due, finished)
        if index == stallTick, !afterSample { started += stall }
        starts.append(started)
        finished = started + 200_000
        if index == stallTick, afterSample { finished += stall }
    }
    return (starts, overdue)
}

/// 相邻两拍里最短的间隔，以及它在第几拍之后。
private func ai208ShortestGap(_ starts: [UInt64]) -> (gap: UInt64, afterTick: Int)? {
    zip(starts, starts.dropFirst()).enumerated()
        .min { $0.element.1 - $0.element.0 < $1.element.1 - $1.element.0 }
        .map { ($0.element.1 - $0.element.0, $0.offset) }
}

private func ai208GapReport(_ starts: [UInt64]) -> String {
    guard let shortest = ai208ShortestGap(starts) else { return "no ticks" }
    let gaps = zip(starts, starts.dropFirst()).map { Double($1 - $0) / 1_000_000 }
    return "shortest \(Double(shortest.gap) / 1_000_000) ms after tick \(shortest.afterTick), gaps ms \(gaps)"
}

/// 一条采样时刻序列的间隔诊断：样本数、最小的间隔在哪两位之间、小于 5ms 的逐个列出、全部间隔。
private func ai208SpacingReport(_ times: [Double]) -> String {
    let deltas = zip(times, times.dropFirst()).map { $1 - $0 }
    let smallest = deltas.enumerated().min { $0.element < $1.element }
    let bursts = deltas.enumerated().filter { $0.element < 0.005 }
        .map { "t[\($0.offset)]→t[\($0.offset + 1)] \($0.element)s" }
    return "\(times.count) samples, t \(times.first ?? -1) … \(times.last ?? -1), smallest "
        + (smallest.map { "\($0.element)s between t[\($0.offset)] and t[\($0.offset + 1)]" } ?? "none")
        + ", sub-5ms [\(bursts.joined(separator: ", "))], gaps s \(deltas)"
}

private func aiIssue208RunStepCadenceTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-208-cadence") else {
        check(false, "the run-step cadence rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    let client = rig.client()
    defer { client.close() }
    _ = ai208Call(client, "sim.start")
    var final: AIJSON = [:]
    do {
        try client.stream("run.step", params: [
            "duration": .double(0.3), "settleTicks": .int(50), "topics": ["/Tuning/measurement"],
        ]) { result, isFinal in if isFinal { final = result } }
    } catch {
        check(false, "the cadence run completes (\(error))")
        return
    }
    let times = final["series"]["t"].arrayValue?.compactMap { $0.doubleValue } ?? []
    let deltas = zip(times, times.dropFirst()).map { $1 - $0 }
    check(final["status"].stringValue == "completed" && times.count >= 10,
          "the cadence fixture collects at least ten running samples (\(times.count))")
    // 失败时把整条间隔序列打全：最小的间隔落在哪两位样本之间、小于 5ms 的都有哪些。只看前 12 个会漏掉出问题的那一处（#254）
    check(!deltas.isEmpty && deltas.allSatisfy { $0 >= 0.005 } && deltas.contains { $0 >= 0.015 },
          "wall-clock samples exclude sub-5ms catch-up bursts without demanding a jitter-free VM (\(ai208SpacingReport(times)))")

    // #254 在真实引擎上的确定性复现。墙钟等不来一次抢占，改用受控时钟：不抢占时是整齐的 20ms；
    // 第 10 次休眠上被按住 45ms（超过两拍）——settle 为 0 时前三次休眠属于预置、等待与使能那一拍，所以落在第 7 个运行拍之后。
    // 修前醒来后接下来两拍的 due 都已过期，run() 不休眠连发，两个样本只隔一拍的执行时间。
    let calm = ai208ControlledRun(rig, AI208ControlledClock(stallOnSleep: 0, stallNanos: 0), label: "calm")
    let stalled = ai208ControlledRun(rig, AI208ControlledClock(stallOnSleep: 10, stallNanos: 45_000_000), label: "stalled")
    let calmTimes = calm["series"]["t"].arrayValue?.compactMap { $0.doubleValue } ?? []
    let stalledTimes = stalled["series"]["t"].arrayValue?.compactMap { $0.doubleValue } ?? []
    let stalledDeltas = zip(stalledTimes, stalledTimes.dropFirst()).map { $1 - $0 }
    check(calm["status"].stringValue == "completed" && calmTimes.count >= 10
          && zip(calmTimes, calmTimes.dropFirst()).allSatisfy { abs($1 - $0 - 0.02) < 0.0001 },
          "the controlled clock paces an unstalled run at 20 ms (\(ai208SpacingReport(calmTimes)))")
    check(stalled["status"].stringValue == "completed" && stalledTimes.count >= 10,
          "a stalled run still runs to its duration (\(stalled["status"]), \(ai208SpacingReport(stalledTimes)))")
    check(stalledDeltas.allSatisfy { $0 >= 0.0099 },
          "a 45 ms stall in the middle of a run never yields back-to-back samples (\(ai208SpacingReport(stalledTimes)))")
    check(calmTimes.count >= 10 && stalledTimes.count == calmTimes.count && stalled["ticks"].intValue == calm["ticks"].intValue,
          "a stall does not change how many ticks and samples a run collects (\(stalledTimes.count) vs \(calmTimes.count) samples, "
              + "\(stalled["ticks"].intValue ?? -1) vs \(calm["ticks"].intValue ?? -1) ticks)")
    let stalls = stalledDeltas.enumerated().filter { $0.element >= 0.045 }
    check(stalls.count == 1 && (3...10).contains(stalls[0].offset) && stalledDeltas.suffix(2).allSatisfy { abs($0 - 0.02) < 0.0001 },
          "the stall lands mid-run and the cadence is back on its 20 ms grid before the end (\(ai208SpacingReport(stalledTimes)))")

    // 根因在节拍本身，再用纯推演钉死：不碰线程，不受负载影响
    let tick = UInt64(AIRunStep.tickSeconds * 1_000_000_000)
    let halfTick = tick / 2
    let origin: UInt64 = 1_000_000_000
    let steady = ai208WalkCadence(ticks: 26, stallAt: -1, stall: 0, afterSample: true)
    check(steady.starts == (1...26).map { origin + UInt64($0) * tick },
          "without jitter every tick starts on its grid point (\(ai208GapReport(steady.starts)))")
    // 抖动不到半个拍：下一拍照旧缩短间隔并回网格
    let mild = ai208WalkCadence(ticks: 10, stallAt: 6, stall: 6_000_000, afterSample: false)
    check(mild.starts[6] == origin + 7 * tick + 6_000_000 && mild.starts[7] == origin + 8 * tick,
          "jitter under half a tick still catches up onto the grid (\(ai208GapReport(mild.starts)))")
    // 运行中途被系统抢占，采样之后被按住 21ms 到 125ms
    for stall in [21, 25, 45, 65, 125].map({ UInt64($0) * 1_000_000 }) {
        let walk = ai208WalkCadence(ticks: 26, stallAt: 6, stall: stall, afterSample: true)
        check(walk.overdue == nil,
              "after a \(stall / 1_000_000) ms stall every later due is still in the future (\(walk.overdue ?? "none overdue"))")
        check(ai208ShortestGap(walk.starts).map { $0.gap >= halfTick } == true,
              "after a \(stall / 1_000_000) ms stall no two ticks start closer than half a tick (\(ai208GapReport(walk.starts)))")
        check(walk.starts.count == 26 && walk.starts.last == origin + 26 * tick,
              "after a \(stall / 1_000_000) ms stall the same ticks still run and the cadence ends on its grid "
                  + "(last \(Double(walk.starts.last.map { $0 - origin } ?? 0) / 1_000_000) ms, want \(Double(26 * tick) / 1_000_000) ms)")
    }
    // 只晚 15–20ms 的那一拍：due 还在未来，但下一拍的睡眠被压到 5ms 以内
    for lateness in [16, 19].map({ UInt64($0) * 1_000_000 }) {
        let walk = ai208WalkCadence(ticks: 12, stallAt: 6, stall: lateness, afterSample: false)
        check(ai208ShortestGap(walk.starts).map { $0.gap >= halfTick } == true,
              "a tick that wakes \(lateness / 1_000_000) ms late does not squeeze the next one (\(ai208GapReport(walk.starts)))")
    }

    var grid = AIRunStepCadence(startNanos: 0)
    for _ in 0..<52 { _ = grid.nextDue(reset: false, now: 0) }
    let runningStarted = UInt64(2_000_000_000)
    let first = grid.nextDue(reset: true, now: runningStarted)
    let second = grid.nextDue(reset: false, now: runningStarted)
    check(first == runningStarted + 20_000_000 && second == runningStarted + 40_000_000,
          "a delayed transition starts a fresh 20 ms grid instead of bursting against the preset grid (\(first), \(second))")
}

func aiIssue208MetricsChildRequested() -> Bool {
    guard ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_RUNSTEP_OVERFLOW"] == "1" else { return false }
    for last in [1e30, -1e30] {
        var series = AISampleSeries(topics: [AISimTopics.droppedFrames], sampleIntervalTicks: 1)
        series.append(time: 0, values: [.double(0)], batteryVolts: nil, robotEnabled: false, axis0: nil)
        series.append(time: 0.02, values: [.double(last)], batteryVolts: nil, robotEnabled: false, axis0: nil)
        let metrics = AIRunStepReport.metrics(for: series, response: nil, setpoint: nil)
        print(metrics["summary"]["vision"]["droppedFramesDelta"].intValue ?? 0)
    }
    return true
}

private func aiIssue208OverflowChecks() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var environment = ProcessInfo.processInfo.environment
    environment["MATCHSTICKS_DRIVER_STAION_TEST_RUNSTEP_OVERFLOW"] = "1"
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        check(false, "the dropped-frames overflow child starts (\(error))")
        return
    }
    let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .replacingOccurrences(of: "\r\n", with: "\n")
    process.waitUntilExit()
    check(process.terminationStatus == 0 && output.split(separator: "\n").map(String.init)
            == [String(Int64.max), String(Int64.min)],
          "droppedFramesDelta clamps both overflow directions instead of trapping (\(process.terminationStatus), \(output))")
}

private final class AI208MemoryStream: AILocalStream {
    private(set) var written = Data()
    var peerDescription: String { "memory" }
    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int { -1 }
    func write(_ data: Data, timeoutMs: Int) -> Bool { written.append(data); return true }
    func close() {}
}

private func aiIssue208RunStepBudgetTests() {
    aiIssue208OverflowChecks()
    var huge = AISampleSeries(topics: ["/Huge"], sampleIntervalTicks: 1)
    let hugeValue = AIJSON.string(String(repeating: "y", count: 600_000))
    for index in 0..<2 {
        huge.append(time: Double(index) * 0.02, values: [hugeValue], batteryVolts: nil, robotEnabled: false, axis0: nil)
    }
    let request = AIRunStepRequest(duration: 1)
    let outcome = AIRunStepReport.Outcome(request: request, series: huge, applied: [], stepWritten: false,
                                         ticks: 2, elapsed: 0.02, failure: nil)
    let bounded = AIRunStepReport.build(outcome)
    let boundedBytes = AIJSON.encodeToString(AIIPC.response(id: .int(1), result: bounded, final: true)).utf8.count
    check(boundedBytes < AIIPC.defaultMaximumLineBytes && bounded["seriesOmitted"].boolValue == true
          && bounded["reason"].stringValue == "series_budget_exceeded" && bounded["code"].stringValue == "EXCEEDED_LIMIT",
          "report building itself also enforces the encoded-byte hard budget (\(boundedBytes))")
    let stream = AI208MemoryStream()
    let framer = AILineFramer(stream: stream)
    let terminal = AIIPC.response(id: .int(1), result: bounded, final: true)
    check(framer.writeLine(Data(AIJSON.encodeToString(terminal).utf8), timeoutMs: 100) && !stream.written.isEmpty,
          "the bounded terminal frame is actually written by AILineFramer, not silently dropped")
}

#endif
