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
cleanup() {
    local pid
    for pid in ${PIDS[@]+"${PIDS[@]}"}; do
        local command
        command="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$command" in
            *"$WORK/fixture.sh"*) kill -TERM "$pid" 2>/dev/null || true ;;
        esac
        wait "$pid" 2>/dev/null || true
    done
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

echo "固定端口锁回归全部通过"
matchsticks_exit_guard_finish
