use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BuildPlan {
    pub compile_macos_bridge: bool,
    pub apple_frameworks: Vec<&'static str>,
    pub swift_ffi_dir: Option<PathBuf>,
    pub rpath_dir: Option<PathBuf>,
}

// Deliberately takes only `target_os` (from CARGO_CFG_TARGET_OS): build scripts run on HOST,
// so native cfg / consts::OS inside build.rs describe HOST rather than TARGET.
pub fn plan_for_target(
    target_os: &str,
    swift_ffi_enabled: bool,
    swift_ffi_dir: PathBuf,
) -> BuildPlan {
    BuildPlan {
        compile_macos_bridge: target_os == "macos",
        apple_frameworks: if target_os == "macos" {
            vec!["CoreBluetooth", "Foundation"]
        } else {
            Vec::new()
        },
        swift_ffi_dir: if swift_ffi_enabled {
            Some(swift_ffi_dir.clone())
        } else {
            None
        },
        rpath_dir: if swift_ffi_enabled && matches!(target_os, "macos" | "linux") {
            Some(swift_ffi_dir)
        } else {
            None
        },
    }
}
