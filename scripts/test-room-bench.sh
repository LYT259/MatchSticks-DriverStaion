#!/bin/bash
# scripts/room-bench.sh 的离线回归：进程归属与收尾、ports.json 解析与端口复核、待验版本一致性。
# 只用本文件建的临时目录、临时 git 仓库、自己的锁目录和夹具进程；不跑真实联测，不占正式端口，
# 不碰别的会话的进程。可由 validate-all.sh 自动发现。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN="${MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN:-builtin}"

source scripts/room-bench.sh
source scripts/exit-guard.sh

mkdir -p "$ROOT/.build"
WORK="$(mktemp -d "$ROOT/.build/room-bench-tests.XXXXXX")"
# 入口脚本的运行目录（放行用的管道、编排器的退出码）建在 TMPDIR 下。给本测试一个私有的 TMPDIR：
# 别的会话同时在跑 room-bench 时，也数得清本测试自己留下了几个
mkdir -p "$WORK/tmp"
export TMPDIR="$WORK/tmp"
REAL_PATH="$PATH"
REAL_LSOF="$(command -v lsof || true)"
SPECTATOR=""
FAIL=0

# 只数失败：有的断言跑在管道末尾的子壳里，那边加的计数带不回来，所以它们改用退出码回报
ok() { echo "  ✓ $1"; }
bad() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }
check() { # $1=描述 $2=在本测试壳里求值的条件表达式 $3=可选，失败时跑它、把输出附在失败信息后面
    local what="$1"
    if eval "$2"; then ok "$what"; else bad "${what}$(if [ "$#" -gt 2 ]; then eval "$3"; fi)"; fi
}
lines() { if [ -n "$1" ]; then printf '%s\n' "$1" | wc -l | tr -d ' '; else echo 0; fi; }
running() { # 进程还在，且不是已经退出、只等回收的僵尸
    local state
    state="$(ps -p "$1" -o stat= 2>/dev/null || true)"
    [ -n "$state" ] && [ "${state#Z}" = "$state" ]
}
not_running() { ! running "$1"; }
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; } # $1=文本 $2=子串
file_has() { has "$(cat "$1" 2>/dev/null)" "$2"; }

wait_until() { # $1=秒数；其余参数为条件命令
    local timeout="$1" elapsed=0
    shift
    while ! "$@"; do
        [ "$elapsed" -lt "$((timeout * 10))" ] || return 1
        sleep 0.1
        elapsed=$((elapsed + 1))
    done
}
wait_bounded() { # $1=秒数 $2=本测试起的进程号：等到它退出就返回它的退出码；超时返回 124
    # 不用裸 wait：被测脚本若收不到信号会一直活着，整趟验证就挂在这一行（#624）
    local timeout="$1" pid="$2" elapsed=0
    while running "$pid"; do
        [ "$elapsed" -lt "$((timeout * 10))" ] || return 124
        sleep 0.1
        elapsed=$((elapsed + 1))
    done
    wait "$pid" 2>/dev/null
}

# 夹具：睡到超时的进程、桩编排器、旁观者
mkdir -p "$WORK/fixtures" "$WORK/bin" "$WORK/mockbin" "$WORK/nopython" "$WORK/nolsof" "$WORK/noscan"
cat > "$WORK/fixtures/sleeper.sh" <<'EOF'
#!/bin/bash
# 睡到超时；这个 bash 和它的 sleep 子进程是两个进程。
# 第一个参数是 ignore 时两个都不理 TERM；是 stop 时先把自己停住。
# 普通变体被 TERM 时把 sleep 子进程一起带走，不留孤儿
if [ "${1:-}" = ignore ]; then
    trap '' TERM
else
    trap 'kill -TERM "$child" 2>/dev/null; exit 143' TERM
fi
[ "${1:-}" != stop ] || kill -STOP $$
sleep 300 &
child=$!
wait "$child"
EOF
# 照真编排器（Foundation 的 Process.run）起子进程的做法：子进程自成进程组、留在同一个会话里，再 exec。
# 用 bash 直接起的话子进程会继承父进程的进程组，「按进程组找不到实例」这个错就测不出来。
# 解释器启动完才会 setpgid、exec：负载高时要一两秒，断言之前要先等夹具真的 exec 了（见 sleepers_settled）
cat > "$WORK/fixtures/spawn.py" <<'EOF'
import os
import sys

os.setpgid(0, 0)
os.execvp(sys.argv[1], sys.argv[1:])
EOF
cat > "$WORK/fixtures/orchestrator.sh" <<'EOF'
#!/bin/bash
# 桩编排器：--out 后面是证据目录，别的参数不看。怎么收场由 ROOM_BENCH_STUB_MODE 定
mode="${ROOM_BENCH_STUB_MODE:-ok}"
out=""
while [ $# -gt 0 ]; do
    [ "$1" != "--out" ] || out="$2"
    shift
done
[ -z "${ROOM_BENCH_STUB_PORTS:-}" ] || cp "$ROOM_BENCH_STUB_PORTS" "$out/ports.json"
F="$ROOM_BENCH_FIXTURES"
case "$mode" in
    crash)    python3 "$F/spawn.py" bash "$F/sleeper.sh" & python3 "$F/spawn.py" bash "$F/sleeper.sh" & exit 7 ;;
    stubborn) python3 "$F/spawn.py" bash "$F/sleeper.sh" ignore & exit 7 ;;
    stopped)  python3 "$F/spawn.py" bash "$F/sleeper.sh" stop & exit 7 ;;
    # 留两个孤儿，等 ROOM_BENCH_STUB_GATE 指的文件出现再退
    linger)   python3 "$F/spawn.py" bash "$F/sleeper.sh" & python3 "$F/spawn.py" bash "$F/sleeper.sh" & while [ ! -e "$ROOM_BENCH_STUB_GATE" ]; do sleep 0.05; done; exit 7 ;;
    # 一直转到被 TERM：不用 wait 等子进程，子进程先死了自己也不会退
    hang)     python3 "$F/spawn.py" bash "$F/sleeper.sh" & python3 "$F/spawn.py" bash "$F/sleeper.sh" & while :; do sleep 0.2; done ;;
esac
exit "${ROOM_BENCH_STUB_RC:-0}"
EOF
cat > "$WORK/fixtures/spectator.sh" <<'EOF'
#!/bin/bash
# 旁观者：命令行里带着证据目录的路径，像一个在看日志的 tail -f。它不属于任何一轮联测。
# 直接换成 sleep，一个人一个进程，结束时不会留下子进程
exec sleep 300
EOF
# 被测脚本的入口垫片：把继承来的「INT 被忽略」设回默认再 exec（整条链路当后台作业起时也一样，
# #624）；垫片本体入库，test-validation-scripts.sh 有它的回归
cp scripts/fixtures/int-default-launcher.sh "$WORK/fixtures/launcher.sh"
chmod +x "$WORK/fixtures/"*
export ROOM_BENCH_FIXTURES="$WORK/fixtures"
# 「列不出会话成员」的用例：认得出占位进程（ps、sed 在），但没有 python3
for tool in ps sed tr dirname basename; do ln -s "$(command -v "$tool")" "$WORK/noscan/"; done

sleepers() { pgrep -f -- "$WORK/fixtures/sleeper.sh" 2>/dev/null || true; }
orchestrators() { pgrep -f -- "$WORK/fixtures/orchestrator.sh" 2>/dev/null || true; }
sleepers_count_is() { [ "$(sleepers | wc -l | tr -d ' ')" = "$1" ]; }
no_sleepers() { [ -z "$(sleepers)" ]; }
nothing_left() { [ -z "$(sleepers)" ] && [ -z "$(orchestrators)" ]; }
eventually_nothing_left() { wait_until 10 nothing_left; }
no_spectators() { ! pgrep -f -- "$WORK/fixtures/spectator.sh" >/dev/null 2>&1; }
own_group() { [ "$(ps -o pgid= -p "$1" 2>/dev/null | tr -d ' ')" = "$1" ]; } # 进程 $1 自己就是组长
in_session() { [ "$(room_bench_session_id "$1")" = "$2" ]; }              # 进程 $1 在会话 $2 里
sleepers_settled() { # 匹配到的夹具都已经 exec 成 sleeper（各在自己的进程组里），至少有一个
    local pid
    for pid in $(sleepers); do own_group "$pid" || return 1; done
    [ "$(sleepers | wc -l | tr -d ' ')" -gt 0 ]
}
fixtures_left() { # 本测试起的、仍在跑的进程（旁观者除外）
    local pid command
    for pid in $(pgrep -f -- "$WORK/" 2>/dev/null); do
        [ "$pid" != "$$" ] || continue
        command="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$command" in
            *"$WORK/"*spectator.sh*) ;;
            *"$WORK/"*) return 0 ;;
        esac
    done
    return 1
}

cleanup() {
    local pid command
    trap - INT TERM
    # 旁观者是本测试的后台作业：先结束并 wait 掉，bash 就不会替它打印 Terminated
    if [ -n "${SPECTATOR:-}" ]; then
        kill -TERM "$SPECTATOR" 2>/dev/null || true
        wait "$SPECTATOR" 2>/dev/null || true
    fi
    for pid in $(pgrep -f -- "$WORK/" 2>/dev/null); do
        [ "$pid" != "$$" ] || continue
        command="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$command" in
            *"$WORK/"*) kill -CONT "$pid" 2>/dev/null || true; kill -TERM "$pid" 2>/dev/null || true ;;
        esac
    done
    wait_until 3 no_spectators || true
    for pid in $(pgrep -f -- "$WORK/" 2>/dev/null); do
        command="$(ps -p "$pid" -ww -o command= 2>/dev/null || true)"
        case "$command" in *"$WORK/"*) kill -KILL "$pid" 2>/dev/null || true ;; esac
    done
    # 调试时设 TEST_ROOM_BENCH_KEEP=1 留下临时目录（各用例的日志都在里面）
    [ "${TEST_ROOM_BENCH_KEEP:-0}" = 1 ] || rm -rf -- "$WORK"
}
matchsticks_exit_guard_install cleanup
trap 'exit 130' INT TERM

command -v python3 >/dev/null 2>&1 || { echo "test-room-bench.sh: 需要 python3" >&2; exit 1; }
[ -n "$REAL_LSOF" ] || { echo "test-room-bench.sh: 需要 lsof 在 PATH 上" >&2; exit 1; }

port_free() { # $1=端口：TCP 与 UDP 都没有人占
    [ -z "$("$REAL_LSOF" -nP -w "-iTCP:$1" "-iUDP:$1" 2>/dev/null)" ]
}

find_port_base() { # 找 14 个连着的空闲端口，向 stdout 给出起点
    local start candidate port
    start=$((23000 + RANDOM % 1500 * 20))
    for candidate in $(seq "$start" 2 "$((start + 400))"); do
        for port in $(seq "$candidate" "$((candidate + 13))"); do
            port_free "$port" || continue 2
        done
        echo "$candidate"
        return 0
    done
    return 1
}

# 编排器落的端口表：紧凑（驱动现在的写法）或格式化（"键" : 值）
write_plan() { # $1=输出文件 $2=起始端口 $3=compact|pretty|spaced
    python3 - "$1" "$2" "$3" <<'PY'
import json
import sys

path, base, style = sys.argv[1], int(sys.argv[2]), sys.argv[3]
plan = {"room": base, "relay": base + 1, "note": "房间端口 TCP 与 UDP 同号；DS 只往 127.0.0.1 发",
        "instances": {name: {"control": base + 2 + index * 3, "response": base + 3 + index * 3, "tcp": base + 4 + index * 3}
                      for index, name in enumerate(["H", "A", "B", "C"])}}
if style == "compact":
    text = json.dumps(plan, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
elif style == "pretty":
    text = json.dumps(plan, ensure_ascii=False, indent=4, sort_keys=True)
else:
    text = json.dumps(plan, ensure_ascii=False, indent=2, separators=(",", " : "), sort_keys=True)
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text + "\n")
PY
}
tweak_plan() { # $1=端口表文件 $2=python 语句（p 是端口表）；把改过的端口表写到 stdout
    python3 -c 'import json, sys; p = json.load(open(sys.argv[1], encoding="utf-8")); exec(sys.argv[2]); print(json.dumps(p))' "$1" "$2"
}

echo "== 结构：隔离端口、测试锁、退出机制都还在 =="
for needle in 'source scripts/port-lock.sh' 'matchsticks_test_port_lock_acquire' 'matchsticks_test_port_lock_release' \
              'matchsticks_exit_guard_install cleanup' "trap 'exit 130' INT TERM"; do
    check "room-bench.sh 仍有：${needle}" 'grep -Fq -- "$needle" scripts/room-bench.sh'
done
check "不再按命令行里的路径找进程" '! grep -Eq "pgrep +(-[a-z]+ +)*-f" scripts/room-bench.sh'
check "不再用正则从 ports.json 里抠端口" '! grep -Eq "grep .*ports\.json" scripts/room-bench.sh'
check "按会话认进程；不再按进程组发信号" 'grep -Fq "os.getsid" scripts/room-bench.sh && ! grep -Eq "kill +-[A-Z]+ +-- +-" scripts/room-bench.sh'
check "默认锁目录没变" 'grep -Fq -- '"'"'/tmp/matchsticks-driver-staion-room-bench.lock'"'"' scripts/room-bench.sh'
check "默认起始端口没变" 'grep -Fq -- "ROOM_BENCH_PORT_BASE=\"21400\"" scripts/room-bench.sh'

echo "== 进程归属：只收本轮会话里的，旁观者不碰 =="
OUT="$WORK/out-session"
mkdir -p "$OUT"
bash "$WORK/fixtures/spectator.sh" "$OUT/room.log" &
SPECTATOR=$!
wait_until 5 running "$SPECTATOR" || bad "旁观者没有起来"

# 编排器崩溃、留下两个孤儿
ROOM_BENCH_STUB_MODE=crash room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT" --port-base 21400
LEADER="$ROOM_BENCH_LEADER"
room_bench_run_wait
check "拿到编排器的退出码 7" '[ "$ROOM_BENCH_RC" = 7 ]'
wait_until 10 sleepers_settled || bad "桩编排器没有留下两个孤儿"
check "留下了两个孤儿夹具" 'sleepers_count_is 2'
check "夹具照 Foundation 的做法：两个孤儿各在自己的进程组里，不在占位进程的进程组里" \
    '( for pid in $(sleepers); do own_group "$pid" || exit 1; done; [ "$(ps -o pgid= -p "$LEADER" | tr -d " ")" = "$LEADER" ] )'
check "两个孤儿都还在本轮的会话里" '( for pid in $(sleepers); do in_session "$pid" "$LEADER" || exit 1; done )'
check "这种子进程按进程组一个都找不到（只看得到占位进程自己）" '[ "$(pgrep -g "$LEADER" | grep -v -x "$LEADER" | wc -l | tr -d " ")" = 0 ]'
check "占位进程是本轮会话的首进程，守在管道上等放行，底下没有辅助进程" \
    'in_session "$LEADER" "$LEADER" && running "$LEADER" && [ -z "$(pgrep -P "$LEADER")" ]'
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "有遗留：返回 1" '[ "$rc" = 1 ]'
check "遗留明细四行：两个孤儿夹具，各自是一个 bash 加它的 sleep 子进程" '[ "$(lines "$ROOM_BENCH_LEFTOVER")" = 4 ]'
check "收尾说明写了「编排器退出后本轮还有进程在运行」" 'file_has "$WORK/stop.log" "编排器退出后本轮还有进程在运行"'
check "两个孤儿都已退出" 'no_sleepers'
check "占位进程已回收" 'not_running "$LEADER"'
check "旁观者还在" 'running "$SPECTATOR"'

# 不理 TERM 的，等到头改 KILL
saved="$ROOM_BENCH_TERM_SECONDS"
ROOM_BENCH_TERM_SECONDS=1
ROOM_BENCH_STUB_MODE=stubborn room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
room_bench_run_wait
wait_until 10 sleepers_settled || bad "桩编排器没有留下不理 TERM 的孤儿"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "不理 TERM 的孤儿被 KILL 收掉：返回 1" '[ "$rc" = 1 ]'
check "收尾说明里写了改发 KILL" 'file_has "$WORK/stop.log" "改发 KILL"'
check "不理 TERM 的孤儿已退出" 'no_sleepers'
check "旁观者还在" 'running "$SPECTATOR"'

# 先把自己停住的子进程
ROOM_BENCH_STUB_MODE=stopped room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
room_bench_run_wait
wait_until 10 sleepers_settled || bad "桩编排器没有留下被停住的孤儿"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
ROOM_BENCH_TERM_SECONDS="$saved"
check "被停住的孤儿也被收掉：返回 1" '[ "$rc" = 1 ] && no_sleepers'

# 正常结束：没有遗留
write_plan "$WORK/plan.json" 21400 compact
ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan.json" \
    room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
room_bench_run_wait
LEADER="$ROOM_BENCH_LEADER"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "编排器正常退出：退出码 0、没有遗留、返回 0" '[ "$ROOM_BENCH_RC" = 0 ] && [ -z "$ROOM_BENCH_LEFTOVER" ] && [ "$rc" = 0 ]'
check "占位进程已回收" 'not_running "$LEADER"'

# 起不来：退出码照实带回，没有东西要收
room_bench_run_start "$WORK/no-such-orchestrator" 2>/dev/null
if room_bench_run_wait; then rc=0; else rc=1; fi
rc2=0
room_bench_run_stop 2>/dev/null || rc2=$?
check "编排器起不来：退出码 127，收尾返回 0" '[ "$rc" = 0 ] && [ "$ROOM_BENCH_RC" = 127 ] && [ "$rc2" = 0 ]'

# 专用会话没核对上：不起联测，已经起来的也要收掉。核对轮数调成 0，一上来就判没建好
# （桩的模式要导出：桩编排器是另一个进程，只在当前壳里赋值它看不到，会按默认的 ok 模式立刻退出）
ROOM_BENCH_START_CHECKS=0
export ROOM_BENCH_STUB_MODE=hang
rc=0
room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT" 2> "$WORK/stop.log" || rc=$?
ROOM_BENCH_START_CHECKS=200
check "会话没核对上：返回 1，说明不起联测" '[ "$rc" = 1 ] && file_has "$WORK/stop.log" "没能给编排器建起专用会话"'
check "没核对上时不留东西：占位进程、编排器、子进程都没有了" 'nothing_left && [ -z "$ROOM_BENCH_LEADER" ] && [ -z "$ROOM_BENCH_RUN_DIR" ]'
check "没核对上时本轮的状态清干净了，下一轮从零开始" '[ -z "$ROOM_BENCH_RC" ] && [ -z "$ROOM_BENCH_LEFTOVER" ]'

# 开着作业控制时后台作业自成进程组，组长调不了 setsid：要明确失败、什么都不起。
# 正式入口脚本在 room_bench_main 里关掉作业控制；这里只在函数层演示被拒时的样子
rc=0
( set -m; room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT" 2> "$WORK/stop.log" ) && rc=0 || rc=$?
check "建不起会话（开着作业控制，setsid 被拒）：返回 1、说明原因、什么都没起" \
    '[ "$rc" = 1 ] && file_has "$WORK/stop.log" "没能给编排器建起专用会话" && nothing_left'
check "正式入口脚本的主流程会关掉作业控制" 'grep -Fq "set +m" scripts/room-bench.sh'

# 同一种失败，但编排器已经起来了才核对不上（这里让启动时间读不出来）：停住、核对、收掉，不留孤儿。
# 读启动时间的替身先等桩的子进程真的起来，再开始「读不出」：这样编排器肯定已经在会话里了
eval "$(declare -f room_bench_start_time | sed 's/^room_bench_start_time/real_start_time/')"
room_bench_start_time() {
    if [ -n "${ROOM_BENCH_TEST_BLIND:-}" ]; then
        [ -n "${ROOM_BENCH_TEST_WAITED:-}" ] || { ROOM_BENCH_TEST_WAITED=1; wait_until 10 sleepers_settled || true; }
        printf ''
        return 0
    fi
    real_start_time "$@"
}
ROOM_BENCH_TEST_BLIND=1
rc=0
room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT" 2> "$WORK/stop.log" || rc=$?
unset ROOM_BENCH_TEST_BLIND ROOM_BENCH_TEST_WAITED
check "编排器已经起来了才核对不上：返回 1，会话里的进程也收掉了" \
    '[ "$rc" = 1 ] && file_has "$WORK/stop.log" "收掉本轮会话里已经起来的进程" && nothing_left' \
    'printf "（rc=%s；stop.log：%s；残留：%s）" "$rc" "$(LC_ALL=C tr "\\n" "|" < "$WORK/stop.log" | LC_ALL=C cut -c1-900)" "$(sleepers)"'
check "这种情况下的遗留明细不带到下一轮" '[ -z "$ROOM_BENCH_LEFTOVER" ]'
room_bench_start_time() { ps -p "$1" -o lstart= 2>/dev/null | sed 's/^ *//' || true; }
export ROOM_BENCH_STUB_MODE=ok

# 会话号就是首进程的进程号，首进程早已退出的旧会话可能凑巧同号：成员只认不早于本轮会话建立的进程
mysid="$(room_bench_session_id "$$")"
sleep 301 &
FLOOR_PROBE=$!
sleep 0.2
check "同一个会话里、不早于会话建立的进程照常列得出来" 'has "$(room_bench_session_members "$mysid" 0 0 "")" "$FLOOR_PROBE"'
check "给了会话建立时刻、进程不比它早：列得出来" 'has "$(room_bench_session_members "$mysid" 0 0 "$(( $(date +%s) - 60 ))")" "$FLOOR_PROBE"'
check "比会话建立时刻早的进程不列，哪怕会话号对得上" '[ -z "$(room_bench_session_members "$mysid" 0 0 "$(( $(date +%s) + 3600 ))")" ]'
kill "$FLOOR_PROBE" 2>/dev/null || true
wait "$FLOOR_PROBE" 2>/dev/null || true

# 联测没跑完就被打断：编排器和它的子进程都在，整个会话收
ROOM_BENCH_STUB_MODE=hang room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
wait_until 10 sleepers_settled || bad "桩编排器没有起够两个子进程"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "没跑完的一轮被整个会话结束：返回 1" '[ "$rc" = 1 ]'
check "收尾说明写的是「没有跑完」" 'file_has "$WORK/stop.log" "没有跑完"'
check "编排器与子进程都没了" 'nothing_left'

# 发信号前核对会话号：不在本轮会话里的进程，点名了也不碰
ROOM_BENCH_STUB_MODE=hang room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
wait_until 10 sleepers_settled || bad "桩编排器没有起够两个子进程"
room_bench_signal "$ROOM_BENCH_LEADER" TERM "$SPECTATOR" $(sleepers)
sleep 0.3
check "点名了不在本轮会话里的进程（旁观者）：它还在" 'running "$SPECTATOR"'
check "会话里的被结束：两个子进程都没了" 'no_sleepers'
rc=0
room_bench_run_stop 2>/dev/null || rc=$?
check "剩下编排器自己，照样收掉" '[ "$rc" = 1 ] && nothing_left'

# 列不出会话成员（没有 python3）时不当成「没有遗留」，也不发信号
ROOM_BENCH_STUB_MODE=hang room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
wait_until 10 sleepers_settled || bad "桩编排器没有起够两个子进程"
rc=0
( hash -r; PATH="$WORK/noscan" room_bench_run_stop 2> "$WORK/stop.log" ) || rc=$?
check "列不出会话成员：返回 2，说明没有发信号" '[ "$rc" = 2 ] && file_has "$WORK/stop.log" "列不出本轮会话" && ! has "$(cat "$WORK/stop.log")" "结束它们"'
check "这种情况下编排器和子进程都没被碰" 'sleepers_count_is 2 && [ -n "$(orchestrators)" ]'
rc=0
room_bench_run_stop 2>/dev/null || rc=$?
check "恢复之后照常收干净" '[ "$rc" = 1 ] && nothing_left'

# PID 重用：占位进程的启动时间对不上，就不认这个会话，也不发信号
ROOM_BENCH_STUB_MODE=hang room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
LEADER="$ROOM_BENCH_LEADER"
REAL_START="$ROOM_BENCH_LEADER_START"
wait_until 10 sleepers_settled || bad "桩编排器没有起够两个子进程"
ROOM_BENCH_LEADER_START="Thu Jan  1 00:00:00 1970"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "启动时间对不上：返回 2" '[ "$rc" = 2 ]'
check "启动时间对不上时说明归属确认不了" 'file_has "$WORK/stop.log" "归属确认不了"'
check "这种情况下编排器、子进程、占位进程都没被碰" 'sleepers_count_is 2 && running "$LEADER"'
ROOM_BENCH_LEADER="$LEADER"
ROOM_BENCH_LEADER_START="$REAL_START"
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "启动时间对上了才按会话结束：返回 1，全部收掉" '[ "$rc" = 1 ] && nothing_left'

# 占位进程自己没了：退出码和会话归属都确认不了，不对剩下的进程发信号
ROOM_BENCH_STUB_MODE=hang room_bench_run_start bash "$WORK/fixtures/orchestrator.sh" --out "$OUT"
wait_until 10 sleepers_settled || bad "桩编排器没有起够两个子进程"
kill -KILL "$ROOM_BENCH_LEADER"
wait "$ROOM_BENCH_LEADER" 2>/dev/null || true
if room_bench_run_wait; then bad "占位进程没了还在等"; else ok "占位进程没了：room_bench_run_wait 返回 1"; fi
rc=0
room_bench_run_stop 2> "$WORK/stop.log" || rc=$?
check "占位进程没了：返回 2，并且说明不发信号" '[ "$rc" = 2 ] && file_has "$WORK/stop.log" "不对它发信号"'
check "占位进程没了时列出的进程还在，等人来确认" 'sleepers_count_is 2 && [ -n "$(orchestrators)" ]'
for pid in $(orchestrators) $(sleepers); do kill -TERM "$pid" 2>/dev/null || true; done
wait_until 5 nothing_left || bad "测试没清掉自己的桩进程"
exec 9>&-
check "旁观者始终没被碰" 'running "$SPECTATOR"'

echo "== ports.json：两种格式都认，坏输入明确失败 =="
PLAN="$WORK/plan-test.json"
for style in compact pretty spaced; do
    write_plan "$PLAN" 21400 "$style"
    check "${style} 格式的端口表解析出 14 个端口" \
        'plan="$(room_bench_ports_read "$PLAN" 21400)" && [ "$(lines "$plan")" = 14 ] && has "$plan" "$(printf "relay\t21401")"'
done

expect_reject() { # $1=描述 $2=--port-base $3=报错里应出现的话；端口表内容来自 stdin
    local what="$1" base="$2" needle="$3" message rc=0
    cat > "$PLAN"
    message="$(room_bench_ports_read "$PLAN" "$base" 2>&1 >/dev/null)" || rc=$?
    if [ "$rc" = 1 ] && has "$message" "$needle"; then ok "$what"; else echo "  ✗ ${what}（退出码 ${rc}：${message}）" >&2; return 1; fi
}
expect_reject "空文件" 21400 "不是合法 JSON" < /dev/null || FAIL=$((FAIL + 1))
printf '%s' '{"instances":{"A":{"control":21402,"response":21403,"tcp":21404' | expect_reject "被截断的 JSON" 21400 "不是合法 JSON" || FAIL=$((FAIL + 1))
printf '%s\n' '{"room":21400,"relay":21401,"instances":{}} 垃圾' | expect_reject "后面跟着垃圾" 21400 "不是合法 JSON" || FAIL=$((FAIL + 1))
printf '%s\n' '[21400,21401]' | expect_reject "顶层是数组" 21400 "顶层不是一个对象" || FAIL=$((FAIL + 1))
printf '%s\n' '{"room":21400,"room":21401,"relay":21401,"instances":{}}' | expect_reject "同一个键出现两次" 21400 "出现了两次" || FAIL=$((FAIL + 1))
printf '%s\n' '{"relay":21401,"instances":{}}' | expect_reject "缺 room" 21400 "缺字段：room" || FAIL=$((FAIL + 1))
printf '%s\n' '{"room":21400,"relay":21401}' | expect_reject "缺 instances" 21400 "缺字段：instances" || FAIL=$((FAIL + 1))
printf '%s\n' '{"room":21400,"relay":21401,"instances":[]}' | expect_reject "instances 不是对象" 21400 "不是一个对象" || FAIL=$((FAIL + 1))
printf '%s\n' '{"room":21400,"relay":21401,"instances":{"A":{}}}' | expect_reject "实例数不够" 21400 "实例数是 1 个" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["instances"]["D"] = {"control": 21500, "response": 21501, "tcp": 21502}' | expect_reject "多出一个实例" 21400 "实例数是 5 个" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'del p["instances"]["A"]["tcp"]' | expect_reject "某个实例缺 tcp" 21400 "实例 A 缺端口：tcp" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["instances"]["A"]["response"] = p["instances"]["A"]["control"]' | expect_reject "两个角色同一个端口" 21400 "端口重复" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["room"] = 0' | expect_reject "端口是 0" 21400 "不在 21400–65535" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["relay"] = 65536' | expect_reject "端口越过 65535" 21400 "不在 21400–65535" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["room"] = -1' | expect_reject "端口是负数" 21400 "不在 21400–65535" || FAIL=$((FAIL + 1))
expect_reject "端口低于 --port-base" 21500 "不在 21500–65535" < "$WORK/plan.json" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["room"] = "21400"' | expect_reject "端口是字符串" 21400 "不是整数" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["relay"] = 21401.0' | expect_reject "端口是浮点数" 21400 "不是整数" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["instances"]["H"]["tcp"] = True' | expect_reject "端口是 true" 21400 "不是整数" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["instances"]["H"]["tcp"] = None' | expect_reject "端口是 null" 21400 "不是整数" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["instances"]["H"]["discovery"] = 21499' | expect_reject "实例里多出一个端口角色" 21400 "不认识的端口角色" || FAIL=$((FAIL + 1))
tweak_plan "$WORK/plan.json" 'p["clockProbe"] = 22300' | expect_reject "顶层多出一个字段" 21400 "不认识的顶层字段" || FAIL=$((FAIL + 1))
rc=0
message="$(room_bench_ports_read "$WORK/no-such-ports.json" 21400 2>&1 >/dev/null)" || rc=$?
check "文件不存在：退出码 1、说明读不到" '[ "$rc" = 1 ] && has "$message" "读不到"'
rc=0
message="$(hash -r; PATH="$WORK/mockbin" room_bench_ports_read "$PLAN" 21400 2>&1 >/dev/null)" || rc=$?
check "没有 python3：退出码 2，说明解析不了" '[ "$rc" = 2 ] && has "$message" "没有 python3"'

echo "== 端口复核：14 个都查，没执行不算通过 =="
cat > "$WORK/mockbin/lsof" <<'EOF'
#!/bin/bash
# lsof 替身：按 -iTCP:P / -iUDP:P 的参数回一份和真 lsof 同样排版的清单，并像真 lsof 那样把 -p 指的进程也列一行。
# MOCK_LSOF_HELD="端口:pid:进程名 …" 列出有主的套接字；MOCK_LSOF_ORPHAN="端口 …" 列出没有主的（行首空格）；
# MOCK_LSOF_FAIL=1 时报错退出；MOCK_LSOF_SILENT=1 时什么都不输出、退出码 1
if [ -n "${MOCK_LSOF_FAIL:-}" ]; then
    echo "lsof: 替身按设定报错" >&2
    exit 1
fi
[ -z "${MOCK_LSOF_SILENT:-}" ] || exit 1
header=0
control=""
pending_control=0
for arg in "$@"; do
    if [ "$pending_control" = 1 ]; then control="$arg"; pending_control=0; continue; fi
    case "$arg" in
        -p) pending_control=1; continue ;;
        -iTCP:*|-iUDP:*) ;;
        *) continue ;;
    esac
    proto="${arg#-i}"
    proto="${proto%%:*}"
    port="${arg##*:}"
    for held in ${MOCK_LSOF_HELD:-}; do
        [ "${held%%:*}" = "$port" ] || continue
        rest="${held#*:}"
        pid="${rest%%:*}"
        name="${rest#*:}"
        [ "$header" = 1 ] || { echo "COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME"; header=1; }
        printf '%-9s %5s %-6s %4s %-10s %12s %10s %s %s 127.0.0.1:%s (LISTEN)\n' \
            "$name" "$pid" "$USER" 3u IPv4 0x0 0t0 "$proto" "${proto}" "$port"
    done
    for orphan in ${MOCK_LSOF_ORPHAN:-}; do
        [ "$orphan" = "$port" ] || continue
        [ "$header" = 1 ] || { echo "COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME"; header=1; }
        printf '%75s %s 127.0.0.1:%s->127.0.0.1:54000 (TIME_WAIT)\n' "" "$proto" "$port"
    done
done
if [ -n "$control" ]; then
    [ "$header" = 1 ] || echo "COMMAND     PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME"
    printf '%-9s %5s %-6s %4s %-10s %12s %10s %s %s\n' bash "$control" "$USER" cwd DIR 0x0 0t0 456 "$PWD"
    exit 0
fi
[ "$header" = 1 ]
EOF
chmod +x "$WORK/mockbin/lsof"
cat > "$WORK/nopython/dirname" <<'EOF'
#!/bin/sh
# 「没有 python3」的用例：PATH 上只留入口脚本在预检之前用得到的那几个外部命令
exec /usr/bin/dirname "$@"
EOF
cat > "$WORK/nopython/basename" <<'EOF'
#!/bin/sh
exec /usr/bin/basename "$@"
EOF
chmod +x "$WORK/nopython/"*
ln -s /bin/bash "$WORK/nopython/bash"
# 「没有 lsof」的用例：PATH 上留 python3 和入口脚本在预检之前用得到的那几个外部命令
ln -s "$(command -v python3)" /bin/bash "$WORK/nolsof/"
cp "$WORK/nopython/dirname" "$WORK/nopython/basename" "$WORK/nolsof/"
write_plan "$PLAN" 21400 compact
MOCK_PATH="$WORK/mockbin:$REAL_PATH"
RESULT="$WORK/recheck.txt"

# 在换过 PATH 的子壳里调：先清掉 bash 的命令缓存，否则之前找到过的 lsof 仍算「找得到」
mock_recheck() { # 其余参数=room_bench_ports_recheck 的参数；环境变量由调用处给
    ( hash -r; PATH="$MOCK_PATH" room_bench_ports_recheck "$@" )
}
rc=0
message="$(MOCK_LSOF_HELD="" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "全部空闲：返回 0，报告 14 个都已释放" '[ "$rc" = 0 ] && has "$message" "14 个规划端口都已释放"'
check "结果文件每个端口一行，14 行一个不少" '[ "$(wc -l < "$RESULT" | tr -d " ")" = 14 ] && file_has "$RESULT" "端口 21410（B.tcp）已释放"'

rc=0
message="$(MOCK_LSOF_HELD="21405:4242:MatchSticksDrive" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "有一个端口被占：返回 1，点名端口和占用者" \
    '[ "$rc" = 1 ] && has "$message" "端口 21405（A.control）仍被占用：MatchSticksDrive（pid 4242）"'
check "其余 13 个仍逐个记为已释放" '[ "$(grep -c "已释放" "$RESULT")" = 13 ]'

all_held="21400:1:a 21401:2:b 21402:3:c 21403:4:d 21404:5:e 21405:6:f 21406:7:g 21407:8:h 21408:9:i 21409:10:j 21410:11:k 21411:12:l 21412:13:m 21413:14:n"
rc=0
message="$(MOCK_LSOF_HELD="$all_held" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "14 个全被占：一个不漏地报出来" '[ "$rc" = 1 ] && has "$message" "14 / 14 个规划端口仍被占用"'

rc=0
message="$(MOCK_LSOF_HELD="21405:4242:Google Chrome Helper" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "进程名里带空格的占用者也认得出来" '[ "$rc" = 1 ] && has "$message" "端口 21405（A.control）仍被占用"'

rc=0
message="$(MOCK_LSOF_ORPHAN="21405 21409" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "只有没有主的 TIME_WAIT：不算占用，返回 0" '[ "$rc" = 0 ] && has "$message" "14 个规划端口都已释放"'

rc=0
message="$(MOCK_LSOF_FAIL=1 mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "lsof 报错：返回 2，说明复核没有执行" '[ "$rc" = 2 ] && has "$message" "端口复核没有执行"'

rc=0
message="$(MOCK_LSOF_SILENT=1 mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "lsof 什么都没列就退出：返回 2，不把「查不到」当成「没人占」" '[ "$rc" = 2 ] && has "$message" "lsof 没有正常完成"'

rc=0
message="$(MOCK_PATH="$WORK/nolsof" mock_recheck "$PLAN" 21400 "$RESULT" 2>&1)" || rc=$?
check "没有 lsof：返回 2" '[ "$rc" = 2 ] && has "$message" "没有 lsof，端口复核没有执行"'

rc=0
message="$(room_bench_ports_recheck "$WORK/no-such-ports.json" 21400 "$RESULT" 2>&1)" || rc=$?
check "没有 ports.json：返回 2" '[ "$rc" = 2 ] && has "$message" "读不到"'

printf '%s' '{"instances":{"A":{"control":21402,"response":21403,"tcp":21404' > "$PLAN.corrupt"
rm -f "$RESULT"
rc=0
message="$(room_bench_ports_recheck "$PLAN.corrupt" 21400 "$RESULT" 2>&1)" || rc=$?
check "ports.json 坏了：返回 2，不把解析失败当成没人占" '[ "$rc" = 2 ] && has "$message" "不是合法 JSON"'
check "ports.json 坏了时不留下写「已释放」的结果文件" '[ ! -e "$RESULT" ]'

# 真 lsof：真的起一个监听占住端口表里的一个端口
if command -v nc >/dev/null 2>&1; then
    BASE="$(find_port_base)" || { echo "test-room-bench.sh: 找不到 14 个连着的空闲端口" >&2; exit 1; }
    nc -l 127.0.0.1 0 &
    NC_PID=$!
    nc_listening() { [ -n "$("$REAL_LSOF" -nP -F n -a -p "$NC_PID" -iTCP 2>/dev/null)" ]; }
    wait_until 5 nc_listening || bad "nc 没有监听起来"
    NC_PORT="$("$REAL_LSOF" -nP -F n -a -p "$NC_PID" -iTCP 2>/dev/null | sed -n 's/^n[^:]*:\([0-9]*\)$/\1/p' | head -1)"
    write_plan "$PLAN" "$BASE" compact
    tweak_plan "$PLAN" "p['room'] = ${NC_PORT}" > "$PLAN.tmp" && mv "$PLAN.tmp" "$PLAN"
    rc=0
    message="$(room_bench_ports_recheck "$PLAN" 1 "$RESULT" 2>&1)" || rc=$?
    check "真 lsof：被 nc 占着的端口报「仍被占用」，返回 1" \
        '[ "$rc" = 1 ] && has "$message" "端口 ${NC_PORT}（room）仍被占用：nc"'
    check "真 lsof：其余 13 个仍逐个复核" '[ "$(grep -c "已释放" "$RESULT")" = 13 ]'
    kill "$NC_PID" 2>/dev/null || true
    wait "$NC_PID" 2>/dev/null || true
    wait_until 5 port_free "$NC_PORT" || bad "nc 退出后端口没有释放"
    rc=0
    message="$(room_bench_ports_recheck "$PLAN" 1 "$RESULT" 2>&1)" || rc=$?
    check "真 lsof：占用者退出后 14 个都复核为已释放" '[ "$rc" = 0 ] && has "$message" "14 个规划端口都已释放"'
fi
check "旁观者到这一步还在" 'running "$SPECTATOR"'

echo "== 待验版本：产品文件的实际内容要对得上待验 SHA =="
REPO="$WORK/repo"
ORCH="Tests/DSCoreRoomBench"
EVIDENCE="Tests/DSCoreRoomBenchEvidence"
TAB=$'\t'
mkdir -p "$REPO/Sources/DSCore" "$REPO/Sources/MatchSticksDriverStaionSim" "$REPO/app/web/src" "$REPO/app/src-tauri/src" \
    "$REPO/$ORCH" "$REPO/$EVIDENCE" "$REPO/scripts" "$REPO/docs"
echo 'let a = 1' > "$REPO/Sources/DSCore/A.swift"
echo 'let room = 2' > "$REPO/Sources/DSCore/MatchRoomSupport.swift"
echo '// 模拟器' > "$REPO/Sources/MatchSticksDriverStaionSim/main.swift"
: > "$REPO/Package.swift"
: > "$REPO/Package.resolved"
echo 'export {}' > "$REPO/app/web/src/main.ts"
echo 'fn main() {}' > "$REPO/app/src-tauri/src/main.rs"
echo '// 驱动' > "$REPO/$ORCH/Orchestrator.swift"
# 证据模块是 Package.swift 里 DSCoreRoomBench 的依赖，照样参与构建（#375）。名字带空格和中文的那份专门试特殊字符
echo '// 证据判定' > "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '// 同步统计' > "$REPO/$EVIDENCE/同步 statistics.swift"
cp scripts/room-bench.sh scripts/port-lock.sh scripts/exit-guard.sh "$REPO/scripts/"
echo '# 文档' > "$REPO/docs/x.md"
# 忽略规则照真仓库的来：.DS_Store、app/ 下的依赖与构建产物是被忽略的
cp .gitignore "$REPO/.gitignore"
git -C "$REPO" init -q
git -C "$REPO" add -A
GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture \
    GIT_COMMITTER_EMAIL=fixture@example.invalid git -C "$REPO" commit -qm 基线
SHA="$(git -C "$REPO" rev-parse HEAD)"
reset_repo() {
    local file
    # 先清索引标记再 reset：带 skip-worktree 的文件，reset --hard 是不会去覆盖的
    for file in Sources/DSCore/A.swift "$ORCH/Orchestrator.swift" "$EVIDENCE/NoEnableCheck.swift"; do
        git -C "$REPO" update-index --no-assume-unchanged -- "$file" 2>/dev/null || true
        git -C "$REPO" update-index --no-skip-worktree -- "$file" 2>/dev/null || true
    done
    # 回到待验 SHA 本身，不是回到 HEAD：有用例会在它上面再提交
    git -C "$REPO" reset -q --hard "$SHA"
    git -C "$REPO" clean -qfdx
    : > "$REPO/.git/info/exclude"
}
commit_repo() { # 把夹具仓库里现在的改动提交掉，从此 HEAD 领先待验 SHA
    git -C "$REPO" add -A
    GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture \
        GIT_COMMITTER_EMAIL=fixture@example.invalid git -C "$REPO" commit -qm 后续提交
}
# git 替身：ROOM_BENCH_TEST_GIT_FAIL 指的子命令，参数里带着 ROOM_BENCH_TEST_GIT_NEEDLE 时失败，其余照常转给真 git
mkdir -p "$WORK/badgit"
cat > "$WORK/badgit/git" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "${ROOM_BENCH_TEST_GIT_FAIL:-}" ]; then
    for argument in "$@"; do
        if [ "$argument" = "${ROOM_BENCH_TEST_GIT_NEEDLE:-}" ]; then
            echo "git ${1}: 模拟 git 出错" >&2
            exit 128
        fi
    done
fi
exec "$ROOM_BENCH_TEST_REAL_GIT" "$@"
EOF
chmod +x "$WORK/badgit/git"
tree_section() { # $1=product|driver|rest $2=tree.txt（默认 $WORK/tree.txt）：这一段下面的记录，每行「状态<TAB>路径」
    awk -v wanted="$1" '
        /^产品文件相对待验/ { section = "product" }
        /^测试驱动相对待验/ { section = "driver" }
        /^其余不参与/ { section = "rest" }
        index($0, "\t") && section == wanted' "${2:-$WORK/tree.txt}"
}
tree_section_text() { # $1=段 $2=tree.txt：这一段的记录拼成一行给人看
    tree_section "$1" "$2" | awk '{ gsub(/\t/, "<TAB>"); printf "%s  ", $0 }'
}
sorted_lines() { if [ -n "$1" ]; then printf '%s\n' "$1" | sort; fi; }
tree_section_is() { # $1=段 $2=这一段应有的全部记录（多行；空 = 这一段应该是空的）$3=说明 $4=tree.txt（默认 $WORK/tree.txt）
    local file="${4:-$WORK/tree.txt}"
    if [ "$(tree_section "$1" "$file" | sort)" = "$(sorted_lines "$2")" ]; then
        ok "$3"
    else
        bad "${3}（${1} 一段实际是：$(tree_section_text "$1" "$file")）"
    fi
}
tree_check() { # $1=描述 $2=预期退出码 $3=产品差异里应有的一行（可空）。在临时仓库里调用
    local what="$1" expected="$2" needle="${3:-}" rc=0 repeated
    rm -f "$WORK/tree.txt"
    (
        cd "$REPO"
        rc=0
        room_bench_record_tree "$SHA" "$WORK/tree.txt" 2> "$WORK/tree-stderr.log" || rc=$?
        printf '%s\n' "$ROOM_BENCH_PRODUCT_DIFF" > "$WORK/product.diff"
        printf '%s\n' "$ROOM_BENCH_DRIVER_DIFF" > "$WORK/driver.diff"
        exit "$rc"
    ) || rc=$?
    if [ "$rc" != "$expected" ]; then
        bad "${what}（退出码 ${rc}，预期 ${expected}；$(tr '\n' ' ' < "$WORK/tree-stderr.log")；产品差异：$(tr '\n' ' ' < "$WORK/product.diff")）"
    elif [ -n "$needle" ] && ! file_has "$WORK/product.diff" "$needle"; then
        bad "${what}（差异里没有「${needle}」，实际：$(tr '\n' ' ' < "$WORK/product.diff")）"
    else
        ok "$what"
    fi
    # 版本确认得了的时候（退出码 0 或 1），一条记录只许在三段里出现一次
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
        repeated="$({ tree_section product; tree_section driver; tree_section rest; } | sort | uniq -d | tr '\n' ' ')"
        [ -z "$repeated" ] || bad "${what}：三段里有重复的记录：${repeated}"
    fi
}
tree_check_git_failure() { # $1=描述 $2=要失败的 git 子命令 $3=它的参数里要出现的字样
    local rc=0
    rm -f "$WORK/tree.txt"
    (
        cd "$REPO"
        rc=0
        PATH="$WORK/badgit:$REAL_PATH" ROOM_BENCH_TEST_REAL_GIT="$(command -v git)" \
            ROOM_BENCH_TEST_GIT_FAIL="$2" ROOM_BENCH_TEST_GIT_NEEDLE="$3" \
            room_bench_record_tree "$SHA" "$WORK/tree.txt" 2> "$WORK/tree-stderr.log" || rc=$?
        exit "$rc"
    ) || rc=$?
    if [ "$rc" = 2 ] && file_has "$WORK/tree-stderr.log" "版本无法确认" && [ ! -e "$WORK/tree.txt" ]; then
        ok "$1"
    else
        bad "$1（退出码 ${rc}，预期 2；$(tr '\n' ' ' < "$WORK/tree-stderr.log")）"
    fi
}
reset_repo
tree_check "干净的工作目录：一致" 0
tree_section_is product "" "干净的工作目录：产品一段是空的"
tree_section_is driver "" "干净的工作目录：测试驱动一段是空的"
tree_section_is rest "" "干净的工作目录：其余一段是空的"
check "tree.txt 的头两行写明待验 SHA 与工作树 HEAD" \
    'file_has "$WORK/tree.txt" "待验 SHA：${SHA}" && file_has "$WORK/tree.txt" "工作树 HEAD：${SHA}"'
check "tree.txt 的段标题照范围数组列出路径（#375 那份证据的标题里就没有证据模块）" \
    'file_has "$WORK/tree.txt" "测试驱动相对待验 SHA 的差异（Tests/DSCoreRoomBench、Tests/DSCoreRoomBenchEvidence、scripts/room-bench.sh、scripts/port-lock.sh、scripts/exit-guard.sh；" && file_has "$WORK/tree.txt" "产品文件相对待验 SHA 的差异（Sources、app、Package.swift、Package.resolved；"'

# #375：证据模块参与构建，它的改动是测试驱动的差异，不是「不参与本次构建的改动」
echo '// 验收探针' > "$REPO/$EVIDENCE/Dec20AcceptanceProbe.swift"
tree_check "#375：证据模块里未跟踪的新文件算测试驱动的差异，放行" 0
tree_section_is driver "$(printf '?\t%s/Dec20AcceptanceProbe.swift' "$EVIDENCE")" "#375：新文件记在测试驱动一段，只记一次"
tree_section_is rest "" "#375：其余一段里没有它（修复前它被记成不参与本次构建）"
tree_section_is product "" "#375：产品一段是空的"

reset_repo
echo '// 场景草稿' >> "$REPO/$ORCH/Orchestrator.swift"
echo '// 新场景' > "$REPO/$ORCH/Draft.swift"
echo '// 判定改了' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '// 延迟统计的草稿' > "$REPO/$EVIDENCE/LatencyStatistics.swift"
git -C "$REPO" add "$EVIDENCE/LatencyStatistics.swift"
tree_check "驱动两个模块的新增与修改（未暂存、未跟踪、已暂存）：允许通过" 0
tree_section_is driver "$(printf 'M\t%s/Orchestrator.swift\n?\t%s/Draft.swift\nM\t%s/NoEnableCheck.swift\nA\t%s/LatencyStatistics.swift' \
    "$ORCH" "$ORCH" "$EVIDENCE" "$EVIDENCE")" "驱动两个模块的差异逐条记全"
tree_section_is rest "" "驱动的差异不会又出现在其余一段"
reset_repo
rm "$REPO/$EVIDENCE/NoEnableCheck.swift"
tree_check "证据模块里未暂存的删除：允许通过" 0
tree_section_is driver "$(printf 'D\t%s/NoEnableCheck.swift' "$EVIDENCE")" "证据模块里的删除记在测试驱动一段"
reset_repo
git -C "$REPO" rm -q "$EVIDENCE/NoEnableCheck.swift"
tree_check "证据模块里已暂存的删除：允许通过" 0
tree_section_is driver "$(printf 'D\t%s/NoEnableCheck.swift' "$EVIDENCE")" "证据模块里已暂存的删除记在测试驱动一段"
reset_repo
git -C "$REPO" mv "$EVIDENCE/NoEnableCheck.swift" "$EVIDENCE/NoEnableWindow.swift"
tree_check "证据模块里已暂存的重命名：允许通过" 0
tree_section_is driver "$(printf 'R100\t%s/NoEnableCheck.swift -> %s/NoEnableWindow.swift' "$EVIDENCE" "$EVIDENCE")" \
    "证据模块里的重命名记成一条「旧 -> 新」"

reset_repo
echo '// 场景草稿' >> "$REPO/$ORCH/Orchestrator.swift"
echo '// 判定改了' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '// 新的证据模块' > "$REPO/$EVIDENCE/ControlRecord.swift"
commit_repo
tree_check "测试驱动相对待验 SHA 有已提交的差异（HEAD 领先）：允许通过" 0
tree_section_is driver "$(printf 'M\t%s/Orchestrator.swift\nM\t%s/NoEnableCheck.swift\nA\t%s/ControlRecord.swift' \
    "$ORCH" "$EVIDENCE" "$EVIDENCE")" "已提交的驱动差异逐条记在测试驱动一段"
check "待验 SHA 与工作树 HEAD 不是同一个提交，tree.txt 两行各写各的" \
    'file_has "$WORK/tree.txt" "待验 SHA：${SHA}" && ! file_has "$WORK/tree.txt" "工作树 HEAD：${SHA}"'
reset_repo
echo '// 提交了的改动' >> "$REPO/Sources/DSCore/MatchRoomSupport.swift"
commit_repo
tree_check "产品文件相对待验 SHA 有已提交的差异：停下" 1 "$(printf 'M\tSources/DSCore/MatchRoomSupport.swift')"

reset_repo
echo '// 已提交的产品改动' >> "$REPO/Sources/DSCore/MatchRoomSupport.swift"
echo '// 已提交的驱动改动' >> "$REPO/$ORCH/Orchestrator.swift"
echo '// 已提交的证据改动' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '# 已提交的文档改动' >> "$REPO/docs/x.md"
commit_repo
echo '// 未暂存的产品改动' >> "$REPO/Sources/DSCore/A.swift"
echo 'let staged = 1' > "$REPO/Sources/DSCore/Staged.swift"
git -C "$REPO" add "$REPO/Sources/DSCore/Staged.swift"
echo 'let fresh = 1' > "$REPO/Sources/DSCore/Fresh.swift"
echo '// 未暂存的驱动改动' >> "$REPO/$ORCH/Orchestrator.swift"
echo '// 未暂存的证据改动' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '// 验收探针' > "$REPO/$EVIDENCE/Dec20AcceptanceProbe.swift"
echo '// 文档草稿' > "$REPO/docs/draft.md"
tree_check "混合差异（已提交、已暂存、未暂存、未跟踪都有）：产品有差异就停下" 1
tree_section_is product "$(printf 'M\tSources/DSCore/MatchRoomSupport.swift\nM\tSources/DSCore/A.swift\nA\tSources/DSCore/Staged.swift\n?\tSources/DSCore/Fresh.swift')" \
    "混合差异：产品一段只有产品的四条"
tree_section_is driver "$(printf 'M\t%s/Orchestrator.swift\nM\t%s/NoEnableCheck.swift\n?\t%s/Dec20AcceptanceProbe.swift' \
    "$ORCH" "$EVIDENCE" "$EVIDENCE")" "混合差异：测试驱动一段只有驱动的三条"
tree_section_is rest "$(printf 'M\tdocs/x.md\n?\tdocs/draft.md')" "混合差异：其余一段只有文档的两条"

reset_repo
git -C "$REPO" mv Sources/DSCore/A.swift "$ORCH/A.swift"
tree_check "产品文件被挪进驱动目录（已暂存的重命名）：产品文件少了，停下" 1
tree_section_is product "$(printf 'R100\tSources/DSCore/A.swift -> %s/A.swift' "$ORCH")" \
    "跨类的重命名记在产品一段，新旧两个路径都在这条记录里"
tree_section_is driver "" "跨类的重命名不在测试驱动一段里再记一遍"
tree_section_is rest "" "跨类的重命名也不在其余一段里"
reset_repo
git -C "$REPO" mv docs/x.md docs/y.md
tree_check "其余改动里的重命名：不算产品差异" 0
tree_section_is rest "$(printf 'R100\tdocs/x.md -> docs/y.md')" "其余一段里的重命名也记成一条「旧 -> 新」"

reset_repo
echo '// 未提交的注释' >> "$REPO/Sources/DSCore/MatchRoomSupport.swift"
tree_check "未暂存的修改（#320 的复现）：停下" 1 "$(printf 'M\tSources/DSCore/MatchRoomSupport.swift')"
reset_repo
echo '// 已暂存' >> "$REPO/Sources/DSCore/A.swift"
git -C "$REPO" add Sources/DSCore/A.swift
tree_check "已暂存的修改：停下" 1 "$(printf 'M\tSources/DSCore/A.swift')"
reset_repo
echo 'let staged = 1' > "$REPO/Sources/DSCore/Staged.swift"
git -C "$REPO" add Sources/DSCore/Staged.swift
tree_check "已暂存的新文件：停下" 1 "$(printf 'A\tSources/DSCore/Staged.swift')"
reset_repo
echo 'let fresh = 1' > "$REPO/Sources/DSCore/Fresh.swift"
tree_check "未跟踪的新文件：停下" 1 "$(printf '?\tSources/DSCore/Fresh.swift')"
tree_section_is product "$(printf '?\tSources/DSCore/Fresh.swift')" "未跟踪的新文件在产品一段里只记一次"
reset_repo
echo 'let fresh = 1' > "$REPO/Sources/DSCore/Fresh.swift"
echo 'Sources/DSCore/Fresh.swift' >> "$REPO/.git/info/exclude"
tree_check "被忽略的新源文件同样会被编译：停下" 1 "$(printf '?\tSources/DSCore/Fresh.swift')"
reset_repo
touch "$REPO/Sources/.DS_Store"
tree_check "Finder 留下的 .DS_Store 不算差异" 0
reset_repo
echo 'export const fresh = 1' > "$REPO/app/web/src/fresh.ts"
tree_check "app/ 下未跟踪的新文件：停下" 1 "$(printf '?\tapp/web/src/fresh.ts')"
reset_repo
mkdir -p "$REPO/app/node_modules/x" "$REPO/app/src-tauri/target"
echo '{}' > "$REPO/app/node_modules/x/index.js"
echo 'bin' > "$REPO/app/src-tauri/target/main"
tree_check "app/ 下被忽略的依赖与构建产物：不算差异" 0
reset_repo
rm "$REPO/Sources/DSCore/A.swift"
tree_check "未暂存的删除：停下" 1 "$(printf 'D\tSources/DSCore/A.swift')"
reset_repo
git -C "$REPO" rm -q Sources/DSCore/A.swift
tree_check "已暂存的删除：停下" 1 "$(printf 'D\tSources/DSCore/A.swift')"
reset_repo
git -C "$REPO" rm -q --cached Sources/DSCore/A.swift
tree_check "git rm --cached 过的产品文件（索引里删了、磁盘上还在）：停下" 1 "$(printf 'D\tSources/DSCore/A.swift')"
tree_section_is product "$(printf 'D\tSources/DSCore/A.swift\n?\tSources/DSCore/A.swift')" "索引里的删除与磁盘上的文件各记一条，都在产品一段"
reset_repo
mv "$REPO/Sources/DSCore/A.swift" "$REPO/Sources/DSCore/Renamed.swift"
tree_check "未暂存的重命名：停下（记成一处删除加一个新增）" 1 "$(printf '?\tSources/DSCore/Renamed.swift')"
reset_repo
git -C "$REPO" mv Sources/DSCore/A.swift Sources/DSCore/Renamed.swift
tree_check "已暂存的重命名：停下" 1 R
tree_section_is product "$(printf 'R100\tSources/DSCore/A.swift -> Sources/DSCore/Renamed.swift')" "已暂存的重命名记成一条「旧 -> 新」"
reset_repo
echo '// swift-tools-version:6.1' >> "$REPO/Package.swift"
tree_check "Package.swift 改了：停下" 1 "$(printf 'M\tPackage.swift')"
reset_repo
echo '{"pins":[]}' > "$REPO/Package.resolved"
tree_check "Package.resolved 改了：停下" 1 "$(printf 'M\tPackage.resolved')"
reset_repo
echo '// app 改了' >> "$REPO/app/web/src/main.ts"
tree_check "app/ 下已跟踪的文件改了：停下" 1 "$(printf 'M\tapp/web/src/main.ts')"
reset_repo

# 名字里的空格、中文原样记下来；引号、反斜杠、控制字符照 git 的写法整条加引号转义（名字里的换行不能把记录拆成两行）。分类不受影响
echo 'let spaced = 1' > "$REPO/Sources/DSCore/with space.swift"
echo 'let named = 1' > "$REPO/Sources/DSCore/中文 名字.swift"
tree_check "产品目录下名字带空格、中文的未跟踪文件：停下" 1
tree_section_is product "$(printf '?\tSources/DSCore/with space.swift\n?\tSources/DSCore/中文 名字.swift')" "产品一段原样记下带空格、中文的名字"
reset_repo
echo '// 探针' > "$REPO/$EVIDENCE/证据 探针 #1 [草稿].swift"
echo '// 引号' > "$REPO/$EVIDENCE/quote\"in.swift"
echo '// 反斜杠' > "$REPO/$EVIDENCE/back\\slash.swift"
echo '// 制表符' > "$REPO/$EVIDENCE/tab${TAB}name.swift"
echo '// 换行' > "$REPO/$EVIDENCE/new"$'\n'"line.swift"
echo '// 改了' >> "$REPO/$EVIDENCE/同步 statistics.swift"
tree_check "驱动目录下名字带空格、中文、引号、反斜杠、制表符、换行的文件：允许通过" 0
tree_section_is driver "$(printf '%s\n' \
    "M${TAB}${EVIDENCE}/同步 statistics.swift" \
    "?${TAB}${EVIDENCE}/证据 探针 #1 [草稿].swift" \
    "?${TAB}\"${EVIDENCE}/quote\\\"in.swift\"" \
    "?${TAB}\"${EVIDENCE}/back\\\\slash.swift\"" \
    "?${TAB}\"${EVIDENCE}/tab\\tname.swift\"" \
    "?${TAB}\"${EVIDENCE}/new\\nline.swift\"")" "驱动一段照实记下各种名字，一条不丢、不串行"
reset_repo
echo '// 文档改了' >> "$REPO/docs/x.md"
echo '# 带空格' > "$REPO/docs/说明 v2.md"
mkdir -p "$REPO/Tests/DSCoreTests"
echo '// 别的测试' > "$REPO/Tests/DSCoreTests/别的.swift"
tree_check "只有文档和别的测试有差异：不算产品差异" 0
tree_section_is product "" "文档和别的测试的差异不算产品文件"
tree_section_is driver "" "文档和别的测试的差异不算测试驱动"
tree_section_is rest "$(printf 'M\tdocs/x.md\n?\tdocs/说明 v2.md\n?\tTests/DSCoreTests/别的.swift')" "其余改动记在第三段，与另外两段是同一种格式"

# 范围按目录边界认，不按字符串前缀认
reset_repo
mkdir -p "$REPO/Tests/DSCoreRoomBenchEvidence-extra" "$REPO/Tests/DSCoreRoomBenchEvidence2" "$REPO/Tests/DSCoreRoomBench2" \
    "$REPO/Sources-extra" "$REPO/scripts/sub" "$REPO/$EVIDENCE/sub"
echo '// a' > "$REPO/Tests/DSCoreRoomBenchEvidence-extra/a.swift"
echo '// b' > "$REPO/Tests/DSCoreRoomBenchEvidence2/b.swift"
echo '// c' > "$REPO/Tests/DSCoreRoomBench2/c.swift"
echo '// d' > "$REPO/Sources-extra/d.swift"
echo '// e' > "$REPO/Package.swift.bak"
echo '# f' > "$REPO/scripts/room-bench.sh.bak"
echo '# g' > "$REPO/scripts/port-lock.sh.orig"
echo '// h' > "$REPO/scripts/sub/h.swift"
echo '// i' > "$REPO/$EVIDENCE/sub/i.swift"
echo '// j' > "$REPO/$ORCH/.hidden.swift"
tree_check "范围按目录边界认：名字相近的目录和文件不算驱动，产品一段是空的，放行" 0
tree_section_is product "" "名字相近的目录不算产品文件"
tree_section_is driver "$(printf '?\t%s/sub/i.swift\n?\t%s/.hidden.swift' "$EVIDENCE" "$ORCH")" "驱动目录下的子目录、隐藏文件算驱动"
tree_section_is rest "$(printf '?\tPackage.swift.bak\n?\tSources-extra/d.swift\n?\tTests/DSCoreRoomBench2/c.swift\n?\tTests/DSCoreRoomBenchEvidence-extra/a.swift\n?\tTests/DSCoreRoomBenchEvidence2/b.swift\n?\tscripts/port-lock.sh.orig\n?\tscripts/room-bench.sh.bak\n?\tscripts/sub/h.swift')" \
    "名字相近的目录和文件都记在其余一段"
reset_repo

echo '// 草稿' > "$REPO/$ORCH/Draft.swift"
echo '// 探针' > "$REPO/$EVIDENCE/Probe.swift"
printf '%s\n' "$ORCH/Draft.swift" "$EVIDENCE/Probe.swift" >> "$REPO/.git/info/exclude"
touch "$REPO/$ORCH/.DS_Store" "$REPO/$EVIDENCE/.DS_Store"
if [ -z "$(git -C "$REPO" status --porcelain)" ]; then ok "前置：被忽略之后 git status 看不到这两个源文件"; else bad "前置：被忽略之后 git status 仍看得到这两个源文件"; fi
tree_check "驱动目录下被忽略的新源文件同样会被编译：记进测试驱动一段，放行" 0
tree_section_is driver "$(printf '?\t%s/Draft.swift\n?\t%s/Probe.swift' "$ORCH" "$EVIDENCE")" "驱动目录下被忽略的两个源文件都记下来了（修复前哪一段都不记）；.DS_Store 不算"

reset_repo
echo '// 本地补丁' >> "$REPO/Sources/DSCore/A.swift"
git -C "$REPO" update-index --assume-unchanged Sources/DSCore/A.swift
if [ -z "$(git -C "$REPO" status --porcelain)" ]; then ok "前置：assume-unchanged 之后 git status 看不出改动"; else bad "前置：assume-unchanged 之后 git status 仍看得到改动"; fi
tree_check "assume-unchanged 的产品文件：版本无法确认，停下" 2
check "说明里点了名是 assume-unchanged / skip-worktree" 'file_has "$WORK/tree-stderr.log" "assume-unchanged 或 skip-worktree"'
reset_repo
echo '// 本地补丁' >> "$REPO/Sources/DSCore/A.swift"
git -C "$REPO" update-index --skip-worktree Sources/DSCore/A.swift
tree_check "skip-worktree 的产品文件：版本无法确认，停下" 2
reset_repo
echo '// 本地补丁' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
git -C "$REPO" update-index --assume-unchanged "$EVIDENCE/NoEnableCheck.swift"
if [ -z "$(git -C "$REPO" status --porcelain)" ]; then ok "前置：驱动文件 assume-unchanged 之后 git status 看不出改动"; else bad "前置：驱动文件 assume-unchanged 之后 git status 仍看得到改动"; fi
tree_check "assume-unchanged 的驱动文件：驱动的差异记不全，版本无法确认，停下" 2
check "说明里点了名是哪个驱动文件" 'file_has "$WORK/tree-stderr.log" "assume-unchanged 或 skip-worktree" && file_has "$WORK/tree-stderr.log" "$EVIDENCE/NoEnableCheck.swift"'
check "版本无法确认时不写 tree.txt，不留「一致」的记录" '[ ! -e "$WORK/tree.txt" ]'
reset_repo
echo '// 本地补丁' >> "$REPO/$ORCH/Orchestrator.swift"
git -C "$REPO" update-index --skip-worktree "$ORCH/Orchestrator.swift"
tree_check "skip-worktree 的驱动文件：版本无法确认，停下" 2

# git 没能可靠完成核对时必须报出来。修复前驱动那一条是「|| true」，git 出错会被当成没有差异
reset_repo
tree_check_git_failure "列驱动目录下未跟踪的文件时 git 出错：版本无法确认，停下" ls-files Tests/DSCoreRoomBench
tree_check_git_failure "读驱动文件的索引标记时 git 出错：版本无法确认，停下" ls-files Tests/DSCoreRoomBenchEvidence
tree_check_git_failure "比对待验 SHA 时 git 出错：版本无法确认，停下" diff "$SHA"
check "待验 SHA 不是本仓库的提交：git 报错，版本无法确认，停下" '
    (
        cd "$REPO"
        rc=0
        room_bench_record_tree 1111111111111111111111111111111111111111 "$WORK/tree-badsha.txt" 2> "$WORK/tree-stderr.log" || rc=$?
        [ "$rc" = 2 ] && file_has "$WORK/tree-stderr.log" "版本无法确认" && [ ! -e "$WORK/tree-badsha.txt" ]
    )' 'tr "\n" " " < "$WORK/tree-stderr.log"'
reset_repo
check "产品与驱动的范围要是写重叠了：版本无法确认，不下结论" '
    (
        cd "$REPO"
        ROOM_BENCH_DRIVER_PATHS=(Tests/DSCoreRoomBench Sources/DSCore)
        rc=0
        room_bench_record_tree "$SHA" "$WORK/tree-overlap.txt" 2> "$WORK/tree-stderr.log" || rc=$?
        [ "$rc" = 2 ] && file_has "$WORK/tree-stderr.log" "重叠" && [ ! -e "$WORK/tree-overlap.txt" ]
    )' 'tr "\n" " " < "$WORK/tree-stderr.log"'
reset_repo

echo "== 驱动的范围：照 Package.swift 的真实依赖核对 =="
room_bench_scope_problems() { # $1=Package.swift。入口脚本构建的两个产品依赖到的每个 target，目录都要落在产品或驱动的范围里；
    # 有不在的逐条打印出来并返回 1；清单读不懂返回 2
    python3 - "$1" "${ROOM_BENCH_PRODUCT_PATHS[@]}" -- "${ROOM_BENCH_DRIVER_PATHS[@]}" <<'PY'
import re
import sys


def strip_comments(source):  # 去掉 // 注释；字符串里的 //（下载地址）不动
    result, index, quoted = [], 0, False
    while index < len(source):
        character = source[index]
        if quoted and character == "\\":
            result.append(source[index:index + 2])
            index += 2
            continue
        if character == '"':
            quoted = not quoted
        elif not quoted and source[index:index + 2] == "//":
            end = source.find("\n", index)
            if end < 0:
                break
            index = end
            continue
        result.append(character)
        index += 1
    return "".join(result)


def under(path, roots):
    return any(path == root or path.startswith(root + "/") for root in roots)


def give_up(message):
    sys.stderr.write("test-room-bench.sh: " + manifest + "：" + message + "\n")
    sys.exit(2)


manifest, arguments = sys.argv[1], sys.argv[2:]
split = arguments.index("--")
product_roots, driver_roots = arguments[:split], arguments[split + 1:]

targets = {}
source = strip_comments(open(manifest, encoding="utf-8").read())
for match in re.finditer(r"\.(executableTarget|target|testTarget)\s*\(", source):
    depth, index = 1, match.end()
    while index < len(source) and depth:
        depth += {"(": 1, ")": -1}.get(source[index], 0)
        index += 1
    block = source[match.end():index - 1]
    name = re.search(r'(?<![A-Za-z])name\s*:\s*"([^"]+)"', block)
    if depth or not name:
        give_up("认不出一个 target 的名字，或者它的括号配不上对")
    path = re.search(r'(?<![A-Za-z])path\s*:\s*"([^"]+)"', block)
    dependencies = re.search(r"dependencies\s*:\s*\[(.*?)\]", block, re.S)
    targets[name.group(1)] = {
        # 没写 path 的 target 在 Sources/ 下（测试 target 在 Tests/ 下）
        "path": path.group(1) if path else ("Tests/" if match.group(1) == "testTarget" else "Sources/") + name.group(1),
        "quoted": re.findall(r'"([^"]+)"', dependencies.group(1)) if dependencies else [],
    }
# 依赖里引号括起来的名字只留本包的 target：.product(name: "Sparkle", package: "Sparkle") 指的是别的包。
# 全部 target 认完再筛，不依赖清单里谁写在谁前面
for target in targets.values():
    target["dependencies"] = [quoted for quoted in target["quoted"] if quoted in targets]
if "DSCoreRoomBenchEvidence" not in targets:
    give_up("清单里已经没有 DSCoreRoomBenchEvidence 这个 target：驱动的范围和这条回归要跟着改")

closure, pending = {}, ["DSCoreRoomBench", "MatchSticksDriverStaionSim"]  # room-bench.sh 构建的两个产品
while pending:
    name = pending.pop()
    if name in closure:
        continue
    if name not in targets:
        give_up("认不出 target " + name + "，清单的写法可能变了")
    closure[name] = targets[name]
    pending += closure[name]["dependencies"]
if "DSCore" not in closure or len(closure) < 3:
    give_up("只认出 " + str(len(closure)) + " 个相关 target，依赖没读全，清单的写法可能变了")

problems = [name + " 的目录 " + target["path"] + " 不在产品或驱动的范围里"
            for name, target in sorted(closure.items()) if not under(target["path"], product_roots + driver_roots)]
for problem in problems:
    print(problem)
sys.exit(1 if problems else 0)
PY
}
check "照真仓库的 Package.swift 核对：两个产品依赖到的每个 target，目录都在产品或驱动的范围里" \
    'room_bench_scope_problems Package.swift' 'room_bench_scope_problems Package.swift >&2'
check "反例：驱动的范围里少了证据模块（#375 之前的写法），核对点名 Tests/DSCoreRoomBenchEvidence" '
    ! (ROOM_BENCH_DRIVER_PATHS=(Tests/DSCoreRoomBench scripts/room-bench.sh scripts/port-lock.sh); room_bench_scope_problems Package.swift) \
        > "$WORK/scope-evidence.log" 2>&1 && file_has "$WORK/scope-evidence.log" "Tests/DSCoreRoomBenchEvidence"'
# 反例的清单：照真仓库的写法写一份小的，范围对得上时核对通过；多一个范围外的依赖 target 就要报出来
cat > "$WORK/Package-fixture.swift" <<'EOF'
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Fixture",
    dependencies: [
        .package(url: "https://example.invalid/Updater", from: "2.7.0"),
    ],
    targets: [
        // 纯计算，只依赖 Foundation
        .target(
            name: "DSCoreRoomBenchEvidence",
            path: "Tests/DSCoreRoomBenchEvidence"
        ),
        .target(
            name: "DSCore",
            resources: [.process("Resources")],
            swiftSettings: swiftV5
        ),
        .target(
            name: "DSCoreFFI",
            dependencies: ["DSCore"],
            path: "Sources/DSCoreFFI",
            swiftSettings: swiftV5
        ),
        .executableTarget(
            name: "MatchSticksDriverStaionSim",
            dependencies: ["DSCore"]
        ),
        .executableTarget(
            name: "DSCoreRoomBench",
            dependencies: ["DSCore", "DSCoreFFI", .product(name: "Updater", package: "Updater"), "DSCoreRoomBenchEvidence"],
            path: "Tests/DSCoreRoomBench"
        ),
    ]
)
EOF
check "反例用的清单：写法照真仓库、范围对得上，核对通过（别的包的 product 不当成 target）" 'room_bench_scope_problems "$WORK/Package-fixture.swift"' \
    'room_bench_scope_problems "$WORK/Package-fixture.swift" >&2'
python3 - "$WORK/Package-fixture.swift" "$WORK/Package-extra.swift" <<'PY'
import sys

text = open(sys.argv[1], encoding="utf-8").read()
first = text.replace('"DSCoreRoomBenchEvidence"],\n', '"DSCoreRoomBenchEvidence", "DSCoreRoomBenchFixture"],\n')
second = first.replace('        .executableTarget(\n            name: "DSCoreRoomBench",',
                       '        .target(name: "DSCoreRoomBenchFixture", path: "Tests/DSCoreRoomBenchFixture"),\n'
                       '        .executableTarget(\n            name: "DSCoreRoomBench",')
if first == text or second == first:
    sys.exit("test-room-bench.sh: 夹具清单的写法变了，这个反例要跟着改")
open(sys.argv[2], "w", encoding="utf-8").write(second)
PY
check "反例：清单里多一个范围外的依赖 target，核对点名它的目录" \
    '! room_bench_scope_problems "$WORK/Package-extra.swift" > "$WORK/scope-extra.log" 2>&1 && file_has "$WORK/scope-extra.log" "Tests/DSCoreRoomBenchFixture"'
reset_repo

echo "== 整个入口脚本：用桩编排器走一遍 =="
cat > "$WORK/bin/swift" <<'EOF'
#!/bin/bash
# swift 替身：不构建，报出放桩二进制的目录
printf 'swift\t%s\n' "$*" >> "$ROOM_BENCH_TEST_SWIFT_LOG"
case "$*" in
    'build --product '*) ;;
    'build --show-bin-path') echo "$ROOM_BENCH_TEST_BIN" ;;
    *) echo "unexpected swift args: $*" >&2; exit 44 ;;
esac
EOF
cat > "$WORK/bin/DSCoreRoomBench" <<'EOF'
#!/bin/bash
# 编排器替身：转给桩
exec bash "$ROOM_BENCH_FIXTURES/orchestrator.sh" "$@"
EOF
echo '#!/bin/bash' > "$WORK/bin/MatchSticksDriverStaionSim"
chmod +x "$WORK/bin/"*
E2E_ENV=()
EXTRA_PATH=""
run_bench() { # 其余参数=room-bench.sh 的参数。输出进 $WORK/e2e.log，退出码进 E2E_RC
    set +e
    (
        cd "$REPO"
        PATH="$WORK/bin:${EXTRA_PATH:-$REAL_PATH}" \
            MATCHSTICKS_DS_ROOM_BENCH_LOCK_DIR="$WORK/e2e.lock" ROOM_BENCH_TEST_BIN="$WORK/bin" \
            ROOM_BENCH_TEST_SWIFT_LOG="$WORK/swift.log" \
            /usr/bin/env ${E2E_ENV[@]+"${E2E_ENV[@]}"} bash scripts/room-bench.sh "$@"
    ) > "$WORK/e2e.log" 2>&1
    E2E_RC=$?
    set -e
}
reset_repo
BASE="$(find_port_base)" || { echo "test-room-bench.sh: 找不到 14 个连着的空闲端口" >&2; exit 1; }
write_plan "$WORK/plan-e2e.json" "$BASE" compact
: > "$WORK/swift.log"

E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json")
run_bench --out "$WORK/out-ok" --sha "$SHA" --port-base "$BASE"
check "正常一轮：退出码 0" '[ "$E2E_RC" = 0 ]'
check "正常一轮：报了产品文件一致、14 个端口复核通过" \
    'file_has "$WORK/e2e.log" "产品文件与待验 SHA ${SHA} 一致" && file_has "$WORK/e2e.log" "14 个规划端口都已释放"'
check "正常一轮：留下 tree.txt 与 port-recheck.txt（14 行）" \
    '[ -f "$WORK/out-ok/tree.txt" ] && [ "$(wc -l < "$WORK/out-ok/port-recheck.txt" | tr -d " ")" = 14 ]'
check "正常一轮：互斥锁已释放" '[ ! -e "$WORK/e2e.lock" ]'
check "正常一轮：最后的摘要把两件事都写成明白话，不用状态码" \
    'file_has "$WORK/e2e.log" "退出码 0（编排器退出码 0；遗留进程：没有遗留进程；端口复核：14 个规划端口复核过，都已释放"'

echo '// 产品有未提交的改动' >> "$REPO/Sources/DSCore/MatchRoomSupport.swift"
: > "$WORK/swift.log"
run_bench --out "$WORK/out-dirty" --sha "$SHA" --port-base "$BASE"
check "产品文件有未暂存改动：退出码 2，停下并点名差异" \
    '[ "$E2E_RC" = 2 ] && file_has "$WORK/e2e.log" "不一致，停下" && file_has "$WORK/e2e.log" "$(printf "M\tSources/DSCore/MatchRoomSupport.swift")"'
check "停下时没有构建、没有起编排器，工作目录也没被动" \
    '[ ! -s "$WORK/swift.log" ] && [ ! -e "$WORK/out-dirty/ports.json" ] && file_has "$REPO/Sources/DSCore/MatchRoomSupport.swift" "未提交的改动"'
reset_repo

E2E_ENV=(ROOM_BENCH_STUB_MODE=crash ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json")
run_bench --out "$WORK/out-crash" --sha "$SHA" --port-base "$BASE"
check "编排器崩溃留下孤儿：退出码 1" '[ "$E2E_RC" = 1 ]'
check "崩溃一轮：孤儿被收掉，明细落进 leftover-processes.txt" \
    'no_sleepers && [ "$(wc -l < "$WORK/out-crash/leftover-processes.txt" | tr -d " ")" = 4 ]'
check "崩溃一轮：14 个端口照样复核通过" 'file_has "$WORK/e2e.log" "14 个规划端口都已释放"'
check "崩溃一轮：摘要写明有遗留进程、已经结束" 'file_has "$WORK/e2e.log" "遗留进程：有遗留进程，已经结束（明细见 leftover-processes.txt）"'
check "互斥锁已释放" '[ ! -e "$WORK/e2e.lock" ]'

E2E_ENV=(ROOM_BENCH_STUB_MODE=ok)
run_bench --out "$WORK/out-noports" --sha "$SHA" --port-base "$BASE"
check "编排器通过但没留 ports.json：退出码 1，说明复核没有执行" \
    '[ "$E2E_RC" = 1 ] && file_has "$WORK/e2e.log" "端口复核：端口复核没有执行，不能算通过"'

E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json" MOCK_LSOF_FAIL=1)
EXTRA_PATH="$WORK/mockbin:$REAL_PATH"
run_bench --out "$WORK/out-lsofbroken" --sha "$SHA" --port-base "$BASE"
EXTRA_PATH=""
check "lsof 坏了：退出码 1，不报成功" '[ "$E2E_RC" = 1 ] && file_has "$WORK/e2e.log" "lsof 没有正常完成"'

HELD_PORT=$((BASE + 3))
nc -l 127.0.0.1 "$HELD_PORT" &
NC_PID=$!
held_port_listening() { [ -n "$("$REAL_LSOF" -nP -w "-iTCP:$HELD_PORT" 2>/dev/null)" ]; }
wait_until 5 held_port_listening || bad "nc 没有监听起来"
E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json")
run_bench --out "$WORK/out-held" --sha "$SHA" --port-base "$BASE"
check "规划端口被别的进程占着：退出码 1，点名端口" '[ "$E2E_RC" = 1 ] && file_has "$WORK/e2e.log" "端口 ${HELD_PORT}（H.response）仍被占用"'
check "占着端口的进程没被入口脚本碰" 'running "$NC_PID"'
kill "$NC_PID" 2>/dev/null || true
wait "$NC_PID" 2>/dev/null || true

printf '%s' '{"room":21400,"relay":21401,"instances":{"H":{"control":21402,"response":21403,"tcp":21404' > "$WORK/plan-broken.json"
E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-broken.json")
run_bench --out "$WORK/out-broken" --sha "$SHA" --port-base "$BASE"
check "ports.json 是坏的：退出码 1" '[ "$E2E_RC" = 1 ] && file_has "$WORK/e2e.log" "不是合法 JSON"'

echo '// 驱动的本地改动' >> "$REPO/$ORCH/Orchestrator.swift"
echo '// 入口脚本的本地改动' >> "$REPO/scripts/room-bench.sh"
echo '// 证据判定的本地改动' >> "$REPO/$EVIDENCE/NoEnableCheck.swift"
echo '// 验收探针' > "$REPO/$EVIDENCE/Dec20AcceptanceProbe.swift"
E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json")
run_bench --out "$WORK/out-driver" --sha "$SHA" --port-base "$BASE"
check "只有测试驱动有差异：照常跑完，退出码 0，并提示差异已记录" '[ "$E2E_RC" = 0 ] && file_has "$WORK/e2e.log" "测试驱动相对待验 SHA 有差异"'
check "tree.txt 里写着驱动的差异" 'file_has "$WORK/out-driver/tree.txt" "$(printf "M\tTests/DSCoreRoomBench/Orchestrator.swift")"'
check "证据模块的差异也写在测试驱动一段，产品、其余两段是空的" \
    'file_has "$WORK/out-driver/tree.txt" "$(printf "M\tTests/DSCoreRoomBenchEvidence/NoEnableCheck.swift")" && file_has "$WORK/out-driver/tree.txt" "$(printf "?\tTests/DSCoreRoomBenchEvidence/Dec20AcceptanceProbe.swift")" && [ -z "$(tree_section rest "$WORK/out-driver/tree.txt")" ] && [ -z "$(tree_section product "$WORK/out-driver/tree.txt")" ]'
reset_repo

E2E_ENV=()
run_bench --out "$WORK/out-badsha" --sha 1111111111111111111111111111111111111111 --port-base "$BASE"
check "待验 SHA 不存在：退出码 2" '[ "$E2E_RC" = 2 ] && file_has "$WORK/e2e.log" "不是本仓库的提交"'

run_bench --out "$WORK/out-range" --sha "$SHA" --port-base 64700
check "--port-base 挤进回环时延探测那一段：退出码 2，不起联测" \
    '[ "$E2E_RC" = 2 ] && file_has "$WORK/e2e.log" "后面 900 个留给回环时延探测" && [ ! -e "$WORK/out-range" ]'

mkdir "$WORK/e2e.lock"
printf '%s %s\n' "$$" "不是本轮的" > "$WORK/e2e.lock/owner"
E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json" MATCHSTICKS_DS_TEST_PORT_WAIT=0)
run_bench --out "$WORK/out-lock" --sha "$SHA" --port-base "$BASE"
E2E_ENV=()
check "互斥锁被别人拿着：退出码 3，不抢占、不结束占用者" \
    '[ "$E2E_RC" = 3 ] && [ -d "$WORK/e2e.lock" ] && [ ! -e "$WORK/out-lock/ports.json" ]'
rm -f "$WORK/e2e.lock/owner"
rmdir "$WORK/e2e.lock"

# 异常中断：联测跑到一半给入口脚本发 INT / TERM，本轮整个会话收掉，锁放开（两种都是退出码 130，沿用原来的约定）。
# 入口脚本要在作业控制下起：非交互 shell 用 & 起的作业会把 INT 设成忽略，子进程改不回来
for signal in INT TERM; do
    set +e
    set -m
    bash "$WORK/fixtures/launcher.sh" "$REPO" /usr/bin/env \
        PATH="$WORK/bin:$REAL_PATH" MATCHSTICKS_DS_ROOM_BENCH_LOCK_DIR="$WORK/e2e.lock" \
        ROOM_BENCH_TEST_BIN="$WORK/bin" ROOM_BENCH_TEST_SWIFT_LOG="$WORK/swift.log" ROOM_BENCH_STUB_MODE=hang \
        ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json" bash scripts/room-bench.sh \
        --out "$WORK/out-$signal" --sha "$SHA" --port-base "$BASE" > "$WORK/e2e-$signal.log" 2>&1 &
    set +m
    set -e
    SCRIPT_PID=$!
    wait_until 10 sleepers_count_is 2 || bad "中断用例：桩编排器没有起够两个子进程"
    kill -"$signal" "$SCRIPT_PID"
    E2E_RC=0
    wait_bounded 30 "$SCRIPT_PID" || E2E_RC=$?
    if [ "$E2E_RC" = 124 ]; then
        # 30 秒没退：信号多半被继承忽略了（#624）。记一条失败，再用 TERM 收掉它——TERM 不在后台作业
        # 忽略之列——让后面的断言照常去查，不让整趟测试挂在这里
        bad "被 ${signal} 打断：30 秒内没有退出，信号多半被继承忽略了"
        kill -TERM "$SCRIPT_PID" 2>/dev/null || true
        wait_until 10 not_running "$SCRIPT_PID" || { kill -KILL "$SCRIPT_PID" 2>/dev/null || true; }
        E2E_RC=""
    fi
    check "被 ${signal} 打断：退出码 130" '[ "$E2E_RC" = 130 ]' \
        'printf "（实际退出码 %s；日志末尾：%s）" "$E2E_RC" "$(tail -3 "$WORK/e2e-$signal.log" | tr "\\n" " ")"'
    check "被 ${signal} 打断：编排器与子进程都没了，锁已放开" 'eventually_nothing_left && [ ! -e "$WORK/e2e.lock" ]'
    check "被 ${signal} 打断：收尾说明写的是「没有跑完」" 'file_has "$WORK/e2e-$signal.log" "没有跑完"'
    check "旁观者还在" 'running "$SPECTATOR"'
done

# 入口脚本自己被 kill -9：EXIT trap 都没跑到，收尾函数没人调、锁也没人放。
# 占位进程读到管道的 EOF，等编排器一退就把会话里剩下的收掉、自己退；陈旧的锁由下一轮认出来
set +e
bash "$WORK/fixtures/launcher.sh" "$REPO" /usr/bin/env \
    PATH="$WORK/bin:$REAL_PATH" MATCHSTICKS_DS_ROOM_BENCH_LOCK_DIR="$WORK/e2e.lock" \
    ROOM_BENCH_TEST_BIN="$WORK/bin" ROOM_BENCH_TEST_SWIFT_LOG="$WORK/swift.log" ROOM_BENCH_STUB_MODE=linger \
    ROOM_BENCH_STUB_GATE="$WORK/gate" ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json" bash scripts/room-bench.sh \
    --out "$WORK/out-killed" --sha "$SHA" --port-base "$BASE" > "$WORK/e2e-killed.log" 2>&1 &
SCRIPT_PID=$!
set -e
wait_until 10 sleepers_count_is 2 || bad "kill -9 用例：桩编排器没有起够两个子进程"
# 占位进程的命令行里也带着桩编排器的路径，所以按「命令行以 bash …/orchestrator.sh 开头」精确找桩
ORCH_PID="$(pgrep -f -- "^bash $WORK/fixtures/orchestrator.sh" | head -1)"
LEADER_PID="$(ps -o ppid= -p "$ORCH_PID" | tr -d ' ')"
kill -KILL "$SCRIPT_PID"
wait "$SCRIPT_PID" 2>/dev/null || true
check "入口脚本被 kill -9 之后：锁还挂着、编排器和两个孤儿都还在" \
    '[ -d "$WORK/e2e.lock" ] && sleepers_count_is 2 && running "$ORCH_PID" && running "$LEADER_PID"'
: > "$WORK/gate"
check "编排器一退，占位进程自己把会话收干净、自己退出" 'eventually_nothing_left && wait_until 10 not_running "$LEADER_PID"'
check "收尾说明写在日志里：入口脚本已经不在" 'file_has "$WORK/e2e-killed.log" "入口脚本已经不在"'
E2E_ENV=(ROOM_BENCH_STUB_MODE=ok ROOM_BENCH_STUB_PORTS="$WORK/plan-e2e.json")
run_bench --out "$WORK/out-after-kill" --sha "$SHA" --port-base "$BASE"
E2E_ENV=()
check "下一轮认出陈旧的锁（持有者已经不在）：照常跑完，退出码 0" '[ "$E2E_RC" = 0 ] && [ ! -e "$WORK/e2e.lock" ]' \
    'printf "（实际退出码 %s；日志：%s）" "$E2E_RC" "$(tail -5 "$WORK/e2e.log" | tr "\\n" " ")"'

E2E_ENV=()
EXTRA_PATH="$WORK/nopython"
run_bench --out "$WORK/out-nopython" --sha "$SHA" --port-base "$BASE"
EXTRA_PATH=""
check "没有 python3：开跑之前就停，退出码 2" '[ "$E2E_RC" = 2 ] && file_has "$WORK/e2e.log" "需要 python3"' \
    'printf "（实际退出码 %s；日志：%s）" "$E2E_RC" "$(head -5 "$WORK/e2e.log" | tr "\\n" " ")"'

EXTRA_PATH="$WORK/nolsof"
run_bench --out "$WORK/out-nolsof" --sha "$SHA" --port-base "$BASE"
EXTRA_PATH=""
check "没有 lsof：开跑之前就停，退出码 2" '[ "$E2E_RC" = 2 ] && file_has "$WORK/e2e.log" "需要 lsof"' \
    'printf "（实际退出码 %s；日志：%s）" "$E2E_RC" "$(head -5 "$WORK/e2e.log" | tr "\\n" " ")"'

check "跑完所有用例，没有留下夹具进程" '! fixtures_left' 'pgrep -fl -- "$WORK/" | cut -c1-200'
check "跑完所有用例，TMPDIR 里没有留下本轮的运行目录（放行用的管道、编排器的退出码）" '[ -z "$(ls -A "$TMPDIR" 2>/dev/null)" ]' 'ls -la "$TMPDIR"'
check "旁观者从头到尾没被碰" 'running "$SPECTATOR"'

echo
if [ "$FAIL" -gt 0 ]; then
    echo "room-bench.sh 回归有 ${FAIL} 项失败"
    exit 1
fi
echo "room-bench.sh 回归全部通过"
matchsticks_exit_guard_finish
