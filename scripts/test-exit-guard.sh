#!/bin/bash
# scripts/test-exit-guard.sh — 退出状态保护（scripts/exit-guard.sh，#386）的行为回归
#
# 被测的是真的 scripts/exit-guard.sh，由一串夹具脚本在当前的 bash 里跑出来：每个夹具 source 它、装上 trap、
# 按场景出错或收尾，这里核对退出码、清理跑了几次、说明里写了什么。夹具只用本脚本建的临时目录，不联网、不起窗口。
# 可由 validate-all.sh 自动发现。
#
# 为什么要有它：macOS 自带的 bash 3.2 在 set -e 加 EXIT trap 时，未定义变量这类展开错误会让脚本以 0 结束
#（主壳里），或者被管道 / 后台子壳吞掉（脚本接着跑）。「一、没有保护时」在 bash 3.2 上把这个假绿原样复现出来，
# 证明后面各节用的夹具确实碰得到它。bash 4 起的 shell 没有这个毛病：那几处只在 3.2 上成立的要求，在别的版本上
# 改成核对「照常通过」或「保护机制看不到这一类」（见第三节），所以本脚本在 bash 3.2、5.x 上都能全绿，含义各自写明。
#
# 用法：bash scripts/test-exit-guard.sh
#   MATCHSTICKS_EXIT_GUARD_UNDER_TEST=<路径>  换一份被测文件（改了 exit-guard.sh 之后做对照用）
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
GUARD="${MATCHSTICKS_EXIT_GUARD_UNDER_TEST:-$ROOT/scripts/exit-guard.sh}"
[ -f "$GUARD" ] || { echo "test-exit-guard.sh: 找不到被测文件：$GUARD" >&2; exit 2; }
GUARD="$(cd "$(dirname "$GUARD")" && pwd)/$(basename "$GUARD")"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-exit-guard-test.XXXXXX")"
mkdir -p "$WORK/tmpmark"
source scripts/exit-guard.sh
matchsticks_exit_guard_install "rm -rf -- '$WORK'"

PASS=0
FAIL=0
ok() { echo "  ✓ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }
check() { # $1=描述 $2=在本壳里求值的条件 $3=可选，失败时跑它、把输出附在失败信息后面
    local what="$1"
    if eval "$2"; then ok "$what"; else bad "${what}$(if [ "$#" -gt 2 ]; then eval "$3"; fi)"; fi
}
lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; } # $1=文本 $2=子串
file_has() { has "$(cat "$1" 2>/dev/null)" "$2"; }

# 夹具共用的开头：source 被测文件、装上 trap。清理命令往 $FIXTURE_LOG.cleanup 追加一行
PREAMBLE='#!/bin/bash
set -euo pipefail
source "$GUARD"
matchsticks_exit_guard_install '"'"'echo cleanup >> "$FIXTURE_LOG.cleanup"'"'"'
'
N=0
RC=""
FIXTURE=""
write_fixture() { # $1=正文 $2=可选，替换开头的清理命令（整段，含引号）；夹具路径写进 FIXTURE，不运行
    local body="$1" cleanup="${2:-}" fixture
    N=$((N + 1))
    fixture="$WORK/fixture-$N.sh"
    printf '%s' "$PREAMBLE" > "$fixture"
    if [ "$#" -gt 1 ]; then printf '%s\n' "matchsticks_exit_guard_install $cleanup" >> "$fixture"; fi
    printf '%s\n' "$body" >> "$fixture"
    FIXTURE="$fixture"
}
run_fixture() { # $1=标题 $2=正文 $3=可选，替换开头的清理命令；退出码进 RC，输出进 $WORK/out、$WORK/err
    local title="$1"
    write_fixture "$2" ${3+"$3"}
    rm -f "$WORK/run.cleanup"
    RC=0
    (cd "$WORK" && GUARD="$GUARD" FIXTURE_LOG="$WORK/run" TMPDIR="$WORK/tmpmark" bash "$FIXTURE" > "$WORK/out" 2> "$WORK/err") || RC=$?
}
run_raw() { # $1=正文（整份脚本，不经夹具开头）；退出码进 RC
    local body="$1" fixture
    N=$((N + 1))
    fixture="$WORK/raw-$N.sh"
    printf '%s\n' "$body" > "$fixture"
    rm -f "$WORK/run.cleanup"
    RC=0
    (cd "$WORK" && GUARD="$GUARD" FIXTURE_LOG="$WORK/run" TMPDIR="$WORK/tmpmark" bash "$fixture" > "$WORK/out" 2> "$WORK/err") || RC=$?
}
cleanups() { lines "$WORK/run.cleanup"; }
rc_is() { [ "$RC" = "$1" ]; }
rc_nonzero() { [ "$RC" != 0 ]; }
err_has() { file_has "$WORK/err" "$1"; }
err_lacks() { ! file_has "$WORK/err" "$1"; }
cleanup_once() { [ "$(cleanups)" = 1 ]; }
detail() { printf '（退出码 %s；清理 %s 次；stderr：%s）' "$RC" "$(cleanups)" "$(LC_ALL=C tr '\n' '|' < "$WORK/err" | cut -c1-400)"; }
no_marker_left() { [ -z "$(ls -A "$WORK/tmpmark" 2>/dev/null)" ]; }
BASH_MAJOR="${BASH_VERSINFO[0]}"

echo "== 一、没有保护时：同样的写错在 bash 3.2 上以 0 结束 =="
run_raw "$(cat <<'EOF'
#!/bin/bash
set -euo pipefail
trap 'echo cleanup >> "$FIXTURE_LOG.cleanup"' EXIT
echo "值：$NOPE（个）"
echo "不该走到这里" >> "$FIXTURE_LOG.cleanup"
EOF
)"
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "bash ${BASH_MAJOR}：没装保护的脚本碰一个未定义变量就以 0 退出（假绿复现）" 'rc_is 0' 'detail'
else
    check "bash ${BASH_MAJOR}：没装保护的脚本碰未定义变量以非零退出（这一节的毛病只有 bash 3.2 有）" 'rc_nonzero' 'detail'
fi

echo "== 二、主壳里的展开错误：一律非零，清理在主壳里跑一次 =="
ERROR_BODIES=(
    '顶层读未定义变量|echo "$NOPE"'
    '函数里读未定义变量|f() { echo "$NOPE"; }; f'
    'if 条件里出错|f() { echo "$NOPE"; }; if f; then echo yes; fi'
    'or 列表左边出错|f() { echo "$NOPE"; }; f || echo fallback'
    '${变量:?} 为空|: "${EMPTY:?必须有值}"'
    '写错的替换语法|echo "${}"'
    'local 一行里后面的赋值用了前面的变量|g() { local a=1 b="$a/x"; echo "$b"; }; g'
    '子壳里出错后主壳的 set -e 把脚本带走|( echo "$NOPE" ); echo after'
    '赋值语句的命令替换里出错|x="$(echo "$NOPE")"; echo "x=$x"'
    '函数落在管道左边出错|f() { echo "$NOPE"; }; f | cat'
)
for spec in ${ERROR_BODIES[@]+"${ERROR_BODIES[@]}"}; do
    title="${spec%%|*}"
    body="${spec#*|}"
    run_fixture "$title" "$body
matchsticks_exit_guard_finish"
    check "${title}：非零退出" 'rc_nonzero' 'detail'
    check "${title}：清理恰好一次" cleanup_once 'detail'
done
# 下面两条夹具故意写「$变量 后面紧跟全角标点」（bash 3.2 把标点的首字节并进变量名），所以放在 heredoc 里，
# 不让 scripts/test-validation-scripts.sh 里查这种写法的那条断言把这里当成毛病
run_fixture "变量后面紧跟全角括号" "$(cat <<'EOF'
V=1; echo "值：$V（个）"
matchsticks_exit_guard_finish
EOF
)"
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "变量后面紧跟全角括号：非零退出" 'rc_nonzero' 'detail'
else
    check "bash ${BASH_MAJOR}：变量后面紧跟全角括号不是错误（3.2 才把标点并进变量名），照常通过" 'rc_is 0' 'detail'
fi
check "变量后面紧跟全角括号：清理恰好一次" cleanup_once 'detail'
run_fixture "报错文案里变量后面紧跟全角逗号" "$(cat <<'EOF'
X=5; [ "$X" -eq 3 ] || echo "等待超时退出码为 $X，预期 3" >&2
matchsticks_exit_guard_finish
EOF
)"
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "报错文案里变量后面紧跟全角逗号：非零退出" 'rc_nonzero' 'detail'
else
    check "bash ${BASH_MAJOR}：报错文案里变量后面紧跟全角逗号不是错误，照常通过" 'rc_is 0' 'detail'
fi
check "报错文案里变量后面紧跟全角逗号：清理恰好一次" cleanup_once 'detail'

echo "== 三、管道或后台子壳里的展开错误：不再被吞掉 =="
run_fixture "管道里的简单命令出错" 'echo "$NOPE" | cat
matchsticks_exit_guard_finish'
check "管道左边的简单命令出错：非零退出" 'rc_nonzero' 'detail'
check "管道左边的简单命令出错：清理只在主壳里跑一次" cleanup_once 'detail'
run_fixture "管道最后一段出错" 'echo hi | cat | echo "$NOPE"
matchsticks_exit_guard_finish'
check "管道最后一段出错：非零退出" 'rc_nonzero' 'detail'
check "管道最后一段出错：清理一次" cleanup_once 'detail'
run_fixture "if 条件里的管道出错" 'if echo "$NOPE" | grep -q x; then echo yes; fi
matchsticks_exit_guard_finish'
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "if 条件里的管道出错：脚本跑到了末尾，仍判失败" 'rc_nonzero' 'detail'
    check "if 条件里的管道出错：说明里写明子壳里出过展开错误" 'err_has "子壳里出过展开错误"' 'detail'
else
    # bash 4 起的子壳不跑 EXIT trap：下面四种写法把管道 / 后台作业的状态丢掉了，保护机制看不到，以 0 退出。
    # 这一类由 validate-all.sh 查下级脚本 stderr 里 bash 自己报的错兜住（那里有不依赖 bash 版本的回归）
    check "bash ${BASH_MAJOR}：if 条件里的管道出错时保护机制看不到，以 0 退出" 'rc_is 0' 'detail'
fi
check "if 条件里的管道出错：清理一次" cleanup_once 'detail'
run_fixture "|| true 后面的管道出错" 'echo "$NOPE" | cat || true
matchsticks_exit_guard_finish'
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "管道后面接 || true：仍判失败" 'rc_nonzero' 'detail'
else
    check "bash ${BASH_MAJOR}：管道后面接 || true 时保护机制看不到，以 0 退出" 'rc_is 0' 'detail'
fi
run_fixture "后台作业出错后 wait" 'echo "$NOPE" & wait
matchsticks_exit_guard_finish'
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "后台作业里出错、主壳 wait 它：非零退出" 'rc_nonzero' 'detail'
else
    check "bash ${BASH_MAJOR}：不带参数的 wait 不带出后台作业的退出码，保护机制看不到，以 0 退出" 'rc_is 0' 'detail'
fi
run_fixture "后台作业出错后不 wait" 'echo "$NOPE" &
i=0; while [ ! -e "$MATCHSTICKS_EXIT_GUARD_MARKER" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
matchsticks_exit_guard_finish'
if [ "$BASH_MAJOR" -eq 3 ]; then
    check "后台作业里出错、主壳不等它：跑到末尾仍判失败" 'rc_nonzero' 'detail'
else
    check "bash ${BASH_MAJOR}：后台作业出错、主壳不等它时保护机制看不到，以 0 退出" 'rc_is 0' 'detail'
fi
check "后台作业里出错、主壳不等它：清理一次" cleanup_once 'detail'
run_fixture "管道里的函数出错" 'f() { cat "$NOPE"; }; echo hi | f
matchsticks_exit_guard_finish'
check "管道里的函数出错：非零退出" 'rc_nonzero' 'detail'
check "管道里的函数出错：清理一次" cleanup_once 'detail'
check "收尾后标记文件不残留" no_marker_left 'ls -la "$WORK/tmpmark"'

echo "== 四、正常的收尾不变 =="
run_fixture "跑到末尾" 'echo done
matchsticks_exit_guard_finish'
check "跑到末尾：退出码 0" 'rc_is 0' 'detail'
check "跑到末尾：清理一次" cleanup_once 'detail'
check "跑到末尾：没有告警" 'err_lacks "按失败处理"' 'detail'
run_fixture "最后一条命令失败（set -e）" 'false
matchsticks_exit_guard_finish'
check "最后一条命令失败：退出码是它的（1）" 'rc_is 1' 'detail'
check "最后一条命令失败：清理一次" cleanup_once 'detail'
run_fixture "显式 exit 3" 'exit 3'
check "显式 exit 3：退出码 3" 'rc_is 3' 'detail'
check "显式 exit 3：清理一次" cleanup_once 'detail'
run_fixture "有意的提前成功退出" 'if true; then echo skip; matchsticks_exit_guard_exit 0; fi
echo "不该到这里"
matchsticks_exit_guard_finish'
check "matchsticks_exit_guard_exit 0：退出码 0" 'rc_is 0' 'detail'
check "matchsticks_exit_guard_exit 0：清理一次" cleanup_once 'detail'
check "matchsticks_exit_guard_exit 0：没有告警" 'err_lacks "按失败处理"' 'detail'
run_fixture "有意的提前退出带非零码" 'matchsticks_exit_guard_exit 7'
check "matchsticks_exit_guard_exit 7：退出码 7" 'rc_is 7' 'detail'
run_fixture "忘了改的裸 exit 0" 'echo "半路就退出"
exit 0'
check "脚本中途裸写 exit 0：判失败" 'rc_is 1' 'detail'
check "脚本中途裸写 exit 0：说明里写明没有跑到末尾" 'err_has "没有跑到末尾"' 'detail'
check "脚本中途裸写 exit 0：清理一次" cleanup_once 'detail'
run_fixture "set +e 段落里的失败不带走脚本" 'set +e
false; code=$?
set -e
echo "code=$code"
matchsticks_exit_guard_finish'
check "set +e 段落：照常 0 退出" 'rc_is 0' 'detail'
check "set +e 段落：清理一次" cleanup_once 'detail'
run_fixture "没有清理命令" 'echo done
matchsticks_exit_guard_finish' "''"
check "不传清理命令也能用：退出码 0" 'rc_is 0' 'detail'
check "不传清理命令：没有清理记录" '[ "$(cleanups)" = 0 ]'
run_raw '#!/bin/bash
set -eo pipefail
source "$GUARD"
matchsticks_exit_guard_install '"'"'echo cleanup >> "$FIXTURE_LOG.cleanup"'"'"'
: "$UNSET_IS_FINE_UNDER_NO_U"
matchsticks_exit_guard_finish
'
check "没开 set -u 的脚本：照常 0 退出" 'rc_is 0' 'detail'
check "没开 set -u 的脚本：清理一次" cleanup_once 'detail'
run_raw '#!/bin/bash
set -uo pipefail
source "$GUARD"
matchsticks_exit_guard_install '"'"'echo cleanup >> "$FIXTURE_LOG.cleanup"'"'"'
false
matchsticks_exit_guard_finish
'
check "没开 set -e 的脚本：末条命令失败时退出码仍是它" 'rc_is 1' 'detail'
check "没开 set -e 的脚本：清理一次" cleanup_once 'detail'
run_raw '#!/bin/bash
set -uo pipefail
source "$GUARD"
matchsticks_exit_guard_install '"'"'echo cleanup >> "$FIXTURE_LOG.cleanup"'"'"'
echo "$NOPE"
'
check "没开 set -e 的脚本：主壳里的展开错误是非零" 'rc_nonzero' 'detail'
check "没开 set -e 的脚本：清理一次" cleanup_once 'detail'

echo "== 五、清理命令自己出错：不会以 0 收场 =="
run_fixture "清理的某一步没兜住失败" 'echo done
matchsticks_exit_guard_finish' "'echo step1 >> \"\$FIXTURE_LOG.cleanup\"; false; echo step2 >> \"\$FIXTURE_LOG.cleanup\"'"
check "清理中途失败、脚本本来通过：非零退出" 'rc_nonzero' 'detail'
check "清理中途失败：失败之前的那一步跑过了" 'file_has "$WORK/run.cleanup" step1' 'cat "$WORK/run.cleanup"'
run_fixture "清理里有未定义变量" 'echo done
matchsticks_exit_guard_finish' "'echo step1 >> \"\$FIXTURE_LOG.cleanup\"; rm -rf -- \"\$TYPO_DIR/\"; echo step2 >> \"\$FIXTURE_LOG.cleanup\"'"
check "清理里读未定义变量：非零退出，不以 0 收场" 'rc_nonzero' 'detail'
run_fixture "清理里每一步都兜住了" 'echo done
matchsticks_exit_guard_finish' "'false || true; echo step >> \"\$FIXTURE_LOG.cleanup\"'"
check "清理里兜住的失败不算失败：退出码 0" 'rc_is 0' 'detail'
check "清理里兜住的失败：清理跑完" 'file_has "$WORK/run.cleanup" step' 'cat "$WORK/run.cleanup"'

echo "== 六、信号：转成 128 + 信号号，照常清理 =="
# 进入本进程时就被忽略的信号（nohup 起的进程对 HUP，非交互 shell 用 & 起的作业对 INT），bash 装不上 trap：
# 夹具里 matchsticks_exit_guard_install 设的 trap 静默无效，信号发过去谁都不倒，脚本睡满、走到末尾、以 0 退出（#441）。
# bash 自己改不了这种忽略，所以先探一下；有被忽略的，就经 python 把 HUP / INT / TERM 恢复成默认处置再 exec 夹具
#（python 进程不受 shell 那条规则限制）；找不到 python 时这些信号的用例跳过，并写明原因。
SIGNAL_RESET='import os, signal, sys
for name in ("SIGHUP", "SIGINT", "SIGTERM"):
    try:
        signal.signal(getattr(signal, name), signal.SIG_DFL)
    except (AttributeError, ValueError, OSError, RuntimeError):
        pass
os.execvp(sys.argv[1], sys.argv[1:])'
signal_ignored_on_entry() { # $1=信号名。另起一个 bash：装上 trap、给自己发这个信号；装不上的才走得到 echo
    local out
    out="$(bash -c 'trap "exit 99" "$1"; kill -"$1" $$; echo stayed' _ "$1" 2>/dev/null)" || true
    [ "$out" = "stayed" ]
}
SIGNALS_IGNORED=''
for signal in HUP INT TERM; do
    if signal_ignored_on_entry "$signal"; then SIGNALS_IGNORED="$SIGNALS_IGNORED $signal"; fi
done
SIGNAL_PYTHON=''
SIGNAL_LAUNCHER=()
if [ -n "$SIGNALS_IGNORED" ]; then
    SIGNAL_PYTHON="$(command -v python3 || command -v python || true)"
    if [ -n "$SIGNAL_PYTHON" ]; then
        SIGNAL_LAUNCHER=("$SIGNAL_PYTHON" -c "$SIGNAL_RESET")
        echo "  本进程进入时忽略的信号：${SIGNALS_IGNORED# }。夹具经 python 恢复默认处置后再起，信号用例照常跑"
    else
        echo "  本进程进入时忽略的信号：${SIGNALS_IGNORED# }；找不到 python，这些信号的用例跳过（bash 改不了这种忽略）"
    fi
fi
signal_case() { # $1=信号名 $2=期望退出码 $3=装上 trap 之后的内容（可空） $4=可选 pid：只把信号发给脚本自己，不发给它那一组
    local signal="$1" expected="$2" extra="$3" target="${4:-group}" pid i rc log
    case " $SIGNALS_IGNORED " in
        *" $signal "*)
            if [ -z "$SIGNAL_PYTHON" ]; then
                echo "  － 跳过 ${signal}：本进程进入时就忽略它，又找不到 python 恢复默认处置"
                return 0
            fi ;;
    esac
    # ready 写在脚本自己的 trap 之后：看到 ready 时，夹具已经装好了它要装的全部 trap
    log="$WORK/signal-$signal-$expected-${target}.log"
    rm -f "$log"
    write_fixture "$extra
echo ready > '$log'
sleep 3
matchsticks_exit_guard_finish"
    rm -f "$WORK/run.cleanup" "$WORK/out" "$WORK/err"
    # 非交互 shell 用 & 起的作业把 INT 设成忽略，被测脚本 trap 不到；开作业控制起，让它自成进程组
    set +e
    set -m
    (cd "$WORK" && GUARD="$GUARD" FIXTURE_LOG="$WORK/run" TMPDIR="$WORK/tmpmark" \
        exec ${SIGNAL_LAUNCHER[@]+"${SIGNAL_LAUNCHER[@]}"} bash "$FIXTURE" > "$WORK/out" 2> "$WORK/err") &
    set +m
    set -e
    pid=$!
    i=0
    while [ ! -s "$log" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    if [ ! -s "$log" ]; then
        kill -KILL -- "-$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        bad "被 $signal 打断：夹具没有起来"
        return 0
    fi
    if [ "$target" = pid ]; then
        kill -"$signal" "$pid"
    else
        # 发给整个进程组：终端上按 Ctrl-C、会话启动器收整组，都是这样
        kill -"$signal" -- "-$pid"
    fi
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL -- "-$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        bad "被 $signal 打断：10 秒内没有退出"
        return 0
    fi
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    RC="$rc"
    check "被 $signal 打断：退出码 $expected" "rc_is $expected" 'detail'
    check "被 $signal 打断：清理一次" cleanup_once 'detail'
    check "被 $signal 打断：没有误报成「没有跑到末尾」" 'err_lacks "没有跑到末尾"' 'detail'
}
signal_case HUP 129 ''
signal_case INT 130 ''
signal_case TERM 143 ''
# 只把 TERM 发给脚本自己：bash 要等前台那条命令结束才跑 trap，但退出码和清理不变
signal_case TERM 143 '' pid
# 脚本自己另设的信号 trap 写在 install 后面，盖掉保护里设的
signal_case TERM 130 "trap 'exit 130' INT TERM"

echo "== 七、装了两次：只有最后一次的清理命令生效 =="
run_fixture "装了两次" 'matchsticks_exit_guard_install '"'"'echo first >> "$FIXTURE_LOG.cleanup"'"'"'
matchsticks_exit_guard_install '"'"'echo second >> "$FIXTURE_LOG.cleanup"'"'"'
echo done
matchsticks_exit_guard_finish'
check "装了两次：退出码 0" 'rc_is 0' 'detail'
check "装了两次：只跑后一次的清理" 'file_has "$WORK/run.cleanup" second && ! file_has "$WORK/run.cleanup" first' 'cat "$WORK/run.cleanup"'

echo
if [ "$FAIL" -gt 0 ]; then
    echo "exit-guard 回归：${FAIL} 项失败，${PASS} 项通过（被测文件：${GUARD}）" >&2
    exit 1
fi
echo "exit-guard 回归全部通过（${PASS} 项；bash ${BASH_VERSION}；被测文件：${GUARD}）"
matchsticks_exit_guard_finish
