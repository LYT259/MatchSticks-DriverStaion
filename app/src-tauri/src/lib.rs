//! MatchSticks Driver Station — Tauri shell over the DSCore Swift protocol core (ADR-0010).
mod chrome;
mod core;
mod ffi;
mod input;
use tauri::Manager;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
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
            core::core_clear_estop,
            core::core_request,
            chrome::symbol_image,
            chrome::appearance_override,
        ])
        .on_window_event(chrome::keep)
        .setup(|app| {
            if let Some(window) = app.get_webview_window("main") { chrome::apply(&window); }
            core::spawn_pump(app.handle().clone());
            core::spawn_smoke(app.handle().clone());
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running the Tauri application");
}
