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

cat >"$WORK/resources.jsonl" <<'EOF'
{"at":1,"loadAverage1":30.0,"processCpuPercentSum":1600.0}
{"at":2,"loadAverage1":31.0,"processCpuPercentSum":1650.0}
EOF
set +e
python3 scripts/background-performance-report.py \
    --stats-file "$WORK/sim-stats.jsonl" \
    --log-file "$WORK/app.log" \
    --stats-start-line 0 \
    --log-start-line 0 \
    --final-log-start-line 3 \
    --resource-file "$WORK/resources.jsonl" \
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
hidden = script.index("# Hide only this test instance")
warmup = script.index("sleep 180", hidden)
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
