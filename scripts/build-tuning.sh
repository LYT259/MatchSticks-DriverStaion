# shellcheck shell=bash
# scripts/build-tuning.sh — 本地构建并发限核、低优先级与跨工作树 Cargo 共享缓存（ADR-0035）
# 库文件：不安装 EXIT trap，不修改调用方安全门禁；只作用于编译器与纯离线工具，不作用于被测 App/模拟器。

matchsticks_is_positive_int() {
    case "${1:-}" in
        ''|0|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

matchsticks_is_nonneg_int() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# 默认构建并发数：macOS 均衡档为 min(6, max(2, 逻辑核/2))，避免 15 核笔记本反复满载烤机；
# Linux / Windows CI 默认不限（沿用工具链全部核数）。显式设 MATCHSTICKS_DS_BUILD_JOBS=0 可关闭限核。
matchsticks_resolve_build_jobs() {
    if [ "${MATCHSTICKS_DS_BUILD_JOBS+x}" = "x" ]; then
        if [ "${MATCHSTICKS_DS_BUILD_JOBS}" = "0" ] || [ -z "${MATCHSTICKS_DS_BUILD_JOBS}" ]; then
            return 0
        fi
        if matchsticks_is_positive_int "${MATCHSTICKS_DS_BUILD_JOBS}"; then
            printf '%s\n' "${MATCHSTICKS_DS_BUILD_JOBS}"
            return 0
        fi
        echo "build-tuning.sh: MATCHSTICKS_DS_BUILD_JOBS 必须是非负整数（得到：${MATCHSTICKS_DS_BUILD_JOBS}）" >&2
        return 2
    fi
    if [ "$(uname -s)" = "Darwin" ]; then
        local cpus half jobs
        cpus="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"
        case "$cpus" in ''|*[!0-9]*) cpus=8 ;; esac
        half=$((cpus / 2))
        if [ "$half" -lt 2 ]; then
            jobs=2
        elif [ "$half" -gt 6 ]; then
            jobs=6
        else
            jobs="$half"
        fi
        printf '%s\n' "$jobs"
    fi
    return 0
}

# 默认调度降权：macOS 为 nice -n 10，保证前台流畅；Linux / Windows 默认 0（不降权）。
matchsticks_resolve_build_nice() {
    if [ "${MATCHSTICKS_DS_BUILD_NICE+x}" = "x" ]; then
        if [ -z "${MATCHSTICKS_DS_BUILD_NICE}" ]; then
            printf '0\n'
            return 0
        fi
        if matchsticks_is_nonneg_int "${MATCHSTICKS_DS_BUILD_NICE}" && [ "${MATCHSTICKS_DS_BUILD_NICE}" -le 20 ]; then
            printf '%s\n' "${MATCHSTICKS_DS_BUILD_NICE}"
            return 0
        fi
        echo "build-tuning.sh: MATCHSTICKS_DS_BUILD_NICE 必须是 0..20 的整数（得到：${MATCHSTICKS_DS_BUILD_NICE}）" >&2
        return 2
    fi
    if [ "$(uname -s)" = "Darwin" ]; then
        printf '10\n'
    else
        printf '0\n'
    fi
    return 0
}

# 以构建降权执行命令（仅用于编译器/静态检查，不用于被测 App 或模拟器）。
matchsticks_run_build_cmd() {
    local nice_val=""
    nice_val="$(matchsticks_resolve_build_nice)" || return $?
    if [ "$nice_val" -gt 0 ] && command -v nice >/dev/null 2>&1; then
        nice -n "$nice_val" "$@"
    else
        "$@"
    fi
}

# 封装 swift build：自动注入 -j <jobs>（--show-bin-path / 已指定 -j/--jobs 时不注入）并按 macOS 均衡档降权。
matchsticks_swift_build() {
    local jobs="" has_jobs=0 is_query=0 arg
    for arg in "$@"; do
        case "$arg" in
            -j|--jobs|-j*|--jobs=*) has_jobs=1 ;;
            --show-bin-path|--show-codecov-path) is_query=1 ;;
        esac
    done
    if [ "$is_query" -eq 1 ]; then
        swift build "$@"
        return $?
    fi
    jobs="$(matchsticks_resolve_build_jobs)" || return $?
    if [ "$has_jobs" -eq 0 ] && [ -n "$jobs" ]; then
        matchsticks_run_build_cmd swift build -j "$jobs" "$@"
    else
        matchsticks_run_build_cmd swift build "$@"
    fi
}

# 为 Rust 子工程准备共享 CARGO_TARGET_DIR 与 CARGO_BUILD_JOBS。
# $1=分桶名（如 tauri、mds-ble），按子工程分桶避免两个独立 Cargo 项目争同一把 target 锁。
# 显式指定 CARGO_TARGET_DIR、处于 --fresh/--stable（MATCHSTICKS_DS_FRESH_BUILD=1）或非 git 仓库时不覆盖。
matchsticks_cargo_prepare_env() {
    local bucket="${1:-default}" jobs="" common="" abs_common="" target_dir=""
    if [ -z "${CARGO_BUILD_JOBS:-}" ]; then
        jobs="$(matchsticks_resolve_build_jobs)" || return $?
        if [ -n "$jobs" ]; then
            export CARGO_BUILD_JOBS="$jobs"
        fi
    fi
    if [ -n "${CARGO_TARGET_DIR:-}" ] || [ "${MATCHSTICKS_DS_FRESH_BUILD:-0}" = "1" ]; then
        return 0
    fi
    common="$(git rev-parse --git-common-dir 2>/dev/null || true)"
    [ -n "$common" ] && [ -d "$common" ] && [ -w "$common" ] || return 0
    abs_common="$(cd "$common" 2>/dev/null && pwd -P)" || return 0
    target_dir="$abs_common/matchsticks-cargo-target/$bucket"
    if mkdir -p "$target_dir" 2>/dev/null; then
        export CARGO_TARGET_DIR="$target_dir"
    fi
    return 0
}
