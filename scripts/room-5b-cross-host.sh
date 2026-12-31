#!/bin/bash
# scripts/room-5b-cross-host.sh — 联机练习房间 5B（无机器人跨主机 LAN 混合平台验证）预检、汇总与校验工具
#
# 对应 docs/bench-checklist.md 第 2P-2 节（5B：macOS / Linux / Windows 混合组房）。
#
# 安全边界（严格只读、零机器人控制）：
#   - 绝不控制或使能任何机器人，不发送任何机器人控制报文，不修改 Radio 配置或用户设置
#   - 不内置任何 SSH 主机名、IP 地址、机器名或个人路径；主机目标一律经 CLI 参数或环境变量传入
#   - 仅调用只读探测命令（git / ssh / lsof / ss / python3 / date / uname / sw_vers）与本地证据校验
#   - 复制与校验文件时不跟随符号链接、拒绝非普通文件、拒绝路径穿越与重复 JSON 键
#
# 用法：
#   scripts/room-5b-cross-host.sh preflight --remote-host <ssh目标> [选项]
#   scripts/room-5b-cross-host.sh collect --out <证据包目录> --host <主机证据>... [选项]
#   scripts/room-5b-cross-host.sh verify <证据包目录> [--require-pass]
#
# 退出码：
#   0  PASS / 校验通过
#   1  FAIL（预检失败、存在未预期使能包、偏差超阈、缺对端或完整性/策略校验失败）
#   2  CLI 参数错误或用法无效
#   3  INCONCLUSIVE（collect 未发现硬失败，但时钟未对齐、RTT 不确定度过大或阶段证据不足以证明通过）
set -euo pipefail

ROOM_5B_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/exit-guard.sh
source "${ROOM_5B_SCRIPT_DIR}/exit-guard.sh"

export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

# 运行态（退出守卫统一清理，仅删除本进程创建的临时目录）
ROOM_5B_TMP_DIR=""

# 可注入工具路径（便于全离线回归测试）
ROOM_5B_GIT_BIN="${ROOM_5B_GIT_BIN:-git}"
ROOM_5B_SSH_BIN="${ROOM_5B_SSH_BIN:-ssh}"
ROOM_5B_LSOF_BIN="${ROOM_5B_LSOF_BIN:-lsof}"
ROOM_5B_SS_BIN="${ROOM_5B_SS_BIN:-ss}"
ROOM_5B_PYTHON_BIN="${ROOM_5B_PYTHON_BIN:-python3}"
ROOM_5B_DATE_BIN="${ROOM_5B_DATE_BIN:-date}"
ROOM_5B_UNAME_BIN="${ROOM_5B_UNAME_BIN:-uname}"
ROOM_5B_SW_VERS_BIN="${ROOM_5B_SW_VERS_BIN:-sw_vers}"

room_5b_cleanup() {
    if [ -n "${ROOM_5B_TMP_DIR}" ] && [ -d "${ROOM_5B_TMP_DIR}" ]; then
        rm -rf -- "${ROOM_5B_TMP_DIR}" || true
    fi
}

matchsticks_exit_guard_install room_5b_cleanup

room_5b_usage() {
    cat <<'EOF'
用法：
  scripts/room-5b-cross-host.sh preflight --remote-host <ssh目标> [选项]
  scripts/room-5b-cross-host.sh collect --out <证据包目录> --host <主机证据>... [选项]
  scripts/room-5b-cross-host.sh verify <证据包目录> [--require-pass]

子命令：
  preflight   校验双机 5B 前置条件：本机 git SHA / 归档 SHA、远端 SSH 可达性与 SHA 一致性、
              TCP 19795 与 UDP 19795/19796 端口空闲状态，以及带 RTT 不确定度边界的跨机时钟偏移探测。
  collect     导入并按时钟偏移边界对齐各主机 5B 证据（平台/OS、构建 SHA、入房/就绪/倒数/切阶段时间戳、
              可选零使能控制包证据、时钟 RTT 偏移边界），核对同 SHA 或显式标注混用 SHA，
              计算含 RTT 不确定度的跨机切阶段偏差上下界，并生成 summary.json 与 SHA-256 manifest.json。
  verify      按 manifest.json 与 summary.json 执行 fail-closed 完整性与结构校验；
              拒绝篡改、缺文件、未登记文件、符号链接及非法 JSON；指定 --require-pass 时拒绝 FAIL/INCONCLUSIVE。

安全说明：
  本脚本全程只读，绝不连接或使能真实机器人，不内置任何主机名、IP 或本地路径。
  可通过 --help 查看各子命令选项，例如：scripts/room-5b-cross-host.sh preflight --help
EOF
}

room_5b_usage_preflight() {
    cat <<'EOF'
用法：scripts/room-5b-cross-host.sh preflight --remote-host <ssh目标> [选项]

必选选项：
  --remote-host <ssh目标>        远端主机（SSH 别名或 user@host；亦可读 MATCHSTICKS_ROOM_5B_REMOTE_HOST）

可选选项：
  --local-repo <目录>            本机 git 仓库目录（默认：当前目录）
  --local-sha <sha>              显式指定本机基准 SHA（40 位 git SHA 或 64 位归档 SHA-256）
  --archive-file <文件>          以本地归档文件的 SHA-256 作为基准（与 --local-sha 互斥）
  --remote-repo <目录>           远端 git 仓库目录（经 SSH 读取 git rev-parse HEAD）
  --remote-sha-file <文件>       远端 SHA 文件路径（归档或构建 SHA；与 --remote-repo 互斥）
  --remote-label <标签>          报告中使用的脱敏远端标签（A-Za-z0-9._-，默认：remote-peer）
  --tcp-port <端口>              需检查空闲的 TCP 端口（默认：19795）
  --udp-port <端口[,端口...]>    需检查空闲的 UDP 端口列表（默认：19795,19796）
  --clock-samples <次数>         时钟往返采样次数（1–10，默认：3）
  --max-rtt-ms <毫秒>            允许的最大最小 RTT 阈值（默认：500）
  --connect-timeout <秒>         SSH ConnectTimeout 秒数（1–60，默认：10）
  --out <json文件>               写入结构化预检与时钟偏移 JSON（可供 collect --clock-probe 使用）
  --git-bin <命令>               覆盖 git 可执行文件（离线测试用）
  --ssh-bin <命令>               覆盖 ssh 可执行文件（离线测试用）
  --lsof-bin <命令>              覆盖 lsof 可执行文件（离线测试用）
  --ss-bin <命令>                覆盖 ss 可执行文件（离线测试用）
  --python-bin <命令>            覆盖 python3 可执行文件（离线测试用）
  --date-bin <命令>              覆盖 date 可执行文件（离线测试用）
  --uname-bin <命令>             覆盖 uname 可执行文件（离线测试用）
  --sw-vers-bin <命令>           覆盖 sw_vers 可执行文件（离线测试用）
  -h, --help                     显示本帮助
EOF
}

room_5b_usage_collect() {
    cat <<'EOF'
用法：scripts/room-5b-cross-host.sh collect --out <证据包目录> --host <主机证据>... [选项]

必选选项：
  --out <证据包目录>                 输出证据包目录（必须不存在或为空，不覆盖旧证据）
  --host <json文件或目录>            主机 5B 证据路径（可重复指定；5B 至少需 2 台主机）

可选选项：
  --clock-probe <[主机ID=]json文件>  时钟偏移探测文件（preflight --out 输出或独立时钟对齐 JSON，可重复指定）
  --skew-threshold-ms <毫秒>         跨机阶段同步偏差上限（默认：350，对应 docs/bench-checklist.md 2P-4）
  --round-id <标签>                  本轮次标识（仅 A-Za-z0-9._-，最长 64 字符）
  --require-same-sha                 要求所有主机 SHA 一致（混用 SHA 判 FAIL；默认显式标注 mixed_sha）
  --require-cross-platform           要求至少 2 种不同 OS 平台（同平台判 FAIL）
  --python-bin <命令>                覆盖 python3 可执行文件（离线测试用）
  -h, --help                         显示本帮助
EOF
}

room_5b_usage_verify() {
    cat <<'EOF'
用法：scripts/room-5b-cross-host.sh verify <证据包目录> [--require-pass]

选项：
  --require-pass      仅在 summary.json 的 verdict 为 PASS 时返回 0；FAIL 或 INCONCLUSIVE 返回 1
  --python-bin <命令> 覆盖 python3 可执行文件（离线测试用）
  -h, --help          显示本帮助
EOF
}

room_5b_die() {
    local code="$1"
    shift
    echo "room-5b-cross-host.sh: $*" >&2
    exit "${code}"
}

room_5b_require_arg_value() {
    local flag="$1"
    local remaining="$2"
    if [ "${remaining}" -lt 2 ]; then
        room_5b_die 2 "选项 ${flag} 缺少参数值"
    fi
}

room_5b_require_python() {
    if ! command -v "${ROOM_5B_PYTHON_BIN}" >/dev/null 2>&1; then
        room_5b_die 1 "找不到 python3 可执行文件：${ROOM_5B_PYTHON_BIN}"
    fi
}

room_5b_is_pos_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) [ "$1" -gt 0 ] ;;
    esac
}

room_5b_is_port() {
    room_5b_is_pos_int "$1" || return 1
    [ "$1" -le 65535 ]
}

room_5b_is_hex_sha() {
    case "$1" in
        *[!0-9a-fA-F]*|'') return 1 ;;
        *)
            local len="${#1}"
            [ "${len}" -eq 40 ] || [ "${len}" -eq 64 ]
            ;;
    esac
}

room_5b_validate_label() {
    local label="$1"
    local max_len="${2:-64}"
    if [ -z "${label}" ] || [ "${#label}" -gt "${max_len}" ]; then
        return 1
    fi
    case "${label}" in
        *[!A-Za-z0-9._-]*|.|..|*..*|-*) return 1 ;;
        *) return 0 ;;
    esac
}

room_5b_validate_ssh_target() {
    local target="$1"
    if [ -z "${target}" ] || [ "${#target}" -gt 253 ]; then
        return 1
    fi
    case "${target}" in
        -*) return 1 ;;
        *[[:space:]]*) return 1 ;;
        *[\"\'\`\$\;\&\|\<\>\\]*) return 1 ;;
        *) return 0 ;;
    esac
}

room_5b_validate_remote_path() {
    local rpath="$1"
    if [ -z "${rpath}" ]; then
        return 1
    fi
    case "${rpath}" in
        *$'\n'*|*$'\r'*) return 1 ;;
        *) return 0 ;;
    esac
}

room_5b_sh_single_quote() {
    local s="$1"
    local sq="'"
    local rep="'\"'\"'"
    printf "'%s'" "${s//${sq}/${rep}}"
}

room_5b_now_ms() {
    local raw=""
    if command -v "${ROOM_5B_DATE_BIN}" >/dev/null 2>&1; then
        raw="$("${ROOM_5B_DATE_BIN}" +%s%3N 2>/dev/null || true)"
        case "${raw}" in
            ''|*[!0-9]*) raw="" ;;
        esac
        if [ -n "${raw}" ] && [ "${#raw}" -ge 13 ]; then
            printf '%s\n' "${raw}"
            return 0
        fi
    fi
    "${ROOM_5B_PYTHON_BIN}" -I -c 'import time; print(int(time.time() * 1000))'
}

room_5b_check_local_port_lsof() {
    local proto="$1"
    local port="$2"
    local out_file="$3"
    local err_file="$4"
    local spec=""
    local rc=0

    if [ "${proto}" = "tcp" ]; then
        spec="-iTCP:${port}"
    else
        spec="-iUDP:${port}"
    fi

    "${ROOM_5B_LSOF_BIN}" -nP "${spec}" >"${out_file}" 2>"${err_file}" || rc=$?

    local holders_file="${out_file}.holders"
    awk '
        /^[[:space:]]*$/ { next }
        !seen_first {
            seen_first = 1
            if ($0 ~ /^COMMAND([[:space:]]|$)/) next
        }
        { print }
    ' "${out_file}" > "${holders_file}"

    if [ -s "${holders_file}" ]; then
        local first_holder=""
        first_holder="$(head -n 1 "${holders_file}" | tr '\t' ' ' | cut -c1-160)"
        printf 'BUSY\t%s\n' "${first_holder}"
        return 1
    fi

    if [ "${rc}" -eq 0 ] || { [ "${rc}" -eq 1 ] && [ ! -s "${err_file}" ]; }; then
        printf 'FREE\t\n'
        return 0
    fi

    local err_text=""
    err_text="$(tr '\n' ' ' < "${err_file}" | cut -c1-180)"
    printf 'ERROR\tlsof rc=%s: %s\n' "${rc}" "${err_text:-no stderr}"
    return 2
}

room_5b_check_local_port_ss() {
    local proto="$1"
    local port="$2"
    local out_file="$3"
    local err_file="$4"
    local flag="-lnt"
    local rc=0

    if [ "${proto}" = "udp" ]; then
        flag="-lnu"
    fi

    "${ROOM_5B_SS_BIN}" -H "${flag}" >"${out_file}" 2>"${err_file}" || rc=$?
    if [ "${rc}" -ne 0 ]; then
        local err_text=""
        err_text="$(tr '\n' ' ' < "${err_file}" | cut -c1-180)"
        printf 'ERROR\tss rc=%s: %s\n' "${rc}" "${err_text:-no stderr}"
        return 2
    fi

    local hit=""
    hit="$(awk -v p="${port}" '
        NF >= 4 {
            addr = $4
            sub(/^.*:/, "", addr)
            if (addr == p) {
                print $0
                exit
            }
        }
    ' "${out_file}")"
    if [ -n "${hit}" ]; then
        printf 'BUSY\t%s\n' "$(printf '%s' "${hit}" | tr '\t' ' ' | cut -c1-160)"
        return 1
    fi
    printf 'FREE\t\n'
    return 0
}

room_5b_cmd_preflight() {
    local remote_host="${MATCHSTICKS_ROOM_5B_REMOTE_HOST:-}"
    local local_repo="."
    local local_sha_override=""
    local archive_file=""
    local remote_repo="${MATCHSTICKS_ROOM_5B_REMOTE_REPO:-}"
    local remote_sha_file="${MATCHSTICKS_ROOM_5B_REMOTE_SHA_FILE:-}"
    local remote_label="remote-peer"
    local tcp_port="19795"
    local udp_ports_csv="19795,19796"
    local clock_samples="3"
    local max_rtt_ms="500"
    local connect_timeout="10"
    local out_json=""
    local explicit_lsof=0
    local explicit_ss=0

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --remote-host)
                room_5b_require_arg_value "$1" "$#"
                remote_host="$2"
                shift 2
                ;;
            --local-repo)
                room_5b_require_arg_value "$1" "$#"
                local_repo="$2"
                shift 2
                ;;
            --local-sha)
                room_5b_require_arg_value "$1" "$#"
                local_sha_override="$2"
                shift 2
                ;;
            --archive-file)
                room_5b_require_arg_value "$1" "$#"
                archive_file="$2"
                shift 2
                ;;
            --remote-repo)
                room_5b_require_arg_value "$1" "$#"
                remote_repo="$2"
                shift 2
                ;;
            --remote-sha-file)
                room_5b_require_arg_value "$1" "$#"
                remote_sha_file="$2"
                shift 2
                ;;
            --remote-label)
                room_5b_require_arg_value "$1" "$#"
                remote_label="$2"
                shift 2
                ;;
            --tcp-port)
                room_5b_require_arg_value "$1" "$#"
                tcp_port="$2"
                shift 2
                ;;
            --udp-port)
                room_5b_require_arg_value "$1" "$#"
                udp_ports_csv="$2"
                shift 2
                ;;
            --clock-samples)
                room_5b_require_arg_value "$1" "$#"
                clock_samples="$2"
                shift 2
                ;;
            --max-rtt-ms)
                room_5b_require_arg_value "$1" "$#"
                max_rtt_ms="$2"
                shift 2
                ;;
            --connect-timeout)
                room_5b_require_arg_value "$1" "$#"
                connect_timeout="$2"
                shift 2
                ;;
            --out)
                room_5b_require_arg_value "$1" "$#"
                out_json="$2"
                shift 2
                ;;
            --git-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_GIT_BIN="$2"
                shift 2
                ;;
            --ssh-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_SSH_BIN="$2"
                shift 2
                ;;
            --lsof-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_LSOF_BIN="$2"
                explicit_lsof=1
                shift 2
                ;;
            --ss-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_SS_BIN="$2"
                explicit_ss=1
                shift 2
                ;;
            --python-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_PYTHON_BIN="$2"
                shift 2
                ;;
            --date-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_DATE_BIN="$2"
                shift 2
                ;;
            --uname-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_UNAME_BIN="$2"
                shift 2
                ;;
            --sw-vers-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_SW_VERS_BIN="$2"
                shift 2
                ;;
            -h|--help)
                room_5b_usage_preflight
                matchsticks_exit_guard_exit 0
                ;;
            *)
                room_5b_die 2 "preflight 未知参数：$1"
                ;;
        esac
    done

    if [ -z "${remote_host}" ]; then
        room_5b_die 2 "preflight 缺少 --remote-host（或环境变量 MATCHSTICKS_ROOM_5B_REMOTE_HOST）"
    fi
    if ! room_5b_validate_ssh_target "${remote_host}"; then
        room_5b_die 2 "preflight 非法的 --remote-host：${remote_host}"
    fi
    if [ -n "${local_sha_override}" ] && [ -n "${archive_file}" ]; then
        room_5b_die 2 "--local-sha 与 --archive-file 不可同时指定"
    fi
    if [ -n "${local_sha_override}" ] && ! room_5b_is_hex_sha "${local_sha_override}"; then
        room_5b_die 2 "--local-sha 必须是 40 位 git SHA 或 64 位 SHA-256"
    fi
    if [ -n "${archive_file}" ]; then
        if [ -L "${archive_file}" ] || [ ! -f "${archive_file}" ]; then
            room_5b_die 2 "--archive-file 必须指向存在的普通文件：${archive_file}"
        fi
    fi
    if [ -n "${remote_repo}" ] && [ -n "${remote_sha_file}" ]; then
        room_5b_die 2 "--remote-repo 与 --remote-sha-file 不可同时指定"
    fi
    if [ -n "${remote_repo}" ] && ! room_5b_validate_remote_path "${remote_repo}"; then
        room_5b_die 2 "非法的 --remote-repo 路径"
    fi
    if [ -n "${remote_sha_file}" ] && ! room_5b_validate_remote_path "${remote_sha_file}"; then
        room_5b_die 2 "非法的 --remote-sha-file 路径"
    fi
    if ! room_5b_validate_label "${remote_label}" 48; then
        room_5b_die 2 "非法的 --remote-label：${remote_label}"
    fi
    if ! room_5b_is_port "${tcp_port}"; then
        room_5b_die 2 "--tcp-port 必须是 1–65535 的整数：${tcp_port}"
    fi

    local udp_ports=()
    local raw_udp=""
    local old_ifs="${IFS}"
    IFS=','
    for raw_udp in ${udp_ports_csv}; do
        IFS="${old_ifs}"
        if ! room_5b_is_port "${raw_udp}"; then
            room_5b_die 2 "--udp-port 包含非法端口：${raw_udp}"
        fi
        udp_ports+=("${raw_udp}")
    done
    IFS="${old_ifs}"
    if [ "${#udp_ports[@]}" -eq 0 ]; then
        room_5b_die 2 "--udp-port 不能为空"
    fi

    if ! room_5b_is_pos_int "${clock_samples}" || [ "${clock_samples}" -gt 10 ]; then
        room_5b_die 2 "--clock-samples 必须是 1–10 的整数：${clock_samples}"
    fi
    if ! room_5b_is_pos_int "${max_rtt_ms}"; then
        room_5b_die 2 "--max-rtt-ms 必须是正整数：${max_rtt_ms}"
    fi
    if ! room_5b_is_pos_int "${connect_timeout}" || [ "${connect_timeout}" -gt 60 ]; then
        room_5b_die 2 "--connect-timeout 必须是 1–60 的整数：${connect_timeout}"
    fi
    if [ -n "${out_json}" ]; then
        if [ -L "${out_json}" ] || [ -d "${out_json}" ]; then
            room_5b_die 2 "--out 不能是目录或符号链接：${out_json}"
        fi
        local out_parent=""
        out_parent="$(dirname "${out_json}")"
        if [ -L "${out_parent}" ] || [ ! -d "${out_parent}" ]; then
            room_5b_die 2 "--out 的上级目录不存在或不是普通目录：${out_parent}"
        fi
    fi

    room_5b_require_python

    local tmp_base="${TMPDIR:-/tmp}"
    tmp_base="${tmp_base%/}"
    ROOM_5B_TMP_DIR="$(mktemp -d "${tmp_base}/matchsticks-room-5b-preflight.XXXXXX")"

    local failures_file="${ROOM_5B_TMP_DIR}/failures.txt"
    local local_ports_file="${ROOM_5B_TMP_DIR}/local-ports.tsv"
    local remote_ports_file="${ROOM_5B_TMP_DIR}/remote-ports.tsv"
    local samples_file="${ROOM_5B_TMP_DIR}/clock-samples.tsv"
    : > "${failures_file}"
    : > "${local_ports_file}"
    : > "${remote_ports_file}"
    : > "${samples_file}"

    local failures=0
    local local_kernel=""
    local local_arch=""
    local local_os_version=""
    local local_sha=""
    local local_sha_mode="git_head"

    echo "== 联机练习房间 5B 跨主机预检（严格只读，零机器人控制）=="
    echo "远端标签：${remote_label}"

    # 1. 本机平台信息（不记录主机名或用户路径）
    local_kernel="$("${ROOM_5B_UNAME_BIN}" -s 2>/dev/null || echo "unknown")"
    local_arch="$("${ROOM_5B_UNAME_BIN}" -m 2>/dev/null || echo "unknown")"
    if [ "${local_kernel}" = "Darwin" ] && command -v "${ROOM_5B_SW_VERS_BIN}" >/dev/null 2>&1; then
        local_os_version="$("${ROOM_5B_SW_VERS_BIN}" -productVersion 2>/dev/null || true)"
    fi
    if [ -n "${local_os_version}" ]; then
        echo "[INFO] 本机平台：${local_kernel} ${local_os_version} (${local_arch})"
    else
        echo "[INFO] 本机平台：${local_kernel} (${local_arch})"
    fi

    # 2. 本机 SHA 校验
    if [ -n "${local_sha_override}" ]; then
        local_sha="$(printf '%s' "${local_sha_override}" | tr 'A-F' 'a-f')"
        if [ "${#local_sha}" -eq 64 ]; then
            local_sha_mode="archive_sha256"
        else
            local_sha_mode="explicit_git_sha"
        fi
        echo "[PASS] 本机基准 SHA（${local_sha_mode}）：${local_sha}"
    elif [ -n "${archive_file}" ]; then
        local_sha_mode="archive_sha256"
        local_sha="$("${ROOM_5B_PYTHON_BIN}" -I - "${archive_file}" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    while True:
        chunk = f.read(65536)
        if not chunk:
            break
        h.update(chunk)
print(h.hexdigest())
PY
)"
        echo "[PASS] 本机归档 SHA-256：${local_sha}"
    else
        local git_err="${ROOM_5B_TMP_DIR}/git.err"
        local git_rc=0
        if ! command -v "${ROOM_5B_GIT_BIN}" >/dev/null 2>&1; then
            echo "[FAIL] 找不到 git 可执行文件：${ROOM_5B_GIT_BIN}"
            echo "local_git_missing" >> "${failures_file}"
            failures=$((failures + 1))
        else
            local_sha="$("${ROOM_5B_GIT_BIN}" -C "${local_repo}" rev-parse HEAD 2>"${git_err}" || git_rc=$?)"
            local_sha="$(printf '%s' "${local_sha}" | tr -d '\r\n' | tr 'A-F' 'a-f')"
            if [ "${git_rc}" -ne 0 ] || ! room_5b_is_hex_sha "${local_sha}"; then
                local git_msg=""
                git_msg="$(tr '\n' ' ' < "${git_err}" | cut -c1-180)"
                echo "[FAIL] 读取本机 git HEAD 失败（rc=${git_rc}）：${git_msg:-无效 SHA}"
                echo "local_sha_unreadable" >> "${failures_file}"
                failures=$((failures + 1))
                local_sha=""
            else
                echo "[PASS] 本机 git HEAD SHA：${local_sha}"
            fi
        fi
    fi

    # 3. 本机端口空闲检查（TCP 19795 + UDP 19795/19796 或用户指定端口）
    local local_port_tool=""
    if [ "${explicit_lsof}" -eq 1 ]; then
        if command -v "${ROOM_5B_LSOF_BIN}" >/dev/null 2>&1; then
            local_port_tool="lsof"
        fi
    elif [ "${explicit_ss}" -eq 1 ]; then
        if command -v "${ROOM_5B_SS_BIN}" >/dev/null 2>&1; then
            local_port_tool="ss"
        fi
    else
        if command -v "${ROOM_5B_LSOF_BIN}" >/dev/null 2>&1; then
            local_port_tool="lsof"
        elif command -v "${ROOM_5B_SS_BIN}" >/dev/null 2>&1; then
            local_port_tool="ss"
        fi
    fi

    local local_checks=("tcp:${tcp_port}")
    local p_item=""
    for p_item in "${udp_ports[@]}"; do
        local_checks+=("udp:${p_item}")
    done

    if [ -z "${local_port_tool}" ]; then
        echo "[FAIL] 本机缺少端口检查工具（需要 lsof 或 ss）"
        echo "local_port_tool_missing" >> "${failures_file}"
        failures=$((failures + 1))
    else
        local check_spec=""
        local proto=""
        local port_num=""
        local idx=0
        for check_spec in "${local_checks[@]}"; do
            proto="${check_spec%%:*}"
            port_num="${check_spec#*:}"
            idx=$((idx + 1))
            local p_out="${ROOM_5B_TMP_DIR}/local-port-${idx}.out"
            local p_err="${ROOM_5B_TMP_DIR}/local-port-${idx}.err"
            local p_res=""
            local p_rc=0
            if [ "${local_port_tool}" = "lsof" ]; then
                p_res="$(room_5b_check_local_port_lsof "${proto}" "${port_num}" "${p_out}" "${p_err}")" || p_rc=$?
            else
                p_res="$(room_5b_check_local_port_ss "${proto}" "${port_num}" "${p_out}" "${p_err}")" || p_rc=$?
            fi
            local p_state="${p_res%%	*}"
            local p_detail="${p_res#*	}"
            printf '%s\t%s\t%s\t%s\n' "${proto}" "${port_num}" "${p_state}" "${p_detail}" >> "${local_ports_file}"
            if [ "${p_rc}" -eq 0 ] && [ "${p_state}" = "FREE" ]; then
                echo "[PASS] 本机端口 ${proto} ${port_num} 空闲（${local_port_tool}）"
            else
                echo "[FAIL] 本机端口 ${proto} ${port_num} 不可用（${p_state}：${p_detail:-占用或检查失败}）"
                echo "local_port_unavailable:${proto}:${port_num}:${p_state}" >> "${failures_file}"
                failures=$((failures + 1))
            fi
        done
    fi

    # 4. 远端 SSH 可达性、平台与 SHA 检查
    local remote_reachable=0
    local remote_kernel=""
    local remote_arch=""
    local remote_sha=""
    local remote_sha_match=0
    local ssh_opts=("-o" "BatchMode=yes" "-o" "ConnectTimeout=${connect_timeout}")

    if ! command -v "${ROOM_5B_SSH_BIN}" >/dev/null 2>&1; then
        echo "[FAIL] 找不到 ssh 可执行文件：${ROOM_5B_SSH_BIN}"
        echo "ssh_bin_missing" >> "${failures_file}"
        failures=$((failures + 1))
    else
        local remote_sha_cmd=""
        if [ -n "${remote_sha_file}" ]; then
            local q_sha_file=""
            q_sha_file="$(room_5b_sh_single_quote "${remote_sha_file}")"
            remote_sha_cmd="printf 'ROOM5B_OS=%s\n' \"\$(uname -s)\"; printf 'ROOM5B_ARCH=%s\n' \"\$(uname -m)\"; if [ -f ${q_sha_file} ] && [ ! -L ${q_sha_file} ]; then printf 'ROOM5B_SHA=%s\n' \"\$(awk '{print \$1; exit}' ${q_sha_file})\"; else echo 'ROOM5B_SHA_ERR=missing_file' >&2; exit 1; fi"
        elif [ -n "${remote_repo}" ]; then
            local q_repo=""
            q_repo="$(room_5b_sh_single_quote "${remote_repo}")"
            remote_sha_cmd="printf 'ROOM5B_OS=%s\n' \"\$(uname -s)\"; printf 'ROOM5B_ARCH=%s\n' \"\$(uname -m)\"; printf 'ROOM5B_SHA=%s\n' \"\$(git -C ${q_repo} rev-parse HEAD)\""
        else
            remote_sha_cmd="printf 'ROOM5B_OS=%s\n' \"\$(uname -s)\"; printf 'ROOM5B_ARCH=%s\n' \"\$(uname -m)\"; printf 'ROOM5B_SHA=%s\n' \"\$(git rev-parse HEAD)\""
        fi

        local r_sha_out="${ROOM_5B_TMP_DIR}/remote-sha.out"
        local r_sha_err="${ROOM_5B_TMP_DIR}/remote-sha.err"
        local r_sha_rc=0
        "${ROOM_5B_SSH_BIN}" "${ssh_opts[@]}" -- "${remote_host}" "${remote_sha_cmd}" >"${r_sha_out}" 2>"${r_sha_err}" || r_sha_rc=$?

        if [ "${r_sha_rc}" -ne 0 ]; then
            local r_err_msg=""
            r_err_msg="$(tr '\n' ' ' < "${r_sha_err}" | cut -c1-200)"
            echo "[FAIL] 远端 SSH 不可达或远端 SHA 读取失败（rc=${r_sha_rc}）：${r_err_msg:-无错误输出}"
            echo "remote_ssh_or_sha_failed" >> "${failures_file}"
            failures=$((failures + 1))
        else
            remote_reachable=1
            remote_kernel="$(awk -F= '$1=="ROOM5B_OS"{print $2; exit}' "${r_sha_out}" | tr -d '\r')"
            remote_arch="$(awk -F= '$1=="ROOM5B_ARCH"{print $2; exit}' "${r_sha_out}" | tr -d '\r')"
            remote_sha="$(awk -F= '$1=="ROOM5B_SHA"{print $2; exit}' "${r_sha_out}" | tr -d '\r' | tr 'A-F' 'a-f')"
            echo "[PASS] 远端 SSH 可达（平台：${remote_kernel:-unknown} ${remote_arch:-unknown}）"
            if ! room_5b_is_hex_sha "${remote_sha}"; then
                echo "[FAIL] 远端返回的 SHA 非法或为空：${remote_sha:-<空>}"
                echo "remote_sha_invalid" >> "${failures_file}"
                failures=$((failures + 1))
                remote_sha=""
            elif [ -n "${local_sha}" ] && [ "${remote_sha}" = "${local_sha}" ]; then
                remote_sha_match=1
                echo "[PASS] 双机 SHA 一致：${remote_sha}"
            else
                echo "[FAIL] 双机 SHA 不一致（本机=${local_sha:-<空>}，远端=${remote_sha}）"
                echo "sha_mismatch" >> "${failures_file}"
                failures=$((failures + 1))
            fi
        fi

        # 5. 远端端口空闲检查（仅在 SSH 可达时执行）
        if [ "${remote_reachable}" -eq 1 ]; then
            local remote_port_specs=""
            local ps_item=""
            for ps_item in "${local_checks[@]}"; do
                remote_port_specs="${remote_port_specs} ${ps_item}"
            done
            remote_port_specs="${remote_port_specs# }"

            local remote_port_cmd="set -eu; tool=''; if command -v lsof >/dev/null 2>&1; then tool=lsof; elif command -v ss >/dev/null 2>&1; then tool=ss; else echo 'ROOM5B_PORT_TOOL=missing'; exit 1; fi; echo \"ROOM5B_PORT_TOOL=\$tool\"; for spec in ${remote_port_specs}; do proto=\${spec%%:*}; port=\${spec#*:}; if [ \"\$tool\" = lsof ]; then if [ \"\$proto\" = tcp ]; then f=\"-iTCP:\$port\"; else f=\"-iUDP:\$port\"; fi; out=\$(lsof -nP -w -p \"\$\$\" \"\$f\" 2>/dev/null || true); ok_self=\$(printf '%s\n' \"\$out\" | awk -v me=\"\$\$\" '\$2==me{f=1; exit} END{print f+0}'); if [ \"\$ok_self\" != 1 ]; then printf 'ROOM5B_PORT\t%s\t%s\tERROR\tlsof_failed\n' \"\$proto\" \"\$port\"; else body=\$(printf '%s\n' \"\$out\" | awk -v me=\"\$\$\" '/^[[:space:]]*\$/{next} NR==1 && /^COMMAND([[:space:]]|\$)/{next} \$2==me{next} {print}'); if [ -n \"\$body\" ]; then first=\$(printf '%s\n' \"\$body\" | head -n 1 | tr '\t' ' '); printf 'ROOM5B_PORT\t%s\t%s\tBUSY\t%s\n' \"\$proto\" \"\$port\" \"\$first\"; else printf 'ROOM5B_PORT\t%s\t%s\tFREE\t\n' \"\$proto\" \"\$port\"; fi; fi; else if [ \"\$proto\" = tcp ]; then sf='-lnt'; else sf='-lnu'; fi; out=\$(ss -H \"\$sf\"); hit=\$(printf '%s\n' \"\$out\" | awk -v p=\"\$port\" 'NF>=4{a=\$4; sub(/^.*:/,\"\",a); if(a==p){print \$0; exit}}'); if [ -n \"\$hit\" ]; then printf 'ROOM5B_PORT\t%s\t%s\tBUSY\t%s\n' \"\$proto\" \"\$port\" \"\$hit\"; else printf 'ROOM5B_PORT\t%s\t%s\tFREE\t\n' \"\$proto\" \"\$port\"; fi; fi; done"

            local r_port_out="${ROOM_5B_TMP_DIR}/remote-ports.out"
            local r_port_err="${ROOM_5B_TMP_DIR}/remote-ports.err"
            local r_port_rc=0
            "${ROOM_5B_SSH_BIN}" "${ssh_opts[@]}" -- "${remote_host}" "${remote_port_cmd}" >"${r_port_out}" 2>"${r_port_err}" || r_port_rc=$?

            if [ "${r_port_rc}" -ne 0 ]; then
                local rp_msg=""
                rp_msg="$(tr '\n' ' ' < "${r_port_err}" | cut -c1-180)"
                echo "[FAIL] 远端端口检查执行失败（rc=${r_port_rc}）：${rp_msg:-缺少 lsof/ss 或执行出错}"
                echo "remote_port_check_failed" >> "${failures_file}"
                failures=$((failures + 1))
            else
                local rp_seen=0
                while IFS=$'\t' read -r tag proto port_num state detail; do
                    if [ "${tag}" != "ROOM5B_PORT" ]; then
                        continue
                    fi
                    rp_seen=$((rp_seen + 1))
                    printf '%s\t%s\t%s\t%s\n' "${proto}" "${port_num}" "${state}" "${detail:-}" >> "${remote_ports_file}"
                    if [ "${state}" = "FREE" ]; then
                        echo "[PASS] 远端端口 ${proto} ${port_num} 空闲"
                    else
                        echo "[FAIL] 远端端口 ${proto} ${port_num} 不可用（${state}：${detail:-占用或检查失败}）"
                        echo "remote_port_unavailable:${proto}:${port_num}:${state}" >> "${failures_file}"
                        failures=$((failures + 1))
                    fi
                done < "${r_port_out}"

                if [ "${rp_seen}" -ne "${#local_checks[@]}" ]; then
                    echo "[FAIL] 远端端口检查结果条数不完整（收到 ${rp_seen}，预期 ${#local_checks[@]}）"
                    echo "remote_port_check_incomplete" >> "${failures_file}"
                    failures=$((failures + 1))
                fi
            fi

            # 6. 跨主机时钟偏移与 RTT 不确定度探测
            local remote_clock_cmd="t=\"\$(date +%s%3N 2>/dev/null || true)\"; case \"\$t\" in ''|*[!0-9]*) t='' ;; esac; if [ \"\${#t}\" -ge 13 ]; then printf 'ROOM5B_CLOCK_MS=%s\n' \"\$t\"; elif command -v python3 >/dev/null 2>&1; then python3 -c 'import time; print(\"ROOM5B_CLOCK_MS=\" + str(int(time.time() * 1000)))'; else exit 1; fi"

            local s_idx=1
            local valid_samples=0
            while [ "${s_idx}" -le "${clock_samples}" ]; do
                local t0_ms=""
                local t1_ms=""
                local c_out="${ROOM_5B_TMP_DIR}/clock-${s_idx}.out"
                local c_err="${ROOM_5B_TMP_DIR}/clock-${s_idx}.err"
                local c_rc=0

                t0_ms="$(room_5b_now_ms || true)"
                "${ROOM_5B_SSH_BIN}" "${ssh_opts[@]}" -- "${remote_host}" "${remote_clock_cmd}" >"${c_out}" 2>"${c_err}" || c_rc=$?
                t1_ms="$(room_5b_now_ms || true)"

                case "${t0_ms}" in ''|*[!0-9]*) t0_ms="" ;; esac
                case "${t1_ms}" in ''|*[!0-9]*) t1_ms="" ;; esac

                if [ "${c_rc}" -ne 0 ]; then
                    echo "[FAIL] 时钟探测第 ${s_idx} 次采样失败（rc=${c_rc}）"
                    echo "clock_probe_sample_failed:${s_idx}" >> "${failures_file}"
                    failures=$((failures + 1))
                elif [ -z "${t0_ms}" ] || [ -z "${t1_ms}" ]; then
                    echo "[FAIL] 本机时钟读数无效（t0=${t0_ms:-<空>}，t1=${t1_ms:-<空>}）"
                    echo "clock_probe_local_clock_invalid:${s_idx}" >> "${failures_file}"
                    failures=$((failures + 1))
                else
                    local tr_ms=""
                    tr_ms="$(awk -F= '$1=="ROOM5B_CLOCK_MS"{print $2; exit}' "${c_out}" | tr -d '\r')"
                    case "${tr_ms}" in
                        ''|*[!0-9]*) tr_ms="" ;;
                    esac
                    if [ -z "${tr_ms}" ] || [ "${#tr_ms}" -lt 13 ]; then
                        echo "[FAIL] 时钟探测第 ${s_idx} 次采样返回非法时间戳：${tr_ms:-<空>}"
                        echo "clock_probe_invalid_timestamp:${s_idx}" >> "${failures_file}"
                        failures=$((failures + 1))
                    else
                        printf '%s\t%s\t%s\t%s\n' "${s_idx}" "${t0_ms}" "${tr_ms}" "${t1_ms}" >> "${samples_file}"
                        valid_samples=$((valid_samples + 1))
                    fi
                fi
                s_idx=$((s_idx + 1))
            done

            if [ "${valid_samples}" -eq 0 ]; then
                echo "[FAIL] 时钟探测未获得任何有效样本"
                echo "clock_probe_no_valid_samples" >> "${failures_file}"
                failures=$((failures + 1))
            fi
        fi
    fi

    # 7. 汇总计算时钟偏移边界并按需写出 preflight JSON
    local summary_out="${ROOM_5B_TMP_DIR}/preflight-result.json"
    local py_rc=0
    "${ROOM_5B_PYTHON_BIN}" -I - \
        "${local_kernel}" "${local_os_version}" "${local_arch}" "${local_sha_mode}" "${local_sha}" \
        "${remote_label}" "${remote_reachable}" "${remote_kernel}" "${remote_arch}" "${remote_sha}" "${remote_sha_match}" \
        "${max_rtt_ms}" "${local_ports_file}" "${remote_ports_file}" "${samples_file}" "${failures_file}" \
        "${summary_out}" <<'PY' || py_rc=$?
import datetime
import json
import sys

(
    local_kernel,
    local_os_version,
    local_arch,
    local_sha_mode,
    local_sha,
    remote_label,
    remote_reachable_s,
    remote_kernel,
    remote_arch,
    remote_sha,
    remote_sha_match_s,
    max_rtt_ms_s,
    local_ports_path,
    remote_ports_path,
    samples_path,
    failures_path,
    out_path,
) = sys.argv[1:18]

max_rtt_ms = int(max_rtt_ms_s)
remote_reachable = remote_reachable_s == "1"
remote_sha_match = remote_sha_match_s == "1"


def read_ports(path):
    items = []
    with open(path, "r", encoding="utf-8") as handle:
        for raw in handle:
            raw = raw.rstrip("\r\n")
            if not raw:
                continue
            parts = raw.split("\t")
            proto = parts[0] if len(parts) > 0 else ""
            port = int(parts[1]) if len(parts) > 1 and parts[1].isdigit() else 0
            status = parts[2] if len(parts) > 2 else "ERROR"
            detail = parts[3] if len(parts) > 3 else ""
            items.append({"proto": proto, "port": port, "status": status, "detail": detail})
    return items


failures = []
with open(failures_path, "r", encoding="utf-8") as handle:
    for raw in handle:
        line = raw.strip()
        if line:
            failures.append(line)

samples = []
with open(samples_path, "r", encoding="utf-8") as handle:
    for raw in handle:
        raw = raw.strip()
        if not raw:
            continue
        idx_s, t0_s, tr_s, t1_s = raw.split("\t")
        idx = int(idx_s)
        t0 = int(t0_s)
        tr = int(tr_s)
        t1 = int(t1_s)
        rtt = t1 - t0
        if rtt < 0:
            failures.append("clock_probe_negative_rtt:%d" % idx)
            continue
        midpoint = (t0 + t1) / 2.0
        offset = tr - midpoint
        uncertainty = rtt / 2.0
        samples.append({
            "index": idx,
            "t0Ms": t0,
            "tRemoteMs": tr,
            "t1Ms": t1,
            "rttMs": rtt,
            "offsetMs": round(offset, 3),
            "uncertaintyMs": round(uncertainty, 3),
        })

clock_probe = {
    "method": "ssh-round-trip",
    "offsetConvention": "remote_minus_local_ms",
    "maxAllowedRttMs": max_rtt_ms,
    "sampleCount": len(samples),
    "samples": samples,
    "aligned": False,
    "minRttMs": None,
    "maxRttMs": None,
    "bestOffsetMs": None,
    "bestUncertaintyMs": None,
}

if samples:
    best = min(samples, key=lambda item: item["rttMs"])
    min_rtt = best["rttMs"]
    max_rtt = max(item["rttMs"] for item in samples)
    clock_probe["minRttMs"] = min_rtt
    clock_probe["maxRttMs"] = max_rtt
    clock_probe["bestOffsetMs"] = best["offsetMs"]
    clock_probe["bestUncertaintyMs"] = best["uncertaintyMs"]
    if min_rtt > max_rtt_ms:
        failures.append("clock_rtt_exceeds_limit:%d>%d" % (min_rtt, max_rtt_ms))
        print(
            "[FAIL] 时钟往返最小 RTT 超出上限（minRttMs=%d > maxAllowedRttMs=%d）"
            % (min_rtt, max_rtt_ms)
        )
    else:
        clock_probe["aligned"] = True
        print(
            "[PASS] 时钟偏移探测完成（samples=%d，minRttMs=%d，offsetMs=%.3f，uncertaintyMs=±%.3f）"
            % (len(samples), min_rtt, best["offsetMs"], best["uncertaintyMs"])
        )

verdict = "PASS" if len(failures) == 0 else "FAIL"
report = {
    "schemaVersion": 1,
    "tool": "room-5b-cross-host.sh",
    "kind": "room-5b-preflight",
    "createdAtUtc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "verdict": verdict,
    "local": {
        "kernelName": local_kernel,
        "osVersion": local_os_version,
        "arch": local_arch,
        "shaMode": local_sha_mode,
        "sha": local_sha,
    },
    "remote": {
        "label": remote_label,
        "reachable": remote_reachable,
        "kernelName": remote_kernel,
        "arch": remote_arch,
        "sha": remote_sha,
        "shaMatch": remote_sha_match,
    },
    "ports": {
        "local": read_ports(local_ports_path),
        "remote": read_ports(remote_ports_path),
    },
    "clockProbe": clock_probe,
    "failures": failures,
}

with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(report, handle, ensure_ascii=False, indent=2)
    handle.write("\n")

if verdict != "PASS":
    sys.exit(1)
PY

    if [ -n "${out_json}" ] && [ -f "${summary_out}" ]; then
        cp "${summary_out}" "${out_json}"
        echo "PREFLIGHT_JSON=${out_json}"
    fi

    if [ "${py_rc}" -eq 0 ] && [ "${failures}" -eq 0 ]; then
        echo "[PASS] 5B 跨主机预检通过"
        return 0
    fi
    echo "[FAIL] 5B 跨主机预检未通过" >&2
    return 1
}

room_5b_cmd_collect() {
    local out_dir=""
    local hosts=()
    local clock_probes=()
    local skew_threshold_ms="350"
    local round_id=""
    local require_same_sha=0
    local require_cross_platform=0

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --out)
                room_5b_require_arg_value "$1" "$#"
                out_dir="$2"
                shift 2
                ;;
            --host)
                room_5b_require_arg_value "$1" "$#"
                hosts+=("$2")
                shift 2
                ;;
            --clock-probe)
                room_5b_require_arg_value "$1" "$#"
                clock_probes+=("$2")
                shift 2
                ;;
            --skew-threshold-ms)
                room_5b_require_arg_value "$1" "$#"
                skew_threshold_ms="$2"
                shift 2
                ;;
            --round-id)
                room_5b_require_arg_value "$1" "$#"
                round_id="$2"
                shift 2
                ;;
            --require-same-sha)
                require_same_sha=1
                shift
                ;;
            --require-cross-platform)
                require_cross_platform=1
                shift
                ;;
            --python-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_PYTHON_BIN="$2"
                shift 2
                ;;
            -h|--help)
                room_5b_usage_collect
                matchsticks_exit_guard_exit 0
                ;;
            *)
                room_5b_die 2 "collect 未知参数：$1"
                ;;
        esac
    done

    if [ -z "${out_dir}" ]; then
        room_5b_die 2 "collect 缺少必选参数：--out <证据包目录>"
    fi
    if [ "${#hosts[@]}" -eq 0 ]; then
        room_5b_die 2 "collect 缺少必选参数：至少需指定一个 --host <主机证据>"
    fi
    if [ -n "${round_id}" ] && ! room_5b_validate_label "${round_id}" 64; then
        room_5b_die 2 "非法的 --round-id：${round_id}"
    fi
    if [ -L "${out_dir}" ]; then
        room_5b_die 2 "--out 不能是符号链接：${out_dir}"
    fi
    if [ -L "$(dirname "${out_dir}")" ]; then
        room_5b_die 2 "--out 的上级目录不能是符号链接：$(dirname "${out_dir}")"
    fi
    if [ -e "${out_dir}" ] && [ ! -d "${out_dir}" ]; then
        room_5b_die 2 "--out 已存在且不是目录：${out_dir}"
    fi
    if [ -d "${out_dir}" ] && [ -n "$(ls -A "${out_dir}" 2>/dev/null)" ]; then
        room_5b_die 2 "--out 目录非空，不覆盖已有证据：${out_dir}"
    fi

    room_5b_require_python

    local tmp_base="${TMPDIR:-/tmp}"
    tmp_base="${tmp_base%/}"
    ROOM_5B_TMP_DIR="$(mktemp -d "${tmp_base}/matchsticks-room-5b-collect.XXXXXX")"

    local py_args=()
    py_args+=("${out_dir}" "${skew_threshold_ms}" "${round_id}" "${require_same_sha}" "${require_cross_platform}")
    py_args+=("--hosts")
    local item=""
    for item in "${hosts[@]}"; do
        py_args+=("${item}")
    done
    py_args+=("--probes")
    for item in ${clock_probes[@]+"${clock_probes[@]}"}; do
        py_args+=("${item}")
    done

    local collect_rc=0
    "${ROOM_5B_PYTHON_BIN}" -I - "${py_args[@]}" <<'PY' || collect_rc=$?
import datetime
import hashlib
import json
import math
import os
import re
import shutil
import stat
import sys

out_dir = sys.argv[1]
skew_threshold_raw = sys.argv[2]
round_id = sys.argv[3]
require_same_sha = sys.argv[4] == "1"
require_cross_platform = sys.argv[5] == "1"

rest = sys.argv[6:]
hosts_idx = rest.index("--hosts")
probes_idx = rest.index("--probes")
host_specs = rest[hosts_idx + 1 : probes_idx]
probe_specs = rest[probes_idx + 1 :]

HEX_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$|^[0-9a-fA-F]{64}$")
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
ORDERED_PHASES = [
    "countdownStart",
    "phaseAuto",
    "phaseTransition",
    "phaseTeleop",
    "phaseEnd",
]
LIFECYCLE_EVENTS = {"join", "ready"}


def die(code, msg):
    print("room-5b-cross-host.sh collect: %s" % msg, file=sys.stderr)
    sys.exit(code)


def is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def is_strict_num(value):
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


try:
    skew_threshold_ms = float(skew_threshold_raw)
    if not math.isfinite(skew_threshold_ms) or skew_threshold_ms <= 0:
        raise ValueError("must be > 0")
except ValueError:
    die(2, "--skew-threshold-ms 必须是大于 0 的有限数值：%s" % skew_threshold_raw)


def reject_duplicate_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError("重复的 JSON 键：%s" % key)
        obj[key] = val
    return obj


def reject_nonfinite(constant):
    raise ValueError("非法非有限数值：%s" % constant)


def load_strict_json(path, label):
    if os.path.islink(path):
        die(1, "%s 是符号链接，已拒绝：%s" % (label, path))
    if not os.path.exists(path) or not os.path.isfile(path):
        die(1, "%s 不存在或不是普通文件：%s" % (label, path))
    try:
        with open(path, "rb") as handle:
            raw = handle.read().decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        die(1, "读取 %s 失败：%s" % (label, exc))
    try:
        data = json.loads(
            raw,
            object_pairs_hook=reject_duplicate_keys,
            parse_constant=reject_nonfinite,
        )
    except ValueError as exc:
        die(1, "解析 %s 的 JSON 失败：%s" % (label, exc))
    if not isinstance(data, dict):
        die(1, "%s 的顶层必须是 JSON 对象" % label)
    return data


def is_safe_rel_path(rel):
    if not isinstance(rel, str) or not rel or rel.startswith("/") or "\\" in rel or "\x00" in rel:
        return False
    parts = rel.split("/")
    for part in parts:
        if part in ("", ".", ".."):
            return False
    return True


def has_symlink_under(root_dir, rel_posix):
    cur = root_dir
    for part in rel_posix.split("/"):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return True
    return False


def sha256_file(path):
    digest = hashlib.sha256()
    size = 0
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def normalize_os(raw_os):
    low = raw_os.strip().lower()
    if low in ("darwin", "macos", "mac"):
        return "macOS"
    if low == "linux":
        return "Linux"
    if low in ("windows", "win32", "mingw", "msys"):
        return "Windows"
    return raw_os.strip()


# 1. 加载主机输入（不先建 out_dir，输入损坏时 fail-closed 不留脏目录）
loaded_hosts = []
seen_host_ids = set()
failures = []
inconclusive_reasons = []
warnings = []

for idx, spec in enumerate(host_specs):
    if os.path.islink(spec):
        die(1, "主机证据路径是符号链接，已拒绝：%s" % spec)
    if not os.path.exists(spec):
        die(1, "主机证据路径不存在：%s" % spec)

    base_dir = None
    if os.path.isdir(spec):
        base_dir = spec
        json_path = os.path.join(spec, "host-evidence.json")
    elif os.path.isfile(spec):
        base_dir = os.path.dirname(os.path.abspath(spec))
        json_path = spec
    else:
        die(1, "主机证据路径不是普通文件或目录：%s" % spec)

    data = load_strict_json(json_path, "host#%d" % (idx + 1))

    schema_ver = data.get("schemaVersion")
    if not is_strict_int(schema_ver) or schema_ver != 1:
        die(1, "host#%d 不支持的 schemaVersion：%r" % (idx + 1, schema_ver))

    host_id = data.get("hostId")
    if not isinstance(host_id, str) or not SAFE_ID_RE.match(host_id) or ".." in host_id:
        die(1, "host#%d 非法的 hostId：%r" % (idx + 1, host_id))
    if host_id in seen_host_ids:
        failures.append("duplicate_host_id:%s" % host_id)
    seen_host_ids.add(host_id)

    role = data.get("role", "member")
    if role not in ("host", "member"):
        die(1, "host %s 非法的 role：%r" % (host_id, role))

    plat = data.get("platform")
    if not isinstance(plat, dict) or not isinstance(plat.get("os"), str) or not plat.get("os").strip():
        die(1, "host %s 缺少有效的 platform.os" % host_id)
    os_name = normalize_os(plat["os"])
    os_version = plat.get("osVersion", "")
    arch = plat.get("arch", "")
    if not isinstance(os_version, str) or not isinstance(arch, str):
        die(1, "host %s 的 platform.osVersion 或 arch 不是字符串" % host_id)

    build_sha = data.get("buildSha")
    if build_sha is None or build_sha == "":
        norm_sha = ""
    elif isinstance(build_sha, str) and HEX_SHA_RE.match(build_sha):
        norm_sha = build_sha.lower()
    else:
        die(1, "host %s 的 buildSha 格式非法：%r" % (host_id, build_sha))

    ts_raw = data.get("timestampsMs")
    if not isinstance(ts_raw, dict):
        die(1, "host %s 缺少 timestampsMs 对象" % host_id)
    timestamps = {}
    for k, v in ts_raw.items():
        if not isinstance(k, str) or not k:
            die(1, "host %s 的 timestampsMs 包含空键名" % host_id)
        if not is_strict_num(v) or v < 0:
            die(1, "host %s 的时间戳 %s 不是有效非负数值：%r" % (host_id, k, v))
        timestamps[k] = float(v)

    # 检查单机阶段时间单调性（不允许倒流）
    present_ordered = [(p, timestamps[p]) for p in ORDERED_PHASES if p in timestamps]
    for prev_pair, curr_pair in zip(present_ordered, present_ordered[1:]):
        if curr_pair[1] < prev_pair[1]:
            failures.append(
                "timeline_inversion:%s:%s<%.3f<%s=%.3f"
                % (host_id, curr_pair[0], curr_pair[1], prev_pair[0], prev_pair[1])
            )

    room_info = data.get("room", {})
    if not isinstance(room_info, dict):
        die(1, "host %s 的 room 字段必须是对象" % host_id)
    expected_peers = room_info.get("expectedPeers", [])
    if expected_peers is None:
        expected_peers = []
    if not isinstance(expected_peers, list) or not all(isinstance(x, str) and x for x in expected_peers):
        die(1, "host %s 的 room.expectedPeers 必须是字符串数组" % host_id)

    # 控制包零使能证据（可选；存在时严格校验）
    cp_raw = data.get("controlPackets")
    cp_file_to_copy = None
    cp_summary = {
        "present": False,
        "totalPackets": 0,
        "enabledPackets": 0,
        "unintendedEnableEvents": [],
    }
    if cp_raw is not None:
        if not isinstance(cp_raw, dict):
            die(1, "host %s 的 controlPackets 必须是对象" % host_id)
        cp_summary["present"] = True
        total_pkts = cp_raw.get("totalPackets", 0)
        enabled_pkts = cp_raw.get("enabledPackets", 0)
        if not is_strict_int(total_pkts) or total_pkts < 0:
            die(1, "host %s 的 controlPackets.totalPackets 非法" % host_id)
        if not is_strict_int(enabled_pkts) or enabled_pkts < 0:
            die(1, "host %s 的 controlPackets.enabledPackets 非法" % host_id)

        unintended_events = cp_raw.get("unintendedEnableEvents", [])
        if not isinstance(unintended_events, list):
            die(1, "host %s 的 controlPackets.unintendedEnableEvents 必须是数组" % host_id)

        inline_packets = cp_raw.get("packets")
        counted_total = 0
        counted_enabled = 0
        if inline_packets is not None:
            if not isinstance(inline_packets, list):
                die(1, "host %s 的 controlPackets.packets 必须是数组" % host_id)
            for p_idx, pkt in enumerate(inline_packets):
                if not isinstance(pkt, dict) or not isinstance(pkt.get("enabled"), bool):
                    die(1, "host %s 的内联控制包 #%d 缺少布尔 enabled 字段" % (host_id, p_idx))
                counted_total += 1
                if pkt["enabled"]:
                    counted_enabled += 1
                    unintended_events.append({"source": "inline_packet", "index": p_idx, "tMs": pkt.get("tMs")})

        cp_rel = cp_raw.get("file")
        if cp_rel is not None:
            if not is_safe_rel_path(cp_rel):
                die(1, "host %s 的 controlPackets.file 路径非法：%r" % (host_id, cp_rel))
            if has_symlink_under(base_dir, cp_rel):
                die(1, "host %s 的 controlPackets.file 包含符号链接，已拒绝：%s" % (host_id, cp_rel))
            cp_abs = os.path.join(base_dir, *cp_rel.split("/"))
            if not os.path.exists(cp_abs) or not os.path.isfile(cp_abs):
                die(1, "host %s 的 controlPackets.file 不存在：%s" % (host_id, cp_rel))
            cp_file_to_copy = (cp_rel, cp_abs)
            try:
                with open(cp_abs, "r", encoding="utf-8") as handle:
                    for lineno, line in enumerate(handle, 1):
                        stripped = line.strip()
                        if not stripped:
                            continue
                        pkt = json.loads(
                            stripped,
                            object_pairs_hook=reject_duplicate_keys,
                            parse_constant=reject_nonfinite,
                        )
                        if not isinstance(pkt, dict) or not isinstance(pkt.get("enabled"), bool):
                            die(1, "host %s 的控制包文件第 %d 行缺少布尔 enabled 字段" % (host_id, lineno))
                        counted_total += 1
                        if pkt["enabled"]:
                            counted_enabled += 1
                            unintended_events.append({"source": "packet_file", "line": lineno, "tMs": pkt.get("tMs")})
            except (OSError, ValueError) as exc:
                die(1, "解析 host %s 的控制包文件失败：%s" % (host_id, exc))

        effective_total = max(total_pkts, counted_total)
        effective_enabled = max(enabled_pkts, counted_enabled, len(unintended_events))
        cp_summary["totalPackets"] = effective_total
        cp_summary["enabledPackets"] = effective_enabled
        cp_summary["unintendedEnableEvents"] = unintended_events
        if effective_enabled > 0:
            failures.append("unintended_enable:%s:%d" % (host_id, effective_enabled))

    # 读取主机内嵌的时钟对齐（如有）
    inline_clock = data.get("clockAlignment")
    if inline_clock is not None and not isinstance(inline_clock, dict):
        die(1, "host %s 的 clockAlignment 必须是对象" % host_id)

    loaded_hosts.append({
        "hostId": host_id,
        "role": role,
        "platform": {"os": os_name, "osVersion": os_version, "arch": arch},
        "buildSha": norm_sha,
        "room": {
            "station": room_info.get("station", ""),
            "discoveryMethod": room_info.get("discoveryMethod", ""),
            "discoveryLatencyMs": room_info.get("discoveryLatencyMs"),
            "expectedPeers": expected_peers,
        },
        "timestampsMs": timestamps,
        "inlineClock": inline_clock,
        "controlPackets": cp_summary,
        "sourceJsonPath": json_path,
        "controlPacketsFile": cp_file_to_copy,
    })

# 2. 检查对端完整性（缺失对端 -> 硬 FAIL）
if len(loaded_hosts) < 2:
    failures.append("missing_peer:host_count=%d<2" % len(loaded_hosts))

present_ids = {h["hostId"] for h in loaded_hosts}
for h in loaded_hosts:
    for expected_id in h["room"]["expectedPeers"]:
        if expected_id not in present_ids:
            failures.append("missing_peer:expected=%s:reported_by=%s" % (expected_id, h["hostId"]))

# 3. 平台与 SHA 核对
distinct_platforms = sorted({h["platform"]["os"] for h in loaded_hosts})
cross_platform = len(distinct_platforms) >= 2
if not cross_platform:
    warnings.append("single_platform_only:%s" % (",".join(distinct_platforms)))
    if require_cross_platform:
        failures.append("cross_platform_required:only=%s" % (",".join(distinct_platforms)))

shas_by_host = {h["hostId"]: h["buildSha"] for h in loaded_hosts}
missing_sha_hosts = [h["hostId"] for h in loaded_hosts if not h["buildSha"]]
unique_shas = sorted({h["buildSha"] for h in loaded_hosts if h["buildSha"]})

if missing_sha_hosts:
    sha_status = "missing_sha"
    same_sha = False
    mixed_sha = False
    inconclusive_reasons.append("missing_build_sha:%s" % (",".join(sorted(missing_sha_hosts))))
elif len(unique_shas) == 1:
    sha_status = "same_sha"
    same_sha = True
    mixed_sha = False
else:
    sha_status = "mixed_sha"
    same_sha = False
    mixed_sha = True
    warnings.append("mixed_sha_detected:%s" % (",".join(unique_shas)))
    if require_same_sha:
        failures.append("sha_mismatch_required:%s" % (",".join(unique_shas)))

# 4. 解析外部 --clock-probe 文件
parsed_probes = []
for p_idx, spec in enumerate(probe_specs):
    explicit_target = None
    probe_path = spec
    if "=" in spec and not os.path.exists(spec):
        maybe_id, maybe_path = spec.split("=", 1)
        if SAFE_ID_RE.match(maybe_id) and maybe_path:
            explicit_target = maybe_id
            probe_path = maybe_path
    pdata = load_strict_json(probe_path, "clock-probe#%d" % (p_idx + 1))
    parsed_probes.append((explicit_target, probe_path, pdata))

# 确定参考主机（优先显式 isReference=true，其次 role=="host"，再次首台主机）
ref_candidates = [
    h["hostId"]
    for h in loaded_hosts
    if isinstance(h["inlineClock"], dict) and h["inlineClock"].get("isReference") is True
]
if len(ref_candidates) > 1:
    failures.append("multiple_clock_references:%s" % (",".join(sorted(ref_candidates))))
    reference_host_id = sorted(ref_candidates)[0]
elif len(ref_candidates) == 1:
    reference_host_id = ref_candidates[0]
else:
    host_role_ids = [h["hostId"] for h in loaded_hosts if h["role"] == "host"]
    reference_host_id = host_role_ids[0] if host_role_ids else loaded_hosts[0]["hostId"]

# 构建每台主机的时钟对齐表（相对 reference_host_id）
clock_by_host = {}
for h in loaded_hosts:
    hid = h["hostId"]
    if hid == reference_host_id:
        clock_by_host[hid] = {
            "referenceHostId": reference_host_id,
            "isReference": True,
            "aligned": True,
            "source": "reference",
            "offsetMs": 0.0,
            "rttMs": 0.0,
            "uncertaintyMs": 0.0,
        }
        continue

    # 先看是否有显式匹配的 --clock-probe
    matched_probe = None
    for explicit_target, probe_path, pdata in parsed_probes:
        if explicit_target == hid:
            matched_probe = (probe_path, pdata)
            break
        if pdata.get("targetHostId") == hid:
            matched_probe = (probe_path, pdata)
            break
        remote_obj = pdata.get("remote")
        if isinstance(remote_obj, dict) and remote_obj.get("label") == hid:
            matched_probe = (probe_path, pdata)
            break
        # 双机场景下，无显式目标的 preflight 报告默认绑定到唯一的非参考主机
        if (
            explicit_target is None
            and pdata.get("kind") == "room-5b-preflight"
            and len(loaded_hosts) == 2
        ):
            matched_probe = (probe_path, pdata)
            break

    entry = None
    if matched_probe is not None:
        _, pdata = matched_probe
        if pdata.get("kind") == "room-5b-preflight":
            cp = pdata.get("clockProbe", {})
            if (
                isinstance(cp, dict)
                and cp.get("aligned") is True
                and is_strict_num(cp.get("bestOffsetMs"))
                and is_strict_num(cp.get("bestUncertaintyMs"))
                and cp.get("bestUncertaintyMs") >= 0
                and is_strict_num(cp.get("minRttMs"))
                and cp.get("minRttMs") >= 0
            ):
                unc = max(float(cp["bestUncertaintyMs"]), float(cp["minRttMs"]) / 2.0)
                entry = {
                    "referenceHostId": reference_host_id,
                    "isReference": False,
                    "aligned": True,
                    "source": "preflight_clock_probe",
                    "offsetMs": float(cp["bestOffsetMs"]),
                    "rttMs": float(cp["minRttMs"]),
                    "uncertaintyMs": round(unc, 3),
                }
        else:
            ref_in_probe = pdata.get("referenceHostId", reference_host_id)
            if ref_in_probe != reference_host_id:
                inconclusive_reasons.append(
                    "clock_reference_mismatch:%s:%s!=%s" % (hid, ref_in_probe, reference_host_id)
                )
            elif is_strict_num(pdata.get("offsetMs")):
                rtt_val = pdata.get("rttMs")
                unc_val = pdata.get("uncertaintyMs")
                if rtt_val is not None and (not is_strict_num(rtt_val) or rtt_val < 0):
                    die(1, "clock-probe 的 rttMs 非法：%r" % (rtt_val,))
                if unc_val is not None and (not is_strict_num(unc_val) or unc_val < 0):
                    die(1, "clock-probe 的 uncertaintyMs 非法：%r" % (unc_val,))
                if unc_val is None and rtt_val is None:
                    inconclusive_reasons.append("clock_probe_missing_uncertainty:%s" % hid)
                else:
                    eff_rtt = float(rtt_val) if rtt_val is not None else float(unc_val) * 2.0
                    eff_unc = max(
                        float(unc_val) if unc_val is not None else 0.0,
                        eff_rtt / 2.0,
                    )
                    entry = {
                        "referenceHostId": reference_host_id,
                        "isReference": False,
                        "aligned": True,
                        "source": "clock_probe_file",
                        "offsetMs": float(pdata["offsetMs"]),
                        "rttMs": round(eff_rtt, 3),
                        "uncertaintyMs": round(eff_unc, 3),
                    }

    if entry is None and isinstance(h["inlineClock"], dict):
        ic = h["inlineClock"]
        ic_ref = ic.get("referenceHostId")
        if ic.get("aligned", True) is False:
            inconclusive_reasons.append("unaligned_clock:%s" % hid)
        elif ic_ref != reference_host_id:
            inconclusive_reasons.append(
                "clock_reference_mismatch:%s:%r!=%s" % (hid, ic_ref, reference_host_id)
            )
        elif is_strict_num(ic.get("offsetMs")):
            rtt_val = ic.get("rttMs")
            unc_val = ic.get("uncertaintyMs")
            if rtt_val is not None and (not is_strict_num(rtt_val) or rtt_val < 0):
                die(1, "host %s 的 clockAlignment.rttMs 非法" % hid)
            if unc_val is not None and (not is_strict_num(unc_val) or unc_val < 0):
                die(1, "host %s 的 clockAlignment.uncertaintyMs 非法" % hid)
            if unc_val is None and rtt_val is None:
                inconclusive_reasons.append("unaligned_clock_missing_uncertainty:%s" % hid)
            else:
                eff_rtt = float(rtt_val) if rtt_val is not None else float(unc_val) * 2.0
                eff_unc = max(
                    float(unc_val) if unc_val is not None else 0.0,
                    eff_rtt / 2.0,
                )
                entry = {
                    "referenceHostId": reference_host_id,
                    "isReference": False,
                    "aligned": True,
                    "source": "host_inline",
                    "offsetMs": float(ic["offsetMs"]),
                    "rttMs": round(eff_rtt, 3),
                    "uncertaintyMs": round(eff_unc, 3),
                }

    if entry is None:
        entry = {
            "referenceHostId": reference_host_id,
            "isReference": False,
            "aligned": False,
            "source": "missing",
            "offsetMs": None,
            "rttMs": None,
            "uncertaintyMs": None,
        }
        reason = "unaligned_clock:%s" % hid
        if reason not in inconclusive_reasons:
            inconclusive_reasons.append(reason)

    clock_by_host[hid] = entry

all_aligned = len(loaded_hosts) >= 2 and all(clock_by_host[h["hostId"]]["aligned"] for h in loaded_hosts)

# 5. 计算跨机切阶段同步偏差上下界（含 RTT 不确定度）
all_ts_keys = set()
for h in loaded_hosts:
    all_ts_keys.update(h["timestampsMs"].keys())

sync_phases = [p for p in ORDERED_PHASES if p in all_ts_keys]
extra_phases = sorted(k for k in all_ts_keys if k not in set(ORDERED_PHASES) and k not in LIFECYCLE_EVENTS)
sync_phases.extend(extra_phases)

phase_reports = []
max_point_skew = 0.0
max_upper_skew = 0.0
skew_any_fail = False
skew_any_inconclusive = False

has_duplicate_host_id = any(f.startswith("duplicate_host_id:") for f in failures)

if len(loaded_hosts) >= 2 and not has_duplicate_host_id:
    if not sync_phases:
        inconclusive_reasons.append("missing_phase_timestamps")
        skew_any_inconclusive = True
    elif not all_aligned:
        skew_any_inconclusive = True
    else:
        for phase in sync_phases:
            missing_hosts = [h["hostId"] for h in loaded_hosts if phase not in h["timestampsMs"]]
            if missing_hosts:
                inconclusive_reasons.append(
                    "missing_phase_timestamp:%s:%s" % (phase, ",".join(sorted(missing_hosts)))
                )
                skew_any_inconclusive = True
                phase_reports.append({
                    "phase": phase,
                    "status": "inconclusive",
                    "missingHosts": sorted(missing_hosts),
                    "alignedTimestampsMs": {},
                    "pointEstimateSkewMs": None,
                    "lowerBoundSkewMs": None,
                    "upperBoundSkewMs": None,
                    "maxPairUncertaintyMs": None,
                })
                continue

            aligned_map = {}
            unc_map = {}
            for h in loaded_hosts:
                hid = h["hostId"]
                c = clock_by_host[hid]
                aligned_map[hid] = round(h["timestampsMs"][phase] - c["offsetMs"], 3)
                unc_map[hid] = c["uncertaintyMs"]

            hids = [h["hostId"] for h in loaded_hosts]
            worst_point = 0.0
            worst_lower = 0.0
            worst_upper = 0.0
            worst_pair_unc = 0.0
            for i in range(len(hids)):
                for j in range(i + 1, len(hids)):
                    hi, hj = hids[i], hids[j]
                    diff = abs(aligned_map[hi] - aligned_map[hj])
                    pair_unc = unc_map[hi] + unc_map[hj]
                    lower = max(0.0, diff - pair_unc)
                    upper = diff + pair_unc
                    if diff > worst_point:
                        worst_point = diff
                    if lower > worst_lower:
                        worst_lower = lower
                    if upper > worst_upper:
                        worst_upper = upper
                    if pair_unc > worst_pair_unc:
                        worst_pair_unc = pair_unc

            worst_point = round(worst_point, 3)
            worst_lower = round(worst_lower, 3)
            worst_upper = round(worst_upper, 3)
            worst_pair_unc = round(worst_pair_unc, 3)

            if worst_point > max_point_skew:
                max_point_skew = worst_point
            if worst_upper > max_upper_skew:
                max_upper_skew = worst_upper

            if worst_point > skew_threshold_ms or worst_lower > skew_threshold_ms:
                p_status = "fail"
                skew_any_fail = True
                failures.append(
                    "skew_exceeds_threshold:%s:point=%.3f,lower=%.3f,upper=%.3f>%.3f"
                    % (phase, worst_point, worst_lower, worst_upper, skew_threshold_ms)
                )
            elif worst_upper > skew_threshold_ms:
                p_status = "inconclusive"
                skew_any_inconclusive = True
                inconclusive_reasons.append(
                    "rtt_uncertainty_exceeds_margin:%s:point=%.3f,upper=%.3f>%.3f"
                    % (phase, worst_point, worst_upper, skew_threshold_ms)
                )
            else:
                p_status = "pass"

            phase_reports.append({
                "phase": phase,
                "status": p_status,
                "missingHosts": [],
                "alignedTimestampsMs": aligned_map,
                "pointEstimateSkewMs": worst_point,
                "lowerBoundSkewMs": worst_lower,
                "upperBoundSkewMs": worst_upper,
                "maxPairUncertaintyMs": worst_pair_unc,
            })

if len(loaded_hosts) < 2:
    skew_status = "missing_peer"
elif has_duplicate_host_id:
    skew_status = "fail"
elif not all_aligned:
    skew_status = "unaligned"
elif skew_any_fail:
    skew_status = "fail"
elif skew_any_inconclusive or not phase_reports:
    skew_status = "inconclusive"
else:
    skew_status = "pass"

# 6. 汇总控制包零使能证据
cp_present_hosts = [h["hostId"] for h in loaded_hosts if h["controlPackets"]["present"]]
total_control_packets = sum(h["controlPackets"]["totalPackets"] for h in loaded_hosts)
total_unintended_enable = sum(h["controlPackets"]["enabledPackets"] for h in loaded_hosts)

# 7. 最终裁决（硬 FAIL 始终优先于 INCONCLUSIVE）
if failures:
    verdict = "FAIL"
    exit_code = 1
elif inconclusive_reasons:
    verdict = "INCONCLUSIVE"
    exit_code = 3
else:
    verdict = "PASS"
    exit_code = 0

# 8. 落盘证据包（输入副本 + summary.json + manifest.json）
os.makedirs(out_dir, exist_ok=True)
inputs_dir = os.path.join(out_dir, "inputs")
os.makedirs(inputs_dir, exist_ok=True)

for idx, h in enumerate(loaded_hosts):
    h_sub = os.path.join(inputs_dir, "host-%02d-%s" % (idx + 1, h["hostId"]))
    os.makedirs(h_sub, exist_ok=True)
    shutil.copyfile(h["sourceJsonPath"], os.path.join(h_sub, "host-evidence.json"))
    if h["controlPacketsFile"] is not None:
        cp_rel, cp_abs = h["controlPacketsFile"]
        dest_cp = os.path.join(h_sub, "control-packets", *cp_rel.split("/"))
        os.makedirs(os.path.dirname(dest_cp), exist_ok=True)
        shutil.copyfile(cp_abs, dest_cp)

if parsed_probes:
    probes_dir = os.path.join(inputs_dir, "clock-probes")
    os.makedirs(probes_dir, exist_ok=True)
    for p_idx, (_, probe_path, _) in enumerate(parsed_probes, 1):
        shutil.copyfile(probe_path, os.path.join(probes_dir, "probe-%02d.json" % p_idx))

created_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

host_summaries = []
for h in loaded_hosts:
    host_summaries.append({
        "hostId": h["hostId"],
        "role": h["role"],
        "platform": h["platform"],
        "buildSha": h["buildSha"],
        "room": h["room"],
        "timestampsMs": h["timestampsMs"],
        "clockAlignment": clock_by_host[h["hostId"]],
        "controlPackets": h["controlPackets"],
    })

summary = {
    "schemaVersion": 1,
    "tool": "room-5b-cross-host.sh",
    "kind": "room-5b-cross-host-summary",
    "createdAtUtc": created_at,
    "roundId": round_id,
    "verdict": verdict,
    "exitCode": exit_code,
    "hostCount": len(loaded_hosts),
    "platforms": distinct_platforms,
    "crossPlatform": cross_platform,
    "shaVerification": {
        "status": sha_status,
        "sameSha": same_sha,
        "mixedSha": mixed_sha,
        "requireSameSha": require_same_sha,
        "uniqueShas": unique_shas,
        "byHost": shas_by_host,
    },
    "clockAlignment": {
        "referenceHostId": reference_host_id,
        "allAligned": all_aligned,
        "offsetConvention": "remote_minus_local_ms",
        "byHost": clock_by_host,
    },
    "controlPacketEvidence": {
        "presentHosts": sorted(cp_present_hosts),
        "totalPackets": total_control_packets,
        "unintendedEnableCount": total_unintended_enable,
    },
    "skewAnalysis": {
        "thresholdMs": skew_threshold_ms,
        "status": skew_status,
        "maxPointEstimateSkewMs": round(max_point_skew, 3) if phase_reports else None,
        "maxUpperBoundSkewMs": round(max_upper_skew, 3) if phase_reports else None,
        "phases": phase_reports,
    },
    "hosts": host_summaries,
    "failures": failures,
    "inconclusiveReasons": inconclusive_reasons,
    "warnings": warnings,
}

summary_path = os.path.join(out_dir, "summary.json")
with open(summary_path, "w", encoding="utf-8") as handle:
    json.dump(summary, handle, ensure_ascii=False, indent=2)
    handle.write("\n")

entries = []
total_bytes = 0
for current_root, dirnames, filenames in os.walk(out_dir, topdown=True, followlinks=False):
    dirnames.sort()
    for fname in sorted(filenames):
        full_path = os.path.join(current_root, fname)
        rel_posix = os.path.relpath(full_path, out_dir).replace(os.sep, "/")
        if rel_posix == "manifest.json":
            continue
        st = os.lstat(full_path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            die(1, "证据包内出现非普通文件：%s" % rel_posix)
        digest, size = sha256_file(full_path)
        total_bytes += size
        category = "summary" if rel_posix == "summary.json" else "input"
        entries.append({
            "path": rel_posix,
            "category": category,
            "bytes": size,
            "sha256": digest,
        })

entries.sort(key=lambda item: item["path"])
manifest = {
    "schemaVersion": 1,
    "tool": "room-5b-cross-host.sh",
    "createdAtUtc": created_at,
    "algorithm": "sha256",
    "fileCount": len(entries),
    "totalBytes": total_bytes,
    "files": entries,
}

manifest_path = os.path.join(out_dir, "manifest.json")
with open(manifest_path, "w", encoding="utf-8") as handle:
    json.dump(manifest, handle, ensure_ascii=False, indent=2)
    handle.write("\n")

print("[%s] 5B 跨主机证据汇总完成（hosts=%d，sha=%s，skewStatus=%s，unintendedEnable=%d）" % (
    verdict, len(loaded_hosts), sha_status, skew_status, total_unintended_enable
))
print("SUMMARY=%s" % summary_path)
print("MANIFEST=%s" % manifest_path)
if failures:
    for item in failures:
        print("[FAIL] %s" % item, file=sys.stderr)
if inconclusive_reasons:
    for item in inconclusive_reasons:
        print("[INCONCLUSIVE] %s" % item, file=sys.stderr)

sys.exit(exit_code)
PY

    return "${collect_rc}"
}

room_5b_cmd_verify() {
    local bundle_dir=""
    local require_pass=0

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --require-pass)
                require_pass=1
                shift
                ;;
            --python-bin)
                room_5b_require_arg_value "$1" "$#"
                ROOM_5B_PYTHON_BIN="$2"
                shift 2
                ;;
            -h|--help)
                room_5b_usage_verify
                matchsticks_exit_guard_exit 0
                ;;
            -*)
                room_5b_die 2 "verify 未知选项：$1"
                ;;
            *)
                if [ -n "${bundle_dir}" ]; then
                    room_5b_die 2 "verify 仅接受单个 <证据包目录> 参数"
                fi
                bundle_dir="$1"
                shift
                ;;
        esac
    done

    if [ -z "${bundle_dir}" ]; then
        room_5b_die 2 "verify 缺少 <证据包目录> 参数"
    fi
    if [ -L "${bundle_dir}" ] || [ ! -d "${bundle_dir}" ]; then
        room_5b_die 1 "证据包目录不存在或不是普通目录：${bundle_dir}"
    fi

    room_5b_require_python

    local verify_rc=0
    "${ROOM_5B_PYTHON_BIN}" -I - "${bundle_dir}" "${require_pass}" <<'PY' || verify_rc=$?
import hashlib
import json
import math
import os
import re
import stat
import sys

bundle_dir = sys.argv[1]
require_pass = sys.argv[2] == "1"
manifest_path = os.path.join(bundle_dir, "manifest.json")
summary_path = os.path.join(bundle_dir, "summary.json")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def fail(msg):
    print("room-5b-cross-host.sh verify: %s" % msg, file=sys.stderr)
    sys.exit(1)


def is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def is_strict_num(value):
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(value)
    )


def reject_duplicate_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError("重复的 JSON 键：%s" % key)
        obj[key] = val
    return obj


def reject_nonfinite(constant):
    raise ValueError("非法非有限数值：%s" % constant)


def load_strict_json(path, label):
    if not os.path.exists(path) or os.path.islink(path) or not os.path.isfile(path):
        fail("缺少有效的 %s" % label)
    try:
        with open(path, "rb") as handle:
            raw = handle.read().decode("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        fail("无法读取 %s：%s" % (label, exc))
    try:
        data = json.loads(
            raw,
            object_pairs_hook=reject_duplicate_keys,
            parse_constant=reject_nonfinite,
        )
    except ValueError as exc:
        fail("无法解析 %s：%s" % (label, exc))
    if not isinstance(data, dict):
        fail("%s 顶层必须是 JSON 对象" % label)
    return data


def is_safe_rel_path(rel):
    if not isinstance(rel, str) or not rel or rel.startswith("/") or "\\" in rel or "\x00" in rel:
        return False
    if rel == "manifest.json":
        return False
    for part in rel.split("/"):
        if part in ("", ".", ".."):
            return False
    return True


def has_symlink_component(root_dir, rel_posix):
    cur = root_dir
    for part in rel_posix.split("/"):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return True
    return False


def sha256_file(path):
    digest = hashlib.sha256()
    size = 0
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


manifest = load_strict_json(manifest_path, "manifest.json")

if not is_strict_int(manifest.get("schemaVersion")) or manifest.get("schemaVersion") != 1:
    fail("manifest.json 不支持的 schemaVersion：%r" % (manifest.get("schemaVersion"),))
if manifest.get("tool") != "room-5b-cross-host.sh":
    fail("manifest.json 的 tool 字段不匹配：%r" % (manifest.get("tool"),))
if manifest.get("algorithm") != "sha256":
    fail("manifest.json 不支持的校验算法：%r" % (manifest.get("algorithm"),))

files = manifest.get("files")
if not isinstance(files, list) or len(files) == 0:
    fail("manifest.json 的 files 字段必须是非空数组")
if not is_strict_int(manifest.get("fileCount")) or manifest.get("fileCount") != len(files):
    fail("manifest.json 的 fileCount（%r）与 files 长度（%d）不一致" % (manifest.get("fileCount"), len(files)))

failures = []
listed_paths = set()
sum_bytes = 0

for idx, entry in enumerate(files):
    if not isinstance(entry, dict):
        failures.append("manifest 条目 #%d 不是对象" % idx)
        continue
    rel = entry.get("path")
    expected_bytes = entry.get("bytes")
    expected_sha = entry.get("sha256")
    if not is_safe_rel_path(rel):
        failures.append("非法路径：%r" % (rel,))
        continue
    if rel in listed_paths:
        failures.append("重复路径：%s" % rel)
        continue
    listed_paths.add(rel)

    if not is_strict_int(expected_bytes) or expected_bytes < 0:
        failures.append("非法 bytes 字段：%s" % rel)
        continue
    if not isinstance(expected_sha, str) or not HEX64_RE.match(expected_sha):
        failures.append("非法 sha256 字段：%s" % rel)
        continue
    sum_bytes += expected_bytes

    if has_symlink_component(bundle_dir, rel):
        failures.append("符号链接被拒绝：%s" % rel)
        continue

    full_path = os.path.join(bundle_dir, *rel.split("/"))
    if not os.path.exists(full_path):
        failures.append("缺失文件：%s" % rel)
        continue
    st = os.lstat(full_path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        failures.append("不是普通文件：%s" % rel)
        continue

    actual_sha, actual_bytes = sha256_file(full_path)
    if actual_bytes != expected_bytes or actual_sha != expected_sha:
        failures.append(
            "校验不匹配（疑似篡改）：%s（expected=%s/%dB, actual=%s/%dB）"
            % (rel, expected_sha, expected_bytes, actual_sha, actual_bytes)
        )

if not is_strict_int(manifest.get("totalBytes")) or manifest.get("totalBytes") != sum_bytes:
    failures.append("totalBytes（%r）与文件字节总和（%d）不一致" % (manifest.get("totalBytes"), sum_bytes))

if "summary.json" not in listed_paths:
    failures.append("manifest.json 未登记必需的 summary.json")

# 检查包内是否有未登记文件、符号链接或特殊节点
for current_root, dirnames, filenames in os.walk(bundle_dir, topdown=True, followlinks=False):
    kept_dirs = []
    for dname in sorted(dirnames):
        full_d = os.path.join(current_root, dname)
        rel_d = os.path.relpath(full_d, bundle_dir).replace(os.sep, "/")
        if os.path.islink(full_d):
            failures.append("包内存在未允许的符号链接目录：%s" % rel_d)
            continue
        kept_dirs.append(dname)
    dirnames[:] = kept_dirs

    for fname in sorted(filenames):
        full_f = os.path.join(current_root, fname)
        rel_f = os.path.relpath(full_f, bundle_dir).replace(os.sep, "/")
        if rel_f == "manifest.json":
            continue
        st = os.lstat(full_f)
        if stat.S_ISLNK(st.st_mode):
            if rel_f not in listed_paths:
                failures.append("包内存在未允许的符号链接：%s" % rel_f)
            continue
        if not stat.S_ISREG(st.st_mode):
            failures.append("包内存在非普通文件：%s" % rel_f)
            continue
        if rel_f not in listed_paths:
            failures.append("未登记的多余文件：%s" % rel_f)

if failures:
    for item in failures:
        print("[FAIL] %s" % item, file=sys.stderr)
    sys.exit(1)

# 校验 summary.json 结构与结论自洽性
summary = load_strict_json(summary_path, "summary.json")

if not is_strict_int(summary.get("schemaVersion")) or summary.get("schemaVersion") != 1:
    failures.append("summary.json 不支持的 schemaVersion：%r" % (summary.get("schemaVersion"),))
if summary.get("tool") != "room-5b-cross-host.sh":
    failures.append("summary.json 的 tool 字段不匹配：%r" % (summary.get("tool"),))
if summary.get("kind") != "room-5b-cross-host-summary":
    failures.append("summary.json 的 kind 字段不匹配：%r" % (summary.get("kind"),))

verdict = summary.get("verdict")
if verdict not in ("PASS", "FAIL", "INCONCLUSIVE"):
    failures.append("summary.json 非法的 verdict：%r" % (verdict,))

hosts = summary.get("hosts")
sha_ver = summary.get("shaVerification")
clock_align = summary.get("clockAlignment")
cp_ev = summary.get("controlPacketEvidence")
skew_an = summary.get("skewAnalysis")
sum_failures = summary.get("failures")
sum_inconc = summary.get("inconclusiveReasons")

if not isinstance(hosts, list):
    failures.append("summary.json 的 hosts 必须是数组")
elif not is_strict_int(summary.get("hostCount")) or summary.get("hostCount") != len(hosts):
    failures.append("summary.json 的 hostCount 与 hosts 长度不一致")
if not isinstance(sha_ver, dict) or sha_ver.get("status") not in ("same_sha", "mixed_sha", "missing_sha"):
    failures.append("summary.json 的 shaVerification 无效")
if not isinstance(clock_align, dict) or not isinstance(clock_align.get("allAligned"), bool):
    failures.append("summary.json 的 clockAlignment 无效")
if not isinstance(cp_ev, dict) or not is_strict_int(cp_ev.get("unintendedEnableCount")):
    failures.append("summary.json 的 controlPacketEvidence 无效")
elif isinstance(hosts, list):
    host_en_sum = 0
    for h_entry in hosts:
        if not isinstance(h_entry, dict) or not isinstance(h_entry.get("controlPackets"), dict):
            failures.append("summary.json 的主机条目缺少 controlPackets")
            break
        ep = h_entry["controlPackets"].get("enabledPackets")
        if not is_strict_int(ep) or ep < 0:
            failures.append("summary.json 的主机 controlPackets.enabledPackets 无效")
            break
        host_en_sum += ep
    else:
        if host_en_sum != cp_ev["unintendedEnableCount"]:
            failures.append("summary.json 的 unintendedEnableCount 与各主机汇总不一致")
if not isinstance(skew_an, dict) or not is_strict_num(skew_an.get("thresholdMs")) or skew_an.get("thresholdMs") <= 0:
    failures.append("summary.json 的 skewAnalysis.thresholdMs 无效")
if not isinstance(skew_an, dict) or not isinstance(skew_an.get("phases"), list):
    failures.append("summary.json 的 skewAnalysis.phases 无效")
if not isinstance(sum_failures, list) or not isinstance(sum_inconc, list):
    failures.append("summary.json 的 failures 或 inconclusiveReasons 必须是数组")

# 自洽性反伪造检查：不允许结论与明细矛盾
if not failures:
    if verdict == "PASS":
        if len(hosts) < 2:
            failures.append("summary.json 自相矛盾：verdict=PASS 但主机数 < 2")
        if len(sum_failures) > 0:
            failures.append("summary.json 自相矛盾：verdict=PASS 但 failures 非空")
        if len(sum_inconc) > 0:
            failures.append("summary.json 自相矛盾：verdict=PASS 但 inconclusiveReasons 非空")
        if sha_ver.get("status") not in ("same_sha", "mixed_sha"):
            failures.append("summary.json 自相矛盾：verdict=PASS 但 shaVerification.status=%r" % (sha_ver.get("status"),))
        if clock_align["allAligned"] is not True:
            failures.append("summary.json 自相矛盾：verdict=PASS 但 clockAlignment.allAligned 为 false")
        if cp_ev["unintendedEnableCount"] != 0:
            failures.append("summary.json 自相矛盾：verdict=PASS 但存在未预期使能包")
        if skew_an.get("status") != "pass" or len(skew_an["phases"]) == 0:
            failures.append("summary.json 自相矛盾：verdict=PASS 但 skewAnalysis 未通过或无阶段数据")
        else:
            thr = float(skew_an["thresholdMs"])
            for p_entry in skew_an["phases"]:
                if not isinstance(p_entry, dict):
                    failures.append("summary.json 的阶段条目不是对象")
                    break
                ub = p_entry.get("upperBoundSkewMs")
                if not is_strict_num(ub) or float(ub) > thr or p_entry.get("status") != "pass":
                    failures.append("summary.json 自相矛盾：verdict=PASS 但阶段 %r 未满足偏差上界" % (p_entry.get("phase"),))
    elif verdict == "FAIL":
        if len(sum_failures) == 0:
            failures.append("summary.json 自相矛盾：verdict=FAIL 但 failures 为空")
    elif verdict == "INCONCLUSIVE":
        if len(sum_failures) > 0:
            failures.append("summary.json 自相矛盾：verdict=INCONCLUSIVE 但存在硬失败项")
        if len(sum_inconc) == 0:
            failures.append("summary.json 自相矛盾：verdict=INCONCLUSIVE 但 inconclusiveReasons 为空")

if failures:
    for item in failures:
        print("[FAIL] %s" % item, file=sys.stderr)
    sys.exit(1)

if require_pass and verdict != "PASS":
    print(
        "[FAIL] --require-pass 拒绝非 PASS 结论：verdict=%s（failures=%d，inconclusiveReasons=%d）"
        % (verdict, len(sum_failures), len(sum_inconc)),
        file=sys.stderr,
    )
    sys.exit(1)

print(
    "[PASS] 证据包完整性与结构校验通过（verdict=%s，%d 个文件，共 %d 字节）"
    % (verdict, len(listed_paths), sum_bytes)
)
PY
    return "${verify_rc}"
}

room_5b_main() {
    if [ "$#" -lt 1 ]; then
        room_5b_usage >&2
        exit 2
    fi

    local subcmd="$1"
    shift

    case "${subcmd}" in
        preflight)
            room_5b_cmd_preflight "$@"
            ;;
        collect)
            room_5b_cmd_collect "$@"
            ;;
        verify)
            room_5b_cmd_verify "$@"
            ;;
        -h|--help|help)
            room_5b_usage
            matchsticks_exit_guard_exit 0
            ;;
        *)
            echo "room-5b-cross-host.sh: 未知子命令：${subcmd}" >&2
            room_5b_usage >&2
            exit 2
            ;;
    esac
}

room_5b_main "$@"
matchsticks_exit_guard_finish
