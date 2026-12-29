//! 壳层与 webview 的桥接（ADR-0021）：带初始化脚本创建主窗口。
//!
//! Tauri 配置本身不支持给窗口挂初始化脚本，所以 `tauri.conf.json` 里主窗口 `create: false`，由这里创建。
//! 注入脚本（shell_bridge.js）在页面任何脚本之前运行、不受页面 CSP 约束，只做 UI 线程与安全命令之间的桥。
use tauri::{WebviewWindow, WebviewWindowBuilder};

pub const BRIDGE_SCRIPT: &str = include_str!("shell_bridge.js");

/// 主窗口怎么开。
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum WindowMode {
    /// 正常运行：可见窗口。
    Normal,
    /// 冒烟（MDS_SMOKE）与 UI 线程存活探针（MDS_PROBE=ui-liveness）：窗口必须可见——隐藏的 WKWebView
    /// 不执行脚本，页面加载与 CSP 的断言无从谈起（实测：隐藏窗口里连壳层 `eval` 进去的脚本都不跑）。
    /// 可见窗口按规则放在内建屏上并读回核对，而且在首次显示之前就定位好，不会先在别的屏上闪一下。
    Smoke,
}

impl WindowMode {
    pub fn from_env() -> Self {
        if std::env::var("MDS_SMOKE").is_ok() || std::env::var("MDS_PROBE").is_ok() { Self::Smoke } else { Self::Normal }
    }
}

/// 创建主窗口并带上壳层桥接脚本。
pub fn create_main_window(app: &mut tauri::App, mode: WindowMode) -> tauri::Result<WebviewWindow> {
    if mode != WindowMode::Normal {
        #[cfg(target_os = "macos")]
        {
            // 通过 Tauri 官方 API 设 Prohibited，从系统层禁止测试进程激活前台或成为 key 窗口。
            // 仅限测试模式（WindowMode::Smoke），生产模式（WindowMode::Normal）保持原样。
            app.set_activation_policy(tauri::ActivationPolicy::Prohibited);
        }
    }
    let config = app
        .config()
        .app
        .windows
        .iter()
        .find(|window| window.label == "main")
        .cloned()
        .expect("tauri.conf.json must define the main window");
    let mut builder = WebviewWindowBuilder::from_config(app.handle(), &config)?.initialization_script(BRIDGE_SCRIPT);
    if mode == WindowMode::Normal {
        return builder.build();
    }
    // 测试模式绝不抢占前台焦点。
    builder = builder.focused(false);
    // 先按目标屏原点定位，首次显示就在正确的屏上，不会先在别的屏上闪一下
    if let Ok((x, y)) = crate::test_screen::target_origin() {
        builder = builder.position(x, y);
    }
    // 默认关闭跨桌面置顶（always_on_top / visible_on_all_workspaces），避免日常或全量验证干扰用户工作桌面。
    // 仅在专门测量遮挡的探针（MDS_PROBE=ui-liveness）或调用方显式指定 MDS_SMOKE_FLOAT=1 时启用。
    let float_over_all = std::env::var("MDS_PROBE").as_deref() == Ok("ui-liveness")
        || std::env::var("MDS_SMOKE_FLOAT").as_deref() == Ok("1");
    if float_over_all {
        builder = builder.always_on_top(true).visible_on_all_workspaces(true);
    }
    #[cfg(target_os = "macos")]
    {
        smoke_window_macos(builder)
    }
    #[cfg(not(target_os = "macos"))]
    {
        smoke_window_other(builder)
    }
}

/// macOS：仅测试模式设为 accessory 避免抢占前台；先隐藏建窗并落内建屏核对。
/// - MDS_SMOKE 模式下：保持隐藏先跑完后端安全断言（①–⑧），直到步骤 ⑨ 验证 WKWebView 页面脚本与 CSP 时
///   才通过 `show_window_without_activating` 短暂显示并回读屏幕，结束后立即隐藏。
/// - MDS_PROBE 等模式：核对落屏后以非激活方式显示。
#[cfg(target_os = "macos")]
fn smoke_window_macos(builder: WebviewWindowBuilder<'_, tauri::Wry, tauri::AppHandle>) -> tauri::Result<WebviewWindow> {
    crate::test_screen::prepare_non_activating_test_app();
    let window = builder.visible(false).build()?;
    let placement = crate::test_screen::place_and_verify(&window)
        .map_err(|error| std::io::Error::other(format!("smoke window placement failed: {error}")))?;
    eprintln!("MDS_SMOKE: {placement}");
    let defer_show_for_smoke = std::env::var("MDS_SMOKE").is_ok()
        || std::env::var("MDS_PROBE").as_deref() == Ok("webview-smoke");
    if !defer_show_for_smoke {
        let shown = crate::test_screen::show_window_without_activating(&window)
            .map_err(|error| std::io::Error::other(format!("smoke window show failed: {error}")))?;
        eprintln!("MDS_SMOKE: shown {shown}");
    }
    Ok(window)
}

/// 其他平台：「只落内建屏」是 macOS 上的规则，这里无从核对；照常显示并如实说明。
/// （隐藏的 GTK 窗口拿不到显示器，照搬 macOS 的流程会在这里直接起不来。）
#[cfg(not(target_os = "macos"))]
fn smoke_window_other(builder: WebviewWindowBuilder<'_, tauri::Wry, tauri::AppHandle>) -> tauri::Result<WebviewWindow> {
    let window = builder.build()?;
    eprintln!("MDS_SMOKE: MDS_REFERENCE: window screen placement is not verified on this platform");
    Ok(window)
}
