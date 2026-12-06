#!/bin/bash
# 远端执行（由 build-app-linux.sh 上传后调用）：在已同步并已产出 libDSCoreFFI.so 的源码树里构建 Tauri 壳（debug），
# 并在 xvfb 里用 MDS_SMOKE 做 Rust → Swift 核心的冒烟；若 roboRIO 模拟器能在 Linux 编译，则先起模拟器做端到端。
# 用法：bash build-app-linux.remote.sh <REMOTE_DIR> <SWIFT_BIN> <SO_PATH>
set -uo pipefail
REMOTE_DIR="$1"; SWIFT_BIN="$2"; SO_PATH="$3"
PREFIX="$HOME/.local"
export PATH="$PREFIX/bin:$PREFIX/node/bin:$HOME/.cargo/bin:$(dirname "$SWIFT_BIN"):$PATH"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
TOOLCHAIN_USR="$(cd "$(dirname "$SWIFT_BIN")/.." && pwd)"
export LD_LIBRARY_PATH="$(dirname "$SO_PATH"):$TOOLCHAIN_USR/lib/swift/linux:${LD_LIBRARY_PATH:-}"
cd "$REMOTE_DIR" || exit 90
export SWIFTPM_CACHE_PATH="$REMOTE_DIR/swiftpm-cache" SWIFTPM_MANIFEST_CACHE=local CLANG_MODULE_CACHE_PATH="$REMOTE_DIR/clang-module-cache"
export npm_config_registry=https://registry.npmmirror.com
# /tmp 是 3.6 GB 的 tmpfs，Tauri debug 构建的 target/ 会把它撑爆（2026-11-29 实测 Disk quota exceeded）；
# 放到根分区的持久目录，后续构建还能复用增量缓存。
export CARGO_TARGET_DIR="$HOME/.cache/matchsticks-driver-staion/cargo-target"
mkdir -p "$CARGO_TARGET_DIR"

echo "== remote: toolchains =="
echo "cargo $(cargo --version) | node $(node --version) | npm $(npm --version)"
pkg-config --modversion libudev webkit2gtk-4.1 libsoup-3.0 | tr '\n' ' '; echo

echo "== remote: roboRIO simulator on Linux（可选，用于端到端）=="
SIM_BIN=""
if "$SWIFT_BIN" build -c release --product MatchSticksDriverStaionSim > "$REMOTE_DIR/sim-build.log" 2>&1; then
    SIM_BIN="$("$SWIFT_BIN" build --show-bin-path -c release | tail -1)/MatchSticksDriverStaionSim"
    echo "simulator: $SIM_BIN"
else
    echo "simulator does not build on Linux (expected: it is a macOS app) — smoke will run without a robot"
fi

echo "== remote: npm ci + web build =="
cd "$REMOTE_DIR/app" || exit 91
npm ci --no-audit --no-fund 2>&1 | tail -3 || { echo "npm ci failed"; exit 92; }
npm run build 2>&1 | tail -4 || { echo "web build failed"; exit 93; }

echo "== remote: cargo build (debug) =="
cd "$REMOTE_DIR/app/src-tauri" || exit 94
# 与 `tauri build` 一致：带 tauri/custom-protocol 才会把打包后的页面嵌进可执行文件（否则窗口去连开发服务器）。
# 冒烟会断言页面在严格 CSP 下加载，所以这里必须是嵌入页面的那种构建。
#
# 构建失败必须在这里停下。CARGO_TARGET_DIR 是持久缓存，里面躺着上一次构建的可执行文件：不检查退出码就往下走，
# 等于拿旧的二进制冒充本次产物，冒烟照样通过（2026-12-06 实测过一次这样的假绿灯）。源码每次都在新的临时目录里，
# cargo 每次都会重新产出这个可执行文件；拿不到新产出的，同样按失败处理。
: > "$REMOTE_DIR/.cargo-build-started"
DSCORE_FFI_DIR="$(dirname "$SO_PATH")" cargo build --features tauri/custom-protocol 2>&1 | tail -25 \
    || { echo "cargo build failed (exit $?)"; exit 94; }
APP="$CARGO_TARGET_DIR/debug/matchsticks-driver-station"
[ -x "$APP" ] || { echo "app binary missing"; exit 95; }
if [ "$REMOTE_DIR/.cargo-build-started" -nt "$APP" ]; then
    echo "app binary is stale: it was not produced by this build ($APP)"
    exit 95
fi
ldd "$APP" | grep -E 'not found|DSCoreFFI|swiftCore' | head -5

echo "== remote: MDS_SMOKE under xvfb =="
SIM_PID=""
if [ -n "$SIM_BIN" ]; then "$SIM_BIN" > "$REMOTE_DIR/sim.log" 2>&1 & SIM_PID=$!; sleep 2; fi
set +e
SMOKE_MODE=core; [ -n "$SIM_BIN" ] && SMOKE_MODE=robot
xvfb-run -a -s "-screen 0 1280x800x24" env MDS_SMOKE="$SMOKE_MODE" "$APP" > "$REMOTE_DIR/smoke.log" 2>&1
RC=$?
set -e
[ -n "$SIM_PID" ] && kill "$SIM_PID" 2>/dev/null
grep -E 'MDS_SMOKE|gamepads|panicked|error' "$REMOTE_DIR/smoke.log" | head -30
[ $RC -eq 0 ] || { echo "smoke exit $RC"; exit 96; }
echo "APP_PATH=$APP"
