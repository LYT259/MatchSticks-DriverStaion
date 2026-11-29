//! Tauri commands + the 50 Hz pump: gamepads → core (joystick JSON), heartbeat every 100 ms,
//! status JSON → `core://status` event for the frontend.
use crate::ffi::Core;
use crate::input::Gamepads;
use std::sync::Mutex;
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, State};
use std::time::Instant;

#[derive(Default)]
pub struct AppState {
    pub core: Mutex<Option<Core>>,
}

/// Locks the state and makes sure a core exists. Errors: -1 lock poisoned, -2 core alloc failed.
fn with_core<T>(state: &AppState, f: impl FnOnce(&Core) -> T) -> Result<T, i32> {
    let mut guard = state.core.lock().map_err(|_| -1)?;
    if guard.is_none() {
        *guard = Some(Core::new().ok_or(-2)?);
    }
    Ok(f(guard.as_ref().unwrap()))
}

#[tauri::command]
pub fn core_version() -> String { Core::version().to_string() }

#[tauri::command]
pub fn core_hello() -> serde_json::Value {
    serde_json::json!({ "shell": env!("CARGO_PKG_VERSION"), "ffi": Core::version() })
}

#[tauri::command]
pub fn core_configure(state: State<'_, AppState>, team: i32, manual_ip: Option<String>, protocol_kind: i32) -> i32 {
    with_core(&state, |c| c.configure(team, manual_ip.as_deref(), protocol_kind)).unwrap_or_else(|e| e)
}

#[tauri::command]
pub fn core_start(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.start()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_stop(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.stop()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_refresh(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.refresh()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_set_control(state: State<'_, AppState>, enabled: bool, estop: bool, mode: i32, alliance: i32) -> i32 {
    with_core(&state, |c| c.set_control(enabled, estop, mode, alliance)).unwrap_or_else(|e| e)
}

#[tauri::command]
pub fn core_clear_estop(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.clear_estop()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_request(state: State<'_, AppState>, reboot_roborio: bool, restart_code: bool) -> i32 {
    with_core(&state, |c| c.request(reboot_roborio, restart_code)).unwrap_or_else(|e| e)
}

/// One thread: reads gamepads, feeds the core, emits status. The core is idle until the UI
/// configures and starts it, so the pump simply reports whatever the core has.
pub fn spawn_pump(app: AppHandle) {
    std::thread::Builder::new().name("ds-core-pump".into()).spawn(move || {
        let state = app.state::<AppState>();
        let mut gamepads = Gamepads::new();
        let mut tick: u64 = 0;
        loop {
            tick = tick.wrapping_add(1);
            let joysticks = gamepads.snapshot();
            let status = {
                let Ok(mut guard) = state.core.lock() else { std::thread::sleep(Duration::from_millis(20)); continue };
                match guard.as_mut() {
                    Some(core) => {
                        core.push_joysticks(&joysticks);
                        if tick % 5 == 0 { core.heartbeat(); }
                        core.poll_json()
                    }
                    None => None,
                }
            };
            if let Some(json) = status {
                let payload = serde_json::from_str::<serde_json::Value>(&json)
                    .unwrap_or_else(|_| serde_json::json!({ "error": "bad status json" }));
                let _ = app.emit("core://status", payload);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }).ok();
}

/// Dev-only smoke (`MDS_SMOKE=1`): drives the real in-process core the way the UI commands do —
/// configure → connect to the simulator at 127.0.0.1 → enable → E-Stop → reset → stats — prints
/// `MDS_SMOKE: PASS|FAIL <label>` lines and exits. Lets CI / scripts validate Rust → Swift → network
/// without a UI automation driver.
pub fn spawn_smoke(app: AppHandle) {
    if std::env::var("MDS_SMOKE").is_err() { return; }
    std::thread::Builder::new().name("ds-core-smoke".into()).spawn(move || {
        let state = app.state::<AppState>();
        let mut failed = 0;
        let mut check = |ok: bool, label: String| {
            eprintln!("MDS_SMOKE: {} {label}", if ok { "PASS" } else { "FAIL" });
            if !ok { failed += 1; }
        };
        let core = { let mut g = state.core.lock().unwrap(); g.get_or_insert_with(|| Core::new().expect("core")).clone_ref() };
        check(core.configure(0, Some("127.0.0.1"), 0) == 0, "configure".into());
        check(core.start() == 0, "start".into());
        let mut status = serde_json::Value::Null;
        let t0 = Instant::now();
        while Instant::now() - t0 < Duration::from_secs(8) {
            core.heartbeat(); std::thread::sleep(Duration::from_millis(100));
            status = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
            if status["commState"] == "connected" { break; }
        }
        check(status["commState"] == "connected", format!("connected host={}", status["host"]));
        check(core.set_control(true, false, 0, 0) == 0, "enable command".into());
        let t0 = Instant::now();
        while Instant::now() - t0 < Duration::from_secs(3) {
            core.heartbeat(); std::thread::sleep(Duration::from_millis(100));
            status = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
            if status["robot"]["enabled"] == true { break; }
        }
        check(status["robot"]["enabled"] == true, format!("robot enabled battery={}", status["batteryVoltage"]));
        check(core.set_control(false, true, 0, 0) == 0, "estop command".into());
        let t0 = Instant::now();
        while Instant::now() - t0 < Duration::from_secs(3) {
            core.heartbeat(); std::thread::sleep(Duration::from_millis(100));
            status = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
            if status["robot"]["estop"] == true { break; }
        }
        check(status["robot"]["estop"] == true, "robot estop latched".into());
        check(core.clear_estop() == 0, "estop reset command".into());
        let t0 = Instant::now();
        while Instant::now() - t0 < Duration::from_secs(4) {
            core.heartbeat(); std::thread::sleep(Duration::from_millis(100));
            status = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
            if status["robot"]["estop"] == false && status["lossPercent"].is_u64() || status["lossPercent"].is_f64() { break; }
        }
        check(status["robot"]["estop"] == false, "robot estop cleared".into());
        check(status["lossPercent"].is_number(), format!("stats loss={}", status["lossPercent"]));
        let _ = core.stop();
        eprintln!("MDS_SMOKE: {}", if failed == 0 { "ALL PASS" } else { "{failed} FAILED" });
        std::process::exit(if failed == 0 { 0 } else { 1 });
    }).ok();
}
