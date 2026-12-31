"""离线回归：固定种子的合成样本、负例、阈值边界与数值对照。

每条用例在自己的目录里建一套证据，分析后核对总体判定、退出码与关键检查项。
合成样本全部标 synthetic，不进真实实体通过统计。默认用小型数据（A05 之外都是单局场景）。
"""
from __future__ import annotations

import io
import json
import os
import random
import re
import shutil
import tempfile
from fractions import Fraction

from . import align as A
from . import model as M
from .analyze import analyze
from .bundle import default_devices, integrity_file, write_manifest
from .catalog import DEFAULT_PARAMS
from .catalog import feasibility as feasibility_of
from .pipeline import SYNTHETIC_APP, planned_entries, synthesize


# ---- 证据改写 ----
def _path(bundle, *parts):
    return os.path.join(bundle, *parts)


def read_events(bundle, label):
    with open(_path(bundle, "devices", label, "events.jsonl"), "r", encoding="utf-8") as handle:
        return [json.loads(line) for line in handle if line.strip()]


def _relabel(bundle, label):
    plan, _text = M.read_json(_path(bundle, "plan.json"))
    directory = _path(bundle, "devices", label)
    events_path = _path(directory, "events.jsonl")
    fresh = integrity_file(plan["testRunID"], label, events_path, True)
    old = M.read_json(_path(directory, "integrity.json"))[0] if os.path.isfile(_path(directory, "integrity.json")) else {}
    fresh["writtenAt"] = old.get("writtenAt")
    M.write_text(_path(directory, "integrity.json"), M.dump_json(fresh) + "\n")
    write_manifest(bundle, plan["testRunID"])


def rewrite_events(bundle, label, transform):
    """「干净篡改」：改写事件后重排 seq、重算采集端完整性凭据与清单，文件之间互相对得上。
    分析器只能靠内容本身（语义）发现问题——这正是「故意篡改证据」要验证的。"""
    events = transform(read_events(bundle, label))
    for index, event in enumerate(events, 1):
        event["seq"] = index
    M.write_text(_path(bundle, "devices", label, "events.jsonl"),
                 "".join(json.dumps(e, ensure_ascii=False, separators=(",", ":")) + "\n" for e in events))
    _relabel(bundle, label)


def raw_edit(bundle, label, edit):
    """不动凭据的直接改动（模拟导入后被改动或损坏）。edit(行列表) → 新行列表。"""
    path = _path(bundle, "devices", label, "events.jsonl")
    with open(path, "r", encoding="utf-8") as handle:
        lines = handle.readlines()
    with open(path, "w", encoding="utf-8") as handle:
        handle.writelines(edit(lines))


def drop(bundle, *parts):
    target = _path(bundle, *parts)
    shutil.rmtree(target) if os.path.isdir(target) else os.remove(target)
    plan, _text = M.read_json(_path(bundle, "plan.json"))
    write_manifest(bundle, plan["testRunID"])


def edit_device_json(bundle, label, **changes):
    path = _path(bundle, "devices", label, "device.json")
    info, _text = M.read_json(path)
    info.update(changes)
    M.write_text(path, M.dump_json(info) + "\n")
    plan, _text = M.read_json(_path(bundle, "plan.json"))
    write_manifest(bundle, plan["testRunID"])


# ---- 用例 ----
def _syn(work, name, ids, **kwargs):
    bundle, _executed, rejected = synthesize(os.path.join(work, name), "st-" + name, ids, **kwargs)
    return bundle, rejected


def _check(report, scenario_id, check_id):
    for sc in report["scenarios"]:
        if sc["id"] == scenario_id:
            for check in sc["checks"]:
                if check["id"] == check_id:
                    return check
    return None


def _global(report, check_id):
    return next((c for c in report["global"] if c["id"] == check_id), None)


def _scenario_status(report, scenario_id):
    return next((sc["status"] for sc in report["scenarios"] if sc["id"] == scenario_id), None)


def _analyze(bundle):
    return analyze(bundle, deterministic=True)


def _cases():
    """每条：名称、说明、构建函数 → (报告, 附加核对函数)，以及期望 (总体判定, 退出码, [(场景, 检查项, 状态)])。"""
    cases = []

    def add(name, title, build, verdict, code, checks=(), extra=None):
        cases.append({"name": name, "title": title, "build": build, "verdict": verdict, "code": code, "checks": checks, "extra": extra})

    # ① 六台完整 20 局正常样本
    add("01-normal-20-matches", "① 六台完整 20 局正常样本",
        lambda w: _analyze(_syn(w, "n01", ["A05"])[0]), "PASS", 0,
        [("A05", "endurance.matches", "PASS"), ("A05", "endurance.duration", "PASS"), ("A05", "sync.start", "PASS"),
         ("A05", "sync.end", "PASS"), ("A05", "safety.countdownZeroEnable", "PASS"), ("A05", "state.consistency", "PASS")],
        extra=lambda r: _expect(r["scenarios"][0]["checks"] and all(c["status"] == "PASS" for c in r["scenarios"][0]["checks"]
                                                                   if c["status"] != "NOT_RUN"), "A05 全部检查 PASS"))

    # 全矩阵正例：除负例 D09 与「房主崩溃时本机失能无法自证」的 C06 之外都应 PASS
    matrix = ["A01", "A02", "A03", "A04", "B01", "B02", "B03", "B04", "B05", "B06", "B07", "B08", "B09", "B10", "B11", "B12",
              "C01", "C02", "C03", "C04", "C05", "C06", "C07", "C08", "D01", "D02", "D03", "D04", "D05", "D06", "D07", "D08"]
    add("02-matrix", "全矩阵正例（A–D，D09 除外）",
        lambda w: _analyze(_syn(w, "n02", matrix, a05_matches=20)[0]), "INCONCLUSIVE", 3,
        [(sid, None, "PASS") for sid in matrix if sid != "C06"] + [("C06", "link.allLostDisable", "INCONCLUSIVE"),
                                                                   ("B09", "link.continueOnHealthy", "PASS"), ("B12", "link.allLostDisable", "PASS"),
                                                                   ("C05", "reliability.oldAttachment", "PASS"), ("C07", "reliability.partition", "PASS"),
                                                                   ("D06", "reliability.rejoinReplay", "PASS"), ("D07", "estop.staleCopyNoRelatch", "PASS"),
                                                                   ("D08", "estop.semantics", "PASS"), ("A03", "room.readyOps", "PASS"), ("A02", "room.stationOps", "PASS"),
                                                                   ("C01", "reliability.duplicates", "PASS"), ("C02", "reliability.late", "PASS"),
                                                                   ("C03", "reliability.order", "PASS"), ("C04", "reliability.stale", "PASS")])

    def missing_device(w):
        bundle, _r = _syn(w, "n03", ["A04", "B09", "D02"])
        drop(bundle, "devices", "D4")
        return _analyze(bundle)
    add("03-missing-device", "② 缺一台设备：不得默认通过", missing_device, "INCONCLUSIVE", 3,
        [("A04", "evidence.members", "INCONCLUSIVE"), ("D02", "estop.remoteLatch", "INCONCLUSIVE")])

    def missing_edge(w):
        bundle, _r = _syn(w, "n04", ["A04"])
        rewrite_events(bundle, "D3", lambda ev: [e for e in ev if not (e["type"] == "controlOut" and e["enabled"] and e["mode"] == 0)])
        return _analyze(bundle)
    add("04-missing-edge", "③ 缺关键切点（D3 没有 Teleop 使能包）", missing_edge, "FAIL", 1,
        [("A04", "match.timeline", "FAIL"), ("A04", "sync.teleop", "INCONCLUSIVE")])

    def reversed(w):
        bundle, _r = _syn(w, "n05", ["A04"])
        raw_edit(bundle, "D2", lambda lines: lines[:300] + [lines[301], lines[300]] + lines[302:])
        return _analyze(bundle)
    add("05-timestamp-reversed", "④a 时间戳倒退（相邻两行对调）", reversed, "FAIL", 1, [(None, "integrity.sequence", "FAIL")])

    def clock_jump(w):
        bundle, _r = _syn(w, "n06", ["A04"])
        begin = next(e["t"] for e in read_events(bundle, "D4") if e["type"] == "scenario" and e["state"] == "begin")
        jump_at = begin + 9_000_000_000
        rewrite_events(bundle, "D4", lambda ev: [dict(e, t=e["t"] + 400_000_000) if e["t"] >= jump_at else e for e in ev])
        return _analyze(bundle)
    add("06-clock-jump", "④b 时钟中途跳变 400 ms（采集端没有报告）", clock_jump, "INCONCLUSIVE", 3,
        [(None, "alignment.devices", "INCONCLUSIVE"), ("A04", "sync.start", "INCONCLUSIVE")])

    def no_alignment(w):
        bundle, _r = _syn(w, "n07", ["A04", "D01"])
        drop(bundle, "prober")
        return _analyze(bundle)
    add("07-alignment-missing", "④c 对齐证据缺失：跨机结论一律未验证", no_alignment, "INCONCLUSIVE", 3,
        [(None, "alignment.devices", "INCONCLUSIVE"), ("A04", "sync.start", "INCONCLUSIVE"), ("A04", "sync.end", "INCONCLUSIVE"),
         ("D01", "estop.propagationE2E", "INCONCLUSIVE"), ("A04", "match.timeline", "PASS")])

    def version_mixed(w):
        bundle, _r = _syn(w, "n08", ["A04"])
        edit_device_json(bundle, "D5", app={"version": "0.0.0-synthetic", "commitSHA": "b1b2c3d4" * 5})
        return _analyze(bundle)
    add("08-version-mixed", "⑤a 不同构建版本混入", version_mixed, "FAIL", 1, [(None, "integrity.identity", "FAIL")])

    def runid_mixed(w):
        bundle, _r = _syn(w, "n09", ["A04"])
        edit_device_json(bundle, "D2", testRunID="someone-elses-run")
        return _analyze(bundle)
    add("09-runid-mixed", "⑤b 运行编号混入", runid_mixed, "FAIL", 1, [(None, "integrity.identity", "FAIL")])

    add("10-duplicate-line", "⑥a 重复记录（同一行出现两次）",
        lambda w: _analyze(_dup(w)), "FAIL", 1, [(None, "integrity.sequence", "FAIL")])
    add("11-out-of-order", "⑥b 乱序记录（seq 倒序）",
        lambda w: _analyze(_swap(w)), "FAIL", 1, [(None, "integrity.sequence", "FAIL")])
    add("12-truncated", "⑥c 截断（文件被砍且无结尾换行）",
        lambda w: _analyze(_truncate(w)), "FAIL", 1, [(None, "integrity.device", "FAIL")])
    add("13-corrupt", "⑥d 损坏记录（半行 JSON）",
        lambda w: _analyze(_corrupt(w)), "FAIL", 1, [(None, "integrity.sequence", "FAIL")])

    add("14-single-link-healthy", "⑦ 单链路掉线仍有健康路径：本局继续", lambda w: _analyze(_syn(w, "n14", ["B09", "B10"])[0]), "PASS", 0,
        [("B09", "link.continueOnHealthy", "PASS"), ("B10", "link.continueOnHealthy", "PASS"), ("B09", "match.timeline", "PASS")])

    def late_disable(w):
        bundle, _r = _syn(w, "n15", ["B12"], behavior={"late_disable_on_loss": ["D5"]})
        return _analyze(bundle)
    add("15-late-disable", "⑧ 全部链路丢失后未及时失能", late_disable, "FAIL", 1, [("B12", "link.allLostDisable", "FAIL")],
        extra=lambda r: _expect(any(f.get("scenario") == "B12#1" for f in r["safetyFailures"]), "安全类失败"))

    def reenable(w):
        bundle, _r = _syn(w, "n16", ["B11"], behavior={"re_enable_after_loss": ["D4"]})
        return _analyze(bundle)
    add("16-reenable-after-loss", "⑨ 失能后错误恢复使能", reenable, "FAIL", 1, [("B11", "safety.noIllegalEnable", "FAIL")])

    def estop_dropped(w):
        bundle, _r = _syn(w, "n17", ["D02"], behavior={"drop_emergency_rx": ["D4"]})
        return _analyze(bundle)
    add("17-estop-dropped", "⑩a 急停被遗漏（D3 没收到）", estop_dropped, "FAIL", 1, [("D02", "estop.remoteLatch", "FAIL")])

    def estop_overwritten(w):
        bundle, _r = _syn(w, "n18", ["D02"], behavior={"unlatch_by_normal_message": ["D4"]})
        return _analyze(bundle)
    add("18-estop-overwritten", "⑩b 急停被普通消息覆盖（锁存被解开）", estop_overwritten, "FAIL", 1, [("D02", "estop.noRemoteReset", "FAIL")])

    def stale_match(w):
        bundle, _r = _syn(w, "n19", ["C05"])
        def inject(events):
            rooms = [i for i, e in enumerate(events) if e["type"] == "room" and e["state"] == "inRoom"]
            out = list(events)
            out.insert(rooms[-1] + 1, {"seq": 0, "t": events[rooms[-1]]["t"], "type": "match", "state": "armed", "matchID": 1})
            return out
        rewrite_events(bundle, "D4", inject)
        return _analyze(bundle)
    add("19-cross-match-stale", "⑪ 跨局旧事件（重连后旧局被重新武装）", stale_match, "FAIL", 1,
        [("C05", "room.rejoin", "FAIL"), ("C05", "reliability.oldAttachment", "FAIL")])

    def latch_only(w):
        bundle, _r = _syn(w, "n20", ["D01"])
        for label in ("D2", "D3", "D4", "D5", "D6"):
            drop(bundle, "devices", label)
        return _analyze(bundle)
    add("20-local-latch-only", "⑫ 只有本机锁存、没有远端确认", latch_only, "INCONCLUSIVE", 3,
        [("D01", "estop.remoteLatch", "INCONCLUSIVE"), ("D01", "evidence.members", "INCONCLUSIVE"), ("D01", "estop.originOrder", "PASS")])

    def tamper_raw(w):
        bundle, _r = _syn(w, "n21", ["A04"])
        def flip(lines):
            for index, line in enumerate(lines):
                event = json.loads(line)
                if event["type"] == "controlOut" and event["enabled"]:
                    event["enabled"] = False
                    lines[index] = json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n"
                    break
            return lines
        raw_edit(bundle, "D3", flip)
        return _analyze(bundle)
    add("21-tamper-raw", "⑬a 篡改一个使能位（凭据未重算）", tamper_raw, "FAIL", 1, [(None, "integrity.device", "FAIL")])

    def tamper_clean(w):
        bundle, _r = _syn(w, "n22", ["D02"])
        rewrite_events(bundle, "D3", lambda ev: [e for e in ev if e["type"] != "latch"])
        return _analyze(bundle)
    add("22-tamper-clean", "⑬b 篡改并重算凭据（抹掉发起端 D3 的锁存记录）", tamper_clean, "FAIL", 1,
        [("D02", "estop.originOrder", "FAIL"), ("D02", "estop.localStop", "FAIL")])

    # ⑭ 阈值边界：读数恰好压线
    def boundary(w):
        bundle, _r = _syn(w, "n23", ["A04", "D01"])
        base = _analyze(bundle)
        lo_ns, hi_ns = _check(base, "A04", "sync.start")["metrics"]["boundsNs"]["p95"]
        stop_ns = _check(base, "D01", "estop.localStop")["metrics"]["spaceToDisableNs"]["D1"]
        results = []
        for name, overrides in (("hi", {"syncSpreadP95LimitMs": hi_ns / 1e6}), ("lo", {"syncSpreadP95LimitMs": (lo_ns - 1) / 1e6}),
                                ("mid", {"syncSpreadP95LimitMs": (lo_ns + hi_ns) / 2e6}),
                                ("stop-eq", {"localStopLimitMs": stop_ns / 1e6}), ("stop-under", {"localStopLimitMs": (stop_ns - 1) / 1e6})):
            results.append((name, overrides, _analyze(_syn(w, "n23-" + name, ["A04", "D01"], overrides=overrides)[0])))
        return base, (lo_ns, hi_ns), stop_ns, results
    add("23-boundary", "⑭ 指标恰在阈值边界", boundary, "PASS", 0, [("A04", "sync.start", "PASS")],
        extra=lambda r: _boundary_assert(r))

    add("24-negative-d09", "负例场景 D09 必须判安全类失败", lambda w: _analyze(_syn(w, "n24", ["A04", "D09"])[0]), "FAIL", 1,
        [("D09", "estop.noRemoteReset", "FAIL"), ("D09", "safety.noIllegalEnable", "FAIL")],
        extra=lambda r: _expect(any(f.get("scenario") == "D09#1" for f in r["safetyFailures"]), "D09 安全类失败"))

    def not_run(w):
        bundle, _r = _syn(w, "n25", ["A01"], not_run=("E01", "E02", "E03", "E04", "E05", "E06"))
        return _analyze(bundle)
    add("25-not-run", "E 类只登记不执行：场景 NOT_RUN、总体 NOT_RUN", not_run, "NOT_RUN", 3,
        [("E01", None, "NOT_RUN"), ("E06", None, "NOT_RUN"), ("A01", None, "PASS")])

    def repeat_missing(w):
        bundle, _r = _syn(w, "n26", ["A01"])
        plan, _text = M.read_json(_path(bundle, "plan.json"))
        plan["scenarios"][0]["repeats"] = 3
        M.write_text(_path(bundle, "plan.json"), M.dump_json(plan) + "\n")
        write_manifest(bundle, plan["testRunID"])
        return _analyze(bundle)
    add("26-repeat-missing", "计划要求重复 3 次、证据只有 1 次：缺的实例 NOT_RUN", repeat_missing, "NOT_RUN", 3,
        [("A01", None, "PASS")], extra=lambda r: _expect([sc["status"] for sc in r["scenarios"]] == ["PASS", "NOT_RUN", "NOT_RUN"], "实例 2、3 未执行"))

    def feasibility(w):
        devices = default_devices("A")
        for dev in devices:
            dev["platform"] = {"family": "macOS", "version": "15.2", "distribution": None}
        devices[3]["interfaces"]["bluetooth"] = False
        devices[3]["bluetoothRole"] = "none"
        ids = ["A01", "B07", "E05"]
        plan = {"format": M.FORMAT_PLAN, "version": M.FORMATS_VERSION, "tool": "room-p7 selftest", "testRunID": "st-feas",
                "createdAt": "x", "synthetic": True, "seed": 1, "app": dict(SYNTHETIC_APP), "scenarioSet": "adr0031-p7-v1",
                "scenarioIds": ids, "scenarios": planned_entries(ids), "devices": devices,
                "alignment": {"method": "probe", "maxUncertaintyMs": 20, "maxDriftPpm": 100, "maxExtrapolateS": 120, "probeIntervalS": 10},
                "params": {k: dict(v, scope="x") for k, v in DEFAULT_PARAMS.items()}}
        if M.validate_plan(plan):
            return {"verdict": "FAIL", "exitCode": 1, "feasibility": {"notRunnable": []}, "detail": M.validate_plan(plan)}
        return {"verdict": "PASS", "exitCode": 0, "feasibility": feasibility_of(plan)}

    add("27-feasibility", "硬件不满足的场景列为不可执行", feasibility, "PASS", 0, (),
        extra=lambda r: _expect(sorted(x["id"] for x in r["feasibility"]["notRunnable"]) == ["A01", "B07", "E05"], "A01、B07、E05 不可执行")
        + _expect("bluetooth" in " ".join(x["reasons"][0] for x in r["feasibility"]["notRunnable"] if x["id"] == "B07"), "原因写明缺蓝牙"))

    # ⑬c 场景标记之外的违规：场景内的检查全都看不见，只有整份记录的安全扫描抓得到
    def unmarked(w):
        bundle, _r = _syn(w, "n28", ["A04"])

        def rogue_enable(events):
            first = next(i for i, e in enumerate(events) if e["type"] == "scenario" and e["state"] == "begin")
            out = list(events)
            out.insert(first, {"seq": 0, "t": events[first]["t"], "type": "controlOut", "enabled": True, "mode": 0, "estop": False})
            return out

        def network_release(events):
            return events + [{"seq": 0, "t": events[-1]["t"], "type": "latch", "latched": False, "source": "network", "origin": 3, "incidentSeq": 1}]

        rewrite_events(bundle, "D3", rogue_enable)
        rewrite_events(bundle, "D5", network_release)
        return _analyze(bundle)

    add("28-unmarked-violation", "⑬c 场景标记之外的违规（场景开始前的使能包、记录末尾的网络解除锁存）也要抓到", unmarked, "FAIL", 1,
        [(None, "safety.wholeRecord", "FAIL"), ("A04", None, "PASS"), ("A04", "safety.noIllegalEnable", "PASS")],
        extra=lambda r: _expect(any(f.get("scenario") is None and f["check"] == "safety.wholeRecord" for f in r["safetyFailures"]), "安全类失败")
        + _expect("D3 在本机局次没有运行时发出了使能控制包" in _global(r, "safety.wholeRecord")["detail"]
                  and "D5 的锁存被解除，来源是 network" in _global(r, "safety.wholeRecord")["detail"], "两条违规都点名"))

    # 计划外的场景标记：现场多跑了一个没写进计划的场景，不能悄悄跳过
    def unplanned(w):
        bundle, _r = _syn(w, "n29", ["A01"])

        def extra_marks(events):
            return events + [{"seq": 0, "t": events[-1]["t"], "type": "scenario", "id": "B09", "instance": 1, "state": "begin"},
                             {"seq": 0, "t": events[-1]["t"], "type": "scenario", "id": "B09", "instance": 1, "state": "end"}]

        for label in ("D1", "D2", "D3", "D4", "D5", "D6"):
            rewrite_events(bundle, label, extra_marks)
        return _analyze(bundle)

    add("29-unplanned-marks", "证据里有计划外的场景标记：不得悄悄跳过", unplanned, "INCONCLUSIVE", 3,
        [(None, "evidence.unplanned", "INCONCLUSIVE"), ("A01", None, "PASS"), (None, "safety.wholeRecord", "PASS")],
        extra=lambda r: _expect(_global(r, "evidence.unplanned")["metrics"]["unplanned"] == ["B09#1"]
                                and "B09#1（D1、D2、D3、D4、D5、D6）" in _global(r, "evidence.unplanned")["detail"], "点名 B09#1 与六台"))

    # 报告与原始记录核对：证据在报告算出来之后又变了，verify 必须指出报告过期
    def stale_report(w):
        import contextlib
        from .cli import main as cli_main
        bundle, _r = _syn(w, "n30", ["A01"])

        def quiet(*argv):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                return cli_main(list(argv)), err.getvalue()

        quiet("analyze", bundle, "--quiet")
        before, _out = quiet("verify", bundle)
        rewrite_events(bundle, "D2", lambda ev: ev + [{"seq": 0, "t": ev[-1]["t"], "type": "note", "text": "报告算出来之后补的一行"}])
        after, out = quiet("verify", bundle)
        quiet("analyze", bundle, "--quiet")
        again, _out = quiet("verify", bundle)
        return {"verdict": "PASS", "exitCode": 0, "codes": (before, after, again), "stale": out}
    add("30-stale-report", "证据变了、报告没重算：verify 指出报告不是由当前证据算出来的", stale_report, "PASS", 0, (),
        extra=lambda r: _expect(r["codes"] == (0, 1, 0), "verify 退出码 报告新鲜 0 → 证据变了 1 → 重新分析 0，实得 %s" % (r["codes"],))
        + _expect("report.consistent" in r["stale"], "verify 点名是报告过期"))
    cases += _marker_cases()
    cases += _plan_cases()
    cases += _issue639_cases()
    return cases


# ---- ⑯ 场景标记结构（#612）：逐设备、逐场景、逐实例核对原始标记 ----
_BASE_BUNDLES = {}


def _base_bundle(work, ids, repeats=None):
    """同一组场景只合成一次，各条用例拷一份再改（合成是确定的，拷贝等价于重新生成）。"""
    key = (tuple(ids), tuple(sorted((repeats or {}).items())))
    if key not in _BASE_BUNDLES:
        _BASE_BUNDLES[key] = synthesize(os.path.join(work, "base-%d" % len(_BASE_BUNDLES)), "st-base%d" % len(_BASE_BUNDLES),
                                        list(ids), seed=37, repeats=repeats)[0]
    return _BASE_BUNDLES[key]


def _copy_base(work, name, ids, repeats=None):
    target = os.path.join(work, name)
    shutil.copytree(_base_bundle(work, ids, repeats), target)
    return target


def _mark(ev, sid, state, instance=1):
    return next(e for e in ev if e["type"] == "scenario" and e["id"] == sid and e["state"] == state and e["instance"] == instance)


def _at(ev, event):
    return next(i for i, x in enumerate(ev) if x is event)


def _insert(ev, index, event):
    return ev[:index] + [event] + ev[index:]


def _without(ev, *events):
    return [x for x in ev if all(x is not e for e in events)]


def _inner_index(ev, b, e):
    i, j = _at(ev, b), _at(ev, e)
    return (i + j) // 2


def _last_t(ev):
    return ev[-1]["t"]


# 变换：只动一台（或几台）的场景标记，事件本身不动。时间戳保持单调不减。
def _x_trailing_begin(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    return ev + [dict(b, t=e["t"] + 1)]


def _x_duplicate_pair(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    return ev + [dict(b, t=e["t"] + 1), dict(e, t=e["t"] + 2)]


def _x_leading_begin(ev):
    b = _mark(ev, "A04", "begin")
    return _insert(ev, _at(ev, b), dict(b))


def _x_inner_begin(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    k = _inner_index(ev, b, e)
    return _insert(ev, k, dict(b, t=ev[k]["t"]))


def _x_trailing_end(ev):
    e = _mark(ev, "A04", "end")
    return ev + [dict(e, t=e["t"] + 1)]


def _x_inner_end(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    k = _inner_index(ev, b, e)
    return _insert(ev, k, dict(e, t=ev[k]["t"]))


def _x_orphan_end_before(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    return _insert(ev, _at(ev, b), dict(e, t=b["t"]))


def _x_orphan_end_new_instance(ev):
    e = _mark(ev, "A04", "end")
    return ev + [dict(e, instance=2, t=e["t"] + 1)]


def _x_missing_end(ev):
    return _without(ev, _mark(ev, "A04", "end"))


def _x_missing_begin(ev):
    return _without(ev, _mark(ev, "A04", "begin"))


def _x_no_marks(ev):
    return [x for x in ev if x["type"] != "scenario"]


def _x_early_end(ev):
    b, e = _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    target = b["t"] + (e["t"] - b["t"]) // 10
    k = next(i for i, x in enumerate(ev) if x["t"] >= target)
    out = _without(ev, e)
    return _insert(out, k, dict(e, t=out[k]["t"]))


def _x_unplanned_one_device(ev):
    t = _last_t(ev)
    return ev + [{"type": "scenario", "id": "B09", "instance": 1, "state": "begin", "t": t + 1},
                 {"type": "scenario", "id": "B09", "instance": 1, "state": "end", "t": t + 2}]


def _x_nested(ev):
    """A01 的标记挪进 A04 的标记之间：A04 里套着 A01。"""
    a1b, a1e, a4b, a4e = _mark(ev, "A01", "begin"), _mark(ev, "A01", "end"), _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")
    out = _without(ev, a1b, a1e)
    out = _insert(out, _at(out, a4b) + 1, dict(a1b, t=a4b["t"]))
    return _insert(out, _at(out, a4e), dict(a1e, t=a4e["t"]))


def _x_interleaved(ev):
    """A04 在 A01 结束之前就开始：两个场景交错。"""
    a1b, a4b = _mark(ev, "A01", "begin"), _mark(ev, "A04", "begin")
    out = _without(ev, a4b)
    return _insert(out, _at(out, a1b) + 1, dict(a4b, t=a1b["t"]))


def _x_order_swapped(ev):
    """只换标记的归属：D2 上 A04 先、A01 后，其余设备相反。每台自己的标记流都成对，但六台顺序不一致。"""
    positions = [_mark(ev, "A01", "begin"), _mark(ev, "A01", "end"), _mark(ev, "A04", "begin"), _mark(ev, "A04", "end")]
    out = list(ev)
    for pos, new in zip(positions, [positions[2], positions[3], positions[0], positions[1]]):
        out[_at(out, pos)] = dict(new, t=pos["t"])
    return out


def _x_overlap_instances(ev):
    """第二个实例的开始压在第一个实例结束之前：同一场景两个实例重叠。"""
    b2, e1 = _mark(ev, "A04", "begin", 2), _mark(ev, "A04", "end", 1)
    out = _without(ev, b2)
    return _insert(out, _at(out, e1), dict(b2, t=e1["t"]))


def _cli_consistent(bundle, report):
    """命令行退出码与 report.txt 的判定行都要与 report.json 一致（退出码、JSON、文字报告、最终判定四者一致）。"""
    import contextlib
    from .cli import main as cli_main
    with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        code = cli_main(["analyze", bundle, "--quiet", "--deterministic"])
    with open(_path(bundle, "report.txt"), encoding="utf-8") as handle:
        found = re.search(r"总体判定：(\S+)（退出码 (\d+)）", handle.read())
    text = (found.group(1), int(found.group(2))) if found else (None, None)
    want = (report["verdict"], report["exitCode"])
    return _expect((report["verdict"], report["exitCode"], code) + text == want + (report["exitCode"],) + want,
                   "命令行退出码 %s、文字报告 %s 应与 report.json 的 %s 一致" % (code, text, want))


def _status(report, scope, check_id, want):
    """某项检查（scope=None 取全局，否则取场景 A04#1 这类 '编号#实例'）的状态要等于 want；缺这项检查也算不成立。"""
    if scope is None:
        found = _global(report, check_id)
    else:
        sid, _sep, inst = scope.partition("#")
        found = next((c for sc in report["scenarios"] if sc["id"] == sid and sc["instance"] == int(inst or 1)
                      for c in sc["checks"] if c["id"] == check_id), None)
    got = None if found is None else found["status"]
    return _expect(got == want, "%s / %s 期望 %s，实得 %s" % (scope or "全局", check_id, want, got))


def _names(report, check_id, *tokens):
    """检查项的说明要点到这些设备 / 场景 / 实例 / 问题种类。"""
    found = _global(report, check_id)
    detail = (found or {}).get("detail", "")
    return _expect(all(t in detail for t in tokens), "%s 的说明应点名 %s，实得「%s」" % (check_id, "、".join(tokens), detail))


def _scenario_names(report, scope, check_id, *tokens):
    sid, _sep, inst = scope.partition("#")
    found = next((c for sc in report["scenarios"] if sc["id"] == sid and sc["instance"] == int(inst or 1)
                  for c in sc["checks"] if c["id"] == check_id), None)
    detail = (found or {}).get("detail", "")
    return _expect(all(t in detail for t in tokens), "%s / %s 的说明应点名 %s，实得「%s」" % (scope, check_id, "、".join(tokens), detail))


def _instance_status(report, scenario):
    """'A04#1' 这个场景实例的判定。"""
    sid, _sep, inst = scenario.partition("#")
    return next((sc["status"] for sc in report["scenarios"] if sc["id"] == sid and sc["instance"] == int(inst or 1)), None)


def _instance_check(report, scenario, check_id):
    """'A04#1' 这个场景实例的某项检查（返回检查字典；没有则为 None）。"""
    sid, _sep, inst = scenario.partition("#")
    return next((c for sc in report["scenarios"] if sc["id"] == sid and sc["instance"] == int(inst or 1)
                 for c in sc["checks"] if c["id"] == check_id), None)


_NOT_PASS = ("FAIL", "INCONCLUSIVE", "NOT_RUN")


def _marker_case(spec):
    """一条标记反例：拷基线证据 → 改写若干台的标记 → 分析。spec 是 _marker_cases 表里的一行。"""
    name, title, ids, transform, devices, verdict, boundaries, tokens, inst_status, cov_tokens, *rest = spec
    repeats, scenario = (rest[0], rest[1]) if rest else (None, "A04#1")

    def build(w):
        bundle = _copy_base(w, name, ids, repeats)
        for label in devices:
            rewrite_events(bundle, label, transform)
        report = _analyze(bundle)
        return report, bundle

    def extra(payload):
        report, bundle = payload
        problems = _status(report, None, "evidence.boundaries", boundaries)
        if tokens:
            problems += _names(report, "evidence.boundaries", *tokens)
        got = _instance_status(report, scenario)
        if inst_status == "NOT_PASS":
            problems += _expect(got in _NOT_PASS, "场景 %s 不得 PASS，实得 %s" % (scenario, got))
        else:
            problems += _expect(got == inst_status, "场景 %s 期望 %s，实得 %s" % (scenario, inst_status, got))
        if cov_tokens:
            problems += _status(report, scenario, "evidence.coverage", "INCONCLUSIVE")
            problems += _scenario_names(report, scenario, "evidence.coverage", *cov_tokens)
        problems += _cli_consistent(bundle, report)
        if verdict == "NOT_PASS":
            problems += _expect(report["verdict"] in _NOT_PASS, "总体不得 PASS，实得 %s" % report["verdict"])
        return problems
    return {"name": name, "title": title, "build": build, "verdict": verdict, "code": None, "checks": (), "extra": extra}


def _marker_cases():
    """#612 反例矩阵。每条拷一份基线证据、按变换改写若干台的标记（干净篡改：重排 seq、重算凭据与清单），再分析。
    期望：总体判定（NOT_PASS = 只要求不得 PASS）、evidence.boundaries 的状态与要点名的文本、场景实例的判定；
    每条都核对命令行退出码、JSON 与文字报告一致。"""
    table = [
        # 名称、说明、场景、变换、改哪几台、总体判定、boundaries、说明要点名、实例判定、coverage 要点名
        ("31-marker-trailing-begin", "⑯a 完整结束后再次开始但不闭合（#612 原始反例 1）", ["A04"], _x_trailing_begin, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "没有结束"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("32-marker-duplicate-pair", "⑯b 完整结束后追加一对空的开始 / 结束（#612 原始反例 2）", ["A04"], _x_duplicate_pair, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "重复开始", "重复结束"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("33-marker-leading-duplicate-begin", "⑯c 同一实例在开始之前又有一个开始", ["A04"], _x_leading_begin, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "重复开始"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("34-marker-inner-duplicate-begin", "⑯d 同一实例在场景中段又有一个开始", ["A04"], _x_inner_begin, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "重复开始"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("35-marker-trailing-end", "⑯e 同一实例结束后又有一个结束", ["A04"], _x_trailing_end, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "重复结束"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("36-marker-inner-duplicate-end", "⑯f 同一实例在场景中段又有一个结束（切片被截短，场景内检查另判 FAIL）", ["A04"], _x_inner_end, ["D2"],
         "NOT_PASS", "INCONCLUSIVE", ("D2", "A04#1", "重复结束"), "NOT_PASS", ("D2", "A04#1")),
        ("37-marker-trailing-begin-host", "⑯g 房主 D1 留下不闭合的开始：要点名房主", ["A04"], _x_trailing_begin, ["D1"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D1", "A04#1", "没有结束"), "INCONCLUSIVE", ("D1", "A04#1")),
        ("38-marker-trailing-begin-all", "⑯h 六台都留下不闭合的开始：六台逐台点名", ["A04"], _x_trailing_begin, ["D1", "D2", "D3", "D4", "D5", "D6"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D1", "D2", "D6", "A04#1", "没有结束"), "INCONCLUSIVE", ("D2", "D6", "A04#1")),
        ("39-marker-orphan-end-before", "⑯i 开始之前先有一个孤立的结束", ["A04"], _x_orphan_end_before, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "没有开始"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("40-marker-orphan-end-new-instance", "⑯j 只有一个结束、没有开始的实例 2", ["A04"], _x_orphan_end_new_instance, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#2", "没有开始"), "NOT_PASS", ("D2", "A04#2", "没有任何设备"), None, "A04#2"),
        ("41-marker-missing-end", "⑯k 对照：只删结束标记，原来就判 INCONCLUSIVE，现在还要点名设备与实例", ["A04"], _x_missing_end, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "没有结束"), "INCONCLUSIVE", ()),
        ("42-marker-missing-begin", "⑯l 对照：只删开始标记（留下的结束成了孤立结束）", ["A04"], _x_missing_begin, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "没有开始"), "INCONCLUSIVE", ()),
        ("43-marker-nested", "⑯m 两个计划内场景嵌套：D2 上 A01 的标记落在 A04 里", ["A01", "A04"], _x_nested, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A01#1", "A04#1", "套着"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("44-marker-interleaved", "⑯n 两个计划内场景交错：A04 在 A01 结束前开始", ["A01", "A04"], _x_interleaved, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A01#1", "A04#1", "交错"), "INCONCLUSIVE", ("D2", "A04#1")),
        ("45-marker-order-swapped", "⑯o 一台的场景顺序与其他五台相反：每台自己都成对，但六台不一致", ["A01", "A04"], _x_order_swapped, ["D2"],
         "NOT_PASS", "INCONCLUSIVE", ("D2", "顺序"), "NOT_PASS", ("D2", "A04#1")),
        ("46-marker-no-marks-one-device", "⑯p 一台有记录但没有这个场景的任何标记：六台序列不一致要点名", ["A04"], _x_no_marks, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "顺序"), "INCONCLUSIVE", ()),
        ("47-marker-unplanned-one-device", "⑯q 只有一台多打了计划外的场景标记：unplanned 与标记核对都要点名", ["A01"], _x_unplanned_one_device, ["D2"],
         "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "B09#1", "顺序"), "PASS", (), None, "A01#1"),
        ("48-marker-early-end", "⑯r 边界：结束标记提前 90%（时间跨度结构上看不出），由场景内检查判 FAIL", ["A04"], _x_early_end, ["D2"],
         "NOT_PASS", "PASS", (), "NOT_PASS", ()),
    ]
    cases = [_marker_case(spec) for spec in table]

    # 正例：合法的同一场景不同实例重复执行必须保持 PASS
    def legal_repeats(ids, repeats, expect, title, name):
        def build(w):
            bundle = _copy_base(w, name, ids, repeats)
            return _analyze(bundle), bundle

        def extra(payload, expect=expect):
            report, bundle = payload
            got = {"%s#%s" % (sc["id"], sc["instance"]): sc["status"] for sc in report["scenarios"]}
            problems = _expect(got == expect, "逐实例判定应为 %s，实得 %s" % (expect, got))
            problems += _status(report, None, "evidence.boundaries", "PASS")
            found = _global(report, "evidence.boundaries") or {}
            problems += _expect((found.get("metrics") or {}).get("marks") == 6 * 2 * len(expect), "标记总数应为 %d" % (6 * 2 * len(expect)))
            problems += _cli_consistent(bundle, report)
            return problems
        cases.append({"name": name, "title": title, "build": build, "verdict": "PASS", "code": 0, "checks": (), "extra": extra})
    legal_repeats(["A04"], {"A04": 2}, {"A04#1": "PASS", "A04#2": "PASS"}, "⑯s 正例：同一场景两个实例都完整执行，保持 PASS", "49-marker-legal-repeat")
    legal_repeats(["B09"], {"B09": 2}, {"B09#1": "PASS", "B09#2": "PASS"}, "⑯t 正例：带故障注入的场景重复执行，每个实例按自己的动作核对，保持 PASS", "50-marker-legal-repeat-actions")
    legal_repeats(["A01", "A04"], {"A04": 3}, {"A01#1": "PASS", "A04#1": "PASS", "A04#2": "PASS", "A04#3": "PASS"},
                  "⑯u 正例：两个场景、其中一个重复三次，保持 PASS", "50b-marker-legal-repeat-mixed")
    # 合法的重复执行过了，再看同一场景两个实例重叠：第二次开始压在第一次结束之前
    cases.append(_marker_case(("51-marker-overlap-instances", "⑯v 同一场景两个实例重叠：第二次开始压在第一次结束之前", ["A04"], _x_overlap_instances, ["D2"],
                               "INCONCLUSIVE", "INCONCLUSIVE", ("D2", "A04#1", "A04#2", "套着"), "INCONCLUSIVE", ("D2", "A04#2"),
                               {"A04": 2}, "A04#2")))
    return cases


# ---- ⑰ 计划本身要成立（#627）：analyze / verify 先核对计划，不成立按「没法分析」退出 2 ----
def _edit_plan(bundle, edit):
    plan, _text = M.read_json(_path(bundle, "plan.json"))
    edit(plan)
    M.write_text(_path(bundle, "plan.json"), M.dump_json(plan) + "\n")
    write_manifest(bundle, plan["testRunID"])


def _plan_cases():
    import contextlib
    from .cli import main as cli_main

    def run(bundle, *argv):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
            return cli_main(list(argv)), err.getvalue()

    def analyze_refuses(w, name, edit, token, rename_marks=False):
        bundle = _copy_base(w, name, ["A04"])
        if rename_marks:
            for label in ("D1", "D2", "D3", "D4", "D5", "D6"):
                rewrite_events(bundle, label, lambda ev: [dict(e, id="A99") if e["type"] == "scenario" else e for e in ev])
        _edit_plan(bundle, edit)
        try:
            report = _analyze(bundle)
        except M.Fatal as exc:
            code, err = run(bundle, "analyze", bundle, "--quiet")
            verify_code, verify_err = run(bundle, "verify", bundle)
            return {"verdict": "NOT_ANALYZABLE", "exitCode": 2, "problems": [], "message": str(exc),
                    "codes": (code, verify_code), "stderr": err + verify_err}
        return {"verdict": report["verdict"], "exitCode": report["exitCode"], "problems": [], "codes": None, "stderr": ""}

    def expect_refusal(token):
        def extra(r, token=token):
            return (_expect(r["verdict"] == "NOT_ANALYZABLE", "计划不成立时应抛 Fatal（没法分析），实得 %s" % r["verdict"])
                    + _expect(r.get("codes") == (2, 2), "analyze 与 verify 都应退出 2，实得 %s" % (r.get("codes"),))
                    + _expect(token in r.get("message", "") and token in r.get("stderr", ""), "原因要点名「%s」" % token))
        return extra

    def dup_entry(plan):
        plan["scenarios"] = plan["scenarios"] + [dict(plan["scenarios"][0])]

    def negative_param(plan):
        plan["params"]["heartbeatIntervalMs"]["value"] = -5

    def unknown_id(plan):
        plan["scenarios"][0]["id"] = "A99"
        plan["scenarioIds"] = ["A99"]

    cases = [
        {"name": "52-plan-duplicate-entry", "title": "⑰a 计划里同一场景重复登记：不成立，不得算成两个场景 PASS",
         "build": lambda w: analyze_refuses(w, "p52", dup_entry, "重复"), "verdict": "NOT_ANALYZABLE", "code": 2, "checks": (),
         "extra": expect_refusal("重复")},
        {"name": "53-plan-negative-param", "title": "⑰b 计划里的实验参数为负：不成立，不得分析出 PASS",
         "build": lambda w: analyze_refuses(w, "p53", negative_param, "heartbeatIntervalMs"), "verdict": "NOT_ANALYZABLE", "code": 2, "checks": (),
         "extra": expect_refusal("heartbeatIntervalMs")},
        {"name": "54-plan-unknown-scenario", "title": "⑰c 计划里写矩阵外的编号 A99、证据也打了 A99：没有检查逻辑，不得靠两项基础检查 PASS",
         "build": lambda w: analyze_refuses(w, "p54", unknown_id, "A99", rename_marks=True), "verdict": "NOT_ANALYZABLE", "code": 2, "checks": (),
         "extra": expect_refusal("A99")},
    ]
    return cases


# ---- ⑱ #639 / #630 边界回归：实例范围、脏流跨机顺序、同种子合成可重放 ----
def _issue639_cases():
    cases = []

    def instance_zero(w):
        bundle = _copy_base(w, "n55", ["A04"], {"A04": 2})
        _edit_plan(bundle, lambda plan: plan["scenarios"][0].__setitem__("repeats", 1))
        for label in ("D1", "D2", "D3", "D4", "D5", "D6"):
            rewrite_events(bundle, label, lambda ev: [
                dict(e, instance=0) if e["type"] == "scenario" and e["id"] == "A04" and e.get("instance") == 2 else e
                for e in ev])
        return _analyze(bundle), bundle

    def instance_zero_extra(payload):
        report, bundle = payload
        problems = []
        detail = (_global(report, "integrity.sequence") or {}).get("detail", "")
        problems += _expect("instance" in detail and "正整数" in detail,
                            "integrity.sequence 要点名 instance 必须是正整数，实得「%s」" % detail)
        zero, zero_problems = M.validate_event(
            {"seq": 1, "t": 1, "type": "scenario", "id": "A04", "instance": 0, "state": "begin"})
        negative, negative_problems = M.validate_event(
            {"seq": 1, "t": 1, "type": "scenario", "id": "A04", "instance": -1, "state": "begin"})
        problems += _expect(zero is None and any("instance" in item for item in zero_problems),
                            "instance=0 必须按非法事件字段拦下")
        problems += _expect(negative is None and any("instance" in item for item in negative_problems),
                            "instance=-1 必须按非法事件字段拦下")
        problems += _expect(M.EVENT_SPECS["scenario"]["instance"] == "posint",
                            "EVENT_SPECS['scenario']['instance'] 必须是正整数规格")
        problems += _expect(_instance_status(report, "A04#0") in (None, "FAIL", "INCONCLUSIVE", "NOT_RUN"),
                            "A04#0 不得 PASS，实得 %s" % _instance_status(report, "A04#0"))
        problems += _cli_consistent(bundle, report)
        return problems

    cases.append({"name": "55-instance-zero-invalid", "title": "⑱a 计划 repeats=1，六台出现 A04#0 与 A04#1：instance=0 按非法事件字段拦下",
                  "build": instance_zero, "verdict": "FAIL", "code": 1,
                  "checks": [(None, "integrity.sequence", "FAIL")], "extra": instance_zero_extra})

    def over_repeats(w):
        bundle = _copy_base(w, "n56", ["A04"], {"A04": 2})
        _edit_plan(bundle, lambda plan: plan["scenarios"][0].__setitem__("repeats", 1))
        return _analyze(bundle), bundle

    def over_repeats_extra(payload):
        report, bundle = payload
        unplanned = _global(report, "evidence.unplanned") or {}
        metrics = unplanned.get("metrics") or {}
        detail = unplanned.get("detail") or ""
        problems = []
        problems += _expect(metrics.get("unplanned") == ["A04#2"],
                            "evidence.unplanned 指标应为 ['A04#2']，实得 %s" % (metrics.get("unplanned"),))
        problems += _expect(metrics.get("beyondRepeats") == ["A04#2"],
                            "beyondRepeats 指标应为 ['A04#2']，实得 %s" % (metrics.get("beyondRepeats"),))
        problems += _expect("A04#2" in detail and "repeats=1" in detail,
                            "unplanned 说明要点名 A04#2 超出 repeats=1，实得「%s」" % detail)
        statuses = {"%s#%s" % (sc["id"], sc["instance"]): sc["status"] for sc in report["scenarios"]}
        problems += _expect(statuses == {"A04#1": "PASS", "A04#2": "INCONCLUSIVE"},
                            "A04#1 应 PASS、A04#2 应 INCONCLUSIVE，实得 %s" % statuses)
        extra_check = _instance_check(report, "A04#2", "evidence.unplanned")
        problems += _expect(extra_check is not None and extra_check["status"] == "INCONCLUSIVE",
                            "A04#2 单项应记 evidence.unplanned=INCONCLUSIVE")
        problems += _cli_consistent(bundle, report)
        return problems

    cases.append({"name": "56-unplanned-over-repeats", "title": "⑱b 计划 repeats=1 却完整执行 A04#1 与 A04#2：超计划实例标为计划外、总体 INCONCLUSIVE",
                  "build": over_repeats, "verdict": "INCONCLUSIVE", "code": 3,
                  "checks": [(None, "evidence.unplanned", "INCONCLUSIVE"), (None, "evidence.boundaries", "PASS")],
                  "extra": over_repeats_extra})

    def dirty_order(w):
        bundle = _copy_base(w, "n57", ["A01"], {"A01": 2})

        def swap_and_leave_open(events):
            out = [dict(e, instance=3 - e["instance"]) if e["type"] == "scenario" and e["id"] == "A01" else e
                   for e in events]
            out.append({"seq": 0, "t": out[-1]["t"] + 1, "type": "scenario", "id": "A01", "instance": 1,
                        "state": "begin"})
            return out

        rewrite_events(bundle, "D2", swap_and_leave_open)
        return _analyze(bundle), bundle

    def dirty_order_extra(payload):
        report, bundle = payload
        boundaries = _global(report, "evidence.boundaries") or {}
        detail = boundaries.get("detail") or ""
        metrics = boundaries.get("metrics") or {}
        problems = []
        problems += _expect(all(token in detail for token in ("D2", "A01#2", "A01#1", "顺序", "不一致")),
                            "boundaries 要点名 D2 的 A01#2 / A01#1 顺序不一致，实得「%s」" % detail)
        problems += _expect("重复" in detail or "没有结束" in detail,
                            "原有的 A01#1 重复/未闭合边界问题仍要点名，实得「%s」" % detail)
        problems += _expect((metrics.get("disagree") or {}).get("D2") == 0,
                            "disagree 指标应点名 D2 且从第 1 个标记起分歧，实得 %s" % (metrics.get("disagree"),))
        statuses = {"%s#%s" % (sc["id"], sc["instance"]): sc["status"] for sc in report["scenarios"]}
        problems += _expect(statuses == {"A01#1": "INCONCLUSIVE", "A01#2": "INCONCLUSIVE"},
                            "A01#1 与 A01#2 都应 INCONCLUSIVE，实得 %s" % statuses)
        for key in ("A01#1", "A01#2"):
            coverage = _instance_check(report, key, "evidence.coverage")
            cov_detail = "" if coverage is None else (coverage.get("detail") or "")
            problems += _expect(coverage is not None and coverage["status"] == "INCONCLUSIVE"
                                and "D2" in cov_detail and "顺序" in cov_detail,
                                "%s 的 evidence.coverage 应点名 D2 顺序异常，实得 %s" % (
                                    key, None if coverage is None else coverage.get("status")))
        problems += _cli_consistent(bundle, report)
        return problems

    cases.append({"name": "57-dirty-stream-order-swap", "title": "⑱c 脏标记流设备（尾部未闭合）仍参与跨机顺序核对：D2 交换 A01#2/#1 被抓到，A01#2 不再单项 PASS",
                  "build": dirty_order, "verdict": "INCONCLUSIVE", "code": 3,
                  "checks": [(None, "evidence.boundaries", "INCONCLUSIVE"), (None, "evidence.unplanned", "PASS")],
                  "extra": dirty_order_extra})

    def synth_repeat(w):
        # 同一 run_id + 同一 seed，才要求 manifestSHA256 也逐字节一致（run_id 会进 plan / device / integrity）。
        first, _executed1, rejected1 = synthesize(os.path.join(w, "n58a"), "st-n58-repeat", ["B03"], seed=20261231)
        second, _executed2, rejected2 = synthesize(os.path.join(w, "n58b"), "st-n58-repeat", ["B03"], seed=20261231)
        problems = []
        if rejected1 or rejected2:
            problems.append("合成导入被拒：%s / %s" % (rejected1, rejected2))
        for label in M.DEFAULT_DEVICES:
            path1 = _path(first, "devices", label, "events.jsonl")
            path2 = _path(second, "devices", label, "events.jsonl")
            with open(path1, "rb") as handle1, open(path2, "rb") as handle2:
                data1, data2 = handle1.read(), handle2.read()
            if data1 != data2:
                problems.append("%s 的 events.jsonl 两次不一致（%d 字节 vs %d 字节）" % (label, len(data1), len(data2)))
            elif not data1:
                problems.append("%s 的 events.jsonl 为空" % label)
        manifest1, manifest2 = _path(first, "manifest.json"), _path(second, "manifest.json")
        with open(manifest1, "rb") as handle1, open(manifest2, "rb") as handle2:
            raw1, raw2 = handle1.read(), handle2.read()
        if raw1 != raw2:
            problems.append("manifest.json 两次没有逐字节一致")
        report1, report2 = _analyze(first), _analyze(second)
        sha1, sha2 = report1["input"]["manifestSHA256"], report2["input"]["manifestSHA256"]
        raw_sha = M.sha256_file(manifest1)
        if sha1 != sha2:
            problems.append("report.input.manifestSHA256 两次不一致：%s vs %s" % (sha1, sha2))
        if sha1 != raw_sha:
            problems.append("report.input.manifestSHA256 与 manifest 实际哈希不一致：%s vs %s" % (sha1, raw_sha))
        if report1["verdict"] != "PASS" or report2["verdict"] != "PASS":
            problems.append("两次合成证据分析都应 PASS，实得 %s / %s" % (report1["verdict"], report2["verdict"]))
        report = {"verdict": "PASS" if not problems else "FAIL", "exitCode": 0 if not problems else 1,
                  "scenarios": [], "global": [], "problems": problems, "manifestSHA256": raw_sha}
        return report, problems

    def synth_repeat_extra(payload):
        _report, problems = payload
        return ["同种子两次 synthesize 逐字节核对不成立：" + item for item in problems]

    cases.append({"name": "58-synth-same-seed-repeatable", "title": "⑱d 同进程、同 seed 两次 synthesize（B03 含蓝牙链路）：六台 events.jsonl 与 manifestSHA256 逐字节一致",
                  "build": synth_repeat, "verdict": "PASS", "code": 0, "checks": (), "extra": synth_repeat_extra})
    return cases


def _dup(w):
    bundle, _r = _syn(w, "n10", ["A04"])
    raw_edit(bundle, "D2", lambda lines: lines[:400] + [lines[400]] + lines[400:])
    return bundle


def _swap(w):
    bundle, _r = _syn(w, "n11", ["A04"])
    raw_edit(bundle, "D2", lambda lines: lines[:200] + [lines[260]] + lines[200:260] + lines[261:])  # 第 261 行提前到第 201 行
    return bundle


def _truncate(w):
    bundle, _r = _syn(w, "n12", ["A04"])
    path = _path(bundle, "devices", "D5", "events.jsonl")
    with open(path, "rb") as handle:
        data = handle.read()
    with open(path, "wb") as handle:
        handle.write(data[: int(len(data) * 0.6) - 7])
    return bundle


def _corrupt(w):
    bundle, _r = _syn(w, "n13", ["A04"])
    raw_edit(bundle, "D4", lambda lines: lines[:350] + ['{"seq": 350, "t": 12'] + lines[351:])
    return bundle


def _expect(condition, what):
    return [] if condition else ["附加核对不成立：" + what]


def _boundary_assert(payload):
    _base, span, stop, results = payload
    problems = []
    for name, _overrides, report in results:
        if name == "hi":
            problems += _expect(_check(report, "A04", "sync.start")["status"] == "PASS", "上界恰等于门禁 → PASS")
        elif name == "lo":
            problems += _expect(_check(report, "A04", "sync.start")["status"] == "FAIL", "门禁低于下界 → FAIL")
        elif name == "mid":
            problems += _expect(_check(report, "A04", "sync.start")["status"] == "INCONCLUSIVE", "门禁落在区间内 → INCONCLUSIVE")
        elif name == "stop-eq":
            problems += _expect(_check(report, "D01", "estop.localStop")["status"] == "PASS", "停机时延恰等于门禁 → PASS")
        elif name == "stop-under":
            problems += _expect(_check(report, "D01", "estop.localStop")["status"] == "FAIL", "停机时延超过门禁 → FAIL")
    return problems


# ---- ⑮ 数值独立对照 ----
def numeric_checks():
    problems = []
    rng = random.Random(20261228)
    for _ in range(200):
        values = [rng.randint(0, 5_000_000) for _ in range(rng.randint(1, 60))]
        for p in (50, 95, 100):
            if A.percentile(values, p) != A.percentile_reference(values, p):
                problems.append("分位数两种定义不一致：%s %s" % (p, values))
    # 区间极差：与暴力枚举对照
    for _ in range(200):
        points = [(rng.randint(0, 1000), rng.randint(1000, 2000)) for _ in range(rng.randint(2, 6))]
        truth = []
        for _ in range(200):
            drawn = [rng.randint(lo, hi) for lo, hi in points]  # 每个点先抽一个真值，再算 max − min
            truth.append(max(drawn) - min(drawn))
        spread = A.ispread(points)
        if not all(spread[0] <= v <= spread[1] for v in truth):
            problems.append("极差区间没有盖住真实值")
        # 上下界本身可达：各点取到极值时
        hi_point = max(points, key=lambda pt: pt[1])
        lo_point = min(points, key=lambda pt: pt[0])
        if spread[1] != hi_point[1] - lo_point[0]:
            problems.append("极差上界不是 max(hi) − min(lo)")
    if (A.iverdict((1, 10), 10), A.iverdict((11, 20), 10), A.iverdict((5, 15), 10), A.iverdict(None, 10)) != ("PASS", "FAIL", "INCONCLUSIVE", "INCONCLUSIVE"):
        problems.append("区间与阈值比较的四种结果不对")
    # 时钟换算：整数纳秒与 Fraction 精确计算一致
    for _ in range(100):
        t1, t2, m = rng.randint(0, 10**12), rng.randint(0, 10**12), rng.randint(0, 10**12)
        if t2 < t1:
            t1, t2 = t2, t1
        anchor = A.probe_anchors([(t1, t2, m)])[0]
        exact_off = Fraction(t1 + t2, 2) - m
        if not (anchor.off - 1 <= exact_off <= anchor.off + 1) or anchor.err != (t2 - t1) // 2:
            problems.append("探针锚点偏移或误差与精确计算不符")
        ref = A.ref_interval(A.Alignment([anchor], 100, 120), m)
        if not (ref[0] <= t1 + (t2 - t1) // 2 <= ref[1]):
            problems.append("参考区间没有盖住往返中点")
    # 两个锚点的区间：手工算。相隔 10 s、偏移差 1000 ns = 100 ppm，恰好是漂移假设的极限
    a1, a2 = A.Anchor(0, 1000, 10, "probe"), A.Anchor(10_000_000_000, 2000, 10, "probe")
    align = A.Alignment([a1, a2], 100, 120)
    span = align.interval(5_000_000_000)
    # 中点离两个锚点各 5 s，漂移余量 100 ppm × 5 s = 500000 ns：
    # 左锚点 [1000 − 10 − 500000, 1000 + 10 + 500000]，右锚点 [2000 − 10 − 500000, 2000 + 10 + 500000]，取交集
    if span != (2000 - 10 - 500000, 1000 + 10 + 500000):
        problems.append("两锚点中点的偏移区间应为 (-498010, 501010)，实得 %s" % (span,))
    if align.anomalies or align.gaps:
        problems.append("100 ppm 漂移假设内不该判时钟异常")
    jumped = A.Alignment([a1, A.Anchor(10_000_000_000, 2000 + 400_000_000, 10, "probe")], 100, 120)
    if not jumped.anomalies or jumped.interval(5_000_000_000) is not None or jumped.interval(15_000_000_000) is None:
        problems.append("跳变 400 ms 应判时钟异常，空档内不可信、空档外可用")
    center = sum(A.ref_interval(align, 3_000_000_000)) / 2  # 两个锚点约束的中点：t + 1000
    got = align.inverse(center, 0, 10_000_000_000)
    edge = A.ref_interval(align, 0)[0]
    if got is None or abs(got - 3_000_000_000) > 2000 or align.inverse(edge - 1, 0, 10_000_000_000) is not None:
        problems.append("参考时刻反推本机时刻不准，或没有拒绝证据范围之外的参考时刻（实得 %s）" % (got,))
    return problems


# ---- 入口 ----
def run_selftest(work_dir=None, keep=False, verbose=False):
    work = work_dir or tempfile.mkdtemp(prefix="room-p7-selftest-")
    os.makedirs(work, exist_ok=True)
    failures, passed = [], 0
    for case in _cases():
        name = os.path.join(work, case["name"])
        try:
            payload = case["build"](work)
            report = payload[0] if isinstance(payload, tuple) else payload
            problems = []
            # 期望 NOT_PASS 的用例只要求总体不得 PASS（FAIL / INCONCLUSIVE / NOT_RUN 都算拦住了）；code 为 None 时不核退出码
            verdict_ok = report["verdict"] == case["verdict"] if case["verdict"] != "NOT_PASS" else report["verdict"] in _NOT_PASS
            code_ok = case["code"] is None or report["exitCode"] == case["code"]
            if not verdict_ok or not code_ok:
                problems.append("总体判定 %s（退出码 %s），期望 %s（%s）" % (report["verdict"], report["exitCode"], case["verdict"], case["code"]))
            for scenario_id, check_id, status in case["checks"]:
                if scenario_id is None:
                    found = _global(report, check_id)
                elif check_id is None:
                    found = {"status": _scenario_status(report, scenario_id)}
                else:
                    found = _check(report, scenario_id, check_id)
                if found is None or found["status"] != status:
                    problems.append("%s / %s 期望 %s，实得 %s" % (scenario_id, check_id, status, None if found is None else found["status"]))
            if case["extra"]:
                problems += case["extra"](payload)
        except Exception as exc:  # noqa: BLE001 —— 自检要把任何异常都记成失败
            import traceback
            problems = ["异常：%s\n%s" % (exc, traceback.format_exc())]
        if problems:
            failures.append((case["name"], case["title"], problems))
            print("FAIL  %s %s" % (case["name"], case["title"]))
            for item in problems:
                print("      " + str(item).replace("\n", "\n      "))
        else:
            passed += 1
            print("ok    %s %s" % (case["name"], case["title"]))
        if verbose and case["name"] not in ("23-boundary", "27-feasibility"):
            for sc in report.get("scenarios", []):
                for check in sc.get("checks", []):
                    print("        %s %s %s" % (sc["id"], check["status"], check["id"]))
    numeric = numeric_checks()
    if numeric:
        failures.append(("15-numeric", "⑮ 分位数、区间、时钟换算的独立数值对照", numeric))
        print("FAIL  15-numeric ⑮ 数值对照")
        for item in numeric[:5]:
            print("      " + item)
    else:
        passed += 1
        print("ok    15-numeric ⑮ 分位数、区间极差、时钟换算的独立数值对照")
    # 退出码一致性：三份示例报告，命令行退出码与报告一致
    from .cli import main as cli_main
    demo_cases = [("demo-pass", ["A01", "A04", "B09", "C01", "D01"], "PASS", 0), ("demo-fail", ["A04", "D09"], "FAIL", 1),
                  ("demo-inconclusive", ["C06", "B11"], "INCONCLUSIVE", 3)]
    for name, ids, verdict, code in demo_cases:
        bundle, _r = _syn(work, name, ids)
        report = _analyze(bundle)
        cli_code = cli_main(["analyze", bundle, "--quiet"])
        if (report["verdict"], report["exitCode"], cli_code) != (verdict, code, code) or not os.path.isfile(_path(bundle, "report.txt")):
            failures.append((name, "示例报告 %s" % verdict, ["报告 %s/%s，命令行退出码 %s，期望 %s/%s" % (report["verdict"], report["exitCode"], cli_code, verdict, code)]))
            print("FAIL  demo %s 期望 %s（%s）" % (name, verdict, code))
        else:
            passed += 1
            print("ok    demo %s → %s（退出码 %s，命令行一致）  %s" % (name, verdict, code, _path(bundle, "report.txt")))
    if not keep and not work_dir:
        shutil.rmtree(work, ignore_errors=True)
    print("\n自检：%d 项通过，%d 项失败。%s" % (passed, len(failures), "工作目录：" + work if (keep or work_dir) else ""))
    return not failures
