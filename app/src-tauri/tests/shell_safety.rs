//! Tauri 壳安全对等（ADR-0021）的回归。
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
fn only_the_heartbeat_command_and_the_smoke_actor_reach_ds_core_heartbeat() {
    // 壳层里只有两处可以碰桥接层的心跳：core_heartbeat 命令（由 webview 的 UI 线程经 Tauri IPC 调用），
    // 以及冒烟里扮演前端 UI 线程的 beat 闭包。泵线程、监听线程、生命周期监视都不得代打。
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
    assert_eq!(callers.len(), 2, "壳层里只允许有两处 `.heartbeat(` 调用：{callers:#?}");
    assert!(callers.iter().all(|caller| caller.starts_with("core.rs:")), "两处调用都必须在 core.rs：{callers:#?}");
    let source = read("src/core.rs");
    let command = between(&source, "pub fn core_heartbeat", "#[tauri::command]");
    assert!(command.contains(".heartbeat()"), "第一处必须属于 core_heartbeat 命令（webview 的 UI 线程经 IPC 调用）：{command}");
    let smoke = between(&source, "pub fn spawn_smoke", "pub fn spawn_reference");
    let actor = between(smoke, "let beat = ", "let status_now");
    assert!(actor.contains("core.heartbeat()"), "第二处只能是冒烟里扮演前端 UI 线程的 beat 闭包：{actor}");
    assert_eq!(command.matches(".heartbeat(").count() + actor.matches(".heartbeat(").count(), 2,
        "两处之外不得再有调用（泵线程、监听线程、生命周期监视都不许代打心跳）");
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
fn loopback_guard_matches_the_swift_bridge_truth_table() {
    // 与 CoreBridgeSafetyTests.coreBridgeLoopbackHostTests 是同一张表（审计 follow-up P2/P3）：桥接层的
    // isLoopbackHost 已按这里的 is_loopback_target 收紧，两侧必须逐项一致。改任何一侧都要同步另一侧。
    for host in ["127.0.0.1", "127.12.34.56", "127.0.0.127", "127.1.2.3", "::1", "[::1]", "localhost", "LOCALHOST", "Localhost",
                 "[localhost]", "127.0.0.\u{30}"] {
        assert!(is_loopback_target(host), "{host:?} 是回环地址");
    }
    for host in [
        "", "0.0.0.0", "::", "10.0.0.5", "172.22.11.2", "192.168.1.127",
        // 取值越界与前导零
        "127.0.0.256", "127.999.0.1", "127.001.0.1", "127.000.000.001", "127.0.0.-1", "127.0.0.+1", "127.0.0.1a",
        // 段数不对、缩写、空段、端口
        "127.1", "127.0.0", "127.0.0.1.5", "127..0.1", "127.0.0.", ".127.0.0.1", "127.0.0.1:1110",
        // 主机名后缀与空白
        "127.0.0.1.evil.example", "localhost.evil.example", "localhost.", "localhost.evil", " 127.0.0.1", "127.0.0.1 ", "\t127.0.0.1",
        // IPv4 映射 IPv6 不认，其他 IPv6 更不认
        "::ffff:127.0.0.1", "::ffff:127.evil", "::ffff:10.0.0.5", "fe80::1", "[::]",
        "roborio-254-frc.local",
        // 非 ASCII 数字
        "127.0.0.\u{0661}",
    ] {
        assert!(!is_loopback_target(host), "{host:?} 不是回环地址：探针豁免与冒烟只能指向本机");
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
    assert!(lib.contains("shell::create_main_window(app,"), "主窗口必须由壳层创建并带上桥接脚本");
    let shell = read("src/shell.rs");
    assert!(shell.contains("include_str!(\"shell_bridge.js\")") && shell.contains(".initialization_script(BRIDGE_SCRIPT)"),
        "主窗口须经 initialization_script 带上壳层桥接脚本");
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

// MARK: 纯失能通道：不夹带模式 / 站位

#[test]
fn disable_command_is_registered_and_reaches_the_bridge() {
    // 前端「失能」按钮原先发 core_set_control(false, false, status.mode, status.alliance)。那条请求带着前端
    // 缓存的上一帧模式 / 站位，Practice 刚切阶段时会过期（审计 follow-up P1）。独立验收要求给前端一条
    // 纯失能通道：不夹带模式 / 站位，直通 ds_core_trigger_disable。界面交接时按钮改走这里。
    let lib = read("src/lib.rs");
    let handler = between(&lib, "generate_handler![", "])");
    assert!(
        handler.lines().any(|line| line.trim() == "core::core_trigger_disable,"),
        "core_trigger_disable 必须注册为 Tauri 命令：\n{handler}"
    );
    let source = read("src/core.rs");
    let command = between(&source, "pub fn core_trigger_disable", "#[tauri::command]");
    assert!(command.contains("c.trigger_disable()"), "core_trigger_disable 必须直通桥接层的 trigger_disable：\n{command}");
    assert!(!command.contains("set_control"), "纯失能通道不得经过 set_control：\n{command}");
}

// MARK: 窗口关闭 → 失能只认主窗口

#[test]
fn window_close_disable_only_listens_to_the_main_window() {
    // 关窗失能是生命周期边界；辅助窗口（诊断遮挡窗等）开关不代表驾驶界面没了，不能误触发。
    let lib = read("src/lib.rs");
    let start = lib.find(".on_window_event(").expect("on_window_event handler");
    let handler = &lib[start..start + lib[start..].find(".setup(").expect("setup")];
    let filter = handler.find("if window.label() != \"main\" {").expect("handler filters on the main label");
    let disable = handler.find("lifecycle_disable(Lifecycle::WINDOW_CLOSED)").expect("window-closed disable");
    assert!(filter < disable, "主窗口过滤必须挡在失能之前");
    assert!(handler.contains("CloseRequested") && handler.contains("Destroyed"));
}

// MARK: 测试模式窗口非抢焦与非跨桌面置顶守卫（不改动生产模式 WindowMode::Normal）

#[test]
fn test_window_modes_avoid_unconditional_floating_and_focus_stealing() {
    let shell = read("src/shell.rs");
    let create_fn = between(&shell, "pub fn create_main_window", "fn smoke_window_macos");
    // 生产路径必须保持原样直接 return builder.build()，不受测试模式开关影响。
    let normal_branch = between(create_fn, "if mode == WindowMode::Normal {", "}");
    assert!(normal_branch.contains("return builder.build();"), "生产模式必须原样创建窗口：{normal_branch}");
    // 测试模式必须禁用初始聚焦，且不得无条件开启 always_on_top / visible_on_all_workspaces。
    assert!(create_fn.contains("builder.focused(false)"), "测试模式必须设 focused(false)：{create_fn}");
    assert!(create_fn.contains("if float_over_all {") && create_fn.contains("MDS_SMOKE_FLOAT"),
        "跨桌面置顶只允许在遮挡探针或显式 MDS_SMOKE_FLOAT=1 时启用：{create_fn}");

    let core = read("src/core.rs");
    let smoke_fn = between(&core, "pub fn spawn_smoke", "pub fn spawn_ui_liveness_probe");
    assert!(smoke_fn.contains("show_window_without_activating"), "冒烟阶段必须非激活显示窗口");
    assert!(smoke_fn.contains("hide_window"), "冒烟验完 WKWebView 后必须立即隐藏窗口");
    assert!(smoke_fn.contains("app active=false") && smoke_fn.contains("key=false"),
        "冒烟必须断言应用未激活且窗口未抢 key 焦点");

    let ref_fn = &core[core.find("pub fn spawn_reference").expect("spawn_reference")..];
    assert!(!ref_fn.contains("set_always_on_top(true)"), "基准截图（screencapture -l）不得强行置顶");
    assert!(!ref_fn.contains("set_focus()"), "基准截图不得抢占前台焦点");
}

// MARK: 摄像头 MOCK 通道严格回环 IPC 守卫（Issue #708 / #710）

#[test]
fn camera_mock_frame_command_is_registered_and_takes_zero_url_parameters() {
    let lib = read("src/lib.rs");
    let handler = between(&lib, "generate_handler![", "])");
    assert!(
        handler.lines().any(|line| line.trim() == "camera::camera_fetch_mock_frame,"),
        "camera_fetch_mock_frame 必须注册为 Tauri 命令：\n{handler}"
    );
    let camera = read("src/camera.rs");
    assert!(
        camera.contains("pub async fn camera_fetch_mock_frame() -> Result<String, String>"),
        "camera_fetch_mock_frame 严禁接收前端传入的任何 URL / host / port / path 参数"
    );
    assert!(
        camera.contains("Ipv4Addr::LOCALHOST") && camera.contains("MOCK_CAMERA_PORT: u16 = 6769"),
        "camera_fetch_mock_frame 必须硬编码为 127.0.0.1:6769"
    );
    // 严格 CSP 仍不得为摄像头通道放宽 connect-src
    let config = config("tauri.conf.json");
    let csp = config["app"]["security"]["csp"].as_str().expect("csp");
    assert!(
        !csp.contains("6769") && !csp.contains("127.0.0.1"),
        "不得放宽生产 CSP 的 connect-src 来绕过摄像头抓取：{csp}"
    );
    assert!(
        directive(csp, "img-src").contains("data:"),
        "img-src 必须允许 data: 以显示 camera_fetch_mock_frame 返回的 data URL：{csp}"
    );
}

// MARK: macOS App Nap retain 与 kCFRunLoopCommonModes 守卫（Issue #710）

#[test]
fn macos_lifecycle_retains_app_nap_token_and_uses_common_modes() {
    let source = read("src/lifecycle.rs");
    let start = source.find("#[cfg(target_os = \"macos\")]\nmod platform {").expect("macOS platform module");
    let end = source[start..].find("// MARK: Windows").expect("Windows section");
    let macos = &source[start..start + end];
    assert!(macos.contains("objc_retain("), "beginActivityWithOptions:reason: 返回值必须显式 objc_retain");
    assert!(macos.contains("objc_release(") && macos.contains("endActivity:"), "结束或 Drop 必须调用 endActivity: 并 objc_release");
    assert!(macos.contains("MACOS_CONTROL_LOOP_ACTIVITY_OPTIONS"), "必须使用与 DSModel.controlLoopActivityOptions 一致的标志");
    assert!(macos.contains("kCFRunLoopCommonModes"), "IOKit 睡眠源必须挂到 kCFRunLoopCommonModes");
    assert!(!macos.contains("kCFRunLoopDefaultMode"), "IOKit 睡眠源不得再挂在 kCFRunLoopDefaultMode");
}
