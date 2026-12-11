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
        try plane.applyRunStepInput(AIControlInput(slot: 1, axes: [0.5]), session: "owner-cleanup", generation: generation)
        plane.finishRunStep(session: "owner-cleanup", generation: generation, code: .abortedByStopRequest,
                            reason: "disabled_by_stop_request")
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
    check(!deltas.isEmpty && deltas.allSatisfy { $0 >= 0.005 } && deltas.contains { $0 >= 0.015 },
          "wall-clock samples exclude sub-5ms catch-up bursts without demanding a jitter-free VM (\(deltas.prefix(12)))")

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
