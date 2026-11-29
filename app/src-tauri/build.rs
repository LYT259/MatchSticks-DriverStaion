fn main() {
    tauri_build::build();
    // Link the Swift protocol core built by SwiftPM (`swift build --product DSCoreFFI`).
    // DSCORE_FFI_DIR overrides the default `<repo>/.build/<debug|release>` lookup (CI, Linux, Windows).
    let manifest = std::path::PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let repo = manifest.join("../..");
    let profile = std::env::var("PROFILE").unwrap_or_else(|_| "debug".into());
    let dir = std::env::var("DSCORE_FFI_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|_| repo.join(".build").join(profile));
    println!("cargo:rustc-link-search=native={}", dir.display());
    println!("cargo:rustc-link-lib=dylib=DSCoreFFI");
    println!("cargo:rerun-if-env-changed=DSCORE_FFI_DIR");
    // Dev convenience on macOS: find the dylib next to the SwiftPM build dir without DYLD_LIBRARY_PATH.
    if cfg!(target_os = "macos") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,{}", dir.display());
    }
}
