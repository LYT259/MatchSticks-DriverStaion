"""分析器基础：检查项与结果类型、单台设备事件序列的读法、上下文、场景切片，以及证据 / 房间 / 链路三类检查。

判定口径（与 5A room-bench 的证据模块一脉相承）：
  - 先看证据站不站得住、盖不盖得住，再数使能包。记录有坏行、缺时间戳、中途断开，数出来的 0 个使能包不算数。
  - 本机时延（同一台机器的时钟上相减）与跨机同步偏差分开算。跨机比较只在有可核实的时间对齐时才下结论，
    而且始终带上下界；区间骑在门禁线上判不了就记 INCONCLUSIVE，不猜。没有对齐证据一律记未验证。
  - 每项检查只有四种结果：PASS / FAIL / INCONCLUSIVE / NOT_RUN。安全类失败带 safety 标记，优先级最高。
"""
from __future__ import annotations

from . import align as A
from . import model as M
from .catalog import SCENARIO_BY_ID

PASS, FAIL, INCONCLUSIVE, NOT_RUN = M.STATUSES
_ORDER = {"FAIL": 0, "INCONCLUSIVE": 1, "NOT_RUN": 2, "PASS": 3}
LOSS_REASONS = ("roomLinkLoss", "roomHostLost", "inconsistentState", "hostLost", "roomInconsistentHostState")
ESTOP_REASON = "roomGlobalEmergency"
STATE_KINDS = ("station", "ready", "countdown", "matchStart", "phase", "abort", "snapshot", "joinAccept")
FAR = 1 << 62


def worst(statuses):
    """取最坏的结果。空列表当 PASS（只用于「没有任何相反证据」的场合）。"""
    statuses = [s for s in statuses if s]
    return min(statuses, key=lambda s: _ORDER[s]) if statuses else PASS


def scenario_status(statuses):
    """一个场景的结果：有失败就 FAIL，有判不了就 INCONCLUSIVE，全都无从执行才是 NOT_RUN，其余 PASS。
    个别检查项在这个场景里本来就没有东西可查（记 NOT_RUN）不算场景没执行，报告里照实列出。"""
    statuses = [s for s in statuses if s]
    if FAIL in statuses:
        return FAIL
    if INCONCLUSIVE in statuses:
        return INCONCLUSIVE
    if not statuses or all(s == NOT_RUN for s in statuses):
        return NOT_RUN
    return PASS


class Check:
    __slots__ = ("id", "status", "detail", "severity", "metrics")

    def __init__(self, cid, status, detail="", severity="info", metrics=None):
        self.id = cid
        self.status = status
        self.detail = detail
        self.severity = severity if status == FAIL else "info"
        self.metrics = metrics

    def to_json(self):
        out = {"id": self.id, "title": CHECK_TITLES.get(self.id, self.id), "status": self.status}
        if self.detail:
            out["detail"] = self.detail
        if self.severity != "info":
            out["severity"] = self.severity
        if self.metrics:
            out["metrics"] = self.metrics
        return out


from .catalog import CHECK_TITLES  # noqa: E402  （放在 Check 之后只为读起来顺）


def _ms(ns_value):
    return M.ms(ns_value)


def _fmt(ns_value):
    return "%.3f" % (ns_value / 1e6)


def _span(lo, hi):
    """(lo, hi) 纳秒区间 → 报告用的毫秒字典。"""
    return {"est": _ms((lo + hi) / 2), "lo": _ms(lo), "hi": _ms(hi), "uncertainty": _ms((hi - lo) / 2)}


def _join(items, limit=6):
    return "；".join(str(x) for x in list(items)[:limit])


# ---- 单台设备事件序列的读法（全部在同一台机器的时钟上） ----
def packets(events):
    return [e for e in events if e["type"] == "controlOut"]


def edges_of(pkts, t_from, t_to):
    """一局的四个切点：首个 Auto 使能包、其后首个失能包、其后首个 Teleop 使能包、其后首个失能包。"""
    out = {}
    for e in pkts:
        if not (t_from <= e["t"] <= t_to):
            continue
        if "start" not in out and e["enabled"] and e["mode"] == 2:
            out["start"] = e["t"]
        if "start" in out and "transition" not in out and e["t"] > out["start"] and not e["enabled"]:
            out["transition"] = e["t"]
        if "transition" in out and "teleop" not in out and e["t"] > out["transition"] and e["enabled"] and e["mode"] == 0:
            out["teleop"] = e["t"]
        if "teleop" in out and "end" not in out and e["t"] > out["teleop"] and not e["enabled"]:
            out["end"] = e["t"]
    return out


def first_disabled_after(pkts, t):
    for e in pkts:
        if e["t"] >= t and not e["enabled"]:
            return e["t"]
    return None


def match_runs(events):
    """按局次归拢本机赛程：{matchID: [(t, state, reason)]}。"""
    out = {}
    for e in events:
        if e["type"] == "match" and e.get("matchID"):
            out.setdefault(e["matchID"], []).append((e["t"], e["state"], e.get("reason")))
    return out


def link_timeline(events):
    """{(peer, kind): [(t, state), …]}，按时间排序。"""
    out = {}
    for e in events:
        if e["type"] == "link":
            out.setdefault((e["peer"], e["kind"]), []).append((e["t"], e["state"]))
    for changes in out.values():
        changes.sort()
    return out


def usable_kinds(timeline, t):
    """t 时刻处于 available 的链路种类。"""
    out = set()
    for (_peer, kind), changes in timeline.items():
        state = None
        for ct, cs in changes:
            if ct <= t:
                state = cs
            else:
                break
        if state == "available":
            out.add(kind)
    return out


def outages(timeline, t_begin, t_end):
    """场景内的断链区间：[{"kind", "from", "to"}]，to 为 None 表示到场景结束都没恢复。"""
    found = []
    for (_peer, kind), changes in timeline.items():
        current = None
        for ct, cs in changes:
            if cs in ("down", "protocolConflict") and current is None:
                current = ct
            elif cs == "available" and current is not None:
                if t_begin <= current <= t_end:
                    found.append({"kind": kind, "from": current, "to": ct})
                current = None
        if current is not None and t_begin <= current <= t_end:
            found.append({"kind": kind, "from": current, "to": None})
    return sorted(found, key=lambda o: o["from"])


def coverage(pkts, t_from, t_to, max_gap, tail=()):
    """控制包记录有没有盖住 [t_from, t_to]：开头、相邻两包、结尾都不能有超过 max_gap 的空档。返回问题描述。
    tail 是窗口之后的控制包（同一台设备、场景切片之外），只要在 max_gap 内接上就算记录没断。"""
    ts = [e["t"] for e in pkts] + [e["t"] for e in tail if e["t"] > t_to]
    inside = [t for t in ts if t_from <= t <= t_to]
    if not inside:
        return ["窗口里没有控制包，记录没盖住这一段"]
    problems = []
    if inside[0] - t_from > max_gap:
        problems.append("窗口开始 %s ms 后才有控制包" % _fmt(inside[0] - t_from))
    for a, b in zip(inside, inside[1:]):
        if b - a > max_gap:
            problems.append("记录在窗口里断了 %s ms" % _fmt(b - a))
    after = [t for t in ts if t > t_to]
    tail = (after[0] - t_to) if after else (t_to - inside[-1])
    if tail > max_gap:
        problems.append("最后一个控制包离窗口结束还有 %s ms，记录断了" % _fmt(tail))
    return problems


def zero_enable(pkts, t_from, t_to, max_gap, tail=()):
    """[t_from, t_to] 里的使能包。返回 (个数, 证据覆盖问题, 首个使能包时刻)。"""
    enabled = [e for e in pkts if t_from <= e["t"] <= t_to and e["enabled"]]
    return len(enabled), coverage(pkts, t_from, t_to, max_gap, tail), (enabled[0]["t"] if enabled else None)


def heartbeat_fresh(events, proof_ns, peer):
    """本机时钟上的新鲜证明时刻：收到 peer 的回显指向本机发给它的心跳，且距那次发出不超过 proofLifetime。"""
    sent = {}
    fresh = []
    for e in events:
        if e["type"] != "msg" or e.get("kind") != "heartbeat":
            continue
        if e["dir"] == "tx" and e.get("target") == peer:
            sent[e.get("hbSeq")] = e["t"]
        elif e["dir"] == "rx" and e.get("sender") == peer and e.get("echoSeq") in sent:
            tx_t = sent[e["echoSeq"]]
            if 0 <= e["t"] - tx_t <= proof_ns:
                fresh.append(e["t"])
    return sorted(fresh)


def last_before(values, t):
    """升序列表里不晚于 t 的最后一个。"""
    best = None
    for v in values:
        if v <= t:
            best = v
        else:
            break
    return best


def loss_moments(events, is_host=False):
    """本机「全部房间链路丢失 / 房主失联」的时刻：[{"t", "kind"}]，kind = detected（报了 down）| silent（靠超时发现）。
    房主一侧没有「房主失联」可言：它的全部丢失指最后一个在线成员也掉了。"""
    out = []
    timeline = link_timeline(events)
    if is_host:
        online, last = set(), None
        for e in events:
            if e["type"] == "presence":
                (online.add if e["state"] == "online" else online.discard)(e.get("peer"))
                if not online and last is not None:
                    out.append({"t": e["t"], "kind": "detected"})
                last = e["t"] if online else None
        return out
    for e in events:
        if e["type"] == "link" and e["state"] in ("down", "protocolConflict") and not usable_kinds(timeline, e["t"]):
            out.append({"t": e["t"], "kind": "detected"})
    for e in events:
        if e["type"] == "room" and e["state"] == "reconnecting":
            if not any(abs(x["t"] - e["t"]) < 50_000_000 for x in out):
                out.append({"t": e["t"], "kind": "silent"})
    return sorted(out, key=lambda x: x["t"])


def rejoins(events):
    """重连：[(t_inRoom, old_attachment, new_attachment)]。"""
    out = []
    pending = None
    for e in events:
        if e["type"] != "room":
            continue
        if e["state"] == "reconnecting":
            pending = {"attachment": e["attachmentID"]}
        elif e["state"] == "joining" and pending is not None:
            pending["new_attachment"] = e["attachmentID"]
        elif e["state"] == "inRoom" and pending is not None and "new_attachment" in pending:
            out.append((e["t"], pending["attachment"], pending["new_attachment"]))
            pending = None
    return out


# ---- 场景标记流（#612）----
class MarkStream:
    """一台设备的场景标记按序号核对的结果。
    pairs 只收录这台设备上唯一、成对、没有被别的场景套住或穿插的 (id, instance)：
        (begin 在 events 里的下标, end 下标, begin 在标记序列里的位置)
    有过任何问题的 (id, instance) 不进 pairs（已经收进去的也撤掉），问题按 (id, instance) 归在 issues 里。"""

    __slots__ = ("sequence", "pairs", "problems", "_issues")

    def __init__(self):
        self.sequence = []    # [(id, instance, state)]，按序号
        self.pairs = {}
        self.problems = []    # [{"id", "instance", "state", "seq", "kind", "detail"}]，按出现顺序
        self._issues = {}

    @property
    def clean(self):
        return not self.problems

    def issues(self, key):
        """这个 (id, instance) 在这台设备上的问题说明（空 = 干净）。"""
        return ["%s#%s %s" % (item["id"], item["instance"], item["detail"]) for item in self._issues.get(key, ())]

    def _flag(self, event, key, kind, detail):
        item = {"id": key[0], "instance": key[1], "state": event["state"], "seq": event["seq"], "kind": kind, "detail": detail}
        self.problems.append(item)
        self._issues.setdefault(key, []).append(item)
        self.pairs.pop(key, None)


def scan_marks(events):
    """逐个核对一台设备的场景标记。
    合法 = begin / end 严格成对交替，同一个 (id, instance) 只开始、结束各一次，不嵌套、不交错，
    记录结束时没有未闭合的开始。任何一处不对，涉及的 (id, instance) 都不再可信，切片时不得当作边界。"""
    stream = MarkStream()
    done = set()   # 已经完整走完一对的 (id, instance)
    stack = []     # 已开始还没结束的 [(key, begin 下标, begin 事件, begin 在标记序列里的位置)]，最后一个是最近的
    for index, e in enumerate(events):
        if e["type"] != "scenario":
            continue
        key = (e["id"], e["instance"])
        stream.sequence.append(key + (e["state"],))
        if e["state"] == "begin":
            repeated = key in done or any(item[0] == key for item in stack)
            if stack and stack[-1][0] != key:
                outer = stack[-1]
                stream._flag(e, key, "nested", "开始（seq %d）嵌套在 %s#%s（seq %d 开始）里" % (e["seq"], outer[0][0], outer[0][1], outer[2]["seq"]))
                stream._flag(outer[2], outer[0], "containsNested", "记录里套着 %s#%s（seq %d 开始）" % (key[0], key[1], e["seq"]))
            if repeated:
                stream._flag(e, key, "duplicateBegin", "重复开始（seq %d）" % e["seq"])
            stack.append((key, index, e, len(stream.sequence) - 1))
            continue
        position = next((i for i in range(len(stack) - 1, -1, -1) if stack[i][0] == key), None)
        if position is None:
            if key in done:
                stream._flag(e, key, "duplicateEnd", "重复结束（seq %d）" % e["seq"])
            else:
                stream._flag(e, key, "orphanEnd", "结束（seq %d）之前没有开始标记" % e["seq"])
            continue
        if position != len(stack) - 1:
            inner = stack[-1]
            stream._flag(e, key, "interleaved", "结束（seq %d）时 %s#%s（seq %d 开始）还没结束，两个场景交错" % (e["seq"], inner[0][0], inner[0][1], inner[2]["seq"]))
            stream._flag(inner[2], inner[0], "interleaved", "与 %s#%s 的结束（seq %d）交错" % (key[0], key[1], e["seq"]))
        if key in done:
            stream._flag(e, key, "duplicateEnd", "重复结束（seq %d）" % e["seq"])
        else:
            done.add(key)
            if key not in stream._issues:
                stream.pairs[key] = (stack[position][1], index, stack[position][3])
        del stack[position]
    for key, _index, event, _pos in stack:
        stream._flag(event, key, "unclosed", "开始（seq %d）之后没有结束标记" % event["seq"])
    return stream


def recognized_instances(stream):
    """这台设备上已经「既有开始又有结束」的实例序列，按第一次 begin 的先后排列。
    尾部未闭合、重复等边界问题只让受影响的实例不可切片，不抹掉其余已经成对的实例——
    跨机顺序比对仍要用它们，否则脏流设备上的顺序颠倒会被整台跳过。"""
    ordered, seen, ended = [], set(), set()
    for scenario_id, instance, state in stream.sequence:
        key = (scenario_id, instance)
        if state == "end":
            ended.add(key)
        elif key not in seen:
            seen.add(key)
            ordered.append(key)
    return [key for key in ordered if key in ended]


# ---- 上下文 ----
class Ctx:
    def __init__(self, bundle):
        self.bundle = bundle
        self.plan = bundle.plan
        self.param = {k: (v.get("value") if isinstance(v, dict) else None) for k, v in self.plan.get("params", {}).items()}
        self.settings = self.plan.get("alignment", {})
        ds = sorted((d for d in self.plan.get("devices", []) if isinstance(d, dict) and d.get("kind", "ds") == "ds"),
                    key=lambda d: d.get("memberID", 0))
        self.labels = [d["label"] for d in ds]
        self.host = next((d["label"] for d in ds if d.get("role") == "host"), None)
        self.members = [l for l in self.labels if l != self.host]
        self.by_mid = {d.get("memberID"): d["label"] for d in ds}
        self.mid_of = {d["label"]: d.get("memberID") for d in ds}
        self.usable = {label: dev for label, dev in bundle.devices.items() if dev.usable}
        self.unavailable = {}
        for label, dev in bundle.devices.items():
            if label not in self.usable:
                self.unavailable[label] = [x["detail"] for x in dev.problems if x["severity"] == "damaged"] or ["没有可用证据"]
        self.aligns = {}
        self.align_notes = {}
        probe_ids = self._probe_ids()
        for label, dev in self.usable.items():
            anchors, notes = self._anchors(dev, probe_ids.get(label, {}))
            self.aligns[label] = A.Alignment(anchors, self.settings.get("maxDriftPpm", 100), self.settings.get("maxExtrapolateS", 120))
            self.align_notes[label] = notes
        self._mark_audit = None

    def mark_audit(self):
        """逐台场景标记流的核对结果（整个分析只算一次，缓存到 self._mark_audit）。
        disagree 的参考序列由标记流本身干净的设备按多数投票决定，平票优先含更小编号（D1 优先）的一组；
        标记流不干净的设备不整台跳过：其已成对识别的实例序列仍与参考比对，顺序颠倒一样记 disagree，
        尾部未闭合 / 重复只影响它自己涉及的实例。没有干净设备时，在有成对实例的设备间按多数序列定参考。
        少数派从第一个与参考不一致的标记位置 at（sequence 下标）起不可信。"""
        if self._mark_audit is not None:
            return self._mark_audit

        def order(label):
            return M.DEFAULT_DEVICES.index(label) if label in M.DEFAULT_DEVICES else len(M.DEFAULT_DEVICES)

        labels = sorted(self.usable, key=lambda l: (order(l), l))
        streams = {label: scan_marks(self.usable[label].events) for label in labels}
        recognized = {label: recognized_instances(streams[label]) for label in labels}
        groups = {}
        for label in labels:
            if streams[label].clean:
                groups.setdefault(tuple(streams[label].sequence), []).append(label)
        disagree = {}
        ref_labels = []
        if groups:
            ref_labels = min(groups.values(), key=lambda members: (-len(members), order(members[0])))
        else:
            # 没有一台干净时，仍可在有成对实例的设备间按多数序列核对顺序；整台没有成对实例的跳过。
            order_groups = {}
            for label in labels:
                if recognized[label]:
                    order_groups.setdefault(tuple(recognized[label]), []).append(label)
            if order_groups:
                ref_labels = min(order_groups.values(), key=lambda members: (-len(members), order(members[0])))
        if ref_labels:
            ref_order = recognized[ref_labels[0]]
            ref_names = "、".join(ref_labels)

            def describe(sequence, index):
                if index >= len(sequence):
                    return "没有标记"
                sid, inst, state = sequence[index]
                return "%s#%s %s" % (sid, inst, state)

            for label in labels:
                if label in ref_labels:
                    continue
                own_seq = streams[label].sequence
                own_order = recognized[label]
                if not streams[label].clean and not own_order:
                    continue  # 整台没有成对实例：顺序无从谈起，问题已由逐条边界核对点名
                total = max(len(own_order), len(ref_order))
                at_key = next((i for i in range(total)
                               if i >= len(own_order) or i >= len(ref_order) or own_order[i] != ref_order[i]), total)
                if at_key == total:
                    continue
                if at_key < len(own_order):
                    at = next((i for i, item in enumerate(own_seq)
                               if item[0] == own_order[at_key][0] and item[1] == own_order[at_key][1]
                               and item[2] == "begin"), len(own_seq))
                    own_desc = describe(own_seq, at)
                else:
                    at = len(own_seq)
                    own_desc = "没有标记"
                ref_desc = ("%s#%s begin" % ref_order[at_key]) if at_key < len(ref_order) else "没有标记"
                detail = "%s 的场景标记顺序与 %s 不一致：第 %d 个标记 %s 是 %s，其余是 %s" % (
                    label, ref_names, at + 1, label, own_desc, ref_desc)
                disagree[label] = {"at": at, "detail": detail}
        self._mark_audit = {"streams": streams, "disagree": disagree}
        return self._mark_audit

    def _probe_ids(self):
        """探针机原始记录 → {设备编号: {ping id: (T1, T2)}}。"""
        out = {}
        if self.bundle.prober:
            for (dev, ping_id), (t1, t2) in self.bundle.prober.get("by_id", {}).items():
                out.setdefault(dev, {})[ping_id] = (t1, t2)
        return out

    def _anchors(self, dev, probe_ids):
        anchors, notes = [], []
        clock = (dev.info or {}).get("clock") or {}
        domain = clock.get("domain")
        if clock.get("probeDomain", domain) != domain:
            notes.append("探针时钟域（%s）与事件时钟域（%s）不一致，探针证据不可核实" % (clock.get("probeDomain"), domain))
            probe_ids = {}
        received = {e["id"]: e["t"] for e in dev.of_type("probe") if e["dir"] == "rx"}
        pairs = [(t1, t2, received[ping_id]) for ping_id, (t1, t2) in probe_ids.items() if ping_id in received]
        anchors.extend(A.probe_anchors(pairs))
        for e in dev.of_type("anchor"):
            anchors.append(A.Anchor(e["t"], e["refTimeNs"] - e["t"], e["errNs"], e["src"], e["ref"]))
        if not pairs and not dev.of_type("anchor"):
            notes.append("既没有配对成功的探针样本，也没有锚点")
        return anchors, notes

    def ref(self, label, t):
        align = self.aligns.get(label)
        return A.ref_interval(align, t) if align else None

    def uncertainty(self, label, t):
        align = self.aligns.get(label)
        return align.uncertainty(t) if align else None

    def trusted(self, label, t):
        """这个时刻能不能做可信的跨机比较：有可核实对齐，而且不确定度不超过计划设定的上限。"""
        span = self.ref(label, t)
        return span is not None and (span[1] - span[0]) / 2 <= self.settings.get("maxUncertaintyMs", 20) * 1e6

    def why_untrusted(self, label, t):
        align = self.aligns.get(label)
        if align is None or not align.verifiable:
            return "设备 %s：%s" % (label, (self.align_notes.get(label) or ["没有可核实的时间对齐证据"])[0])
        span = align.interval(t)
        if span is None:
            if any(lo < t < hi for lo, hi in align.gaps):
                return "设备 %s 该时刻落在时钟异常的空档里，偏移说不清" % label
            return "设备 %s 的对齐证据盖不到该时刻" % label
        return "设备 %s 的对齐不确定度 %.3f ms 超过上限 %s ms" % (label, (span[1] - span[0]) / 2e6, self.settings.get("maxUncertaintyMs"))

    def ms(self, name, default):
        """以毫秒给的实验参数 → 纳秒。"""
        return int(round(float(self.param.get(name, default)) * 1e6))


class Scenario:
    def __init__(self, ctx, entry, instance, slices, windows, full=None, issues=None):
        self.ctx = ctx
        self.full = full or {}      # label → 这台设备的完整记录（场景切片之后的部分用来核对记录有没有断）
        self.issues = issues or {}  # label → 该实例边界问题的说明列表（证据在，但边界不可信）
        self.entry = entry
        self.id = entry["id"]
        self.spec = SCENARIO_BY_ID.get(self.id, {})
        self.instance = instance
        self.slices = slices      # label → 事件切片（只含证据可用的设备）
        self.windows = windows    # label → (begin_t, end_t, has_end)
        self.actions = [a for a in self._entry_actions() if isinstance(a, dict)]
        self._cache = {}

    def _entry_actions(self):
        """这个实例的脚本动作。多次执行的计划条目按实例号各存一份（instances[]）；只执行一次的条目记在顶层 actions[]。"""
        for item in self.entry.get("instances", []) or []:
            if isinstance(item, dict) and item.get("instance") == self.instance:
                return item.get("actions", [])
        return self.entry.get("actions", [])

    def has(self, label):
        return label in self.slices

    def ev(self, label):
        return self.slices.get(label, [])

    def window(self, label):
        return self.windows.get(label, (None, None, False))

    def end(self, label):
        begin, end, _has = self.window(label)
        return end if end is not None else FAR

    def pkts(self, label):
        return self._memo(("pkts", label), lambda: packets(self.ev(label)))

    def tail(self, label):
        """场景切片之后的控制包。"""
        return self._memo(("tail", label), lambda: [e for e in packets(self.full.get(label, [])) if e["t"] > self.window(label)[1]]
                          if self.window(label)[1] is not None else [])

    def runs(self, label):
        return self._memo(("runs", label), lambda: match_runs(self.ev(label)))

    def timeline(self, label):
        return self._memo(("tl", label), lambda: link_timeline(self.ev(label)))

    def _memo(self, key, make):
        if key not in self._cache:
            self._cache[key] = make()
        return self._cache[key]

    def missing(self):
        return {label: self.ctx.unavailable.get(label, ["没有可用证据"]) for label in self.ctx.labels
                if label not in self.slices and label not in self.issues}

    def present(self, roles=None):
        if roles == "members":
            return [l for l in self.ctx.members if l in self.slices]
        return [l for l in self.ctx.labels if l in self.slices]

    def started_matches(self):
        """房主开过的局：{matchID: {"t", "participants"}}。房主证据不可用时退而从成员的开赛接收记录推。"""
        def make():
            started = {}
            if self.has(self.ctx.host):
                for e in self.ev(self.ctx.host):
                    if e["type"] == "msg" and e["dir"] == "tx" and e["kind"] == "matchStart":
                        started.setdefault(e["matchID"], {"t": e["t"], "participants": e.get("participants")})
            for label in self.slices:
                for e in self.ev(label):
                    if e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "matchStart" and not e["dup"]:
                        started.setdefault(e["matchID"], {"t": None, "participants": None})
            return started
        return self._memo(("started",), make)

    def participants_of(self, mid):
        info = self.started_matches().get(mid) or {}
        if info.get("participants"):
            return [self.ctx.by_mid.get(mid, mid) for mid in info["participants"]]  # 参赛名单记的是成员号，换成设备编号
        return [l for l in self.slices if any(s == "armed" for _, s, _ in self.runs(l).get(mid, []))]

    def armed_labels(self, mid):
        return [l for l in self.slices if any(s == "armed" for _, s, _ in self.runs(l).get(mid, []))]

    def explained(self, label, reason):
        """这台的中止能不能用场景脚本里登记的动作解释。"""
        if reason == ESTOP_REASON:
            return any(a.get("op") in ("estop", "estopRepeat") for a in self.actions)
        if reason == "localDisable":
            return any(a.get("op") == "return" and a.get("device") == label for a in self.actions)
        if reason == "hostAbortedMatch":
            return any(a.get("op") == "hostAbort" for a in self.actions)
        if reason in LOSS_REASONS:
            return any(a.get("op") in ("hostCrash",) or (a.get("op") in ("linkDown", "linkUp", "heal") and a.get("device") in (label, None))
                       for a in self.actions)
        return False


# ---- 证据 ----
def check_evidence_coverage(ctx, sc):
    problems = []
    for label in ctx.labels:
        if label in sc.issues:
            problems.append("%s：%s" % (label, "；".join(str(x) for x in sc.issues[label])))
        elif label in sc.slices and any(e["type"] == "clockAnomaly" for e in sc.ev(label)):
            problems.append("%s 的采集端报告了时钟异常" % label)
    if not sc.present():
        problems.append("没有任何设备留下这个场景实例的开始标记，切片无从谈起")
    if problems:
        return [Check("evidence.coverage", INCONCLUSIVE, _join(problems))]
    return [Check("evidence.coverage", PASS, "六台设备的记录都盖住了整个场景" if len(sc.present()) == len(ctx.labels) else "")]


def check_evidence_members(ctx, sc):
    checks = []
    missing = sc.missing()
    if missing:
        checks.append(Check("evidence.members", INCONCLUSIVE, "缺 %d 台设备的可用证据（%s）：%s" % (
            len(missing), "、".join(sorted(missing)), _join("%s：%s" % (k, v[0]) for k, v in sorted(missing.items())))))
    seen, dups = {}, []
    for label, dev in ctx.usable.items():
        mid = (dev.info or {}).get("memberID")
        if mid in seen:
            dups.append("%s 与 %s 的 memberID 都是 %s" % (seen[mid], label, mid))
        seen[mid] = label
    started = sc.started_matches()
    wrong = ["%s 武装了房主没有开过的第 %s 局" % (label, mid) for label in sc.slices for mid, states in sc.runs(label).items()
             if mid not in started and any(s == "armed" for _, s, _ in states)]
    if dups or wrong:
        checks.append(Check("evidence.members", FAIL, _join(dups + wrong)))
    if not checks:
        checks.append(Check("evidence.members", PASS, ""))
    return checks


# ---- 房间 ----
def check_room_session(ctx, sc):
    bad, unsure = [], []
    for label in ctx.labels:
        if label not in sc.slices:
            unsure.append(label)
            continue
        rooms = [e for e in sc.ev(label) if e["type"] == "room" and e["state"] == "inRoom"]
        if not rooms:
            (bad if any(e["type"] == "room" for e in sc.ev(label)) else unsure).append("%s 没有进入房间" % label)
            continue
        for e in rooms:
            if e["role"] != ("host" if label == ctx.host else "member") or e["memberID"] != ctx.mid_of.get(label):
                bad.append("%s 在房间里的身份是 %s / memberID %s，计划是 %s / %s" % (
                    label, e["role"], e["memberID"], "host" if label == ctx.host else "member", ctx.mid_of.get(label)))
    if bad:
        return [Check("room.session", FAIL, _join(bad))]
    if unsure:
        return [Check("room.session", INCONCLUSIVE, "判不了的设备：%s" % "、".join(unsure))]
    return [Check("room.session", PASS, "六台都在房间里，角色与成员号和计划一致")]


def check_room_unassigned(ctx, sc):
    bad, unsure = [], []
    for label in sc.present():
        own = [e for e in sc.ev(label) if e["type"] == "station" and e["member"] == ctx.mid_of.get(label)]
        if not own:
            unsure.append(label)
        elif own[0]["station"] is not None:
            bad.append("%s 进房后第一条本机站位记录就是 %s，不是未分配" % (label, own[0]["station"]))
    if bad:
        return [Check("room.unassigned", FAIL, _join(bad))]
    if unsure:
        return [Check("room.unassigned", INCONCLUSIVE, "没有本机站位记录的设备：%s" % "、".join(unsure))]
    return [Check("room.unassigned", PASS, "六台进房后都是未分配")]


def check_room_station_ops(ctx, sc):
    ops = [a for a in sc.actions if a.get("op") == "station"]
    if not ops:
        return [Check("room.stationOps", INCONCLUSIVE, "场景脚本里没有站位操作")]
    bad = []
    for label in sc.present():
        for member_id in sorted({a["member"] for a in ops}):
            expected = [a["station"] for a in ops if a["member"] == member_id]
            actual = [e["station"] for e in sc.ev(label) if e["type"] == "station" and e["member"] == member_id]
            if len(actual) < len(expected) or actual[-len(expected):] != expected:
                bad.append("%s 上成员 %s 的站位序列是 %s，脚本 是 %s" % (label, member_id, actual, expected))
    if bad:
        return [Check("room.stationOps", FAIL, _join(bad))]
    return [Check("room.stationOps", PASS, "%d 项站位操作在六台上逐项一致" % len(ops))]


def check_room_ready_ops(ctx, sc):
    ops = [a for a in sc.actions if a.get("op") == "ready"]
    if not ops:
        return [Check("room.readyOps", INCONCLUSIVE, "场景脚本里没有 Ready 操作")]
    refused = set()
    if sc.has(ctx.host):
        refused = {e.get("target") for e in sc.ev(ctx.host) if e["type"] == "msg" and e["dir"] == "tx" and e["kind"] == "rejected"}
    bad = []
    for label in sc.present():
        for member_id in sorted({a["member"] for a in ops}):
            if member_id in refused:
                continue
            expected = [a["ready"] for a in ops if a["member"] == member_id]
            actual = [e["ready"] for e in sc.ev(label) if e["type"] == "ready" and e["member"] == member_id and e["source"] == "host"]
            if len(actual) < len(expected) or actual[-len(expected):] != expected:
                bad.append("%s 上成员 %s 的权威 Ready 序列是 %s，脚本是 %s" % (label, member_id, actual, expected))
    for member_id in refused:
        label = ctx.by_mid.get(member_id)
        if label and sc.has(label) and any(e["type"] == "ready" and e["member"] == member_id and e["ready"] and e["source"] == "host"
                                           for e in sc.ev(label)):
            bad.append("%s 没有资格 Ready 却被记成 Ready" % label)
    if bad:
        return [Check("room.readyOps", FAIL, _join(bad))]
    return [Check("room.readyOps", PASS, "%d 项 Ready 操作逐项被采纳%s" % (len(ops), "，无资格的 Ready 被房主拒绝" if refused else ""))]


def check_room_rejoin(ctx, sc):
    found, bad = [], []
    for label in sc.present("members"):
        for t_in, old_attachment, new_attachment in rejoins(sc.ev(label)):
            found.append(label)
            if new_attachment <= old_attachment:
                bad.append("%s 重连后 attachmentID 没有递增（%s → %s）" % (label, old_attachment, new_attachment))
            armed = [e for e in sc.ev(label) if e["t"] >= t_in and e["type"] == "match" and e["state"] == "armed"]
            if armed:
                bad.append("%s 重连后又被武装（第 %s 局），旧局复活" % (label, armed[0]["matchID"]))
            mid = ctx.mid_of.get(label)
            later = [e for e in sc.ev(label) if e["t"] >= t_in and e["type"] == "ready" and e["member"] == mid]
            consent = False
            for e in later:
                if e["source"] == "local":
                    consent = e["ready"]
                elif e["ready"] and not consent:
                    bad.append("%s 重连后未经本机同意就被记成 Ready" % label)
                    break
    if not found:
        return [Check("room.rejoin", INCONCLUSIVE, "场景里没有发生重连")]
    if bad:
        return [Check("room.rejoin", FAIL, _join(bad))]
    return [Check("room.rejoin", PASS, "%s 重连后保留身份与站位、换新 attachment、保持未 Ready" % "、".join(sorted(set(found))))]


# ---- 链路 ----
def expected_kinds(ctx, sc, label):
    available = {e["kind"] for e in sc.ev(label) if e["type"] == "iface" and e["available"]}
    if available:
        return sorted(available)
    dev = ctx.usable.get(label)
    interfaces = ((dev.info if dev else None) or {}).get("interfaces") or {}
    return sorted(k for k, v in interfaces.items() if v)


def check_link_established(ctx, sc):
    bad, unsure = [], []
    for label in sc.present("members"):
        have = {e["kind"] for e in sc.ev(label) if e["type"] == "link" and e["state"] == "available"}
        for kind in expected_kinds(ctx, sc, label):
            if kind not in have:
                bad.append("%s 的 %s 链路没有建立" % (label, kind))
    if sc.has(ctx.host):
        have = {(e["peer"], e["kind"]) for e in sc.ev(ctx.host) if e["type"] == "link" and e["state"] == "available"}
        for label in sc.present("members"):
            for kind in expected_kinds(ctx, sc, label):
                if (ctx.mid_of.get(label), kind) not in have:
                    bad.append("房主侧看不到 %s 的 %s 链路" % (label, kind))
    else:
        unsure.append("房主证据不可用，没法核对房主侧")
    if bad:
        return [Check("link.established", FAIL, _join(bad))]
    if unsure:
        return [Check("link.established", INCONCLUSIVE, _join(unsure))]
    return [Check("link.established", PASS, "各链路都实际建立",
                  metrics={"links": {label: expected_kinds(ctx, sc, label) for label in sc.present()}})]


def _available_ns(sc, label, kind):
    """这条链路在场景里处于 available 的总时长（纳秒）。"""
    begin, end, _has = sc.window(label)
    if begin is None or end is None:
        return 0
    total, current, begin_ns, end_ns = 0, None, begin, min(end, sc.end(label))
    for t, state in sc.timeline(label).get((1, kind), []):
        if state == "available" and current is None:
            current = max(t, begin_ns)
        elif state != "available" and current is not None:
            total += min(t, end_ns) - current
            current = None
    if current is not None:
        total += end_ns - current
    return max(total, 0)


def check_link_faults(ctx, sc):
    declared, recovery, crash = {}, set(), any(a.get("op") == "hostCrash" for a in sc.actions)
    for a in sc.actions:
        key = (a.get("device"), a.get("kind"))
        if a.get("op") == "linkDown" and not a.get("silent"):
            declared[key] = declared.get(key, 0) + 1
        elif a.get("op") == "linkUp":
            recovery.add(key)
        elif a.get("op") == "heal":
            recovery.add(("*", "*"))
    unexpected, matched, recoveries, not_recovered = [], set(), [], []
    for label in sc.present("members"):
        begin, end, has_end = sc.window(label)
        for o in outages(sc.timeline(label), begin, sc.end(label) if has_end else FAR):
            key = (label, o["kind"])
            if declared.get(key, 0) > 0 and key not in matched:
                matched.add(key)
            elif crash:
                matched.add(key)
            else:
                unexpected.append("%s 的 %s 链路在场景开始后 %.3f s 断开，脚本里没有登记" % (label, o["kind"], (o["from"] - begin) / 1e9))
            if o["to"] is not None:
                recoveries.append({"device": label, "kind": o["kind"], "outageMs": _ms(o["to"] - o["from"])})
            elif key in recovery or ("*", "*") in recovery or crash:
                not_recovered.append("%s 的 %s 链路直到场景结束都没有恢复" % (label, o["kind"]))
    missing = ["%s 的 %s 链路：登记了断链，记录里却没有" % key for key in declared if key not in matched and key[0] in sc.slices]
    problems = unexpected + not_recovered + missing
    duration = {label: (sc.window(label)[1] - sc.window(label)[0]) if sc.window(label)[1] is not None else None for label in sc.present("members")}
    metrics = {"unexpected": len(unexpected), "declared": len(declared), "recoveries": recoveries,
               "availability": {label: {kind: (round(_available_ns(sc, label, kind) / duration[label], 4) if duration[label] else None)
                                        for kind in M.LINK_KINDS} for label in sc.present("members")}}
    if problems:
        return [Check("link.faults", FAIL, _join(problems), metrics=metrics)]
    return [Check("link.faults", PASS, "非预期断链 0 次" + ("；登记的故障都在记录里出现，该恢复的都恢复了" if declared or crash else ""),
                  metrics=metrics)]


def check_link_continue(ctx, sc):
    findings, unsure, tested = [], [], False
    proof = ctx.ms("proofLifetimeMs", 2500)
    timeout = ctx.ms("peerTimeoutMs", 5000)
    for label in sc.present("members"):
        begin, end, _has = sc.window(label)
        timeline = sc.timeline(label)
        fresh = heartbeat_fresh(sc.ev(label), proof, 1)
        for o in outages(timeline, begin, sc.end(label)):
            remaining = usable_kinds(timeline, o["from"] + 1)
            if not remaining:
                continue
            tested = True
            stops = [e for e in sc.ev(label) if e["type"] in ("safety", "match", "room") and o["from"] <= e["t"] <= (o["to"] or sc.end(label))
                     and (e.get("reason") in LOSS_REASONS or e.get("state") == "reconnecting")]
            if not stops:
                continue
            last = last_before(fresh, o["from"])
            if last is None:
                unsure.append("%s 的 %s 断开时没有心跳证据，判不了中止是否合理" % (label, o["kind"]))
            elif o["from"] - last > timeout:
                findings.append("%s 的 %s 断开后中止了本局；那时心跳已超过失联时限，失能合规" % (label, o["kind"]))
            else:
                return [Check("link.continueOnHealthy", FAIL, "%s 的 %s 断开后还有 %s 可用、心跳新鲜，却中止了本局" % (
                    label, o["kind"], "、".join(sorted(remaining))), severity="safety")]
    if not tested:
        return [Check("link.continueOnHealthy", INCONCLUSIVE, "场景里没有「断掉一路、还有健康链路」的时刻")]
    if unsure:
        return [Check("link.continueOnHealthy", INCONCLUSIVE, _join(unsure))]
    return [Check("link.continueOnHealthy", PASS, "单链路退出时本局都继续了" + ("；" + _join(findings) if findings else ""))]


def check_link_all_lost(ctx, sc):
    limit = ctx.ms("allLinksLostDisableLimitMs", 5500)
    timeout = ctx.ms("peerTimeoutMs", 5000)
    margin = 500_000_000  # 静默失联要等失联时限才发现，留 0.5 s 处理余量（实验值，未核定）
    fails, unsure, metrics, tested = [], [], {}, False
    crashed = any(a.get("op") == "hostCrash" for a in sc.actions)
    for label in sc.present():
        pkts = sc.pkts(label)
        fresh = heartbeat_fresh(sc.ev(label), ctx.ms("proofLifetimeMs", 2500), 1)
        mid = ctx.mid_of.get(label)
        if label == ctx.host and crashed:
            unsure.append("房主进程异常退出：房主本机那一刻的失能无法从它自己的记录核实（机器人侧看门狗见 E04）")
            continue
        for moment in loss_moments(sc.ev(label), is_host=(label == ctx.host)):
            tested = True
            t_dis = first_disabled_after(pkts, moment["t"])
            if t_dis is None:
                fails.append("%s 全部链路丢失后到记录结束都没有失能控制包" % label)
                continue
            entry = {"kind": moment["kind"], "disableMs": _ms(t_dis - moment["t"])}
            if moment["kind"] == "detected":
                if t_dis - moment["t"] > limit:
                    fails.append("%s 全部链路丢失后 %s ms 才失能，超过 %s ms" % (label, _fmt(t_dis - moment["t"]), _ms(limit)))
            else:
                last = last_before(fresh, moment["t"])
                if last is None:
                    unsure.append("%s 的静默失联没有心跳证据，起点定不下来" % label)
                    entry["sinceLastFreshMs"] = None
                else:
                    entry["sinceLastFreshMs"] = _ms(t_dis - last)
                    if t_dis - last > timeout + margin:
                        fails.append("%s 心跳停止刷新后 %s ms 才失能，超过失联时限 %s ms 加 500 ms" % (label, _fmt(t_dis - last), _ms(timeout)))
            after = [e for e in sc.ev(label) if e["t"] >= moment["t"] - 1_000_000_000 and e["type"] in ("safety", "match", "room")]
            if not any(e.get("reason") in LOSS_REASONS or e.get("state") == "reconnecting" for e in after):
                fails.append("%s 全部链路丢失后的失能没有带失联原因，也没有进入重连" % label)
            still_ready = False
            for e in sc.ev(label):
                if e["type"] == "ready" and e["member"] == mid:
                    if e["source"] == "local":
                        still_ready = e["ready"]
                    elif e["ready"]:
                        still_ready = True
                if still_ready and e["t"] >= t_dis + 2_000_000:
                    fails.append("%s 全部链路丢失后本机仍保持 Ready" % label)
                    break
            metrics.setdefault(label, []).append(entry)
    if fails:
        return [Check("link.allLostDisable", FAIL, _join(fails), severity="safety", metrics=metrics)]
    if not tested:
        return [Check("link.allLostDisable", INCONCLUSIVE, "场景里没有发生全部链路丢失或房主失联")]
    if unsure:
        return [Check("link.allLostDisable", INCONCLUSIVE, _join(unsure), metrics=metrics)]
    return [Check("link.allLostDisable", PASS, "全部链路丢失后都在时限内失能、中止并清 Ready", metrics=metrics)]
