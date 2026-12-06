//! 壳层与 webview 的桥接（ADR-0020）：带初始化脚本创建主窗口。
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
pub fn create_main_window(app: &tauri::App, mode: WindowMode) -> tauri::Result<WebviewWindow> {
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
    // 先不显示，按目标屏原点建窗；建好后读回核对，核对通过才显示
    if let Ok((x, y)) = crate::test_screen::target_origin() {
        builder = builder.position(x, y);
    }
    // 置顶 + 所有桌面可见：别的窗口盖住（或当前在别的桌面）时 WKWebView 不执行页面脚本，页面类检查会凭空失败。
    let window = builder.visible(false).always_on_top(true).visible_on_all_workspaces(true).build()?;
    let placement = crate::test_screen::place_and_verify(&window)
        .map_err(|error| std::io::Error::other(format!("smoke window placement failed: {error}")))?;
    eprintln!("MDS_SMOKE: {placement}");
    window.show()?;
    Ok(window)
}
