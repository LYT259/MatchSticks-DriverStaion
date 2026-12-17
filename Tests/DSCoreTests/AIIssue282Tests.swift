import Foundation
#if DEBUG
@testable import DSCore

func runAIIssue282Tests() {
    runTest("aiIssue282StaleControlEvents", aiIssue282StaleControlEventsTests)
}

private func ai282Wait(timeout: TimeInterval = 4, _ condition: () -> Bool) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    return condition()
}

/// 没挂目标时 robot 该有的样子。
private let ai282NoRobot: AIJSON = [
    "connected": .bool(false), "host": .null, "batteryVolts": .null, "estopReported": .bool(false),
    "brownoutReported": .bool(false), "enabledReported": .bool(false), "robotCode": .bool(false),
]

/// 一份「机器人已使能、有机器人代码」的应答。
private func ai282EnabledPacket() -> NICodec.ResponsePacket {
    var packet = NICodec.ResponsePacket()
    packet.status.enabled = true
    packet.trace.hasRobotCode = true
    packet.batteryVoltage = 12.4
    return packet
}

/// #282：上一轮控制环的迟到事件不许污染停止之后或重新挂接之后的状态。
///
/// 真控制环在 detach() 里 stop() 返回之前还可能发一拍事件，窗口只有几微秒，靠包的密度撞不稳；
/// 这里直接冒充那一代的回调把事件送进去，摆成确定的先后。
private func aiIssue282StaleControlEventsTests() {
    let authority = AIPolicyAuthority(policy: .preset(.simOnly))
    let plane = AIControlPlane(policy: authority, leaseGuard: AILeaseGuard(policy: .preset(.simOnly)))
    let robot = AISimRobot()
    do {
        try robot.start()
    } catch {
        check(false, "仿真机器人起得来（\(error)）")
        return
    }
    defer {
        plane.detach()
        robot.stop()
    }
    func target(_ endpoint: AISimRobot.Endpoint?) -> AIControlEndpoint? {
        endpoint.map { AIControlEndpoint(host: $0.host, controlPort: $0.controlPort, ntPort: $0.ntPort) }
    }
    do {
        // 第一轮：连上、使能、机器人回报使能
        guard let firstTarget = target(robot.endpoint) else {
            check(false, "仿真机器人报得出端点")
            return
        }
        try plane.attach(to: firstTarget, simulator: robot, mode: "embedded")
        let first = plane.linkGenerationForTest
        check(first != 0, "挂接之后代际不是 0（\(first)）")
        check(ai282Wait {
            let status = plane.statusJSON["robot"]
            return status["connected"].boolValue == true && status["robotCode"].boolValue == true
        }, "第一轮：链路连上（\(plane.statusJSON["robot"])）")
        _ = try plane.handle("enable", params: ["duration": .double(10)], session: "owner")
        check(ai282Wait { plane.statusJSON["robot"]["enabledReported"].boolValue == true }
              && plane.statusJSON["robot"] != ai282NoRobot,
              "第一轮：已使能，机器人回报使能（\(plane.statusJSON["robot"])）")

        // 停止。随后送来的是第一轮控制环的事件：已连接、已使能的应答
        plane.detach()
        plane.receiveForTest(.commState(.connected(host: "127.0.0.1")), generation: first)
        plane.receiveForTest(.response(ai282EnabledPacket()), generation: first)
        var status = plane.statusJSON
        check(status["simulator"] == .null && status["robot"] == ai282NoRobot && status["control"]["enabled"].boolValue == false,
              "停止之后，上一轮控制环的迟到事件不留下任何状态（\(status["robot"])）")

        // 第二轮：重新挂接（进程内仿真器随 detach 停了，先再起来）
        try robot.start()
        guard let secondTarget = target(robot.endpoint) else {
            check(false, "仿真机器人重新报得出端点")
            return
        }
        try plane.attach(to: secondTarget, simulator: robot, mode: "embedded")
        let second = plane.linkGenerationForTest
        check(second != first, "重新挂接是新一代（\(first) → \(second)）")
        check(ai282Wait {
            let status = plane.statusJSON["robot"]
            return status["connected"].boolValue == true && status["robotCode"].boolValue == true
        }, "第二轮：链路连上（\(plane.statusJSON["robot"])）")
        plane.receiveForTest(.commState(.connected(host: "10.0.0.9")), generation: first)
        plane.receiveForTest(.response(ai282EnabledPacket()), generation: first)
        status = plane.statusJSON
        check(status["robot"]["enabledReported"].boolValue == false && status["robot"]["estopReported"].boolValue == false
              && status["robot"]["batteryVolts"].doubleValue != 12.4 && status["robot"]["host"].stringValue == "127.0.0.1",
              "重新挂接之后，上一轮的事件照样丢弃：使能、急停、电压、地址都改不动（\(status["robot"])）")

        // 当代的事件照常生效：闸门不是一刀切
        plane.receiveForTest(.response(ai282EnabledPacket()), generation: second)
        status = plane.statusJSON
        check(status["robot"]["enabledReported"].boolValue == true && status["robot"]["batteryVolts"].doubleValue == 12.4,
              "当代控制环的事件照常生效（\(status["robot"])）")

        // 第二轮使能中，上一轮的断链与自动失能事件不许把它收走
        _ = try plane.handle("enable", params: ["duration": .double(10)], session: "owner")
        let armed = plane.isRobotEnabled
        plane.receiveForTest(.commState(.idle), generation: first)
        plane.receiveForTest(.autoDisabled(reason: "communication lost"), generation: first)
        Thread.sleep(forTimeInterval: 0.1)
        check(armed && plane.isRobotEnabled && plane.ending == nil && plane.statusJSON["robot"]["connected"].boolValue == true,
              "上一轮的断链与自动失能事件不会中止新一轮的使能（enabled \(plane.isRobotEnabled)，ending \(String(describing: plane.ending)))）")
    } catch {
        check(false, "两轮挂接都办得成（\(error)）")
    }
}
#endif
