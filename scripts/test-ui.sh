#!/bin/bash
# Dry app-state regression tests; no network or simulator startup.
# Builds DSCore from source into its own dylib+swiftmodule, then compiles the
# MatchSticks Driver Station app layer and tests against them — independent of SPM's build layout, which
# differs between the Xcode and native toolchains.
# 设置域、数据目录与家目录都隔离：每次运行用自己的设置 suite、自己的数据目录和替身家目录，
# 不读写正式数据目录（见 scripts/ui-test-data-isolation.sh）。
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1

MATCHSTICKS_UI_TEST_REAL_RESOURCES=0
MATCHSTICKS_UI_TEST_LANGUAGE=""
HOST_ARGS=()
HOST_ARGS_PRESENT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --real-resources)
            MATCHSTICKS_UI_TEST_REAL_RESOURCES=1
            shift
            ;;
        --language)
            [ $# -ge 2 ] || { echo "test-ui.sh: --language 需要 chinese 或 english" >&2; exit 2; }
            case "$2" in
                chinese|english) MATCHSTICKS_UI_TEST_LANGUAGE="$2" ;;
                *) echo "test-ui.sh: --language 只支持 chinese 或 english（得到 $2）" >&2; exit 2 ;;
            esac
            shift 2
            ;;
        *)
            HOST_ARGS+=("$1")
            HOST_ARGS_PRESENT=1
            shift
            ;;
    esac
done
HOST_FILTER="${HOST_ARGS[0]-}"

# 测试隔离：每次运行生成唯一、合法的反 DNS suite 名，导出给被测进程。
# 新前缀 MATCHSTICKS_DRIVER_STAION_*；中间形态 MATCHSTICKS_DRIVER_STATION_SETTINGS_SUITE 与旧
# MATCHSTICKS_DS_SETTINGS_SUITE / GHDS_SETTINGS_SUITE 作为兼容 alias 一并导出，保证任何仍读
# 旧名的被测路径也落在隔离 suite 上。退出时只删本脚本创建的 suite（含 cfprefsd 留下的空
# plist），不碰正式域。
MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE="org.ghfrc.driverstation.test.ui.$$.$(date +%Y%m%d%H%M%S).$RANDOM"
MATCHSTICKS_DRIVER_STATION_SETTINGS_SUITE="$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE"
MATCHSTICKS_DS_SETTINGS_SUITE="$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE"
GHDS_SETTINGS_SUITE="$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE"
export MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE MATCHSTICKS_DRIVER_STATION_SETTINGS_SUITE MATCHSTICKS_DS_SETTINGS_SUITE GHDS_SETTINGS_SUITE
cleanup_settings_suite() {
    local suite="${MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE:-}"
    case "$suite" in
        org.ghfrc.driverstation.test.*) ;;
        *) return 0 ;;
    esac
    defaults delete "$suite" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$suite.plist" 2>/dev/null || true
}

# 数据目录隔离（#338）：宿主里有用例把诊断上传队列写到 Application Support 根下，根没被覆盖就是正式数据目录。
# 调用者设了 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 就用它（退出时不删）；没设就每次运行自建一个唯一的
# 目录（退出时删），建不出来就停，不落到正式数据目录。宿主还在替身家目录里运行，跑完后核对替身里的正式数据目录
# 一个字节没变。细节见 scripts/ui-test-data-isolation.sh。
source scripts/ui-test-data-isolation.sh
# 退出状态保护（#386，scripts/exit-guard.sh）：macOS 自带的 bash 3.2 在 set -e + EXIT trap 下遇到未定义变量这类展开错误时，
# 是带着 0 进 EXIT trap 的。没跑到脚本末尾却要以 0 退出，一律算失败，不给假绿；清理只在主壳里、由 trap 跑一次
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi
# 收尾顺序：先结束宿主、删自建的数据目录；再删脚本自己的设置 suite；最后是测试设置 suite 的登记簿
#（#387）：宿主建的 suite 由宿主自己删，宿主崩溃、被杀、带过滤参数提前 exit 时没删的，脚本按登记簿删，
# 延迟复核之后删登记簿——还有删不掉的，这一步返回非零，整趟算失败。放在最后：它要等一会儿。
cleanup_on_exit() {
    matchsticks_ui_test_data_cleanup        # 先结束本脚本拉起的宿主、删本次自建的数据目录
    cleanup_settings_suite
    matchsticks_ui_test_suites_finish
}
matchsticks_exit_guard_install cleanup_on_exit
# 信号先转成 exit，EXIT trap 才有机会收尾（bash 被信号直接带走时不跑 EXIT trap）。
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
matchsticks_ui_test_data_enter

# 本机默认 Xcode（CLT 无 SwiftUI 宏插件，编不过主工程）；其他环境沿用系统默认工具链
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# 2022–2026 官方 FMS Audience Module 的内嵌 Foghorn 均为此原始文件。
echo "767354f7dead260f2bf5d1b65cac710ceec0c035fff6e5c7dfab86a7e02cc761  Sources/MatchSticksDriverStaion/Resources/FOGHORN.wav" | shasum -a 256 -c -

if [ "${MATCHSTICKS_DS_SKIP_PREBUILD:-0}" != "1" ]; then
    if declare -F matchsticks_swift_build >/dev/null 2>&1; then
        matchsticks_swift_build   # 先确认主工程可构建（常规门禁）
    else
        swift build   # 先确认主工程可构建（常规门禁）
    fi
fi
mkdir -p .build/uitest
# 手工编译无 SPM 资源代码生成：Bundle.module 指向按 SwiftPM 扁平结构组装的测试资源包。
# 手柄与倒数音频按 SwiftPM .process 的真实平铺布局组装。DSCore 英文表不在 libDSCore.dylib 旁边，
# 默认全量路径照旧不加载它（English 模式回退中文键）；--real-resources 给主宿主显式加载同一源码组装的包。
cat > .build/uitest/BundleModuleShim.swift <<'EOF'
import Foundation
extension Bundle {
    static let module = Bundle(path: FileManager.default.currentDirectoryPath + "/.build/uitest/TestResources.bundle")!
}
EOF
rm -rf .build/uitest/TestResources.bundle
mkdir -p .build/uitest/TestResources.bundle/Contents/Resources
ditto Sources/MatchSticksDriverStaion/Resources/ .build/uitest/TestResources.bundle/Contents/Resources/
ditto Sources/MatchSticksDriverStaion/Resources/AppIcons/ .build/uitest/TestResources.bundle/Contents/Resources/
ditto Sources/MatchSticksDriverStaion/Resources/Gamepads/ .build/uitest/TestResources.bundle/Contents/Resources/
ditto Sources/MatchSticksDriverStaion/Resources/Countdown/ .build/uitest/TestResources.bundle/Contents/Resources/
rm -rf .build/uitest/TestResources.bundle/Contents/Resources/Countdown
# 遥测双语专项用的 DSCore 资源包（#322）：英文表取自与被测 DSCore 同一棵源码树，按 SwiftPM 资源包布局组装。
# 它不放在 libDSCore.dylib 旁边，所以只有文件末尾的双语专项经 DSCORE_RESOURCE_BUNDLE 加载它。
DSCORE_BUNDLE="$PWD/.build/uitest/DSCoreResources/MatchSticksDriverStaion_DSCore.bundle"
rm -rf "$PWD/.build/uitest/DSCoreResources"
mkdir -p "$DSCORE_BUNDLE/Contents/Resources"
ditto Sources/DSCore/Resources "$DSCORE_BUNDLE/Contents/Resources"
test -f "$DSCORE_BUNDLE/Contents/Resources/en.lproj/Localizable.strings"
if [ "$MATCHSTICKS_UI_TEST_REAL_RESOURCES" = 1 ]; then
    cmp -s "$DSCORE_BUNDLE/Contents/Resources/en.lproj/Localizable.strings" \
        Sources/DSCore/Resources/en.lproj/Localizable.strings || {
        echo "test-ui.sh: 真实资源包与当前源码的英文表不一致" >&2
        exit 1
    }
fi
ui_run_swiftc() {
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

ui_use_binary_cache=0
if [ "${MATCHSTICKS_DS_FRESH_BUILD:-0}" != "1" ] && [ "${MATCHSTICKS_UI_TEST_NO_CACHE:-0}" != "1" ] \
    && [ -f Sources/DSCore/DSClient.swift ] && [ -f Sources/DSCore/NIPackets.swift ] \
    && command -v shasum >/dev/null 2>&1; then
    ui_use_binary_cache=1
fi

DSCORE_SWIFTC_SOURCES=( Sources/DSCore/*.swift .build/uitest/BundleModuleShim.swift )
dscore_cache_key=""
dscore_cache_hit=0
if [ "$ui_use_binary_cache" -eq 1 ]; then
    swiftc_ver="$(swiftc --version 2>&1 | head -1 || true)"
    dscore_cache_key="$( { printf '%s\n' "$swiftc_ver" "${DEVELOPER_DIR:-}"; shasum -a 256 "${DSCORE_SWIFTC_SOURCES[@]}" | LC_ALL=C sort; } | shasum -a 256 | awk '{print $1}' )"
    if [ -f .build/uitest/libDSCore.dylib ] && [ -f .build/uitest/DSCore.swiftmodule ] \
        && [ -f .build/uitest/dscore.sha256 ] && [ "$(cat .build/uitest/dscore.sha256 2>/dev/null || true)" = "$dscore_cache_key" ]; then
        dscore_cache_hit=1
    fi
fi
if [ "$dscore_cache_hit" -eq 0 ]; then
    ui_run_swiftc -swift-version 5 -emit-library -emit-module -module-name DSCore \
      -emit-module-path .build/uitest/DSCore.swiftmodule \
      "${DSCORE_SWIFTC_SOURCES[@]}" -o .build/uitest/libDSCore.dylib
    [ -n "$dscore_cache_key" ] && printf '%s\n' "$dscore_cache_key" > .build/uitest/dscore.sha256
fi

SPARKLE_FW="$(ls -d .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/*/Sparkle.framework 2>/dev/null | head -1)"
if [ -z "$SPARKLE_FW" ]; then echo "test-ui.sh: Sparkle.framework not found under .build/artifacts (run swift build first)"; exit 1; fi

UI_SWIFTC_SOURCES=(
  Sources/MatchSticksDriverStaion/MatchSticksDriverStaionApp.swift Sources/MatchSticksDriverStaion/DSModel.swift Sources/MatchSticksDriverStaion/BuiltInSimulatorController.swift Sources/MatchSticksDriverStaion/MiniReferenceStyle.swift
  Sources/MatchSticksDriverStaion/AIControlState.swift
  Sources/MatchSticksDriverStaion/AIDesktopHost.swift
  Sources/MatchSticksDriverStaion/Views/AIControlView.swift
  Sources/MatchSticksDriverStaion/LocalNetworkDiscovery.swift
  Sources/MatchSticksDriverStaion/PermissionRuntimeMonitor.swift
  Sources/MatchSticksDriverStaion/FirewallVerificationProbe.swift
  Sources/MatchSticksDriverStaion/HIDInputManager.swift
  Sources/MatchSticksDriverStaion/MacStatusMonitor.swift Sources/MatchSticksDriverStaion/PracticeRoomTopology.swift Sources/MatchSticksDriverStaion/PracticeRoomState.swift
  Sources/MatchSticksDriverStaion/MacHardware.swift
  Sources/MatchSticksDriverStaion/MacHardwareSources.swift Sources/MatchSticksDriverStaion/Views/DSStyle.swift
  Sources/MatchSticksDriverStaion/Views/DSControls.swift Sources/MatchSticksDriverStaion/PracticeAudioPlayer.swift
  Sources/MatchSticksDriverStaion/AudioOutputPolicy.swift
  Sources/MatchSticksDriverStaion/PracticeCountdownSpeech.swift
  Sources/MatchSticksDriverStaion/AppLifecycle.swift
  Sources/MatchSticksDriverStaion/UpdateFlow.swift Sources/MatchSticksDriverStaion/UpdateChannel.swift
  Sources/MatchSticksDriverStaion/UpdateCheckScheduler.swift Sources/MatchSticksDriverStaion/UpdateReachability.swift
  Sources/MatchSticksDriverStaion/UpdateProbeTransport.swift Sources/MatchSticksDriverStaion/UpdateRequestRouting.swift
  Sources/MatchSticksDriverStaion/UpdateRequestTransport.swift Sources/MatchSticksDriverStaion/Views/UpdateBadge.swift
  Sources/MatchSticksDriverStaion/DiagnosticsUploader.swift
  Sources/MatchSticksDriverStaion/MainWindowDoubleClick.swift
  Sources/MatchSticksDriverStaion/UpdateCenter.swift
  Sources/MatchSticksDriverStaion/Views/DSStatusBar.swift
  Sources/MatchSticksDriverStaion/Views/SetupView.swift
  Sources/MatchSticksDriverStaion/Views/CameraView.swift
  Sources/MatchSticksDriverStaion/Views/GitHubStarButton.swift
  Sources/MatchSticksDriverStaion/Views/MacStatusView.swift
  Sources/MatchSticksDriverStaion/Views/MessagesView.swift
  Sources/MatchSticksDriverStaion/Views/RobotHistoryView.swift
  Sources/MatchSticksDriverStaion/Views/RobotView.swift
  Sources/MatchSticksDriverStaion/Views/WindowChromeControls.swift
  .build/uitest/BundleModuleShim.swift Sources/MatchSticksDriverStaion/Shortcuts.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputReport.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputLifecycle.swift
  Sources/MatchSticksDriverStaion/XInputUSB/F310XInputManager.swift
  Sources/MatchSticksDriverStaion/GamepadInputManager.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ThumbstickMotion.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ThumbstickSceneView.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/ArtworkContour.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/FlightGripSurface.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/FlightStickSceneView.swift
  Sources/MatchSticksDriverStaion/Views/OperationView.swift
  Sources/MatchSticksDriverStaion/Views/PracticeTimingEditor.swift Sources/MatchSticksDriverStaion/Views/PracticeRoomTopologyView.swift Sources/MatchSticksDriverStaion/Views/PracticeRoomView.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtwork.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadArtworkOverlay.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadKeyShapes.swift
  Sources/MatchSticksDriverStaion/Views/GamepadArtwork/GamepadKeyHighlight.swift
  Sources/MatchSticksDriverStaion/Views/GamepadSkinView.swift
  Sources/MatchSticksDriverStaion/Views/USBDevicesView.swift
  Sources/MatchSticksDriverStaion/AppIconAppearance.swift
  Sources/MatchSticksDriverStaion/Views/DriverStationBrand.swift
  Sources/MatchSticksDriverStaion/Views/AppIconAppearanceCards.swift
  Sources/MatchSticksDriverStaion/Views/PermissionsView.swift
  Sources/MatchSticksDriverStaion/Views/SettingsView.swift
  Tests/MatchSticksDriverStaionUITests/UiReferenceSnapshots.swift
  Tests/MatchSticksDriverStaionUITests/OffscreenRenderSupport.swift
  Tests/MatchSticksDriverStaionUITests/TestText.swift
  Tests/MatchSticksDriverStaionUITests/main.swift Tests/MatchSticksDriverStaionUITests/F310XInputReportTests.swift
  Tests/MatchSticksDriverStaionUITests/UpdateChannelTests.swift
  Tests/MatchSticksDriverStaionUITests/SelectControlToggleTests.swift
  Tests/MatchSticksDriverStaionUITests/UpdateSchedulerTests.swift
  Tests/MatchSticksDriverStaionUITests/UpdateReachabilityTests.swift
  Tests/MatchSticksDriverStaionUITests/UpdateRequestRoutingTests.swift
  Tests/MatchSticksDriverStaionUITests/UpdateBadgeBehaviorTests.swift
  Tests/MatchSticksDriverStaionUITests/AppLifecycleTests.swift
  Tests/MatchSticksDriverStaionUITests/F310XInputLifecycleTests.swift
  Tests/MatchSticksDriverStaionUITests/GamepadArtworkTests.swift Tests/MatchSticksDriverStaionUITests/GamepadSkinPickerTests.swift
  Tests/MatchSticksDriverStaionUITests/GamepadSkinPickerInteractionTests.swift
  Tests/MatchSticksDriverStaionUITests/GamepadKeyFeedbackTests.swift
  Tests/MatchSticksDriverStaionUITests/ThumbstickMotionTests.swift
  Tests/MatchSticksDriverStaionUITests/ThumbstickSceneTests.swift
  Tests/MatchSticksDriverStaionUITests/FlightGripSurfaceTests.swift
  Tests/MatchSticksDriverStaionUITests/FlightStickSceneTests.swift
  Tests/MatchSticksDriverStaionUITests/DirewolfArtworkTests.swift
  Tests/MatchSticksDriverStaionUITests/ArtworkIntegrityTests.swift
  Tests/MatchSticksDriverStaionUITests/GamepadRenderingTests.swift Tests/MatchSticksDriverStaionUITests/GamepadTriggerRangeTests.swift
  Tests/MatchSticksDriverStaionUITests/JoystickSlotOrderingTests.swift
  Tests/MatchSticksDriverStaionUITests/JoystickDeviceIdentityTests.swift
  Tests/MatchSticksDriverStaionUITests/JoystickCardInteractionTests.swift
  Tests/MatchSticksDriverStaionUITests/AppIconAppearanceTests.swift
  Tests/MatchSticksDriverStaionUITests/DriverStationBrandTests.swift
  Sources/MatchSticksDriverStaion/Views/MiniNIClassicView.swift
  Sources/MatchSticksDriverStaion/Views/MiniView.swift Sources/MatchSticksDriverStaion/MiniDriverStation.swift
  Sources/MatchSticksDriverStaion/AppFonts.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSSkin.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSControls.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSPresentation.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSMainPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSGamepadPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSSettingsPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSLogPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSCameraPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDSReportingPage.swift
  Sources/MatchSticksDriverStaion/Views/FIRSTDriverStation/FIRSTDriverStationView.swift
  Sources/MatchSticksDriverStaion/MiniFloatingWindow.swift
  Sources/MatchSticksDriverStaion/WindowChromeAccessory.swift
  Sources/MatchSticksDriverStaion/WindowScreenPolicy.swift
  Sources/MatchSticksDriverStaion/AcceptanceInstancePolicy.swift
  Sources/MatchSticksDriverStaion/Views/AcceptanceInstanceBadge.swift
  Tests/MatchSticksDriverStaionUITests/MiniDriverStationTests.swift
  Tests/MatchSticksDriverStaionUITests/FIRSTDriverStationTests.swift
  Tests/MatchSticksDriverStaionUITests/FIRSTAndMiniPolishTests.swift
  Tests/MatchSticksDriverStaionUITests/CANConsumptionTests.swift
  Tests/MatchSticksDriverStaionUITests/LocalNetworkDiscoveryTests.swift
  Tests/MatchSticksDriverStaionUITests/GlobalSafetyShortcutTests.swift
  Tests/MatchSticksDriverStaionUITests/E2EProbeIsolationTests.swift
  Tests/MatchSticksDriverStaionUITests/PermissionRuntimeMonitorTests.swift
  Tests/MatchSticksDriverStaionUITests/FirewallVerificationProbeTests.swift
  Tests/MatchSticksDriverStaionUITests/PracticeProgressTests.swift
  Tests/MatchSticksDriverStaionUITests/PracticeRoomTests.swift
  Tests/MatchSticksDriverStaionUITests/PracticeCountdownSpeechTests.swift
  Tests/MatchSticksDriverStaionUITests/MacHardwareMonitoringTests.swift
  Tests/MatchSticksDriverStaionUITests/MacHardwareInterfaceTests.swift
  Tests/MatchSticksDriverStaionUITests/RobotTelemetryTests.swift
  Tests/MatchSticksDriverStaionUITests/AcceptanceHooksTests.swift
  Tests/MatchSticksDriverStaionUITests/AcceptanceInstanceTests.swift
  Tests/MatchSticksDriverStaionUITests/SessionRecordingTests.swift
  Tests/MatchSticksDriverStaionUITests/DiagnosticsSharingTests.swift
  Tests/MatchSticksDriverStaionUITests/SafetyHardeningTests.swift
  Tests/MatchSticksDriverStaionUITests/SafetyAcceptancePolishTests.swift
  Tests/MatchSticksDriverStaionUITests/NativeSafetyGapTests.swift
  Tests/MatchSticksDriverStaionUITests/AIControlPhase3Tests.swift
  Tests/MatchSticksDriverStaionUITests/MainUIPolishTests.swift
  Tests/MatchSticksDriverStaionUITests/BuiltInSimulatorConnectionTests.swift
  Tests/MatchSticksDriverStaionUITests/TestSettingsSuite.swift
  Tests/MatchSticksDriverStaionUITests/TestSettingsSuiteTests.swift
  Tests/MatchSticksDriverStaionUITests/UITestDataIsolation.swift
)

ui_cache_key=""
ui_cache_hit=0
if [ "$ui_use_binary_cache" -eq 1 ]; then
    ui_cache_key="$( { printf '%s\n' "$dscore_cache_key" "$SPARKLE_FW"; shasum -a 256 "${UI_SWIFTC_SOURCES[@]}"; } | shasum -a 256 | awk '{print $1}' )"
    if [ -x .build/MatchSticksDriverStaionUIStateTests ] \
        && [ -f .build/uitest/uistate.sha256 ] && [ "$(cat .build/uitest/uistate.sha256 2>/dev/null || true)" = "$ui_cache_key" ]; then
        ui_cache_hit=1
    fi
fi
if [ "$ui_cache_hit" -eq 0 ]; then
    ui_run_swiftc -parse-as-library -swift-version 5 -DMATCHSTICKS_DS_UI_TEST_BUNDLE \
      -I .build/uitest -L .build/uitest -lDSCore \
      -F "$(dirname "$SPARKLE_FW")" -framework Sparkle -Xlinker -rpath -Xlinker "$(dirname "$SPARKLE_FW")" \
      "${UI_SWIFTC_SOURCES[@]}" \
      -o .build/MatchSticksDriverStaionUIStateTests
    [ -n "$ui_cache_key" ] && printf '%s\n' "$ui_cache_key" > .build/uitest/uistate.sha256
fi
# 门禁自检（#338）：去掉数据目录覆盖值启动真实宿主，它必须拒绝启动。--safety-only 里有真的会写 Outbox 的用例
# （sessionRecordingTests），门禁失灵时才写得出来。
matchsticks_ui_test_guard_selfcheck .build/MatchSticksDriverStaionUIStateTests --safety-only
# 每一趟都经 matchsticks_ui_test_run_host 启动：数据目录覆盖值经 export 继承，家目录换成替身，
# 信号打断时收尾知道该结束哪个子进程。
HOST_ENV=()
if [ "$MATCHSTICKS_UI_TEST_REAL_RESOURCES" = 1 ]; then
    HOST_ENV+=("DSCORE_RESOURCE_BUNDLE=$DSCORE_BUNDLE")
fi
if [ -n "$MATCHSTICKS_UI_TEST_LANGUAGE" ]; then
    HOST_ENV+=("MATCHSTICKS_DRIVER_STAION_TEST_LANGUAGE=$MATCHSTICKS_UI_TEST_LANGUAGE")
    case "$MATCHSTICKS_UI_TEST_LANGUAGE" in
        chinese) HOST_ARGS+=("-AppleLanguages" "(zh-Hans)") ;;
        english) HOST_ARGS+=("-AppleLanguages" "(en)") ;;
    esac
fi
matchsticks_ui_test_run_host env ${HOST_ENV[@]+"${HOST_ENV[@]}"} .build/MatchSticksDriverStaionUIStateTests \
    ${HOST_ARGS[@]+"${HOST_ARGS[@]}"}
if [ "$HOST_ARGS_PRESENT" -eq 0 ] || [ "$HOST_FILTER" = "--safety-shortcuts-only" ] || [ "$HOST_FILTER" = "--offscreen-only" ]; then
  MATCHSTICKS_DRIVER_STAION_AUTO_SIM=1 matchsticks_ui_test_run_host .build/MatchSticksDriverStaionUIStateTests --sim-stop-gate-only
  # 遥测双语专项（#322）：显式加载真实英文表，CAN 历史摘要在简体中文、English 下各验一遍。
  # RobotTelemetryTests 断言「指定了资源包就必须真的加载到英文表」，包坏了或路径错了这里直接失败。
  DSCORE_RESOURCE_BUNDLE="$DSCORE_BUNDLE" \
    matchsticks_ui_test_run_host .build/MatchSticksDriverStaionUIStateTests --robot-telemetry-only
  # AI 双语专项（#348 / #403）：加载真实英文资源表验证审计导出阻断提示与模式切换拒绝使能双语提示。
  DSCORE_RESOURCE_BUNDLE="$DSCORE_BUNDLE" \
    matchsticks_ui_test_run_host .build/MatchSticksDriverStaionUIStateTests --ai-l10n-only
fi
# 替身里的正式数据目录在这几趟里必须一个字节没变（#338）：有代码绕过覆盖值去写，这里报出来并失败。
matchsticks_ui_test_data_verify
matchsticks_exit_guard_finish
