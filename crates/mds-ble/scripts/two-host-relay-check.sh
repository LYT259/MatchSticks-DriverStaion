#!/bin/bash
# crates/mds-ble/scripts/two-host-relay-check.sh
# 只读/离线仿真优先的 Mac <-> Linux 双机蓝牙原型测量辅助脚本（ADR-0030 / ADR-0031）。
#
# 边界声明：
# - 仅用于实验性蓝牙原型（crates/mds-ble），绝不触碰机器人控制、安全门或生产 App。
# - 不硬编码任何主机名、SSH 别名、IP、用户名、邮箱或本机路径；实机模式必须由调用方显式传入 --remote-ssh。
# - 离线 --mock 模式零硬件依赖，在 macOS / Linux 上复现 MSRM v2 优先级转发、MTU 缩减与 FFI SAR 自检。
# - 绝不宣称物理 Windows BLE（#552）或真机安全已通过验证。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${CRATE_DIR}/../.." && pwd)"
source "${REPO_ROOT}/scripts/exit-guard.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mds-ble-two-host.XXXXXX")"
matchsticks_exit_guard_install 'rm -rf "$WORK"'
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$(uname -s)" = "Darwin" ] && [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export MATCHSTICKS_DRIVER_STAION_MUTE_AUDIO=1
export MATCHSTICKS_DRIVER_STAION_WINDOW_SCREEN=builtin

MODE=""
REMOTE_SSH="${MDS_BLE_REMOTE_SSH:-}"
REMOTE_BIN="${MDS_BLE_REMOTE_BIN:-mds-ble-proto}"
LOCAL_BIN=""
TOPOLOGY="both"
MTU="185"
SEED="20261231"
OUT_FILE=""

usage() {
    cat <<'EOF'
用法：
  two-host-relay-check.sh --mock [--bin <path>] [--mtu <20..512>] [--seed <u64>] [--topology <a|b|both>] [--out <file>]
  two-host-relay-check.sh --plan --remote-ssh <user@host> [--remote-bin <path>] [--topology <a|b|both>] [--mtu <20..512>]
  two-host-relay-check.sh --probe-pair --remote-ssh <user@host> [--bin <path>] [--remote-bin <path>] [--out <file>]

说明：
  --mock        纯离线零硬件自检：调用 mds-ble-proto self-test 与 relay-self-test，校验 JSONL 字段并输出结构化报告。
  --plan        只读生成 Mac <-> Linux 双机实测命令清单，不连接远端、不执行硬件操作。
  --probe-pair  只读在本地与用户指定的 --remote-ssh 远端各运行一次 `mds-ble-proto probe`，收集硬件/权限基线 JSON。
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --mock)
            MODE="mock"
            shift
            ;;
        --plan)
            MODE="plan"
            shift
            ;;
        --probe-pair)
            MODE="probe-pair"
            shift
            ;;
        --remote-ssh)
            if [ "$#" -lt 2 ]; then
                echo "错误：--remote-ssh 缺少参数" >&2
                exit 2
            fi
            REMOTE_SSH="$2"
            shift 2
            ;;
        --remote-bin)
            if [ "$#" -lt 2 ]; then
                echo "错误：--remote-bin 缺少参数" >&2
                exit 2
            fi
            REMOTE_BIN="$2"
            shift 2
            ;;
        --bin)
            if [ "$#" -lt 2 ]; then
                echo "错误：--bin 缺少参数" >&2
                exit 2
            fi
            LOCAL_BIN="$2"
            shift 2
            ;;
        --topology)
            if [ "$#" -lt 2 ]; then
                echo "错误：--topology 缺少参数" >&2
                exit 2
            fi
            TOPOLOGY="$2"
            shift 2
            ;;
        --mtu)
            if [ "$#" -lt 2 ]; then
                echo "错误：--mtu 缺少参数" >&2
                exit 2
            fi
            MTU="$2"
            shift 2
            ;;
        --seed)
            if [ "$#" -lt 2 ]; then
                echo "错误：--seed 缺少参数" >&2
                exit 2
            fi
            SEED="$2"
            shift 2
            ;;
        --out)
            if [ "$#" -lt 2 ]; then
                echo "错误：--out 缺少参数" >&2
                exit 2
            fi
            OUT_FILE="$2"
            shift 2
            ;;
        -h|--help)
            usage
            matchsticks_exit_guard_exit 0
            ;;
        *)
            echo "错误：未知参数 $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [ -z "$MODE" ]; then
    echo "错误：必须指定模式（--mock、--plan 或 --probe-pair）" >&2
    usage >&2
    exit 2
fi

case "$TOPOLOGY" in
    a|b|both) ;;
    *)
        echo "错误：--topology 仅允许 a、b 或 both（收到：${TOPOLOGY}）" >&2
        exit 2
        ;;
esac

if ! printf '%s' "$MTU" | grep -Eq '^[0-9]+$' || [ "$MTU" -lt 20 ] || [ "$MTU" -gt 512 ]; then
    echo "错误：--mtu 必须为 20..512 整数（收到：${MTU}）" >&2
    exit 2
fi

if ! printf '%s' "$SEED" | grep -Eq '^[0-9]+$'; then
    echo "错误：--seed 必须为无符号整数（收到：${SEED}）" >&2
    exit 2
fi

resolve_local_bin() {
    if [ -n "$LOCAL_BIN" ]; then
        if [ ! -x "$LOCAL_BIN" ]; then
            echo "错误：指定的 --bin 不可执行：${LOCAL_BIN}" >&2
            exit 1
        fi
        printf '%s' "$LOCAL_BIN"
        return 0
    fi
    local candidate=""
    if [ -n "${CARGO_TARGET_DIR:-}" ] && [ -x "${CARGO_TARGET_DIR}/debug/mds-ble-proto" ]; then
        printf '%s' "${CARGO_TARGET_DIR}/debug/mds-ble-proto"
        return 0
    fi
    candidate="${CRATE_DIR}/target/debug/mds-ble-proto"
    if [ -x "$candidate" ]; then
        printf '%s' "$candidate"
        return 0
    fi
    if [ -f "${REPO_ROOT}/scripts/build-tuning.sh" ]; then
        local tuned_bin=""
        tuned_bin="$(
            cd "${REPO_ROOT}"
            # shellcheck source=/dev/null
            source "${REPO_ROOT}/scripts/build-tuning.sh"
            if declare -F matchsticks_cargo_prepare_env >/dev/null 2>&1; then
                matchsticks_cargo_prepare_env mds-ble >/dev/null 2>&1 || true
            fi
            if [ -n "${CARGO_TARGET_DIR:-}" ] && [ -x "${CARGO_TARGET_DIR}/debug/mds-ble-proto" ]; then
                printf '%s' "${CARGO_TARGET_DIR}/debug/mds-ble-proto"
            fi
        )"
        if [ -n "$tuned_bin" ] && [ -x "$tuned_bin" ]; then
            printf '%s' "$tuned_bin"
            return 0
        fi
    fi
    echo "错误：未找到已构建的 mds-ble-proto（请先运行 scripts/test-mds-ble-build.sh 或通过 --bin 指定路径）" >&2
    exit 1
}

emit_report() {
    local json_path="$1"
    if [ -n "$OUT_FILE" ]; then
        mkdir -p "$(dirname "$OUT_FILE")"
        cp "$json_path" "$OUT_FILE"
    fi
    cat "$json_path"
}

if [ "$MODE" = "mock" ]; then
    BIN="$(resolve_local_bin)"
    "$BIN" self-test > "$WORK/self-test.jsonl"
    "$BIN" relay-self-test --mtu "$MTU" --seed "$SEED" --topology "$TOPOLOGY" > "$WORK/relay-self-test.jsonl"

    python3 - "$WORK/self-test.jsonl" "$WORK/relay-self-test.jsonl" "$WORK/report.json" "$MTU" "$SEED" "$TOPOLOGY" <<'PY'
import json
import platform
import sys

self_test_path, relay_path, out_path, mtu_s, seed_s, topo = sys.argv[1:7]

self_lines = [json.loads(line) for line in open(self_test_path, encoding="utf-8") if line.strip()]
relay_lines = [json.loads(line) for line in open(relay_path, encoding="utf-8") if line.strip()]

self_topos = [item.get("topology") for item in self_lines if item.get("type") == "selfTestPass"]
assert "direction-a(host=peripheral)" in self_topos, f"缺少方向 A selfTestPass: {self_lines}"
assert "direction-b(host=central)" in self_topos, f"缺少方向 B selfTestPass: {self_lines}"

pass_items = [item for item in relay_lines if item.get("type") == "relaySelfTestPass"]
assert len(pass_items) == 1, f"缺少唯一 relaySelfTestPass: {relay_lines}"
relay = pass_items[0]
assert relay.get("prototypeOnly") is True, "prototypeOnly 必须为 true"
assert relay.get("hardwareVerified") is False, "离线 --mock 模式下 hardwareVerified 必须为 false"
assert relay.get("physicalWindowsBle552Verified") is False, "不得宣称 Windows 实机 BLE #552 已验证"
assert relay.get("realRobotSafetyVerified") is False, "不得宣称真机安全已验证"
scenarios = relay.get("scenarios") or []
assert len(scenarios) >= 7, f"场景数不足: {len(scenarios)}"
assert all(s.get("passed") is True for s in scenarios), f"存在失败场景: {scenarios}"
ffi_checks = relay.get("ffiSarChecks") or []
assert len(ffi_checks) >= 2 and all(c.get("passed") is True for c in ffi_checks), f"FFI SAR 检查异常: {ffi_checks}"

report = {
    "mode": "mock-offline",
    "hostOs": platform.system().lower(),
    "prototypeOnly": True,
    "hardwareVerified": False,
    "physicalWindowsBle552Verified": False,
    "realRobotSafetyVerified": False,
    "requestedMtu": int(mtu_s),
    "seed": int(seed_s),
    "topology": topo,
    "selfTestTopologies": self_topos,
    "relayScenarioCount": len(scenarios),
    "ffiSarCheckCount": len(ffi_checks),
    "scenarios": scenarios,
    "ffiSarChecks": ffi_checks,
    "status": "PASS",
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(report, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
    emit_report "$WORK/report.json"
    matchsticks_exit_guard_exit 0
fi

if [ -z "$REMOTE_SSH" ]; then
    echo "错误：${MODE} 模式必须显式提供 --remote-ssh <user@host>（或环境变量 MDS_BLE_REMOTE_SSH），脚本绝不硬编码任何主机名或 IP。" >&2
    exit 2
fi

if [ "$MODE" = "plan" ]; then
    python3 - "$WORK/plan.json" "$TOPOLOGY" "$MTU" "$SEED" "$REMOTE_BIN" <<'PY'
import json
import sys

out_path, topo, mtu_s, seed_s, remote_bin = sys.argv[1:6]
topos = ["a", "b"] if topo == "both" else [topo]
steps = []
for direction in topos:
    steps.append({
        "direction": direction,
        "localProbe": "mds-ble-proto probe",
        "remoteProbe": f"{remote_bin} probe",
        "localHostCmd": f"mds-ble-proto host --topology {direction} --duration 30 --auto-start --auto-abort-after 5",
        "remoteJoinCmd": f"{remote_bin} join --topology {direction} --code <ROOM_CODE> --duration 25 --ready-cycles 5 --auto-ready",
        "offlineParityCheck": f"mds-ble-proto relay-self-test --mtu {mtu_s} --seed {seed_s} --topology {direction}",
    })

plan = {
    "mode": "plan-readonly",
    "prototypeOnly": True,
    "hardwareVerified": False,
    "physicalWindowsBle552Verified": False,
    "realRobotSafetyVerified": False,
    "note": "只读测量计划：不含任何主机名或 IP，实机执行时由操作者按本清单分别在两台实验主机运行。",
    "steps": steps,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(plan, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
    emit_report "$WORK/plan.json"
    matchsticks_exit_guard_exit 0
fi

if [ "$MODE" = "probe-pair" ]; then
    BIN="$(resolve_local_bin)"
    "$BIN" probe > "$WORK/local-probe.json"
    ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$REMOTE_SSH" "$REMOTE_BIN" probe > "$WORK/remote-probe.json"
    python3 - "$WORK/local-probe.json" "$WORK/remote-probe.json" "$WORK/pair.json" <<'PY'
import json
import sys

local_p, remote_p, out_p = sys.argv[1:4]
local_data = json.load(open(local_p, encoding="utf-8"))
remote_data = json.load(open(remote_p, encoding="utf-8"))

report = {
    "mode": "probe-pair-readonly",
    "prototypeOnly": True,
    "physicalWindowsBle552Verified": False,
    "realRobotSafetyVerified": False,
    "localProbe": local_data,
    "remoteProbe": remote_data,
}
with open(out_p, "w", encoding="utf-8") as fh:
    json.dump(report, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PY
    emit_report "$WORK/pair.json"
fi

matchsticks_exit_guard_finish
