#!/bin/bash
# Tauri 壳的像素对照截图：启动 Vite 开发服务器与调试版应用（MDS_REFERENCE=<out>），应用逐帧写 .ready-<name>，
# 本脚本按窗口号截应用窗口（screencapture -l，不受其他窗口遮挡影响）并写 .captured-<name> 应答；应用写 .done 后清理。
# 用法：scripts/ui-reference-capture.sh <outDir>      （环境变量 MDS_REFERENCE_FILTER=<名字前缀> 可只截一部分）
# 前置：swift build --product DSCoreFFI（.build/debug/libDSCoreFFI.dylib）、app/src-tauri 已 cargo build。
# 窗口钉在内建屏原点（无边框；探测不到内建屏时落到主显示器）。
set -uo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
OUT="${1:?usage: ui-reference-capture.sh <outDir>}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
rm -f "$OUT"/*.png "$OUT"/.[a-z]*
cd app
(npm run dev > "$OUT/../ui-capture-vite.log" 2>&1 &)
sleep 4
DSCORE_FFI_DIR="$(cd .. && pwd)/.build/debug" MDS_REFERENCE="$OUT" ./src-tauri/target/debug/matchsticks-driver-station > "$OUT/../ui-capture-app.log" 2>&1 &
APP_PID=$!
FINISHED=0
for _ in $(seq 1 600); do
  if [ -f "$OUT/.done" ]; then FINISHED=1; break; fi
  kill -0 $APP_PID 2>/dev/null || break
  if [ -f "$OUT/.window-id" ]; then
    for ready in "$OUT"/.ready-*; do
      [ -f "$ready" ] || continue
      name="${ready##*/.ready-}"
      [ -f "$OUT/$name@2x.png" ] && continue
      if screencapture -x -o -l "$(cat "$OUT/.window-id")" "$OUT/$name@2x.png" 2>/dev/null; then
        touch "$OUT/.captured-$name"
      else
        echo "ui-reference-capture: screencapture failed for $name" >&2
        rm -f "$OUT/$name@2x.png"
        touch "$OUT/.captured-$name"
      fi
    done
  fi
  sleep 0.05
done
kill $APP_PID 2>/dev/null
pkill -f "$PWD/node_modules/.bin/vite" 2>/dev/null
sleep 1
rm -f "$OUT"/.[a-z]*
if [ "$FINISHED" = 1 ]; then
  echo "captured $(ls "$OUT"/*.png 2>/dev/null | wc -l | tr -d ' ') images → $OUT"
else
  echo "ui-reference-capture: app did not finish (see $OUT/../ui-capture-app.log)"; tail -5 "$OUT/../ui-capture-app.log"; exit 1
fi
