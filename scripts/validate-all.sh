#!/bin/bash
# scripts/validate-all.sh — 三端一键验证：Mac 本机 + 实体 Linux SSH 主机 + GitHub Actions Windows
#
# beta 合并后由 validate-beta.sh 分级。全量验证及核心专项各自验证同一个 commit：
#   Mac     跑当前 HEAD（预检要求工作树干净，所以磁盘内容 == HEAD；Mac 开始前固定 SHA 并在结束时复核）；
#   Linux   用 git archive <固定 SHA>（只含已提交的跟踪文件：不含 .git、未跟踪文件与任何本地秘密）解包到
#           远端每次 mktemp -d 新建的独立目录，在该目录跑 scripts/test-core.sh；
#   Windows 消费 GitHub Actions 上 headSha == 同一 SHA 的运行。
# 任何一端缺失（SSH 主机不可达 / 远端非 Linux 或无 Swift / gh 未登录 / HEAD 未推送 / workflow 不可用）都失败；
# 任何一端测试失败都失败。脚本只做验证：不合并 beta/stable、不发 Release、不替换 /Applications、
# 不自动重试 GitHub 操作（dispatch 至多一次；任何 gh 调用失败即停，交人工）。
#
# 用法：
#   scripts/validate-all.sh                                   # Linux 端默认用 SSH 别名 dkc-home
#   MATCHSTICKS_DS_LINUX_SSH_HOST=<别名或 user@host> scripts/validate-all.sh
#   MATCHSTICKS_DS_WINDOWS_REF=<已推送的分支> scripts/validate-all.sh   # 默认当前分支；detached HEAD 时必须显式给
#
#   --core   仅三端核心专项，不能作全量验收
#   --fresh  独立全量复验，Windows 强制新 dispatch
#   --stable 仅用户授权的 stable 链，强制独立全量
# 三端均由下方同一次预检放行，并行执行。并发订阅只共享仍在运行的同一契约。
# 流程（预检不过 = 一个测试、一条 SSH、一次 Actions 调用都不会发生）：
#   [0/4] 预检：环境变量 → 所需工具 → 仓库根 → Mac 脚本清单齐全 → 清单含 test-tauri-shell.sh 时查 app/node_modules 与 cargo/node/npx → 工作树干净 → HEAD 已推送且与 origin 一致
#         → gh 已登录 → workflow 文件已提交 → 实体 Linux SSH 优先；不可达时未获明确批准立即停
#   [1/4] Mac：swift build + Mac 脚本清单（必需基础脚本 + 自动发现的 scripts/test-*.sh，去重后各跑一次）
#         每个脚本按退出码判成败；它的 stderr 照常透传之外另存一份——以 0 退出却在 stderr 留下 bash 自己报的错
#         （未定义变量、语法错误等，见下方「被吞掉的错误」）同样算失败
#   [2/4] Linux：探测远端（Linux / bash / tar / mktemp / Swift >= 6）→ mktemp -d 独立目录
#         → df 预检 /tmp 与根分区 → git archive <固定 SHA> | ssh tar -xf -
#         → 缓存隔离到本次目录 → bash scripts/test-core.sh → 复核 HEAD → 退出（含失败/Ctrl-C）只删本次目录
#   [3/4] Windows：读取 headSha == HEAD 的运行；pull_request（目标 beta/stable）、beta/stable push 与此前
#         workflow_dispatch 的运行一并消费，全部成功才算通过；一条都没有时才 dispatch 一次，且只在
#         workflow 已进入默认分支（dispatch 可用）时——否则立即失败并说明处置办法，不空等、不重发
#   汇总：三端各记同一个 commit SHA，全部通过时给出一致性结论
#
# Mac 脚本清单：
#   必需基础脚本（缺任一即 fail-closed，不静默跳过；按下表顺序运行，快 → 慢）：
#     scripts/test-core.sh           DSCoreTests（协议、控制环、安全闩锁、日志/录制、手柄映射、迁移、双语、WebUI、SocketCompat）
#     scripts/test-ui.sh             App 层状态回归（DSModel / HID / 手柄渲染 / 图标外观）
#     scripts/test-icon.sh           图标生成器行为
#     scripts/test-icon-gate.sh      打包图标链两道门
#     scripts/test-icon-geometry.sh  图标几何契约
#     scripts/test-star-link.sh      GitHub Star 链接回归
#     scripts/test-update.sh         Sparkle 升级链路 + 更新安全门（启动 App）
#     scripts/test-e2e.sh            打包版 E2E（启动 App + 模拟器，占用 1150/1110/6768 等端口）
#   自动发现：scripts/test-*.sh 的全部普通文件（与必需清单去重）；新增测试脚本无需改本文件，
#   按路径名字典序（LC_ALL=C）排在必需清单之后。
#
# Linux（优先实体主机，经 SSH；GitHub ubuntu-24.04 fallback 仅在明确批准后运行）
#   与 Mac/Windows 同一套 DSCoreTests（glibc/musl 原生 Swift）；不含 macOS App/UI/E2E。
# Windows（GitHub Actions，windows-2025 原生 Swift + Winsock；不是 WSL）
#   workflow：.github/workflows/full-validation.yml（pull_request 目标 beta/stable、push beta/stable、workflow_dispatch）。
#
# 环境变量：
#   MATCHSTICKS_DS_LINUX_SSH_HOST    Linux 主机（~/.ssh/config 别名或 user@host），默认 dkc-home；
#                                    SSH 原配置（ProxyCommand/密钥/跳板等）照常生效，脚本只追加
#                                    -o BatchMode=yes -o ConnectTimeout=15
#   MATCHSTICKS_DS_LINUX_SWIFT_BIN   远端 swift 可执行文件：swift（默认，按非交互 SSH 的 PATH 查找）或绝对路径。
#                                    非交互 SSH 看不到交互终端里由 swiftly/自定义 .bashrc 加的 PATH 时，用它指定；
#                                    给绝对路径时脚本会在远端把其所在目录前置到 PATH 再跑 test-core.sh
#   MATCHSTICKS_DS_LINUX_GITHUB_APPROVED  仅留空或填“允许”：实体主机 SSH 不通时，留空 = 停止并询问；
#                                    填“允许” = 本次使用 GitHub ubuntu-24.04 fallback，结果不冒充实体验证。
#                                    首次进入 stable 前用提交信息“ci: 允许使用 GitHub Linux 验证”的 PR head 提交触发；
#                                    进入 stable 后也可由脚本 dispatch 并传 linux_approval=允许。
#   MATCHSTICKS_DS_WINDOWS_WORKFLOW   workflow 文件名（默认 full-validation.yml）
#   MATCHSTICKS_DS_WINDOWS_REF        Windows 端验证的分支（默认当前分支）：其远端 tip 必须等于本地 HEAD
#   MATCHSTICKS_DS_WINDOWS_WAIT       等待 Actions 完成的最长分钟数（默认 90）
#   MATCHSTICKS_DS_TEST_PORT_WAIT     透传给 test-core.sh：固定端口被占时最多等待秒数（默认 900）
#   DEVELOPER_DIR                    macOS 完整 Xcode 路径（未设时默认 /Applications/Xcode.app）
set -uo pipefail
export GIT_TERMINAL_PROMPT=0  # 凭据不可用时让 git 立即失败，不在预检或归档阶段挂起
cd "$(dirname "$0")/.."
REPO_ROOT="$PWD"
source scripts/exit-guard.sh
if [ -f scripts/build-tuning.sh ]; then
    source scripts/build-tuning.sh
fi
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1

HOST="${MATCHSTICKS_DS_LINUX_SSH_HOST:-dkc-home}"
SWIFT_BIN="${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-swift}"
WORKFLOW="${MATCHSTICKS_DS_WINDOWS_WORKFLOW:-full-validation.yml}"
WINDOWS_REF="${MATCHSTICKS_DS_WINDOWS_REF:-}"
WINDOWS_WAIT="${MATCHSTICKS_DS_WINDOWS_WAIT:-90}"
WINDOWS_POLL_SECONDS="${MATCHSTICKS_DS_WINDOWS_POLL_SECONDS:-10}"
MATCHSTICKS_DS_TEST_PORT_WAIT="${MATCHSTICKS_DS_TEST_PORT_WAIT:-900}"
LINUX_GITHUB_APPROVAL="${MATCHSTICKS_DS_LINUX_GITHUB_APPROVED:-}"
LINUX_MODE="ssh"

# Mac 必需基础脚本（顺序即运行顺序；缺任一即失败，任何步骤都不跑）。其余 scripts/test-*.sh 自动发现。
REQUIRED_MAC_STEPS=(
    "scripts/test-core.sh"
    "scripts/test-ui.sh"
    "scripts/test-icon.sh"
    "scripts/test-icon-gate.sh"
    "scripts/test-icon-geometry.sh"
    "scripts/test-star-link.sh"
    "scripts/test-update.sh"
    "scripts/test-e2e.sh"
)
MAC_STEPS=()

KIND=full
STARTED=$SECONDS
LEADER=""
WORKERS=()
RUN_DIR=""
[ "$#" -le 1 ] || exit 2
if [ "$#" -gt 0 ]; then
    case "$1" in
        --core|--fresh|--stable) KIND="${1#--}" ;;
        -h|--help) sed -n '2,/^set -uo pipefail/{/^set -uo pipefail/!p;}' "$0"; exit 0 ;;
        *) echo "validate-all.sh: 未知参数（见 --help）" >&2; exit 2 ;;
    esac
fi

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

MAC_STATUS="未运行"; LINUX_STATUS="未运行"; WINDOWS_STATUS="未运行"
MAC_DETAIL="—"; LINUX_DETAIL="—"; WINDOWS_DETAIL="—"
SUMMARY_PRINTED=0
HEAD_SHA=""
REMOTE_DIR=""
MAC_STEP_ERR_DIR=""   # Mac 脚本 stderr 副本所在的临时目录（空 = 还没建）
MAC_STEP_RELAY_PID="" # 正在替某个 Mac 脚本转送 stderr 的后台作业（空 = 没有）
MAC_WAVE_PIDS=()      # Mac 纯离线并行波次当前在跑的后台子进程 PID

summary() {
    if [ "$KIND" = core ]; then echo "仅三端核心专项，非全量验收"; fi
    SUMMARY_PRINTED=1
    echo
    echo "== 三端验证汇总 =="
    printf '  %-8s %-8s commit=%s · %s\n' "Mac" "$MAC_STATUS" "${HEAD_SHA:-未确定}" "Mac ${MAC_DETAIL}"
    if [ "$LINUX_MODE" = "github" ]; then
        printf '  %-8s %-8s commit=%s · %s\n' "Linux" "$LINUX_STATUS" "${HEAD_SHA:-未确定}" "Linux GitHub Actions ubuntu-24.04 DSCoreTests ${LINUX_DETAIL}"
    else
        printf '  %-8s %-8s commit=%s · %s\n' "Linux" "$LINUX_STATUS" "${HEAD_SHA:-未确定}" "Linux git archive ${HEAD_SHA:-未确定} → 远端独立目录 DSCoreTests ${LINUX_DETAIL}"
    fi
    printf '  %-8s %-8s commit=%s · %s\n' "Windows" "$WINDOWS_STATUS" "${HEAD_SHA:-未确定}" "Windows GitHub Actions windows-2025 DSCoreTests ${WINDOWS_DETAIL}"
    [ "$MAC_STATUS$LINUX_STATUS$WINDOWS_STATUS" = "通过通过通过" ] && echo "三端 commit 一致：$HEAD_SHA"
    return 0
}
fail() {
    echo "validate-all.sh: $*" >&2
    [ -n "${PLATFORM:-}" ] || summary
    exit 1
}
head_unchanged() {
    local current
    if ! current="$(git rev-parse --verify HEAD 2>/dev/null)"; then
        echo "validate-all.sh: 无法复核 HEAD（固定 SHA=${HEAD_SHA}）" >&2
        return 1
    fi
    [ "$current" = "$HEAD_SHA" ] && return 0
    echo "validate-all.sh: HEAD 已从固定 SHA=$HEAD_SHA 变为 ${current}；三端结果不再属于同一 commit" >&2
    return 1
}
# 只清理本次 mktemp 创建的远端目录（REMOTE_DIR 为空 = 尚未创建）；失败路径与 Ctrl-C 同样执行
worker_cleanup() {
    local cleanup_failed=0
    if [ -n "$REMOTE_DIR" ]; then
        if ! "${SSH[@]}" "rm -rf -- '$REMOTE_DIR'" >/dev/null 2>&1; then
            cleanup_failed=1
            echo "validate-all.sh: 警告：无法清理远端临时目录 $HOST:${REMOTE_DIR}（请手动删除）" >&2
        fi
    fi
    # 自己起的后台作业只按记下的进程号收，而且只收仍是本脚本作业的那一个（进程号退出后可能被别的进程复用）
    if [ -n "$MAC_STEP_RELAY_PID" ]; then
        case " $(jobs -p 2>/dev/null) " in
            *" $MAC_STEP_RELAY_PID "*) kill "$MAC_STEP_RELAY_PID" 2>/dev/null ;;
        esac
    fi
    local wp
    for wp in ${MAC_WAVE_PIDS[@]+"${MAC_WAVE_PIDS[@]}"}; do
        [ -n "$wp" ] || continue
        kill -TERM -- "-$wp" "$wp" 2>/dev/null || true
    done
    for wp in ${MAC_WAVE_PIDS[@]+"${MAC_WAVE_PIDS[@]}"}; do
        [ -n "$wp" ] || continue
        wait "$wp" 2>/dev/null || true
    done
    MAC_WAVE_PIDS=()
    [ -z "$MAC_STEP_ERR_DIR" ] || rm -rf "$MAC_STEP_ERR_DIR"
    return "$cleanup_failed"
}
state() { python3 -IB scripts/validation_state.py "$@"; }

# 每端在独立进程组中由 Bash 直接启动，取消只发给本轮尚未回收的组。
stop_workers() {
    local pid
    for pid in ${WORKERS[@]+"${WORKERS[@]}"}; do
        [ -n "$pid" ] || continue
        kill -TERM -- "-$pid" 2>/dev/null || true
    done
    for pid in ${WORKERS[@]+"${WORKERS[@]}"}; do
        [ -n "$pid" ] || continue
        wait "$pid" 2>/dev/null || true
    done
    WORKERS=()
    if [ "$MAC_STATUS" = 运行中 ]; then MAC_STATUS=中止; fi
    if [ "$LINUX_STATUS" = 运行中 ]; then LINUX_STATUS=中止; fi
    if [ "$WINDOWS_STATUS" = 运行中 ]; then WINDOWS_STATUS=中止; fi
}
cleanup() {
    local rc="$status"
    stop_workers
    if [ -n "$LEADER" ]; then
        state finish "$LEADER" "$$" "$rc" || return 1
    fi
    echo "验证总耗时 $((SECONDS - STARTED))s · rc=$rc"
    [ "$SUMMARY_PRINTED" = 1 ] || summary
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT
trap 'exit 143' TERM
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")

# 加入 Mac 清单（去重）。返回 0 = 新加入，1 = 已存在。
add_mac_step() {
    local existing
    for existing in ${MAC_STEPS[@]+"${MAC_STEPS[@]}"}; do
        [ "$existing" = "$1" ] && return 1
    done
    MAC_STEPS+=("$1")
    return 0
}

# 本机已有 Sparkle 检出/artifact 时，将它们复制到本次远端临时目录，避免实体主机必须访问 GitHub。
# 没有完整缓存时保留正常 SwiftPM 依赖获取路径，不伪造依赖或跳过解析。
copy_sparkle_cache_if_available() {
    [ -d .build/checkouts/Sparkle ] && [ -d .build/artifacts/sparkle ] && [ -f .build/workspace-state.json ] || return 0
    command -v scp >/dev/null 2>&1 || linux_fail "本机存在 Sparkle 缓存但缺少 scp，无法把它送入远端临时目录"
    "${SSH[@]}" "mkdir -p '$REMOTE_DIR/.build/checkouts' '$REMOTE_DIR/.build/artifacts'" \
        || linux_fail "远端缓存目录创建失败"
    scp -q -o BatchMode=yes -o ConnectTimeout=15 -r .build/checkouts/Sparkle "$HOST:$REMOTE_DIR/.build/checkouts/" \
        || linux_fail "Sparkle 检出复制失败"
    scp -q -o BatchMode=yes -o ConnectTimeout=15 -r .build/artifacts/sparkle "$HOST:$REMOTE_DIR/.build/artifacts/" \
        || linux_fail "Sparkle artifact 复制失败"
    scp -q -o BatchMode=yes -o ConnectTimeout=15 .build/workspace-state.json "$HOST:$REMOTE_DIR/.build/workspace-state.json" \
        || linux_fail "Sparkle workspace 状态复制失败"
    "${SSH[@]}" "python3 -c \"import json; p='$REMOTE_DIR/.build/workspace-state.json'; d=json.load(open(p)); [a.update(path='$REMOTE_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework') for a in d['object']['artifacts']]; json.dump(d,open(p,'w'))\"" \
        || linux_fail "Sparkle workspace 状态的远端 artifact 路径更新失败"
}

# ---- [0/4] 预检：以下任何一项不过，都不得运行测试、SSH 或 Actions ----
preflight() {
    local value missing tool step path discovered discovered_count=0 dirty_sample
    local has_tauri_step=0 tauri_missing="" tauri_tool
    pf() { echo "validate-all.sh: 预检失败：$*（未运行任何测试、SSH 或 Actions）" >&2; exit 1; }

    [ -z "${MATCHSTICKS_DRIVER_STAION_TEST_ONLY:-}" ] || pf "拒绝过滤 DSCoreTests"
    # 环境变量（会被拼进远端命令 / gh 参数，逐项校验）
    case "$MATCHSTICKS_DS_TEST_PORT_WAIT" in
        ''|*[!0-9]*) pf "MATCHSTICKS_DS_TEST_PORT_WAIT 必须是非负整数秒数（得到：${MATCHSTICKS_DS_TEST_PORT_WAIT}）" ;;
    esac
    case "$WINDOWS_WAIT" in
        ''|*[!0-9]*) pf "MATCHSTICKS_DS_WINDOWS_WAIT 必须是非负整数分钟数（得到：${WINDOWS_WAIT}）" ;;
    esac
    case "$WINDOWS_POLL_SECONDS" in
        ''|0|*[!0-9]*) pf "MATCHSTICKS_DS_WINDOWS_POLL_SECONDS 必须是正整数秒数（得到：${WINDOWS_POLL_SECONDS}）" ;;
    esac
    # 远端 swift 路径会被拼进远端 shell 命令：只接受纯路径字符（拒绝空格/引号/分号等），防止误配置变成任意命令
    case "$SWIFT_BIN" in
        ''|*[!A-Za-z0-9_./-]*) pf "MATCHSTICKS_DS_LINUX_SWIFT_BIN 只能是 swift 或绝对路径（允许字符 A-Z a-z 0-9 _ . / -；得到：${SWIFT_BIN}）" ;;
    esac
    case "$SWIFT_BIN" in
        /*) REMOTE_PATH_PREFIX="PATH='$(dirname "$SWIFT_BIN")':\$PATH " ;;
        *)  [ "$SWIFT_BIN" = "swift" ] || pf "MATCHSTICKS_DS_LINUX_SWIFT_BIN 含目录时必须是绝对路径（得到：${SWIFT_BIN}）"
            REMOTE_PATH_PREFIX="" ;;
    esac
    case "$LINUX_GITHUB_APPROVAL" in
        ''|允许) ;;
        *) pf "MATCHSTICKS_DS_LINUX_GITHUB_APPROVED 只能留空或填“允许”；其他值不代表用户明确批准" ;;
    esac
    case "$WORKFLOW" in
        ''|*[!A-Za-z0-9._-]*|.*/*) pf "MATCHSTICKS_DS_WINDOWS_WORKFLOW 只能是 .github/workflows/ 下的文件名（得到：${WORKFLOW}）" ;;
    esac
    case "$HOST" in
        '') pf "MATCHSTICKS_DS_LINUX_SSH_HOST 不能为空" ;;
    esac

    # 所需工具（本脚本直接调用的）
    missing=""
    for tool in git swift ssh gh mkfifo python3; do
        command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
    done
    [ -z "$missing" ] || pf "缺少工具：$missing"

    # 仓库根
    [ -f Package.swift ] || pf "当前目录不是仓库根（缺少 Package.swift）"
    [ "$(git rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] || pf "当前目录不是 git 工作树"

    # Mac 清单：必需基础脚本必须齐全（fail-closed），再并入自动发现
    missing=""
    for step in "${REQUIRED_MAC_STEPS[@]}"; do
        [ -f "$step" ] || missing="$missing $step"
    done
    [ -z "$missing" ] || pf "Mac 清单缺少必需脚本：${missing}（集成对应分支后必须存在并运行；不得静默跳过）"
    discovered="$(for path in scripts/test-*.sh; do [ -f "$path" ] && printf '%s\n' "$path"; done | LC_ALL=C sort)"
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        discovered_count=$((discovered_count + 1))
    done <<EOF
$discovered
EOF
    # 必需清单里的脚本都叫 scripts/test-*.sh，自动发现数到的至少有这么多；数少了说明发现这一步自己出了错，不带着残缺的清单往下跑
    [ "$discovered_count" -ge "${#REQUIRED_MAC_STEPS[@]}" ] \
        || pf "自动发现 scripts/test-*.sh 只数到 ${discovered_count} 个，少于必需清单的 ${#REQUIRED_MAC_STEPS[@]} 个；清单不完整，不继续"
    echo "Mac 脚本清单（必需 ${#REQUIRED_MAC_STEPS[@]} 个 + 自动发现 ${discovered_count} 个 scripts/test-*.sh，去重后按下列顺序各跑一次）："
    for step in "${REQUIRED_MAC_STEPS[@]}"; do
        add_mac_step "$step"
        echo "  $step  必需"
    done
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        if add_mac_step "$path"; then echo "  $path  自动发现"; fi
    done <<EOF
$discovered
EOF

    if [ "$KIND" = core ]; then
        MAC_STEPS=(scripts/test-core.sh)
        echo "本轮仅执行三端核心专项"
    fi
    # Tauri 壳前置（#490）：清单含 scripts/test-tauri-shell.sh 时，在预检一次性查齐 app/node_modules
    # 与 test-tauri-shell.sh 用到的 cargo / node / npx；缺失只报错指引，绝不自动联网 npm ci。
    # 放在 ls-remote / gh / SSH 探测之前：缺前置时 0 测试脚本、0 SSH、0 gh。
    for step in ${MAC_STEPS[@]+"${MAC_STEPS[@]}"}; do
        if [ "$step" = "scripts/test-tauri-shell.sh" ]; then has_tauri_step=1; break; fi
    done
    if [ "$has_tauri_step" -eq 1 ]; then
        if [ ! -d "$REPO_ROOT/app/node_modules" ]; then
            tauri_missing="$tauri_missing app/node_modules"
        fi
        for tauri_tool in cargo node npx; do
            if ! command -v "$tauri_tool" >/dev/null 2>&1; then
                tauri_missing="$tauri_missing $tauri_tool"
            fi
        done
        if [ -n "$tauri_missing" ]; then
            pf "scripts/test-tauri-shell.sh 前置缺失（${tauri_missing# }）；请先在仓库根执行 cd app && npm ci 准备 app/node_modules，并安装 Rust 工具链（cargo，见 https://rustup.rs）与 Node.js >= 20（含 node/npx）；本脚本预检不自动安装依赖"
        fi
    fi

    # 工作树必须干净：Mac 端只验证已提交的 HEAD（否则三端验证的不是同一个 commit）
    value="$(git status --porcelain)" || pf "无法读取工作树状态"
    if [ -n "$value" ]; then
        dirty_sample="$(printf '%s' "$value" | head -3 | tr '\n' ' ')"
        pf "工作树有未提交改动，先提交：${dirty_sample}"
    fi

    # HEAD 已推送且与 origin 一致（一次只读 ls-remote，不 fetch、不 push）
    HEAD_SHA="$(git rev-parse --verify HEAD 2>/dev/null)"
    case "$HEAD_SHA" in
        *[!0-9a-f]*|'') pf "无法读取 HEAD 的提交 SHA（得到：${HEAD_SHA:-空}）" ;;
    esac
    [ -n "$WINDOWS_REF" ] || WINDOWS_REF="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
    [ -n "$WINDOWS_REF" ] && [ "$WINDOWS_REF" != "HEAD" ] \
        || pf "当前处于 detached HEAD：请用 MATCHSTICKS_DS_WINDOWS_REF 指定远端分支（其远端 tip 必须等于本地 HEAD；Windows 端按它查运行/触发 dispatch）"
    git check-ref-format --branch "$WINDOWS_REF" >/dev/null 2>&1 || pf "MATCHSTICKS_DS_WINDOWS_REF 不是合法分支名：$WINDOWS_REF"
    value="$(git ls-remote --exit-code --heads origin "refs/heads/$WINDOWS_REF" 2>&1)"
    case "$?" in
        0) ;;
        2) pf "分支 $WINDOWS_REF 尚未推送到 origin（本地 HEAD $HEAD_SHA 不在远端）；先推送再验证（本脚本不替用户 push）" ;;
        *) pf "无法访问 origin（git ls-remote 失败，不自动重试）：$value" ;;
    esac
    REMOTE_SHA="$(printf '%s\n' "$value" | sed -n '1s/^\([0-9a-f]*\)[[:space:]].*/\1/p')"
    [ "$REMOTE_SHA" = "$HEAD_SHA" ] \
        || pf "本地 HEAD $HEAD_SHA 与 origin/${WINDOWS_REF}（${REMOTE_SHA:-无}）不一致；先推送（本脚本不替用户 push）"

    # gh 已登录（Windows 端靠它读取运行；只读一次，失败不重试）
    value="$(gh auth status 2>&1)"
    [ "$?" = "0" ] || pf "gh 未登录（gh auth login）：$value"

    # workflow 文件已提交（工作树已确认干净，磁盘上有 = HEAD 内有）
    [ -f ".github/workflows/$WORKFLOW" ] || pf "缺少 .github/workflows/${WORKFLOW}（Windows 端的验证 workflow）"

    # 实体 Linux 主机优先：SSH 不通时先停，不跑其他平台。只有用户明确批准后才进入 GitHub Linux fallback。
    REMOTE_PROBE='echo "uname=$(uname -s)"; echo "bash=$(command -v bash || true)"; echo "tar=$(command -v tar || true)"; echo "mktemp=$(command -v mktemp || true)"; echo "swift=$('"$SWIFT_BIN"' --version 2>&1 | head -1)"'
    probe="$("${SSH[@]}" "$REMOTE_PROBE" 2>&1)"
    if [ "$?" -ne 0 ]; then
        if [ "$LINUX_GITHUB_APPROVAL" = "允许" ]; then
            LINUX_MODE="github"
            LINUX_DETAIL="github ubuntu-24.04 · 用户已批准"
        else
            LINUX_STATUS="不可达"
            fail "Linux 主机 ${HOST} 不可达，已停止：${probe}。是否允许使用 GitHub 提供的 Linux 环境进行验证？请用户明确回答“允许”后，以 MATCHSTICKS_DS_LINUX_GITHUB_APPROVED=允许 重跑；未授权时不自动切云端，云端结果也不冒充实体验证"
        fi
    fi

    echo "预检通过：commit=${HEAD_SHA}（分支 $WINDOWS_REF 已推送且与 origin 一致；工作树干净；Linux=${LINUX_MODE}）"
}
preflight
export MATCHSTICKS_DS_TEST_PORT_WAIT
STATE_DIR="$(state root)" || fail "无法读取共享目录"
claim="$(state claim "$$" "$HEAD_SHA" "$KIND" "$HOST" "$SWIFT_BIN" "$LINUX_MODE" "$WORKFLOW" "$WINDOWS_REF" "$WINDOWS_WAIT")" || fail "调度登记失败"
RUN_ID="${claim#* }"
RUN_DIR="$STATE_DIR/$RUN_ID"
if [ "${claim%% *}" = follow ]; then
    echo "订阅进行中的 $KIND 验证 $RUN_ID · $HEAD_SHA"
    while :; do
        rc="$(state status "$RUN_ID" "$HEAD_SHA")" || fail "订阅失效"
        [ "$rc" = running ] || break
        [ "$((SECONDS - STARTED))" -lt 14400 ] || fail "订阅超时，不终止原任务"
        sleep 2
    done
    echo "订阅等待 $((SECONDS - STARTED))s"
    head_unchanged || fail "订阅期间 HEAD 变化"
    changes="$(git status --porcelain)" || fail "订阅期间无法检查工作树"
    [ -z "$changes" ] || fail "订阅期间工作树出现改动"
    [ "$rc" = 0 ] && [ -s "$RUN_DIR/summary" ] || fail "原验证未通过或缺少汇总（rc=${rc}）"
    cat "$RUN_DIR/summary" || fail "无法读取汇总"
    SUMMARY_PRINTED=1
    matchsticks_exit_guard_exit 0
fi
LEADER="$RUN_ID"
export MATCHSTICKS_DS_METRICS_FILE="${MATCHSTICKS_DS_METRICS_FILE:-$RUN_DIR/metrics.jsonl}"
echo "本轮 $KIND 验证 $RUN_ID"


# 从 stderr 副本里挑出 bash 自己报的展开 / 语法错误：打头的是仓库里的脚本名（scripts/xxx.sh；被 source 的文件也算），
# 后面是未定义变量、替换写错、语法错误这一类。「line N:  PID Terminated: 15  命令」是作业被信号结束的通报，不算。
# 只认 bash 的英文与中文措辞；别的语言下认不出来（本机 bash 3.2 与 Git Bash 都只出英文）。
mac_step_swallowed_errors() { # $1=stderr 副本；挑出的行输出到 stdout
    {
        LC_ALL=C grep -a -E '(^|[^A-Za-z0-9_./-])scripts/[A-Za-z0-9_.-]+\.sh: (line |行 )?[0-9]+: [^ ]' "$1" 2>/dev/null || true
    } | LC_ALL=C grep -a -E 'unbound variable|bad substitution|parameter null|syntax error|unexpected EOF|未绑定的变量|语法错误' || true
}
mac_step_relay_stderr() { # 后台作业：stdin 是 fifo；逐行立即写到本脚本的 stderr，并追加进 $step_err
    local line=''
    while IFS= read -r line; do
        printf '%s\n' "$line" >> "$step_err"
        printf '%s\n' "$line" >&2
    done
    [ -z "$line" ] || { printf '%s' "$line" >> "$step_err"; printf '%s' "$line" >&2; }
}

# 纯离线隔离脚本白名单（ADR-0035）：仅收录确认不碰固定端口、不起 App/GUI、不跑实时性能观测窗、各自使用
# 独立 mktemp 临时目录的脚本；未来新增 scripts/test-*.sh 默认 fail-closed 走串行通道。
mac_is_offline_wave_step() { # $1=step path
    case "$1" in
        scripts/test-validation-scripts.sh|\
        scripts/test-ui-data-isolation.sh|\
        scripts/test-resource-monitor.sh|\
        scripts/test-room-p7.sh|\
        scripts/test-room-bench.sh|\
        scripts/test-port-lock.sh|\
        scripts/test-star-link.sh|\
        scripts/test-mds-ble-build.sh|\
        scripts/test-codesign-requirement.sh|\
        scripts/test-icon.sh|\
        scripts/test-icon-gate.sh|\
        scripts/test-icon-geometry.sh|\
        scripts/test-install-channel.sh|\
        scripts/test-release-key.sh|\
        scripts/test-update-feed-server.sh|\
        scripts/test-diagnostics-worker.sh|\
        scripts/test-defaults-domain-diff.sh|\
        scripts/test-docs.sh|\
        scripts/test-exit-guard.sh|\
        scripts/test-validation-offscreen.sh|\
        scripts/test-background-performance-report.sh)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

mac_offline_wave_priority() { # $1=step path -> 越小越先调度（按耗时降序 LPT 均衡三路）
    case "$1" in
        scripts/test-validation-scripts.sh) echo 10 ;;
        scripts/test-ui-data-isolation.sh) echo 20 ;;
        scripts/test-resource-monitor.sh) echo 30 ;;
        scripts/test-room-p7.sh) echo 40 ;;
        scripts/test-room-bench.sh) echo 50 ;;
        scripts/test-port-lock.sh) echo 60 ;;
        scripts/test-mds-ble-build.sh) echo 70 ;;
        scripts/test-star-link.sh) echo 80 ;;
        *) echo 90 ;;
    esac
}

mac_run_serial_step() { # $1=step path
    local step="$1" step_start=$SECONDS step_err step_status=0 step_wait=0 step_swallowed
    echo "-- Mac：$step"
    MAC_DETAIL="$MAC_DETAIL · ${step#scripts/}"
    step_err="$MAC_STEP_ERR_DIR/${step#scripts/}.err"
    mkfifo "$step_err.pipe" || mac_fail "建不出管道 $step_err.pipe"
    # 转送放在后台作业里：不开作业控制时后台作业不跟着 Ctrl-C 一起死，被打断的那一轮里脚本收尾写到 stderr 的内容照样透传
    mac_step_relay_stderr < "$step_err.pipe" &
    MAC_STEP_RELAY_PID=$!
    case "$step" in
        scripts/test-port-lock.sh|scripts/test-validation-scripts.sh)
            MATCHSTICKS_DS_METRICS_FILE="" bash "$step" 2> "$step_err.pipe" || step_status=$? ;;
        scripts/test-ui.sh)
            if [ "$KIND" != core ]; then
                MATCHSTICKS_DS_SKIP_PREBUILD=1 bash "$step" 2> "$step_err.pipe" || step_status=$?
            else
                bash "$step" 2> "$step_err.pipe" || step_status=$?
            fi ;;
        *) bash "$step" 2> "$step_err.pipe" || step_status=$? ;;
    esac
    # 写端全部关了转送才退出。有进程一直抓着这条 stderr 不放时它不退出：最多等 5 秒，然后收掉自己的这个作业
    while kill -0 "$MAC_STEP_RELAY_PID" 2>/dev/null && [ "$step_wait" -lt 50 ]; do
        sleep 0.1
        step_wait=$((step_wait + 1))
    done
    if [ "$step_wait" -ge 50 ] && kill -0 "$MAC_STEP_RELAY_PID" 2>/dev/null; then
        echo "validate-all.sh: 警告：$step 退出后仍有进程抓着它的 stderr 不放，不再转送它的后续输出" >&2
        kill "$MAC_STEP_RELAY_PID" 2>/dev/null
    fi
    wait "$MAC_STEP_RELAY_PID" 2>/dev/null
    MAC_STEP_RELAY_PID=""
    rm -f "$step_err.pipe"
    echo "Mac $step 耗时 $((SECONDS - step_start))s · rc=$step_status"
    [ "$step_status" -eq 0 ] || mac_fail "$step 失败"
    step_swallowed="$(mac_step_swallowed_errors "$step_err")"
    if [ -n "$step_swallowed" ]; then
        printf '%s\n' "$step_swallowed" | sed 's/^/    /' >&2
        mac_fail "$step 以 0 退出，但 stderr 里有 bash 自己报的错（上面带缩进的行）：错误被吞掉了，按失败处理"
    fi
}

mac_run_offline_wave() { # $@=offline steps; 受控并发（默认 3 路），完整保留逐脚本退出码与 stderr 吞错检查（#386）
    local max_jobs="${MATCHSTICKS_DS_MAC_WAVE_JOBS:-3}"
    case "$max_jobs" in ''|*[!0-9]*) max_jobs=1 ;; esac
    [ "$max_jobs" -lt 1 ] && max_jobs=1
    if [ "$max_jobs" -eq 1 ] || [ "$#" -le 1 ]; then
        local s
        for s in "$@"; do mac_run_serial_step "$s"; done
        return 0
    fi
    local ordered=() line s
    while IFS= read -r line; do
        [ -n "$line" ] && ordered+=("${line#* }")
    done < <(for s in "$@"; do printf '%03d %s\n' "$(mac_offline_wave_priority "$s")" "$s"; done | LC_ALL=C sort)

    echo "-- Mac 纯离线波次（${#ordered[@]} 个隔离脚本，最多 ${max_jobs} 路并行；固定端口/GUI/后台性能观测窗严格独占）--"
    local wave_start=$SECONDS
    local active_pids=() active_steps=() active_starts=()
    local next_idx=0 total="${#ordered[@]}" failed_msg=""
    while [ "$next_idx" -lt "$total" ] || [ "${#active_pids[@]}" -gt 0 ]; do
        while [ -z "$failed_msg" ] && [ "$next_idx" -lt "$total" ] && [ "${#active_pids[@]}" -lt "$max_jobs" ]; do
            local step="${ordered[$next_idx]}"
            local base="${step#scripts/}"
            local out_f="$MAC_STEP_ERR_DIR/${base}.out"
            local err_f="$MAC_STEP_ERR_DIR/${base}.err"
            MAC_DETAIL="$MAC_DETAIL · $base"
            # 非交互 Bash 在无作业控制的 & 子进程中会忽略 SIGINT/SIGQUIT（#624），
            # 导致 test-resource-monitor.sh 等信号回归无法安装 INT trap；开启 set -m 让每个波次任务
            # 在独立进程组内保留默认信号处置，并在异常中止时按进程组整树回收。
            set -m
            case "$step" in
                scripts/test-port-lock.sh|scripts/test-validation-scripts.sh)
                    MATCHSTICKS_DS_METRICS_FILE="" bash "$step" </dev/null > "$out_f" 2> "$err_f" & ;;
                *)
                    bash "$step" </dev/null > "$out_f" 2> "$err_f" & ;;
            esac
            local pid=$!
            set +m
            active_pids+=("$pid")
            active_steps+=("$step")
            active_starts+=("$SECONDS")
            MAC_WAVE_PIDS=("${active_pids[@]}")
            next_idx=$((next_idx + 1))
        done

        local progressed=0 i=0
        local new_pids=() new_steps=() new_starts=()
        while [ "$i" -lt "${#active_pids[@]}" ]; do
            local pid="${active_pids[$i]}"
            local step="${active_steps[$i]}"
            local started_at="${active_starts[$i]}"
            if kill -0 "$pid" 2>/dev/null; then
                new_pids+=("$pid")
                new_steps+=("$step")
                new_starts+=("$started_at")
            else
                progressed=1
                local rc=0
                wait "$pid" || rc=$?
                local base="${step#scripts/}"
                local out_f="$MAC_STEP_ERR_DIR/${base}.out"
                local err_f="$MAC_STEP_ERR_DIR/${base}.err"
                echo "-- Mac：$step"
                [ -s "$out_f" ] && cat "$out_f"
                [ -s "$err_f" ] && cat "$err_f" >&2
                echo "Mac $step 耗时 $((SECONDS - started_at))s · rc=$rc"
                if [ "$rc" -ne 0 ] && [ -z "$failed_msg" ]; then
                    failed_msg="$step 失败"
                elif [ "$rc" -eq 0 ] && [ -z "$failed_msg" ]; then
                    local step_swallowed
                    step_swallowed="$(mac_step_swallowed_errors "$err_f")"
                    if [ -n "$step_swallowed" ]; then
                        printf '%s\n' "$step_swallowed" | sed 's/^/    /' >&2
                        failed_msg="$step 以 0 退出，但 stderr 里有 bash 自己报的错（上面带缩进的行）：错误被吞掉了，按失败处理"
                    fi
                fi
            fi
            i=$((i + 1))
        done
        active_pids=(${new_pids[@]+"${new_pids[@]}"})
        active_steps=(${new_steps[@]+"${new_steps[@]}"})
        active_starts=(${new_starts[@]+"${new_starts[@]}"})
        MAC_WAVE_PIDS=(${active_pids[@]+"${active_pids[@]}"})
        if [ -n "$failed_msg" ]; then
            for pid in ${active_pids[@]+"${active_pids[@]}"}; do
                kill -TERM -- "-$pid" "$pid" 2>/dev/null || true
            done
            for pid in ${active_pids[@]+"${active_pids[@]}"}; do
                wait "$pid" 2>/dev/null || true
            done
            MAC_WAVE_PIDS=()
            mac_fail "$failed_msg"
        fi
        [ "$progressed" -eq 1 ] || sleep 0.2
    done
    echo "Mac 纯离线波次完成（${total} 个脚本），总耗时 $((SECONDS - wave_start))s"
}

run_mac() {
# ---- [1/4] Mac：当前 HEAD ----
echo
echo "== [1/4] Mac 本机：commit=$HEAD_SHA =="
MAC_STATUS="运行中"
MAC_DETAIL="swift build"
mac_fail() { MAC_STATUS="失败"; MAC_DETAIL="${MAC_DETAIL} ✗"; fail "Mac $*"; }
head_unchanged || mac_fail "开始前 HEAD 已改变或无法复核"
if [ "$KIND" = fresh ] || [ "$KIND" = stable ]; then
    export MATCHSTICKS_DS_FRESH_BUILD=1
    export MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS="${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-180}"
else
    export MATCHSTICKS_DS_FRESH_BUILD="${MATCHSTICKS_DS_FRESH_BUILD:-0}"
    export MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS="${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-60}"
fi
if [ "$KIND" != core ]; then
    if declare -F matchsticks_swift_build >/dev/null 2>&1; then
        matchsticks_swift_build || mac_fail "swift build 失败"
    else
        swift build || mac_fail "swift build 失败"
    fi
fi
# 被吞掉的错误：下级脚本靠退出码判成败，但展开错误出在 "$(...)" 或 <(...) 里时，各版本的 bash 都让外层命令
# 照常成功，脚本接着跑到末尾、以 0 退出，只在 stderr 留一行 bash 自己报的错（scripts/exit-guard.sh 看不到这一种，#386）。
# 所以每个脚本的 stderr 经 fifo 或独立文件另存一份供下面的检查。
MAC_STEP_ERR_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-validate-all-stderr.XXXXXX")" \
    || mac_fail "建不出存放 stderr 副本的临时目录"

local serial_before=() offline_wave=() serial_after=() step
for step in "${MAC_STEPS[@]}"; do
    if [ "$step" = "scripts/test-core.sh" ]; then
        serial_before+=("$step")
    elif mac_is_offline_wave_step "$step"; then
        offline_wave+=("$step")
    else
        serial_after+=("$step")
    fi
done

for step in ${serial_before[@]+"${serial_before[@]}"}; do
    mac_run_serial_step "$step"
done
if [ "${#offline_wave[@]}" -gt 0 ]; then
    mac_run_offline_wave "${offline_wave[@]}"
fi
for step in ${serial_after[@]+"${serial_after[@]}"}; do
    mac_run_serial_step "$step"
done

rm -rf "$MAC_STEP_ERR_DIR"
MAC_STEP_ERR_DIR=""
MAC_STATUS="通过"

}
run_linux() {
# ---- [2/4] Linux：实体主机优先；只有明确批准时才走 GitHub Linux fallback ----
if [ "$LINUX_MODE" = "github" ]; then
    echo
    echo "== [2/4] Linux：GitHub ubuntu-24.04 fallback（用户已批准；不冒充实体验证）=="
    LINUX_STATUS="待云端"
else
    echo
    echo "== [2/4] Linux：git archive $HEAD_SHA → 实体 SSH 主机 =="
    LINUX_STATUS="运行中"
linux_fail() { LINUX_STATUS="失败"; fail "Linux $*"; }
# 一次 SSH 探测远端环境（系统 / 解包与建目录所需工具 / Swift 版本）；连接失败即停，不重试
REMOTE_PROBE='echo "uname=$(uname -s)"; echo "bash=$(command -v bash || true)"; echo "tar=$(command -v tar || true)"; echo "mktemp=$(command -v mktemp || true)"; echo "swift=$('"$SWIFT_BIN"' --version 2>&1 | head -1)"'
probe="$("${SSH[@]}" "$REMOTE_PROBE" 2>&1)"
[ "$?" = "0" ] || linux_fail "无法 SSH 到主机 ${HOST}（不自动重试）：$probe"
remote_uname="$(printf '%s\n' "$probe" | sed -n 's/^uname=//p')"
remote_bash="$(printf '%s\n' "$probe" | sed -n 's/^bash=//p')"
remote_tar="$(printf '%s\n' "$probe" | sed -n 's/^tar=//p')"
remote_mktemp="$(printf '%s\n' "$probe" | sed -n 's/^mktemp=//p')"
remote_swift="$(printf '%s\n' "$probe" | sed -n 's/^swift=//p')"
[ "$remote_uname" = "Linux" ] || linux_fail "$HOST 不是 Linux（uname -s = ${remote_uname:-空}）；不得用其他系统冒充 Linux 端"
[ -n "$remote_bash" ] && [ -n "$remote_tar" ] && [ -n "$remote_mktemp" ] \
    || linux_fail "$HOST 缺少解包/建目录所需工具（bash=${remote_bash:-无} tar=${remote_tar:-无} mktemp=${remote_mktemp:-无}）"
remote_major="$(printf '%s' "$remote_swift" | sed -nE 's/.*Swift version ([0-9]+)\..*/\1/p')"
if [ -z "$remote_major" ]; then
    linux_fail "$HOST 上找不到 swift（${remote_swift}）。非交互 SSH 看到的 PATH 与交互终端不同：Swift 装在非标准位置时请设 MATCHSTICKS_DS_LINUX_SWIFT_BIN=/绝对路径/swift；未安装则先装 swift.org 6.x 工具链或 swiftly"
fi
[ "$remote_major" -ge 6 ] || linux_fail "$HOST 的 Swift 版本不满足 swift-tools-version 6.0：${remote_swift}"
# 每次运行一个全新的远端目录：不做任何删除式同步，退出时只删这一个目录
remote_tmp_raw="$("${SSH[@]}" 'umask 077 && mktemp -d "${TMPDIR:-/tmp}/matchsticks-driver-staion-validation.XXXXXX"' 2>&1)"
[ "$?" = "0" ] || linux_fail "无法在 $HOST 上用 mktemp -d 创建独立临时目录：${remote_tmp_raw}"
# 只接受「绝对路径 + 末段以 matchsticks-driver-staion-validation. 开头 + 仅含保守字符集」的单行路径（它会被拼进远端 rm -rf）
case "$remote_tmp_raw" in
    /*/matchsticks-driver-staion-validation.*) ;;
    *) linux_fail "$HOST 的 mktemp 返回了意外路径（拒绝使用）：$remote_tmp_raw" ;;
esac
if [ "$(printf '%s\n' "$remote_tmp_raw" | wc -l | tr -d ' ')" != "1" ] \
    || printf '%s' "$remote_tmp_raw" | LC_ALL=C grep -q '[^A-Za-z0-9._/:-]'; then
    linux_fail "远端临时目录不是单行路径或含不允许的字符（拒绝使用）：$remote_tmp_raw"
fi
REMOTE_DIR="$remote_tmp_raw"
echo "远端临时目录：$HOST:${REMOTE_DIR}（仅本次使用，退出时删除）"
# 归档和测试前检查 /tmp 与根分区：缓存虽已隔离到本次目录，可用空间不足仍须明确拒绝，不能等编译写满
remote_df="$("${SSH[@]}" 'df -Pk /tmp /' 2>&1)"
[ "$?" = "0" ] || linux_fail "无法读取远端 /tmp 与根分区可用空间（df 失败；未运行 DSCoreTests）：${remote_df}"
space_status=0
printf '%s\n' "$remote_df" | awk '
    NR > 1 {
        count++
        if ($4 < 1048576) {
            printf("可用空间不足：%s 仅 %d KiB（至少需要 1048576 KiB）\n", $6, $4)
            insufficient=1
        }
    }
    END {
        if (count != 2) {
            printf("df 预检需要 /tmp 与 / 两行记录，实际 %d 行\n", count)
            exit 1
        }
        if (insufficient) exit 1
    }' || space_status=$?
[ "$space_status" = "0" ] || linux_fail "远端 /tmp 与根分区可用空间预检失败（各需至少 1 GiB；未运行 DSCoreTests）：${remote_df}"
# 只同步 Mac 开始前固定的 SHA：git archive 输出不含 .git、未跟踪文件与被忽略的本地文件；经 stdin 送入远端 tar，无 --delete
git archive --format=tar "$HEAD_SHA" | "${SSH[@]}" "tar -xf - -C '$REMOTE_DIR'"
archive_status=("${PIPESTATUS[@]}")
[ "${archive_status[0]}" = "0" ] || linux_fail "git archive ${HEAD_SHA} 失败（退出码 ${archive_status[0]}；141 = 远端提前关闭了管道，原因见上方 ssh/tar 报错）"
[ "${archive_status[1]}" = "0" ] || linux_fail "远端解包失败（ssh / tar 退出码 ${archive_status[1]}）"
# Package.swift 已按 #if os(macOS) 条件化 Sparkle 后，Linux 无需再传 Sparkle 缓存（ADR-0035）。
if ! grep -Fq '#if os(macOS)' Package.swift 2>/dev/null; then
    copy_sparkle_cache_if_available
fi
# 远端 PATH 沿用上面实际探测成功的 swift；SwiftPM/Clang 缓存全部留在本次目录，不写根分区默认缓存位置。
# 常规 full/core 启用受控增量编译缓存（非阻塞锁、rsync --checksum 同步同一 SHA）；--fresh/--stable 禁用以保冷编复验。
linux_inc_cache=1
if [ "$KIND" = fresh ] || [ "$KIND" = stable ]; then
    linux_inc_cache=0
elif [ "${MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE+x}" = "x" ]; then
    linux_inc_cache="$MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE"
fi
remote_test_env="${REMOTE_PATH_PREFIX}SWIFTPM_CACHE_PATH='${REMOTE_DIR}/swiftpm-cache' SWIFTPM_MANIFEST_CACHE=local CLANG_MODULE_CACHE_PATH='${REMOTE_DIR}/clang-module-cache' MATCHSTICKS_DS_LINUX_INCREMENTAL_CACHE=${linux_inc_cache} "
if ! "${SSH[@]}" "cd '$REMOTE_DIR' && ${remote_test_env}MATCHSTICKS_DS_TEST_PORT_WAIT=${MATCHSTICKS_DS_TEST_PORT_WAIT} bash scripts/test-core.sh"; then
    linux_fail "主机 $HOST 上 DSCoreTests 失败"
fi
head_unchanged || linux_fail "验证结束时 HEAD 已改变或无法复核"
LINUX_STATUS="通过"
LINUX_DETAIL="host=$HOST · ${remote_swift} ✓"
fi

}
run_windows() {
# ---- [3/4] Windows：GitHub Actions 原生 Swift DSCoreTests，headSha == HEAD ----
echo
echo "== [3/4] Windows：GitHub Actions 原生 Swift DSCoreTests（headSha == ${HEAD_SHA}）=="
WINDOWS_STATUS="运行中"
windows_fail() {
    WINDOWS_STATUS="失败"
    [ "$LINUX_MODE" != "github" ] || LINUX_STATUS="失败"
    fail "Windows $*"
}
# workflowName 才是 YAML 顶层的工作流名。使用 run-name 时，name 是本次运行标题（#618）。
WF_NAME="$(sed -n 's/^name:[[:space:]]*//p' ".github/workflows/$WORKFLOW" | head -1)"
DQ='"'
SQ="'"
case "$WF_NAME" in
    $DQ*) WF_NAME="${WF_NAME#$DQ}" ;;
    $SQ*) WF_NAME="${WF_NAME#$SQ}" ;;
esac
case "$WF_NAME" in
    *$DQ) WF_NAME="${WF_NAME%$DQ}" ;;
    *$SQ) WF_NAME="${WF_NAME%$SQ}" ;;
esac
[ -n "$WF_NAME" ] || WF_NAME="$WORKFLOW"
# gh 的 jq 表达式：每条运行一行 TSV。字段故意不留空值——bash 的 read 会把连续制表符合并成一个分隔符，
# 空字段会让后面的列错位；所以 status/conclusion 合成一个字段，缺失的分支名用占位符 "?"（git 分支名不允许 ?）
RUNS_JQ='.[] | [.databaseId, .event, .headSha, (.status + "/" + (.conclusion // "")), ((.headBranch // "") | if . == "" then "?" else . end), .workflowName, .url, (.displayTitle | startswith("Linux fallback for Windows run "))] | @tsv'
WORKFLOWS_JQ='.[] | [.path, .state] | @tsv'

RUNS_FIELDS=databaseId,event,headSha,status,conclusion,headBranch,workflowName,url,displayTitle
RUN_IDS=(); RUN_EVENTS=(); RUN_STATES=(); RUN_URLS=()
# 读取 headSha == HEAD_SHA 的运行（一条 gh 调用，失败即停、不重试），筛出本 workflow 可消费的运行：
#   pull_request（目标 beta/stable，由 workflow 触发器限定）、push 到 beta/stable、对本分支的 workflow_dispatch
refresh_runs() {
    local listing id event sha state branch name url linux_only
    dispatch_seen=0
    RUN_IDS=(); RUN_EVENTS=(); RUN_STATES=(); RUN_URLS=()
    listing="$(gh run list --workflow "$WORKFLOW" --commit "$HEAD_SHA" --limit 50 --json "$RUNS_FIELDS" --jq "$RUNS_JQ" 2>&1)"
    [ "$?" = "0" ] || windows_fail "读取 Actions 运行列表失败（不自动重试）：$listing"
    while IFS=$'\t' read -r id event sha state branch name url linux_only; do
        [ -n "$id" ] || continue
        [ "$sha" = "$HEAD_SHA" ] || continue
        [ "$name" = "$WF_NAME" ] || continue
        case "$event" in
            pull_request) ;;
            push) case "$branch" in beta|stable) ;; *) continue ;; esac ;;
            workflow_dispatch) [ "$branch" = "$WINDOWS_REF" ] || continue ;;
            *) continue ;;
        esac
        if [ "$DISPATCH_ONLY" = 1 ] && [ "$id" != "$PUSH_ID" ]; then
            [ "$event" = workflow_dispatch ] || continue
            [ -z "$DISPATCH_ID" ] || [ "$id" = "$DISPATCH_ID" ] || continue
            case " $OLD_IDS " in *" $id "*) continue ;; esac
            dispatch_seen=1
        elif [ "$event" = workflow_dispatch ] && [ "$linux_only" = true ]; then
            continue
        fi
        RUN_IDS+=("$id"); RUN_EVENTS+=("$event"); RUN_STATES+=("$state"); RUN_URLS+=("$url")
    done <<EOF
$listing
EOF
    return 0
}
describe_runs() {
    local i=0 text=""
    while [ "$i" -lt "${#RUN_IDS[@]}" ]; do
        text="${text:+$text, }${RUN_EVENTS[$i]} run ${RUN_IDS[$i]}=${RUN_STATES[$i]} ${RUN_URLS[$i]}"
        i=$((i + 1))
    done
    printf '%s' "$text"
}

DISPATCH_ONLY=0
PUSH_ID=""
DISPATCH_ID=""
OLD_IDS=""
refresh_runs
# push 和验证入口接近同时启动时，先给 GitHub 短暂的索引时间（按 5s 渐进探测，出现即继续）。
if [ "${#RUN_IDS[@]}" -eq 0 ] && [ "$WINDOWS_REF" = beta ]; then
    for _ in 1 2 3; do
        sleep 5
        refresh_runs
        [ "${#RUN_IDS[@]}" -eq 0 ] || break
    done
fi
if [ "$KIND" = stable ] || [ "$KIND" = fresh ] || [ "$LINUX_MODE" = github ]; then
    # 常规补测只加一个 Linux 作业。复验和 stable 在云端重新跑两端。
    if [ "$KIND" != stable ] && [ "$KIND" != fresh ]; then
        for ((i=0; i<${#RUN_IDS[@]}; i++)); do
            if [ "${RUN_EVENTS[$i]}" = push ]; then
                PUSH_ID="${RUN_IDS[$i]}"
                case "${RUN_STATES[$i]}" in
                    completed/success) ;;
                    completed/*) windows_fail "已有 Windows push 未通过 $PUSH_ID" ;;
                esac
                break
            fi
        done
    fi
    DISPATCH_ONLY=1
    OLD_IDS="${RUN_IDS[*]-}"
    RUN_IDS=()
fi
if [ "${#RUN_IDS[@]}" -eq 0 ]; then
    # 没有可消费的运行（独立复验必须取得本次的新运行）：只有这时才考虑 dispatch，且至多一次
    registered="$(gh workflow list --all --json name,path,state --jq "$WORKFLOWS_JQ" 2>&1)"
    [ "$?" = "0" ] || windows_fail "读取 workflow 列表失败（不自动重试）：$registered"
    wf_state=""
    while IFS=$'\t' read -r path state; do
        [ "$path" = ".github/workflows/$WORKFLOW" ] || continue
        wf_state="$state"
    done <<EOF
$registered
EOF
    if [ -z "$wf_state" ]; then
        # 首次：workflow 文件尚未进入默认分支 stable，GitHub 未注册、workflow_dispatch 不可用——立即失败，不空等
        if [ "$LINUX_MODE" = "github" ]; then
            windows_fail "没有 headSha=${HEAD_SHA} 的 Linux fallback 运行，且 ${WORKFLOW} 尚未进入默认分支 stable，dispatch 不可用。请先创建提交信息为“ci: 允许使用 GitHub Linux 验证”的空提交并推送，使 PR 以该 head SHA 触发 Linux job；或在 workflow 进入 stable 后用 linux_approval=允许 dispatch。不得擅自创建批准提交或推送"
        else
            windows_fail "没有 headSha=${HEAD_SHA} 的运行，且 ${WORKFLOW} 尚未进入默认分支 stable（GitHub 未注册，dispatch 不可用）。处置：先开 PR 到 beta（pull_request 触发）或把该提交推到 beta/stable（push 触发），Windows 运行出现后重跑本脚本；本脚本不代开 PR、不推送"
        fi
    elif [ "$wf_state" != "active" ]; then
        windows_fail "${WORKFLOW} 在 GitHub 上的状态是 ${wf_state}（已停用），dispatch 不可用；请到仓库 Actions 设置启用后重跑（不自动重试）"
    else
        if [ "$LINUX_MODE" = "github" ]; then
            extra=()
            if [ -n "$PUSH_ID" ]; then extra=(-f "windows_run_id=$PUSH_ID"); fi
            dispatch="$(gh workflow run "$WORKFLOW" --ref "$WINDOWS_REF" -f linux_approval=允许 ${extra[@]+"${extra[@]}"})" \
                || windows_fail "dispatch Linux fallback ${WORKFLOW}@${WINDOWS_REF} 失败（不自动重试）"
        else
            dispatch="$(gh workflow run "$WORKFLOW" --ref "$WINDOWS_REF" -f linux_approval=)" \
                || windows_fail "dispatch ${WORKFLOW}@${WINDOWS_REF} 失败（不自动重试）"
        fi
        DISPATCH_ONLY=1
        DISPATCH_ID="$(printf '%s\n' "$dispatch" | sed -nE 's|^.*/actions/runs/([0-9]+)/*$|\1|p')"
        echo "已 dispatch 一次（${WORKFLOW}@${WINDOWS_REF}，期望 headSha=${HEAD_SHA}）；等待运行出现……"
        appeared=0
        for _ in $(seq 1 120); do
            sleep 5
            refresh_runs
            if [ "$dispatch_seen" = 1 ]; then appeared=1; break; fi
        done
        [ "$appeared" = "1" ] || windows_fail "dispatch 已发出一次，但没有出现 headSha=${HEAD_SHA} 的运行（${WORKFLOW}@${WINDOWS_REF}）；不重发、不自动重试——请到 GitHub Actions 页面核对"
    fi
fi

WINDOWS_DETAIL="$(describe_runs)"
echo "消费 headSha=${HEAD_SHA} 的运行（pull_request / beta·stable push / workflow_dispatch，全部成功才算通过）："
echo "  $WINDOWS_DETAIL"
# 只读轮询结论（不是重试）：每 30s 读一次，最多 WINDOWS_WAIT 分钟；任一运行失败即失败，读取失败即停
deadline=$((SECONDS + WINDOWS_WAIT * 60))
while :; do
    [ "${#RUN_IDS[@]}" -gt 0 ] || windows_fail "运行列表变为空（GitHub 异常？不自动重试）：$WINDOWS_DETAIL"
    if [ "$DISPATCH_ONLY" = 1 ] && [ "$dispatch_seen" != 1 ]; then windows_fail "新运行丢失"; fi
    if [ -n "$PUSH_ID" ]; then
        case " ${RUN_IDS[*]} " in *" $PUSH_ID "*) ;; *) windows_fail "Windows push 丢失" ;; esac
    fi
    bad=""; pending=0; i=0
    while [ "$i" -lt "${#RUN_IDS[@]}" ]; do
        case "${RUN_STATES[$i]}" in
            completed/success) ;;
            completed/*) bad="${bad:+$bad, }${RUN_EVENTS[$i]} run ${RUN_IDS[$i]}=${RUN_STATES[$i]} ${RUN_URLS[$i]}" ;;
            *) pending=1 ;;
        esac
        i=$((i + 1))
    done
    [ -z "$bad" ] || windows_fail "Actions 运行未通过：${bad}（不自动重试、不重新 dispatch）"
    [ "$pending" = "0" ] && break
    [ "$SECONDS" -lt "$deadline" ] || windows_fail "Actions 运行未在 ${WINDOWS_WAIT} 分钟内完成（$(describe_runs)）"
    sleep "$WINDOWS_POLL_SECONDS"
    refresh_runs
    WINDOWS_DETAIL="$(describe_runs)"
done
# 工作流总结果可能包含 skipped。要求相同 SHA 的实际目标 job 成功。
for id in "${RUN_IDS[@]}"; do
    jobs="$(gh run view "$id" --json headSha,createdAt,jobs --jq '.headSha as $sha | .createdAt as $created | .jobs[] | select(.status=="completed" and .conclusion=="success") | ([$sha,.name], ["timing",.name,$created,.startedAt,.completedAt]) | @tsv')" || windows_fail "读取作业失败"
    while IFS=$'\t' read -r tag name created started ended; do
        [ "$tag" = timing ] || continue
        echo "Actions $id · $name · 创建 $created · 开始 $started · 完成 $ended"
    done <<< "$jobs"
    if [ -z "$PUSH_ID" ] || [ "$id" = "$PUSH_ID" ]; then
        grep -Fxq "$HEAD_SHA"$'\t'"Windows · DSCoreTests" <<< "$jobs" || windows_fail "缺少实际通过的 Windows 作业"
    fi
    if [ "$LINUX_MODE" = github ] && [ "$id" != "$PUSH_ID" ]; then
        grep -Fxq "$HEAD_SHA"$'\t'"Linux · DSCoreTests (approved fallback)" <<< "$jobs" || windows_fail "缺少实际通过的 Linux fallback 作业"
    fi
done
head_unchanged || windows_fail "三端验证结束时 HEAD 已改变或无法复核"
WINDOWS_STATUS="通过"
if [ "$LINUX_MODE" = "github" ]; then
    LINUX_STATUS="通过"
    LINUX_DETAIL="github ubuntu-24.04 · 用户已批准"
fi
}

# Bash 直接拉起平台进程。各自的退出保护、远端与 fifo 资源只属于该进程。
platform_job() {
    set +m
    PLATFORM="$1"
    local begin=$SECONDS
    matchsticks_exit_guard_install worker_cleanup
    echo "[$PLATFORM] 开始 $(date +%FT%T)"
    case "$PLATFORM" in
        Mac) run_mac; detail="$MAC_DETAIL" ;;
        Linux) run_linux; detail="$LINUX_DETAIL" ;;
        Windows) run_windows; detail="$WINDOWS_DETAIL" ;;
    esac
    detail="$detail · 耗时 $((SECONDS - begin))s"
    echo "[$PLATFORM] 完成 $(date +%FT%T) 耗时 $((SECONDS - begin))s"
    printf '%s\n' "$detail" > "$RUN_DIR/$PLATFORM" || exit 1
    # Bash 3.2 后台函数自然返回可能不触发 EXIT，必须显式退出以清理远端目录。
    matchsticks_exit_guard_exit 0
}

MAC_STATUS="运行中"
LINUX_STATUS="运行中"
WINDOWS_STATUS="运行中"
names=(Mac Linux Windows)
set -m
for name in "${names[@]}"; do
    if [ "$name" = Linux ] && [ "$LINUX_MODE" = github ]; then
        WORKERS+=("")
        continue
    fi
    platform_job "$name" </dev/null &
    WORKERS+=("$!")
done
set +m

# 等待 Bash 3.2 后台任务；只信 wait 的退出码和结束标记两者都成功的结果。
failed=0
while :; do
    pending=0
    for index in 0 1 2; do
        pid="${WORKERS[$index]}"
        [ -n "$pid" ] || continue
        if kill -0 "$pid" 2>/dev/null; then pending=1; continue; fi
        name="${names[$index]}"
        code=0
        wait "$pid" || code=$?
        WORKERS[$index]=""
        result=失败
        if [ "$code" = 0 ] && [ -s "$RUN_DIR/$name" ] && detail="$(cat "$RUN_DIR/$name")"; then
            result=通过
        else
            detail="退出码 $code 或未完成"
            failed=1
        fi
        case "$name" in
            Mac) MAC_STATUS="$result"; MAC_DETAIL="$detail" ;;
            Linux) LINUX_STATUS="$result"; LINUX_DETAIL="$detail" ;;
            Windows)
                WINDOWS_STATUS="$result"; WINDOWS_DETAIL="$detail"
                if [ "$LINUX_MODE" = github ]; then LINUX_STATUS="$result"; fi ;;
        esac
    done
    if [ "$failed" = 1 ]; then
        stop_workers
        fail "并行验证失败，其余未完成项不计通过"
    fi
    [ "$pending" = 1 ] || break
    [ "$((SECONDS - STARTED))" -lt 14400 ] || fail "并行验证超过 4 小时"
    sleep 0.2
done
head_unchanged || fail "结束时 HEAD 不一致"
changes="$(git status --porcelain)" || fail "无法确认工作树"
[ -z "$changes" ] || fail "验证期间工作树出现改动"
if [ "$KIND" = stable ]; then
    tip="$(git ls-remote --exit-code --heads origin refs/heads/beta)" || fail "无法复核 beta"
    [ "${tip%%$'\t'*}" = "$HEAD_SHA" ] || fail "stable 验证期间 beta 已变化"
fi
[ "$MAC_STATUS$LINUX_STATUS$WINDOWS_STATUS" = 通过通过通过 ] || fail "缺少实际通过结果"
summary > "$RUN_DIR/summary" || fail "汇总写入失败"
cat "$RUN_DIR/summary" || fail "无法读取汇总"
matchsticks_exit_guard_finish
