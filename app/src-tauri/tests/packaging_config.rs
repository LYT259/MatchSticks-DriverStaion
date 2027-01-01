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

/// 根据 Linux 打包安装目标（如 `/usr/lib/matchsticks-driver-station/libDSCoreFFI.so`）
/// 推导 `/usr/bin/<exe>` 对应的 `$ORIGIN` 相对 rpath。
fn compute_origin_relative_rpath(installed_so: &Path) -> Result<String, String> {
    let raw = installed_so
        .to_str()
        .ok_or_else(|| "安装路径不是合法 UTF-8".to_string())?;
    if !raw.starts_with("/usr/") {
        return Err(format!("Linux 打包 .so 安装路径必须位于 /usr/ 下：{raw}"));
    }
    let parent = installed_so
        .parent()
        .and_then(Path::to_str)
        .ok_or_else(|| format!("缺少父目录：{raw}"))?;
    let rel_under_usr = parent
        .strip_prefix("/usr/")
        .ok_or_else(|| format!("无法剥离 /usr/ 前缀：{parent}"))?;
    if rel_under_usr.is_empty() || rel_under_usr.split('/').any(|seg| seg.is_empty() || seg == "..") {
        return Err(format!("非法安装子目录：{parent}"));
    }
    Ok(format!("$ORIGIN/../{rel_under_usr}"))
}

#[test]
fn linux_rpath_matches_packaged_ffi_layout_and_pipeline_scripts_exist() {
    let base_val = read_json("tauri.conf.json");
    let linux_overlay = read_json("tauri.linux.conf.json");
    let linux_cfg: Config = serde_json::from_value(merge_configs(&base_val, &linux_overlay))
        .expect("Linux 合并配置必须通过 Tauri v2 Config 解析");

    let build_rs_path = manifest_dir().join("build.rs");
    let build_rs = std::fs::read_to_string(&build_rs_path)
        .unwrap_or_else(|error| panic!("read {}: {error}", build_rs_path.display()));

    // build.rs 严禁硬编码绝对开发者路径
    for forbidden in ["/home/", "/Users/", "/root/", "C:\\Users\\"] {
        assert!(
            !build_rs.contains(forbidden),
            "build.rs 不得包含绝对开发者路径片段：{forbidden}"
        );
    }

    // tauri.linux.conf.json 中每个 .so 安装目录都必须被 build.rs 的 $ORIGIN rpath 覆盖
    assert!(
        !linux_cfg.bundle.linux.deb.files.is_empty(),
        "Linux deb.files 不能为空"
    );
    assert_eq!(
        linux_cfg.bundle.linux.deb.files, linux_cfg.bundle.linux.appimage.files,
        "Linux deb.files 与 appimage.files 必须保持完全一致"
    );
    for installed_dest in linux_cfg.bundle.linux.deb.files.keys() {
        let expected_origin = compute_origin_relative_rpath(installed_dest)
            .expect("Linux 打包 FFI 目标路径必须可推导 $ORIGIN 相对 rpath");
        let expected_rpath_arg = format!("-Wl,-rpath,$ORIGIN:{expected_origin}");
        assert!(
            build_rs.contains(&expected_rpath_arg),
            "build.rs 缺少与 {} 对齐的相对 rpath 参数 {}",
            installed_dest.display(),
            expected_rpath_arg
        );
    }

    // 确认 Linux 打包与链接审计流水线脚本在仓库根落盘
    let repo_root = manifest_dir()
        .parent()
        .and_then(Path::parent)
        .expect("manifest_dir 位于 <repo>/app/src-tauri")
        .to_path_buf();
    for rel in [
        "scripts/build-tauri-linux.sh",
        "scripts/test-tauri-linux-bundle.sh",
        "app/scripts/stage-ffi-bundle.mjs",
        "app/scripts/verify-linux-bundle.mjs",
    ] {
        assert!(
            repo_root.join(rel).is_file(),
            "缺少 Linux 打包与链接审计流水线文件：{rel}"
        );
    }
}

#[test]
fn negative_control_detects_linux_rpath_layout_mismatch() {
    let valid = compute_origin_relative_rpath(Path::new(
        "/usr/lib/matchsticks-driver-station/libDSCoreFFI.so",
    ))
    .expect("合法 /usr/lib 路径应推导成功");
    assert_eq!(valid, "$ORIGIN/../lib/matchsticks-driver-station");

    let drifted = compute_origin_relative_rpath(Path::new(
        "/usr/lib/other-product/libDSCoreFFI.so",
    ))
    .expect("漂移路径应推导出不同 rpath");
    assert_ne!(
        drifted, "$ORIGIN/../lib/matchsticks-driver-station",
        "反向对照失败：安装目录漂移必须导致 rpath 对齐校验不匹配"
    );

    assert!(
        compute_origin_relative_rpath(Path::new("/home/builder/libDSCoreFFI.so")).is_err(),
        "反向对照失败：非 /usr/ 下的开发者目录必须被拒绝"
    );
    assert!(
        compute_origin_relative_rpath(Path::new("/usr/lib/../etc/libDSCoreFFI.so")).is_err(),
        "反向对照失败：含 .. 的路径穿越必须被拒绝"
    );
}

/// 校验 Windows app-local `bundle.resources` 条目（相对 `.build/release/<dll>` -> 扁平 `<dll>`，无路径穿越）。
fn validate_windows_resource_entry(src: &str, target: &str) -> Result<(), String> {
    if src.is_empty() || target.is_empty() {
        return Err("Windows bundle.resources 源与目标均不能为空".into());
    }
    if target.contains('/') || target.contains('\\') || target == "." || target == ".." {
        return Err(format!("Windows bundle.resources 目标必须为扁平文件名：{target}"));
    }
    if !target.to_ascii_lowercase().ends_with(".dll") {
        return Err(format!("Windows bundle.resources 目标必须为 .dll 文件：{target}"));
    }
    if src.starts_with('/') || src.starts_with('\\') || src.get(1..2) == Some(":") {
        return Err(format!("Windows bundle.resources 源路径禁止使用绝对路径：{src}"));
    }
    let normalized = src.replace('\\', "/");
    let expected = format!("../../.build/release/{target}");
    if normalized != expected {
        return Err(format!(
            "Windows bundle.resources 源路径与目标不对齐：got '{src}', expected '{expected}'"
        ));
    }
    Ok(())
}

#[test]
fn windows_resources_align_with_relocatable_bundle_pipeline_scripts() {
    let base_val = read_json("tauri.conf.json");
    let win_overlay = read_json("tauri.windows.conf.json");
    let win_merged = merge_configs(&base_val, &win_overlay);
    let _win_cfg: Config = serde_json::from_value(win_merged.clone())
        .expect("Windows 合并配置必须通过 Tauri v2 Config 解析");

    let resources = win_overlay["bundle"]["resources"]
        .as_object()
        .expect("tauri.windows.conf.json 必须以对象映射形式声明 bundle.resources");
    assert!(
        !resources.is_empty(),
        "Windows bundle.resources 不能为空"
    );

    let expected_dlls = [
        "DSCoreFFI.dll",
        "msvcp140.dll",
        "msvcp140_1.dll",
        "msvcp140_2.dll",
        "msvcp140_atomic_wait.dll",
        "concrt140.dll",
        "vcruntime140.dll",
        "vcruntime140_1.dll",
    ];
    for (raw_src, raw_target_val) in resources {
        let raw_target = raw_target_val
            .as_str()
            .expect("Windows bundle.resources 目标值必须为字符串");
        validate_windows_resource_entry(raw_src, raw_target)
            .unwrap_or_else(|err| panic!("Windows 资源条目校验失败：{err}"));
    }
    for dll in expected_dlls {
        let expected_key = format!("../../.build/release/{dll}");
        assert_eq!(
            resources.get(&expected_key).and_then(Value::as_str),
            Some(dll),
            "tauri.windows.conf.json 缺少必需的 app-local DLL 映射：{expected_key} -> {dll}"
        );
    }

    // 确认 Windows 打包与 PE32+ 审计流水线脚本在仓库根落盘且无开发者路径泄漏
    let repo_root = manifest_dir()
        .parent()
        .and_then(Path::parent)
        .expect("manifest_dir 位于 <repo>/app/src-tauri")
        .to_path_buf();
    for rel in [
        "scripts/build-tauri-windows.ps1",
        "scripts/test-tauri-windows-bundle.sh",
        "app/scripts/stage-ffi-bundle.mjs",
        "app/scripts/verify-windows-bundle.mjs",
        "app/scripts/verify-windows-bundle.test.mjs",
    ] {
        assert!(
            repo_root.join(rel).is_file(),
            "缺少 Windows 打包与 PE 审计流水线文件：{rel}"
        );
    }

    let win_script = std::fs::read_to_string(repo_root.join("scripts/build-tauri-windows.ps1"))
        .expect("读取 scripts/build-tauri-windows.ps1 失败");
    assert!(
        win_script.contains("app/scripts/stage-ffi-bundle.mjs"),
        "build-tauri-windows.ps1 必须调用 app/scripts/stage-ffi-bundle.mjs"
    );
    assert!(
        win_script.contains("app/scripts/verify-windows-bundle.mjs"),
        "build-tauri-windows.ps1 必须调用 app/scripts/verify-windows-bundle.mjs"
    );
    for forbidden in ["/home/", "/Users/", "/root/", "C:\\Users\\"] {
        assert!(
            !win_script.contains(forbidden),
            "build-tauri-windows.ps1 不得包含绝对开发者路径片段：{forbidden}"
        );
    }
}

#[test]
fn negative_control_detects_windows_resource_layout_drift() {
    assert!(validate_windows_resource_entry("../../.build/release/DSCoreFFI.dll", "DSCoreFFI.dll").is_ok());
    assert!(
        validate_windows_resource_entry("../../.build/release/DSCoreFFI.dll", "other.dll").is_err(),
        "反向对照失败：文件名不对齐必须被拒绝"
    );
    assert!(
        validate_windows_resource_entry("../../.build/release/DSCoreFFI.dll", "../DSCoreFFI.dll").is_err(),
        "反向对照失败：含 .. 的目标路径穿越必须被拒绝"
    );
    assert!(
        validate_windows_resource_entry("C:\\builder\\DSCoreFFI.dll", "DSCoreFFI.dll").is_err(),
        "反向对照失败：Windows 绝对源路径必须被拒绝"
    );
    assert!(
        validate_windows_resource_entry("../../.build/release/libDSCoreFFI.so", "libDSCoreFFI.so").is_err(),
        "反向对照失败：非 .dll 目标文件必须被拒绝"
    );
}
