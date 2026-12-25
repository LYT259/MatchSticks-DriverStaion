#!/bin/bash
# scripts/sign-app.sh — 为 .app 做 ad-hoc 签名并固定外层 Designated Requirement 为 bundle identifier。
# 先 --deep 签好嵌套代码（各自保留独立 DR），再不 --deep 单独重签外层，避免嵌套 helper 继承主包 identifier DR。
set -euo pipefail

APP_INPUT="${1:-}"
if [ -z "$APP_INPUT" ] || [ ! -d "$APP_INPUT" ] || [ ! -f "$APP_INPUT/Contents/Info.plist" ]; then
    echo "用法: scripts/sign-app.sh <MatchSticks Driver Station.app 路径>" >&2
    exit 2
fi

APP="$(cd "$(dirname "$APP_INPUT")" && pwd)/$(basename "$APP_INPUT")"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")"
if [ -z "${BUNDLE_ID}" ]; then
    echo "  ✗ ${APP} 的 Info.plist 缺少 CFBundleIdentifier，拒绝签名" >&2
    exit 1
fi

codesign --force --deep -s - "${APP}"
codesign --force -s - --identifier "${BUNDLE_ID}" -r="designated => identifier \"${BUNDLE_ID}\"" "${APP}"

# --deep --strict：连同嵌套可执行文件（MatchSticksDriverStaionSim / CLI）一起做资源密封校验；
# 打包红线「签名损坏=只剩 xattr 终端路的死胡同」依赖这道门禁真正兜住嵌套代码
codesign --verify --deep --strict --verbose=2 "${APP}" >/dev/null

DR_LINE="$(codesign -d -r- "${APP}" 2>&1 | grep 'designated =>' || true)"
EXPECTED_DR="designated => identifier \"${BUNDLE_ID}\""
if [ "${DR_LINE}" != "${EXPECTED_DR}" ]; then
    echo "  ✗ 外层 Designated Requirement 不符合预期：期望 [${EXPECTED_DR}]，实际 [${DR_LINE}]" >&2
    exit 1
fi

echo "  ✓ 签名校验通过（deep+strict，含嵌套可执行文件；外层 DR = ${EXPECTED_DR}）"
