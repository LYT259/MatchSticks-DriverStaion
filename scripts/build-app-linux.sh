#!/bin/bash
# 在实体 Linux 主机上构建 Tauri 壳（debug）并跑 MDS_SMOKE 冒烟（xvfb），可选连本机模拟器做端到端。
# 用法：
#   MATCHSTICKS_DS_LINUX_SSH_HOST=user@host MATCHSTICKS_DS_LINUX_SWIFT_BIN=/abs/swift scripts/build-app-linux.sh
# 前置：主机已跑过 scripts/setup-linux-host.remote.sh（cargo / node / libudev shim）。
# 流程：与 build-ffi-linux.sh 同一同步方式 → 先跑 build-ffi-linux.remote.sh 产出 libDSCoreFFI.so →
#       再跑 build-app-linux.remote.sh（npm ci + web build + cargo build + xvfb 冒烟）。远端临时目录退出时删除。
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh

HOST="${MATCHSTICKS_DS_LINUX_SSH_HOST:-dkc-home}"
SWIFT_BIN="${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-swift}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none "$HOST")
SCP=(scp -q -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none)
fail() { echo "build-app-linux: $*" >&2; exit 1; }

[ -z "$(git status --porcelain)" ] || fail "工作树不干净：git archive 只会打包已提交内容"
HEAD_SHA="$(git rev-parse HEAD)"
echo "== build-app-linux: HEAD=$HEAD_SHA host=$HOST =="

REMOTE_DIR="$("${SSH[@]}" 'umask 077 && mktemp -d "${TMPDIR:-/tmp}/matchsticks-driver-staion-app.XXXXXX"' 2>&1)" || fail "无法在 $HOST 创建临时目录：$REMOTE_DIR"
case "$REMOTE_DIR" in
    /tmp/matchsticks-driver-staion-app.*) ;;
    *) fail "$HOST 的 mktemp 返回了意外路径（拒绝使用）：$REMOTE_DIR" ;;
esac
cleanup() { "${SSH[@]}" "rm -rf -- '$REMOTE_DIR'" >/dev/null 2>&1 || true; }
matchsticks_exit_guard_install cleanup
trap cleanup INT TERM
echo "远端临时目录：$HOST:${REMOTE_DIR}（退出时删除）"

"${SSH[@]}" "mkdir -p '$REMOTE_DIR/.build/checkouts' '$REMOTE_DIR/.build/artifacts'" || fail "远端建目录失败"
git archive --format=tar "$HEAD_SHA" | "${SSH[@]}" "tar -xf - -C '$REMOTE_DIR'"
archive_status=("${PIPESTATUS[@]}")
[ "${archive_status[0]}" = "0" ] && [ "${archive_status[1]}" = "0" ] || fail "git archive / 远端解包失败（退出码 ${archive_status[*]}）"

if [ -d .build/checkouts/Sparkle ] && [ -d .build/artifacts/sparkle ] && [ -f .build/workspace-state.json ]; then
    echo "复制本机 Sparkle 缓存到远端…"
    "${SCP[@]}" -r .build/checkouts/Sparkle "$HOST:$REMOTE_DIR/.build/checkouts/" || fail "Sparkle 检出复制失败"
    "${SCP[@]}" -r .build/artifacts/sparkle "$HOST:$REMOTE_DIR/.build/artifacts/" || fail "Sparkle artifact 复制失败"
    "${SCP[@]}" .build/workspace-state.json "$HOST:$REMOTE_DIR/.build/workspace-state.json" || fail "workspace-state 复制失败"
    "${SSH[@]}" "python3 -c \"import json; p='$REMOTE_DIR/.build/workspace-state.json'; d=json.load(open(p)); [a.update(path='$REMOTE_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework') for a in d['object']['artifacts']]; json.dump(d,open(p,'w'))\"" || fail "workspace-state 路径更新失败"
else
    echo "本机无 Sparkle 缓存，远端需自行解析依赖（可能访问 GitHub）"
fi

"${SCP[@]}" scripts/build-ffi-linux.remote.sh scripts/build-app-linux.remote.sh "$HOST:$REMOTE_DIR/" || fail "上传远端脚本失败"

echo "== [1/2] DSCoreFFI.so（build-ffi-linux.remote.sh）=="
ffi_log="$(mktemp "${TMPDIR:-/tmp}/build-app-linux-ffi.XXXXXX")"
"${SSH[@]}" "bash '$REMOTE_DIR/build-ffi-linux.remote.sh' '$REMOTE_DIR' '$SWIFT_BIN' 0" 2>&1 | tee "$ffi_log" | grep -E '^==|^so:|version=|start rc|poll=|smoke done|error|Error|Fatal' || true
SO_PATH="$(grep -E '^SO_PATH=' "$ffi_log" | tail -1 | cut -d= -f2-)"
[ -n "$SO_PATH" ] || { echo "--- FFI 阶段输出 ---"; tail -30 "$ffi_log"; rm -f "$ffi_log"; fail "FFI 阶段失败（无 SO_PATH）"; }
rm -f "$ffi_log"
echo "so: $SO_PATH"

echo "== [2/2] Tauri 壳（build-app-linux.remote.sh）=="
app_log="$(mktemp "${TMPDIR:-/tmp}/build-app-linux-app.XXXXXX")"
if ! "${SSH[@]}" "bash '$REMOTE_DIR/build-app-linux.remote.sh' '$REMOTE_DIR' '$SWIFT_BIN' '$SO_PATH'" 2>&1 | tee "$app_log"; then
    echo "--- app 阶段输出（尾部）---"; tail -60 "$app_log"; rm -f "$app_log"; fail "Tauri 壳构建或冒烟失败"
fi
rm -f "$app_log"
echo "== 完成：Tauri 壳在实体 Linux 主机上构建并通过冒烟（产物在远端临时目录，已随清理删除）=="
matchsticks_exit_guard_finish
