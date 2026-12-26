use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-env-changed=DSCORE_BT_PROTO_FFI_DIR");

    #[cfg(target_os = "macos")]
    {
        println!("cargo:rerun-if-changed=src/platform/macos_cb.m");
        cc::Build::new()
            .file("src/platform/macos_cb.m")
            .flag("-fobjc-arc")
            .flag("-Wall")
            .flag("-Wextra")
            .compile("mds_ble_macos_cb");
        println!("cargo:rustc-link-lib=framework=CoreBluetooth");
        println!("cargo:rustc-link-lib=framework=Foundation");
    }

    if std::env::var_os("CARGO_FEATURE_SWIFT_FFI").is_some() {
        let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
        let repo = manifest.join("../..");
        let profile = std::env::var("PROFILE").unwrap_or_else(|_| "debug".into());
        let dir = std::env::var("DSCORE_BT_PROTO_FFI_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|_| repo.join(".build").join(&profile));
        println!("cargo:rustc-link-search=native={}", dir.display());
        println!("cargo:rustc-link-lib=dylib=DSCoreBluetoothProtoFFI");
        if cfg!(target_os = "macos") || cfg!(target_os = "linux") {
            println!("cargo:rustc-link-arg=-Wl,-rpath,{}", dir.display());
        }
    }
}
