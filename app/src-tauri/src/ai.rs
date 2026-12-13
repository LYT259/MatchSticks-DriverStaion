//! ADR-0025。主窗口只传有类型的人工请求，策略、授权、运行态锁和停机在同一个 CoreBridge 内处理。
use crate::core::AppState;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::{json, Value};
use tauri::{State, WebviewWindow};

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Level { Off, ReadOnly, SimOnly, AskBeforeAct, BenchTuning, FullAccess }

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
enum Mode { Teleop, Autonomous, Test, Practice }

// 缺省项由 DSCore 取预设。显式 null 不能悄悄抹掉一个限制。
fn present<'de, T: Deserialize<'de>, D: Deserializer<'de>>(d: D) -> Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Policy {
    level: Level,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    guardrails: Option<Guardrails>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Guardrails {
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    allow_real_robot: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    max_enable_duration_seconds: Option<f64>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    lease_interval_seconds: Option<f64>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    max_stick_magnitude: Option<f64>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    allowed_modes: Option<Vec<Mode>>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    allow_virtual_input: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    #[serde(rename = "allowNT4Write")]
    allow_nt4_write: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    nt4_write_prefix_allowlist: Option<Vec<String>>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    require_per_enable_approval: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    allow_restart_robot_code: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    #[serde(rename = "allowRebootRoboRIO")]
    allow_reboot_robo_rio: Option<bool>,
    #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
    idle_revoke_seconds: Option<f64>,
}

fn command(state: &AppState, window: &WebviewWindow, op: &'static str, args: Value) -> Value {
    // 只信任打包的本地主窗口。远程页面、开发服务器和其他窗口都不能冒充操作员。
    let trusted = window.label() == "main" && window.url().is_ok_and(|url| {
        let origin = if cfg!(windows) { ("http", "tauri.localhost") } else { ("tauri", "localhost") };
        url.port().is_none() && url.username().is_empty() && url.password().is_none()
            && url.scheme() == origin.0 && url.host_str() == Some(origin.1)
    });
    if !trusted {
        return json!({"ok":false,"error":{"code":"DENIED_BY_POLICY","reason":"desktop_window_required"}});
    }
    state.core().ok()
        .and_then(|core| core.ai_call(op, &args.to_string()))
        .and_then(|body| serde_json::from_str(&body).ok())
        .unwrap_or_else(|| json!({"ok":false,"error":{"code":"UNAVAILABLE","reason":"desktop_unavailable"}}))
}

fn page(before: Option<i64>, limit: Option<u32>) -> Value {
    let mut args = json!({});
    if let Some(cursor) = before { args["before"] = json!(cursor); }
    if let Some(size) = limit { args["limit"] = json!(size); }
    args
}

#[tauri::command(async)]
pub fn ai_snapshot(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "snapshot", json!({}))
}

#[tauri::command(async)]
pub fn ai_policy_update(state: State<'_, AppState>, window: WebviewWindow, policy: Policy) -> Value {
    command(&state, &window, "policy_update", json!(policy))
}

#[tauri::command(async)]
pub fn ai_listen(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "listen", json!({}))
}

#[tauri::command(async)]
pub fn ai_decide(state: State<'_, AppState>, window: WebviewWindow, request_id: String, approve: bool) -> Value {
    command(&state, &window, "decide", json!({"requestId":request_id,"approve":approve}))
}

#[tauri::command(async)]
pub fn ai_pause(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "pause", json!({}))
}

#[tauri::command(async)]
pub fn ai_resume(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "resume", json!({}))
}

#[tauri::command(async)]
pub fn ai_cutoff(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "cutoff", json!({}))
}

#[tauri::command(async)]
pub fn ai_audit_page(state: State<'_, AppState>, window: WebviewWindow, before: Option<i64>, limit: Option<u32>) -> Value {
    command(&state, &window, "audit_page", page(before, limit))
}

#[tauri::command(async)]
pub fn ai_audit_export(state: State<'_, AppState>, window: WebviewWindow, before: Option<i64>, limit: Option<u32>) -> Value {
    command(&state, &window, "audit_export", page(before, limit))
}

#[tauri::command(async)]
pub fn ai_cli_health(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "cli_health", json!({}))
}

#[tauri::command(async)]
pub fn ai_cli_install(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "cli_install", json!({}))
}

#[tauri::command(async)]
pub fn ai_cli_uninstall(state: State<'_, AppState>, window: WebviewWindow) -> Value {
    command(&state, &window, "cli_uninstall", json!({}))
}
