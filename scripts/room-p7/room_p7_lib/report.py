"""把分析报告字典渲染成简洁的中文文本。默认只展开非 PASS 的检查项，PASS 折成计数。"""
from __future__ import annotations

from . import model as M
from .catalog import SCENARIO_BY_ID

VERDICT_NOTE = {
    "PASS": "计划里的场景全部执行、全部检查通过",
    "FAIL": "至少一项检查失败；安全类失败单列在最前面",
    "INCONCLUSIVE": "没有失败，但有检查证据不足、记录盖不住或时间不可比较，不能当作通过",
    "NOT_RUN": "没有失败也没有判不了的，但计划里有场景没有执行",
}


def _line(prefix, check, verbose):
    status = check["status"]
    if status == "PASS" and not verbose:
        return None
    text = "%s  %s %s" % (prefix, status, check.get("title") or check["id"])
    if check.get("detail"):
        text += "：" + check["detail"]
    if status == "FAIL" and check.get("severity") == "safety":
        text += "  【安全类失败】"
    return text


def render(report, verbose=False):
    out = []
    verdict = report.get("verdict")
    out.append("room-p7 离线分析报告")
    out.append("运行编号 %s｜%s｜工具 %s %s｜生成 %s" % (
        report.get("testRunID"), "合成样本（不计入实体通过统计）" if report.get("synthetic") else "真实运行证据",
        report["tool"]["name"], report["tool"]["version"], report.get("generatedAt")))
    app = report.get("app") or {}
    if app.get("commitSHA"):
        out.append("应用版本 %s｜提交 %s" % (app.get("version"), app.get("commitSHA")))
    out.append("总体判定：%s（退出码 %s）—— %s" % (verdict, report.get("exitCode"), VERDICT_NOTE.get(verdict, "")))
    counts, sc_counts = report.get("counts", {}), report.get("scenarioCounts", {})
    out.append("场景：%d 个——PASS %d｜FAIL %d｜INCONCLUSIVE %d｜NOT_RUN %d；检查项：PASS %d｜FAIL %d｜INCONCLUSIVE %d｜NOT_RUN %d" % (
        sum(sc_counts.values()), sc_counts.get("PASS", 0), sc_counts.get("FAIL", 0), sc_counts.get("INCONCLUSIVE", 0), sc_counts.get("NOT_RUN", 0),
        counts.get("PASS", 0), counts.get("FAIL", 0), counts.get("INCONCLUSIVE", 0), counts.get("NOT_RUN", 0)))

    out.append("")
    out.append("【安全类失败】%d 条" % len(report.get("safetyFailures", [])))
    for item in report.get("safetyFailures", []):
        where = item.get("scenario") or "全局"
        out.append("  - %s｜%s：%s" % (where, item.get("title") or item.get("check"), item.get("detail")))

    out.append("")
    out.append("【全局完整性与对齐】")
    for check in report.get("global", []):
        line = _line("  ", check, verbose)
        if line:
            out.append(line)
    if not verbose:
        passed = [c["id"] for c in report.get("global", []) if c["status"] == "PASS"]
        if passed:
            out.append("  PASS " + "、".join(c.get("title") or c["id"] for c in report.get("global", []) if c["status"] == "PASS"))
    for label, info in sorted((report.get("alignment") or {}).items()):
        if "maxUncertaintyMs" in info:
            out.append("  对齐 %s：锚点 %d 个，来源 %s，最大不确定度 %s ms" % (
                label, info.get("anchors", 0), "/".join(info.get("sources") or []) or "无可核实来源", info["maxUncertaintyMs"]))

    out.append("")
    out.append("【ADR-0030 门禁】（蓝牙原型实机评估线，出处与适用前提照录；对 MSRM v2 以太网 / Wi-Fi 只作参考）")
    for gate in report.get("gates", []):
        out.append("  %s %s %s" % (gate["status"], gate["id"], gate["title"]))
        out.append("      规则：%s" % gate["rule"])
        out.append("      来源：%s｜适用范围：%s%s" % (gate["source"], gate["scope"], "｜提示：" + gate["caveat"] if gate.get("caveat") else ""))
        out.append("      依据场景：%s%s" % ("、".join(gate["scenarios"]) or "无", "｜" + gate["note"] if gate.get("note") else ""))

    out.append("")
    out.append("【实验参数】（ADR-0031 未核定，由计划显式给出）")
    for name, entry in sorted((report.get("params") or {}).items()):
        if isinstance(entry, dict):
            out.append("  %s = %s｜%s｜%s" % (name, entry.get("value"), entry.get("scope") or "实验参数",
                                               "已核定" if entry.get("ratified") else "未核定：" + str(entry.get("source", ""))))

    out.append("")
    out.append("【场景】")
    for sc in report.get("scenarios", []):
        head = "  %s %s%s%s" % (sc["status"], sc["id"], "（负例，预期 FAIL）" if sc.get("negative") else "", "")
        out.append("%s %s%s" % (head, sc.get("title") or "", "｜记录时长 %.1f s" % sc["durationS"] if sc.get("durationS") is not None else ""))
        if sc["status"] == "NOT_RUN":
            out.append("      未执行：%s" % sc.get("notRunReason"))
        for label, problems in sorted((sc.get("missingDevices") or {}).items()):
            out.append("      缺证据 %s：%s" % (label, problems[0] if problems else ""))
        shown = 0
        for check in sc.get("checks", []):
            line = _line("      ", check, verbose)
            if line:
                out.append(line)
                shown += 1
        passed = [c for c in sc.get("checks", []) if c["status"] == "PASS"]
        if passed and not verbose:
            out.append("      PASS %d 项：%s" % (len(passed), "、".join(c.get("title") or c["id"] for c in passed)))
        if sc["status"] == "PASS" and not verbose and not passed:
            out.append("      （没有可核对的检查项）")

    feasibility = report.get("feasibility") or {}
    blocked = feasibility.get("notRunnable") or []
    if blocked:
        out.append("")
        out.append("【硬件不满足、不可执行的场景】")
        for item in blocked:
            out.append("  %s：%s" % (item.get("id"), "；".join(item.get("reasons") or [])))
    out.append("")
    return "\n".join(out)


def checklist(plan, feasibility):
    """六机验证清单（计划阶段的中文摘要）。"""
    out = ["room-p7 六机验证清单｜运行编号 %s" % plan.get("testRunID"), ""]
    out.append("【设备】（匿名编号，不是主机名）")
    for dev in plan.get("devices", []):
        if dev.get("kind", "ds") != "ds":
            out.append("  %s %s" % (dev.get("label"), dev.get("kind")))
            continue
        platform = dev.get("platform") or {}
        out.append("  %s｜%s｜成员号 %s｜蓝牙 %s｜%s %s｜接口 %s" % (
            dev.get("label"), "房主" if dev.get("role") == "host" else "成员", dev.get("memberID"), dev.get("bluetoothRole"),
            platform.get("family"), platform.get("version") or "（待填系统版本）",
            "/".join(k for k in M.LINK_KINDS if (dev.get("interfaces") or {}).get(k))))
    app = plan.get("app") or {}
    out.append("【统一构建】版本 %s｜提交 %s" % (app.get("version"), app.get("commitSHA")))
    window = plan.get("window") or {}
    if window:
        out.append("【计划起止】%s → %s" % (window.get("start") or "（待定）", window.get("end") or "（待定）"))
    out.append("【场景】（按执行顺序）")
    for entry in plan.get("scenarios", []):
        spec = SCENARIO_BY_ID.get(entry.get("id")) or {}
        out.append("  %s %s｜重复 %s 次｜链路 %s%s" % (
            entry.get("id"), spec.get("title") or "", entry.get("repeat", 1),
            "/".join(spec.get("links") or []) or "-", "｜只建清单不执行" if spec.get("checklistOnly") else ""))
    blocked = feasibility.get("notRunnable") or []
    if blocked:
        out.append("【硬件不满足，不可执行】")
        for item in blocked:
            out.append("  %s：%s" % (item.get("id"), "；".join(item.get("reasons") or [])))
    out.append("")
    return "\n".join(out)
