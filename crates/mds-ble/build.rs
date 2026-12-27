mod build_plan;

use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=DSCORE_BT_PROTO_FFI_DIR");
    println!("cargo:rerun-if-env-changed=CARGO_CFG_TARGET_OS");
    println!("cargo:rerun-if-changed=build_plan.rs");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS")
        .expect("Cargo always sets CARGO_CFG_TARGET_OS for build scripts");
    let swift_ffi_enabled = std::env::var_os("CARGO_FEATURE_SWIFT_FFI").is_some();

    let manifest = PathBuf::from(
        std::env::var("CARGO_MANIFEST_DIR").expect("Cargo always sets CARGO_MANIFEST_DIR"),
    );
    let profile = std::env::var("PROFILE").unwrap_or_else(|_| "debug".into());
    let ffi_dir = std::env::var("DSCORE_BT_PROTO_FFI_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| manifest.join("../..").join(".build").join(&profile));

    let plan = build_plan::plan_for_target(&target_os, swift_ffi_enabled, ffi_dir);

    if plan.compile_macos_bridge {
        println!("cargo:rerun-if-changed=src/platform/macos_cb.m");
        cc::Build::new()
            .file("src/platform/macos_cb.m")
            .flag("-fobjc-arc")
            .flag("-Wall")
            .flag("-Wextra")
            .compile("mds_ble_macos_cb");
    }
    for framework in &plan.apple_frameworks {
        println!("cargo:rustc-link-lib=framework={framework}");
    }

    if let Some(dir) = &plan.swift_ffi_dir {
        println!("cargo:rustc-link-search=native={}", dir.display());
        println!("cargo:rustc-link-lib=dylib=DSCoreBluetoothProtoFFI");
    }
    if let Some(dir) = &plan.rpath_dir {
        println!("cargo:rustc-link-arg=-Wl,-rpath,{}", dir.display());
    }
}
