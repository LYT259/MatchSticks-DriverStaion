#!/bin/bash
# 固定端口测试锁的行为回归；只操作本文件创建的临时目录与 fixture 进程。
set -euo pipefail
cd "$(dirname "$0")/.."
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN="${MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN:-builtin}"

source scripts/port-lock.sh
source scripts/exit-guard.sh

mkdir -p "$PWD/.build"
WORK="$(mktemp -d "$PWD/.build/port-lock-tests.XXXXXX")"
PIDS=()
SLEEP_HELPER_PID=""
cleanup() {
    local pid command
    for pid in ${PIDS[@]+"${PIDS[@]}"}; do
        command="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$command" in
            *"$WORK/fixture.sh"*|*"$WORK/"*-fixture.sh*) kill -TERM "$pid" 2>/dev/null || true ;;
        esac
        wait "$pid" 2>/dev/null || true
    done
    if [ -n "$SLEEP_HELPER_PID" ]; then
        kill -TERM "$SLEEP_HELPER_PID" 2>/dev/null || true
        wait "$SLEEP_HELPER_PID" 2>/dev/null || true
        SLEEP_HELPER_PID=""
    fi
    rm -rf -- "$WORK"
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM

fail() { echo "  ✗ $1" >&2; exit 1; }
pass() { echo "  ✓ $1"; }

wait_until() { # $1=秒数；其余参数为条件命令
    local timeout="$1" elapsed=0
    shift
    while ! "$@"; do
        [ "$elapsed" -lt "$((timeout * 10))" ] || return 1
        sleep 0.1
        elapsed=$((elapsed + 1))
    done
}

lines() { wc -l < "$1" | tr -d ' '; }
has_line_count() { [ -f "$1" ] && [ "$(lines "$1")" -eq "$2" ]; }

cat > "$WORK/fixture.sh" <<'EOF_FIXTURE'
#!/bin/bash
set -euo pipefail
ROOT="$1"
NAME="$2"
LOCK="$3"
LOG="$4"
CONTROL="$5"
source "$ROOT/scripts/port-lock.sh"
touch "$CONTROL/$NAME.started"
trap matchsticks_test_port_lock_release EXIT
trap 'exit 143' TERM
matchsticks_test_port_lock_acquire "$NAME" "$LOCK"
printf '%s\n' "$NAME" >> "$LOG"
for _ in $(seq 1 300); do
    [ -e "$CONTROL/$NAME.release" ] && exit 0
    sleep 0.1
done
exit 1
EOF_FIXTURE
chmod +x "$WORK/fixture.sh"

start_fixture() { # $1=名字 $2=锁目录 $3=日志 $4=等待秒数
    MATCHSTICKS_DS_TEST_PORT_WAIT="$4" \
        bash "$WORK/fixture.sh" "$PWD" "$1" "$2" "$3" "$WORK" &
    PIDS+=("$!")
    STARTED_PID="$!"
}

for script in test-core.sh test-e2e.sh test-update.sh test-tauri-shell.sh test-background-performance.sh; do
    grep -Fq 'source scripts/port-lock.sh' "scripts/$script" || fail "$script 未接入共享锁"
    grep -Fq 'matchsticks_test_port_lock_acquire' "scripts/$script" || fail "$script 未获取共享锁"
    grep -Fq 'matchsticks_test_port_lock_release' "scripts/$script" || fail "$script 未释放共享锁"
done
pass "五个固定端口测试入口共用同一把锁"

first_line_matching() { # $1=文件 $2=grep 固定串；输出首个命中行号
    grep -n -F -- "$2" "$1" | head -1 | cut -d: -f1
}
assert_build_before_lock() { # $1=脚本名 $2=构建调用中的固定串
    local script="$1" build_needle="$2" b_line a_line
    b_line="$(first_line_matching "scripts/$script" "$build_needle")"
    a_line="$(first_line_matching "scripts/$script" 'matchsticks_test_port_lock_acquire "')"
    [ -n "$b_line" ] && [ -n "$a_line" ] && [ "$b_line" -lt "$a_line" ] \
        || fail "$script 构建准备未全部放在拿锁之前（build=${b_line:-无} lock=${a_line:-无}）"
}
assert_build_before_lock test-core.sh 'swift build --product DSCoreTests'
assert_build_before_lock test-e2e.sh 'bash scripts/build-app.sh'
assert_build_before_lock test-update.sh 'bash scripts/build-app.sh'
assert_build_before_lock test-background-performance.sh 'bash scripts/build-app.sh'
assert_build_before_lock test-tauri-shell.sh 'npx tauri build'
pass "五个固定端口测试脚本的构建准备均在拿锁之前"

echo "== 延后启动的第二份实例必须排队 =="
LOCK_A="$WORK/queue.lock"
LOG_A="$WORK/queue.log"
: > "$LOG_A"
start_fixture A "$LOCK_A" "$LOG_A" 30
wait_until 5 has_line_count "$LOG_A" 1 || fail "A 未获取锁"
sleep 11
start_fixture B "$LOCK_A" "$LOG_A" 30
wait_until 5 test -e "$WORK/B.started" || fail "B 未启动"
sleep 1
[ "$(lines "$LOG_A")" -eq 1 ] || fail "A 尚未释放，B 已进入临界区"
touch "$WORK/A.release"
wait_until 10 has_line_count "$LOG_A" 2 || fail "A 退出后 B 未接管"
[ "$(sed -n '1p' "$LOG_A")" = A ] && [ "$(sed -n '2p' "$LOG_A")" = B ] \
    || fail "临界区顺序错误：$(tr '\n' ' ' < "$LOG_A")"
touch "$WORK/B.release"
wait_until 5 test ! -d "$LOCK_A" || fail "正常退出后锁目录仍存在"
pass "晚 11 秒启动的 B 等到 A 完整结束后才运行"

echo "== TERM 与异常死亡后的接管 =="
LOG_B="$WORK/signal.log"
: > "$LOG_B"
start_fixture C "$LOCK_A" "$LOG_B" 10
wait_until 5 has_line_count "$LOG_B" 1 || fail "C 未获取锁"
kill -TERM "$STARTED_PID"
wait "$STARTED_PID" 2>/dev/null || true
start_fixture D "$LOCK_A" "$LOG_B" 10
wait_until 5 has_line_count "$LOG_B" 2 || fail "TERM 后 D 未接管"
touch "$WORK/D.release"
wait_until 5 test ! -d "$LOCK_A" || fail "D 退出后锁未释放"

start_fixture E "$LOCK_A" "$LOG_B" 10
wait_until 5 has_line_count "$LOG_B" 3 || fail "E 未获取锁"
kill -KILL "$STARTED_PID"
wait "$STARTED_PID" 2>/dev/null || true
[ -d "$LOCK_A" ] || fail "KILL fixture 未留下 stale 锁"
start_fixture F "$LOCK_A" "$LOG_B" 10
wait_until 10 has_line_count "$LOG_B" 4 || fail "stale 锁未被 F 接管"
touch "$WORK/F.release"
wait_until 5 test ! -d "$LOCK_A" || fail "F 退出后锁未释放"
pass "TERM 自动释放，KILL 留下的 stale 锁可回收"

echo "== 回收者异常退出留下的 reaping 目录 =="
LOCK_REAPING="$WORK/reaping.lock"
mkdir -p "$LOCK_REAPING/reaping"
printf '99999999 abandoned\n' > "$LOCK_REAPING/owner"
LOG_REAPING="$WORK/reaping.log"
: > "$LOG_REAPING"
start_fixture RECOVER "$LOCK_REAPING" "$LOG_REAPING" 5
wait_until 10 has_line_count "$LOG_REAPING" 1 || fail "stale reaping 目录导致锁无法接管"
touch "$WORK/RECOVER.release"
wait_until 5 test ! -d "$LOCK_REAPING" || fail "RECOVER 退出后锁未释放"
pass "回收者异常退出留下的 reaping 目录不会卡住后续实例"

echo "== 初始化残留与超时 =="
LOCK_EMPTY="$WORK/empty.lock"
mkdir "$LOCK_EMPTY"
LOG_EMPTY="$WORK/empty.log"
: > "$LOG_EMPTY"
start_fixture EMPTY "$LOCK_EMPTY" "$LOG_EMPTY" 10
wait_until 10 has_line_count "$LOG_EMPTY" 1 || fail "空 owner 的初始化残留未回收"
touch "$WORK/EMPTY.release"
wait_until 5 test ! -d "$LOCK_EMPTY" || fail "EMPTY 退出后锁未释放"
pass "原子建目录后、owner 写入前死亡的空锁可回收"

LOG_TIMEOUT="$WORK/timeout.log"
: > "$LOG_TIMEOUT"
start_fixture HOLDER "$LOCK_A" "$LOG_TIMEOUT" 10
wait_until 5 has_line_count "$LOG_TIMEOUT" 1 || fail "HOLDER 未获取锁"
set +e
MATCHSTICKS_DS_TEST_PORT_WAIT=1 \
    bash "$WORK/fixture.sh" "$PWD" TIMEOUT "$LOCK_A" "$LOG_TIMEOUT" "$WORK" >/dev/null 2>&1
TIMEOUT_RC=$?
set -e
[ "$TIMEOUT_RC" -eq 3 ] || fail "等待超时退出码为 ${TIMEOUT_RC}，预期 3"
[ "$(lines "$LOG_TIMEOUT")" -eq 1 ] || fail "超时实例进入了临界区"
[ -d "$LOCK_A" ] || fail "超时实例误删了 HOLDER 的锁"
touch "$WORK/HOLDER.release"
wait_until 5 test ! -d "$LOCK_A" || fail "HOLDER 退出后锁未释放"
pass "超时 fail-closed，不进入临界区也不释放他人锁"

echo "== ownership token 防止误释放 =="
(
    export MATCHSTICKS_DS_TEST_PORT_WAIT=1
    matchsticks_test_port_lock_acquire OWNER "$WORK/token.lock"
    printf '%s %s\n' "$$" tampered > "$WORK/token.lock/owner"
    matchsticks_test_port_lock_release
    [ -d "$WORK/token.lock" ] || exit 1
    rm -f "$WORK/token.lock/owner"
    rmdir "$WORK/token.lock"
) || fail "token 不匹配时锁被释放"
pass "非持有者不能释放锁"

cat > "$WORK/qfixture.sh" <<'EOF_QFIXTURE'
#!/bin/bash
set -euo pipefail
ROOT="$1"
LOCK="$2"
LOG="$3"
CTRL="$4"
NAME="$5"
MODE="$6"
WAIT="$7"
source "$ROOT/scripts/port-lock.sh"
export MATCHSTICKS_DS_TEST_PORT_WAIT="$WAIT"
trap matchsticks_test_port_lock_release EXIT
trap 'exit 143' TERM
trap 'exit 129' HUP
touch "$CTRL/$NAME.started"
matchsticks_test_port_lock_acquire "$NAME" "$LOCK"
printf 'enter:%s\n' "$NAME" >> "$LOG"
touch "$CTRL/$NAME.in"
if [ "$MODE" = "once" ]; then
    printf 'exit:%s\n' "$NAME" >> "$LOG"
    exit 0
fi
i=0
while [ ! -e "$CTRL/$NAME.release" ] && [ "$i" -lt 600 ]; do
    sleep 0.05
    i=$((i + 1))
done
printf 'exit:%s\n' "$NAME" >> "$LOG"
exit 0
EOF_QFIXTURE
chmod +x "$WORK/qfixture.sh"

start_qfixture() { # $1=名字 $2=锁目录 $3=日志 $4=模式(hold|once) $5=等待秒数
    bash "$WORK/qfixture.sh" "$PWD" "$2" "$3" "$WORK" "$1" "$4" "$5" > "$WORK/$1.out" 2>&1 &
    PIDS+=("$!")
    STARTED_PID="$!"
}

tickets_with_owner() { # $1=锁目录：stdout 输出已写好 owner 的队票目录数
    local d n=0
    for d in "$1.queue"/t.*; do
        [ -d "$d" ] && [ -f "$d/owner" ] || continue
        n=$((n + 1))
    done
    echo "$n"
}
has_tickets_with_owner() { # $1=锁目录 $2=期望数量
    [ -d "$1.queue" ] && [ "$(tickets_with_owner "$1")" -eq "$2" ]
}

echo "== 至少三个竞争者按 FIFO 顺序接管、互斥与拒绝非阻塞插队 =="
LOCK_Q="$WORK/fifo.lock"
LOG_Q="$WORK/fifo.log"
: > "$LOG_Q"
start_qfixture H "$LOCK_Q" "$LOG_Q" hold 15
H_PID="$STARTED_PID"
wait_until 5 test -e "$WORK/H.in" || fail "FIFO：H 未持锁"
start_qfixture C1 "$LOCK_Q" "$LOG_Q" hold 20
C1_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_Q" 1 || fail "FIFO：C1 未入队"
start_qfixture C2 "$LOCK_Q" "$LOG_Q" hold 20
C2_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_Q" 2 || fail "FIFO：C2 未入队"
start_qfixture C3 "$LOCK_Q" "$LOG_Q" hold 20
C3_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_Q" 3 || fail "FIFO：C3 未入队"

set +e
MATCHSTICKS_DS_TEST_PORT_WAIT=0 bash "$WORK/qfixture.sh" "$PWD" "$LOCK_Q" "$LOG_Q" "$WORK" NB0 once 0 > "$WORK/NB0.out" 2>&1
NB0_RC=$?
set -e
[ "$NB0_RC" -eq 3 ] || fail "FIFO：非阻塞新到者 NB0 应退出 3，实际 ${NB0_RC}"
[ ! -e "$WORK/NB0.in" ] || fail "FIFO：非阻塞新到者 NB0 插队进入了临界区"
[ "$(tickets_with_owner "$LOCK_Q")" -eq 3 ] || fail "FIFO：NB0 超时后未清理自己的队票"
[ "$(lines "$LOG_Q")" -eq 1 ] || fail "FIFO：H 持锁期间有竞争者进入临界区"

touch "$WORK/H.release"
wait_until 8 test -e "$WORK/C1.in" || fail "FIFO：C1 未第一个接管（$(cat "$WORK/C1.out")）"
[ ! -e "$WORK/C2.in" ] && [ ! -e "$WORK/C3.in" ] || fail "FIFO：C1 持锁时 C2/C3 提前进入"
touch "$WORK/C1.release"
wait_until 8 test -e "$WORK/C2.in" || fail "FIFO：C2 未第二个接管"
[ ! -e "$WORK/C3.in" ] || fail "FIFO：C2 持锁时 C3 提前进入"
touch "$WORK/C2.release"
wait_until 8 test -e "$WORK/C3.in" || fail "FIFO：C3 未第三个接管"
touch "$WORK/C3.release"
for pid in "$H_PID" "$C1_PID" "$C2_PID" "$C3_PID"; do
    wait "$pid" || fail "FIFO：参与者非零退出（pid=${pid}）"
done
[ ! -d "$LOCK_Q" ] || fail "FIFO：全部结束后锁目录仍存在"
cat > "$WORK/fifo.expected" <<'EOF_FIFO_EXPECTED'
enter:H
exit:H
enter:C1
exit:C1
enter:C2
exit:C2
enter:C3
exit:C3
EOF_FIFO_EXPECTED
diff -u "$WORK/fifo.expected" "$LOG_Q" >/dev/null || fail "FIFO：接管顺序不符：$(tr '\n' ' ' < "$LOG_Q")"
[ "$(tickets_with_owner "$LOCK_Q")" -eq 0 ] || fail "FIFO：结束后仍有队票残留"
pass "四个竞争者严格按入队先后接管，互斥成立，非阻塞后来者不能插队"

echo "== 排队者信号取消与队首 KILL 崩溃恢复 =="
LOCK_C="$WORK/cancel.lock"
LOG_C="$WORK/cancel.log"
: > "$LOG_C"
start_qfixture CH "$LOCK_C" "$LOG_C" hold 10
CH_PID="$STARTED_PID"
wait_until 5 test -e "$WORK/CH.in" || fail "取消：CH 未持锁"
start_qfixture CQ "$LOCK_C" "$LOG_C" hold 30
CQ_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_C" 1 || fail "取消：CQ 未入队"
OWNER_BEFORE="$(cat "$LOCK_C/owner")"
kill -TERM "$CQ_PID"
CQ_RC=0
wait "$CQ_PID" 2>/dev/null || CQ_RC=$?
[ "$CQ_RC" -eq 143 ] || fail "取消：CQ 被 TERM 取消后退出码为 ${CQ_RC}，预期 143"
[ ! -e "$WORK/CQ.in" ] || fail "取消：CQ 取消前已错误进入临界区"
[ "$(tickets_with_owner "$LOCK_C")" -eq 0 ] || fail "取消：CQ 退出后队票未清理"
[ "$(cat "$LOCK_C/owner")" = "$OWNER_BEFORE" ] || fail "取消：CQ 退出误动了持锁者的 owner"
touch "$WORK/CH.release"
wait "$CH_PID" || fail "取消：CH 未正常退出"
wait_until 5 test ! -d "$LOCK_C" || fail "取消：CH 释放后锁目录残留"

LOCK_K="$WORK/headkill.lock"
LOG_K="$WORK/headkill.log"
: > "$LOG_K"
start_qfixture KH "$LOCK_K" "$LOG_K" hold 10
KH_PID="$STARTED_PID"
wait_until 5 test -e "$WORK/KH.in" || fail "队首崩溃：KH 未持锁"
start_qfixture KQ1 "$LOCK_K" "$LOG_K" hold 20
KQ1_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_K" 1 || fail "队首崩溃：KQ1 未成为队首"
start_qfixture KQ2 "$LOCK_K" "$LOG_K" hold 20
KQ2_PID="$STARTED_PID"
wait_until 5 has_tickets_with_owner "$LOCK_K" 2 || fail "队首崩溃：KQ2 未排到第二位"
kill -KILL "$KQ1_PID"
wait "$KQ1_PID" 2>/dev/null || true
[ -d "$LOCK_K" ] || fail "队首崩溃：KH 锁被误删"
[ "$(tickets_with_owner "$LOCK_K")" -ge 1 ] || fail "队首崩溃：测试前提不成立（被杀队首未留下残留票）"
touch "$WORK/KH.release"
wait "$KH_PID" || fail "队首崩溃：KH 未正常释放"
wait_until 8 test -e "$WORK/KQ2.in" || fail "队首崩溃：队首被杀后 KQ2 未能接管（$(cat "$WORK/KQ2.out")）"
[ ! -e "$WORK/KQ1.in" ] || fail "队首崩溃：已死队首 KQ1 竟进入临界区"
touch "$WORK/KQ2.release"
wait "$KQ2_PID" || fail "队首崩溃：KQ2 未正常退出"
wait_until 5 test ! -d "$LOCK_K" || fail "队首崩溃：KQ2 退出后锁未释放"
pass "排队中 TERM 取消清票不动锁；队首 SIGKILL 残留票被跳过并恢复"

echo "== 新旧工作树互认同一把锁、旧格式 owner 与非阻塞 stale 回收 =="
cat > "$WORK/old-style-fixture.sh" <<'EOF_OLDFIX'
#!/bin/bash
set -euo pipefail
LOCK="$1"
CTRL="$2"
TOK="old.$RANDOM.$RANDOM"
started=$SECONDS
while ! mkdir "$LOCK" 2>/dev/null; do
    [ $((SECONDS - started)) -lt 15 ] || exit 3
    sleep 0.5
done
printf '%s %s\n' "$$" "$TOK" > "$LOCK/owner"
touch "$CTRL/old.in"
i=0
while [ ! -e "$CTRL/old.release" ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
done
p=""
t=""
if [ -f "$LOCK/owner" ]; then read -r p t < "$LOCK/owner" || true; fi
if [ "$p" = "$$" ] && [ "$t" = "$TOK" ]; then
    rm -f "$LOCK/owner"
    rmdir "$LOCK" 2>/dev/null || true
fi
touch "$CTRL/old.released"
EOF_OLDFIX

LOCK_O="$WORK/oldnew.lock"
LOG_O="$WORK/oldnew.log"
: > "$LOG_O"
bash "$WORK/old-style-fixture.sh" "$LOCK_O" "$WORK" > "$WORK/old-style.out" 2>&1 &
OLD_PID=$!
PIDS+=("$OLD_PID")
wait_until 5 test -e "$WORK/old.in" || fail "新旧兼容：旧式持锁者未拿到锁"
start_qfixture NEW1 "$LOCK_O" "$LOG_O" hold 10
NEW1_PID="$STARTED_PID"
sleep 1
[ ! -e "$WORK/NEW1.in" ] || fail "新旧兼容：新锁在旧式持锁时进入了临界区"
touch "$WORK/old.release"
wait "$OLD_PID" || fail "新旧兼容：旧式持锁者未正常退出"
wait_until 8 test -e "$WORK/NEW1.in" || fail "新旧兼容：旧式释放后新锁未接管"
touch "$WORK/NEW1.release"
wait "$NEW1_PID" || fail "新旧兼容：NEW1 未正常退出"
wait_until 5 test ! -d "$LOCK_O" || fail "新旧兼容：新锁退出后旧式目录未消失"

# 反向：新式持锁时旧式 mkdir 抢不到；新式释放后旧式 mkdir 能拿到同一目录
start_qfixture NEW2 "$LOCK_O" "$LOG_O" hold 10
NEW2_PID="$STARTED_PID"
wait_until 5 test -e "$WORK/NEW2.in" || fail "新旧兼容：NEW2 未拿到锁"
(
    set -euo pipefail
    LOCK="$LOCK_O"
    if mkdir "$LOCK" 2>/dev/null; then
        echo "旧式 mkdir 在新式持锁时成功" >&2
        exit 1
    fi
    touch "$WORK/old-could-not-mkdir"
)
[ -e "$WORK/old-could-not-mkdir" ] || fail "新旧兼容：旧式 mkdir 未受阻"
touch "$WORK/NEW2.release"
wait "$NEW2_PID" || fail "新旧兼容：NEW2 未正常退出"
wait_until 5 test ! -d "$LOCK_O" || fail "新旧兼容：NEW2 后锁目录残留"

# 旧式 2 字段死锁 owner 在 WAIT=0 下也照旧回收（保留原非阻塞回收语义）
mkdir "$LOCK_O"
printf '99999998 legacytoken\n' > "$LOCK_O/owner"
MATCHSTICKS_DS_TEST_PORT_WAIT=0 matchsticks_test_port_lock_acquire LEGACY_NONBLOCK "$LOCK_O" \
    || fail "新旧兼容：WAIT=0 未回收旧格式死锁 owner"
[ -f "$LOCK_O/owner" ] || fail "新旧兼容：回收后未写入新 owner"
matchsticks_test_port_lock_release
[ ! -d "$LOCK_O" ] || fail "新旧兼容：释放后锁目录残留"
pass "新旧调用者共用同一锁目录互斥，旧 2 字段 owner 与非阻塞 stale 回收兼容"

echo "== PID 复用识别：不回收真活锁、不强杀被复用 PID 上的无关进程 =="
sleep 30 &
SLEEP_HELPER_PID="$!"
PIDS+=("$SLEEP_HELPER_PID")
LOCK_P="$WORK/pidreuse.lock"
mkdir "$LOCK_P"
REAL_LSTART="$(LC_ALL=C ps -p "$SLEEP_HELPER_PID" -o lstart= 2>/dev/null)"
REAL_COMPACT="$(set -- $REAL_LSTART; printf '%s_%s_%s_%s_%s' "$1" "$2" "$3" "$4" "$5")"
printf '%s %s.11.22\n' "$SLEEP_HELPER_PID" "$REAL_COMPACT" > "$LOCK_P/owner"
set +e
MATCHSTICKS_DS_TEST_PORT_WAIT=0 bash "$WORK/qfixture.sh" "$PWD" "$LOCK_P" "$LOG_O" "$WORK" PR0 once 0 > "$WORK/PR0.out" 2>&1
PR0_RC=$?
set -e
[ "$PR0_RC" -eq 3 ] || fail "PID 复用：属主 birth 匹配时应视为活锁拒绝非阻塞接管（rc=${PR0_RC}）"
[ -d "$LOCK_P" ] || fail "PID 复用：活锁被误删"
kill -0 "$SLEEP_HELPER_PID" 2>/dev/null || fail "PID 复用：无关进程被杀"

# 同一活 PID，但 owner token 记录的 lstart 与当前进程不一致 => PID 已被复用，锁属主早已死亡
printf '%s %s\n' "$SLEEP_HELPER_PID" "Wed_Jan_01_00:00:00_2020.11.22" > "$LOCK_P/owner"
MATCHSTICKS_DS_TEST_PORT_WAIT=0 matchsticks_test_port_lock_acquire REUSE_RECOVER "$LOCK_P" \
    || fail "PID 复用：未识别出复用 PID 留下的死锁"
matchsticks_test_port_lock_release
kill -0 "$SLEEP_HELPER_PID" 2>/dev/null || fail "PID 复用：回收 stale 锁时强杀了 PID 上的现有进程"
kill -TERM "$SLEEP_HELPER_PID" 2>/dev/null || true
wait "$SLEEP_HELPER_PID" 2>/dev/null || true
SLEEP_HELPER_PID=""
[ ! -d "$LOCK_P" ] || fail "PID 复用：测试锁释放后仍残留"
pass "birth 一致的真活锁不误删；birth 不一致的复用 PID 死锁可回收且不杀现有进程"

echo "== 跨进程非所有者解锁与重复释放/再获取 =="
LOCK_X="$WORK/nonowner.lock"
(
    export MATCHSTICKS_DS_TEST_PORT_WAIT=5
    matchsticks_test_port_lock_acquire MAIN_X "$LOCK_X"
    (
        source scripts/port-lock.sh
        matchsticks_test_port_lock_release
    ) || exit 1
    [ -d "$LOCK_X" ] || { echo "另一进程的空 release 删掉了活锁" >&2; exit 1; }
    matchsticks_test_port_lock_release
    matchsticks_test_port_lock_release
    [ ! -d "$LOCK_X" ] || { echo "重复 release 后锁未释放" >&2; exit 1; }
    MATCHSTICKS_DS_TEST_PORT_WAIT=5 matchsticks_test_port_lock_acquire AGAIN "$LOCK_X"
    matchsticks_test_port_lock_release
) || fail "跨进程非所有者解锁或重复 release/再获取失败"
[ ! -d "$LOCK_X" ] || fail "跨进程测试后锁目录残留"
pass "其他进程无法解锁；重复 release 安全，释放后可立即再获取"

echo "== 排队/持锁计时指标：JSONL 可解析且不污染 stdout =="
METRICS_FILE="$WORK/metrics.jsonl"
LOCK_M="$WORK/metrics.lock"
(
    export MATCHSTICKS_DS_TEST_PORT_WAIT=5
    export MATCHSTICKS_DS_METRICS_FILE="$METRICS_FILE"
    matchsticks_test_port_lock_acquire METRIC_HOLDER "$LOCK_M"
    set +e
    MATCHSTICKS_DS_TEST_PORT_WAIT=1 bash -c '
        source scripts/port-lock.sh
        export MATCHSTICKS_DS_METRICS_FILE="$1"
        matchsticks_test_port_lock_acquire METRIC_WAITER "$2"
    ' _ "$METRICS_FILE" "$LOCK_M" >/dev/null 2>"$WORK/metric-waiter.err"
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || { echo "指标超时用例退出码非 3：$rc" >&2; exit 1; }
    matchsticks_test_port_lock_release
) > "$WORK/metrics-stdout.txt" 2> "$WORK/metrics-stderr.txt"
[ ! -s "$WORK/metrics-stdout.txt" ] || fail "指标污染了调用方 stdout"
grep -q '^MDS_METRICS {' "$WORK/metrics-stderr.txt" || fail "stderr 未输出 MDS_METRICS 前缀记录"
python3 - "$METRICS_FILE" <<'PY' || fail "指标 JSONL 解析或字段校验失败"
import json
import sys

lines = [line for line in open(sys.argv[1], encoding="utf-8").read().splitlines() if line.strip()]
assert len(lines) >= 3, f"指标条数不足：{len(lines)}"
events = [json.loads(line) for line in lines]
for e in events:
    assert e["schema"] == 1
    if e["event"] == "port_lock_wait":
        assert isinstance(e["queue_wait_ms"], int) and e["queue_wait_ms"] >= 0
    elif e["event"] == "port_lock_hold":
        assert isinstance(e["hold_ms"], int) and e["hold_ms"] >= 0 and isinstance(e["released"], bool)
    else:
        raise AssertionError(f"未知指标事件：{e}")
waits = [e for e in events if e["event"] == "port_lock_wait"]
holds = [e for e in events if e["event"] == "port_lock_hold"]
assert any(e["result"] == "acquired" and e["caller"] == "METRIC_HOLDER" for e in waits)
assert any(e["result"] == "timeout" and e["caller"] == "METRIC_WAITER" for e in waits)
assert any(e["caller"] == "METRIC_HOLDER" and e["hold_ms"] >= 0 and e["released"] is True for e in holds)
PY
pass "指标为纯 JSONL 文件 + stderr MDS_METRICS 前缀，字段完整且不写 stdout"

echo "== test-core.sh 被 TERM 打断：先收测试子进程再放锁（#605）=="
CORE_FIX="$WORK/core-signal"
mkdir -p "$CORE_FIX/scripts" "$CORE_FIX/bin" "$CORE_FIX/mock-bin" "$CORE_FIX/tmp"
cp scripts/test-core.sh scripts/exit-guard.sh "$CORE_FIX/scripts/"
printf '#!/bin/bash\necho "exit-guard 回归全部通过"\n' > "$CORE_FIX/scripts/test-exit-guard.sh"
cat > "$CORE_FIX/scripts/port-lock.sh" <<'EOF_CPSTUB'
matchsticks_test_port_lock_acquire() { echo "acquire" >> "$CORE_TRACE"; }
matchsticks_test_port_lock_release() {
    local alive=0 cpid=""
    if [ -f "$CORE_CHILD_FILE" ]; then cpid="$(cat "$CORE_CHILD_FILE")"; fi
    if [ -n "$cpid" ] && kill -0 "$cpid" 2>/dev/null; then alive=1; fi
    echo "release child_alive_at_release=${alive}" >> "$CORE_TRACE"
}
EOF_CPSTUB
cat > "$CORE_FIX/bin/swift" <<'EOF_CSWIFT'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "--version" ]; then echo "Swift version 6.0 (fixture)"; exit 0; fi
if [ "${1:-}" = "build" ] && [ "${2:-}" = "--show-bin-path" ]; then echo "$CORE_MOCK_BIN"; exit 0; fi
exit 0
EOF_CSWIFT
cat > "$CORE_FIX/mock-bin/DSCoreTests" <<'EOF_CMOCK'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = --filter ]; then echo scripts/test-core.sh >&2; exit 64; fi
f="${MATCHSTICKS_DRIVER_STAION_TEST_ONLY-}"
if [ "$f" = "__mds_zero_match_probe_428__" ]; then echo "1 checks, 0 failures"; exit 1; fi
if [ "$f" = "controlPacketGoldenMin" ]; then printf '  PASS  controlPacketGoldenMin\n\n2 checks, 0 failures\n'; exit 0; fi
if [ "${MOCK_FAIL_MAIN:-0}" = "1" ]; then
    printf '  PASS  s1\n\n100 checks, 2 failures\n'
    exit 7
fi
echo "$$" > "$CORE_CHILD_FILE"
trap 'echo "child_term" >> "$CORE_TRACE"; exit 0' TERM
echo "main running"
for _ in $(seq 1 300); do sleep 0.1; done
exit 1
EOF_CMOCK
printf '#!/bin/sh\nexit 0\n' > "$CORE_FIX/bin/lsof"
chmod +x "$CORE_FIX/bin/swift" "$CORE_FIX/bin/lsof" "$CORE_FIX/mock-bin/DSCoreTests" "$CORE_FIX/scripts/test-exit-guard.sh"

CORE_TRACE="$CORE_FIX/trace.log"
CORE_CHILD_FILE="$CORE_FIX/child.pid"
: > "$CORE_TRACE"
env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY -u MATCHSTICKS_DS_TEST_PORT_WAIT \
    PATH="$CORE_FIX/bin:$PATH" TMPDIR="$CORE_FIX/tmp" \
    MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 \
    CORE_TRACE="$CORE_TRACE" CORE_CHILD_FILE="$CORE_CHILD_FILE" CORE_MOCK_BIN="$CORE_FIX/mock-bin" \
    bash "$CORE_FIX/scripts/test-core.sh" > "$CORE_FIX/out.log" 2>&1 &
SIG_SCRIPT_PID=$!
PIDS+=("$SIG_SCRIPT_PID")
wait_until 5 test -s "$CORE_CHILD_FILE" || fail "#605：桩 DSCoreTests 未在主运行阶段启动"
kill -TERM "$SIG_SCRIPT_PID"
SIG_RC=0
wait "$SIG_SCRIPT_PID" 2>/dev/null || SIG_RC=$?
[ "$SIG_RC" -eq 130 ] || fail "#605：TERM 后退出码为 ${SIG_RC}，预期 130"
grep -q "child_term" "$CORE_TRACE" || fail "#605：子进程未收到终止信号"
grep -q "release child_alive_at_release=0" "$CORE_TRACE" \
    || fail "#605：释放锁时子进程仍活着：$(tr '\n' ' ' < "$CORE_TRACE")"
TERM_LINE="$(grep -n 'child_term' "$CORE_TRACE" | head -1 | cut -d: -f1)"
REL_LINE="$(grep -n '^release ' "$CORE_TRACE" | tail -1 | cut -d: -f1)"
[ -n "$TERM_LINE" ] && [ -n "$REL_LINE" ] && [ "$TERM_LINE" -lt "$REL_LINE" ] \
    || fail "#605：释放锁发生在结束子进程之前（$(tr '\n' ' ' < "$CORE_TRACE")）"
[ -z "$(ls -A "$CORE_FIX/tmp" 2>/dev/null)" ] || fail "#605：信号退出后临时目录有残留"

# 主运行非零失败同样原样传播退出码、清理临时文件、在子进程结束后释放锁
: > "$CORE_TRACE"
rm -f "$CORE_CHILD_FILE"
set +e
env -u MATCHSTICKS_DRIVER_STAION_TEST_ONLY -u MATCHSTICKS_DS_TEST_PORT_WAIT \
    PATH="$CORE_FIX/bin:$PATH" TMPDIR="$CORE_FIX/tmp" \
    MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1 MOCK_FAIL_MAIN=1 \
    CORE_TRACE="$CORE_TRACE" CORE_CHILD_FILE="$CORE_CHILD_FILE" CORE_MOCK_BIN="$CORE_FIX/mock-bin" \
    bash "$CORE_FIX/scripts/test-core.sh" > "$CORE_FIX/out-fail.log" 2>&1
MAIN_FAIL_RC=$?
set -e
[ "$MAIN_FAIL_RC" -eq 7 ] || fail "test-core 失败传播：runner 退出 7 被改成 ${MAIN_FAIL_RC}"
grep -q "release child_alive_at_release=0" "$CORE_TRACE" || fail "test-core 失败路径未先收子进程再放锁"
[ -z "$(ls -A "$CORE_FIX/tmp" 2>/dev/null)" ] || fail "test-core 失败路径临时目录有残留"
pass "test-core.sh 信号与失败路径均先收子进程、清临时文件再放锁，退出码不吞"

echo "固定端口锁回归全部通过"
matchsticks_exit_guard_finish
