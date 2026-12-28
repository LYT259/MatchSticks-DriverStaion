//! C ABI declarations for `DSCoreFFI` (see Sources/DSCoreFFI/include/dscore_ffi.h).
//!
//! 枚举常量与 `Sources/DSCoreFFI/CoreBridge.swift` 的 rawValue 逐项对齐（tests/shell_safety.rs 守着两侧一致）。
#![allow(non_snake_case)]

use std::ffi::{c_char, c_void, CStr, CString};

/// CoreBridge.StopKey
pub mod StopKey {
    pub const SPACE: i32 = 1;
    pub const ENTER: i32 = 2;
    pub const BACKSPACE: i32 = 3;
}

/// CoreBridge.StopKeySource
pub mod StopSource {
    /// webview 里有焦点时的按键（壳层注入脚本上报）
    pub const FOREGROUND: i32 = 0;
    /// 全局只读监听（应用未聚焦时）
    pub const GLOBAL: i32 = 1;
}

/// CoreBridge.GlobalStopState
pub mod GLOBAL_STOP {
    pub const READY: i32 = 0;
    pub const PERMISSION_REQUIRED: i32 = 1;
    pub const LISTENER_UNAVAILABLE: i32 = 2;
    pub const SECURE_INPUT: i32 = 3;
    pub const NOT_SUPPORTED: i32 = 4;
    pub const NOT_REPORTED: i32 = 5;
}

/// CoreBridge.LifecycleReason
pub mod Lifecycle {
    pub const APP_QUIT: i32 = 0;
    pub const SYSTEM_SLEEP: i32 = 1;
    pub const SCREEN_LOCKED: i32 = 2;
    pub const USER_SWITCH: i32 = 3;
    pub const DISPLAY_SLEEP: i32 = 4;
    pub const WINDOW_CLOSED: i32 = 5;
}

/// CoreBridge.LifecycleMonitorState
pub mod LifecycleMonitor {
    pub const ACTIVE: i32 = 0;
    pub const UNAVAILABLE: i32 = 1;
}

pub struct Core(std::sync::Arc<CoreInner>);

struct CoreInner(*mut std::ffi::c_void);
unsafe impl Send for CoreInner {}
unsafe impl Sync for CoreInner {}
// The Swift bridge is thread-safe (all state behind an NSLock).

impl Core {
    pub fn new() -> Option<Core> {
        let ptr = unsafe { ds_core_new() };
        if ptr.is_null() { None } else { Some(Core(std::sync::Arc::new(CoreInner(ptr)))) }
    }
    fn with<T>(&self, f: impl FnOnce(*mut std::ffi::c_void) -> T) -> T { f(self.0 .0) }
    /// A shared handle (the Swift bridge is thread-safe; the pointer is freed once the last handle drops).
    pub fn clone_ref(&self) -> Core { Core(self.0.clone()) }
    pub fn version() -> &'static str {
        unsafe { CStr::from_ptr(ds_core_version()).to_str().unwrap_or("?") }
    }
    pub fn configure(&self, team: i32, manual_ip: Option<&str>, protocol_kind: i32) -> i32 {
        let ip = manual_ip.map(CString::new).transpose().ok().flatten();
        self.with(|c| unsafe { ds_core_configure(c, team, ip.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()), protocol_kind) })
    }
    pub fn start(&self) -> i32 { self.with(|c| unsafe { ds_core_start(c) }) }
    pub fn stop(&self) -> i32 { self.with(|c| unsafe { ds_core_stop(c) }) }
    pub fn refresh(&self) -> i32 { self.with(|c| unsafe { ds_core_refresh(c) }) }
    pub fn set_control(&self, enabled: bool, estop: bool, mode: i32, alliance: i32) -> i32 {
        self.with(|c| unsafe { ds_core_set_control(c, enabled as u8, estop as u8, mode, alliance) })
    }
    pub fn clear_estop(&self) -> i32 { self.with(|c| unsafe { ds_core_clear_estop(c) }) }
    pub fn request(&self, reboot_roborio: bool, restart_code: bool) -> i32 {
        self.with(|c| unsafe { ds_core_request(c, reboot_roborio as u8, restart_code as u8) })
    }
    pub fn push_joysticks(&self, json: &str) -> i32 {
        match CString::new(json) {
            Ok(s) => self.with(|c| unsafe { ds_core_push_joysticks(c, s.as_ptr()) }),
            Err(_) => -2,
        }
    }

    /// Front-end UI-thread liveness beat. Called only by the `core_heartbeat` command, which only the
    /// webview's UI thread invokes (shell_bridge.js); no shell thread may call it.
    pub fn heartbeat(&self) -> i32 { self.with(|c| unsafe { ds_core_heartbeat(c) }) }

    /// Global stop listener state reported by the shell (see GLOBAL_STOP).
    pub fn set_global_stop_state(&self, state: i32) -> i32 {
        self.with(|c| unsafe { ds_core_set_global_stop_state(c, state) })
    }
    /// Loopback probe session switch (smoke driver only).
    pub fn set_probe_session(&self, enabled: bool) -> i32 {
        self.with(|c| unsafe { ds_core_set_probe_session(c, enabled as u8) })
    }
    /// Lifecycle boundary (see Lifecycle): disable, abort Practice, neutral joysticks, final disable frames.
    pub fn lifecycle_disable(&self, reason: i32) -> i32 {
        self.with(|c| unsafe { ds_core_lifecycle_disable(c, reason) })
    }
    /// Shell lifecycle monitor state for diagnostics (see LifecycleMonitor).
    pub fn set_lifecycle_monitor(&self, state: i32) -> i32 {
        self.with(|c| unsafe { ds_core_set_lifecycle_monitor(c, state) })
    }
    pub fn trigger_estop(&self) -> i32 { self.with(|c| unsafe { ds_core_trigger_estop(c) }) }
    pub fn trigger_disable(&self) -> i32 { self.with(|c| unsafe { ds_core_trigger_disable(c) }) }
    pub fn trigger_autonomous_stop(&self) -> i32 { self.with(|c| unsafe { ds_core_trigger_autonomous_stop(c) }) }
    /// Reports a stop key. 1 = handled, 0 = ignored by the current state, -2 = unknown key or source.
    pub fn stop_key(&self, key: i32, source: i32, text_focused: bool, command_modified: bool) -> i32 {
        self.with(|c| unsafe { ds_core_stop_key(c, key, source, text_focused as u8, command_modified as u8) })
    }

    /// Starts the practice sequencer (0 ok, -2 bad json / refused).
    pub fn practice_start(&self, json: &str) -> i32 {
        match CString::new(json) {
            Ok(s) => self.with(|c| unsafe { ds_core_practice_start(c, s.as_ptr()) }),
            Err(_) => -2,
        }
    }
    /// A-Stop for the practice sequencer.
    pub fn practice_stop(&self) -> i32 { self.with(|c| unsafe { ds_core_practice_stop(c) }) }
    /// Season presets JSON (year / autoTime / teleopTime / teleopDelay / endgameWarningTime), cached.
    pub fn practice_presets_json() -> &'static str {
        static PRESETS: std::sync::OnceLock<String> = std::sync::OnceLock::new();
        PRESETS.get_or_init(|| unsafe {
            let ptr = ds_core_practice_presets_json();
            if ptr.is_null() { return "[]".to_string(); }
            // The ABI keeps this buffer alive for the process lifetime; it is not freed.
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        })
    }
    /// Returns the status JSON as an owned String.
    pub fn poll_json(&self) -> Option<String> {
        let ptr = self.with(|c| unsafe { ds_core_poll_json(c) });
        if ptr.is_null() { return None; }
        unsafe {
            let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            ds_core_free_string(ptr);
            Some(text)
        }
    }
    /// Parsed status JSON (None when the bridge returns nothing or text that is not JSON).
    pub fn status(&self) -> Option<serde_json::Value> {
        serde_json::from_str(&self.poll_json()?).ok()
    }
    /// ADR-0025。只在受信的宿主命令层调用，不暴露通用分派给 webview。
    pub fn ai_call(&self, operation: &str, arguments: &str) -> Option<String> {
        let operation = CString::new(operation).ok()?;
        let arguments = CString::new(arguments).ok()?;
        let ptr = self.with(|c| unsafe { ds_core_ai_call(c, operation.as_ptr(), arguments.as_ptr()) });
        if ptr.is_null() { return None; }
        unsafe {
            let text = CStr::from_ptr(ptr).to_str().ok().map(str::to_owned);
            ds_core_free_string(ptr);
            text
        }
    }

    /// 联机房间命令的统一入口（ADR-0024）。`operation` 见 `room::operation`，`arguments` 是 JSON 对象的文本；
    /// 返回桥接层给的本次结果 JSON 的文本。None = 桥接对象不存在，或参数里带 NUL。
    pub fn room_call(&self, operation: &str, arguments: &str) -> Option<String> {
        let operation = CString::new(operation).ok()?;
        let arguments = CString::new(arguments).ok()?;
        let ptr = self.with(|c| unsafe { ds_core_room_call(c, operation.as_ptr(), arguments.as_ptr()) });
        if ptr.is_null() { return None; }
        unsafe {
            let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            ds_core_free_string(ptr);
            Some(text)
        }
    }

    /// ADR-0031 P5 只读房间状态契约 JSON（schemaVersion = 2，与 poll JSON 中的 room.view 一致）。
    pub fn room_view_json(&self) -> Option<String> {
        let ptr = self.with(|c| unsafe { ds_core_room_view_json(c) });
        if ptr.is_null() { return None; }
        unsafe {
            let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            ds_core_free_string(ptr);
            Some(text)
        }
    }

    /// 解析后的 ADR-0031 P5 房间状态视图 JSON。
    pub fn room_view(&self) -> Option<serde_json::Value> {
        serde_json::from_str(&self.room_view_json()?).ok()
    }
}

impl Drop for CoreInner {
    fn drop(&mut self) { unsafe { ds_core_free(self.0) }; }
}

extern "C" {
    fn ds_core_version() -> *const c_char;
    fn ds_core_new() -> *mut c_void;
    fn ds_core_free(core: *mut c_void);
    fn ds_core_configure(core: *mut c_void, team: i32, manual_ip: *const c_char, protocol_kind: i32) -> i32;
    fn ds_core_start(core: *mut c_void) -> i32;
    fn ds_core_stop(core: *mut c_void) -> i32;
    fn ds_core_refresh(core: *mut c_void) -> i32;
    fn ds_core_set_control(core: *mut c_void, enabled: u8, estop: u8, mode: i32, alliance: i32) -> i32;
    fn ds_core_clear_estop(core: *mut c_void) -> i32;
    fn ds_core_request(core: *mut c_void, reboot_roborio: u8, restart_code: u8) -> i32;
    fn ds_core_push_joysticks(core: *mut c_void, json: *const c_char) -> i32;
    fn ds_core_heartbeat(core: *mut c_void) -> i32;
    fn ds_core_set_global_stop_state(core: *mut c_void, state: i32) -> i32;
    fn ds_core_set_probe_session(core: *mut c_void, enabled: u8) -> i32;
    fn ds_core_lifecycle_disable(core: *mut c_void, reason: i32) -> i32;
    fn ds_core_set_lifecycle_monitor(core: *mut c_void, state: i32) -> i32;
    fn ds_core_trigger_estop(core: *mut c_void) -> i32;
    fn ds_core_trigger_disable(core: *mut c_void) -> i32;
    fn ds_core_trigger_autonomous_stop(core: *mut c_void) -> i32;
    fn ds_core_stop_key(core: *mut c_void, key: i32, source: i32, text_focused: u8, command_modified: u8) -> i32;
    fn ds_core_practice_start(core: *mut c_void, json: *const c_char) -> i32;
    fn ds_core_practice_stop(core: *mut c_void) -> i32;
    fn ds_core_practice_presets_json() -> *const c_char;
    fn ds_core_poll_json(core: *mut c_void) -> *mut c_char;
    fn ds_core_ai_call(core: *mut c_void, operation: *const c_char, arguments_json: *const c_char) -> *mut c_char;
    fn ds_core_room_call(core: *mut c_void, operation: *const c_char, arguments_json: *const c_char) -> *mut c_char;
    fn ds_core_room_view_json(core: *mut c_void) -> *mut c_char;
    fn ds_core_free_string(s: *mut c_char);
}
