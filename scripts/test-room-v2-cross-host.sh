#!/bin/bash
# scripts/test-room-v2-cross-host.sh — scripts/room-v2-cross-host.sh 的离线回归测试（可由 validate-all.sh 自动发现）
# 纯离线、零 SSH、零外网、仅使用 127.0.0.1:0 临时端口、零机器人使能；兼容 macOS bash 3.2 与 Linux。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

TMP_BASE="${TMPDIR:-/tmp}"
TMP_BASE="${TMP_BASE%/}"
WORK="$(mktemp -d "${TMP_BASE}/matchsticks-room-v2-test.XXXXXX")"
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

run_case() {
    local tag="$1" label="$2" expected="$3"
    shift 3
    local got=0
    "$@" >"${WORK}/${tag}.out" 2>"${WORK}/${tag}.err" || got=$?
    assert_eq "${label}" "${expected}" "${got}"
}

if ! command -v python3 >/dev/null 2>&1; then
    echo "test-room-v2-cross-host.sh: 找不到 python3" >&2
    exit 1
fi

SCRIPT="scripts/room-v2-cross-host.sh"
TEST_SCRIPT="scripts/test-room-v2-cross-host.sh"
RUNNER_SRC="scripts/room-v2-cross-host/v2_lab_runner.swift"
VERIFIER_PY="scripts/room-v2-cross-host/verify_p7_pair.py"

echo "== 1. Bash 3.2 语法、退出守卫、零控制面与隐私静态检查 =="
if /bin/bash -n "${SCRIPT}" && /bin/bash -n "${TEST_SCRIPT}"; then
    ok "脚本通过 bash 3.2 语法检查（/bin/bash -n）"
else
    bad "bash 3.2 语法检查失败"
fi

if python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "${VERIFIER_PY}"; then
    ok "verify_p7_pair.py 通过 Python AST 语法检查"
else
    bad "verify_p7_pair.py 语法检查失败"
fi

static_rc=0
python3 -I - "${SCRIPT}" "${TEST_SCRIPT}" "${RUNNER_SRC}" "${VERIFIER_PY}" >"${WORK}/static.out" 2>"${WORK}/static.err" <<'PY' || static_rc=$?
import os
import re
import sys

script_path, test_path, swift_path, py_path = sys.argv[1:5]
failures = []

TRAP_EXIT = re.compile(r"(?<![\w-])trap\b.*\bEXIT\b")
FULLWIDTH = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7f])")

for path in (script_path, test_path):
    text = open(path, "r", encoding="utf-8").read()
    for req in ("exit-guard.sh", "matchsticks_exit_guard_install", "matchsticks_exit_guard_finish"):
        if req not in text:
            failures.append("%s 缺少 %s" % (path, req))

home_dir = os.path.expanduser("~")
home_parent = os.path.dirname(home_dir)
for path in (script_path, test_path, swift_path, py_path):
    text = open(path, "r", encoding="utf-8").read()
    for prefix in (home_dir, (home_parent + "/") if home_parent and home_parent != "/" else ""):
        if prefix and prefix in text:
            failures.append("%s 包含本地用户目录前缀：%s" % (path, prefix))
    for label, pat in (
        ("个人邮箱", r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}"),
        ("私有局域网或叠加网 IPv4", r"\b(?:192\.168|10\.\d+|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))\.\d{1,3}\.\d{1,3}\b"),
    ):
        if re.search(pat, text):
            failures.append("%s 命中 %s" % (path, label))

for lineno, raw in enumerate(open(script_path, "r", encoding="utf-8").read().splitlines(), 1):
    if raw.lstrip().startswith("#"):
        continue
    if TRAP_EXIT.search(raw):
        failures.append("%s:%d 直接写了 trap ... EXIT" % (script_path, lineno))
    if FULLWIDTH.search(raw):
        failures.append("%s:%d 存在 $变量 后紧跟非 ASCII 字符" % (script_path, lineno))

# Swift 运行器严格隔离：仅允许 Foundation / DSCore / DSCoreFFI，禁止引用任何单机控制面或远程复位符号
swift_lines = open(swift_path, "r", encoding="utf-8").read().splitlines()
allowed_imports = {"import Foundation", "import DSCore", "import DSCoreFFI"}
forbidden_swift = (
    "DSClient", "ControlWord", "MRCControlWord", "RadioProbe", "PracticeSequencer",
    "MatchRoomBridge", "CoreBridge", "UpdateSafetyGate",
    "import AppKit", "import SwiftUI", "import Network", "import CoreBluetooth",
)
import_count = 0
for lineno, raw in enumerate(swift_lines, 1):
    code = raw.split("//", 1)[0].strip()
    if code.startswith("import "):
        import_count += 1
        if code not in allowed_imports:
            failures.append("%s:%d 禁止的 import：%s" % (swift_path, lineno, code))
    for sym in forbidden_swift:
        if sym in code:
            failures.append("%s:%d 禁止的控制面符号：%s" % (swift_path, lineno, sym))
if import_count != 3:
    failures.append("%s import 数量应为 3，实际 %d" % (swift_path, import_count))

if failures:
    for item in failures:
        print(item, file=sys.stderr)
    sys.exit(1)
PY
if [ "${static_rc}" -eq 0 ]; then
    ok "退出守卫、零控制面边界与隐私静态检查通过"
else
    bad "静态检查失败：$(cat "${WORK}/static.err")"
fi

echo "== 2. CLI 参数 fail-closed 与门控拒绝负向检查 =="
mkdir -p "${WORK}/non-empty"
printf 'existing\n' > "${WORK}/non-empty/a.txt"
ln -s "${WORK}/non-empty" "${WORK}/symlink-out"

run_case arg-01 "无参数退出 2" 2 /bin/bash "${SCRIPT}"
run_case arg-02 "未知子命令退出 2" 2 /bin/bash "${SCRIPT}" bogus
run_case arg-03 "--help 退出 0" 0 /bin/bash "${SCRIPT}" --help
run_case arg-04 "host 缺 --experimental-opt-in fail-closed 退出 2" 2 /bin/bash "${SCRIPT}" host --bind loopback --port 0
run_case arg-05 "member 缺 --experimental-opt-in fail-closed 退出 2" 2 /bin/bash "${SCRIPT}" member --host 127.0.0.1 --port 19895
run_case arg-06 "loopback 缺 --experimental-opt-in fail-closed 退出 2" 2 /bin/bash "${SCRIPT}" loopback --out "${WORK}/blocked-loopback"
run_case arg-07 "host 非法 --port 70000 退出 2" 2 /bin/bash "${SCRIPT}" host --experimental-opt-in --port 70000
run_case arg-08 "host 非法 --room-code 123 退出 2" 2 /bin/bash "${SCRIPT}" host --experimental-opt-in --room-code 123
run_case arg-09 "host 非法 --bind 退出 2" 2 /bin/bash "${SCRIPT}" host --experimental-opt-in --bind "not-an-ip"
run_case arg-10 "host 未知参数退出 2" 2 /bin/bash "${SCRIPT}" host --experimental-opt-in --bogus
run_case arg-11 "member 缺 --host 退出 2" 2 /bin/bash "${SCRIPT}" member --experimental-opt-in --port 19895
run_case arg-12 "member 非法 --port 0 退出 2" 2 /bin/bash "${SCRIPT}" member --experimental-opt-in --host 127.0.0.1 --port 0
run_case arg-13 "loopback 拒绝非空 --out 退出 2" 2 /bin/bash "${SCRIPT}" loopback --experimental-opt-in --out "${WORK}/non-empty"
run_case arg-14 "loopback 拒绝符号链接 --out 退出 2" 2 /bin/bash "${SCRIPT}" loopback --experimental-opt-in --out "${WORK}/symlink-out"
run_case arg-15 "verify-p7 缺 --host-p7 退出 2" 2 /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/vp7-bad" --member-p7 "${WORK}/non-empty"
run_case arg-16 "verify-p7 拒绝符号链接 --out 退出 2" 2 /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/symlink-out" --host-p7 "${WORK}/non-empty" --member-p7 "${WORK}/non-empty"

assert_contains "host 缺少门控提示 --experimental-opt-in" "${WORK}/arg-04.err" "--experimental-opt-in"
assert_contains "member 缺少门控提示 --experimental-opt-in" "${WORK}/arg-05.err" "--experimental-opt-in"
if [ ! -e "${WORK}/blocked-loopback" ]; then
    ok "loopback 缺门控被拒后不创建输出目录"
else
    bad "loopback 缺门控却创建了输出目录"
fi

echo "== 3. 构建运行器、验证 .disabled 默认门控与环境卫生（#693）=="
RUNNER_BIN="${WORK}/room-v2-lab-runner"
build_rc=0
if [ "$(uname -s)" = "Darwin" ]; then
    MATCHSTICKS_DS_LINUX_SWIFT_BIN="/opt/example-swift/bin/swift" /bin/bash "${SCRIPT}" build --out "${RUNNER_BIN}" >"${WORK}/build.out" 2>"${WORK}/build.err" || build_rc=$?
else
    /bin/bash "${SCRIPT}" build --out "${RUNNER_BIN}" >"${WORK}/build.out" 2>"${WORK}/build.err" || build_rc=$?
fi
assert_eq "build 编译独立实验运行器（macOS 忽略环境中的 MATCHSTICKS_DS_LINUX_SWIFT_BIN）" 0 "${build_rc}"

run_case gate-01 "gate-check 验证 RoomV2RuntimeSession 默认 .disabled 门控 fail-closed" 0 \
    /bin/bash "${SCRIPT}" gate-check --runner "${RUNNER_BIN}"
assert_contains "gate-check 确认 hostBlocked=true 与 robotEnabled=false" "${WORK}/gate-01.out" '"hostBlocked":true'
assert_contains "gate-check 确认 memberBlocked=true" "${WORK}/gate-01.out" '"memberBlocked":true'
assert_contains "gate-check 确认 robotEnabled=false" "${WORK}/gate-01.out" '"robotEnabled":false'

run_case gate-02 "直接调用运行器 host 不带 --experimental-opt-in 返回 gateDisabled（退出 2）" 2 \
    "${RUNNER_BIN}" host --bind loopback --port 0
assert_contains "运行器 host 无门控输出 gateDisabled" "${WORK}/gate-02.err" "gateDisabled"

run_case gate-03 "直接调用运行器 member 不带 --experimental-opt-in 返回 gateDisabled（退出 2）" 2 \
    "${RUNNER_BIN}" member --room-code 000248 --host 127.0.0.1 --port 19895
assert_contains "运行器 member 无门控输出 gateDisabled" "${WORK}/gate-03.err" "gateDisabled"

echo "== 4. 完整回环 MSRM v2 双路 TCP + 安全不变量 + P7 联合校验（127.0.0.1:0）=="
LOOP_OUT="${WORK}/loopback-run"
run_case loop-01 "loopback 双端真实 TCP 回环试验 + P7 validate/import/verify/analyze 通过" 0 \
    /bin/bash "${SCRIPT}" loopback --experimental-opt-in --runner "${RUNNER_BIN}" --out "${LOOP_OUT}" --run-id "offline-loopback-01"

loop_check_rc=0
python3 -I - "${LOOP_OUT}" >"${WORK}/loop-check.out" 2>"${WORK}/loop-check.err" <<'PY' || loop_check_rc=$?
import json
import os
import sys

root = sys.argv[1]
host_s = json.load(open(os.path.join(root, "host-summary.json"), encoding="utf-8"))
member_s = json.load(open(os.path.join(root, "member-summary.json"), encoding="utf-8"))
p7_s = json.load(open(os.path.join(root, "p7-verified", "two-host-p7-summary.json"), encoding="utf-8"))

assert host_s["ok"] is True and host_s["role"] == "host"
assert host_s["classifiedPaths"] == ["ethernet", "wifi"], host_s["classifiedPaths"]
hc = host_s["checks"]
for k in (
    "preStationReadyRejected",
    "dualPathsEstablished",
    "singlePathDropSustained",
    "memberReturnDisableIsolated",
    "hostAbortNoEstop",
    "hostSpaceEstopLocalFirstOrdered",
    "memberLatchedFromHostEstop",
    "hostLatchedFromMemberEstop",
    "hostZeroRemoteResetVerified",
    "transportResourcesIdle",
):
    assert hc[k] is True, f"host check {k} failed: {hc}"
assert hc["hostSpaceEstopRelayTargets"] == [2], hc
assert hc["robotEnabled"] is False, hc

assert member_s["ok"] is True and member_s["role"] == "member"
mc = member_s["checks"]
for k in (
    "preStationReadyRejected",
    "dualPathsEstablished",
    "singlePathDropSustained",
    "returnLocalDisableIsolated",
    "latchedFromHostEstop",
    "memberZeroRemoteResetVerified",
    "memberSpaceEstopLocalFirstOrdered",
    "hostAckedMemberEstop",
    "transportResourcesIdle",
):
    assert mc[k] is True, f"member check {k} failed: {mc}"
assert mc["robotEnabled"] is False, mc

for role_dir in ("p7-host", "p7-member"):
    for fname in ("device.json", "events.jsonl", "integrity.json"):
        p = os.path.join(root, role_dir, fname)
        assert os.path.isfile(p) and os.path.getsize(p) > 0, f"missing {p}"

assert p7_s["ok"] is True
assert p7_s["twoHostSubsetOnly"] is True
assert p7_s["sixHostUnverified"] is True
assert p7_s["realRobotUnverified"] is True
rp = p7_s["roomP7"]
assert rp["validateExitCode"] == 0
assert rp["importExitCode"] == 0
assert rp["verifyExitCode"] == 0
assert rp["analyzeExitCode"] == 3
assert rp["analyzeVerdict"] == "INCONCLUSIVE"
assert rp["counts"]["FAIL"] == 0
assert rp["safetyFailureCount"] == 0
for gk in ("integrity.manifest", "integrity.sequence", "integrity.identity", "integrity.privacy", "evidence.boundaries", "evidence.unplanned"):
    assert rp["globalChecks"][gk] == "PASS", f"{gk}: {rp['globalChecks']}"
for sk in ("estop.originOrder", "estop.relayOrder", "estop.noRemoteReset"):
    assert rp["scenarioChecks"][sk] == "PASS", f"{sk}: {rp['scenarioChecks']}"
rm = rp["remoteLatchMetrics"]
assert rm["1/1"]["D2"] == "localDirect", rm
assert rm["2/1"]["D1"] == "localDirect", rm
PY
if [ "${loop_check_rc}" -eq 0 ]; then
    ok "回环汇总与 P7 双机报告断言全部成立（0 FAIL、0 safetyFailures、双向 localDirect 急停与零远程复位）"
else
    bad "回环断言失败：$(cat "${WORK}/loop-check.err")"
fi

echo "== 5. verify-p7 篡改、隐私泄露、SHA 冲突与符号链接 fail-closed 负向检查 =="
cp -R "${LOOP_OUT}/p7-member" "${WORK}/tampered-events"
printf '{"seq":99999,"t":999999999999,"type":"note","text":"tampered"}\n' >> "${WORK}/tampered-events/events.jsonl"
run_case neg-01 "verify-p7 拒绝 events.jsonl 篡改（退出 1）" 1 \
    /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/neg-out-1" \
        --host-p7 "${LOOP_OUT}/p7-host" --member-p7 "${WORK}/tampered-events"

cp -R "${LOOP_OUT}/p7-member" "${WORK}/privacy-leak"
python3 -I - "${WORK}/privacy-leak/device.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["app"]["version"] = "0.2.1-leak-198.51.100.7"
with open(p, "w", encoding="utf-8", newline="\n") as f:
    json.dump(d, f, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    f.write("\n")
PY
run_case neg-02 "verify-p7 拒绝 device.json 隐私泄露（退出 1）" 1 \
    /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/neg-out-2" \
        --host-p7 "${LOOP_OUT}/p7-host" --member-p7 "${WORK}/privacy-leak"

cp -R "${LOOP_OUT}/p7-member" "${WORK}/sha-mismatch"
python3 -I - "${WORK}/sha-mismatch/device.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["app"]["commitSHA"] = "ffffffffffffffffffffffffffffffffffffffff"
with open(p, "w", encoding="utf-8", newline="\n") as f:
    json.dump(d, f, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    f.write("\n")
PY
run_case neg-03 "verify-p7 拒绝双机 commitSHA 不一致（退出 1）" 1 \
    /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/neg-out-3" \
        --host-p7 "${LOOP_OUT}/p7-host" --member-p7 "${WORK}/sha-mismatch"

ln -s "${LOOP_OUT}/p7-member" "${WORK}/symlink-member-p7"
run_case neg-04 "verify-p7 拒绝符号链接导出目录（退出 1）" 1 \
    /bin/bash "${SCRIPT}" verify-p7 --out "${WORK}/neg-out-4" \
        --host-p7 "${LOOP_OUT}/p7-host" --member-p7 "${WORK}/symlink-member-p7"

echo
echo "== test-room-v2-cross-host.sh 汇总：${PASS_COUNT} 通过，${FAIL_COUNT} 失败 =="
if [ "${FAIL_COUNT}" -ne 0 ]; then
    exit 1
fi
matchsticks_exit_guard_finish
