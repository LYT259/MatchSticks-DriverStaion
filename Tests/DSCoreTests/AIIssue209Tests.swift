import Foundation
#if DEBUG
@testable import DSCore

func runAIIssue209Tests() {
    runTest("aiIssue209AuditFailClosed", aiIssue209AuditFailClosedTests)
    runTest("aiIssue209HalfOpenBreaker", aiIssue209HalfOpenBreakerTests)
    runTest("aiIssue209SimulatorConcurrency", aiIssue209SimulatorConcurrencyTests)
}

private func ai209Call(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:]) -> AIJSON {
    (try? client.call(method, params: params)) ?? [:]
}

private func ai209Denial(_ client: AIIPCClient, _ method: String, _ params: AIJSON = [:]) -> AIDenial? {
    do {
        _ = try client.call(method, params: params)
        return nil
    } catch AIIPCClient.Failure.host(let denial) {
        return denial
    } catch {
        return AIDenial(code: .internalError, reason: "\(error)")
    }
}

private func ai209Wait(timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    return condition()
}

private func aiIssue209AuditFailClosedTests() {
    // record() 写盘失败：这是只读请求，不经过 requireAudit；仍必须立即失能当前租约。
    guard let rig = try? AIPhase2Rig(label: "issue-209-record") else {
        check(false, "the audit-record rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    let client = rig.client()
    defer { client.close() }
    _ = ai209Call(client, "sim.start")
    let enabled = ai209Call(client, "enable", ["duration": .double(30)])["status"]
    check(enabled["control"]["enabled"].boolValue == true, "the audit-failure fixture starts enabled")
    rig.host.audit?.close()
    _ = ai209Call(client, "status")
    let disabled = ai209Wait {
        rig.host.plane.ending?.reason == "audit_log_write_failed"
            && !rig.host.plane.isRobotEnabled
            && rig.host.plane.statusJSON["control"]["requested"].boolValue == false
    }
    check(disabled, "an IPC audit append failure immediately disables the active lease")
    check(ai209Denial(client, "nt.set", ["topic": "/Tuning/kP", "type": "double", "value": .double(2)])?.reason
            == "audit_log_unavailable",
          "runtime audit health refuses subsequent control")

    // 控制面自己的审计点（practice.phase）失败也走同一条失能收尾，不继续推进时序器。
    let practicePolicy = #"{"level":"simOnly","guardrails":{"allowedModes":["teleop","autonomous","test","practice"]}}"#
    guard let practice = try? AIPhase2Rig(label: "issue-209-practice-audit", policy: practicePolicy) else {
        check(false, "the Practice audit-failure rig is built")
        return
    }
    defer { practice.cleanup() }
    try? practice.host.start()
    let runner = practice.client()
    defer { runner.close() }
    _ = ai209Call(runner, "sim.start")
    _ = ai209Call(runner, "practice.start", ["countdown": .double(0.2), "auto": .double(1), "teleop": .double(1)])
    practice.host.audit?.close()
    let practiceStopped = ai209Wait(timeout: 2) {
        practice.host.plane.statusJSON["control"]["practiceActive"].boolValue == false
            && practice.host.plane.ending?.reason == "audit_log_write_failed"
    }
    check(practiceStopped && !practice.host.plane.isRobotEnabled,
          "a control-plane audit append failure aborts Practice instead of enabling the next phase")

    // 没有审计时，停机和清理仍然执行；绝不能被 audit_log_unavailable 反过来挡住。
    guard let stopped = try? AIPhase2Rig(label: "issue-209-audit-exemptions", auditBlocked: true) else {
        check(false, "the audit-exemption rig is built")
        return
    }
    defer { stopped.cleanup() }
    try? stopped.host.start()
    let cleaner = stopped.client()
    defer { cleaner.close() }
    let robot = AISimRobot()
    do {
        try robot.start()
        guard let endpoint = robot.endpoint else { throw AIDenial(code: .notConnected, reason: "missing_endpoint") }
        try stopped.host.plane.attach(to: AIControlEndpoint(host: endpoint.host, controlPort: endpoint.controlPort, ntPort: endpoint.ntPort),
                                      simulator: robot, mode: "embedded")
        check(ai209Wait {
            let robot = stopped.host.plane.statusJSON["robot"]
            return robot["connected"].boolValue == true && robot["robotCode"].boolValue == true
        }, "the audit-exemption target connects")
        check(ai209Denial(cleaner, "disable") == nil, "disable is exempt from the audit gate")
        check(ai209Denial(cleaner, "practice.stop") == nil, "practice.stop is exempt from the audit gate")
        check(ai209Denial(cleaner, "input.clear", ["slot": .int(0)]) == nil,
              "single-slot input.clear is exempt from the audit gate")
        check(ai209Call(cleaner, "sim.stop")["stopped"].boolValue == true, "sim.stop still tears down the target")
    } catch {
        check(false, "the audit-exemption fixture runs (\(error))")
    }
    robot.stop()
}

private func aiIssue209HalfOpenBreakerTests() {
    let clock = AIManualClock()
    guard let rig = try? AIPhase2Rig(label: "issue-209-breaker", clock: clock) else {
        check(false, "the half-open breaker rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    let client = rig.client()
    defer { client.close() }
    _ = ai209Call(client, "sim.start")
    guard let robot = rig.host.plane.embeddedSimulator else {
        check(false, "the breaker simulator is up")
        return
    }
    robot.latchRemoteEstop()
    check(ai209Wait { ai209Call(client, "status")["snapshot"]["robot"]["estopReported"].boolValue == true },
          "the robot's remote e-stop reaches the safety gate")
    for index in 1...6 {
        let denial = ai209Denial(client, "enable", ["duration": .double(1)])
        check(denial?.code == .blockedBySafetyGate, "e-stop refusal \(index) reaches the breaker")
    }
    check(ai209Denial(client, "enable", ["duration": .double(1)])?.reason == "circuit_breaker_cooldown",
          "the storm enters its cooldown")
    clock.advance(by: 31)
    let halfOpen = ai209Denial(client, "enable", ["duration": .double(1)])
    check(halfOpen?.code == .blockedBySafetyGate && halfOpen?.reason == "robot_reports_estop",
          "the first post-cooldown request still fails the safety gate")
    check(ai209Denial(client, "enable", ["duration": .double(1)])?.reason == "circuit_breaker_cooldown",
          "a rejected half-open request re-trips instead of granting a fresh retry budget")
}

private final class AI209SimulatorResults: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<AIJSON, Error>] = []
    func append(_ result: Result<AIJSON, Error>) { lock.lock(); results.append(result); lock.unlock() }
    var all: [Result<AIJSON, Error>] { lock.lock(); defer { lock.unlock() }; return results }
}

private func aiIssue209SimulatorConcurrencyTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-209-sim-concurrency") else {
        check(false, "the concurrent simulator rig is built")
        return
    }
    defer { rig.cleanup() }
    try? rig.host.start()
    let first = rig.client()
    let second = rig.client()
    defer { first.close(); second.close() }
    let group = DispatchGroup()
    let results = AI209SimulatorResults()
    let started = Date()
    for client in [first, second] {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                results.append(.success(try client.call("sim.start")))
            } catch {
                results.append(.failure(error))
            }
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 10) == .success, "both concurrent sim.start calls return within ten seconds")
    let completed = results.all
    let values = completed.compactMap { try? $0.get() }
    let starts = values.filter { $0["alreadyRunning"].boolValue == false }.count
    let idempotent = values.filter { $0["alreadyRunning"].boolValue == true }.count
    let endpoints = values.map { $0["simulator"]["endpoint"] }
    check(completed.count == 2 && values.count == 2 && starts == 1 && idempotent == 1,
          "concurrent sim.start returns one start and one idempotent answer (\(completed))")
    check(endpoints.count == 2 && endpoints[0] == endpoints[1] && rig.host.plane.embeddedSimulator?.isRunning == true,
          "both answers identify the same single simulator")
    check(Date().timeIntervalSince(started) < 3,
          "a terminal .exceededLimit race cannot spin through the three-second attach budget")
}

#endif
