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
}

/// 桥接层没给出合法回答时的错误码。
pub const BRIDGE_ERROR: &str = "bridgeError";
/// 桥接对象拿不到（C ABI 分配失败、锁中毒）。
pub const CORE_UNAVAILABLE: &str = "coreUnavailable";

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
