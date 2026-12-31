#!/bin/bash
# scripts/test-room-5b-cross-host.sh — scripts/room-5b-cross-host.sh 的全离线回归测试（可由 validate-all.sh 自动发现）
# 纯离线、零网络、零真实 SSH、不启动真实应用、不控制真实机器人；兼容 macOS bash 3.2，成功时 stderr 为 0 字节。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORK="$(mktemp -d "${TMP_BASE}/matchsticks-room-5b-test.XXXXXX")"
WORK="$(cd "${WORK}" && pwd)"

test_cleanup() {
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

# 并行执行独立用例，将退出码写进独立结果文件以缩短离线回归总耗时（目标 < 3s）
run_case_async() {
    local tag="$1" label="$2" expected="$3"
    shift 3
    (
        local got=0
        "$@" >"${WORK}/${tag}.out" 2>"${WORK}/${tag}.err" || got=$?
        printf '%s\t%s\t%s\n' "${expected}" "${got}" "${label}" >"${WORK}/${tag}.res"
    ) &
}

collect_case_results() {
    local prefix="$1"
    local res_file=""
    local exp="" got="" lbl=""
    for res_file in "${WORK}"/${prefix}-*.res; do
        [ -f "${res_file}" ] || continue
        IFS=$'\t' read -r exp got lbl < "${res_file}"
        assert_eq "${lbl}" "${exp}" "${got}"
    done
}

if ! command -v python3 >/dev/null 2>&1; then
    echo "test-room-5b-cross-host.sh: 找不到 python3" >&2
    exit 1
fi

SCRIPT="scripts/room-5b-cross-host.sh"
TEST_SCRIPT="scripts/test-room-5b-cross-host.sh"
SHA_A="60f4fa5a8e6343479a2ed221c5f6e5e3453192d6"
SHA_B="1111111122222222333333334444444455555555"

echo "== 1. Bash 3.2 语法、退出守卫、零机器人控制与隐私静态检查 =="
if /bin/bash -n "${SCRIPT}" && /bin/bash -n "${TEST_SCRIPT}"; then
    ok "两个脚本通过 macOS bash 3.2 语法检查（/bin/bash -n）"
else
    bad "bash 3.2 语法检查失败"
fi

static_rc=0
python3 -I - "${SCRIPT}" "${TEST_SCRIPT}" >"${WORK}/static.out" 2>"${WORK}/static.err" <<'PY' || static_rc=$?
import os
import re
import sys

script_path, test_path = sys.argv[1], sys.argv[2]
failures = []

TRAP_EXIT = re.compile(r"(?<![\w-])trap\b.*\bEXIT\b")
FULLWIDTH = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7f])")

for path in (script_path, test_path):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    for req in ("exit-guard.sh", "matchsticks_exit_guard_install", "matchsticks_exit_guard_finish"):
        if req not in text:
            failures.append("%s 缺少 %s" % (path, req))

    home_dir = os.path.expanduser("~")
    home_parent = os.path.dirname(home_dir)
    for prefix in (home_dir, (home_parent + "/") if home_parent and home_parent != "/" else ""):
        if prefix and prefix in text:
            failures.append("%s 包含本地用户目录前缀：%s" % (path, prefix))

with open(script_path, "r", encoding="utf-8") as handle:
    script_text = handle.read()

non_comment_lines = []
for lineno, raw in enumerate(script_text.splitlines(), 1):
    if raw.lstrip().startswith("#"):
        continue
    non_comment_lines.append((lineno, raw))

forbidden_patterns = [
    ("直接写 trap ... EXIT", TRAP_EXIT.pattern),
    ("$变量后紧跟非 ASCII 字符", FULLWIDTH.pattern),
    ("机器人控制/使能 API", r"/api/enable|ds_core|MatchSticksDriverStaionCLI|MatchSticksDriverStaionSim"),
    ("原始发包/注入工具", r"\b(nc|ncat|socat|hping|scapy)\b|SOCK_DGRAM|\.sendto\("),
    ("修改系统设置或应用包", r"defaults\s+write|plutil\s+-replace|codesign\s+(--force|-s\b)|rm\s+-rf\s+/Applications"),
    ("拉起图形应用", r"\bopen\s+-a\b|\bosascript\b"),
    ("泄露本机主机名", r"\buname\s+-[a-zA-Z]*[an]\b|\bhostname\b"),
    ("个人邮箱地址", r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}"),
    ("硬编码 IPv4 地址", r"\b(?:\d{1,3}\.){3}\d{1,3}\b"),
]
for label, pattern in forbidden_patterns:
    for lineno, line in non_comment_lines:
        if re.search(pattern, line):
            failures.append("%s 命中 %s 第 %d 行：%s" % (label, script_path, lineno, line.strip()))

if failures:
    for item in failures:
        print(item, file=sys.stderr)
    sys.exit(1)
PY
if [ "${static_rc}" -eq 0 ]; then
    ok "退出守卫、只读零控制、无硬编码主机/路径与 bash 3.2 变量边界静态检查通过"
else
    bad "静态检查失败：$(cat "${WORK}/static.err")"
fi

echo "== 2. CLI 参数 fail-closed 与帮助退出码 =="
mkdir -p "${WORK}/non-empty-dir"
printf 'x\n' > "${WORK}/non-empty-dir/existing.txt"
ln -s "${WORK}/non-empty-dir" "${WORK}/symlink-dir"

run_case_async arg-01 "无参数退出 2" 2 /bin/bash "${SCRIPT}"
run_case_async arg-02 "未知子命令退出 2" 2 /bin/bash "${SCRIPT}" bogus-cmd
run_case_async arg-03 "全局 --help 退出 0" 0 /bin/bash "${SCRIPT}" --help
run_case_async arg-04 "preflight --help 退出 0" 0 /bin/bash "${SCRIPT}" preflight --help
run_case_async arg-05 "collect --help 退出 0" 0 /bin/bash "${SCRIPT}" collect --help
run_case_async arg-06 "verify --help 退出 0" 0 /bin/bash "${SCRIPT}" verify --help
run_case_async arg-07 "preflight 缺 --remote-host 退出 2" 2 env -u MATCHSTICKS_ROOM_5B_REMOTE_HOST /bin/bash "${SCRIPT}" preflight
run_case_async arg-08 "preflight 拒绝前导连字符 --remote-host（防 SSH 选项注入）" 2 /bin/bash "${SCRIPT}" preflight --remote-host -oProxyCommand=evil
run_case_async arg-09 "preflight 拒绝含空白 --remote-host" 2 /bin/bash "${SCRIPT}" preflight --remote-host "bad host"
run_case_async arg-10 "preflight 未知参数退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --bogus
run_case_async arg-11 "preflight 非法 --tcp-port 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --tcp-port 70000
run_case_async arg-12 "preflight 非法 --udp-port 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --udp-port 19795,abc
run_case_async arg-13 "preflight 非法 --clock-samples 0 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --clock-samples 0
run_case_async arg-14 "preflight 非法 --max-rtt-ms 0 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --max-rtt-ms 0
run_case_async arg-15 "preflight 路径穿越 --remote-label 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --remote-label "../escape"
run_case_async arg-16 "preflight 冲突 --remote-repo 与 --remote-sha-file 退出 2" 2 /bin/bash "${SCRIPT}" preflight --remote-host mock-peer --remote-repo /r --remote-sha-file /f
run_case_async arg-17 "collect 缺 --out 退出 2" 2 /bin/bash "${SCRIPT}" collect --host "${WORK}/missing.json"
run_case_async arg-18 "collect 缺 --host 退出 2" 2 /bin/bash "${SCRIPT}" collect --out "${WORK}/c-empty"
run_case_async arg-19 "collect 拒绝非空 --out 退出 2" 2 /bin/bash "${SCRIPT}" collect --out "${WORK}/non-empty-dir" --host "${WORK}/missing.json"
run_case_async arg-20 "collect 拒绝符号链接 --out 退出 2" 2 /bin/bash "${SCRIPT}" collect --out "${WORK}/symlink-dir" --host "${WORK}/missing.json"
run_case_async arg-21 "collect 非法 --skew-threshold-ms 0 退出 2" 2 /bin/bash "${SCRIPT}" collect --out "${WORK}/c-badthr" --host "${WORK}/missing.json" --skew-threshold-ms 0
run_case_async arg-22 "collect 路径穿越 --round-id 退出 2" 2 /bin/bash "${SCRIPT}" collect --out "${WORK}/c-badr" --host "${WORK}/missing.json" --round-id "../bad"
run_case_async arg-23 "verify 缺目录参数退出 2" 2 /bin/bash "${SCRIPT}" verify
run_case_async arg-24 "verify 多余位置参数退出 2" 2 /bin/bash "${SCRIPT}" verify a b
run_case_async arg-25 "verify 不存在目录退出 1" 1 /bin/bash "${SCRIPT}" verify "${WORK}/no-such-bundle"
run_case_async arg-26 "verify 拒绝符号链接目录退出 1" 1 /bin/bash "${SCRIPT}" verify "${WORK}/symlink-dir"
wait
collect_case_results arg

# 构造离线模拟工具
MOCK_BIN="${WORK}/mock-bin"
mkdir -p "${MOCK_BIN}"

cat > "${MOCK_BIN}/mock-git" <<'EOF'
#!/bin/sh
if [ "${MOCK_GIT_FAIL:-0}" = "1" ]; then
    echo "fatal: not a git repository" >&2
    exit 128
fi
printf '%s\n' "${MOCK_LOCAL_SHA:-60f4fa5a8e6343479a2ed221c5f6e5e3453192d6}"
EOF

cat > "${MOCK_BIN}/mock-uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -s) echo "Darwin" ;;
    -m) echo "arm64" ;;
    *) echo "unexpected uname flag: $*" >&2; exit 2 ;;
esac
EOF

cat > "${MOCK_BIN}/mock-sw-vers" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -productVersion) echo "15.2" ;;
    *) exit 1 ;;
esac
EOF

cat > "${MOCK_BIN}/mock-lsof" <<'EOF'
#!/bin/sh
args="$*"
if [ -n "${MOCK_LOCAL_BUSY_SPEC:-}" ]; then
    case "${args}" in
        *"${MOCK_LOCAL_BUSY_SPEC}"*)
            printf 'COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME\n'
            printf 'PeerProc  424 test   12u  IPv4 0x9999      0t0  %s\n' "${MOCK_LOCAL_BUSY_SPEC}"
            exit 0
            ;;
    esac
fi
exit 1
EOF

cat > "${MOCK_BIN}/mock-ss" <<'EOF'
#!/bin/sh
if [ -n "${MOCK_SS_BUSY_LINE:-}" ]; then
    if [ "${2:-}" = "${MOCK_SS_BUSY_FLAG:--lnu}" ]; then
        printf '%s\n' "${MOCK_SS_BUSY_LINE}"
        exit 0
    fi
fi
exit 0
EOF

cat > "${MOCK_BIN}/mock-date" <<'EOF'
#!/bin/sh
if [ "${MOCK_DATE_BSD_NONNUMERIC:-0}" = "1" ]; then
    printf '17000000003N\n'
    exit 0
fi
if [ "${1:-}" != "+%s%3N" ]; then
    exit 1
fi
seq_file="${MOCK_DATE_SEQ_FILE:-}"
idx_file="${MOCK_DATE_IDX_FILE:-}"
if [ -n "${seq_file}" ] && [ -n "${idx_file}" ] && [ -f "${seq_file}" ]; then
    idx=0
    if [ -f "${idx_file}" ]; then
        read -r idx < "${idx_file}"
    fi
    idx=$((idx + 1))
    printf '%s\n' "${idx}" > "${idx_file}"
    sed -n "${idx}p" "${seq_file}"
    exit 0
fi
printf '1700000000000\n'
EOF

cat > "${MOCK_BIN}/mock-ssh" <<'EOF'
#!/bin/sh
if [ "${MOCK_SSH_UNREACHABLE:-0}" = "1" ]; then
    echo "ssh: connect to host mock-remote: Operation timed out" >&2
    exit 255
fi
cmd=""
for arg in "$@"; do
    cmd="${arg}"
done
case "${cmd}" in
    *"ROOM5B_SHA="*)
        printf 'ROOM5B_OS=%s\n' "${MOCK_REMOTE_OS:-Linux}"
        printf 'ROOM5B_ARCH=%s\n' "${MOCK_REMOTE_ARCH:-x86_64}"
        printf 'ROOM5B_SHA=%s\n' "${MOCK_REMOTE_SHA:-60f4fa5a8e6343479a2ed221c5f6e5e3453192d6}"
        exit 0
        ;;
    *"ROOM5B_PORT_TOOL"*)
        printf 'ROOM5B_PORT_TOOL=ss\n'
        for spec in tcp:19795 udp:19795 udp:19796; do
            proto="${spec%%:*}"
            port="${spec#*:}"
            if [ "${MOCK_REMOTE_BUSY:-}" = "${spec}" ]; then
                printf 'ROOM5B_PORT\t%s\t%s\tBUSY\tremote-holder:%s\n' "${proto}" "${port}" "${port}"
            else
                printf 'ROOM5B_PORT\t%s\t%s\tFREE\t\n' "${proto}" "${port}"
            fi
        done
        exit 0
        ;;
    *"ROOM5B_CLOCK_MS"*)
        cseq="${MOCK_REMOTE_CLOCK_SEQ_FILE:-}"
        cidx_file="${MOCK_REMOTE_CLOCK_IDX_FILE:-}"
        if [ -n "${cseq}" ] && [ -n "${cidx_file}" ] && [ -f "${cseq}" ]; then
            cidx=0
            if [ -f "${cidx_file}" ]; then
                read -r cidx < "${cidx_file}"
            fi
            cidx=$((cidx + 1))
            printf '%s\n' "${cidx}" > "${cidx_file}"
            val="$(sed -n "${cidx}p" "${cseq}")"
            printf 'ROOM5B_CLOCK_MS=%s\n' "${val}"
            exit 0
        fi
        printf 'ROOM5B_CLOCK_MS=%s\n' "${MOCK_REMOTE_CLOCK_DEFAULT:-1700000000120}"
        exit 0
        ;;
    *)
        echo "unexpected mock-ssh command: ${cmd}" >&2
        exit 2
        ;;
esac
EOF

chmod +x "${MOCK_BIN}"/mock-*

echo "== 3. preflight：离线模拟通过、SSH 不可达、端口占用、SHA 不一致与时钟 RTT 边界 =="

# 准备所有 preflight 用例输入并并行运行
cat > "${WORK}/date-pass.seq" <<'EOF'
1700000000000
1700000000020
1700000001000
1700000001008
1700000002000
1700000002030
EOF
cat > "${WORK}/rclock-pass.seq" <<'EOF'
1700000000130
1700000001124
1700000002135
EOF
cat > "${WORK}/date-slow.seq" <<'EOF'
1700000000000
1700000000600
EOF
cat > "${WORK}/rclock-slow.seq" <<'EOF'
1700000000300
EOF

printf 'mock-release-archive-payload\n' > "${WORK}/mock-archive.tar.gz"
ARCHIVE_SHA="$(python3 -I - "${WORK}/mock-archive.tar.gz" <<'PY'
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY
)"

PREFLIGHT_PASS_JSON="${WORK}/preflight-pass.json"
PF_COMMON_BINS=(
    --git-bin "${MOCK_BIN}/mock-git"
    --ssh-bin "${MOCK_BIN}/mock-ssh"
    --lsof-bin "${MOCK_BIN}/mock-lsof"
    --date-bin "${MOCK_BIN}/mock-date"
    --uname-bin "${MOCK_BIN}/mock-uname"
    --sw-vers-bin "${MOCK_BIN}/mock-sw-vers"
)

run_case_async pf-01 "preflight 正常场景退出 0" 0 \
    env MOCK_LOCAL_SHA="${SHA_A}" MOCK_REMOTE_SHA="${SHA_A}" \
        MOCK_DATE_SEQ_FILE="${WORK}/date-pass.seq" MOCK_DATE_IDX_FILE="${WORK}/date-pass.idx" \
        MOCK_REMOTE_CLOCK_SEQ_FILE="${WORK}/rclock-pass.seq" MOCK_REMOTE_CLOCK_IDX_FILE="${WORK}/rclock-pass.idx" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "secret-ssh-alias-must-not-leak" \
        --remote-label "member-linux" \
        --remote-repo "/opt/mock-repo/dir'with-quote" \
        --clock-samples 3 --max-rtt-ms 500 --out "${PREFLIGHT_PASS_JSON}" \
        "${PF_COMMON_BINS[@]}"

run_case_async pf-02 "preflight 归档 SHA-256 匹配通过退出 0" 0 \
    env MOCK_REMOTE_SHA="${ARCHIVE_SHA}" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-archive-peer" \
        --archive-file "${WORK}/mock-archive.tar.gz" \
        --remote-sha-file "/var/mock/archive.sha256" \
        --clock-samples 1 "${PF_COMMON_BINS[@]}"

run_case_async pf-03 "preflight BSD date 非纯数字自动回退 python3 时钟通过" 0 \
    env MOCK_DATE_BSD_NONNUMERIC=1 \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-bsd-date-peer" \
        --clock-samples 1 --max-rtt-ms 5000 "${PF_COMMON_BINS[@]}"

run_case_async pf-04 "preflight SSH 不可达退出 1" 1 \
    env MOCK_SSH_UNREACHABLE=1 \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-unreachable" \
        --out "${WORK}/pf-unreach.json" "${PF_COMMON_BINS[@]}"

run_case_async pf-05 "preflight 本机 TCP 19795 被占用退出 1" 1 \
    env MOCK_LOCAL_BUSY_SPEC="-iTCP:19795" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 \
        --out "${WORK}/pf-tcp-busy.json" "${PF_COMMON_BINS[@]}"

run_case_async pf-06 "preflight 本机 UDP 19796 被占用退出 1" 1 \
    env MOCK_LOCAL_BUSY_SPEC="-iUDP:19796" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 \
        --out "${WORK}/pf-udp-busy.json" "${PF_COMMON_BINS[@]}"

run_case_async pf-07 "preflight 远端 UDP 19796 被占用退出 1" 1 \
    env MOCK_REMOTE_BUSY="udp:19796" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 \
        --out "${WORK}/pf-rudp-busy.json" "${PF_COMMON_BINS[@]}"

run_case_async pf-08 "preflight Linux ss 路径检出 UDP 19796 占用退出 1" 1 \
    env MOCK_SS_BUSY_FLAG="-lnu" MOCK_SS_BUSY_LINE="UNCONN 0 0 *:19796 *:*" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 \
        --git-bin "${MOCK_BIN}/mock-git" --ssh-bin "${MOCK_BIN}/mock-ssh" \
        --ss-bin "${MOCK_BIN}/mock-ss" --date-bin "${MOCK_BIN}/mock-date" \
        --uname-bin "${MOCK_BIN}/mock-uname" --sw-vers-bin "${MOCK_BIN}/mock-sw-vers"

run_case_async pf-09 "preflight SHA 不一致退出 1" 1 \
    env MOCK_LOCAL_SHA="${SHA_A}" MOCK_REMOTE_SHA="${SHA_B}" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 \
        --out "${WORK}/pf-sha-mismatch.json" "${PF_COMMON_BINS[@]}"

run_case_async pf-10 "preflight 时钟 RTT 超出 --max-rtt-ms 退出 1" 1 \
    env MOCK_DATE_SEQ_FILE="${WORK}/date-slow.seq" MOCK_DATE_IDX_FILE="${WORK}/date-slow.idx" \
        MOCK_REMOTE_CLOCK_SEQ_FILE="${WORK}/rclock-slow.seq" MOCK_REMOTE_CLOCK_IDX_FILE="${WORK}/rclock-slow.idx" \
    /bin/bash "${SCRIPT}" preflight \
        --remote-host "mock-peer" --clock-samples 1 --max-rtt-ms 100 \
        --out "${WORK}/pf-slow-rtt.json" "${PF_COMMON_BINS[@]}"
wait
collect_case_results pf

assert_absent "preflight JSON 不泄露原始 SSH 主机目标" "${PREFLIGHT_PASS_JSON}" "secret-ssh-alias-must-not-leak"
assert_contains "preflight SSH 不可达记录 remote_ssh_or_sha_failed" "${WORK}/pf-unreach.json" "remote_ssh_or_sha_failed"
assert_contains "preflight 记录本机 TCP 19795 不可用" "${WORK}/pf-tcp-busy.json" "local_port_unavailable:tcp:19795:BUSY"
assert_contains "preflight 记录本机 UDP 19796 不可用" "${WORK}/pf-udp-busy.json" "local_port_unavailable:udp:19796:BUSY"
assert_contains "preflight 记录远端 UDP 19796 不可用" "${WORK}/pf-rudp-busy.json" "remote_port_unavailable:udp:19796:BUSY"
assert_contains "preflight 记录 sha_mismatch" "${WORK}/pf-sha-mismatch.json" "sha_mismatch"
assert_contains "preflight 记录 clock_rtt_exceeds_limit" "${WORK}/pf-slow-rtt.json" "clock_rtt_exceeds_limit"

pf_check_rc=0
python3 -I - "${PREFLIGHT_PASS_JSON}" "${SHA_A}" >"${WORK}/pf-check.out" 2>"${WORK}/pf-check.err" <<'PY' || pf_check_rc=$?
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
sha = sys.argv[2]
assert d["schemaVersion"] == 1
assert d["verdict"] == "PASS"
assert d["local"]["sha"] == sha
assert d["remote"]["reachable"] is True
assert d["remote"]["sha"] == sha
assert d["remote"]["shaMatch"] is True
assert d["remote"]["label"] == "member-linux"
local_ports = {(p["proto"], p["port"]): p["status"] for p in d["ports"]["local"]}
remote_ports = {(p["proto"], p["port"]): p["status"] for p in d["ports"]["remote"]}
for key in (("tcp", 19795), ("udp", 19795), ("udp", 19796)):
    assert local_ports.get(key) == "FREE", f"local {key}: {local_ports}"
    assert remote_ports.get(key) == "FREE", f"remote {key}: {remote_ports}"
cp = d["clockProbe"]
assert cp["aligned"] is True
assert cp["sampleCount"] == 3
assert cp["minRttMs"] == 8
assert cp["maxRttMs"] == 30
assert cp["bestOffsetMs"] == 120.0
assert cp["bestUncertaintyMs"] == 4.0
PY
if [ "${pf_check_rc}" -eq 0 ]; then
    ok "preflight JSON 准确记录 SHA、端口（TCP 19795 / UDP 19795,19796）与最小 RTT 时钟偏移边界"
else
    bad "preflight JSON 断言失败：$(cat "${WORK}/pf-check.err")"
fi

echo "== 4. collect：跨平台汇总、时钟对齐边界、未预期使能、缺对端与偏差超阈 =="

FIX="${WORK}/fixtures"
mkdir -p "${FIX}/macos-clean" "${FIX}/linux-clean" "${FIX}/windows-clean" "${FIX}/linux-mixed-sha" \
    "${FIX}/linux-high-unc" "${FIX}/linux-enable-inline" "${FIX}/linux-enable-jsonl" \
    "${FIX}/linux-high-skew" "${FIX}/macos-expect-three"

cat > "${FIX}/macos-clean/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "host-macos",
  "role": "host",
  "platform": { "os": "macOS", "osVersion": "15.2", "arch": "arm64" },
  "buildSha": "${SHA_A}",
  "room": {
    "station": "red1",
    "discoveryMethod": "udp_19795",
    "discoveryLatencyMs": 18.5,
    "expectedPeers": ["host-macos", "member-linux"]
  },
  "timestampsMs": {
    "join": 1700000000100,
    "ready": 1700000001200,
    "countdownStart": 1700000002000,
    "phaseAuto": 1700000007000,
    "phaseTransition": 1700000022000,
    "phaseTeleop": 1700000025000,
    "phaseEnd": 1700000160000
  },
  "controlPackets": {
    "totalPackets": 3,
    "enabledPackets": 0,
    "file": "control-packets.jsonl"
  }
}
EOF
cat > "${FIX}/macos-clean/control-packets.jsonl" <<'EOF'
{"tMs": 1700000007000, "enabled": false, "mode": "auto"}
{"tMs": 1700000025000, "enabled": false, "mode": "teleop"}
{"tMs": 1700000160000, "enabled": false, "mode": "disabled"}
EOF

cat > "${FIX}/linux-clean/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-linux",
  "role": "member",
  "platform": { "os": "Linux", "osVersion": "24.04", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "room": {
    "station": "blue1",
    "discoveryMethod": "udp_19795",
    "discoveryLatencyMs": 22.0,
    "expectedPeers": ["host-macos", "member-linux"]
  },
  "timestampsMs": {
    "join": 1700000000500,
    "ready": 1700000001800,
    "countdownStart": 1700000002132,
    "phaseAuto": 1700000007135,
    "phaseTransition": 1700000022130,
    "phaseTeleop": 1700000025130,
    "phaseEnd": 1700000160140
  },
  "controlPackets": {
    "totalPackets": 2,
    "enabledPackets": 0
  }
}
EOF

# 第 3 平台（Windows）夹具与独立时钟探测文件（时钟慢 50ms，RTT=12ms -> ±6ms）
cat > "${FIX}/windows-clean/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-windows",
  "role": "member",
  "platform": { "os": "Windows", "osVersion": "11", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "room": {
    "station": "blue2",
    "discoveryMethod": "udp_19795",
    "discoveryLatencyMs": 25.0
  },
  "timestampsMs": {
    "countdownStart": 1700000001955,
    "phaseAuto": 1700000006945,
    "phaseTransition": 1700000021950,
    "phaseTeleop": 1700000024955,
    "phaseEnd": 1700000159950
  }
}
EOF
cat > "${FIX}/clock-windows.json" <<'EOF'
{
  "referenceHostId": "host-macos",
  "targetHostId": "member-windows",
  "offsetMs": -50.0,
  "rttMs": 12.0,
  "uncertaintyMs": 6.0
}
EOF

sed "s/${SHA_A}/${SHA_B}/" "${FIX}/linux-clean/host-evidence.json" > "${FIX}/linux-mixed-sha/host-evidence.json"

cat > "${FIX}/linux-high-unc/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-linux",
  "role": "member",
  "platform": { "os": "Linux", "osVersion": "24.04", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "timestampsMs": {
    "countdownStart": 1700000002020,
    "phaseAuto": 1700000007020,
    "phaseEnd": 1700000160020
  },
  "clockAlignment": {
    "referenceHostId": "host-macos",
    "offsetMs": 0.0,
    "rttMs": 680.0,
    "uncertaintyMs": 340.0
  }
}
EOF

cat > "${FIX}/linux-enable-inline/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-linux",
  "role": "member",
  "platform": { "os": "Linux", "osVersion": "24.04", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "timestampsMs": {
    "countdownStart": 1700000002130,
    "phaseAuto": 1700000007130,
    "phaseTransition": 1700000022130,
    "phaseTeleop": 1700000025130,
    "phaseEnd": 1700000160130
  },
  "controlPackets": {
    "totalPackets": 100,
    "enabledPackets": 1
  }
}
EOF

cat > "${FIX}/linux-enable-jsonl/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-linux",
  "role": "member",
  "platform": { "os": "Linux", "osVersion": "24.04", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "timestampsMs": {
    "countdownStart": 1700000002130,
    "phaseAuto": 1700000007130
  },
  "controlPackets": {
    "totalPackets": 2,
    "enabledPackets": 0,
    "file": "packets.jsonl"
  }
}
EOF
cat > "${FIX}/linux-enable-jsonl/packets.jsonl" <<'EOF'
{"tMs": 1700000007100, "enabled": false}
{"tMs": 1700000007120, "enabled": true}
EOF

sed 's/"member-linux"/"member-linux", "member-windows"/' "${FIX}/macos-clean/host-evidence.json" > "${FIX}/macos-expect-three/host-evidence.json"
cp "${FIX}/macos-clean/control-packets.jsonl" "${FIX}/macos-expect-three/control-packets.jsonl"

cat > "${FIX}/linux-high-skew/host-evidence.json" <<EOF
{
  "schemaVersion": 1,
  "hostId": "member-linux",
  "role": "member",
  "platform": { "os": "Linux", "osVersion": "24.04", "arch": "x86_64" },
  "buildSha": "${SHA_A}",
  "timestampsMs": {
    "countdownStart": 1700000002130,
    "phaseAuto": 1700000007540,
    "phaseTransition": 1700000022130,
    "phaseTeleop": 1700000025130,
    "phaseEnd": 1700000160130
  }
}
EOF

ln -s "${FIX}/linux-clean/host-evidence.json" "${WORK}/symlink-host.json"

BUNDLE_PASS="${WORK}/bundles/pass-clean"
BUNDLE_TRIPLE="${WORK}/bundles/pass-triple-os"
BUNDLE_MIXED="${WORK}/bundles/mixed-sha-marked"
BUNDLE_MIXED_FAIL="${WORK}/bundles/mixed-sha-required-fail"
BUNDLE_UNALIGNED="${WORK}/bundles/inconclusive-unaligned"
BUNDLE_HIGH_UNC="${WORK}/bundles/inconclusive-high-rtt"
BUNDLE_EN_INLINE="${WORK}/bundles/fail-enable-inline"
BUNDLE_EN_JSONL="${WORK}/bundles/fail-enable-jsonl"
BUNDLE_ONE_HOST="${WORK}/bundles/fail-one-host"
BUNDLE_MISSING_PEER="${WORK}/bundles/fail-missing-expected-peer"
BUNDLE_SKEW_FAIL="${WORK}/bundles/fail-high-skew"

run_case_async col-01 "collect 干净 macOS+Linux 跨平台退出 0" 0 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_PASS}" --round-id "5b-round-01" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-clean" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-02 "collect 三平台（macOS+Linux+Windows）跨平台退出 0" 0 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_TRIPLE}" --round-id "5b-round-3os" \
        --host "${FIX}/macos-expect-three" --host "${FIX}/linux-clean" --host "${FIX}/windows-clean" \
        --clock-probe "member-linux=${PREFLIGHT_PASS_JSON}" --clock-probe "${FIX}/clock-windows.json"

run_case_async col-03 "collect 混用 SHA（未设 --require-same-sha）退出 0 并显式标注 mixed_sha" 0 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_MIXED}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-mixed-sha" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-04 "collect 混用 SHA 搭配 --require-same-sha 退出 1" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_MIXED_FAIL}" --require-same-sha \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-mixed-sha" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-05 "collect 未提供时钟对齐退出 3（INCONCLUSIVE）" 3 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_UNALIGNED}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-clean"

run_case_async col-06 "collect RTT 不确定度导致上界超阈退出 3（INCONCLUSIVE）" 3 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_HIGH_UNC}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-high-unc"

run_case_async col-07 "collect 检出内联未预期使能包退出 1（FAIL）" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_EN_INLINE}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-enable-inline" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-08 "collect JSONL 使能包覆盖未对齐时钟优先判 FAIL（退出 1）" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_EN_JSONL}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-enable-jsonl"

run_case_async col-09 "collect 仅 1 台主机（缺对端）退出 1（FAIL）" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_ONE_HOST}" --host "${FIX}/macos-clean"

run_case_async col-10 "collect 缺少预期对端 member-windows 退出 1（FAIL）" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_MISSING_PEER}" \
        --host "${FIX}/macos-expect-three" --host "${FIX}/linux-clean" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-11 "collect 对齐偏差 420ms > 350ms 退出 1（FAIL）" 1 \
    /bin/bash "${SCRIPT}" collect --out "${BUNDLE_SKEW_FAIL}" \
        --host "${FIX}/macos-clean" --host "${FIX}/linux-high-skew" --clock-probe "${PREFLIGHT_PASS_JSON}"

run_case_async col-12 "collect 拒绝符号链接主机输入退出 1" 1 \
    /bin/bash "${SCRIPT}" collect --out "${WORK}/bundles/should-not-exist" \
        --host "${FIX}/macos-clean" --host "${WORK}/symlink-host.json"
wait
collect_case_results col

col_pass_check_rc=0
python3 -I - "${BUNDLE_PASS}/summary.json" "${BUNDLE_TRIPLE}/summary.json" "${SHA_A}" >"${WORK}/col-pass-check.out" 2>"${WORK}/col-pass-check.err" <<'PY' || col_pass_check_rc=$?
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    s = json.load(f)
with open(sys.argv[2], "r", encoding="utf-8") as f:
    s3 = json.load(f)
sha = sys.argv[3]
assert s["verdict"] == "PASS"
assert s["roundId"] == "5b-round-01"
assert s["crossPlatform"] is True
assert s["platforms"] == ["Linux", "macOS"]
assert s["shaVerification"]["status"] == "same_sha"
assert s["shaVerification"]["sameSha"] is True
assert s["shaVerification"]["mixedSha"] is False
assert s["shaVerification"]["uniqueShas"] == [sha]
assert s["clockAlignment"]["allAligned"] is True
assert s["controlPacketEvidence"]["unintendedEnableCount"] == 0
assert s["controlPacketEvidence"]["totalPackets"] == 5
assert s["skewAnalysis"]["status"] == "pass"
phases = {p["phase"]: p for p in s["skewAnalysis"]["phases"]}
auto = phases["phaseAuto"]
assert auto["pointEstimateSkewMs"] == 15.0, auto
assert auto["lowerBoundSkewMs"] == 11.0, auto
assert auto["upperBoundSkewMs"] == 19.0, auto
end = phases["phaseEnd"]
assert end["pointEstimateSkewMs"] == 20.0, end
assert end["upperBoundSkewMs"] == 24.0, end
assert s["skewAnalysis"]["maxPointEstimateSkewMs"] == 20.0
assert s["skewAnalysis"]["maxUpperBoundSkewMs"] == 24.0

# 三平台校验：linux(+15ms, ±4ms) 与 windows(-5ms, ±6ms) 对间差 20ms，对间不确定度 10ms -> 上界 30ms
assert s3["verdict"] == "PASS"
assert s3["platforms"] == ["Linux", "Windows", "macOS"]
p3_auto = {p["phase"]: p for p in s3["skewAnalysis"]["phases"]}["phaseAuto"]
assert p3_auto["pointEstimateSkewMs"] == 20.0, p3_auto
assert p3_auto["maxPairUncertaintyMs"] == 10.0, p3_auto
assert p3_auto["upperBoundSkewMs"] == 30.0, p3_auto
PY
if [ "${col_pass_check_rc}" -eq 0 ]; then
    ok "collect PASS summary.json 精确验证双/三平台、同 SHA、零使能与含 RTT 不确定度的偏差上下界"
else
    bad "collect PASS summary.json 断言失败：$(cat "${WORK}/col-pass-check.err")"
fi

assert_contains "collect 混用 SHA 在 summary.json 标注 mixed_sha" "${BUNDLE_MIXED}/summary.json" '"status": "mixed_sha"'
assert_contains "collect --require-same-sha 记录 sha_mismatch_required" "${BUNDLE_MIXED_FAIL}/summary.json" "sha_mismatch_required"
assert_contains "collect 未对齐时钟 verdict=INCONCLUSIVE" "${BUNDLE_UNALIGNED}/summary.json" '"verdict": "INCONCLUSIVE"'
assert_contains "collect 未对齐时钟记录 unaligned_clock:member-linux" "${BUNDLE_UNALIGNED}/summary.json" "unaligned_clock:member-linux"
assert_contains "collect 记录 rtt_uncertainty_exceeds_margin" "${BUNDLE_HIGH_UNC}/summary.json" "rtt_uncertainty_exceeds_margin"
assert_contains "collect 内联未预期使能记录 unintended_enable" "${BUNDLE_EN_INLINE}/summary.json" "unintended_enable:member-linux:1"
assert_contains "collect JSONL 使能包记录 unintended_enable" "${BUNDLE_EN_JSONL}/summary.json" "unintended_enable:member-linux:1"
assert_contains "collect 单主机记录 missing_peer:host_count=1<2" "${BUNDLE_ONE_HOST}/summary.json" "missing_peer:host_count=1<2"
assert_contains "collect 记录 missing_peer:expected=member-windows" "${BUNDLE_MISSING_PEER}/summary.json" "missing_peer:expected=member-windows"
assert_contains "collect 记录 skew_exceeds_threshold:phaseAuto" "${BUNDLE_SKEW_FAIL}/summary.json" "skew_exceeds_threshold:phaseAuto"
if [ ! -e "${WORK}/bundles/should-not-exist" ]; then
    ok "collect 输入校验失败时不残留输出目录"
else
    bad "collect 输入校验失败却残留了输出目录"
fi

echo "== 5. verify：完整性校验、防篡改、缺文件、未登记文件、反伪造与 --require-pass =="

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/tampered-summary"
printf ' ' >> "${WORK}/bundles/tampered-summary/summary.json"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/tampered-input"
printf ' ' >> "${WORK}/bundles/tampered-input/inputs/host-01-host-macos/host-evidence.json"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/missing-file"
rm -f "${WORK}/bundles/missing-file/inputs/host-02-member-linux/host-evidence.json"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/untracked-file"
printf 'extra\n' > "${WORK}/bundles/untracked-file/untracked.txt"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/with-symlink"
ln -s summary.json "${WORK}/bundles/with-symlink/evil-link"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/bad-json"
printf '{invalid json\n' > "${WORK}/bundles/bad-json/manifest.json"

cp -R "${BUNDLE_PASS}" "${WORK}/bundles/dup-key-json"
printf '{"schemaVersion":1,"schemaVersion":1}\n' > "${WORK}/bundles/dup-key-json/manifest.json"

cp -R "${BUNDLE_UNALIGNED}" "${WORK}/bundles/forged-pass"
python3 -I - "${WORK}/bundles/forged-pass" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
sp = os.path.join(root, "summary.json")
mp = os.path.join(root, "manifest.json")
with open(sp, "r", encoding="utf-8") as f:
    s = json.load(f)
s["verdict"] = "PASS"
s["inconclusiveReasons"] = []
with open(sp, "w", encoding="utf-8") as f:
    json.dump(s, f, ensure_ascii=False, indent=2)
    f.write("\n")
data = open(sp, "rb").read()
with open(mp, "r", encoding="utf-8") as f:
    m = json.load(f)
total = 0
for entry in m["files"]:
    if entry["path"] == "summary.json":
        entry["bytes"] = len(data)
        entry["sha256"] = hashlib.sha256(data).hexdigest()
    total += entry["bytes"]
m["totalBytes"] = total
with open(mp, "w", encoding="utf-8") as f:
    json.dump(m, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY

run_case_async ver-01 "verify 有效 PASS 证据包退出 0" 0 /bin/bash "${SCRIPT}" verify "${BUNDLE_PASS}"
run_case_async ver-02 "verify --require-pass 对有效 PASS 证据包退出 0" 0 /bin/bash "${SCRIPT}" verify "${BUNDLE_PASS}" --require-pass
run_case_async ver-03 "verify 对未篡改 INCONCLUSIVE 包（无 --require-pass）退出 0" 0 /bin/bash "${SCRIPT}" verify "${BUNDLE_UNALIGNED}"
run_case_async ver-04 "verify --require-pass 拒绝 INCONCLUSIVE 退出 1" 1 /bin/bash "${SCRIPT}" verify "${BUNDLE_UNALIGNED}" --require-pass
run_case_async ver-05 "verify 对未篡改 FAIL 包（无 --require-pass）退出 0" 0 /bin/bash "${SCRIPT}" verify "${BUNDLE_SKEW_FAIL}"
run_case_async ver-06 "verify --require-pass 拒绝 FAIL 退出 1" 1 /bin/bash "${SCRIPT}" verify "${BUNDLE_SKEW_FAIL}" --require-pass
run_case_async ver-07 "verify 拒绝被篡改的 summary.json（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/tampered-summary"
run_case_async ver-08 "verify 拒绝被篡改的输入文件（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/tampered-input"
run_case_async ver-09 "verify 拒绝缺失文件的证据包（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/missing-file"
run_case_async ver-10 "verify 拒绝未登记的多余文件（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/untracked-file"
run_case_async ver-11 "verify 拒绝包内符号链接（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/with-symlink"
run_case_async ver-12 "verify 拒绝损坏的 manifest.json（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/bad-json"
run_case_async ver-13 "verify 拒绝重复键的 manifest.json（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/dup-key-json"
run_case_async ver-14 "verify 拒绝重算哈希但与未对齐状态自相矛盾的伪造 PASS（退出 1）" 1 /bin/bash "${SCRIPT}" verify "${WORK}/bundles/forged-pass" --require-pass
wait
collect_case_results ver

assert_contains "verify 报出 summary.json 校验不匹配" "${WORK}/ver-07.err" "校验不匹配"
assert_contains "verify 报出输入文件校验不匹配" "${WORK}/ver-08.err" "校验不匹配"
assert_contains "verify 报出缺失文件" "${WORK}/ver-09.err" "缺失文件"
assert_contains "verify 报出未登记的多余文件" "${WORK}/ver-10.err" "未登记的多余文件"
assert_contains "verify 报出未允许的符号链接" "${WORK}/ver-11.err" "符号链接"
assert_contains "verify 报出重复的 JSON 键" "${WORK}/ver-13.err" "重复的 JSON 键"
assert_contains "verify 报出 summary.json 自相矛盾" "${WORK}/ver-14.err" "自相矛盾"

echo
echo "== test-room-5b-cross-host.sh 汇总：${PASS_COUNT} 通过，${FAIL_COUNT} 失败 =="
if [ "${FAIL_COUNT}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish
