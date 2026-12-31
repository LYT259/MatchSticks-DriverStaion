#!/bin/bash
# crates/mds-ble/scripts/test-mds-ble.sh
# Offline zero-hardware automated guard for Stage P1 `crates/mds-ble` + `DSCoreBluetoothProtoFFI` (ADR-0030).
# Verifies:
#   1. Swift DSCoreBluetoothProtoFFI builds cleanly;
#   2. Rust `crates/mds-ble` passes `cargo check --all-targets` and `cargo test` with default and no-default features;
#   3. Headless `mds-ble-proto self-test` passes both Direction A and Direction B in-memory round-trips;
#   4. Dynamic library check (`otool -L` on macOS, `ldd` on Linux) proves macOS CoreBluetooth linkage and 0 GPL bluetooth/dbus linkage;
#   5. Cross-target build-script regression (TARGET-driven bridge/framework/rpath selection, #533).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${CRATE_DIR}/../.." && pwd)"

if [ "$(uname -s)" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

if [ -f "${REPO_ROOT}/scripts/build-tuning.sh" ]; then
    source "${REPO_ROOT}/scripts/build-tuning.sh"
fi

echo "[1/6] Building Swift DSCoreBluetoothProtoFFI..."
if declare -F matchsticks_swift_build >/dev/null 2>&1; then
    (cd "${REPO_ROOT}" && matchsticks_swift_build --product DSCoreBluetoothProtoFFI)
else
    (cd "${REPO_ROOT}" && swift build --product DSCoreBluetoothProtoFFI)
fi
# 跨工作树共享 CARGO_TARGET_DIR 时显式传入当前工作树的 Swift 产物目录，触发 build.rs 的
# cargo:rerun-if-env-changed=DSCORE_BT_PROTO_FFI_DIR，避免沿用已删除旧工作树的 -Wl,-rpath。
export DSCORE_BT_PROTO_FFI_DIR="${DSCORE_BT_PROTO_FFI_DIR:-$(cd "${REPO_ROOT}" && swift build --show-bin-path | tail -1)}"

if declare -F matchsticks_cargo_prepare_env >/dev/null 2>&1; then
    (cd "${REPO_ROOT}" && true)
    pushd "${REPO_ROOT}" >/dev/null
    matchsticks_cargo_prepare_env mds-ble
    popd >/dev/null
fi
run_cargo() {
    if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
        matchsticks_run_build_cmd cargo "$@"
    else
        cargo "$@"
    fi
}

echo "[2/6] Running Rust crates/mds-ble tests (default and no-default features)..."
(cd "${CRATE_DIR}" && run_cargo test --locked)
(cd "${CRATE_DIR}" && run_cargo test --locked --no-default-features)

echo "[3/6] Running cargo check --all-targets (default and no-default features)..."
(cd "${CRATE_DIR}" && run_cargo check --locked --all-targets)
(cd "${CRATE_DIR}" && run_cargo check --locked --all-targets --no-default-features)

echo "[4/6] Running headless mds-ble-proto self-test, relay-self-test, and checking linkage..."
(cd "${CRATE_DIR}" && run_cargo run --locked --bin mds-ble-proto -- self-test)
(cd "${CRATE_DIR}" && run_cargo run --locked --bin mds-ble-proto -- relay-self-test)

BIN_PATH="${CARGO_TARGET_DIR:-${CRATE_DIR}/target}/debug/mds-ble-proto"
if [ "$(uname -s)" = "Darwin" ]; then
    LINKED="$(otool -L "${BIN_PATH}")"
    echo "${LINKED}"
    if ! echo "${LINKED}" | grep -F 'CoreBluetooth.framework' >/dev/null 2>&1; then
        echo "ERROR: macOS mds-ble-proto must link CoreBluetooth.framework" >&2
        exit 1
    fi
elif [ "$(uname -s)" = "Linux" ]; then
    LINKED="$(ldd "${BIN_PATH}")"
    echo "${LINKED}"
else
    LINKED=""
fi

if [ -n "${LINKED}" ]; then
    if echo "${LINKED}" | grep -iE 'libbluetooth|libdbus|bluez' >/dev/null 2>&1; then
        echo "ERROR: forbidden GPL bluetooth or C dbus library linked into mds-ble-proto!" >&2
        exit 1
    fi
fi

echo "[5/6] Running offline two-host-relay-check.sh --mock self-test..."
bash "${SCRIPT_DIR}/two-host-relay-check.sh" --mock --bin "${BIN_PATH}" >/dev/null
bash "${SCRIPT_DIR}/two-host-relay-check.sh" --plan --remote-ssh "example-peer" >/dev/null
if env -u MDS_BLE_REMOTE_SSH bash "${SCRIPT_DIR}/two-host-relay-check.sh" --plan >/dev/null 2>&1; then
    echo "ERROR: two-host-relay-check.sh --plan must fail closed when --remote-ssh is omitted" >&2
    exit 1
fi

echo "[6/6] Running cross-target build-script regression (#533)..."
env -u DSCORE_BT_PROTO_FFI_DIR bash "${SCRIPT_DIR}/test-cross-build.sh"

echo "PASS: Stage P1/P3 crates/mds-ble offline verification succeeded (0 GPL libraries linked)."
