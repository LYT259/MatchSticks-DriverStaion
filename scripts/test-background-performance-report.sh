#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/exit-guard.sh
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
WORK="$(mktemp -d "${TMPDIR:-/tmp}/matchsticks-background-performance-report.XXXXXX")"
matchsticks_exit_guard_install 'rm -rf -- "$WORK"'

cat >"$WORK/sim-stats.jsonl" <<'EOF'
{"at":0.0,"packets":0}
{"at":1.0,"packets":33}
{"at":2.0,"packets":78}
{"at":3.0,"packets":128}
{"at":4.0,"packets":178}
{"at":5.0,"packets":228}
{"at":6.0,"packets":278}
{"at":7.0,"packets":328}
{"at":8.0,"packets":378}
{"at":9.0,"packets":428}
{"at":10.0,"packets":478}
{"at":11.0,"packets":528}
EOF
cat >"$WORK/app.log" <<'EOF'
UI stall 251ms
[00:00:02.000] 看门狗触发：UI 冻结 >200ms，已冻结使能输出
[00:00:02.250] 看门狗恢复：控制环心跳正常
EOF

set +e
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-stats.jsonl" \
    --log-file "$WORK/app.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 3 \
    --output "$WORK/summary.json" >"$WORK/report.out" 2>&1
STATUS=$?
set -e
if [ "$STATUS" -eq 0 ]; then
    echo "早期降拍和看门狗被末 5 秒正常窗口掩盖" >&2
    exit 1
fi
python3 - "$WORK/summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["rawUdpMinHz"] == 50, summary
assert summary["rawUdpObservationMinHz"] == 33, summary
assert summary["uiStallCount"] == 1, summary
assert summary["uiStallMaxMs"] == 251, summary
assert summary["watchdogTrips"] == 1, summary
assert summary["uiStallCountLast5Seconds"] == 0, summary
assert summary["watchdogTripsLast5Seconds"] == 0, summary
assert summary["classification"] == "performance-failed", summary
PY

cat >"$WORK/sim-trace.jsonl" <<'EOF'
{"at":0.0,"packets":0,"trace":[]}
{"at":1.0,"packets":50,"trace":[{"at":10.0,"seq":100},{"at":10.02,"seq":101},{"at":10.24,"seq":102}]}
{"at":2.0,"packets":100,"trace":[{"at":10.26,"seq":104}]}
{"at":3.0,"packets":150,"trace":[]}
{"at":4.0,"packets":200,"trace":[]}
{"at":5.0,"packets":250,"trace":[]}
{"at":6.0,"packets":300,"trace":[]}
EOF
: >"$WORK/empty.log"
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-trace.jsonl" \
    --log-file "$WORK/empty.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 0 \
    --require-packet-trace \
    --output "$WORK/trace-summary.json" >"$WORK/trace-report.out" 2>&1
python3 - "$WORK/trace-summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["packetIntervalCount"] == 3, summary
assert summary["packetIntervalMinMs"] == 20, summary
assert summary["packetIntervalMaxMs"] == 220, summary
assert summary["packetIntervalsOver40Ms"] == 1, summary
assert summary["packetConsecutiveMissedTicksMax"] == 10, summary
assert summary["packetSequenceGaps"] == 1, summary
PY

# 发送端逐包时序对齐（#400）：区分发送延迟与模拟器接收延迟，并处理 16 位 seq 回绕
cat >"$WORK/sim-align.jsonl" <<'EOF'
{"at":10.000,"packets":0,"trace":[]}
{"at":11.000,"packets":50,"trace":[{"at":10.021,"seq":65535},{"at":10.041,"seq":0},{"at":10.095,"seq":1}]}
{"at":12.000,"packets":100,"trace":[{"at":10.176,"seq":2}]}
{"at":13.000,"packets":150,"trace":[]}
{"at":14.000,"packets":200,"trace":[]}
{"at":15.000,"packets":250,"trace":[]}
{"at":16.000,"packets":300,"trace":[]}
EOF
cat >"$WORK/tx-align.jsonl" <<'EOF'
{"seq":65534,"tickStart":9.999,"beforeSend":10.000,"afterSend":10.0001,"tickEnd":10.0002,"snapshotWaitMs":0.01,"bindMs":0.0,"heartbeatAgeMs":5.0}
{"seq":65535,"tickStart":10.019,"beforeSend":10.020,"afterSend":10.0202,"tickEnd":10.0204,"snapshotWaitMs":0.02,"bindMs":0.01,"heartbeatAgeMs":6.0}
{"seq":0,"tickStart":10.039,"beforeSend":10.040,"afterSend":10.0402,"tickEnd":10.0405,"snapshotWaitMs":0.03,"bindMs":0.0,"heartbeatAgeMs":7.0}
{"seq":1,"tickStart":10.059,"beforeSend":10.060,"afterSend":10.0605,"tickEnd":10.0610,"snapshotWaitMs":0.04,"bindMs":0.0,"heartbeatAgeMs":8.0}
{"seq":2,"tickStart":10.174,"beforeSend":10.175,"afterSend":10.1753,"tickEnd":10.1759,"snapshotWaitMs":0.08,"bindMs":0.12,"heartbeatAgeMs":14.5}
EOF
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-align.jsonl" \
    --log-file "$WORK/empty.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 0 \
    --require-packet-trace \
    --tx-trace-file "$WORK/tx-align.jsonl" \
    --tx-trace-start-line 0 \
    --output "$WORK/align-summary.json" >"$WORK/align-report.out" 2>&1
python3 - "$WORK/align-summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["txTraceCount"] == 5, summary
assert summary["alignedPacketCount"] == 4, summary
# seq 1 -> seq 2 发送端间隔 115ms（发送延迟）
assert summary["senderIntervalMaxMs"] == 115.0, summary
assert summary["senderIntervalsOver40Ms"] == 1, summary
# seq 1 发送返回 10.0605 到模拟器收到 10.095 = 34.5ms（模拟器接收延迟）
assert summary["sendToSimRecvMaxMs"] == 34.5, summary
assert summary["sendToSimRecvOver20Ms"] == 1, summary
assert summary["sendtoDurationMaxMs"] == 0.5, summary
assert summary["snapshotLockMaxMs"] == 0.08, summary
assert summary["udpBindMaxMs"] == 0.12, summary
assert summary["heartbeatAgeMaxMs"] == 14.5, summary
PY

python3 - "$WORK/sim-trace.jsonl" "$WORK/sim-no-trace.jsonl" <<'PY'
import json
import sys
from pathlib import Path
records = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
for record in records:
    record.pop("trace", None)
Path(sys.argv[2]).write_text("".join(json.dumps(record) + "\n" for record in records))
PY
set +e
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-no-trace.jsonl" \
    --log-file "$WORK/empty.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 0 \
    --require-packet-trace \
    --output "$WORK/no-trace-summary.json" >"$WORK/no-trace-report.out" 2>&1
NO_TRACE_STATUS=$?
set -e
[ "$NO_TRACE_STATUS" -ne 0 ] || { echo "缺少逐包证据仍返回通过" >&2; exit 1; }
python3 - "$WORK/no-trace-summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["classification"] == "diagnostic-incomplete", summary
PY

python3 - "$WORK/resources.jsonl" <<'PY'
import json
import sys
from pathlib import Path
rows = [
    {"at": i, "loadAverage1": 31.0, "processCpuPercentSum": 1650.0}
    for i in range(13)
]
Path(sys.argv[1]).write_text("".join(json.dumps(row) + "\n" for row in rows))
PY
set +e
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-stats.jsonl" \
    --log-file "$WORK/app.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 3 \
    --resource-file "$WORK/resources.jsonl" \
    --resource-window-start-epoch 0 \
    --resource-window-end-epoch 12 \
    --logical-cpu-count 15 \
    --controlled-load-workers 30 \
    --output "$WORK/resource-summary.json" >"$WORK/resource-report.out" 2>&1
RESOURCE_STATUS=$?
set -e
[ "$RESOURCE_STATUS" -eq 75 ] || { echo "资源不足分类必须退出 75，实际 $RESOURCE_STATUS" >&2; exit 1; }
python3 - "$WORK/resource-summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["classification"] == "resource-insufficient", summary
assert summary["resourceContentionEvidence"] is True, summary
assert summary["controlledLoadWorkers"] == 30, summary
assert summary["logicalCPUCount"] == 15, summary
assert summary["loadAverage1Max"] == 31, summary
assert summary["processCpuPercentSumMax"] == 1650, summary
assert summary["watchdogTrips"] == 1, summary
PY

# 资源采样完整性硬门（#597）：窗口边界与 resources.jsonl 同为 date +%s epoch 秒，同域比较首末覆盖与间隙。
# 基线 UDP 与逐包 trace 全部达标，确保负向用例只可能因资源采样完整性判 diagnostic-incomplete。
RBASE="$WORK/resource-gate"
mkdir -p "$RBASE"
RS=1700000000
RE=$((RS + 185))
python3 - "$RBASE" "$RS" "$RE" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
rs, re_ = int(sys.argv[2]), int(sys.argv[3])
rows = []
seq = 500
for i in range(186):
    at = 100.0 + i
    trace = []
    for j in range(1, 51):
        trace.append({"at": round(at - 1.0 + j * 0.02, 6), "seq": seq})
        seq = (seq + 1) & 0xFFFF
    rows.append({"at": at, "packets": (i + 1) * 50, "trace": trace})
(root / "stats.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
(root / "app.log").write_text("")

def dump(name, times, load=3.0, cpu=120.0):
    body = "".join(
        json.dumps({"at": t, "loadAverage1": load, "processCpuPercentSum": cpu}) + "\n"
        for t in times
    )
    (root / name).write_text(body)

full_times = list(range(rs, re_ + 1))
dump("complete.jsonl", full_times)
dump("few.jsonl", full_times[:8])
dump("late-first.jsonl", list(range(rs + 5, re_ + 1)))
dump("early-last.jsonl", list(range(rs, rs + 41)))
gap_times = [t for t in full_times if not (rs + 40 <= t < rs + 45)]
dump("big-gap.jsonl", gap_times)
dump("backwards.jsonl", full_times[:20] + [full_times[18]] + full_times[20:])
(root / "empty.jsonl").write_text("")
(root / "bad-json.jsonl").write_text('{"at":1700000000,"loadAverage1":3,"processCpuPercentSum":100}\nnot-json\n')
PY

run_resource_case() { # $1=名称 $2=资源文件路径 $3=期望 rc（0 或 1） $4=期望 classification
    local name="$1"
    local res="$2"
    local want_rc="$3"
    local want_class="$4"
    local out="$RBASE/${name}.summary.json"
    local rc
    set +e
    python3 scripts/background-performance-report.py \
        --stats-file "$RBASE/stats.jsonl" \
        --log-file "$RBASE/app.log" \
        --stats-start-line 0 \
        --log-start-line 0 \
        --final-log-start-line 0 \
        --require-packet-trace \
        --resource-file "$res" \
        --resource-window-start-epoch "$RS" \
        --resource-window-end-epoch "$RE" \
        --logical-cpu-count 10 \
        --controlled-load-workers 0 \
        --output "$out" >"$RBASE/$name.out" 2>&1
    rc=$?
    set -e
    [ "$rc" -eq "$want_rc" ] || { echo "资源完整性用例 $name 退出码期望 ${want_rc}，实际 $rc" >&2; cat "$RBASE/$name.out" >&2; exit 1; }
    python3 - "$out" "$want_class" "$name" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
want = sys.argv[2]
name = sys.argv[3]
assert summary["classification"] == want, (name, summary["classification"], summary.get("diagnosticErrors"))
assert "resourceSamples" in summary and "resourceContentionEvidence" in summary, summary.keys()
if want == "passed":
    assert summary["diagnosticErrors"] == [] and summary["errors"] == [], summary
    assert len(summary["resourceSamples"]) == 186, len(summary["resourceSamples"])
else:
    assert summary["diagnosticErrors"], (name, "diagnostic-incomplete 必须有诊断错误说明")
PY
}

run_resource_case complete "$RBASE/complete.jsonl" 0 passed
run_resource_case missing "$RBASE/does-not-exist.jsonl" 1 diagnostic-incomplete
run_resource_case empty "$RBASE/empty.jsonl" 1 diagnostic-incomplete
run_resource_case few "$RBASE/few.jsonl" 1 diagnostic-incomplete
run_resource_case late-first "$RBASE/late-first.jsonl" 1 diagnostic-incomplete
run_resource_case early-last "$RBASE/early-last.jsonl" 1 diagnostic-incomplete
run_resource_case big-gap "$RBASE/big-gap.jsonl" 1 diagnostic-incomplete
run_resource_case backwards "$RBASE/backwards.jsonl" 1 diagnostic-incomplete
run_resource_case bad-json "$RBASE/bad-json.jsonl" 1 diagnostic-incomplete

# #640：非有限（NaN/Infinity/-Infinity）与负数资源样本必须被拒收——diagnostic-incomplete、rc=1，
# 且落盘的 summary.json 保持严格 RFC 8259（不允许裸 NaN/Infinity token）。
python3 - "$RBASE" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
rs = 1700000000
re_ = rs + 185
full = list(range(rs, re_ + 1))
valid = [{"at": t, "loadAverage1": 3.0, "processCpuPercentSum": 120.0} for t in full]
body = "".join(json.dumps(row) + "\n" for row in valid)


def replace_row(needle_row, replacement_text):
    needle = json.dumps(needle_row) + "\n"
    assert body.count(needle) == 1, body.count(needle)
    return body.replace(needle, replacement_text + "\n", 1)


sample = valid[10]
(root / "nan-at.jsonl").write_text(
    replace_row(sample, '{"at": NaN, "loadAverage1": 3.0, "processCpuPercentSum": 120.0}'))
(root / "inf-load.jsonl").write_text(
    replace_row(sample, '{"at": %d, "loadAverage1": Infinity, "processCpuPercentSum": 120.0}' % sample["at"]))
(root / "neginf-cpu.jsonl").write_text(
    replace_row(sample, '{"at": %d, "loadAverage1": 3.0, "processCpuPercentSum": -Infinity}' % sample["at"]))
neg = [{"at": t, "loadAverage1": -5.0, "processCpuPercentSum": -10.0} for t in full]
(root / "neg-metrics.jsonl").write_text("".join(json.dumps(row) + "\n" for row in neg))
neg_at = [dict(row) for row in valid]
neg_at[10] = {"at": -1.0, "loadAverage1": 3.0, "processCpuPercentSum": 120.0}
(root / "neg-at.jsonl").write_text("".join(json.dumps(row) + "\n" for row in neg_at))
PY

run_nonfinite_case() { # $1=名称 $2=资源文件路径；期望 rc=1、diagnostic-incomplete、输出严格 RFC 8259
    local name="$1"
    local res="$2"
    local out="$RBASE/${name}.summary.json"
    local rc
    set +e
    python3 scripts/background-performance-report.py \
        --stats-file "$RBASE/stats.jsonl" \
        --log-file "$RBASE/app.log" \
        --stats-start-line 0 \
        --log-start-line 0 \
        --final-log-start-line 0 \
        --require-packet-trace \
        --resource-file "$res" \
        --resource-window-start-epoch "$RS" \
        --resource-window-end-epoch "$RE" \
        --logical-cpu-count 10 \
        --controlled-load-workers 0 \
        --output "$out" >"$RBASE/${name}.out" 2>&1
    rc=$?
    set -e
    [ "$rc" -eq 1 ] || { echo "#640 用例 $name 退出码期望 1，实际 $rc" >&2; cat "$RBASE/${name}.out" >&2; exit 1; }
    python3 - "$out" "$name" <<'PY'
import json
import math
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
name = sys.argv[2]


def reject(value):
    raise ValueError("non-finite token %r" % value)


summary = json.loads(text, parse_constant=reject)
assert summary["classification"] == "diagnostic-incomplete", (name, summary["classification"])
assert summary["diagnosticErrors"], (name, summary)


def walk(value):
    if isinstance(value, float):
        assert math.isfinite(value), (name, value)
    elif isinstance(value, list):
        for item in value:
            walk(item)
    elif isinstance(value, dict):
        for item in value.values():
            walk(item)


walk(summary)
PY
}

run_nonfinite_case nan-at "$RBASE/nan-at.jsonl"
run_nonfinite_case inf-load "$RBASE/inf-load.jsonl"
run_nonfinite_case neginf-cpu "$RBASE/neginf-cpu.jsonl"
run_nonfinite_case neg-metrics "$RBASE/neg-metrics.jsonl"
run_nonfinite_case neg-at "$RBASE/neg-at.jsonl"
python3 - "$RBASE/neg-metrics.summary.json" <<'PY'
import json
import sys
from pathlib import Path
summary = json.loads(Path(sys.argv[1]).read_text())
assert summary["loadAverage1Max"] == -5, summary
assert summary["processCpuPercentSumMax"] == -10, summary
PY
echo "  ✓ #640 非有限/负数资源样本全部 diagnostic-incomplete（rc=1），summary.json 无裸 NaN/Infinity"

python3 - <<'PY'
from pathlib import Path
script = Path("scripts/test-background-performance.sh").read_text()
assert "--packet-trace" in script
assert "--require-packet-trace" in script
assert 'MATCHSTICKS_DRIVER_STAION_PACKET_TRACE_FILE="$WORK/tx-trace.jsonl"' in script
assert '--tx-trace-file "$WORK/tx-trace.jsonl"' in script
assert '--tx-trace-start-line "$TX_TRACE_OFFSET"' in script
assert "--resource-file \"$WORK/resources.jsonl\"" in script
assert "--controlled-load-workers \"$LOAD_WORKERS\"" in script
assert "--logical-cpu-count \"$LOGICAL_CPU_COUNT\"" in script
assert 'OBSERVE_SECONDS="${MATCHSTICKS_DRIVER_STAION_PERF_OBSERVE_SECONDS:-180}"' in script
assert 'if [ "$OBSERVE_SECONDS" -lt 30 ]; then' in script
hidden = script.index("# Hide only this test instance")
warmup = script.index('sleep "$OBSERVE_SECONDS"', hidden)
assert script.index('PACKET_OFFSET="$(wc -l', hidden) < warmup
assert script.index('STALL_OFFSET="$(wc -l', hidden) < warmup
assert 'FINAL_STALL_OFFSET="$(wc -l' in script[warmup:]
assert '--stats-start-line "$PACKET_OFFSET"' in script
assert '--log-start-line "$STALL_OFFSET"' in script
assert '--final-log-start-line "$FINAL_STALL_OFFSET"' in script
report_at = script.index("python3 scripts/background-performance-report.py")
final_enabled_assert = script.index('printf \'%s\' "$STATUS" | grep -q \'"enabled":"false"\'', report_at)
assert report_at < final_enabled_assert
assert "REPORT_STATUS=$?" in script
assert 'exit "$REPORT_STATUS"' in script
assert "source scripts/resource-monitor.sh" in script
assert "resource_monitor() {" not in script
assert "stop_resource_monitor() {" not in script
assert "sample_resources() {" not in script
assert "stop_resource_monitor || true" in script
assert '--resource-window-start-epoch "$RESOURCE_WINDOW_START_EPOCH"' in script
assert '--resource-window-end-epoch "$RESOURCE_WINDOW_END_EPOCH"' in script
assert script.index('RESOURCE_WINDOW_START_EPOCH="$(date +%s)"') < warmup
assert script.index('RESOURCE_WINDOW_END_EPOCH="$(date +%s)"') > script.index("sleep 5", warmup)
lib = Path("scripts/resource-monitor.sh").read_text()
assert "resources.monitor.stop" in lib
assert "kill -KILL" in lib
assert 'while [ "$i" -lt "$ticks" ]' in lib
assert "parent-dead" in lib and "max-lifetime" in lib
assert "EXIT" not in "\n".join(line for line in lib.splitlines() if "trap " in line)
rep = Path("scripts/background-performance-report.py").read_text()
assert "def resource_integrity_errors(" in rep
assert "resource sample max interval" in rep
assert "diagnostic_errors.extend(resource_errors)" in rep
sim = Path("Sources/MatchSticksDriverStaionSim/main.swift").read_text()
assert "PacketTraceRecorder(enabled: args.packetTrace && args.statsFile != nil)" in sim
PY

sed -n '/^stop_controlled_load()/,/^}/p' scripts/test-background-performance.sh >"$WORK/stop-controlled-load.sh"
(
    set -u
    LOAD_PIDS=()
    source "$WORK/stop-controlled-load.sh"
    stop_controlled_load
)

echo "✅ 后台性能报告：末窗正常不能掩盖整段降拍、UI 停顿和看门狗"
matchsticks_exit_guard_finish
