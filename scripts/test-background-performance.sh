#!/bin/bash
# Hidden-window control cadence regression. Only a loopback simulator is used; never enable.
# Uses the shared fixed-port test lock from before the preflight until cleanup completes.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/port-lock.sh
source scripts/exit-guard.sh
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
RESULT_DIR="${MATCHSTICKS_DRIVER_STAION_PERF_RESULT_DIR:-$PWD/dist/background-performance-last}"
TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="$(cd "$TMP_BASE" && pwd -P)"
WORK="$(mktemp -d "$TMP_BASE/matchsticks-driver-staion-background-performance.XXXXXX")"
mkdir -p "$WORK/support" "$RESULT_DIR"
SUITE="org.ghfrc.driverstation.test.background-performance.$$.$(date +%Y%m%d%H%M%S).$RANDOM"
APP_PID=""
SIM_PID=""

fail() { echo "✗ $1" >&2; exit 1; }
cleanup() {
    if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then
        osascript -e "tell application \"System Events\" to set visible of (first process whose unix id is $APP_PID) to true" >/dev/null 2>&1 || true
        kill -TERM "$APP_PID" 2>/dev/null || true
    fi
    if [ -n "$SIM_PID" ]; then kill -TERM "$SIM_PID" 2>/dev/null || true; fi
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        local alive=0
        for pid in "$APP_PID" "$SIM_PID"; do
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then alive=1; fi
        done
        [ "$alive" = 0 ] && break
        sleep 0.2
    done
    for pid in "$APP_PID" "$SIM_PID"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
        if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || true; fi
    done
    for name in app.log sim-stats.jsonl sim.log status.json build.log; do
        if [ -f "$WORK/$name" ]; then cp "$WORK/$name" "$RESULT_DIR/$name"; fi
    done
    defaults delete "$SUITE" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$SUITE.plist"
    case "$WORK" in
        "$TMP_BASE"/matchsticks-driver-staion-background-performance.*) rm -rf -- "$WORK" ;;
    esac
    matchsticks_test_port_lock_release
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM
matchsticks_test_port_lock_acquire "test-background-performance.sh"

for name in MatchSticksDriverStaion MatchSticksDriverStaionSim MatchSticksDriverStation MatchSticksDriverStationSim MatchSticksDS MatchSticksDSSim GHDS GHDSSim; do
    if pgrep -x "$name" >/dev/null 2>&1; then fail "已有 $name 进程；本测试不抢占其他实例"; fi
done
if lsof -nP -iTCP:6767 -iTCP:6768 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { found=1 } END { exit found ? 0 : 1 }'; then
    fail "固定 TCP 端口 6767/6768 已占用"
fi
if lsof -nP -iUDP:1110 -iUDP:1150 2>/dev/null | awk 'NR > 1 { found=1 } END { exit found ? 0 : 1 }'; then
    fail "固定 UDP 端口 1110/1150 已占用"
fi
if system_profiler SPDisplaysDataType 2>/dev/null | grep -q "Built-in"; then
    echo "▶ 测试窗口落内建屏，全程静音"
else
    echo "▶ 合盖外接：测试窗口落主显示器，全程静音"
fi

echo "▶ 构建未使能的后台调度回归副本"
bash scripts/build-app.sh 0.0.0-backgroundtest >"$WORK/build.log" 2>&1
cp -R "dist/MatchSticks Driver Station.app" "$WORK/BackgroundPerformance.app"
defaults write "$SUITE" matchsticks.language -string chinese

"$WORK/BackgroundPerformance.app/Contents/MacOS/MatchSticksDriverStaionSim" \
    --quiet --radio-port 8080 --stats-file "$WORK/sim-stats.jsonl" >"$WORK/sim.log" 2>&1 &
SIM_PID=$!
sleep 1
kill -0 "$SIM_PID" 2>/dev/null || fail "模拟器未能启动"
MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$WORK/support" \
MATCHSTICKS_DRIVER_STAION_LOG_FILE="$WORK/app.log" \
MATCHSTICKS_DRIVER_STAION_AUTO_SIM=1 \
MATCHSTICKS_DRIVER_STAION_DISABLE_UPDATE=1 \
MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE="$SUITE" \
MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE=0 \
MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE=0 \
MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin \
MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
    "$WORK/BackgroundPerformance.app/Contents/MacOS/MatchSticksDriverStaion" >/dev/null 2>&1 &
APP_PID=$!

CONNECTED=0
for _ in $(seq 1 40); do
    kill -0 "$APP_PID" 2>/dev/null || fail "应用启动后退出"
    STATUS="$(curl -s --max-time 2 http://127.0.0.1:6768/api/status 2>/dev/null || true)"
    if printf '%s' "$STATUS" | grep -q '"commState":"connected'; then CONNECTED=1; break; fi
    sleep 0.5
done
[ "$CONNECTED" = 1 ] || fail "20 秒内未连接本机模拟器"
printf '%s' "$STATUS" | grep -q '"enabled":"false"' || fail "测试不是失能状态"
printf '%s' "$STATUS" | grep -q '"estopEngaged":"false"' || fail "测试存在急停锁存"
for _ in $(seq 1 30); do
    grep -q "测试窗口已放到" "$WORK/app.log" 2>/dev/null && break
    sleep 0.2
done
grep -q "测试窗口已放到" "$WORK/app.log" || fail "窗口未按验收钩子落屏"
sleep 6
kill -0 "$SIM_PID" 2>/dev/null || fail "模拟器在观测前退出"

# Hide only this test instance. The raw UDP counter remains independent of UI timing.
STALL_OFFSET=0
osascript -e "tell application \"System Events\" to set visible of (first process whose unix id is $APP_PID) to false"
HIDDEN="$(osascript -e "tell application \"System Events\" to get visible of (first process whose unix id is $APP_PID)")"
[ "$HIDDEN" = "false" ] || fail "窗口隐藏未生效，不能作为后台调度回归"
echo "▶ 隐藏窗口 185 秒；末 5 秒检查真实 UDP 节拍与主线程停顿"
sleep 180
STALL_OFFSET="$(wc -l <"$WORK/app.log" | tr -d ' ')"
sleep 5
STATUS="$(curl -s --max-time 2 http://127.0.0.1:6768/api/status 2>/dev/null || true)"
printf '%s' "$STATUS" | grep -q '"enabled":"false"' || fail "观测结束时不是失能状态"
printf '%s' "$STATUS" | grep -q '"estopEngaged":"false"' || fail "观测结束时存在急停锁存"
printf '%s' "$STATUS" >"$WORK/status.json"
STALL_OFFSET="$STALL_OFFSET" RESULT_DIR="$RESULT_DIR" WORK="$WORK" python3 - <<'PY'
import json
import os
from pathlib import Path

work = Path(os.environ["WORK"])
records = [json.loads(line) for line in (work / "sim-stats.jsonl").read_text().splitlines() if line.strip()]
if len(records) < 7:
    raise SystemExit(f"raw UDP samples insufficient: {len(records)}")
recent = records[-6:]
intervals = []
for previous, current in zip(recent, recent[1:]):
    elapsed = current["at"] - previous["at"]
    packets = current["packets"] - previous["packets"]
    if elapsed <= 0 or packets < 0:
        raise SystemExit(f"invalid raw UDP counter sequence: {previous} -> {current}")
    intervals.append({"seconds": elapsed, "packets": packets, "hz": packets / elapsed})
stalls = []
for line in (work / "app.log").read_text().splitlines()[int(os.environ["STALL_OFFSET"]):]:
    if "UI stall " in line:
        stalls.append(int(line.split("UI stall ", 1)[1].split("ms", 1)[0]))
watchdog_trips = sum("看门狗触发" in line or "Watchdog tripped" in line
                     for line in (work / "app.log").read_text().splitlines()[int(os.environ["STALL_OFFSET"]):])
summary = {
    "scenario": "packaged app, loopback simulator, disabled, hidden window",
    "rawUdpWindowSeconds": recent[-1]["at"] - recent[0]["at"],
    "rawUdpIntervals": intervals,
    "rawUdpMinHz": min(item["hz"] for item in intervals),
    "uiStallCountLast5Seconds": len(stalls),
    "uiStallMaxMsLast5Seconds": max(stalls, default=0),
    "watchdogTripsLast5Seconds": watchdog_trips,
}
(Path(os.environ["RESULT_DIR"]) / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps(summary, ensure_ascii=False, indent=2))
errors = []
if summary["rawUdpWindowSeconds"] < 4:
    errors.append("raw UDP observation window is too short")
if summary["rawUdpMinHz"] < 40:
    errors.append(f"raw UDP cadence {summary['rawUdpMinHz']:.1f}Hz < 40Hz")
if len(stalls) > 2:
    errors.append(f"{len(stalls)} UI stalls in the final 5 seconds")
if max(stalls, default=0) > 200:
    errors.append(f"UI stall reached {max(stalls)}ms")
if watchdog_trips:
    errors.append(f"watchdog tripped {watchdog_trips} times")
if errors:
    raise SystemExit("; ".join(errors))
PY

echo "✅ 隐藏窗口下真实 UDP ≥40Hz，末 5 秒无持续 UI 停顿，且没有使能或急停"
echo "  证据：$RESULT_DIR"
matchsticks_exit_guard_finish
