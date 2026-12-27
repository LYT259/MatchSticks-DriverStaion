//! Regression tests for #533: build-script platform decisions must follow TARGET, never HOST.

#[path = "../build_plan.rs"]
mod build_plan;

use build_plan::plan_for_target;
use std::collections::BTreeMap;
use std::path::PathBuf;

fn crate_file(name: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(name);
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()))
}

fn toml_sections(text: &str) -> BTreeMap<String, Vec<String>> {
    let mut sections: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let mut current = String::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.starts_with('#') || line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            current = line[1..line.len() - 1].trim().to_owned();
            sections.entry(current.clone()).or_default();
        } else if !current.is_empty() {
            sections.get_mut(&current).unwrap().push(line.to_owned());
        }
    }
    sections
}

#[test]
fn cc_build_dependency_is_available_on_every_host() {
    let sections = toml_sections(&crate_file("Cargo.toml"));
    let root_build = sections
        .get("build-dependencies")
        .expect("Cargo.toml must declare unconditional [build-dependencies]");
    assert!(
        root_build.iter().any(|line| line.starts_with("cc ") || line.starts_with("cc=")),
        "`cc` must be in [build-dependencies] so build.rs compiles on non-macOS HOSTs too: {root_build:?}"
    );
    for (section, lines) in &sections {
        if section.starts_with("target.") && section.ends_with(".build-dependencies") {
            assert!(
                !lines.iter().any(|line| line.starts_with("cc ") || line.starts_with("cc=")),
                "target-specific build-dependencies match HOST, not TARGET; remove `cc` from [{section}]"
            );
        }
    }
}

#[test]
fn platform_backend_dependencies_and_default_features_unchanged() {
    let sections = toml_sections(&crate_file("Cargo.toml"));
    let linux_deps = &sections["target.'cfg(target_os = \"linux\")'.dependencies"];
    assert!(linux_deps.iter().any(|l| l.starts_with("zbus ")));
    let windows_deps = &sections["target.'cfg(target_os = \"windows\")'.dependencies"];
    assert!(windows_deps.iter().any(|l| l.starts_with("windows ")));
    let features = &sections["features"];
    assert!(features.iter().any(|l| l == "default = [\"swift-ffi\"]"));
}

#[test]
fn build_rs_reads_target_os_and_never_host_cfg() {
    let src = crate_file("build.rs");
    assert!(
        src.contains("CARGO_CFG_TARGET_OS"),
        "build.rs must read CARGO_CFG_TARGET_OS to select per-target behavior"
    );
    for forbidden in ["cfg(target_os", "cfg!(target_os", "consts::OS"] {
        assert!(
            !src.contains(forbidden),
            "build.rs must not use `{forbidden}` (evaluates on build host, not TARGET)"
        );
    }
}

#[test]
fn plan_selects_bridge_frameworks_and_rpath_by_target_os_only() {
    let ffi_dir = PathBuf::from("/tmp/dscore-ffi-test");
    for (target_os, want_bridge, want_frameworks, want_rpath_os) in [
        ("macos", true, vec!["CoreBluetooth", "Foundation"], true),
        ("windows", false, vec![], false),
        ("linux", false, vec![], true),
        ("freebsd", false, vec![], false),
    ] {
        for swift_ffi in [false, true] {
            let plan = plan_for_target(target_os, swift_ffi, ffi_dir.clone());
            assert_eq!(
                plan.compile_macos_bridge, want_bridge,
                "target_os={target_os} swift_ffi={swift_ffi}"
            );
            assert_eq!(
                plan.apple_frameworks, want_frameworks,
                "target_os={target_os}"
            );
            assert_eq!(
                plan.swift_ffi_dir,
                if swift_ffi { Some(ffi_dir.clone()) } else { None },
                "target_os={target_os} swift_ffi={swift_ffi}"
            );
            let want_rpath = if swift_ffi && want_rpath_os {
                Some(ffi_dir.clone())
            } else {
                None
            };
            assert_eq!(
                plan.rpath_dir, want_rpath,
                "target_os={target_os} swift_ffi={swift_ffi}"
            );
        }
    }
}
