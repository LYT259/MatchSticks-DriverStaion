"""room-p7 证据模型：格式版本、严格读取、隐私扫描、计划与设备身份校验、完整性核对。

证据文件是外部输入：字段缺失、类型不对、几份文件彼此对不上，都不能让工具崩溃，也不能悄悄跳过。
这里的读取函数只做两件事：严格取值（type(x) is int 这类，不走 Python 把 bool 当 int 的宽松规则），
把读到的东西原样交回，并把不对劲的地方列成问题。问题怎么处置由分析器决定。
"""
from __future__ import annotations

import hashlib
import json
import os
import re

from . import TOOL_NAME, TOOL_VERSION

# ---- 格式与版本 ----
FORMAT_PLAN = "room-p7-plan"
FORMAT_DEVICE = "room-p7-device"
FORMAT_INTEGRITY = "room-p7-integrity"
FORMAT_MANIFEST = "room-p7-manifest"
FORMAT_PROBER = "room-p7-prober"
FORMAT_REPORT = "room-p7-report"
FORMATS_VERSION = 1
EVENTS_VERSION = 1

NS = 1_000_000_000
MAX_INT = (1 << 63) - 1  # 时刻与序号只认 2^63 以内的非负整数：承重的相减都落在有符号 64 位里

STATUSES = ("PASS", "FAIL", "INCONCLUSIVE", "NOT_RUN")
# 严重程度：安全失败最高优先级，其他统计指标通过不能覆盖它
SEVERITIES = ("info", "safety")
# 总体判定的优先顺序：越靠前越优先
VERDICT_ORDER = ("FAIL", "INCONCLUSIVE", "NOT_RUN", "PASS")
EXIT_CODES = {"PASS": 0, "FAIL": 1, "INCONCLUSIVE": 3, "NOT_RUN": 3}

LINK_KINDS = ("ethernet", "wifi", "bluetooth")
LINK_STATES = ("connecting", "available", "down", "protocolConflict")
ROLES = ("host", "member")
DEVICE_KINDS = ("ds", "robotObserver")
OS_FAMILIES = ("macOS", "Windows", "Linux")
BT_ROLES = ("peripheral", "central", "none")
# 四个比赛阶段切点；键名沿用 Tests/DSCoreRoomBenchEvidence 的 ScheduleEdge.edgeKey
EDGES = ("start", "transition", "teleop", "end")
EDGE_KEYS = {"start": "autoEnable", "transition": "transitionDisable", "teleop": "teleopEnable", "end": "endDisable"}
EDGE_TITLES = {"start": "起跑（Auto 使能）", "transition": "Transition（失能）", "teleop": "Teleop（再使能）", "end": "结束（失能）"}
PHASES = ("lobby", "countdown", "auto", "transition", "teleop", "finished")
MESSAGE_KINDS = ("heartbeat", "safetyState", "station", "ready", "countdown", "matchStart", "phase", "abort",
                 "snapshot", "join", "rejoin", "joinAccept", "rejected", "log", "diagnostic", "emergency")
# 可核实的时间对齐来源。房主时间轴、系统墙钟这类「某台机器自己说的」不算，见 docs/protocol/room-p7-evidence.md
VERIFIABLE_SOURCES = ("probe", "ntp", "ptp", "gps", "common-signal")
DEFAULT_DEVICES = ["D1", "D2", "D3", "D4", "D5", "D6"]
PROBER_LABEL = "P0"
SHA40 = re.compile(r"^[0-9a-f]{40}$")
RUN_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
LABEL = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,15}$")

LINK_KIND_SPEC = "enum:" + ",".join(LINK_KINDS)
PHASE_SPEC = "enum:" + ",".join(PHASES)

# 每种事件必须存在的字段及读取类型。证据字段被改成字符串 / 布尔 / 负数时在这里就拦下。
# ? 结尾 = 可选；|null = 允许 null；posint = 正整数（≥ 1）。
EVENT_SPECS = {
    "scenario": {"id": "str", "instance": "posint", "state": "enum:begin,end"},
    "probe": {"id": "int", "dir": "enum:rx,tx"},
    "anchor": {"ref": "str", "refTimeNs": "int", "errNs": "int", "src": "str"},
    "clock": {"domain": "str", "probeDomain": "str?"},
    "clockAnomaly": {"detail": "str"},
    "iface": {"kind": LINK_KIND_SPEC, "available": "bool"},
    "link": {"peer": "int", "kind": LINK_KIND_SPEC, "inst": "int", "state": "enum:" + ",".join(LINK_STATES), "reason": "str?"},
    "room": {"state": "enum:outside,joining,inRoom,reconnecting", "role": "enum:host,member,none",
             "memberID": "int", "attachmentID": "int"},
    "station": {"member": "int", "station": "int|null", "revision": "int"},
    "ready": {"member": "int", "ready": "bool", "revision": "int", "source": "enum:host,local"},
    "state": {"revision": "int", "fp": "int", "matchID": "int", "phase": PHASE_SPEC},
    "match": {"state": "enum:idle,armed,running,finished,aborted", "matchID": "int", "reason": "str?"},
    "key": {"key": "enum:space,return,backspace", "scope": "enum:foreground,global"},
    "latch": {"latched": "bool", "source": "enum:localKey,remoteEvent,manualReset,network,other",
              "origin": "int|null", "incidentSeq": "int|null"},
    "safety": {"output": "enum:disable,estop,enable,none", "reason": "str"},
    "controlOut": {"enabled": "bool", "mode": "int", "estop": "bool", "ctlSeq": "int?"},
    "robotLink": {"connected": "bool", "robotEstop": "bool", "watchdogTripped": "bool",
                  "txHz": "num", "rxHz": "num", "lossStreak": "int"},
    "robotObs": {"enabled": "bool", "estop": "bool", "mode": "int", "watchdog": "bool", "ctlSeq": "int"},
    "presence": {"peer": "int", "state": "enum:online,offline,unknown", "evidence": "str"},
    "discovery": {"state": "enum:start,hit,stop,fail", "attempt": "int"},
    "leakScan": {"scope": "str", "frames": "int", "hits": "int"},
    "badFrame": {"link": "str?", "action": "enum:rejected,accepted", "detail": "str?"},
    "note": {"text": "str"},
    # msg 按方向与消息种类另有一套规则，见 check_msg_event
    "msg": {},
}


# ---- 严格 JSON ----
class Fatal(Exception):
    """没法分析（退出码 2）：参数、路径或证据目录本身不可用。"""


def _no_duplicates(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError("重复的键 %r" % key)
        obj[key] = value
    return obj


def _reject_constant(name):
    raise ValueError("非法数值 " + name)


def strict_loads(text):
    """JSON 文本 → 对象。重复键、NaN / Infinity 一律拒绝。"""
    return json.loads(text, object_pairs_hook=_no_duplicates, parse_constant=_reject_constant)


def is_int(value):
    return type(value) is int


def as_int(value, maximum=MAX_INT):
    """只认不带小数点、不是布尔、不超过上限的非负整数。"""
    if type(value) is not int or value < 0 or value > maximum:
        return None
    return value


def is_num(value):
    return type(value) in (int, float) and value == value and value not in (float("inf"), float("-inf"))


def read_json(path):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    return strict_loads(text), text


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def sha256_text(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def dump_json(obj):
    """规范化 JSON 文本：键排序、无多余空白、非 ASCII 原样保留（中文可读）。"""
    return json.dumps(obj, sort_keys=True, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def write_text(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)


def read_text(path):
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read()


def ms(ns_value):
    """纳秒 → 毫秒，保留 3 位小数；只在最后一步换算。"""
    return round(ns_value / 1e6, 3)


# ---- 隐私扫描 ----
# 禁止进入证据的内容：凭证、真实机器标识、个人路径、硬件序列号、私有网络信息、个人数据。
FORBIDDEN_KEYS = ("resumetoken", "membershipid", "membership", "deviceid", "hostname", "computername",
                  "serialnumber", "serial", "macaddress", "password", "passwd", "token", "secret",
                  "credential", "apikey", "username", "email", "address")
# deviceID（随机安装标识）是 UUID；membershipID 是 32 位十六进制；两者都按凭证对待，不入证据
VALUE_PATTERNS = [
    ("IPv4 地址", re.compile(r"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])"), False),
    # IPv6：压缩写法（含 ::）或完整的 8 组；时刻 10:00:00 只有 3 组，不会误中
    ("IPv6 地址", re.compile(r"::[0-9a-f]{1,4}|[0-9a-f]{1,4}::|(?<![0-9a-f:])(?:[0-9a-f]{1,4}:){7}[0-9a-f]{1,4}(?![0-9a-f:])"), True),
    ("MAC 地址", re.compile(r"(?<![0-9a-f])(?:[0-9a-f]{2}:){5}[0-9a-f]{2}(?![0-9a-f])"), True),
    ("UUID（可能是设备标识）", re.compile(r"(?<![0-9a-f-])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![0-9a-f-])"), True),
    ("128 位标识（可能是 membershipID）", re.compile(r"(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])"), True),
    ("个人路径", re.compile(r"/Users/|/home/[A-Za-z0-9_]|[A-Za-z]:\\Users\\|[A-Za-z]:\\Users\\"), False),
    ("邮箱", re.compile(r"[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}"), False),
]
# 十六进制的几条不分大小写；Inline 的 (?i) 在 Python 3.11+ 不允许出现在表达式中间，所以用编译标志
VALUE_PATTERNS = [(label, re.compile(pattern.pattern, re.IGNORECASE if insensitive else 0))
                  for label, pattern, insensitive in VALUE_PATTERNS]
# 允许出现点分四段的字段：操作系统版本号（如 Windows 10.0.26100.4061）
IP_EXEMPT_PATHS = (("platform", "version"),)


def _norm_key(key):
    return re.sub(r"[^a-z0-9]", "", key.lower())


def _key_forbidden(key):
    norm = _norm_key(key)
    return any(norm == item or (len(item) > 4 and norm.startswith(item)) for item in FORBIDDEN_KEYS)


def _scan_value(value, path, out):
    if isinstance(value, dict):
        for key, child in value.items():
            if _key_forbidden(key):
                out.append("字段 %s 属于禁止记录的内容（凭证、真实机器标识或个人信息）" % "/".join(path + (key,)))
            _scan_value(child, path + (key,), out)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            _scan_value(child, path + (str(index),), out)
    elif isinstance(value, str):
        exempt = tuple(path[-2:]) in IP_EXEMPT_PATHS
        for label, pattern in VALUE_PATTERNS:
            if exempt and label.startswith("IPv4"):
                continue
            if pattern.search(value):
                out.append("%s 出现%s" % ("/".join(path) or "(根)", label))


def privacy_scan(obj):
    """递归扫描一份已解析的 JSON 对象，返回问题描述（不含命中的值本身）。"""
    out = []
    _scan_value(obj, (), out)
    return out


def privacy_scan_text(text, where):
    """对非 JSON 文本（如损坏行）做兜底扫描。"""
    out = []
    for label, pattern in VALUE_PATTERNS:
        if pattern.search(text):
            out.append("%s 出现%s" % (where, label))
    return out


# ---- 计划 ----
def load_plan(path):
    if not os.path.isfile(path):
        raise Fatal("找不到计划文件：%s" % path)
    try:
        plan, _ = read_json(path)
    except (ValueError, OSError) as exc:
        raise Fatal("计划文件不是合法 JSON：%s（%s）" % (path, exc))
    if not isinstance(plan, dict) or plan.get("format") != FORMAT_PLAN:
        raise Fatal("不是 %s 计划文件：%s" % (FORMAT_PLAN, path))
    if plan.get("version") != FORMATS_VERSION:
        raise Fatal("计划版本不支持：%r（工具支持 %d）" % (plan.get("version"), FORMATS_VERSION))
    return plan


def validate_plan(plan):
    """计划本身的结构校验，返回问题描述（空 = 合法）。"""
    from .catalog import SCENARIO_BY_ID
    problems = []

    def need(cond, message):
        if not cond:
            problems.append(message)

    run_id = plan.get("testRunID")
    need(isinstance(run_id, str) and RUN_ID.match(run_id) is not None, "testRunID 缺失或格式不对（字母数字、点、下划线、连字符，至多 64 字符）")
    app = plan.get("app")
    need(isinstance(app, dict), "缺少 app（统一的应用构建版本与提交 SHA）")
    if isinstance(app, dict):
        need(isinstance(app.get("version"), str) and app.get("version") != "", "app.version 缺失")
        need(isinstance(app.get("commitSHA"), str) and SHA40.match(app.get("commitSHA", "")) is not None,
             "app.commitSHA 必须是完整的 40 位提交 SHA")
    need(type(plan.get("synthetic")) is bool, "synthetic 必须是布尔值")
    need(as_int(plan.get("seed")) is not None, "seed 必须是非负整数")

    devices = plan.get("devices")
    need(isinstance(devices, list), "devices 必须是数组")
    hosts, members, labels, ids = [], [], set(), set()
    if isinstance(devices, list):
        for dev in devices:
            problems.extend("devices[%s]：%s" % (dev.get("label", "?"), item) for item in validate_device_fields(dev, require_app=False))
            if isinstance(dev, dict) and dev.get("app") is not None and dev["app"] != plan.get("app"):
                problems.append("devices[%s]：另写的 app 与计划顶层 app 不一致（六台必须同一构建）" % dev.get("label", "?"))
            label = dev.get("label") if isinstance(dev, dict) else None
            if isinstance(label, str):
                need(label not in labels, "设备编号重复：%s" % label)
                labels.add(label)
            if not isinstance(dev, dict):
                continue
            if dev.get("kind", "ds") != "ds":
                continue
            member_id = as_int(dev.get("memberID"))
            if member_id is not None:
                need(member_id not in ids, "memberID 重复：%d" % member_id)
                ids.add(member_id)
            if dev.get("role") == "host":
                hosts.append(dev)
            elif dev.get("role") == "member":
                members.append(dev)
        need(len(hosts) == 1, "六机计划必须恰好有 1 名房主（现有 %d 名）" % len(hosts))
        need(len(members) == 5, "六机计划必须恰好有 5 名成员（现有 %d 名）" % len(members))
        if len(hosts) == 1:
            need(as_int(hosts[0].get("memberID")) == 1, "房主的 memberID 必须是 1")
        need(sorted(as_int(d.get("memberID")) or 0 for d in members) == [2, 3, 4, 5, 6], "成员的 memberID 必须是 2–6")
        # 蓝牙方向：方向 A = 房主 Peripheral、成员 Central；方向 B 相反
        host_bt = hosts[0].get("bluetoothRole") if len(hosts) == 1 else None
        for dev in members:
            mine = dev.get("bluetoothRole")
            if host_bt == "peripheral":
                need(mine in ("central", "none"), "成员 %s 的蓝牙角色必须与房主相反（方向 A：成员 Central）" % dev.get("label"))
            elif host_bt == "central":
                need(mine in ("peripheral", "none"), "成员 %s 的蓝牙角色必须与房主相反（方向 B：成员 Peripheral）" % dev.get("label"))
            elif host_bt == "none":
                need(mine == "none", "房主没有蓝牙角色时成员 %s 也不该有" % dev.get("label"))

    scenarios = plan.get("scenarios")
    need(isinstance(scenarios, list) and len(scenarios) > 0, "scenarios 必须是非空数组")
    if isinstance(scenarios, list):
        seen = set()
        for sc in scenarios:
            if not isinstance(sc, dict):
                problems.append("场景条目必须是对象")
                continue
            sid = sc.get("id")
            need(isinstance(sid, str) and sid not in seen, "场景 id 缺失或重复：%r" % sid)
            seen.add(sid)
            need(isinstance(sid, str) and sid in SCENARIO_BY_ID, "场景 %s 不在场景矩阵里（用 catalog 查看）" % sid)
            need(as_int(sc.get("repeats")) is not None and as_int(sc.get("repeats")) >= 1, "场景 %s 的 repeats 必须 ≥ 1" % sid)
            need(as_int(sc.get("seed")) is not None, "场景 %s 缺少 seed" % sid)

    params = plan.get("params")
    need(isinstance(params, dict), "缺少 params（显式实验参数）")
    if isinstance(params, dict):
        for name in ("heartbeatIntervalMs", "proofLifetimeMs", "peerTimeoutMs", "stateConfirmationTimeoutMs",
                     "allLinksLostDisableLimitMs",
                     "localStopLimitMs", "hostAbortLimitMs", "syncSpreadP95LimitMs", "syncSpreadMaxLimitMs",
                     "minMatches", "minDurationMinutes", "controlPacketMaxGapMs"):
            entry = params.get(name)
            need(isinstance(entry, dict) and is_num(entry.get("value")) and entry.get("value") > 0
                 and isinstance(entry.get("source"), str) and type(entry.get("ratified")) is bool,
                 "参数 %s 缺失，或没有 value / source / ratified" % name)
        hb, proof, timeout = (params.get(k, {}).get("value") if isinstance(params.get(k), dict) else None
                              for k in ("heartbeatIntervalMs", "proofLifetimeMs", "peerTimeoutMs"))
        if all(is_num(v) for v in (hb, proof, timeout)):
            need(proof > hb, "proofLifetimeMs 必须大于 heartbeatIntervalMs（ADR-0031 §4）")
            need(proof < timeout, "proofLifetimeMs 必须小于 peerTimeoutMs（ADR-0031 §4）")
    alignment = plan.get("alignment")
    need(isinstance(alignment, dict), "缺少 alignment（时间对齐设置）")
    if isinstance(alignment, dict):
        need(isinstance(alignment.get("method"), str) and alignment.get("method") != "", "alignment.method 缺失")
        for name in ("maxUncertaintyMs", "maxDriftPpm", "maxExtrapolateS"):
            need(is_num(alignment.get(name)) and alignment.get(name) > 0, "alignment.%s 必须是正数" % name)
    return problems


def platform_key(platform):
    """平台字段规范化：(family, version, distribution)。缺省的 distribution 与显式 null 视为相同。"""
    if not isinstance(platform, dict):
        return None
    return (platform.get("family"), platform.get("version"), platform.get("distribution"))


def validate_device_fields(dev, require_app=True):
    """一台设备在计划里 / device.json 里的字段校验，返回问题描述。
    device.json 必须自带构建版本与完整提交 SHA；计划里的设备条目以计划顶层 app 为准（require_app=False）。"""
    problems = []
    if not isinstance(dev, dict):
        return ["不是对象"]
    label = dev.get("label")
    if not (isinstance(label, str) and LABEL.match(label) is not None):
        problems.append("label 必须是 1–16 位字母数字、下划线或连字符（匿名编号，不是主机名）")
    if dev.get("kind", "ds") not in DEVICE_KINDS:
        problems.append("kind 只能是 ds 或 robotObserver")
    if dev.get("kind", "ds") != "ds":
        return problems
    if dev.get("role") not in ROLES:
        problems.append("role 只能是 host 或 member")
    if as_int(dev.get("memberID")) is None:
        problems.append("memberID 缺失或不是非负整数")
    platform = dev.get("platform")
    if not isinstance(platform, dict) or platform.get("family") not in OS_FAMILIES or not isinstance(platform.get("version"), str):
        problems.append("platform 缺失，或 family 不是 %s，或 version 不是文本" % "/".join(OS_FAMILIES))
    app = dev.get("app")
    if app is None and not require_app:
        pass  # 计划里的设备条目可以不另写 app，统一取计划顶层 app
    elif not isinstance(app, dict) or not isinstance(app.get("version"), str) or app.get("version") == "" \
            or not (isinstance(app.get("commitSHA"), str) and SHA40.match(app.get("commitSHA", ""))):
        problems.append("app.version 或完整 app.commitSHA 缺失")
    interfaces = dev.get("interfaces")
    if not isinstance(interfaces, dict) or any(type(interfaces.get(k)) is not bool for k in LINK_KINDS):
        problems.append("interfaces 必须给出 ethernet / wifi / bluetooth 三个布尔值")
    if dev.get("bluetoothRole") not in BT_ROLES:
        problems.append("bluetoothRole 只能是 peripheral / central / none")
    elif dev.get("bluetoothRole") != "none" and isinstance(interfaces, dict) and interfaces.get("bluetooth") is not True:
        problems.append("bluetooth 接口不可用时 bluetoothRole 必须是 none")
    clock = dev.get("clock")
    if not isinstance(clock, dict) or not isinstance(clock.get("domain"), str) or clock.get("domain") == "":
        problems.append("缺少 clock.domain（事件时间戳所在的时钟域）")
    if "evidenceDir" in dev and not isinstance(dev["evidenceDir"], str):
        problems.append("evidenceDir 必须是文本")
    return problems


# ---- 事件读取 ----
def check_msg_event(fields):
    """msg 事件的字段规则。返回问题描述（空 = 合法）。"""
    problems = []
    kind = fields.get("kind")
    if kind not in MESSAGE_KINDS:
        return ["未知消息种类 %r" % (kind,)]
    direction = fields.get("dir")
    links = fields.get("links")
    if kind == "emergency":
        if as_int(fields.get("origin")) is None or as_int(fields.get("incidentSeq")) is None:
            problems.append("急停消息缺 origin / incidentSeq")
    else:
        if as_int(fields.get("sender")) is None or as_int(fields.get("attachment")) is None or as_int(fields.get("messageID")) is None:
            problems.append("消息缺 sender / attachment / messageID")
    if direction == "tx":
        if not isinstance(links, list) or any(item not in LINK_KINDS for item in links):
            problems.append("tx 必须带 links（实际发往的链路种类数组）")
    elif direction == "rx":
        if fields.get("link") is not None and fields.get("link") not in LINK_KINDS:
            problems.append("rx 的 link 不是以太网 / Wi-Fi / 蓝牙之一")
        for flag in ("dup", "late", "conflict"):
            if type(fields.get(flag)) is not bool:
                problems.append("rx 必须带布尔 %s" % flag)
    else:
        problems.append("dir 只能是 tx 或 rx")
    for name in ("revision", "fp", "matchID", "hbSeq", "echoSeq"):
        if name in fields and fields[name] is not None and as_int(fields[name]) is None:
            problems.append("%s 不是非负整数" % name)
    return problems


def validate_event(obj):
    """一行事件 → (event dict 或 None, 问题描述列表)。"""
    problems = []
    if not isinstance(obj, dict):
        return None, ["不是 JSON 对象"]
    seq = as_int(obj.get("seq"))
    t = as_int(obj.get("t"))
    kind = obj.get("type")
    if seq is None or seq < 1:
        problems.append("seq 缺失或不是正整数")
    if t is None:
        problems.append("t 缺失、不是非负整数或超出 2^63")
    if not isinstance(kind, str):
        problems.append("type 缺失")
        return None, problems
    if kind not in EVENT_SPECS:
        problems.append("未知事件类型 %r（未知来源，不参与判定）" % kind)
        return None, problems
    spec_table = EVENT_SPECS[kind]
    for name, spec in spec_table.items():
        if name not in obj:
            if not spec.endswith("?"):
                problems.append("缺少字段 %s" % name)
            continue
        value = obj[name]
        optional = spec.endswith("?")
        base = spec[:-1] if optional else spec
        nullable = base.endswith("|null")
        base = base[:-len("|null")] if nullable else base
        if value is None:
            if not nullable:
                problems.append("字段 %s 不该是 null" % name)
            continue
        ok = True
        if base == "int":
            ok = as_int(value) is not None
        elif base == "posint":
            ok = as_int(value) is not None and value >= 1
        elif base == "bool":
            ok = type(value) is bool
        elif base == "str":
            ok = isinstance(value, str) and value != "" and len(value) <= 256
        elif base == "num":
            ok = is_num(value) and value >= 0
        elif base.startswith("enum:"):
            ok = isinstance(value, str) and value in base[len("enum:"):].split(",")
        if not ok:
            if spec == "posint":
                problems.append("字段 %s 必须是正整数（≥ 1）" % name)
            else:
                problems.append("字段 %s 与类型 %s 不符" % (name, spec))
    if kind == "msg":
        problems.extend(check_msg_event(obj))
    if problems:
        return None, problems
    event = dict(obj)
    event["seq"] = seq
    event["t"] = t
    return event, []


class Device:
    """一台设备导入后的全部证据：身份、事件序列、完整性文件，以及读取时发现的问题。"""

    def __init__(self, label):
        self.label = label
        self.info = None
        self.integrity = None
        self.events = []
        self.problems = []      # 读取阶段的问题（EvidenceProblem 的字典形式）
        self.bad_lines = 0
        self.invalid_events = 0
        self.unknown_events = 0
        self.reversed = 0       # 相邻事件时间倒退处数
        self.seq_gaps = 0       # seq 不连续处数
        self.seq_duplicates = 0
        self.missing_newline = False
        self.truncated_marker = False
        self.lines = 0
        self._by_type = None

    def problem(self, severity, file, rule, detail):
        self.problems.append({"severity": severity, "file": file, "rule": rule, "detail": detail})

    def of_type(self, *types):
        if self._by_type is None:
            self._by_type = {}
            for event in self.events:
                self._by_type.setdefault(event["type"], []).append(event)
        if len(types) == 1:
            return self._by_type.get(types[0], [])
        out = []
        for kind in types:
            out.extend(self._by_type.get(kind, []))
        out.sort(key=lambda e: e["seq"])
        return out

    @property
    def usable(self):
        """证据站得住：没有「明确失败」级别的读取问题。"""
        return not any(p["severity"] == "damaged" for p in self.problems) and bool(self.events)


def parse_events(text, label):
    """events.jsonl 全文 → 事件列表。逐行严格解析；坏行、未知类型、字段不符都记问题，不中断。"""
    device = Device(label)
    events = []
    previous_seq = None
    previous_t = None
    if text and not text.endswith("\n"):
        device.missing_newline = True
        device.problem("damaged", "events.jsonl", "completeLines", "最后一行没有换行符：文件可能在写入中途被截断")
    pieces = text.split("\n")
    if text.endswith("\n"):
        pieces.pop()  # 末尾换行之后的空片不是一行
    for number, line in enumerate(pieces, start=1):
        device.lines += 1
        if line.strip() == "":
            device.bad_lines += 1
            device.problem("damaged", "events.jsonl", "jsonLine", "第 %d 行是空行" % number)
            continue
        try:
            obj = strict_loads(line)
        except ValueError as exc:
            device.bad_lines += 1
            device.problem("damaged", "events.jsonl", "jsonLine", "第 %d 行不是合法 JSON（%s）" % (number, exc))
            for item in privacy_scan_text(line, "events.jsonl 第 %d 行" % number):
                device.problem("damaged", "events.jsonl", "privacy", item)
            continue
        event, problems = validate_event(obj)
        if event is None:
            device.invalid_events += 1
            unknown = bool(problems) and problems[0].startswith("未知事件类型")
            if unknown:
                device.unknown_events += 1  # 未知来源：标记出来、不参与判定，但不因此判整台设备证据不可用
                device.problem("unknown", "events.jsonl", "eventFields", "第 %d 行：%s" % (number, problems[0]))
                for item in privacy_scan_text(line, "events.jsonl 第 %d 行" % number):
                    device.problem("damaged", "events.jsonl", "privacy", item)
                continue
            for item in problems:
                device.problem("damaged", "events.jsonl", "eventFields", "第 %d 行：%s" % (number, item))
            continue
        for item in privacy_scan(obj):
            device.problem("damaged", "events.jsonl", "privacy", "第 %d 行：%s" % (number, item))
        if previous_seq is not None:
            if event["seq"] == previous_seq:
                device.seq_duplicates += 1
                device.problem("damaged", "events.jsonl", "sequence", "第 %d 行：seq %d 重复" % (number, event["seq"]))
            elif event["seq"] != previous_seq + 1:
                device.seq_gaps += 1
                device.problem("damaged", "events.jsonl", "sequence",
                               "第 %d 行：seq 从 %d 跳到 %d（%s）" % (number, previous_seq, event["seq"],
                                                                 "乱序" if event["seq"] < previous_seq else "缺行"))
            if event["t"] < previous_t:
                device.reversed += 1
                device.problem("damaged", "events.jsonl", "clock", "第 %d 行：时间戳倒退 %s ms" % (number, ms(previous_t - event["t"])))
        previous_seq, previous_t = event["seq"], event["t"]
        events.append(event)
    device.events = events
    return device


# ---- 完整性 ----
ANALYZER_OUTPUTS = ("manifest.json", "report.json", "report.txt")


def list_bundle_files(bundle_dir):
    """证据目录里需要登记的全部普通文件（相对路径，排序）。清单本身与分析器写出的两份报告不算证据。"""
    out = []
    for root, dirs, files in os.walk(bundle_dir):
        dirs.sort()
        for name in sorted(files):
            rel = os.path.relpath(os.path.join(root, name), bundle_dir).replace(os.sep, "/")
            if rel not in ANALYZER_OUTPUTS:
                out.append(rel)
    return sorted(out)


def check_manifest(bundle_dir):
    """逐个核对 manifest.json 登记的摘要与磁盘上的文件。返回（问题描述，登记表或 None）。"""
    path = os.path.join(bundle_dir, "manifest.json")
    if not os.path.isfile(path):
        return ["证据目录没有 manifest.json（还没有导入，或导入后未生成）"], None
    try:
        manifest, _ = read_json(path)
    except (ValueError, OSError) as exc:
        return ["manifest.json 不是合法 JSON（%s）" % exc], None
    if not isinstance(manifest, dict) or manifest.get("format") != FORMAT_MANIFEST or manifest.get("version") != FORMATS_VERSION:
        return ["manifest.json 的格式或版本不对"], None
    files = manifest.get("files")
    if not isinstance(files, dict):
        return ["manifest.json 缺少 files 登记表"], None
    problems = []
    on_disk = set(list_bundle_files(bundle_dir))
    for rel in sorted(on_disk - set(files)):
        problems.append("未登记的文件：%s（导入后被改动或混入）" % rel)
    for rel, entry in sorted(files.items()):
        if rel not in on_disk:
            problems.append("登记的文件缺失：%s" % rel)
            continue
        if not isinstance(entry, dict) or not isinstance(entry.get("sha256"), str) or as_int(entry.get("bytes")) is None:
            problems.append("登记项 %s 缺少 sha256 或 bytes" % rel)
            continue
        full = os.path.join(bundle_dir, rel)
        size = os.path.getsize(full)
        if size != entry["bytes"]:
            problems.append("%s 的大小是 %d 字节，登记的是 %d" % (rel, size, entry["bytes"]))
        digest = sha256_file(full)
        if digest != entry["sha256"]:
            problems.append("%s 的 SHA-256 与登记不符：证据被改动或损坏" % rel)
    return problems, manifest


def build_manifest(bundle_dir, test_run_id, extra=None):
    files = {}
    for rel in list_bundle_files(bundle_dir):
        full = os.path.join(bundle_dir, rel)
        files[rel] = {"sha256": sha256_file(full), "bytes": os.path.getsize(full)}
    manifest = {"format": FORMAT_MANIFEST, "version": FORMATS_VERSION, "tool": "%s %s" % (TOOL_NAME, TOOL_VERSION),
                "testRunID": test_run_id, "files": files}
    if extra:
        manifest.update(extra)
    return manifest


def check_device_integrity(directory, label, test_run_id):
    """设备侧完整性文件（integrity.json）与磁盘上的 events.jsonl 对不对得上。返回（问题或 None，integrity 或 None）。"""
    path = os.path.join(directory, "integrity.json")
    if not os.path.isfile(path):
        return ["设备 %s 没有 integrity.json：采集端没有留下完整性凭据" % label], None
    try:
        integrity, _ = read_json(path)
    except (ValueError, OSError) as exc:
        return ["设备 %s 的 integrity.json 不是合法 JSON（%s）" % (label, exc)], None
    if not isinstance(integrity, dict) or integrity.get("format") != FORMAT_INTEGRITY or integrity.get("version") != FORMATS_VERSION:
        return ["设备 %s 的 integrity.json 格式或版本不对" % label], None
    problems = []
    if integrity.get("label") != label:
        problems.append("设备 %s 的 integrity.json 记的编号是 %r" % (label, integrity.get("label")))
    if integrity.get("testRunID") != test_run_id:
        problems.append("设备 %s 的 integrity.json 记的 testRunID 不是本次运行" % label)
    events_path = os.path.join(directory, "events.jsonl")
    if not os.path.isfile(events_path):
        return problems + ["设备 %s 没有 events.jsonl" % label], integrity
    entry = integrity.get("files", {}).get("events.jsonl") if isinstance(integrity.get("files"), dict) else None
    if not isinstance(entry, dict):
        return problems + ["设备 %s 的 integrity.json 没有登记 events.jsonl" % label], integrity
    with open(events_path, "rb") as handle:
        data = handle.read()
    if hashlib.sha256(data).hexdigest() != entry.get("sha256"):
        problems.append("设备 %s 的 events.jsonl 与采集端记下的 SHA-256 不符" % label)
    lines = data.count(b"\n")
    if as_int(entry.get("lines")) != lines:
        problems.append("设备 %s 的 events.jsonl 有 %d 行，采集端记的是 %r" % (label, lines, entry.get("lines")))
    if integrity.get("truncated") is not False:
        problems.append("设备 %s 的记录被采集端标为截断（truncated=%r）" % (label, integrity.get("truncated")))
    if type(integrity.get("clockAnomalies")) is int and integrity["clockAnomalies"] > 0:
        problems.append("设备 %s 的采集端记录了 %d 次时钟异常" % (label, integrity["clockAnomalies"]))
    return problems, integrity
