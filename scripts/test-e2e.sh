#!/bin/bash
# MatchSticks Driver Station 打包版 E2E（无硬件；本地运行，依赖本机 GUI/端口环境）
#
# 判活与台前防污染断言（2026-09-16 教训：不能只看 TCP 建链）：
#   ① 打包版进程存活整个观测窗；
#   ② 控制环吞吐汇总行持续出现且频率 ≥ 下限（控制包真在按节拍发）；
#   ③ WebUI /api/status 报 commState=connected（127.0.0.1:6768）；
#   ④ 模拟 radio:8080 触发应用层「Radio 状态：已响应」事件；
#   ⑤ 本次新建的 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 支持目录出现新会话日志
#      （按本次启动时间校验 mtime，迁移来的旧日志不能冒充通过证据）；
#   ⑥ 正式域 org.ghfrc.driverstation 全量 UserDefaults 键级前后一致（不只看 4 个键）：只有 AppKit 为
#      SwiftUI Window 场景自动持久化的 NSWindow Frame main/mini 允许变化并单独报告，其余任何键变化都失败；
#   ⑦ 使能诊断记录（ADR-0011）：E2E 探针让应用连上本机模拟器后自动使能 3 秒再失能，新支持目录的
#      Sessions/ 下出现一份 .mssession，以 operatorDisable 收尾、使能约 3 秒、无发送失败、无断链；
#   ⑧ 诊断数据共享（ADR-0011）：AUTO_SIM 会话不读持久化设置，共享开关用测试钩子打开
#      （MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING=1，仅当上传地址来自显式环境变量时生效），
#      上传地址指向本机回环上的替身接收端（scripts/diagnostics-receiver-mock.py，:8796）。失能收尾后那一份
#      记录被自动上传：替身按正式接收端的约定校验（4 字节清单长度 + 清单 JSON + gzip），
#      恰好收到 1 份且 id 与本地记录一致，Outbox 清空。
# 全部产物来自 build-app.sh 打出的 .app（含包内 MatchSticksDriverStaionSim）。
#
# 隔离与清理：每次运行 mktemp 独立 WORK；前置发现已有的 MatchSticksDriverStaion /
# MatchSticksDriverStation / MatchSticksDS / GHDS / 模拟器进程直接退出报告（旧进程名仅用于冲突
# 检测），绝不 pkill -x 或按宽匹配抢占；结束只清理由本脚本记录的 PID 或唯一 WORK 路径下的进程。
# 测试设置只写 org.ghfrc.driverstation.test.* suite。
#
# 失败诊断（#450）：只有完整跑到末尾才置 E2E_SUCCEEDED=1；任何失败、信号中断或未跑完末尾的退出，
# cleanup 在删掉临时 WORK 之前先把 e2e.log、全部 .mssession、替身接收端记录转存到 $TMPDIR 下独立的
# matchsticks-e2e-failure.* 目录（0700），并把触发 autoDisabled / 看门狗的关键行与 end 行打印到 stderr。
# 预检阶段（WORK 尚未创建，如端口被别的会话占用）不产生保留目录。进程、测试设置 suite、端口锁在成败两路都照常清理；
# 成功路径零残留，也不会产生失败诊断目录。
#
# 屏幕与声音（AGENTS.md「工作流」）：被测 App 以 MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin 启动，
# 主窗 / Mini 落 Mac 内建屏；合盖、探测不到内建屏时按 2026-11-30 规则落外接主屏。
# 启动前用 system_profiler 判定是哪种情况并打印，启动后断言日志出现「测试窗口已放到…」。
# 同时 MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1：声音照常播放、音量为 0，不打扰用户。
#
# 用法：bash scripts/test-e2e.sh
# 可调：MATCHSTICKS_DRIVER_STAION_E2E_HZ_FLOOR（默认 40——本机控制环 50Hz；慢机器场景用 8）
#      MATCHSTICKS_DS_TEST_PORT_WAIT（共享测试锁冲突时的等待秒数，默认 0；打包与 .app 副本准备移到拿锁前，
#      锁覆盖临近启动的进程/端口复查、快照、全部 leg 与进程清理，清理完本任务进程后释放锁）
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/port-lock.sh
source scripts/exit-guard.sh
source scripts/e2e-failure-diagnostics.sh
# 本机完整 Xcode：未设时按 test-update.sh / build-app.sh 同一顺序探测（有 Xcode-beta 用 beta，否则 /Applications/Xcode.app），
# 都没有就明确失败。之前写死 Xcode-beta 路径，本机无该目录时 xcrun 直接报错退出。
if [ -z "${DEVELOPER_DIR:-}" ]; then
  if [ -d /Applications/Xcode-beta.app ]; then
    DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
  elif [ -d /Applications/Xcode.app ]; then
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    echo "✗ 未找到 /Applications/Xcode.app 或 Xcode-beta.app，请显式设置 DEVELOPER_DIR" >&2
    exit 1
  fi
fi
export DEVELOPER_DIR
HZ_FLOOR="${MATCHSTICKS_DRIVER_STAION_E2E_HZ_FLOOR:-${MATCHSTICKS_DRIVER_STATION_E2E_HZ_FLOOR:-${MATCHSTICKS_DS_E2E_HZ_FLOOR:-${GHDS_E2E_HZ_FLOOR:-40}}}}"

# 测试隔离：每次运行生成唯一、合法的反 DNS suite 名，导出给被测进程。
# 新前缀 MATCHSTICKS_DRIVER_STAION_*；旧 MATCHSTICKS_DRIVER_STATION_SETTINGS_SUITE /
# MATCHSTICKS_DS_SETTINGS_SUITE / GHDS_SETTINGS_SUITE 作为兼容 alias 四级同名一并导出，
# 保证任何仍读旧名的被测路径也落在隔离 suite 上。退出时只删本脚本创建的 suite
# （含 cfprefsd 留下的空 plist），不碰正式域。
MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE="org.ghfrc.driverstation.test.e2e.$$.$(date +%Y%m%d%H%M%S).$RANDOM"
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

# 解析 TMPDIR 的物理路径（macOS 的 /var → /private/var），保证 pgrep -f 与
# LaunchServices 重启后的进程路径一致，WORK 前缀清理也不会因符号链接失效。
TMP_BASE="${TMPDIR:-/tmp}"
if ! TMP_BASE="$(cd "$TMP_BASE" 2>/dev/null && pwd -P)"; then
    TMP_BASE=/tmp
    TMP_BASE="$(cd "$TMP_BASE" && pwd -P)"
fi
WORK=""
SUPPORT_ROOT=""
APP_PID=""
SIM_PID=""
E2E_SUCCEEDED=0
E2E_STAGE="预检"

# 只按唯一 WORK 路径清理本测试启动的 app/sim，不碰其他会话。
work_app_pids() {
    [ -n "${WORK:-}" ] || return 0
    {
        pgrep -f "$WORK/.*/Contents/MacOS/MatchSticksDriverStaion" 2>/dev/null || true
        pgrep -f "$WORK/.*/Contents/MacOS/MatchSticksDriverStaionSim" 2>/dev/null || true
    } | sort -u
}
stop_work_processes() {
    local pids
    pids="$(work_app_pids)"
    [ -n "$pids" ] || return 0
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        pids="$(work_app_pids)"
        [ -z "$pids" ] && break
        sleep 0.2
    done
    pids="$(work_app_pids)"
    if [ -n "$pids" ]; then
        # shellcheck disable=SC2086
        kill -9 $pids 2>/dev/null || true
    fi
}
stop_receiver_mock() {
    [ -n "${MOCK_PID:-}" ] || return 0
    kill -TERM "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
    MOCK_PID=""
}
cleanup() {
    # exit-guard 在 set -e 下 eval 本函数且进入前跑过其它命令，$? 与 set -e 都不可靠：
    # 这里显式关掉 set -e，成败都先把进程/设置域/锁清干净，转存失败也绝不打断删 WORK 与释放端口锁。
    set +e
    stop_work_processes
    stop_receiver_mock
    cleanup_settings_suite
    if [ "${E2E_SUCCEEDED:-0}" != "1" ]; then
        preserve_e2e_failure_diagnostics "${WORK:-}" "${SUPPORT_ROOT:-}" "${E2E_STAGE:-未标注阶段}" || true
    fi
    if [ -n "${WORK:-}" ]; then
        case "$WORK" in
            "$TMP_BASE"/matchsticks-driver-staion-packaged-e2e.*) rm -rf -- "$WORK" ;;
        esac
    fi
    matchsticks_test_port_lock_release || true
    return 0
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM

fail() { echo "✗ $1（阶段：${E2E_STAGE}）" >&2; exit 1; }

# 前置：不抢占真实使用或其他会话。发现即报告退出，不自动强杀。
# 旧进程名（MatchSticksDriverStation / MatchSticksDS / GHDS 及其模拟器）仅在此用于冲突检测。
require_no_existing_processes() {
    local name pids report=""
    for name in MatchSticksDriverStaion MatchSticksDriverStaionSim MatchSticksDriverStation MatchSticksDriverStationSim MatchSticksDS MatchSticksDSSim GHDS GHDSSim; do
        pids="$(pgrep -x "$name" 2>/dev/null || true)"
        if [ -n "$pids" ]; then
            report="${report}${report:+; }$name PID $(printf '%s' "$pids" | tr '\n' ' ')"
        fi
    done
    if [ -n "$report" ]; then
        fail "检测到已在运行的 MatchSticksDriverStaion/MatchSticksDriverStation/MatchSticksDS/GHDS/模拟器进程：${report}。本测试不会强杀，请先退出后再跑。"
    fi
}
# 屏幕规则（AGENTS.md「工作流」）：会弹窗的测试默认只在本机内建屏上做；MacBook 合盖、
# 探测不到内建屏时，允许在外接主屏（用户工作屏）上测试（2026-11-30 用户指令）。
report_test_display() {
    if system_profiler SPDisplaysDataType 2>/dev/null | grep -q "Built-in"; then
        echo "  测试窗口落内建屏"
    else
        echo "  未探测到内建屏（合盖外接）：测试窗口落外接主屏"
    fi
}

# 按端口再查一遍占用：占用固定端口的不一定叫上面那几个名字（2026-11-29 实测，本机的
# /Applications/FirstDriverStation.app 同样监听 6767/6768）。开跑前点名占用者并退出，
# 好过等到状态轮询超时才报一句看不懂的失败。本测试同样不会强杀。
# 除 WebUI/NT4 6767/6768 与控制/应答 1110/1150 外，模拟器监听的 TCP 1740 一并纳入互斥预检。
require_fixed_ports_free() {
    local holders=""
    # lsof 没有匹配时退出码是 1：严格模式下要兜住，否则「没人占用」反而会让脚本静默退出
    holders="$(lsof -nP -iTCP:6767 -iTCP:6768 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { print $1 "(" $2 ")" }' | sort -u | tr '\n' ' ' || true)"
    holders="${holders}$(lsof -nP -iTCP:1740 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { print $1 "(" $2 ")" }' | sort -u | tr '\n' ' ' || true)"
    holders="${holders}$(lsof -nP -iUDP:1110 -iUDP:1150 2>/dev/null | awk 'NR > 1 { print $1 "(" $2 ")" }' | sort -u | tr '\n' ' ' || true)"
    [ -z "$(printf '%s' "$holders" | tr -d '[:space:]')" ] \
        || fail "固定端口 6767/6768/1740（TCP）或 1110/1150（UDP）已被占用：${holders}——请先退出该应用再跑。"
}

e2e_now_ms() {
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in ''|*[!0-9]*) ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))" ;; esac
    E2E_NOW_MS="$ms"
}
e2e_emit_metric() { # $1=phase $2=duration_ms
    local phase="$1" dur="$2"
    case "$dur" in ''|*[!0-9]*) dur=0 ;; esac
    printf 'MDS_METRICS {"schema":1,"event":"script_phase","script":"test-e2e.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
        "$phase" "$dur" "$$" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '{"schema":1,"event":"script_phase","script":"test-e2e.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
            "$phase" "$dur" "$$" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

# 拿锁前先做一次只读预检（快速失败、不占锁做构建）；构建在锁前完成，锁内临近启动还会再复查。
require_no_existing_processes
require_fixed_ports_free

WORK="$(mktemp -d "$TMP_BASE/matchsticks-driver-staion-packaged-e2e.XXXXXX")"
SUPPORT_ROOT="$WORK/support"
mkdir -p "$SUPPORT_ROOT"

# 日志断言使用中文键：固定测试 suite 的语言，避免宿主系统语言把断言变成假失败。
# 新旧设置前缀都写（新版 matchsticks.*，兼容读取的旧 ghds.*），只落在隔离 suite。
defaults write "$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE" matchsticks.language -string chinese
defaults write "$MATCHSTICKS_DRIVER_STAION_SETTINGS_SUITE" ghds.language -string chinese

# 保留默认真实 DMG 打包作为真实 hdiutil 回归（默认 build-app.sh 行为不变），但移到拿锁之前执行。
E2E_STAGE="打包与正式域快照"
e2e_now_ms
E2E_PRELOCK_START_MS="$E2E_NOW_MS"
echo "▶ 打包（universal release + ad-hoc 签名 + dmg，锁前构建）"
bash scripts/build-app.sh "${MATCHSTICKS_DRIVER_STAION_E2E_VERSION:-${MATCHSTICKS_DRIVER_STATION_E2E_VERSION:-${MATCHSTICKS_DS_E2E_VERSION:-${GHDS_E2E_VERSION:-0.0.0-e2etest}}}}" >/dev/null
cp -R "dist/MatchSticks Driver Station.app" "$WORK/MatchSticksDriverStaion-E2E.app"

# 在任何被测进程写入设置前确定正式域：从 Info.plist 读取并要求等于预期生产 bundle ID。
EXPECTED_PROD_DOMAIN=org.ghfrc.driverstation
PROD_DOMAIN="$(plutil -extract CFBundleIdentifier raw "$WORK/MatchSticksDriverStaion-E2E.app/Contents/Info.plist" 2>/dev/null || true)"
[ -n "$PROD_DOMAIN" ] || fail "无法从打包 app 读取 CFBundleIdentifier"
[ "$PROD_DOMAIN" = "$EXPECTED_PROD_DOMAIN" ] || fail "打包 app 的 CFBundleIdentifier=${PROD_DOMAIN}，预期 ${EXPECTED_PROD_DOMAIN}（正式域断言会失真）"

snapshot_production_domain() {
    defaults export "$PROD_DOMAIN" "$1" 2>/dev/null \
        || fail "无法完整导出正式域 ${PROD_DOMAIN}（全量快照不可用）"
}
e2e_now_ms
e2e_emit_metric "pre_lock_build_and_copy_app" "$((E2E_NOW_MS - E2E_PRELOCK_START_MS))" || true

matchsticks_test_port_lock_acquire "test-e2e.sh"
# 临近启动复查实际进程与端口占用（覆盖整个排队等待期间的变化），不抢占他人进程或端口。
require_no_existing_processes
report_test_display
require_fixed_ports_free

# 启动前支持根必须为空：之后出现的任何文件都属于本次运行；旧迁移日志若被复制进来，
# 会因 mtime 早于本次启动而失败，不能假绿。
[ -z "$(find "$SUPPORT_ROOT" -type f -print -quit 2>/dev/null)" ] \
    || fail "新支持根 $SUPPORT_ROOT 启动前已有文件（隔离失效）"

echo "▶ 记录正式域全量设置快照（${PROD_DOMAIN}，不输出实际值）"
snapshot_production_domain "$WORK/production-before.plist"

# 诊断上传的替身接收端（⑧）：只监听回环，收到第一份合法上传后自行退出
RECEIVER_PORT=8796
lsof -nP -iTCP:"$RECEIVER_PORT" -sTCP:LISTEN 2>/dev/null | awk 'NR > 1' | grep -q . \
    && fail "回环端口 $RECEIVER_PORT 已被占用，替身接收端起不来（本测试不会强杀）"
python3 scripts/diagnostics-receiver-mock.py --port "$RECEIVER_PORT" --out "$WORK/received" \
    >"$WORK/receiver.log" 2>&1 &
MOCK_PID=$!
i=0
while [ "$i" -lt 20 ] && ! grep -q "listening on" "$WORK/receiver.log" 2>/dev/null; do
    kill -0 "$MOCK_PID" 2>/dev/null || { cat "$WORK/receiver.log"; fail "替身接收端启动后立即退出"; }
    sleep 0.25
    i=$((i + 1))
done
grep -q "listening on" "$WORK/receiver.log" 2>/dev/null || { cat "$WORK/receiver.log"; fail "替身接收端 5s 内未开始监听"; }

E2E_STAGE="启动被测应用并等待窗口落屏"
echo "▶ 启动包内 MatchSticksDriverStaionSim + 打包版 app（AUTO_SIM 连 127.0.0.1，radio 端口 8080）"
"$WORK/MatchSticksDriverStaion-E2E.app/Contents/MacOS/MatchSticksDriverStaionSim" --quiet --radio-port 8080 >/dev/null 2>&1 &
SIM_PID=$!
sleep 1

# 支持目录隔离：MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 覆盖 Application Support 根，
# 应用实际写入 $SUPPORT_ROOT/MatchSticksDriverStaion/…，不读写真实用户日志。
# 应用侧对该键只认最新前缀（DSEnvironment.currentString），不读 MATCHSTICKS_DRIVER_STATION_ /
# MATCHSTICKS_DS_ / GHDS_ 的任何 alias，因此只导出这一个键，隔离是否生效以它为唯一依据。
# 其余测试钩子四级同名导出：MATCHSTICKS_DRIVER_STAION_* 为新前缀，MATCHSTICKS_DRIVER_STATION_* /
# MATCHSTICKS_DS_* / GHDS_* 保留给仍读旧名的兼容读取路径；四套取值一致，测试语义以新前缀为准。
RUN_START_EPOCH="$(date +%s)"
E2E_QUIT_PROBE_DELAY=40
MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT="$SUPPORT_ROOT" \
MATCHSTICKS_DRIVER_STAION_LOG_FILE="$WORK/e2e.log" MATCHSTICKS_DRIVER_STATION_LOG_FILE="$WORK/e2e.log" MATCHSTICKS_DS_LOG_FILE="$WORK/e2e.log" GHDS_LOG_FILE="$WORK/e2e.log" \
MATCHSTICKS_DRIVER_STAION_AUTO_SIM=1 MATCHSTICKS_DRIVER_STATION_AUTO_SIM=1 MATCHSTICKS_DS_AUTO_SIM=1 GHDS_AUTO_SIM=1 \
MATCHSTICKS_DRIVER_STAION_DISABLE_UPDATE=1 MATCHSTICKS_DRIVER_STATION_DISABLE_UPDATE=1 MATCHSTICKS_DS_DISABLE_UPDATE=1 GHDS_DISABLE_UPDATE=1 \
MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin \
MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE=3 \
MATCHSTICKS_DRIVER_STAION_E2E_QUIT_PROBE="$E2E_QUIT_PROBE_DELAY" \
MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT="http://127.0.0.1:${RECEIVER_PORT}/v1/sessions" \
MATCHSTICKS_DRIVER_STAION_E2E_DIAGNOSTICS_SHARING=1 \
  "$WORK/MatchSticksDriverStaion-E2E.app/Contents/MacOS/MatchSticksDriverStaion" >/dev/null 2>&1 &
APP_PID=$!

# 尽早确认支持目录隔离生效：若 MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 被忽略，
# 应用已经开始写真实用户日志；这里在进入长观测窗前就失败，避免继续污染。
wait_for_support_log() {
    local i=0 first
    while [ "$i" -lt 30 ]; do
        first="$(find "$SUPPORT_ROOT/MatchSticksDriverStaion/Logs" -type f -name '*.dslog' -print -quit 2>/dev/null || true)"
        [ -n "$first" ] && return 0
        kill -0 "$APP_PID" 2>/dev/null || fail "打包版进程启动后立即退出"
        sleep 1
        i=$((i + 1))
    done
    fail "30s 内新支持目录未产生 .dslog（MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 未生效？）"
}
wait_for_support_log

# 窗口必须真的被钩子放好了：应用放置成功会写「测试窗口已放到内建屏…」，
# 合盖回退会写「测试窗口已放到主显示器（合盖外接…）…」，两者都算数。
wait_placed_on_test_display() {
    local i=0
    while [ "$i" -lt 30 ]; do
        if grep -q "测试窗口已放到" "$WORK/e2e.log" 2>/dev/null; then
            echo "  ✓ $(grep -m1 "测试窗口已放到" "$WORK/e2e.log")"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    fail "30s 内日志未见「测试窗口已放到…」（MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN 钩子未生效？）"
}
wait_placed_on_test_display

stop_packaged_app() {
    [ -n "${APP_PID:-}" ] || return 0
    kill -TERM "$APP_PID" 2>/dev/null || true
    local i=0
    while [ "$i" -lt 20 ] && kill -0 "$APP_PID" 2>/dev/null; do
        sleep 0.25
        i=$((i + 1))
    done
    kill -9 "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
    sleep 1  # 等 cfprefsd 结算 app 已完成的偏好写入
}
stop_simulator() {
    [ -n "${SIM_PID:-}" ] || return 0
    kill -TERM "$SIM_PID" 2>/dev/null || true
    local i=0
    while [ "$i" -lt 20 ] && kill -0 "$SIM_PID" 2>/dev/null; do
        sleep 0.25
        i=$((i + 1))
    done
    kill -9 "$SIM_PID" 2>/dev/null || true
    wait "$SIM_PID" 2>/dev/null || true
    SIM_PID=""
}

E2E_STAGE="WebUI 建链"
echo "▶ 等待建链（WebUI /api/status，≤30s）"
CONNECTED=0
for i in $(seq 1 15); do
    STATUS="$(curl -s --max-time 2 http://127.0.0.1:6768/api/status 2>/dev/null || true)"
    if printf '%s' "$STATUS" | grep -q '"commState":"connected'; then CONNECTED=1; break; fi
    sleep 2
done
[ "$CONNECTED" = "1" ] || { cat "$WORK/e2e.log" 2>/dev/null | grep -v "UI stall" | tail -10; fail "30s 内未通过 /api/status 观测到 connected"; }
echo "  ✓ /api_status connected"

E2E_STAGE="25s 吞吐观测窗"
echo "▶ 观测窗 25s（进程存活 + 吞吐汇总行 ≥ ${HZ_FLOOR}Hz）"
DEADLINE=$((SECONDS + 25))
while [ $SECONDS -lt $DEADLINE ]; do
    kill -0 "$APP_PID" 2>/dev/null || fail "打包版进程中途退出（判活失败）"
    kill -0 "$SIM_PID" 2>/dev/null || fail "模拟器进程中途退出"
    sleep 5
done
kill -0 "$APP_PID" 2>/dev/null || fail "观测窗结束时进程已退出"
echo "  ✓ 进程全程存活"

E2E_STAGE="Radio 与吞吐下限断言"
echo "▶ Radio 可达性断言（MatchSticksDriverStaionSim --radio-port 8080）"
# 不杀模拟器制造离线：只读日志，离线场景由单元测试覆盖
grep -Eq "Radio 状态：已响应|Radio status: responding" "$WORK/e2e.log" 2>/dev/null || {
    grep "Radio" "$WORK/e2e.log" 2>/dev/null | tail -5
    fail "e2e.log 未见「Radio 状态：已响应」（radio 端口 8080 未生效？）"
}
echo "  ✓ Radio 状态：已响应"

LINES="$(grep -E "控制环吞吐：|Control loop throughput:" "$WORK/e2e.log" 2>/dev/null || true)"
[ -n "$LINES" ] || { grep -v "UI stall" "$WORK/e2e.log" 2>/dev/null | tail -8; fail "未见吞吐汇总行（控制包未按节拍发？）"; }
COUNT="$(printf '%s\n' "$LINES" | wc -l | tr -d ' ')"
MIN_HZ="$(printf '%s\n' "$LINES" | sed -E -n 's/.*(吞吐：|throughput: )([0-9.]+) Hz.*/\2/p' | sort -g | sed -n '1p')"
echo "  ✓ 吞吐汇总行 ${COUNT} 条，最低 ${MIN_HZ} Hz"
awk -v hz="$MIN_HZ" -v floor="$HZ_FLOOR" 'BEGIN { exit (hz+0 >= floor+0) ? 0 : 1 }' \
    || fail "吞吐 ${MIN_HZ}Hz 低于下限 ${HZ_FLOOR}Hz"

E2E_STAGE="日志落盘检查"
echo "▶ 日志落盘检查（/api/logs + 本次新支持目录）"
LOGS="$(curl -s --max-time 3 http://127.0.0.1:6768/api/logs 2>/dev/null || true)"
printf '%s' "$LOGS" | grep -q '"name"' || fail "打包版未产生日志文件（/api/logs 为空）"

SESSION_LOG_DIR="$SUPPORT_ROOT/MatchSticksDriverStaion/Logs"
FIRST_SUPPORT_LOG="$(find "$SESSION_LOG_DIR" -type f \( -name '*.dslog' -o -name '*.wpilog' \) -print -quit 2>/dev/null || true)"
[ -n "$FIRST_SUPPORT_LOG" ] \
    || fail "本次新支持目录未产生 .dslog/.wpilog（${SESSION_LOG_DIR}；MATCHSTICKS_DRIVER_STAION_APPLICATION_SUPPORT 未生效？）"
HAS_DSLOG=0
HAS_WPILOG=0
MATCHED_API_NAME=0
while IFS= read -r logfile; do
    [ -n "$logfile" ] || continue
    mtime="$(stat -f %m "$logfile" 2>/dev/null || echo 0)"
    [ "$mtime" -ge "$RUN_START_EPOCH" ] \
        || fail "新支持目录出现早于本次启动的旧日志：$(basename "$logfile")（迁移日志不能作为通过证据）"
    case "$logfile" in
        *.dslog) HAS_DSLOG=1 ;;
        *.wpilog) HAS_WPILOG=1 ;;
    esac
    if printf '%s' "$LOGS" | grep -Fq "$(basename "$logfile")"; then MATCHED_API_NAME=1; fi
done <<EOF_LOGS
$(find "$SESSION_LOG_DIR" -type f \( -name '*.dslog' -o -name '*.wpilog' \) 2>/dev/null | sort)
EOF_LOGS
[ "$HAS_DSLOG" = "1" ] || fail "本次新支持目录未见 .dslog 会话日志"
[ "$HAS_WPILOG" = "1" ] || fail "本次新支持目录未见 .wpilog 会话日志"
[ "$MATCHED_API_NAME" = "1" ] || fail "/api/logs 未列出本次新支持目录中的日志（日志目录未隔离？）"
echo "  ✓ 本次新支持目录已落盘 .dslog + .wpilog，且 /api/logs 列出同一批文件"

E2E_STAGE="使能诊断记录检查"
echo "▶ 使能诊断记录检查（E2E 探针：连上本机模拟器后自动使能 3 秒再失能；ADR-0011）"
# 探针有三重闸门（AUTO_SIM 会话 + 已连接 + 对端是回环地址），只在本机模拟器上触发。
grep -Eq "E2E 使能探针|E2E enable probe" "$WORK/e2e.log" 2>/dev/null \
    || { grep -v "UI stall" "$WORK/e2e.log" 2>/dev/null | tail -8; fail "e2e.log 未见探针启动行（MATCHSTICKS_DRIVER_STAION_E2E_ENABLE_PROBE 未生效？）"; }
DIAG_DIR="$SUPPORT_ROOT/MatchSticksDriverStaion/Sessions"
# 按文件名时间戳排序取最早一份（探针第一局），避免目录枚举顺序不确定（#450）。
DIAG_FILE="$(find "$DIAG_DIR" -type f -name '*.mssession' -print 2>/dev/null | LC_ALL=C sort | sed -n '1p')" || true
[ -n "$DIAG_FILE" ] \
    || { grep -v "UI stall" "$WORK/e2e.log" 2>/dev/null | tail -8; fail "新支持目录未产生 .mssession 使能诊断记录（${DIAG_DIR}）"; }
# 失能后还有 3 秒尾段才收尾：最多等 12s 出现 end 行
i=0
while [ "$i" -lt 12 ] && ! grep -q '"type":"end"' "$DIAG_FILE" 2>/dev/null; do
    sleep 1
    i=$((i + 1))
done
DIAG_CHECK="$(python3 scripts/check-session-log.py "$DIAG_FILE" 2>&1)" \
    || { echo "  ✗ $(basename "$DIAG_FILE")：$DIAG_CHECK"; fail "使能诊断记录内容不符合预期"; }
echo "  ✓ $(basename "$DIAG_FILE")：$DIAG_CHECK"
# 记录必须诞生于本次运行，且应用日志里有收尾回报
mtime="$(stat -f %m "$DIAG_FILE" 2>/dev/null || echo 0)"
[ "$mtime" -ge "$RUN_START_EPOCH" ] || fail "使能诊断记录早于本次启动：$(basename "$DIAG_FILE")"
grep -Eq "诊断记录已保存|Diagnostic log saved" "$WORK/e2e.log" 2>/dev/null \
    || fail "e2e.log 未见「诊断记录已保存」（记录器没有正常收尾）"

E2E_STAGE="诊断数据共享上传检查"
echo "▶ 诊断数据共享上传检查（本机回环替身接收端 :${RECEIVER_PORT}；ADR-0011）"
# 记录收尾后入队、压缩、上传；替身收到第一份合法上传后自行退出。最多等 20s。
i=0
while [ "$i" -lt 20 ] && [ ! -s "$WORK/received/summary.json" ]; do
    sleep 1
    i=$((i + 1))
done
[ -s "$WORK/received/summary.json" ] \
    || { grep -E "诊断记录|Diagnostic log" "$WORK/e2e.log" 2>/dev/null | tail -6; fail "20s 内替身接收端没有收到上传"; }
python3 - "$WORK/received/summary.json" "$DIAG_FILE" <<'PY' || fail "上传内容不符合预期"
import json
import sys

summary = json.load(open(sys.argv[1], encoding="utf-8"))
with open(sys.argv[2], encoding="utf-8") as handle:
    begin = json.loads(handle.readline())
assert summary["rejected"] == 0, f"有被替身拒绝的上传：{summary['errors']}"
assert summary["accepted"] == 1, f"应恰好收到 1 份，实际 {summary['accepted']}"
last = summary["last"]
assert last["id"] == begin["id"], "上传的会话 id 与本地记录不一致"
assert last["reason"] == "operatorDisable", f"结束原因应为 operatorDisable：{last['reason']}"
print(f"收到 1 份合法上传：id {last['id']}，{last['lines']} 行，清单与 gzip 校验通过")
PY
# 发完之后 Outbox 不留请求体；应用日志有已上传的回报
OUTBOX_DIR="$SUPPORT_ROOT/MatchSticksDriverStaion/Outbox"
[ -z "$(find "$OUTBOX_DIR" -type f -name '*.msdiag' -print -quit 2>/dev/null)" ] \
    || fail "上传成功后 Outbox 仍有请求体：$(ls "$OUTBOX_DIR" 2>/dev/null | tr '\n' ' ')"
grep -Eq "诊断记录已上传|Diagnostic log uploaded" "$WORK/e2e.log" 2>/dev/null \
    || fail "e2e.log 未见「诊断记录已上传」"
echo "  ✓ 失能后自动上传 1 份，替身校验通过，Outbox 已清空"

E2E_STAGE="正常退出安全链"
echo "▶ 正常退出安全链（本机模拟器使能中 NSApp.terminate；抓包末尾必须有 3 帧非急停失能）"
grep -Eq "E2E 退出探针：.*后使能并正常退出|E2E quit probe: enabling and terminating normally" "$WORK/e2e.log" 2>/dev/null \
    || fail "E2E 退出探针未注册"

# 阶段一：等待退出探针到达预定执行时间并调用 NSApp.terminate（区分「探针尚未到点 / 被急停或守卫拦截 / 已调用 NSApp.terminate」）。
# 原实现从 25s 观测窗结束时就启动 20s 计数，其中约 15–16s 只是在等 40s 定时到来；这里改为先等到真正调用
# NSApp.terminate（遇到 E-STOP 或安全守卫拦截立即失败，不空等），再从调用时刻起独立计时等待进程退出（#578）。
PROBE_FIRE_DEADLINE=$((RUN_START_EPOCH + E2E_QUIT_PROBE_DELAY + 15))
TERMINATE_CALLED_AT=""
while kill -0 "$APP_PID" 2>/dev/null; do
    if grep -Eq "E-STOP 触发|E-STOP triggered|被拦截（estopEngaged|blocked before (enable|termination) \(estopEngaged" "$WORK/e2e.log" 2>/dev/null; then
        grep -E "E-STOP|E2E 退出探针|E2E quit probe" "$WORK/e2e.log" 2>/dev/null | tail -10 >&2 || true
        fail "正常退出安全链被 E-STOP 中断（急停退出不能冒充正常退出）"
    fi
    if grep -Eq "E2E 退出探针：(触发阶段被拦截|终止阶段被拦截|安全门拒绝使能)|E2E quit probe: (blocked before enable|blocked before termination|safety gate refused enable)" "$WORK/e2e.log" 2>/dev/null; then
        grep -E "E2E 退出探针|E2E quit probe" "$WORK/e2e.log" 2>/dev/null | tail -10 >&2 || true
        fail "正常退出探针被安全守卫拦截，未执行 NSApp.terminate"
    fi
    if grep -Eq "E2E 退出探针：即将调用 NSApp\.terminate|E2E quit probe: invoking NSApp\.terminate" "$WORK/e2e.log" 2>/dev/null; then
        TERMINATE_CALLED_AT="$(date +%s)"
        break
    fi
    if [ "$(date +%s)" -ge "$PROBE_FIRE_DEADLINE" ]; then
        grep -E "E-STOP|E2E 退出探针|E2E quit probe" "$WORK/e2e.log" 2>/dev/null | tail -10 >&2 || true
        fail "E2E 退出探针未在预定时间窗内进入 NSApp.terminate（起点已区分探针注册与实际调用）"
    fi
    sleep 0.5
done

# 阶段二：从实际调用 NSApp.terminate 起最多等 20s 确认进程自行正常退出（绝不强杀冒充正常退出）。
if kill -0 "$APP_PID" 2>/dev/null; then
    i=0
    while [ "$i" -lt 40 ] && kill -0 "$APP_PID" 2>/dev/null; do
        sleep 0.5
        i=$((i + 1))
    done
fi
if kill -0 "$APP_PID" 2>/dev/null; then
    fail "NSApp.terminate 已调用，但应用 20s 内仍未退出（可能阻塞或退出被取消）"
fi
set +e
wait "$APP_PID"
APP_EXIT_CODE=$?
set -e
APP_PID=""

CAPTURE="$(find "$SUPPORT_ROOT/MatchSticksDriverStaion/captures" -type f -name '*.dsrec' -print 2>/dev/null | LC_ALL=C sort | tail -1)"
[ -n "$CAPTURE" ] || fail "退出探针未产生 .dsrec 抓包"
QUIT_DIAG_FILE="$(find "$DIAG_DIR" -type f -name '*.mssession' -print 2>/dev/null | LC_ALL=C sort | sed -n '2p')" || true
[ -n "$QUIT_DIAG_FILE" ] || fail "退出探针未产生独立的使能诊断会话 .mssession（第二份）"
QUIT_CHECK="$(python3 scripts/check-e2e-normal-quit.py \
    --capture "$CAPTURE" \
    --log "$WORK/e2e.log" \
    --quit-session "$QUIT_DIAG_FILE" \
    --exit-code "$APP_EXIT_CODE" \
    --min-enabled-phases 2 \
    --min-trailing-disabled 3 2>&1)" \
    || { echo "  ✗ 正常退出证据校验失败：${QUIT_CHECK}" >&2; fail "正常退出安全链证据不符合要求"; }
echo "  ✓ ${QUIT_CHECK}"

# 先停模拟器并核对端口/进程已释放，再读正式域：确保 app 的设置写入已结算，不会在比较之后才落盘。
E2E_STAGE="正式域全量设置核对"
echo "▶ 核对退出后进程与端口释放，并校验正式域全量设置未被测试改动（键级比较，只输出变化键名）"
stop_packaged_app
stop_simulator
stop_work_processes
[ -z "$(work_app_pids)" ] || fail "退出后仍残留测试工作目录进程：$(work_app_pids | tr '\n' ' ')"
i=0
while [ "$i" -lt 10 ]; do
    PORT_HOLDERS="$(lsof -nP -iTCP:6767 -iTCP:6768 -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 { print $1 "(" $2 ")" }' | sort -u | tr '\n' ' ' || true)"
    PORT_HOLDERS="${PORT_HOLDERS}$(lsof -nP -iUDP:1110 -iUDP:1150 2>/dev/null | awk 'NR > 1 { print $1 "(" $2 ")" }' | sort -u | tr '\n' ' ' || true)"
    [ -z "$(printf '%s' "$PORT_HOLDERS" | tr -d '[:space:]')" ] && break
    sleep 0.3
    i=$((i + 1))
done
[ -z "$(printf '%s' "$PORT_HOLDERS" | tr -d '[:space:]')" ] \
    || fail "正常退出并停止模拟器后固定端口未释放：${PORT_HOLDERS}"
sleep 1  # 等 cfprefsd 结算 app 已完成的偏好写入
snapshot_production_domain "$WORK/production-after.plist"
# 键级比较：打包 app 与正式版同一个 bundle id，SwiftUI Window 场景（main/mini）的窗口框架由 AppKit
# 写进 UserDefaults.standard 的 NSWindow Frame <场景 id>，测试 suite 隔离覆盖不到这一层——这两个键
# 允许变化并逐键单独报告（allowed: 行）。其余任何键（matchsticks.*/ghds.*/SU* 及未来新增键）变化、
# 新增或删除仍然失败，并在上面以 changed: 行列出键名；任何实际值都不输出。
set +e
python3 scripts/defaults-domain-diff.py "$WORK/production-before.plist" "$WORK/production-after.plist" \
    --allow "NSWindow Frame main" --allow "NSWindow Frame mini"
DOMAIN_DIFF_RC=$?
set -e
case "$DOMAIN_DIFF_RC" in
    0) ;;
    2) fail "正式域快照无法比较（plist 解析失败，见上）" ;;
    *) fail "正式域 ${PROD_DOMAIN} 存在 AppKit 窗口框架键之外的变化（测试写入了真实域？变化键名见上，实际值不输出）" ;;
esac
echo "  ✓ 正式域 ${PROD_DOMAIN} 除 AppKit 窗口框架键外全部一致（框架键变化已逐键报告，实际值不输出）"

echo ""
echo "✅ 打包版 E2E 通过：进程存活 + 控制环吞吐 ≥ ${HZ_FLOOR}Hz + connected + radio 已响应 + 日志 + 诊断上传 + 使能中正常退出末尾失能 + 正式域未变"
E2E_SUCCEEDED=1
matchsticks_exit_guard_finish
