// C ABI 导出。所有函数对空指针返回错误码（-1），字符串参数按 UTF-8 读取。
// 返回的字符串由 ds_core_alloc_string 分配，调用方用 ds_core_free_string 释放。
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
    Unmanaged<CoreBridge>.fromOpaque(UnsafeRawPointer(ptr)).release()
}

@_cdecl("ds_core_configure")
public func ds_core_configure(_ ptr: OpaquePointer?, team: Int32, manualIP: UnsafePointer<CChar>?, protocolKind: Int32) -> Int32 {
    guard let bridge = bridge(ptr) else { return -1 }
    let ip = manualIP.map { String(cString: $0) }
    bridge.configure(team: team, manualIP: ip, protocolKind: protocolKind)
    return 0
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
    bridge.request(rebootRoboRIO: rebootRoboRIO != 0, restartCode: restartCode != 0)
    return 0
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

/// 预设年份表 JSON（进程生命周期内有效，不释放）。
@_cdecl("ds_core_practice_presets_json")
public func ds_core_practice_presets_json() -> UnsafePointer<CChar> {
    UnsafePointer(strdup(CoreBridge.practicePresetsJSON())!)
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
