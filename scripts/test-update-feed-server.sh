#!/bin/bash
# 本地升级源（scripts/update-feed-server.py）的端口契约回归：启动即按候选顺序绑定，绑定成功才算选定，
# 并把选中的端口写入 port-file——两个升级源同时启动绝不会拿到同一个端口。
# 背景：test-update.sh 过去在「查端口空闲 → 三次构建约 1 分钟 → 才绑定」之间留有间隙，并行会话
# 会同时选中 8123，后绑定的一方以 Errno 48 失败。
# 可由 validate-all.sh 自动发现；只用临时申请的回环端口，不触碰 8123–8180，不启动 App。
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
ROOT="$PWD"
SERVER="$ROOT/scripts/update-feed-server.py"
mkdir -p "$ROOT/.build"
WORK="$(mktemp -d "$ROOT/.build/feed-server-tests.XXXXXX")"
PIDS=""
cleanup() {
    for pid in $PIDS; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in $PIDS; do wait "$pid" 2>/dev/null || true; done
    rm -rf "$WORK"
}
matchsticks_exit_guard_install cleanup
PASS=0
FAIL=0
ok() { echo "  ✓ $1"; PASS=$((PASS + 1)); }
bad() { echo "  ✗ $1"; FAIL=$((FAIL + 1)); }

free_ports() { # $1=数量：向系统临时申请 n 个空闲回环端口（申请后立即释放）
    python3 - "$1" <<'PY'
import socket
import sys

sockets = []
for _ in range(int(sys.argv[1])):
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    sockets.append(sock)
print(" ".join(str(sock.getsockname()[1]) for sock in sockets))
for sock in sockets:
    sock.close()
PY
}
can_bind() { # $1=端口：此刻能否像升级源一样绑定（同样设置 SO_REUSEADDR，不把 TIME_WAIT 误判为占用）
    python3 -c '
import socket
import sys

sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    sock.bind(("127.0.0.1", int(sys.argv[1])))
except OSError:
    sys.exit(1)
' "$1"
}
listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | tail -n +2; }
hold_port() { # $1=端口：占位监听，模拟另一个会话的升级源
    python3 -c '
import socket
import sys
import time

sock = socket.socket()
sock.bind(("127.0.0.1", int(sys.argv[1])))
sock.listen(1)
print("held", flush=True)
while True:
    time.sleep(60)
' "$1" &
    PIDS="$PIDS $!"
    local i=0
    while [ "$i" -lt 50 ]; do
        [ -n "$(listening "$1")" ] && return 0
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
start_source() { # $1=候选端口（逗号分隔） $2=port-file；设置 SRC_PID
    python3 "$SERVER" --candidates "$1" --port-file "$2" --web "$WORK/web" --requests "$WORK/requests.log" &
    SRC_PID=$!
    PIDS="$PIDS $SRC_PID"
}
wait_port_file() { # $1=port-file $2=pid：最多 5 秒；成功时输出选中的端口
    local i=0
    while [ "$i" -lt 50 ]; do
        if [ -s "$1" ]; then
            tr -d '[:space:]' < "$1"
            return 0
        fi
        kill -0 "$2" 2>/dev/null || return 1
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
wait_exit_code() { # $1=pid $2=最长秒：退出码写入 EXIT_CODE（超时为 timeout）。必须在主 shell 调用：
    local i=0 limit=$(( $2 * 10 ))  # 命令替换的子 shell 不是该进程的父进程，wait 拿不到真实退出码
    EXIT_CODE="timeout"
    while [ "$i" -lt "$limit" ]; do
        if ! kill -0 "$1" 2>/dev/null; then
            wait "$1" 2>/dev/null
            EXIT_CODE=$?
            return 0
        fi
        sleep 0.1
        i=$((i + 1))
    done
    return 1
}
stop_source() { # $1=pid：正常停止并等待退出
    kill -TERM "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
}

[ -f "$SERVER" ] || echo "（scripts/update-feed-server.py 尚不存在——以下用例应全部失败）"
mkdir -p "$WORK/web"
printf 'hello\n' > "$WORK/web/hello.txt"

echo "== 升级源：启动即绑定首个空闲候选 =="
FIRST_PID=""
FIRST_PORT=""
FIRST_RESULT=""
for attempt in 1 2 3; do
    set -- $(free_ports 3)
    F1=$1; F2=$2; F3=$3
    rm -f "$WORK/first.port"
    start_source "$F1,$F2,$F3" "$WORK/first.port"
    GOT="$(wait_port_file "$WORK/first.port" "$SRC_PID")" || GOT=""
    if [ "$GOT" = "$F1" ]; then
        FIRST_PID=$SRC_PID; FIRST_PORT=$GOT; FIRST_RESULT=yes
        break
    fi
    stop_source "$SRC_PID"
    can_bind "$F1" || continue   # 端口在申请与启动之间被别的进程拿走：换一组重试
    FIRST_RESULT=no
    break
done
if [ "$FIRST_RESULT" = yes ]; then
    ok "启动后 5 秒内绑定首个空闲候选 $FIRST_PORT 并写入 port-file"
    if [ -n "$(lsof -nP -a -p "$FIRST_PID" -iTCP:"$FIRST_PORT" -sTCP:LISTEN 2>/dev/null | tail -n +2)" ]; then
        ok "选中的端口由升级源进程本身监听（绑定即占位）"
    else
        bad "port-file 报告了端口，但升级源进程没有在监听它"
    fi
    BODY="$(curl -fsS --max-time 3 "http://127.0.0.1:${FIRST_PORT}/hello.txt" 2>/dev/null)"
    if [ "$BODY" = "hello" ]; then ok "按 web 目录提供文件"; else bad "未能通过选中的端口取到 web/hello.txt"; fi
    if grep -q "^GET /hello.txt " "$WORK/requests.log" 2>/dev/null; then
        ok "请求头写入 requests 日志（凭据零泄漏断言依赖它）"
    else
        bad "requests 日志未记录 GET /hello.txt"
    fi
else
    bad "升级源未能在 5 秒内绑定首个空闲候选并写入 port-file"
fi

echo "== 并行会话：同一组候选端口启动第二个升级源 =="
SECOND_PID=""
SECOND_PORT=""
if [ "$FIRST_RESULT" = yes ]; then
    rm -f "$WORK/second.port"
    start_source "$F1,$F2,$F3" "$WORK/second.port"
    SECOND_PORT="$(wait_port_file "$WORK/second.port" "$SRC_PID")" || SECOND_PORT=""
    SECOND_PID=$SRC_PID
    if [ -n "$SECOND_PORT" ] && [ "$SECOND_PORT" != "$FIRST_PORT" ]; then
        ok "第二个升级源拿到的是不同端口（${FIRST_PORT} 与 ${SECOND_PORT}），不再双双撞同一个端口"
    else
        bad "第二个升级源拿到了相同端口或启动失败（first=${FIRST_PORT} second=${SECOND_PORT}）"
    fi
    if [ -n "$SECOND_PORT" ] && [ "$(curl -fsS --max-time 3 "http://127.0.0.1:${SECOND_PORT}/hello.txt" 2>/dev/null)" = "hello" ]; then
        ok "两个升级源同时在各自端口上提供服务"
    else
        bad "第二个升级源未能在自己的端口上提供文件"
    fi
else
    bad "首个升级源未启动，无法验证并行会话"
fi

echo "== 被占用的候选被顺延 =="
HELD_PORT=""
SKIP_RESULT=""
for attempt in 1 2 3; do
    set -- $(free_ports 2)
    Q=$1; R=$2
    if ! hold_port "$Q"; then SKIP_RESULT=fixture; break; fi
    HELD_PORT=$Q
    rm -f "$WORK/skip.port"
    start_source "$Q,$R" "$WORK/skip.port"
    GOT="$(wait_port_file "$WORK/skip.port" "$SRC_PID")" || GOT=""
    stop_source "$SRC_PID"
    if [ "$GOT" = "$R" ]; then SKIP_RESULT=yes; break; fi
    can_bind "$R" || continue
    SKIP_RESULT=no
    break
done
case "$SKIP_RESULT" in
    yes) ok "候选 ${HELD_PORT} 已被别的进程占用时顺延到 ${R}，不抢占" ;;
    fixture) bad "测试夹具未能占住临时端口" ;;
    *) bad "被占用的候选没有被顺延（期望 ${R:-未知}）" ;;
esac

echo "== 全部候选被占用 =="
if [ "$SKIP_RESULT" = yes ]; then
    rm -f "$WORK/all.port"
    start_source "$HELD_PORT" "$WORK/all.port"
    wait_exit_code "$SRC_PID" 5 || true
    CODE="$EXIT_CODE"
    if [ "$CODE" = "3" ]; then ok "全部候选被占用时以退出码 3 结束"; else bad "全部候选被占用时的退出码为 ${CODE}（应为 3）"; fi
    if [ ! -e "$WORK/all.port" ]; then ok "未写出 port-file（不会让调用方误以为已选定端口）"; else bad "失败时仍写出了 port-file"; fi
else
    bad "缺少被占用的端口夹具，无法验证全部候选被占用"
fi

echo "== 停止后释放端口 =="
if [ "$FIRST_RESULT" = yes ]; then
    stop_source "$FIRST_PID"
    if [ -z "$(listening "$FIRST_PORT")" ] && can_bind "$FIRST_PORT"; then
        ok "升级源停止后端口 ${FIRST_PORT} 的监听已消失，可立即重新绑定"
    else
        bad "升级源停止后端口 ${FIRST_PORT} 仍被监听或不可绑定"
    fi
else
    bad "首个升级源未启动，无法验证端口释放"
fi

echo
echo "结果：$PASS 通过 / $FAIL 失败"
if [ "$FAIL" -eq 0 ]; then
    echo "✅ 本地升级源启动即绑定候选端口，并行会话不会拿到同一个端口"
else
    echo "❌ 本地升级源端口契约未满足"
    exit 1
fi
matchsticks_exit_guard_finish
