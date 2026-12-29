# shellcheck shell=bash
# 固定端口测试的机器级互斥锁。调用方负责在 EXIT trap 中执行 release。
#
# 互斥本体仍是 $lock_dir（默认 /tmp/matchsticks-driver-staion-fixed-ports.lock）目录本身，
# 属主文件仍是 $lock_dir/owner（"<pid> <token>" 两字段），目录内不放其它持久文件——
# 旧工作树的 mkdir 轮询调用者与房间台架仍锁同一个目录，不会形成两把互不认识的锁。
#
# 排队：同级目录 ${lock_dir}.queue 内存放原子 mkdir 分配的递增票号目录 t.<seq>.<pid>.<rand>，
# 目录内 owner 写 "<pid> <token>"（token 内嵌创建者 lstart 紧凑串，识别 PID 复用）。
# 只有最小活票号的票（队首）才去 mkdir $lock_dir 或回收死锁；新到票号总是大于当前所有在队票号，
# 后来者在旧工作树不占队时也无法在队首之前插队（对同样走本文件的跨工作树调用者严格 FIFO）。
# 旧工作树的纯 mkdir 调用者不认 .queue：队首以较密重试竞争 $lock_dir，并受各自 wait_seconds 上限约束。
# 本文件必须自包含（test-room-bench.sh 只把本文件与 exit-guard.sh 复制进隔离夹具）。

MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR=""
MATCHSTICKS_TEST_PORT_LOCK_PID=""
MATCHSTICKS_TEST_PORT_LOCK_TOKEN=""
MATCHSTICKS_TEST_PORT_LOCK_CALLER=""
MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
MATCHSTICKS_TEST_PORT_LOCK_TICKET_SEQ=0
MATCHSTICKS_TEST_PORT_LOCK_HELD_AT_MS=0
MATCHSTICKS_TEST_PORT_LOCK_NOW_MS=0
MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART=""
MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ=0
MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND=0

matchsticks_test_port_lock_now_ms() {
    local ms=""
    ms="$(python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || true)"
    case "$ms" in
        ''|*[!0-9]*)
            ms="$(( $(date +%s 2>/dev/null || echo 0) * 1000 ))"
            ;;
    esac
    MATCHSTICKS_TEST_PORT_LOCK_NOW_MS="$ms"
}

matchsticks_test_port_lock_clean_field() { # $1=任意字符串；去掉引号、反斜杠与换行，保留空格等可打印字符
    local s="${1:-}"
    s="${s//\\/}"
    s="${s//\"/}"
    s="${s//$'\n'/}"
    s="${s//$'\r'/}"
    MATCHSTICKS_TEST_PORT_LOCK_CLEAN_FIELD="$s"
}

matchsticks_test_port_lock_emit_metric() { # $1=单行 JSON 对象字符串
    local json="${1:-}"
    [ -n "$json" ] || return 0
    printf 'MDS_METRICS %s\n' "$json" >&2 || true
    if [ -n "${MATCHSTICKS_DS_METRICS_FILE:-}" ]; then
        ( printf '%s\n' "$json" >> "$MATCHSTICKS_DS_METRICS_FILE" ) 2>/dev/null || true
    fi
    return 0
}

matchsticks_test_port_lock_read_owner() { # $1=锁目录；结果写入 OBSERVED_PID / OBSERVED_TOKEN
    MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID=""
    MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN=""
    [ -f "$1/owner" ] || return 1
    read -r MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN < "$1/owner" || return 1
    [ -n "$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID" ] && [ -n "$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN" ]
}

matchsticks_test_port_lock_pid_alive() {
    case "${1:-}" in
        ''|0|*[!0-9]*) return 1 ;;
    esac
    if kill -0 "$1" 2>/dev/null; then
        local stat_out=""
        stat_out="$(ps -p "$1" -o stat= 2>/dev/null || true)"
        case "$stat_out" in Z*) return 1 ;; esac
        return 0
    fi
    ps -p "$1" -o pid= 2>/dev/null | awk 'NF { found=1 } END { exit found ? 0 : 1 }'
}

matchsticks_test_port_lock_self_lstart() { # 结果写 MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART
    local raw=""
    raw="$(LC_ALL=C ps -p "$$" -o lstart= 2>/dev/null || true)"
    local IFS=$' \t\n'
    set -- $raw
    if [ "$#" -ge 5 ]; then
        MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART="$1_$2_$3_$4_$5"
    else
        MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART=""
    fi
}

matchsticks_test_port_lock_owner_pid_alive() { # $1=pid $2=token；0=活属主且非 PID 复用，1=已死/僵尸/复用
    local pid="${1:-}" token="${2:-}" out="" expected_birth="" cur_birth=""
    case "$pid" in
        ''|0|*[!0-9]*) return 1 ;;
    esac
    if ! kill -0 "$pid" 2>/dev/null; then
        ps -p "$pid" -o pid= 2>/dev/null | awk 'NF { found=1 } END { exit found ? 0 : 1 }' || return 1
    fi
    out="$(LC_ALL=C ps -p "$pid" -o stat= -o lstart= 2>/dev/null || true)"
    if [ -z "$out" ]; then
        matchsticks_test_port_lock_pid_alive "$pid"
        return $?
    fi
    local IFS=$' \t\n'
    set -- $out
    [ "$#" -ge 1 ] || return 0
    case "$1" in Z*) return 1 ;; esac
    expected_birth="${token%%.*}"
    case "$expected_birth" in
        Mon_*|Tue_*|Wed_*|Thu_*|Fri_*|Sat_*|Sun_*)
            [ "$#" -ge 6 ] || return 0
            shift
            cur_birth="$1_$2_$3_$4_$5"
            if [ "$cur_birth" != "$expected_birth" ]; then
                return 1
            fi
            ;;
    esac
    return 0
}

matchsticks_test_port_lock_remove_ticket_dir() { # $1=票目录 $2=期望 token：只删 owner 匹配的本票目录
    local td="$1" expected_token="$2" p="" t=""
    [ -n "$td" ] && [ -d "$td" ] || return 0
    if [ -f "$td/owner" ]; then
        read -r p t < "$td/owner" 2>/dev/null || true
    fi
    if [ "$p" = "$$" ] && [ "$t" = "$expected_token" ]; then
        rm -f "$td/owner" 2>/dev/null || true
        rmdir "$td" 2>/dev/null || true
    fi
    return 0
}

matchsticks_test_port_lock_remove_own_ticket() { # $1=token：清理 acquire/release 中断时留下的本进程队票
    local token="$1" td="${MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR:-}"
    if [ -n "$td" ]; then
        matchsticks_test_port_lock_remove_ticket_dir "$td" "$token"
    fi
    MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
    return 0
}

# 扫描 $1=qdir，回收已死属主的队票，结果写 MIN_LIVE_SEQ / MIN_FOUND（只把确认存活的票算作队首候选）。
matchsticks_test_port_lock_scan_queue() {
    local qdir="$1" d base rest seq_str seq_num tp tt now_epoch mtime
    MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ=0
    MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND=0
    now_epoch="$(date +%s 2>/dev/null || echo 0)"
    for d in "$qdir"/t.*; do
        [ -d "$d" ] || continue
        base="${d##*/}"
        rest="${base#t.}"
        seq_str="${rest%%.*}"
        case "$seq_str" in
            ''|*[!0-9]*) continue ;;
        esac
        [ "${#seq_str}" -le 12 ] || continue
        seq_num=$((10#$seq_str))
        tp=""
        tt=""
        if [ -f "$d/owner" ]; then
            read -r tp tt < "$d/owner" 2>/dev/null || true
        fi
        if [ -n "$tp" ] && [ -n "$tt" ]; then
            if matchsticks_test_port_lock_owner_pid_alive "$tp" "$tt"; then
                if [ "$MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND" -eq 0 ] || [ "$seq_num" -lt "$MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ" ]; then
                    MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ="$seq_num"
                    MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND=1
                fi
            else
                rm -f "$d/owner" 2>/dev/null || true
                rmdir "$d" 2>/dev/null || true
            fi
        else
            # owner 尚未写好：给 3 秒初始化宽限；宽限内保守视为占位（避免越过刚建目录的新票），宽限后 rmdir 空目录
            mtime=""
            mtime="$(stat -f %m "$d" 2>/dev/null || stat -c %Y "$d" 2>/dev/null || true)"
            case "$mtime" in
                ''|*[!0-9]*) mtime="$now_epoch" ;;
            esac
            if [ $((now_epoch - mtime)) -ge 3 ]; then
                if rmdir "$d" 2>/dev/null; then
                    continue
                fi
            fi
            if [ "$MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND" -eq 0 ] || [ "$seq_num" -lt "$MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ" ]; then
                MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ="$seq_num"
                MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND=1
            fi
        fi
    done
    return 0
}

matchsticks_test_port_lock_enqueue() { # $1=qdir $2=token；结果写 TICKET_DIR（失败返回 1，调用方降级直抢）
    local qdir="$1" token="$2" attempt max_seq seq_str base rest d try_seq tname td tmp_o
    MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
    attempt=0
    while [ "$attempt" -lt 50 ]; do
        attempt=$((attempt + 1))
        mkdir -p "$qdir" 2>/dev/null || true
        [ -d "$qdir" ] || return 1
        max_seq=0
        for d in "$qdir"/t.*; do
            [ -d "$d" ] || continue
            base="${d##*/}"
            rest="${base#t.}"
            seq_str="${rest%%.*}"
            case "$seq_str" in ''|*[!0-9]*) continue ;; esac
            [ "${#seq_str}" -le 12 ] || continue
            if [ "$((10#$seq_str))" -gt "$max_seq" ]; then
                max_seq=$((10#$seq_str))
            fi
        done
        try_seq=$((max_seq + 1))
        tname="$(printf 't.%012d.%s.%s' "$try_seq" "$$" "$RANDOM")"
        if mkdir "$qdir/$tname" 2>/dev/null; then
            td="$qdir/$tname"
            tmp_o="$td/.owner.$$.$RANDOM"
            if printf '%s %s\n' "$$" "$token" > "$tmp_o" 2>/dev/null \
                && mv -f "$tmp_o" "$td/owner" 2>/dev/null; then
                MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR="$td"
                return 0
            fi
            rm -f "$tmp_o" 2>/dev/null || true
            rmdir "$td" 2>/dev/null || true
            return 1
        fi
    done
    return 1
}

matchsticks_test_port_lock_reap() { # $1=锁目录 $2=观察到的 PID $3=观察到的 token；回收确认已死的锁
    local lock_dir="$1" observed_pid="$2" observed_token="$3"
    local reap_dir="$lock_dir/reaping" current_pid="" current_token="" r_token=""
    mkdir "$reap_dir" 2>/dev/null || return 1
    r_token="${MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART:-nobirth}.$RANDOM.$RANDOM"
    printf '%s %s\n' "$$" "$r_token" > "$reap_dir/reaper" 2>/dev/null || true

    current_pid=""
    current_token=""
    if [ -f "$lock_dir/owner" ]; then
        read -r current_pid current_token < "$lock_dir/owner" 2>/dev/null || true
    fi
    if [ "$current_pid" != "$observed_pid" ] || [ "$current_token" != "$observed_token" ] \
        || [ -z "$current_pid" ] || [ -z "$current_token" ] \
        || matchsticks_test_port_lock_owner_pid_alive "$current_pid" "$current_token"; then
        rm -f "$reap_dir/reaper" 2>/dev/null || true
        rmdir "$reap_dir" 2>/dev/null || true
        return 1
    fi

    # 原子把观察到的 owner 移进 reaping，之后绝不动 $lock_dir 下任何新出现的 owner
    if ! mv "$lock_dir/owner" "$reap_dir/stale-owner" 2>/dev/null; then
        rm -f "$reap_dir/reaper" 2>/dev/null || true
        rmdir "$reap_dir" 2>/dev/null || true
        return 1
    fi
    current_pid=""
    current_token=""
    read -r current_pid current_token < "$reap_dir/stale-owner" 2>/dev/null || true
    if [ "$current_pid" != "$observed_pid" ] || [ "$current_token" != "$observed_token" ] \
        || matchsticks_test_port_lock_owner_pid_alive "$current_pid" "$current_token"; then
        if [ ! -e "$lock_dir/owner" ]; then
            mv "$reap_dir/stale-owner" "$lock_dir/owner" 2>/dev/null || true
        fi
        rm -f "$reap_dir/stale-owner" "$reap_dir/reaper" 2>/dev/null || true
        rmdir "$reap_dir" 2>/dev/null || true
        return 1
    fi

    rm -f "$reap_dir/stale-owner" "$reap_dir/reaper" 2>/dev/null || true
    rmdir "$reap_dir" 2>/dev/null || true
    if rmdir "$lock_dir" 2>/dev/null; then
        return 0
    fi
    return 1
}

matchsticks_test_port_lock_acquire() { # $1=调用方名；$2=测试用锁目录（生产调用省略）
    local caller="${1:-test}" lock_dir="${2:-/tmp/matchsticks-driver-staion-fixed-ports.lock}"
    local wait_seconds="${MATCHSTICKS_DS_TEST_PORT_WAIT:-0}" started started_ms
    case "$wait_seconds" in
        ''|*[!0-9]*) echo "固定端口锁：MATCHSTICKS_DS_TEST_PORT_WAIT 必须是非负整数秒数" >&2; return 3 ;;
    esac

    matchsticks_test_port_lock_self_lstart
    local self_lstart="$MATCHSTICKS_TEST_PORT_LOCK_SELF_LSTART" token
    token="${self_lstart:-nobirth}.$$.$RANDOM.$RANDOM"
    local qdir="${lock_dir}.queue" ticket_dir="" ticket_seq=0 use_queue=1 my_rest can_try=1 tick=0 scan_due=1
    local empty_since=-1 reaping_since=-1 cur_pid cur_token rp rt wait_ms json_caller json_lock tmp_owner wrote

    MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR=""
    MATCHSTICKS_TEST_PORT_LOCK_PID="$$"
    MATCHSTICKS_TEST_PORT_LOCK_TOKEN="$token"
    MATCHSTICKS_TEST_PORT_LOCK_CALLER="$caller"
    MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
    MATCHSTICKS_TEST_PORT_LOCK_HELD_AT_MS=0

    started=$SECONDS
    matchsticks_test_port_lock_now_ms
    started_ms="$MATCHSTICKS_TEST_PORT_LOCK_NOW_MS"
    matchsticks_test_port_lock_clean_field "$caller"
    json_caller="$MATCHSTICKS_TEST_PORT_LOCK_CLEAN_FIELD"
    matchsticks_test_port_lock_clean_field "$lock_dir"
    json_lock="$MATCHSTICKS_TEST_PORT_LOCK_CLEAN_FIELD"

    # 先占一个队列票号；票目录不可用时降级为直接 mkdir 轮询（互斥仍由 $lock_dir 保证）
    if matchsticks_test_port_lock_enqueue "$qdir" "$token"; then
        ticket_dir="$MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR"
        my_rest="${ticket_dir##*/t.}"
        ticket_seq=$((10#${my_rest%%.*}))
    else
        use_queue=0
        MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
        ticket_dir=""
        ticket_seq=0
    fi

    while true; do
        tick=$((tick + 1))
        # 慢拍（队首每 10 拍约 0.5s 一次；非队首与降级模式每拍都做）才跑带 ps 的队列/属主存活扫描；
        # 快拍只做 mkdir 与 reaping 目录探测（无 ps/python 子进程），既能以 0.05s 间隔抢在旧 1s 轮询前接管，又不刷 ps 负载。
        scan_due=0
        if [ "$use_queue" -eq 0 ] || [ "$can_try" -ne 1 ] || [ $((tick % 10)) -eq 1 ]; then
            scan_due=1
        fi

        if [ "$scan_due" -eq 1 ]; then
            # 1) 处理 reaping 目录：活回收者一律不打扰；死回收者只清 reaping 子目录，不碰 $lock_dir/owner
            if [ -d "$lock_dir/reaping" ]; then
                rp=""
                rt=""
                if [ -f "$lock_dir/reaping/reaper" ]; then
                    read -r rp rt < "$lock_dir/reaping/reaper" 2>/dev/null || true
                fi
                if [ -n "$rp" ] && [ -n "$rt" ]; then
                    reaping_since=-1
                    if ! matchsticks_test_port_lock_owner_pid_alive "$rp" "$rt"; then
                        rm -f "$lock_dir/reaping/stale-owner" "$lock_dir/reaping/reaper" 2>/dev/null || true
                        rmdir "$lock_dir/reaping" 2>/dev/null || true
                    fi
                else
                    [ "$reaping_since" -ge 0 ] || reaping_since=$SECONDS
                    if [ $((SECONDS - reaping_since)) -ge 2 ]; then
                        rm -f "$lock_dir/reaping/stale-owner" "$lock_dir/reaping/reaper" 2>/dev/null || true
                        rmdir "$lock_dir/reaping" 2>/dev/null || true
                        reaping_since=-1
                    fi
                fi
            else
                reaping_since=-1
            fi

            # 2) 队列门控：只有队首（或降级模式）尝试锁本体
            if [ "$use_queue" -eq 1 ]; then
                if [ ! -d "$ticket_dir" ]; then
                    # 本票目录意外丢失：重新领一张，保证本进程不会被漏掉
                    if matchsticks_test_port_lock_enqueue "$qdir" "$token"; then
                        ticket_dir="$MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR"
                        my_rest="${ticket_dir##*/t.}"
                        ticket_seq=$((10#${my_rest%%.*}))
                    else
                        use_queue=0
                        ticket_dir=""
                        ticket_seq=0
                    fi
                fi
                if [ "$use_queue" -eq 1 ]; then
                    matchsticks_test_port_lock_scan_queue "$qdir"
                    if [ "$MATCHSTICKS_TEST_PORT_LOCK_MIN_FOUND" -eq 0 ] \
                        || { [ "$ticket_seq" -gt 0 ] && [ "$MATCHSTICKS_TEST_PORT_LOCK_MIN_LIVE_SEQ" -eq "$ticket_seq" ]; }; then
                        can_try=1
                    else
                        can_try=0
                    fi
                fi
            fi
        fi

        if [ "$can_try" -eq 1 ] && [ ! -d "$lock_dir/reaping" ]; then
            if mkdir "$lock_dir" 2>/dev/null; then
                tmp_owner="$lock_dir/.owner.$$.$RANDOM"
                wrote=0
                if printf '%s %s\n' "$$" "$token" > "$tmp_owner" 2>/dev/null \
                    && mv -f "$tmp_owner" "$lock_dir/owner" 2>/dev/null; then
                    wrote=1
                fi
                if [ "$wrote" -eq 1 ]; then
                    if [ -n "$ticket_dir" ]; then
                        matchsticks_test_port_lock_remove_ticket_dir "$ticket_dir" "$token"
                    fi
                    MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
                    MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR="$lock_dir"
                    MATCHSTICKS_TEST_PORT_LOCK_PID="$$"
                    MATCHSTICKS_TEST_PORT_LOCK_TOKEN="$token"
                    MATCHSTICKS_TEST_PORT_LOCK_CALLER="$caller"
                    matchsticks_test_port_lock_now_ms
                    MATCHSTICKS_TEST_PORT_LOCK_HELD_AT_MS="$MATCHSTICKS_TEST_PORT_LOCK_NOW_MS"
                    wait_ms=$((MATCHSTICKS_TEST_PORT_LOCK_NOW_MS - started_ms))
                    [ "$wait_ms" -ge 0 ] || wait_ms=0
                    MATCHSTICKS_TEST_PORT_LOCK_QUEUE_WAIT_MS="$wait_ms"
                    matchsticks_test_port_lock_emit_metric \
                        "{\"schema\":1,\"event\":\"port_lock_wait\",\"caller\":\"$json_caller\",\"pid\":$$,\"lock_dir\":\"$json_lock\",\"result\":\"acquired\",\"queue_wait_ms\":$wait_ms,\"wait_budget_s\":$wait_seconds}" \
                        || true
                    return 0
                fi
                rm -f "$tmp_owner" 2>/dev/null || true
                rmdir "$lock_dir" 2>/dev/null || true
            elif [ "$scan_due" -eq 1 ]; then
                if matchsticks_test_port_lock_read_owner "$lock_dir"; then
                    empty_since=-1
                    cur_pid="$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_PID"
                    cur_token="$MATCHSTICKS_TEST_PORT_LOCK_OBSERVED_TOKEN"
                    if ! matchsticks_test_port_lock_owner_pid_alive "$cur_pid" "$cur_token"; then
                        if matchsticks_test_port_lock_reap "$lock_dir" "$cur_pid" "$cur_token"; then
                            continue
                        fi
                    fi
                elif [ -d "$lock_dir" ]; then
                    [ "$empty_since" -ge 0 ] || empty_since=$SECONDS
                    if [ $((SECONDS - empty_since)) -ge 2 ]; then
                        empty_since=-1
                        if rmdir "$lock_dir" 2>/dev/null; then
                            continue
                        fi
                    fi
                else
                    empty_since=-1
                fi
            fi
        fi

        if [ "$wait_seconds" -eq 0 ] || [ $((SECONDS - started)) -ge "$wait_seconds" ]; then
            if [ -n "$ticket_dir" ]; then
                matchsticks_test_port_lock_remove_ticket_dir "$ticket_dir" "$token"
            fi
            MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR=""
            matchsticks_test_port_lock_now_ms
            wait_ms=$((MATCHSTICKS_TEST_PORT_LOCK_NOW_MS - started_ms))
            [ "$wait_ms" -ge 0 ] || wait_ms=0
            matchsticks_test_port_lock_emit_metric \
                "{\"schema\":1,\"event\":\"port_lock_wait\",\"caller\":\"$json_caller\",\"pid\":$$,\"lock_dir\":\"$json_lock\",\"result\":\"timeout\",\"queue_wait_ms\":$wait_ms,\"wait_budget_s\":$wait_seconds}" \
                || true
            echo "固定端口锁：${caller} 等待超过 ${wait_seconds}s；不抢占、不结束占用者进程。" >&2
            return 3
        fi

        if [ "$can_try" -eq 1 ]; then
            sleep 0.05
        else
            sleep 0.25
        fi
    done
}

matchsticks_test_port_lock_release() {
    local token="${MATCHSTICKS_TEST_PORT_LOCK_TOKEN:-}"
    # 若 acquire 途中被信号打断（本 shell 的 EXIT trap 调到 release），顺手收掉仍属于自己的队票
    if [ -n "${MATCHSTICKS_TEST_PORT_LOCK_TICKET_DIR:-}" ]; then
        matchsticks_test_port_lock_remove_own_ticket "$token"
    fi
    [ -n "$MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR" ] || return 0
    local lock_dir="$MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR" current_pid="" current_token="" released=false
    if [ -f "$lock_dir/owner" ]; then
        read -r current_pid current_token < "$lock_dir/owner" 2>/dev/null || true
    fi
    if [ "$current_pid" = "$MATCHSTICKS_TEST_PORT_LOCK_PID" ] \
        && [ "$current_token" = "$MATCHSTICKS_TEST_PORT_LOCK_TOKEN" ]; then
        rm -f "$lock_dir/owner" 2>/dev/null || true
        if rmdir "$lock_dir" 2>/dev/null; then
            released=true
        elif [ ! -e "$lock_dir/owner" ]; then
            released=true
        fi
    fi
    matchsticks_test_port_lock_now_ms
    local hold_ms=$((MATCHSTICKS_TEST_PORT_LOCK_NOW_MS - MATCHSTICKS_TEST_PORT_LOCK_HELD_AT_MS))
    [ "$hold_ms" -ge 0 ] || hold_ms=0
    local json_caller json_lock
    matchsticks_test_port_lock_clean_field "$MATCHSTICKS_TEST_PORT_LOCK_CALLER"
    json_caller="$MATCHSTICKS_TEST_PORT_LOCK_CLEAN_FIELD"
    matchsticks_test_port_lock_clean_field "$lock_dir"
    json_lock="$MATCHSTICKS_TEST_PORT_LOCK_CLEAN_FIELD"
    matchsticks_test_port_lock_emit_metric \
        "{\"schema\":1,\"event\":\"port_lock_hold\",\"caller\":\"$json_caller\",\"pid\":$$,\"lock_dir\":\"$json_lock\",\"hold_ms\":$hold_ms,\"released\":$released}" \
        || true
    MATCHSTICKS_TEST_PORT_LOCK_HELD_DIR=""
    MATCHSTICKS_TEST_PORT_LOCK_PID=""
    MATCHSTICKS_TEST_PORT_LOCK_TOKEN=""
    MATCHSTICKS_TEST_PORT_LOCK_CALLER=""
    MATCHSTICKS_TEST_PORT_LOCK_HELD_AT_MS=0
    return 0
}
