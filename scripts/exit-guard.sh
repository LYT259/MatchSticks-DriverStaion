# shellcheck shell=bash
# 退出状态保护（#386）。给「开了 set -e / set -u、又设了 EXIT trap」的脚本用，代替直接写 trap … EXIT。
#
# 为什么需要：macOS 自带的 bash 3.2 在同时开着 set -e、设了 EXIT trap 时，碰到未定义变量这类展开错误
# 不是非零退出：
#   · 主壳里出错：带着 0 跑进 EXIT trap，脚本以 0 结束，调用方（validate-all.sh）记成通过；
#   · 管道或后台的子壳里出错：子壳把继承来的 EXIT trap 跑一遍（平时从不跑），再以 trap 里末条命令的状态
#     退出，pipefail 拦不住，脚本接着往下跑。
# 没设 EXIT trap、或没开 set -e 时，才是正常的非零。第二种子壳吞错也只在开着 set -e 时发生：没开 set -e 的脚本
#（validate-all.sh、build-*-linux.sh）里，状态没被检查的管道出这种错时子壳不跑 EXIT trap，这里看不到，要自己查管道的状态。
#
# 做法：脚本最后一句调 matchsticks_exit_guard_finish。EXIT trap 里发现「状态是 0、却没走到末尾」就判失败：
#   · 在主壳里：清理后以 1 退出；
#   · 在子壳里：不清理（主壳还要接着跑），只留一个标记、以 1 退出，主壳收尾时核对标记。
# 清理只在主壳里跑一次，并且按 set -e 执行：trap 里要是关了 set -e，清理代码自己出展开错误时会以 0 收场
#（bash 3.2 与 5.3 实测都是）；开着时没兜住的失败会中止后面的清理步骤、退出码是它的，要「失败也继续」的步骤自己写 || true。
# 清理正常跑完后以脚本自己的状态退出，不再取决于 trap 里末条命令的状态（bash 3.2 与 5.3 都会拿它盖掉原状态）。
#
# 看不到的一种（#386 的未覆盖边界）：展开错误出在 "$(...)" 或 <(...) 里、而它只是某条命令的参数
#（echo "值：$(…)"）：各版本的 bash 都让外层命令照常成功，这种子壳不跑 EXIT trap，脚本接着跑到末尾、以 0 退出，
# 只在 stderr 留一行 bash 的报错。调用方 validate-all.sh 抄下每个脚本的 stderr 查这种行（mac_step_swallowed_errors）；
# 别的调用方要自己查，或者先把 "$(...)" 的结果赋给变量、再判断。
#
# 用法：
#   set -euo pipefail
#   cd "$(dirname "$0")/.."
#   source scripts/exit-guard.sh
#   matchsticks_exit_guard_install '<清理命令>'   # 代替 trap '<清理命令>' EXIT；参数写法与 trap 相同（函数名或命令串，可省略）
#   trap 'exit 130' INT TERM                      # 脚本自己的信号 trap 照旧写在后面，会盖掉这里设的
#   …
#   matchsticks_exit_guard_finish                 # 脚本最后一句
# 有意的提前成功退出（跳过某一步、--help）写 matchsticks_exit_guard_exit 0，不要写 exit 0；非零的 exit 不用改。
# 没设 EXIT trap 的脚本用不着它。经管道执行的脚本（scripts/install.sh）source 不到本文件，在脚本里内联同样的判断。
# 只在主壳里调用 install：被别的脚本 source 的库文件（如 port-lock.sh）不要在这里装 trap。
# 进入脚本时就被忽略的信号，bash 装不上 trap（经 nohup 起的进程对 HUP，非交互 shell 里用 & 起的作业对 INT）：
# 那种启动方式下这里设的 HUP / INT trap 不生效，脚本自己写的 trap 也一样；EXIT trap 不受影响（#441）。

MATCHSTICKS_EXIT_GUARD_REACHED_END=0
MATCHSTICKS_EXIT_GUARD_CLEANUP=''
MATCHSTICKS_EXIT_GUARD_MARKER=''
MATCHSTICKS_EXIT_GUARD_MAIN_PID=''
MATCHSTICKS_EXIT_GUARD_NAME="${0##*/}"

matchsticks_exit_guard_install() { # $1=清理命令，写法与 trap 相同；可省略
    MATCHSTICKS_EXIT_GUARD_CLEANUP="${1:-}"
    MATCHSTICKS_EXIT_GUARD_REACHED_END=0
    # 主壳的真实进程号。收尾时再取一次，不一样就说明 trap 是在子壳里跑的
    #（$$ 在子壳里仍是主壳的号，分不出来；bash 3.2 没有 BASHPID）。取不到就一律当主壳
    MATCHSTICKS_EXIT_GUARD_MAIN_PID="$(exec /bin/sh -c 'echo "$PPID"')" || MATCHSTICKS_EXIT_GUARD_MAIN_PID=''
    # 标记文件：子壳里的 $$ 与主壳相同，两边算出来是同一个路径；带随机数，不撞上以前残留的文件
    MATCHSTICKS_EXIT_GUARD_MARKER="${TMPDIR:-/tmp}/matchsticks-exit-guard.$$.$RANDOM.$RANDOM"
    trap matchsticks_exit_guard_run EXIT
    # 信号先转成 exit，EXIT trap 才有机会收尾（退出码 128 + 信号号，与各脚本原有的写法一致）
    trap 'matchsticks_exit_guard_signal 129' HUP
    trap 'matchsticks_exit_guard_signal 130' INT
    trap 'matchsticks_exit_guard_signal 143' TERM
}

matchsticks_exit_guard_signal() { # $1=128 + 信号号
    exit "$1"
}

matchsticks_exit_guard_finish() { # 脚本最后一句：标记走到了末尾，不改变之前的退出状态
    local status=$?
    MATCHSTICKS_EXIT_GUARD_REACHED_END=1
    return "$status"
}

matchsticks_exit_guard_exit() { # $1=退出码。有意的提前退出用它；0 只给有意的成功退出
    MATCHSTICKS_EXIT_GUARD_REACHED_END=1
    exit "$1"
}

matchsticks_exit_guard_run() {
    # 这一串自己不能失败：脚本开着 set -e 时，这里哪一步失败都会带着它的状态直接退出、清理跑不到
    local status=$? realpid='' in_subshell=0 cleanup_status=0
    realpid="$(exec /bin/sh -c 'echo "$PPID"')" || realpid=''
    if [ -n "$realpid" ] && [ -n "$MATCHSTICKS_EXIT_GUARD_MAIN_PID" ] && [ "$realpid" != "$MATCHSTICKS_EXIT_GUARD_MAIN_PID" ]; then
        in_subshell=1
    fi

    if [ "$status" -eq 0 ] && [ "$MATCHSTICKS_EXIT_GUARD_REACHED_END" -ne 1 ]; then
        if [ "$in_subshell" = 1 ]; then
            # 管道或后台的子壳里出了展开错误。清理留给主壳；这里以非零退出，让 pipefail 或主壳末尾的核对把它算成失败
            { : > "$MATCHSTICKS_EXIT_GUARD_MARKER"; } 2>/dev/null || true
            echo "${MATCHSTICKS_EXIT_GUARD_NAME}: 子壳里的展开错误（多半是 macOS bash 3.2 在管道 / 后台子壳里吞掉的未定义变量，见上方的 bash 报错）；本轮按失败处理" >&2
            exit 1
        fi
        echo "${MATCHSTICKS_EXIT_GUARD_NAME}: 没有跑到末尾就以 0 退出（多半是 macOS bash 3.2 吞掉的未定义变量，见上方的 bash 报错；有意的提前成功退出要写 matchsticks_exit_guard_exit 0）；按失败处理" >&2
        status=1
    fi
    if [ "$in_subshell" = 1 ]; then
        exit "$status"
    fi
    if [ "$status" -eq 0 ] && [ -e "$MATCHSTICKS_EXIT_GUARD_MARKER" ]; then
        echo "${MATCHSTICKS_EXIT_GUARD_NAME}: 子壳里出过展开错误（见上方「子壳里的展开错误」那一条）；按失败处理" >&2
        status=1
    fi
    if [ -n "$MATCHSTICKS_EXIT_GUARD_CLEANUP" ]; then
        set -e
        eval "$MATCHSTICKS_EXIT_GUARD_CLEANUP"
        # 走到这里说明清理没有中途被 set -e 带走（或脚本原本没开 set -e）：再看它自己的返回状态
        cleanup_status=$?
        if [ "$cleanup_status" -ne 0 ]; then
            echo "${MATCHSTICKS_EXIT_GUARD_NAME}: 清理命令以 ${cleanup_status} 退出（可能留下临时目录、锁或进程，见上方的报错）" >&2
            [ "$status" -ne 0 ] || status=1
        fi
    fi
    { rm -f "$MATCHSTICKS_EXIT_GUARD_MARKER"; } 2>/dev/null || true
    exit "$status"
}
