"""离线分析编排：全局完整性 → 时间对齐 → 按场景逐项检查 → 门禁 → 总体判定。

总体判定取最坏者：FAIL > INCONCLUSIVE > NOT_RUN > PASS。
  FAIL          任一检查失败（安全类失败单列，优先级最高）
  INCONCLUSIVE  没有失败，但有检查证据不足 / 时间不可比较 / 记录盖不住
  NOT_RUN       没有失败也没有判不了的，但计划里有场景没执行（或一条都没执行）
  PASS          计划里的场景全部执行，全部检查通过
退出码：PASS 0，FAIL 1，没法分析 2，INCONCLUSIVE / NOT_RUN 3。
"""
from __future__ import annotations

import os

from . import TOOL_NAME, TOOL_VERSION
from . import checks_match as CM
from . import checks_safety as CS
from . import model as M
from .bundle import SYNTHETIC_STAMP, Bundle
from .catalog import GATES, SCENARIO_BY_ID, feasibility
from .checks_base import (FAIL, INCONCLUSIVE, NOT_RUN, PASS, Check, Ctx, Scenario, scenario_status, worst, check_evidence_coverage,
                          check_evidence_members, check_link_all_lost, check_link_continue, check_link_established,
                          check_link_faults, check_room_ready_ops, check_room_rejoin, check_room_session,
                          check_room_station_ops, check_room_unassigned, _join)
from .checks_base import CHECK_TITLES

# 每个场景都先过这两项：证据站不站得住，再谈别的
BASE_CHECKS = ("evidence.coverage", "evidence.members")
# 不分场景的全局检查：完整性 → 整份记录的安全扫描 → 计划外的场景标记 → 场景标记边界 → 时间对齐
GLOBAL_CHECKS = ("integrity.manifest", "integrity.device", "integrity.sequence", "integrity.identity", "integrity.privacy",
                 "safety.wholeRecord", "evidence.unplanned", "evidence.boundaries", "alignment.devices")

CHECKS = {
    "evidence.coverage": check_evidence_coverage, "evidence.members": check_evidence_members,
    "room.session": check_room_session, "room.unassigned": check_room_unassigned, "room.stationOps": check_room_station_ops,
    "room.readyOps": check_room_ready_ops, "room.rejoin": check_room_rejoin,
    "link.established": check_link_established, "link.faults": check_link_faults,
    "link.continueOnHealthy": check_link_continue, "link.allLostDisable": check_link_all_lost,
    "match.timeline": CM.check_match_timeline,
    "sync.start": lambda ctx, sc: CM.check_sync(ctx, sc, "start"),
    "sync.transition": lambda ctx, sc: CM.check_sync(ctx, sc, "transition"),
    "sync.teleop": lambda ctx, sc: CM.check_sync(ctx, sc, "teleop"),
    "sync.end": lambda ctx, sc: CM.check_sync(ctx, sc, "end"),
    "endurance.duration": lambda ctx, sc: CM.check_endurance(ctx, sc, "duration"),
    "endurance.matches": lambda ctx, sc: CM.check_endurance(ctx, sc, "matches"),
    "endurance.frameCorruption": lambda ctx, sc: CM.check_endurance(ctx, sc, "frameCorruption"),
    "reliability.duplicates": CM.check_reliability_duplicates, "reliability.late": CM.check_reliability_late,
    "reliability.order": CM.check_reliability_order, "reliability.stale": CM.check_reliability_stale,
    "reliability.oldAttachment": CM.check_reliability_old_attachment, "reliability.hostCrash": CM.check_reliability_host_crash,
    "reliability.partition": CM.check_reliability_partition, "reliability.noAutoResume": CM.check_reliability_no_auto_resume,
    "reliability.rejoinReplay": CM.check_reliability_rejoin_replay,
    "estop.localStop": CS.check_estop_local_stop, "estop.originOrder": CS.check_estop_origin_order,
    "estop.relayOrder": CS.check_estop_relay_order, "estop.remoteLatch": CS.check_estop_remote_latch,
    "estop.propagationE2E": CS.check_estop_propagation_e2e, "estop.noRemoteReset": CS.check_estop_no_remote_reset,
    "estop.estopInvariant": CS.check_estop_invariant, "estop.staleCopyNoRelatch": CS.check_estop_stale_copy_no_relatch,
    "estop.semantics": CS.check_estop_semantics,
    "safety.countdownZeroEnable": CS.check_safety_countdown_zero_enable, "safety.noIllegalEnable": CS.check_safety_no_illegal_enable,
    "heartbeat.freshness": CS.check_heartbeat_freshness, "state.consistency": CS.check_state_consistency,
    "discovery.p95": CS.check_discovery_p95, "unicast.leak": CS.check_unicast_leak,
    "wifi.coexist": CS.check_wifi_coexist, "robot.watchdog": CS.check_robot_watchdog,
}


def _result(cid, fails, unsure, ok, metrics=None):
    if fails:
        return [Check(cid, FAIL, "；".join(str(x) for x in fails[:6]), metrics=metrics)]
    if unsure:
        return [Check(cid, INCONCLUSIVE, "；".join(str(x) for x in unsure[:6]), metrics=metrics)]
    return [Check(cid, PASS, ok, metrics=metrics)]


# ---- 全局 ----
def global_checks(bundle):
    out = []
    out += _result("integrity.manifest", bundle.manifest_problems, [], "清单登记的每个文件都在、大小与 SHA-256 都对得上")
    device_fails, device_unsure = [], []
    for label, dev in sorted(bundle.devices.items()):
        items = [p["detail"] for p in dev.problems if p["file"] == "integrity.json"]
        if label in bundle.absent and not dev.events:
            device_unsure.append("%s 没有导入证据" % label)
        elif items:
            device_fails.extend(items)
        elif dev.integrity is None:
            device_unsure.append("%s 读不到完整性凭据" % label)
    out += _result("integrity.device", device_fails, device_unsure, "六台的采集端完整性凭据（SHA-256、行数、首末序号、截断与时钟异常标记）都与记录一致")
    seq_fails, seq_unsure = [], []
    for label, dev in sorted(bundle.devices.items()):
        bad = [p["detail"] for p in dev.problems if p["file"] == "events.jsonl" and p["rule"] not in ("privacy", "missing")]
        if bad:
            seq_fails.extend(bad)
        if dev.unknown_events:
            seq_unsure.append("%s 有 %d 条未知类型事件（未参与判定）" % (label, dev.unknown_events))
    out += _result("integrity.sequence", seq_fails, seq_unsure, "每台的 seq 连续、时间戳单调不减、每行都是合法且字段齐全的事件")
    out += _result("integrity.identity", bundle.identity_problems, [], "六台设备的运行编号、编号、角色、成员号、平台、构建版本与提交 SHA 都与计划一致")
    out += _result("integrity.privacy", bundle.privacy_problems, [], "证据里没有凭证、真实机器标识、个人路径、地址之类的隐私内容")
    return out


def alignment_checks(ctx, bundle):
    fails, unsure, metrics = [], [], {}
    limit = float(ctx.settings.get("maxUncertaintyMs", 20)) * 1e6
    for label in ctx.labels:
        dev = ctx.usable.get(label)
        align = ctx.aligns.get(label)
        if dev is None or align is None or not align.verifiable:
            unsure.append("%s：%s" % (label, (ctx.align_notes.get(label) or ["没有可核实的时间对齐证据"])[0]))
            continue
        points = [e["t"] for e in dev.events if e["type"] == "scenario"]
        worst_u = max((align.uncertainty(t) or limit + 1) for t in (points or [dev.events[0]["t"]]))
        summary = align.summary()
        summary["maxUncertaintyMs"] = M.ms(worst_u)
        metrics[label] = summary
        if align.anomalies:
            unsure.append("%s 的对齐证据里有 %d 处相邻采样矛盾（时钟异常），空档里的事件不做跨机比较" % (label, len(align.anomalies)))
        elif worst_u > limit:
            unsure.append("%s 的对齐不确定度最高 %.3f ms，超过计划上限 %s ms" % (label, worst_u / 1e6, ctx.settings.get("maxUncertaintyMs")))
    return _result("alignment.devices", fails, unsure, "六台都有可核实的时间对齐，不确定度都在计划上限以内；跨机比较按区间进行", metrics=metrics)


def completeness_checks(ctx, plan):
    """原始记录与报告的完整性核对：证据里的每个场景标记都要在报告里有着落。
    分析只按计划里的场景与实例范围逐个做：计划外的场景（现场多跑了、编号写错了）和超出计划 repeats
    的额外实例（例如 repeats=1 却出现 #2）不核对就会被悄悄跳过，或靠多跑 / 错号拿到 PASS。"""
    cid = "evidence.unplanned"
    planned = {}
    for entry in plan.get("scenarios", []):
        if not isinstance(entry, dict):
            continue
        scenario_id = entry.get("id")
        repeat = entry.get("repeats")
        if scenario_id is not None:
            planned[scenario_id] = repeat if isinstance(repeat, int) and repeat >= 1 else 1
    seen, beyond, marks = {}, set(), 0
    for label, dev in ctx.usable.items():
        for e in dev.events:
            if e["type"] != "scenario":
                continue
            marks += 1
            scenario_id, instance = e.get("id"), e.get("instance")
            repeat = planned.get(scenario_id)
            if repeat is None:
                why = "计划里没有这个场景"
            elif not (1 <= instance <= repeat):
                why = "计划只登记 repeats=%d，允许的实例号是 1..%d" % (repeat, repeat)
                beyond.add((scenario_id, instance))
            else:
                continue
            item = seen.setdefault((scenario_id, instance), {"labels": [], "why": why})
            item["labels"].append(label)
    if not marks:
        return [Check(cid, NOT_RUN, "证据里没有场景标记，没有可核对的")]
    order = sorted(seen, key=lambda k: (str(k[0]), k[1] or 0))
    if order:
        items = []
        for scenario_id, instance in order:
            labels = "、".join(sorted(set(seen[(scenario_id, instance)]["labels"])))
            if (scenario_id, instance) in beyond:
                items.append("%s#%s（%s；%s）" % (scenario_id, instance, labels, seen[(scenario_id, instance)]["why"]))
            else:
                items.append("%s#%s（%s）" % (scenario_id, instance, labels))
        detail = "证据里有计划之外的场景标记，报告没有分析它们：" + _join(items) + "。把它们写进计划或改正标记后再分析"
        metrics = {"unplanned": ["%s#%s" % key for key in order]}
        if beyond:
            detail += " 超出计划 repeats 的实例不得当作合法执行。"
            metrics["beyondRepeats"] = ["%s#%s" % key for key in sorted(beyond, key=lambda k: (str(k[0]), k[1] or 0))]
        return [Check(cid, INCONCLUSIVE, detail, metrics=metrics)]
    return [Check(cid, PASS, "证据里的 %d 个场景标记都在计划里，没有哪一段记录被悄悄跳过" % marks)]


def check_evidence_boundaries(ctx):
    """逐台核对场景标记流：begin/end 成对、唯一、不嵌套不交错、没有未闭合，且干净的设备之间顺序一致。"""
    cid = "evidence.boundaries"
    audit = ctx.mark_audit()
    grouped = {}
    raw_count = 0
    for label in sorted(audit["streams"]):
        for item in audit["streams"][label].problems:
            raw_count += 1
            key = (label, item["id"], item["instance"])
            grouped.setdefault(key, []).append(item)
    entries = []
    for (label, sid, inst), items in grouped.items():
        items.sort(key=lambda item: item["seq"])
        entries.append((label, items[0]["seq"], "%s %s#%s %s" % (label, sid, inst, "，".join(item["detail"] for item in items))))
    entries.sort(key=lambda entry: (entry[0], entry[1]))
    details = [entry[2] for entry in entries] + [audit["disagree"][label]["detail"] for label in sorted(audit["disagree"])]
    marks = sum(len(stream.sequence) for stream in audit["streams"].values())
    if not marks:
        return [Check(cid, NOT_RUN, "证据里没有场景标记，没有可核对的")]
    if details:
        metrics = {"marks": marks, "problems": raw_count,
                   "disagree": {label: audit["disagree"][label]["at"] for label in sorted(audit["disagree"])}}
        return [Check(cid, INCONCLUSIVE, _join(details), metrics=metrics)]
    return [Check(cid, PASS, "%d 个场景标记逐台成对、唯一、按顺序闭合，六台一致" % marks, metrics={"marks": marks})]


# ---- 场景 ----
def _slices(ctx, scenario_id, instance):
    """按场景编号与实例号切出每台设备的事件片段。返回 (slices, windows, seen, issues)。
    只切成对且唯一的干净标记（按序号切，不按时间切）；边界有问题或标记顺序在分歧点之后不可信的设备放进 issues。"""
    audit = ctx.mark_audit()
    key = (scenario_id, instance)
    slices, windows, seen, issues = {}, {}, [], {}
    for label in sorted(audit["streams"]):
        stream = audit["streams"][label]
        events = ctx.usable[label].events
        if label in audit["disagree"]:
            at = audit["disagree"][label]["at"]
            begin_pos = next((i for i, item in enumerate(stream.sequence) if item[0] == key[0] and item[1] == key[1]
                              and item[2] == "begin"), None)
            if begin_pos is None or at <= begin_pos:
                issues[label] = [audit["disagree"][label]["detail"]]
                continue
        if key in stream.pairs:
            begin_i, end_i, _pos = stream.pairs[key]
            piece = events[begin_i:end_i + 1]
            slices[label] = piece
            windows[label] = (piece[0]["t"], piece[-1]["t"], True)
            seen.append(label)
        elif stream.issues(key):
            issues[label] = stream.issues(key)
    return slices, windows, seen, issues


def run_scenario(ctx, entry, instance):
    scenario_id = entry.get("id")
    spec = SCENARIO_BY_ID.get(scenario_id, {})
    slices, windows, seen, issues = _slices(ctx, scenario_id, instance)
    sc = Scenario(ctx, entry, instance, slices, windows, full={label: dev.events for label, dev in ctx.usable.items()}, issues=issues)
    checks = []
    for cid in BASE_CHECKS:
        checks += CHECKS[cid](ctx, sc)
    for cid in list(spec.get("checks", [])):
        fn = CHECKS.get(cid)
        checks += fn(ctx, sc) if fn else [Check(cid, NOT_RUN, "矩阵里登记了这项检查，但分析器没有对应实现")]
    safety = [{"check": c.id, "title": CHECK_TITLES.get(c.id, c.id), "detail": c.detail} for c in checks if c.status == FAIL and c.severity == "safety"]
    span = windows.get(sc.ctx.host) or next((w for w in windows.values() if w[1] is not None), None)
    return {"id": scenario_id, "title": spec.get("title", scenario_id), "group": spec.get("group", "?"), "instance": instance,
            "durationS": round((span[1] - span[0]) / 1e9, 1) if span and span[1] is not None else None,
            "status": scenario_status([c.status for c in checks]), "negative": bool(spec.get("negative")),
            "notRunChecks": [c.id for c in checks if c.status == NOT_RUN], "devicesWithEvidence": sorted(seen),
            "missingDevices": sc.missing(), "safetyFailures": safety, "checks": [c.to_json() for c in checks]}


def _gate_statuses(results):
    out = []
    for gate in GATES:
        item = dict(gate)
        contributors = [r for r in results if gate["id"] in SCENARIO_BY_ID.get(r["id"], {}).get("gates", [])]
        item["scenarios"] = ["%s#%s" % (r["id"], r["instance"]) for r in contributors]
        if gate["id"] == "G0030-7":
            item["status"] = NOT_RUN
            item["note"] = "许可证与免 root 不由本工具从证据判定"
        else:
            item["status"] = worst([r["status"] for r in contributors]) if contributors else NOT_RUN
        out.append(item)
    return out


def analyze(bundle_dir, deterministic=False):
    """分析一个证据目录，返回报告字典（不含 generatedAt 以外的任何本机路径）。"""
    bundle = Bundle(bundle_dir)
    plan = bundle.plan
    ctx = Ctx(bundle)
    import datetime
    generated = SYNTHETIC_STAMP if deterministic else datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    results = []
    for entry in plan.get("scenarios", []):
        if not isinstance(entry, dict):
            continue
        scenario_id = entry.get("id")
        spec = SCENARIO_BY_ID.get(scenario_id, {})
        repeat = entry["repeats"] if isinstance(entry.get("repeats"), int) and entry["repeats"] >= 1 else 1
        instances = set()
        for label, dev in ctx.usable.items():
            instances |= {e["instance"] for e in dev.events if e["type"] == "scenario" and e.get("id") == scenario_id}
        if entry.get("run") is False:
            reason = entry.get("reason") or (spec.get("checklistOnly") and "本轮只建清单，不执行真实设备场景") or "计划登记为未执行"
            results.append({"id": scenario_id, "title": spec.get("title", scenario_id), "group": spec.get("group", "?"),
                            "instance": entry.get("instance", 1), "status": NOT_RUN, "negative": bool(spec.get("negative")),
                            "notRunReason": reason, "safetyFailures": [], "checks": []})
            continue
        planned = sorted(set(instances) | set(range(1, repeat + 1)))
        for instance in planned:
            if instance in instances:
                result = run_scenario(ctx, entry, instance)
                if not (1 <= instance <= repeat):
                    # 超计划实例仍按证据切片核对以便报告暴露问题，但绝不能被当作合法执行：
                    # 标成计划外实例并记 INCONCLUSIVE，由全局 evidence.unplanned 与总体判定一起拦住。
                    result["unplanned"] = True
                    result["checks"].append(Check(
                        "evidence.unplanned", INCONCLUSIVE,
                        "场景实例 %s#%s 不在计划范围内（计划 repeats=%d，允许 1..%d），不得当作合法执行"
                        % (scenario_id, instance, repeat, repeat)).to_json())
                    result["status"] = scenario_status([c["status"] for c in result["checks"]])
                results.append(result)
            else:
                results.append({"id": scenario_id, "title": spec.get("title", scenario_id), "group": spec.get("group", "?"),
                                "instance": instance, "status": NOT_RUN, "negative": bool(spec.get("negative")),
                                "notRunReason": "证据里没有这个场景实例的记录", "safetyFailures": [], "checks": []})
    globals_ = (global_checks(bundle) + CS.check_safety_whole_record(ctx) + completeness_checks(ctx, plan)
                + check_evidence_boundaries(ctx) + alignment_checks(ctx, bundle))
    statuses = [c.status for c in globals_] + [r["status"] for r in results]
    if any(s == FAIL for s in statuses):
        verdict = FAIL
    elif any(s == INCONCLUSIVE for s in statuses):
        verdict = INCONCLUSIVE
    elif any(s == NOT_RUN for s in [r["status"] for r in results]) or not results or all(r["status"] == NOT_RUN for r in results):
        verdict = NOT_RUN
    else:
        verdict = PASS
    safety_failures = [{"scope": "global", "check": c.id, "detail": c.detail} for c in globals_ if c.status == FAIL and c.severity == "safety"]
    for r in results:
        safety_failures += [dict(item, scenario="%s#%s" % (r["id"], r["instance"])) for item in r["safetyFailures"]]
    counts = {s: 0 for s in M.STATUSES}
    for c in globals_:
        counts[c.status] += 1
    for r in results:
        for c in r["checks"]:
            counts[c["status"]] += 1
    scenario_counts = {s: sum(1 for r in results if r["status"] == s) for s in M.STATUSES}
    manifest = bundle.manifest or {}
    return {
        "format": M.FORMAT_REPORT, "version": M.FORMATS_VERSION, "tool": {"name": TOOL_NAME, "version": TOOL_VERSION},
        "generatedAt": generated, "deterministic": deterministic,
        "testRunID": plan.get("testRunID"), "synthetic": bool(plan.get("synthetic")), "seed": plan.get("seed"),
        "app": plan.get("app"),
        "input": {"files": len(manifest.get("files", {}) or {}), "manifestSHA256": M.sha256_file(os.path.join(bundle_dir, "manifest.json")) if bundle.manifest else None,
                  "devices": {label: {"events": ((dev.integrity or {}).get("files", {}) or {}).get("events.jsonl", {}).get("sha256"),
                                      "lines": dev.lines, "parsedEvents": len(dev.events)} for label, dev in sorted(bundle.devices.items())}},
        "verdict": verdict, "exitCode": M.EXIT_CODES.get(verdict, 2),
        "safetyFailures": safety_failures,
        "global": [c.to_json() for c in globals_],
        "feasibility": feasibility(plan),
        "alignment": {label: ctx.aligns[label].summary() for label in ctx.labels if label in ctx.aligns},
        "params": plan.get("params", {}),
        "gates": _gate_statuses(results),
        "scenarios": results,
        "counts": counts,
        "scenarioCounts": scenario_counts,
    }
