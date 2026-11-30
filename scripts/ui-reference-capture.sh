#!/bin/bash
# Tauri 壳的像素对照截图：启动 Vite 开发服务器与调试版应用（MDS_REFERENCE=<out>），等待应用写 .done，清理。
# 用法：scripts/ui-reference-capture.sh <outDir>
# 前置：swift build --product DSCoreFFI（.build/debug/libDSCoreFFI.dylib）、app/src-tauri 已 cargo build。
# 窗口会钉在内建屏原点（无边框、置顶），截图期间不要动那块屏幕。
set -uo pipefail
cd "$(dirname "$0")/.."
OUT="${1:?usage: ui-reference-capture.sh <outDir>}"
mkdir -p "$OUT" && rm -f "$OUT"/*.png "$OUT/.done"
cd app
(npm run dev > "$OLDPWD/.build/ui-capture-vite.log" 2>&1 &)
sleep 4
DSCORE_FFI_DIR="$(cd .. && pwd)/.build/debug" MDS_REFERENCE="$OLDPWD/$OUT" ./src-tauri/target/debug/matchsticks-driver-station > "$OLDPWD/.build/ui-capture-app.log" 2>&1 &
APP_PID=$!
for _ in $(seq 1 120); do
  [ -f "$OLDPWD/$OUT/.done" ] && break
  kill -0 $APP_PID 2>/dev/null || break
  sleep 1
done
kill $APP_PID 2>/dev/null
pkill -f "$PWD/node_modules/.bin/vite" 2>/dev/null
sleep 1
if [ -f "$OLDPWD/$OUT/.done" ]; then
  echo "captured $(ls "$OLDPWD/$OUT"/*.png 2>/dev/null | wc -l | tr -d ' ') images → $OUT"
else
  echo "ui-reference-capture: app did not finish (see .build/ui-capture-app.log)"; tail -5 "$OLDPWD/.build/ui-capture-app.log"; exit 1
fi
