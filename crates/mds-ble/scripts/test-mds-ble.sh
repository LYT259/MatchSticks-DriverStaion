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

echo "[1/5] Building Swift DSCoreBluetoothProtoFFI..."
(cd "${REPO_ROOT}" && swift build --product DSCoreBluetoothProtoFFI)

echo "[2/5] Running Rust crates/mds-ble tests (default and no-default features)..."
(cd "${CRATE_DIR}" && cargo test --locked)
(cd "${CRATE_DIR}" && cargo test --locked --no-default-features)

echo "[3/5] Running cargo check --all-targets (default and no-default features)..."
(cd "${CRATE_DIR}" && cargo check --locked --all-targets)
(cd "${CRATE_DIR}" && cargo check --locked --all-targets --no-default-features)

echo "[4/5] Running headless mds-ble-proto self-test (Direction A & Direction B) and checking linkage..."
(cd "${CRATE_DIR}" && cargo run --locked --bin mds-ble-proto -- self-test)

BIN_PATH="${CRATE_DIR}/target/debug/mds-ble-proto"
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

echo "[5/5] Running cross-target build-script regression (#533)..."
bash "${SCRIPT_DIR}/test-cross-build.sh"

echo "PASS: Stage P1 crates/mds-ble offline verification succeeded (0 GPL libraries linked)."
