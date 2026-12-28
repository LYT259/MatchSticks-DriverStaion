import Foundation
import DSCore

// Stage B-P2 正式测试套件：全部直接驱动 beta 上真实 MatchRoomMultilinkPathRegistry 与
// MatchRoomMultilinkAggregator。离线证据复核、数万次链路注册表差分、直接 API/门禁契约断言、
// 敌对字节洪水与证据负例均不修改任何生产文件。

private let p2TestRoomRaw: UInt64 = 424_242
private let p2TestLimits = MatchRoomMultilinkPath.Limits(maxFrames: 64, maxBytes: 65_536, maxAge: 5.0)
private let p2TestTimings = MatchRoomMultilinkAggregator.Timings(
    heartbeatInterval: 0.05, proofLifetime: 0.25, peerTimeout: 0.6, stateConfirmationTimeout: 2.0)

private func p2MemBytes(_ m: UInt32) -> [UInt8] {
    var b = (0..<16).map { UInt8(truncatingIfNeeded: Int(m) &* 37 &+ $0 &* 13 &+ 11) }
    b[0] = UInt8(truncatingIfNeeded: m &+ 1)
    return b
}

private func p2Mem(_ m: UInt32) -> MatchRoomMultilinkProtocol.MembershipID {
    MatchRoomMultilinkProtocol.MembershipID(bytes: p2MemBytes(m))!
}

private func p2L(_ member: UInt32, _ kind: P2MKind = .ethernet, _ inst: UInt64 = 1) -> MatchRoomMultilinkPath.LinkID {
    MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: member), kind: kind, instanceID: inst)
}

private func p2NewAgg(_ local: UInt32, att: UInt64? = nil,
                      limits: MatchRoomMultilinkPath.Limits = p2TestLimits,
                      dedup: Int = 64) -> MatchRoomMultilinkAggregator {
    MatchRoomMultilinkAggregator(roomID: MatchRoomID(rawValue: p2TestRoomRaw),
                                 localMemberID: MatchRoomMemberID(rawValue: local),
                                 localMembershipID: p2Mem(local),
                                 localAttachmentID: att ?? UInt64(local),
                                 timings: p2TestTimings, queueLimits: limits, dedupWindow: dedup)
}

private func p2ProdState(_ ref: P1RState) -> MatchRoomMultilinkProtocol.State {
    p1RStateToProd(ref)!
}

private func p2Lobby(memberIDs: [UInt32], stations: [UInt32: UInt8] = [:],
                     ready: [UInt32] = [], rev: UInt64 = 1) -> MatchRoomMultilinkProtocol.State {
    let st: [(UInt32, UInt8?)] = memberIDs.sorted().map { ($0, stations[$0] ?? nil) }
    return p2ProdState(p2RefState(rev: rev, stations: st, ready: ready)!)
}

private func p2EncodeData(_ frame: MatchRoomMultilinkProtocol.Frame) -> Data {
    (try? MatchRoomMultilinkCodec.encode(frame))!
}

private func p2Outbounds(_ effects: [MatchRoomMultilinkEffect]) -> [MatchRoomMultilinkPath.Outbound] {
    effects.compactMap { if case .enqueue(let o) = $0 { return o }; return nil }
}

private func p2CountEffect(_ effects: [MatchRoomMultilinkEffect], _ pred: (MatchRoomMultilinkEffect) -> Bool) -> Int {
    effects.filter(pred).count
}

private func p2TempDir(_ label: String) -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("p2-prod-ind-\(label)-\(UUID().uuidString)")
}

private func p2ReadObj(_ dir: String, _ name: String) -> [String: Any]? {
    let p = (dir as NSString).appendingPathComponent(name)
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { return nil }
    return P1IndJSON.parseJSONObject(d)
}

private func p2WriteObj(_ dir: String, _ name: String, _ obj: [String: Any]) {
    let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    try! d.write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name)))
}

private func p2ReadRows(_ dir: String) -> [[String: Any]]? {
    let p = (dir as NSString).appendingPathComponent("records.jsonl")
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { return nil }
    return P1IndJSON.parseJSONLStrict(d).rows
}

private func p2WriteRows(_ dir: String, _ rows: [[String: Any]]) {
    let p = (dir as NSString).appendingPathComponent("records.jsonl")
    try! P1IndJSON.makeJSONL(rows).write(to: URL(fileURLWithPath: p))
}

private func p2CopyDir(_ src: String, _ dst: String) {
    try? FileManager.default.removeItem(atPath: dst)
    try! FileManager.default.copyItem(atPath: src, toPath: dst)
}

private func p2DirBytes(_ dir: String) -> [String: Data] {
    var out: [String: Data] = [:]
    for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
        if let d = try? Data(contentsOf: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name))) {
            out[name] = d
        }
    }
    return out
}

// MARK: - 1. PathRegistry 独立参考模型数万次差分 + 配置合法性边界

func indP2ProdPathDifferentialTests() {
    // Limits / Timings 合法性不等式边界（只读 isValid，绝不把非法参数传给 precondition init）
    let L = MatchRoomMultilinkPath.Limits.self
    check(L.init(maxFrames: 0, maxBytes: 10, maxAge: 1).isValid == false, "Limits maxFrames=0 invalid")
    check(L.init(maxFrames: 1, maxBytes: 0, maxAge: 1).isValid == false, "Limits maxBytes=0 invalid")
    check(L.init(maxFrames: 1, maxBytes: 10, maxAge: 0).isValid == false, "Limits maxAge=0 invalid")
    check(L.init(maxFrames: 1, maxBytes: 10, maxAge: -0.1).isValid == false, "Limits negative maxAge invalid")
    check(L.init(maxFrames: 1, maxBytes: 10, maxAge: .infinity).isValid == false, "Limits infinite maxAge invalid")
    check(L.init(maxFrames: 1, maxBytes: 10, maxAge: .nan).isValid == false, "Limits NaN maxAge invalid")
    check(L.init(maxFrames: 1, maxBytes: 10, maxAge: 0.001).isValid, "Limits smallest positive values valid")

    let T = MatchRoomMultilinkAggregator.Timings.self
    check(T.init(heartbeatInterval: 0, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 1).isValid == false,
          "Timings heartbeatInterval=0 invalid")
    check(T.init(heartbeatInterval: 0.3, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 1).isValid == false,
          "Timings proofLifetime == heartbeatInterval rejected (strict >)")
    check(T.init(heartbeatInterval: 0.1, proofLifetime: 0.8, peerTimeout: 0.8, stateConfirmationTimeout: 1).isValid == false,
          "Timings peerTimeout == proofLifetime rejected (strict >)")
    check(T.init(heartbeatInterval: 1.0, proofLifetime: 2.0, peerTimeout: 3.0, stateConfirmationTimeout: 1.0).isValid == false,
          "Timings stateConfirmationTimeout == heartbeatInterval rejected (strict >)")
    check(T.init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 1).isValid,
          "Timings valid strict inequalities accepted")
    check(T.init(heartbeatInterval: 0.1, proofLifetime: .nan, peerTimeout: 0.8, stateConfirmationTimeout: 1).isValid == false,
          "Timings NaN proofLifetime invalid")

    // 预构造独立参考编码帧池（含关键/非关键/急停/边界长度/非法帧）
    func makeOrdFrame(sender: UInt32, kind: MatchRoomMultilinkProtocol.MessageKind,
                      payloadLen: Int, mid: UInt64, readyVal: Bool = true) -> MatchRoomMultilinkProtocol.Frame {
        let att = UInt64(sender == 1 ? 1 : sender)
        var body: P1RBody
        switch kind {
        case .log, .diagnostic:
            body = .data((0..<payloadLen).map { UInt8(truncatingIfNeeded: $0 &+ Int(sender)) })
        case .ready:
            if sender == 1 {
                let st = p2RefState(rev: 1, stations: [(1, 3), (2, 0), (3, 1), (4, 2)])!
                body = .state(st)
            } else {
                body = .ready(readyVal)
            }
        default:
            body = .data((0..<Swift.max(1, payloadLen)).map { UInt8(truncatingIfNeeded: $0) })
            if kind == .safetyState && sender != 1 {
                body = .safety(P1RSafetyReport(conn: 0, link: 0, estop: 1))
            } else if kind != .safetyState {
                // 用 log/diagnostic 承载普通数据，避免 envelope 不匹配
                return makeOrdFrame(sender: sender, kind: payloadLen % 2 == 0 ? .log : .diagnostic,
                                    payloadLen: payloadLen, mid: mid, readyVal: readyVal)
            }
        }
        let dir: UInt8 = (sender == 1 && kind != .join) ? 1 : 0
        let m = P1RMessage(dirRaw: dir, room: p2TestRoomRaw, sender: sender, membership: p2MemBytes(sender),
                           attachment: att, messageID: mid, kindRaw: kind.rawValue,
                           revision: 0, fingerprint: 0, body: body)
        // ready host .state 需要 envelope revision/fingerprint 匹配
        var msg = m
        if kind == .ready && sender == 1, case .state(let s) = body {
            msg.revision = s.revision; msg.fingerprint = s.fingerprint
        }
        if kind == .safetyState && sender == 1 {
            let st = p2RefState(rev: 1, stations: [(1, 3), (2, 0), (3, 1), (4, 2)])!
            msg = P1RMessage(dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1),
                             attachment: 1, messageID: mid, kindRaw: kind.rawValue,
                             revision: st.revision, fingerprint: st.fingerprint, body: .state(st))
        }
        let f = P1RFrame.ordinary(msg).toProd()!
        return f
    }

    var frames: [MatchRoomMultilinkProtocol.Frame] = []
    var fseed: UInt64 = 1
    for m: UInt32 in [1, 2, 3, 4] {
        for len in [1, 20, 80, 200] {
            fseed += 1
            frames.append(makeOrdFrame(sender: m, kind: m == 1 ? .log : .log, payloadLen: len, mid: fseed))
            fseed += 1
            frames.append(makeOrdFrame(sender: m, kind: m == 1 ? .diagnostic : .diagnostic, payloadLen: len, mid: fseed))
        }
        if m != 1 {
            fseed += 1
            frames.append(makeOrdFrame(sender: m, kind: .ready, payloadLen: 0, mid: fseed, readyVal: true))
            fseed += 1
            frames.append(makeOrdFrame(sender: m, kind: .safetyState, payloadLen: 0, mid: fseed))
        }
        fseed += 1
        frames.append(.emergency(MatchRoomMultilinkProtocol.Incident(
            roomID: MatchRoomID(rawValue: p2TestRoomRaw), originMemberID: MatchRoomMemberID(rawValue: m),
            originMembershipID: p2Mem(m), incidentSequence: fseed)))
    }
    // 房主 .state 帧与非房主畸形帧（sender 为成员但 kind=join 等 -> isWellFormed false -> encode 抛错）
    frames.append(makeOrdFrame(sender: 1, kind: .ready, payloadLen: 0, mid: 99_001))
    frames.append(makeOrdFrame(sender: 1, kind: .safetyState, payloadLen: 0, mid: 99_002))
    let malformedMsg = MatchRoomMultilinkProtocol.Message(
        direction: .memberToHost,
        key: MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0), senderID: MatchRoomMemberID(rawValue: 2),
                                                   membershipID: p2Mem(2), attachmentID: 2, messageID: 5),
        kind: .ready, revision: 0, stateFingerprint: 0, body: .readyRequest(true))
    frames.append(.ordinary(malformedMsg))

    let limitsProfiles: [MatchRoomMultilinkPath.Limits] = [
        MatchRoomMultilinkPath.Limits(maxFrames: 3, maxBytes: 4096, maxAge: 0.05),
        MatchRoomMultilinkPath.Limits(maxFrames: 8, maxBytes: 700, maxAge: 0.02),
        MatchRoomMultilinkPath.Limits(maxFrames: 1, maxBytes: 160, maxAge: 0.01),
        MatchRoomMultilinkPath.Limits(maxFrames: 5, maxBytes: 2600, maxAge: 1.0),
    ]

    var cov: [String: Int] = [:]
    func bump(_ k: String) { cov[k, default: 0] += 1 }

    var totalOps = 0
    var mismatches = 0
    for (pIdx, limits) in limitsProfiles.enumerated() {
        for sIdx in 0..<3 {
            var rng = P1IndPRNG(seed: UInt64(0xC0FFEE) &+ UInt64(pIdx * 100) &+ UInt64(sIdx))
            var prod = MatchRoomMultilinkPathRegistry(limits: limits)
            var ref = P2RefPathRegistry(limits: limits)
            var now: TimeInterval = 10.0
            var knownLinks: [MatchRoomMultilinkPath.LinkID] = []
            var instByKindMember: [String: UInt64] = [:]
            var outboundPool: [UInt64] = []
            let members: [UInt32] = [2, 3, 4]

            func recordOutIDs(_ effs: [MatchRoomMultilinkPath.Effect]) {
                for e in effs {
                    if case .enqueue(let o) = e {
                        outboundPool.append(o.id)
                    }
                }
                if outboundPool.count > 400 { outboundPool.removeFirst(outboundPool.count - 400) }
            }

            let opsCount = 6000
            for stepIdx in 0..<opsCount {
                now += Double(rng.int(0, 25)) / 1000.0
                var useNow = now
                let choice = rng.int(0, 1000)
                var prodEffects: [MatchRoomMultilinkPath.Effect] = []
                var refEffects: [MatchRoomMultilinkPath.Effect] = []
                var boolProd: Bool? = nil
                var boolRef: Bool? = nil
                var didCompareEffects = true

                switch choice {
                case 0..<95, 950..<965:
                    let m = members[rng.int(0, members.count)]
                    let kind = P2MKind(rawValue: UInt8(rng.int(0, 3)))!
                    let mk = "\(m):\(kind.rawValue)"
                    let curHigh = instByKindMember[mk] ?? 0
                    let mode = rng.int(0, 10)
                    let inst: UInt64
                    if mode == 0 { inst = 0 }
                    else if mode < 4, curHigh > 1 { inst = curHigh - UInt64(rng.int(0, Int(curHigh))) }
                    else if mode < 7, curHigh >= 1 { inst = curHigh }
                    else { inst = curHigh + UInt64(rng.int(1, 4)) }
                    instByKindMember[mk] = Swift.max(curHigh, inst)
                    let lid = MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: m), kind: kind, instanceID: inst)
                    if !knownLinks.contains(lid) { knownLinks.append(lid) }
                    if rng.chance(1, 100) { useNow = rng.chance(1, 2) ? .infinity : .nan }
                    boolProd = prod.register(lid, at: useNow)
                    boolRef = ref.register(lid, at: useNow)
                    bump("register")
                case 95..<150:
                    let m = members[rng.int(0, members.count)]
                    let kind = P2MKind(rawValue: UInt8(rng.int(0, 3)))!
                    let mk = "\(m):\(kind.rawValue)"
                    let inst = (instByKindMember[mk] ?? 0) + UInt64(rng.int(1, 4))
                    instByKindMember[mk] = Swift.max(instByKindMember[mk] ?? 0, inst)
                    let lid = MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: m), kind: kind, instanceID: inst)
                    if !knownLinks.contains(lid) { knownLinks.append(lid) }
                    boolProd = prod.registerConnecting(lid, at: useNow)
                    boolRef = ref.registerConnecting(lid, at: useNow)
                    bump("registerConnecting")
                case 150..<220:
                    let lid = knownLinks.isEmpty ? p2L(2) : knownLinks[rng.int(0, knownLinks.count)]
                    if rng.chance(1, 50) { useNow = .infinity }
                    boolProd = prod.markAvailable(lid, at: useNow)
                    boolRef = ref.markAvailable(lid, at: useNow)
                    bump("markAvailable")
                case 220..<280:
                    let lid = knownLinks.isEmpty ? p2L(2) : knownLinks[rng.int(0, knownLinks.count)]
                    prod.remove(lid, at: useNow)
                    ref.remove(lid, at: useNow)
                    didCompareEffects = false
                    bump("remove")
                case 280..<320:
                    let lid = knownLinks.isEmpty ? p2L(2) : knownLinks[rng.int(0, knownLinks.count)]
                    prod.notePacket(on: lid, at: useNow)
                    ref.notePacket(on: lid, at: useNow)
                    didCompareEffects = false
                    bump("notePacket")
                case 320..<610:
                    let frame = frames[rng.int(0, frames.count)]
                    let targetM: UInt32
                    switch frame {
                    case .ordinary(let msg):
                        targetM = msg.key.senderID.rawValue == 1 ? members[rng.int(0, members.count)] : msg.key.senderID.rawValue
                    case .emergency(let inc):
                        targetM = inc.originMemberID.rawValue == 1 ? members[rng.int(0, members.count)] : inc.originMemberID.rawValue
                    }
                    let useTo: MatchRoomMemberID = MatchRoomMemberID(rawValue: targetM)
                    let peerLinks = knownLinks.filter { $0.memberID == useTo }
                    var onlySet: Set<MatchRoomMultilinkPath.LinkID>? = nil
                    if rng.chance(2, 5) {
                        var s: Set<MatchRoomMultilinkPath.LinkID> = []
                        for l in peerLinks where rng.chance(1, 2) { s.insert(l) }
                        onlySet = s
                        bump("send.only")
                    }
                    if rng.chance(2, 100) { useNow = rng.chance(1, 2) ? .infinity : .nan }
                    prodEffects = prod.send(frame, to: useTo, only: onlySet, at: useNow)
                    refEffects = ref.send(frame, to: useTo, only: onlySet, at: useNow)
                    recordOutIDs(prodEffects)
                    bump("send")
                case 610..<710:
                    let oid = outboundPool.isEmpty ? UInt64(rng.int(1, 50)) : outboundPool[rng.int(0, outboundPool.count)]
                    if rng.chance(1, 50) { useNow = .infinity }
                    boolProd = prod.complete(oid, at: useNow)
                    boolRef = ref.complete(oid, at: useNow)
                    didCompareEffects = false
                    bump("complete")
                    if boolProd == true { bump("complete.true") }
                case 710..<800:
                    let oid = outboundPool.isEmpty ? UInt64(rng.int(1, 50)) : outboundPool[rng.int(0, outboundPool.count)]
                    let reasons = ["writeFailed", "btTimeout", "tcpReset"]
                    let r = reasons[rng.int(0, reasons.count)]
                    prodEffects = prod.fail(oid, at: useNow, reason: r)
                    refEffects = ref.fail(oid, at: useNow, reason: r)
                    bump("fail")
                    if !prodEffects.isEmpty { bump("fail.nonEmpty") }
                case 800..<870:
                    let m = members[rng.int(0, members.count)]
                    let retain: Set<UInt64>? = rng.chance(1, 2)
                        ? nil
                        : Set((0..<rng.int(0, 6)).map { _ in outboundPool.isEmpty ? UInt64(1) : outboundPool[rng.int(0, outboundPool.count)] })
                    prod.markProtocolConflict(for: MatchRoomMemberID(rawValue: m), reason: "messageConflict", retainOutboundIDs: retain)
                    ref.markProtocolConflict(for: MatchRoomMemberID(rawValue: m), reason: "messageConflict", retainIDs: retain)
                    didCompareEffects = false
                    bump("markConflict")
                    if retain != nil { bump("markConflict.retain") }
                case 870..<935:
                    prodEffects = prod.poll(at: useNow)
                    refEffects = ref.poll(at: useNow)
                    for e in prodEffects {
                        if case .linkDown(_, let r) = e { bump("pollDown." + r) }
                    }
                    bump("poll")
                case 935..<955:
                    let m = members[rng.int(0, members.count)]
                    prod.removePeer(memberID: MatchRoomMemberID(rawValue: m))
                    ref.removePeer(memberID: MatchRoomMemberID(rawValue: m))
                    didCompareEffects = false
                    bump("removePeer")
                default:
                    // 强制高压溢出场景：对同一 member 连续 send 不 complete
                    let m = members[rng.int(0, members.count)]
                    let frame = frames[rng.int(0, frames.count)]
                    prodEffects = prod.send(frame, to: MatchRoomMemberID(rawValue: m), at: useNow)
                    refEffects = ref.send(frame, to: MatchRoomMemberID(rawValue: m), at: useNow)
                    recordOutIDs(prodEffects)
                    bump("send")
                    bump("forcedSend")
                }

                totalOps += 1
                if didCompareEffects, prodEffects != refEffects {
                    mismatches += 1
                    if mismatches <= 5 {
                        print("  [P2-DIFF-EFFECT] p=\(pIdx) s=\(sIdx) i=\(stepIdx) prod=\(prodEffects.map { String(describing: $0) }) ref=\(refEffects.map { String(describing: $0) })")
                    }
                }
                if let bp = boolProd, let br = boolRef, bp != br {
                    mismatches += 1
                    if mismatches <= 5 {
                        print("  [P2-DIFF-BOOL] p=\(pIdx) s=\(sIdx) i=\(stepIdx) prod=\(bp) ref=\(br)")
                    }
                }
                for m in members {
                    if prod.availableLinks(for: MatchRoomMemberID(rawValue: m)) != ref.availableLinks(for: MatchRoomMemberID(rawValue: m))
                        || prod.snapshot(for: MatchRoomMemberID(rawValue: m)) != ref.snapshot(for: MatchRoomMemberID(rawValue: m)) {
                        mismatches += 1
                        if mismatches <= 5 {
                            print("  [P2-DIFF-SNAPSHOT] p=\(pIdx) s=\(sIdx) i=\(stepIdx) m=\(m) prod=\(prod.snapshot(for: MatchRoomMemberID(rawValue: m))) ref=\(ref.snapshot(for: MatchRoomMemberID(rawValue: m)))")
                        }
                    }
                }
            }
        }
    }

    check(mismatches == 0, "PathRegistry differential 72,000 random ops exact match across 4 limit profiles (mismatches=\(mismatches))")
    check(totalOps == 72_000, "PathRegistry differential executed expected operation count")
    for key in ["register", "registerConnecting", "markAvailable", "remove", "notePacket", "send", "send.only",
                "complete", "complete.true", "fail", "fail.nonEmpty", "markConflict", "markConflict.retain",
                "poll", "removePeer"] {
        check((cov[key] ?? 0) > 50, "PathRegistry differential non-vacuity coverage \(key) > 50 (got \(cov[key] ?? 0))")
    }
    for key in ["pollDown.queueStalled", "pollDown.replaced", "pollDown.messageConflict"] {
        check((cov[key] ?? 0) > 0, "PathRegistry differential branch coverage \(key) > 0 (got \(cov[key] ?? 0))")
    }
}

// MARK: - 2. 故障矩阵生产证据：18 场景 × 2 种子，确定性、磁盘离线重放与导出复核

func indP2ProdFaultMatrixTests() {
    check(P2ScriptCatalog.scenarioKeys.count == 18 && Set(P2ScriptCatalog.scenarioKeys).count == 18,
          "P2 scenario catalog has 18 distinct scenarios")
    check(Set(P2ScriptCatalog.allCatalogIDs()).count == 18, "P2 catalog IDs are unique")

    let sha = P1IndSHA.evidenceSHA()
    let exportRoot = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_P2_EVIDENCE_DIR"]
    var allTempDirs: [String] = []
    var grandSteps = 0

    for (idx, key) in P2ScriptCatalog.scenarioKeys.enumerated() {
        let catalogID = P2ScriptCatalog.catalogID(for: key)
        for (sTag, seed) in [("seedA", UInt64(0xB2B2_0001) &+ UInt64(idx) &* 7919), ("seedB", UInt64(0xB2B2_9999) &+ UInt64(idx) &* 104729)] {
            guard let plan = P2ScriptCatalog.regenerate(catalogID: catalogID, seed: seed) else {
                check(false, "P2 catalog regenerate non-nil for \(catalogID)")
                continue
            }
            check(plan.steps.count >= 30, "P2 plan non-trivial step count (\(key) \(plan.steps.count))")
            for st in plan.steps {
                if !P2Executor.supportedOps.contains(st.op) {
                    check(false, "P2 step op registered in executor: \(st.op)")
                }
                if st.node != 0, !plan.nodes.contains(where: { $0.member == st.node }) {
                    check(false, "P2 step node has config: \(st.node) in \(key)")
                }
            }
            let out1 = P2RunAndVerify.run(plan, runSHA: sha)
            if out1.naturalVerdict != "pass" {
                let failedRows = out1.records.filter { P1IndJSON.bool($0, "ok") == false }
                print("  [P2-FAIL-SUMMARY] \(key) \(sTag) natural=\(out1.naturalVerdict) failed=\(failedRows.count)/\(plan.steps.count) unmet=\(out1.unmetRequirements)")
                for r in failedRows.prefix(6) {
                    print("    idx=\(r["index"] ?? -1) op=\(r["op"] ?? "") expect=\(r["expect"] ?? "") checks=\(r["failedChecks"] ?? [])")
                    if let eff = r["effects"] as? [String] { print("      eff=\(eff.prefix(8))") }
                }
            }
            check(out1.naturalVerdict == "pass" && out1.unmetRequirements.isEmpty,
                  "P2 production matrix online pass (\(key) \(sTag), steps=\(plan.steps.count))")

            // 同计划独立两次运行逐字节一致（可控时钟 + 固定种子确定性）
            let out2 = P2RunAndVerify.run(plan, runSHA: sha)
            check(P1IndJSON.makeJSONL(out1.records) == P1IndJSON.makeJSONL(out2.records)
                  && P2RunAndVerify.canonicalData(out1.faultTimeline) == P2RunAndVerify.canonicalData(out2.faultTimeline),
                  "P2 production matrix deterministic byte-identical replay (\(key) \(sTag))")

            let dir = p2TempDir("\(key)-\(sTag)")
            allTempDirs.append(dir)
            do {
                try P2IndBundleIO.write(dir: dir, out: out1)
            } catch {
                check(false, "P2 evidence write failed (\(key)): \(error)")
                continue
            }
            let before = p2DirBytes(dir)
            let report = P2RunAndVerify.verify(dir: dir)
            if report.verdict != .pass || !report.problems.isEmpty {
                print("  [P2-VERIFY-PROB] \(key) \(sTag) verdict=\(report.verdict.rawValue) probs=\(report.problems.prefix(5))")
            }
            check(report.verdict == .pass && report.problems.isEmpty && report.failedCount == 0
                  && report.checkedCount == plan.steps.count,
                  "P2 evidence passes full offline production replay from disk (\(key) \(sTag), steps=\(plan.steps.count))")
            let target = P2RunAndVerify.targetKindProduction
            check(report.allowsClaimingProductionPass(expectedTargetKind: target)
                  && !report.allowsClaimingProductionPass(expectedTargetKind: "production")
                  && !report.allowsClaimingProductionPass(expectedTargetKind: "p0-simulation-model")
                  && !report.allowsClaimingProductionPass(expectedTargetKind: "production-p1-protocol")
                  && !report.allowsClaimingProductionPass(expectedTargetKind: "production-p4-safety")
                  && !report.allowsClaimingProductionPass(expectedTargetKind: ""),
                  "P2 evidence allows claiming ONLY exact P2 scope (\(key) \(sTag))")
            check(p2DirBytes(dir) == before, "P2 offline verification never mutates evidence directory")
            check(before.count == 5, "P2 bundle contains exactly 5 evidence files")

            if let root = exportRoot, !root.isEmpty {
                let label = "\(key)-\(sTag)"
                let dst = (root as NSString).appendingPathComponent(label)
                p2CopyDir(dir, dst)
                let rArchive = P2RunAndVerify.verify(dir: dst)
                check(rArchive.verdict == .pass && rArchive.problems.isEmpty
                      && rArchive.allowsClaimingProductionPass(expectedTargetKind: target),
                      "P2 exported archive copy re-verifies .pass in place (\(label))")
                let reportsDir = (root as NSString).appendingPathComponent("offline-reports")
                try? FileManager.default.createDirectory(atPath: reportsDir, withIntermediateDirectories: true)
                let reportObj: [String: Any] = [
                    "label": label, "catalogID": catalogID, "seed": NSNumber(value: seed),
                    "verdict": rArchive.verdict.rawValue, "targetKind": rArchive.targetKind,
                    "runSHA": rArchive.runSHA, "checkedCount": rArchive.checkedCount,
                    "failedCount": rArchive.failedCount, "allowsClaimingP2": true,
                    "scope": "P2 simulation only; real network, physical six-PC and robot bench not verified",
                ]
                if let d = try? JSONSerialization.data(withJSONObject: reportObj, options: [.sortedKeys]) {
                    try? d.write(to: URL(fileURLWithPath: (reportsDir as NSString).appendingPathComponent("\(label).json")))
                }
            }
            grandSteps += plan.steps.count

            // 额外 3 个纯内存种子重放（不写磁盘），确认非空故障要求不依赖特定种子运气
            for extraIdx in 0..<3 {
                let extraSeed = UInt64(0xE200_0000) &+ UInt64(idx) &* 131 &+ UInt64(extraIdx) &* 9973
                if let extraPlan = P2ScriptCatalog.regenerate(catalogID: catalogID, seed: extraSeed) {
                    let extraOut = P2RunAndVerify.run(extraPlan, runSHA: sha)
                    if extraOut.naturalVerdict != "pass" {
                        let badRows = extraOut.records.filter { P1IndJSON.bool($0, "ok") == false }
                        print("  [P2-EXTRA-SEED-FAIL] \(key) seed=\(extraSeed) natural=\(extraOut.naturalVerdict) unmet=\(extraOut.unmetRequirements)")
                        for r in badRows.prefix(3) {
                            print("    extra idx=\(r["index"] ?? -1) op=\(r["op"] ?? "") checks=\(r["failedChecks"] ?? [])")
                        }
                    }
                    check(extraOut.naturalVerdict == "pass" && extraOut.unmetRequirements.isEmpty,
                          "P2 production matrix passes extra seed \(extraIdx + 1) in-memory (\(key), seed=\(extraSeed))")
                } else {
                    check(false, "extra seed plan regenerate \(key)")
                }
            }
        }
    }

    var leftover = 0
    for d in allTempDirs {
        try? FileManager.default.removeItem(atPath: d)
        if FileManager.default.fileExists(atPath: d) { leftover += 1 }
    }
    check(leftover == 0, "P2 matrix temporary evidence directories fully cleaned (leftover=\(leftover))")
    print("  P2 production matrix total verified steps across 36 bundles: \(grandSteps)")
}


// MARK: - 3. 生命周期 / 授权作用域 / 状态门禁 / 补送与重连直接契约测试

private struct P2TestPair {
    var host: MatchRoomMultilinkAggregator
    var member: MatchRoomMultilinkAggregator
    var m: UInt32
    var hostLink: MatchRoomMultilinkPath.LinkID
    var memberLink: MatchRoomMultilinkPath.LinkID
}

private func p2MakePair(m: UInt32 = 2, kinds: [P2MKind] = [.ethernet],
                        memberIDsInState: [UInt32]? = nil,
                        attachM: UInt64? = nil, attachHost: UInt64? = nil,
                        dedup: Int = 64) -> P2TestPair {
    let localAttM = attachM ?? UInt64(m)
    let localAttH = attachHost ?? 1
    var host = p2NewAgg(1, att: localAttH, dedup: dedup)
    var member = p2NewAgg(m, att: localAttM, dedup: dedup)
    let a1 = host.addPeer(memberID: MatchRoomMemberID(rawValue: m), membershipID: p2Mem(m), attachmentID: localAttM, at: 0)
    let a2 = member.addPeer(memberID: .host, membershipID: p2Mem(1), attachmentID: localAttH, at: 0)
    check(a1 && a2, "direct pair addPeer both directions")
    for k in kinds {
        let r1 = host.registerLink(p2L(m, k, 1), at: 0)
        let r2 = member.registerLink(p2L(1, k, 1), at: 0)
        check(r1 && r2, "direct pair registerLink both ends")
    }
    let ids = memberIDsInState ?? [1, m]
    let stDict: [UInt32: UInt8] = [1: 3, 2: 0, 3: 1, 4: 2]
    let lobby = p2Lobby(memberIDs: ids, stations: stDict, rev: 1)
    check(host.updateAuthoritativeState(lobby, at: 0.01), "direct pair host initial lobby state")
    if let msg = host.makeStateMessage(.snapshot) {
        let outs = p2Outbounds(host.send(.ordinary(msg), to: MatchRoomMemberID(rawValue: m), only: Set([p2L(m, kinds[0], 1)]), at: 0.02))
        if let first = outs.first {
            let eff = member.receive(first.encoded, on: p2L(1, kinds[0], 1), at: 0.02)
            check(p2CountEffect(eff) { if case .accepted = $0 { return true }; return false } == 1,
                  "direct pair member receives initial state")
        }
        for o in outs { host.completeOutbound(o.id, at: 0.02) }
    }
    return P2TestPair(host: host, member: member, m: m,
                      hostLink: p2L(m, kinds[0], 1), memberLink: p2L(1, kinds[0], 1))
}

private func p2RefOrdData(_ msg: P1RMessage) -> Data {
    Data(P1RWire.encode(.ordinary(msg))!)
}

func indP2ProdLifecycleDirectTests() {
    // 星形角色与配置/工厂门禁
    do {
        var pair = p2MakePair(m: 2)
        check(!pair.member.addPeer(memberID: MatchRoomMemberID(rawValue: 3), membershipID: p2Mem(3), attachmentID: 3, at: 1),
              "member cannot add another member as peer (star topology)")
        check(!pair.member.removePeer(memberID: .host), "non-host cannot removePeer")
        check(!pair.member.updateAuthoritativeState(p2Lobby(memberIDs: [1, 2], rev: 9), at: 1),
              "non-host cannot updateAuthoritativeState")
        check(pair.member.makeStateMessage(.snapshot) == nil, "non-host makeStateMessage nil")
        check(pair.host.registerLink(p2L(9, .ethernet, 1), at: 1) == false, "registerLink to unknown peer fails")
        let someMsg = pair.host.makeMessage(.log, body: .data(Data([1, 2, 3])))!
        check(pair.host.send(.ordinary(someMsg), to: MatchRoomMemberID(rawValue: 9), at: 1) == [.rejected("unknownPeer")],
              "send to unknown peer rejected")

        for forbidden: MatchRoomMultilinkProtocol.MessageKind in [.join, .rejoin, .joinAccept, .heartbeat] {
            check(pair.host.makeMessage(forbidden, body: .readyRequest(false)) == nil,
                  "makeMessage forbidden kind \(forbidden.rawValue) returns nil")
        }

        // 作用域：手工 heartbeat 不能绕过 makeHeartbeat 工厂
        let nextID = pair.host.nextOutgoingMessageID
        let st = pair.host.confirmedState!
        let handHB = MatchRoomMultilinkProtocol.Message(
            direction: .hostToMember,
            key: MatchRoomMultilinkProtocol.MessageKey(roomID: pair.host.roomID, senderID: .host,
                membershipID: p2Mem(1), attachmentID: pair.host.localAttachmentID, messageID: nextID),
            kind: .heartbeat, revision: st.revision, stateFingerprint: st.fingerprint,
            body: .heartbeat(MatchRoomMultilinkProtocol.Heartbeat(
                attachmentID: pair.host.localAttachmentID, sequence: 999, echoAttachmentID: nil,
                echoSequence: nil, revision: st.revision, stateFingerprint: st.fingerprint)))
        check(pair.host.send(.ordinary(handHB), to: pair.hostLink.memberID, at: 1.1) == [.rejected("messageFactoryRequired")],
              "hand-built heartbeat at nextMessageID rejected as messageFactoryRequired")
        check(pair.host.nextOutgoingMessageID == nextID, "rejected factory bypass does not consume messageID")
        check(pair.host.makeHeartbeat(messageID: nextID + 7, to: MatchRoomMemberID(rawValue: 2), at: 1.1) == nil,
              "makeHeartbeat(messageID:) rejects non-next messageID")

        // 手工 joinAccept 不能绕过 acceptRejoin 工厂
        let acc = MatchRoomMultilinkProtocol.JoinAccept(
            memberID: MatchRoomMemberID(rawValue: 2), membershipID: p2Mem(2), attachmentID: 2,
            capabilities: .all, state: p2Lobby(memberIDs: [1, 2], stations: [1: 3, 2: 0], rev: 1))
        let handJA = MatchRoomMultilinkProtocol.Message(
            direction: .hostToMember,
            key: MatchRoomMultilinkProtocol.MessageKey(roomID: pair.host.roomID, senderID: .host,
                membershipID: p2Mem(1), attachmentID: pair.host.localAttachmentID, messageID: nextID),
            kind: .joinAccept, revision: st.revision, stateFingerprint: st.fingerprint, body: .joinAccept(acc))
        check(handJA.isWellFormed, "fixture hand joinAccept wellFormed")
        check(pair.host.send(.ordinary(handJA), to: MatchRoomMemberID(rawValue: 2), at: 1.2) == [.rejected("messageFactoryRequired")],
              "hand-built joinAccept rejected as messageFactoryRequired")

        // 旧 key 重用 / 跳号 / 来源不符
        guard let m1 = pair.member.makeMessage(.ready, body: .readyRequest(true)) else {
            check(false, "member make ready failed"); return
        }
        let outs1 = p2Outbounds(pair.member.send(.ordinary(m1), to: .host, at: 1.3))
        check(outs1.count == 1, "member send enqueues on single link")
        for o in outs1 { pair.member.completeOutbound(o.id, at: 1.3) }
        var mSameKeyDiffBody = m1
        mSameKeyDiffBody.body = .readyRequest(false)
        check(pair.member.send(.ordinary(mSameKeyDiffBody), to: .host, at: 1.4) == [.rejected("messageIDReused")],
              "same key different payload resend rejected messageIDReused")
        var mIdentical = m1
        mIdentical.body = .readyRequest(true)
        check(!p2Outbounds(pair.member.send(.ordinary(mIdentical), to: .host, at: 1.45)).isEmpty,
              "identical key and bytes retransmission allowed by sender cache")
        var mFuture = m1
        mFuture.key.messageID = pair.member.nextOutgoingMessageID + 5
        check(pair.member.send(.ordinary(mFuture), to: .host, at: 1.5) == [.rejected("messageIDOutOfSequence")],
              "future messageID rejected messageIDOutOfSequence")
        var mWrongSender = m1
        mWrongSender.key.senderID = MatchRoomMemberID(rawValue: 3)
        mWrongSender.key.messageID = pair.member.nextOutgoingMessageID
        check(pair.member.send(.ordinary(mWrongSender), to: .host, at: 1.6) == [.rejected("ordinarySource")],
              "wrong senderID rejected ordinarySource")
        check(pair.member.send(.ordinary(m1), to: .host, at: .nan) == [.rejected("invalidTimestamp")],
              "NaN send timestamp rejected")
        check(pair.host.receive(Data([0x4D, 0x53]), on: pair.hostLink, at: .infinity) == [.rejected("invalidTimestamp")],
              "infinite receive timestamp rejected")
        check(pair.host.poll(at: .nan) == [.rejected("invalidTimestamp")], "NaN poll rejected")

        // send() 自身守卫层（绕过 makeMessage 工厂短路）的精确拒绝码
        var pairG = p2MakePair(m: 2, kinds: [.ethernet])
        guard let prebuilt = pairG.member.makeMessage(.ready, body: .readyRequest(true)) else {
            check(false, "prebuilt ready"); return
        }
        _ = pairG.member.prepareRejoin(attachmentID: pairG.member.localAttachmentID + 1)
        check(pairG.member.send(.ordinary(prebuilt), to: .host, at: 2.0) == [.rejected("rejoinPending")],
              "send ordinary non-rejoin during pending rejoin returns rejected(rejoinPending)")

        var pairL = p2MakePair(m: 2, kinds: [.ethernet])
        guard let prebuiltL = pairL.member.makeMessage(.ready, body: .readyRequest(true)) else {
            check(false, "prebuiltL"); return
        }
        pairL.member.removeLink(p2L(1, .ethernet, 1), at: 2.0)
        _ = pairL.member.poll(at: 2.01)
        check(pairL.member.send(.ordinary(prebuiltL), to: .host, at: 2.02) == [.rejected("allLinksLost")],
              "send to invalidated host peer returns peer invalidated reason")

        var pairR = p2MakePair(m: 2, kinds: [.ethernet])
        guard let prebuiltR = pairR.member.makeMessage(.ready, body: .readyRequest(true)) else {
            check(false, "prebuiltR"); return
        }
        let rejR = P1RRejection(targetMember: 2, targetMembership: p2MemBytes(2),
                                targetAttachment: pairR.member.localAttachmentID, requestMessageID: 1,
                                requestKindRaw: MatchRoomMultilinkProtocol.MessageKind.abort.rawValue,
                                reasonRaw: MatchRoomMultilinkProtocol.RejectReason.inconsistentState.rawValue)
        _ = pairR.member.receive(p2RefOrdData(P1RMessage(
            dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1), attachment: 1, messageID: 900,
            kindRaw: MatchRoomMultilinkProtocol.MessageKind.rejected.rawValue,
            revision: 0, fingerprint: 0, body: .rejection(rejR))), on: pairR.memberLink, at: 2.0)
        check(pairR.member.terminatedReason != nil
              && pairR.member.send(.ordinary(prebuiltR), to: .host, at: 2.1) == [.rejected("roomTerminated")],
              "send after room termination returns rejected(roomTerminated)")
    }

    // heartbeatTarget / commandResultTarget / recordResult 去重与字节一致重发
    do {
        var host = p2NewAgg(1)
        check(host.addPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p2Mem(2), attachmentID: 2, at: 0), "add m2")
        check(host.addPeer(memberID: MatchRoomMemberID(rawValue: 3), membershipID: p2Mem(3), attachmentID: 3, at: 0), "add m3")
        for m: UInt32 in [2, 3] {
            for k in [P2MKind.ethernet, .wifi] where host.registerLink(p2L(m, k, 1), at: 0) {}
        }
        var m2send = p2NewAgg(2)
        _ = m2send.addPeer(memberID: .host, membershipID: p2Mem(1), attachmentID: 1, at: 0)
        _ = m2send.registerLink(p2L(1, .ethernet, 1), at: 0)
        _ = m2send.registerLink(p2L(1, .wifi, 1), at: 0)

        let hb2 = host.makeHeartbeat(to: MatchRoomMemberID(rawValue: 2), at: 0.1)!
        let hbOuts = p2Outbounds(host.send(.ordinary(hb2), to: MatchRoomMemberID(rawValue: 2), at: 0.1))
        check(!hbOuts.isEmpty, "factory heartbeat retransmitted to intended peer allowed")
        for o in hbOuts { host.completeOutbound(o.id, at: 0.1) }
        check(host.send(.ordinary(hb2), to: MatchRoomMemberID(rawValue: 3), at: 0.11) == [.rejected("heartbeatTarget")],
              "heartbeat cross-member resend rejected heartbeatTarget")

        guard let reqMsg = m2send.makeMessage(.ready, body: .readyRequest(true)) else {
            check(false, "m2 ready make"); return
        }
        let reqOut = p2Outbounds(m2send.send(.ordinary(reqMsg), to: .host, at: 0.2))
        let reqBytes = reqOut[0].encoded
        let reqKey = reqMsg.key
        let recvEff = host.receive(reqBytes, on: p2L(2, .ethernet, 1), at: 0.2)
        check(p2CountEffect(recvEff) { if case .accepted = $0 { return true }; return false } == 1,
              "host accepts first ready command once")

        let badRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 2), targetMembershipID: p2Mem(2),
            targetAttachmentID: reqKey.attachmentID, requestMessageID: reqKey.messageID,
            requestKind: .station, reason: .stationRequired)
        let badRejMsg = host.makeMessage(.rejected, body: .rejection(badRej))!
        check(host.recordResult(badRejMsg, for: reqKey) == nil,
              "recordResult rejects response whose requestKind differs from cached command")

        let wrongTargetRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 3), targetMembershipID: p2Mem(3),
            targetAttachmentID: reqKey.attachmentID, requestMessageID: reqKey.messageID,
            requestKind: .ready, reason: .stationRequired)
        check(host.recordResult(host.makeMessage(.rejected, body: .rejection(wrongTargetRej))!, for: reqKey) == nil,
              "recordResult rejects response with wrong targetMember")

        let okRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 2), targetMembershipID: p2Mem(2),
            targetAttachmentID: reqKey.attachmentID, requestMessageID: reqKey.messageID,
            requestKind: .ready, reason: .stationRequired)
        guard let resultMsg = host.recordResult(host.makeMessage(.rejected, body: .rejection(okRej))!, for: reqKey) else {
            check(false, "recordResult valid rejection"); return
        }
        let againRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 2), targetMembershipID: p2Mem(2),
            targetAttachmentID: reqKey.attachmentID, requestMessageID: reqKey.messageID,
            requestKind: .ready, reason: .forbidden)
        check(host.recordResult(host.makeMessage(.rejected, body: .rejection(againRej))!, for: reqKey) == resultMsg,
              "recordResult second call returns identical cached result without reallocating")

        let sentR = p2Outbounds(host.send(.ordinary(resultMsg), to: MatchRoomMemberID(rawValue: 2), at: 0.3)).map(\.encoded)
        check(sentR.count == 2, "command result sent on m2's two links")
        let nextBeforeDup = host.nextOutgoingMessageID
        let dupEff = host.receive(reqBytes, on: p2L(2, .wifi, 1), at: 0.4)
        check(dupEff.first == .duplicate(reqKey), "duplicate request yields .duplicate first")
        check(p2Outbounds(dupEff).map(\.encoded) == sentR,
              "duplicate request re-routes byte-identical cached result on all target links")
        check(host.nextOutgoingMessageID == nextBeforeDup, "duplicate request does not allocate new messageID")
        check(host.send(.ordinary(resultMsg), to: MatchRoomMemberID(rawValue: 3), at: 0.5) == [.rejected("commandResultTarget")],
              "cached command result cannot be sent to a different member (commandResultTarget)")
    }

    // 状态门禁：matchOverlap、participantsAdded、终态拒绝窗口与目标核对、普通拒绝不终结房间
    do {
        var host = p2NewAgg(1)
        _ = host.addPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p2Mem(2), attachmentID: 2, at: 0)
        _ = host.registerLink(p2L(2, .ethernet, 1), at: 0)
        let ids: [UInt32] = [1, 2, 3]
        let st0 = p2Lobby(memberIDs: ids, stations: [1: 3, 2: 0, 3: 1], rev: 1)
        check(host.updateAuthoritativeState(st0, at: 0.1), "host lobby with 3 assignments accepted")
        let m1State = p2ProdState(p2RefState(rev: 2, match: 1, phase: 1,
                                             stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2])!)
        check(host.updateAuthoritativeState(m1State, at: 0.2), "host starts match 1")
        let overlapState = p2ProdState(p2RefState(rev: 3, match: 2, phase: 1,
                                                  stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2])!)
        check(!host.updateAuthoritativeState(overlapState, at: 0.3),
              "host updateAuthoritativeState rejects overlapping match 2 before match 1 finished")

        // member 侧 matchOverlap 通过网线触发冲突终结
        var pair = p2MakePair(m: 2, memberIDsInState: [1, 2, 3])
        let ms1 = p2ProdState(p2RefState(rev: 5, match: 1, phase: 1,
                                         stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2])!)
        check(pair.host.updateAuthoritativeState(ms1, at: 0.5), "pair host match 1")
        if let m = pair.host.makeStateMessage(.matchStart) {
            let bs = p2Outbounds(pair.host.send(.ordinary(m), to: pair.hostLink.memberID, at: 0.5))
            let eff = pair.member.receive(bs[0].encoded, on: pair.memberLink, at: 0.5)
            check(p2CountEffect(eff) { if case .accepted = $0 { return true }; return false } == 1, "member accepts match 1")
        }
        let overlapRef = p2RefState(rev: 50, match: 2, phase: 1, stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2])!
        let overlapWire = p2RefOrdData(P1RMessage(
            dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1), attachment: 1,
            messageID: 500_001, kindRaw: MatchRoomMultilinkProtocol.MessageKind.matchStart.rawValue,
            revision: overlapRef.revision, fingerprint: overlapRef.fingerprint, body: .state(overlapRef)))
        let overlapEff = pair.member.receive(overlapWire, on: pair.memberLink, at: 0.6)
        check(pair.member.terminatedReason == .inconsistentState
              && p2CountEffect(overlapEff) { if case .localDisableAndAbort(_, .inconsistentState) = $0 { return true }; return false } == 1
              && p2CountEffect(overlapEff) { if case .roomTerminated = $0 { return true }; return false } == 1,
              "member matchOverlap state from wire terminates locally with inconsistentState")

        // participantsAdded
        var pairP = p2MakePair(m: 2, memberIDsInState: [1, 2, 3])
        let pm1 = p2ProdState(p2RefState(rev: 5, match: 1, phase: 1,
                                         stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2])!)
        _ = pairP.host.updateAuthoritativeState(pm1, at: 0.5)
        if let m = pairP.host.makeStateMessage(.matchStart) {
            let bs = p2Outbounds(pairP.host.send(.ordinary(m), to: pairP.hostLink.memberID, at: 0.5))
            _ = pairP.member.receive(bs[0].encoded, on: pairP.memberLink, at: 0.5)
        }
        let addRef = p2RefState(rev: 60, match: 1, phase: 3, stations: [(1, 3), (2, 0), (3, 1)], parts: [1, 2, 3])!
        let addWire = p2RefOrdData(P1RMessage(
            dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1), attachment: 1,
            messageID: 500_002, kindRaw: MatchRoomMultilinkProtocol.MessageKind.phase.rawValue,
            revision: addRef.revision, fingerprint: addRef.fingerprint, body: .state(addRef)))
        let addEff = pairP.member.receive(addWire, on: pairP.memberLink, at: 0.6)
        check(pairP.member.terminatedReason == .inconsistentState
              && p2CountEffect(addEff) { if case .roomTerminated = $0 { return true }; return false } == 1,
              "participantsAdded on active match triggers inconsistentState termination")

        // 终态拒绝与普通拒绝的精确区分
        var pairT = p2MakePair(m: 2, dedup: 8)
        let log100 = P1RMessage(dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1),
                                attachment: 1, messageID: 100,
                                kindRaw: MatchRoomMultilinkProtocol.MessageKind.log.rawValue,
                                revision: 0, fingerprint: 0, body: .data([1, 2, 3]))
        check(p2CountEffect(pairT.member.receive(p2RefOrdData(log100), on: pairT.memberLink, at: 1.0)) {
            if case .accepted = $0 { return true }; return false
        } == 1, "member accepted log mid=100 sets highestMessageID=100")

        func termRejMsg(keyMid: UInt64, targetAtt: UInt64) -> Data {
            let r = P1RRejection(targetMember: 2, targetMembership: p2MemBytes(2), targetAttachment: targetAtt,
                                 requestMessageID: 100, requestKindRaw: MatchRoomMultilinkProtocol.MessageKind.abort.rawValue,
                                 reasonRaw: MatchRoomMultilinkProtocol.RejectReason.inconsistentState.rawValue)
            return p2RefOrdData(P1RMessage(dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1),
                                           attachment: 1, messageID: keyMid,
                                           kindRaw: MatchRoomMultilinkProtocol.MessageKind.rejected.rawValue,
                                           revision: 0, fingerprint: 0, body: .rejection(r)))
        }
        let winLate = pairT.member.receive(termRejMsg(keyMid: 50, targetAtt: pairT.member.localAttachmentID),
                                           on: pairT.memberLink, at: 1.1)
        check(p2CountEffect(winLate) { if case .late(_, "outsideWindow") = $0 { return true }; return false } == 1
              && winLate.count == 1, "out-of-window terminal rejection ignored as late without terminating")
        check(pairT.member.terminatedReason == nil, "out-of-window terminal rejection leaves room alive")

        let wrongTargetEff = pairT.member.receive(termRejMsg(keyMid: 101, targetAtt: pairT.member.localAttachmentID + 77),
                                                  on: pairT.memberLink, at: 1.2)
        check(wrongTargetEff == [.rejected("rejectionSource")] && pairT.member.terminatedReason == nil,
              "terminal rejection with mismatched targetAttachmentID rejected as rejectionSource")

        let termEff = pairT.member.receive(termRejMsg(keyMid: 102, targetAtt: pairT.member.localAttachmentID),
                                           on: pairT.memberLink, at: 1.3)
        check(pairT.member.terminatedReason == .inconsistentState
              && p2CountEffect(termEff) { if case .localDisableAndAbort(_, .inconsistentState) = $0 { return true }; return false } == 1
              && p2CountEffect(termEff) { if case .roomTerminated(.inconsistentState) = $0 { return true }; return false } == 1,
              "valid terminal rejection latches local disable and terminates room")

        // 普通命令 inconsistentState 拒绝不终结房间
        var pairOrd = p2MakePair(m: 2)
        let ordRej = P1RRejection(targetMember: 2, targetMembership: p2MemBytes(2),
                                  targetAttachment: pairOrd.member.localAttachmentID, requestMessageID: 77,
                                  requestKindRaw: MatchRoomMultilinkProtocol.MessageKind.ready.rawValue,
                                  reasonRaw: MatchRoomMultilinkProtocol.RejectReason.inconsistentState.rawValue)
        let ordData = p2RefOrdData(P1RMessage(
            dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1), attachment: 1, messageID: 5,
            kindRaw: MatchRoomMultilinkProtocol.MessageKind.rejected.rawValue,
            revision: 0, fingerprint: 0, body: .rejection(ordRej)))
        let ordEff = pairOrd.member.receive(ordData, on: pairOrd.memberLink, at: 1.0)
        check(p2CountEffect(ordEff) { if case .accepted = $0 { return true }; return false } == 1
              && pairOrd.member.terminatedReason == nil, "ordinary ready rejection inconsistentState accepted without room termination")
    }

    // 重连额外分支与补送精确契约
    do {
        var pair = p2MakePair(m: 2, kinds: [.ethernet])
        let oldLocalAtt = pair.member.localAttachmentID
        check(pair.member.makeRejoin(roomCode: MatchRoomCode("123456")!, displayName: "R") == nil,
              "makeRejoin nil before prepareRejoin")
        check(pair.member.prepareRejoin(attachmentID: oldLocalAtt) == [.rejected("rejoinAttachment")],
              "prepareRejoin non-increasing attachment rejected")
        check(pair.member.prepareRejoin(attachmentID: 0) == [.rejected("rejoinAttachment")],
              "prepareRejoin zero attachment rejected")
        check(pair.host.prepareRejoin(attachmentID: 999) == [.rejected("rejoinAttachment")],
              "host prepareRejoin rejected (member-only API)")

        _ = pair.member.prepareRejoin(attachmentID: oldLocalAtt + 1)
        check(pair.member.prepareRejoin(attachmentID: oldLocalAtt + 2) == [.rejected("rejoinAttachment")],
              "second pending prepareRejoin rejected")
        pair.member.cancelRejoin()
        check(pair.member.makeRejoin(roomCode: MatchRoomCode("123456")!, displayName: "R") == nil
              && pair.member.localSnapshot.isReady == false
              && pair.member.acknowledgeLocalReady() == false,
              "cancelRejoin clears pending request and never restores Ready or clears abort silently")

        // rejoin 拒绝帧精确匹配 pendingRejoinRequestIDs 才取消重连
        var pairR = p2MakePair(m: 2, kinds: [.ethernet])
        let newAtt = pairR.member.localAttachmentID + 1
        _ = pairR.member.prepareRejoin(attachmentID: newAtt)
        check(pairR.member.registerLink(p2L(1, .ethernet, 2), at: 1.0), "member registers new rejoin link instance")
        guard let rjMsg = pairR.member.makeRejoin(roomCode: MatchRoomCode("456789")!, displayName: "Rejoiner") else {
            check(false, "makeRejoin after link"); return
        }
        let rjOut = p2Outbounds(pairR.member.send(.ordinary(rjMsg), to: .host, at: 1.1))
        check(rjOut.count == 1, "rejoin request sent on pending link")
        // 非本端 pending 请求 messageID 的 rejection 不取消重连
        let unrelatedRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 2), targetMembershipID: p2Mem(2), targetAttachmentID: newAtt,
            requestMessageID: rjMsg.key.messageID + 500, requestKind: .rejoin, reason: .roomFull)
        let unrelatedMsg = pairR.host.makeMessage(.rejected, body: .rejection(unrelatedRej))!
        let unrelatedBytes = p2EncodeData(.ordinary(unrelatedMsg))
        _ = pairR.member.receive(unrelatedBytes, on: p2L(1, .ethernet, 2), at: 1.2)
        check(pairR.member.makeRejoin(roomCode: MatchRoomCode("456789")!, displayName: "Rejoiner") != nil,
              "unrelated rejoin rejection does not cancel pending rejoin")

        // 精确匹配的 rejoin rejection 走握手取消分支（清 pending 且保持未 Ready）
        guard let rjMsg2 = pairR.member.makeRejoin(roomCode: MatchRoomCode("456789")!, displayName: "Rejoiner") else {
            check(false, "makeRejoin second"); return
        }
        _ = pairR.member.send(.ordinary(rjMsg2), to: .host, at: 1.3)
        let exactRej = MatchRoomMultilinkProtocol.Rejection(
            targetMemberID: MatchRoomMemberID(rawValue: 2), targetMembershipID: p2Mem(2), targetAttachmentID: newAtt,
            requestMessageID: rjMsg2.key.messageID, requestKind: .rejoin, reason: .roomFull)
        guard let exactMsg = pairR.host.makeMessage(.rejected, body: .rejection(exactRej)) else {
            check(false, "make exact rejoin rejection"); return
        }
        let exactBytes = p2EncodeData(.ordinary(exactMsg))
        let cancelEff = pairR.member.receive(exactBytes, on: p2L(1, .ethernet, 2), at: 1.4)
        check(p2CountEffect(cancelEff) { if case .accepted = $0 { return true }; return false } == 1
              && pairR.member.makeRejoin(roomCode: MatchRoomCode("456789")!, displayName: "Rejoiner") == nil
              && pairR.member.localSnapshot.isReady == false
              && pairR.member.acknowledgeLocalReady() == false,
              "matching rejoin rejection cancels pending rejoin via handshake path without restoring Ready")

        // 补送游标/排序/无效时间/无效对端/终止后契约
        var host = p2NewAgg(1)
        for m: UInt32 in [2, 3] {
            _ = host.addPeer(memberID: MatchRoomMemberID(rawValue: m), membershipID: p2Mem(m), attachmentID: UInt64(m), at: 0)
            _ = host.registerLink(p2L(m, .ethernet, 1), at: 0)
        }
        let infBatch = host.incidentReplayBatch(to: MatchRoomMemberID(rawValue: 2), after: nil, at: .infinity)
        check(infBatch.effects == [.rejected("invalidTimestamp")] && !infBatch.requiresRestart,
              "incidentReplayBatch infinite timestamp rejected without restart flag")
        let unknownBatch = host.incidentReplayBatch(to: MatchRoomMemberID(rawValue: 99), after: nil, at: 1)
        check(unknownBatch.effects == [.rejected("unknownPeer")] && !unknownBatch.requiresRestart,
              "incidentReplayBatch unknown peer rejected")

        // 乱序插入 6 个不同来源/序号事件，补送必须严格按 (originMemberID, incidentSequence, originMembershipID) 全序
        let planInserts: [(UInt32, UInt64)] = [(3, 5), (2, 9), (2, 1), (3, 2), (1, 4), (2, 7)]
        for (origin, seq) in planInserts {
            if origin == 1 {
                let eff = host.send(.emergency(MatchRoomMultilinkProtocol.Incident(
                    roomID: MatchRoomID(rawValue: p2TestRoomRaw), originMemberID: .host,
                    originMembershipID: p2Mem(1), incidentSequence: seq)),
                    to: MatchRoomMemberID(rawValue: 2), at: 0.5)
                for o in p2Outbounds(eff) { host.completeOutbound(o.id, at: 0.5) }
            } else {
                let inc = MatchRoomMultilinkProtocol.Incident(
                    roomID: MatchRoomID(rawValue: p2TestRoomRaw), originMemberID: MatchRoomMemberID(rawValue: origin),
                    originMembershipID: p2Mem(origin), incidentSequence: seq)
                let eff = host.receive(p2EncodeData(.emergency(inc)), on: p2L(origin, .ethernet, 1), at: 0.5)
                for o in p2Outbounds(eff) { host.completeOutbound(o.id, at: 0.5) }
            }
        }
        let expectedSorted: [(UInt32, UInt64)] = planInserts.sorted { a, b in
            if a.0 != b.0 { return a.0 < b.0 }
            return a.1 < b.1
        }
        // 用独立 Incident 排序与编码顺序核对（membership 字节已固定）
        let replay1 = host.incidentReplayBatch(to: MatchRoomMemberID(rawValue: 2), after: nil, at: 1.0)
        let replayedIncidents: [(UInt32, UInt64)] = p2Outbounds(replay1.effects).compactMap { o in
            guard case .success(.emergency(let inc)) = MatchRoomMultilinkCodec.decode(o.encoded) else { return nil }
            return (inc.originMemberID.rawValue, inc.incidentSequence)
        }
        check(replayedIncidents.map { "\($0.0):\($0.1)" } == expectedSorted.map { "\($0.0):\($0.1)" }
              && replay1.remaining == 0 && replay1.pendingOutboundCount == replayedIncidents.count && !replay1.isComplete,
              "incidentReplayBatch sorts full history by key and waits for writes before completion")
        for o in p2Outbounds(replay1.effects) { host.completeOutbound(o.id, at: .infinity) }
        check(host.incidentReplayBatch(to: MatchRoomMemberID(rawValue: 2), after: replay1.cursor, at: 1.1).pendingOutboundCount == replayedIncidents.count,
              "completeOutbound at infinite time cannot decrement pending replay count")
        for o in p2Outbounds(replay1.effects) { host.completeOutbound(o.id, at: 1.2) }
        let replayDone = host.incidentReplayBatch(to: MatchRoomMemberID(rawValue: 2), after: replay1.cursor, at: 1.3)
        check(replayDone.isComplete && replayDone.effects.isEmpty, "incidentReplayBatch complete after all outbounds drained")

        // 终止后 incidentReplayBatch 要求重启
        var termPair = p2MakePair(m: 2)
        let termRej = P1RRejection(targetMember: 2, targetMembership: p2MemBytes(2),
                                   targetAttachment: termPair.member.localAttachmentID, requestMessageID: 1,
                                   requestKindRaw: MatchRoomMultilinkProtocol.MessageKind.abort.rawValue,
                                   reasonRaw: MatchRoomMultilinkProtocol.RejectReason.inconsistentState.rawValue)
        _ = termPair.member.receive(p2RefOrdData(P1RMessage(
            dirRaw: 1, room: p2TestRoomRaw, sender: 1, membership: p2MemBytes(1), attachment: 1, messageID: 1,
            kindRaw: MatchRoomMultilinkProtocol.MessageKind.rejected.rawValue,
            revision: 0, fingerprint: 0, body: .rejection(termRej))), on: termPair.memberLink, at: 2.0)
        check(termPair.member.terminatedReason != nil, "fixture member terminated for replay-after-termination check")
        let afterTerm = termPair.member.incidentReplayBatch(to: .host, after: nil, at: 2.1)
        check(afterTerm.effects == [.rejected("roomTerminated")] && afterTerm.requiresRestart && !afterTerm.isComplete,
              "incidentReplayBatch on terminated room rejects and flags requiresRestart")
    }

    // 房主侧 origin 校验与急停 membership 校验
    do {
        var host = p2NewAgg(1)
        _ = host.addPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p2Mem(2), attachmentID: 2, at: 0)
        _ = host.registerLink(p2L(2, .ethernet, 1), at: 0)
        let spoofHostInc = MatchRoomMultilinkProtocol.Incident(
            roomID: MatchRoomID(rawValue: p2TestRoomRaw), originMemberID: .host,
            originMembershipID: p2Mem(1), incidentSequence: 77)
        check(host.receive(p2EncodeData(.emergency(spoofHostInc)), on: p2L(2, .ethernet, 1), at: 1.0) == [.rejected("emergencyOrigin")],
              "member link cannot submit host-origin emergency to host")
        let wrongRoomInc = MatchRoomMultilinkProtocol.Incident(
            roomID: MatchRoomID(rawValue: p2TestRoomRaw + 1), originMemberID: MatchRoomMemberID(rawValue: 2),
            originMembershipID: p2Mem(2), incidentSequence: 78)
        check(host.receive(p2EncodeData(.emergency(wrongRoomInc)), on: p2L(2, .ethernet, 1), at: 1.0) == [.rejected("emergencySource")],
              "wrong-room emergency rejected as emergencySource")

        var reg = MatchRoomMultilinkPathRegistry(limits: p2TestLimits)
        _ = reg.register(p2L(2, .ethernet, 1), at: 0)
        let f = p2EncodeData(.ordinary(MatchRoomMultilinkProtocol.Message(
            direction: .hostToMember,
            key: MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: p2TestRoomRaw), senderID: .host,
                membershipID: p2Mem(1), attachmentID: 1, messageID: 1),
            kind: .log, revision: 0, stateFingerprint: 0, body: .data(Data([1, 2, 3])))))
        guard case .success(.ordinary(let lm)) = MatchRoomMultilinkCodec.decode(f) else { return }
        check(reg.send(.ordinary(lm), to: MatchRoomMemberID(rawValue: 2), only: Set(), at: 0).isEmpty,
              "PathRegistry.send with explicit empty only enqueues nothing")
    }
}



// MARK: - 4. 敌对线输入洪水 + 错误行为/证据缺失/类型混淆/冒充范围负例

func indP2ProdHostileAndNegativeTests() {
    let sha = P1IndSHA.evidenceSHA()
    let m2Mem = p2MemBytes(2)
    let st5 = p2RefState(rev: 5, stations: [(1, 3), (2, 0), (3, 1)])!

    func encOrd(dir: UInt8, sender: UInt32, mem: [UInt8], att: UInt64, mid: UInt64,
                kind: MatchRoomMultilinkProtocol.MessageKind, rev: UInt64 = 0, fp: UInt32 = 0, body: P1RBody) -> [UInt8] {
        P1RWire.encode(.ordinary(P1RMessage(dirRaw: dir, room: p2TestRoomRaw, sender: sender, membership: mem,
                                            attachment: att, messageID: mid, kindRaw: kind.rawValue,
                                            revision: rev, fingerprint: fp, body: body)))!
    }
    var bases: [[UInt8]] = []
    for (origin, seq) in [(UInt32(2), UInt64(10)), (UInt32(3), UInt64(3)), (UInt32(1), UInt64(11))] {
        bases.append(P1RWire.encode(.emergency(P1RIncident(room: p2TestRoomRaw, originMember: origin,
                                                           originMembership: origin == 1 ? p2MemBytes(1) : (origin == 2 ? m2Mem : p2MemBytes(3)),
                                                           sequence: seq)))!)
    }
    bases.append(encOrd(dir: 0, sender: 2, mem: m2Mem, att: 2, mid: 5, kind: .ready, body: .ready(true)))
    bases.append(encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: 5, kind: .log, body: .data([1, 2, 3, 4, 5])))
    bases.append(encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: 6, kind: .snapshot, rev: st5.revision,
                        fp: st5.fingerprint, body: .state(st5)))
    bases.append(encOrd(dir: 0, sender: 2, mem: m2Mem, att: 2, mid: 7, kind: .heartbeat, rev: 1, fp: 0,
                        body: .heartbeat(P1RHeartbeat(attachment: 2, sequence: 4, echoAttachment: 1, echoSequence: 1,
                                                      revision: 1, fingerprint: 0))))
    bases.append(encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: 8, kind: .joinAccept,
                        rev: st5.revision, fp: st5.fingerprint,
                        body: .joinAccept(P1RJoinAccept(memberID: 2, membership: m2Mem, attachment: 2,
                                                        capabilities: 7, state: st5))))
    bases.append(encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: 9, kind: .rejected,
                        body: .rejection(P1RRejection(targetMember: 2, targetMembership: m2Mem, targetAttachment: 2,
                                                      requestMessageID: 5,
                                                      requestKindRaw: MatchRoomMultilinkProtocol.MessageKind.ready.rawValue,
                                                      reasonRaw: MatchRoomMultilinkProtocol.RejectReason.notInLobby.rawValue))))
    // 版本不符但 CRC 正确基例也放入 bases（这些 P1RWire.decode 为 nil）
    if var vBad = P1RWire.encode(.ordinary(P1RMessage(
        dirRaw: 0, room: p2TestRoomRaw, sender: 2, membership: m2Mem, attachment: 2, messageID: 11,
        kindRaw: 8, revision: 0, fingerprint: 0, body: .ready(true)))) {
        vBad[4] = 1
        bases.append(p2FixCRC(vBad))
    }

    func makeHostilePair() -> (MatchRoomMultilinkAggregator, MatchRoomMultilinkAggregator) {
        var h = p2NewAgg(1)
        var m = p2NewAgg(2, att: 2)
        _ = h.addPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p2Mem(2), attachmentID: 2, at: 0)
        _ = h.addPeer(memberID: MatchRoomMemberID(rawValue: 3), membershipID: p2Mem(3), attachmentID: 3, at: 0)
        _ = h.registerLink(p2L(2, .ethernet, 1), at: 0)
        _ = h.registerLink(p2L(2, .wifi, 1), at: 0)
        _ = h.registerLink(p2L(3, .ethernet, 1), at: 0)
        _ = m.addPeer(memberID: .host, membershipID: p2Mem(1), attachmentID: 1, at: 0)
        _ = m.registerLink(p2L(1, .ethernet, 1), at: 0)
        _ = h.updateAuthoritativeState(p2Lobby(memberIDs: [1, 2, 3], stations: [1: 3, 2: 0, 3: 1], rev: 1), at: 0)
        if let sm = h.makeStateMessage(.snapshot) {
            let os = p2Outbounds(h.send(.ordinary(sm), to: MatchRoomMemberID(rawValue: 2),
                                        only: Set([p2L(2, .ethernet, 1)]), at: 0.01))
            if let f = os.first { _ = m.receive(f.encoded, on: p2L(1, .ethernet, 1), at: 0.01) }
            for o in os { h.completeOutbound(o.id, at: 0.01) }
        }
        return (h, m)
    }

    var (host, member) = makeHostilePair()
    var rng = P1IndPRNG(seed: 0xF022_1234_5678_9ABC)
    var violations = 0
    var codecMismatch = 0
    var stats: [String: Int] = [:]
    func note(_ k: String, _ n: Int = 1) { stats[k, default: 0] += n }

    func checkInbound(_ bytes: [UInt8], on target: String, at now: TimeInterval) {
        let refDec = P1RWire.decode(bytes)
        let prodDec = MatchRoomMultilinkCodec.decode(Data(bytes))
        let prodOK: Bool
        var prodFrame: MatchRoomMultilinkProtocol.Frame? = nil
        switch prodDec {
        case .success(let f): prodOK = true; prodFrame = f
        case .failure: prodOK = false
        }
        if (refDec != nil) != prodOK { codecMismatch += 1 }
        if let rf = refDec, let pf = prodFrame, P1RFrame.fromProd(pf) != rf { codecMismatch += 1 }

        let lid: MatchRoomMultilinkPath.LinkID
        if target == "host" {
            if let rd = refDec, case .ordinary(let rm) = rd, rm.sender == 3 {
                lid = p2L(3, .ethernet, 1)
            } else {
                lid = p2L(2, .ethernet, 1)
            }
            let linkAvail = host.availableLinks(for: lid.memberID).contains(lid)
            let wasTerm = host.terminatedReason != nil
            let eff = host.receive(Data(bytes), on: lid, at: now)
            verifyEffects(eff, refDec: refDec, linkAvail: linkAvail, wasTerm: wasTerm)
            for e in eff {
                switch e {
                case .accepted: note("accepted")
                case .duplicate: note("duplicate")
                case .rejected(let r): note("rejected"); if r == "malformedFrame" { note("malformed") }
                case .emergency: note("emergency")
                case .heartbeatIgnored: note("heartbeatIgnored")
                case .late: note("late")
                case .localDisableAndAbort: note("localDisableAndAbort")
                default: break
                }
            }
            if wasTerm || host.terminatedReason != nil {
                let p2 = makeHostilePair()
                host = p2.0; member = p2.1
            }
        } else {
            lid = p2L(1, .ethernet, 1)
            let linkAvail = member.availableLinks(for: lid.memberID).contains(lid)
            let wasTerm = member.terminatedReason != nil
            let eff = member.receive(Data(bytes), on: lid, at: now)
            verifyEffects(eff, refDec: refDec, linkAvail: linkAvail, wasTerm: wasTerm)
            for e in eff {
                switch e {
                case .accepted: note("accepted")
                case .duplicate: note("duplicate")
                case .rejected(let r): note("rejected"); if r == "malformedFrame" { note("malformed") }
                case .emergency: note("emergency")
                case .heartbeatIgnored: note("heartbeatIgnored")
                case .late: note("late")
                case .localDisableAndAbort: note("localDisableAndAbort")
                default: break
                }
            }
            if wasTerm || member.terminatedReason != nil || !linkAvail {
                let p2 = makeHostilePair()
                host = p2.0; member = p2.1
            }
        }
    }

    func verifyEffects(_ eff: [MatchRoomMultilinkEffect], refDec: P1RFrame?, linkAvail: Bool, wasTerm: Bool) {
        if refDec == nil && linkAvail && !wasTerm {
            if eff != [.rejected("malformedFrame")] {
                violations += 1
                if violations <= 5 { print("  [P2-FUZZ-VIOL] malformed bytes produced \(eff.map { p2AggEffectString($0) })") }
            }
        }
        for e in eff {
            switch e {
            case .accepted(let m):
                if wasTerm || refDec == nil || P1RFrame.fromProd(.ordinary(m)) != refDec {
                    violations += 1
                    if violations <= 5 { print("  [P2-FUZZ-VIOL] accepted mismatch key=\(p2MsgKeyStr(m.key))") }
                }
            case .emergency(let inc):
                if wasTerm {
                    violations += 1
                } else if case .emergency(let ri)? = refDec {
                    if inc.roomID.rawValue != ri.room || inc.originMemberID.rawValue != ri.originMember
                        || inc.originMembershipID.bytes != ri.originMembership || inc.incidentSequence != ri.sequence {
                        violations += 1
                    }
                } else {
                    violations += 1
                    if violations <= 5 { print("  [P2-FUZZ-VIOL] emergency effect from non-emergency wire") }
                }
            default:
                break
            }
        }
    }

    var seqCounter: UInt64 = 10_000
    for i in 0..<12_000 {
        let mode = i % 10
        var bytes: [UInt8] = []
        var target = (i % 2 == 0) ? "host" : "member"
        if i % 200 == 0 {
            let p = makeHostilePair()
            host = p.0; member = p.1
        }
        switch mode {
        case 0, 1, 2:
            bytes = bases[rng.int(0, bases.count)]
            if bytes.isEmpty { bytes = [0] }
            let style = rng.int(0, 5)
            switch style {
            case 0:
                for _ in 0..<rng.int(1, 4) {
                    let idx = rng.int(0, bytes.count)
                    bytes[idx] = bytes[idx] ^ UInt8(truncatingIfNeeded: rng.next() | 1)
                }
                if rng.chance(1, 2) { bytes = p2FixCRC(bytes) }
            case 1:
                let cut = rng.int(0, bytes.count + 1)
                bytes = Array(bytes.prefix(cut))
            case 2:
                bytes.append(contentsOf: rng.bytes(rng.int(1, 9)))
            case 3:
                let idx = rng.int(4, Swift.max(5, bytes.count))
                if idx < bytes.count { bytes[idx] = UInt8(truncatingIfNeeded: rng.next()) }
                bytes = p2FixCRC(bytes)
            case 4:
                if bytes.count > 45 {
                    bytes[bytes.count - 6] ^= 0x01
                    bytes = p2FixCRC(bytes)
                }
            default:
                bytes[0] = UInt8(truncatingIfNeeded: rng.next())
            }
        case 3:
            let len = rng.int(0, 1100)
            bytes = rng.bytes(len)
            if len >= 6 && rng.chance(1, 2) {
                bytes[0] = 0x4D; bytes[1] = 0x53; bytes[2] = 0x52; bytes[3] = 0x4D; bytes[4] = 2
            }
        case 4:
            bytes = bases[rng.int(0, bases.count)]
            if bytes.count >= 14 {
                bytes[4] = [UInt8(0), 1, 3, 255][rng.int(0, 4)]
                if rng.chance(2, 3) { bytes = p2FixCRC(bytes) }
            }
        case 5:
            let b1 = bases[3]
            checkInbound(b1, on: "host", at: 0.1)
            var b2 = b1
            if b2.count > 70 { b2[b2.count - 5] ^= 0x01; b2 = p2FixCRC(b2) }
            checkInbound(b2, on: "host", at: 0.1)
            let p = makeHostilePair()
            host = p.0; member = p.1
            continue
        case 6:
            seqCounter &+= 1
            target = "host"
            bytes = encOrd(dir: 0, sender: 2, mem: m2Mem, att: 2, mid: seqCounter, kind: .ready, body: .ready(i % 12 < 6))
        case 7:
            seqCounter &+= 1
            target = "host"
            bytes = encOrd(dir: 0, sender: 2, mem: m2Mem, att: 2, mid: seqCounter, kind: .ready, body: .ready(i % 14 < 7))
            checkInbound(bytes, on: target, at: 0.2)
            checkInbound(bytes, on: target, at: 0.21)
            continue
        case 8:
            seqCounter &+= 1
            target = "member"
            bytes = encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: seqCounter, kind: .log,
                           body: .data(rng.bytes(rng.int(1, 40))))
        default:
            seqCounter &+= 1
            if (i / 10) % 2 == 0 {
                target = "host"
                let hb = P1RHeartbeat(attachment: 2, sequence: seqCounter, echoAttachment: 1,
                                      echoSequence: seqCounter, revision: 1, fingerprint: 0)
                bytes = encOrd(dir: 0, sender: 2, mem: m2Mem, att: 2, mid: seqCounter, kind: .heartbeat,
                               rev: 1, fp: 0, body: .heartbeat(hb))
            } else {
                target = "member"
                bytes = encOrd(dir: 1, sender: 1, mem: p2MemBytes(1), att: 1, mid: seqCounter, kind: .diagnostic,
                               body: .data([UInt8(truncatingIfNeeded: i)]))
            }
        }
        let now = 0.1 + Double(i % 100) * 0.0005
        checkInbound(bytes, on: target, at: now)
    }

    // 非有限时间戳完全不处理任何帧
    let validSample = bases[3]
    for badT in [Double.nan, Double.infinity, -Double.infinity] {
        check(host.receive(Data(validSample), on: p2L(2, .ethernet, 1), at: badT) == [.rejected("invalidTimestamp")]
              && member.receive(Data(validSample), on: p2L(1, .ethernet, 1), at: badT) == [.rejected("invalidTimestamp")],
              "hostile non-finite timestamp rejected on both host and member")
    }

    print("  P2 hostile wire stats: \(stats.sorted { $0.key < $1.key }) violations=\(violations) codecMismatch=\(codecMismatch)")
    check(violations == 0 && codecMismatch == 0,
          "12,000 hostile wire inputs: zero forged accept/emergency, zero P1 reference decode mismatch, malformed exact rejection (violations=\(violations), codecMismatch=\(codecMismatch))")
    for (k, minV) in [("malformed", 2000), ("accepted", 500), ("duplicate", 500), ("rejected", 2000), ("heartbeatIgnored", 10), ("emergency", 10)] {
        check((stats[k] ?? 0) >= minV, "hostile fuzz non-vacuity \(k) >= \(minV) (got \(stats[k] ?? 0))")
    }

    // MARK: 证据与错误行为负例
    let baseKey = "tripleDup"
    let baseCatalog = P2ScriptCatalog.catalogID(for: baseKey)
    let baseSeed: UInt64 = 987_654_321
    guard let plan = P2ScriptCatalog.regenerate(catalogID: baseCatalog, seed: baseSeed) else {
        check(false, "negative baseline plan regenerate"); return
    }
    let baseOut = P2RunAndVerify.run(plan, runSHA: sha)
    check(baseOut.naturalVerdict == "pass", "negative baseline natural pass")

    let negRoot = p2TempDir("neg-root")
    try? FileManager.default.createDirectory(atPath: negRoot, withIntermediateDirectories: true)
    let baseDir = (negRoot as NSString).appendingPathComponent("base")
    do { try P2IndBundleIO.write(dir: baseDir, out: baseOut) } catch {
        check(false, "negative baseline write failed: \(error)")
        try? FileManager.default.removeItem(atPath: negRoot)
        return
    }
    let baseReport = P2RunAndVerify.verify(dir: baseDir)
    check(baseReport.verdict == .pass && baseReport.problems.isEmpty,
          "negative baseline bundle verifies clean .pass from disk")

    var negDirs: [String] = [baseDir]
    func runNeg(_ label: String, expected: String = "fail", mutate: (String) -> Void) {
        let d = (negRoot as NSString).appendingPathComponent(label)
        p2CopyDir(baseDir, d)
        negDirs.append(d)
        mutate(d)
        let r = P2RunAndVerify.verify(dir: d)
        check(r.verdict.rawValue == expected
              && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction)
              && !r.allowsClaimingProductionPass(expectedTargetKind: "production"),
              "P2 evidence negative '\(label)' gives \(expected) and never allows pass (got \(r.verdict.rawValue), probs=\(r.problems.prefix(2)))")
    }

    for (name, fname) in [("missing-manifest", "manifest.json"), ("missing-records", "records.jsonl"),
                          ("missing-summary", "summary.json"), ("missing-cleanup", "cleanup.json"),
                          ("missing-fault-timeline", "fault-timeline.json")] {
        runNeg(name) { d in try? FileManager.default.removeItem(atPath: (d as NSString).appendingPathComponent(fname)) }
    }
    runNeg("jsonl-missing-trailing-newline") { d in
        let p = (d as NSString).appendingPathComponent("records.jsonl")
        var data = try! Data(contentsOf: URL(fileURLWithPath: p))
        data.removeLast()
        try! data.write(to: URL(fileURLWithPath: p))
    }
    runNeg("jsonl-extra-blank-line") { d in
        let p = (d as NSString).appendingPathComponent("records.jsonl")
        var data = try! Data(contentsOf: URL(fileURLWithPath: p))
        data.append(10)
        try! data.write(to: URL(fileURLWithPath: p))
    }
    runNeg("jsonl-corrupt-line") { d in
        let p = (d as NSString).appendingPathComponent("records.jsonl")
        var data = try! Data(contentsOf: URL(fileURLWithPath: p))
        data[20] = 0xFF
        try! data.write(to: URL(fileURLWithPath: p))
    }
    runNeg("rows-truncate-tail") { d in
        var rows = p2ReadRows(d)!; rows.removeLast(3); p2WriteRows(d, rows)
    }
    runNeg("rows-delete-middle") { d in
        var rows = p2ReadRows(d)!; rows.removeSubrange(10..<15); p2WriteRows(d, rows)
    }
    runNeg("rows-duplicate-middle") { d in
        var rows = p2ReadRows(d)!; rows.insert(rows[20], at: 21); p2WriteRows(d, rows)
    }
    runNeg("rows-swap-order") { d in
        var rows = p2ReadRows(d)!; rows.swapAt(5, 9); p2WriteRows(d, rows)
    }
    runNeg("row-ok-flipped") { d in
        var rows = p2ReadRows(d)!; rows[3]["ok"] = false; p2WriteRows(d, rows)
    }
    runNeg("row-effect-adjudication-changed") { d in
        var rows = p2ReadRows(d)!
        guard let idx = rows.firstIndex(where: { ($0["effects"] as? [String])?.isEmpty == false }) else { return }
        var effs = rows[idx]["effects"] as! [String]
        effs[0] = "rejected(forgedTamperEffect)"
        rows[idx]["effects"] = effs
        p2WriteRows(d, rows)
    }
    runNeg("row-delivery-wire-byte-tampered") { d in
        var rows = p2ReadRows(d)!
        guard let idx = rows.firstIndex(where: { ($0["deliveries"] as? [String])?.isEmpty == false }) else { return }
        var ds = rows[idx]["deliveries"] as! [String]
        ds[0] = ds[0] + "|tampered"
        rows[idx]["deliveries"] = ds
        p2WriteRows(d, rows)
    }
    runNeg("row-ready-snapshot-tampered") { d in
        var rows = p2ReadRows(d)!
        var snaps = rows[2]["nodeSnapshots"] as! [String]
        snaps[0] = snaps[0] + ",injectedFakeField=1"
        rows[2]["nodeSnapshots"] = snaps
        p2WriteRows(d, rows)
    }
    runNeg("row-stepHash-tampered") { d in
        var rows = p2ReadRows(d)!; rows[4]["stepHash"] = String(repeating: "0", count: 32); p2WriteRows(d, rows)
    }
    runNeg("row-simUs-tampered") { d in
        var rows = p2ReadRows(d)!; rows[4]["simUs"] = 999_999_999; p2WriteRows(d, rows)
    }
    runNeg("row-ok-string-type") { d in
        var rows = p2ReadRows(d)!; rows[2]["ok"] = "true"; p2WriteRows(d, rows)
    }
    runNeg("manifest-partial-string-type") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["partial"] = "false"; p2WriteObj(d, "manifest.json", m)
    }
    runNeg("manifest-seed-string-type") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["seed"] = "\(baseSeed)"; p2WriteObj(d, "manifest.json", m)
    }
    runNeg("manifest-seed-changed") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["seed"] = NSNumber(value: baseSeed + 1); p2WriteObj(d, "manifest.json", m)
    }
    runNeg("manifest-planDigest-changed") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["planDigest"] = "deadbeefdeadbeefdeadbeefdeadbeef"; p2WriteObj(d, "manifest.json", m)
    }
    runNeg("manifest-requirements-weakened") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["requirements"] = ["accepted": 0]; p2WriteObj(d, "manifest.json", m)
    }
    runNeg("manifest-faults-inflated") { d in
        var m = p2ReadObj(d, "manifest.json")!
        var f = m["faults"] as! [String: Any]; f["accepted"] = 999_999; m["faults"] = f
        p2WriteObj(d, "manifest.json", m)
    }
    runNeg("fault-timeline-entry-tampered") { d in
        let p = (d as NSString).appendingPathComponent("fault-timeline.json")
        var arr = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: p))) as! [[String: Any]]
        if !arr.isEmpty { arr[0]["simUs"] = 12345 }
        let data = try! JSONSerialization.data(withJSONObject: arr, options: [.sortedKeys])
        try! data.write(to: URL(fileURLWithPath: p))
    }
    runNeg("summary-counts-tampered") { d in
        var s = p2ReadObj(d, "summary.json")!; s["passed"] = 0; s["failed"] = 1; p2WriteObj(d, "summary.json", s)
    }
    runNeg("summary-manifest-verdict-mismatch") { d in
        var s = p2ReadObj(d, "summary.json")!; s["verdict"] = "fail"; p2WriteObj(d, "summary.json", s)
    }
    runNeg("cleanup-process-left") { d in
        var c = p2ReadObj(d, "cleanup.json")!; c["processesLeft"] = 1; p2WriteObj(d, "cleanup.json", c)
    }
    runNeg("cleanup-completed-false") { d in
        var c = p2ReadObj(d, "cleanup.json")!; c["completed"] = false; p2WriteObj(d, "cleanup.json", c)
    }
    runNeg("sha-all-zero") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["runSHA"] = String(repeating: "0", count: 40); p2WriteObj(d, "manifest.json", m)
    }
    runNeg("sha-unknown") { d in
        var m = p2ReadObj(d, "manifest.json")!; m["runSHA"] = "unknown"; p2WriteObj(d, "manifest.json", m)
    }
    runNeg("catalogID-swapped-to-other-valid-catalog") { d in
        var m = p2ReadObj(d, "manifest.json")!
        m["catalogID"] = P2ScriptCatalog.catalogID(for: "linkCombo7")
        p2WriteObj(d, "manifest.json", m)
    }
    runNeg("self-consistent-truncated-plan-still-fails") { d in
        guard let fullPlan = P2ScriptCatalog.regenerate(catalogID: baseCatalog, seed: baseSeed) else { return }
        var rows = p2ReadRows(d)!
        let keep = rows.count / 2
        rows = Array(rows.prefix(keep))
        p2WriteRows(d, rows)
        var m = p2ReadObj(d, "manifest.json")!
        m["stepCount"] = keep
        m["planDigest"] = P1IndJSON.canonicalPlanDigest(fullPlan.steps.prefix(keep).map { $0.hashToken })
        p2WriteObj(d, "manifest.json", m)
        var s = p2ReadObj(d, "summary.json")!
        s["total"] = keep; s["passed"] = keep; s["failed"] = 0
        p2WriteObj(d, "summary.json", s)
    }
    runNeg("partial-true-but-claims-pass-fails") { d in
        var m = p2ReadObj(d, "manifest.json")!
        m["partial"] = true; m["verdict"] = "pass"
        p2WriteObj(d, "manifest.json", m)
        var s = p2ReadObj(d, "summary.json")!
        s["verdict"] = "pass"; s["unverified"] = 0
        p2WriteObj(d, "summary.json", s)
    }

    // targetKind 冒充：改成模型或笼统 production 时绝不能宣称 P2 正式层通过
    do {
        let dBroad = (negRoot as NSString).appendingPathComponent("broad-target-scope")
        p2CopyDir(baseDir, dBroad); negDirs.append(dBroad)
        var m = p2ReadObj(dBroad, "manifest.json")!; m["targetKind"] = "production"
        p2WriteObj(dBroad, "manifest.json", m)
        let r = P2RunAndVerify.verify(dir: dBroad)
        check(r.verdict == .pass
              && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction)
              && !r.allowsClaimingProductionPass(expectedTargetKind: "production-p1-protocol")
              && !r.allowsClaimingProductionPass(expectedTargetKind: "production-p4-safety"),
              "broad production string in targetKind never satisfies exact P2 targetKind claim")
    }
    do {
        // runNeg 只检查不能 claim P2/production，这里额外断言改成 model 后也不能 claim P2 且能 claim model
        let dModel = (negRoot as NSString).appendingPathComponent("model-target-scope")
        p2CopyDir(baseDir, dModel); negDirs.append(dModel)
        var m = p2ReadObj(dModel, "manifest.json")!; m["targetKind"] = "p0-simulation-model"
        p2WriteObj(dModel, "manifest.json", m)
        let r = P2RunAndVerify.verify(dir: dModel)
        check(r.verdict == .pass && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction)
              && r.allowsClaimingProductionPass(expectedTargetKind: "p0-simulation-model"),
              "model-scope evidence passes only model scope, never production or P2")
    }

    // 自洽 partial=true 得 unverified 且绝不通过
    do {
        let d = (negRoot as NSString).appendingPathComponent("self-consistent-partial")
        try? FileManager.default.removeItem(atPath: d); negDirs.append(d)
        let out = P2RunAndVerify.run(plan, runSHA: sha, partial: true)
        try! P2IndBundleIO.write(dir: d, out: out)
        let r = P2RunAndVerify.verify(dir: d)
        check(r.verdict == .unverified && r.problems.isEmpty && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction)
              && out.records.count == baseOut.records.count,
              "self-consistent partial evidence yields unverified with zero integrity problems and full replay")
    }

    // 非空故障要求未满足：自洽 unverified；谎报 pass 判 fail
    do {
        var unmetPlan = plan
        unmetPlan.requirements = plan.requirements.merging(["faultThatNeverHappensXYZ": 5]) { _, new in new }
        let unmetRegen: (String, UInt64) -> P2Plan? = { cID, s in
            cID == unmetPlan.catalogID && s == unmetPlan.seed ? unmetPlan : nil
        }
        let d = (negRoot as NSString).appendingPathComponent("unmet-nonvacuity")
        try? FileManager.default.removeItem(atPath: d); negDirs.append(d)
        let out = P2RunAndVerify.run(unmetPlan, runSHA: sha)
        check(out.naturalVerdict == "unverified" && out.unmetRequirements == ["faultThatNeverHappensXYZ: got 0 < required 5"],
              "unmet fault non-vacuity makes online run unverified")
        try! P2IndBundleIO.write(dir: d, out: out)
        let r = P2RunAndVerify.verify(dir: d, regeneratePlan: unmetRegen)
        check(r.verdict == .unverified && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction),
              "offline verifier returns unverified for unexercised required fault")

        var lieM = out.manifest; lieM["verdict"] = "pass"
        var lieS = out.summary; lieS["verdict"] = "pass"; lieS["unverified"] = 0
        let lieOut = P2RunOutput(manifest: lieM, records: out.records, summary: lieS, cleanup: out.cleanup,
                                 faultTimeline: out.faultTimeline, naturalVerdict: "pass", unmetRequirements: [])
        let dLie = (negRoot as NSString).appendingPathComponent("unmet-lie-pass")
        try? FileManager.default.removeItem(atPath: dLie); negDirs.append(dLie)
        try! P2IndBundleIO.write(dir: dLie, out: lieOut)
        let rLie = P2RunAndVerify.verify(dir: dLie, regeneratePlan: unmetRegen)
        check(rLie.verdict == .fail && !rLie.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction),
              "lying pass when fault non-vacuity unmet is rejected as fail")
    }

    // 错误行为判定负例：把期望裁决改成违背 ADR 的结果（期望重复急停产生 99 次 emergency），
    // 真实生产行为不变 -> 在线与离线均判 fail，绝不通过。
    do {
        guard var wrongPlan = P2ScriptCatalog.regenerate(catalogID: baseCatalog, seed: baseSeed) else {
            check(false, "wrong behavior plan"); return
        }
        var replaced = false
        for i in 0..<wrongPlan.steps.count where wrongPlan.steps[i].expect.contains("count:emergency:1") {
            wrongPlan.steps[i].expect = "count:emergency:99"
            replaced = true
            break
        }
        check(replaced, "wrong behavior fixture found target step")
        let wrongRegen: (String, UInt64) -> P2Plan? = { cID, s in
            cID == wrongPlan.catalogID && s == wrongPlan.seed ? wrongPlan : nil
        }
        let out = P2RunAndVerify.run(wrongPlan, runSHA: sha)
        check(out.naturalVerdict == "fail" && P1IndJSON.int(out.summary, "failed") ?? 0 > 0,
              "incorrect expected adjudication fails online against real production behavior")
        let d = (negRoot as NSString).appendingPathComponent("wrong-behavior-expectation")
        try? FileManager.default.removeItem(atPath: d); negDirs.append(d)
        try! P2IndBundleIO.write(dir: d, out: out)
        let r = P2RunAndVerify.verify(dir: d, regeneratePlan: wrongRegen)
        check(r.verdict == .fail && r.failedCount > 0 && !r.allowsClaimingProductionPass(expectedTargetKind: P2RunAndVerify.targetKindProduction),
              "incorrect expected adjudication also fails offline production replay")
    }

    // 全部负例临时目录清理验证
    try? FileManager.default.removeItem(atPath: negRoot)
    let negLeft = negDirs.filter { FileManager.default.fileExists(atPath: $0) }.count
    check(!FileManager.default.fileExists(atPath: negRoot) && negLeft == 0,
          "P2 negative control directories fully cleaned up (leftover=\(negLeft))")
}

func runMultilinkP2ProductionRegressionTests() {
    runTest("indP2ProdPathDifferential", indP2ProdPathDifferentialTests)
    runTest("indP2ProdFaultMatrix", indP2ProdFaultMatrixTests)
    runTest("indP2ProdLifecycleDirect", indP2ProdLifecycleDirectTests)
    runTest("indP2ProdHostileAndNegative", indP2ProdHostileAndNegativeTests)
}
