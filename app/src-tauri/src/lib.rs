//! MatchSticks Driver Station — Tauri shell over the DSCore Swift protocol core (ADR-0010).
//!
//! 安全对等（ADR-0021）：壳层把原生 App 的安全基线补齐——主窗口带桥接脚本（UI 线程心跳 + 前台停机键）、
//! 全局停机键只读监听并如实上报就绪状态、生命周期边界失能、严格 CSP。门禁与锁本身在 Swift 的
//! CoreBridge 后端强制，壳层只负责把真实状态报上去。
pub mod ai;
pub mod camera;
pub mod core;
pub mod ffi;
pub mod host_monitor;
pub mod input;
pub mod lifecycle;
pub mod room;
pub mod shell;
pub mod stop_keys;
mod test_screen;

use crate::ffi::Lifecycle;
use tauri::Manager;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .manage(core::AppState::default())
        .invoke_handler(tauri::generate_handler![
            core::core_version,
            core::core_hello,
            core::core_configure,
            core::core_start,
            core::core_stop,
            core::core_refresh,
            core::core_set_control,
            core::core_trigger_disable,
            core::core_clear_estop,
            core::core_request,
            core::core_heartbeat,
            core::core_stop_key,
            core::core_request_listen_access,
            core::core_csp_violation,
            core::core_page_loaded,
            core::core_practice_start,
            core::core_practice_stop,
            core::core_practice_presets,
            camera::camera_fetch_mock_frame,
            host_monitor::host_monitor_snapshot,
            // 桌面人工通道（ADR-0025）
            ai::ai_snapshot,
            ai::ai_policy_update,
            ai::ai_listen,
            ai::ai_decide,
            ai::ai_pause,
            ai::ai_resume,
            ai::ai_cutoff,
            ai::ai_audit_page,
            ai::ai_audit_export,
            ai::ai_cli_health,
            ai::ai_cli_install,
            ai::ai_cli_uninstall,
            // 联机练习房间（ADR-0024）。全部命令只经 room::command 进桥接层，这里不另开任何使能相关入口。
            room::room_status,
            room::room_interfaces,
            room::room_host_create,
            room::room_discovery_start,
            room::room_discovery_cancel,
            room::room_join,
            room::room_leave,
            room::room_kick_member,
            room::room_set_ready,
            room::room_assign_station,
            room::room_set_edit_grant,
            room::room_set_duration,
            room::room_start_match,
            room::room_abort_match,
            room::room_return_to_lobby,
            room::room_close_room,
            // 显式门控的 MSRM v2 房间命令（默认 fail-closed，v2Gate == .disabled 时返回 v2GateDisabled）。
            room::room_v2_host_create,
            room::room_v2_member_join,
            room::room_v2_member_add_path,
            room::room_v2_member_drop_path,
            room::room_v2_assign_station,
            room::room_v2_set_ready,
            room::room_v2_start_match,
            room::room_v2_abort_match,
            room::room_v2_return_to_lobby,
            room::room_v2_trigger_space_estop,
            room::room_v2_trigger_return_disable,
            room::room_v2_reset_local_estop,
            room::room_v2_poll,
            room::room_v2_export_p7_bundle,
            room::room_v2_stop,
        ])
        .on_window_event(|window, event| {
            // 只认主窗口：别的窗口（诊断遮挡窗等）开关不代表驾驶界面没了。
            if window.label() != "main" {
                return;
            }
            match event {
                // 关窗 = 生命周期边界：界面不在了，输出不能保持使能（macOS 上进程可以继续驻留）
                tauri::WindowEvent::CloseRequested { .. } | tauri::WindowEvent::Destroyed => {
                    if let Ok(core) = window.state::<core::AppState>().core() {
                        core.lifecycle_disable(Lifecycle::WINDOW_CLOSED);
                    }
                }
                _ => {}
            }
        })
        .setup(|app| {
            let window = shell::create_main_window(app, shell::WindowMode::from_env())?;
            let core = app
                .state::<core::AppState>()
                .core()
                .map_err(|code| std::io::Error::other(format!("DSCoreFFI alloc failed ({code})")))?;
            stop_keys::spawn_global_stop_listener(core.clone_ref());
            lifecycle::install(app.handle(), &window, &core);
            core::spawn_pump(app.handle().clone());
            core::spawn_smoke(app.handle().clone());
            core::spawn_ui_liveness_probe(app.handle().clone());
            core::spawn_reference(app.handle().clone());
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building the Tauri application");
    app.run(|handle, event| {
        match event {
            // 退出 = 生命周期边界：失能、中止 Practice、补发失能帧，不等窗口销毁顺序
            tauri::RunEvent::ExitRequested { .. } => {
                if let Ok(core) = handle.state::<core::AppState>().core() {
                    core.lifecycle_disable(Lifecycle::APP_QUIT);
                }
            }
            tauri::RunEvent::Exit => {
                if let Ok(core) = handle.state::<core::AppState>().core() {
                    core.lifecycle_disable(Lifecycle::APP_QUIT);
                }
                lifecycle::end_app_nap();
            }
            _ => {}
        }
    });
}
