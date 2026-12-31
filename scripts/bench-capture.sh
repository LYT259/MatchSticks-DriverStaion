#!/bin/bash
# scripts/bench-capture.sh — 真机台架预检与只读取证打包工具
#
# 安全边界（严格只读）：
#   - 零机器人控制、零使能指令、零 UDP 报文注入
#   - 不修改 /Applications/MatchSticks Driver Station.app、不写用户设置（UserDefaults）、不改动数据目录
#   - 仅调用只读检查命令（codesign --verify、lipo -archs、plutil -extract、lsof、ifconfig、netstat、sw_vers、pgrep）
#     及可选的被动抓包（tcpdump，仅在显式传 --tcpdump 时启动，收尾按记下的 PID 有界退出）
#   - 复制证据时不跟随符号链接、不读取管道/设备节点，元数据与清单不记录本机主机名或用户主目录路径
#
# 用法：
#   scripts/bench-capture.sh preflight [选项]
#   scripts/bench-capture.sh capture --out <目录> [选项]
#   scripts/bench-capture.sh verify <证据包目录>
set -euo pipefail

BENCH_CAPTURE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/exit-guard.sh
source "${BENCH_CAPTURE_SCRIPT_DIR}/exit-guard.sh"

# 运行态（供清理钩子有界收尾）
BENCH_TCPDUMP_PID=""
BENCH_TCPDUMP_USE_SUDO=0
BENCH_TCPDUMP_SHUTDOWN_TIMEOUT="${BENCH_CAPTURE_TCPDUMP_SHUTDOWN_TIMEOUT:-5}"
BENCH_TCPDUMP_SHUTDOWN_STATUS="skipped"
BENCH_CAPTURE_STOP_REQUESTED=0
BENCH_CAPTURE_STOP_SIGNAL=""
BENCH_TMP_DIR=""

# 工具注入默认值（便于离线测试）
BENCH_CODESIGN_BIN="${BENCH_CAPTURE_CODESIGN_BIN:-codesign}"
BENCH_LIPO_BIN="${BENCH_CAPTURE_LIPO_BIN:-lipo}"
BENCH_PLUTIL_BIN="${BENCH_CAPTURE_PLUTIL_BIN:-plutil}"
BENCH_LSOF_BIN="${BENCH_CAPTURE_LSOF_BIN:-lsof}"
BENCH_IFCONFIG_BIN="${BENCH_CAPTURE_IFCONFIG_BIN:-ifconfig}"
BENCH_NETSTAT_BIN="${BENCH_CAPTURE_NETSTAT_BIN:-netstat}"
BENCH_SW_VERS_BIN="${BENCH_CAPTURE_SW_VERS_BIN:-sw_vers}"
BENCH_UNAME_BIN="${BENCH_CAPTURE_UNAME_BIN:-uname}"
BENCH_PGREP_BIN="${BENCH_CAPTURE_PGREP_BIN:-pgrep}"
BENCH_TCPDUMP_BIN="${BENCH_CAPTURE_TCPDUMP_BIN:-tcpdump}"
BENCH_SUDO_BIN="${BENCH_CAPTURE_SUDO_BIN:-sudo}"

BENCH_BPF_FILTER="udp port 1110 or udp port 1150 or udp port 5353 or tcp port 1740 or tcp port 80"

bench_tcpdump_signal() {
    local sig="$1"
    local pid="$2"
    if [ "${BENCH_TCPDUMP_USE_SUDO}" -eq 1 ]; then
        "${BENCH_SUDO_BIN}" -n kill "-${sig}" "${pid}" 2>/dev/null
    else
        kill "-${sig}" "${pid}" 2>/dev/null
    fi
}

bench_tcpdump_is_alive() {
    local pid="$1"
    bench_tcpdump_signal 0 "${pid}"
}

bench_stop_tcpdump_bounded() {
    local pid="${BENCH_TCPDUMP_PID}"
    if [ -z "${pid}" ]; then
        BENCH_TCPDUMP_USE_SUDO=0
        return 0
    fi
    BENCH_TCPDUMP_PID=""

    if ! bench_tcpdump_is_alive "${pid}"; then
        wait "${pid}" 2>/dev/null || true
        if [ "${BENCH_TCPDUMP_SHUTDOWN_STATUS}" = "running" ]; then
            BENCH_TCPDUMP_SHUTDOWN_STATUS="exited_before_stop"
        fi
        BENCH_TCPDUMP_USE_SUDO=0
        return 0
    fi

    bench_tcpdump_signal TERM "${pid}" || true
    local max_ticks=$((BENCH_TCPDUMP_SHUTDOWN_TIMEOUT * 10))
    if [ "${max_ticks}" -lt 1 ]; then
        max_ticks=10
    fi
    local tick=0
    while [ "${tick}" -lt "${max_ticks}" ]; do
        if ! bench_tcpdump_is_alive "${pid}"; then
            wait "${pid}" 2>/dev/null || true
            BENCH_TCPDUMP_SHUTDOWN_STATUS="sigterm_clean"
            BENCH_TCPDUMP_USE_SUDO=0
            return 0
        fi
        sleep 0.1
        tick=$((tick + 1))
    done

    if bench_tcpdump_is_alive "${pid}"; then
        bench_tcpdump_signal KILL "${pid}" || true
        local kill_tick=0
        while [ "${kill_tick}" -lt 20 ]; do
            if ! bench_tcpdump_is_alive "${pid}"; then
                break
            fi
            sleep 0.1
            kill_tick=$((kill_tick + 1))
        done
        wait "${pid}" 2>/dev/null || true
        BENCH_TCPDUMP_SHUTDOWN_STATUS="sigkill_after_timeout"
        BENCH_TCPDUMP_USE_SUDO=0
        return 0
    fi

    wait "${pid}" 2>/dev/null || true
    BENCH_TCPDUMP_SHUTDOWN_STATUS="sigterm_clean"
    BENCH_TCPDUMP_USE_SUDO=0
    return 0
}

bench_capture_cleanup() {
    bench_stop_tcpdump_bounded || true
    if [ -n "${BENCH_TMP_DIR}" ] && [ -d "${BENCH_TMP_DIR}" ]; then
        rm -rf -- "${BENCH_TMP_DIR}" || true
    fi
}

matchsticks_exit_guard_install bench_capture_cleanup

bench_on_capture_signal() {
    BENCH_CAPTURE_STOP_SIGNAL="$1"
    BENCH_CAPTURE_STOP_REQUESTED=1
}

bench_usage() {
    cat <<'EOF'
用法：
  scripts/bench-capture.sh preflight [选项]
  scripts/bench-capture.sh capture --out <目录> [选项]
  scripts/bench-capture.sh verify <证据包目录>

子命令：
  preflight   检查应用包签名、架构、Info.plist 版本、UDP 1110/1150 与 TCP 1740 端口占用、
              活跃网卡状态，并提示操作手核对输入监控与本地网络权限（严格只读）。
  capture     在 --out 下新建时间戳证据包目录，记录系统/网络/应用元数据，
              可选启动只读 tcpdump（UDP 1110/1150/5353 + TCP 1740/80），
              从 --support-dir 收集会话日志、.dsrec、#544 UDP 诊断与 #545 Radio 探测日志，
              并为包内所有文件生成带 SHA-256 校验值的 manifest.json。
  verify      按 manifest.json 重算包内每个文件的 SHA-256，缺文件、篡改或存在未登记文件均失败退出。

全局说明：
  本脚本全程只读，绝不发送机器人控制或使能指令，绝不修改应用包或用户配置。
  可通过 --help 查看各子命令选项，例如：scripts/bench-capture.sh capture --help
EOF
}

bench_usage_preflight() {
    cat <<'EOF'
用法：scripts/bench-capture.sh preflight [选项]

选项：
  --app <路径>           应用包路径（默认：/Applications/MatchSticks Driver Station.app）
  --support-dir <路径>   数据目录只读状态检查路径（默认：Application Support/MatchSticksDriverStaion）
  --codesign-bin <命令>  覆盖 codesign 可执行文件（离线测试用）
  --lipo-bin <命令>      覆盖 lipo 可执行文件（离线测试用）
  --plutil-bin <命令>    覆盖 plutil 可执行文件（离线测试用）
  --lsof-bin <命令>      覆盖 lsof 可执行文件（离线测试用）
  --ifconfig-bin <命令>  覆盖 ifconfig 可执行文件（离线测试用）
  -h, --help             显示本帮助
EOF
}

bench_usage_capture() {
    cat <<'EOF'
用法：scripts/bench-capture.sh capture --out <目录> [选项]

必选选项：
  --out <目录>                        证据包输出父目录（在其下新建时间戳子目录，不覆盖旧数据）

可选选项：
  --support-dir <目录>                DS 数据目录（只读收集 Logs/Sessions/captures/diagnostics 等）
  --app <路径>                        应用包路径（只读读取版本/架构/签名状态）
  --log-file <文件>                   附加只读收集的 DS 控制台日志文件（可重复指定）
  --tcpdump                           启动只读 tcpdump（UDP 1110/1150/5353 + TCP 1740/80）
  --no-tcpdump                        明确跳过 tcpdump（默认行为；不可与 --tcpdump 同用）
  --iface <网卡>                      tcpdump 监听网卡（默认：en0）
  --duration <秒>                     tcpdump 最长持续秒数（0 表示持续至收到 INT/TERM；默认：0）
  --tcpdump-shutdown-timeout <秒>     停止 tcpdump 发送 SIGTERM 后的最长等待秒数（默认：5）
  --sudo                              以 sudo -n 启动 tcpdump（不弹密码，无缓存凭据即失败）
  --label <标签>                      追加到证据目录名的短标签（仅允许 A-Za-z0-9._-，最长 48 字符）
  --tcpdump-bin <命令>                覆盖 tcpdump 可执行文件（离线测试用）
  --sudo-bin <命令>                   覆盖 sudo 可执行文件（离线测试用）
  -h, --help                          显示本帮助
EOF
}

bench_usage_verify() {
    cat <<'EOF'
用法：scripts/bench-capture.sh verify <证据包目录>

核对 <证据包目录>/manifest.json 中列出的全部文件：
  - 验证 manifest.json 结构与 schemaVersion
  - 验证每个文件存在、为普通文件（非符号链接）、字节数一致且 SHA-256 一致
  - 检查包内是否存在未列入 manifest.json 的多余文件或符号链接
EOF
}

bench_die() {
    local code="$1"
    shift
    echo "bench-capture.sh: $*" >&2
    exit "${code}"
}

bench_require_python3() {
    if ! command -v python3 >/dev/null 2>&1; then
        bench_die 1 "找不到 python3（需要标准库用于只读收集、JSON 生成与 SHA-256 校验）"
    fi
}

bench_is_nonneg_int() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

bench_is_pos_int() {
    bench_is_nonneg_int "$1" || return 1
    [ "$1" -gt 0 ]
}

bench_validate_label() {
    local label="$1"
    if [ -z "${label}" ] || [ "${#label}" -gt 48 ]; then
        return 1
    fi
    case "${label}" in
        *[!A-Za-z0-9._-]*|.|..|*..*|-*) return 1 ;;
        *) return 0 ;;
    esac
}

bench_validate_iface() {
    local iface="$1"
    if [ -z "${iface}" ] || [ "${#iface}" -gt 32 ]; then
        return 1
    fi
    case "${iface}" in
        *[!A-Za-z0-9._:-]*|-*) return 1 ;;
        *) return 0 ;;
    esac
}

bench_require_arg_value() {
    local flag="$1"
    local remaining="$2"
    if [ "${remaining}" -lt 2 ]; then
        bench_die 2 "选项 ${flag} 缺少参数值"
    fi
}

bench_default_app_path() {
    printf '%s' "${BENCH_CAPTURE_APP:-/Applications/MatchSticks Driver Station.app}"
}

bench_default_support_dir() {
    printf '%s' "${BENCH_CAPTURE_SUPPORT_DIR:-${HOME}/Library/Application Support/MatchSticksDriverStaion}"
}

bench_plutil_raw() {
    local key="$1"
    local plist="$2"
    "${BENCH_PLUTIL_BIN}" -extract "${key}" raw -- "${plist}" 2>/dev/null
}

bench_check_single_port() {
    local label="$1"
    local spec="$2"
    local out_file="$3"
    local err_file="$4"
    local rc=0

    "${BENCH_LSOF_BIN}" -nP "${spec}" >"${out_file}" 2>"${err_file}" || rc=$?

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
        printf '[FAIL] 端口 %s 已被占用：\n' "${label}"
        while IFS= read -r line; do
            printf '       %s\n' "${line}"
        done < "${holders_file}"
        return 1
    fi

    if [ "${rc}" -eq 0 ]; then
        printf '[PASS] 端口 %s 空闲\n' "${label}"
        return 0
    fi

    if [ "${rc}" -eq 1 ] && [ ! -s "${err_file}" ]; then
        printf '[PASS] 端口 %s 空闲\n' "${label}"
        return 0
    fi

    local err_text=""
    err_text="$(tr '\n' ' ' < "${err_file}" | cut -c1-240)"
    printf '[FAIL] 端口 %s 检查失败（lsof rc=%s：%s）\n' "${label}" "${rc}" "${err_text:-无错误输出}"
    return 1
}

bench_cmd_preflight() {
    local app_path=""
    local support_dir=""
    app_path="$(bench_default_app_path)"
    support_dir="$(bench_default_support_dir)"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --app)
                bench_require_arg_value "$1" "$#"
                app_path="$2"
                shift 2
                ;;
            --support-dir)
                bench_require_arg_value "$1" "$#"
                support_dir="$2"
                shift 2
                ;;
            --codesign-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_CODESIGN_BIN="$2"
                shift 2
                ;;
            --lipo-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_LIPO_BIN="$2"
                shift 2
                ;;
            --plutil-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_PLUTIL_BIN="$2"
                shift 2
                ;;
            --lsof-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_LSOF_BIN="$2"
                shift 2
                ;;
            --ifconfig-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_IFCONFIG_BIN="$2"
                shift 2
                ;;
            -h|--help)
                bench_usage_preflight
                matchsticks_exit_guard_exit 0
                ;;
            *)
                bench_die 2 "preflight 未知参数：$1"
                ;;
        esac
    done

    local tmp_base="${TMPDIR:-/tmp}"
    tmp_base="${tmp_base%/}"
    BENCH_TMP_DIR="$(mktemp -d "${tmp_base}/matchsticks-bench-preflight.XXXXXX")"

    local failures=0
    local warnings=0

    echo "== MatchSticks Driver Station 真机台架预检（只读）=="

    # 1. 应用包结构与 Info.plist 版本
    local info_plist="${app_path}/Contents/Info.plist"
    local bundle_id=""
    local short_ver=""
    local build_ver=""
    local bundle_exec=""
    local local_net_desc=""
    local main_exec=""

    if [ ! -d "${app_path}" ]; then
        echo "[FAIL] 应用包不存在：${app_path}"
        failures=$((failures + 1))
    elif [ ! -f "${info_plist}" ]; then
        echo "[FAIL] 缺少 Info.plist：${info_plist}"
        failures=$((failures + 1))
    else
        if ! command -v "${BENCH_PLUTIL_BIN}" >/dev/null 2>&1; then
            echo "[FAIL] 找不到 plutil 命令：${BENCH_PLUTIL_BIN}"
            failures=$((failures + 1))
        else
            bundle_id="$(bench_plutil_raw CFBundleIdentifier "${info_plist}" || true)"
            short_ver="$(bench_plutil_raw CFBundleShortVersionString "${info_plist}" || true)"
            build_ver="$(bench_plutil_raw CFBundleVersion "${info_plist}" || true)"
            bundle_exec="$(bench_plutil_raw CFBundleExecutable "${info_plist}" || true)"
            local_net_desc="$(bench_plutil_raw NSLocalNetworkUsageDescription "${info_plist}" || true)"

            if [ -z "${bundle_id}" ] || [ -z "${short_ver}" ] || [ -z "${build_ver}" ] || [ -z "${bundle_exec}" ]; then
                echo "[FAIL] Info.plist 关键字段缺失（identifier=${bundle_id:-<空>}, shortVersion=${short_ver:-<空>}, build=${build_ver:-<空>}, executable=${bundle_exec:-<空>}）"
                failures=$((failures + 1))
            else
                echo "[PASS] 应用版本：${short_ver}（build ${build_ver}，identifier ${bundle_id}）"
                main_exec="${app_path}/Contents/MacOS/${bundle_exec}"
                if [ ! -f "${main_exec}" ]; then
                    echo "[FAIL] 主可执行文件不存在：${main_exec}"
                    failures=$((failures + 1))
                fi
            fi

            if [ -n "${local_net_desc}" ]; then
                echo "[PASS] Info.plist 已声明 NSLocalNetworkUsageDescription"
            else
                echo "[WARN] Info.plist 未声明 NSLocalNetworkUsageDescription（macOS 15+ 本地网络弹窗可能缺失）"
                warnings=$((warnings + 1))
            fi
        fi

        # 2. 代码签名校验（deep + strict）
        if ! command -v "${BENCH_CODESIGN_BIN}" >/dev/null 2>&1; then
            echo "[FAIL] 找不到 codesign 命令：${BENCH_CODESIGN_BIN}"
            failures=$((failures + 1))
        else
            local cs_err="${BENCH_TMP_DIR}/codesign.err"
            local cs_rc=0
            "${BENCH_CODESIGN_BIN}" --verify --deep --strict "${app_path}" >/dev/null 2>"${cs_err}" || cs_rc=$?
            if [ "${cs_rc}" -eq 0 ]; then
                echo "[PASS] 代码签名校验通过（codesign --verify --deep --strict）"
            else
                local cs_msg=""
                cs_msg="$(tr '\n' ' ' < "${cs_err}" | cut -c1-240)"
                echo "[FAIL] 代码签名校验失败（rc=${cs_rc}）：${cs_msg:-无输出}"
                failures=$((failures + 1))
            fi
        fi

        # 3. 架构检查（lipo -archs）
        if [ -n "${main_exec}" ] && [ -f "${main_exec}" ]; then
            if ! command -v "${BENCH_LIPO_BIN}" >/dev/null 2>&1; then
                echo "[FAIL] 找不到 lipo 命令：${BENCH_LIPO_BIN}"
                failures=$((failures + 1))
            else
                local lipo_out="${BENCH_TMP_DIR}/lipo.out"
                local lipo_err="${BENCH_TMP_DIR}/lipo.err"
                local lipo_rc=0
                "${BENCH_LIPO_BIN}" -archs "${main_exec}" >"${lipo_out}" 2>"${lipo_err}" || lipo_rc=$?
                local archs=""
                archs="$(tr '\n' ' ' < "${lipo_out}" | sed 's/^ *//;s/ *$//')"
                if [ "${lipo_rc}" -eq 0 ] && [ -n "${archs}" ]; then
                    echo "[PASS] 主程序架构（lipo -archs）：${archs}"
                else
                    local lipo_msg=""
                    lipo_msg="$(tr '\n' ' ' < "${lipo_err}" | cut -c1-240)"
                    echo "[FAIL] 架构检查失败（rc=${lipo_rc}）：${lipo_msg:-空输出}"
                    failures=$((failures + 1))
                fi

                local sim_exec="${app_path}/Contents/MacOS/MatchSticksDriverStaionSim"
                if [ -f "${sim_exec}" ]; then
                    local sim_out="${BENCH_TMP_DIR}/lipo-sim.out"
                    local sim_rc=0
                    "${BENCH_LIPO_BIN}" -archs "${sim_exec}" >"${sim_out}" 2>/dev/null || sim_rc=$?
                    local sim_archs=""
                    sim_archs="$(tr '\n' ' ' < "${sim_out}" | sed 's/^ *//;s/ *$//')"
                    if [ "${sim_rc}" -eq 0 ] && [ -n "${sim_archs}" ]; then
                        echo "[PASS] 内置模拟器架构：${sim_archs}"
                    else
                        echo "[FAIL] 内置模拟器架构检查失败（rc=${sim_rc}）"
                        failures=$((failures + 1))
                    fi
                fi
            fi
        fi
    fi

    # 4. FRC 端口空闲检查（UDP 1110 / UDP 1150 / TCP 1740）
    if ! command -v "${BENCH_LSOF_BIN}" >/dev/null 2>&1; then
        echo "[FAIL] 找不到 lsof 命令：${BENCH_LSOF_BIN}"
        failures=$((failures + 1))
    else
        bench_check_single_port "UDP 1110" "-iUDP:1110" "${BENCH_TMP_DIR}/lsof-1110.out" "${BENCH_TMP_DIR}/lsof-1110.err" || failures=$((failures + 1))
        bench_check_single_port "UDP 1150" "-iUDP:1150" "${BENCH_TMP_DIR}/lsof-1150.out" "${BENCH_TMP_DIR}/lsof-1150.err" || failures=$((failures + 1))
        bench_check_single_port "TCP 1740" "-iTCP:1740" "${BENCH_TMP_DIR}/lsof-1740.out" "${BENCH_TMP_DIR}/lsof-1740.err" || failures=$((failures + 1))
    fi

    # 5. 活跃网络接口检查（ifconfig）
    if ! command -v "${BENCH_IFCONFIG_BIN}" >/dev/null 2>&1; then
        echo "[FAIL] 找不到 ifconfig 命令：${BENCH_IFCONFIG_BIN}"
        failures=$((failures + 1))
    else
        local if_out="${BENCH_TMP_DIR}/ifconfig.out"
        local if_err="${BENCH_TMP_DIR}/ifconfig.err"
        local if_rc=0
        "${BENCH_IFCONFIG_BIN}" >"${if_out}" 2>"${if_err}" || if_rc=$?
        if [ "${if_rc}" -ne 0 ] || [ ! -s "${if_out}" ]; then
            echo "[FAIL] 获取网络接口失败（ifconfig rc=${if_rc}）"
            failures=$((failures + 1))
        else
            local parse_rc=0
            awk '
                function flush_iface() {
                    if (name == "") return
                    if (!is_up) return
                    if (name ~ /^lo/) return
                    if (name ~ /^utun/) {
                        if (inets != "") {
                            tuns = (tuns == "" ? name : tuns ", " name)
                        }
                        return
                    }
                    if (status == "active" || inets != "") {
                        addr = (inets != "" ? inets : "无 IPv4")
                        st = (status != "" ? status : "UP")
                        entry = name "(" st ", " addr ")"
                        actives = (actives == "" ? entry : actives "; " entry)
                    }
                }
                /^[A-Za-z0-9._:-]+:[[:space:]]+flags=[0-9a-fx]+</ {
                    flush_iface()
                    name = $1
                    sub(/:$/, "", name)
                    flags = $0
                    sub(/^.*flags=[0-9a-fx]+</, "", flags)
                    sub(/>.*$/, "", flags)
                    is_up = (("," flags ",") ~ /,UP,/)
                    inets = ""
                    status = ""
                    total++
                    next
                }
                /^[[:space:]]+inet[[:space:]]+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/ {
                    ip = $2
                    inets = (inets == "" ? ip : inets "," ip)
                    next
                }
                /^[[:space:]]+status:[[:space:]]+/ {
                    status = $2
                    next
                }
                END {
                    flush_iface()
                    if (total == 0) {
                        print "[FAIL] ifconfig 输出未解析出任何接口"
                        exit 2
                    }
                    if (tuns != "") {
                        print "[INFO] 检测到活跃隧道接口（" tuns "）：实机台架排查 #221/#544 时请记录 VPN/代理状态"
                    }
                    if (actives != "") {
                        print "[PASS] 活跃非回环网卡：" actives
                        exit 0
                    }
                    print "[WARN] 未检测到活跃的非回环网卡（若尚未插上机器人网线，接线后请复查）"
                    exit 3
                }
            ' "${if_out}" || parse_rc=$?
            if [ "${parse_rc}" -eq 2 ]; then
                failures=$((failures + 1))
            elif [ "${parse_rc}" -eq 3 ]; then
                warnings=$((warnings + 1))
            elif [ "${parse_rc}" -ne 0 ]; then
                echo "[FAIL] 解析 ifconfig 输出失败（rc=${parse_rc}）"
                failures=$((failures + 1))
            fi
        fi
    fi

    # 6. 数据目录只读存在性提示
    if [ -L "${support_dir}" ]; then
        echo "[WARN] 数据目录为符号链接（capture 时将跳过符号链接，不跟随）"
        warnings=$((warnings + 1))
    elif [ -d "${support_dir}" ]; then
        echo "[INFO] 数据目录可读"
    else
        echo "[INFO] 数据目录尚未创建（应用首次启动后会生成）"
    fi

    # 7. 操作手权限与安全清单提醒
    echo ""
    echo "== 操作手权限与安全核对提醒 =="
    echo "  1. 输入监控（Input Monitoring）：系统设置 → 隐私与安全性 → 输入监控，确认允许本应用（首次授权后需重启应用；确认未处于安全输入 / Secure Event Input 状态，以保障全局 Space / Enter 停机键可用）。"
    echo "  2. 本地网络（Local Network）：系统设置 → 隐私与安全性 → 本地网络（macOS 15+），确认允许本应用（终端 CLI 豁免此权限，命令行连通不代表 GUI 已放行；UDP 1110/1150、TCP 1740 与 mDNS 均依赖此项）。"
    echo "  3. 只读与安全门禁：本工具全程只读，绝不控制或使能机器人；请勿将带自动化静音钩子（MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1）的实例交给操作手驾驶（#619）。"
    echo ""
    echo "preflight summary: failures=${failures} warnings=${warnings}"

    if [ "${failures}" -gt 0 ]; then
        exit 1
    fi
    return 0
}

bench_collect_readonly_cmd() {
    local out_path="$1"
    shift
    local rc=0
    "$@" >"${out_path}" 2>&1 || rc=$?
    return "${rc}"
}

bench_cmd_capture() {
    local out_dir=""
    local support_dir=""
    local support_dir_explicit=0
    local app_path=""
    local app_explicit=0
    local tcpdump_mode=""
    local iface="${BENCH_CAPTURE_IFACE:-en0}"
    local duration="0"
    local use_sudo=0
    local label=""
    local log_files=()

    support_dir="$(bench_default_support_dir)"
    app_path="$(bench_default_app_path)"

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --out)
                bench_require_arg_value "$1" "$#"
                out_dir="$2"
                shift 2
                ;;
            --support-dir)
                bench_require_arg_value "$1" "$#"
                support_dir="$2"
                support_dir_explicit=1
                shift 2
                ;;
            --app)
                bench_require_arg_value "$1" "$#"
                app_path="$2"
                app_explicit=1
                shift 2
                ;;
            --log-file)
                bench_require_arg_value "$1" "$#"
                log_files+=("$2")
                shift 2
                ;;
            --tcpdump)
                if [ "${tcpdump_mode}" = "no" ]; then
                    bench_die 2 "不能同时指定 --tcpdump 与 --no-tcpdump"
                fi
                tcpdump_mode="yes"
                shift
                ;;
            --no-tcpdump)
                if [ "${tcpdump_mode}" = "yes" ]; then
                    bench_die 2 "不能同时指定 --tcpdump 与 --no-tcpdump"
                fi
                tcpdump_mode="no"
                shift
                ;;
            --iface|-i)
                bench_require_arg_value "$1" "$#"
                iface="$2"
                shift 2
                ;;
            --duration)
                bench_require_arg_value "$1" "$#"
                duration="$2"
                shift 2
                ;;
            --tcpdump-shutdown-timeout)
                bench_require_arg_value "$1" "$#"
                BENCH_TCPDUMP_SHUTDOWN_TIMEOUT="$2"
                shift 2
                ;;
            --sudo)
                use_sudo=1
                shift
                ;;
            --label)
                bench_require_arg_value "$1" "$#"
                label="$2"
                shift 2
                ;;
            --tcpdump-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_TCPDUMP_BIN="$2"
                shift 2
                ;;
            --sudo-bin)
                bench_require_arg_value "$1" "$#"
                BENCH_SUDO_BIN="$2"
                shift 2
                ;;
            -h|--help)
                bench_usage_capture
                matchsticks_exit_guard_exit 0
                ;;
            *)
                bench_die 2 "capture 未知参数：$1"
                ;;
        esac
    done

    bench_require_python3

    # 参数校验（fail-closed）
    if [ -z "${out_dir}" ]; then
        bench_die 2 "capture 必须通过 --out <目录> 指定输出目录"
    fi
    if [ -e "${out_dir}" ] && [ ! -d "${out_dir}" ]; then
        bench_die 2 "--out 不是目录：${out_dir}"
    fi
    if [ -z "${tcpdump_mode}" ]; then
        tcpdump_mode="no"
    fi
    if ! bench_validate_iface "${iface}"; then
        bench_die 2 "非法网卡名：${iface}"
    fi
    if ! bench_is_nonneg_int "${duration}"; then
        bench_die 2 "--duration 必须是非负整数秒：${duration}"
    fi
    if ! bench_is_pos_int "${BENCH_TCPDUMP_SHUTDOWN_TIMEOUT}"; then
        bench_die 2 "--tcpdump-shutdown-timeout 必须是正整数秒：${BENCH_TCPDUMP_SHUTDOWN_TIMEOUT}"
    fi
    if [ -n "${label}" ] && ! bench_validate_label "${label}"; then
        bench_die 2 "--label 仅允许 1–48 位 A-Za-z0-9._- 且不能含 .. 或以 - 开头"
    fi
    if [ "${support_dir_explicit}" -eq 1 ]; then
        if [ -L "${support_dir}" ] || [ ! -d "${support_dir}" ]; then
            bench_die 2 "指定的 --support-dir 不存在或不是普通目录：${support_dir}"
        fi
    fi
    if [ "${app_explicit}" -eq 1 ] && [ ! -d "${app_path}" ]; then
        bench_die 2 "指定的 --app 不存在或不是目录：${app_path}"
    fi

    local lf=""
    for lf in ${log_files[@]+"${log_files[@]}"}; do
        if [ -L "${lf}" ] || [ ! -f "${lf}" ]; then
            bench_die 2 "指定的 --log-file 不存在或不是普通文件：${lf}"
        fi
    done

    if [ "${tcpdump_mode}" != "yes" ]; then
        if [ "${duration}" -gt 0 ]; then
            bench_die 2 "--duration 仅在指定 --tcpdump 时使用"
        fi
        if [ "${use_sudo}" -eq 1 ]; then
            bench_die 2 "--sudo 仅在指定 --tcpdump 时使用"
        fi
    else
        if ! command -v "${BENCH_TCPDUMP_BIN}" >/dev/null 2>&1; then
            bench_die 1 "找不到 tcpdump 可执行文件：${BENCH_TCPDUMP_BIN}"
        fi
        if [ "${use_sudo}" -eq 1 ]; then
            if ! command -v "${BENCH_SUDO_BIN}" >/dev/null 2>&1 || ! "${BENCH_SUDO_BIN}" -n true >/dev/null 2>&1; then
                bench_die 1 "指定了 --sudo 但 sudo -n 无缓存凭据（本脚本不交互询问密码）"
            fi
        fi
    fi

    local now_compact=""
    local now_iso=""
    if [ -n "${BENCH_CAPTURE_NOW_UTC:-}" ]; then
        case "${BENCH_CAPTURE_NOW_UTC}" in
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z)
                now_compact="${BENCH_CAPTURE_NOW_UTC}"
                now_iso="${now_compact:0:4}-${now_compact:4:2}-${now_compact:6:2}T${now_compact:9:2}:${now_compact:11:2}:${now_compact:13:2}Z"
                ;;
            *)
                bench_die 2 "BENCH_CAPTURE_NOW_UTC 格式必须为 YYYYMMDDTHHMMSSZ"
                ;;
        esac
    else
        now_compact="$(date -u +%Y%m%dT%H%M%SZ)"
        now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi

    mkdir -p -- "${out_dir}"
    local out_dir_abs=""
    out_dir_abs="$(cd "${out_dir}" && pwd)"

    local bundle_base="bench-capture-${now_compact}"
    if [ -n "${label}" ]; then
        bundle_base="${bundle_base}-${label}"
    fi

    local bundle_dir="${out_dir_abs}/${bundle_base}"
    if ! mkdir "${bundle_dir}" 2>/dev/null; then
        local seq=1
        local created=0
        while [ "${seq}" -le 99 ]; do
            local suffix=""
            suffix="$(printf '%02d' "${seq}")"
            bundle_dir="${out_dir_abs}/${bundle_base}-${suffix}"
            if mkdir "${bundle_dir}" 2>/dev/null; then
                created=1
                break
            fi
            seq=$((seq + 1))
        done
        if [ "${created}" -ne 1 ]; then
            bench_die 1 "无法创建唯一的证据包目录（已冲突 99 次）：${out_dir_abs}/${bundle_base}"
        fi
    fi

    mkdir -p -- "${bundle_dir}/metadata" "${bundle_dir}/network" "${bundle_dir}/artifacts"
    local tmp_base="${TMPDIR:-/tmp}"
    tmp_base="${tmp_base%/}"
    BENCH_TMP_DIR="$(mktemp -d "${tmp_base}/matchsticks-bench-capture.XXXXXX")"

    # 1. 只读系统与应用元数据采集
    local sys_product=""
    local sys_version=""
    local sys_build=""
    if command -v "${BENCH_SW_VERS_BIN}" >/dev/null 2>&1; then
        sys_product="$("${BENCH_SW_VERS_BIN}" -productName 2>/dev/null || true)"
        sys_version="$("${BENCH_SW_VERS_BIN}" -productVersion 2>/dev/null || true)"
        sys_build="$("${BENCH_SW_VERS_BIN}" -buildVersion 2>/dev/null || true)"
    fi

    local kernel_name=""
    local kernel_release=""
    local machine_arch=""
    if command -v "${BENCH_UNAME_BIN}" >/dev/null 2>&1; then
        kernel_name="$("${BENCH_UNAME_BIN}" -s 2>/dev/null || true)"
        kernel_release="$("${BENCH_UNAME_BIN}" -r 2>/dev/null || true)"
        machine_arch="$("${BENCH_UNAME_BIN}" -m 2>/dev/null || true)"
    fi

    local app_present=0
    local app_bundle_id=""
    local app_short_ver=""
    local app_build_ver=""
    local app_exec=""
    local app_archs=""
    local app_codesign_ok=0
    local app_local_net_declared=0

    if [ -d "${app_path}" ] && [ -f "${app_path}/Contents/Info.plist" ]; then
        app_present=1
        local info_plist="${app_path}/Contents/Info.plist"
        if command -v "${BENCH_PLUTIL_BIN}" >/dev/null 2>&1; then
            app_bundle_id="$(bench_plutil_raw CFBundleIdentifier "${info_plist}" || true)"
            app_short_ver="$(bench_plutil_raw CFBundleShortVersionString "${info_plist}" || true)"
            app_build_ver="$(bench_plutil_raw CFBundleVersion "${info_plist}" || true)"
            app_exec="$(bench_plutil_raw CFBundleExecutable "${info_plist}" || true)"
            if [ -n "$(bench_plutil_raw NSLocalNetworkUsageDescription "${info_plist}" || true)" ]; then
                app_local_net_declared=1
            fi
        fi
        if command -v "${BENCH_CODESIGN_BIN}" >/dev/null 2>&1; then
            if "${BENCH_CODESIGN_BIN}" --verify --deep --strict "${app_path}" >/dev/null 2>&1; then
                app_codesign_ok=1
            fi
        fi
        if [ -n "${app_exec}" ] && [ -f "${app_path}/Contents/MacOS/${app_exec}" ] && command -v "${BENCH_LIPO_BIN}" >/dev/null 2>&1; then
            app_archs="$("${BENCH_LIPO_BIN}" -archs "${app_path}/Contents/MacOS/${app_exec}" 2>/dev/null | tr '\n' ' ' | sed 's/^ *//;s/ *$//' || true)"
        fi
    fi

    # 2. 只读网络与进程快照
    if command -v "${BENCH_IFCONFIG_BIN}" >/dev/null 2>&1; then
        bench_collect_readonly_cmd "${bundle_dir}/network/interfaces.txt" "${BENCH_IFCONFIG_BIN}" || true
    else
        printf 'ifconfig unavailable\n' >"${bundle_dir}/network/interfaces.txt"
    fi

    if command -v "${BENCH_LSOF_BIN}" >/dev/null 2>&1; then
        local lsof_rc=0
        "${BENCH_LSOF_BIN}" -nP -iUDP:1110 -iUDP:1150 -iTCP:1740 >"${bundle_dir}/network/ports-lsof.txt" 2>&1 || lsof_rc=$?
        if [ ! -s "${bundle_dir}/network/ports-lsof.txt" ] && [ "${lsof_rc}" -eq 1 ]; then
            printf '# no active holders on UDP 1110, UDP 1150, TCP 1740\n' >"${bundle_dir}/network/ports-lsof.txt"
        fi
    else
        printf 'lsof unavailable\n' >"${bundle_dir}/network/ports-lsof.txt"
    fi

    if command -v "${BENCH_NETSTAT_BIN}" >/dev/null 2>&1; then
        bench_collect_readonly_cmd "${bundle_dir}/network/netstat-udp.txt" "${BENCH_NETSTAT_BIN}" -s -p udp || true
        bench_collect_readonly_cmd "${bundle_dir}/network/netstat-ip.txt" "${BENCH_NETSTAT_BIN}" -s -p ip || true
        local netstat_raw="${BENCH_TMP_DIR}/netstat-udp-sockets.raw"
        bench_collect_readonly_cmd "${netstat_raw}" "${BENCH_NETSTAT_BIN}" -anv -p udp || true
        awk 'NR <= 2 || $0 ~ /[:.](1110|1150)([^0-9]|$)/ { print; found=1 } END { if (!found) print "# no UDP 1110/1150 sockets recorded" }' \
            "${netstat_raw}" > "${bundle_dir}/network/netstat-udp-sockets.txt"
    else
        printf 'netstat unavailable\n' >"${bundle_dir}/network/netstat-udp.txt"
        printf 'netstat unavailable\n' >"${bundle_dir}/network/netstat-ip.txt"
        printf 'netstat unavailable\n' >"${bundle_dir}/network/netstat-udp-sockets.txt"
    fi

    if command -v "${BENCH_PGREP_BIN}" >/dev/null 2>&1; then
        local pgrep_rc=0
        "${BENCH_PGREP_BIN}" -l 'MatchSticksDriverStaion' >"${bundle_dir}/network/ds-processes.txt" 2>&1 || pgrep_rc=$?
        if [ ! -s "${bundle_dir}/network/ds-processes.txt" ] && [ "${pgrep_rc}" -eq 1 ]; then
            printf '# no MatchSticksDriverStaion processes running\n' >"${bundle_dir}/network/ds-processes.txt"
        fi
    else
        printf 'pgrep unavailable\n' >"${bundle_dir}/network/ds-processes.txt"
    fi

    # 3. 可选只读 tcpdump 抓包（支持 INT/TERM 平滑有界收尾）
    local stop_reason="snapshot_only"
    local tcpdump_pcap_captured=0
    local pcap_path="${bundle_dir}/network/capture.pcap"
    local tcpdump_log="${bundle_dir}/network/tcpdump.log"

    if [ "${tcpdump_mode}" = "yes" ]; then
        local tcpdump_cmd=()
        if [ "${use_sudo}" -eq 1 ]; then
            BENCH_TCPDUMP_USE_SUDO=1
            tcpdump_cmd=("${BENCH_SUDO_BIN}" -n "${BENCH_TCPDUMP_BIN}")
        else
            BENCH_TCPDUMP_USE_SUDO=0
            tcpdump_cmd=("${BENCH_TCPDUMP_BIN}")
        fi

        BENCH_CAPTURE_STOP_REQUESTED=0
        BENCH_CAPTURE_STOP_SIGNAL=""
        BENCH_TCPDUMP_SHUTDOWN_STATUS="running"
        trap 'bench_on_capture_signal INT' INT
        trap 'bench_on_capture_signal TERM' TERM

        "${tcpdump_cmd[@]}" -i "${iface}" -n -s 0 -w "${pcap_path}" "${BENCH_BPF_FILTER}" >"${tcpdump_log}" 2>&1 &
        BENCH_TCPDUMP_PID=$!

        # 确认 tcpdump 启动后没有立刻报错退出
        sleep 0.1
        if ! bench_tcpdump_is_alive "${BENCH_TCPDUMP_PID}"; then
            local early_rc=0
            wait "${BENCH_TCPDUMP_PID}" 2>/dev/null || early_rc=$?
            BENCH_TCPDUMP_PID=""
            BENCH_TCPDUMP_USE_SUDO=0
            if [ "${early_rc}" -ne 0 ]; then
                local td_err=""
                td_err="$(tr '\n' ' ' < "${tcpdump_log}" | cut -c1-240)"
                bench_die 1 "tcpdump 启动失败（rc=${early_rc}）：${td_err:-见 network/tcpdump.log}"
            fi
            BENCH_TCPDUMP_SHUTDOWN_STATUS="exited_before_stop"
            stop_reason="tcpdump_exited"
        else
            if [ -n "${BENCH_CAPTURE_READY_FILE:-}" ]; then
                printf '%s\n' "${BENCH_TCPDUMP_PID}" >"${BENCH_CAPTURE_READY_FILE}"
            fi
            echo "[INFO] 只读 tcpdump 已启动（iface=${iface}，filter=${BENCH_BPF_FILTER}）；发送 INT/TERM 结束抓包并收口打包"

            local elapsed_ticks=0
            local duration_ticks=$((duration * 10))
            while [ "${BENCH_CAPTURE_STOP_REQUESTED}" -eq 0 ]; do
                if ! bench_tcpdump_is_alive "${BENCH_TCPDUMP_PID}"; then
                    stop_reason="tcpdump_exited"
                    break
                fi
                if [ "${duration}" -gt 0 ] && [ "${elapsed_ticks}" -ge "${duration_ticks}" ]; then
                    stop_reason="duration_elapsed"
                    break
                fi
                sleep 0.1
                elapsed_ticks=$((elapsed_ticks + 1))
            done

            if [ "${BENCH_CAPTURE_STOP_REQUESTED}" -eq 1 ]; then
                stop_reason="signal:${BENCH_CAPTURE_STOP_SIGNAL}"
            fi

            bench_stop_tcpdump_bounded
        fi

        # 恢复 exit-guard 信号处理
        trap 'matchsticks_exit_guard_signal 130' INT
        trap 'matchsticks_exit_guard_signal 143' TERM

        if [ -f "${pcap_path}" ]; then
            tcpdump_pcap_captured=1
        fi
    else
        BENCH_TCPDUMP_SHUTDOWN_STATUS="skipped"
        echo "[INFO] 已按 --no-tcpdump 跳过抓包"
    fi

    local completed_iso=""
    if [ -n "${BENCH_CAPTURE_NOW_UTC:-}" ]; then
        completed_iso="${now_iso}"
    else
        completed_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi

    # 4. 单次 Python 进程完成：只读收集 --support-dir / --log-file、提取 #544/#545、
    #    写入脱敏 metadata.json、并为包内所有文件生成 SHA-256 manifest.json
    python3 -I - \
        "${support_dir}" \
        "${bundle_dir}" \
        "${now_iso}" \
        "${completed_iso}" \
        "${label}" \
        "${stop_reason}" \
        "${sys_product}" \
        "${sys_version}" \
        "${sys_build}" \
        "${kernel_name}" \
        "${kernel_release}" \
        "${machine_arch}" \
        "${app_present}" \
        "${app_bundle_id}" \
        "${app_short_ver}" \
        "${app_build_ver}" \
        "${app_exec}" \
        "${app_archs}" \
        "${app_codesign_ok}" \
        "${app_local_net_declared}" \
        "${tcpdump_mode}" \
        "${iface}" \
        "${BENCH_BPF_FILTER}" \
        "${BENCH_TCPDUMP_SHUTDOWN_STATUS}" \
        "${tcpdump_pcap_captured}" \
        ${log_files[@]+"${log_files[@]}"} <<'PY'
import hashlib
import json
import os
import re
import shutil
import stat
import sys

(
    support_dir,
    bundle_dir,
    captured_at,
    completed_at,
    label,
    stop_reason,
    sys_product,
    sys_version,
    sys_build,
    kernel_name,
    kernel_release,
    machine_arch,
    app_present,
    app_bundle_id,
    app_short_ver,
    app_build_ver,
    app_exec,
    app_archs,
    app_codesign_ok,
    app_local_net_declared,
    tcpdump_mode,
    iface,
    bpf_filter,
    shutdown_status,
    pcap_captured,
) = sys.argv[1:26]
extra_logs = sys.argv[26:]

artifacts_root = os.path.join(bundle_dir, "artifacts")
support_out = os.path.join(artifacts_root, "support")
logs_out = os.path.join(artifacts_root, "logs")
diag_out = os.path.join(artifacts_root, "diagnostics")
os.makedirs(diag_out, exist_ok=True)

UDP_544_RE = re.compile(
    r"UDP 接收诊断|UDP 接收恢复|UDP receive diagnostics|UDP receive recovered|"
    r"UDP 机器人直连|UDP robot direct route|No robot interface matched|UDP 未匹配|"
    r"UDP bind|同端口具体地址占用|NECP|#544"
)
RADIO_545_RE = re.compile(
    r"Radio 状态|Radio status|RadioProbe|radio-probe|radio probe|"
    r"TCP_ENABLE_ECN|timeoutUnconfirmed|probeFailed|unreachable|#545"
)

TEXT_SCAN_EXTS = {".log", ".txt", ".jsonl", ".mssession", ".dsevents", ".csv"}
DIAG_EXTS = {".log", ".txt", ".jsonl", ".json", ".csv", ".pcap", ".pcapng"}
SESSION_EXTS = {".mssession", ".dslog", ".dsevents", ".wpilog"}
LOG_DIR_EXTS = {".log", ".txt", ".jsonl"}


def classify_support_file(rel_posix):
    parts = rel_posix.split("/")
    top = parts[0].lower() if len(parts) > 1 else ""
    name = parts[-1]
    lower_name = name.lower()
    _, ext = os.path.splitext(lower_name)

    if ext == ".dsrec":
        return "dsrec"
    if ext in DIAG_EXTS and (
        top in ("radio-probe", "radioprobe", "radio_probe")
        or re.search(r"(^|[^0-9])545([^0-9]|$)|radio[-_]?probe", lower_name)
    ):
        return "radio_545_probe"
    if ext in DIAG_EXTS and (
        top in ("udp-diagnostics", "udp-receive-evidence", "diagnostics")
        or re.search(r"(^|[^0-9])544([^0-9]|$)|udp[-_]?diag|udp[-_]?rx|^samples\.(jsonl|log)$", lower_name)
    ):
        return "udp_544_diagnostics"
    if ext in SESSION_EXTS:
        return "session_log"
    if top in ("logs", "sessions", "outbox") and ext in (LOG_DIR_EXTS | {".json"}):
        return "session_log"
    return None


counts = {
    "session_log": 0,
    "dsrec": 0,
    "udp_544_diagnostics": 0,
    "radio_545_probe": 0,
    "console_log": 0,
}
skipped_symlinks = 0
skipped_special = 0
support_present = False
text_sources = []

if support_dir and os.path.exists(support_dir) and not os.path.islink(support_dir) and os.path.isdir(support_dir):
    support_present = True
    for current_root, dirnames, filenames in os.walk(support_dir, topdown=True, followlinks=False):
        kept_dirs = []
        for dname in sorted(dirnames):
            full_d = os.path.join(current_root, dname)
            if os.path.islink(full_d):
                skipped_symlinks += 1
                continue
            kept_dirs.append(dname)
        dirnames[:] = kept_dirs

        for fname in sorted(filenames):
            full_f = os.path.join(current_root, fname)
            try:
                st = os.lstat(full_f)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode):
                skipped_symlinks += 1
                continue
            if not stat.S_ISREG(st.st_mode):
                skipped_special += 1
                continue

            rel_os = os.path.relpath(full_f, support_dir)
            rel_posix = rel_os.replace(os.sep, "/")
            category = classify_support_file(rel_posix)
            if category is None:
                continue

            dest_f = os.path.join(support_out, rel_os)
            os.makedirs(os.path.dirname(dest_f), exist_ok=True)
            shutil.copyfile(full_f, dest_f, follow_symlinks=False)
            counts[category] += 1

            _, ext = os.path.splitext(fname.lower())
            if ext in TEXT_SCAN_EXTS:
                text_sources.append(("artifacts/support/" + rel_posix, dest_f))

for index, log_path in enumerate(extra_logs, 1):
    if not log_path:
        continue
    st = os.lstat(log_path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        continue
    base = re.sub(r"[^A-Za-z0-9._-]", "_", os.path.basename(log_path)) or "console.log"
    dest_name = "%02d-%s" % (index, base)
    os.makedirs(logs_out, exist_ok=True)
    dest_f = os.path.join(logs_out, dest_name)
    shutil.copyfile(log_path, dest_f, follow_symlinks=False)
    counts["console_log"] += 1
    text_sources.append(("artifacts/logs/" + dest_name, dest_f))

udp_544_lines = []
radio_545_lines = []
for rel_label, full_path in text_sources:
    try:
        with open(full_path, "r", encoding="utf-8", errors="replace") as handle:
            for line_no, raw in enumerate(handle, 1):
                line = raw.rstrip("\r\n")
                if UDP_544_RE.search(line):
                    udp_544_lines.append("%s:%d: %s" % (rel_label, line_no, line))
                if RADIO_545_RE.search(line):
                    radio_545_lines.append("%s:%d: %s" % (rel_label, line_no, line))
    except OSError:
        continue

with open(os.path.join(diag_out, "udp-544-extract.log"), "w", encoding="utf-8") as handle:
    handle.write("# issue=544 matched_lines=%d\n" % len(udp_544_lines))
    for item in udp_544_lines:
        handle.write(item + "\n")

with open(os.path.join(diag_out, "radio-545-extract.log"), "w", encoding="utf-8") as handle:
    handle.write("# issue=545 matched_lines=%d\n" % len(radio_545_lines))
    for item in radio_545_lines:
        handle.write(item + "\n")

metadata = {
    "schemaVersion": 1,
    "tool": "bench-capture.sh",
    "readOnly": True,
    "capturedAtUtc": captured_at,
    "completedAtUtc": completed_at,
    "label": label,
    "stopReason": stop_reason,
    "system": {
        "productName": sys_product,
        "productVersion": sys_version,
        "buildVersion": sys_build,
        "kernelName": kernel_name,
        "kernelRelease": kernel_release,
        "machine": machine_arch,
    },
    "app": {
        "present": app_present == "1",
        "bundleIdentifier": app_bundle_id,
        "shortVersion": app_short_ver,
        "bundleVersion": app_build_ver,
        "executable": app_exec,
        "architectures": [tok for tok in app_archs.split() if tok],
        "codesignVerified": app_codesign_ok == "1",
        "localNetworkUsageDeclared": app_local_net_declared == "1",
    },
    "tcpdump": {
        "requested": tcpdump_mode == "yes",
        "iface": iface if tcpdump_mode == "yes" else "",
        "filter": bpf_filter if tcpdump_mode == "yes" else "",
        "shutdownStatus": shutdown_status,
        "pcapCaptured": pcap_captured == "1",
    },
    "collection": {
        "supportDirPresent": support_present,
        "collectedByCategory": counts,
        "skippedSymlinks": skipped_symlinks,
        "skippedSpecial": skipped_special,
        "udp544MatchedLines": len(udp_544_lines),
        "radio545MatchedLines": len(radio_545_lines),
    },
}

meta_path = os.path.join(bundle_dir, "metadata", "metadata.json")
with open(meta_path, "w", encoding="utf-8") as handle:
    json.dump(metadata, handle, ensure_ascii=False, indent=2, sort_keys=True)
    handle.write("\n")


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


def infer_category(rel_posix):
    if rel_posix.startswith("metadata/"):
        return "metadata"
    if rel_posix.startswith("network/"):
        return "pcap" if rel_posix.endswith(".pcap") else "network"
    if rel_posix.startswith("artifacts/diagnostics/"):
        return "diagnostics_extract"
    if rel_posix.startswith("artifacts/logs/"):
        return "console_log"
    if rel_posix.endswith(".dsrec"):
        return "dsrec"
    if rel_posix.endswith((".mssession", ".dslog", ".dsevents", ".wpilog")):
        return "session_log"
    return "artifact"


entries = []
total_bytes = 0
for current_root, dirnames, filenames in os.walk(bundle_dir, topdown=True, followlinks=False):
    dirnames.sort()
    for fname in sorted(filenames):
        full_path = os.path.join(current_root, fname)
        rel_os = os.path.relpath(full_path, bundle_dir)
        rel_posix = rel_os.replace(os.sep, "/")
        if rel_posix == "manifest.json":
            continue
        st = os.lstat(full_path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise SystemExit("bench-capture.sh: 证据包内出现非普通文件：%s" % rel_posix)
        digest, size = sha256_file(full_path)
        total_bytes += size
        entries.append({
            "path": rel_posix,
            "category": infer_category(rel_posix),
            "bytes": size,
            "sha256": digest,
        })

entries.sort(key=lambda item: item["path"])
manifest = {
    "schemaVersion": 1,
    "tool": "bench-capture.sh",
    "createdAtUtc": completed_at,
    "algorithm": "sha256",
    "fileCount": len(entries),
    "totalBytes": total_bytes,
    "files": entries,
}

manifest_path = os.path.join(bundle_dir, "manifest.json")
with open(manifest_path, "w", encoding="utf-8") as handle:
    json.dump(manifest, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY

    echo "[PASS] 证据包生成完成"
    echo "BUNDLE_DIR=${bundle_dir}"
    echo "MANIFEST=${bundle_dir}/manifest.json"
    return 0
}

bench_cmd_verify() {
    local bundle_dir=""

    while [ "$#" -gt 0 ]; do
        case "$1" in
            -h|--help)
                bench_usage_verify
                matchsticks_exit_guard_exit 0
                ;;
            -*)
                bench_die 2 "verify 未知选项：$1"
                ;;
            *)
                if [ -n "${bundle_dir}" ]; then
                    bench_die 2 "verify 仅接受单个 <证据包目录> 参数"
                fi
                bundle_dir="$1"
                shift
                ;;
        esac
    done

    if [ -z "${bundle_dir}" ]; then
        bench_die 2 "verify 缺少 <证据包目录> 参数"
    fi
    if [ -L "${bundle_dir}" ] || [ ! -d "${bundle_dir}" ]; then
        bench_die 1 "证据包目录不存在或不是普通目录：${bundle_dir}"
    fi

    bench_require_python3

    python3 -I - "${bundle_dir}" <<'PY'
import hashlib
import json
import os
import re
import stat
import sys

bundle_dir = sys.argv[1]
manifest_path = os.path.join(bundle_dir, "manifest.json")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


def fail(msg):
    print("bench-capture.sh verify: %s" % msg, file=sys.stderr)
    sys.exit(1)


if not os.path.exists(manifest_path) or os.path.islink(manifest_path) or not os.path.isfile(manifest_path):
    fail("缺少有效的 manifest.json")

try:
    with open(manifest_path, "r", encoding="utf-8") as handle:
        manifest = json.load(handle)
except (OSError, json.JSONDecodeError) as exc:
    fail("无法解析 manifest.json：%s" % exc)

def is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


if not isinstance(manifest, dict):
    fail("manifest.json 顶层必须是 JSON 对象")
if not is_strict_int(manifest.get("schemaVersion")) or manifest.get("schemaVersion") != 1:
    fail("不支持的 schemaVersion：%r" % (manifest.get("schemaVersion"),))
if manifest.get("algorithm") != "sha256":
    fail("不支持的校验算法：%r" % (manifest.get("algorithm"),))

files = manifest.get("files")
if not isinstance(files, list) or len(files) == 0:
    fail("manifest.json 的 files 字段必须是非空数组")
if not is_strict_int(manifest.get("fileCount")) or manifest.get("fileCount") != len(files):
    fail("fileCount（%r）与 files 长度（%d）不一致" % (manifest.get("fileCount"), len(files)))


def is_safe_rel_path(rel):
    if not isinstance(rel, str) or not rel or rel.startswith("/") or "\\" in rel or "\x00" in rel:
        return False
    if rel == "manifest.json":
        return False
    parts = rel.split("/")
    for part in parts:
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

    if not isinstance(expected_bytes, int) or isinstance(expected_bytes, bool) or expected_bytes < 0:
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

# 检查包内是否有未列入 manifest.json 的文件或符号链接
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
        if os.path.islink(full_f):
            if rel_f not in listed_paths:
                failures.append("包内存在未允许的符号链接：%s" % rel_f)
            continue
        if rel_f not in listed_paths:
            failures.append("未登记的多余文件：%s" % rel_f)

if failures:
    for item in failures:
        print("[FAIL] %s" % item, file=sys.stderr)
    print("verify summary: %d failure(s)" % len(failures), file=sys.stderr)
    sys.exit(1)

print("[PASS] 证据包完整性校验通过（%d 个文件，共 %d 字节）" % (len(listed_paths), sum_bytes))
PY
    return 0
}

main() {
    if [ "$#" -lt 1 ]; then
        bench_usage >&2
        exit 2
    fi

    local subcmd="$1"
    shift

    case "${subcmd}" in
        preflight)
            bench_cmd_preflight "$@"
            ;;
        capture)
            bench_cmd_capture "$@"
            ;;
        verify)
            bench_cmd_verify "$@"
            ;;
        -h|--help|help)
            bench_usage
            matchsticks_exit_guard_exit 0
            ;;
        *)
            echo "bench-capture.sh: 未知子命令：${subcmd}" >&2
            bench_usage >&2
            exit 2
            ;;
    esac
}

main "$@"
matchsticks_exit_guard_finish
