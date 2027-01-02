// CoreBridgePolishTests — Issue #710 与 Tauri 后端性能优化回归：
//   1. ds_core_practice_presets_json() 进程期只 strdup 一次（返回同一指针，不每次泄漏）；
//   2. CoreBridge.Status.RobotFlags 强类型结构：未收到应答前编码为 `{}`，收到应答后编码全部 10 键，与旧 `[String: Bool]` 线协议完全等价；
//   3. pushJoysticks 复用 JSONDecoder 并在载荷未变时跳过重复解码，且 lifecycleDisable 清缓存后能重新恢复手柄槽；
//   4. 复用 JSONEncoder 的 pollJSON 连续输出与状态变更一致性。
import Foundation
import DSCore
import DSCoreFFI

private func makePolishResponsePacket(
    estop: Bool = false,
    brownout: Bool = false,
    codeStarting: Bool = false,
    enabled: Bool = false,
    hasRobotCode: Bool = true,
    isRoboRIO: Bool = true,
    testMode: Bool = false,
    autonomousMode: Bool = false,
    teleopMode: Bool = true,
    disabled: Bool = true
) -> NICodec.ResponsePacket {
    var w = ByteWriter()
    w.u16be(1)
    w.u8(NICodec.commVersion)
    var robot = RobotStatus()
    robot.estop = estop
    robot.brownout = brownout
    robot.codeStarting = codeStarting
    robot.enabled = enabled
    w.u8(robot.raw)
    var trace = RobotTrace()
    trace.hasRobotCode = hasRobotCode
    trace.isRoboRIO = isRoboRIO
    trace.testMode = testMode
    trace.autonomousMode = autonomousMode
    trace.teleopMode = teleopMode
    trace.disabled = disabled
    w.u8(trace.raw)
    w.u16be(0x0C50)
    w.u8(0)
    guard let packet = NICodec.decodeResponse(w.data) else {
        preconditionFailure("CoreBridgePolishTests: 构造应答包失败")
    }
    return packet
}

private func coreBridgeCABIPresetsCachedTests() {
    struct PresetItem: Decodable, Equatable {
        var year: Int
        var autoTime: Double
        var teleopTime: Double
        var teleopDelay: Double
        var endgameWarningTime: Double?
    }
    let first = ds_core_practice_presets_json()
    let second = ds_core_practice_presets_json()
    let third = ds_core_practice_presets_json()
    check(first == second && second == third,
          "ds_core_practice_presets_json() 必须缓存并返回同一进程期指针，不得每次调用重复 strdup 泄漏")
    let text = String(cString: first)
    let fresh = CoreBridge.practicePresetsJSON()
    check(text == fresh,
          "缓存的 presets JSON 必须与 CoreBridge.practicePresetsJSON() 字节一致（.sortedKeys 三平台确定序）")
    let decodedCached = try? JSONDecoder().decode([PresetItem].self, from: Data(text.utf8))
    let decodedFresh = try? JSONDecoder().decode([PresetItem].self, from: Data(fresh.utf8))
    let expected = PracticeTimingPreset.all.map {
        PresetItem(year: $0.year, autoTime: $0.autoTime, teleopTime: $0.teleopTime,
                   teleopDelay: $0.teleopDelay, endgameWarningTime: $0.endgameWarningTime)
    }
    check(decodedCached != nil && !decodedCached!.isEmpty && decodedCached == decodedFresh && decodedCached == expected,
          "缓存的 presets JSON 解码结果必须与 PracticeTimingPreset.all 逐项一致")
}

private func coreBridgeRobotFlagsEncodingTests() {
    let bridge = CoreBridge(client: DSClient(), now: { Date(timeIntervalSince1970: 2_000) })

    // 收到首包应答前：robot 编码为空对象 `{}`，保持既有前端与测试线协议兼容
    let beforeObj = (try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))) as? [String: Any]
    let beforeRobot = beforeObj?["robot"] as? [String: Bool]
    check(beforeRobot != nil && beforeRobot!.isEmpty,
          "未收到机器人应答前 status.robot 应编码为空对象 {}（实际 \(String(describing: beforeRobot))）")
    check((beforeObj?["remoteEstopReported"] as? Bool) == false, "初始 remoteEstopReported 应为 false")

    // 收到首包应答后：全部 10 键与字段值精准编码
    let pkt1 = makePolishResponsePacket(
        estop: false, brownout: true, codeStarting: true, enabled: false,
        hasRobotCode: true, isRoboRIO: true, testMode: false,
        autonomousMode: false, teleopMode: true, disabled: true
    )
    bridge.handleClientEvent(.response(pkt1))
    let after1 = (try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))) as? [String: Any]
    let robot1 = after1?["robot"] as? [String: Bool] ?? [:]
    check(robot1.count == 10, "收到应答后 status.robot 必须包含全部 10 个键（实际 \(robot1.count)）")
    check(robot1["estop"] == false && robot1["brownout"] == true && robot1["codeStarting"] == true
          && robot1["enabled"] == false && robot1["hasRobotCode"] == true && robot1["isRoboRIO"] == true
          && robot1["testMode"] == false && robot1["autonomousMode"] == false
          && robot1["teleopMode"] == true && robot1["disabled"] == true,
          "首包应答的 10 个标志位必须逐项匹配：\(robot1)")

    // 后续应答原地更新标志位，包含远端急停触发
    let pkt2 = makePolishResponsePacket(
        estop: true, brownout: false, codeStarting: false, enabled: false,
        hasRobotCode: true, isRoboRIO: true, testMode: true,
        autonomousMode: false, teleopMode: false, disabled: true
    )
    bridge.handleClientEvent(.response(pkt2))
    let after2 = (try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))) as? [String: Any]
    let robot2 = after2?["robot"] as? [String: Bool] ?? [:]
    check(robot2["estop"] == true && robot2["brownout"] == false && robot2["testMode"] == true
          && robot2["teleopMode"] == false && (after2?["remoteEstopReported"] as? Bool) == true,
          "后续应答必须原地更新全部 RobotFlags 与 remoteEstopReported：\(robot2)")

    // Codable 往返
    let decoded = try? JSONDecoder().decode(CoreBridge.Status.self, from: Data(bridge.pollJSON().utf8))
    check(decoded?.robot.populated == true && decoded?.robot.estop == true && decoded?.robot.testMode == true,
          "CoreBridge.Status.RobotFlags 必须支持无损 Codable 往返")
}

private func coreBridgePushJoysticksDedupAndResetTests() {
    let bridge = CoreBridge(client: DSClient(), now: { Date(timeIntervalSince1970: 3_000) })
    let xinputJSON = #"[{"axes":[-0.5,-0.25,0.75,1.0,0.4,0.8],"buttons":5,"buttonCount":11,"povs":[90],"isXbox":true,"type":1,"name":"Xbox","axisTypes":[0,1,2,3,0,1],"povCount":1}]"#

    check(bridge.pushJoysticks(json: xinputJSON), "首次推送合法 XInput 手柄 JSON 成功")
    check(bridge.currentSnapshot.joysticks.count == CoreBridge.wireJoystickSlotCount, "线上恒为 6 槽")
    check(bridge.currentSnapshot.joysticks[0].axes == [-0.5, -0.25, 0.75, 1.0, 0.4, 0.8], "6 轴顺序原样保留")
    check(bridge.currentSnapshot.joystickDescriptors[0].axisTypes == [0, 1, 2, 3, 0, 1], "axisTypes 对齐 FRC XInput 标准")

    // 重复推送相同载荷：命中去重快路径，返回 true 且快照不变
    check(bridge.pushJoysticks(json: xinputJSON), "重复推送相同 JSON 返回 true")
    check(bridge.currentSnapshot.joysticks[0].axes == [-0.5, -0.25, 0.75, 1.0, 0.4, 0.8], "去重后手柄快照保持完整")

    // 损坏 JSON 绝不能命中去重，必须返回 false
    check(!bridge.pushJoysticks(json: "{not valid json"), "非法 JSON 必须返回 false")

    // 生命周期边界归零手柄并清空去重缓存；再次推送相同 JSON 必须恢复手柄槽
    bridge.lifecycleDisable(reason: .screenLocked)
    check(bridge.currentSnapshot.joysticks[0].axes.isEmpty && bridge.currentSnapshot.joystickDescriptors[0].type == -1,
          "lifecycleDisable 后手柄归零为空槽")
    let afterLifecycle = (try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))) as? [String: Any]
    check((afterLifecycle?["joystickCount"] as? Int) == 0, "lifecycleDisable 后 joystickCount 为 0")

    check(bridge.pushJoysticks(json: xinputJSON), "lifecycleDisable 后再次推送同一手柄 JSON 必须重新生效")
    check(bridge.currentSnapshot.joysticks[0].axes == [-0.5, -0.25, 0.75, 1.0, 0.4, 0.8],
          "重新推送后 6 轴数据恢复")
    let afterResync = (try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))) as? [String: Any]
    check((afterResync?["joystickCount"] as? Int) == 1, "重新推送后 joystickCount 恢复为 1")
}

func runAllCoreBridgePolishTests() {
    runTest("coreBridgeCABIPresetsCached", coreBridgeCABIPresetsCachedTests)
    runTest("coreBridgeRobotFlagsEncoding", coreBridgeRobotFlagsEncodingTests)
    runTest("coreBridgePushJoysticksDedupAndReset", coreBridgePushJoysticksDedupAndResetTests)
}
