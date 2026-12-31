#!/bin/bash
# 资源监视生命周期与报告完整性硬门回归（#597）。自包含夹具：不占固定端口、不启动 App、不碰 defaults。
# 本测试拉起的进程一律按「PID + lstart」登记与核对，只杀 lstart 匹配的已登记 PID，绝不按命令行模式杀。
# 默认跑全部用例（含变异测试）；传一个或多个用例名可只跑子集（供变异测试定向复跑）。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

ROOT="$PWD"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SOURCE_SCRIPTS_DIR="${RESOURCE_MONITOR_TEST_SOURCE_DIR:-$ROOT/scripts}"
[ -f "$SOURCE_SCRIPTS_DIR/resource-monitor.sh" ] || { echo "找不到待测 resource-monitor.sh：$SOURCE_SCRIPTS_DIR" >&2; exit 2; }
[ -f "$SOURCE_SCRIPTS_DIR/background-performance-report.py" ] || { echo "找不到待测 background-performance-report.py：$SOURCE_SCRIPTS_DIR" >&2; exit 2; }
REPORT_PY="$SOURCE_SCRIPTS_DIR/background-performance-report.py"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-resource-monitor-tests.XXXXXX")"
SEEN="$WORK/seen.tsv"
ROOTS_FILE="$WORK/roots.list"
EXTRA_ROOTS_FILE="$WORK/extra-roots.list"
DECOYS_FILE="$WORK/decoys.tsv"
: >"$SEEN"
: >"$ROOTS_FILE"
: >"$EXTRA_ROOTS_FILE"
: >"$DECOYS_FILE"
PASS=0

pass() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
fail() { echo "  ✗ $1" >&2; exit 1; }

lstart_of() { LC_ALL=C ps -p "${1:-0}" -o lstart= 2>/dev/null || true; }

pid_alive() { # 存活且非僵尸（僵尸已退出，只是还没被父进程 wait 收掉）
    local p="${1:-}"
    local st=""
    case "$p" in ''|0|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    st="$(ps -p "$p" -o stat= 2>/dev/null || true)"
    case "$st" in Z*) return 1 ;; esac
    return 0
}

same_proc_alive() { # $1=pid $2=登记的 lstart；两者一致且非僵尸才算原进程还在
    local p="${1:-}"
    local want_ls="${2:-}"
    local now_ls
    [ -n "$want_ls" ] || return 1
    now_ls="$(lstart_of "$p")"
    if [ -z "$now_ls" ] || [ "$now_ls" != "$want_ls" ]; then
        return 1
    fi
    pid_alive "$p"
}

descendants() { # 只读递归列出 $1 的当前后代
    local child
    for child in $(pgrep -P "${1:-0}" 2>/dev/null || true); do
        printf '%s\n' "$child"
        descendants "$child"
    done
}

append_unique() { # $1=值 $2=文件
    [ -n "$1" ] || return 0
    if ! LC_ALL=C grep -Fxq -- "$1" "$2" 2>/dev/null; then
        printf '%s\n' "$1" >>"$2"
    fi
}

register_pair() { # $1=pid $2=lstart；写入 SEEN（只登记，不杀）
    local p="$1"
    local ls_="$2"
    case "$p" in ''|0|*[!0-9]*) return 0 ;; esac
    [ -n "$ls_" ] || return 0
    if ! awk -F '\t' -v pid="$p" -v ls="$ls_" '$1 == pid && $2 == ls { found=1 } END { exit found ? 0 : 1 }' "$SEEN"; then
        printf '%s\t%s\n' "$p" "$ls_" >>"$SEEN"
    fi
}

register_tree() { # $1=根 PID：把根与当前后代按 PID+lstart 登记进 SEEN
    local root="${1:-}"
    local p
    local ls_
    [ -n "$root" ] || return 0
    for p in "$root" $(descendants "$root"); do
        ls_="$(lstart_of "$p")"
        register_pair "$p" "$ls_"
    done
    return 0
}

track_root() { # 额外跟踪一棵独立进程树（如父死测试里的监视子壳）
    append_unique "${1:-}" "$EXTRA_ROOTS_FILE"
    register_tree "${1:-}"
}

kill_tree_now() { # 立即按 PID+lstart 收掉一棵树的现存进程（先快照后代再杀）
    local root="$1"
    local snap="$WORK/kill-snap.$$.$RANDOM.tsv"
    local p
    local ls_
    : >"$snap"
    for p in "$root" $(descendants "$root"); do
        ls_="$(lstart_of "$p")"
        if [ -n "$ls_" ]; then
            printf '%s\t%s\n' "$p" "$ls_" >>"$snap"
            register_pair "$p" "$ls_"
        fi
    done
    while IFS=$'\t' read -r p ls_; do
        [ -n "$p" ] || continue
        if [ "$(lstart_of "$p")" = "$ls_" ]; then
            kill -KILL "$p" 2>/dev/null || true
        fi
    done <"$snap"
    rm -f "$snap"
}

cleanup() {
    local pass_no
    local p
    local ls_
    local roots
    roots="$(cat "$ROOTS_FILE" "$EXTRA_ROOTS_FILE" 2>/dev/null || true)"
    for pass_no in 1 2 3; do
        for p in $roots; do
            if pid_alive "$p"; then register_tree "$p"; fi
        done
        while IFS=$'\t' read -r p ls_; do
            [ -n "$p" ] || continue
            if [ -n "$ls_" ] && [ "$(lstart_of "$p")" = "$ls_" ]; then
                kill -KILL "$p" 2>/dev/null || true
            fi
        done <"$SEEN"
        sleep 0.2
    done
    while IFS=$'\t' read -r p ls_; do
        [ -n "$p" ] || continue
        if [ -n "$ls_" ] && [ "$(lstart_of "$p")" = "$ls_" ]; then
            kill -KILL "$p" 2>/dev/null || true
        fi
    done <"$DECOYS_FILE"
    sleep 0.2
    for p in $roots; do
        if [ -n "$p" ] && ! pid_alive "$p"; then wait "$p" 2>/dev/null || true; fi
    done
    rm -rf -- "$WORK"
}

matchsticks_exit_guard_install cleanup
trap 'exit 130' INT
trap 'exit 143' TERM

assert_no_tracked_alive() { # $SEEN 里登记的进程不得有原进程仍存活
    local p
    local ls_
    local bad=""
    while IFS=$'\t' read -r p ls_; do
        [ -n "$p" ] || continue
        if same_proc_alive "$p" "$ls_"; then bad="$bad $p"; fi
    done <"$SEEN"
    [ -z "$bad" ] || fail "本测试登记的进程仍存活未清理（PID:${bad}）"
}

run_bounded() { # $1=超时秒数 $2=输出文件 $3...=命令；返回真实退出码，超时返回 124 并收本树登记进程
    local limit="$1"
    local out_file="$2"
    shift 2
    "$@" >"$out_file" 2>&1 &
    local pid=$!
    append_unique "$pid" "$ROOTS_FILE"
    register_tree "$pid"
    local ticks=$((limit * 10))
    local i=0
    local rc=0
    while [ "$i" -lt "$ticks" ]; do
        if ! pid_alive "$pid"; then
            rc=0
            wait "$pid" 2>/dev/null || rc=$?
            return "$rc"
        fi
        sleep 0.1
        i=$((i + 1))
    done
    kill_tree_now "$pid"
    wait "$pid" 2>/dev/null || true
    return 124
}

wait_file_lines() { # $1=文件 $2=最小非空行数 $3=超时十分之一秒计数（如 50=5s）
    local f="$1"
    local min_lines="$2"
    local ticks="$3"
    local i=0
    local n
    while [ "$i" -lt "$ticks" ]; do
        n=0
        [ -f "$f" ] && n="$(grep -c '.' "$f" 2>/dev/null || true)"
        if [ "${n:-0}" -ge "$min_lines" ]; then return 0; fi
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}

now_ms() {
    python3 -c 'import time; print(int(time.monotonic() * 1000))' 2>/dev/null || printf '%s' "$(( $(date +%s) * 1000 ))"
}

kv_get() { # $1=key $2=file（只读 key=value 文本，不 source 文件）
    awk -F= -v k="$1" '$1 == k { print $2; exit }' "$2" 2>/dev/null || true
}

check_samples_file() { # $1=resources.jsonl $2=最少行数：JSON 合法、行数达标、at 不回退、最大相邻间隔 <=3s
    python3 - "$1" "$2" <<'PY'
import json
import sys
from pathlib import Path
path = Path(sys.argv[1])
min_lines = int(sys.argv[2])
lines = [line for line in path.read_text().splitlines() if line.strip()] if path.exists() else []
assert len(lines) >= min_lines, f"样本行数 {len(lines)} < {min_lines}"
rows = [json.loads(line) for line in lines]
times = [r["at"] for r in rows]
for prev, cur in zip(times, times[1:]):
    assert 0 <= cur - prev <= 3, f"相邻样本间隔异常: {prev} -> {cur}"
PY
}

assert_exit_reason() { # $1=lifecycle $2=reason $3=monitor_pid $4=最小 samples $5=期望 escalated（空=不查）
    python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json
import sys
from pathlib import Path
path = Path(sys.argv[1])
reason, want_pid, min_samples, want_esc = sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
events = [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []
starts = [e for e in events if e.get("event") == "start"]
assert starts, f"缺少 start 事件: {events}"
start = starts[-1]
assert start["pid"] == want_pid, ("start pid 与 $! 不一致", start["pid"], want_pid)
assert start["byPid"] == want_pid, ("start 写入者不是监视子壳自己", start)
exits = [e for e in events if e.get("event") == "exit"]
assert exits, f"缺少 exit 事件: {events}"
last = exits[-1]
assert last["reason"] == reason, ("退出原因不符", last.get("reason"), reason, last)
assert last["pid"] == want_pid and last["byPid"] == want_pid, ("exit 归属 pid 不符", last, want_pid)
assert last["samples"] >= min_samples, ("退出时采样数不足", last["samples"], min_samples)
if want_esc != "":
    done = [e for e in events if e.get("event") == "stop-complete"]
    assert done, f"缺少 stop-complete: {events}"
    assert done[-1].get("escalated") == int(want_esc), ("是否升级 KILL 不符", done[-1])
PY
}

write_simple_stop_fixture() { # 写出通用「起监视 → 等待 N 秒 → stop_resource_monitor」夹具到 $WORK/simple-stop.sh
    cat >"$WORK/simple-stop.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
WORK="$1"
LIB="$2"
DUR="${3:-2.5}"
source "$LIB/resource-monitor.sh"
resource_monitor &
RESOURCE_MONITOR_PID=$!
mp="$RESOURCE_MONITOR_PID"
echo "$mp" >"$WORK/mon.pid"
sleep "$DUR"
t0=$(python3 -c 'import time; print(int(time.time()*1000))')
stop_resource_monitor
t1=$(python3 -c 'import time; print(int(time.time()*1000))')
cleared=no
[ -z "$RESOURCE_MONITOR_PID" ] && cleared=yes
children="$(pgrep -P "$mp" 2>/dev/null || true)"
{
    echo "stop_ms=$((t1 - t0))"
    echo "cleared=$cleared"
    echo "children=$children"
} >"$WORK/result.env"
EOF
}

verify_simple_stop_result() { # $1=case_dir $2=最小 samples $3=期望 escalated $4=说明
    local case_dir="$1"
    local min_samples="$2"
    local want_esc="$3"
    local desc="$4"
    local mon
    local stop_ms
    local cleared
    local children
    mon="$(cat "$case_dir/mon.pid" 2>/dev/null || true)"
    stop_ms="$(kv_get stop_ms "$case_dir/result.env")"
    cleared="$(kv_get cleared "$case_dir/result.env")"
    children="$(kv_get children "$case_dir/result.env")"
    case "$mon" in ''|*[!0-9]*) fail "${desc}：mon.pid 无效（${mon:-空}）" ;; esac
    case "$stop_ms" in ''|*[!0-9]*) fail "${desc}：stop_ms 无效（${stop_ms:-空}）" ;; esac
    [ "$stop_ms" -le 6000 ] || fail "${desc}：停止耗时 ${stop_ms}ms 超过 6000ms"
    [ "$cleared" = "yes" ] || fail "${desc}：RESOURCE_MONITOR_PID 未清空"
    [ -z "$children" ] || fail "${desc}：监视子壳仍有子进程残留（PID:${children}）"
    if pid_alive "$mon"; then fail "${desc}：监视子壳 $mon 仍存活"; fi
    assert_exit_reason "$case_dir/resources.lifecycle.log" "stop-file" "$mon" "$min_samples" "$want_esc" || fail "${desc}：lifecycle 断言失败"
    check_samples_file "$case_dir/resources.jsonl" "$min_samples" || fail "${desc}：resources.jsonl 采样完整性断言失败"
}

make_report_baseline() { # $1=目录：生成 UDP/trace/日志全达标的报告基线（与资源窗口时间解耦，由参数传边界）
    local dir="$1"
    mkdir -p "$dir"
    python3 - "$dir" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
rows = []
seq = 900
for i in range(186):
    at = 100.0 + i
    trace = []
    for j in range(1, 51):
        trace.append({"at": round(at - 1.0 + j * 0.02, 6), "seq": seq})
        seq = (seq + 1) & 0xFFFF
    rows.append({"at": at, "packets": (i + 1) * 50, "trace": trace})
(root / "stats.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
(root / "app.log").write_text("")
PY
}

run_report_expect() { # $1=名称 $2=资源文件 $3=窗口起点 $4=窗口终点 $5=期望 rc $6=期望 classification $7=基线目录
    local name="$1"
    local res="$2"
    local rs="$3"
    local re_="$4"
    local want_rc="$5"
    local want_class="$6"
    local dir="$7"
    local out="$dir/$name.summary.json"
    local rc=0
    python3 "$REPORT_PY" \
        --stats-file "$dir/stats.jsonl" \
        --log-file "$dir/app.log" \
        --stats-start-line 0 \
        --log-start-line 0 \
        --final-log-start-line 0 \
        --require-packet-trace \
        --resource-file "$res" \
        --resource-window-start-epoch "$rs" \
        --resource-window-end-epoch "$re_" \
        --logical-cpu-count 10 \
        --controlled-load-workers 0 \
        --output "$out" >"$dir/$name.report.out" 2>&1 || rc=$?
    if [ "$rc" -ne "$want_rc" ]; then
        fail "报告用例 $name 期望退出码 ${want_rc}，实际 ${rc}（$(tail -n 3 "$dir/$name.report.out" 2>/dev/null || true)）"
    fi
    python3 - "$out" "$want_class" "$name" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
name = sys.argv[3]
assert summary["classification"] == sys.argv[2], (name, summary["classification"], summary.get("diagnosticErrors"))
if sys.argv[2] != "passed":
    assert summary["diagnosticErrors"], (name, summary)
PY
}

case_normal_stop() {
    local case_dir="$WORK/normal-stop"
    local rc=0
    local stop_ms
    mkdir -p "$case_dir"
    run_bounded 20 "$case_dir/out.log" bash "$WORK/simple-stop.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" 2.5 || rc=$?
    [ "$rc" -eq 0 ] || fail "正常停止夹具失败（rc=${rc}）：$(cat "$case_dir/out.log" 2>/dev/null || true)"
    verify_simple_stop_result "$case_dir" 2 0 "正常停止"
    stop_ms="$(kv_get stop_ms "$case_dir/result.env")"
    assert_no_tracked_alive
    pass "正常停止：停止文件机制有界退出（耗时 ${stop_ms}ms）、lifecycle 原因为 stop-file、样本充足且间隙 <=3s、无遗留子进程"
}

case_early_exit_report() {
    local case_dir="$WORK/early-exit-report"
    local rbase="$case_dir/base"
    local rs=1700000000
    local re_=$((rs + 185))
    local name
    mkdir -p "$rbase"
    make_report_baseline "$rbase"
    python3 - "$rbase" "$rs" "$re_" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
rs, re_ = int(sys.argv[2]), int(sys.argv[3])

def dump(name, times):
    body = "".join(
        json.dumps({"at": t, "loadAverage1": 3.0, "processCpuPercentSum": 120.0}) + "\n"
        for t in times
    )
    (root / name).write_text(body)

full = list(range(rs, re_ + 1))
dump("complete.jsonl", full)
dump("few.jsonl", full[:8])
dump("late-first.jsonl", list(range(rs + 5, re_ + 1)))
dump("early-last.jsonl", list(range(rs, rs + 41)))
dump("big-gap.jsonl", [t for t in full if not (rs + 40 <= t < rs + 45)])
(root / "empty.jsonl").write_text("")
(root / "bad-json.jsonl").write_text('{"at":1700000000,"loadAverage1":3,"processCpuPercentSum":100}\n{bad\n')
PY
    run_report_expect complete "$rbase/complete.jsonl" "$rs" "$re_" 0 passed "$rbase"
    pass "报告完整性正向对照：覆盖完整且间隙正常的资源采样通过（passed，rc=0）"
    for name in missing-file empty few late-first early-last big-gap bad-json; do
        local f="$rbase/$name.jsonl"
        if [ "$name" = "missing-file" ]; then f="$rbase/not-exist-at-all.jsonl"; fi
        run_report_expect "$name" "$f" "$rs" "$re_" 1 diagnostic-incomplete "$rbase"
    done
    pass "报告硬门矩阵：缺失/空文件/样本过少/首样本晚/监视早退末样本早/大间隙/坏 JSON 全部 diagnostic-incomplete 且退出非零"

    # 真实监视子壳被 KILL 后，留下「前几秒有采样、后面全断」的现场，报告必须失败
    cat >"$case_dir/live-parent.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
WORK="$1"
LIB="$2"
source "$LIB/resource-monitor.sh"
resource_monitor &
RESOURCE_MONITOR_PID=$!
echo "$RESOURCE_MONITOR_PID" >"$WORK/mon.pid"
echo ready >"$WORK/ready"
while true; do sleep 0.2; done
EOF
    bash "$case_dir/live-parent.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" >"$case_dir/live.out" 2>&1 &
    local parent_pid=$!
    append_unique "$parent_pid" "$ROOTS_FILE"
    register_tree "$parent_pid"
    wait_file_lines "$case_dir/ready" 1 50 || fail "真实监视夹具未就绪"
    wait_file_lines "$case_dir/resources.jsonl" 3 60 || fail "真实监视夹具采样不足 3 行"
    local mon
    local parent_ls
    local mon_ls
    mon="$(cat "$case_dir/mon.pid")"
    parent_ls="$(lstart_of "$parent_pid")"
    mon_ls="$(lstart_of "$mon")"
    [ -n "$mon_ls" ] || fail "真实监视子壳不存在"
    track_root "$mon"
    local inflight="$case_dir/inflight.tsv"
    local cp
    local cls
    : >"$inflight"
    for cp in $(pgrep -P "$mon" 2>/dev/null || true); do
        cls="$(lstart_of "$cp")"
        [ -n "$cls" ] && printf '%s\t%s\n' "$cp" "$cls" >>"$inflight"
    done
    if [ "$(lstart_of "$mon")" != "$mon_ls" ]; then fail "监视子壳在 KILL 前已变化"; fi
    kill -KILL "$mon" 2>/dev/null || true
    if [ "$(lstart_of "$parent_pid")" = "$parent_ls" ] && [ -n "$parent_ls" ]; then kill -KILL "$parent_pid" 2>/dev/null || true; fi
    # 监视被 KILL 时若有在途 sleep 1，应自然结束而不再派生新 sleep
    local waited=0
    local inflight_left=1
    while [ "$waited" -lt 30 ] && [ "$inflight_left" -gt 0 ]; do
        inflight_left=0
        while IFS=$'\t' read -r cp cls; do
            if [ -n "$cp" ] && same_proc_alive "$cp" "$cls"; then inflight_left=$((inflight_left + 1)); fi
        done <"$inflight"
        [ "$inflight_left" -gt 0 ] && sleep 0.1
        waited=$((waited + 1))
    done
    [ "$inflight_left" -eq 0 ] || fail "监视被 KILL 后原有 sleep 子进程超时未消失"
    wait "$parent_pid" 2>/dev/null || true
    local first_at
    first_at="$(python3 -c 'import json,sys; print(int(json.loads(open(sys.argv[1]).readline())["at"]))' "$case_dir/resources.jsonl")"
    run_report_expect real-killed-monitor "$case_dir/resources.jsonl" "$first_at" "$((first_at + 30))" 1 diagnostic-incomplete "$rbase"
    assert_no_tracked_alive
    pass "真实监视被 KILL：原有 sleep 子进程自行排空无残留，报告对残缺采样判 diagnostic-incomplete（不能假 PASS）"
}

case_term_ignored() {
    local case_dir="$WORK/term-ignored"
    local rc=0
    local mon
    local stop_ms
    mkdir -p "$case_dir"
    cat >"$case_dir/run.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
trap -p TERM >"$1/term-trap.txt"
EOF
    cat "$WORK/simple-stop.sh" >>"$case_dir/run.sh"
    run_bounded 20 "$case_dir/out.log" python3 -c 'import os, signal, sys
signal.signal(signal.SIGTERM, signal.SIG_IGN)
os.execv("/bin/bash", ["/bin/bash"] + sys.argv[1:])' \
        "$case_dir/run.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" 2.0 || rc=$?
    [ "$rc" -eq 0 ] || fail "TERM 忽略启动夹具未在有界时间内完成（rc=${rc}）：$(cat "$case_dir/out.log" 2>/dev/null || true)"
    [ -f "$case_dir/term-trap.txt" ] && [ ! -s "$case_dir/term-trap.txt" ] || fail "故障注入未生效：进入 bash 后 trap -p TERM 非空（$(cat "$case_dir/term-trap.txt" 2>/dev/null || true)）"
    verify_simple_stop_result "$case_dir" 2 0 "TERM 忽略启动"
    mon="$(cat "$case_dir/mon.pid")"
    stop_ms="$(kv_get stop_ms "$case_dir/result.env")"
    assert_no_tracked_alive
    pass "进入 bash 前忽略 SIGTERM（trap 装不上）时：监视仍由停止文件有界停止（${stop_ms}ms，reason=stop-file），无 wait 挂起"
}

case_kill_fallback() {
    local case_dir="$WORK/kill-fallback"
    local rc=0
    local mon
    local stop_rc
    local stop_ms
    local cp
    local cls
    local leftover=0
    mkdir -p "$case_dir"
    cat >"$case_dir/run.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
WORK="$1"
LIB="$2"
source "$LIB/resource-monitor.sh"
( trap '' TERM; while true; do sleep 1; done ) &
RESOURCE_MONITOR_PID=$!
mp="$RESOURCE_MONITOR_PID"
echo "$mp" >"$WORK/mon.pid"
echo "$(LC_ALL=C ps -p "$mp" -o lstart= 2>/dev/null || true)" >"$WORK/mon.lstart"
sleep 0.4
: >"$WORK/mon-children.tsv"
for cp in $(pgrep -P "$mp" 2>/dev/null || true); do
    printf '%s\t%s\n' "$cp" "$(LC_ALL=C ps -p "$cp" -o lstart= 2>/dev/null || true)" >>"$WORK/mon-children.tsv"
done
export MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_STOP_GRACE_SECONDS=1
t0=$(python3 -c 'import time; print(int(time.time()*1000))')
stop_resource_monitor
src=$?
t1=$(python3 -c 'import time; print(int(time.time()*1000))')
{
    echo "stop_ms=$((t1 - t0))"
    echo "stop_rc=$src"
    echo "cleared=$([ -z "$RESOURCE_MONITOR_PID" ] && echo yes || echo no)"
} >"$WORK/result.env"
EOF
    run_bounded 15 "$case_dir/out.log" bash "$case_dir/run.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" || rc=$?
    mon="$(cat "$case_dir/mon.pid" 2>/dev/null || true)"
    local mon_ls
    mon_ls="$(cat "$case_dir/mon.lstart" 2>/dev/null || true)"
    # 若变异去掉了 KILL 兜底导致监视仍活，先登记进 SEEN 让失败退出时安全收掉（只认 PID+lstart）
    if [ -n "$mon" ] && same_proc_alive "$mon" "$mon_ls"; then register_tree "$mon"; fi
    [ "$rc" -eq 0 ] || fail "KILL 兜底夹具超时未返回（rc=${rc}）"
    stop_rc="$(kv_get stop_rc "$case_dir/result.env")"
    stop_ms="$(kv_get stop_ms "$case_dir/result.env")"
    [ "$stop_rc" = "0" ] || fail "stop_resource_monitor 对顽固卡死监视返回非零 stop_rc=$stop_rc"
    case "$stop_ms" in ''|*[!0-9]*) fail "KILL 兜底缺少有效耗时记录" ;; esac
    [ "$stop_ms" -le 5000 ] || fail "KILL 兜底耗时 ${stop_ms}ms 超过有界上限"
    if [ -n "$mon" ] && same_proc_alive "$mon" "$mon_ls"; then fail "顽固监视 $mon 在 KILL 兜底后仍存活"; fi
    python3 - "$case_dir/resources.lifecycle.log" <<'PY' || fail "lifecycle 缺少 stop-kill / escalated=1 证据"
import json
import sys
from pathlib import Path
events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines() if line.strip()]
assert any(e.get("event") == "stop-kill" for e in events), events
done = [e for e in events if e.get("event") == "stop-complete"]
assert done and done[-1].get("escalated") == 1, events
PY
    # 顽固子壳被杀后，其原本在途的 sleep 1 最多 1s 自然退出；有界等它排干
    local i=0
    while [ "$i" -lt 25 ]; do
        leftover=0
        while IFS=$'\t' read -r cp cls; do
            if [ -n "$cp" ] && same_proc_alive "$cp" "$cls"; then leftover=$((leftover + 1)); fi
        done <"$case_dir/mon-children.tsv"
        [ "$leftover" -eq 0 ] && break
        sleep 0.1
        i=$((i + 1))
    done
    [ "$leftover" -eq 0 ] || fail "顽固监视 KILL 后原有 sleep 子进程未在 2.5s 内退出（剩 $leftover 个）"
    assert_no_tracked_alive
    pass "KILL 有界兜底：对忽略 TERM 且不吃停止文件的顽固监视 ${stop_ms}ms 内强杀收尸，escalated=1、原 sleep 排空无残留"
}

case_parent_dead() {
    local case_dir="$WORK/parent-dead"
    local mon
    local mon_ls
    local parent_ls
    local exit_ms
    local cp
    local cls
    local leftover=0
    local i=0
    mkdir -p "$case_dir"
    cat >"$case_dir/main.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
WORK="$1"
LIB="$2"
source "$LIB/resource-monitor.sh"
resource_monitor &
RESOURCE_MONITOR_PID=$!
echo "$RESOURCE_MONITOR_PID" >"$WORK/mon.pid"
echo "$$" >"$WORK/main.pid"
echo ready >"$WORK/ready"
while true; do sleep 0.2; done
EOF
    bash "$case_dir/main.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" >"$case_dir/out.log" 2>&1 &
    local mpid=$!
    append_unique "$mpid" "$ROOTS_FILE"
    register_tree "$mpid"
    wait_file_lines "$case_dir/ready" 1 50 || fail "parent-dead 主壳未就绪"
    mon="$(cat "$case_dir/mon.pid")"
    parent_ls="$(lstart_of "$mpid")"
    mon_ls="$(lstart_of "$mon")"
    [ "$(cat "$case_dir/main.pid")" = "$mpid" ] || fail "夹具主壳 PID 不一致"
    [ -n "$mon_ls" ] || fail "监视子壳未存活"
    track_root "$mon"
    local inflight="$case_dir/inflight.tsv"
    : >"$inflight"
    for cp in $(pgrep -P "$mon" 2>/dev/null || true); do
        cls="$(lstart_of "$cp")"
        [ -n "$cls" ] && printf '%s\t%s\n' "$cp" "$cls" >>"$inflight"
    done
    local t0
    local t1
    t0="$(now_ms)"
    [ "$(lstart_of "$mpid")" = "$parent_ls" ] || fail "主壳在 KILL 前 PID 已变"
    kill -KILL "$mpid" 2>/dev/null || true
    while [ "$i" -lt 60 ]; do
        if ! same_proc_alive "$mon" "$mon_ls"; then break; fi
        sleep 0.05
        i=$((i + 1))
    done
    t1="$(now_ms)"
    exit_ms=$((t1 - t0))
    wait "$mpid" 2>/dev/null || true
    [ "$exit_ms" -le 3000 ] || fail "父进程被 KILL 后监视未在 3 秒内退出（${exit_ms}ms）"
    assert_exit_reason "$case_dir/resources.lifecycle.log" "parent-dead" "$mon" 0 "" || fail "parent-dead 退出原因或 PID 断言失败"
    i=0
    while [ "$i" -lt 25 ]; do
        leftover=0
        while IFS=$'\t' read -r cp cls; do
            if [ -n "$cp" ] && same_proc_alive "$cp" "$cls"; then leftover=$((leftover + 1)); fi
        done <"$inflight"
        [ "$leftover" -eq 0 ] && break
        sleep 0.1
        i=$((i + 1))
    done
    [ "$leftover" -eq 0 ] || fail "父死监视自清后原在途 sleep 未排空"
    assert_no_tracked_alive
    pass "父进程被 KILL（-9）：监视按 parent-dead 在 ${exit_ms}ms 内自行退出（不依赖信号 trap），无孤儿 sleep"
}

run_signal_case() { # $1=INT|TERM $2=期望退出码（130/143） $3=说明
    local sig="$1"
    local want_rc="$2"
    local desc="$3"
    local case_dir="$WORK/signal-$sig"
    local rc=0
    local mpid
    local mon
    local mls
    local t0
    local waited
    mkdir -p "$case_dir/lib"
    cp "$SOURCE_SCRIPTS_DIR/resource-monitor.sh" "$ROOT/scripts/exit-guard.sh" "$case_dir/lib/"
    cat >"$case_dir/main.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
WORK="$1"
LIB="$2"
source "$LIB/exit-guard.sh"
source "$LIB/resource-monitor.sh"
cleanup() {
    stop_resource_monitor || true
    echo done >"$WORK/cleaned"
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT
trap 'exit 143' TERM
resource_monitor &
RESOURCE_MONITOR_PID=$!
echo "$RESOURCE_MONITOR_PID" >"$WORK/mon.pid"
trap -p INT >"$WORK/int-trap.txt"
trap -p TERM >"$WORK/term-trap.txt"
echo ready >"$WORK/ready"
while true; do sleep 0.2; done
EOF
    set -m
    bash "$case_dir/main.sh" "$case_dir" "$case_dir/lib" >"$case_dir/out.log" 2>&1 &
    mpid=$!
    set +m
    append_unique "$mpid" "$ROOTS_FILE"
    register_tree "$mpid"
    wait_file_lines "$case_dir/ready" 1 50 || fail "${desc}：夹具主壳未就绪"
    mon="$(cat "$case_dir/mon.pid")"
    register_tree "$mon"
    mls="$(lstart_of "$mpid")"
    sleep 0.5
    t0="$(now_ms)"
    if [ "$(lstart_of "$mpid")" != "$mls" ]; then fail "${desc}：发信号前主壳 PID 已复用"; fi
    if [ "$sig" = "INT" ]; then
        [ -s "$case_dir/int-trap.txt" ] || fail "INT trap 未装上（信号在进入 bash 前被忽略）"
        kill -INT "$mpid" 2>/dev/null || true
    else
        [ -s "$case_dir/term-trap.txt" ] || fail "TERM trap 未装上"
        kill -TERM "$mpid" 2>/dev/null || true
    fi
    waited=0
    while [ "$waited" -lt 200 ]; do
        if ! pid_alive "$mpid"; then break; fi
        sleep 0.1
        waited=$((waited + 1))
    done
    local elapsed_ms
    elapsed_ms=$(($(now_ms) - t0))
    if pid_alive "$mpid"; then
        kill_tree_now "$mpid"
        fail "${desc}：主壳收到 $sig 后 20s 内未退出"
    fi
    rc=0
    wait "$mpid" 2>/dev/null || rc=$?
    [ "$rc" -eq "$want_rc" ] || fail "${desc}：期望退出码 ${want_rc}，实际 ${rc}（$(cat "$case_dir/out.log" 2>/dev/null || true)）"
    [ -f "$case_dir/cleaned" ] || fail "${desc}：EXIT 清理未执行完成"
    assert_exit_reason "$case_dir/resources.lifecycle.log" "stop-file" "$mon" 1 0 || fail "${desc}：监视未按停止文件停止"
    check_samples_file "$case_dir/resources.jsonl" 1 || fail "${desc}：资源采样文件不完整"
    assert_no_tracked_alive
    pass "${desc}：收到 SIG$sig 退出码 ${want_rc}（信号到退出 ${elapsed_ms}ms），监视经 stop-file 收净、无残留"
}

case_int_signal() { run_signal_case INT 130 "INT 打断"; }
case_term_signal() { run_signal_case TERM 143 "TERM 打断"; }

case_startup_failure() {
    local case_dir="$WORK/startup-failure"
    local rc=0
    local mon
    mkdir -p "$case_dir"
    # A. 采样 PATH 为空：sample_resources 直接返回非零，且不写半截坏 JSON
    local direct="$case_dir/direct"
    local mrc=0
    mkdir -p "$direct"
    run_bounded 10 "$direct/out.log" bash -c 'WORK="$1"; source "$2/resource-monitor.sh"; export PATH=""; sample_resources' _ "$direct" "$SOURCE_SCRIPTS_DIR" || mrc=$?
    [ "$mrc" -ne 0 ] || fail "PATH 为空时 sample_resources 仍返回成功（假绿）"
    if [ -s "$direct/resources.jsonl" ]; then fail "PATH 为空时写入了损坏的 resources.jsonl：$(cat "$direct/resources.jsonl")"; fi

    # B. 监视循环内采样持续失败：监视自身非零快速退出（sample-error），不空转、不遗留
    cat >"$case_dir/monitor-fail.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
WORK="$1"
LIB="$2"
source "$LIB/resource-monitor.sh"
( export PATH=""; resource_monitor ) &
pid=$!
echo "$pid" >"$WORK/mon.pid"
i=0
while [ "$i" -lt 50 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
done
if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    exit 9
fi
rc=0
wait "$pid" 2>/dev/null || rc=$?
echo "$rc" >"$WORK/mon.rc"
EOF
    run_bounded 12 "$case_dir/mf.out" bash "$case_dir/monitor-fail.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" || rc=$?
    [ "$rc" -eq 0 ] || fail "监视采样失败未自行快速退出（外层 rc=${rc}）"
    mon="$(cat "$case_dir/mon.pid")"
    local mon_rc
    mon_rc="$(cat "$case_dir/mon.rc" 2>/dev/null || true)"
    [ "$mon_rc" = "3" ] || fail "监视采样失败期望 exit 3，实际 ${mon_rc:-空}"
    assert_exit_reason "$case_dir/resources.lifecycle.log" "sample-error" "$mon" 0 "" || fail "采样失败 lifecycle 未记录 sample-error"
    if pid_alive "$mon"; then fail "sample-error 退出后监视子壳 $mon 仍存活"; fi

    # C. 监视启动后流程异常退出（如启动后连接/预检失败 exit 42）：EXIT 清理停监视并保留原非零退出码
    cat >"$case_dir/post-fail.sh" <<'EOF'
#!/bin/bash
set -euo pipefail
WORK="$1"
LIB="$2"
EG="$3"
source "$EG"
source "$LIB/resource-monitor.sh"
cleanup() {
    stop_resource_monitor || true
    echo done >"$WORK/cleaned"
}
matchsticks_exit_guard_install cleanup
resource_monitor &
RESOURCE_MONITOR_PID=$!
echo "$RESOURCE_MONITOR_PID" >"$WORK/mon.pid"
sleep 1.2
exit 42
EOF
    rc=0
    run_bounded 15 "$case_dir/pf.out" bash "$case_dir/post-fail.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" "$ROOT/scripts/exit-guard.sh" || rc=$?
    [ "$rc" -eq 42 ] || fail "启动后异常退出应保留退出码 42，实际 $rc"
    [ -f "$case_dir/cleaned" ] || fail "启动后异常退出未执行清理"
    local mon2
    mon2="$(cat "$case_dir/mon.pid")"
    assert_exit_reason "$case_dir/resources.lifecycle.log" "stop-file" "$mon2" 1 0 || fail "启动后异常退出监视未走 stop-file"
    pass "启动/采样失败路径：空 PATH 采样与监视均非零失败且不留坏 JSON，监视启动后异常退出保留退出码 42 并停净监视"

    # D. 真实 test-background-performance.sh 缺失 resource-monitor.sh：source 在建目录/拿锁/构建前即失败
    local mini="$case_dir/mini"
    local tmp_base
    local lock_owner_before
    local lock_owner_after
    mkdir -p "$mini/scripts"
    cp scripts/port-lock.sh scripts/exit-guard.sh scripts/test-background-performance.sh "$mini/scripts/"
    tmp_base="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
    find "$tmp_base" -maxdepth 1 -type d -name 'matchsticks-driver-staion-background-performance.*' 2>/dev/null | LC_ALL=C sort >"$case_dir/work-before.txt"
    lock_owner_before="$(cat /tmp/matchsticks-driver-staion-fixed-ports.lock/owner 2>/dev/null || true)"
    rc=0
    run_bounded 10 "$mini/out.log" env MATCHSTICKS_DS_TEST_PORT_WAIT=0 bash "$mini/scripts/test-background-performance.sh" || rc=$?
    lock_owner_after="$(cat /tmp/matchsticks-driver-staion-fixed-ports.lock/owner 2>/dev/null || true)"
    find "$tmp_base" -maxdepth 1 -type d -name 'matchsticks-driver-staion-background-performance.*' 2>/dev/null | LC_ALL=C sort >"$case_dir/work-after.txt"
    [ "$rc" -ne 0 ] || fail "缺失 resource-monitor.sh 时 test-background-performance.sh 仍返回 0"
    grep -q 'resource-monitor.sh' "$mini/out.log" || fail "失败输出未点名缺失的 resource-monitor.sh：$(cat "$mini/out.log")"
    if grep -q '构建未使能\|MDS_METRICS' "$mini/out.log"; then fail "缺失库时不应在构建或拿锁之后才失败：$(cat "$mini/out.log")"; fi
    if ! cmp -s "$case_dir/work-before.txt" "$case_dir/work-after.txt"; then fail "缺失库启动失败产生了新的临时目录"; fi
    [ "$lock_owner_before" = "$lock_owner_after" ] || fail "缺失库启动失败改动了固定端口锁 owner"
    [ ! -e "$mini/dist" ] || fail "缺失库启动失败仍进入了构建阶段"
    assert_no_tracked_alive
    pass "真实入口缺失 resource-monitor.sh：在建临时目录、构建与拿锁前非零退出，无临时目录/锁残留"
}

case_no_collateral_kill() {
    local case_dir="$WORK/no-collateral-kill"
    local rc=0
    mkdir -p "$case_dir"
    sleep 60 &
    local d1=$!
    local d1_ls
    d1_ls="$(lstart_of "$d1")"
    ( trap '' TERM; while true; do sleep 5; done ) &
    local d2=$!
    local d2_ls
    d2_ls="$(lstart_of "$d2")"
    sleep 0.3
    local d2_child
    local d2_child_ls
    d2_child="$(pgrep -P "$d2" 2>/dev/null | head -1 || true)"
    d2_child_ls="$(lstart_of "$d2_child")"
    printf '%s\t%s\n' "$d1" "$d1_ls" >>"$DECOYS_FILE"
    printf '%s\t%s\n' "$d2" "$d2_ls" >>"$DECOYS_FILE"
    [ -n "$d2_child" ] && printf '%s\t%s\n' "$d2_child" "$d2_child_ls" >>"$DECOYS_FILE"

    run_bounded 20 "$case_dir/out.log" bash "$WORK/simple-stop.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" 2.0 || rc=$?
    [ "$rc" -eq 0 ] || fail "不误杀用例停止流程失败（rc=${rc}）"
    verify_simple_stop_result "$case_dir" 2 0 "不误杀用例"

    local decoy_ok=1
    same_proc_alive "$d1" "$d1_ls" || { decoy_ok=0; fail "误杀：无关诱饵 sleep 60 被结束"; }
    same_proc_alive "$d2" "$d2_ls" || { decoy_ok=0; fail "误杀：无关诱饵子壳被结束"; }
    if [ -n "$d2_child" ]; then
        same_proc_alive "$d2_child" "$d2_child_ls" || { decoy_ok=0; fail "误杀：无关诱饵子壳的子进程被结束"; }
    fi

    # 正常收掉本用例自己的诱饵（只按 PID+lstart，先收子壳再收子进程并 wait）
    for d_pid in "$d2" "$d1"; do
        local want_ls
        want_ls="$(awk -F '\t' -v pid="$d_pid" '$1 == pid { print $2; exit }' "$DECOYS_FILE")"
        if [ -n "$want_ls" ] && [ "$(lstart_of "$d_pid")" = "$want_ls" ]; then kill -KILL "$d_pid" 2>/dev/null || true; fi
    done
    if [ -n "$d2_child" ] && [ "$(lstart_of "$d2_child")" = "$d2_child_ls" ] && [ -n "$d2_child_ls" ]; then
        kill -KILL "$d2_child" 2>/dev/null || true
    fi
    wait "$d1" 2>/dev/null || true
    wait "$d2" 2>/dev/null || true
    : >"$DECOYS_FILE"
    assert_no_tracked_alive
    pass "不误杀其他会话/登记外进程：诱饵 sleep、诱饵子壳及其子进程在监视停止后全部存活，收尾只动本用例登记的 PID"
}

case_max_lifetime() {
    local case_dir="$WORK/max-lifetime"
    local rc=0
    local mon
    local wait_rc
    local wait_ms
    mkdir -p "$case_dir"
    cat >"$case_dir/run.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
WORK="$1"
LIB="$2"
export MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_MAX_SECONDS=2
source "$LIB/resource-monitor.sh"
t0=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
resource_monitor &
RESOURCE_MONITOR_PID=$!
mp="$RESOURCE_MONITOR_PID"
echo "$mp" >"$WORK/mon.pid"
wrc=0
wait "$RESOURCE_MONITOR_PID" 2>/dev/null || wrc=$?
t1=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
{
    echo "wait_ms=$((t1 - t0))"
    echo "wait_rc=$wrc"
} >"$WORK/result.env"
EOF
    run_bounded 15 "$case_dir/out.log" bash "$case_dir/run.sh" "$case_dir" "$SOURCE_SCRIPTS_DIR" || rc=$?
    [ "$rc" -eq 0 ] || fail "max-lifetime 夹具未在超时内结束（rc=${rc}）"
    mon="$(cat "$case_dir/mon.pid")"
    wait_rc="$(kv_get wait_rc "$case_dir/result.env")"
    wait_ms="$(kv_get wait_ms "$case_dir/result.env")"
    [ "$wait_rc" = "2" ] || fail "max-lifetime 退出码期望 2，实际 ${wait_rc:-空}"
    case "$wait_ms" in ''|*[!0-9]*) fail "max-lifetime 缺少有效时长记录" ;; esac
    [ "$wait_ms" -ge 1500 ] && [ "$wait_ms" -le 6000 ] || fail "max-lifetime 2s 上限实测耗时异常：${wait_ms}ms"
    assert_exit_reason "$case_dir/resources.lifecycle.log" "max-lifetime" "$mon" 1 "" || fail "max-lifetime lifecycle 断言失败"
    check_samples_file "$case_dir/resources.jsonl" 1 || fail "max-lifetime 采样文件断言失败"
    if pid_alive "$mon"; then fail "max-lifetime 后监视仍存活"; fi
    assert_no_tracked_alive
    pass "硬上限兜底：注入 max=2s 时监视按 max-lifetime 自行退出（wait 收到退出码 2，实测 ${wait_ms}ms）"
}

case_max_lifetime_boundary() { # 回归 #687：整秒末尾（.94s/.97s）启动及无亚秒时钟降级时，max=2s 均不得早退（< 1.5s）
    local case_dir="$WORK/max-lifetime-boundary"
    local sub_dir
    local spec
    local phase
    local mode
    local rc
    local mon
    local wait_rc
    local wait_ms
    local summary=""
    mkdir -p "$case_dir"
    cat >"$case_dir/run-aligned.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
WORK="$1"
LIB="$2"
PHASE="$3"
MODE="$4"
export MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_MAX_SECONDS=2
source "$LIB/resource-monitor.sh"
if [ "$MODE" = "seconds-fallback" ]; then
    resource_monitor_now_ms() { return 1; }
fi
t0=$(python3 -c 'import sys,time; p=float(sys.argv[1]); n=time.time(); t=int(n)+p; t+=1.0 if t<=n+0.02 else 0.0; time.sleep(t-n); print(int(time.monotonic()*1000))' "$PHASE")
resource_monitor &
RESOURCE_MONITOR_PID=$!
mp="$RESOURCE_MONITOR_PID"
echo "$mp" >"$WORK/mon.pid"
wrc=0
wait "$RESOURCE_MONITOR_PID" 2>/dev/null || wrc=$?
t1=$(python3 -c 'import time; print(int(time.monotonic()*1000))')
{
    echo "wait_ms=$((t1 - t0))"
    echo "wait_rc=$wrc"
} >"$WORK/result.env"
EOF
    for spec in "0.94:monotonic" "0.97:monotonic" "0.95:seconds-fallback"; do
        phase="${spec%%:*}"
        mode="${spec#*:}"
        sub_dir="$case_dir/${mode}-${phase}"
        mkdir -p "$sub_dir"
        rc=0
        run_bounded 15 "$sub_dir/out.log" bash "$case_dir/run-aligned.sh" "$sub_dir" "$SOURCE_SCRIPTS_DIR" "$phase" "$mode" || rc=$?
        [ "$rc" -eq 0 ] || fail "max-lifetime 边界夹具（${mode}@${phase}s）未在超时内结束（rc=${rc}）"
        mon="$(cat "$sub_dir/mon.pid")"
        wait_rc="$(kv_get wait_rc "$sub_dir/result.env")"
        wait_ms="$(kv_get wait_ms "$sub_dir/result.env")"
        [ "$wait_rc" = "2" ] || fail "max-lifetime 边界（${mode}@${phase}s）退出码期望 2，实际 ${wait_rc:-空}"
        case "$wait_ms" in ''|*[!0-9]*) fail "max-lifetime 边界（${mode}@${phase}s）缺少有效时长记录" ;; esac
        [ "$wait_ms" -ge 1500 ] && [ "$wait_ms" -le 6000 ] || fail "max-lifetime 边界（${mode}@${phase}s）2s 上限早退或超时：${wait_ms}ms"
        assert_exit_reason "$sub_dir/resources.lifecycle.log" "max-lifetime" "$mon" 1 "" || fail "max-lifetime 边界（${mode}@${phase}s）lifecycle 断言失败"
        check_samples_file "$sub_dir/resources.jsonl" 1 || fail "max-lifetime 边界（${mode}@${phase}s）采样文件断言失败"
        if pid_alive "$mon"; then fail "max-lifetime 边界（${mode}@${phase}s）后监视仍存活"; fi
        summary="${summary}${summary:+，}${mode}@${phase}s=${wait_ms}ms"
    done
    assert_no_tracked_alive
    pass "硬上限整秒边界与降级回归（#687）：max=2s 均以 rc=2 及时退出且未早退（${summary}）"
}

case_sample_tool_missing() {
    local case_dir="$WORK/sample-tool-missing"
    local tool
    local src
    local rc=0
    local direct
    local variant
    local mon
    local mon_rc
    mkdir -p "$case_dir"
    # 隔离 PATH：只保留指定工具，缺失 sysctl/ps 属真实故障注入（#640）
    make_isolated_bin() { # $1=目录；$2...=保留的工具名（从真实 PATH 建符号链接）
        local dir="$1" t
        shift
        mkdir -p "$dir"
        for t in "$@"; do
            src="$(command -v "$t" 2>/dev/null || true)"
            [ -n "$src" ] || fail "本机缺少 ${t}，无法构造隔离 PATH"
            ln -sf "$src" "$dir/$t"
        done
    }
    make_isolated_bin "$case_dir/bin-no-tools" bash date awk
    make_isolated_bin "$case_dir/bin-no-sysctl" bash date awk ps
    make_isolated_bin "$case_dir/bin-no-ps" bash date awk sysctl
    for variant in no-tools no-sysctl no-ps; do
        direct="$case_dir/$variant"
        mkdir -p "$direct"
        run_bounded 10 "$direct/out.log" bash -c 'WORK="$1"; source "$2/resource-monitor.sh"; export PATH="$3"; sample_resources' \
            _ "$direct" "$SOURCE_SCRIPTS_DIR" "$case_dir/bin-$variant" || rc=$?
        [ "$rc" -ne 0 ] || fail "隔离 PATH 缺采样工具（${variant}）时 sample_resources 仍返回 0（#640 静默写 0）"
        if [ -s "$direct/resources.jsonl" ]; then
            fail "隔离 PATH 缺采样工具（${variant}）时仍写入了 resources.jsonl：$(cat "$direct/resources.jsonl")"
        fi
        rc=0
    done
    pass "隔离 PATH 缺 sysctl/ps（含只缺其一）：sample_resources 非零失败且不写 resources.jsonl"

    # 监视循环：采样工具缺失时监视以 sample-error（exit 3）快速退出并记录 lifecycle
    local mon_dir="$case_dir/monitor"
    mkdir -p "$mon_dir"
    cat >"$mon_dir/monitor-fail.sh" <<'EOF'
#!/bin/bash
set -uo pipefail
WORK="$1"
LIB="$2"
PATH_BIN="$3"
source "$LIB/resource-monitor.sh"
( export PATH="$PATH_BIN"; resource_monitor ) &
pid=$!
echo "$pid" >"$WORK/mon.pid"
i=0
while [ "$i" -lt 50 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
done
if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    exit 9
fi
rc=0
wait "$pid" 2>/dev/null || rc=$?
echo "$rc" >"$WORK/mon.rc"
EOF
    run_bounded 12 "$mon_dir/mf.out" bash "$mon_dir/monitor-fail.sh" "$mon_dir" "$SOURCE_SCRIPTS_DIR" "$case_dir/bin-no-tools" || rc=$?
    [ "$rc" -eq 0 ] || fail "缺采样工具的监视未快速退出（外层 rc=${rc}）"
    mon="$(cat "$mon_dir/mon.pid")"
    mon_rc="$(cat "$mon_dir/mon.rc" 2>/dev/null || true)"
    [ "$mon_rc" = "3" ] || fail "缺采样工具的监视期望 exit 3，实际 ${mon_rc:-空}"
    assert_exit_reason "$mon_dir/resources.lifecycle.log" "sample-error" "$mon" 0 "" || fail "缺采样工具的监视 lifecycle 未记录 sample-error"
    if pid_alive "$mon"; then fail "sample-error 退出后监视子壳 $mon 仍存活"; fi
    assert_no_tracked_alive
    pass "缺采样工具的监视：sample-error（exit 3）快速退出并记录 lifecycle，无残留"
}

case_report_sample_hardening() {
    local case_dir="$WORK/report-sample-hardening"
    local rbase="$case_dir/base"
    local rs=1700000000
    local re_=$((rs + 185))
    local name
    mkdir -p "$rbase"
    make_report_baseline "$rbase"
    python3 - "$rbase" "$rs" "$re_" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
rs, re_ = int(sys.argv[2]), int(sys.argv[3])
full = list(range(rs, re_ + 1))
valid = [{"at": t, "loadAverage1": 3.0, "processCpuPercentSum": 120.0} for t in full]
body = "".join(json.dumps(row) + "\n" for row in valid)


def replace_row(needle_row, replacement_text):
    needle = json.dumps(needle_row) + "\n"
    assert body.count(needle) == 1
    return body.replace(needle, replacement_text + "\n", 1)


sample = valid[10]
(root / "nan-at.jsonl").write_text(
    replace_row(sample, '{"at": NaN, "loadAverage1": 3.0, "processCpuPercentSum": 120.0}'))
(root / "inf-load.jsonl").write_text(
    replace_row(sample, '{"at": %d, "loadAverage1": Infinity, "processCpuPercentSum": 120.0}' % sample["at"]))
(root / "neginf-cpu.jsonl").write_text(
    replace_row(sample, '{"at": %d, "loadAverage1": 3.0, "processCpuPercentSum": -Infinity}' % sample["at"]))
neg = [{"at": t, "loadAverage1": -5.0, "processCpuPercentSum": -10.0} for t in full]
(root / "neg-metrics.jsonl").write_text("".join(json.dumps(row) + "\n" for row in neg))
PY
    for name in nan-at inf-load neginf-cpu neg-metrics; do
        run_report_expect "$name" "$rbase/$name.jsonl" "$rs" "$re_" 1 diagnostic-incomplete "$rbase"
    done
    python3 - "$rbase/neg-metrics.summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["loadAverage1Max"] == -5, summary
assert summary["processCpuPercentSumMax"] == -10, summary
PY
    # summary.json 严格 RFC 8259：不允许裸 NaN/Infinity token（#640）
    python3 - "$rbase" <<'PY'
import json
import math
import sys
from pathlib import Path
root = Path(sys.argv[1])


def reject(value):
    raise ValueError("non-finite token %r" % value)


for name in ("nan-at", "inf-load", "neginf-cpu", "neg-metrics"):
    text = (root / (name + ".summary.json")).read_text()
    summary = json.loads(text, parse_constant=reject)
    assert summary["classification"] == "diagnostic-incomplete", (name, summary["classification"])

    def walk(value):
        if isinstance(value, float):
            assert math.isfinite(value), (name, value)
        elif isinstance(value, list):
            for item in value:
                walk(item)
        elif isinstance(value, dict):
            for item in value.values():
                walk(item)

    walk(summary)
PY
    pass "报告拒绝 NaN/Infinity/-Infinity 与负数样本（diagnostic-incomplete，rc=1），summary.json 严格 RFC 8259"
}

run_mutation() { # $1=变异名 $2=目标用例；要求子进程非零退出且输出至少一条 ✗ 断言失败
    local name="$1"
    local target="$2"
    local mdir="$WORK/mut-$name"
    local out="$WORK/mut-$name.out"
    local rc=0
    mkdir -p "$mdir"
    cp "$SOURCE_SCRIPTS_DIR/resource-monitor.sh" "$SOURCE_SCRIPTS_DIR/background-performance-report.py" "$mdir/"
    python3 - "$mdir" "$name" <<'PY'
import sys
from pathlib import Path
mdir = Path(sys.argv[1])
name = sys.argv[2]
lib = mdir / "resource-monitor.sh"
rep = mdir / "background-performance-report.py"

def sub(path, old, new):
    text = path.read_text()
    assert text.count(old) == 1, (path.name, old, text.count(old))
    path.write_text(text.replace(old, new, 1))

if name == "no-stop-file":
    sub(lib,
        'date +%s >"$stop_file" 2>/dev/null || : >"$stop_file" 2>/dev/null || true',
        ': # mutant: no stop file')
elif name == "no-kill-fallback":
    sub(lib, 'kill -KILL "$pid" 2>/dev/null || true', ': # mutant: no kill fallback')
elif name == "no-parent-dead":
    sub(lib, 'if ! resource_monitor_pid_alive "$parent_pid"; then', 'if false; then # mutant: no parent-dead')
elif name == "no-report-resource-gate":
    sub(rep, 'diagnostic_errors.extend(resource_errors)', 'diagnostic_errors.extend([]) # mutant')
elif name == "no-max-gap-check":
    sub(rep, 'if max_gap > 3.0:', 'if False: # mutant')
elif name == "silent-sysctl-zero":
    sub(lib,
        '''load1="$(sysctl -n vm.loadavg 2>/dev/null | awk 'NF >= 2 && $2 ~ /^[0-9]+([.][0-9]+)?$/ {print $2; found=1} END {exit found ? 0 : 1}' 2>/dev/null)" || return 2''',
        '''load1="$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' 2>/dev/null || true)"
    case "${load1:-}" in ''|*[!0-9.]*) load1="0" ;; esac''')
elif name == "silent-ps-zero":
    sub(lib,
        '''ps_out="$(ps -A -o %cpu= 2>/dev/null)" || return 2
    [ -n "$ps_out" ] || return 2''',
        '''ps_out="$(ps -A -o %cpu= 2>/dev/null || true)"
    [ -n "$ps_out" ] || true''')
elif name == "no-negative-metric-reject":
    sub(rep, 'if metric < 0:', 'if False: # mutant')
elif name == "integer-seconds-max-lifetime":
    sub(lib,
        'if resource_monitor_lifetime_exceeded "$max_seconds" "$elapsed_seconds" "$wall_clock_jumped" "$samples" "$start_ms"; then',
        'if [ $((SECONDS - start_seconds)) -ge "$max_seconds" ]; then # mutant: integer SECONDS')
else:
    raise SystemExit(f"unknown mutation {name}")
PY
    run_bounded 40 "$out" env RESOURCE_MONITOR_TEST_SOURCE_DIR="$mdir" MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_STOP_GRACE_SECONDS=1 \
        bash "$SELF" "$target" || rc=$?
    if [ "$rc" -eq 0 ]; then
        fail "变异 ${name}（目标 ${target}）存活：未变异测试仍全绿（rc=0）"
    fi
    if ! grep -q '✗' "$out"; then
        fail "变异 $name 退出码非零（${rc}），但输出没有断言变红（✗）记录：$(tail -n 5 "$out")"
    fi
    pass "变异测试 $name 被 $target 捕获：非零退出（rc=${rc}）且至少一条断言变红（✗）"
}

case_mutations() {
    local tmp_base
    local before="$WORK/mut-dirs-before.txt"
    local after="$WORK/mut-dirs-after.txt"
    tmp_base="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
    find "$tmp_base" -maxdepth 1 -type d -name 'matchsticks-resource-monitor-tests.*' 2>/dev/null | LC_ALL=C sort >"$before"
    run_mutation no-stop-file normal-stop
    run_mutation no-kill-fallback kill-fallback
    run_mutation no-parent-dead parent-dead
    run_mutation no-report-resource-gate early-exit-report
    run_mutation no-max-gap-check early-exit-report
    run_mutation silent-sysctl-zero sample-tool-missing
    run_mutation silent-ps-zero sample-tool-missing
    run_mutation no-negative-metric-reject report-sample-hardening
    run_mutation integer-seconds-max-lifetime max-lifetime-boundary
    find "$tmp_base" -maxdepth 1 -type d -name 'matchsticks-resource-monitor-tests.*' 2>/dev/null | LC_ALL=C sort >"$after"
    cmp -s "$before" "$after" || fail "变异复跑后残留了临时目录（$(comm -13 "$before" "$after")）"
}

ALL_CASES=(
    normal-stop
    early-exit-report
    term-ignored
    kill-fallback
    parent-dead
    int-signal
    term-signal
    startup-failure
    no-collateral-kill
    max-lifetime
    max-lifetime-boundary
    sample-tool-missing
    report-sample-hardening
    mutations
)

write_simple_stop_fixture

run_named_case() {
    case "$1" in
        normal-stop) case_normal_stop ;;
        early-exit-report) case_early_exit_report ;;
        term-ignored) case_term_ignored ;;
        kill-fallback) case_kill_fallback ;;
        parent-dead) case_parent_dead ;;
        int-signal) case_int_signal ;;
        term-signal) case_term_signal ;;
        startup-failure) case_startup_failure ;;
        no-collateral-kill) case_no_collateral_kill ;;
        max-lifetime) case_max_lifetime ;;
        max-lifetime-boundary) case_max_lifetime_boundary ;;
        sample-tool-missing) case_sample_tool_missing ;;
        report-sample-hardening) case_report_sample_hardening ;;
        mutations) case_mutations ;;
        *) fail "未知用例名：$1" ;;
    esac
}

if [ "$#" -gt 0 ]; then
    for c in "$@"; do run_named_case "$c"; done
else
    for c in "${ALL_CASES[@]}"; do run_named_case "$c"; done
fi

sleep 0.3
assert_no_tracked_alive
echo "resource-monitor 回归：${PASS} 项断言全部通过"
matchsticks_exit_guard_finish
