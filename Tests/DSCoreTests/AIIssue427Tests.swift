import Foundation
#if DEBUG
@testable import DSCore
#else
import DSCore
#endif

// MARK: - #427：run.step 已使能且租约是它自己的，持有者不带原因 disable 按「无错误码收尾」记
//
// ADR-0023 第 4 节：试验到点 / 持有者自己收尾 → 错误码为空，原因标识 duration_elapsed / disabled_by_owner；
// 持有者带停机原因（如 stopped_by_signal）→ ABORTED_BY_HUMAN。
// 底线：
// - #370：准备期（尚未持有本试验租约）的试验取消仍须留下取消原因，绝不越过 settle 窗口放行使能包；
// - #402：跨会话停机按归属各记各的，别人停已使能的试验是 ABORTED_BY_STOP_REQUEST / disabled_by_stop_request。

func runAIIssue427Tests() {
    runTest("aiIssue427RunStepSelfDisable", aiIssue427RunStepSelfDisableTests)
    runTest("aiIssue495OwnerWrapUpWindow", aiIssue495OwnerWrapUpWindowTests)
}

private struct AI427Record: Equatable {
    var session: String
    var reason: String
    var code: String?
}

private func ai427AuditRecords(_ audit: AIAuditLog?, after sequence: Int64) -> [AIAuditRecord] {
    let all = (try? audit?.read(AIAuditLog.Query(newestFirst: false))) ?? []
    return all.filter { $0.sequence > sequence }
}

private func ai427DisableRecords(_ audit: AIAuditLog?, after sequence: Int64) -> [AI427Record] {
    ai427AuditRecords(audit, after: sequence).filter { $0.action == "control.disable" }
        .map { AI427Record(session: $0.sessionID, reason: $0.reason ?? "", code: $0.errorCode?.rawValue) }
}

private func ai427LastSequence(_ audit: AIAuditLog?) -> Int64 {
    ((try? audit?.read(AIAuditLog.Query(newestFirst: false))) ?? []).last?.sequence ?? 0
}

private func ai427Disable(_ host: AIHeadlessHost, _ session: String, _ reason: String? = nil) -> AIJSON {
    let params: AIJSON = reason.map { ["reason": .string($0)] } ?? [:]
    return (try? host.handleControl("disable", params: params, session: session)) ?? [:]
}

private func ai427Final(_ stream: AIIPCControlStream, timeout: TimeInterval = 4)
    -> (result: AIJSON, failure: AIDenial?, final: Bool)? {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if let frame = stream.nextFrame(timeoutMs: 20), frame.final {
            return (frame.result, frame.failure, frame.final)
        }
    }
    return nil
}

private func ai427Wait(timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    return condition()
}

private func ai427WaitForEnd(timeout: TimeInterval, _ condition: () -> Bool) -> TimeInterval? {
    let start = Date()
    while condition() {
        if Date().timeIntervalSince(start) >= timeout { return nil }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return Date().timeIntervalSince(start)
}

private func ai427Label(_ r: AI427Record) -> String {
    "\(r.session): \(r.reason)\(r.code.map { " [\($0)]" } ?? "")"
}

private func ai427Label(_ list: [AI427Record]) -> String {
    "[" + list.map(ai427Label).joined(separator: "; ") + "]"
}

private func ai427Request(settleTicks: Int, duration: Double) -> AIJSON {
    ["duration": .double(duration), "settleTicks": .int(Int64(settleTicks)), "mode": "teleop",
     "topics": [.string(AISimTopics.measurement)]]
}

func aiIssue427RunStepSelfDisableTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-427-self-disable") else {
        check(false, "#427: the rig is built")
        return
    }
    let host = rig.host
    defer {
        _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
        host.audit?.close()
        rig.cleanup()
    }

    let owner = "owner-427"
    let other = "other-427"

    func freshRobot(_ label: String) -> AISimRobot? {
        _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
        do {
            let reply = try host.handleControl("sim.start", params: ["simulator": "embedded"], session: "operator")
            guard reply["connected"].boolValue == true, let robot = host.plane.embeddedSimulator,
                  ai427Wait({ robot.packetsSeen >= 2 }), robot.enabledPacketCount == 0 else {
                check(false, "#427: \(label) gets a fresh loopback target (\(reply))")
                return nil
            }
            return robot
        } catch {
            check(false, "#427: \(label) starts a simulator (\(error))")
            return nil
        }
    }

    // 1. 核心场景（#427 原文）：settleTicks=0、duration=6，等试验使能后由同一会话不带原因 disable。
    if let robot = freshRobot("armed trial wraps up by its owner") {
        let stream = try? host.startControlStream("run.step", params: ai427Request(settleTicks: 0, duration: 6), session: owner)
        guard let stream else {
            check(false, "#427 core: run.step stream starts")
            return
        }
        defer { stream.abort() }
        let armed = ai427Wait {
            robot.isEnabledNow && robot.enabledPacketCount >= 1
                && host.statusSnapshot()["lease"] != .null
                && host.statusSnapshot()["control"]["enabled"].boolValue == true
                && host.statusSnapshot()["control"]["requested"].boolValue == true
        }
        Thread.sleep(forTimeInterval: 0.12)
        let pre = host.statusSnapshot()
        let leaseID = pre["lease"]["id"].intValue ?? 0
        check(armed && pre["control"]["runStepActive"].boolValue == true && pre["lease"] != .null
              && pre["control"]["enabled"].boolValue == true && leaseID > 0,
              "#427 core: run.step is enabled with its own lease before disable (status \(pre["control"]), lease \(pre["lease"]))")

        let marker = ai427LastSequence(host.audit)
        let reply = ai427Disable(host, owner)
        let disabledAfter = ai427WaitForEnd(timeout: 2) { robot.isEnabledNow }
        let packetsAtReturn = robot.packetsSeen
        let barrier = ai427Wait { robot.packetsSeen >= packetsAtReturn + 3 }
        let atBarrier = robot.enabledPacketCount
        let final = ai427Final(stream, timeout: 3)
        Thread.sleep(forTimeInterval: 0.1)
        let after = host.statusSnapshot()
        let disableRecords = ai427DisableRecords(host.audit, after: marker)
        let expectedEnd = AI427Record(session: owner, reason: "disabled_by_owner", code: nil)

        check(reply["disabled"].boolValue == true && reply["byOwner"].boolValue == true
              && reply["leaseId"].intValue == leaseID,
              "#427 core: disable answers disabled byOwner for the trial's lease (\(reply))")
        check(reply["lastEnd"]["code"] == .null && reply["lastEnd"]["reason"].stringValue == "disabled_by_owner"
              && reply["lastEnd"]["leaseId"].intValue == leaseID
              && after["lastEnd"] == reply["lastEnd"],
              "#427 core: reply.lastEnd and status.lastEnd are disabled_by_owner with no code (\(reply["lastEnd"]), \(after["lastEnd"]))")
        check(disableRecords == [expectedEnd],
              "#427 core: exactly one control.disable audit with no error code, want \(ai427Label([expectedEnd])) got \(ai427Label(disableRecords))")
        check(final?.final == true && final?.failure == nil
              && final?.result["code"] == .null
              && final?.result["reason"].stringValue == "disabled_by_owner"
              && final?.result["status"].stringValue == "completed",
              "#427 core: run.step final frame has no error code and reason disabled_by_owner (result \(String(describing: final?.result["status"])) / \(String(describing: final?.result["code"])) / \(String(describing: final?.result["reason"])), failure \(String(describing: final?.failure)))")
        check(disabledAfter.map { $0 < 0.6 } == true && barrier && atBarrier == robot.enabledPacketCount
              && !robot.isEnabledNow && !host.plane.isRobotEnabled,
              "#427 core: robot disabled at once and no enabled packet follows (after \(String(describing: disabledAfter)), packets \(atBarrier) -> \(robot.enabledPacketCount))")
        check(after["lease"] == .null && after["control"]["runStepActive"].boolValue == false
              && after["control"]["enabled"].boolValue == false && after["control"]["requested"].boolValue == false,
              "#427 core: lease and trial slot released, control disabled (\(after["control"]))")
        let repeated = ai427Disable(host, owner)
        check(repeated["disabled"].boolValue == false && repeated["lastEnd"] == reply["lastEnd"],
              "#427 core: repeated disable is idempotent (\(repeated))")
    }

    // 2. 对照：同一已使能试验带停机信号原因 disable → 仍按 ABORTED_BY_HUMAN / 给定原因（ADR-0023 第 4 节第 2 行）。
    if let robot = freshRobot("armed trial stopped by signal") {
        let stream = try? host.startControlStream("run.step", params: ai427Request(settleTicks: 0, duration: 6), session: owner)
        guard let stream else {
            check(false, "#427 signal: run.step stream starts")
            return
        }
        defer { stream.abort() }
        let armed = ai427Wait { robot.isEnabledNow && robot.enabledPacketCount >= 1 && host.statusSnapshot()["lease"] != .null }
        Thread.sleep(forTimeInterval: 0.1)
        guard armed else {
            check(false, "#427 signal: run.step enabled before signal stop")
            return
        }
        let marker = ai427LastSequence(host.audit)
        let reply = ai427Disable(host, owner, "stopped_by_signal")
        let final = ai427Final(stream, timeout: 3)
        let records = ai427DisableRecords(host.audit, after: marker)
        let expected = AI427Record(session: owner, reason: "stopped_by_signal", code: "ABORTED_BY_HUMAN")
        check(reply["lastEnd"]["code"].stringValue == "ABORTED_BY_HUMAN"
              && reply["lastEnd"]["reason"].stringValue == "stopped_by_signal"
              && host.statusSnapshot()["lastEnd"]["code"].stringValue == "ABORTED_BY_HUMAN"
              && records == [expected],
              "#427 signal: lease and lastEnd and audit record ABORTED_BY_HUMAN / stopped_by_signal (\(reply["lastEnd"]), \(ai427Label(records)))")
        check(final?.failure?.code == .abortedByHuman && final?.failure?.reason == "stopped_by_signal"
              && final?.result["code"].stringValue == "ABORTED_BY_HUMAN"
              && final?.result["reason"].stringValue == "stopped_by_signal"
              && final?.result["status"].stringValue == "aborted",
              "#427 signal: run.step final frame keeps ABORTED_BY_HUMAN (\(String(describing: final?.result)), \(String(describing: final?.failure)))")
        check(ai427WaitForEnd(timeout: 2) { robot.isEnabledNow }.map { $0 < 0.6 } == true && !host.plane.isRobotEnabled,
              "#427 signal: robot disabled promptly")
    }

    // 3. #402 跨会话归因：别人对另一会话已使能的 run.step 发 disable，试验记 ABORTED_BY_STOP_REQUEST / disabled_by_stop_request。
    if let robot = freshRobot("armed trial stopped by another session") {
        let stream = try? host.startControlStream("run.step", params: ai427Request(settleTicks: 0, duration: 6), session: owner)
        guard let stream else {
            check(false, "#402 armed cross-session: run.step stream starts")
            return
        }
        defer { stream.abort() }
        let armed = ai427Wait { robot.isEnabledNow && robot.enabledPacketCount >= 1 && host.statusSnapshot()["lease"] != .null }
        Thread.sleep(forTimeInterval: 0.1)
        guard armed else {
            check(false, "#402 armed cross-session: run.step enabled")
            return
        }
        let leaseID = host.statusSnapshot()["lease"]["id"].intValue ?? 0
        let marker = ai427LastSequence(host.audit)
        let reply = ai427Disable(host, other)
        let final = ai427Final(stream, timeout: 3)
        let records = ai427DisableRecords(host.audit, after: marker)
        let expected = AI427Record(session: owner, reason: "disabled_by_stop_request", code: "ABORTED_BY_STOP_REQUEST")
        check(reply["byOwner"].boolValue == false
              && reply["lastEnd"]["code"].stringValue == "ABORTED_BY_STOP_REQUEST"
              && reply["lastEnd"]["reason"].stringValue == "disabled_by_stop_request"
              && reply["lastEnd"]["leaseId"].intValue == leaseID
              && host.statusSnapshot()["lastEnd"] == reply["lastEnd"]
              && records == [expected],
              "#402 armed cross-session: lease lastEnd and audit are disabled_by_stop_request (\(reply["lastEnd"]), \(ai427Label(records)))")
        check(final?.failure?.code == .abortedByStopRequest && final?.failure?.reason == "disabled_by_stop_request"
              && final?.result["code"].stringValue == "ABORTED_BY_STOP_REQUEST"
              && final?.result["reason"].stringValue == "disabled_by_stop_request",
              "#402 armed cross-session: run.step final frame is ABORTED_BY_STOP_REQUEST (\(String(describing: final?.result)))")
        check(ai427WaitForEnd(timeout: 2) { robot.isEnabledNow }.map { $0 < 0.6 } == true && !host.plane.isRobotEnabled,
              "#402 armed cross-session: robot disabled promptly")
    }

    // 4. #370 安全底线：准备期（尚无租约）试验由本人不带原因取消，仍留下取消原因，且越过原 settle 窗口也不使能。
    if let robot = freshRobot("preparation trial cancelled by its owner") {
        let stream = try? host.startControlStream("run.step", params: ai427Request(settleTicks: 30, duration: 0.4), session: owner)
        guard let stream else {
            check(false, "#370 prep self-cancel: run.step stream starts")
            return
        }
        defer { stream.abort() }
        let registered = ai427Wait { host.statusSnapshot()["control"]["runStepActive"].boolValue == true }
            && host.statusSnapshot()["lease"] == .null
        guard registered else {
            check(false, "#370 prep self-cancel: registered in preparation without lease (\(host.statusSnapshot()["lease"]))")
            return
        }
        let start = Date()
        let reply = ai427Disable(host, owner)
        let final = ai427Final(stream, timeout: 2)
        let elapsed = Date().timeIntervalSince(start)
        Thread.sleep(forTimeInterval: 0.9)
        let after = host.statusSnapshot()
        let finalCode = final?.result["code"].stringValue ?? ""
        check(reply["disabled"].boolValue == true && reply["byOwner"].boolValue == true
              && elapsed < 0.6 && final?.final == true
              && final?.failure != nil && !finalCode.isEmpty,
              "#370 prep self-cancel: preparation trial keeps a cancellation reason and stops before arming (elapsed \(elapsed), code \(finalCode), failure \(String(describing: final?.failure)))")
        check(robot.enabledPacketCount == 0 && !robot.isEnabledNow && !host.plane.isRobotEnabled
              && after["lease"] == .null && after["control"]["enabled"].boolValue == false,
              "#370 prep self-cancel: cancelled preparation trial never emits enable packets (packets \(robot.enabledPacketCount))")
    }

    // 5. #370 + 租约归属边界：会话 S 先自己 enable 持有租约 L1，再登记准备期 run.step（本试验尚未持有租约），
    // S 不带原因 disable：L1 按 S 自己收尾记无错误码，但准备期试验必须留下取消原因、绝不放行旧使能包。
    if let robot = freshRobot("prior own lease plus preparing trial") {
        let enableReply = (try? host.handleControl("enable", params: ["duration": .double(5)], session: owner)) ?? [:]
        let leaseID = enableReply["status"]["lease"]["id"].intValue ?? 0
        let enabledOk = leaseID > 0 && ai427Wait { robot.isEnabledNow && robot.enabledPacketCount >= 1 }
        _ = try? host.handleControl("lease.renew", params: ["leaseId": .int(leaseID)], session: owner)
        let stream = try? host.startControlStream("run.step", params: ai427Request(settleTicks: 30, duration: 0.4), session: owner)
        guard enabledOk, let stream else {
            check(false, "#370 prior lease setup: lease \(leaseID) and preparing run.step")
            return
        }
        defer { stream.abort() }
        let registered = ai427Wait { host.statusSnapshot()["control"]["runStepActive"].boolValue == true }
            && host.statusSnapshot()["lease"]["id"].intValue == leaseID
        guard registered else {
            check(false, "#370 prior lease setup: prior lease still active while trial prepares")
            return
        }
        let marker = ai427LastSequence(host.audit)
        let reply = ai427Disable(host, owner)
        let disabledAfter = ai427WaitForEnd(timeout: 2) { robot.isEnabledNow }
        let packetsAtReturn = robot.packetsSeen
        let barrier = ai427Wait { robot.packetsSeen >= packetsAtReturn + 3 }
        let atBarrier = robot.enabledPacketCount
        let final = ai427Final(stream, timeout: 2)
        Thread.sleep(forTimeInterval: 0.9)
        let records = ai427DisableRecords(host.audit, after: marker)
        let after = host.statusSnapshot()
        let leaseEnd = AI427Record(session: owner, reason: "disabled_by_owner", code: nil)
        let finalCode = final?.result["code"].stringValue ?? ""
        check(reply["lastEnd"]["code"] == .null && reply["lastEnd"]["reason"].stringValue == "disabled_by_owner"
              && reply["lastEnd"]["leaseId"].intValue == leaseID
              && after["lastEnd"] == reply["lastEnd"]
              && records.first == leaseEnd && records.count == 2
              && records.dropFirst().allSatisfy { $0.code != nil },
              "#370 prior lease: own lease ends with no error code while trial keeps a cancellation record (\(reply["lastEnd"]), \(ai427Label(records)))")
        check(final?.final == true && final?.failure != nil && !finalCode.isEmpty,
              "#370 prior lease: preparing run.step final frame carries a cancellation reason (\(String(describing: final?.result)))")
        check(disabledAfter.map { $0 < 0.6 } == true && barrier && atBarrier == robot.enabledPacketCount
              && after["lease"] == .null && !robot.isEnabledNow && !host.plane.isRobotEnabled
              && after["control"]["runStepActive"].boolValue == false,
              "#370 prior lease: no enable packets after stop barrier or past original settle window (packets \(atBarrier) -> \(robot.enabledPacketCount))")
    }
}

// MARK: - #495：ownerWrapUp 收尾窗口内二次 disable 幂等、终帧不改写、尾拍不写虚拟输入

private func ai495FreshRobot(_ host: AIHeadlessHost, _ label: String) -> AISimRobot? {
    _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
    do {
        let reply = try host.handleControl("sim.start", params: ["simulator": "embedded"], session: "operator")
        guard reply["connected"].boolValue == true, let robot = host.plane.embeddedSimulator,
              ai427Wait({
                  let status = host.statusSnapshot()["robot"]
                  return robot.packetsSeen >= 2 && status["connected"].boolValue == true
                      && status["robotCode"].boolValue == true && robot.enabledPacketCount == 0
              }) else {
            check(false, "#495: \(label) gets a fresh connected loopback target (\(reply))")
            return nil
        }
        return robot
    } catch {
        check(false, "#495: \(label) starts a simulator (\(error))")
        return nil
    }
}

private func ai495Armed(_ host: AIHeadlessHost, _ robot: AISimRobot) -> Bool {
    ai427Wait {
        let status = host.statusSnapshot()
        return robot.isEnabledNow && robot.enabledPacketCount >= 1
            && status["control"]["enabled"].boolValue == true
            && status["lease"] != .null
    }
}

func aiIssue495OwnerWrapUpWindowTests() {
    let owner = "owner-495"
    let other = "other-495"
    let expectedAudit = AI427Record(session: owner, reason: "disabled_by_owner", code: nil)

    #if DEBUG
    // A. 确定性保持窗口（不起引擎线程，测试自己决定何时 finishRunStep）：
    // 分别验证尾拍输入拒绝、同会话/他会话二次 disable、endControlOnQueue 直达路径都不改写已收尾状态。
    func heldWindowCase(_ label: String, secondSession: String) {
        guard let rig = try? AIPhase2Rig(label: "issue-495-\(label)") else {
            check(false, "#495 held \(label): rig is built")
            return
        }
        let host = rig.host
        defer {
            _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
            host.audit?.close()
            rig.cleanup()
        }
        guard ai495FreshRobot(host, label) != nil else { return }
        let plane = host.plane
        do {
            let generation = try plane.reserveRunStep(session: owner)
            _ = try plane.armForRunStep(session: owner, generation: generation, mode: .teleop, duration: 6)
            try plane.applyRunStepInput(AIControlInput(slot: 0, axes: [0.5]), session: owner, generation: generation)
            check(plane.appliedAxis(slot: 0) != nil, "#495 held \(label): trial input is applied before disable")
            let marker = ai427LastSequence(host.audit)
            let first = ai427Disable(host, owner)
            check(first["disabled"].boolValue == true && first["lastEnd"]["code"] == .null
                  && first["lastEnd"]["reason"].stringValue == "disabled_by_owner"
                  && plane.runStepOwnerWrapUp(session: owner, generation: generation) == "disabled_by_owner"
                  && plane.runStepCancellation(session: owner, generation: generation) == nil,
                  "#495 held \(label): first disable enters ownerWrapUp (\(first), wrapUp \(String(describing: plane.runStepOwnerWrapUp(session: owner, generation: generation))))")

            // 尾拍输入：失能收尾后必须拒绝，且 arbitrator 保持中性
            do {
                try plane.applyRunStepInput(AIControlInput(slot: 0, axes: [0.9]), session: owner, generation: generation)
                check(false, "#495 held \(label): tail applyRunStepInput must be refused after owner disable")
            } catch {
                check(true, "#495 held \(label): tail applyRunStepInput throws")
            }
            check(plane.appliedAxis(slot: 0) == nil
                  && plane.statusJSON["control"]["virtualInput"]["neutral"].boolValue == true,
                  "#495 held \(label): arbitrator stays neutral after tail write attempt")

            // 窗口内立即二次 disable（同会话或他会话）：幂等返回 disabled=false，不改写 lastEnd 与取消原因
            let second = ai427Disable(host, secondSession)
            check(second["disabled"].boolValue == false && second["lastEnd"] == first["lastEnd"]
                  && plane.statusJSON["lastEnd"] == first["lastEnd"]
                  && plane.runStepCancellation(session: owner, generation: generation) == nil,
                  "#495 held \(label): immediate second disable is idempotent and keeps lastEnd (\(second["disabled"]), \(second["lastEnd"]))")

            // endControlOnQueue 直达路径（halt 绕过 disable 的 active 预判）：同样不得二次收尾
            plane.halt(reason: "late_halt_in_wrapup_window")
            check(plane.statusJSON["lastEnd"] == first["lastEnd"]
                  && plane.runStepCancellation(session: owner, generation: generation) == nil
                  && plane.runStepOwnerWrapUp(session: owner, generation: generation) == "disabled_by_owner",
                  "#495 held \(label): endControlOnQueue does not re-end a wrapping-up owner (\(plane.statusJSON["lastEnd"]))")

            let records = ai427DisableRecords(host.audit, after: marker)
            check(records == [expectedAudit],
                  "#495 held \(label): exactly one code-free disable audit record, got \(ai427Label(records))")

            let cancellation = plane.finishRunStep(session: owner, generation: generation, code: nil, reason: "duration_elapsed")
            check(cancellation == nil && plane.statusJSON["lastEnd"] == first["lastEnd"]
                  && plane.statusJSON["control"]["runStepActive"].boolValue == false,
                  "#495 held \(label): finishRunStep completes cleanly after wrap-up window")
        } catch {
            check(false, "#495 held \(label): unexpected setup error \(error)")
        }
    }

    heldWindowCase("held-same", secondSession: owner)
    heldWindowCase("held-cross", secondSession: other)
    #endif

    // B. 公开接口真实引擎流（Debug / Release 同跑）：无原因 disable 后不等终帧立即二次 disable。
    // 二次调用紧跟首次返回（微秒级），命中引擎下一拍 finishRunStep 之前的 ~20ms 窗口。
    for round in 0..<3 {
        for secondSession in [owner, other] {
            let label = "stream-r\(round)-\(secondSession == owner ? "same" : "cross")"
            guard let rig = try? AIPhase2Rig(label: "issue-495-\(label)") else {
                check(false, "#495 stream \(label): rig is built")
                continue
            }
            let host = rig.host
            defer {
                _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
                host.audit?.close()
                rig.cleanup()
            }
            guard let robot = ai495FreshRobot(host, label) else { continue }
            var params = ai427Request(settleTicks: 0, duration: 6).objectValue ?? [:]
            params["input"] = ["slot": .int(0), "axes": [.double(0.4)]]
            guard let stream = try? host.startControlStream("run.step", params: .object(params), session: owner) else {
                check(false, "#495 stream \(label): run.step starts")
                continue
            }
            defer { stream.abort() }
            let ready = ai495Armed(host, robot)
                && ai427Wait { host.statusSnapshot()["control"]["virtualInput"]["neutral"].boolValue == false }
            guard ready else {
                check(false, "#495 stream \(label): run.step armed with input before disable")
                continue
            }
            let marker = ai427LastSequence(host.audit)
            let first = ai427Disable(host, owner)
            let second = ai427Disable(host, secondSession)
            let final = ai427Final(stream, timeout: 3)
            Thread.sleep(forTimeInterval: 0.05)
            let after = host.statusSnapshot()
            let records = ai427DisableRecords(host.audit, after: marker)

            check(first["disabled"].boolValue == true && first["lastEnd"]["code"] == .null
                  && first["lastEnd"]["reason"].stringValue == "disabled_by_owner"
                  && second["disabled"].boolValue == false && second["lastEnd"] == first["lastEnd"]
                  && after["lastEnd"] == first["lastEnd"],
                  "#495 stream \(label): immediate second disable is idempotent (\(first["lastEnd"]), second \(second["disabled"]) \(second["lastEnd"]))")
            check(final?.final == true && final?.failure == nil
                  && final?.result["status"].stringValue == "completed"
                  && final?.result["code"] == .null
                  && final?.result["reason"].stringValue == "disabled_by_owner",
                  "#495 stream \(label): final frame stays completed disabled_by_owner (\(String(describing: final?.result["status"])) / \(String(describing: final?.result["code"])) / \(String(describing: final?.result["reason"])), failure \(String(describing: final?.failure)))")
            check(records == [expectedAudit],
                  "#495 stream \(label): one disable audit without error code, got \(ai427Label(records))")
            check(ai427Wait { !robot.isEnabledNow && !host.plane.isRobotEnabled }
                  && after["lease"] == .null && after["control"]["enabled"].boolValue == false,
                  "#495 stream \(label): robot and lease stay disabled and released")
        }
    }
}
