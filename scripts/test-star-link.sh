#!/bin/bash
# GitHub Star link regression: hosted-button test with an injected opener only.
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

star_run_swiftc() {
    local jobs=""
    if declare -F matchsticks_resolve_build_jobs >/dev/null 2>&1; then
        jobs="$(matchsticks_resolve_build_jobs)"
    fi
    if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
        if [ -n "$jobs" ]; then
            matchsticks_run_build_cmd swiftc -j "$jobs" "$@"
        else
            matchsticks_run_build_cmd swiftc "$@"
        fi
    elif [ -n "$jobs" ]; then
        swiftc -j "$jobs" "$@"
    else
        swiftc "$@"
    fi
}

BUILD_DIR=".build/star-link-test"
matchsticks_exit_guard_install 'rm -rf "$BUILD_DIR"'
mkdir -p "$BUILD_DIR"
cat > "$BUILD_DIR/BundleModuleShim.swift" <<'EOF'
import Foundation
extension Bundle { static let module = Bundle.main }
EOF

star_run_swiftc -swift-version 5 -emit-library -emit-module -module-name DSCore \
  -emit-module-path "$BUILD_DIR/DSCore.swiftmodule" \
  Sources/DSCore/*.swift "$BUILD_DIR/BundleModuleShim.swift" \
  -o "$BUILD_DIR/libDSCore.dylib"
app_sources=(
  Sources/MatchSticksDriverStaion/DSModel.swift
  Sources/MatchSticksDriverStaion/BuiltInSimulatorController.swift
  Sources/MatchSticksDriverStaion/AIControlState.swift
  Sources/MatchSticksDriverStaion/AIDesktopHost.swift
  Sources/MatchSticksDriverStaion/DiagnosticsUploader.swift
  Sources/MatchSticksDriverStaion/MiniReferenceStyle.swift
  Sources/MatchSticksDriverStaion/LocalNetworkDiscovery.swift
  Sources/MatchSticksDriverStaion/HIDInputManager.swift
  Sources/MatchSticksDriverStaion/MacStatusMonitor.swift
  Sources/MatchSticksDriverStaion/MacHardware.swift
  Sources/MatchSticksDriverStaion/MacHardwareSources.swift
  Sources/MatchSticksDriverStaion/PermissionRuntimeMonitor.swift
  Sources/MatchSticksDriverStaion/FirewallVerificationProbe.swift
  Sources/MatchSticksDriverStaion/Views/PermissionsView.swift
  Sources/MatchSticksDriverStaion/Views/RobotHistoryView.swift
  Sources/MatchSticksDriverStaion/Views/RobotView.swift
  Sources/MatchSticksDriverStaion/Views/DSStyle.swift
  Sources/MatchSticksDriverStaion/Views/DSControls.swift
  Sources/MatchSticksDriverStaion/PracticeAudioPlayer.swift
  Sources/MatchSticksDriverStaion/AudioOutputPolicy.swift
  Sources/MatchSticksDriverStaion/PracticeCountdownSpeech.swift
  Sources/MatchSticksDriverStaion/UpdateFlow.swift
  Sources/MatchSticksDriverStaion/MainWindowDoubleClick.swift
  Sources/MatchSticksDriverStaion/Shortcuts.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputReport.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputLifecycle.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputManager.swift
  Sources/MatchSticksDriverStaion/GamepadInputManager.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ThumbstickMotion.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ThumbstickSceneView.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ArtworkContour.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/FlightGripSurface.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/FlightStickSceneView.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtwork.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtworkOverlay.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadKeyShapes.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadKeyHighlight.swift
  Sources/MatchSticksDriverStaion/Views/GamepadSkinView.swift
  Sources/MatchSticksDriverStaion/AppIconAppearance.swift
  Sources/MatchSticksDriverStaion/WindowScreenPolicy.swift
  Sources/MatchSticksDriverStaion/Views/GitHubStarButton.swift
)
if [ -f Sources/MatchSticksDriverStaion/UpdateChannel.swift ]; then
  app_sources+=(Sources/MatchSticksDriverStaion/UpdateChannel.swift)
else
  echo "Integration checklist: merge feat/auto-update-channels, then rerun test-star-link.sh to compile Sources/MatchSticksDriverStaion/UpdateChannel.swift."
fi

star_run_swiftc -parse-as-library -swift-version 5 \
  -I "$BUILD_DIR" -L "$BUILD_DIR" -lDSCore \
  "${app_sources[@]}" \
  "$BUILD_DIR/BundleModuleShim.swift" \
  Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift \
  -o "$BUILD_DIR/GitHubStarButtonTests"
"$BUILD_DIR/GitHubStarButtonTests"
matchsticks_exit_guard_finish
