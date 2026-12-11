# shellcheck shell=bash
# 固定端口测试的机器级互斥锁。调用方负责在 EXIT trap 中执行 release。

MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR=""
MATCHSTICKS_TEST_PORT_LOCK_PID=""
MATCHSTICKS_TEST_PORT_LOCK_TOKEN=""

matchsticks_test_port_lock_read_owner() { # $1=锁目录；结果写入 OBSERVED_PID / OBSERVED_TOKEN
    MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID=""
    MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN=""
    [ -f "$1/owner" ] || return 1
    read -r MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN < "$1/owner" || return 1
    [ -n "$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID" ] && [ -n "$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN" ]
}

matchsticks_test_port_lock_pid_alive() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$1" 2>/dev/null && return 0
    ps -p "$1" -o pid= 2>/dev/null | awk 'NF { found=1 } END { exit found ? 0 : 1 }'
}

matchsticks_test_port_lock_reap() { # $1=锁目录 $2=观察到的 PID $3=观察到的 token
    local lock_dir="$1" observed_pid="$2" observed_token="$3" current_pid current_token
    mkdir "$lock_dir/reaping" 2>/dev/null || return 1
    current_pid=""
    current_token=""
    if [ -f "$lock_dir/owner" ]; then
        read -r current_pid current_token < "$lock_dir/owner" || true
    fi
    if [ "$current_pid" = "$observed_pid" ] && [ "$current_token" = "$observed_token" ] \
        && ! matchsticks_test_port_lock_pid_alive "$current_pid"; then
        rm -f "$lock_dir/owner"
        rmdir "$lock_dir/reaping" 2>/dev/null || true
        rmdir "$lock_dir" 2>/dev/null || true
        return 0
    fi
    rmdir "$lock_dir/reaping" 2>/dev/null || true
    return 1
}

matchsticks_test_port_lock_acquire() { # $1=调用方名；$2=测试用锁目录（生产调用省略）
    local caller="${1:-test}" lock_dir="${2:-/tmp/matchsticks-driver-staion-fixed-ports.lock}"
    local wait_seconds="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}" started empty_since=-1 reaping_since=-1
    local token="$$.$RANDOM.$RANDOM" observed_pid observed_token
    case "$wait_seconds" in
        ''|*[!0-9]*) echo "固定端口锁：MATCHSTICKS_DS_TEST_PORT_WAIT 必须是非负整数秒数" >&2; return 3 ;;
    esac
    started=$SECONDS
    while true; do
        # 回收者也必须可失败：reaping 只应是瞬时目录，遗留超过两秒就允许其他等待者协助清掉。
        if [ -d "$lock_dir/reaping" ]; then
            [ "$reaping_since" -ge 0 ] || reaping_since=$SECONDS
            if [ $((SECONDS - reaping_since)) -ge 2 ]; then
                rmdir "$lock_dir/reaping" 2>/dev/null || true
                reaping_since=$SECONDS
            fi
        else
            reaping_since=-1
        fi
        if mkdir "$lock_dir" 2>/dev/null; then
            if printf '%s %s\n' "$$" "$token" > "$lock_dir/owner"; then
                MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR="$lock_dir"
                MATCHSTICKS_TEST_PORT_LOCK_PID="$$"
                MATCHSTICKS_TEST_PORT_LOCK_TOKEN="$token"
                return 0
            fi
            rm -f "$lock_dir/owner"
            rmdir "$lock_dir" 2>/dev/null || true
        fi

        if matchsticks_test_port_lock_read_owner "$lock_dir"; then
            empty_since=-1
            observed_pid="$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID"
            observed_token="$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN"
            if ! matchsticks_test_port_lock_pid_alive "$observed_pid"; then
                matchsticks_test_port_lock_reap "$lock_dir" "$observed_pid" "$observed_token" && continue
            fi
        elif [ -d "$lock_dir" ] && [ ! -d "$lock_dir/reaping" ]; then
            [ "$empty_since" -ge 0 ] || empty_since=$SECONDS
            if [ $((SECONDS - empty_since)) -ge 2 ]; then
                rmdir "$lock_dir" 2>/dev/null && continue
            fi
        else
            empty_since=-1
        fi

        if [ "$wait_seconds" -eq 0 ] || [ $((SECONDS - started)) -ge "$wait_seconds" ]; then
            echo "固定端口锁：${caller} 等待超过 ${wait_seconds}s；不抢占、不结束占用者进程。" >&2
            return 3
        fi
        sleep 1
    done
}

matchsticks_test_port_lock_release() {
    [ -n "$MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR" ] || return 0
    local lock_dir="$MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR" current_pid="" current_token=""
    if [ -f "$lock_dir/owner" ]; then
        read -r current_pid current_token < "$lock_dir/owner" || true
    fi
    if [ "$current_pid" = "$MATCHSTICKS_TEST_PORT_LOCK_PID" ] \
        && [ "$current_token" = "$MATCHSTICKS_TEST_PORT_LOCK_TOKEN" ]; then
        rm -f "$lock_dir/owner"
        rmdir "$lock_dir" 2>/dev/null || true
    fi
    MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR=""
    MATCHSTICKS_TEST_PORT_LOCK_PID=""
    MATCHSTICKS_TEST_PORT_LOCK_TOKEN=""
    return 0
}
