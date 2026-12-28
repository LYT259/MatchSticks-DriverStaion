import Foundation
import DSCore

// P2 故障脚本执行器：每个步骤只驱动目标节点的真实 MatchRoomMultilinkAggregator。
// 网络队列（延迟/丢包/乱序/重复/单向阻断）由执行器按步骤参数模拟，真实生产代码只负责汇聚器与链路注册表。
// 每个步骤同时核对显式 expect 谓词与跨步骤 ADR-0031 不变量，任何一项不满足则该步 ok=false。

struct P2NetPacket {
    var id: UInt64
    var bytes: [UInt8]
    var sender: UInt32
    var receiver: UInt32
    var kindRaw: UInt8
    var outboundID: UInt64
    var sendSimUs: UInt64
    var dueSimUs: UInt64
}

struct P2ReplayInfo {
    var remaining: Int = -1
    var pending: Int = -1
    var requiresRestart: Bool = false
    var isComplete: Bool = false
    var hasCursor: Bool = false

    var dict: [String: Any] {
        [
            "remaining": remaining, "pending": pending, "requiresRestart": requiresRestart,
            "complete": isComplete, "hasCursor": hasCursor,
        ]
    }
}

func p2MsgKeyStr(_ k: MatchRoomMultilinkProtocol.MessageKey) -> String {
    "\(k.roomID.rawValue):\(k.senderID.rawValue):\(P1IndHex.hex(k.membershipID.bytes)):\(k.attachmentID):\(k.messageID)"
}

func p2TimeStr(_ t: TimeInterval?) -> String {
    guard let t, t.isFinite else { return "-" }
    return String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), t)
}

struct P2Executor {
    static let supportedOps: Set<String> = [
        "addPeer", "removePeer", "registerLink", "removeLink", "updateState", "makeStateTry",
        "sendMsg", "makeHB", "sendEmergency", "sendForeignEmergency",
        "poll", "completeNext", "completeAllOpen", "failNext",
        "prepareRejoin", "cancelRejoin", "makeRejoinSend", "preparePeerRejoin", "acceptRejoin", "ackReady",
        "injectWire", "replayHB", "deliverDue", "deliverAll", "deliverOnLink",
        "dropInFlight", "netPolicy", "incidentReplay",
    ]

    var plan: P2Plan
    var nodes: [UInt32: MatchRoomMultilinkAggregator] = [:]
    var net: [P2NetPacket] = []
    var nextPacketID: UInt64 = 1
    var netLossPct: UInt64 = 0
    var netMinDelayUs: UInt64 = 0
    var netMaxDelayUs: UInt64 = 0
    var netDupExtra: UInt64 = 0
    var netReorder = false
    var blockedPairs: Set<String> = []

    var openOutbounds: [UInt32: [UInt64: MatchRoomMultilinkPath.Outbound]] = [:]
    var hbWireLogByNode: [UInt32: [[UInt8]]] = [:]
    var seenHBWireHex: [UInt32: Set<String>] = [:]
    var lastReplayCursor: [String: MatchRoomMultilinkProtocol.Incident] = [:]

    var prng: P1IndPRNG
    var faults: [String: Int] = [:]
    var acceptedKeys: [UInt32: Set<MatchRoomMultilinkProtocol.MessageKey>] = [:]
    var emergencySeen: [UInt32: Set<String>] = [:]
    var deliveredEmergencies: [UInt32: Set<String>] = [:]
    var wasTerminated: [UInt32: Bool] = [:]
    var needsReadyAck: [UInt32: Bool] = [:]
    var lastStepSimUs: UInt64 = 0

    init(plan: P2Plan) {
        self.plan = plan
        self.prng = P1IndPRNG(seed: plan.seed ^ 0xA2B2_C3D4_E5F6_0001)
        for cfg in plan.nodes {
            nodes[cfg.member] = MatchRoomMultilinkAggregator(
                roomID: MatchRoomID(rawValue: plan.roomID),
                localMemberID: MatchRoomMemberID(rawValue: cfg.member),
                localMembershipID: cfg.membershipID(),
                localAttachmentID: cfg.initialAttachment,
                timings: plan.timings, queueLimits: plan.queueLimits, dedupWindow: plan.dedupWindow)
        }
    }

    private mutating func bump(_ key: String, _ n: Int = 1) {
        faults[key, default: 0] += n
    }

    private func localNow(_ node: UInt32, _ simUs: UInt64) -> TimeInterval {
        if let cfg = plan.nodes.first(where: { $0.member == node }) { return cfg.localNow(simUs) }
        return Double(simUs) / 1_000_000.0
    }

    private func makeLID(_ member: UInt32, _ kindRaw: UInt8, _ inst: UInt64) -> MatchRoomMultilinkPath.LinkID {
        MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: member),
                                      kind: P2MKind(rawValue: kindRaw) ?? .ethernet, instanceID: inst)
    }

    private func makeOnlySet(_ node: UInt32, peer: UInt32, mask: UInt8) -> Set<MatchRoomMultilinkPath.LinkID>? {
        if mask == 0xFF { return nil }
        if mask == 0 { return Set() }
        let avail = nodes[node]!.availableLinks(for: MatchRoomMemberID(rawValue: peer))
        return Set(avail.filter { Int(mask) & (1 << Int($0.kind.rawValue)) != 0 })
    }

    private func parseLinkSpec(_ text: String, memberID: UInt32) -> Set<MatchRoomMultilinkPath.LinkID> {
        var out: Set<MatchRoomMultilinkPath.LinkID> = []
        for item in text.split(separator: ";") {
            let kv = item.split(separator: ":")
            if kv.count == 2, let kr = UInt8(kv[0]), let inst = UInt64(kv[1]), let kind = P2MKind(rawValue: kr) {
                out.insert(MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: memberID),
                                                        kind: kind, instanceID: inst))
            }
        }
        return out
    }

    private func isBlocked(from s: UInt32, to r: UInt32) -> Bool {
        blockedPairs.contains("\(s)->\(r)") || blockedPairs.contains("*->\(r)") || blockedPairs.contains("\(s)->*")
    }

    private mutating func recordIncomingEmergency(_ bytes: [UInt8], to node: UInt32) {
        if case .emergency(let inc)? = P1RWire.decode(bytes) {
            deliveredEmergencies[node, default: []].insert(p2RefIncidentID(inc))
        }
    }

    private mutating func recordOutbounds(from effects: [MatchRoomMultilinkEffect], node: UInt32,
                                          simUs: UInt64, argB: UInt64, isSendLike: Bool) {
        if effects.isEmpty || nodes[node] == nil { return }
        let autoComplete = isSendLike ? (argB & 1) != 0 : false
        let intoNet = isSendLike ? (argB & 2) == 0 : true
        let now = localNow(node, simUs)
        var completedIDs: [UInt64] = []
        for e in effects {
            guard case .enqueue(let o) = e else { continue }
            if let ref = P1RWire.decode(Array(o.encoded)), case .ordinary(let m) = ref, m.kindRaw == 5 {
                let hex = P1IndHex.hex(Array(o.encoded))
                if !(seenHBWireHex[node]?.contains(hex) ?? false) {
                    seenHBWireHex[node, default: []].insert(hex)
                    hbWireLogByNode[node, default: []].append(Array(o.encoded))
                }
            }
            if intoNet {
                if isBlocked(from: node, to: o.link.memberID.rawValue) {
                    bump("blockedDropped")
                    bump("droppedInFlight")
                } else {
                    let copies = Int(Swift.min(netDupExtra, 4)) + 1
                    for _ in 0..<copies {
                        if netLossPct > 0, prng.int(0, 100) < Int(netLossPct) {
                            bump("netLossDropped")
                            bump("droppedInFlight")
                            continue
                        }
                        let span = netMaxDelayUs > netMinDelayUs ? netMaxDelayUs - netMinDelayUs : 0
                        let extra: UInt64 = span > 0 ? UInt64(prng.int(0, Int(Swift.min(span, 10_000_000)) + 1)) : 0
                        let delay = netMinDelayUs &+ extra
                        net.append(P2NetPacket(id: nextPacketID, bytes: Array(o.encoded), sender: node,
                                               receiver: o.link.memberID.rawValue, kindRaw: o.link.kind.rawValue,
                                               outboundID: o.id, sendSimUs: simUs, dueSimUs: simUs &+ delay))
                        nextPacketID &+= 1
                    }
                }
            }
            if autoComplete {
                completedIDs.append(o.id)
            } else {
                openOutbounds[node, default: [:]][o.id] = o
            }
        }
        if !completedIDs.isEmpty {
            for id in completedIDs { nodes[node]!.completeOutbound(id, at: now) }
            bump("completeOutbound", completedIDs.count)
        }
    }

    private mutating func pruneOpenOutbounds(_ node: UInt32) {
        guard let agg = nodes[node], var dict = openOutbounds[node], !dict.isEmpty else { return }
        var active: Set<String> = []
        for m in 1...6 {
            for snap in agg.pathSnapshots(for: MatchRoomMemberID(rawValue: UInt32(m)))
            where snap.state == .available || snap.state == .protocolConflict {
                active.insert(p2LinkKey(snap.link))
            }
        }
        dict = dict.filter { active.contains(p2LinkKey($0.value.link)) }
        openOutbounds[node] = dict
    }

    private func deliveryLinkOnReceiver(agg: MatchRoomMultilinkAggregator, sender: UInt32,
                                        preferKindRaw: UInt8, fallbackInst: UInt64, forceRaw: Bool) -> MatchRoomMultilinkPath.LinkID {
        let senderID = MatchRoomMemberID(rawValue: sender)
        let avail = agg.availableLinks(for: senderID)
        if preferKindRaw != 255, let kind = P2MKind(rawValue: preferKindRaw) {
            if let found = avail.first(where: { $0.kind == kind }) { return found }
            if forceRaw { return MatchRoomMultilinkPath.LinkID(memberID: senderID, kind: kind, instanceID: fallbackInst) }
        }
        if let first = avail.first { return first }
        return MatchRoomMultilinkPath.LinkID(memberID: senderID, kind: .ethernet, instanceID: 999_999)
    }

    private func tagCount(_ tag: String, in effects: [MatchRoomMultilinkEffect]) -> Int? {
        switch tag {
        case "accepted":
            return effects.filter { if case .accepted = $0 { return true }; return false }.count
        case "acceptedHB":
            return effects.filter {
                if case .accepted(let m) = $0 { return m.kind == .heartbeat }; return false
            }.count
        case "duplicate":
            return effects.filter { if case .duplicate = $0 { return true }; return false }.count
        case "late":
            return effects.filter { if case .late = $0 { return true }; return false }.count
        case "rejected":
            return effects.filter { if case .rejected = $0 { return true }; return false }.count
        case "heartbeatIgnored":
            return effects.filter { if case .heartbeatIgnored = $0 { return true }; return false }.count
        case "emergency":
            return effects.filter { if case .emergency = $0 { return true }; return false }.count
        case "clearReady":
            return effects.filter { if case .clearReady = $0 { return true }; return false }.count
        case "localDisableAndAbort":
            return effects.filter { if case .localDisableAndAbort = $0 { return true }; return false }.count
        case "peerOffline":
            return effects.filter { if case .peerOffline = $0 { return true }; return false }.count
        case "roomTerminated":
            return effects.filter { if case .roomTerminated = $0 { return true }; return false }.count
        case "removePeerFromMatch":
            return effects.filter { if case .removePeerFromMatch = $0 { return true }; return false }.count
        case "requestSnapshot":
            return effects.filter { if case .requestSnapshot = $0 { return true }; return false }.count
        case "linkDown":
            return effects.filter { if case .linkDown = $0 { return true }; return false }.count
        case "enqueue":
            return effects.filter { if case .enqueue = $0 { return true }; return false }.count
        default:
            break
        }
        if tag.hasPrefix("rej:") {
            let r = String(tag.dropFirst("rej:".count))
            return effects.filter { if case .rejected(let reason) = $0 { return reason == r }; return false }.count
        }
        if tag.hasPrefix("late:") {
            let r = String(tag.dropFirst("late:".count))
            return effects.filter { if case .late(_, let reason) = $0 { return reason == r }; return false }.count
        }
        if tag.hasPrefix("linkDown:") {
            let r = String(tag.dropFirst("linkDown:".count))
            return effects.filter { if case .linkDown(_, let reason) = $0 { return reason == r }; return false }.count
        }
        if tag.hasPrefix("abort:") {
            let r = String(tag.dropFirst("abort:".count))
            return effects.filter { if case .localDisableAndAbort(_, let reason) = $0 { return reason.rawValue == r }; return false }.count
        }
        if tag.hasPrefix("offline:") {
            let r = String(tag.dropFirst("offline:".count))
            return effects.filter { if case .peerOffline(_, let reason) = $0 { return reason.rawValue == r }; return false }.count
        }
        if tag.hasPrefix("term:") {
            let r = String(tag.dropFirst("term:".count))
            return effects.filter { if case .roomTerminated(let reason) = $0 { return reason.rawValue == r }; return false }.count
        }
        if tag.hasPrefix("enqueueKind:") {
            guard let kr = UInt8(tag.dropFirst("enqueueKind:".count)) else { return nil }
            return effects.filter {
                if case .enqueue(let o) = $0 { return o.link.kind.rawValue == kr }; return false
            }.count
        }
        return nil
    }

    private func evalPred(_ pred: String, step: P2Step, effects: [MatchRoomMultilinkEffect],
                          boolResult: Bool, replayInfo: P2ReplayInfo?,
                          preLastPacket: [String: Double], preFresh: [UInt32: Double],
                          agg: MatchRoomMultilinkAggregator?) -> Bool? {
        _ = step
        switch pred {
        case "boolTrue": return boolResult
        case "boolFalse": return !boolResult
        case "roomAlive": return agg.map { $0.terminatedReason == nil }
        case "localReady": return agg.map { $0.localSnapshot.isReady }
        case "localNotReady": return agg.map { !$0.localSnapshot.isReady }
        case "localMatchNil": return agg.map { $0.localSnapshot.participatingMatchID == nil }
        case "localMatchNonNil": return agg.map { $0.localSnapshot.participatingMatchID != nil }
        case "freshUnchanged":
            guard let agg else { return nil }
            for m in 1...6 {
                let cur = agg.peerSnapshot(for: MatchRoomMemberID(rawValue: UInt32(m)))?.lastFreshPeerAt ?? -1
                if cur != (preFresh[UInt32(m)] ?? -1) { return false }
            }
            return true
        case "lastPacketUnchanged":
            guard let agg else { return nil }
            var nowMap: [String: Double] = [:]
            for m in 1...6 {
                for snap in agg.pathSnapshots(for: MatchRoomMemberID(rawValue: UInt32(m))) {
                    nowMap[p2LinkKey(snap.link)] = snap.lastPacketAt ?? -1
                }
            }
            return nowMap == preLastPacket
        case "replayComplete": return replayInfo?.isComplete
        case "replayNotComplete": return replayInfo.map { !$0.isComplete }
        case "replayRestartFlag": return replayInfo?.requiresRestart
        case "replayNoRestartFlag": return replayInfo.map { !$0.requiresRestart }
        default: break
        }

        if pred.hasPrefix("roomTerm:") {
            guard let agg else { return nil }
            return agg.terminatedReason?.rawValue == String(pred.dropFirst("roomTerm:".count))
        }
        if pred.hasPrefix("localAtt:") {
            guard let agg, let v = UInt64(pred.dropFirst("localAtt:".count)) else { return nil }
            return agg.localAttachmentID == v
        }
        if pred.hasPrefix("effectCount:") {
            guard let n = Int(pred.dropFirst("effectCount:".count)) else { return nil }
            return effects.count == n
        }
        if pred.hasPrefix("replayRemaining:") {
            guard let v = Int(pred.dropFirst("replayRemaining:".count)), let info = replayInfo else { return nil }
            return info.remaining == v
        }
        if pred.hasPrefix("replayPending:") {
            guard let v = Int(pred.dropFirst("replayPending:".count)), let info = replayInfo else { return nil }
            return info.pending == v
        }
        if pred.hasPrefix("peerGone:") {
            guard let agg, let raw = UInt32(pred.dropFirst("peerGone:".count)) else { return nil }
            return agg.peerSnapshot(for: MatchRoomMemberID(rawValue: raw)) == nil
        }
        if pred.hasPrefix("peerAtt:") {
            guard let agg else { return nil }
            let parts = pred.dropFirst("peerAtt:".count).split(separator: ":")
            guard parts.count == 2, let m = UInt32(parts[0]), let att = UInt64(parts[1]) else { return nil }
            return agg.peerSnapshot(for: MatchRoomMemberID(rawValue: m))?.attachmentID == att
        }
        if pred.hasPrefix("peerPresence:") {
            guard let agg else { return nil }
            let parts = pred.dropFirst("peerPresence:".count).split(separator: ":")
            guard parts.count == 2, let m = UInt32(parts[0]) else { return nil }
            return agg.peerSnapshot(for: MatchRoomMemberID(rawValue: m))?.presence.rawValue == String(parts[1])
        }
        if pred.hasPrefix("avail:") {
            guard let agg else { return nil }
            let parts = pred.dropFirst("avail:".count).split(separator: ":")
            guard parts.count == 2, let m = UInt32(parts[0]), let n = Int(parts[1]) else { return nil }
            return agg.availableLinks(for: MatchRoomMemberID(rawValue: m)).count == n
        }
        if pred.hasPrefix("kindAvailable:") || pred.hasPrefix("kindUnavailable:") {
            guard let agg else { return nil }
            let isAvail = pred.hasPrefix("kindAvailable:")
            let rest = pred.dropFirst(isAvail ? "kindAvailable:".count : "kindUnavailable:".count)
            let parts = rest.split(separator: ":")
            guard parts.count == 2, let m = UInt32(parts[0]), let kr = UInt8(parts[1]) else { return nil }
            let found = agg.availableLinks(for: MatchRoomMemberID(rawValue: m)).contains { $0.kind.rawValue == kr }
            return isAvail ? found : !found
        }
        if pred.hasPrefix("has:") {
            return tagCount(String(pred.dropFirst("has:".count)), in: effects).map { $0 >= 1 }
        }
        if pred.hasPrefix("no:") {
            return tagCount(String(pred.dropFirst("no:".count)), in: effects).map { $0 == 0 }
        }
        if pred.hasPrefix("count:") {
            let rest = pred.dropFirst("count:".count)
            guard let idx = rest.lastIndex(of: ":"), let n = Int(rest[rest.index(after: idx)...]) else { return nil }
            return tagCount(String(rest[..<idx]), in: effects).map { $0 == n }
        }
        // 裸 tag 形式（rej:...、late:...、linkDown:...、term:...、abort:...、offline:...、enqueueKind:... 等）
        if let c = tagCount(pred, in: effects) { return c >= 1 }
        return nil
    }

    private mutating func updateFaultCounters(_ effects: [MatchRoomMultilinkEffect]) {
        for e in effects {
            switch e {
            case .accepted:
                bump("accepted")
            case .heartbeatIgnored(_, let v):
                bump("heartbeatIgnored")
                bump("hbIgnored." + p2HbVerdictName(v))
            case .duplicate:
                bump("duplicate")
            case .late(_, let reason):
                bump("late")
                bump("late." + reason)
            case .rejected(let reason):
                bump("rejected")
                bump("rej." + reason)
            case .emergency:
                bump("emergency")
            case .clearReady:
                bump("clearReady")
            case .localDisableAndAbort(_, let r):
                bump("localDisableAndAbort")
                bump("abort." + r.rawValue)
            case .peerOffline(_, let r):
                bump("peerOffline")
                bump("peerOffline." + r.rawValue)
            case .roomTerminated(let r):
                bump("roomTerminated")
                bump("term." + r.rawValue)
            case .removePeerFromMatch:
                bump("removePeerFromMatch")
            case .requestSnapshot:
                bump("requestSnapshot")
            case .linkDown(_, let reason):
                bump("linkDown")
                bump("linkDown." + reason)
            case .enqueue:
                bump("enqueue")
            }
        }
    }

    private func snapshotStrings() -> (nodesStr: [String], peersStr: [String], linksStr: [String]) {
        var ns: [String] = []
        var ps: [String] = []
        var ls: [String] = []
        for cfg in plan.nodes.sorted(by: { $0.member < $1.member }) {
            guard let agg = nodes[cfg.member] else { continue }
            let s = agg.localSnapshot
            let stRaw = s.station.map { String($0.rawValue) } ?? "-"
            let partRaw = s.participatingMatchID.map { String($0.rawValue) } ?? "-"
            let termRaw = agg.terminatedReason?.rawValue ?? "-"
            ns.append("n=\(cfg.member),att=\(agg.localAttachmentID),nextMid=\(agg.nextOutgoingMessageID),pres=\(s.presence.rawValue),rdy=\(s.isReady ? 1 : 0),st=\(stRaw),part=\(partRaw),rev=\(s.revision),fp=\(s.stateFingerprint),term=\(termRaw),fresh=\(p2TimeStr(s.lastFreshPeerAt)),state=\(p2TimeStr(s.lastStateAt))")
            for m in 1...6 where UInt32(m) != cfg.member {
                let mid = MatchRoomMemberID(rawValue: UInt32(m))
                if let p = agg.peerSnapshot(for: mid) {
                    let pst = p.station.map { String($0.rawValue) } ?? "-"
                    let ppart = p.participatingMatchID.map { String($0.rawValue) } ?? "-"
                    ps.append("at\(cfg.member)->m=\(m),att=\(p.attachmentID),pres=\(p.presence.rawValue),rdy=\(p.isReady ? 1 : 0),st=\(pst),part=\(ppart),rev=\(p.revision),fp=\(p.stateFingerprint),fresh=\(p2TimeStr(p.lastFreshPeerAt)),state=\(p2TimeStr(p.lastStateAt)),seen=\(p.seenMessageCount)")
                }
            }
            var allLinks: [MatchRoomMultilinkPath.Snapshot] = []
            for m in 1...6 {
                allLinks.append(contentsOf: agg.pathSnapshots(for: MatchRoomMemberID(rawValue: UInt32(m))))
            }
            allLinks.sort { p2LinkKey($0.link) < p2LinkKey($1.link) }
            for l in allLinks {
                ls.append("at\(cfg.member):\(l.link.memberID.rawValue)/\(l.link.kind.rawValue)/\(l.link.instanceID)=\(l.state.rawValue),q=\(l.queuedFrames),qb=\(l.queuedBytes),lp=\(p2TimeStr(l.lastPacketAt))")
            }
        }
        return (ns, ps, ls)
    }

    mutating func runStep(_ step: P2Step, index: Int) -> (row: [String: Any], ok: Bool) {
        var effects: [MatchRoomMultilinkEffect] = []
        var boolResult = false
        var replayInfo: P2ReplayInfo? = nil
        var deliveryLines: [String] = []
        var checks: [String] = []

        var preLastPacket: [String: Double] = [:]
        var preFresh: [UInt32: Double] = [:]
        if let agg0 = nodes[step.node] {
            for m in 1...6 {
                let mid = MatchRoomMemberID(rawValue: UInt32(m))
                preFresh[UInt32(m)] = agg0.peerSnapshot(for: mid)?.lastFreshPeerAt ?? -1
                for snap in agg0.pathSnapshots(for: mid) {
                    preLastPacket[p2LinkKey(snap.link)] = snap.lastPacketAt ?? -1
                }
            }
        }
        if index > 0, step.simUs < lastStepSimUs {
            checks.append("invariant:simUs went backwards")
        }
        lastStepSimUs = step.simUs

        let peerID = MatchRoomMemberID(rawValue: step.peer)
        let targetNode = step.node
        let sendLikeOps: Set<String> = [
            "sendMsg", "makeHB", "sendEmergency", "makeRejoinSend", "acceptRejoin", "incidentReplay",
        ]

        if step.op == "netPolicy" {
            var kv: [String: String] = [:]
            for part in step.text.split(separator: ";") {
                let p = part.split(separator: "=", maxSplits: 1).map(String.init)
                if p.count == 2 { kv[p[0]] = p[1] }
            }
            if let v = kv["loss"].flatMap(UInt64.init) { netLossPct = Swift.min(v, 100) }
            if let v = kv["minD"].flatMap(UInt64.init) { netMinDelayUs = v }
            if let v = kv["maxD"].flatMap(UInt64.init) { netMaxDelayUs = v }
            if let r = kv["reorder"] { netReorder = (r == "1") }
            if let d = kv["dup"].flatMap(UInt64.init) { netDupExtra = Swift.min(d, 4) }
            if let bp = kv["blockPair"] {
                if bp == "0" || bp.isEmpty {
                    blockedPairs.removeAll()
                } else {
                    for token in bp.split(separator: "+") {
                        let pair = String(token).trimmingCharacters(in: .whitespaces)
                        if pair.contains("->") { blockedPairs.insert(pair) }
                    }
                }
            }
            boolResult = true
        } else if step.op == "dropInFlight" {
            let nodeFilter = step.node
            let peerFilter = step.peer
            let mask = step.onlyMask
            let before = net.count
            net.removeAll { pkt in
                let nodeOK = nodeFilter == 0 || pkt.receiver == nodeFilter
                let peerOK = peerFilter == 0 || pkt.sender == peerFilter
                let kindOK = mask == 0xFF || (Int(mask) & (1 << Int(pkt.kindRaw))) != 0
                return nodeOK && peerOK && kindOK
            }
            let dropped = before - net.count
            bump("droppedInFlight", dropped)
            boolResult = true
        } else if nodes[targetNode] != nil {
            switch step.op {
            case "addPeer":
                guard let pcfg = plan.nodes.first(where: { $0.member == step.peer }),
                      let mid = MatchRoomMultilinkProtocol.MembershipID(bytes: pcfg.membership) else {
                    boolResult = false
                    checks.append("missingPeerConfig:\(step.peer)")
                    break
                }
                let att = step.instanceID == 0 ? pcfg.initialAttachment : step.instanceID
                boolResult = nodes[targetNode]!.addPeer(
                    memberID: peerID, membershipID: mid,
                    attachmentID: att, at: localNow(targetNode, step.simUs))
            case "removePeer":
                boolResult = nodes[targetNode]!.removePeer(memberID: peerID)
            case "registerLink":
                let lid = MatchRoomMultilinkPath.LinkID(memberID: peerID,
                    kind: P2MKind(rawValue: step.linkKindRaw) ?? .ethernet, instanceID: step.instanceID)
                boolResult = nodes[targetNode]!.registerLink(lid, at: localNow(targetNode, step.simUs))
            case "removeLink":
                let lid = MatchRoomMultilinkPath.LinkID(memberID: peerID,
                    kind: P2MKind(rawValue: step.linkKindRaw) ?? .ethernet, instanceID: step.instanceID)
                nodes[targetNode]!.removeLink(lid, at: localNow(targetNode, step.simUs))
                boolResult = !nodes[targetNode]!.availableLinks(for: peerID).contains(lid)
            case "updateState":
                if let st = p2ParseStateSpec(step.text) {
                    boolResult = nodes[targetNode]!.updateAuthoritativeState(st, at: localNow(targetNode, step.simUs))
                } else {
                    boolResult = false
                    checks.append("badStateSpec")
                }
            case "makeStateTry":
                let kind = MatchRoomMultilinkProtocol.MessageKind(rawValue: step.msgKindRaw) ?? .snapshot
                let msg = nodes[targetNode]!.makeStateMessage(kind)
                boolResult = msg != nil
            case "sendMsg":
                let kind = MatchRoomMultilinkProtocol.MessageKind(rawValue: step.msgKindRaw) ?? .ready
                let isMember = targetNode != 1
                var msg: MatchRoomMultilinkProtocol.Message? = nil
                if isMember {
                    switch kind {
                    case .ready:
                        msg = nodes[targetNode]!.makeMessage(kind, body: .readyRequest(step.argA == 1))
                    case .safetyState:
                        let rep = MatchRoomMultilinkProtocol.SafetyReport(
                            robotConnection: .connected, robotLinkKind: .ethernet, emergency: .notLatched)
                        msg = nodes[targetNode]!.makeMessage(kind, body: .safetyReport(rep))
                    default:
                        let n = Int(Swift.min(step.argA, 900))
                        msg = nodes[targetNode]!.makeMessage(kind, body: .data(Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &+ Int(targetNode)) })))
                    }
                } else {
                    switch kind {
                    case .log, .diagnostic:
                        let n = Int(Swift.min(step.argA, 900))
                        msg = nodes[targetNode]!.makeMessage(kind, body: .data(Data((0..<n).map { UInt8(truncatingIfNeeded: $0) })))
                    default:
                        msg = nodes[targetNode]!.makeStateMessage(kind)
                    }
                }
                guard let m = msg else {
                    boolResult = false
                    effects = []
                    break
                }
                let onlySet = makeOnlySet(targetNode, peer: step.peer, mask: step.onlyMask)
                effects = nodes[targetNode]!.send(.ordinary(m), to: peerID, only: onlySet, at: localNow(targetNode, step.simUs))
                boolResult = effects.contains { if case .enqueue = $0 { return true }; return false }
                if let allowed = onlySet {
                    for e in effects {
                        if case .enqueue(let o) = e, !allowed.contains(o.link) {
                            checks.append("invariant:sendMsg enqueued outside only set")
                        }
                    }
                }
            case "makeHB":
                let msg = nodes[targetNode]!.makeHeartbeat(to: peerID, at: localNow(targetNode, step.simUs))
                if let m = msg {
                    effects = nodes[targetNode]!.send(.ordinary(m), to: peerID, at: localNow(targetNode, step.simUs))
                    boolResult = true
                } else {
                    effects = []
                    boolResult = false
                }
            case "sendEmergency":
                let inc = MatchRoomMultilinkProtocol.Incident(
                    roomID: MatchRoomID(rawValue: plan.roomID),
                    originMemberID: MatchRoomMemberID(rawValue: targetNode),
                    originMembershipID: nodes[targetNode]!.localMembershipID,
                    incidentSequence: step.argA)
                deliveredEmergencies[targetNode, default: []].insert(p2IncidentID(inc))
                let onlySet = makeOnlySet(targetNode, peer: step.peer, mask: step.onlyMask)
                effects = nodes[targetNode]!.send(.emergency(inc), to: peerID, only: onlySet, at: localNow(targetNode, step.simUs))
                boolResult = effects.contains { if case .enqueue = $0 { return true }; return false }
            case "sendForeignEmergency":
                let inc = MatchRoomMultilinkProtocol.Incident(
                    roomID: MatchRoomID(rawValue: plan.roomID),
                    originMemberID: MatchRoomMemberID(rawValue: UInt32(truncatingIfNeeded: step.argA)),
                    originMembershipID: nodes[targetNode]!.localMembershipID,
                    incidentSequence: step.argA &+ 1)
                deliveredEmergencies[targetNode, default: []].insert(p2IncidentID(inc))
                effects = nodes[targetNode]!.send(.emergency(inc), to: peerID, at: localNow(targetNode, step.simUs))
                boolResult = effects.contains { if case .enqueue = $0 { return true }; return false }
            case "poll":
                effects = nodes[targetNode]!.poll(at: localNow(targetNode, step.simUs))
                boolResult = true
            case "completeNext":
                let candidates = (openOutbounds[targetNode] ?? [:]).values.filter {
                    step.peer == 0 || $0.link.memberID == peerID
                }.sorted { $0.id < $1.id }
                if let pick = step.argA != 0 ? candidates.first(where: { $0.id == step.argA }) : candidates.first {
                    nodes[targetNode]!.completeOutbound(pick.id, at: localNow(targetNode, step.simUs))
                    openOutbounds[targetNode]?.removeValue(forKey: pick.id)
                    boolResult = true
                    bump("completeOutbound")
                } else {
                    boolResult = false
                }
            case "completeAllOpen":
                let ids = (openOutbounds[targetNode] ?? [:]).values.filter {
                    step.peer == 0 || $0.link.memberID == peerID
                }.map(\.id).sorted()
                for id in ids {
                    nodes[targetNode]!.completeOutbound(id, at: localNow(targetNode, step.simUs))
                    openOutbounds[targetNode]?.removeValue(forKey: id)
                }
                bump("completeOutbound", ids.count)
                boolResult = true
            case "failNext":
                let candidates = (openOutbounds[targetNode] ?? [:]).values.filter {
                    step.peer == 0 || $0.link.memberID == peerID
                }.sorted { $0.id < $1.id }
                if let pick = candidates.first {
                    let reason = step.text.isEmpty ? "writeFailed" : step.text
                    effects = nodes[targetNode]!.failOutbound(pick.id, at: localNow(targetNode, step.simUs), reason: reason)
                    openOutbounds[targetNode]?.removeValue(forKey: pick.id)
                    boolResult = !effects.isEmpty
                    bump("failOutbound")
                } else {
                    boolResult = false
                }
            case "prepareRejoin":
                effects = nodes[targetNode]!.prepareRejoin(attachmentID: step.instanceID)
                boolResult = !effects.contains { if case .rejected = $0 { return true }; return false }
            case "cancelRejoin":
                nodes[targetNode]!.cancelRejoin()
                boolResult = true
            case "makeRejoinSend":
                let code = MatchRoomCode(step.text) ?? MatchRoomCode("123456")!
                let msg = nodes[targetNode]!.makeRejoin(roomCode: code, displayName: "P2Rejoin\(targetNode)")
                if let m = msg {
                    let dest = step.peer == 0 ? MatchRoomMemberID.host : peerID
                    let onlySet = makeOnlySet(targetNode, peer: dest.rawValue, mask: step.onlyMask)
                    effects = nodes[targetNode]!.send(.ordinary(m), to: dest, only: onlySet, at: localNow(targetNode, step.simUs))
                } else {
                    effects = []
                }
                boolResult = !effects.isEmpty && effects.contains { if case .enqueue = $0 { return true }; return false }
            case "preparePeerRejoin":
                guard let pcfg = plan.nodes.first(where: { $0.member == step.peer }) else {
                    boolResult = false; checks.append("missingPeerConfig"); break
                }
                let links = parseLinkSpec(step.text, memberID: step.peer)
                boolResult = nodes[targetNode]!.preparePeerRejoin(
                    memberID: peerID, membershipID: pcfg.membershipID(),
                    attachmentID: step.instanceID, links: links, at: localNow(targetNode, step.simUs))
            case "acceptRejoin":
                let allowed: Set<MatchRoomMultilinkPath.LinkID>
                if !step.text.isEmpty {
                    allowed = parseLinkSpec(step.text, memberID: step.peer)
                } else if step.onlyMask == 0xFF {
                    allowed = Set(nodes[targetNode]!.availableLinks(for: peerID))
                } else {
                    allowed = makeOnlySet(targetNode, peer: step.peer, mask: step.onlyMask) ?? Set()
                }
                guard let pcfg = plan.nodes.first(where: { $0.member == step.peer }) else {
                    boolResult = false; checks.append("missingPeerConfig"); break
                }
                effects = nodes[targetNode]!.acceptRejoin(
                    memberID: peerID, membershipID: pcfg.membershipID(),
                    attachmentID: step.instanceID, only: allowed, at: localNow(targetNode, step.simUs))
                boolResult = effects.contains { if case .enqueue = $0 { return true }; return false }
                for e in effects {
                    if case .enqueue(let o) = e, !allowed.contains(o.link) {
                        checks.append("invariant:joinAccept enqueued outside allowedLinks")
                    }
                }
            case "ackReady":
                boolResult = nodes[targetNode]!.acknowledgeLocalReady()
            case "injectWire":
                let bytes = P1IndHex.bytes(step.text)
                let lid = makeLID(step.peer, step.linkKindRaw, step.instanceID)
                recordIncomingEmergency(bytes, to: targetNode)
                let linkOK = nodes[targetNode]!.availableLinks(for: lid.memberID).contains(lid)
                let wasTerm = nodes[targetNode]!.terminatedReason != nil
                effects = nodes[targetNode]!.receive(Data(bytes), on: lid, at: localNow(targetNode, step.simUs))
                boolResult = effects.contains {
                    if case .accepted = $0 { return true }
                    if case .emergency = $0 { return true }
                    return false
                }
                bump("injectWire")
                if P1RWire.decode(bytes) == nil, linkOK, !wasTerm {
                    if effects != [.rejected("malformedFrame")] {
                        checks.append("invariant:invalid wire bytes not rejected as malformedFrame: \(effects.map { p2AggEffectString($0) })")
                    }
                }
            case "replayHB":
                let log = hbWireLogByNode[step.peer] ?? []
                guard !log.isEmpty else {
                    boolResult = false
                    checks.append("replayHB empty source log")
                    break
                }
                let idx = Int(step.argA) % log.count
                let bytes = log[idx]
                recordIncomingEmergency(bytes, to: targetNode)
                let lid: MatchRoomMultilinkPath.LinkID
                if step.linkKindRaw == 255 {
                    lid = deliveryLinkOnReceiver(agg: nodes[targetNode]!, sender: step.peer,
                                                 preferKindRaw: 255, fallbackInst: 1, forceRaw: false)
                } else {
                    lid = makeLID(step.peer, step.linkKindRaw, step.instanceID)
                }
                effects = nodes[targetNode]!.receive(Data(bytes), on: lid, at: localNow(targetNode, step.simUs))
                boolResult = !effects.isEmpty
                bump("replayHB")
            case "deliverDue", "deliverAll":
                let limit = step.argA == 0 ? Int.max : Int(Swift.min(step.argA, 1_000_000))
                let forceRaw = (step.argB & 2) != 0
                var selectedIndices: [Int] = []
                for (idx, pkt) in net.enumerated() where pkt.receiver == targetNode && (step.peer == 0 || pkt.sender == step.peer) {
                    if step.op == "deliverAll" || pkt.dueSimUs <= step.simUs {
                        selectedIndices.append(idx)
                    }
                }
                if netReorder && !selectedIndices.isEmpty {
                    // 确定性洗牌（仅重排选中下标的处理顺序，随后按原下标从后往前删除）
                    var order = selectedIndices
                    for i in stride(from: order.count - 1, through: 1, by: -1) where i > 0 {
                        let j = prng.int(0, i + 1)
                        order.swapAt(i, j)
                    }
                    selectedIndices = Array(order.prefix(limit))
                } else {
                    selectedIndices = Array(selectedIndices.prefix(limit))
                }
                let removalSet = Set(selectedIndices)
                // 投递顺序按选中顺序（shuffle 时为洗牌顺序）
                let deliveryOrder = selectedIndices
                for idx in deliveryOrder {
                    let pkt = net[idx]
                    let lid = deliveryLinkOnReceiver(agg: nodes[targetNode]!, sender: pkt.sender,
                                                     preferKindRaw: step.linkKindRaw, fallbackInst: step.instanceID,
                                                     forceRaw: forceRaw)
                    recordIncomingEmergency(pkt.bytes, to: targetNode)
                    let eff = nodes[targetNode]!.receive(Data(pkt.bytes), on: lid, at: localNow(targetNode, step.simUs))
                    let effStr = eff.map { p2AggEffectString($0) }
                    deliveryLines.append("from=\(pkt.sender),to=\(targetNode),pktKind=\(pkt.kindRaw),onLink=\(lid.kind.rawValue)/\(lid.instanceID),sendUs=\(pkt.sendSimUs),dueUs=\(pkt.dueSimUs),recvUs=\(step.simUs),wire=\(P1IndHex.hex(pkt.bytes)),eff=\(effStr.joined(separator: ";"))")
                    effects.append(contentsOf: eff)
                    bump("deliver")
                }
                net = net.enumerated().filter { !removalSet.contains($0.offset) }.map(\.element)
                boolResult = true
            case "deliverOnLink":
                let peek = (step.argB & 1) != 0
                let limit = step.argA == 0 ? Int.max : Int(Swift.min(step.argA, 1_000_000))
                var matches: [(offset: Int, pkt: P2NetPacket)] = []
                for (idx, pkt) in net.enumerated() where pkt.receiver == targetNode && (step.peer == 0 || pkt.sender == step.peer) {
                    matches.append((idx, pkt))
                }
                let chosen = Array(matches.prefix(limit))
                for item in chosen {
                    let pkt = item.pkt
                    let lid = makeLID(pkt.sender, step.linkKindRaw, step.instanceID)
                    recordIncomingEmergency(pkt.bytes, to: targetNode)
                    let eff = nodes[targetNode]!.receive(Data(pkt.bytes), on: lid, at: localNow(targetNode, step.simUs))
                    let effStr = eff.map { p2AggEffectString($0) }
                    deliveryLines.append("from=\(pkt.sender),to=\(targetNode),pktKind=\(pkt.kindRaw),onLink=\(lid.kind.rawValue)/\(lid.instanceID),sendUs=\(pkt.sendSimUs),dueUs=\(pkt.dueSimUs),recvUs=\(step.simUs),wire=\(P1IndHex.hex(pkt.bytes)),eff=\(effStr.joined(separator: ";"))")
                    effects.append(contentsOf: eff)
                    bump("deliver")
                }
                if !peek {
                    let offs = Set(chosen.map(\.offset))
                    net = net.enumerated().filter { !offs.contains($0.offset) }.map(\.element)
                }
                boolResult = true
            case "incidentReplay":
                let key = "\(targetNode):\(step.peer)"
                let cursor: MatchRoomMultilinkProtocol.Incident?
                switch step.instanceID {
                case 1: cursor = lastReplayCursor[key]
                case 2:
                    cursor = MatchRoomMultilinkProtocol.Incident(
                        roomID: MatchRoomID(rawValue: plan.roomID), originMemberID: .host,
                        originMembershipID: nodes[1]?.localMembershipID ?? plan.nodeConfig(1).membershipID(), incidentSequence: 999_999_999)
                default: cursor = nil
                }
                let batch = nodes[targetNode]!.incidentReplayBatch(to: peerID, after: cursor, at: localNow(targetNode, step.simUs))
                if let c = batch.cursor { lastReplayCursor[key] = c } else { lastReplayCursor.removeValue(forKey: key) }
                effects = batch.effects
                replayInfo = P2ReplayInfo(remaining: batch.remaining, pending: batch.pendingOutboundCount,
                                          requiresRestart: batch.requiresRestart, isComplete: batch.isComplete,
                                          hasCursor: batch.cursor != nil)
                boolResult = !effects.contains { if case .rejected = $0 { return true }; return false }
            default:
                checks.append("unknownOp:\(step.op)")
            }
        } else {
            checks.append("unknownNode:\(targetNode) for op \(step.op)")
        }

        recordOutbounds(from: effects, node: targetNode, simUs: step.simUs, argB: step.argB,
                        isSendLike: sendLikeOps.contains(step.op) && nodes[targetNode] != nil)
        pruneOpenOutbounds(targetNode)
        updateFaultCounters(effects)

        // 跨步骤与全局 ADR-0031 不变量
        if let agg = nodes[targetNode] {
            for e in effects {
                if case .accepted(let m) = e {
                    if acceptedKeys[targetNode]?.contains(m.key) == true {
                        checks.append("invariant:same MessageKey accepted twice on node \(targetNode): \(p2MsgKeyStr(m.key))")
                    }
                    acceptedKeys[targetNode, default: []].insert(m.key)
                }
                if case .emergency(let inc) = e {
                    let iid = p2IncidentID(inc)
                    if emergencySeen[targetNode]?.contains(iid) == true {
                        checks.append("invariant:duplicate emergency effect on node \(targetNode): \(iid)")
                    }
                    emergencySeen[targetNode, default: []].insert(iid)
                    if !(deliveredEmergencies[targetNode]?.contains(iid) ?? false) {
                        checks.append("invariant:emergency effect without delivered/originated incident provenance: \(iid)")
                    }
                    if inc.roomID.rawValue != plan.roomID || !inc.isWellFormed {
                        checks.append("invariant:malformed or wrong-room emergency effect")
                    }
                }
                if case .enqueue(let o) = e {
                    if o.link.memberID.rawValue == targetNode {
                        checks.append("invariant:node enqueued to itself")
                    }
                    if targetNode != 1 && o.link.memberID != .host {
                        checks.append("invariant:member node enqueued to non-host peer (star violation)")
                    }
                    guard case .success(let decoded) = MatchRoomMultilinkCodec.decode(o.encoded) else {
                        checks.append("invariant:outbound failed production decode")
                        continue
                    }
                    if (try? MatchRoomMultilinkCodec.encode(decoded)) != o.encoded {
                        checks.append("invariant:outbound canonical re-encode mismatch")
                    }
                    let criticalExpected: Bool
                    switch decoded {
                    case .ordinary(let m): criticalExpected = m.kind.isCritical
                    case .emergency: criticalExpected = true
                    }
                    if o.isCritical != criticalExpected {
                        checks.append("invariant:outbound isCritical flag mismatch")
                    }
                    if let rf = P1RWire.decode(Array(o.encoded)), let refProd = rf.toProd() {
                        if P1RFrame.fromProd(decoded) != rf || P1RWire.encode(rf) != Array(o.encoded) || refProd != decoded {
                            checks.append("invariant:outbound differs from independent P1 reference oracle")
                        }
                    } else {
                        checks.append("invariant:outbound rejected by independent P1 reference decoder")
                    }
                }
            }

            let nowTerm = agg.terminatedReason != nil
            if wasTerminated[targetNode] == true {
                if nowTerm == false {
                    checks.append("invariant:terminatedReason cleared after termination")
                }
                for e in effects {
                    if case .accepted = e { checks.append("invariant:accepted after roomTerminated") }
                    if case .emergency = e { checks.append("invariant:emergency after roomTerminated") }
                }
            }
            if nowTerm { wasTerminated[targetNode] = true }

            // Ready 不自动恢复
            var blockReady = needsReadyAck[targetNode] ?? false
            if step.op == "ackReady", boolResult {
                blockReady = false
            } else {
                if step.op == "prepareRejoin" || step.op == "cancelRejoin" { blockReady = true }
                for e in effects {
                    switch e {
                    case .localDisableAndAbort(let m, _) where m.rawValue == targetNode:
                        blockReady = true
                    case .clearReady(let m) where m.rawValue == targetNode:
                        blockReady = true
                    default:
                        break
                    }
                }
            }
            needsReadyAck[targetNode] = blockReady
            if blockReady, agg.localSnapshot.isReady {
                checks.append("invariant:local Ready auto-recovered without successful acknowledgeLocalReady")
            }

            // lastFreshPeerAt 只能因真实新鲜心跳/入房/重连确认推进
            for m in 1...6 {
                let rawM = UInt32(m)
                let mid = MatchRoomMemberID(rawValue: rawM)
                let prev = preFresh[rawM] ?? -1
                guard let snap = agg.peerSnapshot(for: mid) else { continue }
                let cur = snap.lastFreshPeerAt ?? -1
                if prev >= 0, cur >= 0, cur < prev {
                    checks.append("invariant:lastFreshPeerAt went backwards for peer \(rawM)")
                }
                if cur != prev {
                    var allowed = (step.op == "addPeer" && step.peer == rawM)
                        || (step.op == "acceptRejoin" && step.peer == rawM)
                    for e in effects {
                        if case .accepted(let msg) = e {
                            if msg.kind == .heartbeat, msg.key.senderID.rawValue == rawM { allowed = true }
                            if msg.kind == .joinAccept, targetNode != 1, rawM == 1 { allowed = true }
                        }
                        if case .rejected(let reason) = e, reason == "stateFingerprintMismatch" { allowed = true }
                    }
                    if !allowed {
                        checks.append("invariant:lastFreshPeerAt advanced without fresh heartbeat/joinAccept (peer \(rawM), prev \(prev), cur \(cur), op \(step.op))")
                    }
                }
            }
            // stateFingerprintMismatch 时 presence 必须不为 online
            for e in effects {
                if case .rejected(let r) = e, r == "stateFingerprintMismatch" {
                    let hasUnknown = (targetNode != 1 && agg.localSnapshot.presence == .unknown)
                        || agg.peerSnapshot(for: peerID)?.presence == .unknown
                        || (1...6).contains(where: { agg.peerSnapshot(for: MatchRoomMemberID(rawValue: UInt32($0)))?.presence == .unknown })
                    if !hasUnknown {
                        checks.append("invariant:stateFingerprintMismatch did not leave presence unknown")
                    }
                }
            }
        }

        for pred in step.expect.split(separator: ",").map(String.init) where !pred.isEmpty {
            if let res = evalPred(pred, step: step, effects: effects, boolResult: boolResult,
                                  replayInfo: replayInfo, preLastPacket: preLastPacket, preFresh: preFresh,
                                  agg: nodes[targetNode]) {
                if !res { checks.append("expectFailed:\(pred)") }
            } else {
                checks.append("unknownOrInvalidPred:\(pred)")
            }
        }

        let snaps = snapshotStrings()
        let stepOK = checks.isEmpty
        let row: [String: Any] = [
            "index": index,
            "stepHash": step.hashToken,
            "scenario": plan.catalogID,
            "op": step.op,
            "node": Int(step.node),
            "peer": Int(step.peer),
            "simUs": Int(step.simUs),
            "instanceID": Int(step.instanceID),
            "text": step.text,
            "expect": step.expect,
            "boolResult": boolResult,
            "effects": effects.map { p2AggEffectString($0) },
            "effectCount": effects.count,
            "deliveries": deliveryLines,
            "nodeSnapshots": snaps.nodesStr,
            "peerSnapshots": snaps.peersStr,
            "linkSnapshots": snaps.linksStr,
            "netPending": net.count,
            "replay": (replayInfo ?? P2ReplayInfo()).dict,
            "failedChecks": checks,
            "ok": stepOK,
        ]
        return (row, stepOK)
    }

    func faultTimeline() -> [[String: Any]] {
        let faultOps: Set<String> = [
            "removeLink", "registerLink", "dropInFlight", "netPolicy", "injectWire", "replayHB",
            "failNext", "prepareRejoin", "cancelRejoin", "preparePeerRejoin", "removePeer", "addPeer",
            "sendForeignEmergency", "completeNext",
        ]
        var out: [[String: Any]] = []
        for (i, s) in plan.steps.enumerated() where faultOps.contains(s.op) {
            out.append([
                "index": i, "simUs": Int(s.simUs), "op": s.op, "node": Int(s.node),
                "peer": Int(s.peer), "linkKindRaw": Int(s.linkKindRaw), "instanceID": Int(s.instanceID),
                "text": s.text, "expect": s.expect,
            ])
        }
        return out
    }
}
