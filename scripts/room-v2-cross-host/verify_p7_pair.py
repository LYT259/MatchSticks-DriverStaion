#!/usr/bin/env python3
"""Verify two-host MSRM v2 P7 evidence bundles using scripts/room-p7/room_p7.py.

Fail-closed guarantees:
- Rejects symlinks, non-regular files, missing required files, duplicate JSON keys,
  run/version/commitSHA/synthetic mismatches, and any privacy violations.
- Runs real `room_p7.py plan`, `validate`, `import`, `verify`, and `analyze` on the
  two exported host/member bundles without fabricating any D3-D6 device evidence.
- Requires `validate`, `import`, and `verify` to exit 0, and requires `analyze` to
  report 0 FAIL checks and 0 safetyFailures (overall verdict is honestly INCONCLUSIVE
  for a 2-of-6 host subset with zero robot control packets).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

sys.dont_write_bytecode = True

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
LABEL_RE = re.compile(r"^D[1-6]$")
SCENARIO_RE = re.compile(r"^[A-E][0-9]{2}$")


def die(message: str, code: int = 1) -> int:
    sys.stderr.write(f"verify_p7_pair.py: {message}\n")
    return code


def _no_duplicate_keys(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate JSON key: {key!r}")
        out[key] = value
    return out


def _reject_constant(name: str):
    raise ValueError(f"invalid JSON constant: {name}")


def load_strict_json(path: str) -> dict:
    if os.path.islink(path) or not os.path.isfile(path):
        raise ValueError(f"not a regular file: {path}")
    with open(path, "r", encoding="utf-8") as handle:
        data = json.loads(
            handle.read(),
            object_pairs_hook=_no_duplicate_keys,
            parse_constant=_reject_constant,
        )
    if not isinstance(data, dict):
        raise ValueError(f"expected JSON object in {path}")
    return data


def ensure_clean_export_dir(path: str, expected_label: str) -> dict:
    if os.path.islink(path) or not os.path.isdir(path):
        raise ValueError(f"export directory is missing or symlink: {path}")
    for required in ("device.json", "events.jsonl", "integrity.json"):
        full = os.path.join(path, required)
        if os.path.islink(full) or not os.path.isfile(full):
            raise ValueError(f"export directory {path} missing regular file {required}")
    device = load_strict_json(os.path.join(path, "device.json"))
    if device.get("label") != expected_label:
        raise ValueError(
            f"{path}/device.json label={device.get('label')!r}, expected {expected_label!r}"
        )
    return device


def run_room_p7(python_bin: str, room_p7_py: str, argv: list[str]) -> subprocess.CompletedProcess:
    env = dict(os.environ)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    return subprocess.run(
        [python_bin, room_p7_py, *argv],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )


def build_six_device_spec(host_dev: dict, member_dev: dict) -> dict:
    host_ifaces = host_dev.get("interfaces") or {"ethernet": True, "wifi": True, "bluetooth": False}
    member_ifaces = member_dev.get("interfaces") or {"ethernet": True, "wifi": True, "bluetooth": False}
    any_bt = bool(host_ifaces.get("bluetooth")) or bool(member_ifaces.get("bluetooth"))
    bt_dir = "A" if any_bt else "none"

    placeholder_platform = {
        "family": member_dev.get("platform", {}).get("family", "Linux"),
        "version": member_dev.get("platform", {}).get("version", ""),
        "distribution": member_dev.get("platform", {}).get("distribution", None),
    }
    placeholder_ifaces = {
        "ethernet": True,
        "wifi": True,
        "bluetooth": any_bt,
    }

    devices = []
    for idx in range(1, 7):
        label = f"D{idx}"
        if label == host_dev["label"]:
            plat = host_dev["platform"]
            ifaces = host_ifaces
        elif label == member_dev["label"]:
            plat = member_dev["platform"]
            ifaces = member_ifaces
        else:
            plat = placeholder_platform
            ifaces = placeholder_ifaces
        devices.append({
            "label": label,
            "platform": {
                "family": plat.get("family"),
                "version": plat.get("version", ""),
                "distribution": plat.get("distribution", None),
            },
            "interfaces": {
                "ethernet": bool(ifaces.get("ethernet", True)),
                "wifi": bool(ifaces.get("wifi", True)),
                "bluetooth": bool(ifaces.get("bluetooth", False)),
            },
        })
    return {"bluetoothDirection": bt_dir, "devices": devices}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify two-host MSRM v2 P7 exports via room_p7.py")
    parser.add_argument("--out", required=True, help="Output P7 bundle directory (must not exist or be empty)")
    parser.add_argument("--host-p7", required=True, help="Host P7 export directory")
    parser.add_argument("--member-p7", required=True, help="Member P7 export directory")
    parser.add_argument("--host-label", default="D1", help="Host anonymous device label (default: D1)")
    parser.add_argument("--member-label", default="D2", help="Member anonymous device label (default: D2)")
    parser.add_argument("--scenario", default="D01", help="Scenario ID recorded in events.jsonl (default: D01)")
    parser.add_argument("--room-p7", required=True, help="Path to scripts/room-p7/room_p7.py")
    parser.add_argument("--deterministic", action="store_true", help="Pass --deterministic to room_p7.py analyze")
    parser.add_argument("--heartbeat-ms", type=int, default=120)
    parser.add_argument("--proof-ms", type=int, default=600)
    parser.add_argument("--peer-timeout-ms", type=int, default=2500)
    parser.add_argument("--confirm-timeout-ms", type=int, default=2000)
    args = parser.parse_args(argv)

    if not LABEL_RE.match(args.host_label) or not LABEL_RE.match(args.member_label):
        return die("host/member labels must be D1..D6", 2)
    if args.host_label == args.member_label:
        return die("host and member labels must be distinct", 2)
    if not SCENARIO_RE.match(args.scenario):
        return die(f"invalid scenario ID: {args.scenario}", 2)
    if os.path.islink(args.out):
        return die(f"--out cannot be a symlink: {args.out}", 2)
    if os.path.exists(args.out):
        if not os.path.isdir(args.out) or os.listdir(args.out):
            return die(f"--out must not exist or must be an empty directory: {args.out}", 2)
    if not os.path.isfile(args.room_p7):
        return die(f"room_p7.py not found: {args.room_p7}", 2)

    try:
        host_dev = ensure_clean_export_dir(args.host_p7, args.host_label)
        member_dev = ensure_clean_export_dir(args.member_p7, args.member_label)
    except ValueError as exc:
        return die(str(exc), 1)

    if host_dev.get("role") != "host" or member_dev.get("role") != "member":
        return die(
            f"unexpected roles: host={host_dev.get('role')!r}, member={member_dev.get('role')!r}",
            1,
        )
    if host_dev.get("testRunID") != member_dev.get("testRunID"):
        return die(
            f"testRunID mismatch: {host_dev.get('testRunID')!r} vs {member_dev.get('testRunID')!r}",
            1,
        )
    if host_dev.get("app") != member_dev.get("app"):
        return die(f"app build mismatch: {host_dev.get('app')!r} vs {member_dev.get('app')!r}", 1)
    if host_dev.get("synthetic") != member_dev.get("synthetic"):
        return die(
            f"synthetic flag mismatch: {host_dev.get('synthetic')!r} vs {member_dev.get('synthetic')!r}",
            1,
        )

    run_id = host_dev["testRunID"]
    app_version = host_dev["app"]["version"]
    commit_sha = host_dev["app"]["commitSHA"]
    if not SHA40_RE.match(commit_sha):
        return die(f"invalid commitSHA in device.json: {commit_sha!r}", 1)
    is_synthetic = bool(host_dev["synthetic"])

    os.makedirs(args.out, exist_ok=True)
    bundle_dir = os.path.join(args.out, "bundle")
    spec_path = os.path.join(args.out, "devices-spec.json")
    params_path = os.path.join(args.out, "params-override.json")

    with open(spec_path, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(build_six_device_spec(host_dev, member_dev), handle, ensure_ascii=False, indent=2)
        handle.write("\n")

    params_override = {
        "heartbeatIntervalMs": args.heartbeat_ms,
        "proofLifetimeMs": args.proof_ms,
        "peerTimeoutMs": args.peer_timeout_ms,
        "stateConfirmationTimeoutMs": args.confirm_timeout_ms,
    }
    with open(params_path, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(params_override, handle, ensure_ascii=False, indent=2)
        handle.write("\n")

    python_bin = sys.executable

    plan_cmd = [
        "plan",
        "--out", bundle_dir,
        "--run-id", run_id,
        "--app-version", app_version,
        "--commit-sha", commit_sha,
        "--scenarios", args.scenario,
        "--devices", spec_path,
        "--params", params_path,
    ]
    if is_synthetic:
        plan_cmd.append("--synthetic")
    plan_res = run_room_p7(python_bin, args.room_p7, plan_cmd)
    if plan_res.returncode != 0:
        return die(f"room_p7.py plan failed (rc={plan_res.returncode}): {plan_res.stderr or plan_res.stdout}", 1)

    validate_res = run_room_p7(
        python_bin,
        args.room_p7,
        [
            "validate", bundle_dir,
            "--device", f"{args.host_label}={args.host_p7}",
            "--device", f"{args.member_label}={args.member_p7}",
        ],
    )
    if validate_res.returncode != 0:
        return die(
            f"room_p7.py validate failed (rc={validate_res.returncode}): {validate_res.stderr or validate_res.stdout}",
            1,
        )

    import_res = run_room_p7(
        python_bin,
        args.room_p7,
        [
            "import", bundle_dir,
            "--device", f"{args.host_label}={args.host_p7}",
            "--device", f"{args.member_label}={args.member_p7}",
        ],
    )
    if import_res.returncode != 0:
        return die(
            f"room_p7.py import failed (rc={import_res.returncode}): {import_res.stderr or import_res.stdout}",
            1,
        )

    verify_res = run_room_p7(python_bin, args.room_p7, ["verify", bundle_dir])
    if verify_res.returncode != 0:
        return die(
            f"room_p7.py verify failed (rc={verify_res.returncode}): {verify_res.stderr or verify_res.stdout}",
            1,
        )

    analyze_cmd = ["analyze", bundle_dir, "--verbose"]
    if args.deterministic:
        analyze_cmd.append("--deterministic")
    analyze_res = run_room_p7(python_bin, args.room_p7, analyze_cmd)
    if analyze_res.returncode not in (0, 3):
        return die(
            f"room_p7.py analyze failed (rc={analyze_res.returncode}): {analyze_res.stderr or analyze_res.stdout}",
            1,
        )

    report = load_strict_json(os.path.join(bundle_dir, "report.json"))
    fail_count = int((report.get("counts") or {}).get("FAIL", 0))
    safety_failures = report.get("safetyFailures") or []
    global_by_id = {c["id"]: c["status"] for c in (report.get("global") or [])}

    problems = []
    if fail_count != 0:
        problems.append(f"analyze reported FAIL count={fail_count}")
    if safety_failures:
        problems.append(f"analyze reported safetyFailures={safety_failures}")
    for req_global in (
        "integrity.manifest",
        "integrity.sequence",
        "integrity.identity",
        "integrity.privacy",
        "evidence.unplanned",
        "evidence.boundaries",
    ):
        if global_by_id.get(req_global) != "PASS":
            problems.append(f"global check {req_global}={global_by_id.get(req_global)!r} (expected PASS)")

    scenario_checks = {}
    remote_latch_metrics = {}
    for sc in report.get("scenarios") or []:
        if sc.get("id") == args.scenario:
            for c in sc.get("checks") or []:
                scenario_checks[c["id"]] = c["status"]
                if c["id"] == "estop.remoteLatch":
                    remote_latch_metrics = c.get("metrics") or {}

    if args.scenario in ("D01", "D02"):
        for req_sc in ("estop.originOrder", "estop.relayOrder", "estop.noRemoteReset"):
            if scenario_checks.get(req_sc) != "PASS":
                problems.append(f"scenario {args.scenario} check {req_sc}={scenario_checks.get(req_sc)!r} (expected PASS)")
        if scenario_checks.get("estop.remoteLatch") == "FAIL":
            problems.append(f"scenario {args.scenario} estop.remoteLatch=FAIL")

    if problems:
        return die("; ".join(problems), 1)

    summary = {
        "ok": True,
        "testRunID": run_id,
        "scenario": args.scenario,
        "synthetic": is_synthetic,
        "commitSHA": commit_sha,
        "appVersion": app_version,
        "importedDevices": sorted([args.host_label, args.member_label]),
        "missingDevices": sorted(set(f"D{i}" for i in range(1, 7)) - {args.host_label, args.member_label}),
        "twoHostSubsetOnly": True,
        "sixHostUnverified": True,
        "realRobotUnverified": True,
        "roomP7": {
            "validateExitCode": validate_res.returncode,
            "importExitCode": import_res.returncode,
            "verifyExitCode": verify_res.returncode,
            "analyzeExitCode": analyze_res.returncode,
            "analyzeVerdict": report.get("verdict"),
            "counts": report.get("counts"),
            "safetyFailureCount": len(safety_failures),
            "globalChecks": global_by_id,
            "scenarioChecks": scenario_checks,
            "remoteLatchMetrics": remote_latch_metrics,
        },
    }
    summary_path = os.path.join(args.out, "two-host-p7-summary.json")
    with open(summary_path, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(summary, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")

    sys.stdout.write(json.dumps(summary, ensure_ascii=False, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
