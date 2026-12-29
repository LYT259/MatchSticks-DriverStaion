#!/bin/bash
# beta 合并后运行，--flush 主动收工，--status 只读，--resume 恢复已登记的计时。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
matchsticks_exit_guard_install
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
    local state
    state="$(python3 -IB scripts/validation_state.py root)"
    # 自己保留调度脚本所在工作树，最后一个登记者提供到期验收的准确工作树。
    nohup /bin/bash scripts/validate-beta.sh --watch </dev/null >>"$state/watch.log" 2>&1 &
    echo "申请启动本地计时任务 pid=$!，已有计时者时自动退出。日志 $state/watch.log"
}
run_matrix() {
    # 后台任务收到 TERM 时也要通知调度者，由调度者回收各自的平台进程组。
    local coordinator rc=0
    bash scripts/validate-all.sh "$@" </dev/null &
    coordinator=$!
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
