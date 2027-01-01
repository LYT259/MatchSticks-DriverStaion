//! 联机练习房间的 Rust 侧回归（ADR-0024）。
//!
//! 三件事：
//!   ① 前端契约：Tauri 命令名、注册情况，以及每条命令的 JS 字段名。字段名不是人推的——读 Tauri 宏自己生成的
//!      命令元数据（`tauri::command_metadata!`，键名由 `heck::ToLowerCamelCase` 换算），与下面的 CONTRACT 表
//!      逐字比对。Issue #174 就是 `reboot_roborio` 被换算成 `rebootRoborio`、前端却写 `rebootRoboRio`。
//!   ② 反序列化：ADR-0024 第 2 节写明的前端载荷，按 serde 的驼峰规则确实落得到各条命令的类型化参数上。
//!   ③ Rust ↔ Swift ↔ 真回环：两座桥经 C ABI 组一间房，走完发现、入房、站位、授权、改时长、离房、关房；
//!      没有机器人连接时 Ready 与开赛一律被本地安全门拒绝。
#![allow(non_snake_case)]

use std::path::PathBuf;
use std::time::{Duration, Instant};

use matchsticks_driver_station_lib::ffi::Core;
use matchsticks_driver_station_lib::room;
use serde::Deserialize;
use serde_json::Value;

/// 前端契约（与 ADR-0024 第 2 节的表逐字一致）：v1 Tauri 命令名 → 前端 `invoke` 时传的字段名，按声明顺序。
/// 每条命令的第一个参数都是壳层注入的 `State`，前端不传，所以单列在 `INJECTED` 里。
const CONTRACT: &[(&str, &[&str])] = &[
    ("room_status", &[]),
    ("room_interfaces", &[]),
    ("room_host_create", &["hostName", "interface"]),
    ("room_discovery_start", &["roomCode"]),
    ("room_discovery_cancel", &[]),
    ("room_join", &["roomCode", "name", "hostIp", "interface"]),
    ("room_leave", &[]),
    ("room_kick_member", &["memberId"]),
    ("room_set_ready", &["ready"]),
    ("room_assign_station", &["memberId", "station"]),
    ("room_set_edit_grant", &["memberId", "phase", "allowed"]),
    ("room_set_duration", &["phase", "seconds"]),
    ("room_start_match", &[]),
    ("room_abort_match", &[]),
    ("room_return_to_lobby", &[]),
    ("room_close_room", &[]),
];

/// 显式门控的 MSRM v2 前端契约（15 条命令，与 MatchRoomBridge.Operation.v2All 逐项对应）：
/// 默认生产模式 v2Gate == .disabled（fail-closed），仅经 room_call 转发，不绕过门控。
const V2_CONTRACT: &[(&str, &[&str])] = &[
    ("room_v2_host_create", &["displayName", "roomCode", "interface", "port", "loopback", "startTransport"]),
    ("room_v2_member_join", &["roomCode", "displayName", "hostAddress", "port", "pathKind", "interface", "loopback"]),
    ("room_v2_member_add_path", &["pathKind", "hostAddress", "port", "interface", "loopback"]),
    ("room_v2_member_drop_path", &["pathKind", "instanceId", "all"]),
    ("room_v2_assign_station", &["memberId", "station"]),
    ("room_v2_set_ready", &["ready"]),
    ("room_v2_start_match", &["matchId", "phase"]),
    ("room_v2_abort_match", &[]),
    ("room_v2_return_to_lobby", &[]),
    ("room_v2_trigger_space_estop", &["scope"]),
    ("room_v2_trigger_return_disable", &["scope"]),
    ("room_v2_reset_local_estop", &[]),
    ("room_v2_poll", &["force", "now"]),
    ("room_v2_export_p7_bundle", &["directory", "overwrite", "writtenAt"]),
    ("room_v2_stop", &[]),
];

fn all_contracts() -> Vec<(&'static str, &'static [&'static str])> {
    CONTRACT.iter().chain(V2_CONTRACT.iter()).copied().collect()
}
/// Tauri 注入、不从载荷里读的参数在元数据里的键名（就是它在函数签名里的名字，同样被换了大小写）。
const INJECTED: &str = "state";

fn manifest_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn read(relative: &str) -> String {
    let path = manifest_dir().join(relative);
    std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()))
}

/// 每条房间命令的元数据：路径最后一段作命令名。
macro_rules! metadata {
    ($($command:path),* $(,)?) => {
        [$(( stringify!($command).rsplit("::").next().unwrap(), tauri::command_metadata!($command) ),)*]
    };
}

fn room_metadata() -> Vec<(&'static str, tauri::ipc::CommandMetadata)> {
    metadata![
        matchsticks_driver_station_lib::room::room_status,
        matchsticks_driver_station_lib::room::room_interfaces,
        matchsticks_driver_station_lib::room::room_host_create,
        matchsticks_driver_station_lib::room::room_discovery_start,
        matchsticks_driver_station_lib::room::room_discovery_cancel,
        matchsticks_driver_station_lib::room::room_join,
        matchsticks_driver_station_lib::room::room_leave,
        matchsticks_driver_station_lib::room::room_kick_member,
        matchsticks_driver_station_lib::room::room_set_ready,
        matchsticks_driver_station_lib::room::room_assign_station,
        matchsticks_driver_station_lib::room::room_set_edit_grant,
        matchsticks_driver_station_lib::room::room_set_duration,
        matchsticks_driver_station_lib::room::room_start_match,
        matchsticks_driver_station_lib::room::room_abort_match,
        matchsticks_driver_station_lib::room::room_return_to_lobby,
        matchsticks_driver_station_lib::room::room_close_room,
        matchsticks_driver_station_lib::room::room_v2_host_create,
        matchsticks_driver_station_lib::room::room_v2_member_join,
        matchsticks_driver_station_lib::room::room_v2_member_add_path,
        matchsticks_driver_station_lib::room::room_v2_member_drop_path,
        matchsticks_driver_station_lib::room::room_v2_assign_station,
        matchsticks_driver_station_lib::room::room_v2_set_ready,
        matchsticks_driver_station_lib::room::room_v2_start_match,
        matchsticks_driver_station_lib::room::room_v2_abort_match,
        matchsticks_driver_station_lib::room::room_v2_return_to_lobby,
        matchsticks_driver_station_lib::room::room_v2_trigger_space_estop,
        matchsticks_driver_station_lib::room::room_v2_trigger_return_disable,
        matchsticks_driver_station_lib::room::room_v2_reset_local_estop,
        matchsticks_driver_station_lib::room::room_v2_poll,
        matchsticks_driver_station_lib::room::room_v2_export_p7_bundle,
        matchsticks_driver_station_lib::room::room_v2_stop,
    ]
    .into_iter()
    .collect()
}

// MARK: ① 前端契约

#[test]
fn command_names_and_js_keys_match_the_contract() {
    assert_eq!(CONTRACT.len(), 16, "v1 房间命令数固定为 16");
    assert_eq!(V2_CONTRACT.len(), 15, "MSRM v2 门控房间命令数固定为 15");
    assert_eq!(room::operation::V2_ALL.len(), V2_CONTRACT.len(), "operation::V2_ALL 必须与 V2_CONTRACT 一一对应");
    for ((cmd_name, _), op_name) in V2_CONTRACT.iter().zip(room::operation::V2_ALL.iter()) {
        assert_eq!(*cmd_name, format!("room_{op_name}"), "Tauri v2 命令名必须为 room_ + MatchRoomBridge.Operation 名");
    }
    let contracts = all_contracts();
    let metadata = room_metadata();
    assert_eq!(metadata.len(), contracts.len(), "契约表与 room.rs 里的命令数不一致");
    for ((name, actual), (expected_name, keys)) in metadata.iter().zip(contracts.iter()) {
        assert_eq!(actual.name, *expected_name, "{name} 的命令名与契约不一致");
        let mut expected = vec![INJECTED];
        expected.extend(keys.iter().copied());
        assert_eq!(actual.arguments, expected.as_slice(),
            "{name}：Tauri 从载荷里读的键名与契约不一致（Rust 参数名经 heck::ToLowerCamelCase 换算后的结果才是前端要传的字段名）");
    }
}

#[test]
fn the_invoke_handler_registers_exactly_the_contracted_commands() {
    let lib = read("src/lib.rs");
    let start = lib.find("generate_handler![").expect("generate_handler![");
    let handler = &lib[start..start + lib[start..].find("])").expect("handler end")];
    let registered: Vec<&str> = handler.lines()
        .filter_map(|line| line.trim().strip_prefix("room::"))
        .map(|rest| rest.trim_end_matches(','))
        .collect();
    let contracts = all_contracts();
    let expected: Vec<&str> = contracts.iter().map(|(name, _)| *name).collect();
    assert_eq!(registered, expected, "lib.rs 里注册的房间命令必须与契约一一对应、顺序一致：新增命令要先进契约表");
}

#[test]
fn every_room_command_is_in_the_contract_and_runs_off_the_main_thread() {
    let source = read("src/room.rs");
    let declared: Vec<&str> = source.lines()
        .filter(|line| line.starts_with("pub fn room_"))
        .map(|line| line.trim_start_matches("pub fn ").split('(').next().unwrap())
        .collect();
    let contracts = all_contracts();
    let expected: Vec<&str> = contracts.iter().map(|(name, _)| *name).collect();
    assert_eq!(declared, expected, "room.rs 里声明了契约之外的命令，或少了命令");
    let attributes = source.matches("#[tauri::command(async)]").count();
    assert_eq!(attributes, expected.len(),
        "每条房间命令都必须是 #[tauri::command(async)]：发命令要写房主的 TCP 连接，关房离房要等线程退出，不能占着主线程");
    assert_eq!(source.matches("#[tauri::command]").count() + source.matches("#[tauri::command\n").count(), 0,
        "不允许有不带 (async) 的房间命令");
}

/// 从 `pub fn name(` 起截出参数表，返回各参数的 Rust 名字。按顶层逗号切：`State<'_, AppState>` 的尖括号里也有逗号。
fn parameter_names(source: &str, name: &str) -> Vec<String> {
    let start = source.find(&format!("pub fn {name}(")).unwrap_or_else(|| panic!("room.rs 缺 {name} 的定义"));
    let mut depth = 0usize;
    let mut parameters = String::new();
    let mut begun = false;
    for character in source[start..].chars() {
        match character {
            '(' if !begun => { begun = true; continue; }
            _ if !begun => continue,
            '(' => depth += 1,
            ')' if depth == 0 => break,
            ')' => depth -= 1,
            '<' | '[' => depth += 1,
            '>' | ']' => depth = depth.saturating_sub(1),
            _ => {}
        }
        parameters.push(character);
    }
    assert!(begun, "{name}: 没有参数表");
    let mut names = Vec::new();
    let mut depth = 0usize;
    let mut current = String::new();
    for character in parameters.chars() {
        match character {
            '<' | '(' | '[' => depth += 1,
            '>' | ')' | ']' => depth = depth.saturating_sub(1),
            ',' if depth == 0 => {
                names.push(current.trim().split(':').next().unwrap_or("").trim().to_string());
                current.clear();
                continue;
            }
            _ => {}
        }
        current.push(character);
    }
    if !current.trim().is_empty() {
        names.push(current.trim().split(':').next().unwrap_or("").trim().to_string());
    }
    names
}

#[test]
fn parameters_are_lowercase_words_so_the_case_conversion_cannot_surprise() {
    // 只用小写单词加下划线：heck 在大写字母处切词（XMLHttp → XML|Http），带缩写的名字换算出来才容易与前端对不上。
    // 所以对 Rust 源码里的参数名立规矩；再用最朴素的规则（首词原样、后续各词首字母大写）推一遍，
    // 结果必须与 Tauri 元数据里的键名相同——两者一致，说明这些名字上 heck 没有第二种读法。
    let source = read("src/room.rs");
    let plain = |name: &str| {
        let mut words = name.split('_');
        words.all(|word| {
            let mut letters = word.chars();
            matches!(letters.next(), Some('a'..='z')) && letters.all(|letter| letter.is_ascii_lowercase() || letter.is_ascii_digit())
        })
    };
    let naive_camel = |name: &str| {
        let mut words = name.split('_');
        let head = words.next().unwrap_or("").to_string();
        words.fold(head, |out, word| {
            let mut capitalized = word.to_string();
            if let Some(first) = capitalized.get_mut(0..1) {
                first.make_ascii_uppercase();
            }
            out + &capitalized
        })
    };
    // 自检：朴素规则对已知输入的结果，含 Issue #174 的那一个。
    assert_eq!(naive_camel("reboot_roborio"), "rebootRoborio");
    assert_eq!(naive_camel("host_ip"), "hostIp");
    assert_eq!(naive_camel("member_id"), "memberId");
    // 自检：参数表解析认得泛型里的逗号。
    assert_eq!(parameter_names("pub fn f(state: State<'_, AppState>, host_name: String) -> Value { 0 }", "f"),
        ["state", "host_name"]);

    let mut checked = 0;
    for (name, metadata) in room_metadata() {
        let names = parameter_names(&source, name);
        let user_parameters: Vec<&str> = names.iter().map(String::as_str).filter(|parameter| *parameter != INJECTED).collect();
        assert_eq!(names.first().map(String::as_str), Some(INJECTED), "{name}：第一个参数必须是壳层注入的 State");
        assert_eq!(user_parameters.len() + 1, metadata.arguments.len(), "{name}：签名里的参数数与元数据不一致");
        for (rust_name, key) in user_parameters.iter().zip(metadata.arguments.iter().skip(1)) {
            assert!(plain(rust_name), "{name} 的 Rust 参数 `{rust_name}` 不是纯小写单词：换成 JS 字段名时会有歧义");
            assert_eq!(naive_camel(rust_name).as_str(), *key, "{name}：`{rust_name}` 按 heck 换算出的键名与朴素规则不一致");
            assert!(!key.contains('_'), "{name}：JS 字段名 `{key}` 里不应出现下划线");
            checked += 1;
        }
    }
    assert_eq!(checked, all_contracts().iter().map(|(_, keys)| keys.len()).sum::<usize>(), "每条命令的每个参数都查到");
}

// 两个只在这份测试里存在的命令：用真实的 Tauri 宏演示带缩写的参数名换算出来的样子。不注册、不调用。
#[allow(dead_code)]
mod naming_examples {
    /// 把缩写拆开写：heck 逐词首字母大写，换算出来的键名里缩写带着中间那个大写。
    #[tauri::command]
    pub fn restart_code_split(reboot_robo_rio: bool, restart_code: bool) {
        let _ = (reboot_robo_rio, restart_code);
    }
    /// 整个缩写当一个词（现有 core_request 的写法）：换算出来是 rebootRoborio，中间没有大写的 R。
    #[tauri::command]
    pub fn restart_code_whole(reboot_roborio: bool, restart_code: bool) {
        let _ = (reboot_roborio, restart_code);
    }
}

#[test]
fn the_heck_rule_has_a_second_reading_for_capitalised_names() {
    // 反例守卫：同一个缩写两种写法换算后的键名只差一个字母的位置（rebootRoboRio 对 rebootRoborio），前端照直觉写
    // 就会差那么一个字母——Issue #174 就是这个形态（Rust 写 reboot_roborio，前端写了 rebootRoboRio）。
    // 房间命令没有缩写参数，上面那条规矩把它们挡在外面。
    let split = tauri::command_metadata!(naming_examples::restart_code_split);
    assert_eq!(split.name, "restart_code_split");
    assert_eq!(split.arguments, &["rebootRoboRio", "restartCode"]);
    let whole = tauri::command_metadata!(naming_examples::restart_code_whole);
    assert_eq!(whole.arguments, &["rebootRoborio", "restartCode"]);
    // 现有的 core_request 用的就是后一种写法，前端发的也必须是 rebootRoborio（Issue #174 已按此修正）：钉住，别再改回去。
    let request = tauri::command_metadata!(matchsticks_driver_station_lib::core::core_request);
    assert_eq!(request.arguments, &["state", "rebootRoborio", "restartCode"]);
}

#[test]
fn room_commands_cannot_touch_the_robot() {
    // 房间只同步时间表与协作状态（v2 门控急停/失能也全部经 room_call 交由 Swift CoreBridge/MatchRoomBridge 裁决）。
    // 壳层的房间模块里不许出现任何让机器人使能、失能、改配置的直接 FFI 调用，契约参数里也不许有这类字段。
    let source = read("src/room.rs");
    let code_only: String = source
        .lines()
        .map(|line| line.split("//").next().unwrap_or(""))
        .collect::<Vec<_>>()
        .join("\n");
    for needle in [
        "set_control",
        ".trigger_estop(",
        ".trigger_disable(",
        ".trigger_autonomous_stop(",
        "ds_core_trigger_",
        "clear_estop",
        "practice_start",
        "practice_stop",
        ".configure(",
        ".request(",
        "push_joysticks",
        ".stop_key(",
        "lifecycle_disable",
        "set_probe_session",
        "ds_core_",
        "unsafe ",
    ] {
        assert!(!code_only.contains(needle), "room.rs 不得调用 `{needle}`：房间命令只经 room_call 进桥接层");
    }
    assert_eq!(
        code_only.matches("core.room_call(").count(),
        1,
        "room.rs 仅应在唯一辅助函数 call 中调用 core.room_call"
    );
    for (name, keys) in all_contracts() {
        for key in keys.iter() {
            let lower = key.to_ascii_lowercase();
            for forbidden in ["enable", "estop", "mode", "alliance", "team", "robot"] {
                assert!(!lower.contains(forbidden), "{name} 的参数 `{key}` 带控制字 `{forbidden}`：房间协议没有使能、急停、模式这类字段");
            }
        }
    }
}

// MARK: ② 反序列化：ADR 写明的前端载荷确实落得到命令参数上

/// 与命令签名同字段的镜像：字段名相同，serde 按同样的驼峰规则读键名。`deny_unknown_fields` 让拼错的字段当场失败。
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HostCreate {
    host_name: String,
    interface: Option<String>,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct DiscoveryStart {
    room_code: String,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Join {
    room_code: String,
    name: String,
    host_ip: Option<String>,
    interface: Option<String>,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct KickMember {
    member_id: i64,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SetReady {
    ready: bool,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AssignStation {
    member_id: i64,
    station: Option<i64>,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SetEditGrant {
    member_id: i64,
    phase: i64,
    allowed: bool,
}
#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SetDuration {
    phase: i64,
    seconds: i64,
}

fn payload(text: &str) -> Value {
    serde_json::from_str(text).expect("documented payload is JSON")
}

#[test]
fn documented_payloads_deserialize_and_reach_the_bridge_unchanged() {
    // 前导零必须原样保留：房间码是 6 位数字字符串，不是整数。
    let host_create: HostCreate = serde_json::from_value(payload(r#"{"hostName":"Red 1","interface":"en0"}"#)).unwrap();
    assert_eq!(host_create, HostCreate { host_name: "Red 1".into(), interface: Some("en0".into()) });
    assert_eq!(room::host_create_arguments(&host_create.host_name, host_create.interface.as_deref()),
        payload(r#"{"hostName":"Red 1","interface":"en0"}"#));
    let host_create: HostCreate = serde_json::from_value(payload(r#"{"hostName":"Red 1"}"#)).unwrap();
    assert_eq!(host_create.interface, None);
    assert_eq!(room::host_create_arguments(&host_create.host_name, None), payload(r#"{"hostName":"Red 1"}"#));
    assert_eq!(room::host_create_arguments("Red 1", Some("")), payload(r#"{"hostName":"Red 1"}"#), "空串等同没选网卡");

    let discovery: DiscoveryStart = serde_json::from_value(payload(r#"{"roomCode":"004200"}"#)).unwrap();
    assert_eq!(discovery.room_code, "004200");
    assert_eq!(room::discovery_start_arguments(&discovery.room_code), payload(r#"{"roomCode":"004200"}"#));

    let manual: Join = serde_json::from_value(payload(
        r#"{"roomCode":"004200","name":"Blue 1","hostIp":"192.168.1.20","interface":"en0"}"#)).unwrap();
    assert_eq!(manual.host_ip.as_deref(), Some("192.168.1.20"));
    assert_eq!(room::join_arguments(&manual.room_code, &manual.name, manual.host_ip.as_deref(), manual.interface.as_deref()),
        payload(r#"{"roomCode":"004200","name":"Blue 1","hostAddress":"192.168.1.20","interface":"en0"}"#));
    let found: Join = serde_json::from_value(payload(r#"{"roomCode":"004200","name":"Blue 1"}"#)).unwrap();
    assert_eq!((found.host_ip, found.interface.clone()), (None, None), "凭发现结果入房时不传房主地址");
    assert_eq!(room::join_arguments(&found.room_code, &found.name, None, None),
        payload(r#"{"roomCode":"004200","name":"Blue 1"}"#));

    let kick: KickMember = serde_json::from_value(payload(r#"{"memberId":2}"#)).unwrap();
    assert_eq!(kick.member_id, 2);
    assert_eq!(room::kick_member_arguments(kick.member_id), payload(r#"{"memberID":2}"#));

    let ready: SetReady = serde_json::from_value(payload(r#"{"ready":true}"#)).unwrap();
    assert!(ready.ready);
    assert_eq!(room::set_ready_arguments(ready.ready), payload(r#"{"ready":true}"#));

    // station 4 = blue2，phase 0 = auto：数字而不是字符串，与 core_set_control 的 alliance / mode 同一种约定。
    let assign: AssignStation = serde_json::from_value(payload(r#"{"memberId":2,"station":4}"#)).unwrap();
    assert_eq!((assign.member_id, assign.station), (2, Some(4)));
    assert_eq!(room::assign_station_arguments(assign.member_id, assign.station), payload(r#"{"memberID":2,"station":4}"#));
    let unassign: AssignStation = serde_json::from_value(payload(r#"{"memberId":2,"station":null}"#)).unwrap();
    assert_eq!((unassign.member_id, unassign.station), (2, None));
    assert_eq!(room::assign_station_arguments(unassign.member_id, unassign.station), payload(r#"{"memberID":2,"station":null}"#));

    let grant: SetEditGrant = serde_json::from_value(payload(r#"{"memberId":2,"phase":0,"allowed":true}"#)).unwrap();
    assert_eq!((grant.member_id, grant.phase, grant.allowed), (2, 0, true));
    assert_eq!(room::set_edit_grant_arguments(grant.member_id, grant.phase, grant.allowed),
        payload(r#"{"memberID":2,"phase":0,"allowed":true}"#));

    let duration: SetDuration = serde_json::from_value(payload(r#"{"phase":2,"seconds":135}"#)).unwrap();
    assert_eq!((duration.phase, duration.seconds), (2, 135));
    assert_eq!(room::set_duration_arguments(duration.phase, duration.seconds), payload(r#"{"phase":2,"seconds":135}"#));
}

#[test]
fn a_misspelled_field_is_rejected_instead_of_silently_dropped() {
    // Issue #174 的形态：字段名差一个字母。deny_unknown_fields + 必填字段，拼错时反序列化必须失败，不能变成 None 混过去。
    assert!(serde_json::from_value::<Join>(payload(r#"{"roomCode":"004200","name":"Blue 1","hostIP":"10.0.0.5"}"#)).is_err(),
        "hostIP 不是契约里的写法（应为 hostIp）");
    assert!(serde_json::from_value::<HostCreate>(payload(r#"{"hostname":"Red 1"}"#)).is_err());
    assert!(serde_json::from_value::<HostCreate>(payload(r#"{"interface":"en0"}"#)).is_err(), "hostName 必填");
    assert!(serde_json::from_value::<KickMember>(payload(r#"{"memberID":2}"#)).is_err(), "memberID 应为 memberId");
    assert!(serde_json::from_value::<AssignStation>(payload(r#"{"memberID":2,"station":4}"#)).is_err(), "memberID 应为 memberId");
    assert!(serde_json::from_value::<SetDuration>(payload(r#"{"phase":"teleop","seconds":135}"#)).is_err(), "phase 是数字");
    assert!(serde_json::from_value::<SetDuration>(payload(r#"{"phase":2,"seconds":135.5}"#)).is_err(), "seconds 是整数");
    // 不带 deny_unknown_fields 的镜像才会把拼错的字段吞掉——这正是这里要防的。
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Lax { host_name: String }
    let lax: Lax = serde_json::from_value(payload(r#"{"hostName":"Red 1","interface":"en0"}"#)).unwrap();
    assert_eq!(lax.host_name, "Red 1");
}

// MARK: ③ Rust ↔ Swift ↔ 真回环

fn call(core: &Core, operation: &str, arguments: Value) -> Value {
    let text = core.room_call(operation, &arguments.to_string()).unwrap_or_else(|| panic!("{operation}: the bridge returned nothing"));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{operation}: not JSON ({error}): {text}"))
}

fn wait_until(timeout: Duration, what: &str, mut condition: impl FnMut() -> bool) {
    let started = Instant::now();
    while !condition() {
        assert!(started.elapsed() < timeout, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn room(core: &Core) -> Value {
    call(core, room::operation::STATUS, serde_json::json!({}))["room"].clone()
}

#[test]
fn two_cores_share_one_room_over_the_loopback() {
    let host = Core::new().expect("ds_core_new");
    let member = Core::new().expect("ds_core_new");
    // 端口 0 = 内核分配的临时端口；loopback = 只绑 127.0.0.1。不占 19795，不碰任何固定端口。
    let created = call(&host, room::operation::HOST_CREATE,
        serde_json::json!({ "hostName": "Red 1", "loopback": true, "port": 0 }));
    assert_eq!(created["ok"], true, "host_create: {created}");
    let code = created["roomCode"].as_str().expect("roomCode").to_string();
    assert_eq!(code.len(), 6, "房间码是 6 位数字: {code}");
    assert!(code.bytes().all(|byte| byte.is_ascii_digit()), "房间码是 6 位数字: {code}");
    let port = created["roomPort"].as_u64().expect("roomPort") as u64;
    assert!(port > 0, "内核分配的实际端口要回给调用方");
    assert_eq!(room(&host)["role"], "host");
    assert_eq!(room(&host)["stage"], "hosting");
    assert_eq!(room(&host)["snapshot"]["members"].as_array().unwrap().len(), 1);

    // 房主绑的是临时端口：发现端口要跟着传（生产里两边都是默认端口 19795，不用传）。
    let _ = call(&member, room::operation::DISCOVERY_START,
        serde_json::json!({ "roomCode": code, "port": port, "loopback": true }));
    wait_until(Duration::from_secs(5), "the member to discover the host", || {
        room(&member)["discovery"]["hits"].as_array().is_some_and(|hits| {
            hits.iter().any(|hit| hit["roomCode"] == code && hit["address"] == "127.0.0.1" && hit["port"] == port)
        })
    });

    let joined = call(&member, room::operation::JOIN, serde_json::json!({ "roomCode": code, "name": "Blue 1", "loopback": true }));
    assert_eq!(joined["ok"], true, "join: {joined}");
    wait_until(Duration::from_secs(5), "the member to be admitted", || {
        room(&member)["stage"] == "inRoom" && room(&host)["snapshot"]["members"].as_array().is_some_and(|members| members.len() == 2)
    });
    assert_eq!(room(&member)["role"], "member");
    assert_eq!(room(&member)["memberID"], 2, "房主是 1 号，第一个入房的成员是 2 号");
    assert_eq!(room(&member)["link"], "connected");

    // 没有机器人连接：Ready 被本地安全门拒绝，给出原因码；房主自己也一样，开赛随之被拒。
    let refused = call(&member, room::operation::SET_READY, serde_json::json!({ "ready": true }));
    assert_eq!((refused["ok"].as_bool(), refused["code"].as_str()), (Some(false), Some("notConnected")), "{refused}");
    assert_eq!(room(&member)["ready"]["consent"], false);
    assert_eq!(room(&member)["ready"]["canReady"], false);
    assert_eq!(room(&member)["ready"]["refusal"], "notConnected");
    let refused = call(&host, room::operation::SET_READY, serde_json::json!({ "ready": true }));
    assert_eq!(refused["code"], "notConnected", "{refused}");
    let refused = call(&host, room::operation::START_MATCH, serde_json::json!({}));
    assert_eq!(refused["code"], "hostNotReady", "{refused}");
    // 房间侧的状态照常同步：站位、授权、时长都不经安全门，它们不碰机器人。
    let assigned = call(&host, room::operation::ASSIGN_STATION, serde_json::json!({ "memberID": 2, "station": 4 }));
    assert_eq!(assigned["ok"], true, "{assigned}");
    let granted = call(&host, room::operation::SET_EDIT_GRANT, serde_json::json!({ "memberID": 2, "phase": 0, "allowed": true }));
    assert_eq!(granted["ok"], true, "{granted}");
    wait_until(Duration::from_secs(5), "the member to see its station and grant", || {
        let view = room(&member);
        view["local"]["station"] == 4 && view["edit"]["auto"] == true
    });
    let edited = call(&member, room::operation::SET_DURATION, serde_json::json!({ "phase": 0, "seconds": 5 }));
    assert_eq!(edited["ok"], true, "{edited}");
    let denied = call(&member, room::operation::SET_DURATION, serde_json::json!({ "phase": 1, "seconds": 5 }));
    assert_eq!(denied["code"], "notEditable", "{denied}");
    wait_until(Duration::from_secs(5), "the schedule to reach both sides", || {
        room(&host)["snapshot"]["schedule"]["autoSeconds"] == 5 && room(&member)["snapshot"]["schedule"]["autoSeconds"] == 5
    });
    let out_of_range = call(&member, room::operation::SET_DURATION, serde_json::json!({ "phase": 0, "seconds": 1000 }));
    assert_eq!(out_of_range["code"], "invalidDuration", "{out_of_range}");
    let forbidden = call(&member, room::operation::ABORT_MATCH, serde_json::json!({}));
    assert_eq!(forbidden["code"], "notHosting", "{forbidden}");
    assert_eq!(call(&host, room::operation::ABORT_MATCH, serde_json::json!({}))["code"], "noActiveMatch");
    assert_eq!(call(&host, room::operation::RETURN_TO_LOBBY, serde_json::json!({}))["code"], "noActiveMatch");

    // 状态有两处入口：50 Hz 的 poll JSON 里带着 room，单独取也是同一份；ADR-0031 P5 的 room_view 与 room.view 一致。
    let polled = host.status().expect("status json");
    assert_eq!(polled["room"]["role"], "host");
    assert_eq!(polled["room"]["roomCode"].as_str(), Some(code.as_str()));
    assert_eq!(polled["room"], room(&host));
    let host_view = host.room_view().expect("ds_core_room_view_json");
    assert_eq!(host_view, polled["room"]["view"], "ds_core_room_view_json 必须与 poll JSON 的 room.view 逐字段一致");
    assert_eq!(host_view["schemaVersion"], 2);
    assert_eq!(host_view["protocol"], "msrm-v1");
    assert_eq!(host_view["source"], "v1Bridge");
    assert_eq!(host_view["stale"], false);
    assert!(host_view["roomID"].as_str().is_some_and(|s| s.parse::<u64>().is_ok()), "roomID 必须是十进制 UInt64 字符串");
    assert!(host_view["revision"].as_str().is_some_and(|s| s.parse::<u64>().is_ok()), "revision 必须是十进制 UInt64 字符串");
    assert_eq!(host_view["localMemberID"], 1);
    let view_members = host_view["members"].as_array().expect("view members");
    assert_eq!(view_members.len(), 2);
    assert!(view_members[0]["device"]["deviceID"].as_str().is_some_and(|s| s.len() == 36), "本机应有规范 UUID deviceID");
    assert!(view_members[1]["device"]["deviceID"].is_null(), "v1 远端成员不应伪造 deviceID");
    assert_eq!(view_members[1]["device"]["os"]["family"], "unknown", "v1 远端成员不应猜测 OS");
    assert_eq!(view_members[1]["robot"]["connection"], "unknown", "v1 远端机器人状态应保持 unknown");
    assert_eq!(view_members[1]["emergency"]["state"], "unknown", "v1 远端急停状态应保持 unknown");
    // v1 房间对 station: null 应明确拒绝 invalidStation，不强行套用 v2 未分配语义
    let unassign_v1 = call(&host, room::operation::ASSIGN_STATION, room::assign_station_arguments(2, None));
    assert_eq!(unassign_v1["ok"], false);
    assert_eq!(unassign_v1["code"], "invalidStation");

    // 房主不能踢自己、成员不能踢人；房主踢出 2 号成员后凭证作废、退回入口。
    assert_eq!(call(&member, room::operation::KICK_MEMBER, serde_json::json!({ "memberID": 1 }))["code"], "notHosting");
    assert_eq!(call(&host, room::operation::KICK_MEMBER, serde_json::json!({ "memberID": 1 }))["code"], "forbidden");
    assert_eq!(call(&host, room::operation::KICK_MEMBER, serde_json::json!({ "memberID": 99 }))["code"], "unknownMember");
    let kicked = call(&host, room::operation::KICK_MEMBER, serde_json::json!({ "memberID": 2 }));
    assert_eq!(kicked["ok"], true, "{kicked}");
    wait_until(Duration::from_secs(5), "the kicked member to leave the room", || {
        room(&member)["role"] == "none" && room(&host)["snapshot"]["members"].as_array().is_some_and(|members| members.len() == 1)
    });
    assert_eq!(call(&member, room::operation::LEAVE, serde_json::json!({}))["ok"], true);
    let closed = call(&host, room::operation::CLOSE_ROOM, serde_json::json!({}));
    assert_eq!(closed["ok"], true, "{closed}");
    wait_until(Duration::from_secs(5), "the host to stop hosting", || room(&host)["role"] == "none");

    let _ = host.stop();
    let _ = member.stop();
}

#[test]
fn bad_calls_come_back_as_structured_errors() {
    let core = Core::new().expect("ds_core_new");
    assert_eq!(call(&core, "no_such_operation", serde_json::json!({}))["code"], "unknownOperation");
    assert_eq!(call(&core, "", serde_json::json!({}))["code"], "unknownOperation");
    let not_an_object = core.room_call(room::operation::HOST_CREATE, "[]").expect("text");
    assert!(not_an_object.contains("invalidArgument"), "{not_an_object}");
    let not_json = core.room_call(room::operation::HOST_CREATE, "{not json").expect("text");
    assert!(not_json.contains("invalidArgument"), "{not_json}");
    assert_eq!(call(&core, room::operation::HOST_CREATE, serde_json::json!({ "hostName": 5 }))["code"], "invalidName");
    assert_eq!(call(&core, room::operation::HOST_CREATE, serde_json::json!({ "hostName": "   " }))["code"], "invalidName");
    assert_eq!(call(&core, room::operation::DISCOVERY_START, serde_json::json!({ "roomCode": "4200" }))["code"], "invalidRoomCode");
    assert_eq!(call(&core, room::operation::DISCOVERY_START, serde_json::json!({ "roomCode": 420000 }))["code"], "invalidRoomCode",
        "房间码是字符串：整数写法会丢前导零");
    assert_eq!(call(&core, room::operation::JOIN,
        serde_json::json!({ "roomCode": "004200", "name": "Blue 1", "hostAddress": "roborio-420-frc.local" }))["code"], "invalidAddress",
        "房主地址只认 IPv4 点分字面量，不做域名解析");
    assert_eq!(call(&core, room::operation::JOIN, serde_json::json!({ "roomCode": "004200", "name": "Blue 1" }))["code"], "hostNotFound",
        "没给房主地址、也没有发现结果");
    assert_eq!(call(&core, room::operation::SET_READY, serde_json::json!({ "ready": true }))["code"], "notInRoom");
    assert_eq!(call(&core, room::operation::LEAVE, serde_json::json!({}))["ok"], true, "不在房间里时离房是空操作");
    let _ = core.stop();
}

// MARK: ④ 心跳载荷的驾驶态：联机武装 / 进行中也算驾驶中（Issue #200）

fn beat(status: Value) -> (bool, bool, bool, i64, i64) {
    matchsticks_driver_station_lib::core::ui_beat_driving(&status)
}

#[test]
fn room_armed_and_running_count_as_driving_in_the_ui_beat() {
    // 空闲：什么都不算驾驶中
    let idle = serde_json::json!({
        "enabled": false, "mode": 0, "alliance": 0,
        "practice": { "active": false }, "room": { "run": { "state": "idle" } }
    });
    let (enabled, practice, autonomous, mode, alliance) = beat(idle);
    assert!(!enabled && !practice && !autonomous && mode == 0 && alliance == 0, "空闲时心跳载荷不报驾驶中");

    // 联机武装倒数：enabled 与 practice.active 都是 false，room.run.state = armed 必须补进驾驶态
    for state in ["armed", "running"] {
        let room = serde_json::json!({
            "enabled": false, "mode": 0, "alliance": 0,
            "practice": { "active": false }, "room": { "run": { "state": state } }
        });
        let (enabled, practice, autonomous, _, _) = beat(room);
        assert!(!enabled && practice && !autonomous,
            "room.run.state = {state}：practice 必须为 true（shell_bridge.js 凭它拦输入框内 / 带修饰键的前台停机键）");
    }

    // 房主端同样的真值表：房主自己的 run.state 也会是 armed / running
    let host_running = serde_json::json!({
        "enabled": true, "mode": 2, "alliance": 0,
        "practice": { "active": false }, "room": { "run": { "state": "running" } }
    });
    let (enabled, practice, autonomous, mode, alliance) = beat(host_running);
    assert!(enabled && practice && autonomous && mode == 2 && alliance == 0,
        "已使能的 Autonomous 局次：enabled / practice / autonomous 都为真");

    // 单机 Practice 的旧判定原样保留
    let solo = serde_json::json!({
        "enabled": false, "mode": 0, "alliance": 0,
        "practice": { "active": true }, "room": { "run": { "state": "idle" } }
    });
    assert!(beat(solo).1, "单机 Practice 进行中：practice 为 true");

    // 大厅里的 Ready（armed / running 之外的联机态）不算驾驶中：没起跑的 Ready 不拦输入框按键
    let lobby_ready = serde_json::json!({
        "enabled": false, "mode": 0, "alliance": 0,
        "practice": { "active": false }, "room": { "run": { "state": "idle" }, "ready": { "consent": true } }
    });
    assert!(!beat(lobby_ready).1, "大厅 Ready（没有局次）：practice 仍为 false");
}

// MARK: ⑤ 显式门控 MSRM v2 参数构造与默认 fail-closed 集成回归

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2HostCreate {
    display_name: String,
    room_code: Option<String>,
    interface: Option<String>,
    port: Option<i64>,
    loopback: Option<bool>,
    start_transport: Option<bool>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2MemberJoin {
    room_code: String,
    display_name: String,
    host_address: Option<String>,
    port: Option<i64>,
    path_kind: Option<String>,
    interface: Option<String>,
    loopback: Option<bool>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2MemberAddPath {
    path_kind: String,
    host_address: Option<String>,
    port: Option<i64>,
    interface: Option<String>,
    loopback: Option<bool>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2MemberDropPath {
    path_kind: Option<String>,
    instance_id: Option<String>,
    all: Option<bool>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2AssignStation {
    member_id: i64,
    station: Option<i64>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2SetReady {
    ready: bool,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2StartMatch {
    match_id: Option<i64>,
    phase: Option<String>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2KeyScope {
    scope: Option<String>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2Poll {
    force: Option<bool>,
    now: Option<f64>,
}

#[derive(Deserialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct V2ExportP7Bundle {
    directory: String,
    overwrite: Option<bool>,
    written_at: Option<String>,
}

#[test]
fn v2_argument_builders_match_bridge_schemas_for_all_15_operations() {
    // 1. v2_host_create
    let hc_full: V2HostCreate = serde_json::from_value(payload(
        r#"{"displayName":"Host A","roomCode":"004200","interface":"en0","port":19801,"loopback":true,"startTransport":false}"#,
    ))
    .unwrap();
    assert_eq!(
        room::v2_host_create_arguments(
            &hc_full.display_name,
            hc_full.room_code.as_deref(),
            hc_full.interface.as_deref(),
            hc_full.port,
            hc_full.loopback,
            hc_full.start_transport,
        ),
        payload(
            r#"{"displayName":"Host A","roomCode":"004200","interface":"en0","port":19801,"loopback":true,"startTransport":false}"#
        )
    );
    let hc_min: V2HostCreate = serde_json::from_value(payload(r#"{"displayName":"Host B"}"#)).unwrap();
    assert_eq!(
        room::v2_host_create_arguments(&hc_min.display_name, None, Some(""), None, None, None),
        payload(r#"{"displayName":"Host B"}"#),
        "空串 interface 等同未选网卡，其余可选项缺省省略"
    );
    assert_eq!(
        room::v2_host_create_arguments("Host B", Some(""), None, None, None, None),
        payload(r#"{"displayName":"Host B","roomCode":""}"#),
        "显式传入空 roomCode 保留给桥接层返回 invalidRoomCode"
    );

    // 2. v2_member_join
    let mj_full: V2MemberJoin = serde_json::from_value(payload(
        r#"{"roomCode":"004200","displayName":"Member B","hostAddress":"127.0.0.1","port":19801,"pathKind":"wifi","interface":"en1","loopback":true}"#,
    ))
    .unwrap();
    assert_eq!(
        room::v2_member_join_arguments(
            &mj_full.room_code,
            &mj_full.display_name,
            mj_full.host_address.as_deref(),
            mj_full.port,
            mj_full.path_kind.as_deref(),
            mj_full.interface.as_deref(),
            mj_full.loopback,
        ),
        payload(
            r#"{"roomCode":"004200","displayName":"Member B","hostAddress":"127.0.0.1","port":19801,"pathKind":"wifi","interface":"en1","loopback":true}"#
        )
    );
    let mj_min: V2MemberJoin =
        serde_json::from_value(payload(r#"{"roomCode":"000001","displayName":"Member C"}"#)).unwrap();
    assert_eq!(
        room::v2_member_join_arguments(&mj_min.room_code, &mj_min.display_name, Some(""), None, None, Some(""), None),
        payload(r#"{"roomCode":"000001","displayName":"Member C"}"#)
    );
    assert_eq!(
        room::v2_member_join_arguments("000001", "Member C", None, None, Some(""), None, None),
        payload(r#"{"roomCode":"000001","displayName":"Member C","pathKind":""}"#),
        "显式空 pathKind 保留给桥接层返回 v2InvalidPathKind"
    );

    // 3. v2_member_add_path
    let ap_full: V2MemberAddPath = serde_json::from_value(payload(
        r#"{"pathKind":"ethernet","hostAddress":"192.168.1.20","port":19795,"interface":"en0","loopback":false}"#,
    ))
    .unwrap();
    assert_eq!(
        room::v2_member_add_path_arguments(
            &ap_full.path_kind,
            ap_full.host_address.as_deref(),
            ap_full.port,
            ap_full.interface.as_deref(),
            ap_full.loopback,
        ),
        payload(
            r#"{"pathKind":"ethernet","hostAddress":"192.168.1.20","port":19795,"interface":"en0","loopback":false}"#
        )
    );
    let ap_min: V2MemberAddPath = serde_json::from_value(payload(r#"{"pathKind":"wifi"}"#)).unwrap();
    assert_eq!(
        room::v2_member_add_path_arguments(&ap_min.path_kind, Some(""), None, Some(""), None),
        payload(r#"{"pathKind":"wifi"}"#)
    );

    // 4. v2_member_drop_path（十进制 UInt64 字符串保留 64 位精度，防 JS 53 位截断）
    let dp_one: V2MemberDropPath = serde_json::from_value(payload(
        r#"{"pathKind":"bluetooth","instanceId":"18446744073709551615"}"#,
    ))
    .unwrap();
    assert_eq!(
        room::v2_member_drop_path_arguments(dp_one.path_kind.as_deref(), dp_one.instance_id.as_deref(), dp_one.all),
        payload(r#"{"pathKind":"bluetooth","instanceID":"18446744073709551615"}"#)
    );
    let dp_all: V2MemberDropPath = serde_json::from_value(payload(r#"{"all":true}"#)).unwrap();
    assert_eq!(
        room::v2_member_drop_path_arguments(dp_all.path_kind.as_deref(), dp_all.instance_id.as_deref(), dp_all.all),
        payload(r#"{"all":true}"#)
    );

    // 5. v2_assign_station（v2 支持 station: null 取消分配）
    let as_set: V2AssignStation = serde_json::from_value(payload(r#"{"memberId":2,"station":5}"#)).unwrap();
    assert_eq!(
        room::v2_assign_station_arguments(as_set.member_id, as_set.station),
        payload(r#"{"memberID":2,"station":5}"#)
    );
    let as_clear: V2AssignStation = serde_json::from_value(payload(r#"{"memberId":2,"station":null}"#)).unwrap();
    assert_eq!(
        room::v2_assign_station_arguments(as_clear.member_id, as_clear.station),
        payload(r#"{"memberID":2,"station":null}"#)
    );

    // 6. v2_set_ready
    let sr: V2SetReady = serde_json::from_value(payload(r#"{"ready":true}"#)).unwrap();
    assert_eq!(room::v2_set_ready_arguments(sr.ready), payload(r#"{"ready":true}"#));

    // 7. v2_start_match
    let sm_full: V2StartMatch = serde_json::from_value(payload(r#"{"matchId":7,"phase":"countdown"}"#)).unwrap();
    assert_eq!(
        room::v2_start_match_arguments(sm_full.match_id, sm_full.phase.as_deref()),
        payload(r#"{"matchID":7,"phase":"countdown"}"#)
    );
    let sm_empty: V2StartMatch = serde_json::from_value(payload(r#"{}"#)).unwrap();
    assert_eq!(room::v2_start_match_arguments(sm_empty.match_id, sm_empty.phase.as_deref()), payload(r#"{}"#));

    // 8–9. v2_abort_match / v2_return_to_lobby
    assert_eq!(room::v2_abort_match_arguments(), payload(r#"{}"#));
    assert_eq!(room::v2_return_to_lobby_arguments(), payload(r#"{}"#));

    // 10–11. v2_trigger_space_estop / v2_trigger_return_disable
    let ks_global: V2KeyScope = serde_json::from_value(payload(r#"{"scope":"global"}"#)).unwrap();
    assert_eq!(
        room::v2_trigger_space_estop_arguments(ks_global.scope.as_deref()),
        payload(r#"{"scope":"global"}"#)
    );
    assert_eq!(room::v2_trigger_space_estop_arguments(None), payload(r#"{}"#));
    let ks_fg: V2KeyScope = serde_json::from_value(payload(r#"{"scope":"foreground"}"#)).unwrap();
    assert_eq!(
        room::v2_trigger_return_disable_arguments(ks_fg.scope.as_deref()),
        payload(r#"{"scope":"foreground"}"#)
    );
    assert_eq!(room::v2_trigger_return_disable_arguments(None), payload(r#"{}"#));

    // 12. v2_reset_local_estop
    assert_eq!(room::v2_reset_local_estop_arguments(), payload(r#"{}"#));

    // 13. v2_poll（非有限浮点显式标记为 nonFinite，不得退化成 null 被当成省略）
    let poll_full: V2Poll = serde_json::from_value(payload(r#"{"force":true,"now":123.5}"#)).unwrap();
    assert_eq!(
        room::v2_poll_arguments(poll_full.force, poll_full.now),
        payload(r#"{"force":true,"now":123.5}"#)
    );
    assert_eq!(room::v2_poll_arguments(None, None), payload(r#"{}"#));
    assert_eq!(
        room::v2_poll_arguments(Some(false), Some(f64::NAN)),
        payload(r#"{"force":false,"now":"nonFinite"}"#)
    );
    assert_eq!(
        room::v2_poll_arguments(None, Some(f64::INFINITY)),
        payload(r#"{"now":"nonFinite"}"#)
    );

    // 14. v2_export_p7_bundle
    let p7_full: V2ExportP7Bundle = serde_json::from_value(payload(
        r#"{"directory":"/tmp/p7-bundle","overwrite":true,"writtenAt":"2027-01-01T00:00:00Z"}"#,
    ))
    .unwrap();
    assert_eq!(
        room::v2_export_p7_bundle_arguments(&p7_full.directory, p7_full.overwrite, p7_full.written_at.as_deref()),
        payload(r#"{"directory":"/tmp/p7-bundle","overwrite":true,"writtenAt":"2027-01-01T00:00:00Z"}"#)
    );
    let p7_min: V2ExportP7Bundle = serde_json::from_value(payload(r#"{"directory":"/tmp/p7-min"}"#)).unwrap();
    assert_eq!(
        room::v2_export_p7_bundle_arguments(&p7_min.directory, None, Some("")),
        payload(r#"{"directory":"/tmp/p7-min"}"#)
    );

    // 15. v2_stop
    assert_eq!(room::v2_stop_arguments(), payload(r#"{}"#));

    // 反例：JS 驼峰键拼错必须被 deny_unknown_fields 拒绝（与 Issue #174 同类防护）
    assert!(serde_json::from_value::<V2HostCreate>(payload(r#"{"displayname":"Host"}"#)).is_err());
    assert!(serde_json::from_value::<V2HostCreate>(payload(r#"{"displayName":"Host","starttransport":true}"#)).is_err());
    assert!(serde_json::from_value::<V2MemberJoin>(payload(
        r#"{"roomCode":"004200","displayName":"Member","hostIP":"127.0.0.1"}"#
    ))
    .is_err());
    assert!(serde_json::from_value::<V2MemberDropPath>(payload(r#"{"instanceID":"1"}"#)).is_err());
    assert!(serde_json::from_value::<V2AssignStation>(payload(r#"{"memberID":2,"station":1}"#)).is_err());
    assert!(serde_json::from_value::<V2StartMatch>(payload(r#"{"matchID":1}"#)).is_err());
    assert!(serde_json::from_value::<V2ExportP7Bundle>(payload(r#"{"directory":"/tmp/x","writtenat":"now"}"#)).is_err());
}

#[test]
fn all_15_v2_operations_fail_closed_when_default_gate_is_disabled_and_v1_stays_intact() {
    let core = Core::new().expect("ds_core_new");
    let unique_p7_dir = std::env::temp_dir().join(format!(
        "mds-room-v2-gate-closed-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&unique_p7_dir);
    let p7_dir_str = unique_p7_dir.to_string_lossy().into_owned();

    let v2_calls: Vec<(&str, Value)> = vec![
        (room::operation::V2_HOST_CREATE, room::v2_host_create_arguments("Host V2", Some("004200"), None, Some(0), Some(true), Some(true))),
        (room::operation::V2_MEMBER_JOIN, room::v2_member_join_arguments("004200", "Member V2", Some("127.0.0.1"), Some(19795), Some("ethernet"), None, Some(true))),
        (room::operation::V2_MEMBER_ADD_PATH, room::v2_member_add_path_arguments("wifi", Some("127.0.0.1"), Some(19795), None, Some(true))),
        (room::operation::V2_MEMBER_DROP_PATH, room::v2_member_drop_path_arguments(Some("wifi"), Some("1"), None)),
        (room::operation::V2_ASSIGN_STATION, room::v2_assign_station_arguments(2, Some(3))),
        (room::operation::V2_SET_READY, room::v2_set_ready_arguments(true)),
        (room::operation::V2_START_MATCH, room::v2_start_match_arguments(Some(1), Some("auto"))),
        (room::operation::V2_ABORT_MATCH, room::v2_abort_match_arguments()),
        (room::operation::V2_RETURN_TO_LOBBY, room::v2_return_to_lobby_arguments()),
        (room::operation::V2_TRIGGER_SPACE_ESTOP, room::v2_trigger_space_estop_arguments(Some("global"))),
        (room::operation::V2_TRIGGER_RETURN_DISABLE, room::v2_trigger_return_disable_arguments(Some("foreground"))),
        (room::operation::V2_RESET_LOCAL_ESTOP, room::v2_reset_local_estop_arguments()),
        (room::operation::V2_POLL, room::v2_poll_arguments(Some(true), Some(1.0))),
        (room::operation::V2_EXPORT_P7_BUNDLE, room::v2_export_p7_bundle_arguments(&p7_dir_str, Some(true), Some("2027-01-01T00:00:00Z"))),
        (room::operation::V2_STOP, room::v2_stop_arguments()),
    ];

    // 确保清单严格覆盖全部 15 条 operation::V2_ALL
    let called_ops: Vec<&str> = v2_calls.iter().map(|(op, _)| *op).collect();
    assert_eq!(called_ops.as_slice(), &room::operation::V2_ALL);

    for (op, args) in v2_calls {
        let reply = call(&core, op, args);
        assert_eq!(reply["ok"], false, "{op} 在默认生产门控下必须 fail-closed：{reply}");
        assert_eq!(
            reply["code"].as_str(),
            Some(room::V2_GATE_DISABLED),
            "{op} 必须返回结构化 v2GateDisabled 错误码：{reply}"
        );
        assert_eq!(reply["room"]["role"], "none", "{op} 被门控拒绝后不得建立会话：{reply}");
        assert_eq!(reply["room"]["stage"], "idle", "{op} 被门控拒绝后阶段必须保持 idle：{reply}");
        assert_eq!(reply["room"]["view"]["protocol"], "none", "{op} 不得切入 msrm-v2 视图：{reply}");
        assert_eq!(reply["room"]["view"]["members"].as_array().map(Vec::len), Some(0));
        assert_eq!(reply["room"]["lastError"]["code"], room::V2_GATE_DISABLED);
        assert_eq!(reply["room"]["lastError"]["operation"], op);
        for absent in ["roomID", "roomCode", "roomPort", "pathKind", "pathInstanceID", "v2Safety", "p7Export"] {
            assert!(
                reply.get(absent).is_none() || reply[absent].is_null(),
                "{op} 被拒绝时不得泄漏 `{absent}`：{reply}"
            );
        }
    }

    // 门控检查发生在参数解码与文件系统写入之前：不创建 P7 目录，畸形载荷也返回 v2GateDisabled
    assert!(!unique_p7_dir.exists(), "v2Gate 关闭时 v2_export_p7_bundle 不得在磁盘创建任何目录或文件");
    for malformed in ["{not json", "[]", "null"] {
        let raw = core
            .room_call(room::operation::V2_HOST_CREATE, malformed)
            .expect("ds_core_room_call text");
        let parsed: Value = serde_json::from_str(&raw).expect("valid error JSON");
        assert_eq!(parsed["ok"], false);
        assert_eq!(parsed["code"], room::V2_GATE_DISABLED, "门控优先于参数解码：{parsed}");
    }

    // 绝不影响单机控制安全态
    let core_status = core.status().expect("status");
    assert_eq!(core_status["enabled"], false);
    assert_eq!(core_status["estopLatched"], false);

    // 全部 15 条 v2 命令被 fail-closed 拒绝后，v1 房间路径仍 100% 正常可用
    let v1_status = call(&core, room::operation::STATUS, serde_json::json!({}));
    assert_eq!(v1_status["ok"], true, "v1 status 不受影响：{v1_status}");
    let v1_ifaces = call(&core, room::operation::INTERFACES, serde_json::json!({}));
    assert_eq!(v1_ifaces["ok"], true, "v1 interfaces 不受影响：{v1_ifaces}");
    let v1_host = call(
        &core,
        room::operation::HOST_CREATE,
        serde_json::json!({ "hostName": "V1 Host", "loopback": true, "port": 0 }),
    );
    assert_eq!(v1_host["ok"], true, "v1 host_create 在 v2 拒绝后必须完全正常：{v1_host}");
    assert_eq!(room(&core)["role"], "host");
    assert_eq!(room(&core)["view"]["protocol"], "msrm-v1");
    let v1_close = call(&core, room::operation::CLOSE_ROOM, serde_json::json!({}));
    assert_eq!(v1_close["ok"], true, "v1 close_room：{v1_close}");
    wait_until(Duration::from_secs(5), "v1 host to stop after close_room", || {
        room(&core)["role"] == "none"
    });

    let _ = core.stop();
}
