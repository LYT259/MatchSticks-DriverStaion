#!/usr/bin/env python3
import argparse
import json
from pathlib import Path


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
    summary = {
        "scenario": "packaged app, loopback simulator, disabled, hidden window",
        **packet_metrics(records[1:] if args.stats_start_line else records),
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
    resources = []
    if args.resource_file:
        resources = [json.loads(line) for line in args.resource_file.read_text().splitlines() if line.strip()]
    load_max = max((sample["loadAverage1"] for sample in resources), default=0)
    cpu_sum_max = max((sample["processCpuPercentSum"] for sample in resources), default=0)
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
    args.output.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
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
    parser.add_argument("--resource-file", type=Path)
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
