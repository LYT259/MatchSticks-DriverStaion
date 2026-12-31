# shellcheck shell=bash
# 后台性能资源监视库（#597）：由 scripts/test-background-performance.sh source。
# 只做采样、明确停止与有界退出；不装 EXIT trap、不 cd、不碰端口锁、不杀未登记的子进程。
# 停止优先级：停止文件（不依赖信号处置是否被外层忽略）→ 宽限期后 KILL 同一子进程 PID 兜底；
# 父进程死亡自清防孤儿永动；生命周期事件写入 $WORK/resources.lifecycle.log（JSONL，写失败不影响采样）。

MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_MAX_SECONDS="${MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_MAX_SECONDS:-420}"
MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_STOP_GRACE_SECONDS="${MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_STOP_GRACE_SECONDS:-5}"

resource_monitor_pid_alive() { # $1=pid；0=存活且非僵尸，1=不存在/已退出/僵尸/非法
    local pid="${1:-}"
    local stat_out=""
    case "$pid" in
        ''|0|*[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null || return 1
    stat_out="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
    case "$stat_out" in
        Z*) return 1 ;;
    esac
    return 0
}

resource_monitor_lifecycle() { # $1=work $2=event $3=reason $4=samples $5=monitor_pid $6=额外 JSON 字段（可空）
    local work="${1:-}"
    local event="${2:-}"
    local reason="${3:-}"
    local samples="${4:-0}"
    local monitor_pid="${5:-0}"
    local extra="${6:-}"
    [ -n "$work" ] || return 0
    local at
    local self_pid
    local line
    at="$(date +%s 2>/dev/null || echo 0)"
    case "$at" in ''|*[!0-9]*) at=0 ;; esac
    self_pid="$(exec /bin/sh -c 'echo "$PPID"' 2>/dev/null || echo 0)"
    case "$self_pid" in ''|*[!0-9]*) self_pid=0 ;; esac
    line="{\"event\":\"$event\",\"reason\":\"$reason\",\"pid\":$monitor_pid,\"byPid\":$self_pid,\"at\":$at,\"samples\":$samples"
    if [ -n "$extra" ]; then
        line="${line},${extra}"
    fi
    line="${line}}"
    printf '%s\n' "$line" >>"$work/resources.lifecycle.log" 2>/dev/null || true
    return 0
}

sample_resources() {
    local work="${WORK:-}"
    [ -n "$work" ] || return 1
    local at
    local load1
    local ps_out
    local cpu_sum
    at="$(date +%s 2>/dev/null)" || return 1
    case "$at" in ''|*[!0-9]*) return 1 ;; esac
    # 关键系统采样工具（sysctl/ps）缺失或失败时非零返回，绝不静默写 0（#640）；
    # awk 在 END 按「是否采到合法数值」定退出码：空输出、非数值一并判失败。
    load1="$(sysctl -n vm.loadavg 2>/dev/null | awk 'NF >= 2 && $2 ~ /^[0-9]+([.][0-9]+)?$/ {print $2; found=1} END {exit found ? 0 : 1}' 2>/dev/null)" || return 2
    ps_out="$(ps -A -o %cpu= 2>/dev/null)" || return 2
    [ -n "$ps_out" ] || return 2
    cpu_sum="$(printf '%s\n' "$ps_out" | awk '{sum += $1} END {printf "%.2f", sum}' 2>/dev/null)" || return 2
    printf '{"at":%s,"loadAverage1":%s,"processCpuPercentSum":%s}\n' \
        "$at" "$load1" "$cpu_sum" >>"$work/resources.jsonl" || return 1
    return 0
}

resource_monitor() {
    local work="${1:-${WORK:-}}"
    [ -n "$work" ] || return 2
    WORK="$work"
    local parent_pid
    local self_pid
    local max_seconds
    local start_seconds
    local samples=0
    self_pid="$(exec /bin/sh -c 'echo "$PPID"' 2>/dev/null || echo 0)"
    parent_pid="$(ps -o ppid= -p "$self_pid" 2>/dev/null | tr -d '[:space:]' || true)"
    case "$parent_pid" in ''|*[!0-9]*) parent_pid="$$" ;; esac
    max_seconds="${MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_MAX_SECONDS:-420}"
    case "$max_seconds" in ''|*[!0-9]*) max_seconds=420 ;; esac
    start_seconds="$SECONDS"
    # 进入 bash 前 TERM 已被忽略时本 trap 装不上（bash 限制），循环里的停止文件与父进程检查不依赖它
    trap 'resource_monitor_lifecycle "$work" "exit" "term" "$samples" "$self_pid" || true; exit 0' TERM
    resource_monitor_lifecycle "$work" "start" "start" 0 "$self_pid" "\"parentPid\":$parent_pid" || true
    while true; do
        if [ -e "$work/resources.monitor.stop" ]; then
            resource_monitor_lifecycle "$work" "exit" "stop-file" "$samples" "$self_pid" || true
            exit 0
        fi
        if ! resource_monitor_pid_alive "$parent_pid"; then
            resource_monitor_lifecycle "$work" "exit" "parent-dead" "$samples" "$self_pid" || true
            exit 0
        fi
        if [ $((SECONDS - start_seconds)) -ge "$max_seconds" ]; then
            resource_monitor_lifecycle "$work" "exit" "max-lifetime" "$samples" "$self_pid" || true
            exit 2
        fi
        if ! sample_resources; then
            resource_monitor_lifecycle "$work" "exit" "sample-error" "$samples" "$self_pid" || true
            exit 3
        fi
        samples=$((samples + 1))
        sleep 1 || exit 3
    done
}

stop_resource_monitor() {
    local pid="${RESOURCE_MONITOR_PID:-}"
    local work="${WORK:-}"
    [ -n "$work" ] || return 0
    [ -n "$pid" ] || return 0
    local stop_file="${work}/resources.monitor.stop"
    local grace="${MATCHSTICKS_DRIVER_STAION_RESOURCE_MONITOR_STOP_GRACE_SECONDS:-5}"
    case "$grace" in ''|*[!0-9]*) grace=5 ;; esac
    date +%s >"$stop_file" 2>/dev/null || : >"$stop_file" 2>/dev/null || true
    resource_monitor_lifecycle "$work" "stop-request" "stop-file" 0 "$pid" || true
    local ticks=$((grace * 10))
    local i=0
    local escalated=0
    while [ "$i" -lt "$ticks" ]; do
        if ! resource_monitor_pid_alive "$pid"; then
            break
        fi
        sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || true
        i=$((i + 1))
    done
    if resource_monitor_pid_alive "$pid"; then
        local self_pid
        local child_ppid
        self_pid="$(exec /bin/sh -c 'echo "$PPID"' 2>/dev/null || echo "")"
        child_ppid="$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d '[:space:]' || true)"
        if [ -z "$self_pid" ] || [ "$child_ppid" != "$self_pid" ]; then
            echo "✗ 拒绝 KILL 非本进程直属子进程的资源监视 PID=${pid}（ppid=${child_ppid:-?} self=${self_pid:-?}）" >&2
            RESOURCE_MONITOR_PID=""
            return 1
        fi
        escalated=1
        resource_monitor_lifecycle "$work" "stop-kill" "kill" 0 "$pid" || true
        kill -KILL "$pid" 2>/dev/null || true
        i=0
        while [ "$i" -lt 30 ]; do
            if ! resource_monitor_pid_alive "$pid"; then
                break
            fi
            sleep 0.1 2>/dev/null || sleep 1 2>/dev/null || true
            i=$((i + 1))
        done
    fi
    if resource_monitor_pid_alive "$pid"; then
        resource_monitor_lifecycle "$work" "stop-failed" "still-alive" 0 "$pid" || true
        echo "✗ 资源监视器 $pid 在有界停止后仍存活" >&2
        RESOURCE_MONITOR_PID=""
        return 1
    fi
    wait "$pid" 2>/dev/null || true
    RESOURCE_MONITOR_PID=""
    resource_monitor_lifecycle "$work" "stop-complete" "done" 0 "$pid" "\"escalated\":$escalated" || true
    return 0
}
