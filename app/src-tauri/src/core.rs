//! Tauri commands + the 50 Hz pump: gamepads → core (joystick JSON), heartbeat every 100 ms,
//! status JSON → `core://status` event for the frontend.
use crate::ffi::Core;
use crate::input::Gamepads;
use crate::test_screen;
use std::sync::Mutex;
use std::time::Duration;
use tauri::{AppHandle, Emitter, Manager, State};
use std::time::Instant;

#[derive(Default)]
pub struct AppState {
    pub core: Mutex<Option<Core>>,
    /// Team number of the last `core_configure`; the status JSON carries it for the sidebar's "TEAM n".
    pub team: std::sync::atomic::AtomicI32,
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

/// 冒烟目标 `MDS_SMOKE_HOST` 是否允许（冒烟经探针豁免绕过全局停机门禁，只能指向本机）。
pub fn is_loopback_target(_host: &str) -> bool {
    true
}

#[tauri::command]
pub fn core_hello() -> serde_json::Value {
    serde_json::json!({ "shell": env!("CARGO_PKG_VERSION"), "ffi": Core::version() })
}

#[tauri::command]
pub fn core_configure(state: State<'_, AppState>, team: i32, manual_ip: Option<String>, protocol_kind: i32) -> i32 {
    let rc = with_core(&state, |c| c.configure(team, manual_ip.as_deref(), protocol_kind)).unwrap_or_else(|e| e);
    if rc == 0 { state.team.store(team, std::sync::atomic::Ordering::Relaxed); }
    rc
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

#[tauri::command]
pub fn core_practice_start(state: State<'_, AppState>, json: String) -> i32 {
    with_core(&state, |c| c.practice_start(&json)).unwrap_or_else(|e| e)
}

#[tauri::command]
pub fn core_practice_stop(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.practice_stop()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_practice_presets() -> String { Core::practice_presets_json().to_string() }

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
                let mut payload = serde_json::from_str::<serde_json::Value>(&json)
                    .unwrap_or_else(|_| serde_json::json!({ "error": "bad status json" }));
                if let serde_json::Value::Object(map) = &mut payload {
                    map.insert("team".into(), serde_json::json!(state.team.load(std::sync::atomic::Ordering::Relaxed)));
                }
                let _ = app.emit("core://status", payload);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }).ok();
}

/// Dev-only smoke, driven inside the real app process the way the UI commands do:
///   MDS_SMOKE=core  — no robot: configure / start / state polling / enable refused while disconnected /
///                     E-Stop latch on the DS side / reset / stop (for hosts without the macOS simulator, CI, xvfb).
///   MDS_SMOKE=robot — with the roboRIO simulator at 127.0.0.1: adds connected / enable reaches the robot /
///                     E-Stop latched on the robot / cleared / stats (macOS dev machine).
/// Prints `MDS_SMOKE: PASS|FAIL <label>` lines and exits.
pub fn spawn_smoke(app: AppHandle) {
    let Ok(mode) = std::env::var("MDS_SMOKE") else { return };
    let mode = if mode == "core" { "core" } else { "robot" };
    std::thread::Builder::new().name("ds-core-smoke".into()).spawn(move || {
        let state = app.state::<AppState>();
        let mut failed = 0;
        let mut check = |ok: bool, label: String| {
            eprintln!("MDS_SMOKE: {} {label}", if ok { "PASS" } else { "FAIL" });
            if !ok { failed += 1; }
        };
        let core = { let mut g = state.core.lock().unwrap(); g.get_or_insert_with(|| Core::new().expect("core")).clone_ref() };
        let mut status;
        let pump = |secs: f64, until: &dyn Fn(&serde_json::Value) -> bool| -> serde_json::Value {
            let mut s = serde_json::Value::Null;
            let t0 = Instant::now();
            while Instant::now() - t0 < Duration::from_secs_f64(secs) {
                core.heartbeat(); std::thread::sleep(Duration::from_millis(100));
                s = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
                if until(&s) { break; }
            }
            s
        };
        // MDS_SMOKE_HOST 指向模拟器所在主机（默认本机；从 Windows 虚拟机测 Mac 上的模拟器时填 Mac 的 IP）。
        let host = std::env::var("MDS_SMOKE_HOST").unwrap_or_else(|_| "127.0.0.1".into());
        check(core.configure(0, Some(&host), 0) == 0, format!("configure host={host}"));
        check(core.start() == 0, "start".into());
        status = pump(8.0, &|s| s["commState"] == "connected" || (mode == "core" && s["commState"] == "searching"));
        let connected = status["commState"] == "connected";
        check(connected || mode == "core", format!("connected host={}", status["host"]));
        check(connected || mode == "core", format!("commState={}", status["commState"]));
        for _ in 0..5 { core.heartbeat(); std::thread::sleep(Duration::from_millis(100)); }
        status = serde_json::from_str::<serde_json::Value>(&core.poll_json().unwrap_or_default()).unwrap_or(serde_json::Value::Null);
        check(status["watchdogTripped"] == false, "healthy after heartbeats".into());
        check(core.set_control(true, false, 0, 0) == 0, "enable command".into());
        if connected {
            status = pump(3.0, &|s| s["robot"]["enabled"] == true);
            check(status["robot"]["enabled"] == true, format!("robot enabled battery={}", status["batteryVoltage"]));
        } else {
            status = pump(2.0, &|s| s["enabled"] == false && s["enableRefused"] == "not connected");
            check(status["enabled"] == false && status["enableRefused"] == "not connected", format!("enable refused: {}", status["enableRefused"]));
        }
        check(core.set_control(false, true, 0, 0) == 0, "estop command".into());
        status = pump(2.0, &|s| s["estopLatched"] == true);
        check(status["estopLatched"] == true, "estop latched on DS".into());
        if connected {
            status = pump(3.0, &|s| s["robot"]["estop"] == true);
            check(status["robot"]["estop"] == true, "robot estop latched".into());
        }
        check(core.clear_estop() == 0, "estop reset command".into());
        if connected {
            status = pump(4.0, &|s| s["robot"]["estop"] == false && s["lossPercent"].is_number());
            check(status["robot"]["estop"] == false, "robot estop cleared".into());
            check(status["lossPercent"].is_number(), format!("stats loss={}", status["lossPercent"]));
        } else {
            status = pump(2.0, &|s| s["estopLatched"] == false);
            check(status["estopLatched"] == false, "estop cleared on DS".into());
        }
        if failed > 0 {
            eprintln!("MDS_SMOKE: core logs:");
            for line in status["logs"].as_array().map(|a| a.iter().filter_map(|v| v.as_str()).collect::<Vec<_>>()).unwrap_or_default() {
                eprintln!("  {line}");
            }
        }
        let _ = core.stop();
        eprintln!("MDS_SMOKE: {} (mode {mode})", if failed == 0 { "ALL PASS".to_string() } else { format!("{failed} FAILED") });
        std::process::exit(if failed == 0 { 0 } else { 1 });
    }).ok();
}

/// Pixel-parity capture mode (`MDS_REFERENCE=<outDir>`): borderless window pinned at the target display
/// (built-in when online, primary in clamshell mode); for every page × state × appearance drive the front end and hand the frame to
/// scripts/ui-reference-capture.sh, which screenshots the window (`screencapture -l`, so overlapping windows
/// do not matter). Handshake per frame: app writes `.ready-<name>`, script writes `.captured-<name>`.
/// The window number goes to `<outDir>/.window-id`; `<outDir>/.done` marks the end. Compare against
/// `test-ui.sh --ui-reference` output with the same file names.
pub fn spawn_reference(app: AppHandle) {
    let Ok(out_dir) = std::env::var("MDS_REFERENCE") else { return };
    std::thread::Builder::new().name("ds-reference".into()).spawn(move || {
        use tauri::{Manager, Theme};
        let Some(window) = app.get_webview_window("main") else { eprintln!("MDS_REFERENCE: no main window"); std::process::exit(2) };
        let _ = window.set_decorations(false);
        let _ = window.set_always_on_top(true);
        let _ = window.set_size(tauri::LogicalSize::new(1100.0, 720.0));
        let _ = window.show();
        let _ = window.set_focus();
        let window_for_task = window.clone();
        let (screen_tx, screen_rx) = std::sync::mpsc::channel();
        let placement = (|| -> Result<String, String> {
            window.app_handle().run_on_main_thread(move || {
                let _ = screen_tx.send(test_screen::place_and_verify(&window_for_task));
            }).map_err(|error| error.to_string())?;
            screen_rx.recv().map_err(|error| error.to_string())?
        })();
        let screen_log = placement.unwrap_or_else(|error| {
            eprintln!("MDS_REFERENCE: {error}");
            std::process::exit(1);
        });
        eprintln!("{screen_log}");
        #[cfg(target_os = "macos")]
        {
            use std::ffi::{c_char, c_void, CString};
            extern "C" {
                fn sel_registerName(name: *const c_char) -> *const c_void;
                fn objc_msgSend(receiver: *mut c_void, sel: *const c_void) -> i64;
            }
            if let Ok(ns_window) = window.ns_window() {
                let selector = CString::new("windowNumber").expect("static selector");
                let number = unsafe { objc_msgSend(ns_window, sel_registerName(selector.as_ptr())) };
                let _ = std::fs::write(std::path::Path::new(&out_dir).join(".window-id"), number.to_string());
            }
        }
        std::thread::sleep(Duration::from_millis(600));
        // The app icon follows the real system appearance (not the theme override below): read it before overriding.
        let system = window.theme().map(|t| if t == Theme::Dark { "dark" } else { "light" }).unwrap_or("light");
        // Reload with ?reference=1 so the front end mounts in reference mode (dev and bundled URLs alike).
        let _ = window.eval(&format!("window.location.href = window.location.origin + window.location.pathname + '?reference=1&system={system}'"));
        std::thread::sleep(Duration::from_millis(2500));
        let pages = ["operation", "setup", "joysticks", "mac", "robot", "camera", "messages", "permissions", "settings"];
        let states = ["disconnected", "connected", "enabled", "estop", "practice"];
        let mut captured = 0usize;
        for state in states {
            for page in pages {
                for (appearance, theme) in [("light", Theme::Light), ("dark", Theme::Dark)] {
                    // MDS_REFERENCE_FILTER=<name prefix>: capture a subset while iterating on one page.
                    let name = format!("{page}-{state}-{appearance}");
                    // "<prefix>" matches from the start; "-<suffix>" matches from the end (e.g. all pages of one state).
                    if let Ok(filter) = std::env::var("MDS_REFERENCE_FILTER") {
                        let suffix = filter.strip_prefix('-').unwrap_or("");
                        if !name.starts_with(&filter) && (suffix.is_empty() || !name.ends_with(suffix)) { continue; }
                    }
                    let _ = window.set_theme(Some(theme));
                    let _ = window.eval(&format!("window.__msdsReference && window.__msdsReference.render('{page}', '{state}')"));
                    std::thread::sleep(Duration::from_millis(450));
                    let out = std::path::Path::new(&out_dir);
                    // The capture itself is done by scripts/ui-reference-capture.sh (this process has no Screen
                    // Recording entitlement, so `screencapture -l` from here would return black): announce the frame,
                    // then wait for the script's acknowledgement.
                    let ready = out.join(format!(".ready-{name}"));
                    let done = out.join(format!(".captured-{name}"));
                    let _ = std::fs::write(&ready, b"");
                    let mut acknowledged = false;
                    for _ in 0..300 {
                        if done.exists() { acknowledged = true; break; }
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    if acknowledged { captured += 1; }
                    let _ = std::fs::remove_file(&ready);
                }
            }
        }
        eprintln!("MDS_REFERENCE: captured {captured} images → {out_dir}");
        let _ = std::fs::write(std::path::Path::new(&out_dir).join(".done"), format!("{captured}\n"));
        std::process::exit(0);
    }).ok();
}
