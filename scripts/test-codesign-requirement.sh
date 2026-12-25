#!/bin/bash
# scripts/test-codesign-requirement.sh — 验证 ad-hoc 签名的外层 DR 稳定且跨构建可互验，嵌套代码签名不被破坏。
# 不启动 App、不访问网络、不修改钥匙串与 TCC；全部产物在 .build 内临时目录，退出自动清理。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

BUILD_DIR=".build/codesign-requirement-test"
matchsticks_exit_guard_install 'rm -rf "$BUILD_DIR"'
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok $pass - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; }
check() { if [ "$2" = "0" ]; then ok "$1"; else bad "$1"; fi }

if grep -Fq 'scripts/sign-app.sh' scripts/build-app.sh; then check "build-app.sh 调用统一的 sign-app.sh" 0; else check "build-app.sh 调用统一的 sign-app.sh" 1; fi

if grep -Fq 'scripts/sign-app.sh' scripts/test-update.sh; then check "test-update.sh 测试副本重签也调用 sign-app.sh 保持 DR 一致" 0; else check "test-update.sh 测试副本重签也调用 sign-app.sh 保持 DR 一致" 1; fi

if [ ! -f scripts/sign-app.sh ]; then
  bad "缺少 scripts/sign-app.sh"
  matchsticks_exit_guard_exit 1
fi

cat > "$BUILD_DIR/Helper.swift" <<'EOF'
print("helper")
EOF

cat > "$BUILD_DIR/cross-dr-check.swift" <<'EOF'
import Security
import Foundation

let args = CommandLine.arguments
guard args.count == 3 else { exit(2) }
let urlA = URL(fileURLWithPath: args[1])
let urlB = URL(fileURLWithPath: args[2])
var codeA: SecStaticCode?
var codeB: SecStaticCode?
guard SecStaticCodeCreateWithPath(urlA as CFURL, [], &codeA) == errSecSuccess,
      SecStaticCodeCreateWithPath(urlB as CFURL, [], &codeB) == errSecSuccess,
      let staticA = codeA, let staticB = codeB else {
    print("failed to load SecStaticCode")
    exit(1)
}
var reqA: SecRequirement?
var reqB: SecRequirement?
guard SecCodeCopyDesignatedRequirement(staticA, [], &reqA) == errSecSuccess,
      SecCodeCopyDesignatedRequirement(staticB, [], &reqB) == errSecSuccess,
      let requirementA = reqA, let requirementB = reqB else {
    print("failed to copy designated requirement")
    exit(1)
}
let flags = SecCSFlags(rawValue: 1 << 10)
let rAB = SecStaticCodeCheckValidity(staticB, flags, requirementA)
let rBA = SecStaticCodeCheckValidity(staticA, flags, requirementB)
print("B against A DR: \(rAB), A against B DR: \(rBA)")
exit(rAB == 0 && rBA == 0 ? 0 : 1)
EOF
swiftc "$BUILD_DIR/cross-dr-check.swift" -o "$BUILD_DIR/cross-dr-check"

make_app() {
  local dir="$1" marker="$2"
  local app="$BUILD_DIR/$dir.app"
  mkdir -p "$app/Contents/MacOS"
  cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>org.ghfrc.driverstation</string>
  <key>CFBundleExecutable</key><string>mainbin</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1.0</string>
</dict>
</plist>
EOF
  printf 'print("%s main")\n' "$marker" > "$BUILD_DIR/$dir-main.swift"
  swiftc "$BUILD_DIR/$dir-main.swift" -o "$app/Contents/MacOS/mainbin"
  cp "$BUILD_DIR/Helper.swift" "$app/Contents/MacOS/helper-src.swift"
  swiftc "$app/Contents/MacOS/helper-src.swift" -o "$app/Contents/MacOS/helper"
  rm "$app/Contents/MacOS/helper-src.swift"
  codesign --force -s - "$app/Contents/MacOS/helper" >/dev/null 2>&1
}

make_app buildA one
make_app buildB two
chmod +x scripts/sign-app.sh 2>/dev/null || true

for pair in buildA buildB; do
  APP="$BUILD_DIR/$pair.app"
  if bash scripts/sign-app.sh "$APP" >/dev/null 2>&1; then
    ok "$pair sign-app.sh 退出码为 0"
  else
    bad "$pair sign-app.sh 非零退出"
  fi

  if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then check "$pair codesign --verify --deep --strict 通过" 0; else check "$pair codesign --verify --deep --strict 通过" 1; fi

  DR=$(codesign -d -r- "$APP" 2>&1 | grep 'designated =>' || true)
  if [ "$DR" = 'designated => identifier "org.ghfrc.driverstation"' ]; then
    ok "$pair 外层 DR 固定为 identifier"
  else
    bad "$pair 外层 DR 非预期：$DR"
  fi

  H_DR=$(codesign -d -r- "$APP/Contents/MacOS/helper" 2>&1 | grep 'designated =>' || true)
  case "$H_DR" in
    '') bad "$pair 嵌套 helper 缺少有效签名要求" ;;
    *'identifier "org.ghfrc.driverstation"'*) bad "$pair 嵌套 helper 被错误写上主包 DR：${H_DR}" ;;
    *) ok "$pair 嵌套 helper 保持独立签名要求" ;;
  esac
done

CD_A=$(codesign -dv --verbose=4 "$BUILD_DIR/buildA.app" 2>&1 | sed -n 's/^CDHash=//p' || true)
CD_B=$(codesign -dv --verbose=4 "$BUILD_DIR/buildB.app" 2>&1 | sed -n 's/^CDHash=//p' || true)
if [ -n "$CD_A" ] && [ "$CD_A" != "$CD_B" ]; then
  ok "两个测试包确实拥有不同 cdhash（非同一构建互验）"
else
  bad "测试夹具 cdhash 未区分开：$CD_A vs $CD_B"
fi

if "$BUILD_DIR/cross-dr-check" "$BUILD_DIR/buildA.app" "$BUILD_DIR/buildB.app"; then
  ok "不同构建的二进制互相满足对方外层 DR（TCC csreq 与 Sparkle 跨包校验匹配）"
else
  bad "不同构建的二进制外层 DR 互验失败"
fi

echo "codesign-requirement: passed=${pass} failed=${fail}"
if [ "${fail}" -ne 0 ]; then
  matchsticks_exit_guard_exit 1
fi
matchsticks_exit_guard_finish
