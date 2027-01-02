//! Tauri 壳的平台胶水回归（ADR-0021）：FFI 常量与桥接层对齐、键码映射、Windows 消息分类、
//! Rust ↔ Swift 的新 C ABI 入口往返、macOS 生命周期观察者真的会被系统通知触发。
//!
//! 需要 `swift build --product DSCoreFFI` 已在 `<repo>/.build/<debug|release>` 生成动态库
//! （build.rs 的链接与 rpath 指向那里）。
#![allow(non_snake_case)]

use std::path::PathBuf;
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

// MARK: X11：普通按键只查缓存，键盘映射只在 MappingNotify 时重载（审计 follow-up P2）

#[test]
fn x11_ordinary_keys_hit_the_cache_and_never_reload_the_keymap() {
    use matchsticks_driver_station_lib::stop_keys::{KeyLookup, StopKeyTable};
    // 标准 pc105 布局的最小片段（keycode 从 8 起、每键 1 层）：38 = a、56 = b、23 = Tab、9 = Esc、
    // 65 = space、36 = Return、22 = BackSpace
    let keysym = |keycode: u8| -> u32 {
        match keycode {
            23 => 0xFF09, 22 => 0xFF08, 36 => 0xFF0D, 65 => 0x20, 9 => 0xFF1B,
            38 => 0x61, 56 => 0x62, _ => 0,
        }
    };
    let mut table = StopKeyTable::new(8, 1, (8..250).map(keysym).collect()).expect("key table");
    for keycode in [38u8, 56, 23, 38, 56, 23, 9] {
        assert_eq!(table.lookup(keycode), KeyLookup::NotStopKey, "keycode {keycode} 不是停机键");
    }
    assert_eq!(table.reloads(), 0, "连续查普通键 a / b / Tab：重载次数必须是 0（每一次重载都是一趟同步 X11 IPC）");
    assert!(table.cached_keycodes() >= 4, "普通键的查询结果必须留在缓存里");
    assert_eq!(table.lookup(65), KeyLookup::StopKey(StopKey::SPACE));
    assert_eq!(table.lookup(36), KeyLookup::StopKey(StopKey::ENTER));
    assert_eq!(table.lookup(22), KeyLookup::StopKey(StopKey::BACKSPACE));
    // 越界的 keycode：按非停机键丢弃；反复出现也不重载
    for _ in 0..5 {
        assert_eq!(table.lookup(250), KeyLookup::NotStopKey, "keycode 250 超出表的范围");
        assert_eq!(table.lookup(7), KeyLookup::NotStopKey, "keycode 7 在表之前");
    }
    assert_eq!(table.reloads(), 0, "越界的 keycode 不得触发重载");
    // 只有显式的 MappingNotify 才换表
    let remapped = |keycode: u8| -> u32 { if keycode == 38 { 0x20 } else { keysym(keycode) } };
    table.reload(1, (8..250).map(remapped).collect()).expect("reload");
    assert_eq!(table.reloads(), 1);
    assert_eq!(table.cached_keycodes(), 0, "换表后旧缓存作废");
    assert_eq!(table.lookup(38), KeyLookup::StopKey(StopKey::SPACE), "换表后 a 键变成空格");
    assert_eq!(table.lookup(56), KeyLookup::NotStopKey);
    assert_eq!(table.reloads(), 1, "换表之后的查询不再重载");
    // 多层键（Shift 层）：任一层是停机键才算停机键
    let mut layered = StopKeyTable::new(8, 2, vec![0x31, 0x21, 0x0, 0x20]).expect("layered table");
    assert_eq!(layered.lookup(8), KeyLookup::NotStopKey);
    assert_eq!(layered.lookup(9), KeyLookup::StopKey(StopKey::SPACE));
    assert_eq!(layered.reloads(), 0);
    assert!(StopKeyTable::new(8, 0, Vec::new()).is_err(), "每键 0 层的表不合法");
    assert!(StopKeyTable::new(8, 2, vec![0x61]).is_err(), "层数对不上的表不合法");
}

#[test]
fn x11_raw_key_events_are_subscribed_on_all_devices_and_deduplicated_by_hierarchy() {
    use matchsticks_driver_station_lib::stop_keys::X11_RAW_KEY_DEVICES;
    // XInput2.h：XIAllDevices = 0（主设备 + 从设备）、XIAllMasterDevices = 1（只有主设备）。
    // 只订阅主设备时，被客户端从主设备上摘下来的键盘（xinput float、部分 KVM 与输入共享工具）没有主设备，
    // 它的后台停机键就收不到（Issue #148）。所以订阅所有设备：一次物理按键会从从设备、主设备各来一条，
    // 从设备那份由层级过滤丢掉（X11Hierarchy，见下）。
    assert_eq!(X11_RAW_KEY_DEVICES, 0, "原始按键必须订阅所有设备（XIAllDevices）：只订阅主设备会漏掉浮动键盘");
}

#[test]
fn x11_listener_selects_raw_keys_and_hierarchy_together_and_filters_by_hierarchy() {
    // 层级事件只能选在 XIAllDevices 上；同一个 deviceid 传两条掩码是后者覆盖前者（Xorg 1.21 实测：按键一条都收不到）。
    // 两个事件位必须放进同一个掩码字。
    let source = read("src/stop_keys.rs");
    let (_, linux) = platform_blocks(&source)
        .into_iter()
        .find(|(attribute, _)| *attribute == "#[cfg(target_os = \"linux\")]")
        .expect("stop_keys.rs 的 Linux platform 模块");
    assert!(linux.contains("mask: vec![xinput::XIEventMask::RAW_KEY_PRESS | xinput::XIEventMask::HIERARCHY]"),
            "原始按键与层级事件必须在同一个掩码字里一起订阅：\n{linux}");
    assert!(linux.contains("Event::XinputHierarchy("), "必须处理层级变化（XI_HierarchyChanged）：\n{linux}");
    assert!(linux.contains("raw_key_verdict("), "上报原始按键之前必须先过层级过滤（丢掉已挂载从设备的那一份）：\n{linux}");
}

#[test]
fn x11_hierarchy_drops_the_attached_slave_copy_and_keeps_the_master_copy() {
    use matchsticks_driver_station_lib::stop_keys::{RawKeyVerdict as Verdict, X11Device, X11DeviceUse as Use, X11Hierarchy};
    let device = |id: u16, usage: Use, attachment: u16| X11Device { id, usage, attachment };
    // Xvfb 上的真实层级（XIQueryDevice）：2 主指针、3 主键盘、4 XTEST 从指针、5 XTEST 从键盘、6 Xvfb 从指针、
    // 7 Xvfb 从键盘；从设备的 attachment 是它挂着的主设备，主设备的 attachment 是与它配对的另一个主设备
    let mut hierarchy = X11Hierarchy::default();
    hierarchy.rebuild([
        device(2, Use::MasterPointer, 3),
        device(3, Use::MasterKeyboard, 2),
        device(4, Use::SlavePointer, 2),
        device(5, Use::SlaveKeyboard, 3),
        device(6, Use::SlavePointer, 2),
        device(7, Use::SlaveKeyboard, 3),
    ]);
    assert_eq!(hierarchy.len(), 6);
    assert_eq!(hierarchy.get(5), Some(device(5, Use::SlaveKeyboard, 3)));
    // 一次物理按键来两条：从键盘那条丢掉，主键盘那条上报
    assert_eq!(hierarchy.raw_key_verdict(5), Verdict::Drop, "已挂载的从键盘：丢掉，主键盘那份跟在后面");
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Drop);
    assert_eq!(hierarchy.raw_key_verdict(3), Verdict::Report, "主键盘：照常上报");
    // 不在表里的设备照常上报：漏报停机键比多报一次危险
    assert_eq!(hierarchy.raw_key_verdict(99), Verdict::Report, "不认识的设备");
    assert_eq!(hierarchy.raw_key_verdict(0), Verdict::Report, "XIAllDevices 本身不是设备");
}

#[test]
fn x11_hierarchy_reports_a_floating_keyboard_and_follows_hierarchy_changes() {
    use matchsticks_driver_station_lib::stop_keys::{RawKeyVerdict as Verdict, X11Device, X11DeviceUse as Use, X11Hierarchy};
    let device = |id: u16, usage: Use, attachment: u16| X11Device { id, usage, attachment };
    let master = device(3, Use::MasterKeyboard, 2);
    let mut hierarchy = X11Hierarchy::default();
    // 初始：键盘 7 挂在主键盘 3 上，它那份丢掉
    hierarchy.rebuild([master, device(7, Use::SlaveKeyboard, 3)]);
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Drop);
    // xinput float 7：服务器把它报成浮动从设备，没有主设备替它出那份事件，它那份必须上报（Issue #148）
    hierarchy.rebuild([master, device(7, Use::FloatingSlave, 0)]);
    assert_eq!(hierarchy.get(7).map(|d| d.usage), Some(Use::FloatingSlave));
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Report, "浮动键盘没有主设备那份，它自己那份必须上报");
    // 浮动从设备的 attachment 没有定义（XI2proto.h）：带着脏值也只认用途
    hierarchy.rebuild([master, device(7, Use::FloatingSlave, 3)]);
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Report, "认浮动设备只看用途，不看 attachment");
    // 主键盘自己那份照常
    assert_eq!(hierarchy.raw_key_verdict(3), Verdict::Report);
    // 重新挂回主键盘 3（xinput reattach）：又变回「丢」
    hierarchy.rebuild([master, device(7, Use::SlaveKeyboard, 3)]);
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Drop, "重新挂载后由主键盘那份上报");
    // 热拔插：键盘被拔掉，表里没有它了；主键盘不受影响
    hierarchy.rebuild([master]);
    assert_eq!(hierarchy.get(7), None);
    assert_eq!(hierarchy.raw_key_verdict(7), Verdict::Report, "不在表里的设备照常上报");
    assert_eq!(hierarchy.raw_key_verdict(3), Verdict::Report);
    // 主键盘被移除重建、从键盘挂到新的主键盘上
    hierarchy.rebuild([device(11, Use::MasterKeyboard, 2), device(5, Use::SlaveKeyboard, 11)]);
    assert_eq!(hierarchy.raw_key_verdict(5), Verdict::Drop, "从键盘跟着新的主键盘");
    assert_eq!(hierarchy.raw_key_verdict(11), Verdict::Report);
    assert_eq!(hierarchy.raw_key_verdict(3), Verdict::Report, "旧的主键盘不在表里了");
}

#[test]
fn x11_device_use_follows_the_wire_values() {
    use matchsticks_driver_station_lib::stop_keys::X11DeviceUse as Use;
    // XInput2.h：XIMasterPointer 1、XIMasterKeyboard 2、XISlavePointer 3、XISlaveKeyboard 4、XIFloatingSlave 5
    assert_eq!(Use::from_wire(1), Some(Use::MasterPointer));
    assert_eq!(Use::from_wire(2), Some(Use::MasterKeyboard));
    assert_eq!(Use::from_wire(3), Some(Use::SlavePointer));
    assert_eq!(Use::from_wire(4), Some(Use::SlaveKeyboard));
    assert_eq!(Use::from_wire(5), Some(Use::FloatingSlave));
    // XIAllDevices（0）与不认识的值都不是设备用途
    assert_eq!(Use::from_wire(0), None);
    assert_eq!(Use::from_wire(6), None);
    assert_eq!(Use::from_wire(u16::MAX), None);
}

#[test]
fn x11_empty_hierarchy_reports_everything() {
    use matchsticks_driver_station_lib::stop_keys::{RawKeyVerdict as Verdict, X11Hierarchy};
    // 服务器一个设备都没报（不该发生）：一律上报，不去猜哪份该丢
    let hierarchy = X11Hierarchy::default();
    assert!(hierarchy.is_empty());
    for deviceid in [0u16, 2, 3, 5, 7, 99] {
        assert_eq!(hierarchy.raw_key_verdict(deviceid), Verdict::Report, "空表时设备 {deviceid} 的按键照常上报");
    }
}

// MARK: 订阅线程的失活必须立刻上报，不能等第 0 个线程（审计 follow-up P2）

#[test]
fn a_watcher_that_exits_is_reported_without_waiting_for_the_first_one() {
    use matchsticks_driver_station_lib::lifecycle::WatcherLedger;
    use std::sync::{Arc, Mutex};
    let reported: Arc<Mutex<Vec<(i32, Duration)>>> = Arc::new(Mutex::new(Vec::new()));
    let started = Instant::now();
    let monitor = {
        let reported = reported.clone();
        Arc::new(move |state: i32| reported.lock().expect("reported").push((state, started.elapsed())))
    };
    // 四个订阅线程：0 号（PrepareForSleep）还要活 3 秒，2 号 50ms 后就退出，其余 4 秒。每个线程带自己在账本里的退出守卫。
    let ledger = WatcherLedger::new(monitor.clone());
    let watchers: Vec<_> = (0..4u8)
        .map(|index| {
            let guard = ledger.guard(index);
            std::thread::spawn(move || {
                let _exit = guard;
                std::thread::sleep(match index {
                    0 => Duration::from_millis(3000),
                    2 => Duration::from_millis(50),
                    _ => Duration::from_millis(4000),
                });
            })
        })
        .collect();
    assert!(ledger.publish_active(), "四个订阅都起来了：上报可用");
    assert!(ledger.is_intact());
    let reported_unavailable = wait_until(Duration::from_millis(1500), || {
        reported.lock().expect("reported").iter().any(|(state, _)| *state == LifecycleMonitor::UNAVAILABLE)
    });
    assert!(reported_unavailable,
            "2 号订阅线程 50ms 就退出了、0 号还活着：必须立刻上报 UNAVAILABLE，不能等 0 号的 join 返回");
    assert!(!ledger.is_intact(), "有线程退出之后不得再算完整");
    let timeline = reported.lock().expect("reported").clone();
    assert_eq!(timeline.first().map(|(state, _)| *state), Some(LifecycleMonitor::ACTIVE), "先报的应是可用：{timeline:?}");
    assert_eq!(timeline.iter().filter(|(state, _)| *state == LifecycleMonitor::UNAVAILABLE).count(), 1,
               "不可用只报一次（去重）：{timeline:?}");
    // 其余线程不等了：测试进程退出时一并收掉
    drop(watchers);
}

#[test]
fn a_watcher_that_exits_before_the_others_are_up_blocks_the_active_report() {
    use matchsticks_driver_station_lib::lifecycle::WatcherLedger;
    use std::sync::{Arc, Mutex};
    let reported: Arc<Mutex<Vec<i32>>> = Arc::new(Mutex::new(Vec::new()));
    let monitor = {
        let reported = reported.clone();
        Arc::new(move |state: i32| reported.lock().expect("reported").push(state))
    };
    let states = || reported.lock().expect("reported").clone();
    let ledger = WatcherLedger::new(monitor.clone());
    // 3 号订阅线程先结束（比如连会话总线失败的线程退出），其余的这时才刚起来
    drop(ledger.guard(3));
    assert_eq!(states(), vec![LifecycleMonitor::UNAVAILABLE], "线程一退出就上报，不等别的线程");
    assert!(!ledger.is_intact());
    assert!(!ledger.publish_active(), "已经有订阅线程退出：不得把监视器报成可用");
    assert!(!ledger.publish_active());
    drop(ledger.guard(1));
    drop(ledger.guard(2));
    assert_eq!(states(), vec![LifecycleMonitor::UNAVAILABLE], "不可用只报一次：{:?}", states());
}

// MARK: Windows：监听线程退出后，看门狗不得把状态写回「就绪」（审计 follow-up）

#[test]
fn windows_watchdog_never_republishes_ready_once_the_listener_has_exited() {
    use matchsticks_driver_station_lib::stop_keys::watchdog_evidence as evidence;
    assert_eq!(evidence(10, true), Some(GLOBAL_STOP::READY));
    assert_eq!(evidence(2_500, true), Some(GLOBAL_STOP::LISTENER_UNAVAILABLE), "泵 2.5 秒没转");
    assert_eq!(evidence(10, false), None, "监听线程已退出：它自己会上报未就绪，看门狗这一拍不得再写回就绪");
    assert_eq!(evidence(2_500, false), None);
}

#[test]
fn readiness_cannot_go_back_to_ready_after_the_listener_retires() {
    use matchsticks_driver_station_lib::stop_keys::Readiness;
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let state = || core.status().expect("status json")["globalStopState"].clone();
    assert!(readiness.publish(GLOBAL_STOP::READY));
    assert_eq!(state(), "ready");
    // 监听线程退出：上报未就绪
    readiness.retire();
    assert_eq!(state(), "listenerUnavailable");
    // 看门狗晚到的一拍（探测发出之后监听线程才退出）：不得写回就绪
    assert!(!readiness.publish(GLOBAL_STOP::READY), "监听线程已退出，就绪不得再写回");
    assert_eq!(state(), "listenerUnavailable", "桥接层看到的必须仍是未就绪：未就绪时后端拒绝使能");
    assert!(!readiness.publish(GLOBAL_STOP::SECURE_INPUT), "退出之后其他状态也不得再变");
    assert_eq!(state(), "listenerUnavailable");
    // 重复的 retire 是空操作
    readiness.retire();
    assert!(!readiness.publish(GLOBAL_STOP::READY));
    assert_eq!(state(), "listenerUnavailable");
}

#[test]
fn windows_monitor_needs_both_sleep_and_session_notifications() {
    use matchsticks_driver_station_lib::lifecycle::windows_monitor_state as state;
    assert_eq!(state(true, true), LifecycleMonitor::ACTIVE);
    // 子类化成功但 WTSRegisterSessionNotification 失败：锁屏 / 切用户没人报，必须如实上报不可用（与 Linux 同口径）
    assert_eq!(state(true, false), LifecycleMonitor::UNAVAILABLE, "会话通知注册失败时锁屏 / 切用户无人上报");
    assert_eq!(state(false, true), LifecycleMonitor::UNAVAILABLE, "睡眠无人上报");
    assert_eq!(state(false, false), LifecycleMonitor::UNAVAILABLE);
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

// MARK: Linux：login1 会话属性变更的匹配规则（Issue #173）。D-Bus 监视只在 Linux 上编译，Mac / Windows 上靠源码守卫；
// 真总线上的投递由 tests/lifecycle_linux.rs 在私有 dbus-daemon 上验。

/// `source` 里 `#[cfg(target_os = "linux")]` 的那个 `mod platform { … }`（lifecycle.rs 的 Linux 监视）到文件尾。
fn linux_platform_block(source: &str) -> &str {
    let start = source
        .find("#[cfg(target_os = \"linux\")]\nmod platform {")
        .expect("lifecycle.rs 缺 Linux 的 platform 模块");
    &source[start..]
}

/// 订阅表里与 `handler` 配对的那条匹配规则：写了字面量就是字面量本身，写了常量名就到 `source` 里取常量的值。
fn subscribed_rule(source: &str, handler: &str) -> String {
    let linux = linux_platform_block(source);
    let entry = linux.find(handler).unwrap_or_else(|| panic!("Linux 订阅表缺 {handler}"));
    let line_start = linux[..entry].rfind('\n').map(|index| index + 1).unwrap_or(0);
    let line = &linux[line_start..];
    let line = &line[..line.find('\n').unwrap_or(line.len())];
    if let Some(literal) = line.split('"').nth(1) {
        return literal.to_string();
    }
    let name = line.split(',').nth(1).expect("规则表达式").trim();
    let declaration = format!("pub const {name}: &str = \"");
    let start = source.find(&declaration).unwrap_or_else(|| panic!("lifecycle.rs 缺常量 {name}"));
    let rest = &source[start + declaration.len()..];
    rest[..rest.find('"').expect("常量值的结尾引号")].to_string()
}

#[test]
fn login1_session_properties_are_subscribed_with_the_standard_rule() {
    // D-Bus 规范：属性变更信号 PropertiesChanged 发在标准接口 org.freedesktop.DBus.Properties 上，被改的接口名在
    // 消息体首参（arg0）。写成 interface='org.freedesktop.login1.Session' 语法合法、AddMatch 也成功，但总线上永远
    // 没有这种信号：锁屏与切换用户一条都收不到，监视器却报「已启用」（Issue #173）。
    let source = read("src/lifecycle.rs");
    let rule = subscribed_rule(&source, "handle_session_properties as Handler");
    let fields: Vec<&str> = rule.split(',').collect();
    for required in [
        "type='signal'",
        "sender='org.freedesktop.login1'",
        "interface='org.freedesktop.DBus.Properties'",
        "member='PropertiesChanged'",
        "arg0='org.freedesktop.login1.Session'",
    ] {
        assert!(fields.contains(&required), "login1 会话属性变更的匹配规则缺 {required}：{rule}");
    }
    assert!(!rule.contains("interface='org.freedesktop.login1.Session'"),
            "PropertiesChanged 不在会话接口上发，这条规则永远匹配不到任何信号：{rule}");
}

#[test]
fn login1_session_properties_handler_keeps_the_changed_interface_name() {
    // 处理器原先把消息体首参（被改的接口名）丢成 `_`。匹配规则按 arg0 筛过一遍，处理器自己还得认一次。
    let source = read("src/lifecycle.rs");
    let linux = linux_platform_block(&source);
    let handler = linux.split("fn handle_session_properties").nth(1).expect("handle_session_properties");
    let body = &handler[..handler.find("\n    }\n").expect("handler end")];
    assert!(!body.contains("let (_, changed, _)"), "处理器不得丢掉消息体首参（被改的接口名）：{body}");
    assert!(body.contains("login1_property_reason(&iface"), "处理器必须把接口名交给判定：{body}");
}

#[test]
fn login1_session_properties_rule_is_tied_to_the_logind_session_names() {
    use matchsticks_driver_station_lib::lifecycle::{
        LOGIN1_NAME, LOGIN1_SESSION_INTERFACE, LOGIN1_SESSION_PROPERTIES_RULE as rule,
    };
    // 规则里的发信方与 arg0 必须和判定用的名字是同一份：改了名字没改规则（或反过来）在这里红
    assert!(rule.contains(&format!("sender='{LOGIN1_NAME}'")), "{rule}");
    assert!(rule.contains(&format!("arg0='{LOGIN1_SESSION_INTERFACE}'")), "{rule}");
    // 订阅表里用的就是这条常量，不是另抄的一份字面量
    let source = read("src/lifecycle.rs");
    assert!(linux_platform_block(&source)
                .contains("(Bus::System, LOGIN1_SESSION_PROPERTIES_RULE, handle_session_properties as Handler)"),
            "Linux 订阅表必须用 LOGIN1_SESSION_PROPERTIES_RULE");
}

#[test]
fn login1_session_property_changes_map_to_boundary_reasons() {
    use matchsticks_driver_station_lib::lifecycle::{
        login1_property_reason as reason, Login1SessionChanges, LOGIN1_SESSION_INTERFACE as SESSION,
    };
    let changes = |locked_hint: Option<bool>, active: Option<bool>| Login1SessionChanges { locked_hint, active };
    assert_eq!(reason(SESSION, changes(Some(true), None)), Some(Lifecycle::SCREEN_LOCKED), "LockedHint 变 true：锁屏");
    assert_eq!(reason(SESSION, changes(None, Some(false))), Some(Lifecycle::USER_SWITCH), "Active 变 false：切换用户");
    // 解锁、回到本会话、没带关心的属性：都不是边界
    assert_eq!(reason(SESSION, changes(Some(false), None)), None);
    assert_eq!(reason(SESSION, changes(None, Some(true))), None);
    assert_eq!(reason(SESSION, changes(None, None)), None);
    assert_eq!(reason(SESSION, Login1SessionChanges::default()), None);
    // 一条信号里两个都变了：按锁屏报（两个方向都是失能）
    assert_eq!(reason(SESSION, changes(Some(true), Some(false))), Some(Lifecycle::SCREEN_LOCKED));
    // 反例：接口名不是 org.freedesktop.login1.Session 的，属性再像也不触发
    for other in ["org.freedesktop.login1.User", "org.freedesktop.login1.Seat", "org.freedesktop.login1.Manager",
                  "", "org.freedesktop.login1.SessionX", "org.freedesktop.login1.Session "] {
        assert_eq!(reason(other, changes(Some(true), Some(false))), None, "接口名 {other:?} 不是会话接口");
    }
}

// MARK: 练习赛赛季预设：交给前端的必须是 JSON 数组（Issue #175）

#[test]
fn practice_presets_cross_the_ipc_boundary_as_a_json_array() {
    use matchsticks_driver_station_lib::core::core_practice_presets;
    // Tauri 命令的返回值经 serde 序列化后交给前端，前端按 PracticePreset[] 直接用（app/web/src/core.ts）。
    // 后端原先返回序列化好的字符串：前端拿到的是 '[{"year":…}]' 这个字符串本身，.find 抛出的 TypeError
    // 被吞掉，「应用官方时序」与 Endgame 提醒时长静默失效。
    let wire = serde_json::to_value(core_practice_presets()).expect("命令返回值可序列化");
    assert!(wire.is_array(), "前端收到的必须是 JSON 数组，不是 JSON 字符串：{wire}");
    let presets = wire.as_array().expect("array");
    assert!(!presets.is_empty(), "桥接层给出了赛季预设，命令不得把它们弄丢");
    for preset in presets {
        for field in ["year", "autoTime", "teleopTime", "teleopDelay"] {
            assert!(preset[field].is_number(), "预设缺数值字段 {field}：{preset}");
        }
        // endgameWarningTime：有 Endgame 提醒的赛季是秒数，没有的赛季是 null
        assert!(preset["endgameWarningTime"].is_number() || preset["endgameWarningTime"].is_null(),
                "预设的 endgameWarningTime 必须是秒数或 null：{preset}");
    }
    // 内容与桥接层给的逐项一致：命令只负责把文本变成数组
    let bridge: serde_json::Value = serde_json::from_str(Core::practice_presets_json()).expect("bridge json");
    assert_eq!(&wire, &bridge, "命令返回的内容必须与桥接层的预设一致");
}

#[test]
fn practice_presets_command_returns_a_json_value() {
    use matchsticks_driver_station_lib::core::core_practice_presets;
    // 类型层面的契约：命令返回的就是 serde_json::Value（不再是一段 JSON 文本）
    let serde_json::Value::Array(_) = core_practice_presets() else {
        panic!("core_practice_presets 必须返回 JSON 数组");
    };
}

#[test]
fn practice_presets_the_bridge_cannot_deliver_become_an_empty_array() {
    use matchsticks_driver_station_lib::core::practice_presets_from_json as presets;
    // 桥接层给的文本坏了、或不是数组：给空数组，不 panic、不让 IPC 报错。预设只是「应用官方时序」的便利，
    // 拿不到就不给预设，练习赛照样能手动填时序（原因写到 stderr）。
    let empty = serde_json::Value::Array(Vec::new());
    assert_eq!(presets(""), empty);
    assert_eq!(presets("[]"), empty);
    assert_eq!(presets("not json"), empty);
    assert_eq!(presets("[{\"year\":2026,"), empty, "截断的 JSON");
    assert_eq!(presets("null"), empty);
    assert_eq!(presets("{\"year\":2026}"), empty, "单个对象不是数组");
    assert_eq!(presets("\"[]\""), empty, "JSON 字符串（被再序列化了一层）不是数组");
    assert_eq!(presets("42"), empty);
    assert_eq!(presets("true"), empty);
    // 正常文本原样解析，字段一个不动
    assert_eq!(
        presets(r#"[{"year":2026,"autoTime":20,"teleopTime":140,"teleopDelay":3,"endgameWarningTime":null}]"#),
        serde_json::json!([{ "year": 2026, "autoTime": 20, "teleopTime": 140, "teleopDelay": 3, "endgameWarningTime": null }])
    );
}

// MARK: 请求「输入监控」权限：只有 macOS 有这项权限（Issue #176）。平台实现分散在只在各自平台编译的模块里，
// Mac / Windows 上靠源码守卫；行为用例在非 macOS 平台上直接调公开函数。

/// `source`（stop_keys.rs）里每个 `#[cfg(…)] mod platform { … }` 块：(cfg 条件文本, 块正文)。
/// 块到下一个顶格的 `#[cfg(` 或文件尾。
fn platform_blocks(source: &str) -> Vec<(&str, &str)> {
    let mut blocks = Vec::new();
    let mut rest = source;
    let mut consumed = 0usize;
    while let Some(offset) = rest.find("\nmod platform {") {
        let attribute_start = rest[..offset].rfind("#[cfg(").expect("cfg attribute before `mod platform`");
        let attribute = rest[attribute_start..offset].trim();
        let block = &source[consumed + offset + 1..];
        let end = block.find("\n#[cfg(").unwrap_or(block.len());
        blocks.push((attribute, &block[..end]));
        consumed += offset + 1 + end;
        rest = &source[consumed..];
    }
    blocks
}

/// `block` 里 `request_listen_access` 的函数体（到第一个 `}`）。
fn request_listen_access_body(block: &str) -> &str {
    let start = block.find("fn request_listen_access() -> bool {").expect("request_listen_access");
    let function = &block[start..];
    &function[..function.find('}').expect("end of request_listen_access") + 1]
}

#[test]
fn listen_access_cannot_be_requested_outside_macos() {
    // 契约（stop_keys::request_listen_access 与 core_request_listen_access 的注释）：只有 macOS 有「输入监控」这项
    // 权限可请求，其余平台恒为 0。Windows / Linux 的实现原先返回 true：监听不可用（钩子没装上、X11 连不上）时，
    // 权限页点「请求输入监控权限」会提示「输入监控权限已授予」，与真实故障状态矛盾（Issue #176）。
    let source = read("src/stop_keys.rs");
    let blocks = platform_blocks(&source);
    assert_eq!(blocks.len(), 4, "stop_keys.rs 应有四个 platform 模块（其他平台 / macOS / Windows / Linux）");
    let mut checked = Vec::new();
    for (attribute, block) in &blocks {
        if *attribute == "#[cfg(target_os = \"macos\")]" {
            continue;
        }
        let body = request_listen_access_body(block);
        assert!(body.contains("false") && !body.contains("true"),
                "{attribute} 的 request_listen_access 必须返回 false（没有可请求的权限）：{body}");
        checked.push(*attribute);
    }
    assert_eq!(checked.len(), 3, "除 macOS 外的三个 platform 模块都要查到：{checked:?}");
}

#[cfg(not(target_os = "macos"))]
#[test]
fn listen_access_is_not_requestable_on_this_platform() {
    // 本平台不是 macOS：没有「输入监控」这项权限，命令恒为 0。
    // macOS 上不跑这条：那边会真的去问系统、可能弹出授权提示。
    assert_eq!(matchsticks_driver_station_lib::stop_keys::request_listen_access(), 0,
               "非 macOS 平台没有可请求的输入监控权限，core_request_listen_access 必须返回 0");
}

// MARK: macOS 全局停机监听的状态机（Issue #177）。循环的判定抽成了由注入的「系统」驱动的状态机：这里用按剧本
// 回答的假系统（时钟由测试拨，不开真的 tap），生产里换成 CoreGraphics / CoreFoundation。

use matchsticks_driver_station_lib::stop_keys::{macos_watchdog_evidence, MacListenSystem, MacListener, Readiness, TapId};

/// 按剧本回答的假系统。
struct FakeMacSystem {
    listen_access: bool,
    tap_create_succeeds: bool,
    tap_enabled: bool,
    /// 系统停用 tap 之后，CGEventTapEnable 还能不能救回来
    enable_works: bool,
    secure_input: bool,
    /// run_loop 返回「没有源了」：tap 被系统回收
    tap_reclaimed: bool,
    now: u64,
    taps_created: usize,
    discards: usize,
    waits: usize,
}

impl FakeMacSystem {
    fn healthy() -> Self {
        Self {
            listen_access: true,
            tap_create_succeeds: true,
            tap_enabled: true,
            enable_works: true,
            secure_input: false,
            tap_reclaimed: false,
            now: 0,
            taps_created: 0,
            discards: 0,
            waits: 0,
        }
    }
}

impl MacListenSystem for FakeMacSystem {
    fn listen_access(&self) -> bool {
        self.listen_access
    }
    fn create_tap(&mut self) -> Option<TapId> {
        self.taps_created += 1;
        self.tap_create_succeeds.then_some(self.taps_created)
    }
    fn attach_tap(&mut self, _tap: TapId) {}
    fn tap_enabled(&self, _tap: TapId) -> bool {
        self.tap_enabled
    }
    fn enable_tap(&mut self, _tap: TapId) {
        self.tap_enabled = self.enable_works;
    }
    fn secure_input(&self) -> bool {
        self.secure_input
    }
    fn run_loop(&mut self, _tap: TapId) -> bool {
        self.now += 250;
        self.tap_reclaimed
    }
    fn discard_tap(&mut self, _tap: TapId) {
        self.discards += 1;
    }
    fn wait(&mut self) {
        self.now += 250;
        self.waits += 1;
    }
    fn now_millis(&self) -> u64 {
        self.now
    }
}

/// 让监听循环与看门狗一起跑 `millis` 毫秒：每 250ms 循环走一拍，每 500ms 看门狗出一拍（与生产的间隔一致）。
/// 返回每一拍之后桥接层看到的状态。
fn run_together(listener: &mut MacListener, system: &mut FakeMacSystem, readiness: &Readiness, core: &Core, millis: u64)
    -> Vec<String> {
    let end = system.now + millis;
    let mut seen = Vec::new();
    while system.now < end {
        listener.step(system);
        if system.now % 500 == 0 {
            if let Some(state) = macos_watchdog_evidence(listener.probe().last_tick(), system.now) {
                readiness.publish(state);
            }
        }
        seen.push(core.status().expect("status json")["globalStopState"].as_str().unwrap_or("?").to_string());
    }
    seen
}

#[test]
fn macos_listener_that_lost_its_tap_stays_on_permission_required() {
    // Issue #177：tap 曾正常转过（存活探测非 0），之后被系统回收、输入监控权限又被撤。循环每 250ms 报「等权限」；
    // 看门狗若还拿着上一段 tap 留下的旧探测，2 秒后每 500ms 把状态改写成「监听不可用」，两边来回抖。
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let mut listener = MacListener::new(readiness.clone());
    let mut system = FakeMacSystem::healthy();
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 1_000), vec!["ready"; 4]);
    assert_eq!(system.discards, 0, "系统没有回收 tap");
    // 系统回收了 tap，权限也被撤
    system.tap_reclaimed = true;
    system.listen_access = false;
    let seen = run_together(&mut listener, &mut system, &readiness, &core, 4_000);
    assert_eq!(system.discards, 1, "tap 被回收的那一拍要丢掉它");
    assert!(seen.iter().all(|state| state == "permissionRequired"),
            "tap 被回收、权限被撤之后必须一直是「等权限」：看门狗不得凭上一段 tap 的旧探测把状态改写成「监听不可用」：{seen:?}");
    assert_eq!(system.taps_created, 1, "没有权限不得再去建 tap");
    // 重新授权：重建 tap，回到就绪
    system.listen_access = true;
    system.tap_reclaimed = false;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 1_000), vec!["ready"; 4]);
    assert_eq!(system.taps_created, 2, "重新授权后重建 tap");
}

#[test]
fn macos_tap_states_follow_permission_tap_and_secure_input() {
    use matchsticks_driver_station_lib::stop_keys::macos_tap_state as state;
    assert_eq!(state(true, true, false), GLOBAL_STOP::READY);
    assert_eq!(state(true, true, true), GLOBAL_STOP::SECURE_INPUT, "安全输入打开时读不到停机键");
    assert_eq!(state(true, false, false), GLOBAL_STOP::LISTENER_UNAVAILABLE, "tap 停用且救不回来");
    // 权限优先：被撤之后 tap 还在不开都不重要，原因只能是「等权限」
    assert_eq!(state(false, true, false), GLOBAL_STOP::PERMISSION_REQUIRED);
    assert_eq!(state(false, false, false), GLOBAL_STOP::PERMISSION_REQUIRED);
    assert_eq!(state(false, true, true), GLOBAL_STOP::PERMISSION_REQUIRED);
}

#[test]
fn macos_watchdog_evidence_only_judges_a_loop_that_holds_a_tap() {
    use matchsticks_driver_station_lib::stop_keys::{macos_watchdog_evidence as evidence, MACOS_WATCHDOG_STALE_AFTER_MS};
    assert_eq!(MACOS_WATCHDOG_STALE_AFTER_MS, 2_000);
    // 没有 tap 在转：看门狗没有可判的对象
    assert_eq!(evidence(None, 0), None);
    assert_eq!(evidence(None, 10_000), None);
    // 有 tap 在转：刚转过不算卡死，超过 2 秒没转才算
    assert_eq!(evidence(Some(1_000), 1_000), None);
    assert_eq!(evidence(Some(1_000), 3_000), None, "刚好 2 秒不算卡死");
    assert_eq!(evidence(Some(1_000), 3_001), Some(GLOBAL_STOP::LISTENER_UNAVAILABLE));
    assert_eq!(evidence(Some(9_000), 1_000), None, "时刻倒退不算卡死");
}

#[test]
fn macos_watchdog_still_catches_a_stuck_loop() {
    // tap 在跑、循环卡住（回调里阻塞、系统不再调度）：探测不再更新，2 秒后看门狗必须报未就绪。
    // #177 的修法只是让「没有 tap」不再留旧探测，不得削弱这一条。
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let mut listener = MacListener::new(readiness.clone());
    let mut system = FakeMacSystem::healthy();
    run_together(&mut listener, &mut system, &readiness, &core, 1_000);
    // 探测在转运行循环之前记：4 拍之后时钟走到 1000，最近一次探测是 750
    assert_eq!(listener.probe().last_tick(), Some(750), "每一拍都记探测");
    // 循环卡在下一拍的运行循环里，时间照走
    assert_eq!(macos_watchdog_evidence(listener.probe().last_tick(), 2_750), None, "刚好 2 秒不算卡死");
    assert_eq!(macos_watchdog_evidence(listener.probe().last_tick(), 2_751), Some(GLOBAL_STOP::LISTENER_UNAVAILABLE));
    assert_eq!(core.status().expect("status json")["globalStopState"], "ready", "看门狗的判定还没上报时，桥接层仍是就绪");
    assert!(readiness.publish(GLOBAL_STOP::LISTENER_UNAVAILABLE));
    assert_eq!(core.status().expect("status json")["globalStopState"], "listenerUnavailable");
}

#[test]
fn macos_listener_waits_for_permission_without_creating_a_tap() {
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let mut listener = MacListener::new(readiness.clone());
    let mut system = FakeMacSystem::healthy();
    system.listen_access = false;
    let seen = run_together(&mut listener, &mut system, &readiness, &core, 750);
    assert_eq!(seen, vec!["permissionRequired"; 3]);
    assert_eq!(system.taps_created, 0, "未授权不建 tap");
    assert_eq!(system.waits, 3, "每拍等一个探测间隔");
    assert_eq!(listener.probe().last_tick(), None, "没有 tap 在转，就没有存活探测");
    // 授权之后：建 tap、上报就绪
    system.listen_access = true;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 250), vec!["ready"]);
    assert_eq!(system.taps_created, 1);
    assert_eq!(listener.probe().last_tick(), Some(750), "建出 tap 的那一拍就记探测");
}

#[test]
fn macos_listener_reports_unavailable_while_the_tap_cannot_be_created() {
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let mut listener = MacListener::new(readiness.clone());
    let mut system = FakeMacSystem::healthy();
    system.tap_create_succeeds = false;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 750), vec!["listenerUnavailable"; 3]);
    assert_eq!(system.taps_created, 3, "每一拍都重试建 tap");
    assert_eq!(listener.probe().last_tick(), None, "没有 tap 在转，就没有存活探测");
    // 系统恢复之后建出来了：上报就绪
    system.tap_create_succeeds = true;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 250), vec!["ready"]);
}

#[test]
fn macos_listener_reenables_a_disabled_tap_and_reports_secure_input() {
    let core = Core::new().expect("ds_core_new");
    let readiness = Readiness::new(core.clone_ref());
    let mut listener = MacListener::new(readiness.clone());
    let mut system = FakeMacSystem::healthy();
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 250), vec!["ready"]);
    // 安全输入（密码框等）打开：读不到停机键，如实上报；循环照常在转
    system.secure_input = true;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 500), vec!["secureInput"; 2]);
    assert_eq!(listener.probe().last_tick(), Some(500), "安全输入期间循环照常在转");
    // tap 被系统停用、重新启用有效：恢复
    system.secure_input = false;
    system.tap_enabled = false;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 250), vec!["ready"]);
    // tap 被系统停用、重新启用无效：监听不可用；循环本身还在转，看门狗不插手
    system.enable_works = false;
    system.tap_enabled = false;
    assert_eq!(run_together(&mut listener, &mut system, &readiness, &core, 2_500), vec!["listenerUnavailable"; 10]);
    assert_eq!(system.discards, 0, "tap 停用不等于被回收");
}

// MARK: Issue #710 回归：XInput 轴序、macOS 活动标志、状态发射节流与手柄推送去重

#[test]
fn xinput_mapping_matches_frc_standard_and_round_trips_through_core_bridge() {
    use matchsticks_driver_station_lib::input::{build_xinput_joystick, map_xinput_axes, RawXboxAxes, XINPUT_AXIS_TYPES};
    assert_eq!(XINPUT_AXIS_TYPES, [0, 1, 2, 3, 0, 1], "FRC XInput axisTypes 必须是 [LeftX, LeftY, LT, RT, RightX, RightY]");
    let raw = RawXboxAxes {
        left_x: -0.75,
        left_y: 0.5,
        left_trigger: 0.25,
        right_trigger: 0.85,
        right_x: 0.4,
        right_y: -0.9,
    };
    assert_eq!(map_xinput_axes(raw), [-0.75, -0.5, 0.25, 0.85, 0.4, 0.9]);
    let stick = build_xinput_joystick("Xbox Wireless Controller".into(), raw, 0b11, 180);
    assert_eq!(stick.axisTypes, vec![0, 1, 2, 3, 0, 1]);
    let json = serde_json::to_string(&[stick]).expect("serialize joystick snapshot");

    let core = Core::new().expect("ds_core_new");
    assert_eq!(core.push_joysticks(&json), 0, "重构后的 XInput JSON 必须被 DSCoreFFI 无损接受");
    assert_eq!(core.status().expect("status")["joystickCount"], 1);
}

#[test]
fn macos_control_loop_activity_options_match_dsmodel() {
    use matchsticks_driver_station_lib::lifecycle::{
        MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS, NS_ACTIVITY_IDLE_SYSTEM_SLEEP_DISABLED,
        NS_ACTIVITY_LATENCY_CRITICAL, NS_ACTIVITY_USER_INITIATED_ALLOWING_IDLE_SYSTEM_SLEEP,
    };
    assert_eq!(NS_ACTIVITY_IDLE_SYSTEM_SLEEP_DISABLED, 0x0010_0000);
    assert_eq!(NS_ACTIVITY_USER_INITIATED_ALLOWING_IDLE_SYSTEM_SLEEP, 0x00EF_FFFF);
    assert_eq!(NS_ACTIVITY_LATENCY_CRITICAL, 0xFF_0000_0000);
    assert_eq!(MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS, 0xFF_00EF_FFFF);
    assert_eq!(MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS & NS_ACTIVITY_IDLE_SYSTEM_SLEEP_DISABLED, 0,
               "不得阻止正常空闲睡眠（与 DSModel.controlLoopActivityOptions 一致）");
}

#[test]
fn status_emit_throttle_limits_steady_state_but_emits_immediately_on_transitions() {
    use matchsticks_driver_station_lib::core::{StatusEmitThrottle, STATUS_EMIT_INTERVAL};
    let mut throttle = StatusEmitThrottle::default();
    let t0 = Instant::now();
    let mut payload = serde_json::json!({
        "team": 254,
        "commState": "connected",
        "host": "10.2.54.2",
        "enabled": false,
        "estopLatched": false,
        "mode": 0,
        "alliance": 0,
        "enableRefused": null,
        "watchdogTripped": false,
        "watchdogHealthy": true,
        "autoDisabledReason": null,
        "remoteEstopReported": false,
        "globalStopReady": true,
        "globalStopState": "ready",
        "stopGateExempt": false,
        "probeSession": false,
        "canEnable": true,
        "enableRefusal": null,
        "canStartPractice": true,
        "practiceRefusal": null,
        "configLocked": false,
        "lifecycleMonitor": "active",
        "joystickCount": 0,
        "batteryVoltage": 12.40,
        "heartbeatAgeMillis": 5,
        "robot": { "estop": false, "brownout": false, "codeStarting": false, "enabled": false, "hasRobotCode": true },
        "practice": { "active": false, "phase": "idle", "remaining": 0.0, "progress": 0.0 },
        "events": [],
        "logSeq": 1,
        "opModes": [],
        "room": { "role": "none", "controlsLocked": false, "run": { "state": "idle", "phase": null }, "view": { "revision": "1" } }
    });

    assert!(throttle.should_emit(&payload, t0), "首次状态必须立即发送");
    // 稳态仅遥测/心跳计时变动：20ms / 40ms / 80ms 内被节流
    for ms in [20, 40, 60, 80] {
        payload["batteryVoltage"] = serde_json::json!(12.40 - (ms as f64) * 0.001);
        payload["heartbeatAgeMillis"] = serde_json::json!(ms);
        assert!(!throttle.should_emit(&payload, t0 + Duration::from_millis(ms)), "稳态 {ms}ms 应被节流");
    }
    // 达到 100ms（10Hz）后放行
    assert!(throttle.should_emit(&payload, t0 + STATUS_EMIT_INTERVAL), "满 100ms 后必须发送稳态更新");

    // 任意安全 / 控制 / 连接 / 急停 / 练习赛 / 日志 / 事件 / 房间变化必须零延迟立即发送（1ms 内）
    let mut now = t0 + STATUS_EMIT_INTERVAL;
    let mutations: [(&str, Box<dyn Fn(&mut serde_json::Value)>); 9] = [
        ("enabled", Box::new(|p| p["enabled"] = serde_json::json!(true))),
        ("estopLatched", Box::new(|p| p["estopLatched"] = serde_json::json!(true))),
        ("watchdogTripped", Box::new(|p| p["watchdogTripped"] = serde_json::json!(true))),
        ("commState", Box::new(|p| p["commState"] = serde_json::json!("searching"))),
        ("robot.estop", Box::new(|p| p["robot"]["estop"] = serde_json::json!(true))),
        ("practice.phase", Box::new(|p| { p["practice"]["active"] = serde_json::json!(true); p["practice"]["phase"] = serde_json::json!("autonomous"); })),
        ("logSeq", Box::new(|p| p["logSeq"] = serde_json::json!(2))),
        ("events.seq", Box::new(|p| p["events"] = serde_json::json!([{ "seq": 1, "kind": "sound", "value": "matchStart" }]))),
        ("room.run.state", Box::new(|p| p["room"]["run"]["state"] = serde_json::json!("armed"))),
    ];
    for (label, mutate) in mutations {
        now += Duration::from_millis(1);
        mutate(&mut payload);
        assert!(throttle.should_emit(&payload, now), "{label} 变更必须立即发送，不受 10Hz 节流延迟");
    }
}

#[test]
fn joystick_push_gate_skips_unchanged_and_resyncs_after_lifecycle_zero() {
    use matchsticks_driver_station_lib::core::JoystickPushGate;
    let mut gate = JoystickPushGate::default();
    assert!(gate.should_push("[]", None), "首次空手柄快照必须推一次以初始化 6 个中性槽");
    gate.record_pushed("[]".into());
    assert!(!gate.should_push("[]", Some(0)), "持续无手柄时跳过重复推送");

    let one_stick = r#"[{"axes":[0.0,0.0,0.0,0.0,0.0,0.0],"buttons":0,"buttonCount":11}]"#;
    assert!(gate.should_push(one_stick, Some(0)), "接入手柄后载荷变化必须推送");
    gate.record_pushed(one_stick.into());
    assert!(!gate.should_push(one_stick, Some(1)), "手柄未动时跳过重复推送");
    assert!(gate.should_push(one_stick, Some(0)), "生命周期归零把 joystickCount 清为 0 后必须重推恢复同步");
}
