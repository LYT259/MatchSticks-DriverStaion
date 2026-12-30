"""证据目录读写：建计划、写设备导出、导入、装载。

目录布局（docs/protocol/room-p7-evidence.md）：
  <bundle>/plan.json                     本次测试计划（也是身份与版本的基准）
  <bundle>/devices/<编号>/device.json    匿名编号、平台、角色、应用版本与完整提交 SHA、时钟域
  <bundle>/devices/<编号>/events.jsonl   本机单调时钟事件序列，每行一条
  <bundle>/devices/<编号>/integrity.json 采集端留下的完整性凭据（SHA-256、行数、首末序号、截断标记）
  <bundle>/prober/P0/prober.json         探针机（可选）：
  <bundle>/prober/P0/probe.jsonl         每次 ping 的发出与收到时刻（探针机自己的时钟）
  <bundle>/manifest.json                 导入后登记的全部文件与 SHA-256

导入只做三件事：核对身份与归属（计划里的编号、角色、成员号、构建版本、提交 SHA、运行编号）、扫描隐私、
核对采集端完整性凭据；任何一样不过就拒绝导入、不拷贝任何文件。分析器另有一套独立的完整性核对，
针对「导入之后被改动」与「导入前就被动过手脚但凭据也一并重算」的情况。
"""
from __future__ import annotations

import json
import os
import shutil

from . import model as M
from . import TOOL_NAME, TOOL_VERSION

CLOCK_DOMAIN = "DispatchTime.uptimeNanoseconds"
SYNTHETIC_STAMP = "2026-01-01T00:00:00Z"


def params_block(overrides=None):
    """实验参数（带来源与核定状态）。overrides 只改 value，来源照写。"""
    from .catalog import DEFAULT_PARAMS
    out = {}
    for name, entry in DEFAULT_PARAMS.items():
        item = dict(entry)
        item["scope"] = "蓝牙原型门禁" if entry.get("basis") == "adr0030-gate" else "实验参数（未核定）"
        if overrides and name in overrides:
            item["value"] = overrides[name]
            item["source"] = "%s；本次运行显式覆盖为 %s" % (entry["source"], overrides[name])
        out[name] = item
    return out


def default_devices(bluetooth_direction="A", interfaces=None):
    """六台电脑的匿名身份骨架：D1 房主，D2–D6 成员。interfaces: {label: {kind: bool}}。"""
    from .catalog import DEFAULT_ALIGNMENT  # noqa: F401 （保持导入关系清晰）
    devices = []
    for index, label in enumerate(M.DEFAULT_DEVICES):
        role = "host" if index == 0 else "member"
        iface = dict(interfaces.get(label, {})) if interfaces and label in interfaces else {k: True for k in M.LINK_KINDS}
        if bluetooth_direction == "none":
            iface["bluetooth"] = False
        bt = "none" if not iface.get("bluetooth") else ("peripheral" if role == "host" and bluetooth_direction != "B" else
                                                        "central" if role == "host" else
                                                        "central" if bluetooth_direction != "B" else "peripheral")
        devices.append({
            "label": label, "kind": "ds", "role": role, "memberID": index + 1,
            "platform": {"family": "macOS", "version": "", "distribution": None},
            "bluetoothRole": bt, "interfaces": {k: bool(iface.get(k)) for k in M.LINK_KINDS},
            "clock": {"domain": CLOCK_DOMAIN, "probeDomain": CLOCK_DOMAIN, "pausesDuringSleep": True},
            "evidenceDir": label,
        })
    return devices


def new_plan(run_id, scenarios, devices, params=None, alignment=None, synthetic=False, seed=0, app=None):
    from .catalog import DEFAULT_ALIGNMENT
    return {
        "format": M.FORMAT_PLAN, "version": M.FORMATS_VERSION, "tool": "%s %s" % (TOOL_NAME, TOOL_VERSION),
        "testRunID": run_id, "createdAt": SYNTHETIC_STAMP if synthetic else _now(), "synthetic": synthetic, "seed": seed,
        "app": app or {"version": "", "commitSHA": ""},
        "scenarioSet": "adr0031-p7-v1",
        "scenarioIds": [sc["id"] for sc in scenarios],
        "scenarios": scenarios,
        "devices": devices,
        "alignment": dict(DEFAULT_ALIGNMENT, **(alignment or {})),
        "params": params if params is not None else params_block(),
    }


def _now():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_plan(bundle_dir, plan):
    M.write_text(os.path.join(bundle_dir, "plan.json"), M.dump_json(plan) + "\n")


def events_text(events):
    return "".join(json.dumps(event, ensure_ascii=False, separators=(",", ":")) + "\n" for event in events)


def device_info(dev, run_id, app, synthetic, bt_role):
    return {
        "format": M.FORMAT_DEVICE, "version": M.FORMATS_VERSION, "testRunID": run_id, "label": dev.label, "kind": "ds",
        "role": dev.role, "memberID": dev.member_id, "platform": dev.platform, "app": app, "bluetoothRole": bt_role,
        "interfaces": {k: bool(dev.hardware[k]) for k in M.LINK_KINDS},
        "clock": {"domain": CLOCK_DOMAIN, "probeDomain": CLOCK_DOMAIN, "pausesDuringSleep": True},
        "capturedAt": SYNTHETIC_STAMP if synthetic else _now(), "synthetic": synthetic,
    }


def integrity_file(run_id, label, events_path, synthetic):
    with open(events_path, "rb") as handle:
        data = handle.read()
    lines = data.count(b"\n")
    first = last = None
    if lines:
        first = json.loads(data.split(b"\n", 1)[0])["seq"]
        last = json.loads(data.rstrip(b"\n").rsplit(b"\n", 1)[-1])["seq"]
    import hashlib
    return {
        "format": M.FORMAT_INTEGRITY, "version": M.FORMATS_VERSION, "label": label, "testRunID": run_id,
        "files": {"events.jsonl": {"sha256": hashlib.sha256(data).hexdigest(), "lines": lines, "bytes": len(data)}},
        "firstSeq": first, "lastSeq": last, "truncated": False, "clockAnomalies": 0,
        "writtenAt": SYNTHETIC_STAMP if synthetic else _now(),
    }


def write_device_export(directory, info, events, run_id, synthetic):
    """写一台设备的导出目录（device.json + events.jsonl + integrity.json）。"""
    if os.path.exists(directory):
        shutil.rmtree(directory)
    os.makedirs(directory)
    M.write_text(os.path.join(directory, "device.json"), M.dump_json(info) + "\n")
    events_path = os.path.join(directory, "events.jsonl")
    M.write_text(events_path, events_text(events))
    M.write_text(os.path.join(directory, "integrity.json"),
                 M.dump_json(integrity_file(run_id, info["label"], events_path, synthetic)) + "\n")


def write_prober_export(directory, prober, run_id, synthetic):
    if os.path.exists(directory):
        shutil.rmtree(directory)
    os.makedirs(directory)
    info = {"format": M.FORMAT_PROBER, "version": M.FORMATS_VERSION, "testRunID": run_id, "label": M.PROBER_LABEL,
            "kind": "prober", "clock": {"domain": CLOCK_DOMAIN}, "synthetic": synthetic,
            "capturedAt": SYNTHETIC_STAMP if synthetic else _now()}
    M.write_text(os.path.join(directory, "prober.json"), M.dump_json(info) + "\n")
    M.write_text(os.path.join(directory, "probe.jsonl"), events_text(prober.lines))


def export_sim(sim, export_dir, run_id, app, synthetic=True):
    """把一次仿真写成「每台设备一个导出目录 + 探针机目录」。返回导出目录表。"""
    if os.path.exists(export_dir):
        shutil.rmtree(export_dir)
    os.makedirs(export_dir)
    for dev in sim.all_devices():
        bt = "none" if not dev.hardware["bluetooth"] else ("peripheral" if dev.role == "host" else "central")
        write_device_export(os.path.join(export_dir, dev.label), device_info(dev, run_id, app, synthetic, bt), dev.events, run_id, synthetic)
    if sim.prober is not None:
        write_prober_export(os.path.join(export_dir, M.PROBER_LABEL), sim.prober, run_id, synthetic)
    return sorted(os.listdir(export_dir))


# ---- 导入 ----
def device_import_problems(plan, export_dir, label):
    """导入前的全部核对：文件齐全、格式与字段、隐私、身份与归属、版本统一、合成标记、采集端完整性、记录可解析。
    返回 (问题描述列表, 解析出的事件数)；问题描述为空才允许导入。"""
    problems = []
    info_path = os.path.join(export_dir, "device.json")
    events_path = os.path.join(export_dir, "events.jsonl")
    if not os.path.isfile(info_path) or not os.path.isfile(events_path):
        return ["导出目录缺少 device.json 或 events.jsonl：%s" % export_dir], 0
    try:
        info, info_text = M.read_json(info_path)
    except (ValueError, OSError) as exc:
        return ["device.json 不是合法 JSON（%s）" % exc], 0
    if not isinstance(info, dict) or info.get("format") != M.FORMAT_DEVICE or info.get("version") != M.FORMATS_VERSION:
        return ["device.json 的格式或版本不是 %s v%d" % (M.FORMAT_DEVICE, M.FORMATS_VERSION)], 0
    problems += ["device.json：%s" % item for item in M.validate_device_fields(info)]
    problems += ["device.json：%s" % item for item in M.privacy_scan(info)]
    expected = None
    for dev in plan.get("devices", []):
        if isinstance(dev, dict) and dev.get("label") == label:
            expected = dev
    if expected is None:
        return ["计划里没有设备 %s：不认识来源，拒绝导入" % label], 0
    if info.get("label") != label:
        problems.append("device.json 的编号是 %r，与导入的 %s 不符" % (info.get("label"), label))
    if info.get("testRunID") != plan.get("testRunID"):
        problems.append("testRunID 是 %r，不是本次运行 %s：运行编号混入" % (info.get("testRunID"), plan.get("testRunID")))
    for name in ("role", "memberID", "bluetoothRole"):
        if info.get(name) != expected.get(name):
            problems.append("%s 是 %r，计划里是 %r" % (name, info.get(name), expected.get(name)))
    if M.platform_key(info.get("platform")) != M.platform_key(expected.get("platform")):
        problems.append("平台版本与计划不符：%r vs %r" % (info.get("platform"), expected.get("platform")))
    app = info.get("app") if isinstance(info.get("app"), dict) else {}
    if app.get("version") != plan["app"]["version"] or app.get("commitSHA") != plan["app"]["commitSHA"]:
        problems.append("应用构建版本或提交 SHA 与计划不统一：%r vs %r" % (app, plan.get("app")))
    if type(info.get("synthetic")) is not bool or info.get("synthetic") != plan.get("synthetic"):
        problems.append("synthetic 标记与计划不一致（%r vs %r）：合成样本不得混入真实运行，反之亦然" % (info.get("synthetic"), plan.get("synthetic")))
    integrity_problems, _ = M.check_device_integrity(export_dir, label, plan.get("testRunID"))
    problems += integrity_problems
    with open(events_path, "r", encoding="utf-8", errors="strict") as handle:
        text = handle.read()
    parsed = M.parse_events(text, label)
    for item in parsed.problems:
        problems.append("events.jsonl：%s" % item["detail"])
    if not parsed.events:
        problems.append("events.jsonl 没有任何事件")
    return problems, len(parsed.events)


def import_device(bundle_dir, plan, export_dir, label):
    """把一台设备的导出目录导入证据目录。返回 (是否成功, 问题描述)。不成功时不拷贝任何文件。"""
    problems, _count = device_import_problems(plan, export_dir, label)
    if problems:
        return False, problems
    target = os.path.join(bundle_dir, "devices", label)
    if os.path.exists(target):
        shutil.rmtree(target)
    shutil.copytree(export_dir, target)
    for name in os.listdir(target):  # 只留三份约定文件，别把别的东西带进证据目录
        if name not in ("device.json", "events.jsonl", "integrity.json"):
            path = os.path.join(target, name)
            os.remove(path) if os.path.isfile(path) or os.path.islink(path) else shutil.rmtree(path)
    return True, []


def import_prober(bundle_dir, plan, export_dir):
    info_path = os.path.join(export_dir, "prober.json")
    probe_path = os.path.join(export_dir, "probe.jsonl")
    if not os.path.isfile(info_path) or not os.path.isfile(probe_path):
        return False, ["探针机导出目录缺少 prober.json 或 probe.jsonl"]
    try:
        info, _ = M.read_json(info_path)
    except (ValueError, OSError) as exc:
        return False, ["prober.json 不是合法 JSON（%s）" % exc]
    if not isinstance(info, dict) or info.get("format") != M.FORMAT_PROBER or info.get("testRunID") != plan.get("testRunID"):
        return False, ["prober.json 格式不对，或 testRunID 不是本次运行"]
    target = os.path.join(bundle_dir, "prober", M.PROBER_LABEL)
    if os.path.exists(target):
        shutil.rmtree(target)
    shutil.copytree(export_dir, target)
    return True, []


def write_manifest(bundle_dir, run_id, extra=None):
    manifest = M.build_manifest(bundle_dir, run_id, extra)
    M.write_text(os.path.join(bundle_dir, "manifest.json"), M.dump_json(manifest) + "\n")
    return manifest


# ---- 装载 ----
class Bundle:
    """分析器读到的证据目录：计划、六台设备、探针机，以及装载阶段发现的问题。"""

    def __init__(self, bundle_dir):
        self.dir = bundle_dir
        self.plan = M.load_plan(os.path.join(bundle_dir, "plan.json"))
        problems = M.validate_plan(self.plan)
        if problems:
            raise M.Fatal("计划不成立：\n  - " + "\n  - ".join(problems))
        self.manifest_problems, self.manifest = M.check_manifest(bundle_dir)
        self.devices = {}
        self.absent = []
        self.identity_problems = []
        self.privacy_problems = []
        self.prober = None
        run_id = self.plan.get("testRunID")
        for entry in self.plan.get("devices", []):
            if not isinstance(entry, dict) or entry.get("kind", "ds") != "ds":
                continue
            label = entry.get("label")
            directory = os.path.join(bundle_dir, "devices", str(entry.get("evidenceDir") or label))
            device = M.Device(label)
            self.devices[label] = device
            if not os.path.isfile(os.path.join(directory, "events.jsonl")):
                device.problem("unknown", "events.jsonl", "missing", "设备 %s 没有导入证据（缺 events.jsonl）" % label)
                self.absent.append(label)
                continue
            info_path = os.path.join(directory, "device.json")
            info = None
            if os.path.isfile(info_path):
                try:
                    info, _ = M.read_json(info_path)
                except (ValueError, OSError) as exc:
                    device.problem("damaged", "device.json", "json", "不是合法 JSON（%s）" % exc)
            else:
                device.problem("unknown", "device.json", "missing", "设备 %s 没有 device.json" % label)
                self.absent.append(label)
            device.info = info if isinstance(info, dict) else None
            if isinstance(info, dict):
                for item in M.privacy_scan(info):
                    self.privacy_problems.append("设备 %s 的 device.json：%s" % (label, item))
                for item in self.identity_problems_for(info, entry, run_id, self.plan.get("app")):
                    self.identity_problems.append("设备 %s：%s" % (label, item))
            try:
                text = M.read_text(os.path.join(directory, "events.jsonl"))
            except (OSError, UnicodeDecodeError) as exc:
                device.problem("damaged", "events.jsonl", "read", "读不出来（%s）" % exc)
                text = ""
            loaded = M.parse_events(text, label)
            device.events = loaded.events
            device.problems.extend(loaded.problems)
            device.bad_lines = loaded.bad_lines
            device.invalid_events = loaded.invalid_events
            device.unknown_events = loaded.unknown_events
            device.reversed = loaded.reversed
            device.seq_gaps = loaded.seq_gaps
            device.seq_duplicates = loaded.seq_duplicates
            device.missing_newline = loaded.missing_newline
            device.lines = loaded.lines
            for item in device.problems:
                if item["rule"] == "privacy":
                    self.privacy_problems.append("设备 %s：%s" % (label, item["detail"]))
            integrity_problems, device.integrity = M.check_device_integrity(directory, label, run_id)
            for item in integrity_problems:
                device.problem("damaged", "integrity.json", "deviceIntegrity", item)
        prober_dir = os.path.join(bundle_dir, "prober", M.PROBER_LABEL)
        if os.path.isfile(os.path.join(prober_dir, "probe.jsonl")):
            self.prober = self._load_prober(prober_dir)

    @staticmethod
    def identity_problems_for(info, entry, run_id, plan_app):
        out = []
        if info.get("testRunID") != run_id:
            out.append("testRunID 是 %r，不是本次运行（运行编号混入）" % (info.get("testRunID"),))
        for name in ("label", "role", "memberID", "bluetoothRole"):
            if info.get(name) != entry.get(name):
                out.append("%s 是 %r，计划里是 %r" % (name, info.get(name), entry.get(name)))
        if M.platform_key(info.get("platform")) != M.platform_key(entry.get("platform")):
            out.append("平台版本与计划不符：%r vs %r" % (info.get("platform"), entry.get("platform")))
        app = info.get("app") if isinstance(info.get("app"), dict) else {}
        plan_app = plan_app if isinstance(plan_app, dict) else {}
        if app.get("version") != plan_app.get("version") or app.get("commitSHA") != plan_app.get("commitSHA"):
            out.append("应用构建版本或提交 SHA 与计划不统一：%r vs %r" % (app, plan_app))
        return out

    def _load_prober(self, prober_dir):
        samples = {}
        bad = 0
        try:
            text = M.read_text(os.path.join(prober_dir, "probe.jsonl"))
        except (OSError, UnicodeDecodeError):
            return {"samples": samples, "problems": ["probe.jsonl 读不出来"]}
        tx, rx = {}, {}
        for line in text.split("\n"):
            if not line:
                continue
            try:
                obj = M.strict_loads(line)
            except ValueError:
                bad += 1
                continue
            if not isinstance(obj, dict) or M.as_int(obj.get("t")) is None or M.as_int(obj.get("id")) is None:
                bad += 1
                continue
            if obj.get("dir") == "tx":
                tx[(obj.get("dev"), obj["id"])] = obj["t"]
            elif obj.get("dir") == "rx":
                rx[(obj.get("dev"), obj["id"])] = obj["t"]
        by_id = {}
        for key, t1 in tx.items():
            t2 = rx.get(key)
            if t2 is not None and t2 >= t1:
                by_id[key] = (t1, t2)
                samples.setdefault(key[0], []).append((t1, t2))
        samples = {label: sorted(values) for label, values in samples.items()}
        problems = ["probe.jsonl 有 %d 行读不出来" % bad] if bad else []
        return {"samples": samples, "by_id": by_id, "problems": problems}
