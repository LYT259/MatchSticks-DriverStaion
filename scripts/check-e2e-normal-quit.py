#!/usr/bin/env python3
"""校验打包版 E2E 正常退出安全链证据（#578 / #598）。

严格区分「使能态正常退出」与「急停退出 / 看门狗失能 / 异常崩溃」：
- 抓包（.dsrec）必须格式完整、无急停包、达到预期使能段数，且末尾至少连续 N 帧非急停失能；
- 退出会话（.mssession）必须来自本机模拟器、非急停、非异常退出，且按预期 reason 收尾；
- 应用日志（e2e.log）必须记录退出探针注册、触发、NSApp.terminate 调用与退出收尾完成，且无 E-STOP；
- 被测进程退出码必须为 0。

亦支持 --summary-only，供 e2e-failure-diagnostics.sh 在失败转存时输出 .dsrec 摘要。
"""
import argparse
import json
import re
import struct
import sys


def fail(message: str) -> None:
    print(message, file=sys.stderr)
    sys.exit(1)


def parse_dsrec(path: str):
    try:
        raw = open(path, "rb").read()
    except OSError as exc:
        raise ValueError(f"无法读取抓包文件：{exc}")
    if len(raw) < 8 or raw[:8] != b"GHDSREC1":
        raise ValueError("录制魔数错误（预期 GHDSREC1）")
    offset = 8
    controls = []
    total_records = 0
    while offset < len(raw):
        if offset + 9 > len(raw):
            raise ValueError(f"记录头截断（offset={offset}, size={len(raw)}）")
        rel_time, direction, length = struct.unpack(">fBI", raw[offset : offset + 9])
        offset += 9
        if offset + length > len(raw):
            raise ValueError(f"记录载荷截断（offset={offset}, need={length}, size={len(raw)}）")
        payload = raw[offset : offset + length]
        offset += length
        total_records += 1
        if direction == 0 and len(payload) >= 6 and payload[2] == 1:
            seq = struct.unpack(">H", payload[:2])[0]
            cw = payload[3]
            controls.append(
                {
                    "time": rel_time,
                    "seq": seq,
                    "enabled": (cw & 0x04) != 0,
                    "estop": (cw & 0x80) != 0,
                }
            )

    enabled_phases = []
    in_enabled = False
    current_count = 0
    estop_count = 0
    for pkt in controls:
        if pkt["estop"]:
            estop_count += 1
        if pkt["enabled"]:
            if not in_enabled:
                in_enabled = True
                current_count = 1
            else:
                current_count += 1
        else:
            if in_enabled:
                enabled_phases.append(current_count)
                in_enabled = False
                current_count = 0
    if in_enabled:
        enabled_phases.append(current_count)

    trailing_disabled = 0
    trailing_non_estop_disabled = 0
    for pkt in reversed(controls):
        if pkt["enabled"]:
            break
        trailing_disabled += 1
    for pkt in reversed(controls):
        if pkt["enabled"] or pkt["estop"]:
            break
        trailing_non_estop_disabled += 1

    return {
        "total_records": total_records,
        "total_controls": len(controls),
        "enabled_phases": enabled_phases,
        "estop_controls": estop_count,
        "trailing_disabled": trailing_disabled,
        "trailing_non_estop_disabled": trailing_non_estop_disabled,
    }


def check_log(path: str) -> None:
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError as exc:
        fail(f"无法读取应用日志：{exc}")

    estop_match = re.search(r"E-STOP 触发|E-STOP triggered", text)
    if estop_match:
        source_lines = [
            line.strip()
            for line in text.splitlines()
            if "E-STOP 来源诊断" in line or "E-STOP 触发" in line or "E-STOP triggered" in line
        ]
        detail = " | ".join(source_lines[-3:])
        fail(f"应用日志出现 E-STOP，急停退出不能冒充正常退出：{detail}")

    block_match = re.search(
        r"E2E 退出探针：(触发阶段被拦截|终止阶段被拦截|安全门拒绝使能)[^\n]*|"
        r"E2E quit probe: (blocked before enable|blocked before termination|safety gate refused enable)[^\n]*",
        text,
    )
    if block_match:
        fail(f"退出探针被安全守卫拦截：{block_match.group(0)}")

    required = [
        (
            r"E2E 退出探针：.*后使能并正常退出|E2E quit probe: enabling and terminating normally",
            "缺少退出探针注册日志",
        ),
        (
            r"E2E 退出探针：已到达触发时间|E2E quit probe: trigger time reached",
            "缺少退出探针到达触发时间日志",
        ),
        (
            r"E2E 退出探针：即将调用 NSApp\.terminate|E2E quit probe: invoking NSApp\.terminate",
            "缺少退出探针实际调用 NSApp.terminate 日志",
        ),
        (
            r"应用退出收尾完成：alreadyTerminated=false",
            "缺少 handleAppWillTerminate 退出收尾完成日志",
        ),
    ]
    for pattern, reason in required:
        if not re.search(pattern, text):
            fail(f"正常退出日志证据不完整：{reason}")


def check_quit_session(path: str, allow_early_disable: bool) -> str:
    try:
        with open(path, encoding="utf-8") as handle:
            rows = [json.loads(line) for line in handle if line.strip()]
    except (OSError, ValueError) as exc:
        fail(f"退出会话 .mssession 无法解析：{exc}")

    if not rows or rows[0].get("type") != "begin":
        fail("退出会话首行不是 begin")
    if rows[-1].get("type") != "end":
        fail("退出会话末行不是 end（未正常收尾）")
    begin, end = rows[0], rows[-1]
    if begin.get("simulator") is not True:
        fail("退出会话 begin 未标明 simulator=true")
    reason = end.get("reason")
    summary = end.get("summary") or {}
    if reason == "estop" or summary.get("estop") is True:
        fail(
            f"退出会话以急停收尾（reason={reason!r}, detail={end.get('detail')!r}, "
            f"summary.estop={summary.get('estop')!r}），急停退出不能冒充正常退出"
        )
    if not allow_early_disable and reason != "appQuit":
        fail(
            f"退出会话结束原因应为 appQuit，实际为 {reason!r}（detail={end.get('detail')!r}）"
        )
    if summary.get("uncleanExit") is not False:
        fail(f"退出会话标明异常退出（uncleanExit={summary.get('uncleanExit')!r}）")
    if (summary.get("enabledTicks") or 0) < 1:
        fail(f"退出会话未记录任何使能控制拍（enabledTicks={summary.get('enabledTicks')!r}）")
    if summary.get("sendFailures") != 0:
        fail(f"退出会话存在发送失败（sendFailures={summary.get('sendFailures')!r}）")
    if summary.get("linkLostWhileEnabled") != 0:
        fail(f"退出会话使能期间断链（linkLostWhileEnabled={summary.get('linkLostWhileEnabled')!r}）")
    return str(reason)


def main() -> None:
    parser = argparse.ArgumentParser(description="Verify packaged E2E normal-quit safety chain evidence.")
    parser.add_argument("--capture", required=True, help="Path to .dsrec capture file")
    parser.add_argument("--log", help="Path to e2e.log")
    parser.add_argument("--quit-session", help="Path to quit-probe .mssession file")
    parser.add_argument("--exit-code", type=int, help="Process exit code of packaged app")
    parser.add_argument("--min-enabled-phases", type=int, default=1, help="Minimum distinct enabled phases in .dsrec")
    parser.add_argument("--min-trailing-disabled", type=int, default=3, help="Minimum consecutive trailing disabled frames")
    parser.add_argument("--allow-early-disable", action="store_true", help="Allow non-estop early disable before appQuit")
    parser.add_argument("--summary-only", action="store_true", help="Print .dsrec summary and exit 0")
    args = parser.parse_args()

    try:
        cap = parse_dsrec(args.capture)
    except ValueError as exc:
        if args.summary_only:
            print(f"dsrec parse error: {exc}")
            sys.exit(0)
        fail(f"抓包校验失败：{exc}")

    if args.summary_only:
        print(
            f"controls={cap['total_controls']} enabledPhases={len(cap['enabled_phases'])}"
            f"{cap['enabled_phases']} estopControls={cap['estop_controls']} "
            f"trailingDisabled={cap['trailing_disabled']} "
            f"trailingNonEstopDisabled={cap['trailing_non_estop_disabled']}"
        )
        return

    if args.exit_code is not None and args.exit_code != 0:
        fail(f"打包版应用非正常退出（exitCode={args.exit_code}，预期 0）")

    if args.log:
        check_log(args.log)

    quit_reason = "skipped"
    if args.quit_session:
        quit_reason = check_quit_session(args.quit_session, allow_early_disable=args.allow_early_disable)

    if cap["estop_controls"] > 0:
        fail(
            f"抓包出现 {cap['estop_controls']} 个急停控制包（estop=1），"
            f"急停退出不能冒充正常退出（controls={cap['total_controls']}）"
        )
    if len(cap["enabled_phases"]) < args.min_enabled_phases:
        fail(
            f"抓包使能段不足：实际 {len(cap['enabled_phases'])} 段（{cap['enabled_phases']}），"
            f"预期至少 {args.min_enabled_phases} 段（退出探针未实际覆盖使能中场景）"
        )
    if cap["trailing_non_estop_disabled"] < args.min_trailing_disabled:
        fail(
            f"抓包末尾连续非急停失能帧不足 {args.min_trailing_disabled}："
            f"实际 {cap['trailing_non_estop_disabled']}（controls={cap['total_controls']}）"
        )

    last_enabled_frames = cap["enabled_phases"][-1] if cap["enabled_phases"] else 0
    print(
        f"正常退出抓包：{cap['total_controls']} 个控制包，"
        f"{len(cap['enabled_phases'])} 个使能段（末段 {last_enabled_frames} 帧），"
        f"末尾连续 {cap['trailing_non_estop_disabled']} 个非急停失能包，"
        f"急停包 0 帧，退出会话 reason={quit_reason}"
        + (f"，退出码 {args.exit_code}" if args.exit_code is not None else "")
    )


if __name__ == "__main__":
    main()
