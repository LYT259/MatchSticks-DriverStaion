//! Tauri 壳安全对等（ADR-0020）的回归。
//!
//! 结构约束守的是「壳层不得再走回审计时的样子」：后台线程代打心跳、CSP 为空、冒烟可指向任意主机、
//! 主窗口不带桥接脚本。行为本身由三处覆盖：Swift 的 CoreBridgeSafetyTests（后端门禁与锁）、
//! tests/shell_bridge.test.mjs（注入脚本的按键判定，node --test）、冒烟断言（真进程里的看门狗）。
#![allow(non_snake_case)]

use std::path::PathBuf;

use matchsticks_driver_station_lib::core::is_loopback_target;

fn manifest_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn read(relative: &str) -> String {
    let path = manifest_dir().join(relative);
    std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()))
}

/// `source` 里从 `start_marker` 到下一个 `end_marker` 之间的文本（含起点，不含终点）。
fn between<'a>(source: &'a str, start_marker: &str, end_marker: &str) -> &'a str {
    let start = source.find(start_marker).unwrap_or_else(|| panic!("missing `{start_marker}`"));
    let end = source[start..].find(end_marker).unwrap_or_else(|| panic!("missing `{end_marker}` after `{start_marker}`"));
    &source[start..start + end]
}

fn config(relative: &str) -> serde_json::Value {
    serde_json::from_str(&read(relative)).unwrap_or_else(|error| panic!("parse {relative}: {error}"))
}

/// CSP 里某条指令的取值（`name` 后到下一个 `;`）。
fn directive<'a>(csp: &'a str, name: &str) -> &'a str {
    for part in csp.split(';') {
        let part = part.trim();
        if let Some(rest) = part.strip_prefix(name) {
            return rest.trim();
        }
    }
    ""
}

// MARK: ① 心跳只来自前端 UI 线程

#[test]
fn pump_thread_never_feeds_the_heartbeat() {
    let source = read("src/core.rs");
    let body = between(&source, "pub fn spawn_pump", "pub fn spawn_smoke");
    assert!(
        !body.contains(".heartbeat("),
        "ds-core-pump 是后台线程，代打心跳会让看门狗形同虚设（审计 P0 ②）：\n{body}"
    );
}

#[test]
fn only_the_heartbeat_command_reaches_ds_core_heartbeat() {
    // 壳层里只有 core_heartbeat 命令（由 webview 的 UI 线程经 Tauri IPC 调用）可以碰桥接层的心跳。
    let mut callers = Vec::new();
    let src_dir = manifest_dir().join("src");
    let mut files: Vec<_> = std::fs::read_dir(&src_dir).unwrap_or_else(|error| panic!("read {}: {error}", src_dir.display()))
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|extension| extension == "rs"))
        .collect();
    files.sort();
    for path in files {
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        for (index, line) in std::fs::read_to_string(&path).unwrap().lines().enumerate() {
            if line.contains(".heartbeat(") {
                callers.push(format!("{name}:{}: {}", index + 1, line.trim()));
            }
        }
    }
    assert_eq!(callers.len(), 1, "壳层里只允许有一处 `.heartbeat(` 调用：{callers:#?}");
    assert!(callers[0].starts_with("core.rs:") && callers[0].contains("core.heartbeat()"), "调用点须在 core.rs 的 core_heartbeat 命令体里：{}", callers[0]);
    let core = read("src/core.rs");
    let command = between(&core, "pub fn core_heartbeat", "#[tauri::command]");
    assert!(command.contains("core.heartbeat()"), "这一处调用必须属于 core_heartbeat 命令：{command}");
}

// MARK: ② 严格 CSP

#[test]
fn production_csp_is_strict() {
    let config = config("tauri.conf.json");
    let csp = config["app"]["security"]["csp"]
        .as_str()
        .expect("app.security.csp 必须是字符串：`null` 等于不设 CSP（审计 P0 ②）");
    assert!(directive(csp, "default-src") == "'self'", "default-src 只许 'self'：{csp}");
    let script = directive(csp, "script-src");
    assert!(!script.is_empty(), "script-src 必须显式给出：{csp}");
    assert!(!script.contains("unsafe-inline") && !script.contains("unsafe-e"), "script-src 不得放宽：{script}");
    let connect = directive(csp, "connect-src");
    assert!(connect.contains("ipc:") && connect.contains("http://ipc.localhost"), "connect-src 须放行 Tauri IPC（macOS 与 Windows 两种形式）：{connect}");
    assert!(connect.split_whitespace().all(|token| ["'self'", "ipc:", "http://ipc.localhost"].contains(&token)),
        "connect-src 不得放行其他来源：{connect}");
    assert!(directive(csp, "object-src") == "'none'", "object-src 'none'：{csp}");
    assert!(directive(csp, "base-uri") == "'self'", "base-uri 'self'：{csp}");
    assert!(directive(csp, "frame-ancestors") == "'none'", "frame-ancestors 'none'：{csp}");
}

#[test]
fn dev_csp_only_relaxes_for_the_vite_dev_server() {
    let config = config("tauri.conf.json");
    let dev = config["app"]["security"]["devCsp"].as_str().expect("开发构建须单独给出 devCsp");
    assert!(dev.contains("http://localhost:5173") && dev.contains("ws://localhost:5173"), "devCsp 须放行 Vite 开发服务器：{dev}");
    assert!(dev.contains("http://ipc.localhost") || dev.contains("ipc:"), "devCsp 仍须放行 Tauri IPC：{dev}");
}

// MARK: ③ 冒烟只打回环

#[test]
fn smoke_target_is_locked_to_loopback() {
    for host in ["127.0.0.1", "127.12.34.56", "::1", "[::1]", "localhost", "LOCALHOST", "Localhost"] {
        assert!(is_loopback_target(host), "{host} 是回环地址");
    }
    for host in [
        "", "0.0.0.0", "::", "10.0.0.5", "172.22.11.2", "192.168.1.127", "127.0.0.256", "127.1", "127.0.0.1:1110",
        "127.0.0.1.evil.example", "localhost.evil.example", "localhost.", "[::]", "::ffff:10.0.0.5", "fe80::1",
        "roborio-254-frc.local", " 127.0.0.1",
    ] {
        assert!(!is_loopback_target(host), "{host:?} 不是回环地址：冒烟经探针豁免绕过全局停机门禁，只能指向本机");
    }
}

#[test]
fn smoke_checks_the_host_before_configuring_the_core() {
    let source = read("src/core.rs");
    let body = between(&source, "pub fn spawn_smoke", "pub fn spawn_reference");
    let guard = body.find("is_loopback_target").expect("spawn_smoke 必须校验 MDS_SMOKE_HOST 是回环地址");
    let configure = body.find("core.configure").expect("spawn_smoke 配置目标");
    assert!(guard < configure, "回环校验必须发生在 configure / start 之前");
    let probe = body.find("set_probe_session(true)").expect("冒烟经显式的回环探针会话走门禁豁免");
    assert!(probe < configure, "探针会话须在配置目标之前开启（豁免要求手动 IP 是回环地址）");
}

#[test]
fn smoke_asserts_the_watchdog_and_the_locks() {
    let source = read("src/core.rs");
    let body = between(&source, "pub fn spawn_smoke", "pub fn spawn_reference");
    for needle in [
        "watchdogTripped",
        "enableRefused",
        "configLocked",
        "== -3",
        "joystickCount",
        "stopGateExempt",
    ] {
        assert!(body.contains(needle), "冒烟缺断言素材 `{needle}`");
    }
}

// MARK: ④ 主窗口带桥接脚本

#[test]
fn main_window_carries_the_shell_bridge() {
    let lib = read("src/lib.rs");
    assert!(lib.contains("include_str!(\"shell_bridge.js\")"), "主窗口须经 initialization_script 带上壳层桥接脚本");
    let config = config("tauri.conf.json");
    assert_eq!(
        config["app"]["windows"][0]["create"], serde_json::Value::Bool(false),
        "配置里的窗口必须由壳层创建（create = false），才能带初始化脚本"
    );
    let bridge = read("src/shell_bridge.js");
    for needle in ["__MDS_UI_BEAT__", "core_heartbeat", "core_stop_key", "core_clear_estop", "core_set_control"] {
        assert!(bridge.contains(needle), "shell_bridge.js 缺 `{needle}`");
    }
    assert!(!bridge.contains("setInterval"), "心跳由壳层在 UI 线程上戳；setInterval 会被 WebKit 在窗口被遮挡时节流");
    for needle in ["<div", "document.write", "innerHTML", "createElement"] {
        assert!(!bridge.contains(needle), "桥接脚本不碰界面（UI 仅由 Antigravity 负责）：发现 `{needle}`");
    }
}

#[test]
fn pump_pokes_the_ui_thread_with_the_driving_state() {
    let source = read("src/core.rs");
    let body = between(&source, "pub fn spawn_pump", "pub fn spawn_smoke");
    assert!(body.contains("__MDS_UI_BEAT__("), "泵线程须带着驾驶状态在 UI 线程上戳心跳");
    for field in ["enabled", "practice", "autonomous", "mode", "alliance"] {
        assert!(body.contains(field), "戳给 UI 线程的状态缺 `{field}`");
    }
}
