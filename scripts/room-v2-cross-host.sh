#!/bin/bash
# scripts/room-v2-cross-host.sh — 显式门控的 MSRM v2 跨主机 TCP 多路与 P7 证据实验工具
#
# 安全与隔离边界（严格 fail-closed、零机器人使能、零 v1/单机影响）：
#   - 仅链接 DSCore / DSCoreFFI 调用 RoomV2RuntimeSession 与 RoomP7EvidenceExporter；
#   - 默认关闭：host / member / loopback 必须显式传入 --experimental-opt-in，否则直接拒绝并零套接字退出；
#   - 绝不控制或使能任何机器人，不触碰 DSClient / ControlWord / CoreBridge / MatchRoomBridge；
#   - 不内置任何主机名、SSH 别名、局域网/叠加网 IP 或个人路径；目标地址一律经 CLI 参数显式传入；
#   - P7 导出与校验严格拒绝符号链接、重复 JSON 键、哈希篡改与隐私泄露，并如实标注双机子集边界（6 机与 5C 真机未验证）。
#
# 用法：
#   scripts/room-v2-cross-host.sh build [--swift-bin <路径>] [--out <可执行文件>] [--force]
#   scripts/room-v2-cross-host.sh gate-check [--runner <可执行文件>]
#   scripts/room-v2-cross-host.sh host --experimental-opt-in [选项]
#   scripts/room-v2-cross-host.sh member --experimental-opt-in --host <IPv4> --port <端口> [选项]
#   scripts/room-v2-cross-host.sh verify-p7 --out <目录> --host-p7 <目录> --member-p7 <目录> [选项]
#   scripts/room-v2-cross-host.sh loopback --experimental-opt-in --out <目录> [选项]
#
# 退出码：
#   0  成功 / 校验通过
#   1  运行失败、安全断言不通过或 P7 校验失败
#   2  CLI 参数非法、缺少 --experimental-opt-in 或用法错误
set -euo pipefail

ROOM_V2_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOM_V2_REPO_ROOT="$(cd "${ROOM_V2_SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/exit-guard.sh
source "${ROOM_V2_SCRIPT_DIR}/exit-guard.sh"
if [ -f "${ROOM_V2_SCRIPT_DIR}/build-tuning.sh" ]; then
    # shellcheck source=scripts/build-tuning.sh
    source "${ROOM_V2_SCRIPT_DIR}/build-tuning.sh"
fi

export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

ROOM_V2_TMP_DIR=""
ROOM_V2_BG_PIDS=()
ROOM_V2_PYTHON_BIN="${ROOM_V2_PYTHON_BIN:-python3}"

room_v2_cleanup() {
    local pid=""
    for pid in ${ROOM_V2_BG_PIDS[@]+"${ROOM_V2_BG_PIDS[@]}"}; do
        [ -n "${pid}" ] || continue
        if kill -0 "${pid}" 2>/dev/null; then
            kill -TERM "${pid}" 2>/dev/null || true
            sleep 0.1
            kill -KILL "${pid}" 2>/dev/null || true
        fi
        wait "${pid}" 2>/dev/null || true
    done
    ROOM_V2_BG_PIDS=()
    if [ -n "${ROOM_V2_TMP_DIR}" ] && [ -d "${ROOM_V2_TMP_DIR}" ]; then
        rm -rf -- "${ROOM_V2_TMP_DIR}" || true
    fi
}

matchsticks_exit_guard_install room_v2_cleanup

room_v2_usage() {
    cat <<'EOF'
用法：
  scripts/room-v2-cross-host.sh build [--swift-bin <路径>] [--out <可执行文件>] [--force]
  scripts/room-v2-cross-host.sh gate-check [--runner <可执行文件>]
  scripts/room-v2-cross-host.sh host --experimental-opt-in [选项]
  scripts/room-v2-cross-host.sh member --experimental-opt-in --host <IPv4> --port <端口> [选项]
  scripts/room-v2-cross-host.sh verify-p7 --out <目录> --host-p7 <目录> --member-p7 <目录> [选项]
  scripts/room-v2-cross-host.sh loopback --experimental-opt-in --out <目录> [选项]

子命令：
  build       构建 DSCoreFFI（若已构建则复用）并编译独立实验运行器 room-v2-lab-runner。
  gate-check  验证 RoomV2RuntimeSession 默认 .disabled 门控 fail-closed 拒收建房、入房与未挂接导出。
  host        以显式 --experimental-opt-in 启动 MSRM v2 真实 TCP 房主试验并可选导出 P7 证据包。
  member      以显式 --experimental-opt-in 启动 MSRM v2 真实 TCP 成员试验（支持双路并联与单路断开保活）并可选导出 P7 证据包。
  verify-p7   调用 scripts/room-p7/room_p7.py 对房主与成员双份 P7 导出执行 plan / validate / import / verify / analyze。
  loopback    离线全流程双端回环（127.0.0.1:0）验证：门控检查 + 双路 TCP 单路断开保活 + Return 隔离 + 双向 Space 急停本机优先与零远程复位 + P7 联合校验。

安全说明：
  本工具默认 fail-closed，绝不使能任何机器人，不影响桌面 v1 生产路径，也不内置任何主机地址或个人路径。
EOF
}

room_v2_die() {
    local code="$1"
    shift
    echo "room-v2-cross-host.sh: $*" >&2
    exit "${code}"
}

room_v2_require_arg_value() {
    local flag="$1"
    local remaining="$2"
    if [ "${remaining}" -lt 2 ]; then
        room_v2_die 2 "选项 ${flag} 缺少参数值"
    fi
}

room_v2_is_nonneg_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

room_v2_is_pos_int() {
    room_v2_is_nonneg_int "$1" || return 1
    [ "$1" -gt 0 ]
}

room_v2_is_port_or_zero() {
    room_v2_is_nonneg_int "$1" || return 1
    [ "$1" -le 65535 ]
}

room_v2_is_port() {
    room_v2_is_pos_int "$1" || return 1
    [ "$1" -le 65535 ]
}

room_v2_is_room_code() {
    case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

room_v2_is_sha40() {
    case "$1" in
        *[!0-9a-f]*|'') return 1 ;;
        *) [ "${#1}" -eq 40 ] ;;
    esac
}

room_v2_is_label() {
    case "$1" in
        D[1-6]) return 0 ;;
        *) return 1 ;;
    esac
}

room_v2_is_scenario() {
    case "$1" in
        [A-E][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}

room_v2_is_ipv4() {
    local ip="$1"
    local o1="" o2="" o3="" o4="" extra=""
    local old_ifs="${IFS}"
    IFS='.'
    read -r o1 o2 o3 o4 extra <<EOF
${ip}
EOF
    IFS="${old_ifs}"
    [ -z "${extra}" ] || return 1
    local oct=""
    for oct in "${o1}" "${o2}" "${o3}" "${o4}"; do
        room_v2_is_nonneg_int "${oct}" || return 1
        [ "${oct}" -le 255 ] || return 1
    done
    return 0
}

room_v2_validate_bind() {
    local raw="$1"
    case "${raw}" in
        any|loopback) return 0 ;;
        iface:*)
            local ifname="${raw#iface:}"
            [ -n "${ifname}" ] || return 1
            case "${ifname}" in
                *[!A-Za-z0-9._:-]*) return 1 ;;
                *) return 0 ;;
            esac
            ;;
        *)
            room_v2_is_ipv4 "${raw}"
            ;;
    esac
}

room_v2_validate_output_dir_clean() {
    local flag="$1"
    local dir="$2"
    if [ -L "${dir}" ]; then
        room_v2_die 2 "${flag} 不能是符号链接：${dir}"
    fi
    if [ -e "${dir}" ]; then
        if [ ! -d "${dir}" ]; then
            room_v2_die 2 "${flag} 已存在且不是目录：${dir}"
        fi
        if [ -n "$(ls -A "${dir}" 2>/dev/null || true)" ]; then
            room_v2_die 2 "${flag} 目录必须不存在或为空（不覆盖已有证据）：${dir}"
        fi
    fi
}

room_v2_validate_output_file_safe() {
    local flag="$1"
    local path="$2"
    if [ -L "${path}" ] || [ -d "${path}" ]; then
        room_v2_die 2 "${flag} 不能是目录或符号链接：${path}"
    fi
    local parent=""
    parent="$(dirname "${path}")"
    if [ -L "${parent}" ]; then
        room_v2_die 2 "${flag} 的上级目录不能是符号链接：${parent}"
    fi
}

room_v2_resolve_swift_bins() {
    local override_swift="${1:-}"
    local host_os=""
    host_os="$(uname -s 2>/dev/null || echo unknown)"
    if [ "${host_os}" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi

    local chosen=""
    if [ -n "${override_swift}" ]; then
        chosen="${override_swift}"
    elif [ -n "${MATCHSTICKS_ROOM_V2_SWIFT_BIN:-}" ]; then
        chosen="${MATCHSTICKS_ROOM_V2_SWIFT_BIN}"
    elif [ "${host_os}" = "Linux" ] && [ -n "${MATCHSTICKS_DS_LINUX_SWIFT_BIN:-}" ]; then
        chosen="${MATCHSTICKS_DS_LINUX_SWIFT_BIN}"
    else
        chosen="swift"
    fi

    if ! command -v "${chosen}" >/dev/null 2>&1; then
        room_v2_die 1 "找不到 swift 可执行文件：${chosen}"
    fi
    local swift_abs=""
    swift_abs="$(command -v "${chosen}")"
    local swift_dir=""
    swift_dir="$(dirname "${swift_abs}")"
    local swiftc_abs=""
    if [ -x "${swift_dir}/swiftc" ]; then
        swiftc_abs="${swift_dir}/swiftc"
    elif command -v swiftc >/dev/null 2>&1; then
        swiftc_abs="$(command -v swiftc)"
    else
        room_v2_die 1 "找不到与 ${swift_abs} 配套的 swiftc"
    fi
    ROOM_V2_SWIFT_BIN="${swift_abs}"
    ROOM_V2_SWIFTC_BIN="${swiftc_abs}"
}

room_v2_default_runner_path() {
    printf '%s\n' "${ROOM_V2_REPO_ROOT}/.build/room-v2-cross-host/room-v2-lab-runner"
}

room_v2_run_swiftc() {
    local jobs=""
    if declare -F matchsticks_resolve_build_jobs >/dev/null 2>&1; then
        jobs="$(matchsticks_resolve_build_jobs)"
    fi
    if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
        if [ -n "${jobs}" ]; then
            matchsticks_run_build_cmd "${ROOM_V2_SWIFTC_BIN}" -j "${jobs}" "$@"
        else
            matchsticks_run_build_cmd "${ROOM_V2_SWIFTC_BIN}" "$@"
        fi
    elif [ -n "${jobs}" ]; then
        "${ROOM_V2_SWIFTC_BIN}" -j "${jobs}" "$@"
    else
        "${ROOM_V2_SWIFTC_BIN}" "$@"
    fi
}

room_v2_build_runner() {
    local override_swift="${1:-}"
    local out_bin="${2:-}"
    local force="${3:-0}"

    [ -n "${out_bin}" ] || out_bin="$(room_v2_default_runner_path)"
    room_v2_validate_output_file_safe "--out" "${out_bin}"
    room_v2_resolve_swift_bins "${override_swift}"

    local src="${ROOM_V2_SCRIPT_DIR}/room-v2-cross-host/v2_lab_runner.swift"
    if [ ! -f "${src}" ]; then
        room_v2_die 1 "找不到实验运行器源码：${src}"
    fi

    local bin_dir=""
    bin_dir="$(cd "${ROOM_V2_REPO_ROOT}" && "${ROOM_V2_SWIFT_BIN}" build --show-bin-path)"
    local ffi_lib=""
    if [ -f "${bin_dir}/libDSCoreFFI.dylib" ]; then
        ffi_lib="${bin_dir}/libDSCoreFFI.dylib"
    elif [ -f "${bin_dir}/libDSCoreFFI.so" ]; then
        ffi_lib="${bin_dir}/libDSCoreFFI.so"
    fi

    local has_module=0
    if [ -e "${bin_dir}/DSCoreFFI.swiftmodule" ] || [ -e "${bin_dir}/Modules/DSCoreFFI.swiftmodule" ]; then
        has_module=1
    fi

    if [ "${force}" -eq 1 ] || [ -z "${ffi_lib}" ] || [ "${has_module}" -ne 1 ]; then
        if declare -F matchsticks_run_build_cmd >/dev/null 2>&1; then
            (cd "${ROOM_V2_REPO_ROOT}" && matchsticks_run_build_cmd "${ROOM_V2_SWIFT_BIN}" build --product DSCoreFFI)
        else
            (cd "${ROOM_V2_REPO_ROOT}" && "${ROOM_V2_SWIFT_BIN}" build --product DSCoreFFI)
        fi
        bin_dir="$(cd "${ROOM_V2_REPO_ROOT}" && "${ROOM_V2_SWIFT_BIN}" build --show-bin-path)"
        if [ -f "${bin_dir}/libDSCoreFFI.dylib" ]; then
            ffi_lib="${bin_dir}/libDSCoreFFI.dylib"
        elif [ -f "${bin_dir}/libDSCoreFFI.so" ]; then
            ffi_lib="${bin_dir}/libDSCoreFFI.so"
        else
            room_v2_die 1 "构建 DSCoreFFI 后未在 ${bin_dir} 找到 libDSCoreFFI 动态库"
        fi
    fi

    if [ "${force}" -ne 1 ] && [ -x "${out_bin}" ] && [ "${out_bin}" -nt "${src}" ] && [ "${out_bin}" -nt "${ffi_lib}" ]; then
        ROOM_V2_BUILT_RUNNER="${out_bin}"
        return 0
    fi

    mkdir -p "$(dirname "${out_bin}")"
    local inc_flags=("-I" "${bin_dir}")
    if [ -d "${bin_dir}/Modules" ]; then
        inc_flags+=("-I" "${bin_dir}/Modules")
    fi
    room_v2_run_swiftc -swift-version 5 \
        "${inc_flags[@]}" \
        -L "${bin_dir}" -lDSCoreFFI \
        -Xlinker -rpath -Xlinker "${bin_dir}" \
        "${src}" \
        -o "${out_bin}"
    ROOM_V2_BUILT_RUNNER="${out_bin}"
}

room_v2_cmd_build() {
    local swift_bin=""
    local out_bin=""
    local force=0
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --swift-bin)
                room_v2_require_arg_value "$1" "$#"
                swift_bin="$2"
                shift 2
                ;;
            --out)
                room_v2_require_arg_value "$1" "$#"
                out_bin="$2"
                shift 2
                ;;
            --force)
                force=1
                shift
                ;;
            -h|--help)
                room_v2_usage
                matchsticks_exit_guard_exit 0
                ;;
            *)
                room_v2_die 2 "build 未知参数：$1"
                ;;
        esac
    done
    room_v2_build_runner "${swift_bin}" "${out_bin}" "${force}"
    printf '%s\n' "${ROOM_V2_BUILT_RUNNER}"
}

room_v2_cmd_gate_check() {
    local runner=""
    local swift_bin=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --runner)
                room_v2_require_arg_value "$1" "$#"
                runner="$2"
                shift 2
                ;;
            --swift-bin)
                room_v2_require_arg_value "$1" "$#"
                swift_bin="$2"
                shift 2
                ;;
            -h|--help)
                room_v2_usage
                matchsticks_exit_guard_exit 0
                ;;
            *)
                room_v2_die 2 "gate-check 未知参数：$1"
                ;;
        esac
    done
    if [ -z "${runner}" ]; then
        room_v2_build_runner "${swift_bin}" "" 0
        runner="${ROOM_V2_BUILT_RUNNER}"
    elif [ ! -x "${runner}" ]; then
        room_v2_die 1 "指定的 --runner 不可执行：${runner}"
    fi
    "${runner}" gate-check
}

room_v2_default_commit_sha() {
    local sha=""
    sha="$(git -C "${ROOM_V2_REPO_ROOT}" rev-parse HEAD 2>/dev/null | tr 'A-F' 'a-f' || true)"
    if room_v2_is_sha40 "${sha}"; then
        printf '%s\n' "${sha}"
    fi
}

room_v2_cmd_host() {
    local opt_in=0
    local runner=""
    local swift_bin=""
    local bind="loopback"
    local port="0"
    local room_code="000248"
    local room_id="1001"
    local display_name="V2-Host"
    local path_map=""
    local path_order="ethernet,wifi"
    local expect_paths="2"
    local drop_kind="ethernet"
    local sustain_ms="1100"
    local heartbeat_ms="120"
    local proof_ms="600"
    local peer_timeout_ms="2500"
    local confirm_timeout_ms="2000"
    local scenario="D01"
    local run_id="v2-cross-host-lab"
    local device_label="D1"
    local app_version="0.2.1-v2lab"
    local commit_sha=""
    local synthetic=0
    local interfaces="1,1,0"
    local p7_out=""
    local ready_file=""
    local summary_out=""
    local timeout_s="30"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --experimental-opt-in) opt_in=1; shift ;;
            --synthetic) synthetic=1; shift ;;
            --runner) room_v2_require_arg_value "$1" "$#"; runner="$2"; shift 2 ;;
            --swift-bin) room_v2_require_arg_value "$1" "$#"; swift_bin="$2"; shift 2 ;;
            --bind) room_v2_require_arg_value "$1" "$#"; bind="$2"; shift 2 ;;
            --port) room_v2_require_arg_value "$1" "$#"; port="$2"; shift 2 ;;
            --room-code) room_v2_require_arg_value "$1" "$#"; room_code="$2"; shift 2 ;;
            --room-id) room_v2_require_arg_value "$1" "$#"; room_id="$2"; shift 2 ;;
            --display-name) room_v2_require_arg_value "$1" "$#"; display_name="$2"; shift 2 ;;
            --path-map) room_v2_require_arg_value "$1" "$#"; path_map="$2"; shift 2 ;;
            --path-order) room_v2_require_arg_value "$1" "$#"; path_order="$2"; shift 2 ;;
            --expect-paths) room_v2_require_arg_value "$1" "$#"; expect_paths="$2"; shift 2 ;;
            --drop-kind) room_v2_require_arg_value "$1" "$#"; drop_kind="$2"; shift 2 ;;
            --sustain-ms) room_v2_require_arg_value "$1" "$#"; sustain_ms="$2"; shift 2 ;;
            --heartbeat-ms) room_v2_require_arg_value "$1" "$#"; heartbeat_ms="$2"; shift 2 ;;
            --proof-ms) room_v2_require_arg_value "$1" "$#"; proof_ms="$2"; shift 2 ;;
            --peer-timeout-ms) room_v2_require_arg_value "$1" "$#"; peer_timeout_ms="$2"; shift 2 ;;
            --confirm-timeout-ms) room_v2_require_arg_value "$1" "$#"; confirm_timeout_ms="$2"; shift 2 ;;
            --scenario) room_v2_require_arg_value "$1" "$#"; scenario="$2"; shift 2 ;;
            --run-id) room_v2_require_arg_value "$1" "$#"; run_id="$2"; shift 2 ;;
            --device-label) room_v2_require_arg_value "$1" "$#"; device_label="$2"; shift 2 ;;
            --app-version) room_v2_require_arg_value "$1" "$#"; app_version="$2"; shift 2 ;;
            --commit-sha) room_v2_require_arg_value "$1" "$#"; commit_sha="$2"; shift 2 ;;
            --interfaces) room_v2_require_arg_value "$1" "$#"; interfaces="$2"; shift 2 ;;
            --p7-out) room_v2_require_arg_value "$1" "$#"; p7_out="$2"; shift 2 ;;
            --ready-file) room_v2_require_arg_value "$1" "$#"; ready_file="$2"; shift 2 ;;
            --summary-out) room_v2_require_arg_value "$1" "$#"; summary_out="$2"; shift 2 ;;
            --timeout-s) room_v2_require_arg_value "$1" "$#"; timeout_s="$2"; shift 2 ;;
            -h|--help) room_v2_usage; matchsticks_exit_guard_exit 0 ;;
            *) room_v2_die 2 "host 未知参数：$1" ;;
        esac
    done

    if [ "${opt_in}" -ne 1 ]; then
        room_v2_die 2 "host 默认 fail-closed：必须显式指定 --experimental-opt-in 才允许启动 MSRM v2 会话"
    fi
    room_v2_validate_bind "${bind}" || room_v2_die 2 "非法的 --bind：${bind}"
    room_v2_is_port_or_zero "${port}" || room_v2_die 2 "非法的 --port：${port}"
    room_v2_is_room_code "${room_code}" || room_v2_die 2 "非法的 --room-code（需 6 位数字）：${room_code}"
    room_v2_is_pos_int "${room_id}" || room_v2_die 2 "非法的 --room-id：${room_id}"
    case "${expect_paths}" in 1|2) ;; *) room_v2_die 2 "--expect-paths 仅支持 1 或 2：${expect_paths}" ;; esac
    case "${drop_kind}" in ethernet|wifi) ;; *) room_v2_die 2 "--drop-kind 仅支持 ethernet 或 wifi：${drop_kind}" ;; esac
    room_v2_is_pos_int "${sustain_ms}" || room_v2_die 2 "非法的 --sustain-ms：${sustain_ms}"
    room_v2_is_pos_int "${timeout_s}" || room_v2_die 2 "非法的 --timeout-s：${timeout_s}"
    room_v2_is_scenario "${scenario}" || room_v2_die 2 "非法的 --scenario：${scenario}"
    room_v2_is_label "${device_label}" || room_v2_die 2 "非法的 --device-label（需 D1..D6）：${device_label}"
    if [ -n "${p7_out}" ]; then
        room_v2_validate_output_dir_clean "--p7-out" "${p7_out}"
        [ -n "${commit_sha}" ] || commit_sha="$(room_v2_default_commit_sha)"
        room_v2_is_sha40 "${commit_sha}" || room_v2_die 2 "--commit-sha 必须是 40 位小写十六进制 SHA"
    fi
    [ -z "${ready_file}" ] || room_v2_validate_output_file_safe "--ready-file" "${ready_file}"
    [ -z "${summary_out}" ] || room_v2_validate_output_file_safe "--summary-out" "${summary_out}"

    if [ -z "${runner}" ]; then
        room_v2_build_runner "${swift_bin}" "" 0
        runner="${ROOM_V2_BUILT_RUNNER}"
    elif [ ! -x "${runner}" ]; then
        room_v2_die 1 "指定的 --runner 不可执行：${runner}"
    fi

    local cmd=(
        "${runner}" host --experimental-opt-in
        --bind "${bind}" --port "${port}"
        --room-code "${room_code}" --room-id "${room_id}"
        --display-name "${display_name}"
        --path-order "${path_order}" --expect-paths "${expect_paths}"
        --drop-kind "${drop_kind}" --sustain-ms "${sustain_ms}"
        --heartbeat-ms "${heartbeat_ms}" --proof-ms "${proof_ms}"
        --peer-timeout-ms "${peer_timeout_ms}" --confirm-timeout-ms "${confirm_timeout_ms}"
        --scenario "${scenario}" --run-id "${run_id}"
        --device-label "${device_label}" --app-version "${app_version}"
        --interfaces "${interfaces}" --timeout-s "${timeout_s}"
    )
    [ -z "${path_map}" ] || cmd+=(--path-map "${path_map}")
    [ -z "${commit_sha}" ] || cmd+=(--commit-sha "${commit_sha}")
    [ "${synthetic}" -ne 1 ] || cmd+=(--synthetic)
    [ -z "${p7_out}" ] || cmd+=(--p7-out "${p7_out}")
    [ -z "${ready_file}" ] || cmd+=(--ready-file "${ready_file}")
    [ -z "${summary_out}" ] || cmd+=(--summary-out "${summary_out}")

    "${cmd[@]}"
}

room_v2_cmd_member() {
    local opt_in=0
    local runner=""
    local swift_bin=""
    local room_code="000248"
    local host_ip=""
    local port=""
    local bind_primary=""
    local primary_kind="ethernet"
    local host2_ip=""
    local port2=""
    local bind_secondary=""
    local secondary_kind="wifi"
    local drop_kind="ethernet"
    local hold_after_drop_ms="750"
    local display_name="V2-Member"
    local heartbeat_ms="120"
    local proof_ms="600"
    local peer_timeout_ms="2500"
    local confirm_timeout_ms="2000"
    local scenario="D01"
    local run_id="v2-cross-host-lab"
    local device_label="D2"
    local app_version="0.2.1-v2lab"
    local commit_sha=""
    local synthetic=0
    local interfaces="1,1,0"
    local p7_out=""
    local summary_out=""
    local timeout_s="30"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --experimental-opt-in) opt_in=1; shift ;;
            --synthetic) synthetic=1; shift ;;
            --runner) room_v2_require_arg_value "$1" "$#"; runner="$2"; shift 2 ;;
            --swift-bin) room_v2_require_arg_value "$1" "$#"; swift_bin="$2"; shift 2 ;;
            --room-code) room_v2_require_arg_value "$1" "$#"; room_code="$2"; shift 2 ;;
            --host) room_v2_require_arg_value "$1" "$#"; host_ip="$2"; shift 2 ;;
            --port) room_v2_require_arg_value "$1" "$#"; port="$2"; shift 2 ;;
            --bind-primary) room_v2_require_arg_value "$1" "$#"; bind_primary="$2"; shift 2 ;;
            --primary-kind) room_v2_require_arg_value "$1" "$#"; primary_kind="$2"; shift 2 ;;
            --host2) room_v2_require_arg_value "$1" "$#"; host2_ip="$2"; shift 2 ;;
            --port2) room_v2_require_arg_value "$1" "$#"; port2="$2"; shift 2 ;;
            --bind-secondary) room_v2_require_arg_value "$1" "$#"; bind_secondary="$2"; shift 2 ;;
            --secondary-kind) room_v2_require_arg_value "$1" "$#"; secondary_kind="$2"; shift 2 ;;
            --drop-kind) room_v2_require_arg_value "$1" "$#"; drop_kind="$2"; shift 2 ;;
            --hold-after-drop-ms) room_v2_require_arg_value "$1" "$#"; hold_after_drop_ms="$2"; shift 2 ;;
            --display-name) room_v2_require_arg_value "$1" "$#"; display_name="$2"; shift 2 ;;
            --heartbeat-ms) room_v2_require_arg_value "$1" "$#"; heartbeat_ms="$2"; shift 2 ;;
            --proof-ms) room_v2_require_arg_value "$1" "$#"; proof_ms="$2"; shift 2 ;;
            --peer-timeout-ms) room_v2_require_arg_value "$1" "$#"; peer_timeout_ms="$2"; shift 2 ;;
            --confirm-timeout-ms) room_v2_require_arg_value "$1" "$#"; confirm_timeout_ms="$2"; shift 2 ;;
            --scenario) room_v2_require_arg_value "$1" "$#"; scenario="$2"; shift 2 ;;
            --run-id) room_v2_require_arg_value "$1" "$#"; run_id="$2"; shift 2 ;;
            --device-label) room_v2_require_arg_value "$1" "$#"; device_label="$2"; shift 2 ;;
            --app-version) room_v2_require_arg_value "$1" "$#"; app_version="$2"; shift 2 ;;
            --commit-sha) room_v2_require_arg_value "$1" "$#"; commit_sha="$2"; shift 2 ;;
            --interfaces) room_v2_require_arg_value "$1" "$#"; interfaces="$2"; shift 2 ;;
            --p7-out) room_v2_require_arg_value "$1" "$#"; p7_out="$2"; shift 2 ;;
            --summary-out) room_v2_require_arg_value "$1" "$#"; summary_out="$2"; shift 2 ;;
            --timeout-s) room_v2_require_arg_value "$1" "$#"; timeout_s="$2"; shift 2 ;;
            -h|--help) room_v2_usage; matchsticks_exit_guard_exit 0 ;;
            *) room_v2_die 2 "member 未知参数：$1" ;;
        esac
    done

    if [ "${opt_in}" -ne 1 ]; then
        room_v2_die 2 "member 默认 fail-closed：必须显式指定 --experimental-opt-in 才允许启动 MSRM v2 成员会话"
    fi
    [ -n "${host_ip}" ] || room_v2_die 2 "member 缺少 --host <IPv4>"
    room_v2_is_ipv4 "${host_ip}" || room_v2_die 2 "非法的 --host IPv4：${host_ip}"
    room_v2_is_port "${port}" || room_v2_die 2 "非法的 --port：${port:-<空>}"
    room_v2_is_room_code "${room_code}" || room_v2_die 2 "非法的 --room-code（需 6 位数字）：${room_code}"
    [ -z "${bind_primary}" ] || room_v2_validate_bind "${bind_primary}" || room_v2_die 2 "非法的 --bind-primary：${bind_primary}"
    case "${primary_kind}" in ethernet|wifi) ;; *) room_v2_die 2 "--primary-kind 仅支持 ethernet 或 wifi：${primary_kind}" ;; esac
    [ -z "${host2_ip}" ] || room_v2_is_ipv4 "${host2_ip}" || room_v2_die 2 "非法的 --host2 IPv4：${host2_ip}"
    [ -z "${port2}" ] || room_v2_is_port "${port2}" || room_v2_die 2 "非法的 --port2：${port2}"
    [ -z "${bind_secondary}" ] || room_v2_validate_bind "${bind_secondary}" || room_v2_die 2 "非法的 --bind-secondary：${bind_secondary}"
    case "${secondary_kind}" in ethernet|wifi|none) ;; *) room_v2_die 2 "--secondary-kind 仅支持 ethernet、wifi 或 none：${secondary_kind}" ;; esac
    case "${drop_kind}" in ethernet|wifi|none) ;; *) room_v2_die 2 "--drop-kind 仅支持 ethernet、wifi 或 none：${drop_kind}" ;; esac
    room_v2_is_pos_int "${hold_after_drop_ms}" || room_v2_die 2 "非法的 --hold-after-drop-ms：${hold_after_drop_ms}"
    room_v2_is_pos_int "${timeout_s}" || room_v2_die 2 "非法的 --timeout-s：${timeout_s}"
    room_v2_is_scenario "${scenario}" || room_v2_die 2 "非法的 --scenario：${scenario}"
    room_v2_is_label "${device_label}" || room_v2_die 2 "非法的 --device-label（需 D1..D6）：${device_label}"
    if [ -n "${p7_out}" ]; then
        room_v2_validate_output_dir_clean "--p7-out" "${p7_out}"
        [ -n "${commit_sha}" ] || commit_sha="$(room_v2_default_commit_sha)"
        room_v2_is_sha40 "${commit_sha}" || room_v2_die 2 "--commit-sha 必须是 40 位小写十六进制 SHA"
    fi
    [ -z "${summary_out}" ] || room_v2_validate_output_file_safe "--summary-out" "${summary_out}"

    if [ -z "${runner}" ]; then
        room_v2_build_runner "${swift_bin}" "" 0
        runner="${ROOM_V2_BUILT_RUNNER}"
    elif [ ! -x "${runner}" ]; then
        room_v2_die 1 "指定的 --runner 不可执行：${runner}"
    fi

    local cmd=(
        "${runner}" member --experimental-opt-in
        --room-code "${room_code}"
        --host "${host_ip}" --port "${port}"
        --primary-kind "${primary_kind}" --secondary-kind "${secondary_kind}"
        --drop-kind "${drop_kind}" --hold-after-drop-ms "${hold_after_drop_ms}"
        --display-name "${display_name}"
        --heartbeat-ms "${heartbeat_ms}" --proof-ms "${proof_ms}"
        --peer-timeout-ms "${peer_timeout_ms}" --confirm-timeout-ms "${confirm_timeout_ms}"
        --scenario "${scenario}" --run-id "${run_id}"
        --device-label "${device_label}" --app-version "${app_version}"
        --interfaces "${interfaces}" --timeout-s "${timeout_s}"
    )
    [ -z "${bind_primary}" ] || cmd+=(--bind-primary "${bind_primary}")
    [ -z "${host2_ip}" ] || cmd+=(--host2 "${host2_ip}")
    [ -z "${port2}" ] || cmd+=(--port2 "${port2}")
    [ -z "${bind_secondary}" ] || cmd+=(--bind-secondary "${bind_secondary}")
    [ -z "${commit_sha}" ] || cmd+=(--commit-sha "${commit_sha}")
    [ "${synthetic}" -ne 1 ] || cmd+=(--synthetic)
    [ -z "${p7_out}" ] || cmd+=(--p7-out "${p7_out}")
    [ -z "${summary_out}" ] || cmd+=(--summary-out "${summary_out}")

    "${cmd[@]}"
}

room_v2_cmd_verify_p7() {
    local out_dir=""
    local host_p7=""
    local member_p7=""
    local host_label="D1"
    local member_label="D2"
    local scenario="D01"
    local deterministic=0
    local heartbeat_ms="120"
    local proof_ms="600"
    local peer_timeout_ms="2500"
    local confirm_timeout_ms="2000"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --out) room_v2_require_arg_value "$1" "$#"; out_dir="$2"; shift 2 ;;
            --host-p7) room_v2_require_arg_value "$1" "$#"; host_p7="$2"; shift 2 ;;
            --member-p7) room_v2_require_arg_value "$1" "$#"; member_p7="$2"; shift 2 ;;
            --host-label) room_v2_require_arg_value "$1" "$#"; host_label="$2"; shift 2 ;;
            --member-label) room_v2_require_arg_value "$1" "$#"; member_label="$2"; shift 2 ;;
            --scenario) room_v2_require_arg_value "$1" "$#"; scenario="$2"; shift 2 ;;
            --heartbeat-ms) room_v2_require_arg_value "$1" "$#"; heartbeat_ms="$2"; shift 2 ;;
            --proof-ms) room_v2_require_arg_value "$1" "$#"; proof_ms="$2"; shift 2 ;;
            --peer-timeout-ms) room_v2_require_arg_value "$1" "$#"; peer_timeout_ms="$2"; shift 2 ;;
            --confirm-timeout-ms) room_v2_require_arg_value "$1" "$#"; confirm_timeout_ms="$2"; shift 2 ;;
            --deterministic) deterministic=1; shift ;;
            -h|--help) room_v2_usage; matchsticks_exit_guard_exit 0 ;;
            *) room_v2_die 2 "verify-p7 未知参数：$1" ;;
        esac
    done

    [ -n "${out_dir}" ] || room_v2_die 2 "verify-p7 缺少 --out <目录>"
    [ -n "${host_p7}" ] || room_v2_die 2 "verify-p7 缺少 --host-p7 <目录>"
    [ -n "${member_p7}" ] || room_v2_die 2 "verify-p7 缺少 --member-p7 <目录>"
    room_v2_validate_output_dir_clean "--out" "${out_dir}"
    room_v2_is_label "${host_label}" || room_v2_die 2 "非法的 --host-label：${host_label}"
    room_v2_is_label "${member_label}" || room_v2_die 2 "非法的 --member-label：${member_label}"
    room_v2_is_scenario "${scenario}" || room_v2_die 2 "非法的 --scenario：${scenario}"

    if ! command -v "${ROOM_V2_PYTHON_BIN}" >/dev/null 2>&1; then
        room_v2_die 1 "找不到 python3：${ROOM_V2_PYTHON_BIN}"
    fi
    local verifier="${ROOM_V2_SCRIPT_DIR}/room-v2-cross-host/verify_p7_pair.py"
    local room_p7="${ROOM_V2_SCRIPT_DIR}/room-p7/room_p7.py"
    [ -f "${verifier}" ] || room_v2_die 1 "找不到 ${verifier}"
    [ -f "${room_p7}" ] || room_v2_die 1 "找不到 ${room_p7}"

    local cmd=(
        "${ROOM_V2_PYTHON_BIN}" -I "${verifier}"
        --out "${out_dir}"
        --host-p7 "${host_p7}"
        --member-p7 "${member_p7}"
        --host-label "${host_label}"
        --member-label "${member_label}"
        --scenario "${scenario}"
        --room-p7 "${room_p7}"
        --heartbeat-ms "${heartbeat_ms}"
        --proof-ms "${proof_ms}"
        --peer-timeout-ms "${peer_timeout_ms}"
        --confirm-timeout-ms "${confirm_timeout_ms}"
    )
    [ "${deterministic}" -ne 1 ] || cmd+=(--deterministic)
    "${cmd[@]}"
}

room_v2_cmd_loopback() {
    local opt_in=0
    local out_dir=""
    local runner=""
    local swift_bin=""
    local room_code="000248"
    local run_id="v2-loopback-01"
    local scenario="D01"
    local commit_sha=""
    local app_version="0.2.1-v2lab"
    local drop_kind="ethernet"
    local sustain_ms="900"
    local hold_after_drop_ms="700"
    local timeout_s="30"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --experimental-opt-in) opt_in=1; shift ;;
            --out) room_v2_require_arg_value "$1" "$#"; out_dir="$2"; shift 2 ;;
            --runner) room_v2_require_arg_value "$1" "$#"; runner="$2"; shift 2 ;;
            --swift-bin) room_v2_require_arg_value "$1" "$#"; swift_bin="$2"; shift 2 ;;
            --room-code) room_v2_require_arg_value "$1" "$#"; room_code="$2"; shift 2 ;;
            --run-id) room_v2_require_arg_value "$1" "$#"; run_id="$2"; shift 2 ;;
            --scenario) room_v2_require_arg_value "$1" "$#"; scenario="$2"; shift 2 ;;
            --commit-sha) room_v2_require_arg_value "$1" "$#"; commit_sha="$2"; shift 2 ;;
            --app-version) room_v2_require_arg_value "$1" "$#"; app_version="$2"; shift 2 ;;
            --drop-kind) room_v2_require_arg_value "$1" "$#"; drop_kind="$2"; shift 2 ;;
            --sustain-ms) room_v2_require_arg_value "$1" "$#"; sustain_ms="$2"; shift 2 ;;
            --hold-after-drop-ms) room_v2_require_arg_value "$1" "$#"; hold_after_drop_ms="$2"; shift 2 ;;
            --timeout-s) room_v2_require_arg_value "$1" "$#"; timeout_s="$2"; shift 2 ;;
            -h|--help) room_v2_usage; matchsticks_exit_guard_exit 0 ;;
            *) room_v2_die 2 "loopback 未知参数：$1" ;;
        esac
    done

    if [ "${opt_in}" -ne 1 ]; then
        room_v2_die 2 "loopback 默认 fail-closed：必须显式指定 --experimental-opt-in 才允许运行回环试验"
    fi
    [ -n "${out_dir}" ] || room_v2_die 2 "loopback 缺少 --out <目录>"
    room_v2_validate_output_dir_clean "--out" "${out_dir}"
    room_v2_is_room_code "${room_code}" || room_v2_die 2 "非法的 --room-code：${room_code}"
    room_v2_is_scenario "${scenario}" || room_v2_die 2 "非法的 --scenario：${scenario}"
    case "${drop_kind}" in ethernet|wifi) ;; *) room_v2_die 2 "--drop-kind 仅支持 ethernet 或 wifi：${drop_kind}" ;; esac
    [ -n "${commit_sha}" ] || commit_sha="$(room_v2_default_commit_sha)"
    if [ -z "${commit_sha}" ]; then
        commit_sha="0000000000000000000000000000000000000000"
    fi
    room_v2_is_sha40 "${commit_sha}" || room_v2_die 2 "--commit-sha 必须是 40 位小写十六进制 SHA"

    if [ -z "${runner}" ]; then
        room_v2_build_runner "${swift_bin}" "" 0
        runner="${ROOM_V2_BUILT_RUNNER}"
    elif [ ! -x "${runner}" ]; then
        room_v2_die 1 "指定的 --runner 不可执行：${runner}"
    fi

    mkdir -p "${out_dir}"
    local ready_file="${out_dir}/host-ready.json"
    local host_p7="${out_dir}/p7-host"
    local member_p7="${out_dir}/p7-member"
    local p7_verified="${out_dir}/p7-verified"

    "${runner}" gate-check > "${out_dir}/gate-check.json"

    "${runner}" host --experimental-opt-in \
        --bind loopback --port 0 \
        --room-code "${room_code}" \
        --path-order "ethernet,wifi" \
        --expect-paths 2 \
        --drop-kind "${drop_kind}" \
        --sustain-ms "${sustain_ms}" \
        --scenario "${scenario}" \
        --run-id "${run_id}" \
        --device-label D1 \
        --app-version "${app_version}" \
        --commit-sha "${commit_sha}" \
        --synthetic \
        --interfaces "1,1,0" \
        --p7-out "${host_p7}" \
        --ready-file "${ready_file}" \
        --summary-out "${out_dir}/host-summary.json" \
        --timeout-s "${timeout_s}" \
        >"${out_dir}/host.stdout" 2>"${out_dir}/host.stderr" &
    local host_pid=$!
    ROOM_V2_BG_PIDS+=("${host_pid}")

    local wait_i=0
    while [ ! -f "${ready_file}" ] && [ "${wait_i}" -lt 200 ]; do
        if ! kill -0 "${host_pid}" 2>/dev/null; then
            cat "${out_dir}/host.stderr" >&2 || true
            room_v2_die 1 "loopback 房主进程提前退出"
        fi
        sleep 0.05
        wait_i=$((wait_i + 1))
    done
    if [ ! -f "${ready_file}" ]; then
        room_v2_die 1 "等待 loopback 房主监听就绪超时"
    fi

    local bound_port=""
    bound_port="$("${ROOM_V2_PYTHON_BIN}" -I -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["port"])' "${ready_file}")"
    room_v2_is_port "${bound_port}" || room_v2_die 1 "房主返回了非法端口：${bound_port}"

    local loopback_addr="127.0.0.1"
    "${runner}" member --experimental-opt-in \
        --room-code "${room_code}" \
        --host "${loopback_addr}" --port "${bound_port}" \
        --bind-primary loopback --primary-kind ethernet \
        --host2 "${loopback_addr}" --port2 "${bound_port}" \
        --bind-secondary loopback --secondary-kind wifi \
        --drop-kind "${drop_kind}" \
        --hold-after-drop-ms "${hold_after_drop_ms}" \
        --scenario "${scenario}" \
        --run-id "${run_id}" \
        --device-label D2 \
        --app-version "${app_version}" \
        --commit-sha "${commit_sha}" \
        --synthetic \
        --interfaces "1,1,0" \
        --p7-out "${member_p7}" \
        --summary-out "${out_dir}/member-summary.json" \
        --timeout-s "${timeout_s}" \
        >"${out_dir}/member.stdout" 2>"${out_dir}/member.stderr" &
    local member_pid=$!
    ROOM_V2_BG_PIDS+=("${member_pid}")

    local member_rc=0
    local host_rc=0
    wait "${member_pid}" || member_rc=$?
    wait "${host_pid}" || host_rc=$?
    ROOM_V2_BG_PIDS=()

    if [ "${member_rc}" -ne 0 ] || [ "${host_rc}" -ne 0 ]; then
        echo "loopback 失败（host_rc=${host_rc}，member_rc=${member_rc}）" >&2
        [ ! -s "${out_dir}/host.stderr" ] || cat "${out_dir}/host.stderr" >&2
        [ ! -s "${out_dir}/member.stderr" ] || cat "${out_dir}/member.stderr" >&2
        exit 1
    fi

    room_v2_cmd_verify_p7 \
        --out "${p7_verified}" \
        --host-p7 "${host_p7}" \
        --member-p7 "${member_p7}" \
        --host-label D1 \
        --member-label D2 \
        --scenario "${scenario}" \
        --deterministic > "${out_dir}/verify-p7.stdout"

    cat "${p7_verified}/two-host-p7-summary.json"
}

if [ "$#" -lt 1 ]; then
    room_v2_usage >&2
    exit 2
fi

SUBCMD="$1"
shift
case "${SUBCMD}" in
    build) room_v2_cmd_build "$@" ;;
    gate-check) room_v2_cmd_gate_check "$@" ;;
    host) room_v2_cmd_host "$@" ;;
    member) room_v2_cmd_member "$@" ;;
    verify-p7) room_v2_cmd_verify_p7 "$@" ;;
    loopback) room_v2_cmd_loopback "$@" ;;
    -h|--help)
        room_v2_usage
        matchsticks_exit_guard_exit 0
        ;;
    *)
        room_v2_die 2 "未知子命令：${SUBCMD}"
        ;;
esac

matchsticks_exit_guard_finish
