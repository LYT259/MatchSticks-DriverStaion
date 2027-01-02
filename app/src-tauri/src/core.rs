//! Tauri commands + the 50 Hz pump: gamepads → core (joystick JSON), status JSON → `core://status` event for
//! the frontend, and the liveness poke on the UI thread.
//!
//! 心跳（ADR-0021）：本文件里唯一碰 `Core::heartbeat` 的是 `core_heartbeat` 命令，它只由 webview 的 UI 线程
//! 经 IPC 调用（壳层注入的 shell_bridge.js）。泵线程自己不打心跳，只是每 20ms 让 UI 线程执行一次
//! `window.__MDS_UI_BEAT__(state)`：UI 线程还活着才会执行、才会打点；卡住则心跳停发，桥接层看门狗
//! 触发并失能。
use crate::ffi::{Core, Lifecycle, StopKey, StopSource};
use crate::input::Gamepads;
use crate::test_screen;
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager, State};

#[derive(Default)]
pub struct AppState {
    pub core: Mutex<Option<Core>>,
    /// Team number of the last `core_configure`; the status JSON carries it for the sidebar's "TEAM n".
    pub team: std::sync::atomic::AtomicI32,
    /// 冒烟（MDS_SMOKE）线程扮演前端 UI 线程时置位：泵线程不再戳 UI 线程。默认 false = 正常路径，泵线程必须戳——
    /// 否则没有任何人打心跳，看门狗永远触发、永远使能不了（曾经就写成过默认不戳，见 MDS_PROBE=ui-liveness 探针）。
    pub smoke_plays_frontend: AtomicBool,
    /// 页面报告的 CSP 违规（directive + 被拦来源）。严格 CSP 下界面必须照常工作：冒烟据此断言为空。
    pub csp_violations: Mutex<Vec<String>>,
    /// 页面加载完成的正向证据：(URL, #root 是否已挂载)。
    pub page_loaded: Mutex<Option<(String, bool)>>,
}

impl AppState {
    /// 泵线程此刻是否该在 UI 线程上戳心跳。正常运行恒为 true。
    pub fn pump_pokes_ui(&self) -> bool {
        !self.smoke_plays_frontend.load(Ordering::Relaxed)
    }

    /// 进程内唯一的桥接实例。泵、冒烟、全局停机监听、生命周期监视拿的都是同一份：就绪状态必须报给 UI 驱动的那一个。
    /// Errors: -1 lock poisoned, -2 core alloc failed.
    pub fn core(&self) -> Result<Core, i32> {
        let mut guard = self.core.lock().map_err(|_| -1)?;
        if guard.is_none() { *guard = Some(Core::new().ok_or(-2)?); }
        Ok(guard.as_ref().map(Core::clone_ref).ok_or(-2)?)
    }
}

/// Locks the state and makes sure a core exists. Errors: -1 lock poisoned, -2 core alloc failed.
fn with_core<T>(state: &AppState, f: impl FnOnce(&Core) -> T) -> Result<T, i32> {
    let core = state.core()?;
    Ok(f(&core))
}

/// 冒烟目标 `MDS_SMOKE_HOST` 是否允许。冒烟经回环探针豁免绕过全局停机门禁，所以目标只能是本机：
/// 127.0.0.0/8、::1、localhost。不认主机名后缀、端口、IPv4 缩写、IPv4 映射 IPv6 与前后空白。
pub fn is_loopback_target(host: &str) -> bool {
    let lower = host.trim_matches(|c| c == '[' || c == ']').to_ascii_lowercase();
    if lower == "localhost" || lower == "::1" {
        return true;
    }
    let octets: Vec<&str> = lower.split('.').collect();
    octets.len() == 4
        && octets[0] == "127"
        && octets.iter().all(|octet| {
            !octet.is_empty()
                && octet.len() <= 3
                && (octet.len() == 1 || !octet.starts_with('0')) // 不认 127.000.000.001 这类前导零写法
                && octet.bytes().all(|byte| byte.is_ascii_digit())
                && octet.parse::<u16>().is_ok_and(|value| value <= 255)
        })
}

#[tauri::command]
pub fn core_version() -> String { Core::version().to_string() }

#[tauri::command]
pub fn core_hello() -> serde_json::Value {
    serde_json::json!({ "shell": env!("CARGO_PKG_VERSION"), "ffi": Core::version() })
}

#[tauri::command]
pub fn core_configure(state: State<'_, AppState>, team: i32, manual_ip: Option<String>, protocol_kind: i32) -> i32 {
    let rc = with_core(&state, |c| c.configure(team, manual_ip.as_deref(), protocol_kind)).unwrap_or_else(|e| e);
    if rc == 0 { state.team.store(team, Ordering::Relaxed); }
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

/// 纯失能：不夹带模式 / 站位，直通桥接层的 `ds_core_trigger_disable`（失能、中止 Practice、手柄归零、补发失能帧）。
/// 前端「失能」按钮应走这里：`core_set_control(false, …)` 要带模式与站位，而前端缓存的那一帧在 Practice 刚切阶段时会过期。
#[tauri::command]
pub fn core_trigger_disable(state: State<'_, AppState>) -> i32 {
    with_core(&state, |c| c.trigger_disable()).unwrap_or_else(|e| e)
}

#[tauri::command]
pub fn core_clear_estop(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.clear_estop()).unwrap_or_else(|e| e) }

#[tauri::command]
pub fn core_request(state: State<'_, AppState>, reboot_roborio: bool, restart_code: bool) -> i32 {
    with_core(&state, |c| c.request(reboot_roborio, restart_code)).unwrap_or_else(|e| e)
}

/// 前端 UI 线程心跳打点。只应由 webview 调用（shell_bridge.js 的 `__MDS_UI_BEAT__`）；壳层自己的线程
/// 不得调用——看门狗要检测的正是 UI 线程冻结。
#[tauri::command]
pub fn core_heartbeat(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.heartbeat()).unwrap_or_else(|e| e) }

/// 停机键上报（前台 webview 的 Space / Enter / Backspace，由 shell_bridge.js 在捕获阶段拦下后上报）。
/// 返回 1 = 后端已处理，0 = 按当前状态忽略（空闲时、输入框内的前台空闲按键），-2 = 参数错。
#[tauri::command]
pub fn core_stop_key(state: State<'_, AppState>, key: i32, source: i32, text_focused: bool, command_modified: bool) -> i32 {
    with_core(&state, |c| c.stop_key(key, source, text_focused, command_modified)).unwrap_or_else(|e| e)
}

/// 页面的 `securitypolicyviolation` 事件（shell_bridge.js 上报）。只记录：用来证明严格 CSP 没有拦住界面自己的资源。
#[tauri::command]
pub fn core_csp_violation(state: State<'_, AppState>, directive: String, blocked_uri: String) -> i32 {
    let line = format!("{directive} {blocked_uri}");
    eprintln!("CSP violation: {line}");
    if let Ok(mut violations) = state.csp_violations.lock() { violations.push(line); }
    0
}

/// 页面加载完成的上报（shell_bridge.js，load 之后 1.5s：给 React 挂载留时间）。
/// 严格 CSP 下页面必须照常起来，冒烟据此做正向断言。
#[tauri::command]
pub fn core_page_loaded(state: State<'_, AppState>, phase: String, url: String, mounted: bool) -> i32 {
    if phase == "load" {
        if let Ok(mut loaded) = state.page_loaded.lock() { *loaded = Some((url, mounted)); }
    }
    0
}

/// 请求系统授予「输入监控」（macOS 全局停机监听所需；首次调用会弹系统提示）。其余平台恒为 0。
#[tauri::command]
pub fn core_request_listen_access() -> i32 { crate::stop_keys::request_listen_access() }

#[tauri::command]
pub fn core_practice_start(state: State<'_, AppState>, json: String) -> i32 {
    with_core(&state, |c| c.practice_start(&json)).unwrap_or_else(|e| e)
}

#[tauri::command]
pub fn core_practice_stop(state: State<'_, AppState>) -> i32 { with_core(&state, |c| c.practice_stop()).unwrap_or_else(|e| e) }

/// 赛季预设，交给前端的是 JSON 数组（前端按 `PracticePreset[]` 直接用）。原先返回序列化好的字符串，前端拿到的是
/// 字符串本身（Issue #175）。
#[tauri::command]
pub fn core_practice_presets() -> serde_json::Value {
    practice_presets_from_json(Core::practice_presets_json())
}

/// 桥接层的预设文本 → 预设数组（纯函数，三平台可测）。文本解析不出来、或解析出来不是数组时返回空数组：
/// 预设只是「应用官方时序」的便利，拿不到就不给预设，练习赛照样能手动填时序。不 panic、不让 IPC 报错，
/// 原因写进 stderr。
pub fn practice_presets_from_json(text: &str) -> serde_json::Value {
    let empty = serde_json::Value::Array(Vec::new());
    match serde_json::from_str::<serde_json::Value>(text) {
        Ok(value @ serde_json::Value::Array(_)) => value,
        Ok(other) => {
            let kind = match other {
                serde_json::Value::Null => "null",
                serde_json::Value::Bool(_) => "a bool",
                serde_json::Value::Number(_) => "a number",
                serde_json::Value::String(_) => "a string",
                serde_json::Value::Object(_) => "an object",
                serde_json::Value::Array(_) => unreachable!("arrays are returned as they are"),
            };
            eprintln!("practice presets: the bridge returned {kind} instead of an array; using no presets");
            empty
        }
        Err(error) => {
            eprintln!("practice presets: cannot parse the bridge's JSON ({error}); using no presets");
            empty
        }
    }
}

/// 稳态下 `core://status` 全量 JSON 的发送间隔（~10Hz），与 SwiftUI `DSModel` 的 100ms 遥测节流一致。
/// 控制、安全、连接、急停、练习赛、日志、事件与联机房间状态变化不受此节流，立即发送；
/// UI 心跳戳 `poke_ui_thread` 不经此节流，始终维持 50Hz（绝不削弱 200ms 看门狗）。
pub const STATUS_EMIT_INTERVAL: Duration = Duration::from_millis(100);

#[derive(Clone, Debug, PartialEq, Eq)]
struct StatusEmitKey {
    team: i64,
    comm_state: Option<String>,
    host: Option<String>,
    enabled: bool,
    estop_latched: bool,
    mode: i64,
    alliance: i64,
    enable_refused: Option<String>,
    watchdog_tripped: bool,
    watchdog_healthy: bool,
    auto_disabled_reason: Option<String>,
    remote_estop_reported: bool,
    global_stop_ready: bool,
    global_stop_state: Option<String>,
    stop_gate_exempt: bool,
    probe_session: bool,
    can_enable: bool,
    enable_refusal: Option<String>,
    can_start_practice: bool,
    practice_refusal: Option<String>,
    config_locked: bool,
    lifecycle_monitor: Option<String>,
    joystick_count: i64,
    robot_estop: bool,
    robot_brownout: bool,
    robot_code_starting: bool,
    robot_enabled: bool,
    robot_has_code: bool,
    practice_active: bool,
    practice_phase: Option<String>,
    log_seq: u64,
    last_event_seq: Option<u64>,
    room_role: Option<String>,
    room_run_state: Option<String>,
    room_run_phase: Option<String>,
    room_controls_locked: bool,
    room_revision: Option<String>,
    op_modes_len: usize,
}

impl StatusEmitKey {
    fn from_status(status: &Value) -> Self {
        let opt_str = |v: &Value| v.as_str().map(str::to_owned);
        let room = &status["room"];
        let room_revision = room["view"]["revision"]
            .as_str()
            .map(str::to_owned)
            .or_else(|| room["view"]["revision"].as_u64().map(|n| n.to_string()))
            .or_else(|| room["snapshot"]["revision"].as_str().map(str::to_owned))
            .or_else(|| room["snapshot"]["revision"].as_u64().map(|n| n.to_string()));
        Self {
            team: status["team"].as_i64().unwrap_or(0),
            comm_state: opt_str(&status["commState"]),
            host: opt_str(&status["host"]),
            enabled: status["enabled"].as_bool().unwrap_or(false),
            estop_latched: status["estopLatched"].as_bool().unwrap_or(false),
            mode: status["mode"].as_i64().unwrap_or(0),
            alliance: status["alliance"].as_i64().unwrap_or(0),
            enable_refused: opt_str(&status["enableRefused"]),
            watchdog_tripped: status["watchdogTripped"].as_bool().unwrap_or(false),
            watchdog_healthy: status["watchdogHealthy"].as_bool().unwrap_or(true),
            auto_disabled_reason: opt_str(&status["autoDisabledReason"]),
            remote_estop_reported: status["remoteEstopReported"].as_bool().unwrap_or(false),
            global_stop_ready: status["globalStopReady"].as_bool().unwrap_or(false),
            global_stop_state: opt_str(&status["globalStopState"]),
            stop_gate_exempt: status["stopGateExempt"].as_bool().unwrap_or(false),
            probe_session: status["probeSession"].as_bool().unwrap_or(false),
            can_enable: status["canEnable"].as_bool().unwrap_or(false),
            enable_refusal: opt_str(&status["enableRefusal"]),
            can_start_practice: status["canStartPractice"].as_bool().unwrap_or(false),
            practice_refusal: opt_str(&status["practiceRefusal"]),
            config_locked: status["configLocked"].as_bool().unwrap_or(false),
            lifecycle_monitor: opt_str(&status["lifecycleMonitor"]),
            joystick_count: status["joystickCount"].as_i64().unwrap_or(0),
            robot_estop: status["robot"]["estop"].as_bool().unwrap_or(false),
            robot_brownout: status["robot"]["brownout"].as_bool().unwrap_or(false),
            robot_code_starting: status["robot"]["codeStarting"].as_bool().unwrap_or(false),
            robot_enabled: status["robot"]["enabled"].as_bool().unwrap_or(false),
            robot_has_code: status["robot"]["hasRobotCode"].as_bool().unwrap_or(false),
            practice_active: status["practice"]["active"].as_bool().unwrap_or(false),
            practice_phase: opt_str(&status["practice"]["phase"]),
            log_seq: status["logSeq"].as_u64().unwrap_or(0),
            last_event_seq: status["events"]
                .as_array()
                .and_then(|arr| arr.last())
                .and_then(|ev| ev["seq"].as_u64()),
            room_role: opt_str(&room["role"]),
            room_run_state: opt_str(&room["run"]["state"]),
            room_run_phase: opt_str(&room["run"]["phase"]),
            room_controls_locked: room["controlsLocked"].as_bool().unwrap_or(false),
            room_revision,
            op_modes_len: status["opModes"].as_array().map_or(0, Vec::len),
        }
    }
}

/// 稳态 `core://status` 节流器（纯逻辑，三平台可测）：
/// - 首次及任意控制 / 安全 / 连接 / 急停 / 练习赛 / 日志 / 事件 / 联机房间状态变化立即放行；
/// - 仅遥测读数或计时器推进的稳态按 `STATUS_EMIT_INTERVAL`（100ms ≈ 10Hz）放行。
#[derive(Default)]
pub struct StatusEmitThrottle {
    last_emitted_at: Option<Instant>,
    last_key: Option<StatusEmitKey>,
}

impl StatusEmitThrottle {
    pub fn should_emit(&mut self, status: &Value, now: Instant) -> bool {
        let key = StatusEmitKey::from_status(status);
        let state_changed = self.last_key.as_ref() != Some(&key);
        let interval_elapsed = self
            .last_emitted_at
            .map_or(true, |last| now.saturating_duration_since(last) >= STATUS_EMIT_INTERVAL);
        if state_changed || interval_elapsed {
            self.last_emitted_at = Some(now);
            self.last_key = Some(key);
            true
        } else {
            false
        }
    }
}

/// 手柄 JSON 推送去重门（纯逻辑，三平台可测）：载荷未变时跳过 50Hz FFI 往返；
/// 若生命周期边界把桥接层 `joystickCount` 清为 0 而本机仍有手柄，自动重推一次以恢复同步。
#[derive(Default)]
pub struct JoystickPushGate {
    last_pushed: Option<String>,
}

impl JoystickPushGate {
    pub fn should_push(&self, payload: &str, reported_count: Option<i64>) -> bool {
        if self.last_pushed.as_deref() != Some(payload) {
            return true;
        }
        reported_count == Some(0) && payload != "[]"
    }

    pub fn record_pushed(&mut self, payload: String) {
        self.last_pushed = Some(payload);
    }
}

/// One thread: reads gamepads, feeds the core, pokes the UI thread (always 50 Hz), and emits status
/// (~10 Hz steady-state, immediate on control/safety/comm/estop/practice/log changes). The core is idle
/// until the UI configures and starts it, so the pump simply reports whatever the core has. It never beats the heartbeat.
pub fn spawn_pump(app: AppHandle) {
    std::thread::Builder::new().name("ds-core-pump".into()).spawn(move || {
        let state = app.state::<AppState>();
        let mut gamepads = Gamepads::new();
        let mut emit_throttle = StatusEmitThrottle::default();
        let mut joystick_gate = JoystickPushGate::default();
        let mut last_reported_joystick_count: Option<i64> = None;
        loop {
            let joysticks = gamepads.snapshot();
            let push_needed = joystick_gate.should_push(&joysticks, last_reported_joystick_count);
            let (pushed_ok, status) = {
                let Ok(mut guard) = state.core.lock() else { std::thread::sleep(Duration::from_millis(20)); continue };
                match guard.as_mut() {
                    Some(core) => {
                        let pushed_ok = push_needed && core.push_joysticks(&joysticks) == 0;
                        (pushed_ok, core.poll_json())
                    }
                    None => (false, None),
                }
            };
            if pushed_ok {
                joystick_gate.record_pushed(joysticks);
            }
            if let Some(json) = status {
                let mut payload = serde_json::from_str::<Value>(&json)
                    .unwrap_or_else(|_| serde_json::json!({ "error": "bad status json" }));
                if let Value::Object(map) = &mut payload {
                    map.insert("team".into(), serde_json::json!(state.team.load(Ordering::Relaxed)));
                }
                last_reported_joystick_count = payload["joystickCount"].as_i64();
                // 心跳戳永远保持 50Hz，不受状态发射节流影响（绝不削弱 200ms 看门狗）。
                if state.pump_pokes_ui() {
                    poke_ui_thread(&app, &payload);
                }
                if emit_throttle.should_emit(&payload, Instant::now()) {
                    let _ = app.emit("core://status", payload);
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }).ok();
}

/// 在 UI 线程上戳一次心跳：带着驾驶状态让 webview 执行 `__MDS_UI_BEAT__(state)`（壳层注入的 shell_bridge.js）。
/// UI 线程还活着才会执行并经 `core_heartbeat` 打点；卡住则 eval 排队不执行，心跳停发。
fn poke_ui_thread(app: &AppHandle, status: &Value) {
    let Some(window) = app.get_webview_window("main") else { return };
    let beat = ui_beat_driving(status);
    let poke = format!(
        "window.__MDS_UI_BEAT__&&window.__MDS_UI_BEAT__({{enabled:{},practice:{},autonomous:{},mode:{},alliance:{}}})",
        beat.0, beat.1, beat.2, beat.3, beat.4
    );
    let _ = window.eval(&poke);
}

/// 心跳载荷里「驾驶中」的判定（poke_ui_thread 与测试共用）：已使能、单机 Practice 进行中，或联机房间的
/// 本机局次武装 / 进行中（`room.run.state` = armed / running）。联机武装倒数与过渡段里 `enabled` 与
/// `practice.active` 都是 false，漏掉它 shell_bridge.js 会按空闲处理，把输入框内 / 带修饰键的前台
/// Space / Return 放走（#200）。autonomous 只对已使能的 Autonomous 模式为真（与 stopAction 同真值表）。
/// 返回 (enabled, practice, autonomous, mode, alliance)。
pub fn ui_beat_driving(status: &Value) -> (bool, bool, bool, i64, i64) {
    let enabled = status["enabled"].as_bool().unwrap_or(false);
    let room_driving = matches!(status["room"]["run"]["state"].as_str(), Some("armed") | Some("running"));
    let practice = status["practice"]["active"].as_bool().unwrap_or(false) || room_driving;
    let autonomous = enabled && status["mode"].as_i64() == Some(2);
    (enabled, practice, autonomous, status["mode"].as_i64().unwrap_or(0), status["alliance"].as_i64().unwrap_or(0))
}

#[cfg(target_os = "macos")]
fn window_number(window: &tauri::WebviewWindow) -> Option<i64> {
    use std::ffi::{c_char, c_void, CString};
    extern "C" {
        fn sel_registerName(name: *const c_char) -> *const c_void;
        fn objc_msgSend(receiver: *mut c_void, sel: *const c_void) -> i64;
    }
    let ns_window = window.ns_window().ok()?;
    let selector = CString::new("windowNumber").ok()?;
    Some(unsafe { objc_msgSend(ns_window, sel_registerName(selector.as_ptr())) })
}

#[cfg(not(target_os = "macos"))]
fn window_number(_window: &tauri::WebviewWindow) -> Option<i64> {
    None
}

/// Dev-only smoke, driven inside the real app process the way the UI commands do. 只打回环目标
/// （`MDS_SMOKE_HOST` 须是 127.0.0.0/8、::1 或 localhost）：冒烟经回环探针豁免绕过全局停机门禁，
/// 不能被用来驱动真实机器人。冒烟线程扮演前端 UI 线程打心跳；窗口隐藏、泵线程不戳 UI 线程。
///   MDS_SMOKE=core  — no robot: watchdog / gate refusals / E-Stop latch / reset / lifecycle / stop
///                     (for hosts without the macOS simulator, CI, xvfb).
///   MDS_SMOKE=robot — with the roboRIO simulator at 127.0.0.1: adds enable reaching the robot, watchdog trip
///                     disabling it, E-Stop latched on the robot and cleared, stats.
/// Prints `MDS_SMOKE: PASS|FAIL <label>` lines and exits.
pub fn spawn_smoke(app: AppHandle) {
    let Ok(mode) = std::env::var("MDS_SMOKE") else { return };
    let mode = if mode == "core" { "core" } else { "robot" };
    std::thread::Builder::new().name("ds-core-smoke".into()).spawn(move || {
        let state = app.state::<AppState>();
        state.smoke_plays_frontend.store(true, Ordering::Relaxed);
        let mut failed = 0;
        let mut check = |ok: bool, label: String| {
            eprintln!("MDS_SMOKE: {} {label}", if ok { "PASS" } else { "FAIL" });
            if !ok { failed += 1; }
        };
        // MDS_SMOKE_HOST 指向模拟器所在主机（须为回环地址）。
        let host = std::env::var("MDS_SMOKE_HOST").unwrap_or_else(|_| "127.0.0.1".into());
        if !is_loopback_target(&host) {
            eprintln!("MDS_SMOKE: FAIL smoke host {host:?} is not a loopback target (MDS_SMOKE_HOST must be 127.0.0.0/8, ::1 or localhost)");
            std::process::exit(2);
        }
        let core = match state.core() {
            Ok(core) => core,
            Err(code) => { eprintln!("MDS_SMOKE: FAIL core alloc ({code})"); std::process::exit(2); }
        };
        // 显式的回环探针会话：桥接层只对「手动 IP 与对端都是回环」的目标豁免全局停机门禁。
        check(core.set_probe_session(true) == 0, "loopback probe session".into());
        check(core.configure(0, Some(&host), 0) == 0, format!("configure host={host}"));
        check(core.start() == 0, "start".into());
        // 等待但不打心跳。
        let settle = |secs: f64, until: &dyn Fn(&Value) -> bool| -> Value {
            let mut s = Value::Null;
            let started = Instant::now();
            while Instant::now() - started < Duration::from_secs_f64(secs) {
                s = core.status().unwrap_or(Value::Null);
                if until(&s) { break; }
                std::thread::sleep(Duration::from_millis(50));
            }
            s
        };
        // 等条件成立并连续保持 `hold` 秒，返回最后一次状态与是否等到。启动瞬间泵线程可能在冒烟线程关掉「戳」之前
        // 恰好戳出一两次真实心跳，页面加载完才执行：那会让看门狗先恢复、再重新触发。负载高的慢机器上这一下可能
        // 落在几秒之后，所以看的是「触发后保持住」，不是「某一拍读到触发」（实体 Linux 上实测到过一次后者被晃掉）。
        let settle_stable = |secs: f64, hold: f64, until: &dyn Fn(&Value) -> bool| -> (Value, bool) {
            let started = Instant::now();
            let mut held_since: Option<Instant> = None;
            let mut s = Value::Null;
            while Instant::now() - started < Duration::from_secs_f64(secs) {
                s = core.status().unwrap_or(Value::Null);
                held_since = if until(&s) { Some(held_since.unwrap_or_else(Instant::now)) } else { None };
                if held_since.is_some_and(|since| Instant::now() - since >= Duration::from_secs_f64(hold)) {
                    return (s, true);
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            (s, false)
        };
        // 冒烟线程在这里扮演前端 UI 线程。
        let beat = |secs: f64, until: &dyn Fn(&Value) -> bool| -> Value {
            let mut s = Value::Null;
            let started = Instant::now();
            while Instant::now() - started < Duration::from_secs_f64(secs) {
                core.heartbeat();
                s = core.status().unwrap_or(Value::Null);
                if until(&s) { break; }
                std::thread::sleep(Duration::from_millis(50));
            }
            s
        };
        let status_now = || core.status().unwrap_or(Value::Null);

        // ① 前端还没打点：壳层不代打心跳，看门狗按配置触发，使能被拒
        let mut status = settle(8.0, &|s| s["commState"] == "connected" || (mode == "core" && s["commState"] == "searching"));
        let connected = status["commState"] == "connected";
        check(connected || mode == "core", format!("connected host={}", status["host"]));
        let (_, tripped_and_held) = settle_stable(10.0, 0.5, &|s| s["watchdogTripped"] == true);
        check(tripped_and_held, "watchdog trips without front-end heartbeats and stays tripped for 0.5 s".into());
        check(core.set_control(true, false, 0, 0) == 0, "enable command".into());
        // 拒绝原因与 SafetyGate 同优先级：未连接排在看门狗之前
        let expected = if connected { "watchdogUnhealthy" } else { "notConnected" };
        status = settle(1.0, &|s| s["enableRefused"] == expected);
        check(status["enabled"] == false && status["enableRefused"] == expected,
              format!("enable refused while the watchdog is tripped: enableRefused={}", status["enableRefused"]));
        // ② 前端打点 → 恢复，但不自动使能
        status = beat(2.0, &|s| s["watchdogTripped"] == false);
        check(status["watchdogTripped"] == false, "watchdog recovers once the UI thread beats".into());
        check(status["enabled"] == false, "no automatic re-enable after recovery".into());
        // ③ 全局停机状态如实上报；回环探针豁免生效
        eprintln!("MDS_SMOKE: info globalStopState={} stopGateExempt={} lifecycleMonitor={}",
                  status["globalStopState"], status["stopGateExempt"], status["lifecycleMonitor"]);
        check(status["probeSession"] == true, "loopback probe session reported".into());
        if connected {
            // 豁免的三条件：显式探针会话 + 手动 IP 是回环 + 对端是回环
            check(status["stopGateExempt"] == true || status["globalStopReady"] == true,
                  format!("loopback probe exemption applies while connected (globalStopState={}, stopGateExempt={})", status["globalStopState"], status["stopGateExempt"]));
        } else {
            check(status["stopGateExempt"] == false, "no exemption without a connected loopback peer".into());
        }
        // ④ 使能：已连接则到达机器人，并核对运行态配置锁与维护操作锁；未连接则被门禁拒绝并给出原因码
        check(core.set_control(true, false, 0, 0) == 0, "enable command".into());
        if connected {
            status = beat(3.0, &|s| s["robot"]["enabled"] == true);
            check(status["robot"]["enabled"] == true, format!("robot enabled battery={}", status["batteryVoltage"]));
            check(status["enabled"] == true && status["configLocked"] == true, "runtime config lock while enabled".into());
            check(core.configure(0, Some(&host), 0) == -3, "configure refused with -3 while enabled".into());
            check(core.request(true, false) == -3, "maintenance request refused with -3 while enabled".into());
            check(core.practice_start(r#"{"autoTime":5,"teleopTime":5,"delayTime":1}"#) == -2, "practice start refused while enabled".into());
            // ⑤ 前端心跳停止（UI 线程冻结）：看门狗触发 → 桥接层失能，机器人不再收到使能；恢复后不自动使能
            status = settle(4.0, &|s| s["watchdogTripped"] == true);
            check(status["watchdogTripped"] == true && status["enabled"] == false, "watchdog trip disables".into());
            status = beat(2.0, &|s| s["robot"]["enabled"] == false && s["watchdogTripped"] == false);
            check(status["enabled"] == false, "still disabled after the watchdog recovers".into());
            check(status["robot"]["enabled"] == false, "robot sees disabled".into());
        } else {
            status = beat(2.0, &|s| s["enableRefused"] == "notConnected");
            check(status["enabled"] == false && status["enableRefused"] == "notConnected",
                  format!("enable refused: enableRefused={}", status["enableRefused"]));
        }
        // ⑥ 驾驶中全局 Space（壳层只读监听走同一条 FFI 入口）→ 锁存急停；重复的急停意图不复位
        if connected {
            check(core.set_control(true, false, 0, 0) == 0, "re-enable command".into());
            status = beat(3.0, &|s| s["enabled"] == true);
            check(status["enabled"] == true, "re-enabled".into());
            check(core.stop_key(StopKey::SPACE, StopSource::GLOBAL, false, false) == 1, "global Space handled while driving".into());
        } else {
            check(core.set_control(false, true, 0, 0) == 0, "estop command".into());
        }
        status = beat(2.0, &|s| s["estopLatched"] == true);
        check(status["estopLatched"] == true && status["enabled"] == false, "estop latched on DS".into());
        if connected {
            status = beat(3.0, &|s| s["robot"]["estop"] == true);
            check(status["robot"]["estop"] == true, "robot estop latched".into());
        }
        check(core.set_control(true, true, 0, 0) == 0, "repeated estop intent".into());
        status = status_now();
        check(status["estopLatched"] == true && status["enabled"] == false, "repeated estop intent neither resets nor enables".into());
        check(core.clear_estop() == 0, "estop reset command".into());
        if connected {
            status = beat(4.0, &|s| s["robot"]["estop"] == false && s["lossPercent"].is_number());
            check(status["robot"]["estop"] == false, "robot estop cleared".into());
            check(status["lossPercent"].is_number(), format!("stats loss={}", status["lossPercent"]));
        } else {
            status = beat(2.0, &|s| s["estopLatched"] == false);
            check(status["estopLatched"] == false, "estop cleared on DS".into());
        }
        // ⑦ 手柄线上恒为 6 槽：joystickCount 是真实手柄数
        check(core.push_joysticks("[]") == 0, "empty joystick snapshot accepted".into());
        status = status_now();
        check(status["joystickCount"] == 0, "joystickCount is the real stick count (wire slots are always 6)".into());
        // ⑧ 生命周期边界：关窗即失能，不等前端
        if connected {
            check(core.set_control(true, false, 0, 0) == 0, "enable before the lifecycle boundary".into());
            status = beat(3.0, &|s| s["enabled"] == true);
            check(status["enabled"] == true, "enabled before the lifecycle boundary".into());
            check(core.lifecycle_disable(Lifecycle::WINDOW_CLOSED) == 0, "lifecycle disable (window closed)".into());
            status = status_now();
            check(status["enabled"] == false, "lifecycle boundary disables".into());
        }
        // 诊断钩子：MDS_SMOKE_WINDOW_ID_FILE=<path> 时把窗口号写进去（给 screencapture -l 之类的外部截图用）
        if let Ok(path) = std::env::var("MDS_SMOKE_WINDOW_ID_FILE") {
            if let Some(window) = app.get_webview_window("main") {
                let (done_tx, done_rx) = std::sync::mpsc::channel();
                let task_window = window.clone();
                let _ = app.run_on_main_thread(move || {
                    let number = window_number(&task_window);
                    let _ = std::fs::write(&path, number.map(|value| value.to_string()).unwrap_or_default());
                    let _ = done_tx.send(number);
                });
                eprintln!("MDS_SMOKE: window number {:?}", done_rx.recv_timeout(Duration::from_secs(2)));
            }
        }
        // ⑨ 严格 CSP 下页面照常加载（真 webview 加载的是打包后的 dist 页面）。
        // 步骤 ①–⑧ 期间窗口保持隐藏以缩短上屏时间；直到这里验证真实 WKWebView 页面脚本与严格 CSP 时，
        // 才在不激活应用、不置顶、不跨桌面的前提下短暂显示在内建屏并回读核对，验完立刻隐藏。
        let mut window_shows = 0usize;
        let mut shown_at: Option<Instant> = None;
        if let Some(window) = app.get_webview_window("main") {
            let (show_tx, show_rx) = std::sync::mpsc::channel();
            let task_window = window.clone();
            let _ = app.run_on_main_thread(move || {
                let _ = show_tx.send(test_screen::show_window_without_activating(&task_window));
            });
            match show_rx.recv_timeout(Duration::from_secs(5)) {
                Ok(Ok(placement)) => {
                    window_shows = 1;
                    shown_at = Some(Instant::now());
                    eprintln!("MDS_SMOKE: show-for-webview {placement}");
                }
                Ok(Err(error)) => {
                    check(false, format!("smoke window placement before webview check failed: {error}"));
                }
                Err(error) => {
                    check(false, format!("smoke window show timed out on main thread: {error}"));
                }
            }
        }
        // 正向证据一：页面自己上报「已加载 + #root 已挂载」。反向证据：页面自身没有触发任何 CSP 违规。
        // 正向证据二：现注一段没有 nonce 的内联脚本必须被拦——证明 CSP 真的在生效
        // （Tauri 2 经响应头下发 CSP，页面里没有 meta 标签，光看「没有违规」是空洞的）。
        let state_during_webview = probe_native::main_window_state(&app);
        eprintln!("MDS_SMOKE: info page wait{state_during_webview}");
        let mut loaded = None;
        let started_waiting = Instant::now();
        while loaded.is_none() && started_waiting.elapsed() < Duration::from_secs(15) {
            loaded = state.page_loaded.lock().ok().and_then(|guard| guard.clone());
            if loaded.is_none() { std::thread::sleep(Duration::from_millis(100)); }
        }
        let missing = if loaded.is_some() { String::new() } else {
            format!("{}（页面脚本没有报回。窗口不在屏上时 WKWebView 不执行脚本：被别的窗口盖住，或当前桌面是全屏应用的空间。让内建屏的普通桌面可见后重跑）",
                    probe_native::main_window_state(&app))
        };
        check(loaded.as_ref().is_some_and(|(url, mounted)| *mounted && (url.starts_with("tauri://localhost") || url.starts_with("http://tauri.localhost"))),
              format!("page loads and mounts under the strict policy: {loaded:?}{missing}"));
        let page_violations = state.csp_violations.lock().map(|violations| violations.clone()).unwrap_or_default();
        check(page_violations.is_empty(),
              format!("no CSP violations from the page itself ({}): {}", page_violations.len(), page_violations.join(" | ")));
        if let Some(window) = app.get_webview_window("main") {
            let _ = window.eval("var probe=document.createElement('script');probe.textContent='window.__mds_csp_probe=1';document.head.appendChild(probe);");
        }
        std::thread::sleep(Duration::from_millis(800));
        let after = state.csp_violations.lock().map(|violations| violations.clone()).unwrap_or_default();
        // 没有 nonce 的内联 <script> 被 script-src-elem 拦下
        let blocked = after.len() == page_violations.len() + 1 && after.last().is_some_and(|line| line.starts_with("script-src"));
        check(blocked, format!("strict CSP is enforced: an ad-hoc inline script is blocked (violations now: {})", after.len()));
        let state_before_hide = probe_native::main_window_state(&app);
        let visible_ms = shown_at.map(|started| started.elapsed().as_millis()).unwrap_or(0);
        if let Some(window) = app.get_webview_window("main") {
            let (hide_tx, hide_rx) = std::sync::mpsc::channel();
            let task_window = window.clone();
            let _ = app.run_on_main_thread(move || {
                test_screen::hide_window(&task_window);
                let _ = hide_tx.send(());
            });
            let _ = hide_rx.recv_timeout(Duration::from_secs(2));
        }
        #[cfg(target_os = "macos")]
        {
            check(state_before_hide.contains("app active=false"),
                  format!("smoke window never activated the application ({state_before_hide})"));
            check(state_before_hide.contains("key=false"),
                  format!("smoke window never stole key focus ({state_before_hide})"));
        }
        eprintln!("MDS_SMOKE: metrics mode={mode} windowShows={window_shows} visibleMs={visible_ms}{state_before_hide}");
        // #437：DSCore 资源包必须真实加载到英文表，DSClient 经 tr() 输出的 UDP 网卡绑定日志在英文下是英文译文
        // 而不是回退中文键。脚本以 -AppleLanguages "(en)" 启动冒烟，正向断言不依赖本机系统语言，Release 同样有效。
        let status_end = status_now();
        let end_logs: Vec<&str> = status_end["logs"].as_array()
            .map(|a| a.iter().filter_map(|v| v.as_str()).collect())
            .unwrap_or_default();
        let route_log = end_logs.iter().find(|line| line.starts_with("UDP robot direct route:")).copied();
        check(route_log.is_some_and(|line| line.contains(" → interface ") && line.contains(" (index ")),
              format!("DSCore English resource bundle loaded (UDP route log translated in English: {route_log:?})"));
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

/// 诊断探针（`MDS_PROBE=ui-liveness`）：量「窗口不可见 / 不在前台 / 被遮挡时 UI 线程心跳还在不在」。
///
/// 正常运行路径（泵线程戳 UI 线程，没有别人打点），不连机器人（回环探针豁免）。依次把主窗口置于各种状态，
/// 每种状态采样 3 秒，打印看门狗触发的样本数，以及窗口当时真实的可见 / 关键 / 应用活跃状态。末尾的阳性对照让泵
/// 停止戳，看门狗必须触发——每份日志都自证这套量具是灵的。结果写进 ADR-0021 的已知边界；任何人都可以在自己的
/// 机器上重跑。某种状态下 `tripped` 不是 0，就说明那种状态下前端心跳会停、机器人会被失能。
///
/// 「应用不在前台」用的是系统自然产生的状态：从终端直接启动时应用不会被激活（基线打印 `app active=false`）。
/// 进程没法可靠地让自己退出前台（macOS 14+ 的协同激活策略下 `deactivate` 可以被忽略），所以遮挡阶段排在任何
/// `set_focus()` 之前量。
pub fn spawn_ui_liveness_probe(app: AppHandle) {
    let probe_mode = std::env::var("MDS_PROBE").ok();
    if probe_mode.as_deref() == Some("webview-smoke") {
        // 无固定端口占用的真实 WKWebView 壳层校验：不启动 DSClient，只走与 MDS_SMOKE 步骤 ⑨ 相同的
        // 非激活落屏显示、页面加载、严格 CSP 拦截、非抢焦核对与立即隐藏。不可替代 core/robot 全量冒烟。
        std::thread::Builder::new().name("ds-webview-smoke-probe".into()).spawn(move || {
            let state = app.state::<AppState>();
            let mut failed = 0usize;
            let mut check = |ok: bool, label: String| {
                eprintln!("MDS_PROBE_WEBVIEW: {} {label}", if ok { "PASS" } else { "FAIL" });
                if !ok { failed += 1; }
            };
            let mut window_shows = 0usize;
            let mut shown_at: Option<Instant> = None;
            if let Some(window) = app.get_webview_window("main") {
                let (show_tx, show_rx) = std::sync::mpsc::channel();
                let task_window = window.clone();
                let _ = app.run_on_main_thread(move || {
                    let _ = show_tx.send(test_screen::show_window_without_activating(&task_window));
                });
                match show_rx.recv_timeout(Duration::from_secs(5)) {
                    Ok(Ok(placement)) => {
                        window_shows = 1;
                        shown_at = Some(Instant::now());
                        eprintln!("MDS_PROBE_WEBVIEW: show-for-webview {placement}");
                    }
                    Ok(Err(error)) => check(false, format!("window placement failed: {error}")),
                    Err(error) => check(false, format!("window show timed out: {error}")),
                }
            }
            let mut loaded = None;
            let started = Instant::now();
            while loaded.is_none() && started.elapsed() < Duration::from_secs(15) {
                loaded = state.page_loaded.lock().ok().and_then(|guard| guard.clone());
                if loaded.is_none() { std::thread::sleep(Duration::from_millis(100)); }
            }
            check(loaded.as_ref().is_some_and(|(url, mounted)| *mounted && (url.starts_with("tauri://localhost") || url.starts_with("http://tauri.localhost"))),
                  format!("page loads and mounts under strict CSP: {loaded:?}"));
            let page_violations = state.csp_violations.lock().map(|v| v.clone()).unwrap_or_default();
            check(page_violations.is_empty(), format!("no CSP violations from page itself ({})", page_violations.len()));
            if let Some(window) = app.get_webview_window("main") {
                let _ = window.eval("var probe=document.createElement('script');probe.textContent='window.__mds_csp_probe=1';document.head.appendChild(probe);");
            }
            std::thread::sleep(Duration::from_millis(800));
            let after = state.csp_violations.lock().map(|v| v.clone()).unwrap_or_default();
            let blocked = after.len() == page_violations.len() + 1 && after.last().is_some_and(|l| l.starts_with("script-src"));
            check(blocked, format!("strict CSP blocks ad-hoc inline script (violations: {})", after.len()));
            let state_before_hide = probe_native::main_window_state(&app);
            let visible_ms = shown_at.map(|s| s.elapsed().as_millis()).unwrap_or(0);
            if let Some(window) = app.get_webview_window("main") {
                let (hide_tx, hide_rx) = std::sync::mpsc::channel();
                let task_window = window.clone();
                let _ = app.run_on_main_thread(move || {
                    test_screen::hide_window(&task_window);
                    let _ = hide_tx.send(());
                });
                let _ = hide_rx.recv_timeout(Duration::from_secs(2));
            }
            #[cfg(target_os = "macos")]
            {
                check(state_before_hide.contains("app active=false"),
                      format!("webview probe never activated app ({state_before_hide})"));
                check(state_before_hide.contains("key=false"),
                      format!("webview probe never stole key focus ({state_before_hide})"));
            }
            eprintln!("MDS_PROBE_WEBVIEW: metrics windowShows={window_shows} visibleMs={visible_ms}{state_before_hide}");
            eprintln!("MDS_PROBE_WEBVIEW: {}", if failed == 0 { "ALL PASS".to_string() } else { format!("{failed} FAILED") });
            std::process::exit(if failed == 0 { 0 } else { 1 });
        }).ok();
        return;
    }
    if probe_mode.as_deref() != Some("ui-liveness") {
        return;
    }
    std::thread::Builder::new().name("ds-ui-liveness-probe".into()).spawn(move || {
        use tauri::{PhysicalPosition, PhysicalSize, WebviewUrl, WebviewWindow, WebviewWindowBuilder};
        let state = app.state::<AppState>();
        let Some(core) = state.core().ok() else { return };
        let _ = core.set_probe_session(true);
        let _ = core.configure(0, Some("127.0.0.1"), 0);
        let _ = core.start();
        let window = app.get_webview_window("main");
        let sample = |label: &str, setup: &dyn Fn()| {
            setup();
            std::thread::sleep(Duration::from_millis(400));
            let mut tripped = 0;
            let mut samples = 0;
            let started = Instant::now();
            while started.elapsed() < Duration::from_secs(3) {
                if let Some(status) = core.status() {
                    samples += 1;
                    if status["watchdogTripped"].as_bool() == Some(true) { tripped += 1; }
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            eprintln!("MDS_PROBE: {label}: watchdog tripped in {tripped}/{samples} samples{}",
                      probe_native::main_window_state(&app));
        };
        sample("visible (baseline)", &|| {});
        if let Some(window) = window.as_ref() {
            // 遮挡物是本进程里一个不透明的空白窗口（不注入壳层脚本，不会打点）：不借用别的应用，也不动它的窗口。
            let cover = (|| -> Option<WebviewWindow> {
                let (PhysicalPosition { x, y }, PhysicalSize { width, height }) =
                    (window.outer_position().ok()?, window.outer_size().ok()?);
                let scale = window.scale_factor().ok()?;
                let url: tauri::Url = "about:blank".parse().ok()?;
                Some(WebviewWindowBuilder::new(&app, "probe-cover", WebviewUrl::External(url))
                    .title("MDS probe cover")
                    .decorations(false)
                    .resizable(false)
                    .focused(false)
                    .skip_taskbar(true)
                    .visible(false)
                    .always_on_top(true) // 主窗口在探针/冒烟模式下置顶：遮挡窗必须更高才能真盖住
                    .position(x as f64 / scale - 2.0, y as f64 / scale - 2.0)
                    .inner_size(width as f64 / scale + 4.0, height as f64 / scale + 4.0)
                    .build()
                    .ok()?)
            })();
            sample("covered by an opaque window", &|| {
                if let Some(cover) = cover.as_ref() { let _ = cover.show(); }
            });
            sample("cover removed", &|| {
                if let Some(cover) = cover.as_ref() { let _ = cover.close(); }
            });
            sample("hidden (window.hide)", &|| { let _ = window.hide(); });
            sample("shown again", &|| { let _ = window.show(); let _ = window.set_focus(); });
            sample("minimized", &|| { let _ = window.minimize(); });
            sample("restored", &|| { let _ = window.unminimize(); let _ = window.show(); let _ = window.set_focus(); });
        }
        // 阳性对照：泵停止戳 = 没有任何人打心跳，看门狗必须触发。
        sample("control: UI pokes suppressed (watchdog must trip)", &|| {
            state.smoke_plays_frontend.store(true, Ordering::Relaxed);
        });
        let _ = core.stop();
        let _ = std::process::exit(0);
    }).ok();
}

/// 探针与冒烟用的原生状态读取，派发到主线程（AppKit 的主线程检查会拦别的线程），macOS 之外为空实现。
mod probe_native {
    #[cfg(target_os = "macos")]
    type Object = *mut std::ffi::c_void;
    #[cfg(target_os = "macos")]
    type Selector = *const std::ffi::c_void;

    #[cfg(target_os = "macos")]
    #[link(name = "AppKit", kind = "framework")]
    extern "C" {
        static NSApp: Object;
        fn objc_msgSend(receiver: Object, selector: Selector) -> i64;
        fn sel_registerName(name: *const std::ffi::c_char) -> Selector;
    }

    /// 无参消息（返回标量：位掩码或 BOOL）。只能在主线程上调。
    #[cfg(target_os = "macos")]
    unsafe fn send(receiver: Object, name: &str) -> i64 {
        let name = std::ffi::CString::new(name).expect("selector without NUL");
        objc_msgSend(receiver, sel_registerName(name.as_ptr()))
    }

    /// 只能在主线程上调。
    #[cfg(target_os = "macos")]
    fn window_state(window: Option<Object>) -> String {
        let Some(window) = window.filter(|window| !window.is_null()) else { return String::new() };
        // SAFETY: 三个都是无参的消息；地址来自 Tauri 的 ns_window()，主窗口存活期间有效。
        let (visible, key, active, policy) = unsafe {
            (send(window, "occlusionState") & 0b10 != 0, send(window, "isKeyWindow") != 0, send(NSApp, "isActive") != 0, send(NSApp, "activationPolicy"))
        };
        format!(" [window visible={visible} key={key} app active={active} policy={policy}]")
    }

    /// 主窗口此刻的状态：WindowServer 是否认为它可见（NSWindowOcclusionStateVisible）、是否关键窗口、应用是否活跃。
    /// 取句柄和读状态都在主线程上做；主线程卡死就读不到——如实标注，不干等。
    #[cfg(target_os = "macos")]
    pub fn main_window_state(app: &tauri::AppHandle) -> String {
        use tauri::Manager;
        let (tx, rx) = std::sync::mpsc::channel();
        let task_app = app.clone();
        let sent = app.run_on_main_thread(move || {
            let native = task_app.get_webview_window("main").and_then(|window| window.ns_window().ok());
            let _ = tx.send(window_state(native));
        });
        let state = sent.ok().and_then(|_| rx.recv_timeout(std::time::Duration::from_secs(1)).ok());
        state.unwrap_or_else(|| " [window state unavailable: the main thread did not answer within 1s]".to_string())
    }

    #[cfg(not(target_os = "macos"))]
    pub fn main_window_state(_app: &tauri::AppHandle) -> String {
        String::new()
    }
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
        let _ = window.set_size(tauri::LogicalSize::new(1100.0, 720.0));
        let window_for_task = window.clone();
        let (screen_tx, screen_rx) = std::sync::mpsc::channel();
        let placement = (|| -> Result<String, String> {
            window.app_handle().run_on_main_thread(move || {
                test_screen::prepare_non_activating_test_app();
                let verified = test_screen::place_and_verify(&window_for_task)
                    .and_then(|_| test_screen::show_window_without_activating(&window_for_task));
                let _ = screen_tx.send(verified);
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
