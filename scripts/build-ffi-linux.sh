#!/bin/bash
# 在实体 Linux 主机上构建 DSCoreFFI（release，-static-stdlib），用 C 冒烟验证 ABI，并把 .so 拷回本机。
# 用法：
#   MATCHSTICKS_DS_LINUX_SSH_HOST=user@host MATCHSTICKS_DS_LINUX_SWIFT_BIN=/abs/swift scripts/build-ffi-linux.sh
# 产物：.build/ffi/linux-<arch>/libDSCoreFFI.so（本机），远端临时目录退出时删除。
# 与 validate-all.sh 的 Linux 阶段同一同步方式：git archive <HEAD>（只含跟踪文件）+ 本机 Sparkle 缓存，
# 避免主机访问 GitHub。
set -uo pipefail
cd "$(dirname "$0")/.."

HOST="${MATCHSTICKS_DS_LINUX_SSH_HOST:-dkc-home}"
SWIFT_BIN="${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-swift}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none "$HOST")
SCP=(scp -q -o BatchMode=yes -o ConnectTimeout=15 -o ProxyCommand=none)
fail() { echo "build-ffi-linux: $*" >&2; exit 1; }

[ -z "$(git status --porcelain)" ] || fail "工作树不干净：git archive 只会打包已提交内容"
HEAD_SHA="$(git rev-parse HEAD)"
echo "== build-ffi-linux: HEAD=$HEAD_SHA host=$HOST =="

REMOTE_DIR="$("${SSH[@]}" 'umask 077 && mktemp -d "${TMPDIR:-/tmp}/matchsticks-driver-staion-ffi.XXXXXX"' 2>&1)" || fail "无法在 $HOST 创建临时目录：$REMOTE_DIR"
case "$REMOTE_DIR" in
    /tmp/matchsticks-driver-staion-ffi.*) ;;
    *) fail "$HOST 的 mktemp 返回了意外路径（拒绝使用）：$REMOTE_DIR" ;;
esac
cleanup() { "${SSH[@]}" "rm -rf -- '$REMOTE_DIR'" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM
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

echo "== 远端构建 libDSCoreFFI.so（release，-static-stdlib）=="
REMOTE_PATH_PREFIX="$("${SSH[@]}" "dirname '$SWIFT_BIN'")"
remote_env="${REMOTE_PATH_PREFIX:+PATH='$REMOTE_PATH_PREFIX':\$PATH }SWIFTPM_CACHE_PATH='$REMOTE_DIR/swiftpm-cache' SWIFTPM_MANIFEST_CACHE=local CLANG_MODULE_CACHE_PATH='$REMOTE_DIR/clang-module-cache'"
"${SSH[@]}" "cd '$REMOTE_DIR' && $remote_env '$SWIFT_BIN' build -c release --product DSCoreFFI -Xswiftc -static-stdlib" || fail "远端 swift build 失败"
"${SSH[@]}" "ls -la '$REMOTE_DIR/.build/release/libDSCoreFFI.so' && nm -D '$REMOTE_DIR/.build/release/libDSCoreFFI.so' | grep -c ' T ds_core_'" || fail "libDSCoreFFI.so 缺失或未导出 ds_core_* 符号"

echo "== 远端 C 冒烟（configure / start / poll / stop）=="
"${SSH[@]}" "cat > '$REMOTE_DIR/smoke.c' <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>
typedef void *(*new_fn)(void); typedef int (*cfg_fn)(void*,int,const char*,int); typedef int (*start_fn)(void*);
typedef int (*stop_fn)(void*); typedef int (*beat_fn)(void*); typedef char* (*poll_fn)(void*); typedef void (*fs_fn)(char*); typedef void (*free_fn)(void*);
int main(void) {
  void *h = dlopen(\"$REMOTE_DIR/.build/release/libDSCoreFFI.so\", RTLD_NOW);
  if (!h) { printf(\"dlopen: %s\n\", dlerror()); return 2; }
  const char* (*ver)(void) = dlsym(h, \"ds_core_version\"); printf(\"version=%s\n\", ver());
  void *c = ((new_fn)dlsym(h, \"ds_core_new\"))();
  ((cfg_fn)dlsym(h, \"ds_core_configure\"))(c, 254, 0, 0);
  ((beat_fn)dlsym(h, \"ds_core_heartbeat\"))(c);
  int rc = ((start_fn)dlsym(h, \"ds_core_start\"))(c); printf(\"start rc=%d\n\", rc);
  sleep(1);
  char *s = ((poll_fn)dlsym(h, \"ds_core_poll_json\"))(c); printf(\"poll=%.120s…\n\", s); ((fs_fn)dlsym(h, \"ds_core_free_string\"))(s);
  ((stop_fn)dlsym(h, \"ds_core_stop\"))(c); ((free_fn)dlsym(h, \"ds_core_free\"))(c); printf(\"done\n\"); return 0;
}
EOF
cd '$REMOTE_DIR' && gcc -o smoke smoke.c -ldl && ./smoke" || fail "远端 C 冒烟失败"

REMOTE_ARCH="$("${SSH[@]}" uname -m)"
OUT_DIR=".build/ffi/linux-$REMOTE_ARCH"
mkdir -p "$OUT_DIR"
"${SCP[@]}" "$HOST:$REMOTE_DIR/.build/release/libDSCoreFFI.so" "$OUT_DIR/libDSCoreFFI.so" || fail "拷回 libDSCoreFFI.so 失败"
"${SSH[@]}" "cd '$REMOTE_DIR/.build/release' && ldd libDSCoreFFI.so 2>/dev/null | awk '{print \$1}' | sort -u" > "$OUT_DIR/ldd.txt" || true
echo "== 完成：$OUT_DIR/libDSCoreFFI.so（$(stat -f %z "$OUT_DIR/libDSCoreFFI.so") bytes）；动态依赖见 $OUT_DIR/ldd.txt =="
cat "$OUT_DIR/ldd.txt"
