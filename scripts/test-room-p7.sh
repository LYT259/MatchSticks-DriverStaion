#!/bin/bash
# ADR-0031 P7 六机联机验证工具（scripts/room-p7）的离线回归入口；可由 validate-all.sh 自动发现。
# 只用固定种子的合成数据：纯离线、不起窗口、不占端口、不连网络、不碰真实机器人，也不读取任何真实证据目录。
#   1) selftest：自检 63 项（六台 20 局正常样本、A–D 全矩阵正例、负例、场景标记边界与计划核对、场景实例范围与脏流顺序、同种子合成可重放、阈值边界、数值独立对照、示例报告三类结果）
#   2) 命令行退出码与报告一致：PASS 0、FAIL 1、INCONCLUSIVE 3、没法分析 2
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
WORK="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-room-p7.XXXXXX")"
matchsticks_exit_guard_install 'rm -rf -- "$WORK"'

if ! command -v python3 >/dev/null 2>&1; then
    echo "test-room-p7：找不到 python3（需要 3.9 或更新版本，只用标准库）" >&2
    exit 1
fi
if ! python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    echo "test-room-p7：python3 版本低于 3.9" >&2
    exit 1
fi

echo "[room-p7] 自检：固定种子合成数据 + 负例 + 数值对照"
python3 scripts/room-p7/room_p7.py selftest --work-dir "$WORK/selftest"

echo "[room-p7] 示例报告与命令行退出码"
python3 scripts/room-p7/room_p7.py demo --out "$WORK/demo" >/dev/null
check_exit() { # $1=说明 $2=期望退出码 $3...=命令
    local what="$1" want="$2"
    shift 2
    local got=0
    "$@" >/dev/null 2>&1 || got=$?
    if [ "$got" != "$want" ]; then
        echo "test-room-p7：${what} 的退出码是 ${got}，期望 ${want}" >&2
        exit 1
    fi
}
check_exit "示例 pass" 0 python3 scripts/room-p7/room_p7.py analyze "$WORK/demo/pass/bundle" --quiet --deterministic
check_exit "示例 fail" 1 python3 scripts/room-p7/room_p7.py analyze "$WORK/demo/fail/bundle" --quiet --deterministic
check_exit "示例 inconclusive" 3 python3 scripts/room-p7/room_p7.py analyze "$WORK/demo/inconclusive/bundle" --quiet --deterministic
check_exit "证据目录不存在" 2 python3 scripts/room-p7/room_p7.py analyze "$WORK/does-not-exist" --quiet
check_exit "完整性核对（未改动）" 0 python3 scripts/room-p7/room_p7.py verify "$WORK/demo/pass/bundle"
printf '%s\n' '{"seq":1,"t":1,"type":"note","text":"x"}' >>"$WORK/demo/fail/bundle/devices/D3/events.jsonl"
check_exit "完整性核对（被改动）" 1 python3 scripts/room-p7/room_p7.py verify "$WORK/demo/fail/bundle"
echo "[room-p7] 通过"
matchsticks_exit_guard_finish
