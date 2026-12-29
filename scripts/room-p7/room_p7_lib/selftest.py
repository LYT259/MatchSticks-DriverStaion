"""离线回归：固定种子的合成样本、负例、阈值边界与数值对照。

每条用例在自己的目录里建一套证据，分析后核对总体判定、退出码与关键检查项。
合成样本全部标 synthetic，不进真实实体通过统计。默认用小型数据（A05 之外都是单局场景）。
"""
from __future__ import annotations

import io
import json
import os
import random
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
            if report["verdict"] != case["verdict"] or report["exitCode"] != case["code"]:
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
