#!/bin/bash
# scripts/test-core.sh — 跨平台核心回归（DSCore + DSCoreTests）的统一入口
#
# 在 macOS / Linux / Windows（原生 Swift 工具链，Git Bash 下运行）上构建并运行 DSCoreTests（自带 runner，无 XCTest）。
# 只构建 `--product DSCoreTests` 与 AI 只读 CLI（`--product MatchSticksDriverStaionCLI`）：Sparkle 与 SwiftUI 主程序
# （macOS 专用）不参与，Linux/Windows 也能跑。CLI 的真进程用例要求两个产物在同一个构建目录里。
#
# 覆盖范围（三平台同一套断言）：
#   NI / MRC 编解码金样本与往返、msgpack / protobuf-lite、NT4 WebSocket 握手与帧、控制环 / 看门狗 /
#   E-Stop 锁存 / 安全闩锁、有界 TCP connect 分类、Radio 探测、日志 .dslog/.wpilog 与 .dsrec 录制回放、
#   手柄识别与映射、练习时序、设置前缀迁移、数据目录迁移、双语表、WebUI 路由与回环 socket、
#   联机练习房间（协议编解码、房间码、房主权威状态机、多成员内存回环；局域网传输层与房间发现走真实
#   TCP/UDP 与线程，全部绑 127.0.0.1 的临时端口，不占固定端口）、
#   联机练习房间 5A 联测驱动的事后统计（切点、实例间同步偏差、相对时间表的迟到量；纯计算，不占端口）、
#   以及它读证据下判定的那段（控制包记录的读数、「不该有使能包」的判定、证据窗口的终点；同样纯计算）、
#   AI 专用 CLI Phase 1（权限策略 / 租约 / 输入仲裁 / 审计 / 不可信数据、机器人侧 NT4 客户端、只读本机 IPC、
#   日志导出与只读 CLI；本机 IPC 走隔离的 Unix 域套接字 / 命名管道，NT4 用回环临时端口）、
#   SocketCompat 薄层回环往返（Linux 用 poll，Windows 用 Winsock select）、
#   Tauri 壳安全对等（ADR-0021；CoreBridge 后端门禁 / 运行态锁 / 停机键 / 生命周期失能 / 看门狗与机器人急停回环；
#   随 DSCoreTests 一起构建 libDSCoreFFI，回环用例只用隔离端口 UDP 12730/12731、TCP 12732）。
# 不覆盖：macOS App / SwiftUI / Sparkle / 打包版 E2E（由 test-ui.sh、test-update.sh、test-e2e.sh 承担）。
# 另：构建之前先跑 scripts/test-exit-guard.sh（退出状态保护 scripts/exit-guard.sh 的行为回归，#386）。本脚本是唯一在
# 三端都执行的脚本，而它自己就靠这层保护收尾，所以保护机制跟着三端的 bash（macOS 3.2、Linux 5.x、Git Bash）各验一遍；不占端口。
#
# 用法：scripts/test-core.sh [--release]
#       scripts/test-core.sh --filter-netstat < netstat-ano.txt   （测试钩子：对 stdin 应用 Windows 端口过滤）
#       scripts/test-core.sh --filter-ss < ss-udp.txt              （测试钩子：对 stdin 应用 Linux UDP 端口过滤）
# 环境：
#   DEVELOPER_DIR                  macOS 上完整 Xcode 的路径（未设时默认 /Applications/Xcode.app）
#   MATCHSTICKS_DS_TEST_PORT_WAIT  DSClient 固定绑定 UDP 1150（协议要求），控制口默认 1110、TCP 1740；
#                                  机器级锁或端口被其他实例占用时最多等待的秒数（默认 0 = 冲突即失败并提示）。
#                                  构建与退出保护回归在拿锁前完成；锁覆盖端口预检、探针、DSCoreTests 运行与
#                                  子进程/临时文件清理，清理完本任务进程后才释放锁。不得抢占他人端口。
#   端口预检：macOS 用 lsof，Linux 用 ss，Windows（Git Bash 无 lsof/ss）用 netstat -ano。
#   MATCHSTICKS_DRIVER_STAION_TEST_ONLY
#                                  可选本地过滤子串：不设或只含空白字符 = 全量；非空 = 只跑名称匹配的套件。
#                                  全量时核对结果行（<N> checks, 0 failures）与全量下限（checks≥10000、PASS 套件≥200）；
#                                  非空过滤至少 1 个 PASS 套件。任何模式都要求运行前先通过两个毫秒级过滤探针（#428）。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/port-lock.sh
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi

# Windows `netstat -ano` 过滤：UDP 行没有 State 列，只看本地端口 1150/1110；TCP 只认 1740 的 LISTENING
netstat_filter() {
    awk '$1 == "UDP" && $2 ~ /:(1150|1110)$/ { print; next } $1 == "TCP" && $2 ~ /:1740$/ && $4 == "LISTENING" { print }'
}

# Linux `ss -Hlun`：Local Address:Port 是第 4 列；第 5 列是 Peer Address:Port
ss_udp_filter() {
    awk '$4 ~ /:(1150|1110)$/ { print }'
}

CONFIG=()
for arg in "$@"; do
    case "$arg" in
        --release) CONFIG+=(-c release) ;;
        --filter-netstat) netstat_filter; exit $? ;;
        --filter-ss) ss_udp_filter; exit $? ;;
        -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
        *) echo "test-core.sh: 未知参数：${arg}（可用：--release）" >&2; exit 2 ;;
    esac
done

PORT_WAIT="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}"

platform_name() {
    case "$(uname -s)" in
        Darwin) echo "macOS" ;;
        Linux) echo "Linux" ;;
        MINGW*|MSYS*|CYGWIN*) echo "Windows" ;;
        *) uname -s ;;
    esac
}
PLATFORM="$(platform_name)"

# 本机默认 Xcode（CLT 无 SwiftUI 宏插件）；其他环境沿用系统默认工具链
if [ -z "${DEVELOPER_DIR:-}" ] && [ "$PLATFORM" = "macOS" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# 子进程先收尾、临时文件清理完再释放端口锁；信号与异常退出由 EXIT trap 触发同一清理。
CORE_RUN_LOG=""
CORE_PROBE_DIR=""
CORE_SHARD_DIR=""
CORE_CHILD_PID=""
CORE_CHILD_PIDS=()
CORE_RESOLVED_BACKUP=""
LINUX_CACHE_LOCK_HELD=""
LINUX_CACHE_LOCK_OWNER=""
release_linux_cache_lock() {
    if [ -n "${LINUX_CACHE_LOCK_HELD:-}" ] && [ -d "${LINUX_CACHE_LOCK_HELD:-}" ]; then
        local cur=""
        [ -f "${LINUX_CACHE_LOCK_HELD}/owner" ] && cur="$(cat "${LINUX_CACHE_LOCK_HELD}/owner" 2>/dev/null || true)"
        if [ "$cur" = "$LINUX_CACHE_LOCK_OWNER" ]; then
            rm -f "${LINUX_CACHE_LOCK_HELD}/owner" 2>/dev/null || true
            rmdir "$LINUX_CACHE_LOCK_HELD" 2>/dev/null || true
        fi
    fi
    LINUX_CACHE_LOCK_HELD=""
    LINUX_CACHE_LOCK_OWNER=""
}
core_terminate_pids() {
    local pids=() p i=0 alive=0
    [ -n "${CORE_CHILD_PID:-}" ] && pids+=("$CORE_CHILD_PID")
    for p in ${CORE_CHILD_PIDS[@]+"${CORE_CHILD_PIDS[@]}"}; do
        [ -n "$p" ] && pids+=("$p")
    done
    [ "${#pids[@]}" -gt 0 ] || return 0
    for p in "${pids[@]}"; do
        kill -TERM "$p" 2>/dev/null || true
    done
    while [ "$i" -lt 15 ]; do
        alive=0
        for p in "${pids[@]}"; do
            if kill -0 "$p" 2>/dev/null; then alive=1; break; fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.2
        i=$((i + 1))
    done
    for p in "${pids[@]}"; do
        if kill -0 "$p" 2>/dev/null; then
            kill -KILL "$p" 2>/dev/null || true
        fi
        wait "$p" 2>/dev/null || true
    done
    CORE_CHILD_PID=""
    CORE_CHILD_PIDS=()
}
cleanup_test_core() {
    core_terminate_pids
    if [ -n "${CORE_RESOLVED_BACKUP:-}" ]; then
        if [ ! -f Package.resolved ] && [ -f "$CORE_RESOLVED_BACKUP" ]; then
            cp "$CORE_RESOLVED_BACKUP" Package.resolved 2>/dev/null || true
        fi
        rm -f "$CORE_RESOLVED_BACKUP" 2>/dev/null || true
        CORE_RESOLVED_BACKUP=""
    fi
    release_linux_cache_lock || true
    if [ -n "${CORE_RUN_LOG:-}" ]; then
        rm -f "$CORE_RUN_LOG" 2>/dev/null || true
    fi
    if [ -n "${CORE_SHARD_DIR:-}" ]; then
        rm -rf -- "$CORE_SHARD_DIR" 2>/dev/null || true
    fi
    if [ -n "${CORE_PROBE_DIR:-}" ]; then
        rm -rf -- "$CORE_PROBE_DIR" 2>/dev/null || true
    fi
    matchsticks_test_port_lock_release
}
matchsticks_exit_guard_install cleanup_test_core
trap 'exit 130' INT TERM

# 固定端口预检：DSClient 的 UDP 应答口 1150 是协议要求（roboRIO 2.0 固定回 1150），无法隔离；
# 同机另一份 DSCoreTests 或残留的 MatchSticksDS 进程会让应答被抢走，表现为大面积「0 应答」假失败。
# 注意：macOS 的 lsof 有输出时也可能以 1 退出，管道必须吞掉非零状态（脚本启用了 pipefail）。
ports_busy() {
    if command -v lsof >/dev/null 2>&1; then
        { lsof -nP -iUDP:1150 -iUDP:1110 -iTCP:1740 2>/dev/null || true; } | tail -n +2
    elif command -v ss >/dev/null 2>&1; then
        { ss -Hlun 2>/dev/null || true; } | ss_udp_filter
        { ss -Hltn 2>/dev/null || true; } | awk '$4 ~ /:1740$/ {print $0}'
    elif [ "$PLATFORM" = "Windows" ] && command -v netstat >/dev/null 2>&1; then
        { netstat -ano 2>/dev/null || true; } | netstat_filter
    fi
}

core_now_ms() {
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in ''|*[!0-9]*) ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))" ;; esac
    CORE_NOW_MS="$ms"
}
core_emit_metric() { # $1=phase $2=duration_ms
    local phase="$1" dur="$2"
    case "$dur" in ''|*[!0-9]*) dur=0 ;; esac
    printf 'MDS_METRICS {"schema":1,"event":"script_phase","script":"test-core.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
        "$phase" "$dur" "$$" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '{"schema":1,"event":"script_phase","script":"test-core.sh","phase":"%s","duration_ms":%s,"pid":%s}\n' \
            "$phase" "$dur" "$$" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

# 构建与退出保护回归不占共享端口，移到拿锁之前完成，缩短持锁时间。
echo "== test-core.sh [$PLATFORM] =="
echo "swift: $(swift --version 2>&1 | head -1)"
core_now_ms
CORE_BUILD_START_MS="$CORE_NOW_MS"
echo "== 退出状态保护回归（scripts/test-exit-guard.sh）=="
bash scripts/test-exit-guard.sh

core_swift_build() {
    if declare -F matchsticks_swift_build >/dev/null 2>&1; then
        matchsticks_swift_build "$@"
    else
        swift build "$@"
    fi
}

# 非 macOS 在真实 git 工作树中运行 swift build 时（#if os(macOS) 后无外部依赖），SwiftPM 会顺手移除空 Package.resolved；
# 若构建前 Package.resolved 未被修改且被跟踪，先备份并在收尾恢复，保持开发工作树干净。
if [ "$PLATFORM" != "macOS" ] && [ -f Package.resolved ] && [ -e .git ] && command -v git >/dev/null 2>&1; then
    if git ls-files --error-unmatch Package.resolved >/dev/null 2>&1 && git diff --quiet -- Package.resolved 2>/dev/null; then
        CORE_RESOLVED_BACKUP="$(mktemp "${TMPDIR:-/tmp}/matchsticks-resolved.XXXXXX")"
        cp Package.resolved "$CORE_RESOLVED_BACKUP"
    fi
fi

# 实体 Linux 归档目录（无 .git）在常规 full/core 模式下尝试受控增量编译缓存（非阻塞锁，冲突自动回退原地编译；ADR-0035）。
# 防止调用方残留的 MATCHSTICKS_DS_SOURCE_ROOT 污染正常路径；仅在命中 Linux 增量缓存构建时由本脚本显式绑定到当前归档根目录（#658）。
unset MATCHSTICKS_DS_SOURCE_ROOT
CORE_LINUX_CACHE_USED=0
CORE_EXTRA_LD_PATH=""
if [ "$PLATFORM" = "Linux" ] && [ "${MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE:-0}" = "1" ] \
    && [ ! -e .git ] && command -v rsync >/dev/null 2>&1; then
    cache_lock="${TMPDIR:-/tmp}/matchsticks-driver-staion-linux-build-cache.lock"
    cache_acquired=0
    for _ in 1 2; do
        if mkdir "$cache_lock" 2>/dev/null; then
            LINUX_CACHE_LOCK_OWNER="$$.$(date +%s).$RANDOM"
            printf '%s\n' "$LINUX_CACHE_LOCK_OWNER" > "$cache_lock/owner"
            LINUX_CACHE_LOCK_HELD="$cache_lock"
            cache_acquired=1
            break
        fi
        stale_owner=""
        [ -f "$cache_lock/owner" ] && stale_owner="$(cat "$cache_lock/owner" 2>/dev/null || true)"
        stale_pid="${stale_owner%%.*}"
        case "$stale_pid" in
            ''|0|*[!0-9]*) ;;
            *)
                if ! kill -0 "$stale_pid" 2>/dev/null; then
                    stale_mv="${cache_lock}.reap.$$"
                    if [ ! -e "$stale_mv" ] && mv "$cache_lock" "$stale_mv" 2>/dev/null; then
                        rm -rf "$stale_mv" 2>/dev/null || true
                    fi
                fi ;;
        esac
    done
    if [ "$cache_acquired" -eq 1 ]; then
        swift_tag="$(swift --version 2>&1 | head -1 | cksum | awk '{print $1}')"
        cache_src="${TMPDIR:-/tmp}/matchsticks-driver-staion-linux-build-cache/v1-${swift_tag}/src"
        cache_hit=false
        [ -d "$cache_src/.build" ] && cache_hit=true
        mkdir -p "$cache_src"
        rsync -a --delete --checksum \
            --exclude '.git' --exclude '.build' --exclude 'swiftpm-cache' --exclude 'clang-module-cache' --exclude 'Package.resolved' \
            "$PWD/" "$cache_src/"
        (
            cd "$cache_src"
            core_swift_build --product MatchSticksDriverStaionCLI ${CONFIG[@]+"${CONFIG[@]}"}
            core_swift_build --product DSCoreTests ${CONFIG[@]+"${CONFIG[@]}"}
        )
        cache_bin="$(cd "$cache_src" && swift build --show-bin-path ${CONFIG[@]+"${CONFIG[@]}"} | tail -1)"
        BIN="$PWD/.build/cached-bin"
        rm -rf "$BIN"
        mkdir -p "$BIN"
        for item in MatchSticksDriverStaionCLI DSCoreTests; do
            [ -f "$cache_bin/$item" ] && cp -a "$cache_bin/$item" "$BIN/"
        done
        for item in "$cache_bin"/*.so "$cache_bin"/*.so.* "$cache_bin"/*.resources "$cache_bin"/*.bundle; do
            [ -e "$item" ] && cp -a "$item" "$BIN/"
        done
        release_linux_cache_lock
        CORE_LINUX_CACHE_USED=1
        CORE_EXTRA_LD_PATH="$BIN"
        # 缓存产物编译自共享 cache_src，运行期把源码静态守卫根目录显式钉回本次独立归档目录 $PWD，
        # 避免放锁后其他并发会话改写 cache_src 污染当前测试进程（#658）。
        export MATCHSTICKS_DS_SOURCE_ROOT="$PWD"
        printf 'MDS_METRICS {"schema":1,"event":"build_cache","cache":"linux_incremental","hit":%s,"pid":%s}\n' \
            "$cache_hit" "$$" >&2 || true
        if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
            ( printf '{"schema":1,"event":"build_cache","cache":"linux_incremental","hit":%s,"pid":%s}\n' \
                "$cache_hit" "$$" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
        fi
    else
        echo "test-core.sh: Linux 增量编译缓存锁被另一会话占用，回退本次目录独立构建" >&2
    fi
fi

if [ "$CORE_LINUX_CACHE_USED" -eq 0 ]; then
    # AI 只读 CLI 一并构建：它的进程入口只有十几行，DSCoreTests 里有一组用例直接拿这个可执行文件跑
    core_swift_build --product MatchSticksDriverStaionCLI ${CONFIG[@]+"${CONFIG[@]}"}
    core_swift_build --product DSCoreTests ${CONFIG[@]+"${CONFIG[@]}"}
    BIN="$(swift build --show-bin-path ${CONFIG[@]+"${CONFIG[@]}"} | tail -1)"
    # Windows（Git Bash）：SwiftPM 输出的是反斜杠路径，转成 MSYS 路径再给 [ -x ] 与执行用
    if command -v cygpath >/dev/null 2>&1; then BIN="$(cygpath -u "$BIN")"; fi
fi
if [ -x "$BIN/DSCoreTests" ]; then
    EXEC="$BIN/DSCoreTests"
elif [ -x "$BIN/DSCoreTests.exe" ]; then
    EXEC="$BIN/DSCoreTests.exe"
else
    EXEC=""  # 回落到 swift run（由 SwiftPM 自行定位产物）
fi
run_dscoretests() {
    if [ -n "$EXEC" ]; then
        if [ -n "$CORE_EXTRA_LD_PATH" ]; then
            LD_LIBRARY_PATH="${CORE_EXTRA_LD_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$EXEC" "$@"
        else
            "$EXEC" "$@"
        fi
    else
        swift run DSCoreTests ${CONFIG[@]+"${CONFIG[@]}"}
    fi
}
core_now_ms
core_emit_metric "pre_lock_build_and_exit_guard" "$((CORE_NOW_MS - CORE_BUILD_START_MS))" || true

# 防止外部残留的 lane/shard 环境变量导致漏跑全量：test-core.sh 自己编排双车道，绝不接受调用方缩容。
unset MATCHSTICKS_DRIVER_STAION_TEST_LANE MATCHSTICKS_DRIVER_STAION_TEST_SHARD

# 快速过滤探针（不跑网络套件、毫秒级，也不碰固定端口）：0 匹配必须非 0 退出；已知纯编解码套件必须命中并通过。
# 直接验证本次构建出的真实 DSCoreTests，防止运行器自身退回「空跑也退出 0」（#428）。
CORE_PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-test-core-probe.XXXXXX")"
# 防止 --filter 被静默忽略（#607）。即使回退也只会执行纯编码用例。
if [ -n "$EXEC" ]; then
    invalid_rc=0
    MATCHSTICKS_DRIVER_STAION_TEST_ONLY=controlPacketGoldenMin run_dscoretests --filter localization \
        > "$CORE_PROBE_DIR/invalid.out" 2>&1 || invalid_rc=$?
    if [ "$invalid_rc" -ne 64 ] || ! grep -q 'scripts/test-core.sh' "$CORE_PROBE_DIR/invalid.out"; then
        echo "DSCoreTests 必须在运行前拒绝 --filter 并提示带锁入口（#607）" >&2
        matchsticks_exit_guard_exit 1
    fi
fi
set +e
MATCHSTICKS_DRIVER_STAION_TEST_ONLY="__mds_zero_match_probe_428__" run_dscoretests > "$CORE_PROBE_DIR/zero.out" 2>&1
ZERO_PROBE_RC=$?
set -e
if [ "$ZERO_PROBE_RC" -eq 0 ]; then
    echo "test-core.sh: 过滤探针失败——0 套件匹配时 DSCoreTests 仍退出 0（拒绝空跑假绿，#428）：" >&2
    tail -n 10 "$CORE_PROBE_DIR/zero.out" >&2
    matchsticks_exit_guard_exit 1
fi

set +e
MATCHSTICKS_DRIVER_STAION_TEST_ONLY="controlPacketGoldenMin" run_dscoretests > "$CORE_PROBE_DIR/one.out" 2>&1
ONE_PROBE_RC=$?
set -e
if [ "$ONE_PROBE_RC" -ne 0 ] || ! grep -q '^  PASS  controlPacketGoldenMin$' "$CORE_PROBE_DIR/one.out" || ! grep -Eq '^[0-9]+ checks, 0 failures$' "$CORE_PROBE_DIR/one.out"; then
    echo "test-core.sh: 过滤探针失败——controlPacketGoldenMin 未正常匹配并通过（rc=${ONE_PROBE_RC}，#428）：" >&2
    tail -n 15 "$CORE_PROBE_DIR/one.out" >&2
    matchsticks_exit_guard_exit 1
fi

core_default_workers() {
    local cpus=4
    if [ "$PLATFORM" = "macOS" ]; then
        cpus="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
        [ "$cpus" -gt 4 ] && cpus=4
    elif [ "$PLATFORM" = "Linux" ]; then
        cpus="$(nproc 2>/dev/null || echo 4)"
        [ "$cpus" -gt 4 ] && cpus=4
    elif [ "$PLATFORM" = "Windows" ]; then
        cpus="${NUMBER_OF_PROCESSORS:-4}"
        [ "$cpus" -gt 4 ] && cpus=4
    fi
    case "$cpus" in ''|*[!0-9]*) cpus=2 ;; esac
    [ "$cpus" -lt 1 ] && cpus=1
    printf '%s\n' "$cpus"
}

CORE_WORKERS="${MATCHSTICKS_DS_CORE_WORKERS:-$(core_default_workers)}"
case "$CORE_WORKERS" in ''|*[!0-9]*) CORE_WORKERS=1 ;; esac
[ "$CORE_WORKERS" -lt 1 ] && CORE_WORKERS=1

core_default_isolated_workers() {
    local cpus=4
    if [ "$PLATFORM" = "Linux" ]; then
        cpus="$(nproc 2>/dev/null || echo 4)"
        case "$cpus" in ''|*[!0-9]*) cpus=2 ;; esac
        if [ "$cpus" -ge 8 ]; then cpus=4; elif [ "$cpus" -ge 2 ]; then cpus=2; else cpus=1; fi
    else
        cpus="$CORE_WORKERS"
    fi
    [ "$cpus" -gt "$CORE_WORKERS" ] && cpus="$CORE_WORKERS"
    [ "$cpus" -lt 1 ] && cpus=1
    printf '%s\n' "$cpus"
}

ISOLATED_WORKERS="${MATCHSTICKS_DS_ISOLATED_WORKERS:-$(core_default_isolated_workers)}"
case "$ISOLATED_WORKERS" in ''|*[!0-9]*) ISOLATED_WORKERS=1 ;; esac
[ "$ISOLATED_WORKERS" -lt 1 ] && ISOLATED_WORKERS=1

raw_filter="${MATCHSTICKS_DRIVER_STAION_TEST_ONLY-}"
IS_FULL_RUN=1
case "$raw_filter" in
    *[![:space:]]*) IS_FULL_RUN=0 ;;
esac

LANE_MODE="single"
if [ "$IS_FULL_RUN" -eq 1 ] && [ "$CORE_WORKERS" -gt 1 ] && [ -n "$EXEC" ]; then
    lanes_out="$(MATCHSTICKS_DRIVER_STAION_TEST_ONLY=controlPacketGoldenMin run_dscoretests --supports-lanes 2>/dev/null | tr -d '\r' || true)"
    case "$lanes_out" in
        lanes:pure,isolated,fixed-port) LANE_MODE="three" ;;
        lanes:pure,fixed-port) LANE_MODE="two" ;;
    esac
fi

parse_run_log() { # $1=log_file -> sets PARSED_CHECKS PARSED_FAILURES PARSED_PASS_SUITES PARSED_FAIL_SUITES
    local log_file="$1" summary_line rest
    PARSED_CHECKS=0
    PARSED_FAILURES=-1
    PARSED_PASS_SUITES="$(tr -d '\r' < "$log_file" | grep -E -c '^  PASS  ' || true)"
    PARSED_FAIL_SUITES="$(tr -d '\r' < "$log_file" | grep -E -c '^  FAIL  ' || true)"
    summary_line="$(tr -d '\r' < "$log_file" | grep -E '^[0-9]+ checks, [0-9]+ failures$' | tail -n 1 || true)"
    if [ -z "$summary_line" ]; then
        return 1
    fi
    PARSED_CHECKS="${summary_line%% checks,*}"
    rest="${summary_line#* checks, }"
    PARSED_FAILURES="${rest%% failures}"
    return 0
}

run_parallel_lane() { # $1=lane $2=workers $3=metric_phase $4=use_nice(0|1) -> sets LANE_CHECKS LANE_PASS_SUITES LANE_FAIL_SUITES
    local lane="$1" workers="$2" metric_phase="$3" use_nice="$4"
    local start_ms i idx pid shard_log shard_rc failed=0
    local rcs=()
    LANE_CHECKS=0
    LANE_PASS_SUITES=0
    LANE_FAIL_SUITES=0
    core_now_ms
    start_ms="$CORE_NOW_MS"
    CORE_CHILD_PIDS=()
    i=1
    while [ "$i" -le "$workers" ]; do
        shard_log="$CORE_SHARD_DIR/${lane}-${i}.log"
        if [ "$use_nice" -eq 1 ] && [ "$PLATFORM" = "macOS" ] && [ "${MATCHSTICKS_DS_BUILD_NICE:-10}" -gt 0 ] 2>/dev/null && command -v nice >/dev/null 2>&1; then
            if [ -n "$CORE_EXTRA_LD_PATH" ]; then
                LD_LIBRARY_PATH="${CORE_EXTRA_LD_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
                MATCHSTICKS_DRIVER_STAION_TEST_LANE="$lane" \
                MATCHSTICKS_DRIVER_STAION_TEST_SHARD="${i}/${workers}" \
                    nice -n "${MATCHSTICKS_DS_BUILD_NICE:-10}" "$EXEC" > "$shard_log" 2>&1 &
            else
                MATCHSTICKS_DRIVER_STAION_TEST_LANE="$lane" \
                MATCHSTICKS_DRIVER_STAION_TEST_SHARD="${i}/${workers}" \
                    nice -n "${MATCHSTICKS_DS_BUILD_NICE:-10}" "$EXEC" > "$shard_log" 2>&1 &
            fi
        else
            if [ -n "$CORE_EXTRA_LD_PATH" ]; then
                LD_LIBRARY_PATH="${CORE_EXTRA_LD_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
                MATCHSTICKS_DRIVER_STAION_TEST_LANE="$lane" \
                MATCHSTICKS_DRIVER_STAION_TEST_SHARD="${i}/${workers}" \
                    "$EXEC" > "$shard_log" 2>&1 &
            else
                MATCHSTICKS_DRIVER_STAION_TEST_LANE="$lane" \
                MATCHSTICKS_DRIVER_STAION_TEST_SHARD="${i}/${workers}" \
                    "$EXEC" > "$shard_log" 2>&1 &
            fi
        fi
        CORE_CHILD_PIDS+=("$!")
        i=$((i + 1))
    done

    idx=0
    while [ "$idx" -lt "${#CORE_CHILD_PIDS[@]}" ]; do
        pid="${CORE_CHILD_PIDS[$idx]}"
        shard_rc=0
        set +e
        wait "$pid"
        shard_rc=$?
        set -e
        rcs+=("$shard_rc")
        idx=$((idx + 1))
    done
    CORE_CHILD_PIDS=()
    core_now_ms
    core_emit_metric "$metric_phase" "$((CORE_NOW_MS - start_ms))" || true

    i=1
    while [ "$i" -le "$workers" ]; do
        shard_log="$CORE_SHARD_DIR/${lane}-${i}.log"
        shard_rc="${rcs[$((i - 1))]}"
        echo "-- ${lane} 分片 ${i}/${workers}（rc=${shard_rc}）--"
        cat "$shard_log"
        if [ "$shard_rc" -ne 0 ]; then
            failed="$shard_rc"
        else
            if ! parse_run_log "$shard_log"; then
                echo "test-core.sh: ${lane} 分片 ${i}/${workers} 退出 0 但缺少结果行（拒绝假绿，#428）" >&2
                failed=1
            elif [ "$PARSED_FAILURES" != "0" ] || [ "$PARSED_FAIL_SUITES" -ne 0 ] || [ "$PARSED_PASS_SUITES" -lt 1 ]; then
                echo "test-core.sh: ${lane} 分片 ${i}/${workers} 结果异常（checks=${PARSED_CHECKS}, failures=${PARSED_FAILURES}, pass=${PARSED_PASS_SUITES}, fail=${PARSED_FAIL_SUITES}）" >&2
                failed=1
            else
                LANE_CHECKS=$((LANE_CHECKS + PARSED_CHECKS))
                LANE_PASS_SUITES=$((LANE_PASS_SUITES + PARSED_PASS_SUITES))
                LANE_FAIL_SUITES=$((LANE_FAIL_SUITES + PARSED_FAIL_SUITES))
            fi
        fi
        i=$((i + 1))
    done
    if [ "$failed" -ne 0 ]; then
        echo "${COVERAGE_LINE_PREFIX} 退出码 ${failed}${COVERAGE_LINE_SUFFIX}"
        matchsticks_exit_guard_exit "$failed"
    fi
}

FULL_MIN_CHECKS=10000
FULL_MIN_SUITES=200
COVERAGE_LINE_PREFIX="== test-core.sh [$PLATFORM]"
COVERAGE_LINE_SUFFIX="（覆盖：DSCore 协议/控制环/安全/日志/映射/迁移/双语/WebUI/SocketCompat/联机房间/AI 只读 CLI；不含 macOS App/UI/E2E）=="

core_now_ms
CORE_TOTAL_RUN_START_MS="$CORE_NOW_MS"

if [ "$LANE_MODE" != "single" ]; then
    # 多车道执行（ADR-0035）：
    #   1) pure（纯内存 CPU 计算，零真实 socket/线程）：拿锁前按 CORE_WORKERS 路并行（Mac 附带 nice 降权）；
    #   2) isolated（三车道时启用；127.0.0.1:0 临时端口与 UUID 隔离回环）：在 pure 全部结束后、拿锁前按 ISOLATED_WORKERS 路并行，
    #      不与 pure 的高 CPU 计算重叠，避免小核机器线程调度饥饿；
    #   3) fixed-port（固定端口/DSClient/CoreBridge/高敏竞态）：拿机器级端口锁后单进程串行执行。
    CORE_SHARD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-test-core-shards.XXXXXX")"
    if [ "$LANE_MODE" = "three" ]; then
        echo "== 三车道运行：pure ${CORE_WORKERS} 路（锁外）→ isolated ${ISOLATED_WORKERS} 路（锁外）→ fixed-port 串行（锁内）=="
    else
        echo "== 双车道运行：pure ${CORE_WORKERS} 路并行（锁外） + fixed-port 串行（锁内）=="
    fi

    run_parallel_lane "pure" "$CORE_WORKERS" "dscoretests_pure_parallel" 1
    PURE_CHECKS="$LANE_CHECKS"
    PURE_PASS_SUITES="$LANE_PASS_SUITES"
    PURE_FAIL_SUITES="$LANE_FAIL_SUITES"

    ISO_CHECKS=0
    ISO_PASS_SUITES=0
    ISO_FAIL_SUITES=0
    if [ "$LANE_MODE" = "three" ]; then
        run_parallel_lane "isolated" "$ISOLATED_WORKERS" "dscoretests_isolated_parallel" 0
        ISO_CHECKS="$LANE_CHECKS"
        ISO_PASS_SUITES="$LANE_PASS_SUITES"
        ISO_FAIL_SUITES="$LANE_FAIL_SUITES"
    fi

    # 仅在进入固定端口车道时持锁，极大缩短同机多会话等待窗口。
    matchsticks_test_port_lock_acquire "test-core.sh"
    busy="$(ports_busy)"
    if [ -n "$busy" ]; then
        if [ "$PORT_WAIT" -gt 0 ]; then
            echo "test-core.sh: 测试端口被占用，最多等待 ${PORT_WAIT}s（只读探测，不抢占）：" >&2
            echo "$busy" >&2
            waited=0
            quiet=0
            while [ $waited -lt "$PORT_WAIT" ]; do
                sleep 2; waited=$((waited + 2))
                busy="$(ports_busy)"
                if [ -z "$busy" ]; then
                    quiet=$((quiet + 1))
                    [ "$quiet" -ge 2 ] && break
                else
                    quiet=0
                fi
            done
        fi
        if [ -n "$busy" ]; then
            echo "test-core.sh: UDP 1150/1110 或 TCP 1740 被其他进程占用（如下），DSClient 固定绑定 1150，无法并行：" >&2
            echo "$busy" >&2
            echo "  处置：等占用者结束，或设置 MATCHSTICKS_DS_TEST_PORT_WAIT=<秒数> 让本脚本等待；不得强杀他人进程。" >&2
            exit 3
        fi
    fi

    CORE_RUN_LOG="$(mktemp "${TMPDIR:-/tmp}/matchsticks-test-core-run.XXXXXX")"
    core_now_ms
    FIXED_START_MS="$CORE_NOW_MS"
    set +e
    if [ -n "$CORE_EXTRA_LD_PATH" ]; then
        LD_LIBRARY_PATH="${CORE_EXTRA_LD_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        MATCHSTICKS_DRIVER_STAION_TEST_LANE=fixed-port \
            "$EXEC" > "$CORE_RUN_LOG" 2>&1 &
    else
        MATCHSTICKS_DRIVER_STAION_TEST_LANE=fixed-port \
            "$EXEC" > "$CORE_RUN_LOG" 2>&1 &
    fi
    CORE_CHILD_PID=$!
    wait "$CORE_CHILD_PID"
    RC=$?
    CORE_CHILD_PID=""
    echo "-- fixed-port 车道（rc=${RC}）--"
    cat "$CORE_RUN_LOG"
    cat_rc=$?
    if [ "$RC" -eq 0 ] && [ "$cat_rc" -ne 0 ]; then
        RC="$cat_rc"
    fi
    set -e
    core_now_ms
    core_emit_metric "dscoretests_fixed_port" "$((CORE_NOW_MS - FIXED_START_MS))" || true
    core_emit_metric "dscoretests_run" "$((CORE_NOW_MS - CORE_TOTAL_RUN_START_MS))" || true

    if [ "$RC" -ne 0 ]; then
        echo "${COVERAGE_LINE_PREFIX} 退出码 ${RC}${COVERAGE_LINE_SUFFIX}"
        matchsticks_exit_guard_exit "$RC"
    fi
    if ! parse_run_log "$CORE_RUN_LOG"; then
        echo "test-core.sh: fixed-port 车道退出 0 但缺少「<N> checks, <M> failures」结果行（拒绝假绿，#428）" >&2
        matchsticks_exit_guard_exit 1
    fi
    if [ "$PARSED_FAILURES" != "0" ] || [ "$PARSED_FAIL_SUITES" -ne 0 ] || [ "$PARSED_PASS_SUITES" -lt 1 ]; then
        echo "test-core.sh: fixed-port 车道结果异常（checks=${PARSED_CHECKS}, failures=${PARSED_FAILURES}, pass=${PARSED_PASS_SUITES}, fail=${PARSED_FAIL_SUITES}）" >&2
        matchsticks_exit_guard_exit 1
    fi

    result_checks=$((PURE_CHECKS + ISO_CHECKS + PARSED_CHECKS))
    pass_suites=$((PURE_PASS_SUITES + ISO_PASS_SUITES + PARSED_PASS_SUITES))
    fail_suites=$((PURE_FAIL_SUITES + ISO_FAIL_SUITES + PARSED_FAIL_SUITES))
    printf '\n%s checks, 0 failures\n' "$result_checks"
    if [ "$LANE_MODE" = "three" ]; then
        printf 'matched suites: %s (pure=%s across %s shards, isolated=%s across %s shards, fixed-port=%s)\n' \
            "$pass_suites" "$PURE_PASS_SUITES" "$CORE_WORKERS" "$ISO_PASS_SUITES" "$ISOLATED_WORKERS" "$PARSED_PASS_SUITES"
    else
        printf 'matched suites: %s (pure=%s across %s shards, fixed-port=%s)\n' \
            "$pass_suites" "$PURE_PASS_SUITES" "$CORE_WORKERS" "$PARSED_PASS_SUITES"
    fi

    if [ "$result_checks" -lt "$FULL_MIN_CHECKS" ] || [ "$pass_suites" -lt "$FULL_MIN_SUITES" ] || [ "$fail_suites" -ne 0 ]; then
        echo "test-core.sh: 全量汇总未达下限（${result_checks} checks，PASS 套件 ${pass_suites}，FAIL 套件 ${fail_suites}；要求 checks≥${FULL_MIN_CHECKS}、PASS 套件≥${FULL_MIN_SUITES}）" >&2
        matchsticks_exit_guard_exit 1
    fi

    echo "${COVERAGE_LINE_PREFIX} 退出码 0${COVERAGE_LINE_SUFFIX}"
else

# 单进程回退路径（局部过滤 / MATCHSTICKS_DS_CORE_WORKERS=1 / 非车道化运行器）：拿锁覆盖端口预检到清理结束。
matchsticks_test_port_lock_acquire "test-core.sh"
busy="$(ports_busy)"
if [ -n "$busy" ]; then
    if [ "$PORT_WAIT" -gt 0 ]; then
        echo "test-core.sh: 测试端口被占用，最多等待 ${PORT_WAIT}s（只读探测，不抢占）：" >&2
        echo "$busy" >&2
        waited=0
        quiet=0
        while [ $waited -lt "$PORT_WAIT" ]; do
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
        echo "test-core.sh: UDP 1150/1110 或 TCP 1740 被其他进程占用（如下），DSClient 固定绑定 1150，无法并行：" >&2
        echo "$busy" >&2
        echo "  处置：等占用者结束，或设置 MATCHSTICKS_DS_TEST_PORT_WAIT=<秒数> 让本脚本等待；不得强杀他人进程。" >&2
        exit 3
    fi
fi

CORE_RUN_LOG="$(mktemp "${TMPDIR:-/tmp}/matchsticks-test-core-run.XXXXXX")"
core_now_ms
CORE_RUN_START_MS="$CORE_NOW_MS"
set +e
if [ -n "$EXEC" ]; then
    if [ -n "$CORE_EXTRA_LD_PATH" ]; then
        LD_LIBRARY_PATH="${CORE_EXTRA_LD_PATH}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$EXEC" > "$CORE_RUN_LOG" 2>&1 &
    else
        "$EXEC" > "$CORE_RUN_LOG" 2>&1 &
    fi
else
    swift run DSCoreTests ${CONFIG[@]+"${CONFIG[@]}"} > "$CORE_RUN_LOG" 2>&1 &
fi
CORE_CHILD_PID=$!
wait "$CORE_CHILD_PID"
RC=$?
CORE_CHILD_PID=""
cat "$CORE_RUN_LOG"
cat_rc=$?
if [ "$RC" -eq 0 ] && [ "$cat_rc" -ne 0 ]; then
    RC="$cat_rc"
fi
set -e
core_now_ms
core_emit_metric "dscoretests_run" "$((CORE_NOW_MS - CORE_RUN_START_MS))" || true

COVERAGE_LINE="${COVERAGE_LINE_PREFIX} 退出码 ${RC}${COVERAGE_LINE_SUFFIX}"
if [ "$RC" -ne 0 ]; then
    echo "$COVERAGE_LINE"
    matchsticks_exit_guard_exit "$RC"
fi

# 二进制以 0 退出仍核对结果行、PASS/FAIL 套件行与全量下限，防止空跑或抽样冒充全量（#428）
if ! parse_run_log "$CORE_RUN_LOG"; then
    echo "test-core.sh: DSCoreTests 退出 0，但缺少「<N> checks, <M> failures」结果行（拒绝假绿，#428）" >&2
    matchsticks_exit_guard_exit 1
fi
result_checks="$PARSED_CHECKS"
result_failures="$PARSED_FAILURES"
pass_suites="$PARSED_PASS_SUITES"
fail_suites="$PARSED_FAIL_SUITES"
if [ "$result_failures" != "0" ] || [ "$fail_suites" -ne 0 ]; then
    echo "test-core.sh: 结果行或套件行含失败（${result_checks} checks, ${result_failures} failures，FAIL 套件 ${fail_suites}），按失败处理" >&2
    matchsticks_exit_guard_exit 1
fi

case "$raw_filter" in
    *[![:space:]]*)
        if [ "$pass_suites" -lt 1 ]; then
            echo "test-core.sh: 过滤运行未匹配到任何 PASS 套件（${result_checks} checks, 0 failures），拒绝空跑假绿（#428）" >&2
            matchsticks_exit_guard_exit 1
        fi
        ;;
    *)
        if [ "$result_checks" -lt "$FULL_MIN_CHECKS" ] || [ "$pass_suites" -lt "$FULL_MIN_SUITES" ]; then
            echo "test-core.sh: 全量结果未达下限（${result_checks} checks，PASS 套件 ${pass_suites}；要求 checks≥${FULL_MIN_CHECKS}、PASS 套件≥${FULL_MIN_SUITES}），空跑/抽样不得冒充全量（#428）" >&2
            matchsticks_exit_guard_exit 1
        fi
        ;;
esac

echo "$COVERAGE_LINE"
fi
matchsticks_exit_guard_finish
