#!/bin/bash
# MatchSticks Driver Station 打包：universal .app + ad-hoc 签名 + DMG + SHA256
# 用法：scripts/build-app.sh [版本号，默认 0.1.0] [--app-only] [--host-arch-only]
#   默认保持原行为：universal .app + ad-hoc 签名 + DMG + SHA256。
#   --app-only（或 MATCHSTICKS_APP_ONLY=1）只产 .app 并跳过 DMG/stage/SHA256，供不需要 DMG 的测试副本使用。
#   --host-arch-only（或 MATCHSTICKS_HOST_ARCH_ONLY=1）仅编当前宿主架构，供本机回归副本减半编译与发热（ADR-0035）；
#   默认发布打包与 test-e2e.sh 保持 universal（arm64 + x86_64）。
#   SwiftPM 每次照常执行增量构建（只指定进包的 3 个 product，不连带编测试与台架 target，也绝不跳过编译检查）；
#   图标 icns/Assets.car 是本工作树 .build 内按输入内容哈希 + 工具链/系统版本缓存的纯派生产物，
#   命中前核对 SHA256，装入 .app 前后仍跑完整 assetutil 深色变体硬门与 sign-app.sh 重签 + codesign 深校验。
# 依赖：Xcode（DEVELOPER_DIR 指向完整 Xcode，SPM 宏需要）；打包红线见可行性研究报告 §5.5
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi

VERSION=""
APP_ONLY="${MATCHSTICKS_APP_ONLY:-0}"
case "$APP_ONLY" in
    1|true) APP_ONLY=1 ;;
    *) APP_ONLY=0 ;;
esac
HOST_ARCH_ONLY="${MATCHSTICKS_HOST_ARCH_ONLY:-0}"
case "$HOST_ARCH_ONLY" in
    1|true) HOST_ARCH_ONLY=1 ;;
    *) HOST_ARCH_ONLY=0 ;;
esac
for arg in "$@"; do
    case "$arg" in
        --app-only|--no-dmg) APP_ONLY=1 ;;
        --host-arch-only) HOST_ARCH_ONLY=1 ;;
        -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
        *)
            if [ -z "$VERSION" ]; then
                VERSION="$arg"
            else
                echo "用法: scripts/build-app.sh [版本号] [--app-only] [--host-arch-only]" >&2
                exit 2
            fi
            ;;
    esac
done
VERSION="${VERSION:-0.1.0}"

# SwiftUI 宏需要完整 Xcode：优先环境变量，其次探测 Xcode-beta / Xcode（本机装了哪个用哪个）
if [ -z "${DEVELOPER_DIR:-}" ]; then
    for CAND in /Applications/Xcode-beta.app /Applications/Xcode.app; do
        [ -d "$CAND" ] && DEVELOPER_DIR="$CAND/Contents/Developer" && break
    done
fi
export DEVELOPER_DIR

APP_NAME="MatchSticks Driver Station"
# 兼容例外：生产 bundle ID 不随产品改名变化（设置域、Sparkle 身份与用户数据都挂在它上面）
BUNDLE_ID="org.ghfrc.driverstation"
BUILD_DIR=".build/release"
OUT_DIR="dist"
APP="$OUT_DIR/$APP_NAME.app"

ICON_TMP_CACHE=""
cleanup_build_app() {
    if [ -n "${ICON_TMP_CACHE:-}" ]; then
        rm -rf -- "$ICON_TMP_CACHE" 2>/dev/null || true
        ICON_TMP_CACHE=""
    fi
    return 0
}
matchsticks_exit_guard_install cleanup_build_app

build_app_now_ms() { # 结果写 BUILD_APP_NOW_MS
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in
        ''|*[!0-9]*) ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))" ;;
    esac
    BUILD_APP_NOW_MS="$ms"
}

build_app_metric_field() { # $1=字符串；结果写 BUILD_APP_FIELD
    local s="${1:-}"
    s="${s//\\/}"
    s="${s//\"/}"
    s="${s//$'\n'/}"
    s="${s//$'\r'/}"
    BUILD_APP_FIELD="$s"
}

build_app_emit_metric() { # $1=单行 JSON（调用方在顶层作用域调用，不进 DMG-CREATE 片段）
    local json="${1:-}"
    [ -n "$json" ] || return 0
    printf 'MDS_METRICS %s\n' "$json" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '%s\n' "$json" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

TOTAL_START_MS=""
build_app_now_ms
TOTAL_START_MS="$BUILD_APP_NOW_MS"
build_app_metric_field "$VERSION"
VERSION_JSON="$BUILD_APP_FIELD"

build_app_swift_build() {
    if declare -F matchsticks_swift_build >/dev/null 2>&1; then
        matchsticks_swift_build "$@"
    else
        swift build "$@"
    fi
}

if [ "$HOST_ARCH_ONLY" -eq 1 ]; then
    HOST_BUILD_ARCH="$(uname -m)"
    ARCH_FLAGS=(--arch "$HOST_BUILD_ARCH")
    echo "▶ 构建宿主架构 release（${HOST_BUILD_ARCH}，仅打包所需 product）"
else
    ARCH_FLAGS=(--arch arm64 --arch x86_64)
    echo "▶ 构建 universal release（arm64 + x86_64，仅打包所需 product）"
fi
build_app_now_ms
SWIFT_BUILD_START_MS="$BUILD_APP_NOW_MS"
# SwiftPM 重复 --product 只取最后一个（实测 2.10 工具链），按 product 分三次调；同一 .build 共享 DSCore 等增量对象缓存。
build_app_swift_build -c release "${ARCH_FLAGS[@]}" --product MatchSticksDriverStaion
build_app_swift_build -c release "${ARCH_FLAGS[@]}" --product MatchSticksDriverStaionSim
build_app_swift_build -c release "${ARCH_FLAGS[@]}" --product MatchSticksDriverStaionCLI
RESOLVED_BIN_DIR="$(swift build -c release "${ARCH_FLAGS[@]}" --show-bin-path 2>/dev/null | tail -1 || true)"
if [ -n "$RESOLVED_BIN_DIR" ] && [ -x "$RESOLVED_BIN_DIR/MatchSticksDriverStaion" ]; then
    BUILD_DIR="$RESOLVED_BIN_DIR"
fi
lipo -info "$BUILD_DIR/MatchSticksDriverStaion"
lipo -info "$BUILD_DIR/MatchSticksDriverStaionSim"
lipo -info "$BUILD_DIR/MatchSticksDriverStaionCLI"
build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_phase\",\"phase\":\"swift_build\",\"scope\":\"app-products\",\"host_arch_only\":$([ "$HOST_ARCH_ONLY" -eq 1 ] && echo true || echo false),\"version\":\"$VERSION_JSON\",\"duration_ms\":$((BUILD_APP_NOW_MS - SWIFT_BUILD_START_MS)),\"pid\":$$}" || true

echo "▶ 组装 .app"
build_app_now_ms
ASSEMBLE_START_MS="$BUILD_APP_NOW_MS"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD_DIR/MatchSticksDriverStaion" "$APP/Contents/MacOS/"
cp "$BUILD_DIR/MatchSticksDriverStaionSim" "$APP/Contents/MacOS/"
cp "$BUILD_DIR/MatchSticksDriverStaionCLI" "$APP/Contents/MacOS/"
chmod 755 "$APP/Contents/MacOS/MatchSticksDriverStaion" "$APP/Contents/MacOS/MatchSticksDriverStaionSim" "$APP/Contents/MacOS/MatchSticksDriverStaionCLI"

# Sparkle 框架入 bundle + rpath（应用内更新，报告 §5.5）
if [ ! -d "$BUILD_DIR/Sparkle.framework" ]; then
    echo "  ✗ $BUILD_DIR 下未找到 Sparkle.framework——依赖缺失即失败，不出残缺包" >&2
    exit 1
fi
mkdir -p "$APP/Contents/Frameworks"
cp -R "$BUILD_DIR/Sparkle.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/MatchSticksDriverStaion"

# 中英双语资源：SPM 资源 bundle（en.lproj 双语表所在）须进 Contents/Resources，
# Bundle.module 才能在打包 app 内解析；缺失即失败——不出「英文系统却只有中文界面」的残缺包
if [ ! -d "$BUILD_DIR/MatchSticksDriverStaion_DSCore.bundle" ]; then
    echo "  ✗ $BUILD_DIR 下未找到 MatchSticksDriverStaion_DSCore.bundle——双语表缺失即失败" >&2
    exit 1
fi
cp -R "$BUILD_DIR/MatchSticksDriverStaion_DSCore.bundle" "$APP/Contents/Resources/"

# 应用音频与手柄实机图片必须随包分发；缺失即失败，避免安全事件无声或外观缺失
if [ ! -d "$BUILD_DIR/MatchSticksDriverStaion_MatchSticksDriverStaion.bundle" ]; then
    echo "  ✗ $BUILD_DIR 下未找到 MatchSticksDriverStaion_MatchSticksDriverStaion.bundle——应用音频或手柄图片缺失" >&2
    exit 1
fi
cp -R "$BUILD_DIR/MatchSticksDriverStaion_MatchSticksDriverStaion.bundle" "$APP/Contents/Resources/"
RESOURCE_DIR="$APP/Contents/Resources/MatchSticksDriverStaion_MatchSticksDriverStaion.bundle/Contents/Resources"
for REQUIRED in FOGHORN.wav ArtworkCredits.txt dualsense.png dualshock4.png xbox-series.png f310.png direwolf4-reference.png \
    extreme3dpro.png extreme3dpro-base.png extreme3dpro-handle.png DriversBehindTheLine.wav Go.wav \
    one.wav two.wav three.wav four.wav five.wav six.wav seven.wav eight.wav nine.wav ten.wav; do
    if [ ! -f "$RESOURCE_DIR/$REQUIRED" ]; then
        echo "  ✗ 应用资源缺失：$REQUIRED" >&2
        exit 1
    fi
done

# ── 图标链：全部图标必须来自用户原稿 Sources/.../AppIcons（淘汰程序绘制图标）；
#    任何缺失/失败都阻断打包——不出无图标包，更不出残留旧图标的包。注入先于 codesign ──
echo "▶ 图标：iconset → AppIcon.icns + actool Assets.car（浅/深外观）"
ICON_SRC_DIR="Sources/MatchSticksDriverStaion/Resources/AppIcons"
# 四张白名单原稿缺一不可：day/night 供 bundle 图标（icns + Assets.car），
# mono-day/mono-night 供应用内单色变体。损坏（非图片内容/非 1024×1024）同样阻断——
# sips 对损坏文件不报错，但尺寸输出为 <nil>，因此必须比对解析值而非退出码
for ICON_SRC in app-icon-day.png app-icon-night.png app-icon-mono-day.png app-icon-mono-night.png; do
  if [ ! -f "$ICON_SRC_DIR/$ICON_SRC" ]; then
    echo "  ✗ 图标原稿缺失：$ICON_SRC_DIR/$ICON_SRC" >&2
    exit 1
  fi
  DIMS="$(sips -g pixelWidth -g pixelHeight "$ICON_SRC_DIR/$ICON_SRC" 2>/dev/null | awk '/^  pixel(Width|Height):/ {print $2}' | paste -sd 'x' -)"
  if [ "$DIMS" != "1024x1024" ]; then
    echo "  ✗ 图标原稿损坏或非 1024×1024：${ICON_SRC_DIR}/${ICON_SRC}（实际：${DIMS:-不可解码}）" >&2
    exit 1
  fi
done

# 图标产物缓存键：四张原稿 + 图标生成脚本 + 本脚本（含 icon.json 与图标参数）+ actool/Xcode/macOS 版本与架构
ACTOOL="$(xcrun --find actool 2>/dev/null)" || ACTOOL=""
if [ -z "$ACTOOL" ]; then
  echo "  ✗ 找不到 actool——Assets.car 编译需要完整 Xcode（仅 Command Line Tools 不够）" >&2
  exit 1
fi
XCODE_VER_PLIST="$DEVELOPER_DIR/../version.plist"
XCODE_VER=""
if [ -f "$XCODE_VER_PLIST" ]; then
  XCODE_VER="$(plutil -extract CFBundleShortVersionString raw "$XCODE_VER_PLIST" 2>/dev/null || true)"
fi
OS_BUILD="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"
HOST_ARCH="$(uname -m)"
ICON_CACHE_KEY="$({
  shasum -a 256 \
    "$ICON_SRC_DIR/app-icon-day.png" "$ICON_SRC_DIR/app-icon-night.png" \
    "$ICON_SRC_DIR/app-icon-mono-day.png" "$ICON_SRC_DIR/app-icon-mono-night.png" \
    scripts/make-icon.swift scripts/calibrate-icon.swift scripts/build-app.sh
  printf 'ACTOOL=%s\nDEVELOPER_DIR=%s\nXCODE_VER=%s\nOS_BUILD=%s\nHOST_ARCH=%s\n' \
    "$ACTOOL" "$DEVELOPER_DIR" "$XCODE_VER" "$OS_BUILD" "$HOST_ARCH"
} | shasum -a 256 | awk '{print $1}')"
ICON_CACHE_ROOT="$PWD/.build/app-icon-cache"
ICON_CACHE_DIR="$ICON_CACHE_ROOT/$ICON_CACHE_KEY"
ICON_CACHE_HIT=0
if [ -s "$ICON_CACHE_DIR/AppIcon.icns" ] && [ -s "$ICON_CACHE_DIR/Assets.car" ] \
   && [ -f "$ICON_CACHE_DIR/SHA256SUMS" ] \
   && (cd "$ICON_CACHE_DIR" && shasum -a 256 -c SHA256SUMS >/dev/null 2>&1); then
  ICON_CACHE_HIT=1
fi

ICON_WORK="$PWD/.build/icon-work"
build_app_now_ms
ICON_START_MS="$BUILD_APP_NOW_MS"
if [ "$ICON_CACHE_HIT" -eq 1 ]; then
  echo "▶ 图标：命中本工作树派生缓存（${ICON_CACHE_KEY}）"
  rm -rf "$ICON_WORK"
  mkdir -p "$ICON_WORK/actool-out"
  cp "$ICON_CACHE_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  cp "$ICON_CACHE_DIR/Assets.car" "$ICON_WORK/actool-out/Assets.car"
else
# 1) 10 尺寸 iconset → AppIcon.icns（传统 CFBundleIconFile 兼容）；未命中缓存时全量重建
swift scripts/make-icon.swift scripts || { echo "  ✗ iconset 生成失败（见上）" >&2; exit 1; }
for ICON_FILE in icon_16x16.png icon_16x16@2x.png icon_32x32.png icon_32x32@2x.png \
                 icon_128x128.png icon_128x128@2x.png icon_256x256.png icon_256x256@2x.png \
                 icon_512x512.png icon_512x512@2x.png; do
  if [ ! -s "scripts/AppIcon.iconset/$ICON_FILE" ]; then
    echo "  ✗ iconset 不完整：缺 $ICON_FILE" >&2
    exit 1
  fi
done
iconutil -c icns scripts/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns" \
  || { echo "  ✗ iconutil 转 icns 失败" >&2; exit 1; }
if [ ! -s "$APP/Contents/Resources/AppIcon.icns" ]; then
  echo "  ✗ AppIcon.icns 未产出" >&2
  exit 1
fi

# 2) Icon Composer 图标包（.build 下临时组装，全幅输入由仓库图稿派生，不重复入库）→
#    actool 编译 Assets.car：浅色 Aqua + 深色 DarkAqua，macOS 按 CFBundleIconName 优先
#    选它做外观切换。深色变体用「双层 + hidden-specializations」结构（day 层 dark 时
#    隐藏、night 层 light 时隐藏）——本机实测（Xcode 27.2 / 27B52，矩阵实验存档
#    .build/icon-test/matrix）：actool 会静默丢弃 image-name-specializations 的
#    dark→night 替换（PathBlender 参考包同车翻车，car 里只剩日间图像素），双层结构
#    是唯一能让两张原图都真实编入且按外观翻转的写法。其余要点沿用 PathBlender 实测：
#    glass:false 禁 Liquid Glass、组级 shadow 键整体省略（kind:"none" 会让 actool
#    静默零产出）、translucency 置 false——不改变用户图稿、不加边圈
# ICON_WORK 必须是基于 $PWD 的绝对路径（上面已赋值）：actool 经 XPC 守护进程执行，
# 相对 --compile 路径按守护进程自身 cwd 解析会写进别处
rm -rf "$ICON_WORK"
ICON_PKG="$ICON_WORK/AppIcon.icon"
mkdir -p "$ICON_PKG/Assets" "$ICON_WORK/actool-out"
# FULLBLEED-SEGMENT-START：Icon Composer 输入必须全幅无透明边距（test-icon-gate.sh G3 抽取本段）
# 仓库图稿是 824 参考轮廓的圆角稿；带透明边距/圆角的图稿直接编译，系统底板会从透明区
# 透出——Stage Manager/侧边白圈（用户 2026-11 实测）。先派生全幅日/夜间输入（824 底板
# 等比放大满幅、四角填底板色、内部图形比例与背景色不变），系统负责最终原生圆角/尺寸。
swift scripts/calibrate-icon.swift full-bleed --out "$ICON_WORK/fullbleed" \
  || { echo "  ✗ Icon Composer 全幅输入生成失败（见上）" >&2; exit 1; }
for FB_NAME in icon-day.png icon-night.png; do
  if [ ! -s "$ICON_WORK/fullbleed/$FB_NAME" ]; then
    echo "  ✗ 全幅输入缺失：$ICON_WORK/fullbleed/$FB_NAME" >&2
    exit 1
  fi
done
# PNG 一律 cat 重定向新写（不用 cp）：图稿带下载隔离属性（com.apple.quarantine）时，
# cp 的 clonefile 拷贝会让本机 actool 的 IconStudio 导出间歇性报「image does not
# exist」（实测对照各 3 次：cp 失败 / cat 新写稳定）
cat "$ICON_WORK/fullbleed/icon-day.png"   > "$ICON_PKG/Assets/icon-day.png"
cat "$ICON_WORK/fullbleed/icon-night.png" > "$ICON_PKG/Assets/icon-night.png"
cat > "$ICON_PKG/icon.json" <<'ICONJSON'
{
  "groups": [
    {
      "layers": [
        {
          "blend-mode": "normal",
          "fill": "none",
          "glass": false,
          "image-name": "icon-day.png",
          "hidden-specializations": [
            {
              "appearance": "dark",
              "value": true
            }
          ]
        },
        {
          "blend-mode": "normal",
          "fill": "none",
          "glass": false,
          "image-name": "icon-night.png",
          "hidden-specializations": [
            {
              "appearance": "light",
              "value": true
            }
          ]
        }
      ],
      "translucency": {
        "enabled": false,
        "value": 0.2
      }
    }
  ],
  "supported-platforms": {
    "circles": [
      "watchOS"
    ],
    "squares": "shared"
  }
}
ICONJSON

if ! "$ACTOOL" "$ICON_PKG" --app-icon AppIcon \
    --compile "$ICON_WORK/actool-out" \
    --output-partial-info-plist "$ICON_WORK/actool-out/partial.plist" \
    --minimum-deployment-target 14.0 --platform macosx --target-device mac \
    >"$ICON_WORK/actool.log" 2>&1; then
  echo "  ✗ actool 编译图标目录失败：" >&2
  tail -20 "$ICON_WORK/actool.log" >&2
  exit 1
fi
if [ ! -s "$ICON_WORK/actool-out/Assets.car" ]; then
  echo "  ✗ actool 未产出 Assets.car（icon.json 配置错误会静默零产出）：" >&2
  tail -20 "$ICON_WORK/actool.log" >&2
  exit 1
fi
fi

# 硬检查：深色变体必须「真实存在且方向正确」。只比 Aqua/DarkAqua digest 差异不够——
# 日夜倒置（浅色显示夜图）同样 digest 不同，会假绿；必须按 car 实际输出的可见层
# 断言：Aqua=AppIcon_Assets/icon-day、DarkAqua=AppIcon_Assets/icon-night，
# 并保留 digest 不同与双 1024 像素载荷断言。car 结构里的 DarkAqua 条目在纯日间
# car 上同样存在，grep 计数不能作证据
if [ ! -x /usr/bin/python3 ]; then
  echo "  ✗ 需要 /usr/bin/python3 做 Assets.car 深色变体硬检查" >&2
  exit 1
fi
ASSETUTIL="$(xcrun --find assetutil 2>/dev/null)" || ASSETUTIL="/usr/bin/assetutil"
if ! "$ASSETUTIL" --info "$ICON_WORK/actool-out/Assets.car" 2>/dev/null | /usr/bin/python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("  ✗ assetutil 无法解析 Assets.car", file=sys.stderr); sys.exit(1)
def visible_layer(group):
    layers = [l for l in (group.get("Layers") or [])
              if l.get("AssetType") in (None, "Image") and l.get("LayerOpacity", 1) >= 1]
    return layers[0] if layers else None
aqua = dark = None
images = set()
for e in d:
    if e.get("AssetType") == "Image" and e.get("PixelWidth") == 1024:
        images.add(e.get("SHA1Digest"))
    if e.get("AssetType") == "IconGroup":
        v = visible_layer(e)
        if e.get("Appearance") == "NSAppearanceNameAqua": aqua = v
        if e.get("Appearance") == "NSAppearanceNameDarkAqua": dark = v
def name(x): return x.get("Name") if x else None
def sha(x): return str(x.get("SHA1Digest"))[:12] if x else None
ok = (aqua and dark
      and name(aqua) == "AppIcon_Assets/icon-day"
      and name(dark) == "AppIcon_Assets/icon-night"
      and aqua.get("SHA1Digest") != dark.get("SHA1Digest")
      and len(images) >= 2)
if ok:
    sys.exit(0)
print(f"  ✗ Assets.car 深色变体未正确编入（Aqua 可见层={name(aqua)}/{sha(aqua)} "
      f"DarkAqua 可见层={name(dark)}/{sha(dark)} 1024 像素载荷={len(images)}；"
      f"要求 Aqua=AppIcon_Assets/icon-day、DarkAqua=AppIcon_Assets/icon-night 且 digest 不同）",
      file=sys.stderr)
sys.exit(1)
'; then
  exit 1
fi
cp "$ICON_WORK/actool-out/Assets.car" "$APP/Contents/Resources/Assets.car"

if [ "$ICON_CACHE_HIT" -eq 0 ]; then
  # 只在 assetutil 硬门与 icns 检查全部通过后发布缓存；临时目录原子改名，不留半成品缓存
  ICON_TMP_CACHE="$ICON_CACHE_ROOT/.tmp.$ICON_CACHE_KEY.$$"
  rm -rf "$ICON_TMP_CACHE"
  mkdir -p "$ICON_TMP_CACHE"
  cp "$APP/Contents/Resources/AppIcon.icns" "$ICON_TMP_CACHE/AppIcon.icns"
  cp "$APP/Contents/Resources/Assets.car" "$ICON_TMP_CACHE/Assets.car"
  (cd "$ICON_TMP_CACHE" && shasum -a 256 AppIcon.icns Assets.car > SHA256SUMS)
  mkdir -p "$ICON_CACHE_ROOT"
  rm -rf "$ICON_CACHE_DIR"
  mv "$ICON_TMP_CACHE" "$ICON_CACHE_DIR"
  ICON_TMP_CACHE=""
fi
build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_cache\",\"cache\":\"app_icon\",\"hit\":$([ "$ICON_CACHE_HIT" -eq 1 ] && echo true || echo false),\"key\":\"$ICON_CACHE_KEY\",\"duration_ms\":$((BUILD_APP_NOW_MS - ICON_START_MS)),\"pid\":$$}" || true

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>MatchSticksDriverStaion</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <!-- 控制环 20ms 与看门狗是安全链上的延迟敏感活动：双保险禁用 App Nap
         （运行期另有 ProcessInfo.beginActivity(.latencyCritical)，见 DSModel.start） -->
    <key>NSAppSleepDisabled</key><true/>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <!-- macOS 优先按名字取 Assets.car 里的 AppIcon iconstack（浅/深外观自动切换，见上方 actool 段）；
         icns 仅作旧路径兜底，两者同名 AppIcon -->
    <key>CFBundleIconName</key><string>AppIcon</string>
    <!-- 双语：开发区域 en（非中英系统回退英文）；Localizations 声明供系统与 Sparkle 识别 -->
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>NSLocalNetworkUsageDescription</key>
    <string>MatchSticks Driver Station 需要访问本地网络以连接 roboRIO / SystemCore 机器人（UDP 1110/1150、TCP 1740、mDNS 发现）。机器人连不上时请先在 设置 → 隐私与安全性 → 本地网络 中允许本应用。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_ni._tcp</string>
        <string>_http._tcp</string>
    </array>
    <key>NSHumanReadableCopyright</key>
    <string>© 2026 GH-FRC — Practice Only（第三方 DS 不得用于正式比赛）</string>
    <!-- Sparkle 应用内更新（报告 §5.5）：appcast 托管 GitHub Releases；
         公钥对应私钥 ~/.ghds-release-keys/ghds-ed25519（历史路径按兼容例外保留，本机保管，勿入库） -->
    <key>SUFeedURL</key>
    <string>${SU_FEED_URL:-https://github.com/LYT259/MatchSticks-DriverStaion/releases/latest/download/appcast.xml}</string>
    <key>SUPublicEDKey</key>
    <string>${SU_PUBLIC_ED_KEY:-qQwltPD68k5anSzJBvRC+Z0xvUSfEvKbEarPKhFHyfA=}</string>
    <!-- 诊断数据共享的上传地址（ADR-0011 / ADR-0013）：接收端的 /v1/sessions，多个地址用空格分隔、按顺序轮换。
         第一个走 Cloudflare Pages（pages.dev 在国内不经代理也能连），第二个走 Workers（workers.dev 要代理），见
         services/diagnostics-worker/README.md。测试可用 MS_DIAGNOSTICS_ENDPOINT= 覆盖或留空（留空 = 不提供共享开关）；
         运行期应用还认 MATCHSTICKS_DRIVER_STAION_DIAGNOSTICS_ENDPOINT。 -->
    <key>MSDiagnosticsEndpoint</key>
    <string>${MS_DIAGNOSTICS_ENDPOINT-https://matchsticks-diagnostics.pages.dev/v1/sessions https://matchsticks-diagnostics.liuyutong259.workers.dev/v1/sessions}</string>
</dict>
</plist>
PLIST

# Sparkle downloader XPC 是独立进程，进程内 URLProtocol / route / 凭据清理不会覆盖它。
# 任何未来开启 SUEnableDownloaderService 的改动都必须显式重审更新路由，不能由打包静默带入。
python3 - "$APP/Contents/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as stream:
    info = plistlib.load(stream)
if "SUEnableDownloaderService" in info:
    print("  ✗ 产物 Info.plist 不得包含 SUEnableDownloaderService（会绕过进程内更新路由）", file=sys.stderr)
    sys.exit(1)
PY

echo "PBPB" > "$APP/Contents/PkgInfo"

# 权限弹窗与版权文案双语（Info.plist 键的 per-language 覆盖；中文为主表值，英文走 en.lproj）
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/zh-Hans.lproj"
cat > "$APP/Contents/Resources/en.lproj/InfoPlist.strings" <<'STRINGS'
"NSLocalNetworkUsageDescription" = "MatchSticks Driver Station needs local network access to connect to roboRIO / SystemCore robots (UDP 1110/1150, TCP 1740, mDNS discovery). If the robot won't connect, first allow this app under Settings → Privacy & Security → Local Network.";
"NSHumanReadableCopyright" = "© 2026 GH-FRC — Practice Only (third-party DS must not be used in official matches)";
STRINGS
cat > "$APP/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'STRINGS'
"NSLocalNetworkUsageDescription" = "MatchSticks Driver Station 需要访问本地网络以连接 roboRIO / SystemCore 机器人（UDP 1110/1150、TCP 1740、mDNS 发现）。机器人连不上时请先在 设置 → 隐私与安全性 → 本地网络 中允许本应用。";
"NSHumanReadableCopyright" = "© 2026 GH-FRC — Practice Only（第三方 DS 不得用于正式比赛）";
STRINGS

build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_phase\",\"phase\":\"assemble_before_sign\",\"version\":\"$VERSION_JSON\",\"duration_ms\":$((BUILD_APP_NOW_MS - ASSEMBLE_START_MS)),\"pid\":$$}" || true
build_app_now_ms
SIGN_START_MS="$BUILD_APP_NOW_MS"

# ad-hoc 签名（打包红线：保留有效签名；未公证分发按报告 §5.5 方案 A）；
# 外层固定 identifier DR，避免重打包 cdhash 变化导致已授予的输入监控权限失效
bash scripts/sign-app.sh "$APP"
codesign --verify --deep --strict "$APP"

build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_phase\",\"phase\":\"sign_and_verify\",\"version\":\"$VERSION_JSON\",\"duration_ms\":$((BUILD_APP_NOW_MS - SIGN_START_MS)),\"pid\":$$}" || true

if [ "$APP_ONLY" -eq 1 ]; then
  build_app_now_ms
  build_app_emit_metric "{\"schema\":1,\"event\":\"build_summary\",\"version\":\"$VERSION_JSON\",\"app_only\":true,\"host_arch_only\":$([ "$HOST_ARCH_ONLY" -eq 1 ] && echo true || echo false),\"icon_cache_hit\":$([ "$ICON_CACHE_HIT" -eq 1 ] && echo true || echo false),\"total_ms\":$((BUILD_APP_NOW_MS - TOTAL_START_MS)),\"pid\":$$}" || true
  echo "✅ 完成（仅 .app）：$APP"
  matchsticks_exit_guard_exit 0
fi

echo "▶ 打 DMG"
build_app_now_ms
DMG_START_MS="$BUILD_APP_NOW_MS"
rm -rf "$OUT_DIR/stage"
mkdir -p "$OUT_DIR/stage"
cp -R "$APP" "$OUT_DIR/stage/"
ln -sf /Applications "$OUT_DIR/stage/Applications"
# DMG-CREATE-START：hdiutil create 内部会把临时卷挂到 /Volumes/<volname>。多个工作树同时用同一个
# 卷名打包会互抢挂载点与卸载，Spotlight 索引临时卷也会占住文件句柄触发 Resource busy（#493）。
# 处理：① 机器级 mkdir 锁把本机 DMG 创建临界区串行化（有界等待、死属主原子改名回收、退出/信号释放，
#       绝不强杀或结束其他进程）；
#       ② -nospotlight 关闭创建期 Spotlight 索引；对外 -volname 仍为 $APP_NAME，发布 DMG 卷名语义不变；
#       ③ 仅对 Resource busy 做有限次指数退避重试（至多 5 次尝试，退避 1/2/4/8s），每次完整 stdout+stderr
#          都打印保留；非 Resource busy 立即失败，耗尽上限也明确非零退出并保留全部尝试日志；
#       ④ 先写到本次专属的 .partial 文件，成功后再原子 mv 到最终 DMG，失败不留半截产物。
DMG_LOCK_HELD_DIR=""
DMG_LOCK_OWNER_PID_VALUE=""
DMG_LOCK_OWNER_TOKEN_VALUE=""
DMG_PARTIAL_FILE=""
DMG_WORK_DIR=""
DMG_LOCK_WAIT_SECONDS="${MATCHSTICKS_DMG_CREATE_LOCK_WAIT_SECONDS:-300}"
case "$DMG_LOCK_WAIT_SECONDS" in
    ''|*[!0-9]*) echo "✗ MATCHSTICKS_DMG_CREATE_LOCK_WAIT_SECONDS 必须是非负整数秒数（得到：${DMG_LOCK_WAIT_SECONDS}）" >&2; exit 2 ;;
esac
DMG_CREATE_LOCK_DIR="${MATCHSTICKS_DMG_CREATE_LOCK_DIR:-/tmp/matchsticks-driver-staion-dmg-create.lock}"

dmg_lock_pid_alive() {
    case "$1" in
        ''|0|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$1" 2>/dev/null
}

release_dmg_create_lock() {
    if [ -n "${DMG_LOCK_HELD_DIR:-}" ] && [ -d "${DMG_LOCK_HELD_DIR:-}" ]; then
        local cur_pid="" cur_token=""
        if [ -f "${DMG_LOCK_HELD_DIR}/owner" ]; then
            read -r cur_pid cur_token < "${DMG_LOCK_HELD_DIR}/owner" 2>/dev/null || true
        fi
        if [ -n "$cur_pid" ] && [ "$cur_pid" = "$DMG_LOCK_OWNER_PID_VALUE" ] \
            && [ "$cur_token" = "$DMG_LOCK_OWNER_TOKEN_VALUE" ]; then
            rm -f "${DMG_LOCK_HELD_DIR}/owner" 2>/dev/null || true
            rmdir "$DMG_LOCK_HELD_DIR" 2>/dev/null || true
        fi
    fi
    DMG_LOCK_HELD_DIR=""
    return 0
}

cleanup_dmg_section() {
    release_dmg_create_lock || true
    if [ -n "${DMG_PARTIAL_FILE:-}" ]; then
        rm -f "$DMG_PARTIAL_FILE" "$DMG_PARTIAL_FILE.dmg" 2>/dev/null || true
        DMG_PARTIAL_FILE=""
    fi
    if [ -n "${DMG_WORK_DIR:-}" ]; then
        rm -rf "$DMG_WORK_DIR" 2>/dev/null || true
        DMG_WORK_DIR=""
    fi
    return 0
}

acquire_dmg_create_lock() {
    local waited=0 owner_pid="" owner_token="" check_pid="" check_token="" stale_dir="" stale_seq=0 no_owner_count=0
    while true; do
        if mkdir "$DMG_CREATE_LOCK_DIR" 2>/dev/null; then
            owner_token="${RANDOM}${RANDOM}.$$"
            if printf '%s %s\n' "$$" "$owner_token" > "${DMG_CREATE_LOCK_DIR}/owner"; then
                DMG_LOCK_HELD_DIR="$DMG_CREATE_LOCK_DIR"
                DMG_LOCK_OWNER_PID_VALUE="$$"
                DMG_LOCK_OWNER_TOKEN_VALUE="$owner_token"
                return 0
            fi
            rm -f "${DMG_CREATE_LOCK_DIR}/owner" 2>/dev/null || true
            rmdir "$DMG_CREATE_LOCK_DIR" 2>/dev/null || true
        fi
        owner_pid=""; owner_token=""
        if [ -f "${DMG_CREATE_LOCK_DIR}/owner" ]; then
            read -r owner_pid owner_token < "${DMG_CREATE_LOCK_DIR}/owner" 2>/dev/null || true
        fi
        if [ -n "$owner_pid" ]; then no_owner_count=0; else no_owner_count=$((no_owner_count + 1)); fi
        if { [ -n "$owner_pid" ] && ! dmg_lock_pid_alive "$owner_pid"; } \
            || { [ -z "$owner_pid" ] && [ "$no_owner_count" -ge 3 ]; }; then
            stale_seq=$((stale_seq + 1))
            stale_dir="${DMG_CREATE_LOCK_DIR}.reap.$$.$stale_seq"
            if [ ! -e "$stale_dir" ] && mv "$DMG_CREATE_LOCK_DIR" "$stale_dir" 2>/dev/null; then
                check_pid=""; check_token=""
                if [ -f "${stale_dir}/owner" ]; then
                    read -r check_pid check_token < "${stale_dir}/owner" 2>/dev/null || true
                fi
                if [ "$check_pid" = "$owner_pid" ] && [ "$check_token" = "$owner_token" ]; then
                    rm -rf "$stale_dir" 2>/dev/null || true
                    no_owner_count=0
                    continue
                fi
                if [ ! -e "$DMG_CREATE_LOCK_DIR" ]; then
                    mv "$stale_dir" "$DMG_CREATE_LOCK_DIR" 2>/dev/null || true
                fi
                rm -rf "$stale_dir" 2>/dev/null || true
            fi
        fi
        if [ "$waited" -ge "$DMG_LOCK_WAIT_SECONDS" ]; then
            echo "✗ 等待 DMG 创建锁超时（${DMG_LOCK_WAIT_SECONDS}s，锁目录 ${DMG_CREATE_LOCK_DIR}，属主 PID=${owner_pid:-未知}）；不抢占、不结束其他会话进程" >&2
            return 1
        fi
        sleep 1
        waited=$((waited + 1))
    done
}

matchsticks_exit_guard_install cleanup_dmg_section
DMG="$OUT_DIR/MatchSticks-DriverStaion-$VERSION.dmg"
DMG_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-dmg-create.XXXXXX")"
# hdiutil create 对不带 .dmg 后缀的输出会自动补 .dmg：partial 名必须以 .dmg 结尾（且藏为点开头的隐藏文件）
DMG_PARTIAL_FILE="${OUT_DIR}/.MatchSticks-DriverStaion-${VERSION}.partial.$$.dmg"
DMG_MAX_ATTEMPTS=5

if ! acquire_dmg_create_lock; then
    exit 1
fi

attempt=1
dmg_created=0
while [ "$attempt" -le "$DMG_MAX_ATTEMPTS" ]; do
    rm -f "$DMG_PARTIAL_FILE" "$DMG_PARTIAL_FILE.dmg"
    attempt_log="${DMG_WORK_DIR}/hdiutil-attempt-${attempt}.log"
    attempt_rc=0
    hdiutil create -volname "$APP_NAME" -srcfolder "$OUT_DIR/stage" -nospotlight -ov -format UDZO "$DMG_PARTIAL_FILE" > "$attempt_log" 2>&1 || attempt_rc=$?
    if [ "$attempt_rc" -eq 0 ] && [ -s "$DMG_PARTIAL_FILE" ]; then
        cat "$attempt_log"
        echo
        mv -f "$DMG_PARTIAL_FILE" "$DMG"
        DMG_PARTIAL_FILE=""
        dmg_created=1
        break
    fi
    if [ "$attempt_rc" -eq 0 ]; then
        attempt_rc=1
        echo "hdiutil: create 退出码为 0 但未产出非空 DMG（${DMG_PARTIAL_FILE}）" >> "$attempt_log"
    fi
    echo "✗ hdiutil create 第 ${attempt}/${DMG_MAX_ATTEMPTS} 次尝试失败（退出码 ${attempt_rc}），完整输出：" >&2
    cat "$attempt_log" >&2
    if ! grep -q "Resource busy" "$attempt_log"; then
        echo "✗ hdiutil create 失败原因不是 Resource busy，不重试，立即失败" >&2
        break
    fi
    if [ "$attempt" -lt "$DMG_MAX_ATTEMPTS" ]; then
        backoff=$(( 1 << (attempt - 1) ))
        echo "  Resource busy：${backoff}s 后做第 $((attempt + 1)) 次尝试（上限 ${DMG_MAX_ATTEMPTS} 次）" >&2
        sleep "$backoff"
    fi
    attempt=$((attempt + 1))
done
release_dmg_create_lock

if [ "$dmg_created" -ne 1 ]; then
    DMG_KEEP_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-dmg-failed-logs.XXXXXX")"
    cp "${DMG_WORK_DIR}"/hdiutil-attempt-*.log "$DMG_KEEP_LOG_DIR/" 2>/dev/null || true
    echo "✗ DMG 创建失败（已达有限尝试上限或遇非 Resource busy 错误）；全部尝试日志保留在 ${DMG_KEEP_LOG_DIR}" >&2
    exit 1
fi
rm -rf "$DMG_WORK_DIR"
DMG_WORK_DIR=""
# DMG-CREATE-END

echo "▶ SHA256"
(cd "$OUT_DIR" && shasum -a 256 "MatchSticks-DriverStaion-$VERSION.dmg" | tee SHA256SUMS)

build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_phase\",\"phase\":\"dmg\",\"version\":\"$VERSION_JSON\",\"duration_ms\":$((BUILD_APP_NOW_MS - DMG_START_MS)),\"pid\":$$}" || true
build_app_now_ms
build_app_emit_metric "{\"schema\":1,\"event\":\"build_summary\",\"version\":\"$VERSION_JSON\",\"app_only\":false,\"host_arch_only\":$([ "$HOST_ARCH_ONLY" -eq 1 ] && echo true || echo false),\"icon_cache_hit\":$([ "$ICON_CACHE_HIT" -eq 1 ] && echo true || echo false),\"total_ms\":$((BUILD_APP_NOW_MS - TOTAL_START_MS)),\"pid\":$$}" || true
echo "✅ 完成：$APP / $DMG"
matchsticks_exit_guard_finish
