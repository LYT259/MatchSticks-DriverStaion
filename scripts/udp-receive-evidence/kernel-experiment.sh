#!/bin/bash
# 编译并运行 udp-bound-if-experiment.c（macOS 内核 UDP 投递 / IP_BOUND_IF 语义对照实验）。
# 只走本机回环、只用两个隔离端口（默认 41550 / 41110，被占就换），不改任何网络配置。
# 用法：bash scripts/udp-receive-evidence/kernel-experiment.sh [应答口替身] [控制口替身]
# 退出码：0 = 全部断言成立；1 = 有断言不成立（内核行为与文件头的结论不符，要回头重审 #544 的排除项）
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/exit-guard.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-udp-exp.XXXXXX")"
cleanup() { rm -rf -- "$WORK"; }
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM

fail() { echo "  ✗ $*" >&2; exit 1; }
[ "$(uname -s)" = "Darwin" ] || fail "这个实验只针对 macOS（XNU）；别的平台没有 IP_BOUND_IF"

P="${1:-41550}"
Q="${2:-41110}"
for port in "$P" "$Q"; do
    if lsof -nP -iUDP:"$port" >/dev/null 2>&1; then
        fail "UDP $port 已被占用，请换一对空闲端口再跑"
    fi
done

clang -O1 -Wall -Wextra -o "$WORK/udpexp" scripts/udp-receive-evidence/udp-bound-if-experiment.c \
    || fail "编译失败"
"$WORK/udpexp" "$P" "$Q" || fail "有断言不成立，见上面的 FAIL 行"
matchsticks_exit_guard_finish
