#!/bin/bash
# 远端执行（由 build-ffi-linux.sh 上传后调用）：在已同步的源码树里构建 DSCoreFFI.so（release），
# 用 gcc 编一个 C 冒烟验证 ABI，最后打印 `SO_PATH=<abs path>` 与 ld 依赖。
# 用法：bash build-ffi-linux.remote.sh <REMOTE_DIR> <SWIFT_BIN> [STATIC_STDLIB=0|1]
set -uo pipefail
REMOTE_DIR="$1"; SWIFT_BIN="$2"; STATIC="${3:-0}"
cd "$REMOTE_DIR" || exit 90
export PATH="$(dirname "$SWIFT_BIN"):$PATH"
export SWIFTPM_CACHE_PATH="$REMOTE_DIR/swiftpm-cache" SWIFTPM_MANIFEST_CACHE=local CLANG_MODULE_CACHE_PATH="$REMOTE_DIR/clang-module-cache"

FLAGS=(-c release --product DSCoreFFI)
[ "$STATIC" = "1" ] && FLAGS+=(-Xswiftc -static-stdlib)
echo "== remote: $SWIFT_BIN build ${FLAGS[*]} =="
"$SWIFT_BIN" build "${FLAGS[@]}" || exit 91

BIN="$("$SWIFT_BIN" build --show-bin-path -c release | tail -1)"
SO="$BIN/libDSCoreFFI.so"
[ -f "$SO" ] || SO="$REMOTE_DIR/.build/release/libDSCoreFFI.so"
[ -f "$SO" ] || { echo "libDSCoreFFI.so not found (bin=$BIN)" >&2; exit 92; }
SYMS="$(nm -D "$SO" | grep -c ' T ds_core_')"
echo "so: $SO ($(stat -c %s "$SO") bytes, $SYMS ds_core_* symbols)"
[ "$SYMS" -ge 10 ] || { echo "too few exported ds_core_* symbols" >&2; exit 93; }

cat > smoke.c <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
typedef void *(*new_fn)(void); typedef int (*cfg_fn)(void *, int, const char *, int); typedef int (*start_fn)(void *);
typedef int (*stop_fn)(void *); typedef int (*beat_fn)(void *); typedef char *(*poll_fn)(void *); typedef void (*fs_fn)(char *); typedef void (*free_fn)(void *);
int main(void) {
  void *h = dlopen(getenv("SO"), RTLD_NOW);
  if (!h) { printf("dlopen: %s\n", dlerror()); return 2; }
  const char *(*ver)(void) = dlsym(h, "ds_core_version"); printf("version=%s\n", ver());
  void *c = ((new_fn)dlsym(h, "ds_core_new"))();
  ((cfg_fn)dlsym(h, "ds_core_configure"))(c, 254, 0, 0);
  ((beat_fn)dlsym(h, "ds_core_heartbeat"))(c);
  int rc = ((start_fn)dlsym(h, "ds_core_start"))(c); printf("start rc=%d\n", rc);
  sleep(1);
  char *s = ((poll_fn)dlsym(h, "ds_core_poll_json"))(c); printf("poll=%.100s…\n", s); ((fs_fn)dlsym(h, "ds_core_free_string"))(s);
  ((stop_fn)dlsym(h, "ds_core_stop"))(c); ((free_fn)dlsym(h, "ds_core_free"))(c); printf("smoke done\n"); return 0;
}
EOF
gcc -o smoke smoke.c -ldl || exit 94
SO="$SO" ./smoke || exit 95
echo "ldd:"; ldd "$SO" | awk '{print "  " $1}' | sort -u
echo "SO_PATH=$SO"
