#!/usr/bin/env python3
"""校验打包版 E2E 产出的使能诊断记录（.mssession，JSON Lines；ADR-0011）。

用法：check-session-log.py <记录文件>

通过：打印一行摘要，退出 0。不通过：打印原因，退出 1。
E2E 探针让应用连上本机模拟器后自动使能 3 秒再自动失能，所以这里只接受
「操作员失能收尾、使能约 3 秒、没有发送失败、没有断链」的记录。
"""
import json
import sys


def fail(message):
    print(message)
    sys.exit(1)


def main(path):
    try:
        with open(path, encoding="utf-8") as handle:
            rows = [json.loads(line) for line in handle if line.strip()]
    except (OSError, ValueError) as error:
        fail(f"记录读不出来或不是合法 JSON Lines：{error}")

    if not rows or rows[0].get("type") != "begin":
        fail("首行不是 begin")
    if rows[-1].get("type") != "end":
        fail("末行不是 end：记录没有收尾")
    begin, end = rows[0], rows[-1]
    if begin.get("format") != 1:
        fail(f"format 版本不是 1（{begin.get('format')}）")
    if begin.get("simulator") is not True:
        fail("begin 没有标明是模拟器：探针只应在本机回环连接上触发")
    if end.get("reason") != "operatorDisable":
        disabled_row = next((row for row in rows if row.get("type") == "disabled"), {})
        s = end.get("summary") or {}
        fail(
            f"结束原因应为 operatorDisable（探针到点自动失能），实际 {end.get('reason')}"
            f"（end.detail={end.get('detail')!r}，disabled.detail={disabled_row.get('detail')!r}，"
            f"enabledMs={s.get('enabledMs')}ms，enabledTicks={s.get('enabledTicks')}，"
            f"sendFailures={s.get('sendFailures')}，linkLostWhileEnabled={s.get('linkLostWhileEnabled')}）"
        )
    if not any(row.get("type") == "disabled" for row in rows):
        fail("缺少 disabled 行")
    if not any(row.get("type") == "ticks" for row in rows):
        fail("缺少 ticks 行：收发时序没有记到")

    summary = end.get("summary") or {}
    enabled_ms = summary.get("enabledMs", 0)
    if not 2000 <= enabled_ms <= 8000:
        fail(f"使能时长应约 3000ms，实际 {enabled_ms}ms")
    ticks = summary.get("enabledTicks", 0)
    if ticks < 24:
        fail(f"使能期间 tick 太少：{ticks}（3 秒按 8Hz 下限应 ≥ 24）")
    if summary.get("sendFailures") != 0:
        fail(f"回环上有发送失败的 tick：{summary.get('sendFailures')}")
    if summary.get("linkLostWhileEnabled") != 0:
        fail(f"使能期间出现断链：{summary.get('linkLostWhileEnabled')}")
    if summary.get("uncleanExit") is not False:
        fail("summary 没有标明非异常退出")

    print(f"使能 {enabled_ms}ms、{ticks} 拍、{len(rows)} 行；发送失败 0、断链 0；以 operatorDisable 收尾")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        fail("用法：check-session-log.py <记录文件>")
    main(sys.argv[1])
