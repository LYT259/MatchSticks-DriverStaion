import Foundation
import DSCore

// P1 心跳新鲜度故障脚本与执行器：脚本由 (catalogID, seed) 纯函数生成，时间全部使用整数微秒。
// 消息字节通过独立 P1RWire 预编码写进投递步骤，在线与离线复核各自用生产 MatchRoomMultilinkCodec 解码
// 和生产 HeartbeatLedger 重放，再与 RefLedger 独立模型和 ADR-0031 §4 不变量逐条核对。

struct P1HBPairConfig: Hashable {
    var pairMember: UInt32
    var memberMembership: [UInt8]
    var hostMembership: [UInt8]
    var roomID: UInt64
    var hostInitialLocalAtt: UInt64
    var hostInitialPeerAtt: UInt64
    var memberInitialLocalAtt: UInt64
    var memberInitialPeerAtt: UInt64
    var proofLifetime: Double
    var heartbeatInterval: Double
    var peerTimeout: Double
    var firstSequence: UInt64
    var hostClockOffsetUs: UInt64
    var memberClockOffsetUs: UInt64

    func localNowTimeInterval(role: String, simUs: UInt64) -> TimeInterval {
        let offset = role == "host" ? hostClockOffsetUs : memberClockOffsetUs
        return Double(simUs &+ offset) / 1_000_000
    }
}

struct P1HBStep: Hashable {
    var op: String
    var pairMember: UInt32
    var role: String
    var simUs: UInt64
    var messageID: UInt64
    var rev: UInt64
    var fp: UInt32
    var linkKind: String
    var wireHex: String
    var argA: UInt64
    var argB: UInt64
    var scenario: String

    var canonicalString: String {
        [scenario, op, String(pairMember), role, String(simUs), String(messageID), String(rev), String(fp),
         linkKind, wireHex, String(argA), String(argB)].joined(separator: "|")
    }

    var hashToken: String {
        P1IndJSON.canonicalPlanDigest([canonicalString])
    }
}

struct P1HBPlan: Hashable {
    var catalogID: String
    var seed: UInt64
    var configs: [UInt32: P1HBPairConfig]
    var steps: [P1HBStep]
    var requirements: [String: Int]

    func planTokens() -> [String] {
        steps.map { $0.hashToken }
    }
}

struct P1HBStepResult {
    var row: [String: Any]
    var stepOK: Bool
}

struct P1HBExecutor {
    var prodLedgers: [String: MatchRoomMultilinkProtocol.HeartbeatLedger] = [:]
    var refLedgers: [String: P1RefLedger] = [:]
    var prng: P1IndPRNG
    var faults: [String: Int] = [:]

    private mutating func bump(_ name: String) {
        faults[name, default: 0] += 1
    }

    init(plan: P1HBPlan) {
        prng = P1IndPRNG(seed: plan.seed ^ 0x51A7_0000_0000_0001)
        for (m, cfg) in plan.configs {
            guard let hostMem = MatchRoomMultilinkProtocol.MembershipID(bytes: cfg.hostMembership),
                  let memM = MatchRoomMultilinkProtocol.MembershipID(bytes: cfg.memberMembership) else { continue }
            let room = MatchRoomID(rawValue: cfg.roomID)
            prodLedgers["host:\(m)"] = MatchRoomMultilinkProtocol.HeartbeatLedger(
                roomID: room, localMemberID: .host, localMembershipID: hostMem,
                peerMemberID: MatchRoomMemberID(rawValue: m), peerMembershipID: memM,
                localAttachmentID: cfg.hostInitialLocalAtt, peerAttachmentID: cfg.hostInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: cfg.firstSequence)
            prodLedgers["member:\(m)"] = MatchRoomMultilinkProtocol.HeartbeatLedger(
                roomID: room, localMemberID: MatchRoomMemberID(rawValue: m), localMembershipID: memM,
                peerMemberID: .host, peerMembershipID: hostMem,
                localAttachmentID: cfg.memberInitialLocalAtt, peerAttachmentID: cfg.memberInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: cfg.firstSequence)
            refLedgers["host:\(m)"] = P1RefLedger(
                roomID: cfg.roomID, localMember: 1, localMembership: cfg.hostMembership,
                peerMember: m, peerMembership: cfg.memberMembership,
                localAttachment: cfg.hostInitialLocalAtt, peerAttachment: cfg.hostInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: cfg.firstSequence)
            refLedgers["member:\(m)"] = P1RefLedger(
                roomID: cfg.roomID, localMember: m, localMembership: cfg.memberMembership,
                peerMember: 1, peerMembership: cfg.hostMembership,
                localAttachment: cfg.memberInitialLocalAtt, peerAttachment: cfg.memberInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: cfg.firstSequence)
        }
    }

    struct LedgerDigest: Equatable {
        var localAtt: UInt64
        var peerAtt: UInt64
        var nextSeq: UInt64
        var hasLastFresh: Bool
        var lastFreshNs: UInt64
        var latestPeerSeq: UInt64
        var latestPeerAtt: UInt64
        var issuedCount: Int
    }

    static func digestOf(_ l: MatchRoomMultilinkProtocol.HeartbeatLedger) -> LedgerDigest {
        var ns: UInt64 = 0
        var has = false
        if let lf = l.lastFreshPeerAt, lf.isFinite {
            has = true
            ns = UInt64((lf * 1_000_000_000).rounded())
        }
        return LedgerDigest(localAtt: l.localAttachmentID, peerAtt: l.peerAttachmentID,
                            nextSeq: l.nextSequence, hasLastFresh: has, lastFreshNs: ns,
                            latestPeerSeq: l.latestPeerHeartbeat?.sequence ?? 0,
                            latestPeerAtt: l.latestPeerHeartbeat?.attachmentID ?? 0,
                            issuedCount: l.issuedHeartbeatCount)
    }

    static func digestOf(_ r: P1RefLedger) -> LedgerDigest {
        var ns: UInt64 = 0
        var has = false
        if let lf = r.lastFreshPeerAt, lf.isFinite {
            has = true
            ns = UInt64((lf * 1_000_000_000).rounded())
        }
        return LedgerDigest(localAtt: r.localAttachment, peerAtt: r.peerAttachment,
                            nextSeq: r.nextSequence, hasLastFresh: has, lastFreshNs: ns,
                            latestPeerSeq: r.latestPeerHb?.sequence ?? 0,
                            latestPeerAtt: r.latestPeerHb?.attachment ?? 0,
                            issuedCount: r.issuedCount)
    }

    static func prodLatestHb(_ l: MatchRoomMultilinkProtocol.HeartbeatLedger) -> P1RHeartbeat? {
        guard let h = l.latestPeerHeartbeat else { return nil }
        return P1RHeartbeat(attachment: h.attachmentID, sequence: h.sequence,
                            echoAttachment: h.echoAttachmentID, echoSequence: h.echoSequence,
                            revision: h.revision, fingerprint: h.stateFingerprint)
    }

    mutating func runStep(_ step: P1HBStep, index: Int, cfg: P1HBPairConfig) -> P1HBStepResult {
        let key = "\(step.role):\(step.pairMember)"
        let now = cfg.localNowTimeInterval(role: step.role, simUs: step.simUs)
        var outcome = ""
        var prodOK = false
        var refOK = false
        var wireOutHex = step.wireHex
        var prodExtraOK = true

        let beforeProd = prodLedgers[key].map(Self.digestOf)
        var beforeLatestProd: P1RHeartbeat?
        if let pl = prodLedgers[key] { beforeLatestProd = Self.prodLatestHb(pl) }

        switch step.op {
        case "make":
            if var pl = prodLedgers[key] {
                do {
                    let msg = try pl.makeMessage(messageID: step.messageID, at: now,
                                                 revision: step.rev, stateFingerprint: step.fp)
                    outcome = "ok"
                    prodOK = true
                    prodLedgers[key] = pl
                    if let data = try? MatchRoomMultilinkCodec.encode(.ordinary(msg)) {
                        wireOutHex = P1IndHex.dataHex(data)
                    } else {
                        prodExtraOK = false
                    }
                } catch {
                    outcome = "thrown:\(String(describing: error))"
                }
            }
            if var rl = refLedgers[key] {
                if let rmsg = rl.makeMessage(messageID: step.messageID, at: now,
                                             revision: step.rev, stateFingerprint: step.fp) {
                    refOK = true
                    refLedgers[key] = rl
                    if prodOK {
                        let refBytes = P1RWire.encode(.ordinary(rmsg)) ?? []
                        if P1IndHex.hex(refBytes) != wireOutHex { prodExtraOK = false }
                    }
                } else {
                    refOK = false
                }
            }
            if prodOK != refOK { prodExtraOK = false }
            if prodOK { bump("made") } else { bump("makeThrown") }

        case "receive":
            bump("delivered")
            bump("link:" + step.linkKind)
            let bytes = P1IndHex.bytes(step.wireHex)
            var prodMsg: MatchRoomMultilinkProtocol.Message?
            var refMsg: P1RMessage?
            switch MatchRoomMultilinkCodec.decode(Data(bytes)) {
            case .success(.ordinary(let m)): prodMsg = m
            default: break
            }
            if let rf = P1RWire.decode(bytes), case .ordinary(let rm) = rf { refMsg = rm }
            if (prodMsg != nil) != (refMsg != nil) { prodExtraOK = false }
            if let pm = prodMsg, let rm = refMsg, let converted = P1RFrame.fromProd(.ordinary(pm)), converted != P1RFrame.ordinary(rm) {
                prodExtraOK = false
            }
            if let pm = prodMsg, var pl = prodLedgers[key] {
                let v = pl.receive(pm, at: now)
                outcome = String(describing: v)
                prodLedgers[key] = pl
            } else if prodMsg == nil {
                outcome = "decodeRejected"
            } else {
                outcome = "unexpectedNonOrdinary"
            }
            if let rm = refMsg, var rl = refLedgers[key] {
                let rv = rl.receive(rm, at: now)
                if rv != outcome { prodExtraOK = false }
                refLedgers[key] = rl
            } else if refMsg == nil {
                if outcome != "decodeRejected" { prodExtraOK = false }
            }

        case "beginAttachment":
            if var pl = prodLedgers[key], let prodBool = Optional(pl.beginAttachment(localAttachmentID: step.argA, peerAttachmentID: step.argB)) {
                prodLedgers[key] = pl
                prodOK = prodBool
                outcome = prodBool ? "reattachOk" : "reattachRejected"
            }
            if var rl = refLedgers[key] {
                refOK = rl.beginAttachment(localAttachmentID: step.argA, peerAttachmentID: step.argB)
                refLedgers[key] = rl
            }
            if prodOK != refOK { prodExtraOK = false }
            bump(prodOK ? "beginAttachmentOk" : "beginAttachmentRejected")

        case "resetPeerAttachment":
            if var pl = prodLedgers[key] {
                prodOK = pl.resetPeerAttachment(step.argA)
                prodLedgers[key] = pl
                outcome = prodOK ? "resetPeerOk" : "resetPeerRejected"
            }
            if var rl = refLedgers[key] {
                refOK = rl.resetPeerAttachment(step.argA)
                refLedgers[key] = rl
            }
            if prodOK != refOK { prodExtraOK = false }
            bump(prodOK ? "resetPeerOk" : "resetPeerRejected")

        case "presence":
            guard let pl = prodLedgers[key], let rl = refLedgers[key] else {
                return P1HBStepResult(row: ["index": index, "stepHash": step.hashToken, "ok": false, "reason": "missingLedger"], stepOK: false)
            }
            let prodOn: Bool
            if let lf = pl.lastFreshPeerAt { prodOn = now >= lf && now - lf <= cfg.peerTimeout } else { prodOn = false }
            let refOn: Bool
            if let lf = rl.lastFreshPeerAt { refOn = now >= lf && now - lf <= cfg.peerTimeout } else { refOn = false }
            outcome = prodOn ? "online" : "offline"
            bump("presence_" + outcome)
            prodOK = true
            refOK = true
            prodExtraOK = prodOn == refOn

        case "faultMark":
            outcome = "fault:\(step.argB)"
            prodOK = true
            refOK = true
            prodExtraOK = true
            bump("fault:\(step.argB)")

        default:
            outcome = "unknownOp"
            prodExtraOK = false
        }

        guard let afterProdLedger = prodLedgers[key], let afterRefLedger = refLedgers[key] else {
            return P1HBStepResult(row: ["index": index, "stepHash": step.hashToken, "ok": false, "reason": "missingLedger"], stepOK: false)
        }
        let afterProd = Self.digestOf(afterProdLedger)
        let afterRef = Self.digestOf(afterRefLedger)
        let afterLatestProd = Self.prodLatestHb(afterProdLedger)
        let afterLatestRef = refLedgers[key]?.latestPeerHb

        // ADR-0031 §4 直接不变量（只依赖生产账本自身前后值与结果）+ 与独立参考模型逐状态比对
        var adrOK = prodExtraOK && afterProd == afterRef && afterLatestProd == afterLatestRef
        if let bp = beforeProd {
            if afterProd.hasLastFresh && !bp.hasLastFresh {
                if outcome != "fresh" { adrOK = false }
            } else if bp.hasLastFresh && !afterProd.hasLastFresh {
                if step.op != "beginAttachment" && step.op != "resetPeerAttachment" { adrOK = false }
            } else if bp.hasLastFresh && afterProd.hasLastFresh && afterProd.lastFreshNs < bp.lastFreshNs {
                adrOK = false
            }
            if step.op == "receive" {
                bump("outcome:" + outcome)
                if step.argA != 0 { bump("mark:\(step.argA)") }
                let mustNotRefresh = ["missingProof", "unknownProof", "expiredProof", "futureProof", "duplicate", "stale", "wrongAttachment", "invalid", "decodeRejected"]
                if mustNotRefresh.contains(outcome) {
                    if afterProd.hasLastFresh != bp.hasLastFresh || afterProd.lastFreshNs != bp.lastFreshNs { adrOK = false }
                }
                if outcome == "fresh" && !afterProd.hasLastFresh {
                    adrOK = false
                }
                let pureReject = ["invalid", "wrongAttachment", "duplicate", "stale", "decodeRejected"]
                if pureReject.contains(outcome), afterProd != bp || afterLatestProd != beforeLatestProd {
                    adrOK = false
                }
            }
        }

        var row: [String: Any] = [
            "index": index,
            "scenario": step.scenario,
            "stepHash": step.hashToken,
            "op": step.op,
            "linkKind": step.linkKind,
            "argA": NSNumber(value: step.argA),
            "argB": NSNumber(value: step.argB),
            "outcome": outcome,
            "hasLastFresh": afterProd.hasLastFresh,
            "lastFreshNs": NSNumber(value: afterProd.lastFreshNs),
            "localAtt": NSNumber(value: afterProd.localAtt),
            "peerAtt": NSNumber(value: afterProd.peerAtt),
            "nextSeq": NSNumber(value: afterProd.nextSeq),
            "latestPeerSeq": NSNumber(value: afterProd.latestPeerSeq),
            "latestPeerAtt": NSNumber(value: afterProd.latestPeerAtt),
            "issuedCount": afterProd.issuedCount,
            "ok": adrOK,
        ]
        if step.op == "make" || step.op == "receive" {
            row["wireHex"] = wireOutHex
        }
        return P1HBStepResult(row: row, stepOK: adrOK)
    }
}

// MARK: - P1 心跳场景脚本生成器（全部时间参数为显式注入的仿真参数，非生产默认值）

enum P1HBScriptGenerator {
    static let catalogPrefix = "p1hb."

    static let scenarioKeys: [String] = [
        "normal_three_link_5members",
        "delay_jitter_reorder",
        "single_link_loss",
        "two_link_loss",
        "total_loss_and_blackhole_recovery",
        "repeated_link_flapping",
        "stale_and_expired_echo",
        "replay_old_attachment_after_reattach",
        "forged_unknown_and_duplicate_echo",
        "identity_room_direction_membership_tamper",
        "high_watermark_fail_closed_and_recovery",
        "time_reversal_and_future_proof",
        "reset_peer_attachment_and_rejoin_rules",
        "sequence_exhaustion_and_invalid_message_id",
        "old_heartbeat_replay_cannot_extend_online",
    ]

    static func catalogID(for key: String) -> String { catalogPrefix + key + ".v1" }

    static func allCatalogIDs() -> [String] { scenarioKeys.map { catalogID(for: $0) } }

    static func makeConfig(pairMember m: UInt32, seed: UInt64, proofLifetime: Double = 0.3,
                           heartbeatInterval: Double = 0.1, peerTimeout: Double = 0.8,
                           firstSequence: UInt64 = 1, memberInitialAtt: UInt64? = nil) -> P1HBPairConfig {
        var rng = P1IndPRNG(seed: seed &+ UInt64(m) &* 0x9E37_79B9_7F4A_7C15)
        func nonZero16() -> [UInt8] {
            while true {
                let b = rng.bytes(16)
                if b.contains(where: { $0 != 0 }) { return b }
            }
        }
        let hostMem = nonZero16()
        let memM = nonZero16()
        var room = rng.next()
        if room == 0 { room = 1 }
        let memberAtt = memberInitialAtt ?? UInt64(m)
        return P1HBPairConfig(
            pairMember: m, memberMembership: memM, hostMembership: hostMem, roomID: room,
            hostInitialLocalAtt: 1, hostInitialPeerAtt: memberAtt,
            memberInitialLocalAtt: memberAtt, memberInitialPeerAtt: 1,
            proofLifetime: proofLifetime, heartbeatInterval: heartbeatInterval, peerTimeout: peerTimeout,
            firstSequence: firstSequence,
            hostClockOffsetUs: UInt64(rng.int(50_000_000, 120_000_000)),
            memberClockOffsetUs: UInt64(rng.int(200_000_000, 500_000_000)))
    }

    static func regenerate(catalogID: String, seed: UInt64) -> P1HBPlan? {
        guard catalogID.hasPrefix(catalogPrefix), catalogID.hasSuffix(".v1") else { return nil }
        let key = String(catalogID.dropFirst(catalogPrefix.count).dropLast(3))
        guard scenarioKeys.contains(key) else { return nil }
        let b = Builder(catalogID: catalogID, key: key, seed: seed)
        return b.buildScenario(key)
    }

    private struct Pending {
        var dueUs: UInt64
        var order: Int
        var m: UInt32
        var toRole: String
        var link: String
        var wireHex: String
    }

    private final class Builder {
        let catalogID: String
        let key: String
        let seed: UInt64
        var configs: [UInt32: P1HBPairConfig] = [:]
        var steps: [P1HBStep] = []
        var requirements: [String: Int] = [:]
        var genRef: [String: P1RefLedger] = [:]
        var nextMsgID: [String: UInt64] = [:]
        var lastSimUs: [String: UInt64] = [:]
        var pending: [Pending] = []
        var orderCounter: Int = 0
        var rng: P1IndPRNG
        var msgCounter: UInt64 = 100_000

        let allLinks = ["ethernet", "wifi", "bluetooth"]
        let linkDelayUs: [String: UInt64] = ["ethernet": 2_000, "wifi": 5_000, "bluetooth": 18_000]

        init(catalogID: String, key: String, seed: UInt64) {
            self.catalogID = catalogID
            self.key = key
            self.seed = seed
            self.rng = P1IndPRNG(seed: seed ^ 0xC0FFEE_1234_5678)
        }

        func setupPair(_ m: UInt32, firstSequence: UInt64 = 1, proofLifetime: Double = 0.3,
                       hbInterval: Double = 0.1, peerTimeout: Double = 0.8, memberAtt: UInt64? = nil) {
            let cfg = P1HBScriptGenerator.makeConfig(pairMember: m, seed: seed, proofLifetime: proofLifetime,
                                                     heartbeatInterval: hbInterval, peerTimeout: peerTimeout,
                                                     firstSequence: firstSequence, memberInitialAtt: memberAtt)
            configs[m] = cfg
            genRef["host:\(m)"] = P1RefLedger(
                roomID: cfg.roomID, localMember: 1, localMembership: cfg.hostMembership,
                peerMember: m, peerMembership: cfg.memberMembership,
                localAttachment: cfg.hostInitialLocalAtt, peerAttachment: cfg.hostInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: firstSequence)
            genRef["member:\(m)"] = P1RefLedger(
                roomID: cfg.roomID, localMember: m, localMembership: cfg.memberMembership,
                peerMember: 1, peerMembership: cfg.hostMembership,
                localAttachment: cfg.memberInitialLocalAtt, peerAttachment: cfg.memberInitialPeerAtt,
                proofLifetime: cfg.proofLifetime, firstSequence: firstSequence)
        }

        func customHbHex(m: UInt32, receiverRole: String,
                         room: UInt64? = nil, sender: UInt32? = nil, membership: [UInt8]? = nil,
                         keyAtt: UInt64? = nil, keyMsgID: UInt64? = nil, hbAtt: UInt64? = nil,
                         seq: UInt64 = 1, echoAtt: UInt64? = nil, echoSeq: UInt64? = nil,
                         rev: UInt64 = 1, fp: UInt32 = 77, dirOverride: UInt8? = nil) -> String {
            let cfg = configs[m]!
            msgCounter &+= 1
            let senderRole = receiverRole == "member" ? "host" : "member"
            let defaultDir: UInt8 = senderRole == "host" ? 1 : 0
            let defaultSender: UInt32 = senderRole == "host" ? 1 : m
            let defaultMem = senderRole == "host" ? cfg.hostMembership : cfg.memberMembership
            let defaultAtt: UInt64 = genRef["\(senderRole):\(m)"]?.localAttachment ?? (senderRole == "host" ? cfg.hostInitialLocalAtt : cfg.memberInitialLocalAtt)
            let ka = keyAtt ?? defaultAtt
            let msg = P1RMessage(dirRaw: dirOverride ?? defaultDir, room: room ?? cfg.roomID,
                                 sender: sender ?? defaultSender, membership: membership ?? defaultMem,
                                 attachment: ka, messageID: keyMsgID ?? msgCounter, kindRaw: 5,
                                 revision: rev, fingerprint: fp,
                                 body: .heartbeat(P1RHeartbeat(attachment: hbAtt ?? ka, sequence: seq,
                                                               echoAttachment: echoAtt, echoSequence: echoSeq,
                                                               revision: rev, fingerprint: fp)))
            return P1IndHex.hex(P1RWire.encode(.ordinary(msg)) ?? [])
        }

        func appendMake(m: UInt32, role: String, simUs: UInt64, rev: UInt64 = 7, fp: UInt32 = 0xABCD,
                        messageID: UInt64? = nil) -> String? {
            let k = "\(role):\(m)"
            let mid = messageID ?? (nextMsgID[k] ?? 1)
            nextMsgID[k] = max(nextMsgID[k] ?? 1, mid &+ 1)
            let effUs = max(simUs, lastSimUs[k] ?? simUs)
            lastSimUs[k] = effUs
            let now = configs[m]!.localNowTimeInterval(role: role, simUs: effUs)
            guard var ledger = genRef[k], let refMsg = ledger.makeMessage(messageID: mid, at: now, revision: rev, stateFingerprint: fp) else {
                // make 预期抛错也要发步骤（由执行器双向核对抛错与状态不变）
                steps.append(P1HBStep(op: "make", pairMember: m, role: role, simUs: effUs,
                                      messageID: mid, rev: rev, fp: fp, linkKind: "local",
                                      wireHex: "", argA: 0, argB: 0, scenario: catalogID))
                return nil
            }
            genRef[k] = ledger
            let wireHex = P1IndHex.hex(P1RWire.encode(.ordinary(refMsg)) ?? [])
            steps.append(P1HBStep(op: "make", pairMember: m, role: role, simUs: effUs,
                                  messageID: mid, rev: rev, fp: fp, linkKind: "local",
                                  wireHex: "", argA: 0, argB: 0, scenario: catalogID))
            return wireHex
        }

        func appendReceive(m: UInt32, role: String, simUs: UInt64, wireHex: String,
                           link: String = "ethernet", mark: UInt64 = 0, allowBackward: Bool = false) {
            let k = "\(role):\(m)"
            let effUs = allowBackward ? simUs : max(simUs, lastSimUs[k] ?? simUs)
            lastSimUs[k] = max(lastSimUs[k] ?? 0, effUs)
            steps.append(P1HBStep(op: "receive", pairMember: m, role: role, simUs: effUs,
                                  messageID: 0, rev: 0, fp: 0, linkKind: link,
                                  wireHex: wireHex, argA: mark, argB: 0, scenario: catalogID))
            let now = configs[m]!.localNowTimeInterval(role: role, simUs: effUs)
            if var ledger = genRef[k], let rf = P1RWire.decode(P1IndHex.bytes(wireHex)), case .ordinary(let rm) = rf {
                _ = ledger.receive(rm, at: now)
                genRef[k] = ledger
            }
        }

        func appendPresence(m: UInt32, role: String, simUs: UInt64) {
            let k = "\(role):\(m)"
            let effUs = max(simUs, lastSimUs[k] ?? simUs)
            lastSimUs[k] = effUs
            steps.append(P1HBStep(op: "presence", pairMember: m, role: role, simUs: effUs,
                                  messageID: 0, rev: 0, fp: 0, linkKind: "local",
                                  wireHex: "", argA: 0, argB: 0, scenario: catalogID))
        }

        func appendFaultMark(m: UInt32, role: String, simUs: UInt64, code: UInt64, mask: UInt64, label: String) {
            let k = "\(role):\(m)"
            let effUs = max(simUs, lastSimUs[k] ?? simUs)
            lastSimUs[k] = effUs
            steps.append(P1HBStep(op: "faultMark", pairMember: m, role: role, simUs: effUs,
                                  messageID: 0, rev: 0, fp: 0, linkKind: label,
                                  wireHex: "", argA: mask, argB: code, scenario: catalogID))
        }

        func appendControl(m: UInt32, role: String, simUs: UInt64, op: String, argA: UInt64, argB: UInt64 = 0) {
            let k = "\(role):\(m)"
            let effUs = max(simUs, lastSimUs[k] ?? simUs)
            lastSimUs[k] = effUs
            steps.append(P1HBStep(op: op, pairMember: m, role: role, simUs: effUs,
                                  messageID: 0, rev: 0, fp: 0, linkKind: "local",
                                  wireHex: "", argA: argA, argB: argB, scenario: catalogID))
            if var ledger = genRef[k] {
                if op == "beginAttachment" { _ = ledger.beginAttachment(localAttachmentID: argA, peerAttachmentID: argB) }
                else if op == "resetPeerAttachment" { _ = ledger.resetPeerAttachment(argA) }
                genRef[k] = ledger
            }
        }

        func scheduleFanout(fromRole: String, m: UInt32, toRole: String, wireHex: String, sentSimUs: UInt64,
                            links: [String], dropLinks: Set<String> = [], extraDup: Int = 0, reorderBias: Bool = false) {
            for (idx, link) in links.enumerated() where !dropLinks.contains(link) {
                let base = linkDelayUs[link] ?? 3_000
                let jitter = UInt64(rng.int(0, 1_500))
                let due = sentSimUs &+ base &+ jitter
                let copies = 1 + max(0, extraDup)
                for copy in 0..<copies {
                    orderCounter += 1
                    let copyDelay = UInt64(copy) &* 7_000
                    let bias = reorderBias ? UInt64((links.count - idx) * 4_000) : 0
                    pending.append(Pending(dueUs: due &+ copyDelay &+ bias, order: orderCounter,
                                           m: m, toRole: toRole, link: link, wireHex: wireHex))
                }
            }
        }

        func flushDue(upTo targetUs: UInt64) {
            let due = pending.filter { $0.dueUs <= targetUs }.sorted { ($0.dueUs, $0.order) < ($1.dueUs, $1.order) }
            pending.removeAll { $0.dueUs <= targetUs }
            for item in due {
                appendReceive(m: item.m, role: item.toRole, simUs: item.dueUs, wireHex: item.wireHex, link: item.link)
            }
        }

        func dropPending(onLinks links: Set<String>) {
            pending.removeAll { links.contains($0.link) }
        }

        func drainAll() {
            let all = pending.sorted { ($0.dueUs, $0.order) < ($1.dueUs, $1.order) }
            pending.removeAll()
            for item in all {
                appendReceive(m: item.m, role: item.toRole, simUs: item.dueUs, wireHex: item.wireHex, link: item.link)
            }
        }

        func bootstrap(_ ms: [UInt32], linksFor: (UInt32) -> [String], startUs: UInt64 = 10_000_000) -> UInt64 {
            var t = startUs
            for m in ms {
                if let hex = appendMake(m: m, role: "host", simUs: t) {
                    scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hex, sentSimUs: t, links: linksFor(m))
                }
            }
            t &+= 60_000
            flushDue(upTo: t)
            t &+= 20_000
            for m in ms {
                if let hex = appendMake(m: m, role: "member", simUs: t) {
                    scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: hex, sentSimUs: t, links: linksFor(m))
                }
            }
            t &+= 60_000
            flushDue(upTo: t)
            t &+= 20_000
            for m in ms {
                if let hex = appendMake(m: m, role: "host", simUs: t) {
                    scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hex, sentSimUs: t, links: linksFor(m))
                }
            }
            t &+= 50_000
            flushDue(upTo: t)
            drainAll()
            for m in ms {
                appendPresence(m: m, role: "host", simUs: t)
                appendPresence(m: m, role: "member", simUs: t)
            }
            return t
        }

        func currentAtt(m: UInt32, role: String) -> UInt64 {
            genRef["\(role):\(m)"]?.localAttachment ?? 1
        }

        func issuedSeqFromHex(_ hex: String) -> (att: UInt64, seq: UInt64)? {
            guard let f = P1RWire.decode(P1IndHex.bytes(hex)), case .ordinary(let m) = f, case .heartbeat(let h) = m.body else { return nil }
            return (h.attachment, h.sequence)
        }

        func buildScenario(_ scenarioKey: String) -> P1HBPlan {
            let t0: UInt64 = 10_000_000
            switch scenarioKey {
            case "normal_three_link_5members":
                let ms: [UInt32] = [2, 3, 4, 5, 6]
                for m in ms { setupPair(m) }
                var t = bootstrap(ms, linksFor: { _ in allLinks }, startUs: t0)
                for _ in 0..<8 {
                    t &+= 100_000
                    for m in ms {
                        if let h = appendMake(m: m, role: "member", simUs: t) {
                            scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: h, sentSimUs: t, links: allLinks)
                        }
                        if let h2 = appendMake(m: m, role: "host", simUs: t &+ 5_000) {
                            scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: h2, sentSimUs: t &+ 5_000, links: allLinks)
                        }
                    }
                    t &+= 40_000
                    flushDue(upTo: t)
                    for m in ms {
                        appendPresence(m: m, role: "host", simUs: t)
                        appendPresence(m: m, role: "member", simUs: t)
                    }
                }
                requirements = ["made": 80, "outcome:fresh": 40, "outcome:duplicate": 100,
                                "link:ethernet": 30, "link:wifi": 30, "link:bluetooth": 30, "presence_online": 20]

            case "delay_jitter_reorder":
                let m: UInt32 = 2
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                appendFaultMark(m: m, role: "host", simUs: t, code: 20, mask: 7, label: "all")
                var hexes: [String] = []
                for i in 0..<6 {
                    t &+= 20_000
                    if let h = appendMake(m: m, role: "member", simUs: t, rev: UInt64(10 + i)) { hexes.append(h) }
                }
                // 逆序投递 + 跨链路延迟差制造乱序到达
                for (idx, hx) in hexes.reversed().enumerated() {
                    t &+= 6_000
                    appendReceive(m: m, role: "host", simUs: t, wireHex: hx,
                                  link: allLinks[idx % 3], mark: 20)
                }
                appendPresence(m: m, role: "host", simUs: t &+ 1_000)
                t &+= 40_000
                if let freshHex = appendMake(m: m, role: "member", simUs: t) {
                    appendReceive(m: m, role: "host", simUs: t &+ 10_000, wireHex: freshHex, link: "ethernet")
                }
                appendPresence(m: m, role: "host", simUs: t &+ 15_000)
                requirements = ["mark:20": 6, "fault:20": 1, "outcome:stale": 3, "outcome:fresh": 2, "presence_online": 1]

            case "single_link_loss":
                let m: UInt32 = 2
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                appendFaultMark(m: m, role: "host", simUs: t, code: 1, mask: 1, label: "ethernet")
                for _ in 0..<6 {
                    t &+= 100_000
                    if let h = appendMake(m: m, role: "member", simUs: t) {
                        scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: h, sentSimUs: t,
                                       links: allLinks, dropLinks: ["ethernet"])
                    }
                    if let hh = appendMake(m: m, role: "host", simUs: t &+ 2_000) {
                        scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hh, sentSimUs: t &+ 2_000,
                                       links: allLinks, dropLinks: ["ethernet"])
                    }
                    t &+= 40_000
                    flushDue(upTo: t)
                    appendPresence(m: m, role: "host", simUs: t)
                    appendPresence(m: m, role: "member", simUs: t)
                }
                appendFaultMark(m: m, role: "host", simUs: t, code: 101, mask: 1, label: "ethernet")
                requirements = ["fault:1": 1, "fault:101": 1, "outcome:fresh": 8, "presence_online": 10,
                                "link:wifi": 5, "link:bluetooth": 5]

            case "two_link_loss":
                let m: UInt32 = 2
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                appendFaultMark(m: m, role: "host", simUs: t, code: 2, mask: 3, label: "ethernet+wifi")
                for _ in 0..<6 {
                    t &+= 100_000
                    if let h = appendMake(m: m, role: "member", simUs: t) {
                        scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: h, sentSimUs: t,
                                       links: ["bluetooth"])
                    }
                    if let hh = appendMake(m: m, role: "host", simUs: t &+ 2_000) {
                        scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hh, sentSimUs: t &+ 2_000,
                                       links: ["bluetooth"])
                    }
                    t &+= 40_000
                    flushDue(upTo: t)
                    appendPresence(m: m, role: "host", simUs: t)
                }
                requirements = ["fault:2": 1, "link:bluetooth": 10, "outcome:fresh": 8, "presence_online": 5]

            case "total_loss_and_blackhole_recovery":
                let m: UInt32 = 2
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                appendFaultMark(m: m, role: "host", simUs: t, code: 4, mask: 7, label: "all")
                for stepIdx in 0..<5 {
                    t &+= 300_000
                    // 隔离期间双方仍在本地产生心跳尝试发出，但对端收不到（无 receive 投递）
                    _ = appendMake(m: m, role: "member", simUs: t)
                    _ = appendMake(m: m, role: "host", simUs: t &+ 1_000)
                    appendPresence(m: m, role: "host", simUs: t &+ 2_000)
                    appendPresence(m: m, role: "member", simUs: t &+ 2_000)
                    _ = stepIdx
                }
                appendFaultMark(m: m, role: "host", simUs: t, code: 5, mask: 0, label: "all")
                for _ in 0..<4 {
                    t &+= 100_000
                    if let h = appendMake(m: m, role: "member", simUs: t) {
                        scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: h, sentSimUs: t, links: allLinks)
                    }
                    if let hh = appendMake(m: m, role: "host", simUs: t &+ 2_000) {
                        scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hh, sentSimUs: t &+ 2_000, links: allLinks)
                    }
                    t &+= 40_000
                    flushDue(upTo: t)
                    appendPresence(m: m, role: "host", simUs: t)
                }
                requirements = ["fault:4": 1, "fault:5": 1, "presence_offline": 6, "presence_online": 6, "outcome:fresh": 6]

            case "repeated_link_flapping":
                let m: UInt32 = 3
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                for i in 0..<8 {
                    let drop: Set<String> = i % 3 == 0 ? ["wifi", "bluetooth"] : (i % 3 == 1 ? ["ethernet"] : ["ethernet", "wifi"])
                    appendFaultMark(m: m, role: "member", simUs: t, code: 6, mask: 0, label: drop.sorted().joined(separator: "+"))
                    t &+= 70_000
                    if let h = appendMake(m: m, role: "member", simUs: t) {
                        scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: h, sentSimUs: t,
                                       links: allLinks, dropLinks: drop)
                    }
                    flushDue(upTo: t &+ 30_000)
                    t &+= 40_000
                    appendFaultMark(m: m, role: "member", simUs: t, code: 7, mask: 7, label: "all")
                    if let hh = appendMake(m: m, role: "host", simUs: t) {
                        scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hh, sentSimUs: t, links: allLinks, extraDup: 1)
                    }
                    flushDue(upTo: t &+ 35_000)
                }
                drainAll()
                appendPresence(m: m, role: "member", simUs: t &+ 1_000)
                requirements = ["fault:6": 8, "fault:7": 8, "outcome:duplicate": 4, "made": 16]

            case "stale_and_expired_echo":
                let m: UInt32 = 3
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                let mLocalAtt = currentAtt(m: m, role: "member")
                // 捕获成员本地最近发出且被主机回显过的一个心跳序号，然后推进超过 proofLifetime 使其过期
                let lastMemberSeq = genRef["member:\(m)"]!.nextSequence - 1
                t &+= 500_000 // > proofLifetime(0.3s)，仍接近 timeout
                let expiredHex = customHbHex(m: m, receiverRole: "member", seq: 50,
                                             echoAtt: mLocalAtt, echoSeq: lastMemberSeq)
                appendFaultMark(m: m, role: "member", simUs: t, code: 30, mask: 7, label: "all")
                appendReceive(m: m, role: "member", simUs: t, wireHex: expiredHex, link: "wifi", mark: 4)
                // 同序号重复与低序号 stale（对 host 账本注入）
                let hostLocalAtt = currentAtt(m: m, role: "host")
                let seqTen = customHbHex(m: m, receiverRole: "host", seq: 10, echoAtt: hostLocalAtt, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 500, wireHex: seqTen, link: "ethernet")
                let dupHex = customHbHex(m: m, receiverRole: "host", seq: 10, echoAtt: hostLocalAtt, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 1_000, wireHex: dupHex, link: "ethernet")
                let staleHex = customHbHex(m: m, receiverRole: "host", seq: 9, echoAtt: hostLocalAtt, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 2_000, wireHex: staleHex, link: "bluetooth")
                appendPresence(m: m, role: "member", simUs: t &+ 3_000)
                requirements = ["mark:4": 1, "outcome:expiredProof": 1, "outcome:duplicate": 1, "outcome:stale": 1]

            case "replay_old_attachment_after_reattach":
                let m: UInt32 = 2
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                let oldHostToMember: String? = appendMake(m: m, role: "host", simUs: t)
                t &+= 5_000
                let oldMemberToHost: String? = appendMake(m: m, role: "member", simUs: t)
                let oldHostAtt = currentAtt(m: m, role: "host")
                let oldMemberAtt = currentAtt(m: m, role: "member")
                t &+= 50_000
                // 双方推进 attachment：本端严格递增、对端不降低
                appendControl(m: m, role: "host", simUs: t, op: "beginAttachment", argA: oldHostAtt &+ 1, argB: oldMemberAtt &+ 1)
                appendControl(m: m, role: "member", simUs: t, op: "beginAttachment", argA: oldMemberAtt &+ 1, argB: oldHostAtt &+ 1)
                appendPresence(m: m, role: "host", simUs: t &+ 1_000)
                appendPresence(m: m, role: "member", simUs: t &+ 1_000)
                if let oldH = oldHostToMember {
                    appendReceive(m: m, role: "member", simUs: t &+ 5_000, wireHex: oldH, link: "wifi", mark: 1)
                }
                if let oldM = oldMemberToHost {
                    appendReceive(m: m, role: "host", simUs: t &+ 8_000, wireHex: oldM, link: "ethernet", mark: 1)
                }
                // 额外构造旧 attachment 但高序号的包也不能用
                let forgedOldAtt = customHbHex(m: m, receiverRole: "host", keyAtt: oldMemberAtt, hbAtt: oldMemberAtt, seq: 9_999)
                appendReceive(m: m, role: "host", simUs: t &+ 10_000, wireHex: forgedOldAtt, link: "bluetooth", mark: 1)
                appendPresence(m: m, role: "host", simUs: t &+ 12_000)
                // 新 attachment 正常握手证明恢复在线
                t &+= 40_000
                if let nh = appendMake(m: m, role: "host", simUs: t) {
                    appendReceive(m: m, role: "member", simUs: t &+ 5_000, wireHex: nh, link: "ethernet")
                }
                t &+= 20_000
                if let nm = appendMake(m: m, role: "member", simUs: t) {
                    appendReceive(m: m, role: "host", simUs: t &+ 5_000, wireHex: nm, link: "ethernet")
                }
                t &+= 20_000
                if let nh2 = appendMake(m: m, role: "host", simUs: t) {
                    appendReceive(m: m, role: "member", simUs: t &+ 5_000, wireHex: nh2, link: "ethernet")
                }
                appendPresence(m: m, role: "host", simUs: t &+ 10_000)
                appendPresence(m: m, role: "member", simUs: t &+ 10_000)
                requirements = ["beginAttachmentOk": 2, "mark:1": 3, "outcome:wrongAttachment": 3,
                                "presence_offline": 3, "outcome:fresh": 4, "presence_online": 2]

            case "forged_unknown_and_duplicate_echo":
                let m: UInt32 = 2
                setupPair(m)
                let t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                let hAtt = currentAtt(m: m, role: "host")
                // 从未发出过的 echoSeq
                let unkSeq = customHbHex(m: m, receiverRole: "host", seq: 40, echoAtt: hAtt, echoSeq: 777_777)
                appendReceive(m: m, role: "host", simUs: t &+ 5_000, wireHex: unkSeq, link: "injected", mark: 3)
                // 错误的本地 attachment 回显
                let unkAtt = customHbHex(m: m, receiverRole: "host", seq: 41, echoAtt: hAtt &+ 99, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 8_000, wireHex: unkAtt, link: "injected", mark: 3)
                // 同序号重复包不得刷新
                let dupSame = customHbHex(m: m, receiverRole: "host", seq: 41, echoAtt: hAtt, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 11_000, wireHex: dupSame, link: "wifi", mark: 5)
                let dupLower = customHbHex(m: m, receiverRole: "host", seq: 40, echoAtt: hAtt, echoSeq: 1)
                appendReceive(m: m, role: "host", simUs: t &+ 12_000, wireHex: dupLower, link: "wifi", mark: 5)
                appendPresence(m: m, role: "host", simUs: t &+ 15_000)
                requirements = ["mark:3": 2, "outcome:unknownProof": 2, "mark:5": 2, "outcome:duplicate": 1, "outcome:stale": 1]

            case "identity_room_direction_membership_tamper":
                setupPair(2)
                setupPair(3)
                let t = bootstrap([2, 3] as [UInt32], linksFor: { _ in allLinks }, startUs: t0)
                let cfg2 = configs[2]!
                let hAtt2 = currentAtt(m: 2, role: "host")
                // a) 错误 roomID
                appendReceive(m: 2, role: "host", simUs: t &+ 2_000, wireHex: customHbHex(m: 2, receiverRole: "host", room: cfg2.roomID &+ 1, seq: 900, echoAtt: hAtt2, echoSeq: 1), link: "injected", mark: 7)
                // b) 错误 senderID（成员 3 身份发到成员 2 账本）
                appendReceive(m: 2, role: "host", simUs: t &+ 4_000, wireHex: customHbHex(m: 2, receiverRole: "host", sender: 3, membership: configs[3]!.memberMembership, seq: 901), link: "injected", mark: 7)
                // c) 错误 membership
                var wrongMem = cfg2.memberMembership
                wrongMem[0] ^= 0xFF
                if wrongMem.allSatisfy({ $0 == 0 }) { wrongMem[1] = 1 }
                appendReceive(m: 2, role: "host", simUs: t &+ 6_000, wireHex: customHbHex(m: 2, receiverRole: "host", membership: wrongMem, seq: 902), link: "injected", mark: 7)
                // d) 错误方向（hostToMember 投给 host 账本）
                appendReceive(m: 2, role: "host", simUs: t &+ 8_000, wireHex: customHbHex(m: 2, receiverRole: "host", seq: 903, dirOverride: 1), link: "injected", mark: 7)
                // e) memberToHost 通道但 senderID 伪造为 1 → 编解码拒绝
                appendReceive(m: 2, role: "host", simUs: t &+ 10_000, wireHex: customHbHex(m: 2, receiverRole: "host", sender: 1, seq: 904, dirOverride: 0), link: "injected", mark: 6)
                // f) 成员 3 的正常心跳误投给成员 2 的账本 → 不能刷新成员 2
                appendReceive(m: 2, role: "host", simUs: t &+ 12_000, wireHex: customHbHex(m: 3, receiverRole: "host", seq: 5), link: "ethernet", mark: 7)
                // g) key.attachment 与 body hb.attachment 不一致 → 编解码拒绝
                appendReceive(m: 2, role: "host", simUs: t &+ 14_000, wireHex: customHbHex(m: 2, receiverRole: "host", keyAtt: hAtt2, hbAtt: hAtt2 &+ 1, seq: 905), link: "injected", mark: 6)
                // 推进超过 peerTimeout：上述伪造均未延长成员 2 在线证明
                appendPresence(m: 2, role: "host", simUs: t &+ 900_000)
                requirements = ["mark:7": 5, "mark:6": 2, "outcome:invalid": 4, "outcome:decodeRejected": 3, "presence_offline": 1]

            case "high_watermark_fail_closed_and_recovery":
                let m: UInt32 = 4
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                let hAtt = currentAtt(m: m, role: "host")
                // 超大序号 + 无效回显：抬高对端序号高水位但不刷新 lastFresh
                let bigSeq = customHbHex(m: m, receiverRole: "host", seq: 1_000_000, echoAtt: hAtt, echoSeq: 999_999)
                appendReceive(m: m, role: "host", simUs: t &+ 5_000, wireHex: bigSeq, link: "injected", mark: 8)
                // 后续正常低序号（带有效回显）也只能判 stale，不能刷新在线
                for i in 1...4 {
                    let lowSeq = customHbHex(m: m, receiverRole: "host", seq: UInt64(i), echoAtt: hAtt, echoSeq: 1)
                    appendReceive(m: m, role: "host", simUs: t &+ 10_000 &+ UInt64(i) * 3_000, wireHex: lowSeq, link: "ethernet", mark: 9)
                }
                appendPresence(m: m, role: "host", simUs: t &+ 900_000)
                // 通过 beginAttachment 开启新 attachment 后高水位清零、可恢复
                let mAtt = currentAtt(m: m, role: "member")
                appendControl(m: m, role: "host", simUs: t &+ 910_000, op: "beginAttachment", argA: 2, argB: mAtt &+ 1)
                appendControl(m: m, role: "member", simUs: t &+ 910_000, op: "beginAttachment", argA: mAtt &+ 1, argB: 2)
                t = t &+ 950_000
                if let h1 = appendMake(m: m, role: "host", simUs: t) {
                    appendReceive(m: m, role: "member", simUs: t &+ 5_000, wireHex: h1, link: "ethernet")
                }
                if let h2 = appendMake(m: m, role: "member", simUs: t &+ 20_000) {
                    appendReceive(m: m, role: "host", simUs: t &+ 25_000, wireHex: h2, link: "ethernet")
                }
                if let h3 = appendMake(m: m, role: "host", simUs: t &+ 40_000) {
                    appendReceive(m: m, role: "member", simUs: t &+ 45_000, wireHex: h3, link: "ethernet")
                }
                appendPresence(m: m, role: "host", simUs: t &+ 50_000)
                appendPresence(m: m, role: "member", simUs: t &+ 50_000)
                requirements = ["mark:8": 1, "mark:9": 4, "outcome:stale": 4, "presence_offline": 1,
                                "beginAttachmentOk": 2, "outcome:fresh": 4, "presence_online": 1]

            case "time_reversal_and_future_proof":
                let m: UInt32 = 5
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                // host 在 t+100ms 发出心跳，记录 host 本地发出的序号与时刻
                let hostIssuedSeq = genRef["host:\(m)"]!.nextSequence
                t &+= 100_000
                let issuedUs = t
                _ = appendMake(m: m, role: "host", simUs: issuedUs)
                // host 本地时钟倒退到该次发出之前（allowBackward=true）：now < issuedAt 必须判 futureProof 且不刷新
                let backSimUs = issuedUs &- 50_000
                let futureProofHex = customHbHex(m: m, receiverRole: "host", seq: 50_000,
                                                echoAtt: currentAtt(m: m, role: "host"), echoSeq: hostIssuedSeq)
                appendFaultMark(m: m, role: "host", simUs: issuedUs, code: 31, mask: 0, label: "clockReverse")
                appendReceive(m: m, role: "host", simUs: backSimUs, wireHex: futureProofHex, link: "injected", mark: 10, allowBackward: true)
                // 恢复单调递增时间后，正常回显仍可 fresh（lastFresh 单调不减）
                t = issuedUs &+ 60_000
                if let freshHex = appendMake(m: m, role: "member", simUs: t) {
                    appendReceive(m: m, role: "host", simUs: t &+ 5_000, wireHex: freshHex, link: "ethernet")
                }
                appendPresence(m: m, role: "host", simUs: t &+ 10_000)
                requirements = ["mark:10": 1, "fault:31": 1, "outcome:futureProof": 1, "outcome:fresh": 2]

            case "reset_peer_attachment_and_rejoin_rules":
                let m: UInt32 = 3
                setupPair(m)
                var t = bootstrap([m], linksFor: { _ in allLinks }, startUs: t0)
                // 非递增本地 attachment 拒绝
                appendControl(m: m, role: "host", simUs: t &+ 5_000, op: "beginAttachment", argA: 1, argB: 3)
                appendControl(m: m, role: "host", simUs: t &+ 6_000, op: "beginAttachment", argA: 0, argB: 4)
                // 对端 attachment 降低拒绝（host 账本当前 peerAtt=3，传 2）
                appendControl(m: m, role: "host", simUs: t &+ 7_000, op: "beginAttachment", argA: 2, argB: 2)
                // 成员 resetPeerAttachment：peer 是 host（att=1）→ 重置为 2，本端 localAtt/seq 保留但 freshness 清空
                appendControl(m: m, role: "member", simUs: t &+ 10_000, op: "resetPeerAttachment", argA: 2)
                appendPresence(m: m, role: "member", simUs: t &+ 11_000)
                // 旧 host attachment=1 的心跳被拒 wrongAttachment
                let oldHostHb = customHbHex(m: m, receiverRole: "member", keyAtt: 1, hbAtt: 1, seq: 99)
                appendReceive(m: m, role: "member", simUs: t &+ 15_000, wireHex: oldHostHb, link: "wifi", mark: 12)
                appendControl(m: m, role: "member", simUs: t &+ 16_000, op: "resetPeerAttachment", argA: 2)
                appendControl(m: m, role: "member", simUs: t &+ 17_000, op: "resetPeerAttachment", argA: 1)
                // host 端推进到 localAtt=2 后恢复双向证明
                appendControl(m: m, role: "host", simUs: t &+ 20_000, op: "beginAttachment", argA: 2, argB: currentAtt(m: m, role: "member"))
                t = t &+ 50_000
                if let h1 = appendMake(m: m, role: "host", simUs: t) {
                    appendReceive(m: m, role: "member", simUs: t &+ 5_000, wireHex: h1, link: "bluetooth")
                }
                if let h2 = appendMake(m: m, role: "member", simUs: t &+ 15_000) {
                    appendReceive(m: m, role: "host", simUs: t &+ 20_000, wireHex: h2, link: "bluetooth")
                }
                if let h3 = appendMake(m: m, role: "host", simUs: t &+ 30_000) {
                    appendReceive(m: m, role: "member", simUs: t &+ 35_000, wireHex: h3, link: "bluetooth")
                }
                appendPresence(m: m, role: "member", simUs: t &+ 40_000)
                appendPresence(m: m, role: "host", simUs: t &+ 40_000)
                requirements = ["beginAttachmentRejected": 3, "resetPeerOk": 1, "resetPeerRejected": 2,
                                "outcome:wrongAttachment": 1, "mark:12": 1, "presence_offline": 1, "presence_online": 2]

            case "sequence_exhaustion_and_invalid_message_id":
                let m: UInt32 = 2
                setupPair(m, firstSequence: UInt64.max - 2)
                let cfg = configs[m]!
                let t = t0
                // 正常发出 seq = .max - 1 与一条普通消息，再递增到 .max 后耗尽抛错不回绕
                _ = appendMake(m: m, role: "member", simUs: t, messageID: 10)
                _ = appendMake(m: m, role: "member", simUs: t &+ 10_000, messageID: 11)
                _ = appendMake(m: m, role: "member", simUs: t &+ 20_000, messageID: 12)
                _ = appendMake(m: m, role: "member", simUs: t &+ 30_000, messageID: 0)
                _ = appendMake(m: m, role: "member", simUs: t &+ 40_000, messageID: 13)
                _ = cfg
                requirements = ["made": 2, "makeThrown": 3]

            case "old_heartbeat_replay_cannot_extend_online":
                let linksMap: [UInt32: [String]] = [
                    2: ["ethernet"], 3: ["wifi"], 4: ["bluetooth"], 5: ["ethernet", "wifi"], 6: allLinks,
                ]
                for m in [2, 3, 4, 5, 6] as [UInt32] { setupPair(m) }
                var t = bootstrap([2, 3, 4, 5, 6] as [UInt32], linksFor: { linksMap[$0]! }, startUs: t0)
                // 捕获各成员早先发给 host 的真实心跳字节（包含历史新鲜回显）
                var capturedForHost: [UInt32: [String]] = [:]
                for m in [2, 3, 4, 5, 6] as [UInt32] {
                    var list: [String] = []
                    for j in 0..<2 {
                        if let hx = appendMake(m: m, role: "member", simUs: t &+ UInt64(j) * 5_000) { list.append(hx) }
                    }
                    capturedForHost[m] = list
                }
                t &+= 20_000
                // 先把捕获字节作为正常流量投递给 host，确保它们对应的序号已被 host 见过
                for m in [2, 3, 4, 5, 6] as [UInt32] {
                    for old in capturedForHost[m] ?? [] {
                        appendReceive(m: m, role: "host", simUs: t, wireHex: old, link: linksMap[m]!.first ?? "ethernet")
                        t &+= 2_000
                    }
                }
                t &+= 20_000
                let lastFreshBase = t
                // 成员 2 链路完全静默（不再产生新投递），只持续重放已见过的旧心跳字节；重放从已超过 peerTimeout 的时刻开始
                for round in 0..<5 {
                    let rt = lastFreshBase &+ 900_000 &+ UInt64(round) * 180_000
                    for old in capturedForHost[2] ?? [] {
                        appendReceive(m: 2, role: "host", simUs: rt, wireHex: old, link: "ethernet", mark: 11)
                    }
                    appendPresence(m: 2, role: "host", simUs: rt &+ 30_000)
                    for m in [3, 4, 5, 6] as [UInt32] {
                        if let hm = appendMake(m: m, role: "member", simUs: rt) {
                            scheduleFanout(fromRole: "member", m: m, toRole: "host", wireHex: hm, sentSimUs: rt, links: linksMap[m]!)
                        }
                        if let hh = appendMake(m: m, role: "host", simUs: rt &+ 1_000) {
                            scheduleFanout(fromRole: "host", m: m, toRole: "member", wireHex: hh, sentSimUs: rt &+ 1_000, links: linksMap[m]!)
                        }
                    }
                    flushDue(upTo: rt &+ 45_000)
                    for m in [3, 4, 5, 6] as [UInt32] {
                        appendPresence(m: m, role: "host", simUs: rt &+ 50_000)
                    }
                }
                appendPresence(m: 2, role: "host", simUs: lastFreshBase &+ 1_000_000)
                requirements = ["mark:11": 10, "presence_offline": 6, "presence_online": 20, "outcome:fresh": 20]

            default:
                break
            }
            return P1HBPlan(catalogID: catalogID, seed: seed, configs: configs,
                            steps: steps, requirements: requirements)
        }
    }
}

// MARK: - P1 心跳运行与离线重放复核

struct P1HBRunOutput {
    var manifest: [String: Any]
    var records: [[String: Any]]
    var summary: [String: Any]
    var cleanup: [String: Any]
    var naturalVerdict: String
    var unmetRequirements: [String]
}

enum P1HBRunAndVerify {
    static let targetKindProduction = "production-p1-protocol"

    private static func canonicalData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
    }

    static func run(_ plan: P1HBPlan, runSHA: String,
                    targetKind: String = targetKindProduction,
                    partial: Bool = false) -> P1HBRunOutput {
        var exec = P1HBExecutor(plan: plan)
        var rows: [[String: Any]] = []
        var passedSteps = 0
        var failedSteps = 0
        for (i, step) in plan.steps.enumerated() {
            guard let cfg = plan.configs[step.pairMember] else {
                rows.append(["index": i, "stepHash": step.hashToken, "ok": false, "reason": "missingPairConfig"])
                failedSteps += 1
                continue
            }
            let res = exec.runStep(step, index: i, cfg: cfg)
            if res.stepOK { passedSteps += 1 } else { failedSteps += 1 }
            rows.append(res.row)
        }
        var unmet: [String] = []
        for (key, minVal) in plan.requirements.sorted(by: { $0.key < $1.key }) {
            let got = exec.faults[key] ?? 0
            if got < minVal { unmet.append("\(key): got \(got) < required \(minVal)") }
        }
        let naturalVerdict: String
        if failedSteps > 0 { naturalVerdict = "fail" }
        else if !unmet.isEmpty { naturalVerdict = "unverified" }
        else { naturalVerdict = "pass" }

        let effectiveVerdict = partial ? "unverified" : naturalVerdict
        let manifest: [String: Any] = [
            "format": "matchsticks-ind-p1-evidence-v1",
            "suiteKind": "heartbeat-fault",
            "catalogID": plan.catalogID,
            "seed": NSNumber(value: plan.seed),
            "targetKind": targetKind,
            "runSHA": runSHA,
            "runSHAOrigin": P1IndSHA.originLabel(for: runSHA),
            "partial": partial,
            "stepCount": plan.steps.count,
            "planDigest": P1IndJSON.canonicalPlanDigest(plan.planTokens()),
            "requirements": plan.requirements,
            "faults": exec.faults,
            "verdict": effectiveVerdict,
            "timingScope": "simulation-injected-not-production-default",
        ]
        let summary: [String: Any] = [
            "total": plan.steps.count,
            "passed": passedSteps,
            "failed": failedSteps,
            "unverified": effectiveVerdict == "unverified" ? 1 : 0,
            "verdict": effectiveVerdict,
        ]
        let cleanup: [String: Any] = [
            "completed": true, "tempFilesLeft": 0, "processesLeft": 0,
        ]
        return P1HBRunOutput(manifest: manifest, records: rows, summary: summary,
                             cleanup: cleanup, naturalVerdict: naturalVerdict,
                             unmetRequirements: unmet)
    }

    static func verify(dir: String,
                       regeneratePlan: (String, UInt64) -> P1HBPlan?) -> P1IndBundleReport {
        let (loaded, loadProblems) = P1IndBundleLoader.load(dir: dir)
        guard let bundle = loaded else {
            return P1IndBundleReport(verdict: .fail, problems: loadProblems, checkedCount: 0,
                                     failedCount: 0, partial: true, targetKind: "", runSHA: "")
        }
        let h = P1IndBundleLoader.headerChecks(bundle, expectedSuiteKind: "heartbeat-fault")
        var problems = loadProblems + h.problems
        let m = bundle.manifest
        let catalogID = P1IndJSON.string(m, "catalogID") ?? ""
        guard let plan = regeneratePlan(catalogID, h.seed) else {
            problems.append("unknown catalogID \(catalogID)")
            return P1IndBundleReport(verdict: .fail, problems: problems, checkedCount: 0,
                                     failedCount: 0, partial: h.partial, targetKind: h.targetKind, runSHA: h.runSHA)
        }
        if P1IndJSON.string(m, "planDigest") != P1IndJSON.canonicalPlanDigest(plan.planTokens()) {
            problems.append("planDigest mismatch with regenerated plan")
        }
        if P1IndJSON.int(m, "stepCount") != plan.steps.count {
            problems.append("manifest stepCount != regenerated plan steps")
        }
        if let reqObj = m["requirements"] as? [String: Any] {
            if canonicalData(reqObj) != canonicalData(plan.requirements) {
                problems.append("manifest requirements differ from catalog requirements")
            }
        } else {
            problems.append("manifest requirements missing")
        }

        let recomputed = run(plan, runSHA: h.runSHA, targetKind: h.targetKind, partial: h.partial)
        if bundle.rows.count != recomputed.records.count {
            problems.append("records line count \(bundle.rows.count) != expected \(recomputed.records.count)")
        }
        for i in 0..<min(bundle.rows.count, recomputed.records.count) {
            let row = bundle.rows[i]
            let expectedRow = recomputed.records[i]
            if canonicalData(row) != canonicalData(expectedRow) {
                problems.append("row \(i) does not match offline production replay")
            }
            if P1IndJSON.string(row, "scenario") != plan.catalogID {
                problems.append("row \(i) scenario tag mismatch")
            }
        }

        let recomputedFaults = recomputed.manifest["faults"] as? [String: Int] ?? [:]
        if let recordedFaults = m["faults"] as? [String: Any] {
            if canonicalData(recordedFaults) != canonicalData(recomputedFaults) {
                problems.append("manifest faults counters differ from offline replay")
            }
        } else {
            problems.append("manifest faults missing")
        }

        let s = bundle.summary
        if P1IndJSON.int(s, "total") != plan.steps.count
            || P1IndJSON.int(s, "passed") != P1IndJSON.int(recomputed.summary, "passed")
            || P1IndJSON.int(s, "failed") != P1IndJSON.int(recomputed.summary, "failed") {
            problems.append("summary counts do not match offline replay")
        }

        let recomputedFailed = P1IndJSON.int(recomputed.summary, "failed") ?? 0
        let recomputedUnmet = !recomputed.unmetRequirements.isEmpty
        let manifestVerdict = P1IndJSON.string(m, "verdict") ?? ""

        if manifestVerdict == "pass" && (recomputedFailed > 0 || recomputedUnmet || !problems.isEmpty) {
            problems.append("manifest claims pass but offline replay found step failures, unmet fault non-vacuity, or integrity problems")
        }

        let integrityOK = !problems.contains(where: { !$0.hasPrefix("non-vacuity:") }) && recomputedFailed == 0
        let verdict: P1IndBundleReport.Verdict
        if !integrityOK {
            verdict = .fail
        } else if manifestVerdict == "unverified" || h.partial || recomputedUnmet {
            if manifestVerdict == "unverified" || h.partial {
                verdict = .unverified
            } else {
                // 非空未满足且未声明 unverified → 未验证，绝不算通过
                verdict = .unverified
                problems.append("non-vacuity: fault non-vacuity requirements unmet during offline replay")
            }
        } else if manifestVerdict == "pass" {
            verdict = .pass
        } else {
            verdict = .fail
        }
        return P1IndBundleReport(verdict: verdict, problems: problems, checkedCount: bundle.rows.count,
                                 failedCount: recomputedFailed, partial: h.partial,
                                 targetKind: h.targetKind, runSHA: h.runSHA)
    }
}
