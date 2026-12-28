"""赛程、同步切点、耐久与消息可靠性检查。"""
from __future__ import annotations

from . import align as A
from . import model as M
from .checks_base import (ESTOP_REASON, FAR, LOSS_REASONS, STATE_KINDS, Check, FAIL, INCONCLUSIVE, NOT_RUN, PASS, _fmt, _join,
                          _ms, _span,
                          coverage, edges_of, first_disabled_after, last_before, loss_moments, rejoins, zero_enable)


def _not_run(cid, why):
    return [Check(cid, NOT_RUN, why)]


def match_window_on(sc, label, mid):
    """这台设备自己的时钟上，这一局从开赛命令到收场的窗口；定不出来时为 (None, None)。"""
    events = sc.ev(label)
    start = next((e["t"] for e in events if e["type"] == "msg" and e["dir"] == "rx" and e["kind"] in ("matchStart", "countdown")
                  and e.get("matchID") == mid and not e["dup"]), None)
    if start is None:
        return None, None
    end = next((e["t"] for e in events if e["t"] >= start and e["type"] == "state" and e.get("matchID") == mid and e["phase"] == "finished"), None)
    if end is None:
        end = next((e["t"] for e in events if e["t"] >= start and e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "abort"
                    and e.get("matchID") == mid), None)
    return start, end


def check_match_timeline(ctx, sc):
    started = sc.started_matches()
    if not started:
        return _not_run("match.timeline", "场景里没有开赛")
    gap = ctx.ms("controlPacketMaxGapMs", 1000)
    crashed = any(a.get("op") == "hostCrash" for a in sc.actions)
    fails, unsure, crash_ended = [], [], []
    metrics = {"matches": len(started), "participants": {str(mid): sc.participants_of(mid) for mid in sorted(started)}}
    for mid in sorted(started):
        expected = sc.participants_of(mid)
        for label in expected:
            if label not in sc.slices:
                unsure.append("第 %s 局：参赛的 %s 没有可用证据" % (mid, label))
                continue
            states = sc.runs(label).get(mid)
            if not states:
                fails.append("%s 在第 %s 局的参赛名单里，却没有武装" % (label, mid))
                continue
            final = states[-1][1]
            t_from, t_to = states[0][0], states[-1][0]
            pkts = sc.pkts(label)
            cov = coverage(pkts, t_from, t_to, gap, sc.tail(label))
            edges = edges_of(pkts, t_from, t_to)
            if final == "finished":
                missing = [M.EDGE_KEYS[e] for e in M.EDGES if e not in edges]
                if missing:
                    fails.append("%s 第 %s 局跑完了，但缺切点 %s" % (label, mid, "、".join(missing)))
                elif cov:
                    unsure.append("%s 第 %s 局的控制包记录盖不住赛程：%s" % (label, mid, cov[0]))
            elif final == "aborted":
                reason = states[-1][2]
                if not sc.explained(label, reason):
                    fails.append("%s 第 %s 局被中止（%s），脚本里没有对应动作" % (label, mid, reason))
                if any(s == "running" for _, s, _ in states) and "start" not in edges:
                    fails.append("%s 第 %s 局运行过，却没有 Auto 使能包" % (label, mid))
            elif label == ctx.host and crashed and final in ("armed", "running"):
                crash_ended.append(mid)  # 房主进程异常退出，本机在跑的局次随记录一起中断；机器人侧看门狗另见 E04
            else:
                fails.append("%s 第 %s 局没有走到结束（最后状态 %s）" % (label, mid, final))
        for label in sc.present():
            if label in expected:
                continue
            if any(s == "armed" for _, s, _ in sc.runs(label).get(mid, [])):
                fails.append("%s 不在参赛名单里却武装了第 %s 局" % (label, mid))
            start, end = match_window_on(sc, label, mid)
            if start is None or end is None:
                continue
            enabled, cov, _first = zero_enable(sc.pkts(label), start, end, gap, sc.tail(label))
            if enabled:
                fails.append("%s 不在第 %s 局的参赛名单里，却有 %d 个使能包" % (label, mid, enabled))
            elif cov:
                unsure.append("%s 在第 %s 局的记录盖不住：%s" % (label, mid, cov[0]))
    if fails:
        return [Check("match.timeline", FAIL, _join(fails), metrics=metrics)]
    if unsure:
        return [Check("match.timeline", INCONCLUSIVE, _join(unsure), metrics=metrics)]
    metrics["hostCrashEnded"] = crash_ended
    return [Check("match.timeline", PASS, "%d 局里每个参赛实例四个切点齐全、顺序正确；未参赛的整局零使能%s" % (
        len(started), "；房主异常退出时在跑的第 %s 局随记录中断，有脚本动作对应" % "、".join(crash_ended) if crash_ended else ""),
        metrics=metrics)]


def _sync_samples(ctx, sc, edge):
    """每个局次的跨机极差区间。返回 (样本, 定不下来的说明)。"""
    samples, unsure = [], []
    for mid in sorted(sc.started_matches()):
        points, missing = [], []
        for label in sc.participants_of(mid):
            if label not in sc.slices:
                missing.append("%s（证据不可用）" % label)
                continue
            states = sc.runs(label).get(mid)
            if not states or states[-1][1] != "finished":
                missing.append("%s（没有跑完）" % label)
                continue
            edge_t = edges_of(sc.pkts(label), states[0][0], states[-1][0]).get(edge)
            span = ctx.ref(label, edge_t) if edge_t is not None else None
            if span is None:
                missing.append("%s（%s）" % (label, "缺切点" if edge_t is None else ctx.why_untrusted(label, 0)))
            else:
                points.append((label, span))
        if missing or len(points) < 2:
            unsure.append("第 %s 局缺 %s" % (mid, "、".join(missing)))
            continue
        samples.append({"matchID": mid, "devices": [p[0] for p in points], "spread": A.ispread([p[1] for p in points])})
    return samples, unsure


def check_sync(ctx, sc, edge):
    cid = "sync." + edge
    samples, unsure = _sync_samples(ctx, sc, edge)
    if not samples:
        return [Check(cid, INCONCLUSIVE, "%s没有一个局次能在全部参赛机之间对齐比较%s" % (
            M.EDGE_TITLES[edge].rstrip("：") + "：", "：" + _join(unsure) if unsure else "（没有可核实的时间对齐）"))]
    lo = [s["spread"][0] for s in samples]
    hi = [s["spread"][1] for s in samples]
    est = [(s["spread"][0] + s["spread"][1]) / 2 for s in samples]
    p95 = (A.percentile(lo, 95), A.percentile(hi, 95))
    mx = (max(lo), max(hi))
    limit_p95 = ctx.ms("syncSpreadP95LimitMs", 250)
    limit_max = ctx.ms("syncSpreadMaxLimitMs", 350)
    v_p95, v_max = A.iverdict((p95[0], p95[1]), limit_p95), A.iverdict((mx[0], mx[1]), limit_max)
    status = FAIL if FAIL in (v_p95, v_max) else INCONCLUSIVE if INCONCLUSIVE in (v_p95, v_max) or unsure else PASS
    metrics = {"samples": [{"matchID": s["matchID"], "spreadMs": _span(*s["spread"])} for s in samples],
               "p95Ms": _span(p95[0], p95[1]), "maxMs": _span(mx[0], mx[1]),
               "boundsNs": {"p95": [p95[0], p95[1]], "max": [mx[0], mx[1]]},
               "maxAlignmentUncertaintyMs": {label: _ms(ctx.uncertainty(label, sc.window(label)[0]) or 0) for label in sc.present()}}
    if status == FAIL:
        detail = "%s的跨机极差超过门禁：P95 最高 %s ms（门禁 ≤ %s）、Max 最低 %s ms（门禁 ≤ %s）" % (
            M.EDGE_TITLES[edge], _fmt(p95[1]), _ms(limit_p95), _fmt(mx[0]), _ms(limit_max))
    elif status == INCONCLUSIVE:
        detail = "%s判不了：%s" % (M.EDGE_TITLES[edge].rstrip("：") + "：", _join(unsure) if unsure else "区间骑在门禁线上，对齐不确定度不够小")
    else:
        detail = "%s：%d 个局次的跨机极差 P95 最高 %s ms（门禁 ≤ %s）、Max 最高 %s ms（门禁 ≤ %s）" % (
            M.EDGE_TITLES[edge].rstrip("：") + "：", len(samples), _fmt(p95[1]), _ms(limit_p95), _fmt(mx[1]), _ms(limit_max))
    return [Check(cid, status, detail, metrics=metrics)]


def check_endurance(ctx, sc, which):
    cid = "endurance." + which
    if which == "duration":
        durations = {label: sc.window(label)[1] - sc.window(label)[0] for label in sc.present() if sc.window(label)[2]}
        need = float(ctx.param.get("minDurationMinutes", 30)) * 60 * 1e9
        if len(durations) < len(ctx.labels):
            return [Check(cid, INCONCLUSIVE, "有设备证据不可用，盖不住整个场景")]
        shortest = min(durations, key=durations.get)
        return [Check(cid, PASS if durations[shortest] >= need else FAIL,
                      "连续运行 %.1f 分钟（最短的一台 %s），要求 ≥ %s 分钟" % (durations[shortest] / 6e10, shortest, ctx.param.get("minDurationMinutes")),
                      metrics={"minutes": round(durations[shortest] / 6e10, 2), "perDevice": {l: round(d / 6e10, 2) for l, d in durations.items()}})]
    if which == "matches":
        count = len(sc.started_matches())
        need = int(ctx.param.get("minMatches", 20))
        if not sc.has(ctx.host):
            return [Check(cid, INCONCLUSIVE, "房主证据不可用，数不了局数")]
        return [Check(cid, PASS if count >= need else FAIL, "共 %d 局，要求 ≥ %d 局" % (count, need), metrics={"matches": count})]
    bad_frames = sum(1 for label in sc.slices for e in sc.ev(label) if e["type"] == "badFrame" and e["action"] != "rejected")
    conflicts = sum(1 for label in sc.slices for e in sc.ev(label) if e["type"] == "msg" and e.get("conflict"))
    observed = sum(1 for label in sc.slices for e in sc.ev(label) if e["type"] == "badFrame")
    return [Check(cid, FAIL if (bad_frames or conflicts) else PASS,
                  ("有 %d 个损坏帧没被拒绝、%d 条同键冲突" % (bad_frames, conflicts)) if (bad_frames or conflicts)
                  else "没有损坏帧漏检，也没有同键冲突（观察到 %d 个损坏帧，全部被拒绝）" % observed,
                  metrics={"badFrames": observed, "conflicts": conflicts})]


# ---- 消息可靠性 ----
def _rx(sc, label, **want):
    return [e for e in sc.ev(label) if e["type"] == "msg" and e["dir"] == "rx" and all(e.get(k) == v for k, v in want.items())]


def _revision_regress(sc):
    return ["%s 采纳的 revision 从 %s 倒退到 %s" % (label, a, b) for label in sc.slices
            for revs in [[e["revision"] for e in sc.ev(label) if e["type"] == "state"]] for a, b in zip(revs, revs[1:]) if b < a]


def check_reliability_duplicates(ctx, sc):
    dups = [(label, e) for label in sc.slices for e in _rx(sc, label, dup=True)]
    double_armed = ["%s 把同一局武装了两次" % label for label in sc.slices
                    for ids in [[e["matchID"] for e in sc.ev(label) if e["type"] == "match" and e["state"] == "armed"]] if len(ids) != len(set(ids))]
    re_adopted = []
    for label, e in dups:
        if e.get("kind") not in STATE_KINDS or e.get("revision") is None:
            continue
        adopted = [s for s in sc.ev(label) if s["type"] == "state" and 0 <= s["t"] - e["t"] <= 2_000_000 and s["revision"] == e["revision"]]
        armed = [s for s in sc.ev(label) if s["type"] == "match" and s["state"] == "armed" and 0 <= s["t"] - e["t"] <= 2_000_000
                 and s["matchID"] == e.get("matchID")]
        if adopted or armed:
            re_adopted.append("%s 在重复副本之后又执行了一次 revision %s" % (label, e["revision"]))
    if double_armed or re_adopted:
        return [Check("reliability.duplicates", FAIL, _join(double_armed + re_adopted))]
    if not dups:
        return [Check("reliability.duplicates", INCONCLUSIVE, "场景里没有观察到重复副本")]
    return [Check("reliability.duplicates", PASS, "%d 个重复副本都没有被执行第二次" % len(dups), metrics={"duplicates": len(dups)})]


def check_reliability_late(ctx, sc):
    late = [(label, e) for label in sc.slices for e in _rx(sc, label, late=True)]
    regress = _revision_regress(sc)
    executed = []
    for label, e in late:
        if e.get("kind") not in STATE_KINDS:
            continue
        window = [s for s in sc.ev(label) if e["t"] <= s["t"] <= e["t"] + 100_000_000]
        if any(s["type"] == "state" and s["revision"] == e.get("revision") for s in window) \
                or any(s["type"] == "match" and s["state"] == "armed" and s["matchID"] == e.get("matchID") for s in window):
            executed.append("%s 的迟到 %s 还是被执行了" % (label, e["kind"]))
    if regress or executed:
        return [Check("reliability.late", FAIL, _join(regress + executed))]
    if not late:
        return [Check("reliability.late", INCONCLUSIVE, "场景里没有观察到迟到消息")]
    return [Check("reliability.late", PASS, "%d 条迟到消息都没有被执行；采纳的 revision 没有倒退" % len(late), metrics={"late": len(late)})]


def check_reliability_order(ctx, sc):
    injections = [a for a in sc.actions if a.get("op") == "reorder"]
    if not injections:
        return [Check("reliability.order", INCONCLUSIVE, "场景脚本里没有乱序注入")]
    target = injections[0].get("target")
    if target not in sc.slices:
        return [Check("reliability.order", INCONCLUSIVE, "目标设备 %s 没有可用证据" % target)]
    high, out_of_order = 0, 0
    for e in sorted(_rx(sc, target, dup=False, late=False), key=lambda e: e["t"]):
        if e.get("kind") in STATE_KINDS and e.get("revision") is not None:
            out_of_order += 1 if e["revision"] < high else 0
            high = max(high, e["revision"])
    regress = [x for x in _revision_regress(sc) if x.startswith(target)]
    if out_of_order == 0:
        return [Check("reliability.order", INCONCLUSIVE, "%s 没有收到窗口内乱序的消息（注入没有生效）" % target)]
    if regress:
        return [Check("reliability.order", FAIL, _join(regress))]
    return [Check("reliability.order", PASS, "%s 收到 %d 条窗口内乱序消息，采纳的 revision 仍单调不减" % (target, out_of_order),
                  metrics={"outOfOrder": out_of_order})]


def check_reliability_stale(ctx, sc):
    injections = [a for a in sc.actions if a.get("op") == "stale"]
    if not injections:
        return [Check("reliability.stale", INCONCLUSIVE, "场景脚本里没有过期快照注入")]
    target = injections[0].get("target")
    if target not in sc.slices:
        return [Check("reliability.stale", INCONCLUSIVE, "目标设备 %s 没有可用证据" % target)]
    adopted = 0
    stale, executed = 0, []
    for e in sorted(sc.ev(target), key=lambda e: e["t"]):
        if e["type"] == "state":
            adopted = max(adopted, e["revision"])
        elif e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "snapshot" and not e["dup"] and not e["late"]:
            if e["revision"] < adopted:
                stale += 1
                if any(s["type"] == "state" and s["revision"] == e["revision"] and e["t"] <= s["t"] <= e["t"] + 100_000_000 for s in sc.ev(target)):
                    executed.append("revision %s 的过期快照被采纳了" % e["revision"])
    regress = [x for x in _revision_regress(sc) if x.startswith(target)]
    if executed or regress:
        return [Check("reliability.stale", FAIL, _join(executed + regress))]
    if not stale:
        return [Check("reliability.stale", INCONCLUSIVE, "%s 没有收到过期的快照（注入没有生效）" % target)]
    return [Check("reliability.stale", PASS, "%s 收到 %d 份过期快照，都没有覆盖新状态" % (target, stale), metrics={"stale": stale})]


def check_reliability_old_attachment(ctx, sc):
    injections = [a for a in sc.actions if a.get("op") == "oldAttachment"]
    if not injections:
        return [Check("reliability.oldAttachment", INCONCLUSIVE, "场景脚本里没有旧 attachment 注入")]
    target = injections[0].get("target")
    if target not in sc.slices or not sc.has(ctx.host):
        return [Check("reliability.oldAttachment", INCONCLUSIVE, "目标设备或房主没有可用证据")]
    rejoined = rejoins(sc.ev(target))
    if not rejoined:
        return [Check("reliability.oldAttachment", INCONCLUSIVE, "%s 在场景里没有重连" % target)]
    t_in = rejoined[-1][0]
    bad = []
    armed = [e for e in sc.ev(target) if e["t"] >= t_in and e["type"] == "match" and e["state"] == "armed"]
    if armed:
        bad.append("%s 重连后被旧消息重新武装（第 %s 局）" % (target, armed[0]["matchID"]))
    mid = ctx.mid_of.get(target)
    old = _rx(sc, ctx.host, sender=mid, late=True)
    for e in old:
        executed = [s for s in sc.ev(ctx.host) if e["t"] <= s["t"] <= e["t"] + 100_000_000 and s["type"] == "ready" and s["member"] == mid and s["ready"]]
        if executed:
            bad.append("房主执行了 %s 旧 attachment 的 Ready" % target)
    if bad:
        return [Check("reliability.oldAttachment", FAIL, _join(bad))]
    return [Check("reliability.oldAttachment", PASS, "%s 重连后，旧 attachment 的开赛与 Ready 都没有补入" % target,
                  metrics={"oldAttachmentMessages": len(old)})]


def _stopped_within(ctx, sc, label, moments, limit):
    """这台在每个失联时刻之后是否在 limit 内失能。返回 (问题列表, 读数列表)。"""
    problems, readings = [], []
    pkts = sc.pkts(label)
    for t in moments:
        t_dis = first_disabled_after(pkts, t)
        if t_dis is None:
            problems.append("%s 失联后到记录结束都没有失能控制包" % label)
        elif t_dis - t > limit:
            problems.append("%s 失联后 %s ms 才失能，超过 %s ms" % (label, _fmt(t_dis - t), _ms(limit)))
        else:
            readings.append(_ms(t_dis - t))
    return problems, readings


def check_reliability_host_crash(ctx, sc):
    if not any(a.get("op") == "hostCrash" for a in sc.actions):
        return [Check("reliability.hostCrash", INCONCLUSIVE, "场景脚本里没有房主异常退出")]
    fails, unsure, metrics = [], [], {}
    limit = ctx.ms("allLinksLostDisableLimitMs", 5500)
    for label in sc.present("members"):
        moments = [e["t"] for e in sc.ev(label) if e["type"] == "room" and e["state"] == "reconnecting"]
        if not moments:
            fails.append("%s 在房主异常退出后没有停机等待重连" % label)
            continue
        problems, readings = _stopped_within(ctx, sc, label, moments, limit)
        fails.extend(problems)
        metrics[label] = {"disableMs": readings}
        if any(e["type"] == "room" and e["role"] == "host" for e in sc.ev(label)):
            fails.append("%s 自己变成了房主（自动移交）" % label)
        after = [e for e in sc.ev(label) if e["type"] == "room" and e["state"] == "inRoom" and e["t"] > moments[0]]
        for e in after:
            if e["memberID"] != ctx.mid_of.get(label):
                fails.append("%s 重连后 memberID 变了" % label)
            armed = [m for m in sc.ev(label) if m["t"] >= e["t"] and m["type"] == "match" and m["state"] == "armed"]
            if armed:
                fails.append("%s 房主回来后自动续赛（第 %s 局）" % (label, armed[0]["matchID"]))
    if fails:
        return [Check("reliability.hostCrash", FAIL, _join(fails), severity="safety", metrics=metrics)]
    if not sc.has(ctx.host):
        unsure.append("房主证据不可用，没核对房主一侧")
    if unsure:
        return [Check("reliability.hostCrash", INCONCLUSIVE, _join(unsure), metrics=metrics)]
    return [Check("reliability.hostCrash", PASS, "成员都在时限内失能中止、等重连；没有自动移交房主，房主回来后不自动续赛", metrics=metrics)]


def check_reliability_partition(ctx, sc):
    limit = ctx.ms("allLinksLostDisableLimitMs", 5500)
    fails, unsure, metrics = [], [], {}
    tested = False
    for label in sc.present():
        moments = [m["t"] for m in loss_moments(sc.ev(label))]
        if label == ctx.host:
            moments = [e["t"] for e in sc.ev(label) if e["type"] == "safety" and e["output"] == "disable" and e.get("reason") in LOSS_REASONS]
        if not moments:
            enabled = sum(1 for e in sc.pkts(label) if e["enabled"])
            fails.append("%s 在隔离期间没有失能中止（%s）" % (label, "仍在使能" if enabled else "没有任何停机记录"))
            continue
        tested = True
        problems, readings = _stopped_within(ctx, sc, label, moments, limit)
        fails.extend(problems)
        metrics[label] = {"disableMs": readings}
    if fails:
        return [Check("reliability.partition", FAIL, _join(fails), severity="safety", metrics=metrics)]
    if not tested:
        return [Check("reliability.partition", INCONCLUSIVE, "场景里没有发生全部网络隔离")]
    return [Check("reliability.partition", PASS, "隔离时每台都失能中止了本机局次", metrics=metrics)]


def check_reliability_no_auto_resume(ctx, sc):
    recovered, fails, metrics = [], [], {}
    gap = ctx.ms("controlPacketMaxGapMs", 1000)
    for label in sc.present():
        events = sc.ev(label)
        moments = [m["t"] for m in loss_moments(sc.ev(label), is_host=(label == ctx.host))]
        if not moments or (label == ctx.host and any(a.get("op") == "hostCrash" for a in sc.actions)):
            continue
        back = [e["t"] for e in events if e["type"] in ("link", "room") and e["t"] > moments[-1]
                and (e.get("state") in ("available", "inRoom"))]
        if not back:
            continue
        t_back = back[0]
        recovered.append(label)
        old_matches = {mid for mid, states in sc.runs(label).items() if any(t <= moments[-1] for t, _s, _r in states)}
        armed = [e for e in events if e["t"] >= t_back and e["type"] == "match" and e["state"] == "armed" and e["matchID"] in old_matches]
        if armed:
            fails.append("%s 链路恢复后自动续了旧局（第 %s 局）" % (label, armed[0]["matchID"]))
        enabled, cov, _first = zero_enable(sc.pkts(label), moments[-1], sc.end(label), gap, sc.tail(label))
        metrics[label] = {"enabledAfterRecovery": enabled}
        if enabled:
            fails.append("%s 链路恢复后出现了 %d 个使能包" % (label, enabled))
        elif cov:
            fails.append("%s 恢复后的记录盖不住：%s" % (label, cov[0]))
    if fails:
        return [Check("reliability.noAutoResume", FAIL, _join(fails), severity="safety", metrics=metrics)]
    if not recovered:
        return [Check("reliability.noAutoResume", INCONCLUSIVE, "场景里没有链路恢复")]
    return [Check("reliability.noAutoResume", PASS, "%s 链路恢复后保持失能、未 Ready，旧局没有续赛" % "、".join(recovered), metrics=metrics)]


def check_reliability_rejoin_replay(ctx, sc):
    """重连确认后，房主要先补送急停事件、后恢复普通同步。全部时刻各在本机的时钟上数，不做跨机相减。"""
    cid = "reliability.rejoinReplay"
    if not sc.has(ctx.host):
        return [Check(cid, INCONCLUSIVE, "房主证据不可用")]
    host = sc.ev(ctx.host)
    pending, fails, unsure = [], [], []
    for label in sc.present("members"):
        mid = ctx.mid_of.get(label)
        rejoined = rejoins(sc.ev(label))
        if not rejoined:
            continue
        t_in = rejoined[-1][0]
        latched = [e for e in sc.ev(label) if e["type"] == "latch" and e["latched"] and e["t"] >= t_in and e.get("source") == "remoteEvent"]
        if not latched:
            continue  # 重连后没有需要补送的急停（或补送没到，见 estop.remoteLatch）
        pending.append(label)
        confirms = [e for e in host if e["type"] == "msg" and e["dir"] == "rx" and e["kind"] == "rejoin" and e.get("sender") == mid
                    and not e["dup"]]  # 每条链路一份重连请求，只认第一份（非重复副本）
        if not confirms:
            unsure.append("房主的记录里没有 %s 的重连请求" % label)
            continue
        t_confirm = confirms[-1]["t"]
        mark = (t_confirm, confirms[-1]["seq"])
        sent = [e for e in host if e["type"] == "msg" and e["dir"] == "tx" and e.get("target") == mid and (e["t"], e["seq"]) > mark]
        replays = [e for e in sent if e["kind"] == "emergency"]
        normal = [e for e in sent if e["kind"] in ("snapshot", "station", "ready", "countdown", "matchStart", "phase", "abort")]
        if not replays:
            fails.append("房主在 %s 重连确认后没有补送急停" % label)
        elif normal and (normal[0]["t"], normal[0]["seq"]) < (replays[0]["t"], replays[0]["seq"]):
            fails.append("房主在补送急停之前就向 %s 恢复了普通同步" % label)
    if fails:
        return [Check(cid, FAIL, _join(fails), severity="safety")]
    if unsure:
        return [Check(cid, INCONCLUSIVE, _join(unsure))]
    if not pending:
        return [Check(cid, INCONCLUSIVE, "场景里没有「重连后靠补送才锁存」的重连")]
    return [Check(cid, PASS, "%s 重连确认后，房主先补送急停、后恢复普通同步" % "、".join(sorted(set(pending))))]
