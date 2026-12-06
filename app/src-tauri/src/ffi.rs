//! C ABI declarations for `DSCoreFFI` (see Sources/DSCoreFFI/include/dscore_ffi.h).
#![allow(non_snake_case)]
use std::ffi::{c_char, c_void, CStr, CString};

pub struct Core(std::sync::Arc<CoreInner>);

struct CoreInner(*mut c_void);
unsafe impl Send for CoreInner {}
unsafe impl Sync for CoreInner {}
// The Swift bridge is thread-safe (all state behind an NSLock).

impl Core {
    pub fn new() -> Option<Core> {
        let ptr = unsafe { ds_core_new() };
        if ptr.is_null() { None } else { Some(Core(std::sync::Arc::new(CoreInner(ptr)))) }
    }
    fn with<T>(&self, f: impl FnOnce(*mut c_void) -> T) -> T { f(self.0 .0) }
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
    pub fn heartbeat(&self) -> i32 { self.with(|c| unsafe { ds_core_heartbeat(c) }) }
    /// Starts the practice sequencer (0 ok, -2 bad json / already running).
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
    fn ds_core_practice_start(core: *mut c_void, json: *const c_char) -> i32;
    fn ds_core_practice_stop(core: *mut c_void) -> i32;
    fn ds_core_practice_presets_json() -> *const c_char;
    fn ds_core_poll_json(core: *mut c_void) -> *mut c_char;
    fn ds_core_free_string(s: *mut c_char);
}
