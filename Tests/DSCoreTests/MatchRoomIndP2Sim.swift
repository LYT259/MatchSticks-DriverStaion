import Foundation
import DSCore

// Stage B-P2 故障仿真脚本、场景目录与执行器：直接驱动 beta 上合并的真实
// MatchRoomMultilinkAggregator 与 MatchRoomMultilinkPathRegistry。
// 计划由 (catalogID, seed) 纯函数生成；生成器只使用独立参考编码器 P1RWire 构造注入字节，
// 不调用生产 Aggregator/PathRegistry/Codec 预跑计划。每个节点使用各自固定时钟偏移的单调时钟，
// 时间参数全部是仿真注入值，不代表实测正式参数。

typealias P2MKind = MatchRoomMultilinkPath.Kind

func p2LinkKey(_ id: MatchRoomMultilinkPath.LinkID) -> String {
    "\(id.memberID.rawValue):\(id.kind.rawValue):\(id.instanceID)"
}

func p2LinkKindName(_ kind: P2MKind) -> String {
    switch kind {
    case .ethernet: return "eth"
    case .wifi: return "wifi"
    case .bluetooth: return "bt"
    }
}

func p2HbVerdictName(_ v: MatchRoomMultilinkProtocol.HeartbeatVerdict) -> String {
    switch v {
    case .fresh: return "fresh"
    case .missingProof: return "missingProof"
    case .unknownProof: return "unknownProof"
    case .expiredProof: return "expiredProof"
    case .futureProof: return "futureProof"
    case .duplicate: return "duplicate"
    case .stale: return "stale"
    case .wrongAttachment: return "wrongAttachment"
    case .invalid: return "invalid"
    }
}

func p2IncidentID(_ inc: MatchRoomMultilinkProtocol.Incident) -> String {
    "\(inc.roomID.rawValue):\(inc.originMemberID.rawValue):\(P1IndHex.hex(inc.originMembershipID.bytes)):\(inc.incidentSequence)"
}

func p2RefIncidentID(_ inc: P1RIncident) -> String {
    "\(inc.room):\(inc.originMember):\(P1IndHex.hex(inc.originMembership)):\(inc.sequence)"
}

struct P2NodeConfig: Hashable {
    var member: UInt32
    var membership: [UInt8]
    var initialAttachment: UInt64
    var clockOffsetUs: UInt64

    func membershipID() -> MatchRoomMultilinkProtocol.MembershipID {
        MatchRoomMultilinkProtocol.MembershipID(bytes: membership)!
    }

    func localNow(_ simUs: UInt64) -> TimeInterval {
        Double(simUs &+ clockOffsetUs) / 1_000_000.0
    }
}

struct P2Step: Hashable {
    var scenario: String
    var op: String
    var node: UInt32
    var peer: UInt32
    var simUs: UInt64
    var instanceID: UInt64
    var msgKindRaw: UInt8
    var linkKindRaw: UInt8
    var argA: UInt64
    var argB: UInt64
    var onlyMask: UInt8
    var text: String
    var expect: String

    var canonicalString: String {
        [scenario, op, String(node), String(peer), String(simUs), String(instanceID),
         String(msgKindRaw), String(linkKindRaw), String(argA), String(argB),
         String(onlyMask), text, expect].joined(separator: "|")
    }

    var hashToken: String {
        P1IndJSON.canonicalPlanDigest([canonicalString])
    }
}

struct P2Plan: Hashable {
    var catalogID: String
    var seed: UInt64
    var roomID: UInt64
    var nodes: [P2NodeConfig]
    var timings: MatchRoomMultilinkAggregator.Timings
    var queueLimits: MatchRoomMultilinkPath.Limits
    var dedupWindow: Int
    var steps: [P2Step]
    var requirements: [String: Int]

    func planTokens() -> [String] { steps.map { $0.hashToken } }

    func nodeConfig(_ m: UInt32) -> P2NodeConfig {
        nodes.first(where: { $0.member == m })!
    }
}

// 状态规范串："r:<rev>,m:<matchRaw>,p:<phaseRaw|->,st:<member:station|-,..>,rdy:<m1,m2>,prt:<m1,m2>"
// 用独立 P1RState 构造并 sealed，保证指纹计算与生产无关。
func p2ParseStateSpec(_ spec: String) -> MatchRoomMultilinkProtocol.State? {
    var fields: [String: String] = [:]
    for part in spec.split(separator: ",") {
        let kv = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard kv.count == 2 else { return nil }
        fields[kv[0]] = kv[1]
    }
    guard let rStr = fields["r"], let rev = UInt64(rStr) else { return nil }
    let matchID: UInt32? = {
        guard let m = fields["m"], m != "-", let v = UInt32(m), v != 0 else { return nil }
        return v
    }()
    var phaseRaw: UInt8?
    if let p = fields["p"], p != "-" { phaseRaw = UInt8(p) }
    var stations: [UInt32: UInt8] = [:]
    if let st = fields["st"], !st.isEmpty {
        for item in st.split(separator: ";") {
            let kv = item.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard kv.count == 2, let m = UInt32(kv[0]) else { return nil }
            if kv[1] != "-" {
                guard let v = UInt8(kv[1]), v <= 5 else { return nil }
                stations[m] = v
            }
        }
    }
    let memberIDs = fields["ids"].flatMap { $0.isEmpty ? nil : $0.split(separator: ";").compactMap { UInt32($0) } }
    let ids = (memberIDs ?? (Array(stations.keys) + [1])).sorted()
    guard !ids.isEmpty, ids.first == 1, Set(ids).count == ids.count else { return nil }
    let assignments: [P1RStation] = ids.map { m in
        P1RStation(member: m, station: stations[m])
    }
    let ready = (fields["rdy"] ?? "").split(separator: ";").compactMap { UInt32($0) }.sorted()
    let parts = (fields["prt"] ?? "").split(separator: ";").compactMap { UInt32($0) }.sorted()
    let ref = P1RState(revision: rev, fingerprint: 0, matchID: matchID, assignments: assignments,
                       ready: ready, participants: parts, phaseRaw: phaseRaw).sealed()
    guard let r = ref, r.isValid, let prod = p1RStateToProd(r), prod.isValid else { return nil }
    return prod
}

struct P2PlanBuilder {
    var catalogID: String
    var seed: UInt64
    var roomID: UInt64
    var nodes: [P2NodeConfig]
    var timings: MatchRoomMultilinkAggregator.Timings
    var queueLimits: MatchRoomMultilinkPath.Limits
    var dedupWindow: Int
    var steps: [P2Step] = []
    var requirements: [String: Int] = [:]
    var curUs: UInt64
    var keepaliveMembers: Set<UInt32> = []
    var autoKeepalive: Bool = true
    var revCounter: UInt64 = 1

    init(key: String, seed: UInt64, members: [UInt32],
         timings: MatchRoomMultilinkAggregator.Timings = MatchRoomMultilinkAggregator.Timings(
            heartbeatInterval: 0.05, proofLifetime: 0.25, peerTimeout: 0.6, stateConfirmationTimeout: 2.0),
         limits: MatchRoomMultilinkPath.Limits = MatchRoomMultilinkPath.Limits(
            maxFrames: 64, maxBytes: 65_536, maxAge: 2.0),
         dedupWindow: Int = 64) {
        self.catalogID = P2ScriptCatalog.catalogID(for: key)
        self.seed = seed
        self.roomID = (seed % 900_000) + 100_000
        var allM = members + [1]
        allM = Array(Set(allM)).sorted()
        self.nodes = allM.map { m in
            var rng = P1IndPRNG(seed: seed &+ UInt64(m) &* 0x9E37_79B9_7F4A_7C15 &+ 17)
            var bytes = rng.bytes(16)
            bytes[0] = UInt8(truncatingIfNeeded: m &+ 1)
            return P2NodeConfig(member: m, membership: bytes, initialAttachment: UInt64(m) * 3 + 1,
                                clockOffsetUs: UInt64(m - 1) * 13_000_000)
        }
        self.timings = timings
        self.queueLimits = limits
        self.dedupWindow = dedupWindow
        self.curUs = 1_000_000
        self.keepaliveMembers = Set(members)
    }

    func memberIDs(excludingHost: Bool = true) -> [UInt32] {
        let list = nodes.map(\.member).filter { !excludingHost || $0 != 1 }
        return list.sorted()
    }

    func membershipBytes(_ m: UInt32) -> [UInt8] {
        nodes.first(where: { $0.member == m })!.membership
    }

    func initialAttachment(_ m: UInt32) -> UInt64 {
        nodes.first(where: { $0.member == m })!.initialAttachment
    }

    mutating func tick(_ us: UInt64 = 2_000) {
        curUs &+= us
    }

    @discardableResult
    mutating func add(_ op: String, node: UInt32 = 0, peer: UInt32 = 0, at us: UInt64? = nil,
                      instanceID: UInt64 = 0, msgKind: MatchRoomMultilinkProtocol.MessageKind? = nil,
                      linkKindRaw: UInt8 = 255, argA: UInt64 = 0, argB: UInt64 = 0,
                      onlyMask: UInt8 = 0xFF, text: String = "", expect: String = "") -> UInt64 {
        steps.append(P2Step(scenario: catalogID, op: op, node: node, peer: peer, simUs: us ?? curUs,
                            instanceID: instanceID, msgKindRaw: msgKind?.rawValue ?? 0,
                            linkKindRaw: linkKindRaw, argA: argA, argB: argB, onlyMask: onlyMask,
                            text: text, expect: expect))
        return us ?? curUs
    }

    func stateSpec(rev: UInt64, match: UInt32? = nil, phase: UInt8? = nil,
                   stations: [(UInt32, UInt8?)], ready: [UInt32] = [], parts: [UInt32] = []) -> String {
        let st = stations.sorted { $0.0 < $1.0 }.map { m, s in "\(m):\(s.map(String.init) ?? "-")" }.joined(separator: ";")
        let ids = stations.map(\.0).sorted().map(String.init).joined(separator: ";")
        let rdy = ready.sorted().map(String.init).joined(separator: ";")
        let prt = parts.sorted().map(String.init).joined(separator: ";")
        return "r:\(rev),m:\(match.map(String.init) ?? "-"),p:\(phase.map(String.init) ?? "-"),st:\(st),ids:\(ids),rdy:\(rdy),prt:\(prt)"
    }

    mutating func nextSpec(match: UInt32? = nil, phase: UInt8? = nil,
                           stations: [(UInt32, UInt8?)], ready: [UInt32] = [], parts: [UInt32] = []) -> String {
        revCounter += 1
        return stateSpec(rev: revCounter, match: match, phase: phase, stations: stations, ready: ready, parts: parts)
    }

    func maskFor(_ kinds: [P2MKind]) -> UInt8 {
        var m: UInt8 = 0
        for k in kinds { m |= UInt8(1 << k.rawValue) }
        return m
    }

    mutating func linkOp(_ op: String, node: UInt32, peer: UInt32, kind: P2MKind, instance: UInt64,
                         expect: String = "boolTrue") {
        add(op, node: node, peer: peer, instanceID: instance, linkKindRaw: kind.rawValue, expect: expect)
    }

    // 在房主与成员两端同时注册一组链路（LinkID.memberID 为对端成员 ID）。
    mutating func addLinksBoth(hostPeer member: UInt32, kinds: [P2MKind], instance: UInt64 = 1) {
        for k in kinds {
            linkOp("registerLink", node: 1, peer: member, kind: k, instance: instance)
            linkOp("registerLink", node: member, peer: 1, kind: k, instance: instance)
        }
    }

    mutating func removeLinksBoth(hostPeer member: UInt32, kinds: [P2MKind], instance: UInt64 = 1) {
        for k in kinds {
            add("removeLink", node: 1, peer: member, instanceID: instance, linkKindRaw: k.rawValue, expect: "boolTrue")
            add("removeLink", node: member, peer: 1, instanceID: instance, linkKindRaw: k.rawValue, expect: "boolTrue")
        }
    }

    // 建立完整会话：addPeer、链路注册、大厅初始状态同步、双向新鲜心跳证明。
    mutating func bootstrap(memberKinds: [(member: UInt32, kinds: [P2MKind])], withInitialState: Bool = true) {
        let members = memberKinds.map(\.member).sorted()
        for m in members {
            add("addPeer", node: 1, peer: m, expect: "boolTrue")
            add("addPeer", node: m, peer: 1, expect: "boolTrue")
        }
        for (m, kinds) in memberKinds.sorted(by: { $0.member < $1.member }) {
            addLinksBoth(hostPeer: m, kinds: kinds)
        }
        if withInitialState {
            let spec = stateSpec(rev: 1, stations: ([1] + members).sorted().map { ($0, nil) })
            add("updateState", node: 1, text: spec, expect: "boolTrue")
            broadcastState(.snapshot, to: members, expect: "count:accepted:1")
        }
        if !members.isEmpty { hbExchange(members: members, rounds: 4) }
    }

    mutating func broadcastState(_ kind: MatchRoomMultilinkProtocol.MessageKind, to targets: [UInt32],
                                 onlyMask: UInt8 = 0xFF, expect: String = "has:accepted") {
        for m in targets.sorted() {
            add("sendMsg", node: 1, peer: m, msgKind: kind, argB: 1, onlyMask: onlyMask)
            add("deliverAll", node: m, peer: 1, linkKindRaw: 255, expect: expect)
        }
    }

    mutating func sendOneToHost(from m: UInt32, kind: MatchRoomMultilinkProtocol.MessageKind,
                                argA: UInt64 = 0, onlyMask: UInt8 = 0xFF, argB: UInt64 = 1,
                                expect: String = "count:accepted:1") {
        add("sendMsg", node: m, peer: 1, msgKind: kind, argA: argA, argB: argB, onlyMask: onlyMask)
        add("deliverAll", node: 1, peer: m, linkKindRaw: 255, expect: expect)
    }

    // 单次心跳往返（产生真实回显证明），时间推进 >= 4ms。
    mutating func hbOnce(_ m: UInt32) {
        add("makeHB", node: 1, peer: m, argB: 1)
        add("deliverAll", node: m, peer: 1, linkKindRaw: 255)
        tick(4_000)
        add("makeHB", node: m, peer: 1, argB: 1)
        add("deliverAll", node: 1, peer: m, linkKindRaw: 255)
        tick(4_000)
    }

    mutating func hbExchange(members: [UInt32]? = nil, rounds: Int = 3) {
        let ms = (members ?? keepaliveMembers.sorted()).sorted()
        for _ in 0..<rounds {
            for m in ms { hbOnce(m) }
            tick(20_000)
        }
    }

    // 推进仿真时钟；keepalive 为 true 时周期性交换真实心跳维持在线证明，false 时完全静默。
    mutating func elapse(_ durationUs: UInt64, keepalive: Bool? = nil) {
        let target = curUs &+ durationUs
        let doHb = keepalive ?? autoKeepalive
        while curUs < target {
            let next = Swift.min(target, curUs &+ 150_000)
            if doHb, !keepaliveMembers.isEmpty {
                for m in keepaliveMembers.sorted() where curUs < target {
                    hbOnce(m)
                }
            } else {
                curUs = next
            }

        }
    }

    mutating func plan(requirements: [String: Int]) -> P2Plan {
        P2Plan(catalogID: catalogID, seed: seed, roomID: roomID, nodes: nodes, timings: timings,
               queueLimits: queueLimits, dedupWindow: dedupWindow, steps: steps, requirements: requirements)
    }
}


// MARK: - 参考状态/消息构造助手（只用 P1R 独立模型，不调用生产编解码）

func p2RefState(rev: UInt64, match: UInt32? = nil, phase: UInt8? = nil,
                stations: [(UInt32, UInt8?)], ready: [UInt32] = [], parts: [UInt32] = []) -> P1RState? {
    let stMap = Dictionary(uniqueKeysWithValues: stations.map { ($0.0, $0.1) })
    let ids = stations.map(\.0).sorted()
    let assigns = ids.map { P1RStation(member: $0, station: stMap[$0] ?? nil) }
    return P1RState(revision: rev, fingerprint: 0, matchID: match, assignments: assigns,
                    ready: ready.sorted(), participants: parts.sorted(), phaseRaw: phase).sealed()
}

func p2RefOrdinaryHex(room: UInt64, sender: UInt32, membership: [UInt8], att: UInt64, mid: UInt64,
                      kind: MatchRoomMultilinkProtocol.MessageKind, rev: UInt64 = 0, fp: UInt32 = 0,
                      body: P1RBody, dirRaw: UInt8? = nil) -> String? {
    let dir = dirRaw ?? (sender == 1 ? 1 : 0)
    let m = P1RMessage(dirRaw: dir, room: room, sender: sender, membership: membership,
                       attachment: att, messageID: mid, kindRaw: kind.rawValue,
                       revision: rev, fingerprint: fp, body: body)
    guard m.isWellFormed else { return nil }
    return P1RWire.encode(.ordinary(m)).map { P1IndHex.hex($0) }
}

func p2RefEmergencyHex(room: UInt64, origin: UInt32, membership: [UInt8], seq: UInt64) -> String? {
    let inc = P1RIncident(room: room, originMember: origin, originMembership: membership, sequence: seq)
    guard inc.isWellFormed else { return nil }
    return P1RWire.encode(.emergency(inc)).map { P1IndHex.hex($0) }
}

func p2FixCRC(_ bytes: [UInt8]) -> [UInt8] {
    guard bytes.count >= 14 else { return bytes }
    var out = bytes
    let end = out.count - 4
    let crc = P1IndCRC.checksum(Array(out[0..<end]))
    out[end] = UInt8((crc >> 24) & 0xFF)
    out[end + 1] = UInt8((crc >> 16) & 0xFF)
    out[end + 2] = UInt8((crc >> 8) & 0xFF)
    out[end + 3] = UInt8(crc & 0xFF)
    return out
}

enum P2ScriptCatalog {
    static let scenarioKeys: [String] = [
        "linkCombo7", "hetero6",
        "link1Down", "link2Down", "allLinksLost", "oneWayOldHB",
        "flapReplace", "netWeather", "tripleDup",
        "keyConflictMember", "keyConflictHost", "oldAttachOldMatch",
        "hostExit", "slowQueue", "rejoinFlow", "incidentReplay",
        "estopLinkSwitch", "versionIncompat",
    ]

    static let catalogPrefix = "ind-p2prod."

    static func catalogID(for key: String) -> String { catalogPrefix + key + ".v1" }

    static func allCatalogIDs() -> [String] { scenarioKeys.map { catalogID(for: $0) } }

    static func regenerate(catalogID: String, seed: UInt64) -> P2Plan? {
        guard let key = scenarioKeys.first(where: { self.catalogID(for: $0) == catalogID }) else { return nil }
        var b = makeBuilder(key: key, seed: seed)
        return build(key: key, b: &b)
    }

    private static func makeBuilder(key: String, seed: UInt64) -> P2PlanBuilder {
        switch key {
        case "netWeather":
            return P2PlanBuilder(key: key, seed: seed, members: [2, 3], dedupWindow: 8)
        case "flapReplace", "linkCombo7", "oneWayOldHB", "versionIncompat":
            return P2PlanBuilder(key: key, seed: seed, members: [2], dedupWindow: key == "flapReplace" ? 8 : 64)
        case "hetero6":
            return P2PlanBuilder(key: key, seed: seed, members: [2, 3, 4, 5, 6])
        case "link2Down", "hostExit":
            return P2PlanBuilder(key: key, seed: seed, members: [2, 3, 4])
        case "slowQueue":
            return P2PlanBuilder(key: key, seed: seed, members: [2, 4],
                                 limits: MatchRoomMultilinkPath.Limits(maxFrames: 4, maxBytes: 2_400, maxAge: 0.10))
        case "incidentReplay":
            return P2PlanBuilder(key: key, seed: seed, members: [2, 3],
                                 limits: MatchRoomMultilinkPath.Limits(maxFrames: 2, maxBytes: 8_192, maxAge: 5.0))
        default:
            return P2PlanBuilder(key: key, seed: seed, members: [2, 3])
        }
    }

    private static func build(key: String, b inoutBuilder: inout P2PlanBuilder) -> P2Plan? {
        var b = inoutBuilder
        let allKinds: [P2MKind] = [.ethernet, .wifi, .bluetooth]
        let plan: P2Plan
        switch key {
        case "linkCombo7":
            b.keepaliveMembers = [2]
            b.add("addPeer", node: 1, peer: 2, expect: "boolTrue")
            b.add("addPeer", node: 2, peer: 1, expect: "boolTrue")
            let spec0 = b.stateSpec(rev: 1, stations: [(1, 3), (2, 0)])
            b.add("updateState", node: 1, text: spec0, expect: "boolTrue")
            b.revCounter = 1
            let combos: [[P2MKind]] = [
                [.ethernet], [.wifi], [.bluetooth],
                [.ethernet, .wifi], [.ethernet, .bluetooth],
                [.wifi, .bluetooth], [.ethernet, .wifi, .bluetooth],
            ]
            var prevKinds: [P2MKind] = []
            for (idx, kinds) in combos.enumerated() {
                let inst = UInt64(idx + 1)
                if idx > 0 {
                    // 先注册新链路（同类型自动替换旧实例），再移除组合中不再使用的旧实例，保证切换全程至少一条可用链路
                    b.addLinksBoth(hostPeer: 2, kinds: kinds, instance: inst)
                    let removedOnly = prevKinds.filter { !kinds.contains($0) }
                    if !removedOnly.isEmpty {
                        b.removeLinksBoth(hostPeer: 2, kinds: removedOnly, instance: UInt64(idx))
                    }
                    b.add("poll", node: 1, expect: "has:linkDown,avail:2:\(kinds.count),no:peerOffline")
                    b.add("poll", node: 2, expect: "has:linkDown,avail:1:\(kinds.count),no:peerOffline,no:localDisableAndAbort")
                }
                prevKinds = kinds
                if idx == 0 { b.addLinksBoth(hostPeer: 2, kinds: kinds, instance: inst) }
                b.hbExchange(members: [2], rounds: 3)
                b.add("poll", node: 1, expect: "no:peerOffline,no:emergency")
                b.add("poll", node: 2, expect: "no:peerOffline,no:localDisableAndAbort,no:emergency")

                b.add("sendMsg", node: 2, peer: 1, msgKind: .safetyState, argB: 1,
                      expect: "count:enqueue:\(kinds.count),no:linkDown,boolTrue")
                b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255,
                      expect: "count:accepted:1,count:duplicate:\(kinds.count - 1),no:emergency")

                b.add("sendMsg", node: 2, peer: 1, msgKind: .log, argA: 24, argB: 1,
                      expect: "count:enqueue:1,enqueueKind:\(kinds.map(\.rawValue).min()!),no:linkDown")
                b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255,
                      expect: "count:accepted:1,no:duplicate")

                if let lowKind = kinds.max(by: { $0.priority < $1.priority }) {
                    b.add("sendMsg", node: 2, peer: 1, msgKind: .safetyState, argB: 1,
                          onlyMask: b.maskFor([lowKind]),
                          expect: "count:enqueue:1,enqueueKind:\(lowKind.rawValue),boolTrue")
                    b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255,
                          expect: "count:accepted:1,no:duplicate")
                }
                b.add("sendMsg", node: 2, peer: 1, msgKind: .safetyState, argB: 1, onlyMask: 0,
                      expect: "boolFalse,no:enqueue,count:enqueue:0")
                b.tick(10_000)
            }
            b.add("poll", node: 2, expect: "avail:1:3,no:peerOffline")
            plan = b.plan(requirements: [
                "accepted": 20, "duplicate": 15, "enqueue": 40, "linkDown.replaced": 6,
                "heartbeatIgnored": 1,
            ])

        case "hetero6":
            let sets: [(UInt32, [P2MKind])] = [
                (2, [.ethernet]),
                (3, [.wifi]),
                (4, [.bluetooth]),
                (5, [.ethernet, .bluetooth]),
                (6, [.ethernet, .wifi, .bluetooth]),
            ]
            b = P2PlanBuilder(key: key, seed: b.seed, members: [2, 3, 4, 5, 6])
            b.bootstrap(memberKinds: sets)
            b.add("poll", node: 1, expect: "no:peerOffline,no:localDisableAndAbort")
            for (m, kinds) in sets {
                b.add("sendMsg", node: m, peer: 1, msgKind: .safetyState, argB: 1, expect: "count:enqueue:\(kinds.count),no:linkDown")
                b.add("deliverAll", node: 1, peer: m, linkKindRaw: 255, expect: "count:accepted:1,count:duplicate:\(kinds.count - 1)")
                b.add("sendMsg", node: 1, peer: m, msgKind: .snapshot, argB: 1, expect: "count:enqueue:\(kinds.count)")
                b.add("deliverAll", node: m, peer: 1, linkKindRaw: 255, expect: "count:accepted:1")
            }
            for (m, _) in sets {
                b.sendOneToHost(from: m, kind: .log, argA: 16, expect: "count:accepted:1,no:duplicate")
            }
            b.hbExchange(members: [2, 3, 4, 5, 6], rounds: 4)
            b.elapse(300_000, keepalive: true)
            for m: UInt32 in [2, 3, 4, 5, 6] {
                b.add("poll", node: m, expect: "no:peerOffline,no:localDisableAndAbort,no:emergency")
            }
            b.add("poll", node: 1, expect: "no:peerOffline,no:emergency")
            plan = b.plan(requirements: [
                "accepted": 80, "enqueue": 120, "linkDown": 0,
            ])

        case "link1Down":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            for r in 0..<3 {
                let base = UInt64(r + 1) * 1_000
                let victim = allKinds[r]
                let victim2 = allKinds[(r + 1) % 3]
                b.addLinksBoth(hostPeer: 2, kinds: allKinds, instance: base)
                b.hbExchange(members: [2, 3], rounds: 2)
                b.removeLinksBoth(hostPeer: 2, kinds: [victim], instance: base)
                b.add("poll", node: 1, expect: "has:linkDown,no:peerOffline")
                b.add("poll", node: 2, expect: "has:linkDown,no:peerOffline,no:localDisableAndAbort")
                b.sendOneToHost(from: 2, kind: .safetyState,
                                expect: "count:accepted:1,count:duplicate:1,no:emergency")
                // 发送两条在途副本后再断第二条链路并丢弃其在途包，仅剩最后一条链路副本到达
                b.add("sendMsg", node: 2, peer: 1, msgKind: .ready, argA: 1, argB: 1,
                      expect: "count:enqueue:2")
                b.removeLinksBoth(hostPeer: 2, kinds: [victim2], instance: base)
                b.add("dropInFlight", node: 1, peer: 2, onlyMask: b.maskFor([victim2]), expect: "boolTrue")
                b.add("poll", node: 1, expect: "linkDown:removed,no:peerOffline")
                b.add("poll", node: 2, expect: "linkDown:removed,no:peerOffline")
                b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255,
                      expect: "count:accepted:1,count:duplicate:0,no:emergency")
            }
            b.add("poll", node: 2, expect: "no:peerOffline")
            plan = b.plan(requirements: [
                "accepted": 12, "duplicate": 6, "linkDown.removed": 10, "droppedInFlight": 3,
            ])

        case "link2Down":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds), (4, allKinds)])
            let cases: [(UInt32, [P2MKind], P2MKind)] = [
                (2, [.ethernet, .wifi], .bluetooth),
                (3, [.ethernet, .bluetooth], .wifi),
                (4, [.wifi, .bluetooth], .ethernet),
            ]
            for (m, downKinds, survivor) in cases {
                b.removeLinksBoth(hostPeer: m, kinds: downKinds)
                b.add("poll", node: 1, expect: "has:linkDown,no:peerOffline")
                b.add("poll", node: m, expect: "has:linkDown,no:peerOffline,no:localDisableAndAbort")
                b.add("sendMsg", node: m, peer: 1, msgKind: .safetyState, argB: 1, expect: "count:enqueue:1,enqueueKind:\(survivor.rawValue)")
                b.add("deliverAll", node: 1, peer: m, linkKindRaw: 255, expect: "count:accepted:1,no:duplicate")
                b.add("sendMsg", node: m, peer: 1, msgKind: .diagnostic, argA: 20, argB: 1, expect: "count:enqueue:1,enqueueKind:\(survivor.rawValue)")
                b.add("deliverAll", node: 1, peer: m, linkKindRaw: 255, expect: "count:accepted:1")
            }
            b.hbExchange(members: [2, 3, 4], rounds: 5)
            b.elapse(200_000, keepalive: true)
            for m: UInt32 in [2, 3, 4] {
                b.add("poll", node: m, expect: "no:peerOffline,no:localDisableAndAbort,no:emergency")
            }
            plan = b.plan(requirements: [
                "accepted": 20, "linkDown.removed": 12, "enqueue": 40,
            ])

        case "allLinksLost":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            let stations: [(UInt32, UInt8?)] = [(1, 3), (2, 0), (3, 1)]
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations, ready: [2, 3]), expect: "boolTrue")
            b.broadcastState(.ready, to: [2, 3], expect: "has:accepted")
            b.add("poll", node: 2, expect: "localReady")
            b.add("poll", node: 3, expect: "localReady")
            b.add("updateState", node: 1, text: b.nextSpec(match: 1, phase: 1, stations: stations, parts: [1, 2, 3]), expect: "boolTrue")
            b.broadcastState(.matchStart, to: [2, 3], expect: "localMatchNonNil")
            b.hbExchange(members: [2, 3], rounds: 2)

            // 成员 2 三路全断
            b.removeLinksBoth(hostPeer: 2, kinds: allKinds)
            b.add("poll", node: 2, expect: "count:localDisableAndAbort:1,count:clearReady:1,count:peerOffline:1,no:emergency,no:removePeerFromMatch,localNotReady,localMatchNil,avail:1:0")
            b.add("poll", node: 1, expect: "has:peerOffline,has:removePeerFromMatch,no:localDisableAndAbort,no:emergency")
            // 链路恢复但未走重连：成员端 registerLink 因对端 invalidated 被拒绝；ackReady 也失败
            b.linkOp("registerLink", node: 2, peer: 1, kind: .ethernet, instance: 5, expect: "boolFalse")
            b.add("ackReady", node: 2, expect: "boolFalse,localNotReady")
            let newAtt2 = b.initialAttachment(2) + 1
            b.add("prepareRejoin", node: 2, instanceID: newAtt2, expect: "has:clearReady,no:emergency,localNotReady")
            for k in allKinds {
                b.linkOp("registerLink", node: 2, peer: 1, kind: k, instance: 2, expect: "boolTrue")
            }
            // 房主回大厅（去掉旧局 participants 才能 acceptRejoin）
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations), expect: "boolTrue")
            let rejoinLinksText = "0:2;1:2;2:2"
            b.add("preparePeerRejoin", node: 1, peer: 2, instanceID: newAtt2, text: rejoinLinksText, expect: "boolTrue")
            for k in allKinds {
                b.linkOp("registerLink", node: 1, peer: 2, kind: k, instance: 2, expect: "boolTrue")
            }
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt2, argB: 0, onlyMask: 0, expect: "rej:rejoinLink,no:enqueue")
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt2, onlyMask: 1, expect: "count:enqueue:1,enqueueKind:0")
            // joinAccept 只在指定 only 链路产生 1 份字节，peek 方式在旧 attachment 检查之后验证本端身份
            b.add("deliverOnLink", node: 2, peer: 1, instanceID: 2, linkKindRaw: 0, argB: 1, expect: "has:accepted,has:clearReady,no:emergency,localNotReady,localAtt:\(newAtt2)")
            b.dropAllNet()
            // 房主先把成员 2 放进 readyMembers，成员 2 收到权威 Ready 也绝不能自动恢复 Ready
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations, ready: [2]), expect: "boolTrue")
            b.broadcastState(.ready, to: [2], onlyMask: 1, expect: "has:accepted,localNotReady")
            b.add("ackReady", node: 2, expect: "boolTrue,localReady")
            b.hbExchange(members: [2], rounds: 4)
            b.add("poll", node: 2, expect: "localReady,no:peerOffline")

            // 房主在比赛外？先把房主重新置于比赛中且唯一成员 3 全部断链 -> 房主本机也失能中止
            b.add("updateState", node: 1, text: b.nextSpec(match: 2, phase: 1, stations: stations, parts: [1, 2, 3]), expect: "boolTrue")
            b.broadcastState(.matchStart, to: [2], onlyMask: 1, expect: "localMatchNonNil")
            // 成员 3 对房主来说仍在线（链路未断），为让房主 peers 全部失效，先移除成员 3 所有房主侧链路
            b.removeLinksBoth(hostPeer: 3, kinds: allKinds)
            // 成员 2 刚重连，match 2 的 participants 包含成员 2；断开房主到成员 2 的全部链路使房主所有 peer 失效
            b.removeLinksBoth(hostPeer: 2, kinds: allKinds, instance: 2)
            b.add("poll", node: 1, expect: "has:localDisableAndAbort,has:peerOffline,no:emergency,localNotReady,localMatchNil")
            plan = b.plan(requirements: [
                "abort.allLinksLost": 2, "localDisableAndAbort": 2, "peerOffline": 3,
                "clearReady": 5, "removePeerFromMatch": 2, "accepted": 20,
            ])

        case "oneWayOldHB":
            b.bootstrap(memberKinds: [(2, [.ethernet, .wifi])])
            b.hbExchange(members: [2], rounds: 4)
            // 重放历史真实心跳（同 key 或旧窗口），均不得刷新 lastFreshPeerAt
            for back in 1...4 {
                b.add("replayHB", node: 1, peer: 2, instanceID: 1, linkKindRaw: 0, argA: UInt64(back), argB: 0, expect: "freshUnchanged,no:acceptedHB,no:emergency")
            }
            b.dropAllNet()
            // 单向阻断 成员2 -> 房主：房主仍发心跳给成员2，成员2收得到；成员2发的心跳在网络层被丢弃
            b.add("netPolicy", text: "blockPair=2->1", expect: "boolTrue")
            b.keepaliveMembers = []
            b.autoKeepalive = false
            for _ in 0..<4 {
                b.add("makeHB", node: 1, peer: 2, argB: 1, expect: "boolTrue")
                b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 255, expect: "")
                b.add("makeHB", node: 2, peer: 1, argB: 1, expect: "boolTrue")
                b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255, expect: "no:acceptedHB,no:heartbeatIgnored")
                b.add("poll", node: 1, expect: "no:peerOffline,no:emergency")
                b.add("poll", node: 2, expect: "no:peerOffline,no:localDisableAndAbort")
                b.tick(90_000)
            }
            // 注入「新 messageID + 高 sequence + 过期/未知回显」的心跳，账本判非 fresh，不能延长在线证明
            let hostAtt = b.initialAttachment(1)
            let m2Att = b.initialAttachment(2)
            let m2Mem = b.membershipBytes(2)
            for (idx, echoSeq) in [UInt64(1), UInt64(2), UInt64(999_999)].enumerated() {
                if let hex = p2RefHBHex(room: b.roomID, m: 2, mMem: m2Mem, att: m2Att,
                                        seq: UInt64(50_000 + idx), echoAtt: hostAtt, echoSeq: echoSeq,
                                        mid: UInt64(500_000 + idx), rev: 1, fp: 0) {
                    b.inject(hex, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                             expect: "has:heartbeatIgnored,no:acceptedHB,freshUnchanged,no:emergency")
                }
            }
            // 静默推进越过 peerTimeout=0.6s（已推进约 0.36s + 前面时间，再推 0.35s 确保 >= 0.7s）
            b.elapse(600_000, keepalive: false)
            b.add("poll", node: 1, expect: "has:peerOffline,offline:heartbeatExpired,no:localDisableAndAbort,no:emergency,peerPresence:2:offline")
            b.add("poll", node: 2, expect: "count:localDisableAndAbort:1,abort:heartbeatExpired,no:emergency,localNotReady")
            // 解除单向阻断后，房主侧该 peer 已 invalidated，普通消息 send 被拒（不自动恢复）
            b.add("netPolicy", text: "blockPair=0", expect: "boolTrue")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 10, argB: 1, expect: "rej:heartbeatExpired,no:enqueue")
            // 新序号高但 sequence 更低或相等的心跳被去重/过期忽略，freshUnchanged
            if let hex2 = p2RefHBHex(room: b.roomID, m: 2, mMem: m2Mem, att: m2Att,
                                     seq: 1, echoAtt: hostAtt, echoSeq: 1, mid: 500_100, rev: 1, fp: 0) {
                b.inject(hex2, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "freshUnchanged,no:acceptedHB")
            }
            _ = m2Mem
            plan = b.plan(requirements: [
                "heartbeatIgnored": 5, "droppedInFlight": 4, "blockedDropped": 4,
                "peerOffline.heartbeatExpired": 2, "duplicate": 1,
            ])

        case "flapReplace":
            b.bootstrap(memberKinds: [(2, allKinds)])
            b.keepaliveMembers = [2]
            var highestByKind: [P2MKind: UInt64] = [.ethernet: 1, .wifi: 1, .bluetooth: 2]
            highestByKind[.bluetooth] = 1
            for c in 0..<12 {
                let kind = allKinds[c % 3]
                let prev = highestByKind[kind]!
                let next = prev + 1
                highestByKind[kind] = next
                b.linkOp("registerLink", node: 2, peer: 1, kind: kind, instance: next, expect: "boolTrue")
                b.linkOp("registerLink", node: 1, peer: 2, kind: kind, instance: next, expect: "boolTrue")
                b.add("poll", node: 2, expect: "linkDown:replaced,no:emergency")
                // 旧实例已 down，同实例重复 register 或更小实例均拒绝
                b.linkOp("registerLink", node: 2, peer: 1, kind: kind, instance: prev, expect: "boolFalse")
                b.linkOp("registerLink", node: 2, peer: 1, kind: kind, instance: next, expect: "boolTrue")
                // 在旧实例 LinkID 上投递旧连接迟到帧：unassociatedLink，绝不 accepted
                if let hex = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(2),
                                              att: b.initialAttachment(2), mid: UInt64(600_000 + c),
                                              kind: .ready, body: .ready(true)) {
                    b.inject(hex, node: 1, peer: 2, linkKindRaw: kind.rawValue, instanceID: prev, expect: "rej:unassociatedLink,no:accepted")
                }
                b.sendOneToHost(from: 2, kind: .ready, argA: UInt64(c % 2), expect: "has:accepted")
                b.hbOnce(2)
            }
            // 小窗口外迟到：先发 30 个消息只投递后面，再投递最早的在途包
            b.dropAllNet()
            // 当前 eth 实例 = highestByKind[.ethernet]!（3 -> 每 3 步一次，c=0,3,6,9 共 4 次 -> 1+4=5）
            let curEthInst = highestByKind[.ethernet]!
            let baseMid: UInt64 = 800_000
            for i in 0..<20 {
                let hex = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(2),
                                          att: b.initialAttachment(2), mid: baseMid + UInt64(i),
                                          kind: .ready, body: .ready(i % 2 == 0))!
                b.inject(hex, node: 1, peer: 2, linkKindRaw: 0, instanceID: curEthInst, expect: "count:accepted:1")
            }
            // baseMid 距 highest( baseMid+19 ) 差 19 >= dedupWindow(8) -> outsideWindow
            let lateHex = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(2),
                                          att: b.initialAttachment(2), mid: baseMid,
                                          kind: .ready, body: .ready(true))!
            b.inject(lateHex, node: 1, peer: 2, linkKindRaw: 0, instanceID: curEthInst, expect: "late:outsideWindow,no:accepted")
            // 窗口内未见过的新旧序号（baseMid+18 已见 -> duplicate；构造 baseMid+19 窗口内新 key）
            let dupHex = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(2),
                                         att: b.initialAttachment(2), mid: baseMid + 19,
                                         kind: .ready, body: .ready(false))!
            b.inject(dupHex, node: 1, peer: 2, linkKindRaw: 0, instanceID: curEthInst, expect: "count:duplicate:1,no:accepted")
            // removePeer 清理与身份重建
            b.add("removePeer", node: 1, peer: 2, expect: "boolTrue")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .ethernet, instance: 99, expect: "boolFalse")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 8, argB: 1, expect: "rej:unknownPeer")
            plan = b.plan(requirements: [
                "late.outsideWindow": 1, "duplicate": 3, "rejected": 10,
                "linkDown.replaced": 10, "accepted": 20,
            ])

        default:
            return buildMore(key: key, b: &b)
        }
        inoutBuilder = b
        return plan
    }
}


extension P2PlanBuilder {
    mutating func dropAllNet() {
        add("dropInFlight", node: 0, peer: 0, onlyMask: 0xFF, expect: "boolTrue")
    }

    mutating func inject(_ hex: String, node: UInt32, peer: UInt32, linkKindRaw: UInt8,
                         instanceID: UInt64, expect: String, at us: UInt64? = nil) {
        add("injectWire", node: node, peer: peer, at: us, instanceID: instanceID, linkKindRaw: linkKindRaw, text: hex, expect: expect)
    }
}

func p2RefHBHex(room: UInt64, m: UInt32, mMem: [UInt8], att: UInt64, seq: UInt64,
                echoAtt: UInt64, echoSeq: UInt64, mid: UInt64, rev: UInt64, fp: UInt32) -> String? {
    let hb = P1RHeartbeat(attachment: att, sequence: seq, echoAttachment: echoAtt,
                          echoSequence: echoSeq, revision: rev, fingerprint: fp)
    return p2RefOrdinaryHex(room: room, sender: m, membership: mMem, att: att, mid: mid,
                            kind: .heartbeat, rev: rev, fp: fp, body: .heartbeat(hb), dirRaw: m == 1 ? 1 : 0)
}

extension P2ScriptCatalog {
    static func buildMore(key: String, b: inout P2PlanBuilder) -> P2Plan? {
        var b = b
        let allKinds: [P2MKind] = [.ethernet, .wifi, .bluetooth]
        switch key {
        case "netWeather":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            b.add("netPolicy", text: "loss=25;minD=2000;maxD=180000;reorder=1;dup=2", expect: "boolTrue")
            var rng = P1IndPRNG(seed: b.seed ^ 0x77AA_1234_5678_9ABC)
            for i in 0..<40 {
                let m: UInt32 = i % 2 == 0 ? 2 : 3
                if i % 3 == 0 {
                    b.add("sendMsg", node: m, peer: 1, msgKind: .log, argA: UInt64(rng.int(10, 60)), argB: 1, expect: "count:enqueue:1")
                } else {
                    b.add("sendMsg", node: m, peer: 1, msgKind: .ready, argA: UInt64(rng.int(0, 2)), argB: 1, expect: "count:enqueue:3")
                }
                b.tick(UInt64(rng.int(2, 40)) * 1_000)
                if i % 2 == 0 {
                    b.add("deliverDue", node: 1, peer: 0, linkKindRaw: 255, argA: 3, expect: "")
                }
            }
            b.add("netPolicy", text: "loss=0;minD=0;maxD=0;reorder=0;dup=0", expect: "boolTrue")
            for _ in 0..<16 {
                b.add("deliverAll", node: 1, peer: 2, linkKindRaw: 255, expect: "")
                b.add("deliverAll", node: 1, peer: 3, linkKindRaw: 255, expect: "")
                b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 255, expect: "")
                b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "")
                b.tick(25_000)
            }
            // 确定性去重窗口边界（注入独立参考编码的 m2 -> 房主 ready 字节）
            let att2 = b.initialAttachment(2)
            let mem2 = b.membershipBytes(2)
            let base: UInt64 = 900_000
            let hBase = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                         mid: base, kind: .ready, body: .ready(true))!
            let hOutWin = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                           mid: base - 20, kind: .ready, body: .ready(false))!
            let hInWin = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                          mid: base - 3, kind: .ready, body: .ready(true))!
            b.inject(hBase, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "count:accepted:1")
            b.inject(hOutWin, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                     expect: "late:outsideWindow,no:accepted")
            b.inject(hInWin, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "count:accepted:1")
            b.inject(hInWin, node: 1, peer: 2, linkKindRaw: 1, instanceID: 1,
                     expect: "count:duplicate:1,no:accepted")
            b.add("poll", node: 1, expect: "no:localDisableAndAbort,no:emergency")
            return b.plan(requirements: [
                "accepted": 15, "duplicate": 10, "late.outsideWindow": 2, "netLossDropped": 10,
            ])

        case "tripleDup":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            // 普通消息三链路到达，跨接收链路顺序到达只 accepted 一次
            b.add("sendMsg", node: 2, peer: 1, msgKind: .ready, argA: 1, argB: 1, expect: "count:enqueue:3")
            b.add("deliverDue", node: 1, peer: 2, instanceID: 1, linkKindRaw: 2, argA: 1, expect: "count:accepted:1,count:enqueue:0")
            b.add("deliverDue", node: 1, peer: 2, instanceID: 1, linkKindRaw: 0, argA: 1, expect: "count:duplicate:1,no:accepted")
            b.add("deliverDue", node: 1, peer: 2, instanceID: 1, linkKindRaw: 1, argA: 1, expect: "count:duplicate:1,no:accepted")

            // 成员 2 急停三链路重复到达：房主只产生一次 .emergency 并向房主侧其余关联成员扇出
            b.add("sendEmergency", node: 2, peer: 1, argA: 101, argB: 1, expect: "count:enqueue:3")
            b.add("deliverDue", node: 1, peer: 2, linkKindRaw: 255, argA: 1, expect: "count:emergency:1,count:enqueue:6")
            b.add("deliverDue", node: 1, peer: 2, linkKindRaw: 255, argA: 1, expect: "effectCount:0,no:emergency")
            b.add("deliverDue", node: 1, peer: 2, linkKindRaw: 255, argA: 1, expect: "effectCount:0,no:emergency")
            // 房主扇出给 m3 三份：m3 只产生一次 .emergency；扇出回发起者 m2：m2 零 .emergency
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "effectCount:1,count:emergency:1")
            b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 255, expect: "effectCount:0,no:emergency")
            // 成员不能跨成员直发急停（星形）；伪造他人 origin 发起急停被拒
            b.add("sendEmergency", node: 2, peer: 3, argA: 102, argB: 1, expect: "rej:unknownPeer,no:enqueue")
            b.add("sendForeignEmergency", node: 1, peer: 2, argA: 2, argB: 1, expect: "rej:emergencyOrigin,no:enqueue")
            b.add("sendForeignEmergency", node: 2, peer: 1, argA: 1, argB: 1, expect: "rej:emergencyOrigin,no:enqueue")
            // 房主本机发起急停扇出到成员
            b.add("sendEmergency", node: 1, peer: 2, argA: 202, argB: 1, expect: "count:enqueue:3")
            b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 255, expect: "count:emergency:1")
            b.add("sendEmergency", node: 1, peer: 3, argA: 202, argB: 1, expect: "count:enqueue:3")
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "count:emergency:1")
            return b.plan(requirements: [
                "emergency": 4, "duplicate": 2, "enqueue": 20, "accepted": 5,
            ])

        case "keyConflictMember":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            let st1 = p2RefState(rev: 50, stations: [(1, 3), (2, 0), (3, 1)])!
            let st2 = p2RefState(rev: 51, stations: [(1, 3), (2, 0), (3, 1)])!
            let hostMem = b.membershipBytes(1)
            let hostAtt = b.initialAttachment(1)
            let hexA = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: hostMem, att: hostAtt,
                                        mid: 900_001, kind: .snapshot, rev: st1.revision,
                                        fp: st1.fingerprint, body: .state(st1))!
            let hexB = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: hostMem, att: hostAtt,
                                        mid: 900_001, kind: .snapshot, rev: st2.revision,
                                        fp: st2.fingerprint, body: .state(st2))!
            b.inject(hexA, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1, expect: "count:accepted:1")
            b.inject(hexA, node: 2, peer: 1, linkKindRaw: 1, instanceID: 1,
                     expect: "count:duplicate:1,no:accepted")
            b.inject(hexB, node: 2, peer: 1, linkKindRaw: 1, instanceID: 1,
                     expect: "count:localDisableAndAbort:1,count:clearReady:1,has:roomTerminated,term:messageConflict,roomTerm:messageConflict,no:accepted,no:emergency,localNotReady")
            b.add("sendMsg", node: 2, peer: 1, msgKind: .log, argA: 8, argB: 1, expect: "boolFalse,no:enqueue")
            b.add("makeHB", node: 2, peer: 1, argB: 1, expect: "boolFalse,no:enqueue")
            b.inject("00112233", node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                     expect: "rej:roomTerminated,effectCount:1")
            b.add("poll", node: 1, expect: "roomAlive")
            b.add("sendMsg", node: 1, peer: 3, msgKind: .log, argA: 12, argB: 1, expect: "count:enqueue:1")
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "count:accepted:1,roomAlive")
            return b.plan(requirements: [
                "localDisableAndAbort": 1, "roomTerminated": 1, "abort.messageConflict": 1, "accepted": 10,
            ])

        case "keyConflictHost":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            let mem2 = b.membershipBytes(2)
            let att2 = b.initialAttachment(2)
            let hexA = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                        mid: 700_001, kind: .ready, body: .ready(true))!
            let hexB = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                        mid: 700_001, kind: .ready, body: .ready(false))!
            b.inject(hexA, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "count:accepted:1")
            b.inject(hexB, node: 1, peer: 2, linkKindRaw: 1, instanceID: 1,
                     expect: "count:localDisableAndAbort:1,count:peerOffline:1,count:clearReady:2,count:enqueue:6,has:roomTerminated,term:messageConflict,roomTerm:messageConflict,no:emergency")
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "count:accepted:1,count:duplicate:2,count:localDisableAndAbort:1,count:roomTerminated:1,count:rejected:2,roomTerm:inconsistentState,no:emergency")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 8, argB: 1, expect: "boolFalse,no:enqueue")
            b.add("updateState", node: 1, text: b.stateSpec(rev: 99, stations: [(1, 3), (2, 0), (3, 1)]), expect: "boolFalse")
            b.add("poll", node: 2, expect: "roomAlive,no:localDisableAndAbort")
            return b.plan(requirements: [
                "roomTerminated": 2, "localDisableAndAbort": 2,
                "abort.messageConflict": 1, "abort.inconsistentState": 1,
            ])

        case "oldAttachOldMatch":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            let stations: [(UInt32, UInt8?)] = [(1, 3), (2, 0), (3, 1)]
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations), expect: "boolTrue")
            b.broadcastState(.snapshot, to: [2, 3])
            let hostMem = b.membershipBytes(1)
            let hostAtt = b.initialAttachment(1)
            let mem2 = b.membershipBytes(2)
            let att2 = b.initialAttachment(2)
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2 - 1,
                                        mid: 910_001, kind: .ready, body: .ready(true)) {
                b.inject(h, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                         expect: "late:oldAttachment,no:accepted")
            }
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2 + 50,
                                        mid: 910_002, kind: .ready, body: .ready(true)) {
                b.inject(h, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:unexpectedAttachment,no:accepted")
            }
            let oldHostState = p2RefState(rev: 3, stations: stations)!
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: hostMem, att: hostAtt - 1,
                                        mid: 910_004, kind: .snapshot, rev: oldHostState.revision,
                                        fp: oldHostState.fingerprint, body: .state(oldHostState)) {
                b.inject(h, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "late:oldAttachment,no:accepted")
            }
            // 旧实例链路迟到帧
            b.linkOp("registerLink", node: 1, peer: 2, kind: .ethernet, instance: 2, expect: "boolTrue")
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: mem2, att: att2,
                                        mid: 910_005, kind: .ready, body: .ready(true)) {
                b.inject(h, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:unassociatedLink,no:accepted")
            }
            // 进入 match 5 teleop
            b.add("updateState", node: 1, text: b.nextSpec(match: 5, phase: 3, stations: stations, parts: [1, 2]), expect: "boolTrue")
            b.broadcastState(.phase, to: [2, 3], expect: "has:accepted")
            b.add("poll", node: 2, expect: "localMatchNonNil")
            b.add("poll", node: 3, expect: "localMatchNil")
            // match 5 finished：m2 参赛被房主结束 -> hostAborted 本机失能清 Ready，不伪造急停
            b.add("updateState", node: 1, text: b.nextSpec(match: 5, phase: 4, stations: stations, parts: [1, 2]), expect: "boolTrue")
            b.sendMsgToAll(.abort, members: [2, 3], expectM2: "has:localDisableAndAbort,abort:hostAborted,no:emergency,localMatchNil,localNotReady",
                           expectOther: "has:accepted,no:localDisableAndAbort")
            // m3 收到旧局 matchID<=finishedThrough 快照：late(oldMatch)，不复活旧局
            let oldM4 = p2RefState(rev: 500, match: 4, phase: 1, stations: stations, parts: [1, 2])!
            let oldM5 = p2RefState(rev: 501, match: 5, phase: 1, stations: stations, parts: [1, 2])!
            let oldM1 = p2RefState(rev: 499, match: 1, phase: 1, stations: stations, parts: [1, 2])!
            for (i, st) in [oldM4, oldM5, oldM1].enumerated() {
                let kind: MatchRoomMultilinkProtocol.MessageKind = .matchStart
                if let h = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: hostMem, att: hostAtt,
                                            mid: UInt64(950_001 + i), kind: kind, rev: st.revision,
                                            fp: st.fingerprint, body: .state(st)) {
                    b.inject(h, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                             expect: "late:oldMatch,no:accepted,localMatchNil")
                }
            }
            if let badSrc = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(3), att: b.initialAttachment(2), mid: 915_001, kind: .ready, body: .ready(true)) { b.inject(badSrc, node: 1, peer: 2, linkKindRaw: 1, instanceID: 1, expect: "rej:ordinarySource,no:accepted") }
            // 房主本地 updateAuthoritativeState 门禁：低 revision、已结束局次复用均拒绝
            b.add("updateState", node: 1, text: b.stateSpec(rev: 1, stations: stations), expect: "boolFalse")
            b.add("updateState", node: 1, text: b.nextSpec(match: 5, phase: 1, stations: stations, parts: [1, 2]), expect: "boolFalse")
            // 顺序下一局 match 6 允许开赛；再进入 teleop 后注入同局 phase 倒退 -> inconsistentState 终结
            b.add("updateState", node: 1, text: b.nextSpec(match: 6, phase: 1, stations: stations, parts: [1, 3]), expect: "boolTrue")
            b.add("sendMsg", node: 1, peer: 3, msgKind: .matchStart, argB: 1, expect: "count:enqueue:3")
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "has:accepted")
            b.add("updateState", node: 1, text: b.nextSpec(match: 6, phase: 3, stations: stations, parts: [1, 3]), expect: "boolTrue")
            b.add("sendMsg", node: 1, peer: 3, msgKind: .phase, argB: 1, expect: "count:enqueue:3")
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "has:accepted")
            let regress = p2RefState(rev: 980, match: 6, phase: 1, stations: stations, parts: [1, 3])!
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: hostMem, att: hostAtt,
                                        mid: 980_001, kind: .phase, rev: regress.revision,
                                        fp: regress.fingerprint, body: .state(regress)) {
                b.inject(h, node: 3, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "has:roomTerminated,term:inconsistentState,roomTerm:inconsistentState,has:localDisableAndAbort,no:accepted,localNotReady")
            }
            b.add("poll", node: 1, expect: "roomAlive")
            return b.plan(requirements: [
                "late.oldAttachment": 2, "late.oldMatch": 3, "abort.hostAborted": 1,
                "roomTerminated": 1, "rejected": 3,
            ])

        case "hostExit":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds), (4, allKinds)])
            b.add("updateState", node: 1, text: b.nextSpec(stations: [(1, 3), (2, 0), (3, 1), (4, 2)]), expect: "boolTrue")
            b.broadcastState(.snapshot, to: [2, 3, 4])
            // A. 房主对 m2 正常关闭链路：m2 侧全链路移除 -> allLinksLost
            b.removeLinksBoth(hostPeer: 2, kinds: allKinds)
            b.add("poll", node: 2, expect: "count:localDisableAndAbort:1,abort:allLinksLost,has:peerOffline,no:emergency,avail:1:0,localNotReady")
            b.add("poll", node: 1, expect: "has:peerOffline,no:localDisableAndAbort,no:emergency")
            b.add("makeStateTry", node: 2, msgKind: .snapshot, expect: "boolFalse")
            b.add("sendMsg", node: 2, peer: 1, msgKind: .ready, argA: 1, argB: 1, expect: "boolFalse,no:enqueue")
            b.add("ackReady", node: 2, expect: "boolFalse,localNotReady")
            // B. m4 房主静默失联（链路仍 available，但双向包被黑洞）：先 0.3s 不超 peerTimeout，再超 0.6s
            b.add("netPolicy", text: "blockPair=1->4+4->1", expect: "boolTrue")
            b.keepaliveMembers = [3]
            b.elapse(300_000, keepalive: true)
            b.add("poll", node: 4, expect: "no:peerOffline,no:localDisableAndAbort,avail:1:3")
            b.add("poll", node: 1, expect: "no:peerOffline,no:localDisableAndAbort")
            b.elapse(400_000, keepalive: true)
            b.add("poll", node: 4, expect: "count:localDisableAndAbort:1,abort:heartbeatExpired,has:peerOffline,no:emergency,avail:1:3,localNotReady")
            b.add("poll", node: 1, expect: "has:peerOffline,offline:heartbeatExpired,no:localDisableAndAbort,no:emergency")
            b.add("netPolicy", text: "blockPair=0", expect: "boolTrue")
            // C. 房主显式 removePeer 正常移除成员 3；非房主 removePeer 无效
            b.add("removePeer", node: 3, peer: 1, expect: "boolFalse")
            b.add("removePeer", node: 1, peer: 3, expect: "boolTrue,peerGone:3")
            b.linkOp("registerLink", node: 1, peer: 3, kind: .ethernet, instance: 9, expect: "boolFalse")
            b.add("sendMsg", node: 1, peer: 3, msgKind: .log, argA: 8, argB: 1, expect: "rej:unknownPeer,no:enqueue")
            return b.plan(requirements: [
                "abort.allLinksLost": 1, "abort.heartbeatExpired": 1, "peerOffline": 4,
                "rej.unknownPeer": 1,
            ])

        case "slowQueue":
            b.bootstrap(memberKinds: [(2, allKinds), (4, allKinds)])
            // Phase A：非关键 log 只写最高优先级 eth，塞满 maxFrames=4 后溢出并回退 wifi
            for _ in 0..<4 {
                b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 100, argB: 0, expect: "count:enqueue:1,enqueueKind:0")
                b.tick(2_000)
            }
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 100, argB: 0, expect: "linkDown:queueOverflow,count:enqueue:1,enqueueKind:1,count:linkDown:1")
            b.add("poll", node: 1, expect: "no:linkDown") // replaced 尚未发生，pending 为空
            // wifi 当前已有 1 帧，再发 3 帧到满 4，第 4 帧溢出回退 bt
            for _ in 0..<3 {
                b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 100, argB: 0, expect: "count:enqueue:1,enqueueKind:1")
                b.tick(2_000)
            }
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 100, argB: 0, expect: "linkDown:queueOverflow,count:enqueue:1,enqueueKind:2,count:linkDown:1")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .snapshot, argB: 0, expect: "count:enqueue:1,enqueueKind:2")
            // bt 换实例 2 清空队列后测试 maxBytes 容量溢出
            b.linkOp("registerLink", node: 1, peer: 2, kind: .bluetooth, instance: 2, expect: "boolTrue")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 800, argB: 0, expect: "count:enqueue:1")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 800, argB: 0, expect: "count:enqueue:1")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .log, argA: 800, argB: 0, expect: "linkDown:queueOverflow,no:enqueue,count:enqueue:0")
            // 健康成员 m4 完全不受 m2 慢队列崩溃影响
            b.add("sendMsg", node: 1, peer: 4, msgKind: .snapshot, argB: 1, expect: "count:enqueue:3")
            b.add("deliverAll", node: 4, peer: 1, linkKindRaw: 255, expect: "count:accepted:1,count:duplicate:2")
            b.add("poll", node: 1, expect: "has:linkDown,linkDown:replaced,has:peerOffline,no:emergency")
            // queueStalled：向 m4 塞入不完成不写出的帧，超过 maxAge=0.10s 后 poll 触发 queueStalled
            b.add("sendMsg", node: 1, peer: 4, msgKind: .log, argA: 100, argB: 0, expect: "count:enqueue:1,enqueueKind:0")
            b.elapse(130_000, keepalive: true)
            b.add("poll", node: 1, expect: "linkDown:queueStalled,no:localDisableAndAbort,no:emergency")
            // failNext 写失败直接隔离对应链路；completeNext 正常完成不触发 linkDown
            b.add("sendMsg", node: 1, peer: 4, msgKind: .log, argA: 60, argB: 0, expect: "count:enqueue:1")
            b.add("failNext", node: 1, peer: 4, text: "writeFailed", expect: "linkDown:writeFailed")
            b.add("sendMsg", node: 1, peer: 4, msgKind: .log, argA: 60, argB: 0, expect: "count:enqueue:1")
            b.add("completeNext", node: 1, peer: 4, expect: "boolTrue")
            b.add("poll", node: 1, expect: "no:linkDown")
            return b.plan(requirements: [
                "linkDown.queueOverflow": 3, "linkDown.queueStalled": 1, "linkDown.writeFailed": 1,
                "accepted": 10,
            ])

        default:
            return buildMore2(key: key, b: &b)
        }
    }

    static func buildMore2(key: String, b: inout P2PlanBuilder) -> P2Plan? {
        var b = b
        let allKinds: [P2MKind] = [.ethernet, .wifi, .bluetooth]
        switch key {
        case "rejoinFlow":
            b.bootstrap(memberKinds: [(2, [.ethernet, .wifi]), (3, [.ethernet])])
            let stations: [(UInt32, UInt8?)] = [(1, 3), (2, 0), (3, 1)]
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations, ready: [2]), expect: "boolTrue")
            b.broadcastState(.ready, to: [2, 3], expect: "has:accepted")
            b.add("poll", node: 2, expect: "localReady")
            b.add("updateState", node: 1, text: b.nextSpec(match: 1, phase: 1, stations: stations, parts: [1, 2]), expect: "boolTrue")
            b.broadcastState(.matchStart, to: [2, 3], expect: "has:accepted")
            b.add("poll", node: 2, expect: "localMatchNonNil")
            b.dropAllNet()

            let newAtt = b.initialAttachment(2) + 1
            b.add("prepareRejoin", node: 2, instanceID: newAtt, expect: "count:clearReady:1,count:localDisableAndAbort:1,abort:reconnected,no:emergency,localNotReady,localMatchNil")
            b.add("sendMsg", node: 2, peer: 1, msgKind: .ready, argA: 1, argB: 1, expect: "boolFalse,no:enqueue")
            b.add("makeHB", node: 2, peer: 1, argB: 1, expect: "boolFalse,no:enqueue")
            b.add("makeRejoinSend", node: 2, peer: 1, onlyMask: 0xFF, text: "000123", expect: "rej:rejoinLink,no:enqueue")
            b.add("makeRejoinSend", node: 2, peer: 1, onlyMask: 2, text: "000123", expect: "rej:rejoinLink,no:enqueue")
            // 重连期间旧 instanceID 不能重新注册；新实例 eth2 与 bt1 注册后加入 pendingRejoinLinks
            b.linkOp("registerLink", node: 2, peer: 1, kind: .ethernet, instance: 1, expect: "boolFalse")
            b.linkOp("registerLink", node: 2, peer: 1, kind: .ethernet, instance: 2, expect: "boolTrue")
            b.linkOp("registerLink", node: 2, peer: 1, kind: .bluetooth, instance: 1, expect: "boolTrue")
            // 在 pendingRejoinLinks 内发送真实 .rejoin 帧：只走 eth2 与 bt1（不走旧 wifi1）
            b.add("makeRejoinSend", node: 2, peer: 1, onlyMask: 0xFF, text: "000123", expect: "count:enqueue:2,no:rejected,boolTrue")

            // 房主端先登记 preparePeerRejoin 再注册链路；顺序颠倒/不在集合内的链路拒绝
            b.add("preparePeerRejoin", node: 1, peer: 2, instanceID: newAtt, text: "0:1", expect: "boolFalse")
            b.add("preparePeerRejoin", node: 1, peer: 2, instanceID: newAtt, text: "0:2;2:1", expect: "boolTrue")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .wifi, instance: 5, expect: "boolFalse")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .ethernet, instance: 2, expect: "boolTrue")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .bluetooth, instance: 1, expect: "boolTrue")

            // 成员真实 rejoin 字节到达房主已关联 Aggregator：传输手握边界拒绝 handshakeBoundary
            b.add("deliverDue", node: 1, peer: 2, instanceID: 2, linkKindRaw: 0, argA: 1, expect: "rej:handshakeBoundary,no:accepted")
            b.add("deliverDue", node: 1, peer: 2, instanceID: 2, linkKindRaw: 0, argA: 1, expect: "rej:handshakeBoundary,no:accepted")
            b.dropAllNet()

            // 房主先把状态回大厅并去掉 m2 participants（acceptRejoin 前置状态门禁）
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations), expect: "boolTrue")
            // acceptRejoin 负例：only 为空、attachment 不匹配、only 超出 pending 集合
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt, onlyMask: 0, expect: "rej:rejoinLink,no:enqueue")
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt + 5, onlyMask: 4, expect: "rej:rejoinAttachment,no:enqueue")
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt, onlyMask: 2, expect: "rej:rejoinLink,no:enqueue")
            // 正式 acceptRejoin：only 只取 bt1（pending 子集之一即可），只入队 1 份 joinAccept 到 bt1
            b.add("acceptRejoin", node: 1, peer: 2, instanceID: newAtt, onlyMask: 4, expect: "count:enqueue:1,enqueueKind:2,boolTrue")
            // 先以 peek 方式在 m2 旧 wifi1（不在 m2 pendingRejoinLinks 内）投递 -> rejoinLink 拒绝且不消费包
            b.add("deliverOnLink", node: 2, peer: 1, instanceID: 1, linkKindRaw: 1, argB: 1, expect: "rej:rejoinLink,no:accepted,localNotReady")
            // 在 m2 pending 的 eth2 上投递真实 joinAccept -> 身份/attachment 更新到 8
            b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 0, expect: "has:accepted,has:clearReady,no:emergency,localNotReady,localAtt:\(newAtt)")
            b.dropAllNet()

            // 旧 attachment=7 的消息在房主侧已 < peer.attachmentID(8) -> late(oldAttachment)
            let oldAtt2 = b.initialAttachment(2)
            if let h = p2RefOrdinaryHex(room: b.roomID, sender: 2, membership: b.membershipBytes(2),
                                        att: oldAtt2, mid: 999_001, kind: .ready, body: .ready(true)) {
                b.inject(h, node: 1, peer: 2, linkKindRaw: 0, instanceID: 2,
                         expect: "late:oldAttachment,no:accepted")
            }
            // 显式本机确认前房主置 Ready 也不自动恢复；ackReady 前心跳证明恢复
            b.add("updateState", node: 1, text: b.nextSpec(stations: stations, ready: [2]), expect: "boolTrue")
            b.add("sendMsg", node: 1, peer: 2, msgKind: .ready, argB: 1, onlyMask: 4, expect: "count:enqueue:1")
            b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 0, expect: "has:accepted,localNotReady")
            b.hbExchange(members: [2], rounds: 5)
            b.add("ackReady", node: 2, expect: "boolTrue,localReady")
            b.add("poll", node: 2, expect: "localReady,no:peerOffline,peerAtt:1:\(b.initialAttachment(1))")
            b.add("poll", node: 1, expect: "no:peerOffline,roomAlive")
            return b.plan(requirements: [
                "abort.reconnected": 1, "rej.rejoinLink": 5, "rej.handshakeBoundary": 2,
                "late.oldAttachment": 1, "accepted": 15,
            ])

        case "incidentReplay":
            b.bootstrap(memberKinds: [(2, [.ethernet]), (3, allKinds)])
            // 构造 4 个有序 incident 历史：排序后 [host#50, m2#1, m2#2, m3#1]
            b.add("sendEmergency", node: 1, peer: 2, argA: 50, argB: 1)
            b.add("completeAllOpen", node: 1, peer: 0, expect: "boolTrue")
            if let h1 = p2RefEmergencyHex(room: b.roomID, origin: 2, membership: b.membershipBytes(2), seq: 1),
               let h2 = p2RefEmergencyHex(room: b.roomID, origin: 2, membership: b.membershipBytes(2), seq: 2),
               let h3 = p2RefEmergencyHex(room: b.roomID, origin: 3, membership: b.membershipBytes(3), seq: 1) {
                b.inject(h1, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "count:emergency:1")
                b.add("completeAllOpen", node: 1, peer: 0, expect: "boolTrue")
                b.inject(h2, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1, expect: "count:emergency:1")
                b.add("completeAllOpen", node: 1, peer: 0, expect: "boolTrue")
                b.inject(h3, node: 1, peer: 3, linkKindRaw: 0, instanceID: 1, expect: "count:emergency:1")
                b.add("completeAllOpen", node: 1, peer: 0, expect: "boolTrue")
            }
            b.dropAllNet()

            // maxFrames=2：对 m2（仅 1 条 eth 链路）每批最多入队 2 个 incident
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 0, argB: 0, expect: "count:enqueue:2,replayRemaining:2,replayPending:2,replayNotComplete,replayNoRestartFlag")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "no:enqueue,replayRemaining:2,replayPending:2,replayNotComplete,replayNoRestartFlag")
            b.add("completeNext", node: 1, peer: 2, expect: "boolTrue")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "count:enqueue:1,replayRemaining:1,replayPending:2,replayNotComplete")
            // 写失败触发 replayRequiresReset 并清队列：旧 cursor 被拒，必须从头重启
            b.add("failNext", node: 1, peer: 2, text: "writeFailed", expect: "linkDown:writeFailed")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "rej:incidentReplayRestart,replayRestartFlag,no:enqueue,replayNotComplete")
            // 链路全断时从 nil 重启：清 reset 标记但入队数为 0、remaining=4
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 0, argB: 0, expect: "no:enqueue,replayRemaining:4,replayPending:0,replayNotComplete,replayNoRestartFlag")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .ethernet, instance: 2, expect: "boolTrue")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 0, argB: 0, expect: "count:enqueue:2,replayRemaining:2,replayPending:2")
            b.add("completeAllOpen", node: 1, peer: 2, expect: "boolTrue")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "count:enqueue:2,replayRemaining:0,replayPending:2,replayNotComplete")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "no:enqueue,replayRemaining:0,replayPending:2,replayNotComplete")
            b.add("completeAllOpen", node: 1, peer: 2, expect: "boolTrue")
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 1, argB: 0, expect: "replayComplete,no:enqueue")
            // 非法游标拒绝且不置 requiresRestart
            b.add("incidentReplay", node: 1, peer: 2, instanceID: 2, argB: 0, expect: "rej:incidentReplayCursor,replayNoRestartFlag")

            // 对 3 链路成员 m3：每批全候选链路扇出（2 incidents × 3 links = 6 enqueues），单链路失败整批游标作废
            b.add("incidentReplay", node: 1, peer: 3, instanceID: 0, argB: 0, expect: "count:enqueue:6,replayRemaining:2,replayPending:6")
            b.add("failNext", node: 1, peer: 3, text: "btWriteFail", expect: "has:linkDown")
            b.add("incidentReplay", node: 1, peer: 3, instanceID: 1, argB: 0, expect: "rej:incidentReplayRestart,replayRestartFlag")
            b.add("completeAllOpen", node: 1, peer: 3, expect: "boolTrue")
            b.dropAllNet()
            return b.plan(requirements: [
                "rej.incidentReplayRestart": 2, "rej.incidentReplayCursor": 1,
                "linkDown.writeFailed": 1, "emergency": 3, "enqueue": 40,
            ])

        case "estopLinkSwitch":
            b.bootstrap(memberKinds: [(2, allKinds), (3, allKinds)])
            // 成员 2 发起急停，三链路扇出；传播途中链路切换与迟到重复到达
            b.add("sendEmergency", node: 2, peer: 1, argA: 11, argB: 1, expect: "count:enqueue:3")
            b.add("deliverDue", node: 1, peer: 2, instanceID: 1, linkKindRaw: 0, argA: 1, expect: "count:emergency:1")
            b.removeLinkBothSingle(nodePeer: 2, kinds: [.wifi, .bluetooth], instance: 1)
            b.add("poll", node: 1, expect: "linkDown:removed,no:emergency")
            // m2 侧 wifi 重建新实例（对端 host 未 invalidated，普通实例替换即可）
            b.linkOp("registerLink", node: 2, peer: 1, kind: .wifi, instance: 2, expect: "boolTrue")
            b.linkOp("registerLink", node: 1, peer: 2, kind: .wifi, instance: 2, expect: "boolTrue")
            // 房主对 m3 的扇出三份投递给 m3（只 1 次 .emergency），对 m2 扇出三份投递给 m2（发起者去重 0 次）
            b.add("deliverAll", node: 3, peer: 1, linkKindRaw: 255, expect: "effectCount:1,count:emergency:1")
            b.add("deliverAll", node: 2, peer: 1, linkKindRaw: 255, expect: "effectCount:0,no:emergency")
            // 传播完成后旧急停重复帧再次从 eth/wifi 到达房主：不重复 .emergency，也不重复扇出 enqueue
            if let hex = p2RefEmergencyHex(room: b.roomID, origin: 2, membership: b.membershipBytes(2), seq: 11) {
                b.inject(hex, node: 1, peer: 2, linkKindRaw: 0, instanceID: 1,
                         expect: "effectCount:0,no:emergency,no:enqueue")
                b.inject(hex, node: 1, peer: 2, linkKindRaw: 1, instanceID: 2,
                         expect: "effectCount:0,no:emergency,no:enqueue")
            }
            // 房主收到 m3 发起的不同急停：新 incident 身份独立触发一次 .emergency
            if let hex3 = p2RefEmergencyHex(room: b.roomID, origin: 3, membership: b.membershipBytes(3), seq: 1) {
                b.inject(hex3, node: 1, peer: 3, linkKindRaw: 0, instanceID: 1,
                         expect: "count:emergency:1,has:enqueue")
            }
            // 成员侧收到 originMemberID == host 但 membership 伪造的急停 -> emergencyOrigin 拒绝
            let fakeMem = Array(repeating: UInt8(0xAB), count: 16)
            if let badH = p2RefEmergencyHex(room: b.roomID, origin: 1, membership: fakeMem, seq: 77) {
                b.inject(badH, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:emergencyOrigin,no:emergency,lastPacketUnchanged")
            }
            b.hbExchange(members: [2, 3], rounds: 3)
            b.add("poll", node: 1, expect: "no:localDisableAndAbort,no:emergency")
            return b.plan(requirements: [
                "emergency": 3, "linkDown.removed": 2, "rejected": 1, "accepted": 5,
            ])

        case "versionIncompat":
            b.bootstrap(memberKinds: [(2, [.ethernet, .wifi])])
            b.dropAllNet()
            // 真实 v1 命令帧
            let v1Msgs: [MatchRoomMessage] = [
                .command(.heartbeat(roomID: MatchRoomID(rawValue: b.roomID), memberID: MatchRoomMemberID(rawValue: 2))),
                .command(.leaveRoom(roomID: MatchRoomID(rawValue: b.roomID), memberID: MatchRoomMemberID(rawValue: 2), requestID: 7)),
                .command(.createRoom(requestID: 8, hostName: "V1Host")),
                .command(.setReady(roomID: MatchRoomID(rawValue: b.roomID), memberID: MatchRoomMemberID(rawValue: 2), requestID: 9, ready: true)),
            ]
            for m in v1Msgs {
                if let data = try? MatchRoomFrame.encode(m) {
                    b.inject(P1IndHex.hex(Array(data)), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                             expect: "rej:malformedFrame,no:accepted,no:emergency,lastPacketUnchanged")
                    b.inject(P1IndHex.hex(Array(data)), node: 2, peer: 1, linkKindRaw: 1, instanceID: 1,
                             expect: "rej:malformedFrame,no:accepted,no:emergency,lastPacketUnchanged")
                }
            }
            // 合法 v2 字节改版本号并补好 CRC、改 channel、改 kind、改保留位、改长度
            let baseSt = p2RefState(rev: 1, stations: [(1, 3), (2, 0)])!
            let baseMsgHex = p2RefOrdinaryHex(room: b.roomID, sender: 1, membership: b.membershipBytes(1),
                                              att: b.initialAttachment(1), mid: 880_001,
                                              kind: .snapshot, rev: baseSt.revision, fp: baseSt.fingerprint,
                                              body: .state(baseSt))!
            let baseBytes = P1IndHex.bytes(baseMsgHex)
            for v: UInt8 in [0, 1, 3, 255] {
                var copy = baseBytes
                copy[4] = v
                let fixed = P1IndHex.hex(p2FixCRC(copy))
                b.inject(fixed, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:malformedFrame,no:accepted,no:emergency,lastPacketUnchanged")
            }
            // 版本改成 1 但保留旧 CRC（CRC 也错）-> malformedFrame
            var badCRCCopy = baseBytes
            badCRCCopy[4] = 1
            b.inject(P1IndHex.hex(badCRCCopy), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                     expect: "rej:malformedFrame,lastPacketUnchanged")
            for ch: UInt8 in [3, 9, 255] {
                var copy = baseBytes
                copy[5] = ch
                b.inject(P1IndHex.hex(p2FixCRC(copy)), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:malformedFrame,lastPacketUnchanged")
            }
            var flagsCopy = baseBytes
            flagsCopy[7] = 1
            b.inject(P1IndHex.hex(p2FixCRC(flagsCopy)), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                     expect: "rej:malformedFrame,lastPacketUnchanged")
            for (off, val): (Int, UInt8) in [(8, 0xFF), (9, 0xFF), (9, 0)] {
                var copy = baseBytes
                copy[off] = val
                b.inject(P1IndHex.hex(p2FixCRC(copy)), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:malformedFrame,lastPacketUnchanged")
            }
            // 截断与追加垃圾、超长帧
            for n in [0, 1, 4, 9, 10, 13, 14, baseBytes.count - 1, baseBytes.count - 4] where n >= 0 {
                let slice = Array(baseBytes.prefix(n))
                b.inject(P1IndHex.hex(slice), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:malformedFrame,no:accepted,no:emergency,lastPacketUnchanged")
            }
            b.inject(P1IndHex.hex(baseBytes + [0x00]), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                     expect: "rej:malformedFrame,lastPacketUnchanged")
            b.inject(P1IndHex.hex(baseBytes + [0, 0, 0, 0]), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                     expect: "rej:malformedFrame,lastPacketUnchanged")
            b.inject(P1IndHex.hex(Array(repeating: UInt8(0x55), count: 1025)), node: 2, peer: 1,
                     linkKindRaw: 0, instanceID: 1, expect: "rej:malformedFrame,lastPacketUnchanged")
            // 随机垃圾（固定种子 PRNG）
            var rng = P1IndPRNG(seed: b.seed ^ 0xBAD_C0DE)
            for len in [2, 15, 14, 32, 80, 256, 1024] {
                var g = rng.bytes(len)
                if len >= 5 { g[0] = 0x4D; g[1] = 0x53; g[2] = 0x52; g[3] = 0x4D; g[4] = 2 }
                b.inject(P1IndHex.hex(g), node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:malformedFrame,no:accepted,no:emergency,lastPacketUnchanged")
            }
            // 线格式合法但来源/房间不符的急停帧
            if let wrongRoom = p2RefEmergencyHex(room: b.roomID + 1, origin: 1, membership: b.membershipBytes(1), seq: 5) {
                b.inject(wrongRoom, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:emergencySource,no:emergency,lastPacketUnchanged")
            }
            if let foreignMem = p2RefEmergencyHex(room: b.roomID, origin: 1,
                                                  membership: Array(repeating: UInt8(0xCD), count: 16), seq: 6) {
                b.inject(foreignMem, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "rej:emergencyOrigin,no:emergency,lastPacketUnchanged")
            }
            // 成员侧收到房主中继的其他成员（origin=5）急停是合法的 -> .emergency（证明未过严误杀）
            if let relayOther = p2RefEmergencyHex(room: b.roomID, origin: 5,
                                                  membership: Array(repeating: UInt8(0x5A), count: 16), seq: 3) {
                b.inject(relayOther, node: 2, peer: 1, linkKindRaw: 0, instanceID: 1,
                         expect: "count:emergency:1")
            }
            // 注入后正常会话仍完全健康可用
            b.hbExchange(members: [2], rounds: 4)
            b.add("poll", node: 2, expect: "no:peerOffline,no:localDisableAndAbort,no:emergency,roomAlive")
            b.sendOneToHost(from: 2, kind: .ready, argA: 1, expect: "count:accepted:1")
            return b.plan(requirements: [
                "rej.malformedFrame": 35, "rej.emergencyOrigin": 1, "rej.emergencySource": 1,
                "emergency": 1, "accepted": 5,
            ])

        default:
            return nil
        }
    }
}

private extension P2PlanBuilder {
    mutating func sendMsgToAll(_ kind: MatchRoomMultilinkProtocol.MessageKind, members: [UInt32],
                               expectM2: String, expectOther: String) {
        for m in members {
            add("sendMsg", node: 1, peer: m, msgKind: kind, argB: 1, onlyMask: 0xFF)
            add("deliverAll", node: m, peer: 1, linkKindRaw: 255, expect: m == 2 ? expectM2 : expectOther)
        }
    }

    mutating func removeLinkBothSingle(nodePeer m: UInt32, kinds: [P2MKind], instance: UInt64) {
        removeLinksBoth(hostPeer: m, kinds: kinds, instance: instance)
    }
}
