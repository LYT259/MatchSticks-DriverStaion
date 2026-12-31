#!/usr/bin/env python3
import argparse
import json
import math
from pathlib import Path


def _reject_non_finite_constant(value):
    raise ValueError(f"non-finite JSON number: {value}")


def udp_intervals(records):
    intervals = []
    for previous, current in zip(records, records[1:]):
        elapsed = current["at"] - previous["at"]
        packets = current["packets"] - previous["packets"]
        if elapsed <= 0 or packets < 0:
            raise ValueError(f"invalid raw UDP counter sequence: {previous} -> {current}")
        intervals.append({"seconds": elapsed, "packets": packets, "hz": packets / elapsed})
    return intervals


def stall_values(lines):
    return [int(line.split("UI stall ", 1)[1].split("ms", 1)[0])
            for line in lines if "UI stall " in line]


def watchdog_count(lines):
    return sum("看门狗触发" in line or "Watchdog tripped" in line for line in lines)


def packet_metrics(records):
    trace = [entry for record in records for entry in record.get("trace", [])]
    intervals = []
    missed_ticks = 0
    missed_run = 0
    missed_run_max = 0
    sequence_gaps = 0
    for previous, current in zip(trace, trace[1:]):
        gap = current["at"] - previous["at"]
        if gap <= 0:
            raise ValueError(f"invalid packet trace sequence: {previous} -> {current}")
        intervals.append(gap * 1000)
        missed_ticks = max(0, int(gap / 0.02 + 0.5) - 1)
        if missed_ticks:
            missed_run += missed_ticks
            missed_run_max = max(missed_run_max, missed_run)
        else:
            missed_run = 0
        sequence_delta = (current["seq"] - previous["seq"]) & 0xFFFF
        if 1 < sequence_delta < 0x8000:
            sequence_gaps += sequence_delta - 1
    return {
        "packetTraceCount": len(trace),
        "packetIntervalCount": len(intervals),
        "packetIntervalMinMs": round(min(intervals), 3) if intervals else 0,
        "packetIntervalMaxMs": round(max(intervals), 3) if intervals else 0,
        "packetIntervalsOver40Ms": sum(interval > 40 for interval in intervals),
        "packetConsecutiveMissedTicksMax": missed_run_max,
        "packetSequenceGaps": sequence_gaps,
    }


def tx_trace_metrics(tx_records, sim_trace, window_start, window_end):
    obs_tx = [r for r in tx_records if window_start <= r["beforeSend"] <= window_end]
    sender_intervals = []
    for previous, current in zip(obs_tx, obs_tx[1:]):
        gap = (current["beforeSend"] - previous["beforeSend"]) * 1000
        if gap < 0:
            raise ValueError(f"invalid tx trace sequence: {previous} -> {current}")
        sender_intervals.append(gap)
    sendto_durations = [max(0.0, (r["afterSend"] - r["beforeSend"]) * 1000) for r in obs_tx]
    tick_work = [max(0.0, (r["tickEnd"] - r["tickStart"]) * 1000) for r in obs_tx]
    snapshot_waits = [max(0.0, float(r.get("snapshotWaitMs", 0.0))) for r in obs_tx]
    bind_durations = [max(0.0, float(r.get("bindMs", 0.0))) for r in obs_tx]
    beat_ages = [max(0.0, float(r.get("heartbeatAgeMs", 0.0))) for r in obs_tx]

    # Align sender packets with simulator receive timestamps by seq in monotonic order (handles 16-bit wraparound).
    tx_by_seq = {}
    for idx, rec in enumerate(tx_records):
        tx_by_seq.setdefault(rec["seq"], []).append(idx)
    tx_cursors = {seq: 0 for seq in tx_by_seq}
    send_to_recv_ms = []
    for recv in sim_trace:
        seq = recv["seq"]
        indices = tx_by_seq.get(seq)
        if not indices:
            continue
        cursor = tx_cursors[seq]
        matched = None
        while cursor < len(indices):
            cand = tx_records[indices[cursor]]
            # Simulator receives after or essentially simultaneous with sender's beforeSend.
            if cand["beforeSend"] <= recv["at"] + 0.005:
                delta_s = recv["at"] - cand["afterSend"]
                if -0.005 <= delta_s <= 30.0:
                    matched = max(0.0, delta_s * 1000)
                    cursor += 1
                    break
                cursor += 1
            else:
                break
        tx_cursors[seq] = cursor
        if matched is not None:
            send_to_recv_ms.append(matched)

    send_to_recv_sorted = sorted(send_to_recv_ms)
    p95 = send_to_recv_sorted[int(0.95 * (len(send_to_recv_sorted) - 1))] if send_to_recv_sorted else 0.0
    return {
        "txTraceCount": len(obs_tx),
        "alignedPacketCount": len(send_to_recv_ms),
        "senderIntervalMaxMs": round(max(sender_intervals), 3) if sender_intervals else 0,
        "senderIntervalsOver40Ms": sum(interval > 40 for interval in sender_intervals),
        "sendtoDurationMaxMs": round(max(sendto_durations), 3) if sendto_durations else 0,
        "sendToSimRecvMaxMs": round(max(send_to_recv_ms), 3) if send_to_recv_ms else 0,
        "sendToSimRecvP95Ms": round(p95, 3) if send_to_recv_ms else 0,
        "sendToSimRecvOver20Ms": sum(delta > 20 for delta in send_to_recv_ms),
        "snapshotLockMaxMs": round(max(snapshot_waits), 3) if snapshot_waits else 0,
        "udpBindMaxMs": round(max(bind_durations), 3) if bind_durations else 0,
        "tickWorkMaxMs": round(max(tick_work), 3) if tick_work else 0,
        "heartbeatAgeMaxMs": round(max(beat_ages), 3) if beat_ages else 0,
    }


def load_resources(path):
    try:
        if not path.exists():
            return None, ["resource file is missing"]
        lines = [line for line in path.read_text().splitlines() if line.strip()]
    except OSError as error:
        return None, [f"resource file cannot be read: {error}"]
    if not lines:
        return [], ["resource file is empty"]
    resources = []
    for line in lines:
        try:
            entry = json.loads(line, parse_constant=_reject_non_finite_constant)
        except (json.JSONDecodeError, ValueError) as error:
            return None, [f"resource sample is invalid: {error}"]
        if not isinstance(entry, dict):
            return None, ["resource sample is not a JSON object"]
        resources.append(entry)
    return resources, []


def resource_integrity_errors(resources, window_start_epoch, window_end_epoch):
    errors = []
    if len(resources) < 10:
        errors.append(f"resource sample count {len(resources)} < 10")
    times = []
    for index, sample in enumerate(resources):
        value = sample.get("at")
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            errors.append(f"resource sample {index} has non-numeric at")
            return errors
        if not math.isfinite(value):
            errors.append(f"resource sample {index} has non-finite at")
            return errors
        if value < 0:
            errors.append(f"resource sample {index} has negative at")
            return errors
        for field in ("loadAverage1", "processCpuPercentSum"):
            metric = sample.get(field)
            if isinstance(metric, bool) or not isinstance(metric, (int, float)):
                errors.append(f"resource sample {index} has non-numeric {field}")
                return errors
            if not math.isfinite(metric):
                errors.append(f"resource sample {index} has non-finite {field}")
                return errors
            if metric < 0:
                errors.append(f"resource sample {index} has negative {field}")
                return errors
        times.append(float(value))
    if not times:
        return errors
    max_gap = 0.0
    non_monotonic = False
    for previous, current in zip(times, times[1:]):
        gap = current - previous
        if gap < 0:
            non_monotonic = True
        max_gap = max(max_gap, gap)
    if non_monotonic:
        errors.append("resource sample timestamps go backwards")
    if max_gap > 3.0:
        errors.append(f"resource sample max interval {max_gap:.3f}s exceeds 3s")
    if window_start_epoch is not None and times[0] > window_start_epoch + 3:
        errors.append(f"first resource sample is {times[0] - window_start_epoch:.3f}s after window start (> 3s)")
    if window_end_epoch is not None and times[-1] < window_end_epoch - 3:
        errors.append(f"last resource sample is {window_end_epoch - times[-1]:.3f}s before window end (> 3s)")
    return errors


def report(args):
    all_records = [json.loads(line) for line in args.stats_file.read_text().splitlines() if line.strip()]
    stats_start = max(0, args.stats_start_line - 1) if args.stats_start_line else 0
    records = all_records[stats_start:]
    if len(records) < 7:
        raise ValueError(f"raw UDP samples insufficient: {len(records)}")
    observation = udp_intervals(records)
    recent_records = records[-6:]
    recent = udp_intervals(recent_records)
    lines = args.log_file.read_text().splitlines()
    observation_lines = lines[args.log_start_line:]
    final_lines = lines[args.final_log_start_line:]
    stalls = stall_values(observation_lines)
    final_stalls = stall_values(final_lines)
    watchdogs = watchdog_count(observation_lines)
    final_watchdogs = watchdog_count(final_lines)
    trace_records = records[1:] if args.stats_start_line else records
    summary = {
        "scenario": "packaged app, loopback simulator, disabled, hidden window",
        **packet_metrics(trace_records),
        "rawUdpObservationWindowSeconds": records[-1]["at"] - records[0]["at"],
        "rawUdpObservationMinHz": min(item["hz"] for item in observation),
        "rawUdpObservationIntervals": observation,
        "rawUdpWindowSeconds": recent_records[-1]["at"] - recent_records[0]["at"],
        "rawUdpIntervals": recent,
        "rawUdpMinHz": min(item["hz"] for item in recent),
        "uiStallCount": len(stalls),
        "uiStallMaxMs": max(stalls, default=0),
        "watchdogTrips": watchdogs,
        "uiStallCountLast5Seconds": len(final_stalls),
        "uiStallMaxMsLast5Seconds": max(final_stalls, default=0),
        "watchdogTripsLast5Seconds": final_watchdogs,
    }
    if args.tx_trace_file and args.tx_trace_file.exists():
        raw_tx = [json.loads(line) for line in args.tx_trace_file.read_text().splitlines() if line.strip()]
        tx_start = max(0, args.tx_trace_start_line - 2) if args.tx_trace_start_line else 0
        sim_trace = [entry for record in trace_records for entry in record.get("trace", [])]
        summary.update(tx_trace_metrics(raw_tx[tx_start:], sim_trace, records[0]["at"], records[-1]["at"]))
    resources = []
    resource_errors = []
    if args.resource_file:
        loaded_resources, load_errors = load_resources(args.resource_file)
        resource_errors.extend(load_errors)
        if loaded_resources is not None:
            resources = loaded_resources
            resource_errors.extend(resource_integrity_errors(
                resources, args.resource_window_start_epoch, args.resource_window_end_epoch
            ))
    load_max = max((sample.get("loadAverage1", 0) for sample in resources), default=0)
    cpu_sum_max = max((sample.get("processCpuPercentSum", 0) for sample in resources), default=0)
    contention = args.logical_cpu_count > 0 and (
        load_max >= args.logical_cpu_count or cpu_sum_max >= args.logical_cpu_count * 80
    )
    summary.update({
        "logicalCPUCount": args.logical_cpu_count,
        "controlledLoadWorkers": args.controlled_load_workers,
        "resourceSamples": resources,
        "loadAverage1Max": load_max,
        "processCpuPercentSumMax": cpu_sum_max,
        "resourceContentionEvidence": contention,
    })
    diagnostic_errors = []
    diagnostic_errors.extend(resource_errors)
    if summary["rawUdpObservationWindowSeconds"] < 4:
        diagnostic_errors.append("raw UDP observation window is too short")
    if args.require_packet_trace and summary["packetIntervalCount"] == 0:
        diagnostic_errors.append("packet trace is missing or has no valid intervals")
    performance_errors = []
    if summary["rawUdpObservationMinHz"] < 40:
        performance_errors.append(f"raw UDP cadence {summary['rawUdpObservationMinHz']:.1f}Hz < 40Hz")
    if len(stalls) > 2:
        performance_errors.append(f"{len(stalls)} UI stalls during the hidden-window observation")
    if max(stalls, default=0) > 200:
        performance_errors.append(f"UI stall reached {max(stalls)}ms")
    if watchdogs:
        performance_errors.append(f"watchdog tripped {watchdogs} times during the hidden-window observation")
    if diagnostic_errors:
        summary["classification"] = "diagnostic-incomplete"
    elif performance_errors and args.controlled_load_workers > 0 and summary["resourceContentionEvidence"]:
        summary["classification"] = "resource-insufficient"
    elif performance_errors and summary["resourceContentionEvidence"]:
        summary["classification"] = "performance-failed-under-load"
    elif performance_errors:
        summary["classification"] = "performance-failed"
    else:
        summary["classification"] = "passed"
    summary["diagnosticErrors"] = diagnostic_errors
    summary["errors"] = diagnostic_errors + performance_errors
    payload = json.dumps(summary, ensure_ascii=False, indent=2, allow_nan=False) + "\n"
    args.output.write_text(payload)
    print(json.dumps(summary, ensure_ascii=False, indent=2, allow_nan=False))
    if summary["classification"] == "resource-insufficient":
        return 75
    return 1 if summary["errors"] else 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--stats-file", type=Path, required=True)
    parser.add_argument("--log-file", type=Path, required=True)
    parser.add_argument("--stats-start-line", type=int, default=0)
    parser.add_argument("--log-start-line", type=int, default=0)
    parser.add_argument("--final-log-start-line", type=int, required=True)
    parser.add_argument("--require-packet-trace", action="store_true")
    parser.add_argument("--tx-trace-file", type=Path)
    parser.add_argument("--tx-trace-start-line", type=int, default=0)
    parser.add_argument("--resource-file", type=Path)
    parser.add_argument("--resource-window-start-epoch", type=float)
    parser.add_argument("--resource-window-end-epoch", type=float)
    parser.add_argument("--logical-cpu-count", type=int, default=0)
    parser.add_argument("--controlled-load-workers", type=int, default=0)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        return report(args)
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        print(f"background performance report: {error}")
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
