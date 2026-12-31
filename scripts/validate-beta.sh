#!/bin/bash
# beta 合并后运行，--flush 主动收工，--status 只读，--resume 恢复已登记的计时。
set -euo pipefail
# 外层也可能用 & 启动本脚本。若 INT 在进入 Bash 前就被忽略，trap 不会生效。
# 仅在这种情况下原地重置并重新进入当前 Bash（同一 PID，无 fork、无子进程）。
# 重入前没有任何登记、测试或网络操作。所有构建和测试仍由下方 Bash 直接启动。
trap 'exit 130' INT
if [ -z "$(trap -p INT)" ]; then
    [ -z "${_VALIDATION_SIGNALS_RESET:-}" ] || { echo "无法恢复 SIGINT" >&2; exit 1; }
    export _VALIDATION_SIGNALS_RESET=1
    exec python3 -IB -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.signal(signal.SIGQUIT, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])' "$BASH" "$0" "$@"
fi
unset _VALIDATION_SIGNALS_RESET
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
BETA_ATTACHED=0
beta_cleanup() {
    if [ "$BETA_ATTACHED" = 1 ]; then
        python3 -IB scripts/validation_batch.py detach "$$" >/dev/null 2>&1 || true
    fi
    return 0
}
matchsticks_exit_guard_install beta_cleanup
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export GIT_TERMINAL_PROMPT=0
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export MATCHSTICKS_DS_WINDOWS_REF=beta
batch() { python3 -IB scripts/validation_batch.py "$@"; }
remote_tip() {
    local data
    data="$(git ls-remote --exit-code --heads origin refs/heads/beta)" || return 1
    printf '%s\n' "${data%%$'\t'*}"
}
start_timer() {
    local state timer
    state="$(python3 -IB scripts/validation_state.py root)"
    # 自己保留调度脚本所在工作树，最后一个登记者提供到期验收的准确工作树。
    # 定时入口也要在作业控制下派生，否则 INT 被忽略会传递到整条测试链（#624）。
    set -m
    nohup /bin/bash scripts/validate-beta.sh --watch </dev/null >>"$state/watch.log" 2>&1 &
    timer=$!
    set +m
    echo "申请启动本地计时任务 pid=${timer}，已有计时者时自动退出。日志 $state/watch.log"
}
run_matrix() {
    # 后台任务收到 TERM 时也要通知调度者，由调度者回收各自的平台进程组。
    local coordinator rc=0
    # 非交互 Bash 在无作业控制的 & 子进程中忽略 INT/QUIT，后代 trap 无法恢复。
    set -m
    bash scripts/validate-all.sh "$@" </dev/null &
    coordinator=$!
    set +m
    trap 'kill -TERM "$coordinator" 2>/dev/null || true; wait "$coordinator" || true; exit 143' HUP INT TERM
    wait "$coordinator" || rc=$?
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    return "$rc"
}
[ "$#" -le 1 ] || exit 2
mode="${1:---merge}"
case "$mode" in
    --offscreen)
        echo "本机离屏专项，不登记 beta 或触发 Actions。"
        bash scripts/test-validation-offscreen.sh
        bash scripts/test-ui.sh --offscreen-only
        bash scripts/test-star-link.sh
        (cd app && npm run build)
        bash scripts/test-tauri-shell.sh --offscreen-only
        echo "离屏专项通过。未运行真实窗口专项、WKWebView core/robot、升级、打包 E2E 和后台性能测试。"
        matchsticks_exit_guard_exit 0 ;;
    --status) batch status; matchsticks_exit_guard_exit 0 ;;
    --resume) start_timer; matchsticks_exit_guard_exit 0 ;;
    --watch)
        while :; do
            value="$(batch watch "$$")"
            case "$value" in
                '') matchsticks_exit_guard_exit 0 ;;
                *$'\t'/*)
                    expected="${value%%$'\t'*}"
                    state="$(python3 -IB scripts/validation_state.py root)"
                    cd "${value#*$'\t'}"
                    [ "$(git rev-parse --verify HEAD)" = "$expected" ] || exit 1
                    dirty="$(git status --porcelain)"
                    [ -z "$dirty" ] || exit 1
                    shared="$(git rev-parse --git-common-dir)"
                    [ "$shared/matchsticks-validation-v1" -ef "$state" ] || exit 1
                    exec /bin/bash scripts/validate-beta.sh --timer ;;
                *[!0-9]*) exit 1 ;;
                *) sleep "$value" ;;
            esac
        done ;;
    --merge|--flush|--timer) ;;
    *) echo "用法：bash scripts/validate-beta.sh [--merge|--flush|--status|--resume|--offscreen]" >&2; exit 2 ;;
esac
head="$(git rev-parse --verify HEAD)"
dirty="$(git status --porcelain)"
tip="$(remote_tip)"
if [ -n "$dirty" ] || [ "$tip" != "$head" ]; then
    echo "请从干净的最新 beta 工作树执行，目标 ${tip}，本地 $head" >&2
    exit 1
fi
action="$(batch begin "$head" "$mode")"
echo "beta $head · $action"
if [ "$action" != obsolete ] && [ "$action" != idle ]; then
    superseded="$(batch attach "$head" "$$" || true)"
    BETA_ATTACHED=1
    if [ -n "$superseded" ]; then
        old_pid="${superseded%%$'\t'*}"
        rest="${superseded#*$'\t'}"
        old_head="${rest%%$'\t'*}"
        old_start="${rest#*$'\t'}"
        cur_start="$(/bin/ps -p "$old_pid" -o lstart= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
        if [ -n "$old_pid" ] && [ -n "$cur_start" ] && [ "$cur_start" = "$old_start" ]; then
            echo "新提交 $head 接管验收，平滑中止已过时的旧 beta 验证 pid=${old_pid}（${old_head}）"
            kill -TERM "$old_pid" 2>/dev/null || true
            wait_i=0
            while [ "$wait_i" -lt 75 ] && kill -0 "$old_pid" 2>/dev/null; do
                sleep 0.2
                wait_i=$((wait_i + 1))
            done
        fi
    fi
fi
case "$action" in
    obsolete) matchsticks_exit_guard_exit 0 ;;
    full) run_matrix ;;
    core) run_matrix --core ;;
    docs) bash scripts/test-docs.sh ;;
    offline|offline-docs)
        bash scripts/test-room-p7.sh
        if [ "$action" = offline-docs ]; then bash scripts/test-docs.sh; fi ;;
    style|ordinary)
        (cd app && npm run build)
        bash scripts/test-tauri-shell.sh --offscreen-only ;;
    idle) echo "已登记，等待批次或收工" ;;
    *) exit 1 ;;
esac
after="$(git rev-parse --verify HEAD)"
dirty="$(git status --porcelain)"
[ "$after" = "$head" ] && [ -z "$dirty" ] || { echo "验收期间工作树变化" >&2; exit 1; }
tip="$(remote_tip)"
due="$(batch end "$head" "$action" "$tip")"
if [ "$action" = full ]; then
    echo "全量通过 $head"
else
    echo "仅记录专项状态，不能用作发布证据"
    if [ "$due" != 0 ]; then
        echo "待验截止时间（Unix 秒）$due"
        start_timer
    fi
fi
matchsticks_exit_guard_finish
