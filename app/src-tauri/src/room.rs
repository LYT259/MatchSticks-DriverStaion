//! 联机练习房间（ADR-0024）：前端命令 → Swift 桥接层的房间命令。
//!
//! 这一层只搬运：把前端的参数整理成桥接层认的 JSON，调一次 `ds_core_room_call`，把结果原样交回前端。
//! 房间里的任何裁决（谁能做什么、Ready 过不过本地安全门、到点起不起跑、什么时候失能）都在
//! `Sources/DSCoreFFI/CoreBridge.swift`。这里没有、也不许有一条让机器人使能的路径：房间命令里没有使能、
//! 急停、模式、站位同步这类参数，也不碰机器人的连接配置。
//!
//! 参数命名（Issue #174 的教训）：Tauri 2 用 `heck::ToLowerCamelCase` 把 Rust 参数名换成 JS 字段名
//! （`host_ip` → `hostIp`，不是 `hostIP`）。所以这里只用小写单词加下划线组成的参数名，不用带大写字母的缩写；
//! 转换后的键名由 tests/room_bridge.rs 读 Tauri 自己生成的命令元数据（`tauri::command_metadata!`）逐字核对，
//! 不靠人推。
//!
//! 所有命令都标了 `(async)`：成员端发命令要往房主的 TCP 连接上写，写不下去时最长等一个发送超时；
//! 关房、离房还要等后台线程退出。这些都不能占着主线程，否则壳层戳 UI 线程心跳的 eval 排不上队，看门狗会触发。

use serde_json::{json, Value};
use tauri::State;

use crate::core::AppState;
use crate::ffi::Core;

/// 桥接层认的房间命令名（`MatchRoomBridge.Operation`）。只在 Rust 与 Swift 之间用，不是前端契约的一部分：
/// 前端只看下面的 Tauri 命令名。
pub mod operation {
    pub const STATUS: &str = "status";
    pub const INTERFACES: &str = "interfaces";
    pub const HOST_CREATE: &str = "host_create";
    pub const DISCOVERY_START: &str = "discovery_start";
    pub const DISCOVERY_CANCEL: &str = "discovery_cancel";
    pub const JOIN: &str = "join";
    pub const LEAVE: &str = "leave";
    pub const KICK_MEMBER: &str = "kick_member";
    pub const SET_READY: &str = "set_ready";
    pub const ASSIGN_STATION: &str = "assign_station";
    pub const SET_EDIT_GRANT: &str = "set_edit_grant";
    pub const SET_DURATION: &str = "set_duration";
    pub const START_MATCH: &str = "start_match";
    pub const ABORT_MATCH: &str = "abort_match";
    pub const RETURN_TO_LOBBY: &str = "return_to_lobby";
    pub const CLOSE_ROOM: &str = "close_room";

    // 显式门控的 MSRM v2 生命周期命令（MatchRoomBridge.Operation.v2*）。
    // 默认生产配置下 DSCoreFFI 的 v2Gate == .disabled（fail-closed），任何 v2_* 调用均返回 v2GateDisabled，
    // 不打开套接字，也不绕过门控。
    pub const V2_HOST_CREATE: &str = "v2_host_create";
    pub const V2_MEMBER_JOIN: &str = "v2_member_join";
    pub const V2_MEMBER_ADD_PATH: &str = "v2_member_add_path";
    pub const V2_MEMBER_DROP_PATH: &str = "v2_member_drop_path";
    pub const V2_ASSIGN_STATION: &str = "v2_assign_station";
    pub const V2_SET_READY: &str = "v2_set_ready";
    pub const V2_START_MATCH: &str = "v2_start_match";
    pub const V2_ABORT_MATCH: &str = "v2_abort_match";
    pub const V2_RETURN_TO_LOBBY: &str = "v2_return_to_lobby";
    pub const V2_TRIGGER_SPACE_ESTOP: &str = "v2_trigger_space_estop";
    pub const V2_TRIGGER_RETURN_DISABLE: &str = "v2_trigger_return_disable";
    pub const V2_RESET_LOCAL_ESTOP: &str = "v2_reset_local_estop";
    pub const V2_POLL: &str = "v2_poll";
    pub const V2_EXPORT_P7_BUNDLE: &str = "v2_export_p7_bundle";
    pub const V2_STOP: &str = "v2_stop";

    /// 全部 15 条显式门控的 MSRM v2 房间命令名（与 MatchRoomBridge.Operation.v2All 顺序逐项一致）。
    pub const V2_ALL: [&str; 15] = [
        V2_HOST_CREATE,
        V2_MEMBER_JOIN,
        V2_MEMBER_ADD_PATH,
        V2_MEMBER_DROP_PATH,
        V2_ASSIGN_STATION,
        V2_SET_READY,
        V2_START_MATCH,
        V2_ABORT_MATCH,
        V2_RETURN_TO_LOBBY,
        V2_TRIGGER_SPACE_ESTOP,
        V2_TRIGGER_RETURN_DISABLE,
        V2_RESET_LOCAL_ESTOP,
        V2_POLL,
        V2_EXPORT_P7_BUNDLE,
        V2_STOP,
    ];
}

/// 桥接层没给出合法回答时的错误码。
pub const BRIDGE_ERROR: &str = "bridgeError";
/// 桥接对象拿不到（C ABI 分配失败、锁中毒）。
pub const CORE_UNAVAILABLE: &str = "coreUnavailable";
/// 默认生产模式 v2Gate 关闭时的 fail-closed 错误码（MatchRoomBridge.Code.v2GateDisabled）。
pub const V2_GATE_DISABLED: &str = "v2GateDisabled";

fn failed(code: &str, detail: &str) -> Value {
    json!({ "ok": false, "code": code, "detail": detail })
}

/// 调桥接层并把它给的 JSON 原样交回；回答不是合法 JSON 时也回一个结构化的错误，不让 IPC 抛出一句看不懂的话。
fn call(core: &Core, operation: &str, arguments: Value) -> Value {
    match core.room_call(operation, &arguments.to_string()) {
        Some(text) => serde_json::from_str(&text)
            .unwrap_or_else(|error| failed(BRIDGE_ERROR, &format!("the bridge answered something that is not JSON: {error}"))),
        None => failed(BRIDGE_ERROR, "the bridge returned nothing"),
    }
}

fn command(state: &AppState, operation: &str, arguments: Value) -> Value {
    match state.core() {
        Ok(core) => call(&core, operation, arguments),
        Err(code) => failed(CORE_UNAVAILABLE, &format!("DSCoreFFI alloc failed ({code})")),
    }
}

// MARK: 参数整理（纯函数：前端的类型化参数 → 桥接层认的 JSON 对象）

/// 空串等同没选网卡：按系统路由收发。
fn optional_text(value: Option<&str>) -> Option<&str> {
    value.filter(|value| !value.is_empty())
}

pub fn host_create_arguments(host_name: &str, interface: Option<&str>) -> Value {
    let mut arguments = json!({ "hostName": host_name });
    if let Some(name) = optional_text(interface) {
        arguments["interface"] = Value::String(name.to_string());
    }
    arguments
}

pub fn discovery_start_arguments(room_code: &str) -> Value {
    json!({ "roomCode": room_code })
}

pub fn join_arguments(room_code: &str, name: &str, host_ip: Option<&str>, interface: Option<&str>) -> Value {
    let mut arguments = json!({ "roomCode": room_code, "name": name });
    if let Some(address) = optional_text(host_ip) {
        arguments["hostAddress"] = Value::String(address.to_string());
    }
    if let Some(name) = optional_text(interface) {
        arguments["interface"] = Value::String(name.to_string());
    }
    arguments
}

pub fn kick_member_arguments(member_id: i64) -> Value {
    json!({ "memberID": member_id })
}

pub fn set_ready_arguments(ready: bool) -> Value {
    json!({ "ready": ready })
}

pub fn assign_station_arguments(member_id: i64, station: Option<i64>) -> Value {
    json!({ "memberID": member_id, "station": station })
}

pub fn set_edit_grant_arguments(member_id: i64, phase: i64, allowed: bool) -> Value {
    json!({ "memberID": member_id, "phase": phase, "allowed": allowed })
}

pub fn set_duration_arguments(phase: i64, seconds: i64) -> Value {
    json!({ "phase": phase, "seconds": seconds })
}

// MARK: MSRM v2 参数整理（纯函数，与 MatchRoomBridge.swift 的 V2*Arguments 逐字段对齐）

pub fn v2_host_create_arguments(
    display_name: &str,
    room_code: Option<&str>,
    interface: Option<&str>,
    port: Option<i64>,
    loopback: Option<bool>,
    start_transport: Option<bool>,
) -> Value {
    let mut arguments = json!({ "displayName": display_name });
    if let Some(code) = room_code {
        arguments["roomCode"] = Value::String(code.to_string());
    }
    if let Some(name) = optional_text(interface) {
        arguments["interface"] = Value::String(name.to_string());
    }
    if let Some(port) = port {
        arguments["port"] = json!(port);
    }
    if let Some(loopback) = loopback {
        arguments["loopback"] = json!(loopback);
    }
    if let Some(start_transport) = start_transport {
        arguments["startTransport"] = json!(start_transport);
    }
    arguments
}

pub fn v2_member_join_arguments(
    room_code: &str,
    display_name: &str,
    host_address: Option<&str>,
    port: Option<i64>,
    path_kind: Option<&str>,
    interface: Option<&str>,
    loopback: Option<bool>,
) -> Value {
    let mut arguments = json!({ "roomCode": room_code, "displayName": display_name });
    if let Some(address) = optional_text(host_address) {
        arguments["hostAddress"] = Value::String(address.to_string());
    }
    if let Some(port) = port {
        arguments["port"] = json!(port);
    }
    if let Some(path_kind) = path_kind {
        arguments["pathKind"] = Value::String(path_kind.to_string());
    }
    if let Some(name) = optional_text(interface) {
        arguments["interface"] = Value::String(name.to_string());
    }
    if let Some(loopback) = loopback {
        arguments["loopback"] = json!(loopback);
    }
    arguments
}

pub fn v2_member_add_path_arguments(
    path_kind: &str,
    host_address: Option<&str>,
    port: Option<i64>,
    interface: Option<&str>,
    loopback: Option<bool>,
) -> Value {
    let mut arguments = json!({ "pathKind": path_kind });
    if let Some(address) = optional_text(host_address) {
        arguments["hostAddress"] = Value::String(address.to_string());
    }
    if let Some(port) = port {
        arguments["port"] = json!(port);
    }
    if let Some(name) = optional_text(interface) {
        arguments["interface"] = Value::String(name.to_string());
    }
    if let Some(loopback) = loopback {
        arguments["loopback"] = json!(loopback);
    }
    arguments
}

pub fn v2_member_drop_path_arguments(
    path_kind: Option<&str>,
    instance_id: Option<&str>,
    all: Option<bool>,
) -> Value {
    let mut arguments = json!({});
    if let Some(path_kind) = path_kind {
        arguments["pathKind"] = Value::String(path_kind.to_string());
    }
    if let Some(instance_id) = instance_id {
        arguments["instanceID"] = Value::String(instance_id.to_string());
    }
    if let Some(all) = all {
        arguments["all"] = json!(all);
    }
    arguments
}

pub fn v2_assign_station_arguments(member_id: i64, station: Option<i64>) -> Value {
    json!({ "memberID": member_id, "station": station })
}

pub fn v2_set_ready_arguments(ready: bool) -> Value {
    json!({ "ready": ready })
}

pub fn v2_start_match_arguments(match_id: Option<i64>, phase: Option<&str>) -> Value {
    let mut arguments = json!({});
    if let Some(match_id) = match_id {
        arguments["matchID"] = json!(match_id);
    }
    if let Some(phase) = phase {
        arguments["phase"] = Value::String(phase.to_string());
    }
    arguments
}

pub fn v2_abort_match_arguments() -> Value {
    json!({})
}

pub fn v2_return_to_lobby_arguments() -> Value {
    json!({})
}

pub fn v2_trigger_space_estop_arguments(scope: Option<&str>) -> Value {
    let mut arguments = json!({});
    if let Some(scope) = scope {
        arguments["scope"] = Value::String(scope.to_string());
    }
    arguments
}

pub fn v2_trigger_return_disable_arguments(scope: Option<&str>) -> Value {
    let mut arguments = json!({});
    if let Some(scope) = scope {
        arguments["scope"] = Value::String(scope.to_string());
    }
    arguments
}

pub fn v2_reset_local_estop_arguments() -> Value {
    json!({})
}

pub fn v2_poll_arguments(force: Option<bool>, now: Option<f64>) -> Value {
    let mut arguments = json!({});
    if let Some(force) = force {
        arguments["force"] = json!(force);
    }
    if let Some(now) = now {
        arguments["now"] = match serde_json::Number::from_f64(now) {
            Some(number) => Value::Number(number),
            // 显式保留非有限值，让桥接层拒绝为 invalidArgument，而不退化成 null 被误当成未传。
            None => Value::String("nonFinite".to_string()),
        };
    }
    arguments
}

pub fn v2_export_p7_bundle_arguments(
    directory: &str,
    overwrite: Option<bool>,
    written_at: Option<&str>,
) -> Value {
    let mut arguments = json!({ "directory": directory });
    if let Some(overwrite) = overwrite {
        arguments["overwrite"] = json!(overwrite);
    }
    if let Some(written_at) = optional_text(written_at) {
        arguments["writtenAt"] = Value::String(written_at.to_string());
    }
    arguments
}

pub fn v2_stop_arguments() -> Value {
    json!({})
}

// MARK: Tauri 命令
//
// 每条命令返回的都是 JSON 对象：{ok, code, detail, room, …}。ok 为 false 时 code 是 ADR-0024 第 5 节的错误码。
// 数字参数一律收 i64：越界的值交给桥接层回结构化的错误码，而不是让 IPC 在反序列化那一步抛异常。

#[tauri::command(async)]
pub fn room_status(state: State<'_, AppState>) -> Value {
    command(&state, operation::STATUS, json!({}))
}

#[tauri::command(async)]
pub fn room_interfaces(state: State<'_, AppState>) -> Value {
    command(&state, operation::INTERFACES, json!({}))
}

#[tauri::command(async)]
pub fn room_host_create(state: State<'_, AppState>, host_name: String, interface: Option<String>) -> Value {
    command(&state, operation::HOST_CREATE, host_create_arguments(&host_name, interface.as_deref()))
}

#[tauri::command(async)]
pub fn room_discovery_start(state: State<'_, AppState>, room_code: String) -> Value {
    command(&state, operation::DISCOVERY_START, discovery_start_arguments(&room_code))
}

#[tauri::command(async)]
pub fn room_discovery_cancel(state: State<'_, AppState>) -> Value {
    command(&state, operation::DISCOVERY_CANCEL, json!({}))
}

#[tauri::command(async)]
pub fn room_join(
    state: State<'_, AppState>,
    room_code: String,
    name: String,
    host_ip: Option<String>,
    interface: Option<String>,
) -> Value {
    command(&state, operation::JOIN, join_arguments(&room_code, &name, host_ip.as_deref(), interface.as_deref()))
}

#[tauri::command(async)]
pub fn room_leave(state: State<'_, AppState>) -> Value {
    command(&state, operation::LEAVE, json!({}))
}

#[tauri::command(async)]
pub fn room_kick_member(state: State<'_, AppState>, member_id: i64) -> Value {
    command(&state, operation::KICK_MEMBER, kick_member_arguments(member_id))
}

#[tauri::command(async)]
pub fn room_set_ready(state: State<'_, AppState>, ready: bool) -> Value {
    command(&state, operation::SET_READY, set_ready_arguments(ready))
}

#[tauri::command(async)]
pub fn room_assign_station(state: State<'_, AppState>, member_id: i64, station: Option<i64>) -> Value {
    command(&state, operation::ASSIGN_STATION, assign_station_arguments(member_id, station))
}

#[tauri::command(async)]
pub fn room_set_edit_grant(state: State<'_, AppState>, member_id: i64, phase: i64, allowed: bool) -> Value {
    command(&state, operation::SET_EDIT_GRANT, set_edit_grant_arguments(member_id, phase, allowed))
}

#[tauri::command(async)]
pub fn room_set_duration(state: State<'_, AppState>, phase: i64, seconds: i64) -> Value {
    command(&state, operation::SET_DURATION, set_duration_arguments(phase, seconds))
}

#[tauri::command(async)]
pub fn room_start_match(state: State<'_, AppState>) -> Value {
    command(&state, operation::START_MATCH, json!({}))
}

#[tauri::command(async)]
pub fn room_abort_match(state: State<'_, AppState>) -> Value {
    command(&state, operation::ABORT_MATCH, json!({}))
}

#[tauri::command(async)]
pub fn room_return_to_lobby(state: State<'_, AppState>) -> Value {
    command(&state, operation::RETURN_TO_LOBBY, json!({}))
}

#[tauri::command(async)]
pub fn room_close_room(state: State<'_, AppState>) -> Value {
    command(&state, operation::CLOSE_ROOM, json!({}))
}

// MARK: 显式门控的 MSRM v2 Tauri 命令（默认 fail-closed：生产 v2Gate == .disabled 时由 DSCoreFFI 返回 v2GateDisabled）

#[tauri::command(async)]
pub fn room_v2_host_create(
    state: State<'_, AppState>,
    display_name: String,
    room_code: Option<String>,
    interface: Option<String>,
    port: Option<i64>,
    loopback: Option<bool>,
    start_transport: Option<bool>,
) -> Value {
    command(
        &state,
        operation::V2_HOST_CREATE,
        v2_host_create_arguments(
            &display_name,
            room_code.as_deref(),
            interface.as_deref(),
            port,
            loopback,
            start_transport,
        ),
    )
}

#[tauri::command(async)]
pub fn room_v2_member_join(
    state: State<'_, AppState>,
    room_code: String,
    display_name: String,
    host_address: Option<String>,
    port: Option<i64>,
    path_kind: Option<String>,
    interface: Option<String>,
    loopback: Option<bool>,
) -> Value {
    command(
        &state,
        operation::V2_MEMBER_JOIN,
        v2_member_join_arguments(
            &room_code,
            &display_name,
            host_address.as_deref(),
            port,
            path_kind.as_deref(),
            interface.as_deref(),
            loopback,
        ),
    )
}

#[tauri::command(async)]
pub fn room_v2_member_add_path(
    state: State<'_, AppState>,
    path_kind: String,
    host_address: Option<String>,
    port: Option<i64>,
    interface: Option<String>,
    loopback: Option<bool>,
) -> Value {
    command(
        &state,
        operation::V2_MEMBER_ADD_PATH,
        v2_member_add_path_arguments(
            &path_kind,
            host_address.as_deref(),
            port,
            interface.as_deref(),
            loopback,
        ),
    )
}

#[tauri::command(async)]
pub fn room_v2_member_drop_path(
    state: State<'_, AppState>,
    path_kind: Option<String>,
    instance_id: Option<String>,
    all: Option<bool>,
) -> Value {
    command(
        &state,
        operation::V2_MEMBER_DROP_PATH,
        v2_member_drop_path_arguments(path_kind.as_deref(), instance_id.as_deref(), all),
    )
}

#[tauri::command(async)]
pub fn room_v2_assign_station(state: State<'_, AppState>, member_id: i64, station: Option<i64>) -> Value {
    command(&state, operation::V2_ASSIGN_STATION, v2_assign_station_arguments(member_id, station))
}

#[tauri::command(async)]
pub fn room_v2_set_ready(state: State<'_, AppState>, ready: bool) -> Value {
    command(&state, operation::V2_SET_READY, v2_set_ready_arguments(ready))
}

#[tauri::command(async)]
pub fn room_v2_start_match(state: State<'_, AppState>, match_id: Option<i64>, phase: Option<String>) -> Value {
    command(&state, operation::V2_START_MATCH, v2_start_match_arguments(match_id, phase.as_deref()))
}

#[tauri::command(async)]
pub fn room_v2_abort_match(state: State<'_, AppState>) -> Value {
    command(&state, operation::V2_ABORT_MATCH, v2_abort_match_arguments())
}

#[tauri::command(async)]
pub fn room_v2_return_to_lobby(state: State<'_, AppState>) -> Value {
    command(&state, operation::V2_RETURN_TO_LOBBY, v2_return_to_lobby_arguments())
}

#[tauri::command(async)]
pub fn room_v2_trigger_space_estop(state: State<'_, AppState>, scope: Option<String>) -> Value {
    command(&state, operation::V2_TRIGGER_SPACE_ESTOP, v2_trigger_space_estop_arguments(scope.as_deref()))
}

#[tauri::command(async)]
pub fn room_v2_trigger_return_disable(state: State<'_, AppState>, scope: Option<String>) -> Value {
    command(&state, operation::V2_TRIGGER_RETURN_DISABLE, v2_trigger_return_disable_arguments(scope.as_deref()))
}

#[tauri::command(async)]
pub fn room_v2_reset_local_estop(state: State<'_, AppState>) -> Value {
    command(&state, operation::V2_RESET_LOCAL_ESTOP, v2_reset_local_estop_arguments())
}

#[tauri::command(async)]
pub fn room_v2_poll(state: State<'_, AppState>, force: Option<bool>, now: Option<f64>) -> Value {
    command(&state, operation::V2_POLL, v2_poll_arguments(force, now))
}

#[tauri::command(async)]
pub fn room_v2_export_p7_bundle(
    state: State<'_, AppState>,
    directory: String,
    overwrite: Option<bool>,
    written_at: Option<String>,
) -> Value {
    command(
        &state,
        operation::V2_EXPORT_P7_BUNDLE,
        v2_export_p7_bundle_arguments(&directory, overwrite, written_at.as_deref()),
    )
}

#[tauri::command(async)]
pub fn room_v2_stop(state: State<'_, AppState>) -> Value {
    command(&state, operation::V2_STOP, v2_stop_arguments())
}
