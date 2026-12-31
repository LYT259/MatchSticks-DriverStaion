#!/bin/bash
# scripts/test-bench-capture.sh — scripts/bench-capture.sh 的全离线模拟回归测试（可由 validate-all.sh 自动发现）
# 纯离线、无网络、无 sudo、不启动真实应用、不碰正式数据目录或用户配置，兼容 macOS bash 3.2。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORK="$(mktemp -d "${TMP_BASE}/matchsticks-bench-capture-test.XXXXXX")"
WORK="$(cd "${WORK}" && pwd)"
TEST_ACTIVE_PIDS=()

test_cleanup() {
    local pid=""
    for pid in ${TEST_ACTIVE_PIDS[@]+"${TEST_ACTIVE_PIDS[@]}"}; do
        [ -n "${pid}" ] || continue
        kill -TERM "${pid}" 2>/dev/null || true
    done
    for pid in ${TEST_ACTIVE_PIDS[@]+"${TEST_ACTIVE_PIDS[@]}"}; do
        [ -n "${pid}" ] || continue
        wait "${pid}" 2>/dev/null || true
    done
    TEST_ACTIVE_PIDS=()
    if [ -n "${WORK}" ] && [ -d "${WORK}" ]; then
        rm -rf -- "${WORK}" || true
    fi
}

matchsticks_exit_guard_install test_cleanup

PASS_COUNT=0
FAIL_COUNT=0

ok() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  ✓ $1"
}

bad() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    echo "  ✗ $1" >&2
}

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "${expected}" = "${actual}" ]; then
        ok "${label}"
    else
        bad "${label}（期望=${expected}，实际=${actual}）"
    fi
}

assert_contains() {
    local label="$1" file="$2" needle="$3"
    if grep -F -- "${needle}" "${file}" >/dev/null 2>&1; then
        ok "${label}"
    else
        bad "${label}（未在 ${file} 中找到：${needle}）"
    fi
}

assert_absent() {
    local label="$1" file="$2" needle="$3"
    if grep -F -- "${needle}" "${file}" >/dev/null 2>&1; then
        bad "${label}（不应在 ${file} 中出现：${needle}）"
    else
        ok "${label}"
    fi
}

assert_exit() {
    local label="$1" expected="$2"
    shift 2
    local got=0
    "$@" >"${WORK}/last.out" 2>"${WORK}/last.err" || got=$?
    assert_eq "${label}" "${expected}" "${got}"
}

wait_for_file() {
    local path="$1" max_ticks="${2:-60}"
    local tick=0
    while [ "${tick}" -lt "${max_ticks}" ]; do
        if [ -s "${path}" ]; then
            return 0
        fi
        sleep 0.05
        tick=$((tick + 1))
    done
    return 1
}

wait_for_pattern() {
    local path="$1" pattern="$2" max_ticks="${3:-60}"
    local tick=0
    while [ "${tick}" -lt "${max_ticks}" ]; do
        if [ -f "${path}" ] && grep -F -- "${pattern}" "${path}" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
        tick=$((tick + 1))
    done
    return 1
}

if ! command -v python3 >/dev/null 2>&1; then
    echo "test-bench-capture.sh: 找不到 python3" >&2
    exit 1
fi

SCRIPT="scripts/bench-capture.sh"

echo "== 1. Bash 3.2 语法、退出守卫与只读零控制静态检查 =="
if /bin/bash -n "${SCRIPT}" && /bin/bash -n scripts/test-bench-capture.sh; then
    ok "两个脚本通过 macOS bash 3.2 语法检查（/bin/bash -n）"
else
    bad "bash 3.2 语法检查失败"
fi

python3 -I - "${SCRIPT}" <<'PY'
import os
import re
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()

failures = []

if "exit-guard.sh" not in text or "matchsticks_exit_guard_install" not in text or "matchsticks_exit_guard_finish" not in text:
    failures.append("未正确接入 scripts/exit-guard.sh（需 install + finish）")

non_comment_lines = []
for lineno, raw in enumerate(text.splitlines(), 1):
    stripped = raw.lstrip()
    if stripped.startswith("#"):
        continue
    non_comment_lines.append((lineno, raw))

code = "\n".join(line for _, line in non_comment_lines)

if re.search(r"(?<![\w-])trap\b.*\bEXIT\b", code):
    failures.append("直接写了 trap ... EXIT（必须通过 exit-guard.sh）")

# 严格只读与零机器人控制禁词检查
forbidden_patterns = [
    ("机器人使能/控制 API", r"/api/enable|ds_core|MatchSticksDriverStaionCLI"),
    ("原始发包/注入工具", r"\b(nc|ncat|socat|hping|scapy)\b|SOCK_DGRAM|\.sendto\("),
    ("修改用户设置或应用包", r"defaults\s+write|plutil\s+-replace|codesign\s+(--force|-s\b)|rm\s+-rf\s+/Applications"),
    ("拉起图形应用或脚本控制", r"\bopen\s+-a\b|\bosascript\b"),
    ("泄露本机主机名", r"\buname\s+-[a-zA-Z]*[an]\b|\bhostname\b"),
    ("个人邮箱地址", r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}"),
]
for label, pattern in forbidden_patterns:
    for lineno, line in non_comment_lines:
        if re.search(pattern, line):
            failures.append("%s 命中第 %d 行：%s" % (label, lineno, line.strip()))

# 动态检查不得硬编码本机用户目录前缀
home_dir = os.path.expanduser("~")
home_parent = os.path.dirname(home_dir)
for prefix in (home_dir, (home_parent + "/") if home_parent and home_parent != "/" else ""):
    if prefix and prefix in text:
        failures.append("脚本中出现本地用户目录前缀：%s" % prefix)

# 确保不执行内置模拟器，仅在 lipo 只读检查中引用路径
for lineno, line in non_comment_lines:
    if "MatchSticksDriverStaionSim" in line and "sim_exec=" not in line:
        failures.append("第 %d 行不应以非路径检查方式引用模拟器：%s" % (lineno, line.strip()))

if failures:
    for item in failures:
        print("STATIC FAIL: %s" % item, file=sys.stderr)
    sys.exit(1)
PY
ok "只读、零机器人控制、退出守卫与隐私静态检查通过"

echo "== 2. 无效参数 fail-closed 与帮助退出码 =="
# 并行跑 22 项独立的参数校验与帮助检查（各自落独立退出码文件），缩短离线测试总耗时
run_exit_case() {
    local idx="$1" label="$2" expected="$3"
    shift 3
    (
        local got=0
        "$@" >"${WORK}/arg-${idx}.out" 2>"${WORK}/arg-${idx}.err" || got=$?
        printf '%s\t%s\t%s\n' "${expected}" "${got}" "${label}" >"${WORK}/arg-${idx}.res"
    ) &
}

run_exit_case 01 "无参数退出 2" 2 /bin/bash "${SCRIPT}"
run_exit_case 02 "未知子命令退出 2" 2 /bin/bash "${SCRIPT}" unknown-cmd
run_exit_case 03 "全局 --help 退出 0" 0 /bin/bash "${SCRIPT}" --help
run_exit_case 04 "preflight --help 退出 0" 0 /bin/bash "${SCRIPT}" preflight --help
run_exit_case 05 "capture --help 退出 0" 0 /bin/bash "${SCRIPT}" capture --help
run_exit_case 06 "verify --help 退出 0" 0 /bin/bash "${SCRIPT}" verify --help
run_exit_case 07 "preflight 未知参数退出 2" 2 /bin/bash "${SCRIPT}" preflight --bogus
run_exit_case 08 "capture 缺 --out 退出 2" 2 /bin/bash "${SCRIPT}" capture --no-tcpdump
run_exit_case 09 "capture 同时传 --tcpdump 与 --no-tcpdump 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-conflict" --tcpdump --no-tcpdump
run_exit_case 10 "capture --no-tcpdump 配 --duration 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-dur" --no-tcpdump --duration 5
run_exit_case 11 "capture --no-tcpdump 配 --sudo 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-sudo" --no-tcpdump --sudo
run_exit_case 12 "capture 非法 --duration 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-neg" --tcpdump --duration -1
run_exit_case 13 "capture 非法 --tcpdump-shutdown-timeout 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-to" --tcpdump --tcpdump-shutdown-timeout 0
run_exit_case 14 "capture 路径穿越 --label 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-lbl" --no-tcpdump --label '../escape'
run_exit_case 15 "capture 不存在的 --support-dir 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-sup" --no-tcpdump --support-dir "${WORK}/no-such-support"
run_exit_case 16 "capture 不存在的 --app 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-app" --no-tcpdump --app "${WORK}/no-such.app"
run_exit_case 17 "capture 不存在的 --log-file 退出 2" 2 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-log" --no-tcpdump --log-file "${WORK}/no-such.log"
run_exit_case 18 "capture 缺 tcpdump 可执行文件退出 1 且不建目录" 1 /bin/bash "${SCRIPT}" capture --out "${WORK}/arg-notd" --tcpdump --tcpdump-bin "${WORK}/no-such-tcpdump"
run_exit_case 19 "verify 缺目录参数退出 2" 2 /bin/bash "${SCRIPT}" verify
run_exit_case 20 "verify 多余参数退出 2" 2 /bin/bash "${SCRIPT}" verify a b
run_exit_case 21 "verify 不存在的目录退出 1" 1 /bin/bash "${SCRIPT}" verify "${WORK}/no-such-bundle"
wait

for res_file in "${WORK}"/arg-*.res; do
    IFS=$'\t' read -r exp got lbl < "${res_file}"
    assert_eq "${lbl}" "${exp}" "${got}"
done
if [ ! -e "${WORK}/arg-notd" ]; then
    ok "缺 tcpdump 预检失败时不残留输出目录"
else
    bad "缺 tcpdump 预检失败却创建了输出目录"
fi

# 构造离线模拟工具与模拟 .app
MOCK_BIN="${WORK}/mock-bin"
MOCK_APP="${WORK}/mock-apps/MatchSticks Driver Station.app"
mkdir -p "${MOCK_BIN}" "${MOCK_APP}/Contents/MacOS"

cat > "${MOCK_APP}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>org.ghfrc.driverstation</string>
    <key>CFBundleExecutable</key>
    <string>MatchSticksDriverStaion</string>
    <key>CFBundleShortVersionString</key>
    <string>0.2.1-beta.mock</string>
    <key>CFBundleVersion</key>
    <string>20260106</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Local network access for FRC robot communication.</string>
</dict>
</plist>
PLIST
printf '#!/bin/sh\nexit 0\n' > "${MOCK_APP}/Contents/MacOS/MatchSticksDriverStaion"
printf '#!/bin/sh\nexit 0\n' > "${MOCK_APP}/Contents/MacOS/MatchSticksDriverStaionSim"
chmod +x "${MOCK_APP}/Contents/MacOS/MatchSticksDriverStaion" "${MOCK_APP}/Contents/MacOS/MatchSticksDriverStaionSim"

cat > "${MOCK_BIN}/mock-plutil" <<'EOF'
#!/bin/sh
# 仅实现 -extract <key> raw [--] <plist>（只读）
key=""
if [ "${1:-}" = "-extract" ]; then
    key="${2:-}"
fi
case "${key}" in
    CFBundleIdentifier) echo "org.ghfrc.driverstation" ;;
    CFBundleExecutable) echo "MatchSticksDriverStaion" ;;
    CFBundleShortVersionString) echo "0.2.1-beta.mock" ;;
    CFBundleVersion) echo "20260106" ;;
    NSLocalNetworkUsageDescription) echo "Local network access for FRC robot communication." ;;
    *) exit 1 ;;
esac
EOF

cat > "${MOCK_BIN}/mock-codesign" <<'EOF'
#!/bin/sh
if [ "${MOCK_CODESIGN_FAIL:-0}" = "1" ]; then
    echo "a sealed resource is missing or invalid" >&2
    exit 1
fi
exit 0
EOF

cat > "${MOCK_BIN}/mock-lipo" <<'EOF'
#!/bin/sh
if [ "${MOCK_LIPO_FAIL:-0}" = "1" ]; then
    echo "can't figure out the architecture type" >&2
    exit 1
fi
echo "x86_64 arm64"
EOF

cat > "${MOCK_BIN}/mock-lsof" <<'EOF'
#!/bin/sh
busy="${MOCK_LSOF_BUSY_PORT:-}"
args="$*"
if [ -n "${busy}" ]; then
    case "${args}" in
        *":${busy}"*)
            printf 'COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME\n'
            printf 'RogueProc 999 test   10u  IPv4 0x1234      0t0  UDP *:%s\n' "${busy}"
            exit 0
            ;;
    esac
fi
exit 1
EOF

cat > "${MOCK_BIN}/mock-ifconfig" <<'EOF'
#!/bin/sh
cat <<'OUT'
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
	inet 127.0.0.1 netmask 0xff000000
en9: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
	inet 10.0.0.5 netmask 0xff000000 broadcast 10.255.255.255
	status: active
utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1400
	inet 198.18.0.1 --> 198.18.0.1 netmask 0xffff0000
OUT
EOF

cat > "${MOCK_BIN}/mock-netstat" <<'EOF'
#!/bin/sh
case "$*" in
    *"-s -p udp"*)
        printf 'udp:\n\t120 datagrams received\n\t120 delivered\n\t0 dropped due to no socket\n'
        ;;
    *"-s -p ip"*)
        printf 'ip:\n\t0 packets dropped due to NECP policy\n'
        ;;
    *"-anv -p udp"*)
        printf 'Active Internet connections (including servers)\n'
        printf 'Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)\n'
        printf 'udp4       0      0  *.1150                 *.*                    \n'
        ;;
esac
exit 0
EOF

cat > "${MOCK_BIN}/mock-sw_vers" <<'EOF'
#!/bin/sh
case "$1" in
    -productName) echo "macOS" ;;
    -productVersion) echo "15.2" ;;
    -buildVersion) echo "24C101" ;;
esac
EOF

cat > "${MOCK_BIN}/mock-uname" <<'EOF'
#!/bin/sh
case "$1" in
    -s) echo "Darwin" ;;
    -r) echo "24.2.0" ;;
    -m) echo "arm64" ;;
esac
EOF

cat > "${MOCK_BIN}/mock-pgrep" <<'EOF'
#!/bin/sh
exit 1
EOF

cat > "${MOCK_BIN}/mock-tcpdump" <<'EOF'
#!/bin/sh
set -eu
trace_file="${MOCK_TCPDUMP_TRACE:-}"
pcap_out=""
args_dump="$*"
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-w" ] && [ "$#" -ge 2 ]; then
        pcap_out="$2"
        shift 2
        continue
    fi
    shift
done

if [ -n "${trace_file}" ]; then
    printf 'ARGS=%s\n' "${args_dump}" >> "${trace_file}"
fi
if [ -n "${pcap_out}" ]; then
    printf 'MOCK_PCAP_HEADER\n' > "${pcap_out}"
fi

if [ "${MOCK_TCPDUMP_STUBBORN:-0}" = "1" ]; then
    trap '' TERM
    if [ -n "${trace_file}" ]; then
        printf 'STUBBORN_STARTED\nARMED\n' >> "${trace_file}"
    fi
    while true; do
        sleep 0.1
    done
fi

on_term() {
    if [ -n "${trace_file}" ]; then
        printf 'SIG_TERM_RECEIVED\n' >> "${trace_file}"
    fi
    if [ -n "${pcap_out}" ]; then
        printf 'MOCK_PCAP_CLEAN_TRAILER\n' >> "${pcap_out}"
    fi
    exit 0
}
trap on_term TERM
if [ -n "${trace_file}" ]; then
    printf 'ARMED\n' >> "${trace_file}"
fi

while true; do
    sleep 0.05
done
EOF

cat > "${MOCK_BIN}/mock-sudo" <<'EOF'
#!/bin/sh
set -eu
trace_file="${MOCK_SUDO_TRACE:-}"
if [ "${1:-}" = "-n" ]; then
    shift
fi
case "${1:-}" in
    true)
        if [ -n "${trace_file}" ]; then
            printf 'SUDO_TRUE\n' >> "${trace_file}"
        fi
        if [ "${MOCK_SUDO_FAIL_AUTH:-0}" = "1" ]; then
            echo "sudo: a password is required" >&2
            exit 1
        fi
        exit 0
        ;;
    kill)
        shift
        sig="${1:-}"
        pid="${2:-}"
        if [ -n "${trace_file}" ]; then
            printf 'SUDO_KILL=%s\n' "${sig}" >> "${trace_file}"
        fi
        exec /bin/kill "${sig}" "${pid}"
        ;;
    *)
        if [ -n "${trace_file}" ]; then
            printf 'SUDO_EXEC=%s\n' "${1:-}" >> "${trace_file}"
        fi
        exec "$@"
        ;;
esac
EOF

chmod +x "${MOCK_BIN}"/mock-*

export BENCH_CAPTURE_CODESIGN_BIN="${MOCK_BIN}/mock-codesign"
export BENCH_CAPTURE_LIPO_BIN="${MOCK_BIN}/mock-lipo"
export BENCH_CAPTURE_LSOF_BIN="${MOCK_BIN}/mock-lsof"
export BENCH_CAPTURE_IFCONFIG_BIN="${MOCK_BIN}/mock-ifconfig"
export BENCH_CAPTURE_NETSTAT_BIN="${MOCK_BIN}/mock-netstat"
export BENCH_CAPTURE_SW_VERS_BIN="${MOCK_BIN}/mock-sw_vers"
export BENCH_CAPTURE_UNAME_BIN="${MOCK_BIN}/mock-uname"
export BENCH_CAPTURE_PGREP_BIN="${MOCK_BIN}/mock-pgrep"
export BENCH_CAPTURE_TCPDUMP_BIN="${MOCK_BIN}/mock-tcpdump"
export BENCH_CAPTURE_SUDO_BIN="${MOCK_BIN}/mock-sudo"

echo "== 3. preflight 离线模拟测试（通过 + 坏签名 + 端口占用 + 坏架构）=="
# 3a 使用本机真实 plutil 校验 Info.plist 解析，其余用例切 mock-plutil 保持整套测试 <5s
assert_exit "preflight 正常通过（真实 plutil）" 0 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" --support-dir "${WORK}/no-support-yet"
export BENCH_CAPTURE_PLUTIL_BIN="${MOCK_BIN}/mock-plutil"
assert_contains "preflight 输出版本号" "${WORK}/last.out" "0.2.1-beta.mock"
assert_contains "preflight 输出双架构" "${WORK}/last.out" "x86_64 arm64"
assert_contains "preflight 校验 UDP 1110" "${WORK}/last.out" "[PASS] 端口 UDP 1110 空闲"
assert_contains "preflight 校验 UDP 1150" "${WORK}/last.out" "[PASS] 端口 UDP 1150 空闲"
assert_contains "preflight 校验 TCP 1740" "${WORK}/last.out" "[PASS] 端口 TCP 1740 空闲"
assert_contains "preflight 列出活跃网卡 en9" "${WORK}/last.out" "en9(active, 10.0.0.5)"
assert_contains "preflight 提示隧道接口 utun4" "${WORK}/last.out" "utun4"
assert_contains "preflight 提醒输入监控权限" "${WORK}/last.out" "Input Monitoring"
assert_contains "preflight 提醒本地网络权限" "${WORK}/last.out" "Local Network"
assert_contains "preflight 汇总零失败" "${WORK}/last.out" "failures=0"

# 3b–3g 互不干扰，并行执行各负例以保持离线测试 <5s
MOCK_CODESIGN_FAIL=1 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" >"${WORK}/pf-cs.out" 2>"${WORK}/pf-cs.err" &
PF_CS_PID=$!
MOCK_LSOF_BUSY_PORT=1150 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" >"${WORK}/pf-1150.out" 2>"${WORK}/pf-1150.err" &
PF_1150_PID=$!
MOCK_LSOF_BUSY_PORT=1110 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" >"${WORK}/pf-1110.out" 2>"${WORK}/pf-1110.err" &
PF_1110_PID=$!
MOCK_LSOF_BUSY_PORT=1740 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" >"${WORK}/pf-1740.out" 2>"${WORK}/pf-1740.err" &
PF_1740_PID=$!
MOCK_LIPO_FAIL=1 /bin/bash "${SCRIPT}" preflight --app "${MOCK_APP}" >"${WORK}/pf-lipo.out" 2>"${WORK}/pf-lipo.err" &
PF_LIPO_PID=$!
/bin/bash "${SCRIPT}" preflight --app "${WORK}/missing.app" >"${WORK}/pf-miss.out" 2>"${WORK}/pf-miss.err" &
PF_MISS_PID=$!

PF_CS_RC=0; wait "${PF_CS_PID}" || PF_CS_RC=$?
PF_1150_RC=0; wait "${PF_1150_PID}" || PF_1150_RC=$?
PF_1110_RC=0; wait "${PF_1110_PID}" || PF_1110_RC=$?
PF_1740_RC=0; wait "${PF_1740_PID}" || PF_1740_RC=$?
PF_LIPO_RC=0; wait "${PF_LIPO_PID}" || PF_LIPO_RC=$?
PF_MISS_RC=0; wait "${PF_MISS_PID}" || PF_MISS_RC=$?

assert_eq "preflight 坏签名失败退出 1" "1" "${PF_CS_RC}"
assert_contains "preflight 报告代码签名失败" "${WORK}/pf-cs.out" "[FAIL] 代码签名校验失败"
assert_eq "preflight UDP 1150 占用失败退出 1" "1" "${PF_1150_RC}"
assert_contains "preflight 点名 UDP 1150 占用" "${WORK}/pf-1150.out" "[FAIL] 端口 UDP 1150 已被占用"
assert_contains "preflight 列出占用进程" "${WORK}/pf-1150.out" "RogueProc"
assert_eq "preflight UDP 1110 占用失败退出 1" "1" "${PF_1110_RC}"
assert_contains "preflight 点名 UDP 1110 占用" "${WORK}/pf-1110.out" "[FAIL] 端口 UDP 1110 已被占用"
assert_eq "preflight TCP 1740 占用失败退出 1" "1" "${PF_1740_RC}"
assert_contains "preflight 点名 TCP 1740 占用" "${WORK}/pf-1740.out" "[FAIL] 端口 TCP 1740 已被占用"
assert_eq "preflight lipo 失败退出 1" "1" "${PF_LIPO_RC}"
assert_contains "preflight 报告架构检查失败" "${WORK}/pf-lipo.out" "[FAIL] 架构检查失败"
assert_eq "preflight 缺少应用包失败退出 1" "1" "${PF_MISS_RC}"

echo "== 4. capture --no-tcpdump 与 verify 完整性校验 =="
MOCK_SUPPORT="${WORK}/support-dir"
mkdir -p "${MOCK_SUPPORT}/Sessions" "${MOCK_SUPPORT}/Logs" "${MOCK_SUPPORT}/captures" "${MOCK_SUPPORT}/diagnostics"
printf '%s\n' '{"type":"begin","format":1,"id":"s1"}' '{"type":"event","text":"UDP 接收诊断：搜索中已连续 10 秒没有收到可用应答"}' '{"type":"end","reason":"operatorDisable"}' \
    > "${MOCK_SUPPORT}/Sessions/2026-01-06_12-00-00-000.mssession"
printf 'DSLOG_MOCK_BYTES\n' > "${MOCK_SUPPORT}/Logs/2026-01-06.dslog"
printf 'DSEVENTS_MOCK\n' > "${MOCK_SUPPORT}/Logs/2026-01-06.dsevents"
printf 'WPILOG_MOCK_BYTES\n' > "${MOCK_SUPPORT}/Logs/2026-01-06.wpilog"
printf 'UDP 接收恢复：重新收到机器人应答\nRadio 状态：无响应 (TCP_ENABLE_ECN=0)\n' > "${MOCK_SUPPORT}/Logs/ds-console.log"
printf 'GHDSREC1_MOCK_CAPTURE_PAYLOAD\n' > "${MOCK_SUPPORT}/captures/bench-01.dsrec"
printf '{"sample":1,"udp_dropped_no_socket":0}\n' > "${MOCK_SUPPORT}/diagnostics/udp-544-samples.jsonl"
printf 'RadioProbe verdict=timeoutUnconfirmed #545\n' > "${MOCK_SUPPORT}/diagnostics/radio-545-probe.log"
printf 'OUTSIDE_SECRET_DO_NOT_COPY\n' > "${WORK}/outside-secret.txt"
ln -s "${WORK}/outside-secret.txt" "${MOCK_SUPPORT}/Logs/symlink-escape.log"
printf 'UDP receive diagnostics: searching (#544)\nRadio status: unreachable (#545)\n' > "${WORK}/external-ds.log"

# 记录采集前 support-dir 快照以验证严格只读
python3 -I - "${MOCK_SUPPORT}" "${WORK}/support-before.json" <<'PY'
import hashlib, json, os, sys
root, out = sys.argv[1], sys.argv[2]
snap = {}
for cur, dirs, files in os.walk(root, followlinks=False):
    dirs.sort()
    for f in sorted(files):
        p = os.path.join(cur, f)
        rel = os.path.relpath(p, root)
        if os.path.islink(p):
            snap[rel] = "SYMLINK:" + os.readlink(p)
        else:
            with open(p, "rb") as h:
                snap[rel] = hashlib.sha256(h.read()).hexdigest()
with open(out, "w", encoding="utf-8") as h:
    json.dump(snap, h, sort_keys=True)
PY

BENCH_CAPTURE_NOW_UTC=20260106T120000Z assert_exit "capture --no-tcpdump 成功" 0 \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-notcp" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --log-file "${WORK}/external-ds.log" \
    --no-tcpdump \
    --label jan6-dry

BUNDLE_NOTCP="${WORK}/out-notcp/bench-capture-20260106T120000Z-jan6-dry"
assert_contains "capture 输出 BUNDLE_DIR" "${WORK}/last.out" "BUNDLE_DIR=${BUNDLE_NOTCP}"

# 二次运行同时间戳应生成 -01，不覆盖旧目录
BENCH_CAPTURE_NOW_UTC=20260106T120000Z assert_exit "capture 同时间戳不覆盖旧证据目录" 0 \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-notcp" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --no-tcpdump \
    --label jan6-dry
if [ -d "${BUNDLE_NOTCP}-01" ]; then
    ok "冲突时间戳自动创建 -01 独立目录"
else
    bad "冲突时间戳未创建 -01 独立目录"
fi

# 校验 --no-tcpdump 证据包内容、脱敏边界与 support-dir 未修改
python3 -I - "${BUNDLE_NOTCP}" "${MOCK_SUPPORT}" "${WORK}/support-before.json" "${HOME}" <<'PY'
import hashlib, json, os, sys

bundle, support_dir, before_path, home_dir = sys.argv[1:5]
with open(os.path.join(bundle, "metadata", "metadata.json"), "r", encoding="utf-8") as h:
    meta_text = h.read()
meta = json.loads(meta_text)
with open(os.path.join(bundle, "manifest.json"), "r", encoding="utf-8") as h:
    manifest_text = h.read()
manifest = json.loads(manifest_text)

assert meta["readOnly"] is True
assert meta["stopReason"] == "snapshot_only"
assert meta["app"]["present"] is True
assert meta["app"]["shortVersion"] == "0.2.1-beta.mock"
assert meta["app"]["codesignVerified"] is True
assert meta["app"]["architectures"] == ["x86_64", "arm64"]
assert meta["tcpdump"]["requested"] is False
assert meta["tcpdump"]["shutdownStatus"] == "skipped"
assert meta["tcpdump"]["pcapCaptured"] is False
assert meta["collection"]["supportDirPresent"] is True
assert meta["collection"]["skippedSymlinks"] == 1
assert meta["collection"]["collectedByCategory"]["session_log"] >= 5
assert meta["collection"]["collectedByCategory"]["dsrec"] == 1
assert meta["collection"]["collectedByCategory"]["udp_544_diagnostics"] == 1
assert meta["collection"]["collectedByCategory"]["radio_545_probe"] == 1
assert meta["collection"]["collectedByCategory"]["console_log"] == 1
assert meta["collection"]["udp544MatchedLines"] >= 3
assert meta["collection"]["radio545MatchedLines"] >= 3

# 脱敏：metadata.json 与 manifest.json 不得泄露用户主目录或工作临时目录绝对路径
home_parent = os.path.dirname(home_dir)
forbidden_paths = [p for p in (home_dir, (home_parent + "/") if home_parent and home_parent != "/" else "", support_dir, bundle) if p]
for name, raw in [("metadata.json", meta_text), ("manifest.json", manifest_text)]:
    for bad_path in forbidden_paths:
        assert bad_path not in raw, "%s 不应包含本地路径 %s" % (name, bad_path)

paths = {item["path"] for item in manifest["files"]}
assert "network/capture.pcap" not in paths
assert "artifacts/support/Logs/symlink-escape.log" not in paths
assert "artifacts/support/Sessions/2026-01-06_12-00-00-000.mssession" in paths
assert "artifacts/support/captures/bench-01.dsrec" in paths
assert "artifacts/support/diagnostics/udp-544-samples.jsonl" in paths
assert "artifacts/support/diagnostics/radio-545-probe.log" in paths
assert "artifacts/logs/01-external-ds.log" in paths
assert "artifacts/diagnostics/udp-544-extract.log" in paths
assert "artifacts/diagnostics/radio-545-extract.log" in paths
assert "metadata/metadata.json" in paths

# 核对 support-dir 未被改动
with open(before_path, "r", encoding="utf-8") as h:
    before = json.load(h)
after = {}
for cur, dirs, files in os.walk(support_dir, followlinks=False):
    dirs.sort()
    for f in sorted(files):
        p = os.path.join(cur, f)
        rel = os.path.relpath(p, support_dir)
        if os.path.islink(p):
            after[rel] = "SYMLINK:" + os.readlink(p)
        else:
            with open(p, "rb") as h:
                after[rel] = hashlib.sha256(h.read()).hexdigest()
assert before == after, "support-dir 在只读采集后发生变化"
PY
ok "capture --no-tcpdump 产物分类、符号链接跳过、脱敏与只读不变量验证通过"

# 构造 5 份独立负例目录并并行跑 verify（互不干扰）
cp -R "${BUNDLE_NOTCP}" "${WORK}/bundle-tampered"
printf 'X' >> "${WORK}/bundle-tampered/artifacts/support/captures/bench-01.dsrec"

cp -R "${BUNDLE_NOTCP}" "${WORK}/bundle-missing"
rm -f "${WORK}/bundle-missing/artifacts/support/Sessions/2026-01-06_12-00-00-000.mssession"

cp -R "${BUNDLE_NOTCP}" "${WORK}/bundle-extra"
printf 'injected\n' > "${WORK}/bundle-extra/artifacts/injected.txt"

cp -R "${BUNDLE_NOTCP}" "${WORK}/bundle-traversal"
cat > "${WORK}/bundle-traversal/manifest.json" <<'JSON'
{
  "schemaVersion": 1,
  "algorithm": "sha256",
  "fileCount": 1,
  "totalBytes": 1,
  "files": [
    {
      "path": "../outside-secret.txt",
      "bytes": 1,
      "sha256": "0000000000000000000000000000000000000000000000000000000000000000"
    }
  ]
}
JSON

cp -R "${BUNDLE_NOTCP}" "${WORK}/bundle-badjson"
printf '{broken json\n' > "${WORK}/bundle-badjson/manifest.json"

/bin/bash "${SCRIPT}" verify "${BUNDLE_NOTCP}" >"${WORK}/v-ok.out" 2>"${WORK}/v-ok.err" &
V_OK_PID=$!
/bin/bash "${SCRIPT}" verify "${WORK}/bundle-tampered" >"${WORK}/v-tamper.out" 2>"${WORK}/v-tamper.err" &
V_TAMPER_PID=$!
/bin/bash "${SCRIPT}" verify "${WORK}/bundle-missing" >"${WORK}/v-miss.out" 2>"${WORK}/v-miss.err" &
V_MISS_PID=$!
/bin/bash "${SCRIPT}" verify "${WORK}/bundle-extra" >"${WORK}/v-extra.out" 2>"${WORK}/v-extra.err" &
V_EXTRA_PID=$!
/bin/bash "${SCRIPT}" verify "${WORK}/bundle-traversal" >"${WORK}/v-trav.out" 2>"${WORK}/v-trav.err" &
V_TRAV_PID=$!
/bin/bash "${SCRIPT}" verify "${WORK}/bundle-badjson" >"${WORK}/v-bad.out" 2>"${WORK}/v-bad.err" &
V_BAD_PID=$!

V_OK_RC=0; wait "${V_OK_PID}" || V_OK_RC=$?
V_TAMPER_RC=0; wait "${V_TAMPER_PID}" || V_TAMPER_RC=$?
V_MISS_RC=0; wait "${V_MISS_PID}" || V_MISS_RC=$?
V_EXTRA_RC=0; wait "${V_EXTRA_PID}" || V_EXTRA_RC=$?
V_TRAV_RC=0; wait "${V_TRAV_PID}" || V_TRAV_RC=$?
V_BAD_RC=0; wait "${V_BAD_PID}" || V_BAD_RC=$?

assert_eq "verify 合法证据包通过" "0" "${V_OK_RC}"
assert_contains "verify 输出通过汇总" "${WORK}/v-ok.out" "[PASS] 证据包完整性校验通过"
assert_eq "verify 检出篡改文件并失败" "1" "${V_TAMPER_RC}"
assert_contains "verify 报错点名被篡改文件" "${WORK}/v-tamper.err" "artifacts/support/captures/bench-01.dsrec"
assert_eq "verify 检出缺失文件并失败" "1" "${V_MISS_RC}"
assert_contains "verify 报错点名缺失文件" "${WORK}/v-miss.err" "2026-01-06_12-00-00-000.mssession"
assert_eq "verify 检出未登记文件并失败" "1" "${V_EXTRA_RC}"
assert_contains "verify 报错点名未登记文件" "${WORK}/v-extra.err" "artifacts/injected.txt"
assert_eq "verify 拒绝 manifest 路径穿越" "1" "${V_TRAV_RC}"
assert_eq "verify 拒绝损坏的 manifest.json" "1" "${V_BAD_RC}"

echo "== 5. capture --tcpdump 模拟抓包与 INT/TERM 有界收尾 =="
# 并行拉起 5 个互不干扰的离线模拟抓包用例（含 --sudo 路径与无凭据 fail-closed），缩短总耗时到 <5s
TRACE_TERM="${WORK}/tcpdump-term.trace"
READY_TERM="${WORK}/tcpdump-term.ready"
TRACE_INT="${WORK}/tcpdump-int.trace"
READY_INT="${WORK}/tcpdump-int.ready"
TRACE_STUB="${WORK}/tcpdump-stub.trace"
READY_STUB="${WORK}/tcpdump-stub.ready"
TRACE_DUR="${WORK}/tcpdump-dur.trace"
TRACE_SUDO_WRAP="${WORK}/sudo-wrap.trace"
TRACE_SUDO_TD="${WORK}/tcpdump-sudo.trace"
READY_SUDO="${WORK}/tcpdump-sudo.ready"

# 5a. SIGTERM 触发平滑收尾
MOCK_TCPDUMP_TRACE="${TRACE_TERM}" \
BENCH_CAPTURE_READY_FILE="${READY_TERM}" \
BENCH_CAPTURE_NOW_UTC=20260106T120500Z \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-tcp-term" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --tcpdump \
    --iface en9 \
    >"${WORK}/tcp-term.out" 2>"${WORK}/tcp-term.err" &
CAP_TERM_PID=$!

# 5c. 顽固 tcpdump 忽略 SIGTERM：验证有界超时强制收尾
STUB_START="${SECONDS}"
MOCK_TCPDUMP_TRACE="${TRACE_STUB}" \
MOCK_TCPDUMP_STUBBORN=1 \
BENCH_CAPTURE_READY_FILE="${READY_STUB}" \
BENCH_CAPTURE_NOW_UTC=20260106T120700Z \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-tcp-stub" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --tcpdump \
    --iface en9 \
    --tcpdump-shutdown-timeout 1 \
    >"${WORK}/tcp-stub.out" 2>"${WORK}/tcp-stub.err" &
CAP_STUB_PID=$!

# 5d. --duration 1 定时平滑停止
MOCK_TCPDUMP_TRACE="${TRACE_DUR}" \
BENCH_CAPTURE_NOW_UTC=20260106T120800Z \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-tcp-dur" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --tcpdump \
    --iface en9 \
    --duration 1 \
    >"${WORK}/tcp-dur.out" 2>"${WORK}/tcp-dur.err" &
CAP_DUR_PID=$!

# 5e. --tcpdump --sudo 经 sudo -n 探活与发信号（防 macOS 提权进程 EPERM）
MOCK_SUDO_TRACE="${TRACE_SUDO_WRAP}" \
MOCK_TCPDUMP_TRACE="${TRACE_SUDO_TD}" \
BENCH_CAPTURE_READY_FILE="${READY_SUDO}" \
BENCH_CAPTURE_NOW_UTC=20260106T120900Z \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-tcp-sudo" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --tcpdump \
    --sudo \
    --iface en9 \
    >"${WORK}/tcp-sudo.out" 2>"${WORK}/tcp-sudo.err" &
CAP_SUDO_PID=$!

# 5f. --tcpdump --sudo 无缓存凭据时 fail-closed 且不创建输出目录
MOCK_SUDO_FAIL_AUTH=1 \
    /bin/bash "${SCRIPT}" capture \
    --out "${WORK}/out-tcp-sudo-denied" \
    --support-dir "${MOCK_SUPPORT}" \
    --app "${MOCK_APP}" \
    --tcpdump \
    --sudo \
    --iface en9 \
    >"${WORK}/tcp-sudo-denied.out" 2>"${WORK}/tcp-sudo-denied.err" &
CAP_SUDO_DENIED_PID=$!

# 5b. SIGINT 触发平滑收尾与 5a/5c/5d/5e 并行启动（恢复 SIGINT 默认处置，避免非交互 & 屏蔽 SIGINT）
python3 -I - "${SCRIPT}" "${WORK}/out-tcp-int" "${MOCK_SUPPORT}" "${MOCK_APP}" "${TRACE_INT}" "${READY_INT}" <<'PY' >"${WORK}/tcp-int.out" 2>"${WORK}/tcp-int.err" &
import os, signal, subprocess, sys, time

script, out_dir, support_dir, app_path, trace_file, ready_file = sys.argv[1:7]
env = dict(os.environ)
env["MOCK_TCPDUMP_TRACE"] = trace_file
env["BENCH_CAPTURE_READY_FILE"] = ready_file
env["BENCH_CAPTURE_NOW_UTC"] = "20260106T120600Z"

def restore_sigint():
    signal.signal(signal.SIGINT, signal.SIG_DFL)

proc = subprocess.Popen(
    ["/bin/bash", script, "capture", "--out", out_dir, "--support-dir", support_dir,
     "--app", app_path, "--tcpdump", "--iface", "en9"],
    env=env,
    preexec_fn=restore_sigint,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
deadline = time.time() + 4.0
while time.time() < deadline:
    ready_ok = os.path.exists(ready_file) and os.path.getsize(ready_file) > 0
    armed_ok = False
    if os.path.exists(trace_file):
        with open(trace_file, "r", encoding="utf-8", errors="replace") as h:
            armed_ok = "ARMED" in h.read()
    if ready_ok and armed_ok:
        break
    time.sleep(0.05)
assert os.path.exists(ready_file) and os.path.getsize(ready_file) > 0, "SIGINT 用例 tcpdump 未就绪"
with open(trace_file, "r", encoding="utf-8", errors="replace") as h:
    assert "ARMED" in h.read(), "SIGINT 用例 mock tcpdump 未完成 trap 武装"
proc.send_signal(signal.SIGINT)
stdout, stderr = proc.communicate(timeout=5.0)
assert proc.returncode == 0, "SIGINT 退出码应为 0，实际 %s，stderr=%s" % (proc.returncode, stderr.decode("utf-8", "replace"))
PY
CAP_INT_PID=$!

TEST_ACTIVE_PIDS=("${CAP_TERM_PID}" "${CAP_INT_PID}" "${CAP_STUB_PID}" "${CAP_DUR_PID}" "${CAP_SUDO_PID}" "${CAP_SUDO_DENIED_PID}")

if wait_for_file "${READY_TERM}" 80 && wait_for_pattern "${TRACE_TERM}" "ARMED" 80; then
    ok "capture --tcpdump 启动模拟 tcpdump 就绪（SIGTERM 用例）"
else
    bad "capture --tcpdump 未在预期时间内就绪（SIGTERM 用例）"
fi
MOCK_TD_PID="$(cat "${READY_TERM}" 2>/dev/null || true)"
kill -TERM "${CAP_TERM_PID}" 2>/dev/null || true

if wait_for_file "${READY_SUDO}" 80 && wait_for_pattern "${TRACE_SUDO_TD}" "ARMED" 80; then
    ok "capture --tcpdump --sudo 启动模拟 tcpdump 就绪"
else
    bad "capture --tcpdump --sudo 未在预期时间内就绪"
fi
SUDO_TD_PID="$(cat "${READY_SUDO}" 2>/dev/null || true)"
kill -TERM "${CAP_SUDO_PID}" 2>/dev/null || true

if wait_for_file "${READY_STUB}" 80 && wait_for_pattern "${TRACE_STUB}" "ARMED" 80; then
    ok "顽固 tcpdump 用例启动就绪"
else
    bad "顽固 tcpdump 用例未就绪"
fi
STUB_TD_PID="$(cat "${READY_STUB}" 2>/dev/null || true)"
kill -TERM "${CAP_STUB_PID}" 2>/dev/null || true

CAP_TERM_RC=0
wait "${CAP_TERM_PID}" || CAP_TERM_RC=$?
CAP_INT_RC=0
wait "${CAP_INT_PID}" || CAP_INT_RC=$?
CAP_SUDO_RC=0
wait "${CAP_SUDO_PID}" || CAP_SUDO_RC=$?
CAP_SUDO_DENIED_RC=0
wait "${CAP_SUDO_DENIED_PID}" || CAP_SUDO_DENIED_RC=$?
CAP_STUB_RC=0
wait "${CAP_STUB_PID}" || CAP_STUB_RC=$?
STUB_ELAPSED=$((SECONDS - STUB_START))
CAP_DUR_RC=0
wait "${CAP_DUR_PID}" || CAP_DUR_RC=$?
TEST_ACTIVE_PIDS=()

assert_eq "capture --tcpdump 收到 SIGINT 后平滑收尾退出 0" "0" "${CAP_INT_RC}"

assert_eq "capture --tcpdump 收到 SIGTERM 后平滑收尾退出 0" "0" "${CAP_TERM_RC}"
assert_contains "模拟 tcpdump 收到 SIGTERM" "${TRACE_TERM}" "SIG_TERM_RECEIVED"
assert_contains "tcpdump 过滤器覆盖 UDP 1110" "${TRACE_TERM}" "udp port 1110"
assert_contains "tcpdump 过滤器覆盖 UDP 1150" "${TRACE_TERM}" "udp port 1150"
assert_contains "tcpdump 过滤器覆盖 UDP 5353" "${TRACE_TERM}" "udp port 5353"
assert_contains "tcpdump 过滤器覆盖 TCP 1740" "${TRACE_TERM}" "tcp port 1740"
assert_contains "tcpdump 过滤器覆盖 TCP 80" "${TRACE_TERM}" "tcp port 80"
if [ -n "${MOCK_TD_PID}" ] && kill -0 "${MOCK_TD_PID}" 2>/dev/null; then
    bad "模拟 tcpdump 进程未退出（pid=${MOCK_TD_PID}）"
else
    ok "模拟 tcpdump 进程已彻底退出"
fi

BUNDLE_TCP_TERM="${WORK}/out-tcp-term/bench-capture-20260106T120500Z"
BUNDLE_TCP_INT="${WORK}/out-tcp-int/bench-capture-20260106T120600Z"
BUNDLE_TCP_STUB="${WORK}/out-tcp-stub/bench-capture-20260106T120700Z"
BUNDLE_TCP_DUR="${WORK}/out-tcp-dur/bench-capture-20260106T120800Z"
BUNDLE_TCP_SUDO="${WORK}/out-tcp-sudo/bench-capture-20260106T120900Z"

assert_contains "capture.pcap 写入平滑退出尾标" "${BUNDLE_TCP_TERM}/network/capture.pcap" "MOCK_PCAP_CLEAN_TRAILER"
assert_contains "SIGINT 用例同样向模拟 tcpdump 发送 SIGTERM" "${TRACE_INT}" "SIG_TERM_RECEIVED"
assert_eq "capture --tcpdump --sudo 平滑收尾退出 0" "0" "${CAP_SUDO_RC}"
assert_contains "--sudo 预检调用 sudo -n true" "${TRACE_SUDO_WRAP}" "SUDO_TRUE"
assert_contains "--sudo 启动经 sudo -n tcpdump" "${TRACE_SUDO_WRAP}" "SUDO_EXEC=${MOCK_BIN}/mock-tcpdump"
assert_contains "--sudo 探活经 sudo -n kill -0" "${TRACE_SUDO_WRAP}" "SUDO_KILL=-0"
assert_contains "--sudo 停止经 sudo -n kill -TERM" "${TRACE_SUDO_WRAP}" "SUDO_KILL=-TERM"
assert_contains "--sudo 下模拟 tcpdump 收到 SIGTERM" "${TRACE_SUDO_TD}" "SIG_TERM_RECEIVED"
assert_contains "--sudo capture.pcap 写入平滑退出尾标" "${BUNDLE_TCP_SUDO}/network/capture.pcap" "MOCK_PCAP_CLEAN_TRAILER"
if [ -n "${SUDO_TD_PID}" ] && kill -0 "${SUDO_TD_PID}" 2>/dev/null; then
    bad "--sudo 模拟 tcpdump 进程未退出（pid=${SUDO_TD_PID}）"
else
    ok "--sudo 模拟 tcpdump 进程已彻底退出"
fi
assert_eq "--sudo 无缓存凭据 fail-closed 退出 1" "1" "${CAP_SUDO_DENIED_RC}"
if [ ! -e "${WORK}/out-tcp-sudo-denied" ]; then
    ok "--sudo 预检失败时不残留输出目录"
else
    bad "--sudo 预检失败却创建了输出目录"
fi
assert_eq "顽固 tcpdump 超时强杀后仍正常收口退出 0" "0" "${CAP_STUB_RC}"
if [ "${STUB_ELAPSED}" -le 4 ]; then
    ok "顽固 tcpdump 在有界时间内结束（耗时 ${STUB_ELAPSED}s）"
else
    bad "顽固 tcpdump 收尾超时过长（耗时 ${STUB_ELAPSED}s）"
fi
if [ -n "${STUB_TD_PID}" ] && kill -0 "${STUB_TD_PID}" 2>/dev/null; then
    bad "顽固 tcpdump 进程未被 SIGKILL 清理（pid=${STUB_TD_PID}）"
else
    ok "顽固 tcpdump 进程已按超时边界强杀清理"
fi
assert_eq "capture --tcpdump --duration 1 定时平滑收尾退出 0" "0" "${CAP_DUR_RC}"
assert_contains "定时结束向模拟 tcpdump 发送 SIGTERM" "${TRACE_DUR}" "SIG_TERM_RECEIVED"

python3 -I - \
    "${BUNDLE_TCP_TERM}/metadata/metadata.json" \
    "${BUNDLE_TCP_INT}/metadata/metadata.json" \
    "${BUNDLE_TCP_STUB}/metadata/metadata.json" \
    "${BUNDLE_TCP_DUR}/metadata/metadata.json" \
    "${BUNDLE_TCP_SUDO}/metadata/metadata.json" <<'PY'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as h:
    m_term = json.load(h)
assert m_term["stopReason"] == "signal:TERM", m_term["stopReason"]
assert m_term["tcpdump"]["requested"] is True
assert m_term["tcpdump"]["iface"] == "en9"
assert m_term["tcpdump"]["shutdownStatus"] == "sigterm_clean", m_term["tcpdump"]["shutdownStatus"]
assert m_term["tcpdump"]["pcapCaptured"] is True

with open(sys.argv[2], "r", encoding="utf-8") as h:
    m_int = json.load(h)
assert m_int["stopReason"] == "signal:INT", m_int["stopReason"]
assert m_int["tcpdump"]["shutdownStatus"] == "sigterm_clean", m_int["tcpdump"]["shutdownStatus"]

with open(sys.argv[3], "r", encoding="utf-8") as h:
    m_stub = json.load(h)
assert m_stub["tcpdump"]["shutdownStatus"] == "sigkill_after_timeout", m_stub["tcpdump"]["shutdownStatus"]

with open(sys.argv[4], "r", encoding="utf-8") as h:
    m_dur = json.load(h)
assert m_dur["stopReason"] == "duration_elapsed", m_dur["stopReason"]
assert m_dur["tcpdump"]["shutdownStatus"] == "sigterm_clean", m_dur["tcpdump"]["shutdownStatus"]

with open(sys.argv[5], "r", encoding="utf-8") as h:
    m_sudo = json.load(h)
assert m_sudo["stopReason"] == "signal:TERM", m_sudo["stopReason"]
assert m_sudo["tcpdump"]["shutdownStatus"] == "sigterm_clean", m_sudo["tcpdump"]["shutdownStatus"]
assert m_sudo["tcpdump"]["pcapCaptured"] is True
PY
ok "5 组 capture --tcpdump 元数据核对全部通过"

/bin/bash "${SCRIPT}" verify "${BUNDLE_TCP_TERM}" >"${WORK}/vt-term.out" 2>"${WORK}/vt-term.err" &
VT_TERM_PID=$!
/bin/bash "${SCRIPT}" verify "${BUNDLE_TCP_INT}" >"${WORK}/vt-int.out" 2>"${WORK}/vt-int.err" &
VT_INT_PID=$!
/bin/bash "${SCRIPT}" verify "${BUNDLE_TCP_STUB}" >"${WORK}/vt-stub.out" 2>"${WORK}/vt-stub.err" &
VT_STUB_PID=$!
/bin/bash "${SCRIPT}" verify "${BUNDLE_TCP_DUR}" >"${WORK}/vt-dur.out" 2>"${WORK}/vt-dur.err" &
VT_DUR_PID=$!
/bin/bash "${SCRIPT}" verify "${BUNDLE_TCP_SUDO}" >"${WORK}/vt-sudo.out" 2>"${WORK}/vt-sudo.err" &
VT_SUDO_PID=$!

VT_TERM_RC=0; wait "${VT_TERM_PID}" || VT_TERM_RC=$?
VT_INT_RC=0; wait "${VT_INT_PID}" || VT_INT_RC=$?
VT_STUB_RC=0; wait "${VT_STUB_PID}" || VT_STUB_RC=$?
VT_DUR_RC=0; wait "${VT_DUR_PID}" || VT_DUR_RC=$?
VT_SUDO_RC=0; wait "${VT_SUDO_PID}" || VT_SUDO_RC=$?

assert_eq "verify SIGTERM 抓包证据包通过" "0" "${VT_TERM_RC}"
assert_eq "verify SIGINT 抓包证据包通过" "0" "${VT_INT_RC}"
assert_eq "verify 超时强杀抓包证据包通过" "0" "${VT_STUB_RC}"
assert_eq "verify 定时抓包证据包通过" "0" "${VT_DUR_RC}"
assert_eq "verify --sudo 抓包证据包通过" "0" "${VT_SUDO_RC}"

echo ""
echo "test-bench-capture 汇总：${PASS_COUNT} passed, ${FAIL_COUNT} failed"
if [ "${FAIL_COUNT}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish
