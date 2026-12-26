#!/bin/bash
# crates/mds-ble/scripts/build-macos-tcc-probe-app.sh
# Build a minimal temporary ad-hoc signed macOS .app wrapping `mds-ble-proto` +
# `libDSCoreBluetoothProtoFFI.dylib` with `NSBluetoothAlwaysUsageDescription` and
# signed via `scripts/sign-app.sh` (ADR-0029 fixed `identifier` Designated Requirement)
# to verify macOS Bluetooth TCC behavior in Stage P1 (ADR-0030 §1 & §6).
#
# Never installs into /Applications and never touches production app bundles.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${CRATE_DIR}/../.." && pwd)"

OUT_DIR="${1:-/tmp/mds-ble-tcc-probe}"
BUNDLE_ID="${MDS_BLE_PROBE_BUNDLE_ID:-org.ghfrc.matchsticks-ble-proto}"
APP_PATH="${OUT_DIR}/MDSBleProtoProbe.app"

BIN_PATH="${CRATE_DIR}/target/debug/mds-ble-proto"
DYLIB_PATH="${REPO_ROOT}/.build/debug/libDSCoreBluetoothProtoFFI.dylib"

if [ ! -x "${BIN_PATH}" ]; then
    echo "error: ${BIN_PATH} not found; build crates/mds-ble first" >&2
    exit 1
fi
if [ ! -f "${DYLIB_PATH}" ]; then
    echo "error: ${DYLIB_PATH} not found; run swift build --product DSCoreBluetoothProtoFFI first" >&2
    exit 1
fi

rm -rf "${APP_PATH}"
mkdir -p "${APP_PATH}/Contents/MacOS" "${APP_PATH}/Contents/Frameworks"

cp "${BIN_PATH}" "${APP_PATH}/Contents/MacOS/mds-ble-proto"
cp "${DYLIB_PATH}" "${APP_PATH}/Contents/Frameworks/libDSCoreBluetoothProtoFFI.dylib"
chmod +x "${APP_PATH}/Contents/MacOS/mds-ble-proto"

# Point executable rpath to @executable_path/../Frameworks so the .app is self-contained.
install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP_PATH}/Contents/MacOS/mds-ble-proto" 2>/dev/null || true

cat > "${APP_PATH}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>mds-ble-proto</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MDSBleProtoProbe</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>MatchSticks Driver Station Stage P1 Bluetooth prototype verification (ADR-0030).</string>
</dict>
</plist>
EOF

bash "${REPO_ROOT}/scripts/sign-app.sh" "${APP_PATH}"
echo "Built & signed Stage P1 TCC probe bundle: ${APP_PATH}"
echo "CDHash:"
codesign -dvvv "${APP_PATH}" 2>&1 | grep -E '^(Identifier|CDHash|Signature|Authority)=' || true
