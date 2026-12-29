#!/bin/bash
# Hidden-window control cadence regression. Only a loopback simulator is used; never enable.
# Builds its .app before taking the shared fixed-port test lock so heavy compilation never overlaps
# measurement or extends lock hold; holds the lock from preflight recheck until processes are cleaned up.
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
RESOURCE_MONITOR_PID=""
LOAD_WORKERS="${MATCHSTICKS_DRIVER_STAION_PERF_LOAD_WORKERS:-0}"
LOGICAL_CPU_COUNT="$(sysctl -n hw.logicalcpu 2>/dev/null || echo 0)"
LOAD_PIDS=()

fail() { echo "✗ $1" >&2; exit 1; }
case "$LOAD_WORKERS" in
    ''|*[!0-9]*) fail "MATCHSTICKS_DRIVER_STAION_PERF_LOAD_WORKERS 必须是非负整数" ;;
esac
case "$LOGICAL_CPU_COUNT" in
    ''|*[!0-9]*) fail "无法读取逻辑 CPU 数" ;;
esac
if [ "$LOAD_WORKERS" -gt 0 ]; then
    YES_BIN="$(command -v yes)" || fail "受控 CPU 负载需要 yes"
else
    YES_BIN=""
fi

sample_resources() {
    local at load1 cpu_sum
    at="$(date +%s)"
    load1="$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')"
    cpu_sum="$(ps -A -o %cpu= 2>/dev/null | awk '{sum += $1} END {printf "%.2f", sum}')"
    printf '{"at":%s,"loadAverage1":%s,"processCpuPercentSum":%s}\n' \
        "$at" "${load1:-0}" "${cpu_sum:-0}" >>"$WORK/resources.jsonl"
}
resource_monitor() {
    while true; do
        sample_resources
        sleep 1
    done
}
stop_resource_monitor() {
    if [ -n "$RESOURCE_MONITOR_PID" ]; then
        kill -TERM "$RESOURCE_MONITOR_PID" 2>/dev/null || true
        wait "$RESOURCE_MONITOR_PID" 2>/dev/null || true
        RESOURCE_MONITOR_PID=""
    fi
}
stop_controlled_load() {
    local pid
    for pid in ${LOAD_PIDS[@]+"${LOAD_PIDS[@]}"}; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in ${LOAD_PIDS[@]+"${LOAD_PIDS[@]}"}; do wait "$pid" 2>/dev/null || true; done
    LOAD_PIDS=()
}
cleanup() {
    stop_resource_monitor
    stop_controlled_load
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
    for name in app.log sim-stats.jsonl sim.log status.json build.log resources.jsonl tx-trace.jsonl; do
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

perf_now_ms() {
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in ''|*[!0-9]*) ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))" ;; esac
    PERF_NOW_MS="$ms"
}
perf_emit_metric() { # $1=event $2=phase $3=duration_ms
    local event="$1" phase="$2" dur="$3"
    case "$dur" in ''|*[!0-9]*) dur=0 ;; esac
    printf 'MDS_METRICS {"schema":1,"event":"%s","script":"test-background-performance.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
        "$event" "$phase" "$dur" "$$" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '{"schema":1,"event":"%s","script":"test-background-performance.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
            "$event" "$phase" "$dur" "$$" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

preflight_ports_and_processes_free() {
    local name
    for name in MatchSticksDriverStaion MatchSticksDriverStaionSim MatchSticksDriverStation MatchSticksDriverStationSim MatchSticksDS MatchSticksDSSim GHDS GHDSSim; do
        if pgrep -x "$name" >/dev/null 2>&1; then fail "已有 $name 进程；本测试不抢占其他实例"; fi
    done
    if lsof -nP -iTCP:6767 -iTCP:6768 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { found=1 } END { exit found ? 0 : 1 }'; then
        fail "固定 TCP 端口 6767/6768 已占用"
    fi
    if lsof -nP -iTCP:1740 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { found=1 } END { exit found ? 0 : 1 }'; then
        fail "固定 TCP 端口 1740 已占用"
    fi
    if lsof -nP -iUDP:1110 -iUDP:1150 2>/dev/null | awk 'NR > 1 { found=1 } END { exit found ? 0 : 1 }'; then
        fail "固定 UDP 端口 1110/1150 已占用"
    fi
}

# 锁前先做一次只读预检快速失败；构建与拷贝在拿锁前完成，避免重编译干扰测量或拖长持锁。
preflight_ports_and_processes_free
perf_now_ms
PERF_PRELOCK_START_MS="$PERF_NOW_MS"
echo "▶ 构建未使能的后台调度回归副本（锁前构建，仅 .app）"
bash scripts/build-app.sh 0.0.0-backgroundtest --app-only >"$WORK/build.log" 2>&1
cp -R "dist/MatchSticks Driver Station.app" "$WORK/BackgroundPerformance.app"
defaults write "$SUITE" matchsticks.language -string chinese
perf_now_ms
perf_emit_metric "script_phase" "pre_lock_build_and_copy_app" "$((PERF_NOW_MS - PERF_PRELOCK_START_MS))" || true

matchsticks_test_port_lock_acquire "test-background-performance.sh"
# 临近启动复查实际进程与固定端口占用（覆盖排队期间的变化），本测试绝不抢占。
preflight_ports_and_processes_free
if system_profiler SPDisplaysDataType 2>/dev/null | grep -q "Built-in"; then
    echo "▶ 测试窗口落内建屏，全程静音"
else
    echo "▶ 合盖外接：测试窗口落主显示器，全程静音"
fi

"$WORK/BackgroundPerformance.app/Contents/MacOS/MatchSticksDriverStaionSim" \
    --quiet --radio-port 8080 --stats-file "$WORK/sim-stats.jsonl" --packet-trace >"$WORK/sim.log" 2>&1 &
SIM_PID=$!
sleep 1
kill -0 "$SIM_PID" 2>/dev/null || fail "模拟器未能启动"
MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$WORK/support" \
MATCHSTICKS_DRIVER_STAION_LOG_FILE="$WORK/app.log" \
MATCHSTICKS_DRIVER_STAION_PACKET_TRACE_FILE="$WORK/tx-trace.jsonl" \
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
PACKET_OFFSET=0
STALL_OFFSET=0
osascript -e "tell application \"System Events\" to set visible of (first process whose unix id is $APP_PID) to false"
HIDDEN="$(osascript -e "tell application \"System Events\" to get visible of (first process whose unix id is $APP_PID)")"
[ "$HIDDEN" = "false" ] || fail "窗口隐藏未生效，不能作为后台调度回归"
PACKET_OFFSET="$(wc -l <"$WORK/sim-stats.jsonl" | tr -d ' ')"
STALL_OFFSET="$(wc -l <"$WORK/app.log" | tr -d ' ')"
TX_TRACE_OFFSET="$( [ -f "$WORK/tx-trace.jsonl" ] && wc -l <"$WORK/tx-trace.jsonl" | tr -d ' ' || echo 0 )"
sample_resources
resource_monitor &
RESOURCE_MONITOR_PID=$!
if [ "$LOAD_WORKERS" -gt 0 ]; then
    echo "▶ 施加受控 CPU 负载：$LOAD_WORKERS workers（仅本任务 PID）"
    for ((i = 0; i < LOAD_WORKERS; i++)); do
        "$YES_BIN" >/dev/null &
        LOAD_PIDS+=("$!")
    done
fi
echo "▶ 隐藏窗口 185 秒；检查整段真实 UDP 节拍、主线程停顿与看门狗"
perf_now_ms
PERF_OBS_START_MS="$PERF_NOW_MS"
sleep 180
FINAL_STALL_OFFSET="$(wc -l <"$WORK/app.log" | tr -d ' ')"
sleep 5
perf_now_ms
perf_emit_metric "perf_observation_window" "hidden_window_observation" "$((PERF_NOW_MS - PERF_OBS_START_MS))" || true
stop_resource_monitor
stop_controlled_load
STATUS="$(curl -s --max-time 2 http://127.0.0.1:6768/api/status 2>/dev/null || true)"
printf '%s' "$STATUS" >"$WORK/status.json"
set +e
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-stats.jsonl" \
    --log-file "$WORK/app.log" \
    --stats-start-line "$PACKET_OFFSET" \
    --log-start-line "$STALL_OFFSET" \
    --final-log-start-line "$FINAL_STALL_OFFSET" \
    --require-packet-trace \
    --tx-trace-file "$WORK/tx-trace.jsonl" \
    --tx-trace-start-line "$TX_TRACE_OFFSET" \
    --resource-file "$WORK/resources.jsonl" \
    --logical-cpu-count "$LOGICAL_CPU_COUNT" \
    --controlled-load-workers "$LOAD_WORKERS" \
    --output "$RESULT_DIR/summary.json"
REPORT_STATUS=$?
set -e
printf '%s' "$STATUS" | grep -q '"enabled":"false"' || fail "观测结束时未确认失能状态"
printf '%s' "$STATUS" | grep -q '"estopEngaged":"false"' || fail "观测结束时未确认无急停锁存"
if [ "$REPORT_STATUS" -ne 0 ]; then exit "$REPORT_STATUS"; fi

echo "✅ 隐藏窗口整段真实 UDP ≥40Hz，无持续 UI 停顿或看门狗，且没有使能或急停"
echo "  证据：$RESULT_DIR"
matchsticks_exit_guard_finish
