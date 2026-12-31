#!/bin/bash
# scripts/test-tauri-shell.sh — Tauri 壳安全对等（ADR-0021）的回归入口
#
# 三层，由外到内都是「后端强制、壳层不代劳」的断言：
#   ① Rust：cargo test —— 结构守卫（泵线程不代打心跳、UI 线程的戳默认开启、严格 CSP、冒烟只许回环、
#      主窗口带注入脚本、关窗失能只认主窗口）、FFI 常量与 Swift 源码对齐、键码映射、Windows 消息分类、
#      Rust ↔ Swift 新 C ABI 往返、macOS 生命周期观察者真的被系统通知触发（tests/lifecycle_macos.rs，
#      自带 main、主线程）、Linux 生命周期监视真的被 D-Bus 信号触发（tests/lifecycle_linux.rs：测试自己起一份
#      私有 dbus-daemon、冒充 logind 与屏保，环境变量只在本进程内指过去）。
#   ② 注入脚本与前端安全对等 / 联机界面：node --test app/src-tauri/tests/shell_bridge.test.mjs、
#      app/web/tests/ 下的安全、练习房间与机器人遥测测试 —— 前台停机键 / 使能和弦 /
#      Esc+I、后端门禁唯一真源、原因码双语提示、未就绪隐藏快捷键提示、stopGateExempt / lifecycleMonitor、
#      急停不复位、纯失能通道、以及 ADR-0024 联机练习房间全状态与安全门前端契约。
#   ③ 冒烟（仅 macOS：真 Tauri 应用 + 真 WKWebView，窗口落在内建屏）：
#      MDS_SMOKE=core   不连机器人：看门狗在前端心跳停止时触发并失能、恢复后不自动重新使能、
#                       探针会话与回环豁免如实上报、生命周期失能、严格 CSP 生效且页面照常加载。
#      MDS_SMOKE=robot  本脚本自己起一份 MatchSticksDriverStaionSim：使能真的到达机器人、使能后运行态
#                       配置锁与维护锁被后端拒绝、看门狗触发后机器人端看到失能、全局空格经 C ABI 锁存
#                       E-Stop 且重复的急停意图不会把它清掉。
# 另：Linux 的 X11 停机键监听（tests/stop_keys_linux.rs：订阅 XIAllDevices、按设备层级去重）要在真 X 服务器上注入假按键
#      才验得了：没点名时它只打印 skipped（本脚本的 cargo test 就是这样跑到它的）；显式点名时在私有 Xvfb 上验
#      （在 app/src-tauri 下 MDS_TEST_X11_XVFB=1 xvfb-run -a -s "-screen 0 1280x800x24" cargo test --test stop_keys_linux）。
# 不覆盖：Windows 上的全局停机监听与生命周期监视；Linux 真实桌面上的那几样（系统总线上的真 logind、真键盘、
#      被 xinput float 摘下来的浮空键盘、Wayland）——Linux 的用例都在私有 dbus-daemon / 私有 Xvfb 上验。
#
# 用法：scripts/test-tauri-shell.sh [--offscreen-only | --no-smoke]
#   --offscreen-only  日常无窗口入口：执行 Rust 全部 cargo test + 注入脚本与前端渲染/安全对等测试
#                     （macOS 上同样强制 MDS_REQUIRE_WEB_RENDER_TESTS=1），0 弹窗、0 焦点切换、不占固定端口；
#                     不包含真实 WKWebView core/robot 冒烟（不将未运行记为通过，全量验证须不带此参数）。
#   --no-smoke        同上但保留原有兼容参数语义（非 Darwin 或无 node_modules 时按原逻辑跳过渲染测试）。
# 环境：
#   DEVELOPER_DIR                  macOS 上完整 Xcode 的路径（未设时默认 /Applications/Xcode.app）
#   MATCHSTICKS_DS_TEST_PORT_WAIT  冒烟占用 UDP 1150/1110、TCP 1740（DSClient 协议固定端口）；共享锁或
#                                  端口被其他实例占用时最多等待的秒数（默认 0 = 冲突即失败）。不得强杀他人进程。
#                                  cargo test、node 测试、tauri 调试包与模拟器构建都在拿锁前完成；拿锁后复查端口再冒烟。
#   MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN / _MUTE_AUDIO  由调用方（validate-all.sh）统一设置；
#                                  未设时按 AGENTS.md 默认：内建屏 + 静音。
# 依赖：Rust（cargo）、Node.js（>= 20）、app/node_modules（cd app && npm ci）。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/port-lock.sh
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi

SMOKE=1
OFFSCREEN_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --offscreen-only) SMOKE=0; OFFSCREEN_ONLY=1 ;;
        --no-smoke) SMOKE=0 ;;
        -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
        *) echo "test-tauri-shell.sh: 未知参数：${arg}（可用：--offscreen-only | --no-smoke）" >&2; exit 2 ;;
    esac
done

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
PORT_WAIT="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}"

need() { # $1=命令 $2=缺它时的提示
    command -v "$1" >/dev/null 2>&1 || { echo "test-tauri-shell.sh: 缺少 ${1}（${2}）" >&2; exit 2; }
}
step() { echo; echo "== $1 =="; }
die() { echo "test-tauri-shell.sh: $*" >&2; exit 1; }

SIM_PID=""
cleanup() {
    # 只结束本脚本自己起的模拟器（按记下的 pid），不碰任何别人的进程
    if [ -n "$SIM_PID" ]; then
        kill -TERM "$SIM_PID" 2>/dev/null || true
        local i=0
        while [ "$i" -lt 20 ] && kill -0 "$SIM_PID" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
        kill -9 "$SIM_PID" 2>/dev/null || true
        wait "$SIM_PID" 2>/dev/null || true
        SIM_PID=""
    fi
    matchsticks_test_port_lock_release
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM

# 固定端口预检（与 test-core.sh 同一约定）：DSClient 固定绑定 UDP 1150，无法隔离；同机另一份 DSCoreTests、
# 模拟器或残留的 MatchSticksDS 会让冒烟误判。macOS 的 lsof 有输出时也可能以 1 退出，管道必须吞掉非零状态。
# $1=要排除的自己人的 pid（可空）
ports_busy() {
    { lsof -nP -iUDP:1150 -iUDP:1110 -iTCP:1740 2>/dev/null || true; } | tail -n +2 \
        | { if [ -n "${1:-}" ]; then grep -v "^[^ ]* *$1 " || true; else cat; fi; }
}

echo "== test-tauri-shell.sh [$(uname -s)] =="
need cargo "Rust 工具链，见 https://rustup.rs"
need node "Node.js >= 20"

step "⓪ 构建 Rust 测试要链接的 DSCoreFFI 动态库（build.rs 的链接与 rpath 指向当前工作树 Swift 产物目录）"
if declare -F matchsticks_swift_build >/dev/null 2>&1; then
    matchsticks_swift_build --product DSCoreFFI
else
    swift build --product DSCoreFFI
fi
# 跨工作树共享 CARGO_TARGET_DIR 时显式传入当前工作树的 Swift 产物目录，触发 build.rs 的
# cargo:rerun-if-env-changed=DSCORE_FFI_DIR，避免沿用已删除旧工作树的 -Wl,-rpath。
export DSCORE_FFI_DIR="${DSCORE_FFI_DIR:-$(swift build --show-bin-path | tail -1)}"

if declare -F matchsticks_cargo_prepare_env >/dev/null 2>&1; then
    matchsticks_cargo_prepare_env tauri
fi

step "① Rust：cargo test"
if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
    (cd app/src-tauri && matchsticks_run_build_cmd cargo test)
else
    (cd app/src-tauri && cargo test)
fi

step "② 注入脚本与前端安全对等 / 联机界面：node --test"
node --test app/src-tauri/tests/shell_bridge.test.mjs
if { [ "$SMOKE" = 1 ] || [ "$OFFSCREEN_ONLY" = 1 ]; } && [ "$(uname -s)" = "Darwin" ]; then
    [ -d app/node_modules ] || die "缺 app/node_modules（先：cd app && npm ci）"
    MDS_REQUIRE_WEB_RENDER_TESTS=1 node --test app/web/tests/safety-parity.test.mjs app/web/tests/practice-room.test.mjs app/web/tests/robot-telemetry.test.mjs app/web/tests/mac-cpu.test.mjs app/web/tests/mac-host-monitor.test.mjs app/web/tests/ai-control.test.mjs
else
    node --test app/web/tests/safety-parity.test.mjs app/web/tests/practice-room.test.mjs app/web/tests/robot-telemetry.test.mjs app/web/tests/mac-cpu.test.mjs app/web/tests/mac-host-monitor.test.mjs app/web/tests/ai-control.test.mjs
fi

if [ "$OFFSCREEN_ONLY" = 1 ]; then
    echo
    echo "== test-tauri-shell.sh：日常无窗口检查通过（cargo test + node --test 含渲染断言，0 窗口）=="
    echo "  注意：真实 WKWebView 冒烟（core / robot）未包含在 --offscreen-only 中，不计为已通过；全量验收请运行 bash scripts/test-tauri-shell.sh。"
    matchsticks_exit_guard_exit 0
fi
if [ "$SMOKE" != 1 ]; then
    echo
    echo "== test-tauri-shell.sh：已按要求跳过冒烟（--no-smoke）=="
    matchsticks_exit_guard_exit 0
fi
if [ "$(uname -s)" != "Darwin" ]; then
    echo
    echo "== test-tauri-shell.sh：冒烟只在 macOS 上运行（窗口落屏依赖内建屏探测），本平台跳过 =="
    matchsticks_exit_guard_exit 0
fi

tauri_now_ms() {
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in ''|*[!0-9]*) ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))" ;; esac
    TAURI_NOW_MS="$ms"
}
tauri_emit_metric() { # $1=phase $2=duration_ms
    local phase="$1" dur="$2"
    case "$dur" in ''|*[!0-9]*) dur=0 ;; esac
    printf 'MDS_METRICS {"schema":1,"event":"script_phase","script":"test-tauri-shell.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
        "$phase" "$dur" "$$" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '{"schema":1,"event":"script_phase","script":"test-tauri-shell.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
            "$phase" "$dur" "$$" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

# 冒烟用的 Tauri 调试包与模拟器构建都不碰共享端口，在拿锁前完成（本工作树内产物，跨工作树不共享）。
tauri_now_ms
TAURI_PRELOCK_START_MS="$TAURI_NOW_MS"
step "③ 构建 Tauri 调试包与模拟器（锁前准备，不打包）"
if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
    build_out="$(cd app && matchsticks_run_build_cmd npx tauri build --debug --no-bundle 2>&1)" || { printf '%s\n' "$build_out"; die "tauri build 失败"; }
else
    build_out="$(cd app && npx tauri build --debug --no-bundle 2>&1)" || { printf '%s\n' "$build_out"; die "tauri build 失败"; }
fi
printf '%s\n' "$build_out" | tail -3
bin="$(printf '%s\n' "$build_out" | sed -n 's/^.*Built application at: //p' | tail -1)"
[ -n "$bin" ] && [ -x "$bin" ] || die "找不到 Tauri 构建产物（tauri build 没有输出 Built application at）"

if declare -F matchsticks_swift_build >/dev/null 2>&1; then
    matchsticks_swift_build --product MatchSticksDriverStaionSim
else
    swift build --product MatchSticksDriverStaionSim
fi
SIM_BIN="$(swift build --show-bin-path | tail -1)/MatchSticksDriverStaionSim"
[ -x "$SIM_BIN" ] || die "找不到模拟器可执行文件：$SIM_BIN"
tauri_now_ms
tauri_emit_metric "pre_lock_tauri_and_sim_build" "$((TAURI_NOW_MS - TAURI_PRELOCK_START_MS))" || true

matchsticks_test_port_lock_acquire "test-tauri-shell.sh"
busy="$(ports_busy)"
if [ -n "$busy" ]; then
    if [ "$PORT_WAIT" -gt 0 ]; then
        echo "test-tauri-shell.sh: 测试端口被占用，最多等待 ${PORT_WAIT}s（只读探测，不抢占）：" >&2
        echo "$busy" >&2
        waited=0
        quiet=0
        while [ "$waited" -lt "$PORT_WAIT" ]; do
            sleep 2; waited=$((waited + 2))
            busy="$(ports_busy)"
            if [ -z "$busy" ]; then
                # 连续两次空闲才起跑：降低与并行的其他验证实例同时启动、互相抢端口的概率
                quiet=$((quiet + 1))
                [ "$quiet" -ge 2 ] && break
            else
                quiet=0
            fi
        done
    fi
    if [ -n "$busy" ]; then
        echo "test-tauri-shell.sh: UDP 1150/1110 或 TCP 1740 被其他进程占用（如下），冒烟无法并行：" >&2
        echo "$busy" >&2
        echo "  处置：等占用者结束，或设置 MATCHSTICKS_DS_TEST_PORT_WAIT=<秒数> 让本脚本等待；不得强杀他人进程。" >&2
        exit 3
    fi
fi
[ -d app/node_modules ] || die "缺 app/node_modules（先：cd app && npm ci）"

# AGENTS.md「工作流」：可见窗口落内建屏、全部测试静音。调用方（validate-all.sh）已设则沿用。
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN="${MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN:-builtin}"
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1

# #437：冒烟固定按 English 跑（-AppleLanguages "(en)"），除 Rust 冒烟内的英文译文正向断言外，
# 还要求进程输出里没有「resource bundle not found」和「en 表缺失键」（覆盖 DEBUG 与 Release）。
run_smoke_en() { # $1=core|robot，$2=输出日志路径
    local mode="$1" log="$2"
    if ! MDS_SMOKE="$mode" "$bin" -AppleLanguages "(en)" >"$log" 2>&1; then
        cat "$log"
        die "冒烟 $mode 进程非零退出"
    fi
    cat "$log"
    if grep -q "DSCore: resource bundle not found" "$log"; then
        die "冒烟 $mode 未找到 DSCore 资源包（#437）"
    fi
    if grep -q "\[L10n\] en 表缺失键" "$log"; then
        die "冒烟 $mode 在 English 下仍报 en 表缺失键（#437）"
    fi
    grep -q "MDS_SMOKE: PASS DSCore English resource bundle loaded" "$log" \
        || die "冒烟 $mode 缺少 DSCore 英文表加载的正向断言（#437）"
}

step "④ 冒烟 core：不连机器人"
run_smoke_en core "$PWD/.build/test-tauri-shell-smoke-core.log"

step "⑤ 冒烟 robot：本脚本自己起一份 MatchSticksDriverStaionSim"
"$SIM_BIN" --quiet --camera-port 0 --stdout-interval 0 >/dev/null 2>&1 &
SIM_PID=$!
i=0
until { lsof -nP -a -p "$SIM_PID" -iTCP:1740 2>/dev/null || true; } | tail -n +2 | grep -q .; do
    kill -0 "$SIM_PID" 2>/dev/null || die "模拟器启动后即退出"
    i=$((i + 1))
    [ "$i" -lt 100 ] || die "模拟器 10s 内没有监听 TCP 1740"
    sleep 0.1
done
others="$(ports_busy "$SIM_PID")"
[ -z "$others" ] || die "起模拟器时端口被别人占用：$others"
run_smoke_en robot "$PWD/.build/test-tauri-shell-smoke-robot.log"
cleanup

echo
echo "== test-tauri-shell.sh 通过（cargo test + node --test + 冒烟 core/robot）=="
matchsticks_exit_guard_finish
