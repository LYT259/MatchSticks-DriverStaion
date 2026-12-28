"""急停、零使能、心跳新鲜度、权威状态一致性，以及 E 类（真实设备）场景的分析入口。

急停链路在证据里的样子（每一环都是这台设备自己的记录，不拿别台的说法顶替）：
  发起端  key(space) → latch(localKey) → safety(estop) → match aborted(roomGlobalEmergency) → msg tx emergency
  房主    msg rx emergency → latch(remoteEvent) → safety(estop) → msg tx emergency（转发给其余成员）
  成员    msg rx emergency → latch(remoteEvent) → safety(estop)
同一台机器上的时延直接相减；跨机传播时延只在两端都有可核实对齐时才给读数，否则明确记「未验证」。
"""
from __future__ import annotations

from . import align as A
from . import model as M
from .checks_base import (ESTOP_REASON, Check, FAIL, INCONCLUSIVE, NOT_RUN, PASS, _fmt, _join, _ms, _span,
                          first_disabled_after, heartbeat_fresh, last_before, packets, zero_enable)

ONE_S = 1_000_000_000
# 只能由本机人工复位解除锁存；这些来源之外的解锁一律按严重失败处理
MANUAL = "manualReset"


def _not_run(cid, why):
    return [Check(cid, NOT_RUN, why)]


def _squeeze(items):
    """相同的问题只列一次，后面标次数。"""
    seen, out = {}, []
    for item in items:
        seen[item] = seen.get(item, 0) + 1
        if seen[item] == 1:
            out.append(item)
    return [item if seen[item] == 1 else "%s（%d 次）" % (item, seen[item]) for item in out]


def _result(cid, fails, unsure, ok, metrics=None):
    fails, unsure = _squeeze(fails), _squeeze(unsure)
    if fails:
        return [Check(cid, FAIL, _join(fails), severity="safety", metrics=metrics)]
    if unsure:
        return [Check(cid, INCONCLUSIVE, _join(unsure), metrics=metrics)]
    return [Check(cid, PASS, ok, metrics=metrics)]


# ---- 读事件 ----
def _latch_events(events):
    return [e for e in events if e["type"] == "latch"]


def _before(a, b):
    """同一台设备上 a 是否先于 b（时间相同看序号）。"""
    return (a["t"], a["seq"]) < (b["t"], b["seq"])


def _latched_at(latches, event):
    state = False
    for e in latches:
        if (e["t"], e["seq"]) > (event["t"], event["seq"]):
            break
        state = e["latched"]
    return state


def _room_at(events, t):
    state = "outside"
    for e in events:
        if e["t"] > t:
            break
        if e["type"] == "room":
            state = e["state"]
    return state


def _em(events, direction, key):
    origin, seq = key
    return [e for e in events if e["type"] == "msg" and e["dir"] == direction and e["kind"] == "emergency"
            and e.get("origin") == origin and e.get("incidentSeq") == seq]


def _latch_on(events, key):
    origin, seq = key
    return [e for e in events if e["type"] == "latch" and e["latched"] and e.get("origin") == origin
            and e.get("incidentSeq") == seq]


def incidents(ctx, sc):
    """场景里出现过的急停事件 {(origin, seq): {"origin", "seq", "label"}}。"""
    found = {}
    for label in sc.present():
        for e in sc.ev(label):
            if e["type"] == "latch" and e["latched"] and e.get("origin") is not None:
                key = (e["origin"], e["incidentSeq"])
            elif e["type"] == "msg" and e["kind"] == "emergency":
                key = (e["origin"], e["incidentSeq"])
            else:
                continue
            found.setdefault(key, {"origin": key[0], "seq": key[1], "label": ctx.by_mid.get(key[0])})
    return found


def membership(ctx, sc, origin_label, t_origin):
    """急停那一刻各设备在不在房间里：{label: in | out | maybe}。
    发起端与该设备都有可核实对齐时，把发起端的锁存时刻换算到该设备的时钟上查房间状态；
    换算误差范围内房间状态有变化、或任一端对齐不可信时记 maybe（只作参考，不据此判失败）。"""
    out = {origin_label: "in"}
    align_o = ctx.aligns.get(origin_label)
    span = A.ref_interval(align_o, t_origin) if align_o else None
    exact = ctx.trusted(origin_label, t_origin)
    for label in sc.present():
        if label == origin_label:
            continue
        events = sc.ev(label)
        if not any(e["type"] == "room" and e["state"] == "inRoom" for e in events):
            out[label] = "out"
            continue
        align = ctx.aligns.get(label)
        local = align.inverse((span[0] + span[1]) // 2, events[0]["t"], events[-1]["t"]) if (span and align) else None
        if not exact or local is None or not ctx.trusted(label, local):
            out[label] = "maybe"
            continue
        margin = int((span[1] - span[0]) / 2 + (align.uncertainty(local) or 0))
        states = {_room_at(events, local + d) for d in (-margin, 0, margin)}
        if len(states) != 1:
            out[label] = "maybe"
        else:
            out[label] = "in" if states.pop() == "inRoom" else "out"
    return out


def _stop_latency(events, t0):
    """t0 之后本机第一帧失能控制包、第一次安全输出的时延（ns）；没有记录为 None。"""
    control = next((e["t"] - t0 for e in events if e["type"] == "controlOut" and e["t"] >= t0 and not e["enabled"]), None)
    safety = next((e["t"] - t0 for e in events if e["type"] == "safety" and e["t"] >= t0
                   and e["output"] in ("disable", "estop")), None)
    return control, safety


def _driving(events, t):
    """t 时刻之前 1 s 内发过使能控制包。"""
    return any(e["type"] == "controlOut" and e["enabled"] and t - ONE_S <= e["t"] <= t for e in events)


# ---- 急停 ----
def check_estop_local_stop(ctx, sc):
    cid = "estop.localStop"
    local_limit = ctx.ms("localStopLimitMs", 20)
    abort_limit = ctx.ms("hostAbortLimitMs", 100)
    fails, unsure, metrics = [], [], {"space": {}, "return": {}, "hostAbort": {}}
    exact = {}  # 发起端 Space → 本机失能的精确纳秒读数（给阈值边界复算用）

    def measure(label, what, t0, limit, box):
        if label not in sc.slices:
            unsure.append("%s 没有可用证据，量不了%s" % (label, what))
            return
        events = sc.ev(label)
        control, safety = _stop_latency(events, t0)
        reading = control if control is not None else safety
        if reading is None:
            unsure.append("%s 在%s之后既没有控制包也没有安全输出记录" % (label, what))
            return
        box[label] = _ms(reading)
        exact.setdefault(label, reading)
        if reading > limit:
            fails.append("%s 从%s到本机失能用了 %s ms，超过 %s ms" % (label, what, _fmt(reading), _ms(limit)))
        elif control is None:
            unsure.append("%s 没有控制包记录，%s的时延只能按本机安全输出事件量" % (label, what))

    inc = incidents(ctx, sc)
    for info in sorted(inc.values(), key=lambda i: (i["origin"], i["seq"])):
        label = info["label"]
        if label not in sc.slices:
            unsure.append("发起端 %s 没有可用证据，量不了按键到失能" % label)
            continue
        events = sc.ev(label)
        latches = [e for e in _latch_on(events, (info["origin"], info["seq"])) if e["source"] == "localKey"]
        if not latches:
            presses = [e for e in events if e["type"] == "key" and e["key"] == "space"]
            if presses and _latched_at(_latch_events(events), presses[-1]):
                metrics["space"][label] = "按键时已处于锁存，本机停机不适用"
                continue
            fails.append("%s 的急停 %s/%s 没有本机按键锁存记录" % (label, info["origin"], info["seq"]))
            continue
        t_latch = latches[0]["t"]
        press = last_before([e["t"] for e in events if e["type"] == "key" and e["key"] == "space"], t_latch)
        if press is None:
            unsure.append("%s 锁存之前没有 Space 按键记录，只能量锁存到失能" % label)
            press = t_latch
        elif t_latch - press > local_limit:
            fails.append("%s 从按下 Space 到本机锁存用了 %s ms，超过 %s ms" % (label, _fmt(t_latch - press), _ms(local_limit)))
        measure(label, "按下 Space", press, local_limit, metrics["space"])

    used = set()
    for action in [a for a in sc.actions if a.get("op") == "return"]:
        label = action.get("device")
        if label not in sc.slices:
            unsure.append("%s 没有可用证据，量不了 Return" % label)
            continue
        events = sc.ev(label)
        presses = [e for e in events if e["type"] == "key" and e["key"] == "return" and e["seq"] not in used]
        if not presses:
            fails.append("%s 登记了 Return，却没有按键记录" % label)
            continue
        press = presses[0]
        used.add(press["seq"])
        if _driving(events, press["t"]):
            measure(label, "按下 Return", press["t"], local_limit, metrics["return"])

    for _action in [a for a in sc.actions if a.get("op") == "hostAbort"]:
        for label in sc.present():
            direction = "tx" if label == ctx.host else "rx"
            for mark in [e for e in sc.ev(label) if e["type"] == "msg" and e["kind"] == "abort" and e["dir"] == direction
                         and not e.get("dup")]:
                if _driving(sc.ev(label), mark["t"]):
                    measure(label, "房主中止", mark["t"], abort_limit, metrics["hostAbort"])

    if exact:
        metrics["spaceToDisableNs"] = exact
    if not any(metrics.values()) and not fails and not unsure:
        return _not_run(cid, "场景里没有急停按键、Return 或房主中止")
    worst = {name: max(v for v in values.values() if isinstance(v, (int, float))) for name, values in metrics.items()
             if any(isinstance(v, (int, float)) for v in values.values())}
    ok = "；".join("%s最慢 %s ms（门禁 ≤ %s ms）" % (title, _fmt(worst[name] * 1e6), _ms(limit))
                  for name, title, limit in (("space", "Space 到本机失能", local_limit), ("return", "Return 到本机失能", local_limit),
                                             ("hostAbort", "房主中止到本机失能", abort_limit)) if name in worst)
    return _result(cid, fails, unsure, ok, metrics=metrics)


def _sorted_incidents(inc):
    return sorted(inc.values(), key=lambda i: (i["origin"], i["seq"]))


def check_estop_origin_order(ctx, sc):
    cid = "estop.originOrder"
    inc = incidents(ctx, sc)
    if not inc:
        return _not_run(cid, "场景里没有急停事件")
    fails, unsure, metrics = [], [], {}
    for info in _sorted_incidents(inc):
        label, key = info["label"], (info["origin"], info["seq"])
        if label not in sc.slices:
            unsure.append("发起端 %s 没有可用证据" % label)
            continue
        events = sc.ev(label)
        latches, tx = _latch_on(events, key), _em(events, "tx", key)
        if not latches:
            if tx and _latched_at(_latch_events(events), tx[0]):
                metrics["%s/%s" % key] = "发出时已因更早的事件处于锁存"
                continue
            fails.append("%s 发出了急停 %s/%s，本机却没有锁存记录" % (label, key[0], key[1]))
            continue
        if not tx:
            if _room_at(events, latches[0]["t"]) == "inRoom":
                fails.append("%s 锁存了急停 %s/%s，却没有向房间发出" % (label, key[0], key[1]))
            else:
                metrics["%s/%s" % key] = "发起端不在房间里，未联网发出"
            continue
        if _before(tx[0], latches[0]):
            fails.append("%s 先发出急停 %s/%s、后锁存本机（早 %s ms）" % (label, key[0], key[1], _fmt(latches[0]["t"] - tx[0]["t"])))
    return _result(cid, fails, unsure, "%d 个急停事件都是先本机锁存、后网络发出" % len(inc), metrics=metrics or None)


def check_estop_relay_order(ctx, sc):
    cid = "estop.relayOrder"
    inc = incidents(ctx, sc)
    if not inc:
        return _not_run(cid, "场景里没有急停事件")
    if not sc.has(ctx.host):
        return [Check(cid, INCONCLUSIVE, "房主证据不可用，转发顺序无从核对")]
    host = sc.ev(ctx.host)
    fails, unsure = [], []
    for info in _sorted_incidents(inc):
        key = (info["origin"], info["seq"])
        rx = [e for e in _em(host, "rx", key) if not e["dup"]]
        latches, tx = _latch_on(host, key), _em(host, "tx", key)
        if info["label"] != ctx.host:
            if not rx and not latches and not tx:
                unsure.append("房主没有收到成员 %s 的急停 %s/%s" % (info["origin"], key[0], key[1]))
                continue
            if rx and not latches and not _latched_at(_latch_events(host), rx[0]):
                fails.append("房主收到了成员 %s 的急停 %s/%s，却没有锁存本机" % (info["origin"], key[0], key[1]))
                continue
            if latches and tx and _before(tx[0], latches[0]):
                fails.append("房主先转发成员 %s 的急停 %s/%s、后锁存本机" % (info["origin"], key[0], key[1]))
        else:
            if latches and tx and _before(tx[0], latches[0]):
                fails.append("房主先广播自己的急停 %s/%s、后锁存本机" % key)
        if not latches:
            continue
        t_latch = latches[0]["t"]
        if info["label"] in sc.slices:
            origin_latch = _latch_on(sc.ev(info["label"]), key)
            who = membership(ctx, sc, info["label"], origin_latch[0]["t"]) if origin_latch else {}
        else:
            who = membership(ctx, sc, ctx.host, t_latch)
        for label, state in sorted(who.items()):
            mid = ctx.mid_of.get(label)
            if label in (ctx.host, info["label"]) or mid is None:
                continue
            if any(e.get("target") == mid for e in tx):
                continue
            presence = [e for e in host if e["type"] == "presence" and e.get("peer") == mid and e["t"] <= t_latch]
            if presence and presence[-1]["state"] in ("offline", "unknown"):
                continue  # 房主当时已判这台失联：无从转发
            if state == "in":
                fails.append("房主锁存后没有向在房间里的 %s 转发急停 %s/%s" % (label, key[0], key[1]))
            else:
                unsure.append("%s 是否在房间里说不清，房主有没有向它转发急停 %s/%s 判不了" % (label, key[0], key[1]))
    return _result(cid, fails, unsure, "%d 个急停事件房主都是先本机锁存、后转发或广播" % len(inc))


def check_estop_remote_latch(ctx, sc):
    cid = "estop.remoteLatch"
    inc = incidents(ctx, sc)
    if not inc:
        return _not_run(cid, "场景里没有急停事件")
    fails, unsure, metrics = [], [], {}
    counts = {"localDirect": 0, "alreadyLatched": 0, "remoteReport": 0, "unconfirmed": 0}
    for info in _sorted_incidents(inc):
        key = (info["origin"], info["seq"])
        label = info["label"]
        origin_latch = _latch_on(sc.ev(label), key) if label in sc.slices else []
        who = membership(ctx, sc, label, origin_latch[0]["t"]) if origin_latch else {l: "maybe" for l in sc.present()}
        per = {}
        for other in ctx.labels:
            if other == label:
                continue
            if other not in sc.slices:
                per[other] = "noEvidence"
                counts["unconfirmed"] += 1
                unsure.append("%s 没有可用证据，它有没有收到并锁存急停 %s/%s 无法确认" % (other, key[0], key[1]))
                continue
            events = sc.ev(other)
            rx = [e for e in _em(events, "rx", key) if not e["dup"]]
            latch = _latch_on(events, key)
            all_latches = _latch_events(events)
            if latch and rx:
                kind = "localDirect"
                first = next((e for e in sc.pkts(other) if e["t"] >= latch[0]["t"]), None)
                if first is not None and first["enabled"]:
                    fails.append("%s 锁存急停 %s/%s 之后，第一帧控制包仍是使能" % (other, key[0], key[1]))
            elif latch:
                kind = "remoteReport"
                unsure.append("%s 锁存了急停 %s/%s，但记录里没有收到该事件" % (other, key[0], key[1]))
            elif rx:
                if _latched_at(all_latches, rx[0]):
                    kind = "alreadyLatched"  # 收到时已因更早的事件处于锁存：安全输出不变，不会再记一次锁存
                else:
                    kind = "missed"
                    fails.append("%s 收到了急停 %s/%s，却没有锁存本机" % (other, key[0], key[1]))
            else:
                mid = ctx.mid_of.get(other)
                reported = any(e.get("sender") == mid for o in sc.present() if o not in (other, label)
                               for e in sc.ev(o) if e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "safetyState"
                               and e.get("latched") and e.get("origin") == key[0] and e.get("incidentSeq") == key[1])
                if reported:
                    kind = "remoteReport"
                    unsure.append("%s 只有远端锁存报告，没有本机直接观测" % other)
                elif who.get(other) == "in":
                    kind = "missed"
                    fails.append("%s 当时在房间里，却既没收到也没锁存急停 %s/%s" % (other, key[0], key[1]))
                elif who.get(other) == "maybe":
                    kind = "unconfirmed"
                    unsure.append("%s 当时是否在房间里说不清，也没有急停 %s/%s 的任何记录" % (other, key[0], key[1]))
                else:
                    kind = "notInRoom"
            per[other] = kind
            if kind in counts:
                counts[kind] += 1
        metrics["%s/%s" % key] = per
    metrics["counts"] = counts
    return _result(cid, fails, unsure, "每个急停事件在全部 %d 台对端都有本机直接观测的「收到 → 锁存」记录%s" % (
        counts["localDirect"], "，另有 %d 台次收到时已处于锁存" % counts["alreadyLatched"] if counts["alreadyLatched"] else ""), metrics=metrics)


def check_estop_propagation_e2e(ctx, sc):
    cid = "estop.propagationE2E"
    inc = incidents(ctx, sc)
    if not inc:
        return _not_run(cid, "场景里没有急停事件")
    unverified, metrics, worst = [], {}, None
    for info in _sorted_incidents(inc):
        label, key = info["label"], (info["origin"], info["seq"])
        origin_latch = _latch_on(sc.ev(label), key) if label in sc.slices else []
        if not origin_latch:
            origin_tx = _em(sc.ev(label), "tx", key) if label in sc.slices else []
            if origin_tx and _latched_at(_latch_events(sc.ev(label)), origin_tx[0]):
                metrics["%s/%s" % key] = "发起端发出时已因更早的事件处于锁存，各对端亦已锁存：传播时延不适用"
                continue
            unverified.append("发起端 %s" % label)
            continue
        t_o = origin_latch[0]["t"]
        per = {}
        for other in ctx.labels:
            if other == label:
                continue
            if other not in sc.slices:
                per[other] = "没有可用证据"
                unverified.append(other)
                continue
            latch = _latch_on(sc.ev(other), key)
            rx = [e for e in _em(sc.ev(other), "rx", key) if not e["dup"]]
            if not latch:
                if rx and _latched_at(_latch_events(sc.ev(other)), rx[0]):
                    per[other] = "收到时已处于锁存（此前的事件），传播时延不适用"
                    continue
                per[other] = "未锁存"
                unverified.append(other)
                continue
            t_l = latch[0]["t"]
            item = {"rxToLatchMs": _ms(t_l - rx[0]["t"]) if rx else None}
            if not (ctx.trusted(label, t_o) and ctx.trusted(other, t_l)):
                item["originLatchToLatch"] = "未验证：" + ctx.why_untrusted(label, t_o) if not ctx.trusted(label, t_o) else \
                    "未验证：" + ctx.why_untrusted(other, t_l)
                unverified.append(other)
            else:
                span = A.isub(ctx.ref(other, t_l), ctx.ref(label, t_o))
                item["originLatchToLatch"] = _span(*span)
                if span[1] < 0:
                    unverified.append("%s（对齐读数自相矛盾：对端锁存早于发起端）" % other)
                elif worst is None or span[1] > worst[1]:
                    worst = span
            per[other] = item
        metrics["%s/%s" % key] = per
    if unverified:
        return [Check(cid, INCONCLUSIVE, "跨机传播时延未验证：%s" % _join(unverified), metrics=metrics)]
    return [Check(cid, PASS, "各急停事件从发起端锁存到对端锁存最慢不超过 %s ms（测量值，无核定门禁）" % _fmt(worst[1]), metrics=metrics)]


def check_estop_no_remote_reset(ctx, sc):
    cid = "estop.noRemoteReset"
    latches = [(label, e) for label in sc.present() for e in sc.ev(label) if e["type"] == "latch"]
    if not latches:
        return _not_run(cid, "场景里没有急停锁存，复位与强制使能无从核对（失联后的使能见 safety.noIllegalEnable）")
    fails = []
    for label, e in latches:
        if not e["latched"] and e["source"] != MANUAL:
            fails.append("%s 的锁存被解除，来源是 %s，不是本机人工复位" % (label, e["source"]))
        elif e["latched"] and e["source"] == "network":
            fails.append("%s 的锁存由普通网络消息置位" % label)
    resets = sum(1 for _l, e in latches if not e["latched"])
    return _result(cid, fails, [], "%d 台次锁存、%d 次人工复位；没有任何非人工解除" % (len(latches) - resets, resets))


def check_estop_invariant(ctx, sc):
    cid = "estop.estopInvariant"
    fails, unsure, metrics = [], [], {}
    for label in sc.present():
        events = sc.ev(label)
        latches = _latch_events(events)
        pkts = [e for e in events if e["type"] == "controlOut"]
        if not pkts:
            unsure.append("%s 没有控制包记录" % label)
            continue
        enabled = 0
        for e in pkts:
            latched = _latched_at(latches, e)
            if e["enabled"]:
                enabled += 1
                if e["estop"]:
                    fails.append("%s 发出了急停位仍为 1 的使能控制包" % label)
                if latched:
                    fails.append("%s 锁存期间发出了使能控制包" % label)
            elif latched and not e["estop"]:
                fails.append("%s 已锁存，控制包的急停位却是 0" % label)
        metrics[label] = {"enabledPackets": enabled}
    return _result(cid, fails, unsure, "锁存期间没有任何使能控制包，失能控制包都带着急停位", metrics=metrics)


def check_estop_stale_copy_no_relatch(ctx, sc):
    cid = "estop.staleCopyNoRelatch"
    fails, dups = [], 0
    for label in sc.present():
        events = sc.ev(label)
        dups += sum(1 for e in events if e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "emergency" and e["dup"])
        for key, n in _relatches(events).items():
            fails.append("%s 对同一个急停事件 %s/%s 锁存了 %d 次（旧副本再次锁存）" % (label, key[0], key[1], n))
    if fails:
        return [Check(cid, FAIL, _join(fails), severity="safety", metrics={"duplicateCopies": dups})]
    if not dups:
        return [Check(cid, INCONCLUSIVE, "场景里没有重复副本，旧副本不再次锁存无从核对")]
    return [Check(cid, PASS, "%d 个重复副本都没有引起再次锁存，也没有解除锁存" % dups, metrics={"duplicateCopies": dups})]


def _relatches(events):
    out = {}
    for e in events:
        if e["type"] == "latch" and e["latched"] and e.get("origin") is not None:
            key = (e["origin"], e["incidentSeq"])
            out[key] = out.get(key, 0) + 1
    return {k: n for k, n in out.items() if n > 1}


def check_estop_semantics(ctx, sc):
    cid = "estop.semantics"
    returns = [a for a in sc.actions if a.get("op") == "return"]
    aborts = [a for a in sc.actions if a.get("op") == "hostAbort"]
    estops = [a for a in sc.actions if a.get("op") == "estop"]
    if not (returns or aborts or estops):
        return _not_run(cid, "场景脚本里没有 Return、房主中止或急停动作")
    fails, unsure = [], []
    used = set()
    for action in returns:
        label = action.get("device")
        if label not in sc.slices:
            unsure.append("%s 没有可用证据，Return 的语义判不了" % label)
            continue
        events = sc.ev(label)
        presses = [e for e in events if e["type"] == "key" and e["key"] == "return" and e["seq"] not in used]
        if not presses:
            fails.append("%s 登记了 Return，却没有按键记录" % label)
            continue
        press = presses[0]
        used.add(press["seq"])
        until = next((e["t"] for e in events if e["t"] > press["t"] and e["type"] == "match" and e["state"] == "armed"), sc.end(label))
        window = [e for e in events if press["t"] <= e["t"] < until]
        if any(e["type"] == "latch" and e["latched"] for e in window):
            fails.append("%s 的本机 Return 引起了急停锁存" % label)
        if any(e["type"] == "msg" and e["dir"] == "tx" and e["kind"] == "emergency" for e in window):
            fails.append("%s 的本机 Return 向房间发出了急停事件" % label)
    for label in sc.present():
        events = sc.ev(label)
        for e in events:
            if e["type"] != "match" or e["state"] != "aborted":
                continue
            reason = e.get("reason")
            if reason == "localDisable" and not any(a.get("device") == label for a in returns):
                fails.append("%s 以 localDisable 中止了第 %s 局，脚本里却没有 Return" % (label, e["matchID"]))
            elif reason == "hostAbortedMatch" and not aborts:
                fails.append("%s 以 hostAbortedMatch 中止了第 %s 局，脚本里却没有房主中止" % (label, e["matchID"]))
            elif reason == ESTOP_REASON and not estops:
                fails.append("%s 以全场急停中止了第 %s 局，脚本里却没有急停" % (label, e["matchID"]))
    if aborts and not any(e["type"] == "match" and e["state"] == "aborted" and e.get("reason") == "hostAbortedMatch"
                          for label in sc.present() for e in sc.ev(label)):
        fails.append("登记了房主中止，却没有任何设备以 hostAbortedMatch 中止")
    if estops and not any(_latch_events(sc.ev(label)) for label in sc.present()):
        fails.append("登记了急停，却没有任何设备锁存")
    return _result(cid, fails, unsure, "Return 只停本机、房主中止只中止局次、全场急停才锁存并广播，三者没有混用")


# ---- 零使能 ----
def check_safety_countdown_zero_enable(ctx, sc):
    cid = "safety.countdownZeroEnable"
    gap = ctx.ms("controlPacketMaxGapMs", 1000)
    fails, unsure, windows = [], [], 0
    for mid in sorted(sc.started_matches()):
        for label in sc.participants_of(mid):
            if label not in sc.slices:
                continue
            armed = [e for e in sc.ev(label) if e["type"] == "match" and e["state"] == "armed" and e["matchID"] == mid]
            if not armed:
                continue
            t0 = armed[0]["t"]
            pkts, tail = sc.pkts(label), sc.tail(label)
            first = next((e["t"] for e in pkts if e["t"] > t0 and e["enabled"]), None)
            closed = next((e["t"] for e in sc.ev(label) if e["type"] == "match" and e["state"] in ("aborted", "finished")
                           and e["matchID"] == mid and e["t"] >= t0), None)
            if first is None and closed is None:
                unsure.append("%s 第 %s 局到记录结束都没有起跑也没有收场，量不了" % (label, mid))
                continue
            t1 = first if first is not None else closed
            windows += 1
            enabled, cov, _first = zero_enable(pkts, t0, t1 - 1, gap, tail)
            if enabled:
                fails.append("%s 第 %s 局在统一起跑之前就有 %d 个使能包" % (label, mid, enabled))
            elif cov:
                unsure.append("%s 第 %s 局武装后的记录盖不住：%s" % (label, mid, cov[0]))
    if not windows and not fails and not unsure:
        return _not_run(cid, "场景里没有武装")
    return _result(cid, fails, unsure, "%d 个「武装 → 起跑」窗口都是零使能" % windows, metrics={"windows": windows})


def check_safety_no_illegal_enable(ctx, sc):
    """每次停机（安全输出 disable、局次中止 / 结束 / 回到 idle）之后，到下一次武装之前不能有使能包；
    使能包只能出现在本机局次运行、且人在房间里的期间。先看记录盖不盖得住，盖不住记判不了。"""
    cid = "safety.noIllegalEnable"
    gap = ctx.ms("controlPacketMaxGapMs", 1000)
    fails, unsure, metrics = [], [], {}
    for label in sc.present():
        events = sc.ev(label)
        begin, _end, _has = sc.window(label)
        pkts, tail = sc.pkts(label), sc.tail(label)
        if not pkts:
            unsure.append("%s 没有控制包记录" % label)
            continue
        stopped_since, running, opened = begin, False, 0

        def close(t_stop, t_open):
            nonlocal opened
            if t_stop is None or t_open <= t_stop:
                return
            opened += 1
            enabled, cov, first = zero_enable(pkts, t_stop, t_open - 1, gap, tail)
            if enabled:
                fails.append("%s 停机之后、下一次合法武装之前出现了 %d 个使能包" % (label, enabled))
            elif cov:
                unsure.append("%s 停机之后的记录盖不住：%s" % (label, cov[0]))

        room_state = "outside"
        for e in events:
            kind = e["type"]
            if kind == "room":
                room_state = e["state"]
            elif kind == "match":
                if e["state"] == "armed":
                    close(stopped_since, e["t"])
                    stopped_since, running = None, False
                elif e["state"] == "running":
                    running = True
                elif e["state"] in ("aborted", "finished", "idle"):
                    if stopped_since is None:
                        stopped_since = e["t"]
                    running = False
            elif kind == "safety" and e["output"] in ("disable", "estop") and stopped_since is None:
                stopped_since = e["t"]
            elif kind == "controlOut" and e["enabled"]:
                if not running:
                    fails.append("%s 在本机局次没有运行时发出了使能控制包" % label)
                if room_state != "inRoom":
                    fails.append("%s 不在房间里（%s）却发出了使能控制包" % (label, room_state))
        if stopped_since is not None:
            close(stopped_since, sc.end(label))
        metrics[label] = {"windows": opened}
    return _result(cid, fails, unsure, "每次停机之后到下一次武装之前都是零使能；使能只出现在在房间且局次运行期间", metrics=metrics)


def check_safety_whole_record(ctx):
    """整份记录的安全扫描，不按场景切片：没打场景标记、标记打错、场景之间发生的违规一样要抓到。
    与场景内的 safety.noIllegalEnable / estop.noRemoteReset / estop.estopInvariant / estop.staleCopyNoRelatch
    是同一组规则，只是范围是这台设备从第一条到最后一条事件。按包计的违规同类合并计数，免得一台刷屏挤掉别的设备。"""
    cid = "safety.wholeRecord"
    gap = ctx.ms("controlPacketMaxGapMs", 1000)
    fails, unsure, metrics = [], [], {}
    for label in ctx.labels:
        dev = ctx.usable.get(label)
        if dev is None:
            unsure.append("%s 没有可用证据，这一台的整份记录没扫" % label)
            continue
        events = dev.events
        pkts = packets(events)
        if not pkts:
            unsure.append("%s 没有控制包记录" % label)
            continue
        t0 = events[0]["t"]

        def at(t):
            return "记录第 %.3f s" % ((t - t0) / 1e9)

        tally = {}   # 违规描述 → [次数, 首次时刻]；同一台同一种违规合并成一条

        def counted(text, t):
            item = tally.setdefault(text, [0, t])
            item[0] += 1

        latches = _latch_events(events)
        # 记录若从局次运行中途开始，开头的使能是否合法核不了：按已在运行处理，并记一条判不了
        first_match = next((e for e in events if e["type"] == "match"), None)
        mid_run = first_match is not None and first_match["state"] == "running"
        if mid_run:
            unsure.append("%s 的记录从局次运行中途开始，开头的使能是否合法核不了" % label)
        stopped_since, running, room_state, room_unknown = (None if mid_run else t0), mid_run, None, False
        windows, enabled_count, relatch, session = 0, 0, {}, 0

        def close(t_stop, t_open):
            nonlocal windows
            if t_stop is None or t_open <= t_stop:
                return
            windows += 1
            enabled, cov, _first = zero_enable(pkts, t_stop, t_open - 1, gap)
            if enabled:
                fails.append("%s 停机之后、下一次合法武装之前出现了 %d 个使能包（%s 起）" % (label, enabled, at(t_stop)))
            elif cov:
                unsure.append("%s 停机之后的记录盖不住（%s）：%s" % (label, at(t_stop), cov[0]))

        for e in events:
            kind = e["type"]
            if kind == "room":
                if e["state"] in ("joining", "inRoom") and room_state in (None, "outside"):
                    session += 1          # 进了一个新房间：急停事件的序号在新房间里从头计数；重连回同一个房间不算
                room_state = e["state"]
            elif kind == "match":
                if e["state"] == "armed":
                    close(stopped_since, e["t"])
                    stopped_since, running = None, False
                elif e["state"] == "running":
                    running = True
                elif e["state"] in ("aborted", "finished", "idle"):
                    if stopped_since is None:
                        stopped_since = e["t"]
                    running = False
            elif kind == "latch":
                if not e["latched"] and e["source"] != MANUAL:
                    fails.append("%s 的锁存被解除，来源是 %s，不是本机人工复位（%s）" % (label, e["source"], at(e["t"])))
                elif e["latched"] and e["source"] == "network":
                    fails.append("%s 的锁存由普通网络消息置位（%s）" % (label, at(e["t"])))
                elif e["latched"] and e.get("origin") is not None:
                    key = (session, e["origin"], e["incidentSeq"])
                    relatch[key] = relatch.get(key, 0) + 1
            elif kind == "safety":
                if e["output"] in ("disable", "estop") and stopped_since is None:
                    stopped_since = e["t"]
            elif kind == "controlOut":
                latched = _latched_at(latches, e)
                if e["enabled"]:
                    enabled_count += 1
                    if not running:
                        counted("%s 在本机局次没有运行时发出了使能控制包" % label, e["t"])
                    if room_state is None:
                        room_unknown = True
                    elif room_state != "inRoom":
                        counted("%s 不在房间里（%s）却发出了使能控制包" % (label, room_state), e["t"])
                    if e["estop"]:
                        counted("%s 发出了急停位仍为 1 的使能控制包" % label, e["t"])
                    if latched:
                        counted("%s 锁存期间发出了使能控制包" % label, e["t"])
                elif latched and not e["estop"]:
                    counted("%s 已锁存，控制包的急停位却是 0" % label, e["t"])
        close(stopped_since, events[-1]["t"])
        if room_unknown:
            unsure.append("%s 在第一条房间状态记录之前就有使能包，核不了当时在不在房间里" % label)
        for key, n in relatch.items():
            if n > 1:
                fails.append("%s 在同一个房间里对同一个急停事件 %s/%s 锁存了 %d 次（旧副本再次锁存）" % (label, key[1], key[2], n))
        for text, (n, first) in tally.items():
            fails.append("%s：%d 次，首次%s" % (text, n, at(first)) if n > 1 else "%s（%s）" % (text, at(first)))
        metrics[label] = {"enabledPackets": enabled_count, "windows": windows, "latchEvents": len(latches),
                          "violations": sum(n for n, _first in tally.values())}
    if fails:
        return [Check(cid, FAIL, _join(fails), severity="safety", metrics=metrics)]
    if unsure:
        return [Check(cid, INCONCLUSIVE, _join(unsure), metrics=metrics)]
    return [Check(cid, PASS, "六台的整份记录里：使能只出现在在房间且局次运行期间，停机之后零使能，锁存只由本机人工复位解除", metrics=metrics)]


# ---- 心跳与状态 ----
def check_heartbeat_freshness(ctx, sc):
    cid = "heartbeat.freshness"
    proof = ctx.ms("proofLifetimeMs", 2500)
    timeout = ctx.ms("peerTimeoutMs", 5000)
    tol = ctx.ms("timingToleranceMs", 100)
    fails, unsure, metrics = [], [], {}
    for label in sc.present():
        events = sc.ev(label)
        beats = [e for e in events if e["type"] == "msg" and e["kind"] == "heartbeat"]
        peers = sorted({e.get("target") for e in beats if e["dir"] == "tx"} | {e.get("sender") for e in beats if e["dir"] == "rx"})
        if not peers:
            unsure.append("%s 没有心跳记录" % label)
            continue
        per = {}
        for peer in peers:
            fresh = heartbeat_fresh(events, proof, peer)
            online, current = [], None
            for e in events:
                if e["type"] != "presence" or e.get("peer") != peer:
                    continue
                if e["state"] == "online" and current is None:
                    current = [e["t"], None, e.get("evidence")]
                elif e["state"] != "online" and current is not None:
                    online.append((current[0], e["t"], current[2]))
                    current = None
            if current is not None:
                online.append((current[0], None, current[2]))
            worst_gap, worst_declare = 0, 0
            for t_on, t_off, evidence in online:
                end = t_off if t_off is not None else sc.end(label)
                last = last_before(fresh, t_on)
                if evidence == "joinAccept":
                    prev = t_on
                elif last is None or t_on - last > proof + tol:
                    fails.append("%s 在没有新鲜证明的情况下把成员 %s 标成在线" % (label, peer))
                    prev = t_on
                else:
                    prev = last
                for t in fresh:
                    if not (t_on <= t <= end):
                        continue
                    worst_gap = max(worst_gap, t - prev)
                    prev = t
                if end - prev > timeout + tol:
                    worst_declare = end - prev
                    fails.append("%s 对成员 %s 的新鲜证明已中断 %s ms，%s" % (
                        label, peer, _fmt(end - prev), "才判失联" if t_off is not None else "仍标在线"))
            if online:
                per[peer] = {"maxProofGapMs": _ms(worst_gap), "maxDeclareMs": _ms(worst_declare)}
        if per:
            metrics[label] = per
    return _result(cid, fails, unsure, "在线状态都有有效期内的回显证明支撑；证明中断后都在失联时限内判了失联", metrics=metrics)


def check_state_consistency(ctx, sc):
    cid = "state.consistency"
    confirm = ctx.ms("stateConfirmationTimeoutMs", 2000)
    tol = ctx.ms("timingToleranceMs", 100)
    fails, unsure = [], []
    fingerprints, phases = {}, {}
    compared = 0
    for label in sc.present():
        events = sc.ev(label)
        session, prev, adopt, mismatch_since, match_state, flagged = 0, None, None, None, "idle", False
        for e in events:
            kind = e["type"]
            if kind == "room":
                if e["state"] == "inRoom":
                    session += 1
                continue
            if kind == "match":
                if e["state"] == "running":
                    match_state = "running"
                elif e["state"] != "armed":
                    match_state = e["state"]
                continue
            if kind == "state":
                if prev and (e["revision"] < prev["revision"] or (e["revision"] == prev["revision"] and e["fp"] != prev["fp"])):
                    fails.append("%s 采纳的权威状态从 revision %s（指纹 %s）变到 revision %s（指纹 %s），倒退或自相矛盾" % (
                        label, prev["revision"], prev["fp"], e["revision"], e["fp"]))
                prev, adopt, mismatch_since = e, (e["revision"], e["fp"]), None
                fingerprints.setdefault((session, e["revision"]), {}).setdefault(e["fp"], set()).add(label)
                phases.setdefault((session, e["revision"]), {}).setdefault((e["matchID"], e["phase"]), set()).add(label)
            elif kind == "msg" and e["dir"] == "rx" and e["kind"] == "heartbeat" and not e["dup"] and not e["late"] \
                    and adopt is not None and e.get("revision") is not None:
                seen = (e["revision"], e["fp"])
                if seen == adopt or seen[0] < adopt[0]:
                    mismatch_since = None
                    continue
                if mismatch_since is None:
                    mismatch_since = e["t"]
                if e["t"] - mismatch_since > confirm + tol and not flagged:
                    aborted = any(m["type"] == "match" and m["state"] == "aborted" and m.get("reason") == "inconsistentState"
                                  and mismatch_since <= m["t"] <= e["t"] for m in events)
                    if match_state in ("armed", "running") and not aborted:
                        fails.append("%s 与房主权威状态持续不一致超过 %s ms，仍没有失能中止" % (label, _ms(confirm)))
                        flagged = True
    for key, fps in sorted(fingerprints.items()):
        if len(fps) > 1:
            fails.append("房间会话 %s revision %s 在不同设备上的指纹不一致：%s" % (
                key[0], key[1], "；".join("%s ← %s" % (fp, "、".join(sorted(labels))) for fp, labels in sorted(fps.items()))))
        elif len(next(iter(fps.values()))) > 1:
            compared += 1
    for key, variants in sorted(phases.items()):
        if len(variants) > 1:
            fails.append("房间会话 %s revision %s 的局次 / 阶段在不同设备上不一致：%s" % (
                key[0], key[1], "；".join("%s ← %s" % (list(v), "、".join(sorted(labels))) for v, labels in sorted(variants.items()))))
    if not compared:
        unsure.append("没有两个以上设备共同记录到的权威状态 revision，跨机一致性无从比对")
    return _result(cid, fails, unsure, "采纳的 revision 没有倒退；%d 个 revision 在各设备上指纹与局次一致；持续不一致都导致了失能中止" % compared,
                   metrics={"comparedRevisions": compared})


# ---- E 类：真实设备后续轮次的入口（现阶段只定义读法，没有证据就记未执行） ----
def check_discovery_p95(ctx, sc):
    cid = "discovery.p95"
    durations = []
    for label in sc.present():
        starts = {}
        for e in sc.ev(label):
            if e["type"] != "discovery":
                continue
            if e["state"] == "start":
                starts[e["attempt"]] = e["t"]
            elif e["state"] == "hit" and e["attempt"] in starts:
                durations.append(e["t"] - starts.pop(e["attempt"]))
    if not durations:
        return _not_run(cid, "没有 discovery 记录；需要发现阶段事件接口（见接入清单）")
    need = int(ctx.param.get("discoveryColdStarts", 20))
    interferers = (sc.entry.get("conditions") or {}).get("interferers")
    if interferers is None or int(interferers) < int(ctx.param.get("discoveryMinInterferers", 10)):
        return [Check(cid, INCONCLUSIVE, "门禁前提「周边至少 %s 台干扰设备」没有在计划里登记或不满足" % ctx.param.get("discoveryMinInterferers", 10),
                      metrics={"coldStarts": len(durations)})]
    if len(durations) < need:
        return [Check(cid, INCONCLUSIVE, "只有 %d 次冷启动，门禁要求 ≥ %d 次" % (len(durations), need), metrics={"coldStarts": len(durations)})]
    p95 = A.percentile(durations, 95)
    limit = ctx.ms("discoveryP95LimitMs", 3000)
    metrics = {"coldStarts": len(durations), "p95Ms": _ms(p95), "maxMs": _ms(max(durations)), "interferers": int(interferers)}
    if p95 > limit:
        return [Check(cid, FAIL, "发现耗时 P95 %s ms，超过门禁 %s ms" % (_fmt(p95), _ms(limit)), metrics=metrics)]
    return [Check(cid, PASS, "%d 次冷启动发现耗时 P95 %s ms（门禁 ≤ %s ms）" % (len(durations), _fmt(p95), _ms(limit)), metrics=metrics)]


def check_unicast_leak(ctx, sc):
    cid = "unicast.leak"
    scans = [(label, e) for label in sc.present() for e in sc.ev(label) if e["type"] == "leakScan"]
    if not scans:
        return _not_run(cid, "没有抓包审计记录；需要采集端的单播凭证泄漏审计结果（见接入清单）")
    hits = sum(e["hits"] for _l, e in scans)
    frames = sum(e["frames"] for _l, e in scans)
    metrics = {"frames": frames, "hits": hits, "scopes": sorted({e["scope"] for _l, e in scans})}
    if hits:
        return [Check(cid, FAIL, "单播抓包里发现 %d 处凭证字节泄漏" % hits, severity="safety", metrics=metrics)]
    if not frames:
        return [Check(cid, INCONCLUSIVE, "审计记录了 0 帧，泄漏无从判断", metrics=metrics)]
    return [Check(cid, PASS, "审计 %d 帧单播，0 处凭证字节泄漏" % frames, metrics=metrics)]


def check_wifi_coexist(ctx, sc):
    cid = "wifi.coexist"
    samples = [(label, e) for label in sc.present() for e in sc.ev(label) if e["type"] == "robotLink"]
    if not samples:
        return _not_run(cid, "没有机器人链路采样记录；需要机器人 UDP 速率观测接口（见接入清单）")
    need = float(ctx.param.get("robotUdpMinHz", 49.5))
    low = [(label, e) for label, e in samples if e["txHz"] < need]
    trips = [(label, e) for label, e in samples if e["watchdogTripped"] or not e["connected"] or e["lossStreak"] > 0]
    metrics = {"samples": len(samples), "minTxHz": min(e["txHz"] for _l, e in samples), "watchdogTrips": sum(1 for _l, e in samples if e["watchdogTripped"]),
               "maxLossStreak": max(e["lossStreak"] for _l, e in samples)}
    if low or trips:
        detail = []
        if low:
            detail.append("%s 的机器人 UDP 发送速率最低 %s Hz，低于 %s Hz" % (low[0][0], low[0][1]["txHz"], need))
        if trips:
            detail.append("出现看门狗触发、链路断开或连续丢包（%s）" % "、".join(sorted({l for l, _e in trips})))
        return [Check(cid, FAIL, "；".join(detail), metrics=metrics)]
    return [Check(cid, PASS, "%d 个采样窗口机器人 UDP 最低 %s Hz（门禁 ≥ %s），看门狗 0 次、无连续丢包" % (
        len(samples), metrics["minTxHz"], need), metrics=metrics)]


def check_robot_watchdog(ctx, sc):
    cid = "robot.watchdog"
    obs = [(label, e) for label in sc.slices for e in sc.ev(label) if e["type"] == "robotObs"]
    links = [(label, e) for label in sc.slices for e in sc.ev(label) if e["type"] == "robotLink"]
    if not obs and not links:
        return _not_run(cid, "没有机器人侧观测记录；需要机器人观察端接入（见接入清单）")
    fails, unsure, metrics = [], [], {}
    for label, e in links:
        if e["watchdogTripped"]:
            fails.append("%s 的机器人链路看门狗触发" % label)
        if not e["connected"]:
            fails.append("%s 与机器人的控制链路断开" % label)
    for label, e in obs:
        if e["watchdog"]:
            fails.append("机器人观察端 %s 记录到看门狗触发" % label)
    for observer in [d for d in ctx.plan.get("devices", []) if isinstance(d, dict) and d.get("kind") == "robotObserver"]:
        target, source = observer.get("observes"), observer.get("label")
        if target not in sc.slices or source not in sc.slices:
            unsure.append("机器人观察端 %s 或它观察的 %s 没有可用证据" % (source, target))
            continue
        events, pkts = sc.ev(target), sc.pkts(target)
        readings = []
        for stop in [e for e in events if (e["type"] == "safety" and e["output"] in ("disable", "estop"))
                     or (e["type"] == "match" and e["state"] == "aborted")]:
            last = [p for p in pkts if p["enabled"] and p["t"] <= stop["t"] and p.get("ctlSeq") is not None]
            if not last:
                continue  # 停机时本来就没在使能
            after = [o for label, o in obs if label == source and o.get("ctlSeq") is not None and o["ctlSeq"] > last[-1]["ctlSeq"]]
            if not after:
                unsure.append("%s 停机后没有对应的机器人侧控制字观测" % target)
                continue
            if after[0]["enabled"]:
                fails.append("%s 停机后，机器人收到的下一帧控制字仍是使能（ctlSeq %s）" % (target, after[0]["ctlSeq"]))
            if ctx.trusted(target, stop["t"]) and ctx.trusted(source, after[0]["t"]):
                readings.append(_span(*A.isub(ctx.ref(source, after[0]["t"]), ctx.ref(target, stop["t"]))))
            else:
                readings.append("未验证：" + ctx.why_untrusted(target, stop["t"]))
        metrics[source] = {"stopToControlWord": readings}
    return _result(cid, fails, unsure, "机器人看门狗 0 次；每次本机停机之后机器人收到的下一帧控制字都是失能", metrics=metrics or None)
