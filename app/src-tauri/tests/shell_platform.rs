//! Tauri 壳的平台胶水回归（ADR-0020）：FFI 常量与桥接层对齐、键码映射、Windows 消息分类、
//! Rust ↔ Swift 的新 C ABI 入口往返、macOS 生命周期观察者真的会被系统通知触发。
//!
//! 需要 `swift build --product DSCoreFFI` 已在 `<repo>/.build/<debug|release>` 生成动态库
//! （build.rs 的链接与 rpath 指向那里）。
#![allow(non_snake_case)]

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use matchsticks_driver_station_lib::core::is_loopback_target;
use matchsticks_driver_station_lib::ffi::{Core, Lifecycle, LifecycleMonitor, StopKey, StopSource, GLOBAL_STOP};

fn manifest_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn read(relative: &str) -> String {
    let path = manifest_dir().join(relative);
    std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()))
}

fn bool_field(status: &serde_json::Value, name: &str) -> bool {
    status[name].as_bool().unwrap_or_else(|| panic!("status field {name} is not a bool: {status}"))
}

/// 等到条件成立或超时。
fn wait_until(timeout: Duration, mut condition: impl FnMut() -> bool) -> bool {
    let started = Instant::now();
    while !condition() {
        if started.elapsed() > timeout {
            return false;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    true
}

// MARK: FFI 常量与 CoreBridge 对齐

#[test]
fn ffi_enum_values_match_the_swift_bridge() {
    assert_eq!(StopKey::SPACE, 1);
    assert_eq!(StopKey::ENTER, 2);
    assert_eq!(StopKey::BACKSPACE, 3);
    assert_eq!(StopSource::FOREGROUND, 0);
    assert_eq!(StopSource::GLOBAL, 1);
    assert_eq!(GLOBAL_STOP::READY, 0);
    assert_eq!(GLOBAL_STOP::PERMISSION_REQUIRED, 1);
    assert_eq!(GLOBAL_STOP::LISTENER_UNAVAILABLE, 2);
    assert_eq!(GLOBAL_STOP::SECURE_INPUT, 3);
    assert_eq!(GLOBAL_STOP::NOT_SUPPORTED, 4);
    assert_eq!(GLOBAL_STOP::NOT_REPORTED, 5);
    assert_eq!(Lifecycle::APP_QUIT, 0);
    assert_eq!(Lifecycle::SYSTEM_SLEEP, 1);
    assert_eq!(Lifecycle::SCREEN_LOCKED, 2);
    assert_eq!(Lifecycle::USER_SWITCH, 3);
    assert_eq!(Lifecycle::DISPLAY_SLEEP, 4);
    assert_eq!(Lifecycle::WINDOW_CLOSED, 5);
    assert_eq!(LifecycleMonitor::ACTIVE, 0);
    assert_eq!(LifecycleMonitor::UNAVAILABLE, 1);
    // 与 Sources/DSCoreFFI/CoreBridge.swift 的 rawValue 逐项对齐；改任何一侧都会在这里红。
    let swift = read("../../Sources/DSCoreFFI/CoreBridge.swift");
    let block = |declaration: &str, end: &str| -> String {
        let start = swift.find(declaration).unwrap_or_else(|| panic!("CoreBridge.swift 缺 {declaration}"));
        let end = swift[start..].find(end).expect("enum block end");
        swift[start..start + end].to_string()
    };
    let global_stop = block("public enum GlobalStopState", "public var name: String");
    for (name, value) in [("ready", 0), ("permissionRequired", 1), ("listenerUnavailable", 2), ("secureInput", 3),
                          ("notSupported", 4), ("notReported", 5)] {
        assert!(global_stop.contains(&format!("case {name} = {value}")), "GlobalStopState.{name} 的 rawValue 不是 {value}：\n{global_stop}");
    }
    assert_eq!(global_stop.matches("case ").count(), 6, "GlobalStopState 新增了值：同步 ffi::GLOBAL_STOP 与 CoreBridgeSafetyTests");
    for (name, value) in [("appQuit", 0), ("systemSleep", 1), ("screenLocked", 2), ("userSwitch", 3),
                          ("displaySleep", 4), ("windowClosed", 5)] {
        assert!(block("public enum LifecycleReason", "public var name: String").contains(&format!("{name} = {value}")));
    }
    assert!(block("public enum LifecycleMonitorState", "public init(").contains("case active = 0, unavailable = 1"));
    assert!(block("public enum StopKey:", "public enum StopKeySource").contains("case space = 1, enter = 2, backspace = 3"));
    assert!(block("public enum StopKeySource:", "public enum StopKeyAction").contains("case foreground = 0, global = 1"));
}

// MARK: 键码映射

#[test]
fn key_codes_map_to_stop_keys() {
    use matchsticks_driver_station_lib::stop_keys::{
        stop_key_from_mac_virtual_key, stop_key_from_windows_vk, stop_key_from_x11_keysym,
    };
    // macOS 虚拟键码：与原生 Shortcuts.swift 相同的 49 / 36 / 76 / 51
    assert_eq!(stop_key_from_mac_virtual_key(49), Some(StopKey::SPACE));
    assert_eq!(stop_key_from_mac_virtual_key(36), Some(StopKey::ENTER));
    assert_eq!(stop_key_from_mac_virtual_key(76), Some(StopKey::ENTER), "小键盘 Enter");
    assert_eq!(stop_key_from_mac_virtual_key(51), Some(StopKey::BACKSPACE));
    assert_eq!(stop_key_from_mac_virtual_key(53), None, "Esc 不是停机键");
    assert_eq!(stop_key_from_mac_virtual_key(48), None, "Tab 不是停机键");
    assert_eq!(stop_key_from_mac_virtual_key(0), None);
    assert_eq!(stop_key_from_mac_virtual_key(u16::MAX), None);
    // Windows 虚拟键码
    assert_eq!(stop_key_from_windows_vk(0x20), Some(StopKey::SPACE));
    assert_eq!(stop_key_from_windows_vk(0x0D), Some(StopKey::ENTER));
    assert_eq!(stop_key_from_windows_vk(0x08), Some(StopKey::BACKSPACE));
    assert_eq!(stop_key_from_windows_vk(0x1B), None, "VK_ESCAPE 不是停机键");
    assert_eq!(stop_key_from_windows_vk(0x09), None, "VK_TAB 不是停机键");
    assert_eq!(stop_key_from_windows_vk(0x0A), None, "VK_LINEFEED 不算 Enter");
    assert_eq!(stop_key_from_windows_vk(u32::MAX), None);
    // X11 keysym
    assert_eq!(stop_key_from_x11_keysym(0x20), Some(StopKey::SPACE));
    assert_eq!(stop_key_from_x11_keysym(0xFF0D), Some(StopKey::ENTER));
    assert_eq!(stop_key_from_x11_keysym(0xFF8D), Some(StopKey::ENTER), "XK_KP_Enter");
    assert_eq!(stop_key_from_x11_keysym(0xFF08), Some(StopKey::BACKSPACE));
    assert_eq!(stop_key_from_x11_keysym(0xFF1B), None, "XK_Escape 不是停机键");
    assert_eq!(stop_key_from_x11_keysym(0x0920), None, "带 Ctrl 位的 keysym 不算停机键（修饰键由后端裁决）");
    assert_eq!(stop_key_from_x11_keysym(0xFF09), None, "XK_Tab 不是停机键");
}

// MARK: Windows 消息分类（纯函数，任何平台都能跑）

#[test]
fn windows_lifecycle_messages_map_to_reasons() {
    use matchsticks_driver_station_lib::lifecycle::windows_message_reason as reason;
    // WM_POWERBROADCAST(0x218) + PBT_APMSUSPEND(4)
    assert_eq!(reason(0x218, 0x4), Some(Lifecycle::SYSTEM_SLEEP));
    // PBT_APMRESUMEAUTOMATIC(18) / PBT_APMRESUMESUSPEND(7) / PBT_APMPOWERSTATUSCHANGE(10)：醒来与电池状态都不是边界
    assert_eq!(reason(0x218, 0x12), None);
    assert_eq!(reason(0x218, 0x7), None);
    assert_eq!(reason(0x218, 0xA), None);
    // WM_WTSSESSION_CHANGE(0x2B1) + WTS_SESSION_LOCK(7)
    assert_eq!(reason(0x2B1, 0x7), Some(Lifecycle::SCREEN_LOCKED));
    // WTS_SESSION_LOGOFF(6) / WTS_CONSOLE_DISCONNECT(3) / WTS_REMOTE_DISCONNECT(4)
    assert_eq!(reason(0x2B1, 0x6), Some(Lifecycle::USER_SWITCH));
    assert_eq!(reason(0x2B1, 0x3), Some(Lifecycle::USER_SWITCH));
    assert_eq!(reason(0x2B1, 0x4), Some(Lifecycle::USER_SWITCH));
    // WTS_SESSION_UNLOCK(8) / WTS_SESSION_LOGON(5) / WTS_SESSION_REMOTE_CONNECT(1) / CONSOLE_CONNECT(2)：回来不是边界
    assert_eq!(reason(0x2B1, 0x8), None);
    assert_eq!(reason(0x2B1, 0x5), None);
    assert_eq!(reason(0x2B1, 0x1), None);
    assert_eq!(reason(0x2B1, 0x2), None);
    assert_eq!(reason(0x218, 0x1), None);
    assert_eq!(reason(0x2B1, 0x99), None);
    assert_eq!(reason(0x10, 0x4), None, "别的消息带同样的 wparam 不算");
}

// MARK: Rust ↔ Swift：新的 C ABI 入口

#[test]
fn bridge_reports_the_shell_state_and_refuses_enabling_when_the_listener_is_not_ready() {
    let core = Core::new().expect("ds_core_new");
    let initial = core.status().expect("status json");
    assert_eq!(initial["globalStopState"], "notReported", "壳层还没上报时如实记为 notReported");
    assert_eq!(bool_field(&initial, "globalStopReady"), false);
    assert_eq!(bool_field(&initial, "canEnable"), false);
    assert_eq!(bool_field(&initial, "canStartPractice"), false);

    assert_eq!(core.set_global_stop_state(GLOBAL_STOP::PERMISSION_REQUIRED), 0);
    let status = core.status().expect("status json");
    assert_eq!(status["globalStopState"], "permissionRequired");
    assert_eq!(status["enableRefusal"], "notConnected", "未连接排在全局停机之前（与 SafetyGate 同优先级）");
    assert_eq!(core.set_global_stop_state(99), -2, "未知状态返回 -2");
    assert_eq!(core.set_lifecycle_monitor(LifecycleMonitor::ACTIVE), 0);
    assert_eq!(core.set_lifecycle_monitor(99), -2);
    assert_eq!(core.status().expect("status json")["lifecycleMonitor"], "active");
    assert_eq!(core.set_lifecycle_monitor(LifecycleMonitor::UNAVAILABLE), 0);
    assert_eq!(core.status().expect("status json")["lifecycleMonitor"], "unavailable");
}

#[test]
fn stop_keys_and_explicit_actions_travel_through_the_abi() {
    let core = Core::new().expect("ds_core_new");
    // 空闲时的全局 Space 属于别的应用：后端忽略，返回 0；参数错返回 -2
    assert_eq!(core.stop_key(StopKey::SPACE, StopSource::GLOBAL, false, false), 0);
    assert_eq!(core.stop_key(99, StopSource::GLOBAL, false, false), -2);
    assert_eq!(core.stop_key(StopKey::SPACE, 7, false, false), -2);
    assert_eq!(bool_field(&core.status().expect("status json"), "estopLatched"), false, "被忽略的停机键不锁存");
    // 前台 Space（无输入焦点）是本地急停快捷键
    assert_eq!(core.stop_key(StopKey::SPACE, StopSource::FOREGROUND, false, false), 1);
    let status = core.status().expect("status json");
    assert_eq!(bool_field(&status, "estopLatched"), true);
    assert_eq!(bool_field(&status, "enabled"), false);
    assert_eq!(status["enableRefusal"], "estopLatched");
    // 只有显式复位清锁存
    assert_eq!(core.clear_estop(), 0);
    assert_eq!(bool_field(&core.status().expect("status json"), "estopLatched"), false);
    assert_eq!(core.trigger_estop(), 0);
    assert_eq!(core.trigger_disable(), 0);
    assert_eq!(core.trigger_autonomous_stop(), 0);
    assert_eq!(core.clear_estop(), 0);
    for reason in [Lifecycle::APP_QUIT, Lifecycle::SYSTEM_SLEEP, Lifecycle::SCREEN_LOCKED,
                   Lifecycle::USER_SWITCH, Lifecycle::DISPLAY_SLEEP, Lifecycle::WINDOW_CLOSED] {
        assert_eq!(core.lifecycle_disable(reason), 0);
        assert_eq!(bool_field(&core.status().expect("status json"), "enabled"), false);
    }
    assert_eq!(core.lifecycle_disable(99), -2);
    assert_eq!(core.set_probe_session(true), 0);
    assert_eq!(core.set_probe_session(false), 0);
    assert_eq!(bool_field(&core.status().expect("status json"), "probeSession"), false);
}

#[test]
fn version_reports_the_safety_parity_abi() {
    let core = Core::new().expect("ds_core_new");
    let _ = core;
    assert_eq!(Core::version(), "0.2.0-ffi.0");
}

// macOS 生命周期观察者的端到端用例在 tests/lifecycle_macos.rs（自带 main：观察者必须注册在主线程、
// 主运行循环必须在转，libtest 的工作线程上分布式通知不会投递）。

// MARK: 冒烟目标（与 shell_safety 同一判定，这里只钉边界）

#[test]
fn loopback_guard_edge_cases() {
    assert!(is_loopback_target("127.0.0.1"));
    assert!(!is_loopback_target("10.0.0.5"));
    assert!(!is_loopback_target("127.0.0.1.5"), "五段不是 IPv4");
    assert!(!is_loopback_target("127.000.000.001"), "前导零的写法不认（浏览器 / 解析器口径不一）");
}

#[test]
fn wait_helper_times_out() {
    assert!(!wait_until(Duration::from_millis(30), || false));
    assert!(wait_until(Duration::from_secs(1), || true));
}

// MARK: 泵线程的 UI 线程戳必须默认开启

#[test]
fn pump_pokes_the_ui_thread_by_default() {
    use matchsticks_driver_station_lib::core::AppState;
    let state = AppState::default();
    assert!(state.pump_pokes_ui(), "正常运行时泵线程必须在 UI 线程上戳心跳：没有别的人会打点，看门狗会永远触发");
    state.smoke_plays_frontend.store(true, std::sync::atomic::Ordering::Relaxed);
    assert!(!state.pump_pokes_ui(), "冒烟线程扮演前端时泵线程让位，否则造不出「前端心跳停止」");
    state.smoke_plays_frontend.store(false, std::sync::atomic::Ordering::Relaxed);
    assert!(state.pump_pokes_ui());
}

#[test]
fn pump_reads_the_poke_decision_from_the_default_on_switch() {
    // 源码守卫：泵线程里的戳必须经 pump_pokes_ui()（默认 true），不得再读别的开关。
    let core = read("src/core.rs");
    let start = core.find("pub fn spawn_pump").expect("spawn_pump");
    let end = core[start..].find("pub fn spawn_smoke").expect("spawn_smoke");
    let pump = &core[start..start + end];
    assert!(pump.contains("if state.pump_pokes_ui() {"), "泵线程须经 pump_pokes_ui() 决定是否戳：\n{pump}");
    // poke_ui_thread 是执行戳的函数名；这里禁的是读/写那个默认关闭的旧字段。
    assert!(!pump.contains("poke_ui."), "不得读/写已废弃的 poke_ui 字段（它默认关闭，曾让正常路径完全不戳）");
}

// MARK: Linux：Wayland 上绝不误报就绪（红线）

#[test]
fn linux_global_stop_never_listens_on_wayland() {
    use matchsticks_driver_station_lib::stop_keys::linux_session_decision as decide;
    let wayland = Err("Wayland sessions cannot observe keys globally");
    // 明示的 Wayland 会话
    assert_eq!(decide(Some("wayland"), None, None), wayland, "XDG_SESSION_TYPE=wayland");
    assert_eq!(decide(Some("wayland"), Some("wayland-0"), Some(":0")), wayland,
               "Wayland 会话里也有 XWayland 的 DISPLAY：XWayland 只看得到 X 客户端的按键");
    // 没写会话类型但设了 WAYLAND_DISPLAY：这是 Wayland 会话 + XWayland，连上也不代表全局
    assert_eq!(decide(None, Some("wayland-0"), Some(":0")), wayland,
               "缺 XDG_SESSION_TYPE 时不得把 XWayland 当成全局监听");
    // 明示的 X11 会话才监听
    assert_eq!(decide(Some("x11"), None, Some(":0")), Ok(()));
    assert_eq!(decide(None, None, Some(":0")), Ok(()), "纯 X11 会话（没有 WAYLAND_DISPLAY）");
    // 没有显示服务器：无处监听
    assert!(decide(Some("tty"), None, None).is_err(), "没有 DISPLAY 就没有可监听的事件源");
    assert!(decide(None, None, None).is_err());
}
