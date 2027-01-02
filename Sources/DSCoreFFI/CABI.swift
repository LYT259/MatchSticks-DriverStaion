// C ABI 导出。所有函数对空指针返回错误码（-1），字符串参数按 UTF-8 读取。
// 返回的字符串由 ds_core_alloc_string 分配，调用方用 ds_core_free_string 释放。
// 返回码约定：0 = 成功；-1 = 空指针 / 内部错误；-2 = 参数无法解析（坏 JSON、未知枚举值）或 Practice 无法开始；
//            -3 = 被后端安全锁拒绝（运行态配置锁 / 维护操作锁：机器人使能或 Practice 进行中）。
import Foundation

private func bridge(_ ptr: OpaquePointer?) -> CoreBridge? {
    ptr.map { Unmanaged<CoreBridge>.fromOpaque(UnsafeRawPointer($0)).takeUnretainedValue() }
}

private func allocString(_ text: String) -> UnsafeMutablePointer<CChar>? {
    strdup(text)
}

private let versionCString: UnsafeMutablePointer<CChar> = {
    strdup(CoreBridge.version)!
}()

@_cdecl("ds_core_version")
public func ds_core_version() -> UnsafePointer<CChar> {
    // 进程生命周期内有效（分配一次，不释放）。
    UnsafePointer(versionCString)
}

@_cdecl("ds_core_new")
public func ds_core_new() -> OpaquePointer? {
    let instance = CoreBridge()
    return OpaquePointer(Unmanaged.passRetained(instance).toOpaque())
}

@_cdecl("ds_core_free")
public func ds_core_free(_ ptr: OpaquePointer?) {
    guard let ptr else { return }
    bridge(ptr)?.lifecycleDisable(reason: .appQuit)
    Unmanaged<CoreBridge>.fromOpaque(UnsafeRawPointer(ptr)).release()
}

@_cdecl("ds_core_configure")
public func ds_core_configure(_ ptr: OpaquePointer?, team: Int32, manualIP: UnsafePointer<CChar>?, protocolKind: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    let ip = manualIP.map { String(cString: $0) }
    // 0 = 已应用；-3 = 运行态配置锁拒绝（机器人使能或 Practice 进行中）
    return bridge.configure(team: team, manualIP: ip, protocolKind: protocolKind) ? 0 : -3
}

@_cdecl("ds_core_start")
public func ds_core_start(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.start(); return 0
}

@_cdecl("ds_core_stop")
public func ds_core_stop(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.stop(); return 0
}

@_cdecl("ds_core_refresh")
public func ds_core_refresh(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.refreshConnection(); return 0
}

@_cdecl("ds_core_set_control")
public func ds_core_set_control(_ ptr: OpaquePointer?, enabled: UInt8, estop: UInt8, mode: Int32, alliance: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.setControl(enabled: enabled != 0, estop: estop != 0, mode: Int(mode), alliance: Int(alliance))
    return 0
}

@_cdecl("ds_core_clear_estop")
public func ds_core_clear_estop(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.clearEstop(); return 0
}

@_cdecl("ds_core_request")
public func ds_core_request(_ ptr: OpaquePointer?, rebootRoboRIO: UInt8, restartCode: UInt8) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    // 0 = 已发送；-3 = 维护操作锁拒绝（使能 / Practice 进行中，或未连接）
    return bridge.request(rebootRoboRIO: rebootRoboRIO != 0, restartCode: restartCode != 0) ? 0 : -3
}

@_cdecl("ds_core_push_joysticks")
public func ds_core_push_joysticks(_ ptr: OpaquePointer?, json: UnsafePointer<CChar>?) -> Int32 {
    guard let bridge = bridge(ptr), let json else { return -1 }
    return bridge.pushJoysticks(json: String(cString: json)) ? 0 : -2
}

@_cdecl("ds_core_heartbeat")
public func ds_core_heartbeat(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.heartbeat(); return 0
}

@_cdecl("ds_core_practice_start")
public func ds_core_practice_start(_ ptr: OpaquePointer?, json: UnsafePointer<CChar>?) -> Int32 {
    guard let bridge = bridge(ptr), let json else { return -1 }
    return bridge.practiceStart(json: String(cString: json)) ? 0 : -2
}

@_cdecl("ds_core_practice_stop")
public func ds_core_practice_stop(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.practiceStop(); return 0
}

private let practicePresetsCString: UnsafeMutablePointer<CChar> = {
    strdup(CoreBridge.practicePresetsJSON())!
}()

/// 预设年份表 JSON（进程生命周期内有效，分配一次，不释放；Issue #710）。
@_cdecl("ds_core_practice_presets_json")
public func ds_core_practice_presets_json() -> UnsafePointer<CChar> {
    UnsafePointer(practicePresetsCString)
}

/// 返回本次状态 JSON（UTF-8，调用方 ds_core_free_string 释放）。
@_cdecl("ds_core_poll_json")
public func ds_core_poll_json(_ ptr: OpaquePointer?) -> UnsafeMutablePointer<CChar>? {
    guard let bridge = bridge(ptr) else { return nil }
    return allocString(bridge.pollJSON())
}

@_cdecl("ds_core_free_string")
public func ds_core_free_string(_ s: UnsafeMutablePointer<CChar>?) {
    free(s)
}

// MARK: 安全对等（ADR-0021）。状态枚举的 rawValue 见 CoreBridge；未知取值返回 -2。

/// 壳层上报全局停机监听状态（CoreBridge.GlobalStopState）。
@_cdecl("ds_core_set_global_stop_state")
public func ds_core_set_global_stop_state(_ ptr: OpaquePointer?, state: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    guard let value = CoreBridge.GlobalStopState(rawValue: state) else { return -2 }
    bridge.setGlobalStopState(value)
    return 0
}

/// 回环探针会话开关（只有冒烟驱动使用；不向前端暴露为命令）。
@_cdecl("ds_core_set_probe_session")
public func ds_core_set_probe_session(_ ptr: OpaquePointer?, enabled: UInt8) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.setProbeSession(enabled != 0)
    return 0
}

/// 生命周期边界（CoreBridge.LifecycleReason）：失能、中止 Practice、手柄归零、补发失能帧。
@_cdecl("ds_core_lifecycle_disable")
public func ds_core_lifecycle_disable(_ ptr: OpaquePointer?, reason: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    guard let value = CoreBridge.LifecycleReason(rawValue: reason) else { return -2 }
    bridge.lifecycleDisable(reason: value)
    return 0
}

@_cdecl("ds_core_trigger_estop")
public func ds_core_trigger_estop(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.triggerEstop(); return 0
}

@_cdecl("ds_core_trigger_disable")
public func ds_core_trigger_disable(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.triggerDisable(); return 0
}

@_cdecl("ds_core_trigger_autonomous_stop")
public func ds_core_trigger_autonomous_stop(_ ptr: OpaquePointer?) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    bridge.triggerAutonomousStop(); return 0
}

/// 壳层的生命周期监视器状态（CoreBridge.LifecycleMonitorState）；只进状态 JSON 供诊断。
@_cdecl("ds_core_set_lifecycle_monitor")
public func ds_core_set_lifecycle_monitor(_ ptr: OpaquePointer?, state: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    guard let value = CoreBridge.LifecycleMonitorState(rawValue: state) else { return -2 }
    bridge.setLifecycleMonitor(value)
    return 0
}

/// 停机键上报：key = CoreBridge.StopKey，source = 0 前台 webview / 1 全局只读监听。
/// 返回 1 = 已处理，0 = 按当前状态忽略（空闲时的全局按键、输入框内 / 带 ⌘⌃⌥ 的前台空闲按键）。
@_cdecl("ds_core_stop_key")
public func ds_core_stop_key(_ ptr: OpaquePointer?, key: Int32, source: Int32, textFocused: UInt8, commandModified: UInt8) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    guard let stopKey = CoreBridge.StopKey(rawValue: key), let origin = CoreBridge.StopKeySource(rawValue: source) else { return -2 }
    return bridge.handleStopKey(stopKey, source: origin, textFocused: textFocused != 0, commandModified: commandModified != 0) ? 1 : 0
}

// MARK: 联机练习房间（ADR-0024）

/// 房间命令的统一入口。operation 与 arguments_json（JSON 对象，UTF-8）见 MatchRoomBridge.Operation；
/// 返回本次结果的 JSON（UTF-8，调用方用 ds_core_free_string 释放）：{ok, code, detail, room, …}。
/// core 为空返回 NULL；operation 或 arguments_json 为空、不是合法 JSON 对象时返回 ok = false 的结果而不是 NULL。
@_cdecl("ds_core_room_call")
public func ds_core_room_call(_ ptr: OpaquePointer?, operation: UnsafePointer<CChar>?, argumentsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let bridge = bridge(ptr) else { return nil }
    let name = operation.map { String(cString: $0) } ?? ""
    let arguments = argumentsJSON.map { String(cString: $0) } ?? ""
    return allocString(bridge.roomCall(name, jsonArguments: arguments))
}

/// ADR-0031 P5 联机房间只读状态契约 JSON（schemaVersion = 2，调用方用 ds_core_free_string 释放）。
/// core 为空返回 NULL。与 ds_core_poll_json 中的 room.view 一致。
@_cdecl("ds_core_room_view_json")
public func ds_core_room_view_json(_ ptr: OpaquePointer?) -> UnsafeMutablePointer<CChar>? {
    guard let bridge = bridge(ptr) else { return nil }
    return allocString(bridge.roomViewJSON())
}

@_cdecl("ds_core_ai_call")
public func ds_core_ai_call(_ ptr: OpaquePointer?, operation: UnsafePointer<CChar>?,
                            argumentsJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let bridge = bridge(ptr) else { return nil }
    let name = operation.flatMap { String(validatingCString: $0) } ?? ""
    let arguments = argumentsJSON.flatMap { String(validatingCString: $0) } ?? ""
    return allocString(bridge.aiCall(name, jsonArguments: arguments))
}
