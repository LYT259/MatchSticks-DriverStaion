#!/bin/bash
# crates/mds-ble/scripts/test-cross-build.sh — #533 跨目标构建脚本回归（离线、零蓝牙硬件）
# 验证 build.rs 的桥接、Apple 框架、Swift FFI 链接与 rpath 只按 TARGET 选择，不按 HOST 选择。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${CRATE_DIR}/../.." && pwd)"
source "${REPO_ROOT}/scripts/exit-guard.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mds-ble-cross-build.XXXXXX")"
matchsticks_exit_guard_install 'rm -rf "$WORK"'
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$(uname -s)" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

has_target_std() {
    local triple="$1" libdir
    libdir="$(rustc --print target-libdir --target "$triple" 2>/dev/null)" || return 1
    [ -d "$libdir" ] && ls "$libdir"/libcore-*.rlib >/dev/null 2>&1
}

MOCK_CC="${WORK}/mock-cc"
MOCK_AR="${WORK}/mock-ar"
cat > "$MOCK_CC" <<'EOF'
#!/bin/bash
set -euo pipefail
for arg in "$@"; do
    if [ "$arg" = "-E" ]; then
        printf '#define __GNUC__ 1\n'
        exit 0
    fi
done
printf '%s\n' "$*" >> "${MOCK_CC_LOG:?}"
out=""
prev=""
for arg in "$@"; do
    if [ "$prev" = "-o" ]; then out="$arg"; fi
    prev="$arg"
done
if [ -n "$out" ]; then
    mkdir -p "$(dirname "$out")"
    : > "$out"
fi
EOF
chmod +x "$MOCK_CC"

cat > "$MOCK_AR" <<'EOF'
#!/bin/bash
set -euo pipefail
archive=""
for arg in "$@"; do
    case "$arg" in
        *.a|*.lib) archive="$arg" ;;
    esac
done
if [ -n "$archive" ]; then
    mkdir -p "$(dirname "$archive")"
    : > "$archive"
fi
EOF
chmod +x "$MOCK_AR"

mkdir -p "$WORK/mock-sdk"

cd "$CRATE_DIR"

echo "[cross 1/3] 直接执行 build-script-build 矩阵（矛盾 HOST × TARGET × swift-ffi）..."
cargo build --locked --lib --no-default-features --message-format=json > "$WORK/bs-build.jsonl" 2> "$WORK/bs-build.err"
BS_EXE="$(python3 - "$WORK/bs-build.jsonl" <<'PY'
import json
import os
import sys

exes = set()
with open(sys.argv[1], encoding="utf-8") as fh:
    for line in fh:
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if (
            d.get("reason") == "compiler-artifact"
            and d.get("target", {}).get("name") == "build-script-build"
            and "/mds-ble#" in d.get("package_id", "")
        ):
            for p in d.get("filenames") or []:
                if os.path.basename(p) in ("build_script_build", "build-script-build") and os.path.isfile(p):
                    exes.add(p)
if len(exes) != 1:
    raise SystemExit(f"无法唯一定位 mds-ble build-script 可执行文件: {sorted(exes)}")
print(sorted(exes)[0])
PY
)"

while IFS='|' read -r target_os host_triple target_triple swift_ffi; do
    [ -n "$target_os" ] || continue
    case_dir="$WORK/cases/${target_os}-swift${swift_ffi}-on-${host_triple}"
    mkdir -p "$case_dir/out"
    printf '%s|%s\n' "$target_os" "$swift_ffi" > "$case_dir/meta"
    common_env=(
        "HOST=$host_triple"
        "TARGET=$target_triple"
        "CARGO_CFG_TARGET_OS=$target_os"
        "CARGO_MANIFEST_DIR=$CRATE_DIR"
        "OUT_DIR=$case_dir/out"
        "PROFILE=debug"
        "DSCORE_BT_PROTO_FFI_DIR=$WORK/ffi-libs"
        "CC=$MOCK_CC"
        "AR=$MOCK_AR"
        "MOCK_CC_LOG=$case_dir/cc.log"
        "OPT_LEVEL=0"
        "DEBUG=1"
        "SDKROOT=$WORK/mock-sdk"
    )
    rc=0
    if [ "$swift_ffi" = "1" ]; then
        env -u CC_FORCE_DISABLE "${common_env[@]}" CARGO_FEATURE_SWIFT_FFI=1 \
            "$BS_EXE" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    else
        env -u CARGO_FEATURE_SWIFT_FFI -u CC_FORCE_DISABLE "${common_env[@]}" \
            "$BS_EXE" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        echo "build-script-build 直跑失败（target_os=$target_os host=$host_triple swift_ffi=$swift_ffi rc=${rc}）：" >&2
        cat "$case_dir/stderr" >&2
        exit "$rc"
    fi
done <<EOF
macos|x86_64-pc-windows-msvc|aarch64-apple-darwin|1
macos|x86_64-unknown-linux-gnu|x86_64-apple-darwin|1
macos|x86_64-pc-windows-msvc|aarch64-apple-darwin|0
windows|aarch64-apple-darwin|x86_64-pc-windows-msvc|1
windows|x86_64-unknown-linux-gnu|x86_64-pc-windows-msvc|1
windows|aarch64-apple-darwin|x86_64-pc-windows-msvc|0
linux|aarch64-apple-darwin|x86_64-unknown-linux-gnu|1
linux|x86_64-pc-windows-msvc|x86_64-unknown-linux-gnu|1
linux|aarch64-apple-darwin|x86_64-unknown-linux-gnu|0
freebsd|aarch64-apple-darwin|x86_64-unknown-freebsd|1
freebsd|aarch64-apple-darwin|x86_64-unknown-freebsd|0
EOF

python3 - "$WORK/cases" <<'PY'
import os
import sys

cases_root = sys.argv[1]
case_dirs = sorted(os.path.join(cases_root, d) for d in os.listdir(cases_root))
assert case_dirs, "no matrix cases ran"
for case_dir in case_dirs:
    with open(os.path.join(case_dir, "meta"), encoding="utf-8") as fh:
        target_os, swift_ffi = fh.read().strip().split("|")
    swift_ffi = swift_ffi == "1"
    lines = open(os.path.join(case_dir, "stdout"), encoding="utf-8").read().splitlines()
    stderr = open(os.path.join(case_dir, "stderr"), encoding="utf-8").read()
    label = os.path.basename(case_dir)

    assert stderr.strip() == "", f"{label}: stderr 非空: {stderr}"

    has_cb_fw = "cargo:rustc-link-lib=framework=CoreBluetooth" in lines
    has_found_fw = "cargo:rustc-link-lib=framework=Foundation" in lines
    has_static_bridge = "cargo:rustc-link-lib=static=mds_ble_macos_cb" in lines
    assert has_cb_fw == (target_os == "macos"), f"{label}: CoreBluetooth framework 选择错误"
    assert has_found_fw == (target_os == "macos"), f"{label}: Foundation framework 选择错误"
    assert has_static_bridge == (target_os == "macos"), f"{label}: macOS 静态桥库选择错误"

    has_ffi_lib = "cargo:rustc-link-lib=dylib=DSCoreBluetoothProtoFFI" in lines
    assert has_ffi_lib == swift_ffi, f"{label}: Swift FFI dylib 链接选择错误"
    if not swift_ffi:
        assert not any("DSCoreBluetoothProtoFFI" in l for l in lines), f"{label}: 无默认特性仍出现 FFI 链接"

    rpath_lines = [l for l in lines if l.startswith("cargo:rustc-link-arg=") and "rpath" in l]
    want_rpath = swift_ffi and target_os in ("macos", "linux")
    assert len(rpath_lines) == (1 if want_rpath else 0), f"{label}: rpath 数量错误: {rpath_lines}"
    if want_rpath:
        assert rpath_lines[0].startswith("cargo:rustc-link-arg=-Wl,-rpath,"), f"{label}: rpath 格式错误"
    if target_os == "windows":
        assert not any("-Wl," in l or "rpath" in l for l in lines), f"{label}: Windows 目标出现 Unix 链接参数"

    cc_log_path = os.path.join(case_dir, "cc.log")
    cc_calls = open(cc_log_path, encoding="utf-8").read().splitlines() if os.path.exists(cc_log_path) else []
    if target_os == "macos":
        bridge_calls = [l for l in cc_calls if "macos_cb.m" in l]
        assert len(bridge_calls) == 1, f"{label}: macos_cb.m 编译次数异常: {bridge_calls}"
        for flag in ("-fobjc-arc", "-Wall", "-Wextra"):
            assert flag in bridge_calls[0], f"{label}: macos_cb.m 缺少编译参数 {flag}"
    else:
        assert cc_calls == [], f"{label}: 非 macOS 目标不应调用 C 编译器: {cc_calls}"
        out_files = os.listdir(os.path.join(case_dir, "out"))
        assert out_files == [], f"{label}: 非 macOS 目标 OUT_DIR 出现产物: {out_files}"

print(f"  PASS: {len(case_dirs)} 组 build-script 直接执行矩阵全部符合 TARGET 预期")
PY

echo "[cross 2/3] 真实 cargo check：Windows 目标 x86_64-pc-windows-msvc（隔离 CARGO_TARGET_DIR）..."
if has_target_std x86_64-pc-windows-msvc; then
    for feat in default no-default; do
        set +e
        if [ "$feat" = "default" ]; then
            CARGO_TARGET_DIR="$WORK/cargo-win-$feat" cargo check --locked --target x86_64-pc-windows-msvc --all-targets --message-format=json \
                > "$WORK/win-$feat.jsonl" 2> "$WORK/win-$feat.err"
            rc=$?
        else
            CARGO_TARGET_DIR="$WORK/cargo-win-$feat" cargo check --locked --target x86_64-pc-windows-msvc --all-targets --no-default-features --message-format=json \
                > "$WORK/win-$feat.jsonl" 2> "$WORK/win-$feat.err"
            rc=$?
        fi
        set -e
        python3 - "$WORK/win-$feat.jsonl" "$rc" "$feat" <<'PY'
import json
import os
import sys

jsonl_path, rc, feat = sys.argv[1], int(sys.argv[2]), sys.argv[3]
bs = []
errors = []
mds_ble_seen = 0
with open(jsonl_path, encoding="utf-8") as fh:
    for line in fh:
        try:
            d = json.loads(line)
        except ValueError:
            continue
        reason = d.get("reason")
        if reason == "build-script-executed" and "/mds-ble#" in d.get("package_id", ""):
            bs.append(d)
        elif reason in ("compiler-message", "compiler-artifact") and d.get("target", {}).get("name") == "mds_ble":
            mds_ble_seen += 1
            if reason == "compiler-message":
                msg = d.get("message", {})
                if msg.get("level") == "error":
                    spans = msg.get("spans", [])
                    primary = [s.get("file_name", "") for s in spans if s.get("is_primary")]
                    files = primary or [s.get("file_name", "") for s in spans]
                    errors.append((msg.get("code", {}).get("code") if msg.get("code") else None, files))

assert len(bs) == 1, f"mds-ble build script 未成功执行恰好一次（bs={len(bs)}），说明仍卡在构建脚本阶段"
entry = bs[0]
libs = entry.get("linked_libs", [])
assert not any("framework" in l or "macos_cb" in l for l in libs), f"Windows 目标 linked_libs 含 Apple/macOS 项: {libs}"
assert not any("rpath" in l for l in entry.get("linked_paths", [])), f"Windows 目标 linked_paths 异常: {entry.get('linked_paths')}"

out_dir = entry["out_dir"]
stdout_text = None
for candidate in (
    os.path.join(os.path.dirname(out_dir), "run", "stdout"),
    os.path.join(os.path.dirname(out_dir), "output"),
):
    if os.path.isfile(candidate):
        with open(candidate, encoding="utf-8") as fh:
            stdout_text = fh.read()
        break
assert stdout_text is not None, f"找不到构建脚本 stdout 记录（out_dir={out_dir}）"
assert "rustc-link-lib=framework=" not in stdout_text, "Windows 目标仍链接 framework"
assert "mds_ble_macos_cb" not in stdout_text and "macos_cb.m" not in stdout_text, "Windows 目标仍引用 macOS 桥"
assert "-Wl," not in stdout_text and "rpath" not in stdout_text, "Windows 目标仍带 Unix rpath"
if feat == "default":
    assert "cargo:rustc-link-lib=dylib=DSCoreBluetoothProtoFFI" in stdout_text, "默认特性缺少 Swift FFI dylib"
else:
    assert "DSCoreBluetoothProtoFFI" not in stdout_text, "无默认特性不应链接 Swift FFI"
leftovers = os.listdir(out_dir)
assert not any("macos_cb" in name or name.endswith((".o", ".a")) for name in leftovers), f"Windows OUT_DIR 残留桥产物: {leftovers}"

assert mds_ble_seen > 0, "Cargo 未进入 mds-ble Rust 源码编译阶段"
if rc == 0:
    assert not errors, f"cargo check 退出码为 0 但仍有 error: {errors[:3]}"
    print(f"  PASS: Windows 目标 cargo check（{feat}）完整通过（exit 0）")
else:
    assert errors, f"cargo check 非零退出（{rc}）但无 rustc error，日志需人工排查"
    bad = [(c, fs) for c, fs in errors if not fs or not all(f.replace("\\", "/").endswith("src/platform/windows.rs") for f in fs)]
    assert not bad, f"除 src/platform/windows.rs 外还有其他编译错误（非 #532 边界）: {bad[:5]}"
    print(f"  PASS: Windows 构建脚本层与链接指令检查通过，Cargo 已进入 mds-ble Rust 编译；剩余 {len(errors)} 条 error 全部在 src/platform/windows.rs（#532 并行边界，不锁定为长期预期）")
PY
    done
else
    echo "  SKIP: 本机未安装 x86_64-pc-windows-msvc Rust 标准库目标；上面的 build-script 矩阵已覆盖 Windows 目标逻辑"
fi

HOST_TRIPLE="$(rustc -vV | sed -n 's/^host: //p')"
if [ "$(uname -s)" = "Darwin" ] && [ "$HOST_TRIPLE" != "x86_64-apple-darwin" ] && has_target_std x86_64-apple-darwin; then
    echo "[cross 3/3] 真实 cargo check：Mac 跨架构 x86_64-apple-darwin（真 clang 编译 ObjC 桥）..."
    for feat in default no-default; do
        if [ "$feat" = "default" ]; then
            CARGO_TARGET_DIR="$WORK/cargo-x86_64-mac-$feat" cargo check --locked --target x86_64-apple-darwin --all-targets --message-format=json \
                > "$WORK/mac-$feat.jsonl" 2> "$WORK/mac-$feat.err"
        else
            CARGO_TARGET_DIR="$WORK/cargo-x86_64-mac-$feat" cargo check --locked --target x86_64-apple-darwin --all-targets --no-default-features --message-format=json \
                > "$WORK/mac-$feat.jsonl" 2> "$WORK/mac-$feat.err"
        fi
        python3 - "$WORK/mac-$feat.jsonl" "$feat" <<'PY'
import json
import os
import sys

jsonl_path, feat = sys.argv[1], sys.argv[2]
bs = []
for line in open(jsonl_path, encoding="utf-8"):
    if not line.strip().startswith("{"):
        continue
    d = json.loads(line)
    if d.get("reason") == "build-script-executed" and "/mds-ble#" in d.get("package_id", ""):
        bs.append(d)
assert len(bs) == 1, f"x86_64 macOS build-script-executed 数量异常: {len(bs)}"
out_dir = bs[0]["out_dir"]
stdout_text = None
for candidate in (
    os.path.join(os.path.dirname(out_dir), "run", "stdout"),
    os.path.join(os.path.dirname(out_dir), "output"),
):
    if os.path.isfile(candidate):
        with open(candidate, encoding="utf-8") as fh:
            stdout_text = fh.read()
        break
assert stdout_text is not None, f"找不到构建脚本 stdout 记录（out_dir={out_dir}）"
assert "cargo:rustc-link-lib=framework=CoreBluetooth" in stdout_text
assert "cargo:rustc-link-lib=framework=Foundation" in stdout_text
if feat == "default":
    assert "cargo:rustc-link-arg=-Wl,-rpath," in stdout_text
else:
    assert "rpath" not in stdout_text
print(f"  PASS: x86_64-apple-darwin cargo check（{feat}）通过，ObjC 桥与框架按 TARGET 链接")
PY
    done
elif [ "$(uname -s)" != "Darwin" ] && has_target_std aarch64-apple-darwin; then
    echo "[cross 3/3] 真实 cargo check：非 Mac 主机（${HOST_TRIPLE}）→ macOS 目标 aarch64-apple-darwin（mock CC/AR）..."
    for feat in default no-default; do
        if [ "$feat" = "default" ]; then
            CARGO_TARGET_DIR="$WORK/cargo-linux-to-mac-$feat" MOCK_CC_LOG="$WORK/linux-to-mac-$feat-cc.log" \
                CC="$MOCK_CC" AR="$MOCK_AR" SDKROOT="$WORK/mock-sdk" \
                cargo check --locked --target aarch64-apple-darwin --all-targets --message-format=json \
                > "$WORK/linux-mac-$feat.jsonl" 2> "$WORK/linux-mac-$feat.err"
        else
            CARGO_TARGET_DIR="$WORK/cargo-linux-to-mac-$feat" MOCK_CC_LOG="$WORK/linux-to-mac-$feat-cc.log" \
                CC="$MOCK_CC" AR="$MOCK_AR" SDKROOT="$WORK/mock-sdk" \
                cargo check --locked --target aarch64-apple-darwin --all-targets --no-default-features --message-format=json \
                > "$WORK/linux-mac-$feat.jsonl" 2> "$WORK/linux-mac-$feat.err"
        fi
        python3 - "$WORK/linux-mac-$feat.jsonl" "$WORK/linux-to-mac-$feat-cc.log" "$feat" <<'PY'
import json
import os
import sys

jsonl_path, cc_log, feat = sys.argv[1], sys.argv[2], sys.argv[3]
bs = []
for line in open(jsonl_path, encoding="utf-8"):
    if not line.strip().startswith("{"):
        continue
    d = json.loads(line)
    if d.get("reason") == "build-script-executed" and "/mds-ble#" in d.get("package_id", ""):
        bs.append(d)
assert len(bs) == 1, f"非 Mac 主机 build-script-executed 数量异常: {len(bs)}"
out_dir = bs[0]["out_dir"]
stdout_text = None
for candidate in (
    os.path.join(os.path.dirname(out_dir), "run", "stdout"),
    os.path.join(os.path.dirname(out_dir), "output"),
):
    if os.path.isfile(candidate):
        with open(candidate, encoding="utf-8") as fh:
            stdout_text = fh.read()
        break
assert stdout_text is not None, f"找不到构建脚本 stdout 记录（out_dir={out_dir}）"
assert "cargo:rustc-link-lib=framework=CoreBluetooth" in stdout_text
assert "cargo:rustc-link-lib=framework=Foundation" in stdout_text
if feat == "default":
    assert "cargo:rustc-link-arg=-Wl,-rpath," in stdout_text
    assert "cargo:rustc-link-lib=dylib=DSCoreBluetoothProtoFFI" in stdout_text
else:
    assert "rpath" not in stdout_text
    assert "DSCoreBluetoothProtoFFI" not in stdout_text
cc_calls = [l for l in open(cc_log, encoding="utf-8").read().splitlines() if "macos_cb.m" in l]
assert len(cc_calls) == 1 and "-fobjc-arc" in cc_calls[0], f"非 Mac 主机应按 TARGET 编译 macos_cb.m: {cc_calls}"
print(f"  PASS: 非 Mac 主机 → aarch64-apple-darwin cargo check（{feat}）通过，build.rs 可用 cc 且按 TARGET 选桥")
PY
    done
else
    echo "[cross 3/3] 跳过额外跨架构/非 Mac 主机构建（本机无对应 std 或非适用宿主）；交叉组合已由矩阵覆盖"
fi

matchsticks_exit_guard_finish
