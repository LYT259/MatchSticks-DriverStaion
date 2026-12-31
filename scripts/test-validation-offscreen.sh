#!/bin/bash
# 离屏 UI 与窗口干扰防回归守卫（0 窗口、无固定端口依赖）。
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
source scripts/exit-guard.sh
matchsticks_exit_guard_install ''

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ✗ $1" >&2; }

assert_contains() {
    local desc="$1" file="$2" needle="$3"
    if grep -Fq -- "$needle" "$file"; then
        ok "$desc"
    else
        bad "${desc}（${file} 缺少：${needle}）"
    fi
}

assert_absent() {
    local desc="$1" file="$2" needle="$3"
    if grep -Fq -- "$needle" "$file"; then
        bad "${desc}（${file} 不应出现：${needle}）"
    else
        ok "$desc"
    fi
}

echo "== 1. Shell 语法检查 =="
for script in scripts/test-ui.sh scripts/test-star-link.sh scripts/test-tauri-shell.sh scripts/test-background-performance.sh scripts/resource-monitor.sh scripts/test-validation-offscreen.sh; do
    if bash -n "$script"; then
        ok "语法通过：$script"
    else
        bad "语法错误：$script"
    fi
done

echo "== 2. test-star-link 静音与离屏守卫（#600）=="
assert_contains "test-star-link.sh 显式导出静音变量" scripts/test-star-link.sh "export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1"
assert_contains "test-star-link.sh 显式导出内建屏变量" scripts/test-star-link.sh "export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin"
assert_contains "GitHubStarButtonTests 强制静音门禁" Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift "SoundOutputMute.isMuted()"
assert_contains "GitHubStarButtonTests 断言窗口未上屏" Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift "check(!window.isVisible,"
assert_contains "GitHubStarButtonTests 断言应用未激活" Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift "check(!NSApp.isActive,"
assert_absent "GitHubStarButtonTests 不再调用 orderFront" Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift "orderFront("
assert_absent "GitHubStarButtonTests 不再调用 makeKey" Tests/MatchSticksDriverStaionUITests/GitHubStarButtonTests.swift "makeKey("

echo "== 3. UI 离屏渲染与无窗口日常入口守卫 =="
assert_contains "共享离屏窗口助手存在" Tests/MatchSticksDriverStaionUITests/OffscreenRenderSupport.swift "final class OffscreenBitmapWindow: NSWindow"
assert_contains "位图非空白检查存在" Tests/MatchSticksDriverStaionUITests/OffscreenRenderSupport.swift "struct OffscreenBitmapContentCheck"
assert_absent "OffscreenRenderSupport 不通过 -20_000 移出屏幕伪造无头" Tests/MatchSticksDriverStaionUITests/OffscreenRenderSupport.swift "-20_000"
assert_absent "FIRSTDriverStationTests RenderStage 不再调用 orderFront" Tests/MatchSticksDriverStaionUITests/FIRSTDriverStationTests.swift "orderFront("
assert_absent "FIRSTDriverStationTests RenderStage 不再用 -20_000 伪造无头" Tests/MatchSticksDriverStaionUITests/FIRSTDriverStationTests.swift "-20_000"
assert_absent "GamepadRenderingTests 不再调用 orderFront" Tests/MatchSticksDriverStaionUITests/GamepadRenderingTests.swift "orderFront("
assert_absent "JoystickCardInteractionTests 不再调用 orderFront" Tests/MatchSticksDriverStaionUITests/JoystickCardInteractionTests.swift "orderFront("
assert_contains "main.swift 提供 --offscreen-only 日常无窗口入口" Tests/MatchSticksDriverStaionUITests/main.swift 'contains("--offscreen-only")'
assert_contains "main.swift 提供 --windowed-only 真实窗口专项入口" Tests/MatchSticksDriverStaionUITests/main.swift 'contains("--windowed-only")'
assert_contains "main.swift 对 --offscreen-only 硬断言 0 次窗口显示" Tests/MatchSticksDriverStaionUITests/main.swift "windowMetrics.visibleShowCount == 0"
assert_contains "main.swift 对 --offscreen-only 硬断言 0 次应用激活" Tests/MatchSticksDriverStaionUITests/main.swift "windowMetrics.activationCount == 0 && !NSApp.isActive"
assert_contains "main.swift 对 --offscreen-only 明确打印未包含的真实窗口专项" Tests/MatchSticksDriverStaionUITests/main.swift "[ui-offscreen-scope]"
assert_contains "test-ui.sh 将 OffscreenRenderSupport 纳入编译" scripts/test-ui.sh "Tests/MatchSticksDriverStaionUITests/OffscreenRenderSupport.swift"
assert_contains "test-ui.sh 在 --offscreen-only 下也连跑无窗口双语与安全门专项" scripts/test-ui.sh '"$HOST_FILTER" = "--offscreen-only"'

echo "== 4. Tauri 测试模式非抢焦与非跨桌面置顶守卫 =="
assert_contains "shell.rs 保留生产模式直接 build()" app/src-tauri/src/shell.rs "if mode == WindowMode::Normal {"
assert_contains "shell.rs 测试模式禁用初始聚焦" app/src-tauri/src/shell.rs "builder = builder.focused(false);"
assert_contains "shell.rs 跨桌面置顶仅受控开启" app/src-tauri/src/shell.rs "if float_over_all {"
assert_contains "core.rs 冒烟使用非激活显示" app/src-tauri/src/core.rs "show_window_without_activating"
assert_contains "core.rs 冒烟验完立刻隐藏窗口" app/src-tauri/src/core.rs "hide_window"
assert_contains "core.rs 冒烟断言未激活且未抢焦点" app/src-tauri/src/core.rs "app active=false"
assert_contains "test-tauri-shell.sh 提供 --offscreen-only 日常无窗口入口" scripts/test-tauri-shell.sh "--offscreen-only"
assert_contains "test-tauri-shell.sh --offscreen-only 明确声明未运行真窗冒烟" scripts/test-tauri-shell.sh "真实 WKWebView 冒烟（core / robot）未包含在 --offscreen-only 中"

echo "== 5. 后台性能测试清理阶段不重显窗口守卫（#601）=="
assert_absent "test-background-performance.sh 清理阶段不再调用 set visible ... to true" scripts/test-background-performance.sh "to true"
assert_contains "test-background-performance.sh 保留真实隐藏窗口步骤" scripts/test-background-performance.sh "to false"
assert_contains "test-background-performance.sh 独立运行默认保留 185 秒观测（180 + 5）" scripts/test-background-performance.sh 'OBSERVE_SECONDS="${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-180}"'
assert_contains "test-background-performance.sh 拒绝过短观测窗（<30s）" scripts/test-background-performance.sh 'if [ "$OBSERVE_SECONDS" -lt 30 ]; then'
assert_contains "test-background-performance.sh 保留 185 秒观测尾段" scripts/test-background-performance.sh "sleep 5"
assert_contains "validate-all.sh 在 --stable / --fresh 保留 180 秒主观测窗" scripts/validate-all.sh 'MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS="${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-180}"'
assert_contains "test-background-performance.sh 接入独立资源监视库" scripts/test-background-performance.sh "source scripts/resource-monitor.sh"
assert_absent "test-background-performance.sh 不再内联无界资源监视函数" scripts/test-background-performance.sh "resource_monitor() {"
assert_contains "test-background-performance.sh 退出清理先停监视且不因停监视失败跳过放锁" scripts/test-background-performance.sh "stop_resource_monitor || true"
assert_contains "test-background-performance.sh 给报告传资源窗口终点时间戳" scripts/test-background-performance.sh '--resource-window-end-epoch "$RESOURCE_WINDOW_END_EPOCH"'
assert_contains "resource-monitor.sh 提供停止文件明确停止机制" scripts/resource-monitor.sh "resources.monitor.stop"
assert_contains "resource-monitor.sh 提供有界宽限循环" scripts/resource-monitor.sh 'while [ "$i" -lt "$ticks" ]'
assert_contains "resource-monitor.sh 提供 KILL 有界兜底" scripts/resource-monitor.sh "kill -KILL"
assert_contains "resource-monitor.sh 提供父进程死亡自清" scripts/resource-monitor.sh "parent-dead"
assert_absent "resource-monitor.sh 库文件不调用退出保护安装器" scripts/resource-monitor.sh "matchsticks_exit_guard_install"
if grep -v '^[[:space:]]*#' scripts/resource-monitor.sh | grep -q 'EXIT'; then
    bad "resource-monitor.sh 库文件不安装 EXIT trap"
else
    ok "resource-monitor.sh 库文件不安装 EXIT trap"
fi

echo
echo "离屏防回归守卫：${PASS} 项通过，${FAIL} 项失败"
[ "$FAIL" -eq 0 ] || exit 1
matchsticks_exit_guard_finish
