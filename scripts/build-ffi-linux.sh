#!/bin/bash
# 在实体 Linux 主机上构建 DSCoreFFI.so（release），用 C 冒烟验证 ABI，并把 .so 拷回本机。
# 用法：
#   MATCHSTICKS_DS_LINUX_SSH_HOST=user@host MATCHSTICKS_DS_LINUX_SWIFT_BIN=/abs/swift scripts/build-ffi-linux.sh
#   可选：DSCORE_FFI_STATIC_STDLIB=1 追加 -static-stdlib（需工具链含 usr/lib/swift_static）
# 产物：.build/ffi/linux-<arch>/libDSCoreFFI.so + ldd.txt（本机）；远端临时目录退出时删除。
# 与 validate-all.sh 的 Linux 阶段同一同步方式：git archive <HEAD>（只含跟踪文件）+ 本机 Sparkle 缓存，
# 避免主机访问 GitHub。远端逻辑在 build-ffi-linux.remote.sh（上传后以参数调用，避免多层转义）。
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh

HOST="${MATCHSTICKS_DS_LINUX_SSH_HOST:-dkc-home}"
SWIFT_BIN="${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-swift}"
STATIC="${DSCORE_FFI_STATIC_STDLIB:-0}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none "$HOST")
SCP=(scp -q -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none)
fail() { echo "build-ffi-linux: $*" >&2; exit 1; }

[ -z "$(git status --porcelain)" ] || fail "工作树不干净：git archive 只会打包已提交内容"
HEAD_SHA="$(git rev-parse HEAD)"
echo "== build-ffi-linux: HEAD=$HEAD_SHA host=$HOST static_stdlib=$STATIC =="

REMOTE_DIR="$("${SSH[@]}" 'umask 077 && mktemp -d "${TMPDIR:-/tmp}/matchsticks-driver-staion-ffi.XXXXXX"' 2>&1)" || fail "无法在 $HOST 创建临时目录：$REMOTE_DIR"
case "$REMOTE_DIR" in
    /tmp/matchsticks-driver-staion-ffi.*) ;;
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

echo "== 远端构建 + C 冒烟（build-ffi-linux.remote.sh）=="
"${SCP[@]}" scripts/build-ffi-linux.remote.sh "$HOST:$REMOTE_DIR/build-ffi-linux.remote.sh" || fail "上传远端脚本失败"
remote_log="$(mktemp "${TMPDIR:-/tmp}/build-ffi-linux.XXXXXX")"
if ! "${SSH[@]}" "bash '$REMOTE_DIR/build-ffi-linux.remote.sh' '$REMOTE_DIR' '$SWIFT_BIN' '$STATIC'" 2>&1 | tee "$remote_log"; then
    fail "远端构建或冒烟失败（完整输出见上）"
fi
REMOTE_SO="$(grep -E '^SO_PATH=' "$remote_log" | tail -1 | cut -d= -f2-)"
[ -n "$REMOTE_SO" ] || fail "远端未报告 SO_PATH"
rm -f "$remote_log"

REMOTE_ARCH="$("${SSH[@]}" uname -m)"
OUT_DIR=".build/ffi/linux-$REMOTE_ARCH"
mkdir -p "$OUT_DIR"
"${SCP[@]}" "$HOST:$REMOTE_SO" "$OUT_DIR/libDSCoreFFI.so" || fail "拷回 libDSCoreFFI.so 失败"
"${SSH[@]}" "ldd '$REMOTE_SO' | awk '{print \$1}' | sort -u" > "$OUT_DIR/ldd.txt" || true
echo "== 完成：$OUT_DIR/libDSCoreFFI.so（$(stat -f %z "$OUT_DIR/libDSCoreFFI.so") bytes）；动态依赖见 $OUT_DIR/ldd.txt =="
cat "$OUT_DIR/ldd.txt"
matchsticks_exit_guard_finish
