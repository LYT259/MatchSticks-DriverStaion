#!/bin/bash
# scripts/room-bench.sh — 联机练习房间第 5 步 5A：本机多实例模拟器联测（docs/bench-checklist.md 第 2P 节 2P-1）。
#
# 起一份编排器、4 个互相隔离的 DS 实例和各自的 MatchSticksDriverStaionSim（真实进程、真实的 UDP / TCP 回环链路），
# 按 2P-1 逐项落检查，把原始证据写进指定目录，最后复核进程与端口都已经释放。
#
# 不进 validate-all.sh：文件名不以 test- 开头，不会被自动发现。这是按需运行的台架驱动，不是合入门禁——
# 一轮十分钟上下，依赖真实时间。机器人链路与房间端口都取自一段隔离端口段（默认 21400 起），
# 不占正式端口 1110 / 1150 / 1740 / 19795，可以和别的会话的验证并行。
# 全程无窗口、无声音：实例是不带界面的后台进程，模拟器关掉了摄像头通道；静音与落屏两个变量照常导出。
#
# 待验版本：从当前工作目录构建。产品文件（Sources/、app/、Package.swift、Package.resolved）的实际内容必须与待验 SHA
# 一致——暂存、未暂存、未跟踪、删除、重命名都算，有差异就停，不去清理工作目录。测试驱动自己（Package.swift 里
# DSCoreRoomBench 依赖的 Tests/DSCoreRoomBench 与 Tests/DSCoreRoomBenchEvidence，加上本脚本和它 source 的
# scripts/port-lock.sh、scripts/exit-guard.sh）可以有差异，单独记进 tree.txt。范围写在 ROOM_BENCH_PRODUCT_PATHS / ROOM_BENCH_DRIVER_PATHS，
# scripts/test-room-bench.sh 对照 Package.swift 核对。git 核对不了时（git 出错，文件被标记成 assume-unchanged 或
# skip-worktree）不下「一致」的结论，停下并说明原因。
#
# 进程归属：编排器和它拉起的全部子进程放在本轮专用的会话（session）里。Foundation 的 Process.run 会把每个
# 子进程放进它自己的进程组，按进程组找会漏掉实例和模拟器；会话它们离不开（子进程自己就是组长，调不了 setsid）。
# 编排器退出后仍在会话里的才是本轮的遗留，逐个核对会话号再结束；不看命令行里的路径，也不按进程名找。
# 别的会话的进程、看日志的程序都不会被碰到。占位进程守在会话首进程的位置上：入口脚本自己没了的时候，
# 编排器跑完留下的由它收掉（编排器自己卡死不退的收不了）。
#
# 用法：scripts/room-bench.sh --out <证据目录> [--sha <待验 SHA>] [--port-base <起始端口>] [--clean-rounds <局数>]
# 内部用法：--reap-session <会话号>，只由占位进程在上面说的那种情况下调用，不要手工用
# 环境：
#   DEVELOPER_DIR                        macOS 上完整 Xcode 的路径（未设时默认 /Applications/Xcode.app）
#   MATCHSTICKS_DS_TEST_PORT_WAIT        另一份 room-bench 正在跑时最多等待的秒数（默认 0 = 冲突即退出）。不得强杀他人进程。
#   MATCHSTICKS_DS_ROOM_BENCH_LOCK_DIR   测试专用：换一把互斥锁（scripts/test-room-bench.sh 用），平时不用设。
# 证据目录必须是新的或空的：不覆盖旧证据。
# 退出码：0 只在编排器通过、本轮没有遗留进程、ports.json 里的 14 个规划端口都复核过且已释放时给出。
# 被 source 时（scripts/test-room-bench.sh）只加载函数，不执行主流程。
set -euo pipefail
# 按 room-bench.sh 自己的位置定位，不用 $0：被别的脚本 source 时 $0 是那个脚本，它可能已经 cd 走了
ROOM_BENCH_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source scripts/port-lock.sh
source scripts/exit-guard.sh

# 编排器规划的端口表：房间 1 个、链路中继 1 个、每个实例 3 个 × 4 个实例（Tests/DSCoreRoomBench 的 planPorts）
ROOM_BENCH_EXPECTED_INSTANCES=4
ROOM_BENCH_EXPECTED_PORTS=$((2 + 3 * ROOM_BENCH_EXPECTED_INSTANCES))
# 编排器在 port-base + 900 起另取一个端口量回环时延。那是个 UInt16 加法，超过 64635 就直接崩（实测退出码 133），
# 而 --port-base 会被原样传进去，所以在这里就拦下
ROOM_BENCH_PORT_BASE_MAX=$((65535 - 900))
# 向遗留进程发 TERM 之后最多等几秒再发 KILL
ROOM_BENCH_TERM_SECONDS=5
ROOM_BENCH_KILL_SECONDS=10
# 起完占位进程之后，最多核对多少轮「会话建好了没有」（每轮 0.05 秒加一两次 python）。平时一两轮就好，
# 留这么多余量是给高负载下的解释器启动。占位进程已经退了的，第一轮就跳出。测试会把它调成 0
ROOM_BENCH_START_CHECKS=200
# 产品与构建配置的范围；测试驱动的范围。两边不许重叠，room_bench_tree_diffs 开头会核对。
# 驱动范围 = Package.swift 里 DSCoreRoomBench 及它依赖的 target 的目录（DSCore、DSCoreFFI 在 Sources/ 下，算产品文件），
# 加上本脚本和它 source 的 scripts/port-lock.sh、scripts/exit-guard.sh。Tests/DSCoreRoomBenchEvidence 是 DSCoreRoomBench 的依赖（#375）
ROOM_BENCH_PRODUCT_PATHS=(Sources app Package.swift Package.resolved)
ROOM_BENCH_DRIVER_PATHS=(Tests/DSCoreRoomBench Tests/DSCoreRoomBenchEvidence scripts/room-bench.sh scripts/port-lock.sh scripts/exit-guard.sh)
# 本轮的状态：证据目录、起始端口、本轮会话，以及收尾时读的结果
# （ROOM_BENCH_SCRIPT 在文件开头算好：本脚本的绝对路径，占位进程回头要以 --reap-session 调它）
ROOM_BENCH_OUT=""
ROOM_BENCH_PORT_BASE="21400"
ROOM_BENCH_LEADER=""
ROOM_BENCH_LEADER_START=""
ROOM_BENCH_LEADER_START_EPOCH=""
ROOM_BENCH_RUN_DIR=""
ROOM_BENCH_RC=""
ROOM_BENCH_LEFTOVER=""
ROOM_BENCH_RECHECKED=""
ROOM_BENCH_PRODUCT_DIFF=""
ROOM_BENCH_DRIVER_DIFF=""

# 进程的启动时间；进程已经不在时输出空。PID 会被重用，光看进程号认不出「还是不是刚才那个」
room_bench_start_time() { # $1=pid
    ps -p "$1" -o lstart= 2>/dev/null | sed 's/^ *//' || true
}

# 每个进程一行「pid ppid 启动时间 命令」，给人看的
room_bench_describe() { # 其余参数=pid
    local list
    [ "$#" -gt 0 ] || return 0
    list="$(printf '%s,' "$@")"
    ps -ww -o pid=,ppid=,lstart=,command= -p "${list%,}" 2>/dev/null || true
}

# 进程 $1 所在会话的会话号；进程不在了、或者不是本用户的进程时输出空
room_bench_session_id() { # $1=pid
    python3 -c 'import os, sys
try:
    print(os.getsid(int(sys.argv[1])))
except (OSError, ValueError):
    pass' "$1" 2>/dev/null
}

# 启动时间（room_bench_start_time 的那种写法）换成 epoch 秒；认不出来输出空
room_bench_start_epoch() { # $1=启动时间
    python3 -c 'import sys, time
try:
    print(int(time.mktime(time.strptime(sys.argv[1].strip(), "%a %b %d %H:%M:%S %Y"))))
except ValueError:
    pass' "$1" 2>/dev/null
}

# 会话 $1 里的进程号，每行一个；不列 $2，也不列 $3 的直接子进程（$3 可空）。
# $4 是这个会话建立的时刻（epoch 秒，可空）：给了就不列比它早启动的进程。会话号就是首进程的进程号，
# 首进程早已退出的旧会话还留着原来的号，万一和本轮的号撞上，那里面的进程都比本轮开始得早。
# ps 列的是全机进程，别的用户的进程 getsid 会报 EPERM，跳过。列不出来时返回非零：调用方不许把它当成「没有」
room_bench_session_members() { # $1=会话号 $2=不列的进程号 $3=它的直接子进程也不列（可空） $4=会话建立时刻
    LC_ALL=C ps -axo pid=,ppid=,lstart= | python3 -c '
import os
import sys
import time

session, skip, skip_children = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3] or 0)
floor = float(sys.argv[4]) if sys.argv[4] else None
for line in sys.stdin:
    fields = line.split(None, 2)
    if len(fields) != 3 or not fields[0].isdigit() or not fields[1].isdigit():
        continue
    pid, parent = int(fields[0]), int(fields[1])
    if pid == skip or parent == skip_children:
        continue
    if floor is not None:
        try:
            started = time.mktime(time.strptime(fields[2].strip(), "%a %b %d %H:%M:%S %Y"))
        except ValueError:
            continue
        if started < floor - 2:
            continue
    try:
        if os.getsid(pid) == session:
            print(pid)
    except OSError:
        pass
' "$1" "$2" "${3:-0}" "${4:-}"
}

# 当前时刻，毫秒。等待用计时而不是数次数：每一轮扫描本身要花几十毫秒，数次数就不准了
room_bench_now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }

# 给会话 $1 里的这几个进程发 $2 信号：此刻还在这个会话里的才发。进程号被重用给了别的进程时，会话号对不上
room_bench_signal() { # $1=会话号 $2=信号 其余参数=进程号
    local session="$1" signal="$2" pid
    shift 2
    for pid in "$@"; do
        [ "$(room_bench_session_id "$pid")" = "$session" ] && kill "-${signal}" "$pid" 2>/dev/null || true
    done
}

# 结束会话 $1 里除 $2（及 $3 的直接子进程）之外、不早于 $4 启动的进程（$3、$4 可空）：先 TERM，
# 等 ROOM_BENCH_TERM_SECONDS 秒，仍在的再 KILL，再等 ROOM_BENCH_KILL_SECONDS 秒。明细写进 ROOM_BENCH_LEFTOVER。
# 返回 0 = 会话里没有别的进程；1 = 有，已经结束；2 = 收不掉，原因见 stderr；
# 3 = 一开始就列不出会话里的进程：没有发任何信号（调用方别把占位进程放走，下次还能再试）
room_bench_session_terminate() { # $1=会话号 $2=不列的进程号 $3=它的直接子进程也不列（可空） $4=会话建立时刻 其余参数=说明
    local session="$1" skip="$2" skip_children="${3:-0}" floor="${4:-}" members deadline pid
    shift 4
    ROOM_BENCH_LEFTOVER=""
    if ! members="$(room_bench_session_members "$session" "$skip" "$skip_children" "$floor")"; then
        echo "room-bench.sh: 列不出本轮会话（${session}）里的进程：没有发任何信号，也下不了「没有遗留」的结论" >&2
        return 3
    fi
    [ -n "$members" ] || return 0
    ROOM_BENCH_LEFTOVER="$(room_bench_describe $members)"
    echo "room-bench.sh: $*，逐个结束它们：" >&2
    echo "${ROOM_BENCH_LEFTOVER}" >&2
    room_bench_signal "$session" TERM $members
    deadline=$(( $(room_bench_now_ms) + ROOM_BENCH_TERM_SECONDS * 1000 ))
    while [ "$(room_bench_now_ms)" -lt "$deadline" ] && [ -n "$(room_bench_session_members "$session" "$skip" "$skip_children" "$floor" || true)" ]; do
        sleep 0.1
    done
    if ! members="$(room_bench_session_members "$session" "$skip" "$skip_children" "$floor")"; then
        echo "room-bench.sh: 列不出本轮会话（${session}）里的进程，收不收得干净确认不了" >&2
        return 2
    fi
    [ -n "$members" ] || return 1
    echo "room-bench.sh: TERM 之后 ${ROOM_BENCH_TERM_SECONDS} 秒仍有没退的，改发 KILL：" >&2
    room_bench_describe $members >&2
    room_bench_signal "$session" KILL $members
    deadline=$(( $(room_bench_now_ms) + ROOM_BENCH_KILL_SECONDS * 1000 ))
    while [ "$(room_bench_now_ms)" -lt "$deadline" ] && [ -n "$(room_bench_session_members "$session" "$skip" "$skip_children" "$floor" || true)" ]; do
        sleep 0.1
    done
    if ! members="$(room_bench_session_members "$session" "$skip" "$skip_children" "$floor")"; then
        echo "room-bench.sh: KILL 之后列不出本轮会话（${session}）里的进程，收没收干净确认不了" >&2
        return 2
    fi
    if [ -n "$members" ]; then
        echo "room-bench.sh: KILL 之后这个会话里还有进程没退：" >&2
        room_bench_describe $members >&2
        return 2
    fi
    return 1
}

room_bench_run_start() { # 其余参数=编排器命令行。编排器与它拉起的子进程进一个新的会话
    local waited=0 ours=""
    ROOM_BENCH_RC=""
    ROOM_BENCH_LEADER_START=""
    ROOM_BENCH_LEADER_START_EPOCH=""
    ROOM_BENCH_RUN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-room-bench.XXXXXX")"
    # 9 号描述符通着一个命名管道，是「入口脚本还在」的凭证。占位进程等在管道的读端上（3 号）：
    # 入口脚本收尾时写一行放行；入口脚本自己没了（连 EXIT trap 都没跑到），它读到 EOF，把会话收干净再退。
    # 先读写都打开，open 才不会卡在等对端上。
    mkfifo "${ROOM_BENCH_RUN_DIR}/park"
    exec 9<> "${ROOM_BENCH_RUN_DIR}/park"
    # 新会话由 python 的 setsid 建，再 exec 成下面这段 bash：占位进程的进程号就是会话号，收尾之前它一直在，
    # 这个号不会被重用。setsid 只对不是组长的进程成立，所以这里不能开着作业控制（room_bench_main 里关掉了）。
    # 占位进程里不另起任何辅助进程：会话里除它之外，都是编排器这一轮拉的。
    python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' bash -c '
        exec 9>&- 3< "$2"
        file="$1"; script="$3"; shift 3
        "$@" 3<&-; printf "%s\n" "$?" > "$file"
        if IFS= read -r _ <&3; then exit 0; fi
        rm -rf -- "${file%/*}"
        # 收尾交给另一个会话里的进程去做（fork + setsid + exec）：收尾的人不在被收的会话里，
        # 它列成员时起的 ps / python3 才不会被数成「还有进程没退」
        exec python3 -c "import os, sys
pid = os.fork()
if pid == 0:
    os.setsid()
    os.execvp(sys.argv[1], sys.argv[1:])
os.waitpid(pid, 0)
sys.exit(0)" bash "$script" --reap-session "$$"' room-bench \
        "${ROOM_BENCH_RUN_DIR}/exitcode" "${ROOM_BENCH_RUN_DIR}/park" "${ROOM_BENCH_SCRIPT}" "$@" < /dev/null &
    ROOM_BENCH_LEADER=$!
    # 会话是子进程里 setsid 建的，刚 fork 完可能还没生效，等一下再核对
    while [ "$waited" -lt "$ROOM_BENCH_START_CHECKS" ]; do
        ROOM_BENCH_LEADER_START="$(room_bench_start_time "$ROOM_BENCH_LEADER")"
        # 占位进程已经不在（setsid 被拒、python 报错退了）：不用再等
        [ -n "$ROOM_BENCH_LEADER_START" ] || break
        [ "$(room_bench_session_id "$ROOM_BENCH_LEADER")" = "$ROOM_BENCH_LEADER" ] && break
        sleep 0.05
        waited=$((waited + 1))
    done
    if [ -z "$ROOM_BENCH_LEADER_START" ] || [ "$(room_bench_session_id "$ROOM_BENCH_LEADER")" != "$ROOM_BENCH_LEADER" ]; then
        exec 9>&-
        # 先停住再核对：停住的进程不会再往下走，核对完再杀就不会有「刚起了编排器」的空档。
        # 会话其实已经建好了的，里面可能已经有编排器拉起的进程，一并收掉
        kill -STOP "$ROOM_BENCH_LEADER" 2>/dev/null || true
        [ "$(room_bench_session_id "$ROOM_BENCH_LEADER")" != "$ROOM_BENCH_LEADER" ] || ours=1
        kill -KILL "$ROOM_BENCH_LEADER" 2>/dev/null || true
        wait "$ROOM_BENCH_LEADER" 2>/dev/null || true
        if [ -n "$ours" ]; then
            room_bench_session_terminate "$ROOM_BENCH_LEADER" 0 0 "$(room_bench_start_epoch "$ROOM_BENCH_LEADER_START")" \
                "专用会话没核对上，收掉本轮会话里已经起来的进程" || true
            ROOM_BENCH_LEFTOVER=""
        fi
        rm -rf -- "$ROOM_BENCH_RUN_DIR"
        ROOM_BENCH_LEADER=""
        ROOM_BENCH_RUN_DIR=""
        echo "room-bench.sh: 没能给编排器建起专用会话，不起联测" >&2
        return 1
    fi
    ROOM_BENCH_LEADER_START_EPOCH="$(room_bench_start_epoch "$ROOM_BENCH_LEADER_START")"
}

room_bench_run_wait() { # 等编排器退出，退出码写进 ROOM_BENCH_RC。占位进程没留下退出码就没了时返回 1
    ROOM_BENCH_RC=""
    while [ ! -s "${ROOM_BENCH_RUN_DIR}/exitcode" ]; do
        [ "$(room_bench_start_time "$ROOM_BENCH_LEADER")" = "$ROOM_BENCH_LEADER_START" ] || return 1
        sleep 0.2
    done
    read -r ROOM_BENCH_RC < "${ROOM_BENCH_RUN_DIR}/exitcode"
}

room_bench_run_stop() { # 收尾：结束本轮会话里的遗留进程，放行并回收占位进程。
    # 返回 0 = 会话里没有别的进程；1 = 有遗留，已经结束，明细在 ROOM_BENCH_LEFTOVER；
    # 2 = 归属确认不了或者收不掉，原因见 stderr。确认不了的进程不去杀。
    local leader="$ROOM_BENCH_LEADER" start="$ROOM_BENCH_LEADER_START" floor="$ROOM_BENCH_LEADER_START_EPOCH" status=0 members waited alive
    ROOM_BENCH_LEFTOVER=""
    ROOM_BENCH_LEADER=""
    [ -n "$leader" ] || return 0
    # 占位进程还在、启动时间也对得上，这个会话才确认是本轮的；否则不发任何信号
    alive="$(room_bench_start_time "$leader")"
    if [ -z "$start" ] || [ "$alive" != "$start" ]; then
        members="$(room_bench_session_members "$leader" "$leader" 0 "$floor" 2>/dev/null || true)"
        echo "room-bench.sh: 本轮的占位进程（pid ${leader}）已经不在，会话 ${leader} 的归属确认不了，不对它发信号。" >&2
        if [ -n "$members" ]; then
            echo "这个会话里还有进程，需要人工确认后再处理：" >&2
            room_bench_describe $members >&2
        fi
        # 占位进程确实不在了，运行目录没有人再用，收走；它还在、只是启动时间对不上的，留着给下次收尾用
        [ -n "$alive" ] || { rm -rf -- "$ROOM_BENCH_RUN_DIR"; ROOM_BENCH_RUN_DIR=""; }
        return 2
    fi
    if [ -n "$ROOM_BENCH_RC" ]; then
        room_bench_session_terminate "$leader" "$leader" 0 "$floor" "编排器退出后本轮还有进程在运行" || status=$?
    else
        room_bench_session_terminate "$leader" "$leader" 0 "$floor" "联测没有跑完，结束本轮会话里的进程" || status=$?
    fi
    # 连会话里的进程都列不出来：占位进程不放走。放走了这个会话就再也没法按归属收；留着，收尾还能再试，
    # 入口脚本退了之后它读到 EOF 也会自己收
    [ "$status" -ne 3 ] || return 2
    # 放行占位进程：它读到这一行就自己退。它退了、被回收之后，这个会话号才可能被重用
    printf 'release\n' >&9
    exec 9>&-
    waited=0
    while [ "$waited" -lt 50 ] && ps -p "$leader" -o pid= >/dev/null 2>&1; do
        sleep 0.1
        waited=$((waited + 1))
    done
    [ "$(room_bench_start_time "$leader")" != "$start" ] || kill -KILL "$leader" 2>/dev/null || true
    wait "$leader" 2>/dev/null || true
    [ -z "$ROOM_BENCH_RUN_DIR" ] || rm -rf -- "$ROOM_BENCH_RUN_DIR"
    ROOM_BENCH_RUN_DIR=""
    members="$(room_bench_session_members "$leader" 0 "$leader" "$floor" 2>/dev/null || true)"
    if [ -n "$members" ]; then
        echo "room-bench.sh: 占位进程退出之后本轮会话里还有进程没退：" >&2
        room_bench_describe $members >&2
        return 2
    fi
    return "$status"
}

# 占位进程发现入口脚本没了的时候走这里（在另一个会话里跑）：把会话 $1 里剩下的进程收掉。
# $1 自己（占位进程）和它的直接子进程（那个等着收尾的 python）不算；会话建立的时刻取占位进程的启动时间
room_bench_reap() { # $1=会话号
    room_bench_session_terminate "$1" "$1" "$1" "$(room_bench_start_epoch "$(room_bench_start_time "$1")")" \
        "入口脚本已经不在，结束本轮会话里剩下的进程" || true
}

# 读编排器落盘的端口表并校验，向 stdout 每行输出「归属<TAB>端口」。紧凑与格式化的 JSON 都走 python3 的 json，
# 不做文本匹配。数量、范围、重复、缺失、类型、未知字段任何一项不对都向 stderr 说明并返回 1；没有 python3 返回 2。
room_bench_ports_read() { # $1=ports.json $2=--port-base
    command -v python3 >/dev/null 2>&1 || { echo "room-bench.sh: 没有 python3，解析不了端口表" >&2; return 2; }
    python3 - "$1" "$2" "$ROOM_BENCH_EXPECTED_INSTANCES" "$ROOM_BENCH_EXPECTED_PORTS" <<'PY'
import json
import sys

path, base, instances_expected, ports_expected = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])


def fail(message):
    sys.stderr.write("room-bench.sh: 端口表 " + path + "：" + message + "\n")
    sys.exit(1)


def object_without_duplicate_keys(pairs):
    table = {}
    for key, value in pairs:
        if key in table:
            fail("不是合法 JSON：键 " + key + " 出现了两次")
        table[key] = value
    return table


try:
    text = open(path, "rb").read().decode("utf-8")
except OSError as error:
    fail("读不到：" + str(error))
except UnicodeDecodeError:
    fail("不是 UTF-8 文本")
try:
    plan = json.loads(text, object_pairs_hook=object_without_duplicate_keys)
except ValueError as error:
    fail("不是合法 JSON：" + str(error))

if type(plan) is not dict:
    fail("顶层不是一个对象：" + json.dumps(plan)[:80])
unknown = sorted(set(plan) - {"room", "relay", "instances", "note"})
if unknown:
    fail("有不认识的顶层字段：" + "、".join(unknown))
for key in ("room", "relay", "instances"):
    if key not in plan:
        fail("缺字段：" + key)
per_instance = plan["instances"]
if type(per_instance) is not dict:
    fail("instances 不是一个对象")
if len(per_instance) != instances_expected:
    fail("实例数是 " + str(len(per_instance)) + " 个，预期 " + str(instances_expected) + " 个")


def port_of(owner, value):
    # 只认 JSON 整数：true 在 python 里算整数、21400.0 是浮点、"21400" 是字符串，都不行
    if type(value) is not int:
        fail(owner + " 的端口不是整数：" + json.dumps(value))
    if not base <= value <= 65535:
        fail(owner + " 的端口 " + str(value) + " 不在 " + str(base) + "–65535 里")
    return value


ports = [("room", port_of("room", plan["room"])), ("relay", port_of("relay", plan["relay"]))]
for identifier in sorted(per_instance):
    entry = per_instance[identifier]
    if type(entry) is not dict:
        fail("实例 " + identifier + " 的端口不是一个对象")
    unknown = sorted(set(entry) - {"control", "response", "tcp"})
    if unknown:
        fail("实例 " + identifier + " 有不认识的端口角色：" + "、".join(unknown))
    for role in ("control", "response", "tcp"):
        if role not in entry:
            fail("实例 " + identifier + " 缺端口：" + role)
        ports.append((identifier + "." + role, port_of(identifier + "." + role, entry[role])))
if len(ports) != ports_expected:
    fail("端口数是 " + str(len(ports)) + " 个，预期 " + str(ports_expected) + " 个")
numbers = [number for _, number in ports]
shared = sorted({number for number in numbers if numbers.count(number) > 1})
if shared:
    fail("端口重复：" + "；".join(
        str(number) + " = " + "、".join(owner for owner, value in ports if value == number) for number in shared))
for owner, number in ports:
    print(owner + "\t" + str(number))
PY
}

# 独立于编排器自己的复核：规划过的每个端口此刻都不该有进程占着。
# 返回 0 = 全部端口都复核过且都没有进程占着；1 = 有端口仍被占；2 = 复核没有执行（缺工具、端口表读不出来），不能算通过。
room_bench_ports_recheck() { # $1=ports.json $2=--port-base $3=结果文件
    local plan port owner holders args=() work held line
    plan="$(room_bench_ports_read "$1" "$2")" || return 2
    command -v lsof >/dev/null 2>&1 || { echo "room-bench.sh: 没有 lsof，端口复核没有执行" >&2; return 2; }
    while IFS=$'\t' read -r owner port; do args+=("-iTCP:${port}" "-iUDP:${port}"); done <<< "$plan"
    [ "${#args[@]}" -gt 0 ] || { echo "room-bench.sh: 端口表里一个端口都没有，端口复核没有执行" >&2; return 2; }
    work="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-room-bench-ports.XXXXXX")"
    # 把入口脚本自己也列进去当对照。lsof 的退出码靠不住：只要有一个选择器没匹配上它就返回 1，
    # 哪怕别的已经列出来了。清单里有入口脚本自己（第二列是它的进程号）的那一行，才说明 lsof 真的跑完了
    set +e
    lsof -nP -w -p "$$" "${args[@]}" > "$work/listing" 2> "$work/stderr"
    set -e
    if ! awk -v control="$$" '$2 == control { found = 1 } END { exit found ? 0 : 1 }' "$work/listing"; then
        echo "room-bench.sh: lsof 没有正常完成，端口复核没有执行：" >&2
        cat "$work/stderr" >&2
        rm -rf -- "$work"
        return 2
    fi
    # 带进程名的行才算有人占着：没有主的套接字（如 TIME_WAIT）行首是空格。只看本地一端
    holders="$(awk -v wanted="$(printf '%s\n' "$plan" | cut -f2 | tr '\n' ',')" '
        BEGIN { count = split(wanted, list, ","); for (i = 1; i <= count; i++) wantedSet[list[i]] = 1 }
        NR == 1 && /^COMMAND/ { next }
        /^ / { next }
        NF >= 9 {
            name = $NF
            if (name ~ /^\([A-Z]+\)$/) name = $(NF - 1)
            sub(/->.*$/, "", name)
            sub(/^.*:/, "", name)
            if (name in wantedSet) print name "\t" $1 "（pid " $2 "）"
        }' "$work/listing")"
    rm -rf -- "$work"
    held=0
    {
        while IFS=$'\t' read -r owner port; do
            line="$(printf '%s\n' "$holders" | awk -F'\t' -v port="$port" '$1 == port { print $2 }' | tr '\n' ' ')"
            if [ -n "$line" ]; then
                echo "端口 ${port}（${owner}）仍被占用：${line}"
                held=$((held + 1))
            else
                echo "端口 ${port}（${owner}）已释放"
            fi
        done <<< "$plan"
    } > "$3"
    cat "$3"
    if [ "$held" -gt 0 ]; then
        echo "room-bench.sh: ${held} / $(printf '%s\n' "$plan" | wc -l | tr -d ' ') 个规划端口仍被占用，复核结果见 $3" >&2
        return 1
    fi
    echo "端口复核：$(printf '%s\n' "$plan" | wc -l | tr -d ' ') 个规划端口都已释放（$3）"
}

# 数组用「、」连成一行，给 tree.txt 的段标题和报错用。不动 IFS：那是全局设置，这个脚本会被别的脚本 source
room_bench_join() { # 其余参数=要连的项
    local item first=1
    for item in "$@"; do
        if [ -n "$first" ]; then first=""; else printf '、'; fi
        printf '%s' "$item"
    done
}

# 工作目录相对待验 SHA 的全部差异，按路径各归一类：产品文件、测试驱动、其余改动，写成三份清单
# （$2.product、$2.driver、$2.rest）。每行「状态<TAB>路径」，按路径排好序；一条记录只出现在一份里、只出现一次。
# 返回 0 = 核对完成；2 = 没能可靠地核对完（git 出错、产品或驱动的文件被标记成 assume-unchanged / skip-worktree、
# 两个范围写重叠了），原因写在 stderr，调用方不许把它当成一致
room_bench_tree_diffs() { # $1=待验 SHA $2=输出文件的前缀
    python3 - "$1" "$2" "${ROOM_BENCH_PRODUCT_PATHS[@]}" -- "${ROOM_BENCH_DRIVER_PATHS[@]}" <<'PY'
import subprocess
import sys

sha, prefix = sys.argv[1], sys.argv[2]
arguments = sys.argv[3:]
split = arguments.index("--")
product_roots, driver_roots = arguments[:split], arguments[split + 1:]
# 列未跟踪文件时，这几个范围不看忽略规则：被 .gitignore 挡住的源文件照样会被编译。
# app/ 不在其中：它的依赖和 Rust 构建产物是被忽略的，成千上万个文件，也不参与编译
ignored_too_roots = [root for root in product_roots if root != "app"] + driver_roots


def fail(message):
    sys.stderr.write("room-bench.sh: " + message + "\n")
    sys.exit(2)


def text(raw):
    return raw.decode("utf-8", "surrogateescape")


def under(path, roots):
    return any(path == root or path.startswith(root + "/") for root in roots)


def shown(path):
    # 空格、中文这些原样写。控制字符、引号、反斜杠照 git 的写法整条加引号转义：一行一条记录，名字里的换行不能把它拆成两行
    if not any(character < " " or character == "\x7f" or character in '"\\' for character in path):
        return path
    escapes = {"\\": "\\\\", '"': '\\"', "\t": "\\t", "\n": "\\n", "\r": "\\r"}
    def escape(character):
        if character in escapes:
            return escapes[character]
        return "\\%03o" % ord(character) if character < " " or character == "\x7f" else character
    return '"' + "".join(escape(character) for character in path) + '"'


def category_of(*paths):
    # 重命名的新旧路径落在不同类里时（比如产品文件被挪进了驱动目录），算最要紧的那一类：产品文件少了必须拦下
    categories = ["product" if under(path, product_roots) else "driver" if under(path, driver_roots) else "rest" for path in paths]
    return "product" if "product" in categories else "driver" if "driver" in categories else "rest"


def git(*arguments):
    # -z：路径原样给、用 NUL 分开。不带 -z 时 git 会给中文、引号这类名字加引号转义，记下来的就对不上磁盘上的名字
    result = subprocess.run(["git"] + list(arguments), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode != 0:
        fail("版本无法确认：git " + arguments[0] + " 没有正常结束（退出码 " + str(result.returncode) + "）："
             + text(result.stderr).strip())
    return [raw for raw in result.stdout.split(b"\0") if raw]


for driver in driver_roots:
    for product in product_roots:
        if under(driver, [product]) or under(product, [driver]):
            fail("版本无法确认：产品文件的范围与测试驱动的范围重叠：" + product + " 与 " + driver)

changes = {"product": set(), "driver": set(), "rest": set()}


def record(category, path, status):
    # 同一条记录只留一次。同一个路径上的两件事各记各的：git rm --cached 过的文件是「索引里删了」加「磁盘上还在」
    changes[category].add((path, status))


# 已跟踪的文件比对的是工作目录的实际内容：暂存、未暂存、删除、重命名都在里面。重命名（R）、复制（C）后面跟着新旧两个路径
records = git("diff", "--no-color", "--name-status", "--find-renames", "-z", sha)
position = 0
while position < len(records):
    status = text(records[position])
    width = 3 if status[:1] in ("R", "C") else 2
    if not status or position + width > len(records):
        fail("版本无法确认：git diff 的输出不是认得的格式：" + repr(records[position:position + width]))
    paths = [text(raw) for raw in records[position + 1:position + width]]
    position += width
    record(category_of(*paths), " -> ".join(shown(path) for path in paths), status)

# 未跟踪的文件记作 ?。先按忽略规则列一遍整棵树（被忽略的目录不进去，.build、node_modules 再大也不花时间），
# 再在不看忽略规则的那几个范围里列一遍
for raw in git("ls-files", "--others", "--exclude-standard", "-z"):
    path = text(raw)
    record(category_of(path), shown(path), "?")
for raw in git("ls-files", "--others", "-z", "--", *ignored_too_roots):
    path = text(raw)
    if path.rpartition("/")[2] != ".DS_Store":  # Finder 在哪个目录都会留 .DS_Store，它不参与编译
        record(category_of(path), shown(path), "?")

# git 被叮嘱过「这些文件没改」（assume-unchanged，标记是小写字母；skip-worktree，标记是 S）时，上面的比对看不见它们的改动。
# 产品文件的改动看不见会放过不一致的树，驱动文件的看不见会漏记，两种都不下结论。
# 输出每条是「标记 空格 路径」；合并冲突没解决的文件带大写 M、会出现三次，不算
hidden = []
for raw in git("ls-files", "-v", "-z", "--", *(product_roots + driver_roots)):
    if raw[1:2] != b" ":
        fail("版本无法确认：git ls-files -v 的输出不是认得的格式：" + repr(raw))
    tag, path = text(raw[:1]), text(raw[2:])
    if tag.islower() or tag == "S":
        hidden.append(tag + "\t" + path)
if hidden:
    fail("版本无法确认：这些产品文件或测试驱动的文件被标记成 assume-unchanged 或 skip-worktree，git 不会报告它们的改动：\n"
         + "\n".join(hidden))

for name in ("product", "driver", "rest"):
    with open(prefix + "." + name, "w", encoding="utf-8", errors="surrogateescape", newline="\n") as handle:
        for path, status in sorted(changes[name]):
            handle.write(status + "\t" + path + "\n")
PY
}

# 把工作目录与待验 SHA 的关系写进 $2：产品文件、测试驱动、其余改动三段。
# 产品文件与待验 SHA 一致返回 0，有差异返回 1（明细在 ROOM_BENCH_PRODUCT_DIFF），核对不了返回 2（原因在 stderr，不写 $2）
room_bench_record_tree() { # $1=待验 SHA $2=tree.txt
    local sha="$1" out="$2" work
    ROOM_BENCH_PRODUCT_DIFF=""
    ROOM_BENCH_DRIVER_DIFF=""
    work="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-room-bench-tree.XXXXXX")" || { echo "room-bench.sh: 版本无法确认：建不出临时目录" >&2; return 2; }
    if ! room_bench_tree_diffs "$sha" "$work/tree"; then
        rm -rf -- "$work"
        return 2
    fi
    {
        echo "待验 SHA：${sha}"
        echo "工作树 HEAD：$(git rev-parse HEAD 2>/dev/null || echo 未知)（分支 $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo 未知)）"
        echo "每行一条记录：「状态<TAB>路径」。状态字母同 git diff --name-status（M 修改、A 新增、D 删除、R 重命名），? 是未跟踪的文件；"
        echo "重命名写成「旧 -> 新」。"
        echo "产品文件相对待验 SHA 的差异（$(room_bench_join "${ROOM_BENCH_PRODUCT_PATHS[@]}")；比对的是工作目录的实际内容，"
        echo "暂存、未暂存、未跟踪、删除、重命名都算，Sources 与两份清单下被 .gitignore 挡住的未跟踪文件也算；空 = 产品文件与待验 SHA 一致）："
        cat "$work/tree.product"
        echo "测试驱动相对待验 SHA 的差异（$(room_bench_join "${ROOM_BENCH_DRIVER_PATHS[@]}")；允许存在，单独记录；未跟踪的文件同上，被 .gitignore 挡住的也算；空 = 一致）："
        cat "$work/tree.driver"
        echo "其余不参与本次构建的改动（仅记录；空 = 没有）："
        cat "$work/tree.rest"
    } > "$out"
    ROOM_BENCH_PRODUCT_DIFF="$(cat "$work/tree.product")"
    ROOM_BENCH_DRIVER_DIFF="$(cat "$work/tree.driver")"
    rm -rf -- "$work"
    [ -z "$ROOM_BENCH_PRODUCT_DIFF" ] || return 1
    return 0
}

cleanup() {
    room_bench_run_stop || true
    # 没跑到收尾就被中断：下不了结论，但把此刻的端口占用情况留下来
    if [ -z "$ROOM_BENCH_RECHECKED" ] && [ -n "$ROOM_BENCH_OUT" ] && [ -f "$ROOM_BENCH_OUT/ports.json" ]; then
        room_bench_ports_recheck "$ROOM_BENCH_OUT/ports.json" "$ROOM_BENCH_PORT_BASE" "$ROOM_BENCH_OUT/port-recheck.txt" >&2 || true
    fi
    matchsticks_test_port_lock_release
}

room_bench_main() {
    local SHA="" CLEAN_ROUNDS="3" tool BIN RC=0 leftover=0 recheck=0 tree_status=0 lock_dir
    # 占位进程靠 setsid 建新会话，组长调不了它；作业控制会给每个后台作业单开进程组，所以这里必须关掉。
    # 只在真正执行主流程时关：被 source 时不动调用方的设置
    set +m
    if [ "${1:-}" = "--reap-session" ]; then
        room_bench_reap "${2:-}"
        exit 0
    fi
    while [ $# -gt 0 ]; do
        case "$1" in
            --out) ROOM_BENCH_OUT="${2:-}"; shift 2 ;;
            --sha) SHA="${2:-}"; shift 2 ;;
            --port-base) ROOM_BENCH_PORT_BASE="${2:-}"; shift 2 ;;
            --clean-rounds) CLEAN_ROUNDS="${2:-}"; shift 2 ;;
            -h|--help) sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
            *) echo "room-bench.sh: 未知参数：${1}（可用：--out、--sha、--port-base、--clean-rounds）" >&2; exit 2 ;;
        esac
    done
    [ -n "${ROOM_BENCH_OUT}" ] || { echo "room-bench.sh: 需要 --out <证据目录>" >&2; exit 2; }
    case "${ROOM_BENCH_PORT_BASE}" in ''|*[!0-9]*) echo "room-bench.sh: --port-base 必须是整数（得到：${ROOM_BENCH_PORT_BASE}）" >&2; exit 2 ;; esac
    case "${CLEAN_ROUNDS}" in ''|*[!0-9]*) echo "room-bench.sh: --clean-rounds 必须是整数（得到：${CLEAN_ROUNDS}）" >&2; exit 2 ;; esac
    if ! { [ "${ROOM_BENCH_PORT_BASE}" -ge 1 ] && [ "${ROOM_BENCH_PORT_BASE}" -le "${ROOM_BENCH_PORT_BASE_MAX}" ]; }; then
        echo "room-bench.sh: --port-base 要在 1 到 ${ROOM_BENCH_PORT_BASE_MAX} 之间，后面 900 个留给回环时延探测（得到：${ROOM_BENCH_PORT_BASE}）" >&2
        exit 2
    fi
    [ -d "$(dirname "${ROOM_BENCH_OUT}")" ] || { echo "room-bench.sh: 证据目录的上级目录不存在：$(dirname "${ROOM_BENCH_OUT}")" >&2; exit 2; }
    ROOM_BENCH_OUT="$(cd "$(dirname "${ROOM_BENCH_OUT}")" && pwd)/$(basename "${ROOM_BENCH_OUT}")"
    # 收尾后的两项复核靠这些工具；缺了开跑也得不到结论，所以一开始就停
    for tool in python3 lsof ps mkfifo; do
        command -v "${tool}" >/dev/null 2>&1 || { echo "room-bench.sh: 需要 ${tool}（给编排器建专用会话、收尾后复核端口都要用），没有就不开跑" >&2; exit 2; }
    done
    if [ -e "${ROOM_BENCH_OUT}" ] && [ -n "$(ls -A "${ROOM_BENCH_OUT}" 2>/dev/null)" ]; then
        echo "room-bench.sh: 证据目录不是空的，不覆盖旧证据：${ROOM_BENCH_OUT}" >&2
        exit 2
    fi
    mkdir -p "${ROOM_BENCH_OUT}"

    if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
      export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
    # 全程静音；本驱动不开窗口，落屏变量照常导出给全部子进程
    export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
    export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin
    PORT_WAIT="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}"

    matchsticks_exit_guard_install cleanup
    trap 'exit 130' INT TERM
    trap 'exit 129' HUP
    # 与别的 room-bench 互斥：端口段固定，两份同时跑会撞端口
    lock_dir="${MATCHSTICKS_DS_ROOM_BENCH_LOCK_DIR:-/tmp/matchsticks-driver-staion-room-bench.lock}"
    matchsticks_test_port_lock_acquire "room-bench.sh" "${lock_dir}"

    echo "== room-bench.sh [$(uname -s)] =="
    [ -n "${SHA}" ] || SHA="$(git rev-parse HEAD 2>/dev/null)" \
        || { echo "room-bench.sh: 版本无法确认：当前目录不是 git 工作树，没有待验的提交" >&2; exit 2; }
    git rev-parse --verify --quiet "${SHA}^{commit}" >/dev/null \
        || { echo "room-bench.sh: ${SHA} 不是本仓库的提交" >&2; exit 2; }

    # 环境与被测的树留证
    {
        sw_vers 2>/dev/null || true
        uname -a
    } > "${ROOM_BENCH_OUT}/host.txt"
    if [ "$(uname -s)" = "Darwin" ]; then
      system_profiler SPDisplaysDataType > "${ROOM_BENCH_OUT}/displays.txt" 2>/dev/null || true
    fi
    room_bench_record_tree "${SHA}" "${ROOM_BENCH_OUT}/tree.txt" || tree_status=$?
    case "${tree_status}" in
        0) echo "产品文件与待验 SHA ${SHA} 一致" ;;
        1)
            echo "room-bench.sh: 工作目录的产品文件（$(room_bench_join "${ROOM_BENCH_PRODUCT_PATHS[@]}")）与待验 SHA ${SHA} 不一致，停下；不会去清理工作目录。差异：" >&2
            printf '%s\n' "$ROOM_BENCH_PRODUCT_DIFF" >&2
            exit 2 ;;
        *) exit 2 ;;
    esac
    [ -z "$ROOM_BENCH_DRIVER_DIFF" ] || echo "测试驱动相对待验 SHA 有差异（允许；已记进 tree.txt）"

    swift build --product MatchSticksDriverStaionSim
    swift build --product DSCoreRoomBench
    BIN="$(swift build --show-bin-path | tail -1)"
    [ -x "${BIN}/MatchSticksDriverStaionSim" ] || { echo "room-bench.sh: 没有产出模拟器" >&2; exit 1; }
    [ -x "${BIN}/DSCoreRoomBench" ] || { echo "room-bench.sh: 没有产出 DSCoreRoomBench" >&2; exit 1; }

    # 编排器与它的子进程在本轮的会话里跑；被中断时 EXIT trap 里的 room_bench_run_stop 负责收
    room_bench_run_start "${BIN}/DSCoreRoomBench" run --out "${ROOM_BENCH_OUT}" --sim "${BIN}/MatchSticksDriverStaionSim" \
        --sha "${SHA}" --port-base "${ROOM_BENCH_PORT_BASE}" --clean-rounds "${CLEAN_ROUNDS}"
    if ! room_bench_run_wait; then
        echo "room-bench.sh: 本轮的占位进程没有留下编排器的退出码就退出了，编排器的结果确认不了" >&2
        RC=1
    else
        RC="${ROOM_BENCH_RC}"
    fi
    room_bench_run_stop || leftover=$?
    ROOM_BENCH_RECHECKED="done"
    if [ -n "$ROOM_BENCH_LEFTOVER" ]; then
        printf '%s\n' "$ROOM_BENCH_LEFTOVER" > "${ROOM_BENCH_OUT}/leftover-processes.txt"
    fi
    if [ -f "${ROOM_BENCH_OUT}/ports.json" ]; then
        room_bench_ports_recheck "${ROOM_BENCH_OUT}/ports.json" "${ROOM_BENCH_PORT_BASE}" "${ROOM_BENCH_OUT}/port-recheck.txt" || recheck=$?
    else
        echo "room-bench.sh: 没有 ports.json，端口复核没有执行" >&2
        recheck=2
    fi

    [ "$leftover" -eq 0 ] || RC=1
    [ "$recheck" -eq 0 ] || RC=1
    echo
    # 摘要里写明白话，不写状态码：「端口复核 0」会被读成「一个端口都没复核」
    case "$leftover" in
        0) leftover_text="没有遗留进程" ;;
        1) leftover_text="有遗留进程，已经结束（明细见 leftover-processes.txt）" ;;
        *) leftover_text="遗留进程的归属确认不了，或者有收不掉的，见上" ;;
    esac
    case "$recheck" in
        0) recheck_text="${ROOM_BENCH_EXPECTED_PORTS} 个规划端口复核过，都已释放（port-recheck.txt）" ;;
        1) recheck_text="有规划端口仍被占用，见 port-recheck.txt" ;;
        *) recheck_text="端口复核没有执行，不能算通过" ;;
    esac
    echo "== room-bench.sh 退出码 ${RC}（编排器退出码 ${ROOM_BENCH_RC:-未知}；遗留进程：${leftover_text}；端口复核：${recheck_text}；证据目录：${ROOM_BENCH_OUT}）=="
    matchsticks_exit_guard_exit "${RC}"
}

[ "${BASH_SOURCE[0]}" != "$0" ] || room_bench_main "$@"
