#!/bin/bash
# 单页像素对照（不启动 Tauri）：用 WKWebView 直接给 Vite 开发页截图，再和 SwiftUI 基准图逐像素比较。
# 用法：scripts/ui-page-check.sh <page> <state> [light|dark]
#   page: operation setup joysticks mac robot camera messages permissions settings
#   state: disconnected connected enabled estop practice
#   环境变量：MDS_VITE_PORT（默认 5179，并行时各用一个端口）、MDS_SNAP_DIR（默认 .build/ui-snap）
# 输出：整图差异比例 + 内容区（状态栏以下、安全栏以上）的差值统计；diff 图在 $MDS_SNAP_DIR-diff/。
set -uo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
PAGE="${1:?usage: ui-page-check.sh <page> <state> [light|dark]}"
STATE="${2:?state}"
APPEARANCE="${3:-light}"
PORT="${MDS_VITE_PORT:-5179}"
mkdir -p "${MDS_SNAP_DIR:-.build/ui-snap}" .build
OUT_DIR="$(cd "${MDS_SNAP_DIR:-.build/ui-snap}" && pwd)"
if [ ! -x .build/web-snapshot ] || [ scripts/web-snapshot.swift -nt .build/web-snapshot ]; then
  swiftc -O -o .build/web-snapshot scripts/web-snapshot.swift 2>/dev/null || exit 1
fi
if ! curl -s "http://localhost:$PORT/" > /dev/null; then
  # Detach the dev server completely (own subshell, no inherited stdio) so callers' pipes close when the check ends.
  ( cd app && exec nohup npx vite --config web/vite.config.ts --port "$PORT" --strictPort > "$OUT_DIR/vite-$PORT.log" 2>&1 < /dev/null & )
  for _ in $(seq 1 80); do curl -s "http://localhost:$PORT/" > /dev/null && break; sleep 0.5; done
fi
SYSTEM="light"; [ "$(defaults read -g AppleInterfaceStyle 2>/dev/null)" = "Dark" ] && SYSTEM="dark"
NAME="$PAGE-$STATE-$APPEARANCE"
.build/web-snapshot "http://localhost:$PORT/?reference=1&system=$SYSTEM" "$OUT_DIR/$NAME@2x.png" "$PAGE" "$STATE" "$APPEARANCE" || exit 1
.build/ui-diff .build/ui-reference "$OUT_DIR" "$OUT_DIR-diff" 24 2>&1 | grep -E "^[ +]*[0-9.]+%  $NAME" 
echo "content area: $(.build/ui-probe stat ".build/ui-reference/$NAME@2x.png" "$OUT_DIR/$NAME@2x.png" 197 138 903 478)"
