"""合成样本：确定性的六机仿真（全部标为 synthetic）。

按 ADR-0031 的协议语义在内存里建一个六机房间（1 房主 + 5 成员）。每台机器有自己的单调时钟
（固定偏移 + 固定漂移），消息真的走「全部可用链路各发一份、首个有效副本生效、后到的记重复、窗口外记迟到」。
每台设备把本机观测写进自己的事件序列，格式与真实采集端完全一样；另有一台探针机定时 ping 各设备，提供时间对齐证据。

这些样本只用来验证工具自己：计划、device.json 与报告都带 synthetic=true，不进入真实实体测试的通过统计。
固定种子 → 逐事件可复现。behavior 选项用来模拟有缺陷的产品行为（失联后自动恢复使能、普通消息解除锁存等），
给分析器提供必须判失败的负例。
"""
from __future__ import annotations

import heapq
import random

from . import model as M
from .catalog import SCENARIO_BY_ID

LATE_S_DEFAULT = 2  # 一份消息路上超过这个秒数才到，接收端按迟到处理（仿真取值）


def sec(value):
    return int(round(value * M.NS))


def msec(value):
    return int(round(value * 1e6))


def fnv1a64(text):
    h = 0xcbf29ce484222325
    for byte in text.encode("utf-8"):
        h ^= byte
        h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
    return h


def new_hb_peer():
    return {"out": 0, "echo": 0, "sent": {}, "fresh": None, "online": False}


def marker_offset(marker, schedule):
    """'teleop+1' 这样的标记换算成离统一开赛时刻的秒数。"""
    phase, _, tail = marker.partition("+")
    auto, transition, teleop = schedule
    base = {"start": 0, "auto": 0, "transition": auto, "teleop": auto + transition,
            "end": auto + transition + teleop}[phase]
    return base + float(tail or 0)


class Dev:
    """一台仿真驾驶站：状态 + 它自己的事件序列。"""

    def __init__(self, sim, label, member_id, role, interfaces, offset, drift_ppm, platform):
        self.sim = sim
        self.label = label
        self.member_id = member_id
        self.role = role
        self.iface = dict(interfaces)
        self.hardware = dict(self.iface)  # 这台电脑装了哪些接口；iface 是当前场景启用的链路
        self.offset = offset
        self.drift = drift_ppm * 1e-6
        self.platform = platform
        self.seq = 0
        self.events = []
        self.alive = True
        self.latched = False
        self.match = {"id": 0, "state": "idle", "reason": None}
        self.phase = "lobby"
        self.consent = False
        self.room = "outside"
        self.attachment = 0
        self.adopt = (0, 0)
        self.hb = {}
        self.seen = set()
        self.high = {}
        self.peer_attachment = {}
        self.incidents = set()
        self.edges = []
        self.ctl = 0
        self.known_stations = {}
        self.known_ready = set()
        self.mismatch_since = None
        self.own_incidents = []  # 本机发起过的急停事件序号（incidentSequence），断线时留着，重连后补送

    def local(self, true_ns):
        return int(self.offset + true_ns + true_ns * self.drift)

    def emit(self, event_type, **fields):
        self.seq += 1
        event = {"seq": self.seq, "t": self.local(self.sim.t), "type": event_type}
        event.update(fields)
        self.events.append(event)


class Prober:
    """探针机：定时 ping 各设备，往返时刻记在自己的时钟上。"""

    def __init__(self, sim):
        self.sim = sim
        self.offset = sim.rng.randint(0, sec(50)) + sec(9000)
        self.drift = sim.rng.uniform(-50, 50) * 1e-6
        self.lines = []
        self.n = 0

    def local(self, true_ns):
        return int(self.offset + true_ns + true_ns * self.drift)

    def tick(self):
        for dev in self.sim.all_devices():
            if not dev.alive:
                continue
            self.n += 1
            latency = msec(self.sim.rng.uniform(0.2, 0.7))
            self.lines.append({"t": self.local(self.sim.t), "dev": dev.label, "id": self.n, "dir": "tx"})
            self.sim.at(latency // 2, self.dev_received, dev, self.n)
            self.sim.at(latency, self.reply_received, dev, self.n)
        self.sim.at(sec(self.sim.options.get("probeIntervalS", 10)), self.tick)

    def dev_received(self, dev, ping_id):
        if dev.alive:
            dev.emit("probe", id=ping_id, dir="rx")

    def reply_received(self, dev, ping_id):
        if dev.alive:
            self.lines.append({"t": self.local(self.sim.t), "dev": dev.label, "id": ping_id, "dir": "rx"})


class Sim:
    def __init__(self, seed, params, options=None):
        self.rng = random.Random(seed)
        self.params = params
        self.options = options or {}
        self.behavior = self.options.get("behavior", {})
        self.hb_interval = msec(params["heartbeatIntervalMs"])
        self.proof = msec(params["proofLifetimeMs"])
        self.timeout = msec(params["peerTimeoutMs"])
        self.confirm_timeout = msec(params.get("stateConfirmationTimeoutMs", 2 * params["heartbeatIntervalMs"]))
        self.room_lost_timeout = sec(30)
        self.late_s = sec(self.options.get("lateS", LATE_S_DEFAULT))
        self.schedule = tuple(self.options.get("schedule", (5, 3, 8)))
        self.countdown = sec(self.options.get("countdownS", 5))
        self.dense = msec(self.options.get("controlDenseMs", 20))
        self.sparse = msec(self.options.get("controlSparseMs", 500))
        self.dense_window = sec(self.options.get("controlDenseWindowS", 0.5))
        self.t = 0
        self.queue = []
        self.counter = 0
        self.devs = {}
        self.by_mid = {}
        self.members = []
        self.host = None
        self.paths = {}
        self.next_msg = {}
        self.authority = {"matchID": 0, "phase": "lobby", "stations": {}, "ready": [], "participants": [], "revision": 0, "fp": 0}
        self.incident_seq = {}
        self.history = []
        self.match_T0 = None
        self.match_counter = 0
        self.holds = {}          # (目标, 消息种类) → 要扣住的时延
        self.hold_any = {}       # 目标 → 下一条消息扣住的时延
        self.last_sent = {}      # (目标, 消息种类) → (msg, links)
        self.last_sent_from = {}  # (目标, 消息种类, 发送者) → msg
        self.observed_down = {}  # 成员号 → 已观测到断开的链路种类
        self.snapshots = {}      # 目标 → 发过的 snapshot
        self.prober = None
        self.actions = []        # 场景做过的动作（故障、按键），写进计划的 faults

    # ---- 事件循环 ----
    def at(self, delay, fn, *args):
        self.counter += 1
        heapq.heappush(self.queue, (self.t + int(delay), self.counter, fn, args))

    def at_abs(self, time_ns, fn, *args):
        self.counter += 1
        heapq.heappush(self.queue, (int(time_ns), self.counter, fn, args))

    def run_until(self, time_ns):
        while self.queue and self.queue[0][0] <= time_ns:
            when, _, fn, args = heapq.heappop(self.queue)
            self.t = when
            fn(*args)
        self.t = max(self.t, time_ns)

    def run_for(self, delay):
        self.run_until(self.t + delay)

    def all_devices(self):
        return [self.host] + list(self.members)

    def online_members(self):
        return [m for m in self.members if m.alive and m.room == "inRoom"]

    def believed_online(self):
        """房主凭在线证明相信还在线的成员（决策依据），与「事实上还在房间里」区分开。"""
        return [m for m in self.online_members() if (self.host.hb.get(m.member_id) or {}).get("online")]

    # ---- 建设备 ----
    def add_device(self, label, member_id, role, interfaces, platform):
        offset = self.rng.randint(-sec(400), sec(400)) + sec(5000)
        drift = self.rng.uniform(-50, 50)
        dev = Dev(self, label, member_id, role, interfaces, offset, drift, platform)
        self.devs[label] = dev
        self.by_mid[member_id] = dev
        self.next_msg[member_id] = 1
        if role == "host":
            self.host = dev
        else:
            self.members.append(dev)
            for kind in M.LINK_KINDS:
                up = bool(interfaces.get(kind)) and bool(self.host.iface.get(kind))
                self.paths[(member_id, kind)] = {"state": "available" if up else "down", "inst": 1, "silent": False}
            self.at(self.hb_interval, self.hb_tick, dev)
            self.at(sec(1.5), self.snapshot_tick, dev)
        self.at(0, self.control_tick, dev)
        return dev

    def start_prober(self):
        self.prober = Prober(self)
        self.at(0, self.prober.tick)

    # ---- 链路 ----
    def usable(self, member_id):
        """事实上还能走包的链路（投递用）。"""
        member = self.by_mid[member_id]
        out = []
        for kind in M.LINK_KINDS:
            path = self.paths[(member_id, kind)]
            if path["state"] == "available" and not path["silent"] and self.host.iface[kind] and member.iface[kind]:
                out.append(kind)
        return out

    def observed_usable(self, member_id):
        """两端「看得见」的可用链路（决策用）：断开要等观测到才算数，没观测到的按仍可用处理。"""
        return [kind for kind in M.LINK_KINDS if kind not in self.observed_down.get(member_id, ()) and self.host.iface[kind]
                and self.by_mid[member_id].iface[kind]]

    def latency(self, kind):
        if kind == "ethernet":
            return msec(0.3 + self.rng.random() * 1.2)
        if kind == "wifi":
            return msec(2 + self.rng.random() * 16)
        return msec(max(15, self.rng.lognormvariate(3.6, 0.5)))

    def link_down(self, member, kind, detection_s=None, silent=False):
        self.actions.append({"op": "linkDown", "device": member.label, "kind": kind, "silent": silent})
        path = self.paths[(member.member_id, kind)]
        if silent:
            path["silent"] = True  # 链路哑掉：不报 down，包有去无回，只能靠心跳超时发现
            return
        if path["state"] == "down":
            return
        path["state"] = "down"
        detection = sec(detection_s if detection_s is not None else (2.0 if kind == "bluetooth" else 0.02))
        self.at(detection, self.link_down_observed, member, kind)

    def link_down_observed(self, member, kind):
        inst = self.paths[(member.member_id, kind)]["inst"]
        self.host.emit("link", peer=member.member_id, kind=kind, inst=inst, state="down", reason="peerClosed")
        member.emit("link", peer=1, kind=kind, inst=inst, state="down", reason="peerClosed")
        self.observed_down.setdefault(member.member_id, set()).add(kind)
        if not self.observed_usable(member.member_id) and member.room == "inRoom":
            self.member_host_lost(member, "roomLinkLoss")
            self.host_member_lost(member, "linkLost")

    def link_up(self, member, kind, reconnect_s=None):
        self.actions.append({"op": "linkUp", "device": member.label, "kind": kind})
        path = self.paths[(member.member_id, kind)]
        path["state"] = "available"
        path["silent"] = False
        path["inst"] += 1  # 同类链路的新代次
        self.at(sec(reconnect_s if reconnect_s is not None else self.rng.uniform(0.3, 1.2)), self.link_up_observed, member, kind)

    def link_established(self, member, kind):
        self.observed_down.setdefault(member.member_id, set()).discard(kind)
        inst = self.paths[(member.member_id, kind)]["inst"]
        self.host.emit("link", peer=member.member_id, kind=kind, inst=inst, state="available", reason="associated")
        member.emit("link", peer=1, kind=kind, inst=inst, state="available", reason="associated")

    def link_up_observed(self, member, kind):
        inst = self.paths[(member.member_id, kind)]["inst"]
        self.host.emit("link", peer=member.member_id, kind=kind, inst=inst, state="connecting", reason="reconnect")
        member.emit("link", peer=1, kind=kind, inst=inst, state="connecting", reason="reconnect")
        self.link_established(member, kind)
        if member.room == "reconnecting":
            self.rejoin(member)

    def partition(self, silent=False):
        for member in self.members:
            for kind in M.LINK_KINDS:
                path = self.paths[(member.member_id, kind)]
                if path["state"] == "available" or path["silent"]:
                    self.link_down(member, kind, silent=silent)

    def heal(self):
        self.actions.append({"op": "heal"})
        for member in self.members:
            for kind in M.LINK_KINDS:
                path = self.paths[(member.member_id, kind)]
                if path["state"] == "down" or path["silent"]:
                    self.link_up(member, kind)

    # ---- 消息 ----
    def send(self, sender, peer_member_id, kind, extra=None):
        target = self.host if sender is not self.host else self.by_mid[peer_member_id]
        links = self.usable(peer_member_id if sender is self.host else sender.member_id)
        if not links:
            return None
        message_id = self.next_msg[sender.member_id]
        self.next_msg[sender.member_id] += 1
        msg = {"kind": kind, "sender": sender.member_id, "attachment": sender.attachment, "messageID": message_id, "_sent": self.t}
        if extra:
            msg.update(extra)
        sender.emit("msg", dir="tx", links=list(links), target=target.member_id, **{k: v for k, v in msg.items() if not k.startswith("_")})
        hold = self.hold_any.pop(target.label, None) or self.holds.pop((target.label, kind), None) or 0
        for link in links:
            self.at(self.latency(link) + hold, self.deliver, target, dict(msg), link)
        self.last_sent[(target.label, kind)] = (dict(msg), list(links))
        self.last_sent_from[(target.label, kind, sender.member_id)] = dict(msg)
        if kind == "snapshot":
            self.snapshots.setdefault(target.label, []).append(dict(msg))
        return msg

    def deliver(self, target, msg, link):
        path_mid = msg["sender"] if target is self.host else target.member_id
        if link not in self.usable(path_mid):
            return  # 途中链路断了或哑了：这一份丢掉
        if msg["kind"] == "emergency" and target.label in self.behavior.get("drop_emergency_rx", ()):
            return
        accepted = self.receive(target, msg, link)
        if accepted and self.behavior.get("unlatch_by_normal_message") and target.latched \
                and target.label in self.behavior["unlatch_by_normal_message"] and msg["kind"] != "emergency":
            target.latched = False  # 有缺陷的产品：一条普通消息把锁存解掉了
            target.emit("latch", latched=False, source="network", origin=None, incidentSeq=None)

    def receive(self, target, msg, link):
        kind = msg["kind"]
        fields = {"dir": "rx", "kind": kind, "link": link}
        if kind == "emergency":
            key = ("em", msg["origin"], msg["incidentSeq"])
            dup = key in target.incidents
            fields.update({"origin": msg["origin"], "incidentSeq": msg["incidentSeq"], "dup": dup, "late": False, "conflict": False})
            target.emit("msg", **fields)
            target.incidents.add(key)
            if not dup:
                self.on_emergency(target, msg["origin"], msg["incidentSeq"])
            return False
        key = (msg["sender"], msg["attachment"], msg["messageID"])
        high = target.high.get((msg["sender"], msg["attachment"]), 0)
        dup = key in target.seen
        # 迟到：旧 attachment 的消息；还没建立会话（不知道对方当前 attachment）就到的普通消息，入房请求与应答除外；
        # 以及一份消息在路上耽搁得太久。上一个房间还在路上的心跳就属于前两种。
        known = target.peer_attachment.get(msg["sender"])
        late = ((known is not None and msg["attachment"] < known)
                or (known is None and kind not in ("join", "rejoin", "joinAccept", "rejected"))
                or (self.t - msg.get("_sent", self.t) > self.late_s))
        fields.update({"sender": msg["sender"], "attachment": msg["attachment"], "messageID": msg["messageID"],
                       "dup": dup, "late": late, "conflict": False})
        for name in ("revision", "fp", "matchID", "hbSeq", "echoSeq", "member", "station", "want", "origin", "incidentSeq", "latched"):
            if name in msg:
                fields[name] = msg[name]
        if kind == "rejected":
            fields.update({"requestMessageID": msg.get("requestMessageID"), "requestKind": msg.get("requestKind")})
        target.emit("msg", **fields)
        if dup or late:
            return False
        target.seen.add(key)
        target.high[(msg["sender"], msg["attachment"])] = max(high, msg["messageID"])
        if target is self.host:
            self.host_handle(msg)
        else:
            before = target.adopt[0]
            self.member_handle(target, msg)
            if kind in ("station", "ready", "countdown", "matchStart", "phase", "abort") and msg["revision"] > before + 1:
                self.request_snapshot(target)  # 中间有 revision 没收到（乱序被丢或丢了包）：拉一份完整状态对齐
        return True

    def request_snapshot(self, member):
        member.emit("note", text="requestSnapshot")
        self.at(msec(0.5), self.send, self.host, member.member_id, "snapshot", self.envelope())

    # ---- 注入 ----
    def inject_duplicate(self, kind, target_label):
        """把最近发给目标的这类消息在每条链路上再送一份（重复副本）。"""
        msg, links = self.last_sent[(target_label, kind)]
        target = self.devs[target_label]
        for link in links:
            self.at(self.latency(link) + msec(3), self.deliver, target, dict(msg), link)
        self.actions.append({"op": "duplicate", "kind": kind, "target": target_label})

    def inject_delay(self, kind, target_label, delay):
        self.holds[(target_label, kind)] = delay
        self.actions.append({"op": "delay", "kind": kind, "target": target_label})

    def hold_next_to(self, target_label, delay):
        self.hold_any[target_label] = delay
        self.actions.append({"op": "reorder", "target": target_label})

    def replay_stale_snapshot(self, target_label, index=0):
        """用一个新 messageID 重发一份旧 revision 的快照（过期状态）。"""
        target = self.devs[target_label]
        old = self.snapshots[target_label][index]
        self.send(self.host, target.member_id, "snapshot", {k: old[k] for k in ("revision", "fp", "matchID", "phase", "stations", "ready")})
        self.actions.append({"op": "stale", "target": target_label})

    def replay_old_command(self, target_label, kind):
        """把目标设备换 attachment 之前发过的命令再送一份到房主（旧 attachment 的 Ready 等）。"""
        member = self.devs[target_label]
        copy = dict(self.last_sent_from[(self.host.label, kind, member.member_id)])
        copy["messageID"] = 900 + member.member_id
        self.at(msec(2), self.deliver, self.host, copy, "ethernet")
        self.actions.append({"op": "oldAttachment", "kind": kind, "target": target_label})

    def replay_old_to_member(self, target_label, kind):
        """把之前发给成员的一类消息再送一份（例如重连后才到的旧开赛）。"""
        msg, links = self.last_sent[(target_label, kind)]
        target = self.devs[target_label]
        for link in links:
            self.at(self.latency(links[0]) + msec(4), self.deliver, target, dict(msg), link)
        self.actions.append({"op": "oldAttachment", "kind": kind, "target": target_label, "to": "member"})

    def replay_emergency_copy(self, origin_label, seq, target_label):
        """把一份急停事件的旧副本再送到目标（重连补送或人工复位后的旧副本）。"""
        origin = self.devs[origin_label]
        target = self.devs[target_label]
        copy = {"kind": "emergency", "origin": origin.member_id, "incidentSeq": seq, "sender": 1,
                "attachment": self.host.attachment, "messageID": 0}
        self.at(msec(2), self.deliver, target, copy, "wifi")

    # ---- 权威状态 ----
    def canonical(self):
        a = self.authority
        return "%d|%s|%s|%s|%s" % (a["matchID"], a["phase"], sorted(a["stations"].items(), key=lambda kv: kv[0]),
                                   sorted(a["ready"]), sorted(a["participants"]))

    def bump(self):
        a = self.authority
        a["revision"] += 1
        a["fp"] = fnv1a64(self.canonical()) & 0xFFFFFFFF
        self.host.adopt = (a["revision"], a["fp"])

    def envelope(self, **extra):
        a = self.authority
        out = {"revision": a["revision"], "fp": a["fp"], "matchID": a["matchID"], "phase": a["phase"],
               "stations": {str(k): v for k, v in a["stations"].items()}, "ready": list(a["ready"])}
        out.update(extra)
        return out

    def broadcast(self, kind, **extra):
        """房主把权威状态变化记在自己的序列里，并向全部在线成员各发一份。"""
        a = self.authority
        self.host.emit("state", revision=a["revision"], fp=a["fp"], matchID=a["matchID"], phase=a["phase"])
        if kind == "station":
            self.host.emit("station", member=extra["member"], station=extra["station"], revision=a["revision"])
            if extra["member"] == 1:
                self.host.station = extra["station"]
        elif kind == "ready":
            self.host.emit("ready", member=extra["member"], ready=extra["ready"], revision=a["revision"], source="host")
        for member in self.online_members():
            self.send(self.host, member.member_id, kind, self.envelope(**extra))

    def adopt_state(self, dev, msg):
        rev, fp = msg["revision"], msg["fp"]
        if rev < dev.adopt[0]:
            return False
        if rev == dev.adopt[0]:
            return fp == dev.adopt[1]
        dev.adopt = (rev, fp)
        dev.emit("state", revision=rev, fp=fp, matchID=msg["matchID"], phase=msg["phase"])
        return True

    def apply_full_state(self, dev, msg):
        """采纳一份完整状态：只把变化的站位与 Ready 记进事件。"""
        for member_id, station in sorted(msg["stations"].items(), key=lambda kv: int(kv[0])):
            member_id = int(member_id)
            if member_id in dev.known_stations and dev.known_stations[member_id] == station:
                continue
            dev.known_stations[member_id] = station
            dev.emit("station", member=member_id, station=station, revision=msg["revision"])
            if member_id == dev.member_id:
                dev.station = station
        ready = set(int(x) for x in msg["ready"])
        for member_id in sorted(ready - dev.known_ready):
            dev.emit("ready", member=member_id, ready=True, revision=msg["revision"], source="host")
        for member_id in sorted(dev.known_ready - ready):
            # 权威 Ready 列表在开赛那一刻清空；本机的同意保留到起跑那一刻，不在这里收回
            dev.emit("ready", member=member_id, ready=False, revision=msg["revision"], source="host")
        dev.known_ready = ready

    # ---- 成员侧处理 ----
    def member_handle(self, dev, msg):
        kind = msg["kind"]
        if kind == "heartbeat":
            self.on_heartbeat(dev, msg, 1)
            return
        if kind == "rejected":
            if dev.consent:  # 房主拒收了本机的 Ready：同意自己收回
                dev.consent = False
                dev.emit("ready", member=dev.member_id, ready=False, revision=dev.adopt[0], source="local")
            return
        if kind == "safetyState":
            return
        if kind == "joinAccept":
            dev.room = "inRoom"
            dev.attachment = msg["attachmentTarget"]
            dev.peer_attachment[1] = msg["attachment"]
            dev.emit("room", state="inRoom", role="member", memberID=dev.member_id, attachmentID=dev.attachment)
            self.adopt_state(dev, msg)
            self.apply_full_state(dev, msg)
            peer = dev.hb.setdefault(1, new_hb_peer())
            peer["fresh"] = self.t
            if not peer["online"]:
                peer["online"] = True
                dev.emit("presence", peer=1, state="online", evidence="joinAccept")
            self.schedule_stale_check(dev, 1)
            for seq in list(dev.own_incidents):  # 发起端保留自己发起的事件，重连后向房主补送
                self.send(dev, 1, "emergency", {"origin": dev.member_id, "incidentSeq": seq})
            return
        if not self.adopt_state(dev, msg):
            return
        if kind == "station":
            dev.emit("station", member=msg["member"], station=msg["station"], revision=msg["revision"])
            if msg["member"] == dev.member_id:
                dev.station = msg["station"]
                dev.known_stations[dev.member_id] = msg["station"]
                if msg["station"] is None and dev.consent:
                    dev.consent = False
                    dev.emit("ready", member=dev.member_id, ready=False, revision=msg["revision"], source="local")
        elif kind == "ready":
            dev.emit("ready", member=msg["member"], ready=msg["ready"], revision=msg["revision"], source="host")
            if msg["member"] == dev.member_id:
                if msg["ready"]:
                    dev.known_ready.add(dev.member_id)
                else:
                    dev.known_ready.discard(dev.member_id)
                    dev.consent = False
        elif kind == "matchStart":
            if dev.consent and dev.member_id in msg["participants"]:
                self.arm_local(dev, self.match_T0)
            elif dev.consent:
                dev.consent = False  # 房间已开赛而本机不在参赛名单里：同意自己收回（notListed）
                dev.emit("ready", member=dev.member_id, ready=False, revision=msg["revision"], source="local")
        elif kind == "abort":
            if dev.match["state"] in ("armed", "running"):
                self.local_stop(dev, "hostAbortedMatch")
        elif kind == "snapshot":
            self.apply_full_state(dev, msg)

    def on_heartbeat(self, dev, msg, peer_mid):
        if dev is not self.host and dev.room != "inRoom":
            return  # 不在房间里就不认房间心跳（上一个房间还在路上的包会被拦下）
        peer = dev.hb.setdefault(peer_mid, new_hb_peer())
        if msg["hbSeq"] > peer["echo"]:
            peer["echo"] = msg["hbSeq"]
        echo = msg.get("echoSeq") or 0
        if echo and echo in peer["sent"]:
            if self.t - peer["sent"][echo] <= self.proof:
                peer["fresh"] = self.t
                if not peer["online"]:
                    peer["online"] = True
                    dev.emit("presence", peer=peer_mid, state="online", evidence="freshHeartbeat")
                self.schedule_stale_check(dev, peer_mid)
                if dev is not self.host:
                    self.note_consistency(dev, msg)
            # 过期回显：不刷新在线状态，只留日志

    def note_consistency(self, dev, msg):
        """新鲜心跳的 revision / 指纹与已采纳权威状态比对本机。
        携带旧 revision 的在途心跳不算不一致；revision 不低于已采纳值却对不上的，要持续超过状态确认期限才失能
        （P2 Aggregator.Timings.stateConfirmationTimeout 的语义），期间来了一份一致的心跳就算解除。"""
        seen = (msg["revision"], msg["fp"])
        if seen == dev.adopt or msg["revision"] < dev.adopt[0]:
            if seen == dev.adopt:
                dev.mismatch_since = None
            return
        if dev.mismatch_since is None:
            dev.mismatch_since = self.t
            self.at(self.confirm_timeout, self.check_mismatch, dev, self.t)

    def check_mismatch(self, dev, since):
        if dev.alive and dev.mismatch_since == since:
            dev.mismatch_since = None
            self.inconsistent(dev)

    def inconsistent(self, dev):
        if dev.match["state"] in ("armed", "running"):
            self.local_stop(dev, "inconsistentState")
        else:
            dev.emit("note", text="requestSnapshot")

    def schedule_stale_check(self, dev, peer_mid):
        self.at(self.timeout, self.check_stale, dev, peer_mid, dev.hb[peer_mid]["fresh"])

    def check_stale(self, dev, peer_mid, stamp):
        if not dev.alive:
            return
        peer = dev.hb.get(peer_mid)
        if peer and peer["online"] and peer["fresh"] == stamp:
            self.mark_offline(dev, peer_mid, "timeout")
            if dev is self.host:
                self.host_member_lost(self.by_mid[peer_mid], "timeout")
            else:
                self.member_host_lost(dev, "roomLinkLoss")

    def mark_offline(self, dev, peer_mid, evidence):
        peer = dev.hb.setdefault(peer_mid, new_hb_peer())
        was = peer["online"]
        peer["online"] = False
        if was:
            dev.emit("presence", peer=peer_mid, state="offline" if dev is self.host else "unknown", evidence=evidence)

    def member_host_lost(self, member, reason):
        self.mark_offline(member, 1, "timeout" if reason == "inconsistentState" else "linkLost")
        if member.room != "inRoom":
            return
        member.room = "reconnecting"
        member.emit("room", state="reconnecting", role="member", memberID=member.member_id, attachmentID=member.attachment)
        if self.behavior.get("no_disable_on_all_lost") and member.label in self.behavior["no_disable_on_all_lost"]:
            return  # 有缺陷的产品：全链路丢失后没有失能
        if self.behavior.get("late_disable_on_loss") and member.label in self.behavior["late_disable_on_loss"]:
            self.at(sec(7), self.local_stop, member, reason)  # 有缺陷的产品：拖到 7 秒之后才失能
        else:
            self.local_stop(member, reason)
        self.at(self.room_lost_timeout, self.room_expire, member)

    def room_expire(self, member):
        if member.room == "reconnecting":
            member.room = "outside"
            member.emit("room", state="outside", role="none", memberID=0, attachmentID=member.attachment)
            member.emit("presence", peer=1, state="unknown", evidence="roomLostTimeout")

    # ---- 房主侧处理 ----
    def host_handle(self, msg):
        kind = msg["kind"]
        member = self.by_mid[msg["sender"]]
        if kind == "heartbeat":
            self.on_heartbeat(self.host, msg, member.member_id)
            return
        if kind in ("safetyState", "log", "diagnostic"):
            return
        a = self.authority
        if kind in ("join", "rejoin"):
            if kind == "join":
                a["stations"][member.member_id] = None
            else:
                a["stations"].setdefault(member.member_id, None)
            self.bump()
            self.send(self.host, member.member_id, "joinAccept", self.envelope(attachmentTarget=msg["attachmentTarget"]))
            self.host.peer_attachment[member.member_id] = msg["attachmentTarget"]
            self.host.hb[member.member_id] = new_hb_peer()  # 新会话：心跳序号两边都从头数
            peer = self.host.hb.setdefault(member.member_id, new_hb_peer())
            peer["fresh"] = self.t
            if not peer["online"]:
                peer["online"] = True
                self.host.emit("presence", peer=member.member_id, state="online", evidence="joinAccept")
            self.schedule_stale_check(self.host, member.member_id)
            if kind == "rejoin":  # 重连确认后先补送急停事件，再恢复普通大厅同步
                for origin, seq in self.history:
                    self.send(self.host, member.member_id, "emergency", {"origin": origin, "incidentSeq": seq})
            return
        if kind == "ready":
            want = msg["want"]
            allowed = (not want) or (a["stations"].get(member.member_id) is not None and a["phase"] == "lobby")
            if allowed:
                if want and member.member_id not in a["ready"]:
                    a["ready"].append(member.member_id)
                if not want and member.member_id in a["ready"]:
                    a["ready"].remove(member.member_id)
                self.bump()
                self.broadcast("ready", member=member.member_id, ready=want)
            else:
                self.send(self.host, member.member_id, "rejected",
                          self.envelope(requestMessageID=msg["messageID"], requestKind="ready", reason="notReadyAllowed"))
            return

    def host_member_lost(self, member, reason):
        if not self.host.alive:
            return
        self.mark_offline(self.host, member.member_id, reason)
        a = self.authority
        changed = False
        if member.member_id in a["ready"]:
            a["ready"].remove(member.member_id)
            changed = True
        if member.member_id in a["participants"] and a["phase"] in ("countdown", "auto", "transition", "teleop"):
            a["participants"].remove(member.member_id)
            changed = True
        if changed:
            self.bump()
            self.broadcast("snapshot")
        if not self.believed_online() and self.host.match["state"] in ("armed", "running"):
            self.local_stop(self.host, "roomLinkLoss")

    # ---- 本机赛程 ----
    def arm_local(self, dev, t0):
        auto, transition, teleop = (sec(x) for x in self.schedule)

        def jitter():
            return msec(self.rng.uniform(1.0, 6.0))

        times = [t0 + jitter(), t0 + auto + jitter(), t0 + auto + transition + jitter(), t0 + auto + transition + teleop + jitter()]
        dev.edges = times
        dev.match = {"id": self.authority["matchID"], "state": "armed", "reason": None}
        dev.phase = "countdown"
        dev.emit("match", state="armed", matchID=dev.match["id"])
        for when, phase in zip(times, ("auto", "transition", "teleop", "finished")):
            self.at_abs(when, self.dev_phase, dev, phase)

    def dev_phase(self, dev, phase):
        if not dev.alive or dev.match["state"] not in ("armed", "running"):
            return
        dev.phase = phase
        if phase == "auto":
            dev.match["state"] = "running"
            dev.emit("match", state="running", matchID=dev.match["id"])
        elif phase == "finished":
            dev.match["state"] = "finished"
            dev.emit("match", state="finished", matchID=dev.match["id"])
        if dev is self.host:
            self.authority["phase"] = phase
            if phase == "finished":
                self.authority["participants"] = []
            self.bump()
            self.broadcast("phase")
        self.at(msec(self.rng.uniform(0, 20)), self.emit_control, dev)

    def control_tick(self, dev):
        now = self.t
        nxt = now + self.sparse
        if dev.alive:
            self.emit_control(dev)
            near = any(abs(edge - now) <= self.dense_window for edge in dev.edges)
            nxt = now + (self.dense if near else self.sparse)
            for edge in dev.edges:
                start = edge - self.dense_window
                if now < start < nxt:
                    nxt = start
        self.at(max(nxt - now, msec(1)), self.control_tick, dev)  # 进程不在时不出帧，但节拍保留，回来后接着发

    def emit_control(self, dev):
        if not dev.alive:
            return
        running = dev.match["state"] == "running"
        enabled = running and dev.phase in ("auto", "teleop") and not dev.latched
        dev.emit("controlOut", enabled=enabled, mode=2 if dev.phase == "auto" else 0, estop=dev.latched, ctlSeq=dev.ctl)
        dev.ctl += 1

    # ---- 停机与锁存 ----
    def local_stop(self, dev, reason, emit_safety=True):
        if dev.match["state"] in ("armed", "running"):
            dev.match["state"] = "aborted"
            dev.match["reason"] = reason
            dev.edges = []
            dev.emit("match", state="aborted", matchID=dev.match["id"], reason=reason)
        if emit_safety:
            dev.emit("safety", output="disable", reason=reason)
        if dev.consent:
            dev.consent = False
            dev.known_ready.discard(dev.member_id)
            dev.emit("ready", member=dev.member_id, ready=False, revision=dev.adopt[0], source="local")
            if dev is not self.host and dev.room == "inRoom":
                self.send(dev, 1, "ready", {"member": dev.member_id, "want": False})
        self.at(msec(1.5), self.emit_control, dev)  # 补发失能帧
        if self.behavior.get("re_enable_after_loss") and dev.label in self.behavior["re_enable_after_loss"] \
                and reason == "roomLinkLoss":
            self.at(sec(1.0), self.bug_resume, dev)

    def bug_resume(self, dev):
        # 有缺陷的产品：失联停机之后自己又回到运行态（失联后自动恢复使能）
        if dev.match["state"] == "aborted":
            dev.match["state"] = "running"
            dev.phase = "teleop"
            dev.emit("match", state="running", matchID=dev.match["id"])
            self.emit_control(dev)

    def latch_local(self, dev, origin, seq, source):
        if dev.latched:
            return
        dev.latched = True
        dev.emit("latch", latched=True, source=source, origin=origin, incidentSeq=seq)
        dev.emit("safety", output="estop", reason="roomGlobalEmergency")
        self.local_stop(dev, "roomGlobalEmergency", emit_safety=False)

    def on_emergency(self, dev, origin, seq):
        self.latch_local(dev, origin, seq, "remoteEvent")
        if dev is self.host:
            if (origin, seq) not in self.history:
                self.history.append((origin, seq))  # 房主记住自己核实过的事件，重连的成员回来后补送
            for member in self.members:  # 房主验证来源后先锁存本机，再向全部成员的全部可用链路转发
                if member.member_id != origin:
                    self.send(self.host, member.member_id, "emergency", {"origin": origin, "incidentSeq": seq})
        else:
            self.send(dev, 1, "safetyState", {"latched": True, "origin": origin, "incidentSeq": seq})

    def estop(self, dev):
        self.actions.append({"op": "estop", "device": dev.label})
        seq = self.incident_seq.get(dev.member_id, 0) + 1
        self.incident_seq[dev.member_id] = seq
        dev.emit("key", key="space", scope="global")
        dev.own_incidents.append(seq)
        slow = self.behavior.get("stop_latency_ms") or {}
        if dev.label in slow:  # 有缺陷的产品：按键之后拖了很久才失能
            self.at(msec(slow[dev.label]), self.latch_local, dev, dev.member_id, seq, "localKey")
            self.at(msec(slow[dev.label]), self.send_emergency, dev, seq)
        else:
            self.latch_local(dev, dev.member_id, seq, "localKey")
            self.send_emergency(dev, seq)

    def send_emergency(self, dev, seq):
        if dev is self.host:
            if (dev.member_id, seq) not in self.history:
                self.history.append((dev.member_id, seq))
            for member in self.members:
                self.send(self.host, member.member_id, "emergency", {"origin": dev.member_id, "incidentSeq": seq})
        else:
            self.send(dev, 1, "emergency", {"origin": dev.member_id, "incidentSeq": seq})
            self.send(dev, 1, "safetyState", {"latched": True, "origin": dev.member_id, "incidentSeq": seq})

    def press_space_again(self, dev):
        # 已锁存时再按一次 Space：锁存不变；发起端补发同一事件（对端只见重复副本）
        self.actions.append({"op": "estopRepeat", "device": dev.label})
        dev.emit("key", key="space", scope="global")
        seq = self.incident_seq.get(dev.member_id, 0)
        if seq:
            self.send_emergency(dev, seq)

    def manual_reset(self, dev):
        self.actions.append({"op": "manualReset", "device": dev.label})
        if dev.latched:
            dev.latched = False
            dev.emit("latch", latched=False, source="manualReset", origin=None, incidentSeq=None)

    def key_return(self, dev):
        self.actions.append({"op": "return", "device": dev.label})
        dev.emit("key", key="return", scope="foreground")
        self.local_stop(dev, "localDisable")

    # ---- 房间操作 ----
    def scenario(self, scenario_id, instance, state):
        for dev in self.all_devices():
            if dev.alive:
                dev.emit("scenario", id=scenario_id, instance=instance, state=state)

    def create_room(self):
        host = self.host
        host.alive = True
        previous = self.authority["revision"] if self.authority else 0
        self.authority = {"matchID": 0, "phase": "lobby", "stations": {1: None}, "ready": [], "participants": [], "revision": previous, "fp": 0}
        self.match_counter = 0
        if host.match["state"] in ("armed", "running"):  # 进程重启回来：上一局随进程没了，记录里写明白
            host.emit("match", state="aborted", matchID=host.match["id"], reason="roomHostLost")
        if host.consent:
            host.emit("ready", member=host.member_id, ready=False, revision=host.adopt[0], source="local")
        host.match = {"id": 0, "state": "idle", "reason": None}
        host.phase = "lobby"
        host.consent = False
        host.station = None
        host.edges = []
        host.hb = {}
        host.peer_attachment = {}
        host.known_stations = {1: None}
        host.known_ready = set()
        host.room = "inRoom"
        host.attachment += 1
        host.seen = set()
        host.high = {}
        host.incidents = set()
        self.history = []
        self.incident_seq = {}
        self.bump()
        host.emit("room", state="inRoom", role="host", memberID=1, attachmentID=host.attachment)
        host.emit("station", member=1, station=None, revision=self.authority["revision"])
        self.broadcast("snapshot")

    def join(self, member):
        member.alive = True
        member.room = "joining"
        member.attachment += 1
        member.match = {"id": 0, "state": "idle", "reason": None}
        member.phase = "lobby"
        member.consent = False
        member.station = None
        member.edges = []
        member.seen = set()
        member.high = {}
        member.known_stations = {}
        member.known_ready = set()
        member.incidents = set()
        member.own_incidents = []
        member.hb = {}  # 新房间 = 新的心跳会话，序号从头发
        member.peer_attachment = {}  # 房主在这个房间的 attachment 要等入房应答才知道
        member.emit("room", state="joining", role="member", memberID=member.member_id, attachmentID=member.attachment)
        for kind in self.usable(member.member_id):
            inst = self.paths[(member.member_id, kind)]["inst"]
            member.emit("link", peer=1, kind=kind, inst=inst, state="connecting", reason="join")
            self.host.emit("link", peer=member.member_id, kind=kind, inst=inst, state="connecting", reason="join")
            self.at(msec(self.rng.uniform(20, 200)), self.link_established, member, kind)
        self.send(member, 1, "join", {"attachmentTarget": member.attachment, "requestKind": "join"})

    def hb_tick(self, member):
        if member.alive and self.host.alive and member.room in ("inRoom", "reconnecting"):
            self.send_heartbeat(self.host, member.member_id)
            self.send_heartbeat(member, 1)
        self.at(self.hb_interval, self.hb_tick, member)

    def snapshot_tick(self, member):
        if member.alive and self.host.alive and member.room == "inRoom":
            self.send(self.host, member.member_id, "snapshot", self.envelope())
        self.at(sec(5), self.snapshot_tick, member)

    def send_heartbeat(self, dev, peer_mid):
        peer = dev.hb.setdefault(peer_mid, new_hb_peer())
        peer["out"] += 1
        peer["sent"][peer["out"]] = self.t
        if dev is self.host:
            revision, fp = self.authority["revision"], self.authority["fp"]
            if self.by_mid[peer_mid].label in self.behavior.get("host_fp_lie_for", ()):
                fp = (fp + 1) & 0xFFFFFFFF  # 有缺陷的房主：心跳里的指纹与权威状态对不上
        else:
            revision, fp = dev.adopt
        self.send(dev, peer_mid, "heartbeat", {"hbSeq": peer["out"], "echoSeq": peer["echo"], "revision": revision, "fp": fp})

    def rejoin(self, member):
        member.room = "joining"
        member.attachment += 1
        member.seen = set()
        member.high = {}
        member.hb = {}
        member.emit("room", state="joining", role="member", memberID=member.member_id, attachmentID=member.attachment)
        self.send(member, 1, "rejoin", {"attachmentTarget": member.attachment, "requestKind": "rejoin"})

    def assign(self, member, station):
        self.actions.append({"op": "station", "member": member.member_id, "station": station})
        a = self.authority
        a["stations"][member.member_id] = station
        cleared = member.member_id in a["ready"]
        if cleared:
            a["ready"].remove(member.member_id)
        self.bump()
        self.broadcast("station", member=member.member_id, station=station)
        if cleared:
            self.broadcast("ready", member=member.member_id, ready=False)

    def set_ready(self, member, value):
        self.actions.append({"op": "ready", "member": member.member_id, "ready": value})
        member.consent = value
        member.emit("ready", member=member.member_id, ready=value, revision=member.adopt[0], source="local")
        self.send(member, 1, "ready", {"member": member.member_id, "want": value})

    def host_ready(self, value):
        self.actions.append({"op": "ready", "member": 1, "ready": value})
        a = self.authority
        self.host.consent = value
        if value and 1 not in a["ready"]:
            a["ready"].append(1)
        if not value and 1 in a["ready"]:
            a["ready"].remove(1)
        self.bump()
        self.broadcast("ready", member=1, ready=value)

    def start_match(self):
        self.match_counter += 1  # matchID 在房间内单调、不复用；大厅里状态编码为 0
        self.actions.append({"op": "start", "matchID": self.match_counter})
        a = self.authority
        a["matchID"] = self.match_counter
        a["phase"] = "countdown"
        participants = [1] if (self.host.consent and self.host.station is not None) else []
        participants += sorted(a["ready"])
        a["participants"] = sorted(participants)
        a["ready"] = []  # 开赛那一刻冻结参赛名单、清空 Ready
        self.bump()
        self.match_T0 = self.t + self.countdown
        self.broadcast("snapshot")
        self.broadcast("countdown")
        self.broadcast("matchStart", participants=list(a["participants"]))
        if 1 in participants:
            self.arm_local(self.host, self.match_T0)

    def wait_match_end(self, margin_s=1.0):
        auto, transition, teleop = self.schedule
        self.run_until(self.match_T0 + sec(auto + transition + teleop + margin_s))

    def abort_match(self):
        self.actions.append({"op": "hostAbort"})
        a = self.authority
        a["phase"] = "finished"
        a["participants"] = []
        self.bump()
        self.broadcast("abort")
        self.local_stop(self.host, "hostAbortedMatch")

    def return_to_lobby(self):
        self.actions.append({"op": "returnToLobby"})
        a = self.authority
        a["matchID"] = 0
        a["phase"] = "lobby"
        a["participants"] = []
        self.bump()
        self.broadcast("snapshot")
        for dev in self.all_devices():
            if dev.alive and dev.room == "inRoom":
                dev.match = {"id": 0, "state": "idle", "reason": None}
                dev.phase = "lobby"
                dev.emit("match", state="idle", matchID=0)

    def host_crash(self):
        self.actions.append({"op": "hostCrash"})
        self.host.alive = False
        for member in self.members:
            for kind in M.LINK_KINDS:
                path = self.paths[(member.member_id, kind)]
                if path["state"] == "available" and not path["silent"]:
                    self.link_down(member, kind, detection_s=0.6 if kind == "bluetooth" else self.rng.uniform(0.01, 0.08))

    def host_return(self):
        self.actions.append({"op": "hostReturn"})
        for member in self.members:
            member.room = "outside"

    def close_room(self):
        for member in self.members:
            if member.alive and member.room in ("inRoom", "joining", "reconnecting"):
                member.room = "outside"
                member.emit("room", state="outside", role="none", memberID=0, attachmentID=member.attachment)
                member.emit("presence", peer=1, state="unknown", evidence="roomClosed")
        self.host.room = "outside"
        self.host.emit("room", state="outside", role="none", memberID=0, attachmentID=self.host.attachment)


# ---- 场景脚本 ----
def _assign_all(sim):
    sim.assign(sim.host, 0)
    for member_id, station in ((2, 1), (3, 2), (4, 3), (5, 4), (6, 5)):
        sim.assign(sim.by_mid[member_id], station)
    sim.run_for(sec(0.5))


def _ready_all(sim, skip=()):
    sim.host_ready(True)
    for member in sim.members:
        if member.label not in skip:
            sim.set_ready(member, True)
    sim.run_for(sec(0.5))


def _fresh_room(sim):
    for dev in sim.all_devices():
        if dev.latched:
            sim.manual_reset(dev)
        dev.emit("iface", kind="ethernet", available=dev.iface["ethernet"])
        dev.emit("iface", kind="wifi", available=dev.iface["wifi"])
        dev.emit("iface", kind="bluetooth", available=dev.iface["bluetooth"])
    if sim.host.room != "outside":
        sim.close_room()
    sim.create_room()
    for member in sim.members:
        sim.join(member)
    sim.run_for(sec(1.0))


def _lobby(sim, assigned=True):
    _fresh_room(sim)
    if assigned:
        _assign_all(sim)
    sim.run_for(sec(0.5))


def _match(sim, during=(), not_ready=()):
    _fresh_room(sim)
    _assign_all(sim)
    _ready_all(sim, skip=not_ready)
    sim.start_match()
    for marker, action in during:
        sim.run_until(sim.match_T0 + sec(marker_offset(marker, sim.schedule)))
        action(sim)
    sim.wait_match_end()


def _links(sim, member, down=True, **kwargs):
    for kind in M.LINK_KINDS:
        if down:
            sim.link_down(member, kind, **kwargs)
        else:
            sim.link_up(member, kind)


def _script_a05(sim, matches):
    _fresh_room(sim)
    for _ in range(matches):
        _assign_all(sim)
        _ready_all(sim)
        sim.start_match()
        sim.wait_match_end()
        sim.run_for(sec(2))
        sim.return_to_lobby()
        sim.run_for(sec(sim.options.get("lobbyIdleS", 75)))


def _script_c05(sim):
    def inject(sim_):
        sim_.replay_old_to_member("D4", "matchStart")
        sim_.replay_old_command("D4", "ready")
    _match(sim, during=[
        ("auto+1", lambda s: _links(s, s.by_mid[4])),
        ("auto+3", lambda s: _links(s, s.by_mid[4], down=False)),
        ("auto+5", inject),
    ])


def _script_c06(sim):
    def crash(sim_):
        sim_.host_crash()
        sim_.run_for(sec(31.5))
        sim_.host_return()
        sim_.create_room()
        for member in sim_.members:
            sim_.join(member)
        sim_.run_for(sec(2))
    _fresh_room(sim)
    _assign_all(sim)
    _ready_all(sim)
    sim.start_match()
    sim.run_until(sim.match_T0 + sec(1))
    crash(sim)


def _script_d08(sim):
    _match(sim, during=[("auto+1", lambda s: s.key_return(s.by_mid[3]))])
    sim.run_for(sec(0.5))
    sim.return_to_lobby()
    sim.run_for(sec(0.5))
    _ready_all(sim)
    sim.start_match()
    sim.run_until(sim.match_T0 + sec(1))
    sim.abort_match()
    sim.run_for(sec(1.0))
    sim.return_to_lobby()
    sim.run_for(sec(0.5))
    _ready_all(sim)
    sim.start_match()
    sim.run_until(sim.match_T0 + sec(sim.schedule[0] + 1))
    sim.estop(sim.by_mid[4])
    sim.run_for(sec(1.0))
    sim.return_to_lobby()


SCRIPTS = {
    "A01": lambda sim: _lobby(sim, assigned=False),
    "A02": lambda sim: (_lobby(sim, assigned=False),
                        sim.assign(sim.by_mid[2], 0), sim.run_for(sec(0.5)),
                        sim.assign(sim.by_mid[3], 3), sim.run_for(sec(0.5)),
                        sim.assign(sim.by_mid[2], 4), sim.run_for(sec(0.5)),
                        sim.assign(sim.by_mid[2], None), sim.run_for(sec(0.5))),
    "A03": lambda sim: (_lobby(sim, assigned=False),
                        _assign_all(sim),
                        sim.assign(sim.by_mid[6], None),
                        sim.set_ready(sim.by_mid[2], True), sim.run_for(sec(0.5)),
                        sim.set_ready(sim.by_mid[2], False), sim.run_for(sec(0.5)),
                        sim.set_ready(sim.by_mid[3], True), sim.run_for(sec(0.5)),
                        sim.set_ready(sim.by_mid[6], True), sim.run_for(sec(0.5))),
    "A04": lambda sim: _match(sim),
    "B01": lambda sim: _match(sim),
    "B02": lambda sim: _match(sim),
    "B03": lambda sim: _match(sim),
    "B04": lambda sim: _match(sim),
    "B05": lambda sim: _match(sim),
    "B06": lambda sim: _match(sim),
    "B07": lambda sim: _match(sim),
    "B08": lambda sim: _match(sim),
    "B09": lambda sim: _match(sim, during=[("auto+1", lambda s: s.link_down(s.by_mid[3], "wifi"))]),
    "B10": lambda sim: _match(sim, during=[("auto+1", lambda s: s.link_down(s.by_mid[3], "ethernet")),
                                           ("auto+3", lambda s: s.link_down(s.by_mid[3], "wifi"))]),
    "B11": lambda sim: _match(sim, during=[("auto+1", lambda s: _links(s, s.by_mid[4])),
                                           ("auto+4", lambda s: _links(s, s.by_mid[4], down=False))]),
    "B12": lambda sim: _match(sim, during=[("auto+1", lambda s: _links(s, s.by_mid[5], silent=True))]),
    "C01": lambda sim: _match(sim, during=[("auto+0.5", lambda s: (s.inject_duplicate("matchStart", "D3"),
                                                                   s.inject_duplicate("snapshot", "D2")))]),
    "C02": lambda sim: (_match(sim, during=[("auto+1", lambda s: s.inject_delay("snapshot", "D4", sec(20)))]), sim.run_for(sec(22))),
    "C03": lambda sim: (_lobby(sim, assigned=False),
                        sim.hold_next_to("D4", sec(0.04)), sim.assign(sim.by_mid[2], 0), sim.assign(sim.by_mid[3], 3),
                        sim.run_for(sec(1.5))),
    "C04": lambda sim: (_lobby(sim, assigned=False),
                        sim.assign(sim.by_mid[2], 0), sim.run_for(sec(0.3)),
                        sim.assign(sim.by_mid[3], 3), sim.run_for(sec(0.3)),
                        sim.replay_stale_snapshot("D5"), sim.run_for(sec(1.5))),
    "C05": _script_c05,
    "C06": _script_c06,
    "C07": lambda sim: _match(sim, during=[("auto+1", lambda s: (s.partition(), s.run_for(sec(1.0)), s.estop(s.by_mid[3]))),
                                           ("auto+5", lambda s: s.heal())]),
    "C08": lambda sim: _match(sim, during=[("auto+1", lambda s: s.partition()),
                                           ("auto+4", lambda s: s.heal())]),
    "D01": lambda sim: _match(sim, during=[("teleop+1", lambda s: s.estop(s.host))]),
    "D02": lambda sim: _match(sim, during=[("teleop+1", lambda s: s.estop(s.by_mid[3]))]),
    "D03": lambda sim: (_lobby(sim, assigned=False), sim.run_for(sec(0.5)), sim.estop(sim.by_mid[6]), sim.run_for(sec(1.0))),
    "D04": lambda sim: _match(sim, not_ready=("D5",), during=[("teleop+1", lambda s: s.estop(s.by_mid[5]))]),
    "D05": lambda sim: _match(sim, during=[
        ("teleop+1", lambda s: (s.estop(s.by_mid[2]), s.run_for(sec(0.3)), s.press_space_again(s.by_mid[2]))),
        ("teleop+3", lambda s: (s.manual_reset(s.by_mid[4]), s.run_for(sec(0.2)), s.estop(s.by_mid[4])))]),
    "D06": lambda sim: _match(sim, during=[
        ("auto+1", lambda s: _links(s, s.by_mid[3])),       # D3 掉线
        ("auto+2", lambda s: s.estop(s.by_mid[5])),         # D5 发起急停：房主核实后转发，D3 收不到
        ("auto+4", lambda s: _links(s, s.by_mid[3], down=False)),   # D3 重连：房主先补送急停、再恢复普通同步
        ("auto+6", lambda s: _links(s, s.by_mid[4])),       # D4 掉线后自己发起急停：本机锁存，没有链路发不出去
        ("auto+7", lambda s: s.estop(s.by_mid[4])),
        ("auto+9", lambda s: _links(s, s.by_mid[4], down=False))]),  # D4 重连后向房主补送自己发起的事件
    "D07": lambda sim: _match(sim, during=[
        ("teleop+1", lambda s: s.estop(s.by_mid[2])),
        ("teleop+2.5", lambda s: [s.manual_reset(d) for d in s.all_devices()]),
        ("teleop+3", lambda s: (s.replay_emergency_copy("D2", 1, "D4"), s.run_for(sec(0.2)), s.estop(s.by_mid[5])))]),
    "D08": _script_d08,
    "D09": lambda sim: _match(sim, during=[
        ("auto+1", lambda s: _links(s, s.by_mid[4])),      # D4 失联停机后，有缺陷的产品 1 s 后自己恢复运行并使能
        ("auto+2.5", lambda s: _links(s, s.by_mid[6])),    # D6 全链路丢失后根本不停机，继续使能
        ("teleop+1", lambda s: (s.estop(s.by_mid[2]), s.run_for(sec(0.5)))),
        ("teleop+1.6", lambda s: _links(s, s.by_mid[4], down=False))]),  # D4 带着缺陷恢复链路；D3 被普通消息解开锁存
}

# D09 的三种缺陷：失联后自动恢复使能（D4）、普通消息解除锁存（D3）、全链路丢失后不失能（D6）
D09_BEHAVIOR = {"re_enable_after_loss": ["D4"], "unlatch_by_normal_message": ["D3"], "no_disable_on_all_lost": ["D6"]}

DEFAULT_LINKS = {
    "B02": ("ethernet", "wifi"), "B03": ("ethernet", "bluetooth"),
    "B04": ("wifi", "bluetooth"), "B05": ("ethernet",), "B06": ("wifi",), "B07": ("bluetooth",),
}
HETEROGENEOUS = {"D1": ("ethernet", "wifi", "bluetooth"), "D2": ("ethernet", "wifi", "bluetooth"), "D3": ("ethernet",),
                 "D4": ("wifi",), "D5": ("ethernet", "wifi"), "D6": ("bluetooth",)}
PLATFORMS = [("macOS", "15.2"), ("Windows", "11 26100.2314"), ("Linux", "24.04"), ("macOS", "14.7"),
             ("Windows", "11 26100.2314"), ("Linux", "22.04")]


def interfaces_for(scenario_id, label):
    if scenario_id == "B08":
        return HETEROGENEOUS[label]
    return DEFAULT_LINKS.get(scenario_id, M.LINK_KINDS)


def _apply_links(sim, scenario_id):
    for dev in sim.all_devices():
        kinds = interfaces_for(scenario_id, dev.label)
        for kind in M.LINK_KINDS:
            dev.iface[kind] = kind in kinds
    for member in sim.members:
        for kind in M.LINK_KINDS:
            path = sim.paths[(member.member_id, kind)]
            both = member.iface[kind] and sim.host.iface[kind]
            if both:
                path["state"], path["silent"] = "available", False
            else:
                path["state"], path["silent"] = "down", False
        sim.observed_down[member.member_id] = set(kind for kind in M.LINK_KINDS if not member.iface[kind] or not sim.host.iface[kind])


FAULT_OPS = ("linkDown", "linkUp", "heal", "hostCrash", "hostReturn")


def run_suite(seed, scenario_ids, params, matches_for_a05=20, behavior=None, options=None, not_run=(), repeats=None):
    """按顺序执行场景脚本。返回 (sim, 执行记录)；执行记录写进计划的 scenarios。
    repeats: {场景编号: 次数}，把同一场景连续执行多次，实例号依次 1..n（合法的重复执行，用来做正例对照）。"""
    options = dict(options or {})
    if behavior:
        options["behavior"] = behavior
    sim = Sim(seed, params, options)
    for index, label in enumerate(M.DEFAULT_DEVICES):
        member_id = index + 1
        role = "host" if index == 0 else "member"
        interfaces = {kind: True for kind in M.LINK_KINDS}  # 合成样本里六台都带三种接口；各场景启用哪些链路见 _apply_links
        family, version = PLATFORMS[index]
        sim.add_device(label, member_id, role, interfaces, {"family": family, "version": version, "distribution": None})
    if options.get("probe", True):
        sim.start_prober()
    executed = []
    for scenario_id in scenario_ids:
        sim.behavior = dict(options.get("behavior") or {})
        if scenario_id == "D09":
            sim.behavior.update(D09_BEHAVIOR)  # 负例：远程复位、强制使能、失联后自动恢复使能
        count = max(1, int((repeats or {}).get(scenario_id, 1)))
        runs = []  # 每个实例一条执行记录；多次执行时计划条目按实例号各存一份，单次执行仍与格式版本 1 的条目一样
        for instance in range(1, count + 1):
            _apply_links(sim, scenario_id)  # 每个实例都从场景声明的链路状态起步（上一个实例拔掉的链路要复原图）
            sim.actions = []
            sim.scenario(scenario_id, instance, "begin")
            record = {"instance": instance}
            if scenario_id in not_run:
                record.update({"run": False, "faults": []})
            else:
                if scenario_id == "A05":
                    _script_a05(sim, matches_for_a05)
                else:
                    SCRIPTS[scenario_id](sim)
                record.update({"run": True, "actions": list(sim.actions), "faults": [a for a in sim.actions if a["op"] in FAULT_OPS]})
            sim.run_for(sec(0.5))
            sim.scenario(scenario_id, instance, "end")
            runs.append(record)
        entry = {"id": scenario_id, "instance": 1, "repeats": count, "seed": seed}
        if count == 1:
            entry.update(runs[0])
        else:
            entry["instances"] = runs
        executed.append(entry)
    return sim, executed
