# shellcheck shell=bash
# 打包版 E2E 失败诊断转存（#450）。只被 test-e2e.sh source，也可由离线测试独立 source；
# source 本身不改 shell 选项、不装 trap、不碰文件。
#
# 只转存本次隔离 WORK / 支持目录里的测试产物（应用日志、全部 .mssession、回环替身接收端记录），
# 绝不复制正式域设置快照（production-*.plist）或任何 UserDefaults 导出。
# 转存目录建在被删掉的 $WORK 之外（默认 $TMPDIR），权限 0700；函数永不返回非零，绝不影响后续清理。

E2E_LAST_DIAGNOSTICS_DIR=""

preserve_e2e_failure_diagnostics() {
    local work="${1:-}" support="${2:-}" stage="${3:-未标注阶段}" dest_base="${4:-${TMPDIR:-/tmp}}"
    E2E_LAST_DIAGNOSTICS_DIR=""
    set +e
    # 预检阶段（WORK 还没创建，例如固定端口被别的会话占用）没有任何本地产物：不建空目录，保持现场干净。
    [ -n "$work" ] && [ -d "$work" ] || return 0
    [ -n "$dest_base" ] || dest_base="/tmp"
    if [ ! -d "$dest_base" ]; then
        mkdir -p "$dest_base" 2>/dev/null || return 0
    fi
    local keep_dir
    keep_dir="$(mktemp -d "$dest_base/matchsticks-e2e-failure.XXXXXX" 2>/dev/null)"
    [ -n "$keep_dir" ] && [ -d "$keep_dir" ] || {
        echo "test-e2e: 失败诊断保留目录创建失败（目标基目录 ${dest_base}），继续清理进程/锁" >&2
        return 0
    }
    chmod 700 "$keep_dir" 2>/dev/null || true

    [ -f "$work/e2e.log" ] && cp "$work/e2e.log" "$keep_dir/e2e.log" 2>/dev/null
    [ -f "$work/receiver.log" ] && cp "$work/receiver.log" "$keep_dir/receiver.log" 2>/dev/null
    [ -f "$work/received/summary.json" ] && cp "$work/received/summary.json" "$keep_dir/upload-summary.json" 2>/dev/null

    local sessions_dir="$support/MatchSticksDriverStaion/Sessions" f
    if [ -n "$support" ] && [ -d "$sessions_dir" ]; then
        mkdir -p "$keep_dir/sessions" 2>/dev/null || true
        for f in "$sessions_dir"/*.mssession; do
            [ -f "$f" ] && cp "$f" "$keep_dir/sessions/" 2>/dev/null
        done
        rmdir "$keep_dir/sessions" 2>/dev/null || true
    fi

    local captures_dir="$support/MatchSticksDriverStaion/captures"
    if [ -n "$support" ] && [ -d "$captures_dir" ]; then
        mkdir -p "$keep_dir/captures" 2>/dev/null || true
        for f in "$captures_dir"/*.dsrec; do
            [ -f "$f" ] && cp "$f" "$keep_dir/captures/" 2>/dev/null
        done
        rmdir "$keep_dir/captures" 2>/dev/null || true
    fi

    {
        printf 'stage: %s\n' "$stage"
        printf 'preservedAtUTC: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)"
        printf 'preservedFiles (relative to this directory, bytes):\n'
        (cd "$keep_dir" 2>/dev/null && find . -type f -exec wc -c {} + 2>/dev/null | LC_ALL=C sort -k2) || true
    } > "$keep_dir/context.txt" 2>/dev/null || true

    echo "✗ 打包版 E2E 失败（阶段：${stage}），诊断上下文已转存到：$keep_dir" >&2
    echo "  转存文件清单：" >&2
    (cd "$keep_dir" 2>/dev/null && find . -type f | LC_ALL=C sort | sed 's/^/    /') >&2 || true

    if [ -f "$keep_dir/e2e.log" ]; then
        echo "  ── 应用日志 e2e.log 中自动失能 / 看门狗 / 急停 / 探针与退出关键行（最多 120 行）──" >&2
        { LC_ALL=C grep -E '自动失能|autoDisabled|watchdog|看门狗|Watchdog|communication lost|connection target changed|bind failed|E-STOP|E-Stop|estop|E2E 使能探针|E2E enable probe|E2E 退出探针|E2E quit probe|NSApp\.terminate|应用退出收尾|ENABLED|Disabled' "$keep_dir/e2e.log" 2>/dev/null || true; } | tail -n 120 | sed 's/^/  [e2e.log] /' >&2
        echo "  ── 应用日志 e2e.log 末尾 40 行 ──" >&2
        tail -n 40 "$keep_dir/e2e.log" 2>/dev/null | sed 's/^/  [e2e.log 尾] /' >&2 || true
    else
        echo "  ── 应用日志 e2e.log 未生成（启动早期失败）──" >&2
    fi

    local capture_files=0 capture_checker="" script_dir=""
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
    if [ -n "$script_dir" ] && [ -f "$script_dir/check-e2e-normal-quit.py" ]; then
        capture_checker="$script_dir/check-e2e-normal-quit.py"
    elif [ -f "scripts/check-e2e-normal-quit.py" ]; then
        capture_checker="scripts/check-e2e-normal-quit.py"
    fi
    for f in "$keep_dir"/captures/*.dsrec; do
        [ -f "$f" ] || continue
        capture_files=$((capture_files + 1))
        if [ -n "$capture_checker" ]; then
            echo "  ── .dsrec 抓包摘要：$(basename "$f") ──" >&2
            python3 "$capture_checker" --capture "$f" --summary-only 2>/dev/null | sed 's/^/  [dsrec] /' >&2 || true
        fi
    done
    [ "$capture_files" -gt 0 ] || echo "  ── 未找到已生成的 .dsrec 抓包文件 ──" >&2

    local session_files=0
    for f in "$keep_dir"/sessions/*.mssession; do
        [ -f "$f" ] || continue
        session_files=$((session_files + 1))
        echo "  ── .mssession 关键行：$(basename "$f")（共 $(wc -l < "$f" 2>/dev/null | tr -d ' ') 行）──" >&2
        { LC_ALL=C grep -E '"type":"(begin|disabled|end)"' "$f" 2>/dev/null || true; } | sed 's/^/  [mssession] /' >&2
        { LC_ALL=C grep -E '"kind":"(linkDown|linkUp|uiStall|estop)"|自动失能|看门狗|autoDisable|E-STOP' "$f" 2>/dev/null || true; } | tail -n 30 | sed 's/^/  [mssession-事件] /' >&2
    done
    [ "$session_files" -gt 0 ] || echo "  ── 未找到已生成的 .mssession 文件 ──" >&2

    E2E_LAST_DIAGNOSTICS_DIR="$keep_dir"
    return 0
}
