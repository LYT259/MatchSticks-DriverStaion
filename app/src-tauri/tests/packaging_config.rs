//! 跨平台打包配置（base + Windows + Linux）的 Tauri v2 结构反序列化与安全对等回归。
//!
//! 直接使用 `tauri::Config`（带 `#[serde(deny_unknown_fields)]`）校验：
//! 1. `tauri.conf.json`、`tauri.conf.json + tauri.windows.conf.json`、`tauri.conf.json + tauri.linux.conf.json`
//!    均能被 Tauri v2 正式配置解析器无损接受；
//! 2. 平台叠层不覆写 `app.security`（CSP / devCsp）、产品名、标识或版本；
//! 3. 所有声明图标落盘，Windows NSIS/MSI 与 Linux deb/AppImage 目标及 FFI 产物映射完整；
//! 4. 反向对照：未知字段会被 Tauri 解析器拒绝，缺失图标会被校验函数拒绝。

use std::path::{Path, PathBuf};

use serde_json::Value;
use tauri::Config;

fn manifest_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
}

fn read_json(relative: &str) -> Value {
    let path = manifest_dir().join(relative);
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
    serde_json::from_str(&raw).unwrap_or_else(|error| panic!("parse {relative}: {error}"))
}

/// RFC 7396 JSON Merge Patch，与 `tauri_utils::config::parse` 对平台叠层的合并语义一致。
fn json_merge_patch(target: &mut Value, patch: &Value) {
    if let Value::Object(patch_map) = patch {
        if !target.is_object() {
            *target = Value::Object(serde_json::Map::new());
        }
        let target_map = target.as_object_mut().unwrap();
        for (key, value) in patch_map {
            if value.is_null() {
                target_map.remove(key);
            } else {
                json_merge_patch(
                    target_map.entry(key.clone()).or_insert(Value::Null),
                    value,
                );
            }
        }
    } else {
        *target = patch.clone();
    }
}

fn merge_configs(base: &Value, overlay: &Value) -> Value {
    let mut merged = base.clone();
    json_merge_patch(&mut merged, overlay);
    merged
}

fn verify_icons_exist(config: &Config, root: &Path) -> Result<(), String> {
    if config.bundle.icon.is_empty() {
        return Err("bundle.icon 不能为空".into());
    }
    for rel in &config.bundle.icon {
        let full = root.join(rel);
        if !full.is_file() {
            return Err(format!("图标文件不存在：{rel}"));
        }
    }
    Ok(())
}

#[test]
fn base_windows_and_linux_configs_deserialize_into_tauri_config() {
    let base_val = read_json("tauri.conf.json");
    let win_overlay = read_json("tauri.windows.conf.json");
    let linux_overlay = read_json("tauri.linux.conf.json");

    let base_cfg: Config = serde_json::from_value(base_val.clone())
        .expect("tauri.conf.json 必须通过 Tauri v2 Config 严格解析");
    let win_merged_val = merge_configs(&base_val, &win_overlay);
    let win_cfg: Config = serde_json::from_value(win_merged_val.clone())
        .expect("Windows 合并配置必须通过 Tauri v2 Config 严格解析");
    let linux_merged_val = merge_configs(&base_val, &linux_overlay);
    let linux_cfg: Config = serde_json::from_value(linux_merged_val.clone())
        .expect("Linux 合并配置必须通过 Tauri v2 Config 严格解析");

    assert_eq!(base_cfg.product_name.as_deref(), Some("MatchSticks Driver Station"));
    assert_eq!(base_cfg.identifier, "org.ghfrc.driverstation.tauri");
    assert_eq!(win_cfg.product_name, base_cfg.product_name);
    assert_eq!(win_cfg.identifier, base_cfg.identifier);
    assert_eq!(win_cfg.version, base_cfg.version);
    assert_eq!(linux_cfg.product_name, base_cfg.product_name);
    assert_eq!(linux_cfg.identifier, base_cfg.identifier);
    assert_eq!(linux_cfg.version, base_cfg.version);

    // 平台叠层不得改动严格 CSP / devCsp
    assert_eq!(win_merged_val["app"]["security"], base_val["app"]["security"]);
    assert_eq!(linux_merged_val["app"]["security"], base_val["app"]["security"]);

    // 全部图标落盘
    verify_icons_exist(&base_cfg, &manifest_dir()).expect("基础图标必须全部存在");
    verify_icons_exist(&win_cfg, &manifest_dir()).expect("Windows 图标必须全部存在");
    verify_icons_exist(&linux_cfg, &manifest_dir()).expect("Linux 图标必须全部存在");

    // Windows NSIS 图标与目标、Linux deb/AppImage 目标与 libDSCoreFFI.so 映射
    let nsis = win_cfg.bundle.windows.nsis.as_ref().expect("Windows 须配置 NSIS");
    let installer_icon = nsis.installer_icon.as_ref().expect("NSIS 须指定 installerIcon");
    assert!(manifest_dir().join(installer_icon).is_file(), "NSIS installerIcon 不存在");

    let expected_so_dest = PathBuf::from("/usr/lib/matchsticks-driver-station/libDSCoreFFI.so");
    let expected_so_src = PathBuf::from("../../.build/release/libDSCoreFFI.so");
    assert_eq!(linux_cfg.bundle.linux.deb.files.get(&expected_so_dest), Some(&expected_so_src));
    assert_eq!(linux_cfg.bundle.linux.appimage.files.get(&expected_so_dest), Some(&expected_so_src));
    assert!(
        linux_cfg.bundle.resources.is_none(),
        "Linux 叠层不得用 bundle.resources 引用未构建的 release .so"
    );
}

#[test]
fn negative_controls_reject_unknown_fields_and_missing_icons() {
    let mut bad_val = read_json("tauri.conf.json");
    bad_val["bundle"]["unknownPackagingKey"] = Value::Bool(true);
    assert!(
        serde_json::from_value::<Config>(bad_val).is_err(),
        "反向对照失败：Tauri Config 解析器必须拒绝未知打包字段"
    );

    let mut missing_icon_val = read_json("tauri.conf.json");
    missing_icon_val["bundle"]["icon"]
        .as_array_mut()
        .unwrap()
        .push(Value::String("icons/does-not-exist.png".into()));
    let missing_icon_cfg: Config = serde_json::from_value(missing_icon_val).unwrap();
    assert!(
        verify_icons_exist(&missing_icon_cfg, &manifest_dir()).is_err(),
        "反向对照失败：缺失图标必须被拦截"
    );
}
