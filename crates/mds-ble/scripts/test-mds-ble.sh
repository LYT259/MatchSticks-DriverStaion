#!/bin/bash
# crates/mds-ble/scripts/test-mds-ble.sh
# Offline zero-hardware automated guard for Stage P1 `crates/mds-ble` + `DSCoreBluetoothProtoFFI` (ADR-0030).
# Verifies:
#   1. Swift DSCoreBluetoothProtoFFI builds cleanly;
#   2. Rust `crates/mds-ble` compiles cleanly and passes all unit + FFI tests;
#   3. Headless `mds-ble-proto self-test` passes both Direction A and Direction B in-memory round-trips;
#   4. Dynamic library check (`otool -L` on macOS, `ldd` on Linux) proves 0 GPL bluetooth/dbus linkage.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${CRATE_DIR}/../.." && pwd)"

if [ "$(uname -s)" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

echo "[1/4] Building Swift DSCoreBluetoothProtoFFI..."
(cd "${REPO_ROOT}" && swift build --product DSCoreBluetoothProtoFFI)

echo "[2/4] Running Rust crates/mds-ble unit + FFI tests..."
(cd "${CRATE_DIR}" && cargo test)

echo "[3/4] Running headless mds-ble-proto self-test (Direction A & Direction B)..."
(cd "${CRATE_DIR}" && cargo run --bin mds-ble-proto -- self-test)

echo "[4/4] Verifying zero GPL bluetooth/C-dbus dynamic library linkage..."
BIN_PATH="${CRATE_DIR}/target/debug/mds-ble-proto"
if [ "$(uname -s)" = "Darwin" ]; then
    LINKED="$(otool -L "${BIN_PATH}")"
elif [ "$(uname -s)" = "Linux" ]; then
    LINKED="$(ldd "${BIN_PATH}")"
else
    LINKED=""
fi

if [ -n "${LINKED}" ]; then
    echo "${LINKED}"
    if echo "${LINKED}" | grep -iE 'libbluetooth|libdbus|bluez' >/dev/null 2>&1; then
        echo "ERROR: forbidden GPL bluetooth or C dbus library linked into mds-ble-proto!" >&2
        exit 1
    fi
fi

echo "PASS: Stage P1 crates/mds-ble offline verification succeeded (0 GPL libraries linked)."
