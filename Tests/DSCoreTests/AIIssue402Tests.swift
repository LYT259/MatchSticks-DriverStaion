import Foundation
import DSCore

// MARK: - #402：停机请求按归属分别记账
//
// 同一个宿主上可以同时有两份东西：一份使能中的租约（会话 holder），和另一个会话登记的、还在准备期的试验（会话 trial）。
// 一次 disable 里每一份各按自己的归属记（ADR-0023 第 4 节的表）：
//   自己的东西按持有者自己收尾——不带原因是 disabled_by_owner、没有错误码，带了原因按人工中止；
//   别人的东西是被停机请求中止的——ABORTED_BY_STOP_REQUEST / disabled_by_stop_request。
// 修之前两者共用一组错误码与原因：租约持有者主动收尾时，另一会话的准备试验也被记成 ABORTED_BY_HUMAN，
// 租约自己的 lastEnd 与审计也多出一个错误码。

func runAIIssue402Tests() {
    runTest("aiIssue402StopOwnership", aiIssue402StopOwnershipTests)
}

private func ai402Wait(timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    return condition()
}

/// 阻塞到条件不再成立，返回用了多少秒；超时返回 nil。
private func ai402WaitForEnd(timeout: TimeInterval, _ condition: () -> Bool) -> TimeInterval? {
    let start = Date()
    while condition() {
        if Date().timeIntervalSince(start) >= timeout { return nil }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return Date().timeIntervalSince(start)
}

private func ai402Final(_ stream: AIIPCControlStream, timeout: TimeInterval = 4) -> (result: AIJSON, failure: AIDenial?)? {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if let frame = stream.nextFrame(timeoutMs: 20), frame.final { return (frame.result, frame.failure) }
    }
    return nil
}

/// 审计里的一条 control.disable：会话、原因、错误码（nil 表示没有）。
private struct AI402Record: Equatable {
    var session: String
    var reason: String
    var code: String?
}

private func ai402Label(_ record: AI402Record) -> String {
    "\(record.session): \(record.reason)\(record.code.map { " [\($0)]" } ?? "")"
}

private func ai402Label(_ records: [AI402Record]) -> String {
    "[" + records.map(ai402Label).joined(separator: "; ") + "]"
}

private func ai402Records(_ audit: AIAuditLog?) -> [AIAuditRecord] {
    (try? audit?.read(AIAuditLog.Query(newestFirst: false))) ?? []
}

/// 审计里某个序号之后的 control.disable 记录，按先后。
private func ai402DisableRecords(_ audit: AIAuditLog?, after sequence: Int64) -> [AI402Record] {
    ai402Records(audit).filter { $0.sequence > sequence && $0.action == "control.disable" }
        .map { AI402Record(session: $0.sessionID, reason: $0.reason ?? "", code: $0.errorCode?.rawValue) }
}

private func ai402LastSequence(_ audit: AIAuditLog?) -> Int64 {
    ai402Records(audit).last?.sequence ?? 0
}

private func ai402Request() -> AIJSON {
    ["duration": .double(0.4), "settleTicks": .int(100), "mode": "teleop", "topics": [.string(AISimTopics.measurement)]]
}

/// 此刻实际送往机器人的某个槽位第一根轴（过期或归零后为 nil），从状态里读。
private func ai402AppliedAxis(_ status: AIJSON, _ slot: Int) -> Double? {
    let slots = status["control"]["virtualInput"]["activeSlots"].arrayValue ?? []
    return slots.first { $0["slot"].intValue == Int64(slot) }?["axes"].arrayValue?.first?.doubleValue
}

private func ai402Disable(_ host: AIHeadlessHost, _ session: String, _ reason: String? = nil) -> AIJSON {
    let params: AIJSON = reason.map { ["reason": .string($0)] } ?? [:]
    return (try? host.handleControl("disable", params: params, session: session)) ?? [:]
}

/// 一次停机请求前后，各处记下的说法。
private struct AI402Stop {
    var reply: AIJSON
    /// 停机返回之后 status.lastEnd
    var lastEnd: AIJSON
    /// 审计里这次停止写下的 control.disable
    var records: [AI402Record]
    /// 试验的终帧与流上的失败
    var final: (result: AIJSON, failure: AIDenial?)?
    /// 机器人多久回报失能；nil 表示没等到
    var disabledAfter: TimeInterval?
    /// 接收屏障建没建成，以及三个时刻数到的使能包：停机前、屏障处、终帧之后再等一会儿
    var barrier: Bool
    var packets: (before: Int64, barrier: Int64, end: Int64)
}

/// 布景与停机：holder 使能 5 秒并确认已有使能包；trial 的试验登记后在准备期（100 拍，还没有租约）。
/// 续一次租约、等 settleWindow，确认租约仍在、试验在准备期，再由 stopper 发 disable（reason 为 nil 表示不带原因）。
private func ai402StopWhilePreparing(host: AIHeadlessHost, robot: AISimRobot, holder: String, trial: String,
                                    stopper: String, reason: String?, settleWindow: TimeInterval = 0.1) -> AI402Stop? {
    func release() { _ = ai402Disable(host, holder) }
    let armed: AIJSON
    do {
        armed = try host.handleControl("enable", params: ["duration": .double(5)], session: holder)
    } catch {
        check(false, "#402 setup: the holder enables (\(error))")
        return nil
    }
    let leaseID = armed["status"]["lease"]["id"].intValue ?? 0
    guard leaseID > 0, ai402Wait({ robot.isEnabledNow && robot.enabledPacketCount >= 1 }) else {
        check(false, "#402 setup: the holder is enabled and the robot has seen enabled packets (\(armed))")
        release()
        return nil
    }
    let stream: AIIPCControlStream
    do {
        stream = try host.startControlStream("run.step", params: ai402Request(), session: trial)
    } catch {
        check(false, "#402 setup: the trial registers (\(error))")
        release()
        return nil
    }
    defer { stream.abort() }
    let renewed = (try? host.handleControl("lease.renew", params: ["leaseId": .int(leaseID)], session: holder)) ?? [:]
    Thread.sleep(forTimeInterval: settleWindow)
    let pre = host.statusSnapshot()
    // 持有者的续约要成功，不然停机时租约可能已经按续约超时收走，量的就不是这次停机
    let preparing = renewed["status"]["lease"]["id"].intValue == leaseID
        && pre["lease"]["id"].intValue == leaseID && pre["control"]["runStepActive"].boolValue == true
        && pre["control"]["enabled"].boolValue == true && pre["control"]["requested"].boolValue == true
    check(preparing, "#402 setup: the lease is still up and the trial is preparing "
        + "(renewed lease \(renewed["status"]["lease"]), control \(pre["control"]), lease \(pre["lease"]))")
    guard preparing else {
        release()
        return nil
    }

    let marker = ai402LastSequence(host.audit)
    let before = robot.enabledPacketCount
    let reply = ai402Disable(host, stopper, reason)
    let disabledAfter = ai402WaitForEnd(timeout: 2) { robot.isEnabledNow }
    // sendDisableNow 同步发完 3 帧失能才返回；返回前已发出的 UDP 可能在返回后才收账。再等 3 个包建立接收屏障
    let packetsAtReturn = robot.packetsSeen
    let barrier = ai402Wait { robot.packetsSeen >= packetsAtReturn + 3 }
    let atBarrier = robot.enabledPacketCount
    let final = ai402Final(stream)
    Thread.sleep(forTimeInterval: 0.1)
    return AI402Stop(reply: reply, lastEnd: host.statusSnapshot()["lastEnd"], records: ai402DisableRecords(host.audit, after: marker),
                     final: final, disabledAfter: disabledAfter, barrier: barrier,
                     packets: (before, atBarrier, robot.enabledPacketCount))
}

func aiIssue402StopOwnershipTests() {
    guard let rig = try? AIPhase2Rig(label: "issue-402-ownership") else {
        check(false, "#402: the rig is built")
        return
    }
    let host = rig.host
    defer {
        _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
        host.audit?.close()
        rig.cleanup()
    }

    /// 每个场景换一台新的仿真器：使能包从 0 数起，停机之后不再有新包这件事才量得出来
    func freshRobot(_ label: String) -> AISimRobot? {
        _ = try? host.handleControl("sim.stop", params: [:], session: "operator")
        do {
            let reply = try host.handleControl("sim.start", params: ["simulator": "embedded"], session: "operator")
            guard reply["connected"].boolValue == true, let robot = host.plane.embeddedSimulator,
                  ai402Wait({ robot.packetsSeen >= 2 }), robot.enabledPacketCount == 0 else {
                check(false, "#402: \(label) gets a fresh loopback target (\(reply))")
                return nil
            }
            return robot
        } catch {
            check(false, "#402: \(label) starts a simulator (\(error))")
            return nil
        }
    }

    let holder = "holder", trial = "trial", third = "third"
    let ownWrapUp = AI402Record(session: holder, reason: "disabled_by_owner", code: nil)
    let holderSignalled = AI402Record(session: holder, reason: "stopped_by_signal", code: "ABORTED_BY_HUMAN")
    let holderStopped = AI402Record(session: holder, reason: "disabled_by_stop_request", code: "ABORTED_BY_STOP_REQUEST")
    let trialStopped = AI402Record(session: trial, reason: "disabled_by_stop_request", code: "ABORTED_BY_STOP_REQUEST")
    let trialOwnWrapUp = AI402Record(session: trial, reason: "disabled_by_owner", code: "ABORTED_BY_HUMAN")
    let trialSignalled = AI402Record(session: trial, reason: "stopped_by_signal", code: "ABORTED_BY_HUMAN")

    struct Scenario {
        var name: String
        var stopper: String
        var reason: String?
        var byOwner: Bool
        /// 租约的 lastEnd 与审计里租约那一条
        var lease: AI402Record
        /// 试验的终帧与审计里试验那一条（nil 表示与租约同一种结束，不另记）
        var run: AI402Record
        var audit: [AI402Record]
        /// 停机之后越过试验原来的 settle 窗口（2 秒）再数一次使能包
        var outlastSettle: Bool = false
    }
    let scenarios = [
        Scenario(name: "the lease holder wraps up on its own", stopper: holder, reason: nil, byOwner: true,
                 lease: ownWrapUp, run: trialStopped, audit: [ownWrapUp, trialStopped], outlastSettle: true),
        Scenario(name: "the lease holder is stopped by a signal", stopper: holder, reason: "stopped_by_signal", byOwner: true,
                 lease: holderSignalled, run: trialStopped, audit: [holderSignalled, trialStopped]),
        Scenario(name: "the trial's owner stops its own trial", stopper: trial, reason: nil, byOwner: true,
                 lease: holderStopped, run: trialOwnWrapUp, audit: [holderStopped, trialOwnWrapUp]),
        Scenario(name: "the trial's owner is stopped by a signal", stopper: trial, reason: "stopped_by_signal", byOwner: true,
                 lease: holderStopped, run: trialSignalled, audit: [holderStopped, trialSignalled]),
        Scenario(name: "a third session stops everything", stopper: third, reason: nil, byOwner: false,
                 lease: holderStopped, run: trialStopped, audit: [holderStopped]),
    ]
    for scenario in scenarios {
        guard let robot = freshRobot(scenario.name) else { return }
        let leaseBefore = ai402Disable(host, third)
        check(leaseBefore["disabled"].boolValue == false, "#402 \(scenario.name): a fresh target has nothing to stop (\(leaseBefore))")
        guard let stop = ai402StopWhilePreparing(host: host, robot: robot, holder: holder, trial: trial,
                                                 stopper: scenario.stopper, reason: scenario.reason) else { continue }

        // 租约这一份：答复里的 lastEnd、status.lastEnd、审计，三处是同一种说法，租约号对得上
        let leaseID = stop.reply["leaseId"]
        let expectedCode: AIJSON = scenario.lease.code.map { .string($0) } ?? .null
        check(stop.reply["disabled"].boolValue == true && stop.reply["byOwner"].boolValue == scenario.byOwner
              && (leaseID.intValue ?? 0) > 0,
              "#402 \(scenario.name): the stop answers disabled with its own lease (\(stop.reply))")
        check(stop.reply["lastEnd"]["code"] == expectedCode && stop.reply["lastEnd"]["reason"].stringValue == scenario.lease.reason
              && stop.reply["lastEnd"]["leaseId"] == leaseID,
              "#402 \(scenario.name): the reply's lastEnd is the lease's own ending (\(stop.reply["lastEnd"]))")
        check(stop.lastEnd["code"] == expectedCode && stop.lastEnd["reason"].stringValue == scenario.lease.reason
              && stop.lastEnd["leaseId"] == leaseID,
              "#402 \(scenario.name): status.lastEnd is the lease's own ending (\(stop.lastEnd))")
        check(stop.records == scenario.audit,
              "#402 \(scenario.name): the audit records each owner's ending under its own session, want \(ai402Label(scenario.audit)) got \(ai402Label(stop.records))")

        // 试验这一份：终帧与流上的失败都是它自己的说法
        let run = stop.final
        check(run?.result["status"].stringValue == "aborted" && run?.result["code"].stringValue == scenario.run.code
              && run?.result["reason"].stringValue == scenario.run.reason
              && run?.failure?.code.rawValue == scenario.run.code && run?.failure?.reason == scenario.run.reason,
              "#402 \(scenario.name): the trial's final frame carries its own ending, want \(ai402Label(scenario.run)) got \(String(describing: run?.result)) (\(String(describing: run?.failure)))")

        // 停机本身：立刻失能，接收屏障之后不再有使能包，租约与试验位都放开
        check(stop.disabledAfter.map { $0 < 0.6 } == true && stop.barrier && stop.packets.barrier == stop.packets.end
              && !robot.isEnabledNow && !host.plane.isRobotEnabled,
              "#402 \(scenario.name): the robot is disabled at once and no enabled packet follows "
              + "(after \(stop.disabledAfter.map { "\($0)s" } ?? "never"), packets \(stop.packets))")
        let after = host.statusSnapshot()
        check(after["lease"] == .null && after["control"]["runStepActive"].boolValue == false
              && after["control"]["enabled"].boolValue == false && after["control"]["requested"].boolValue == false
              && after["lastEnd"] == stop.lastEnd,
              "#402 \(scenario.name): the lease and the trial slot are released, lastEnd unchanged (control \(after["control"]))")
        // 重复的停机是幂等的：不覆盖第一次的说法
        let repeated = ai402Disable(host, scenario.stopper, scenario.reason)
        check(repeated["disabled"].boolValue == false && repeated["lastEnd"] == stop.lastEnd,
              "#402 \(scenario.name): a repeated stop leaves the first ending alone (\(repeated))")
        if scenario.outlastSettle {
            Thread.sleep(forTimeInterval: 2.2)
            check(robot.enabledPacketCount == stop.packets.end && !robot.isEnabledNow && !host.plane.isRobotEnabled,
                  "#402 \(scenario.name): the cancelled trial never enables past its original settle window (packets \(stop.packets.end) -> \(robot.enabledPacketCount))")
        }
    }

    // 只有一份租约、没有试验（对照）：持有者自己停是正常收尾，没有错误码；带原因按人工中止
    let leaseStops: [(reason: String?, expected: AI402Record)] = [(nil, ownWrapUp), ("stopped_by_signal", holderSignalled)]
    guard let soloLease = freshRobot("a lease on its own") else { return }
    for stop in leaseStops {
        let armed = (try? host.handleControl("enable", params: ["duration": .double(5)], session: holder)) ?? [:]
        guard ai402Wait({ soloLease.isEnabledNow && soloLease.enabledPacketCount >= 1 }) else {
            check(false, "#402 lease alone: enabled (\(armed))")
            return
        }
        let marker = ai402LastSequence(host.audit)
        let reply = ai402Disable(host, holder, stop.reason)
        let expectedCode: AIJSON = stop.expected.code.map { .string($0) } ?? .null
        let records = ai402DisableRecords(host.audit, after: marker)
        check(reply["disabled"].boolValue == true && reply["byOwner"].boolValue == true
              && reply["lastEnd"]["code"] == expectedCode && reply["lastEnd"]["reason"].stringValue == stop.expected.reason
              && host.statusSnapshot()["lastEnd"] == reply["lastEnd"] && records == [stop.expected],
              "#402 lease alone: one record, the owner's own ending \(ai402Label(stop.expected)) (\(reply), audit \(ai402Label(records)))")
    }

    // 只有一份准备中的试验、没有租约（对照）：试验的主人自己停，留下的是取消原因；别人停是停机请求
    let trialStops: [(stopper: String, expected: AI402Record)] = [(trial, trialOwnWrapUp), (holder, trialStopped)]
    for stop in trialStops {
        guard let robot = freshRobot("a trial on its own") else { return }
        guard let stream = try? host.startControlStream("run.step", params: ai402Request(), session: trial) else {
            check(false, "#402 trial alone: the trial registers")
            return
        }
        defer { stream.abort() }
        let registered = ai402Wait { host.statusSnapshot()["control"]["runStepActive"].boolValue == true }
        let marker = ai402LastSequence(host.audit)
        let reply = ai402Disable(host, stop.stopper)
        let final = ai402Final(stream, timeout: 1)
        stream.abort()
        let records = ai402DisableRecords(host.audit, after: marker)
        let expected = stop.expected
        let sameEnding = reply["lastEnd"]["code"].stringValue == expected.code
            && reply["lastEnd"]["reason"].stringValue == expected.reason
            && final?.result["code"].stringValue == expected.code && final?.result["reason"].stringValue == expected.reason
        check(registered && reply["disabled"].boolValue == true && reply["byOwner"].boolValue == (stop.stopper == trial)
              && sameEnding && records == [expected] && robot.enabledPacketCount == 0,
              "#402 trial alone: stopped by \(stop.stopper), one record \(ai402Label(expected)) "
              + "(lastEnd \(reply["lastEnd"]), final \(String(describing: final?.result)), audit \(ai402Label(records)))")
    }

    // 会话没了不是停机请求，不按归属分：试验的会话断开，只取消它自己的试验，别人的租约与输入不动
    let sessionEndedRecord = AI402Record(session: trial, reason: "session_ended", code: "TIMEOUT_AUTO_DISABLED")
    guard let robot = freshRobot("the trial's session ends") else { return }
    do {
        let armed = try host.handleControl("enable", params: ["duration": .double(5)], session: holder)
        let leaseID = armed["status"]["lease"]["id"].intValue ?? 0
        _ = try host.handleControl("input.set", params: ["axes": [.double(0.5)]], session: holder)
        guard leaseID > 0, ai402Wait({ robot.isEnabledNow && robot.enabledPacketCount >= 1
                                       && ai402AppliedAxis(host.statusSnapshot(), 0) == 0.5 }) else {
            check(false, "#402 session end: the holder is enabled with its input (\(armed))")
            return
        }
        let stream = try host.startControlStream("run.step", params: ai402Request(), session: trial)
        defer { stream.abort() }
        guard ai402Wait({ host.statusSnapshot()["control"]["runStepActive"].boolValue == true }) else {
            check(false, "#402 session end: the trial registers")
            return
        }
        let marker = ai402LastSequence(host.audit)
        host.sessionEnded(trial)
        let final = ai402Final(stream, timeout: 1)
        let kept = host.statusSnapshot()
        let trialRecords = ai402DisableRecords(host.audit, after: marker)
        check(final?.result["code"].stringValue == "TIMEOUT_AUTO_DISABLED" && final?.result["reason"].stringValue == "session_ended",
              "#402: the trial whose session ended is cancelled as session_ended (\(String(describing: final?.result)))")
        check(kept["lease"]["id"].intValue == leaseID && kept["control"]["enabled"].boolValue == true
              && kept["lastEnd"] == .null && host.plane.isRobotEnabled && ai402AppliedAxis(kept, 0) == 0.5,
              "#402: another session's lease and input survive the trial's session ending (lease \(kept["lease"]), lastEnd \(kept["lastEnd"]))")
        check(trialRecords == [sessionEndedRecord],
              "#402: only the trial's own ending is recorded (\(ai402Label(trialRecords)))")
        // 租约持有者自己的会话断了：按会话结束记在它名下，试验随之取消
        let holderMarker = ai402LastSequence(host.audit)
        host.sessionEnded(holder)
        let endedAfter = ai402WaitForEnd(timeout: 2) { robot.isEnabledNow }
        let ended = host.statusSnapshot()["lastEnd"]
        let holderRecords = ai402DisableRecords(host.audit, after: holderMarker)
        check(endedAfter.map { $0 < 0.6 } == true
              && ended["code"].stringValue == "TIMEOUT_AUTO_DISABLED" && ended["reason"].stringValue == "session_ended"
              && ended["leaseId"].intValue == leaseID
              && holderRecords == [AI402Record(session: holder, reason: "session_ended", code: "TIMEOUT_AUTO_DISABLED")],
              "#402: the holder's own session ending is recorded for the holder (\(ended), audit \(ai402Label(holderRecords)))")
    } catch {
        check(false, "#402: the session-end scene runs (\(error))")
    }
}
