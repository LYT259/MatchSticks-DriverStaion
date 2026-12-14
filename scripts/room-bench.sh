#!/bin/bash
# scripts/room-bench.sh — 联机练习房间第 5 步 5A：本机多实例模拟器联测（docs/bench-checklist.md 第 2P 节 2P-1）。
#
# 起一份编排器、4 个互相隔离的 DS 实例和各自的 MatchSticksDriverStaionSim（真实进程、真实的 UDP / TCP 回环链路），
# 按 2P-1 逐项落检查，把原始证据写进指定目录，最后复核进程与端口都已经释放。
#
# 不进 validate-all.sh：文件名不以 test- 开头，不会被自动发现。这是按需运行的台架驱动，不是合入门禁——
# 一轮十分钟上下，依赖真实时间。机器人链路与房间端口都取自一段隔离端口段（默认 21400 起），
# 不占正式端口 1110 / 1150 / 1740 / 19795，可以和别的会话的验证并行。
# 全程无窗口、无声音：实例是不带界面的后台进程，模拟器关掉了摄像头通道；静音与落屏两个变量照常导出。
#
# 用法：scripts/room-bench.sh --out <证据目录> [--sha <待验 SHA>] [--port-base <起始端口>] [--clean-rounds <局数>]
# 环境：
#   DEVELOPER_DIR                  macOS 上完整 Xcode 的路径（未设时默认 /Applications/Xcode.app）
#   MATCHSTICKS_DS_TEST_PORT_WAIT  另一份 room-bench 正在跑时最多等待的秒数（默认 0 = 冲突即退出）。不得强杀他人进程。
# 证据目录必须是新的或空的：不覆盖旧证据。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/port-lock.sh

OUT=""
SHA=""
PORT_BASE="21400"
CLEAN_ROUNDS="3"
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="${2:-}"; shift 2 ;;
        --sha) SHA="${2:-}"; shift 2 ;;
        --port-base) PORT_BASE="${2:-}"; shift 2 ;;
        --clean-rounds) CLEAN_ROUNDS="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
        *) echo "room-bench.sh: 未知参数：${1}（可用：--out、--sha、--port-base、--clean-rounds）" >&2; exit 2 ;;
    esac
done
[ -n "${OUT}" ] || { echo "room-bench.sh: 需要 --out <证据目录>" >&2; exit 2; }
case "${PORT_BASE}" in ''|*[!0-9]*) echo "room-bench.sh: --port-base 必须是整数（得到：${PORT_BASE}）" >&2; exit 2 ;; esac
case "${CLEAN_ROUNDS}" in ''|*[!0-9]*) echo "room-bench.sh: --clean-rounds 必须是整数（得到：${CLEAN_ROUNDS}）" >&2; exit 2 ;; esac
[ -d "$(dirname "${OUT}")" ] || { echo "room-bench.sh: 证据目录的上级目录不存在：$(dirname "${OUT}")" >&2; exit 2; }
OUT="$(cd "$(dirname "${OUT}")" && pwd)/$(basename "${OUT}")"
if [ -e "${OUT}" ] && [ -n "$(ls -A "${OUT}" 2>/dev/null)" ]; then
    echo "room-bench.sh: 证据目录不是空的，不覆盖旧证据：${OUT}" >&2
    exit 2
fi
mkdir -p "${OUT}"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
# 全程静音；本驱动不开窗口，落屏变量照常导出给全部子进程
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
PORT_WAIT="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}"

cleanup() {
    matchsticks_test_port_lock_release
}
trap cleanup EXIT
trap 'exit 130' INT TERM
# 与别的 room-bench 互斥：端口段固定，两份同时跑会撞端口
matchsticks_test_port_lock_acquire "room-bench.sh" "/tmp/matchsticks-driver-staion-room-bench.lock"

echo "== room-bench.sh [$(uname -s)] =="
[ -n "${SHA}" ] || SHA="$(git rev-parse HEAD)"
git rev-parse --verify --quiet "${SHA}^{commit}" >/dev/null \
    || { echo "room-bench.sh: ${SHA} 不是本仓库的提交" >&2; exit 2; }

# 环境与被测的树留证
{
    sw_vers 2>/dev/null || true
    uname -a
} > "${OUT}/host.txt"
if [ "$(uname -s)" = "Darwin" ]; then
    system_profiler SPDisplaysDataType > "${OUT}/displays.txt" 2>/dev/null || true
fi
{
    echo "待验 SHA：${SHA}"
    echo "工作树 HEAD：$(git rev-parse HEAD)（分支 $(git rev-parse --abbrev-ref HEAD)）"
    echo "工作树状态（空 = 干净）："
    git status --porcelain
    echo "产品源码相对待验 SHA 的差异（Sources/ 与 app/；空 = 产品代码与待验 SHA 一致）："
    git diff --stat "${SHA}" HEAD -- Sources app | tail -n +1
    echo "其余差异（测试驱动、清单）："
    git diff --stat "${SHA}" HEAD -- Package.swift Tests | tail -n +1
} > "${OUT}/tree.txt"
if git diff --quiet "${SHA}" HEAD -- Sources app; then
    echo "产品源码与待验 SHA ${SHA} 一致"
else
    echo "room-bench.sh: 工作树的产品源码（Sources/、app/）与待验 SHA ${SHA} 不一致，见 tree.txt" >&2
    exit 2
fi

swift build --product MatchSticksDriverStaionSim
swift build --product DSCoreRoomBench
BIN="$(swift build --show-bin-path | tail -1)"
[ -x "${BIN}/MatchSticksDriverStaionSim" ] || { echo "room-bench.sh: 没有产出模拟器" >&2; exit 1; }
[ -x "${BIN}/DSCoreRoomBench" ] || { echo "room-bench.sh: 没有产出 DSCoreRoomBench" >&2; exit 1; }

set +e
"${BIN}/DSCoreRoomBench" run --out "${OUT}" --sim "${BIN}/MatchSticksDriverStaionSim" --sha "${SHA}" \
    --port-base "${PORT_BASE}" --clean-rounds "${CLEAN_ROUNDS}"
RC=$?
set -e

# 编排器退出后不该还有它的子进程。只认命令行里带着本次证据目录的进程（实例的 --config、模拟器的 --stats-file 都带着它）。
leftover="$(pgrep -f -- "${OUT}/" 2>/dev/null || true)"
if [ -n "${leftover}" ]; then
    echo "room-bench.sh: 编排器退出后还有进程带着本次证据目录，按 pid 结束它们：${leftover}" >&2
    for pid in ${leftover}; do kill -TERM "${pid}" 2>/dev/null || true; done
    waited=0
    while [ "${waited}" -lt 30 ] && [ -n "$(pgrep -f -- "${OUT}/" 2>/dev/null || true)" ]; do
        sleep 0.1; waited=$((waited + 1))
    done
    for pid in $(pgrep -f -- "${OUT}/" 2>/dev/null || true); do kill -KILL "${pid}" 2>/dev/null || true; done
    RC=1
fi
# 独立于编排器自己的复核：规划过的每个端口此刻都不该有人占着
if [ -f "${OUT}/ports.json" ] && command -v lsof >/dev/null 2>&1; then
    for port in $(grep -oE '"(room|relay|control|response|tcp)" : [0-9]+' "${OUT}/ports.json" | grep -oE '[0-9]+'); do
        holders="$(lsof -nP "-iTCP:${port}" "-iUDP:${port}" 2>/dev/null | tail -n +2 || true)"
        if [ -n "${holders}" ]; then
            echo "room-bench.sh: 规划端口 ${port} 仍被占用：" >&2
            echo "${holders}" >&2
            RC=1
        fi
    done
fi
echo
echo "== room-bench.sh 退出码 ${RC}（证据目录：${OUT}）=="
exit "${RC}"
