"""命令行入口。子命令与退出码见 docs/room-p7-field-manual.md。

退出码：0 通过 / 成功；1 有失败或导入被拒；2 没法分析（计划、路径或证据目录本身不可用）；3 判不了或有场景没执行。
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys

from . import TOOL_NAME, TOOL_VERSION
from . import model as M
from .analyze import analyze
from .bundle import Bundle, default_devices, device_import_problems, new_plan, params_block, write_plan
from .catalog import GATES, SCENARIOS, SCENARIO_BY_ID, feasibility
from .pipeline import build_bundle, planned_entries, synthesize
from .report import checklist, render

def _fatal(message):
    sys.stderr.write("room-p7：%s\n" % message)
    return 2


def _parse_scenarios(text):
    """场景选择：all / A-D / A / A01,D02 / A-D,E05，按矩阵顺序返回编号列表；默认 A–D 全部。"""
    text = (text or "A-D").replace(" ", "")
    if text in ("all", "*"):
        return [sc["id"] for sc in SCENARIOS]
    groups, ids = set(), []
    for part in text.split(","):
        if not part:
            continue
        if len(part) == 3 and part[1] == "-":
            groups.update(chr(c) for c in range(ord(part[0]), ord(part[2]) + 1))
        elif len(part) == 1:
            groups.add(part)
        elif part in SCENARIO_BY_ID:
            ids.append(part)
        else:
            raise SystemExit(_fatal("场景编号不在矩阵里：%s（用 catalog 查看）" % part))
    unknown = [g for g in groups if g not in "ABCDE"]
    if unknown:
        raise SystemExit(_fatal("场景组不在矩阵里：%s" % "、".join(unknown)))
    return [sc["id"] for sc in SCENARIOS if sc["group"] in groups or sc["id"] in ids]


def _load_json(path, what):
    try:
        data, _text = M.read_json(path)
    except (OSError, ValueError) as exc:
        raise SystemExit(_fatal("%s 读不出来：%s" % (what, exc)))
    return data


def _write_outputs(report, bundle_dir, json_path, text_path, verbose):
    text = render(report, verbose=verbose)
    M.write_text(os.path.join(bundle_dir, "report.txt"), text + "\n")
    M.write_text(os.path.join(bundle_dir, "report.json"), M.dump_json(report) + "\n")
    if json_path:
        M.write_text(json_path, M.dump_json(report) + "\n")
    if text_path:
        M.write_text(text_path, text + "\n")
    return text


# ---- 子命令 ----
def cmd_catalog(args):
    if args.json:
        sys.stdout.write(json.dumps({"scenarios": SCENARIOS, "gates": GATES, "params": params_block()}, ensure_ascii=False, indent=1) + "\n")
        return 0
    out = ["场景矩阵（scenarioSet adr0031-p7-v1）"]
    for sc in SCENARIOS:
        out.append("  %s %s｜链路 %s｜%d 局｜检查 %d 项｜门禁 %s%s%s" % (
            sc["id"], sc["title"], "/".join(sc["links"]), sc["matches"], len(sc["checks"]), "/".join(sc["gates"]) or "-",
            "｜负例，必须判 FAIL" if sc.get("negative") else "", "｜本轮只建清单" if sc.get("checklistOnly") else ""))
        out.append("      " + "、".join(sc["checks"]))
    out.append("")
    out.append("ADR-0030 门禁（蓝牙原型实机评估线，原前提照录）")
    for gate in GATES:
        out.append("  %s %s：%s（%s；适用范围 %s）" % (gate["id"], gate["title"], gate["rule"], gate["source"], gate["scope"]))
    out.append("")
    sys.stdout.write("\n".join(out) + "\n")
    return 0


def cmd_plan(args):
    run_id = args.run_id.strip()
    if not run_id:
        return _fatal("必须给运行编号 --run-id（例如 p7-2026-12-28-01）")
    overrides = {}
    alignment = None
    if args.params:
        data = _load_json(args.params, "参数文件")
        if not isinstance(data, dict):
            return _fatal("参数文件必须是一个 JSON 对象")
        overrides = {k: v for k, v in data.items() if k != "alignment"}
        alignment = data.get("alignment")
    from .catalog import DEFAULT_PARAMS
    unknown = [k for k in overrides if k not in DEFAULT_PARAMS]
    if unknown:
        return _fatal("不认识的实验参数：%s（用 catalog 查看）" % "、".join(unknown))
    if args.devices:
        spec = _load_json(args.devices, "设备清单")
        templates = default_devices(spec.get("bluetoothDirection", "A") if isinstance(spec, dict) else "A")
        devices = []
        for index, item in enumerate(spec.get("devices", []) if isinstance(spec, dict) else []):
            if index >= 6 or not isinstance(item, dict) or item.get("label") != templates[index]["label"]:
                return _fatal("设备清单必须按 D1（房主）到 D6 的顺序列满六台，编号 D1–D6")
            dev = templates[index]
            dev["platform"] = item.get("platform") or dev["platform"]
            if item.get("interfaces"):
                dev["interfaces"] = {k: bool((item.get("interfaces") or {}).get(k)) for k in M.LINK_KINDS}
                if not dev["interfaces"]["bluetooth"]:
                    dev["bluetoothRole"] = "none"
            devices.append(dev)
        if len(devices) != 6:
            return _fatal("设备清单必须正好六台（D1–D6）")
    else:
        devices = default_devices("A")
    scenario_ids = _parse_scenarios(args.scenarios)
    entries = planned_entries(scenario_ids, repeats=args.repeat, seed=args.seed)
    app = {"version": args.app_version, "commitSHA": args.commit_sha}
    plan = new_plan(run_id, entries, devices, params_block(overrides), alignment=alignment, synthetic=args.synthetic, seed=args.seed, app=app)
    window = {k: v for k, v in (("start", args.start), ("end", args.end)) if v}
    if window:
        plan["window"] = window  # 计划的起止时间（现场填，ISO 8601，例如 2026-12-29T09:00）
    problems = M.validate_plan(plan)
    if problems:
        sys.stderr.write("计划不成立：\n  " + "\n  ".join(problems) + "\n")
        return 1
    os.makedirs(args.out, exist_ok=True)
    if os.path.exists(os.path.join(args.out, "plan.json")) and not args.force:
        return _fatal("%s 里已经有 plan.json；要覆盖请加 --force" % args.out)
    write_plan(args.out, plan)
    sys.stdout.write(checklist(plan, feasibility(plan)))
    sys.stdout.write("计划已写入 %s/plan.json。下一步：每台电脑导出证据后执行 import，再 analyze。\n" % args.out)
    return 0


def cmd_validate(args):
    plan_path = os.path.join(args.bundle, "plan.json")
    if not os.path.isfile(plan_path):
        return _fatal("%s 里没有 plan.json" % args.bundle)
    try:
        plan = M.load_plan(plan_path)
    except M.Fatal as exc:
        return _fatal(str(exc))
    problems = M.validate_plan(plan)
    checked = 0
    for item in args.device or []:
        label, _sep, export_dir = item.partition("=")
        found, _count = device_import_problems(plan, export_dir, label.strip())
        checked += 1
        problems += ["设备 %s（%s）：%s" % (label.strip(), export_dir, p) for p in found]
    if problems:
        sys.stderr.write("核对不通过：\n  " + "\n  ".join(problems) + "\n")
        return 1
    extra = "，%d 份设备导出可以导入" % checked if checked else ""
    sys.stdout.write("计划成立：六台设备、统一构建 %s（%s）、%d 个场景、实验参数齐全%s\n" % (
        plan["app"]["version"], plan["app"]["commitSHA"][:12], len(plan["scenarios"]), extra))
    return 0


def cmd_import(args):
    plan_path = os.path.join(args.bundle, "plan.json")
    if not os.path.isfile(plan_path):
        return _fatal("%s 里没有 plan.json，先执行 plan" % args.bundle)
    try:
        plan = M.load_plan(plan_path)
    except M.Fatal as exc:
        return _fatal(str(exc))
    problems = M.validate_plan(plan)
    if problems:
        return _fatal("计划不成立：" + "；".join(problems))
    exports = {}
    for item in args.device or []:
        label, _sep, export_dir = item.partition("=")
        if not export_dir:
            return _fatal("--device 要写成 编号=导出目录，例如 --device D3=/path/to/D3")
        exports[label.strip()] = export_dir
    rejected = build_bundle(args.bundle, plan, exports, prober_dir=args.prober)
    for item in rejected:
        sys.stderr.write("拒绝导入 %s：\n  %s\n" % (item["device"], "\n  ".join(item["problems"])))
    imported = [k for k in exports if k not in {r["device"] for r in rejected}]
    sys.stdout.write("已导入 %d 台（%s）%s，清单 manifest.json 已更新。\n" % (
        len(imported), "、".join(sorted(imported)) or "无", "与探针机记录" if args.prober and M.PROBER_LABEL not in {r["device"] for r in rejected} else ""))
    return 1 if rejected else 0


def _analyze_to(args, bundle_dir):
    try:
        report = analyze(bundle_dir, deterministic=args.deterministic)
    except M.Fatal as exc:
        return _fatal(str(exc)), None
    _write_outputs(report, bundle_dir, args.json, args.text, args.verbose)
    return report["exitCode"], report


def cmd_analyze(args):
    if not os.path.isdir(args.bundle):
        return _fatal("证据目录不存在：%s" % args.bundle)
    code, report = _analyze_to(args, args.bundle)
    if report is None:
        return code
    if not args.quiet:
        sys.stdout.write(render(report, verbose=args.verbose) + "\n")
    else:
        sys.stdout.write("总体判定：%s（退出码 %d）%s\n" % (report["verdict"], report["exitCode"], args.bundle))
    return code


def cmd_verify(args):
    if not os.path.isdir(args.bundle):
        return _fatal("证据目录不存在：%s" % args.bundle)
    try:
        bundle = Bundle(args.bundle)
    except M.Fatal as exc:
        return _fatal(str(exc))
    from .analyze import global_checks
    checks = global_checks(bundle)
    bad = [c for c in checks if c.status == "FAIL"]
    for c in bad:
        sys.stderr.write("FAIL %s：%s\n" % (c.id, c.detail))
    for c in checks:
        if c.status != "FAIL":
            sys.stdout.write("%s %s\n" % (c.status, c.id))
    # 原始记录与报告的核对：已经有的 report.json 记着它算出来时的清单摘要，与现在这份证据对不上就是过期报告
    cid = "report.consistent"
    report_path = os.path.join(args.bundle, "report.json")
    if not os.path.isfile(report_path):
        sys.stdout.write("NOT_RUN %s 没有报告文件，只核对了证据\n" % cid)
        return 1 if bad else 0
    try:
        recorded = (M.read_json(report_path)[0].get("input") or {}).get("manifestSHA256")
        current = M.sha256_file(os.path.join(args.bundle, "manifest.json")) if os.path.isfile(os.path.join(args.bundle, "manifest.json")) else None
    except (M.Fatal, OSError, ValueError, AttributeError) as exc:
        recorded, current = "读不出报告：%s" % exc, None
    if recorded is None or recorded != current:
        sys.stderr.write("FAIL %s：report.json 不是由当前这份证据算出来的（清单摘要对不上），重新 analyze\n" % cid)
        return 1
    sys.stdout.write("PASS %s 报告与当前证据的清单摘要一致\n" % cid)
    return 1 if bad else 0


def cmd_synthesize(args):
    ids = _parse_scenarios(args.scenarios)
    not_run = [sc["id"] for sc in SCENARIOS if sc["group"] == "E"] if args.with_e else []
    if args.scenarios.strip() in ("all", "*"):
        ids, not_run = [i for i in ids if i not in not_run], not_run
    bundle_dir, executed, rejected = synthesize(args.out, args.run_id, ids, seed=args.seed, not_run=not_run,
                                                a05_matches=args.a05_matches, overrides=_load_json(args.params, "参数文件") if args.params else None)
    sys.stdout.write("合成样本已生成：%s（%d 个场景执行，%d 个只登记）%s\n" % (
        bundle_dir, sum(1 for e in executed if e.get("run")), len(not_run),
        "；导入被拒：%s" % rejected if rejected else ""))
    sys.stdout.write("合成样本一律标 synthetic，不进真实实体通过统计。分析：room_p7.py analyze %s\n" % bundle_dir)
    return 1 if rejected else 0


def cmd_demo(args):
    """三份示例报告：通过、失败、证据不足。全部是合成样本。"""
    cases = [("pass", ["A01", "A04", "B09", "C01", "D01"]), ("fail", ["A04", "D09"]), ("inconclusive", ["C06", "B11"])]
    base = os.path.abspath(args.out)
    summary = []
    for name, ids in cases:
        work = os.path.join(base, name)
        if os.path.exists(work):
            shutil.rmtree(work)
        bundle_dir, _executed, _rejected = synthesize(work, "demo-%s" % name, ids, seed=args.seed, a05_matches=args.a05_matches)
        report = analyze(bundle_dir, deterministic=True)
        text = _write_outputs(report, bundle_dir, None, None, False)
        summary.append((name, report["verdict"], report["exitCode"], bundle_dir))
        if args.print_reports:
            sys.stdout.write(text + "\n")
    sys.stdout.write("示例报告（全部是合成样本）：\n")
    for name, verdict, code, path in summary:
        sys.stdout.write("  %-12s %-12s（退出码 %d）  %s/report.txt\n" % (name, verdict, code, path))
    return 0


def cmd_selftest(args):
    from .selftest import run_selftest
    ok = run_selftest(work_dir=args.work_dir, keep=args.keep, verbose=args.verbose)
    return 0 if ok else 1


# ---- 参数 ----
def build_parser():
    parser = argparse.ArgumentParser(prog="room_p7.py", description="%s %s：ADR-0031 P7 六机联机验证的证据工具（计划 / 导入 / 离线分析）" % (TOOL_NAME, TOOL_VERSION))
    sub = parser.add_subparsers(dest="command", metavar="子命令")
    sub.required = True

    p = sub.add_parser("catalog", help="列出场景矩阵、门禁与实验参数")
    p.add_argument("--json", action="store_true", help="以 JSON 输出")
    p.set_defaults(fn=cmd_catalog)

    p = sub.add_parser("plan", help="创建六机验证计划（证据目录里的 plan.json）")
    p.add_argument("--out", required=True, help="证据目录")
    p.add_argument("--run-id", required=True, help="本次运行标识，例如 p7-2026-12-28-01")
    p.add_argument("--app-version", required=True, help="统一的应用构建版本")
    p.add_argument("--commit-sha", required=True, help="统一的完整 40 位提交 SHA")
    p.add_argument("--scenarios", default="", help="all、A-D、A 或 A01,D02、A-D,E05 这样的组合（默认 A–D 全部）")
    p.add_argument("--repeat", type=int, default=1, help="每个场景重复次数")
    p.add_argument("--seed", type=int, default=1, help="测试种子（写进计划，用于失败复现）")
    p.add_argument("--devices", help="六台电脑清单 JSON（platform / interfaces / bluetoothDirection）")
    p.add_argument("--params", help="实验参数覆盖 JSON（只改 value，来源照写）")
    p.add_argument("--force", action="store_true", help="覆盖已有的 plan.json")
    p.add_argument("--synthetic", action="store_true", help="演练用：计划标成合成样本，只接受同样标 synthetic 的导出")
    p.add_argument("--start", help="计划开始时间（ISO 8601）")
    p.add_argument("--end", help="计划结束时间（ISO 8601）")
    p.set_defaults(fn=cmd_plan)

    p = sub.add_parser("validate", help="核对计划；可附带核对设备导出能不能导入")
    p.add_argument("bundle", help="证据目录")
    p.add_argument("--device", action="append", default=[], help="编号=导出目录，可重复")
    p.set_defaults(fn=cmd_validate)

    p = sub.add_parser("import", help="导入各台设备的证据导出并生成清单")
    p.add_argument("bundle", help="证据目录")
    p.add_argument("--device", action="append", default=[], required=True, help="编号=导出目录，可重复")
    p.add_argument("--prober", help="探针机导出目录（可选）")
    p.set_defaults(fn=cmd_import)

    p = sub.add_parser("analyze", help="离线分析，写 report.json / report.txt，退出码即总体判定")
    p.add_argument("bundle", help="证据目录")
    p.add_argument("--json", help="另存 JSON 报告到指定路径")
    p.add_argument("--text", help="另存文本报告到指定路径")
    p.add_argument("--deterministic", action="store_true", help="报告时间戳固定（便于复跑比对）")
    p.add_argument("--verbose", action="store_true", help="文本报告展开全部 PASS 项")
    p.add_argument("--quiet", action="store_true", help="只打印总体判定")
    p.set_defaults(fn=cmd_analyze)

    p = sub.add_parser("verify", help="只核对证据完整性（清单、采集端凭据、序号、身份、隐私），不做场景分析")
    p.add_argument("bundle", help="证据目录")
    p.set_defaults(fn=cmd_verify)

    p = sub.add_parser("synthesize", help="用内置仿真生成一套合成样本（标 synthetic，供演练与自检）")
    p.add_argument("--out", required=True, help="工作目录（证据目录在其下 bundle/）")
    p.add_argument("--run-id", default="synthetic-1")
    p.add_argument("--scenarios", default="")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--a05-matches", type=int, default=20)
    p.add_argument("--with-e", action="store_true", help="把 E 类（真实设备）场景登记为未执行")
    p.add_argument("--params", help="实验参数覆盖 JSON")
    p.set_defaults(fn=cmd_synthesize)

    p = sub.add_parser("demo", help="生成通过 / 失败 / 证据不足三份示例报告")
    p.add_argument("--out", required=True)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--a05-matches", type=int, default=3)
    p.add_argument("--print-reports", action="store_true")
    p.set_defaults(fn=cmd_demo)

    p = sub.add_parser("selftest", help="离线回归：固定种子合成样本 + 负例 + 数值对照")
    p.add_argument("--work-dir", help="自检工作目录（默认临时目录）")
    p.add_argument("--keep", action="store_true", help="保留工作目录")
    p.add_argument("--verbose", action="store_true")
    p.set_defaults(fn=cmd_selftest)
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.fn(args)
