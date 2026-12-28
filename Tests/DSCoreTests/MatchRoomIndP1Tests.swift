import Foundation
import DSCore

// Stage B-P1 独立故障仿真与差分回归：被测对象是 beta 上的真实 MatchRoomMultilinkCodec、
// MatchRoomMultilinkDiscoveryPacket、MatchRoomMultilinkBluetoothMeta、negotiate、State、Attachment、HeartbeatLedger。
// 期望值来自 P1RWire / P1RValidate / P1RefLedger 独立参考模型，绝不拿生产函数的自返回值当预期值。

enum P1RawByte {
    static func u16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func u32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    static func u64(_ v: UInt64) -> [UInt8] {
        u32(UInt32((v >> 32) & 0xFFFF_FFFF)) + u32(UInt32(v & 0xFFFF_FFFF))
    }

    static func frame(channel: UInt8, type: UInt8, payload: [UInt8], version: UInt8 = 2,
                      reserved: UInt8 = 0, declaredOverride: UInt16? = nil, crcOverride: UInt32? = nil,
                      fixCRC: Bool = true) -> [UInt8] {
        var b: [UInt8] = [0x4D, 0x53, 0x52, 0x4D, version, channel, type, reserved]
        b += u16(declaredOverride ?? UInt16(payload.count))
        b += payload
        let crc = crcOverride ?? P1IndCRC.checksum(b)
        if fixCRC || crcOverride != nil { b += u32(crc) }
        return b
    }

    static func recomputedCRC(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count >= 4 else { return bytes }
        var b = Array(bytes[0..<(bytes.count - 4)])
        b += u32(P1IndCRC.checksum(b))
        return b
    }

    static func payloadOf(_ frameBytes: [UInt8]) -> [UInt8] {
        guard frameBytes.count >= 14 else { return [] }
        return Array(frameBytes[10..<(frameBytes.count - 4)])
    }

    static func splicePayload(_ frameBytes: [UInt8], _ frameRange: Range<Int>, _ insert: [UInt8],
                              updateLength: Bool = true, fixCRC: Bool = true) -> [UInt8] {
        guard frameBytes.count >= 14, frameRange.lowerBound >= 10, frameRange.upperBound <= frameBytes.count - 4 else { return frameBytes }
        var payload = payloadOf(frameBytes)
        let pr = (frameRange.lowerBound - 10)..<(frameRange.upperBound - 10)
        payload.replaceSubrange(pr, with: insert)
        var b = Array(frameBytes[0..<10])
        if updateLength {
            b[8] = UInt8((payload.count >> 8) & 0xFF)
            b[9] = UInt8(payload.count & 0xFF)
        }
        b += payload
        b += Array(frameBytes.suffix(4))
        return fixCRC ? P1RawByte.recomputedCRC(b) : b
    }
}

enum P1CodecCorpus {
    static func mem(_ seedByte: UInt8) -> [UInt8] {
        var b: [UInt8] = [seedByte == 0 ? 1 : seedByte]
        for i in 1..<16 { b.append(UInt8(truncatingIfNeeded: Int(seedByte) &* 31 &+ i &* 17 &+ 1)) }
        return b
    }

    static let roomA: UInt64 = 0x0123_4567_89AB_CDEF
    static let roomB: UInt64 = 0xFEDC_BA98_7654_3210

    static func lobbyState(_ memberIDs: [UInt32] = [1, 2, 3, 4, 5, 6],
                           stations: [(UInt32, UInt8)] = [(1, 0), (2, 3)],
                           ready: [UInt32] = [1, 2], rev: UInt64 = 5) -> P1RState {
        var s = P1RState.initial(memberIDs: memberIDs)!
        for (m, st) in stations { s = s.assigning(m, to: st) ?? s }
        for m in ready { s = s.settingReady(true, for: m) ?? s }
        s.revision = rev
        return s.sealed()!
    }

    static func matchState(phaseRaw: UInt8, matchID: UInt32 = 9, participants: [UInt32] = [1, 2, 3],
                           memberIDs: [UInt32] = [1, 2, 3, 4, 5, 6], rev: UInt64 = 12) -> P1RState {
        var s = P1RState.initial(memberIDs: memberIDs)!
        let stationMap: [(UInt32, UInt8)] = [(1, 0), (2, 1), (3, 2), (4, 3), (5, 4), (6, 5)]
        for (m, st) in stationMap where memberIDs.contains(m) { s = s.assigning(m, to: st) ?? s }
        s = s.settingReady(true, for: 1) ?? s
        s = s.settingReady(true, for: 2) ?? s
        // assigning/settingReady 后构造比赛状态：显式组装再 sealed
        let assigns = memberIDs.sorted().map { id -> P1RStation in
            P1RStation(member: id, station: stationMap.first { $0.0 == id }?.1 ?? 0)
        }
        _ = s
        return P1RState(revision: rev, fingerprint: 0, matchID: matchID, assignments: assigns,
                        ready: [], participants: participants.sorted(), phaseRaw: phaseRaw).sealed()!
    }

    static func msg(dirRaw: UInt8, room: UInt64 = roomA, sender: UInt32, membership: [UInt8]? = nil,
                    att: UInt64 = 1, mid: UInt64, kind: UInt8, rev: UInt64 = 0, fp: UInt32 = 0,
                    body: P1RBody) -> P1RMessage {
        P1RMessage(dirRaw: dirRaw, room: room, sender: sender, membership: membership ?? mem(UInt8(truncatingIfNeeded: sender == 0 ? 9 : sender)),
                   attachment: att, messageID: mid, kindRaw: kind, revision: rev, fingerprint: fp, body: body)
    }

    static func hbMsg(dirRaw: UInt8, sender: UInt32, att: UInt64, seq: UInt64,
                      echoAtt: UInt64? = nil, echoSeq: UInt64? = nil, mid: UInt64 = 1,
                      rev: UInt64 = 7, fp: UInt32 = 0xA1B2_C3D4, room: UInt64 = roomA) -> P1RMessage {
        msg(dirRaw: dirRaw, room: room, sender: sender, att: att, mid: mid, kind: 5, rev: rev, fp: fp,
            body: .heartbeat(P1RHeartbeat(attachment: att, sequence: seq, echoAttachment: echoAtt,
                                          echoSequence: echoSeq, revision: rev, fingerprint: fp)))
    }

    static func stateMsg(kind: UInt8, state: P1RState, room: UInt64 = roomA, keyAtt: UInt64 = 1, mid: UInt64 = 2) -> P1RMessage {
        msg(dirRaw: 1, room: room, sender: 1, membership: mem(1), att: keyAtt, mid: mid, kind: kind,
            rev: state.revision, fp: state.fingerprint, body: .state(state))
    }

    static func baseValidFrames() -> [P1RFrame] {
        var out: [P1RFrame] = []
        let m1 = mem(1), m2 = mem(2)
        let name32 = "12345678901234567890123456789012"
        let nameUTF8 = "驱动站Alpha" // 7*3 + 5 = 26 字节以内
        let lobbyEmptyReady = lobbyState(ready: [], rev: 3)
        let lobbyReady = lobbyState(ready: [1, 2], rev: 6)
        let stCountdown = matchState(phaseRaw: 0)
        let stAuto = matchState(phaseRaw: 1)
        let stTrans = matchState(phaseRaw: 2)
        let stTeleop = matchState(phaseRaw: 3)
        let stFinished = matchState(phaseRaw: 4)

        // join（允许 roomID=0 与非 0，membership/attachment 与 key 一致）
        for room in [UInt64(0), roomA] {
            out.append(.ordinary(msg(dirRaw: 0, room: room, sender: 0, membership: m2, att: 4, mid: 1, kind: 1,
                                     body: .join(P1RJoin(code: "004207", name: nameUTF8, capabilities: 7, membership: m2, attachment: 4)))))
        }
        out.append(.ordinary(msg(dirRaw: 0, room: roomA, sender: 0, membership: m2, att: 1, mid: UInt64.max, kind: 1,
                                 body: .join(P1RJoin(code: "000001", name: name32, capabilities: 7, membership: m2, attachment: 1)))))
        // rejoin
        out.append(.ordinary(msg(dirRaw: 0, room: roomA, sender: 2, membership: m2, att: 5, mid: 2, kind: 2,
                                 body: .join(P1RJoin(code: "004207", name: "Rejoiner", capabilities: 7, membership: m2, attachment: 5)))))
        // joinAccept（成员未 Ready、未在参赛者、站位已分配或未分配均可）
        var sAccept = lobbyState(stations: [(1, 0), (2, 3)], ready: [], rev: 4)
        sAccept = sAccept.sealed()!
        out.append(.ordinary(msg(dirRaw: 1, room: roomA, sender: 1, membership: m1, att: 1, mid: 3, kind: 3,
                                 rev: sAccept.revision, fp: sAccept.fingerprint,
                                 body: .joinAccept(P1RJoinAccept(memberID: 2, membership: m2, attachment: 9,
                                                                 capabilities: 7, state: sAccept)))))
        // rejected
        out.append(.ordinary(msg(dirRaw: 1, room: 0, sender: 1, membership: m1, att: 1, mid: 4, kind: 4,
                                 body: .rejection(P1RRejection(targetMember: 0, targetMembership: m2, targetAttachment: 4,
                                                               requestMessageID: 1, requestKindRaw: 1, reasonRaw: 2)))))
        for (reason, rk, target) in [(UInt8(0), UInt8(2), UInt32(2)), (3, 1, 0), (7, 8, 2), (9, 5, 3)] as [(UInt8, UInt8, UInt32)] {
            out.append(.ordinary(msg(dirRaw: 1, room: roomA, sender: 1, membership: m1, att: 1, mid: 5, kind: 4,
                                     body: .rejection(P1RRejection(targetMember: target, targetMembership: m2, targetAttachment: 5,
                                                                   requestMessageID: 42, requestKindRaw: rk, reasonRaw: reason)))))
        }
        // heartbeat 双向（空回显、成对非零回显、边界序号）
        out.append(.ordinary(hbMsg(dirRaw: 0, sender: 2, att: 4, seq: 1, mid: 11)))
        out.append(.ordinary(hbMsg(dirRaw: 1, sender: 1, att: 1, seq: 99, echoAtt: 4, echoSeq: 12, mid: 12)))
        out.append(.ordinary(hbMsg(dirRaw: 0, sender: UInt32.max, att: UInt64.max, seq: UInt64.max,
                                   echoAtt: UInt64.max, echoSeq: UInt64.max, mid: UInt64.max, room: roomB)))
        // safetyState 全部合法枚举值组合（成员上报）
        for c in UInt8(0)...2 {
            for l in UInt8(0)...2 {
                for e in UInt8(0)...2 {
                    out.append(.ordinary(msg(dirRaw: 0, room: roomA, sender: 2, membership: m2, att: 4, mid: 20,
                                             kind: 6, body: .safety(P1RSafetyReport(conn: c, link: l, estop: e)))))
                }
            }
        }
        // host safetyState / station / ready / countdown / matchStart / phase / abort / snapshot
        out.append(.ordinary(stateMsg(kind: 6, state: stTeleop)))
        out.append(.ordinary(stateMsg(kind: 6, state: lobbyEmptyReady)))
        out.append(.ordinary(stateMsg(kind: 7, state: lobbyReady)))
        out.append(.ordinary(stateMsg(kind: 8, state: lobbyReady)))
        out.append(.ordinary(msg(dirRaw: 0, room: roomA, sender: 2, membership: m2, att: 4, mid: 30, kind: 8, body: .ready(true))))
        out.append(.ordinary(msg(dirRaw: 0, room: roomA, sender: 3, membership: mem(3), att: 1, mid: 31, kind: 8, body: .ready(false))))
        out.append(.ordinary(stateMsg(kind: 9, state: stCountdown)))
        out.append(.ordinary(stateMsg(kind: 10, state: stAuto)))
        out.append(.ordinary(stateMsg(kind: 11, state: stAuto)))
        out.append(.ordinary(stateMsg(kind: 11, state: stTrans)))
        out.append(.ordinary(stateMsg(kind: 11, state: stTeleop)))
        out.append(.ordinary(stateMsg(kind: 12, state: stFinished)))
        out.append(.ordinary(stateMsg(kind: 13, state: lobbyReady)))
        out.append(.ordinary(stateMsg(kind: 13, state: stTeleop)))
        // log / diagnostic 双向、空/1/954 字节负载
        for kind in [UInt8(14), UInt8(15)] {
            for (dir, sender) in [(UInt8(0), UInt32(2)), (UInt8(1), UInt32(1))] {
                for size in [0, 1, 137, 954] {
                    let data = (0..<size).map { UInt8(($0 &* 13 &+ Int(kind)) & 0xFF) }
                    out.append(.ordinary(msg(dirRaw: dir, room: roomA, sender: sender, membership: sender == 1 ? m1 : mem(UInt8(sender)),
                                             att: 1, mid: UInt64(size &+ 1), kind: kind, body: .data(data))))
                }
            }
        }
        // emergency 独立通道金样本与边界
        out.append(.emergency(P1RIncident(room: roomA, originMember: 2, originMembership: m2, sequence: 1)))
        out.append(.emergency(P1RIncident(room: roomB, originMember: 6, originMembership: mem(6), sequence: UInt64.max)))
        out.append(.emergency(P1RIncident(room: 1, originMember: UInt32.max, originMembership: mem(9), sequence: UInt64.max - 1)))
        return out
    }
}

// MARK: - 确定性差分测试计划（纯参考模型与字节函数生成，供在线与离线复核共用）

struct P1BytePlan {
    var tokens: [String]
    var mustReject: Set<Int>
}

enum P1CodecPlanCatalog {
    static let fullCatalogID = "p1-codec-differential-v1"
    static let smallCatalogID = "p1-codec-negative-small-v1"
    static let discoveryMetaCatalogID = "p1-discovery-meta-differential-v1"
    static let discoveryMetaSmallCatalogID = "p1-discovery-meta-negative-small-v1"

    static func plan(catalogID: String, seed: UInt64) -> P1BytePlan? {
        switch catalogID {
        case fullCatalogID: return buildMSRMPlan(seed: seed, small: false)
        case smallCatalogID: return buildMSRMPlan(seed: seed, small: true)
        case discoveryMetaCatalogID: return buildDiscoveryMetaPlan(seed: seed, small: false)
        case discoveryMetaSmallCatalogID: return buildDiscoveryMetaPlan(seed: seed, small: true)
        default: return nil
        }
    }

    static func tokensFor(catalogID: String, seed: UInt64) -> [String]? {
        plan(catalogID: catalogID, seed: seed)?.tokens
    }

    private static func token(_ wire: String, _ bytes: [UInt8]) -> String {
        "\(wire):\(P1IndHex.hex(bytes))"
    }

    private static func buildMSRMPlan(seed: UInt64, small: Bool) -> P1BytePlan {
        var tokens: [String] = []
        var mustReject = Set<Int>()
        var rng = P1IndPRNG(seed: seed ^ 0xB17F_1DEA_0001)

        func appendMSRM(_ bytes: [UInt8], mustBeRejected: Bool = false) {
            let idx = tokens.count
            tokens.append(token("msrm", bytes))
            if mustBeRejected { mustReject.insert(idx) }
        }

        let bases: [([UInt8], P1RFrame)] = P1CodecCorpus.baseValidFrames().compactMap { f in
            guard let b = P1RWire.encode(f) else { return nil }
            return (b, f)
        }
        for (b, _) in bases { appendMSRM(b) }

        // 1) 头部逐比特翻转（含魔数、版本、通道、类型、reserved、长度字段），不修复 CRC → 必须全部拒绝
        let headerFlipBases = small ? Array(bases.prefix(4)) : stride(from: 0, to: bases.count, by: max(1, bases.count / 24)).map { bases[$0] }
        for (b, _) in headerFlipBases {
            for byteIdx in 0..<10 {
                for bit in 0..<8 {
                    var c = b
                    c[byteIdx] ^= UInt8(1 << bit)
                    appendMSRM(c, mustBeRejected: true)
                }
            }
        }

        // 2) 完整帧逐字节单比特翻转（载荷+CRC），不修复 CRC → CRC32C 必须 100% 拒绝
        let smallBases = bases.filter { $0.0.count <= 160 }
        let bodyFlipBases = small ? Array(smallBases.prefix(2)) : Array(smallBases.prefix(8))
        for (b, _) in bodyFlipBases {
            let step = b.count > 120 ? 2 : 1
            for byteIdx in stride(from: 10, to: b.count, by: step) {
                for bit in 0..<8 {
                    var c = b
                    c[byteIdx] ^= UInt8(1 << bit)
                    appendMSRM(c, mustBeRejected: true)
                }
            }
        }

        // 3) 所有合法帧的前缀截断与尾随字节 → 必须全部拒绝
        let truncBases = small ? Array(bases.prefix(6)) : bases
        for (b, _) in truncBases {
            let strideLen = b.count > 80 ? 3 : 1
            for cut in stride(from: 0, to: b.count, by: strideLen) {
                appendMSRM(Array(b.prefix(cut)), mustBeRejected: true)
            }
            appendMSRM(b + [0x00], mustBeRejected: true)
            appendMSRM(b + [0xAA, 0xBB], mustBeRejected: true)
            appendMSRM(b + [UInt8](repeating: 0xFF, count: 20), mustBeRejected: true)
        }

        // 4) 版本在 CRC 之前拒绝：错误版本 + 坏 CRC / 好 CRC 都必须拒绝（错误码在套件内单独核对）
        for v: UInt8 in [0, 1, 3, 4, 2, 99, 255] where v != 2 {
            let payload = P1RawByte.payloadOf(bases[0].0)
            appendMSRM(P1RawByte.frame(channel: 0, type: 8, payload: payload, version: v, crcOverride: 0xDEAD_BEEF), mustBeRejected: true)
            appendMSRM(P1RawByte.frame(channel: 0, type: 8, payload: payload, version: v, fixCRC: true), mustBeRejected: true)
        }

        // 5) 结构字段语义变异（参考模型编码器产出带有效 CRC 的字节，双方都必须按语义接受/拒绝）
        var ordinaryMsgs: [P1RMessage] = []
        var emergencyIncs: [P1RIncident] = []
        for (_, f) in bases {
            switch f {
            case .ordinary(let m): ordinaryMsgs.append(m)
            case .emergency(let inc): emergencyIncs.append(inc)
            }
        }
        let selectedMsgs = small ? Array(ordinaryMsgs.prefix(10)) : ordinaryMsgs
        for m in selectedMsgs {
            var variants: [P1RMessage] = []
            func add(_ mut: (inout P1RMessage) -> Void) {
                var c = m; mut(&c); variants.append(c)
            }
            add { $0.room = 0 }
            add { $0.room = P1CodecCorpus.roomB }
            add { $0.attachment = 0 }
            add { $0.messageID = 0 }
            add { $0.sender = 0 }
            add { $0.sender = 1 }
            add { $0.sender = $0.sender &+ 1 }
            add { $0.membership = [UInt8](repeating: 0, count: 16) }
            add { $0.membership[0] ^= 0x55 }
            add { $0.revision &+= 1 }
            add { $0.fingerprint ^= 0x1 }
            add { $0.dirRaw ^= 1 }
            add { $0.kindRaw = ($0.kindRaw % 15) + 1 }
            add { $0.kindRaw = 0 }
            add { $0.kindRaw = 16 }
            add { $0.kindRaw = 255 }
            add { $0.body = .data([0x01, 0x02, 0x03]) }
            add { $0.body = .ready(true) }
            add { $0.body = .safety(P1RSafetyReport(conn: 0, link: 0, estop: 1)) }
            for v in variants {
                if let b = P1RWire.encode(.ordinary(v)) { appendMSRM(b) }
            }
        }
        for inc in emergencyIncs {
            let fields: [P1RIncident] = [
                P1RIncident(room: 0, originMember: inc.originMember, originMembership: inc.originMembership, sequence: inc.sequence),
                P1RIncident(room: inc.room, originMember: 0, originMembership: inc.originMembership, sequence: inc.sequence),
                P1RIncident(room: inc.room, originMember: inc.originMember, originMembership: inc.originMembership, sequence: 0),
                P1RIncident(room: inc.room, originMember: inc.originMember, originMembership: [UInt8](repeating: 0, count: 16), sequence: inc.sequence),
            ]
            for f in fields {
                if let b = P1RWire.encode(.emergency(f)) { appendMSRM(b, mustBeRejected: true) }
            }
            let baseB = P1RWire.encode(.emergency(inc))!
            for badType in [UInt8(0), UInt8(2), UInt8(255)] {
                var c = baseB; c[6] = badType
                appendMSRM(P1RawByte.recomputedCRC(c), mustBeRejected: true)
            }
            for badCh in [UInt8(3), UInt8(16), UInt8(255)] {
                var c = baseB; c[5] = badCh
                appendMSRM(P1RawByte.recomputedCRC(c), mustBeRejected: true)
            }
            var ch0 = baseB; ch0[5] = 0
            appendMSRM(P1RawByte.recomputedCRC(ch0), mustBeRejected: true)
            // 急停长度字段改错（36 -> 35/37）并修 CRC 也拒绝
            let payload = P1RawByte.payloadOf(baseB)
            appendMSRM(P1RawByte.frame(channel: 2, type: 1, payload: payload, declaredOverride: 35), mustBeRejected: true)
            appendMSRM(P1RawByte.frame(channel: 2, type: 1, payload: payload, declaredOverride: 37), mustBeRejected: true)
        }

        // 6) 针对特定 wire 偏移的精修字节变异（全部重算正确 CRC，隔离测试单一语义规则）
        func findPayloadFrame(kind: UInt8, dir: UInt8) -> [UInt8]? {
            bases.first { $0.0[5] == dir && $0.0[6] == kind && $0.0[5] != 2 }?.0
        }
        if let readyF = findPayloadFrame(kind: 8, dir: 0) {
            for rawBool in [UInt8(0), UInt8(2), UInt8(255)] {
                appendMSRM(P1RawByte.splicePayload(readyF, (readyF.count - 5)..<(readyF.count - 4), [rawBool]), mustBeRejected: rawBool > 1)
            }
            appendMSRM(P1RawByte.splicePayload(readyF, (readyF.count - 4)..<(readyF.count - 4), [0x00]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(readyF, (readyF.count - 5)..<(readyF.count - 4), []), mustBeRejected: true)
        }
        // 半回显：构造原本带回显的心跳，再清零回显 attachment 或回显 sequence 一侧（必须拒绝）
        let echoAttRange = (10 + 56 + 16)..<(10 + 56 + 24)
        let echoSeqRange = (10 + 56 + 24)..<(10 + 56 + 32)
        let paired = P1CodecCorpus.hbMsg(dirRaw: 0, sender: 2, att: 4, seq: 5, echoAtt: 1, echoSeq: 3, mid: 9)
        if let pb = P1RWire.encode(.ordinary(paired)) {
            appendMSRM(P1RawByte.splicePayload(pb, echoAttRange, P1RawByte.u64(0)), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(pb, echoSeqRange, P1RawByte.u64(0)), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(pb, (10 + 56 + 8)..<(10 + 56 + 16), P1RawByte.u64(0)), mustBeRejected: true)
        }
        if let stateF = findPayloadFrame(kind: 7, dir: 1) {
            let acIndex = 10 + 72
            appendMSRM(P1RawByte.splicePayload(stateF, acIndex..<(acIndex + 1), [0]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(stateF, acIndex..<(acIndex + 1), [7]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(stateF, acIndex..<(acIndex + 1), [200]), mustBeRejected: true)
            let firstStIndex = 10 + 77
            appendMSRM(P1RawByte.splicePayload(stateF, firstStIndex..<(firstStIndex + 1), [6]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(stateF, firstStIndex..<(firstStIndex + 1), [0xFE]), mustBeRejected: true)
            // 首项 memberID 改成非 1（非房主排头）
            appendMSRM(P1RawByte.splicePayload(stateF, (10 + 73)..<(10 + 77), P1RawByte.u32(2)), mustBeRejected: true)
            // 破坏 state 内 fingerprint（payload 64..68）
            appendMSRM(P1RawByte.splicePayload(stateF, (10 + 64)..<(10 + 68), P1RawByte.u32(0x1234_5678)), mustBeRejected: true)
        }
        if let joinF = findPayloadFrame(kind: 1, dir: 0) {
            let payload = P1RawByte.payloadOf(joinF)
            let nLen = Int(payload[62])
            let capsPayloadOffset = 10 + 63 + nLen
            for caps in [UInt8(0x00), UInt8(0x03), UInt8(0x05), UInt8(0x08), UInt8(0x80), UInt8(0xFF)] {
                appendMSRM(P1RawByte.splicePayload(joinF, capsPayloadOffset..<(capsPayloadOffset + 1), [caps]), mustBeRejected: true)
            }
            appendMSRM(P1RawByte.splicePayload(joinF, (10 + 62)..<(10 + 63), [0]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(joinF, (10 + 62)..<(10 + 63), [33]), mustBeRejected: true)
            appendMSRM(P1RawByte.splicePayload(joinF, (10 + 62)..<(10 + 63), [255]), mustBeRejected: true)
            // join body 内 attachment 与 key.attachment 不一致（body attachment 在 key 后偏移 16+8 之后）
            let bodyAttOffset = 10 + 63 + nLen + 1 + 16
            appendMSRM(P1RawByte.splicePayload(joinF, bodyAttOffset..<(bodyAttOffset + 8), P1RawByte.u64(999)), mustBeRejected: true)
        }
        if let jaF = findPayloadFrame(kind: 3, dir: 1) {
            let capsOffset = 10 + 56 + 4 + 16 + 8
            for caps in [UInt8(0x00), UInt8(0x03), UInt8(0x08)] {
                appendMSRM(P1RawByte.splicePayload(jaF, capsOffset..<(capsOffset + 1), [caps]), mustBeRejected: true)
            }
        }

        // 7) 随机语义扰动的 P1RMessage（带合法外框长度与 CRC，字段组合可能语义非法）→ 差分判等
        let randomMsgCount = small ? 120 : 4_000
        for _ in 0..<randomMsgCount {
            let base = selectedMsgs[rng.int(0, selectedMsgs.count)]
            var m = base
            let mutations = rng.int(1, 4)
            for _ in 0..<mutations {
                switch rng.int(0, 10) {
                case 0: m.room = rng.chance(1, 8) ? 0 : rng.next()
                case 1: m.sender = rng.chance(1, 6) ? UInt32(rng.int(0, 4)) : UInt32(truncatingIfNeeded: rng.next())
                case 2: m.attachment = rng.chance(1, 8) ? 0 : UInt64(rng.int(1, 8))
                case 3: m.messageID = rng.chance(1, 8) ? 0 : UInt64(rng.int(1, 10_000))
                case 4: m.revision = rng.next() % 32
                case 5: m.fingerprint = UInt32(truncatingIfNeeded: rng.next())
                case 6: m.kindRaw = UInt8(rng.int(0, 17))
                case 7: m.dirRaw = UInt8(rng.int(0, 2))
                case 8: m.membership = rng.chance(1, 4) ? [UInt8](repeating: 0, count: 16) : P1CodecCorpus.mem(UInt8(rng.int(1, 250)))
                case 9: m.body = .ready(rng.chance(1, 2))
                default: m.body = .data(rng.bytes(rng.int(0, 40)))
                }
            }
            if let b = P1RWire.encode(.ordinary(m)) { appendMSRM(b) }
        }

        // 8) 纯随机与半结构化字节模糊输入
        let randomCount = small ? 300 : 7_000
        for i in 0..<randomCount {
            var bytes: [UInt8] = []
            if rng.chance(3, 5) {
                // 半结构化：真魔数、随机版本/通道/类型、可控长度、随机 payload，65% 正确 CRC
                let payloadLen = rng.chance(4, 5) ? rng.int(0, 220) : rng.int(0, 1_020)
                let payload = rng.bytes(payloadLen)
                let version: UInt8 = rng.chance(3, 4) ? 2 : UInt8([0, 1, 3, 4, 255][rng.int(0, 5)])
                let channel: UInt8 = [0, 1, 2, 0, 1, 2, 3, 4, 255][rng.int(0, 9)]
                let type: UInt8 = rng.chance(4, 5) ? UInt8(rng.int(1, 16)) : UInt8(rng.int(0, 256))
                let declOverride: UInt16? = rng.chance(4, 5) ? nil : UInt16(clamping: payload.count + rng.int(-4, 5))
                bytes = P1RawByte.frame(channel: channel, type: type, payload: payload, version: version,
                                        reserved: rng.chance(9, 10) ? 0 : UInt8(truncatingIfNeeded: rng.next()),
                                        declaredOverride: declOverride,
                                        crcOverride: rng.chance(65, 100) ? nil : UInt32(truncatingIfNeeded: rng.next()))
                if rng.chance(5, 100) { bytes[0] = 0x00 }
            } else {
                bytes = rng.bytes(rng.int(0, 1_060))
                if bytes.count >= 5 && rng.chance(1, 2) {
                    bytes[0] = 0x4D; bytes[1] = 0x53; bytes[2] = 0x52; bytes[3] = 0x4D; bytes[4] = 2
                }
            }
            _ = i
            appendMSRM(bytes)
        }
        return P1BytePlan(tokens: tokens, mustReject: mustReject)
    }

    private static func buildDiscoveryMetaPlan(seed: UInt64, small: Bool) -> P1BytePlan {
        var tokens: [String] = []
        var mustReject = Set<Int>()
        var rng = P1IndPRNG(seed: seed ^ 0xD15C_0FEA_0002)
        func add(_ wire: String, _ bytes: [UInt8], mustRejectFlag: Bool = false) {
            let idx = tokens.count
            tokens.append("\(wire):\(P1IndHex.hex(bytes))")
            if mustRejectFlag { mustReject.insert(idx) }
        }

        // MSRD v2 有效与变异
        var discoveryPackets: [MatchRoomMultilinkDiscoveryPacket] = []
        let codes = ["004207", "000000", "999999"].compactMap { MatchRoomCode($0) }
        for code in codes {
            for capsRaw in [UInt8(0), 1, 2, 3, 4, 5, 6, 7] {
                let caps = MatchRoomMultilinkProtocol.Capabilities(rawValue: capsRaw)
                discoveryPackets.append(.query(nonce: 0, roomCode: code, capabilities: caps))
                discoveryPackets.append(.query(nonce: UInt64.max, roomCode: code, capabilities: caps))
                for port in [UInt16(1), UInt16(19_795), UInt16.max] {
                    for name in ["DS", "驱动站名字很长很长很长很长", String(repeating: "N", count: 32)] {
                        if MatchRoomText.isValidName(name) {
                            discoveryPackets.append(.response(nonce: 0x0102_0304_0506_0708, roomCode: code, port: port,
                                                              hostName: name, capabilities: caps))
                        }
                    }
                }
            }
        }
        let namesPool = ["DS", "Driver", "练习房Alpha", "测试站Beta", "红1", "蓝3", "12345678901234567890123456789012", "A B C"]
        for i in 0..<700 {
            let code = codes[i % codes.count]
            let cap = MatchRoomMultilinkProtocol.Capabilities(rawValue: UInt8(i % 8))
            if i % 2 == 0 {
                discoveryPackets.append(.query(nonce: UInt64(i &* 977), roomCode: code, capabilities: cap))
            } else {
                let name = namesPool[i % namesPool.count]
                if MatchRoomText.isValidName(name) {
                    discoveryPackets.append(.response(nonce: UInt64(i &* 131), roomCode: code, port: UInt16((i % 60_000) + 1),
                                                      hostName: name, capabilities: cap))
                }
            }
        }
        let encodedDiscovery: [[UInt8]] = discoveryPackets.compactMap { pkt -> [UInt8]? in guard let d = try? pkt.encode() else { return nil }; return Array(d) }
        for b in encodedDiscovery { add("msrd", b) }

        let discSample = small ? Array(encodedDiscovery.prefix(3)) : encodedDiscovery.prefix(12).map { $0 }
        for b in discSample {
            for cut in 0..<b.count { add("msrd", Array(b.prefix(cut)), mustRejectFlag: true) }
            add("msrd", b + [0], mustRejectFlag: true)
            for byteIdx in 0..<min(10, b.count) {
                for bit in 0..<8 {
                    var c = b; c[byteIdx] ^= UInt8(1 << bit)
                    add("msrd", c, mustRejectFlag: true)
                }
            }
            for payloadByte in stride(from: 8, to: b.count - 4, by: small ? 3 : 1) {
                for bit in [0, 3, 7] {
                    var c = b; c[payloadByte] ^= UInt8(1 << bit)
                    add("msrd", c, mustRejectFlag: true)
                }
            }
        }
        // MSRD 字段级坏包（重算 CRC）
        func msrdRaw(kind: UInt8, payload: [UInt8], version: UInt8 = 2, declaredOverride: Int? = nil) -> [UInt8] {
            var b: [UInt8] = Array("MSRD".utf8) + [version, kind]
            let len = declaredOverride ?? payload.count
            b += P1RawByte.u16(UInt16(len)) + payload
            b += P1RawByte.u32(P1IndCRC.checksum(b))
            return b
        }
        for caps in [UInt8(0x08), UInt8(0x80), UInt8(0xFF)] {
            let p = P1RawByte.u64(1) + Array("004207".utf8) + [caps]
            add("msrd", msrdRaw(kind: 1, payload: p), mustRejectFlag: true)
        }
        for badKind in [UInt8(0), UInt8(3), UInt8(255)] {
            add("msrd", msrdRaw(kind: badKind, payload: P1RawByte.u64(1) + Array("004207".utf8) + [7]), mustRejectFlag: true)
        }
        // query 长度 14 / 16
        add("msrd", msrdRaw(kind: 1, payload: P1RawByte.u64(1) + Array("004207".utf8)), mustRejectFlag: true)
        add("msrd", msrdRaw(kind: 1, payload: P1RawByte.u64(1) + Array("004207".utf8) + [7, 0]), mustRejectFlag: true)
        // response port=0、caps 未知、名字为空/超长/首尾空白/控制字符/非法 UTF8/长度不符
        func respPayload(port: UInt16, caps: UInt8, nameBytes: [UInt8], declaredNameLen: UInt8? = nil) -> [UInt8] {
            P1RawByte.u64(9) + Array("004207".utf8) + P1RawByte.u16(port) + [caps, declaredNameLen ?? UInt8(nameBytes.count)] + nameBytes
        }
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 0, caps: 7, nameBytes: [65])), mustRejectFlag: true)
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 0x40, nameBytes: [65])), mustRejectFlag: true)
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 7, nameBytes: [])), mustRejectFlag: true)
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 7, nameBytes: [UInt8](repeating: 65, count: 33))), mustRejectFlag: true)
        for badName in [[UInt8]([0x20, 0x41]), [0x41, 0x20], [0x41, 0x0A], [0x07], [0xFF, 0xFE], [0xC0, 0x80]] as [[UInt8]] {
            add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 7, nameBytes: badName)), mustRejectFlag: true)
        }
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 7, nameBytes: [65, 66], declaredNameLen: 3)), mustRejectFlag: true)
        add("msrd", msrdRaw(kind: 2, payload: respPayload(port: 19795, caps: 7, nameBytes: [65, 66], declaredNameLen: 1)), mustRejectFlag: true)
        for v in [UInt8(0), UInt8(1), UInt8(3)] {
            var raw = msrdRaw(kind: 1, payload: P1RawByte.u64(1) + Array("004207".utf8) + [7], version: v)
            raw[raw.count - 1] ^= 0xFF // 坏 CRC 也不能越过版本检查
            add("msrd", raw, mustRejectFlag: true)
        }
        // 超长数据报（> maxDatagramSize = 62）
        add("msrd", [UInt8](repeating: 0x41, count: 63), mustRejectFlag: true)
        add("msrd", [UInt8](repeating: 0x41, count: 5_000), mustRejectFlag: true)
        // 声明长度 > 50（越界拒绝）
        add("msrd", msrdRaw(kind: 1, payload: [UInt8](repeating: 1, count: 51)), mustRejectFlag: true)

        // BLE RoomMeta v2 有效与变异
        for t in MatchRoomBluetoothTopology.allCases {
            for capsRaw in 0...7 {
                for name in ["D", "DS", String(repeating: "汉", count: 10) + "HH"] { // 30+2=32 字节
                    if MatchRoomText.isValidName(name) {
                        let m = MatchRoomMultilinkBluetoothMeta(topology: t, displayName: name,
                                                                capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: UInt8(capsRaw)))
                        if let enc = try? m.encode() { add("blemeta", Array(enc)) }
                    }
                }
            }
        }
        for i in 0..<400 {
            let t = MatchRoomBluetoothTopology.allCases[i % MatchRoomBluetoothTopology.allCases.count]
            let caps = MatchRoomMultilinkProtocol.Capabilities(rawValue: UInt8(i % 8))
            let name = namesPool[i % namesPool.count]
            if MatchRoomText.isValidName(name) {
                let m = MatchRoomMultilinkBluetoothMeta(topology: t, displayName: name, capabilities: caps)
                if let enc = try? m.encode() { add("blemeta", Array(enc)) }
            }
        }
        let bleSample: [[UInt8]] = [[2, 0x0F, 2, 0x44, 0x53], [2, 0x01, 1, 0x41]]
        for b in bleSample {
            for cut in 0..<b.count { add("blemeta", Array(b.prefix(cut)), mustRejectFlag: true) }
            add("blemeta", b + [0], mustRejectFlag: true)
        }
        for flags in [UInt8(0x10), UInt8(0x20), UInt8(0x40), UInt8(0x80), UInt8(0xF0), UInt8(0xFF)] {
            add("blemeta", [2, flags, 1, 0x41], mustRejectFlag: true)
        }
        for ver in [UInt8(0), UInt8(1), UInt8(3), UInt8(255)] {
            add("blemeta", [ver, 0x07, 1, 0x41], mustRejectFlag: true)
        }
        for badName in [[0x00], [0x20, 0x41], [0x41, 0x20], [0xE2, 0x80, 0xA8], [0xC0, 0x80], [0xED, 0xA0, 0x80]] as [[UInt8]] {
            add("blemeta", [2, 0x07, UInt8(badName.count)] + badName, mustRejectFlag: true)
        }
        add("blemeta", [2, 0x07, 0], mustRejectFlag: true)
        add("blemeta", [2, 0x07, 33] + [UInt8](repeating: 65, count: 33), mustRejectFlag: true)
        add("blemeta", [2, 0x07, 2, 65], mustRejectFlag: true)

        // 随机模糊 MSRD 与 RoomMeta
        let fuzzCount = small ? 200 : 5_000
        for _ in 0..<fuzzCount {
            if rng.chance(1, 2) {
                let size = rng.int(0, 80)
                var b = rng.bytes(size)
                if b.count >= 8 && rng.chance(3, 4) {
                    b[0] = 0x4D; b[1] = 0x53; b[2] = 0x52; b[3] = 0x44
                    b[4] = rng.chance(3, 4) ? 2 : 1
                    b[5] = rng.chance(3, 4) ? UInt8(rng.int(1, 3)) : UInt8(rng.int(0, 256))
                    if rng.chance(2, 3), b.count >= 12 {
                        let declared = b.count - 12
                        b[6] = UInt8((declared >> 8) & 0xFF); b[7] = UInt8(declared & 0xFF)
                        let crc = P1IndCRC.checksum(Array(b[0..<(b.count - 4)]))
                        b[b.count - 4] = UInt8((crc >> 24) & 0xFF); b[b.count - 3] = UInt8((crc >> 16) & 0xFF)
                        b[b.count - 2] = UInt8((crc >> 8) & 0xFF); b[b.count - 1] = UInt8(crc & 0xFF)
                    }
                }
                add("msrd", b)
            } else {
                var b = rng.bytes(rng.int(0, 45))
                if b.count >= 3 && rng.chance(3, 4) {
                    b[0] = 2
                    b[1] = rng.chance(3, 4) ? UInt8(rng.int(0, 16)) : UInt8(truncatingIfNeeded: rng.next())
                    b[2] = UInt8(rng.int(0, 36))
                }
                add("blemeta", b)
            }
        }
        return P1BytePlan(tokens: tokens, mustReject: mustReject)
    }
}

// MARK: - 在线差分执行与证据生成

struct P1CodecOnlineResult {
    var rows: [[String: Any]]
    var failedCount: Int
    var passedCount: Int
    var acceptedCount: Int
    var rejectedCount: Int
    var mismatches: [String]
    var mustRejectViolations: [String]
}

enum P1CodecOnline {
    static let productionTargetKind = "production-p1-protocol"

    static func evaluate(tokens: [String], mustReject: Set<Int> = []) -> P1CodecOnlineResult {
        var rows: [[String: Any]] = []
        rows.reserveCapacity(tokens.count)
        var failed = 0, passed = 0, accepted = 0, rejected = 0
        var mismatches: [String] = []
        var mustRejectViolations: [String] = []

        for (i, token) in tokens.enumerated() {
            let parts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let wire = String(parts.first ?? "")
            let bytes = parts.count == 2 ? P1IndHex.bytes(String(parts[1])) : []
            var refAccept = false
            var prodAccept = false
            var semanticOK = true

            switch wire {
            case "msrm":
                let refF = P1RWire.decode(bytes)
                refAccept = refF != nil
                let prodR = MatchRoomMultilinkCodec.decode(Data(bytes))
                var prodF: MatchRoomMultilinkProtocol.Frame?
                if case .success(let f) = prodR { prodF = f; prodAccept = true }
                if let rf = refF, let pf = prodF {
                    if P1RFrame.fromProd(pf) != rf { semanticOK = false }
                    if let re = try? MatchRoomMultilinkCodec.encode(pf), Array(re) != bytes { semanticOK = false }
                    if P1RWire.encode(rf) != bytes { semanticOK = false }
                }
            case "msrd":
                let refD = P1RDiscovery.decode(bytes)
                refAccept = refD != nil
                var prodP: MatchRoomMultilinkDiscoveryPacket?
                if case .success(let p) = MatchRoomMultilinkDiscoveryPacket.decode(Data(bytes)) { prodP = p; prodAccept = true }
                if let rd = refD, let pp = prodP {
                    if P1RDiscovery.fromProd(pp) != rd { semanticOK = false }
                    if let re = try? pp.encode(), Array(re) != bytes { semanticOK = false }
                    if rd.encode() != bytes { semanticOK = false }
                }
            case "blemeta":
                let refB = P1RBLEMeta.decode(bytes)
                refAccept = refB != nil
                var prodM: MatchRoomMultilinkBluetoothMeta?
                if case .success(let m) = MatchRoomMultilinkBluetoothMeta.decode(Data(bytes)) { prodM = m; prodAccept = true }
                if let rb = refB, let pm = prodM {
                    if P1RBLEMeta.fromProd(pm) != rb { semanticOK = false }
                    if let re = try? pm.encode(), Array(re) != bytes { semanticOK = false }
                    if rb.encode() != bytes { semanticOK = false }
                }
            default:
                semanticOK = false
            }

            let ok = (refAccept == prodAccept) && semanticOK
            if prodAccept { accepted += 1 } else { rejected += 1 }
            if ok { passed += 1 } else {
                failed += 1
                if mismatches.count < 40 {
                    mismatches.append("\(wire) idx=\(i) ref=\(refAccept) prod=\(prodAccept) semOK=\(semanticOK) prefix=\(String(token.prefix(80)))")
                }
            }
            if mustReject.contains(i) && (refAccept || prodAccept || !ok) {
                if mustRejectViolations.count < 20 {
                    mustRejectViolations.append("mustReject idx \(i) unexpectedly accepted (ref=\(refAccept), prod=\(prodAccept))")
                }
            }
            rows.append([
                "index": i,
                "token": token,
                "expectAccept": refAccept,
                "actualAccept": prodAccept,
                "ok": ok,
            ])
        }
        return P1CodecOnlineResult(rows: rows, failedCount: failed, passedCount: passed,
                                   acceptedCount: accepted, rejectedCount: rejected,
                                   mismatches: mismatches, mustRejectViolations: mustRejectViolations)
    }

    static func buildBundleTokens(tokens: [String], mustReject: Set<Int> = [], runSHA: String, catalogID: String, seed: UInt64,
                                  targetKind: String = productionTargetKind, partial: Bool = false,
                                  verdictOverride: String? = nil) -> (manifest: [String: Any], rows: [[String: Any]], summary: [String: Any], cleanup: [String: Any], result: P1CodecOnlineResult) {
        let result = evaluate(tokens: tokens, mustReject: mustReject)
        let naturalVerdict = result.failedCount == 0 ? "pass" : "fail"
        let verdict = partial ? "unverified" : (verdictOverride ?? naturalVerdict)
        let manifest: [String: Any] = [
            "format": "matchsticks-ind-p1-evidence-v1",
            "suiteKind": "codec-diff",
            "catalogID": catalogID,
            "seed": NSNumber(value: seed),
            "targetKind": targetKind,
            "runSHA": runSHA,
            "runSHAOrigin": P1IndSHA.originLabel(for: runSHA),
            "partial": partial,
            "caseCount": tokens.count,
            "planDigest": P1IndJSON.canonicalPlanDigest(tokens),
            "verdict": verdict,
            "acceptedCount": result.acceptedCount,
            "rejectedCount": result.rejectedCount,
        ]
        let summary: [String: Any] = [
            "total": tokens.count, "passed": result.passedCount, "failed": result.failedCount, "verdict": verdict,
        ]
        let cleanup: [String: Any] = ["completed": true, "tempFilesLeft": 0, "processesLeft": 0]
        return (manifest, result.rows, summary, cleanup, result)
    }
}

func p1TempEvidenceRoot(_ label: String) -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("p1-ind-ev-\(label)-\(UUID().uuidString)")
}

func p1KeepEvidenceRoot(_ dir: String, subName: String) -> String {
    let env = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_P1_EVIDENCE_DIR"]
    if let exportRoot = env, !exportRoot.isEmpty {
        let dst = (exportRoot as NSString).appendingPathComponent(subName)
        try? FileManager.default.removeItem(atPath: dst)
        try? FileManager.default.createDirectory(atPath: exportRoot, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(atPath: dir, toPath: dst)
        check(FileManager.default.fileExists(atPath: (dst as NSString).appendingPathComponent("records.jsonl")),
              "P1 explicit evidence export persisted to disk (subName=\(subName))")
    }
    return dir
}

// MARK: - 三链路故障传输与副本裁决（真实生产 v2 字节 + 独立 ADR-0031 去重/冲突/急停优先 Oracle）

private struct P1OrdKey: Hashable {
    var room: UInt64
    var sender: UInt32
    var memHex: String
    var att: UInt64
    var mid: UInt64
}

private struct P1IncKey: Hashable {
    var room: UInt64
    var origin: UInt32
    var memHex: String
    var seq: UInt64
}

private final class P1DedupOracle {
    let roomID: UInt64
    let windowCapacity: Int
    var ringOrder: [P1OrdKey] = []
    var ringBytes: [P1OrdKey: [UInt8]] = [:]
    var hwm: [String: UInt64] = [:] // "\(sender):\(memHex):\(att)" -> max messageID
    var executedPayload: [P1OrdKey: [UInt8]] = [:]
    var decisionCounts: [String: Int] = [:]
    var conflictKeys: Set<P1OrdKey> = []

    var estopLatched = false
    var seenIncidents: Set<P1IncKey> = []
    var emergencyApplyCount = 0
    var expectedAttachmentBySender: [UInt32: UInt64] = [:]

    init(roomID: UInt64, windowCapacity: Int = 64) {
        self.roomID = roomID
        self.windowCapacity = windowCapacity
    }

    private func bump(_ d: String) { decisionCounts[d, default: 0] += 1 }

    func manualLocalReset() {
        estopLatched = false // 只清本机锁存，绝不清协议去重历史
    }

    func ingest(prodFrame: MatchRoomMultilinkProtocol.Frame, wireBytes: [UInt8]) {
        switch prodFrame {
        case .emergency(let inc):
            let key = P1IncKey(room: inc.roomID.rawValue, origin: inc.originMemberID.rawValue,
                               memHex: P1IndHex.hex(inc.originMembershipID.bytes), seq: inc.incidentSequence)
            guard inc.roomID.rawValue == roomID, inc.isWellFormed else { bump("emergencyRejected"); return }
            if seenIncidents.contains(key) {
                bump("emergencyDuplicate")
                return
            }
            seenIncidents.insert(key)
            estopLatched = true
            emergencyApplyCount += 1
            bump("emergencyFirstApplied")
        case .ordinary(let m):
            guard m.key.roomID.rawValue == roomID else { bump("wrongRoomIgnored"); return }
            if m.key.senderID.rawValue != 0, let expected = expectedAttachmentBySender[m.key.senderID.rawValue],
               m.key.attachmentID != expected {
                bump("oldAttachmentIgnored")
                return
            }
            let k = P1OrdKey(room: m.key.roomID.rawValue, sender: m.key.senderID.rawValue,
                             memHex: P1IndHex.hex(m.key.membershipID.bytes),
                             att: m.key.attachmentID, mid: m.key.messageID)
            let senderScope = "\(m.key.senderID.rawValue):\(P1IndHex.hex(m.key.membershipID.bytes)):\(m.key.attachmentID)"
            if let prevBytes = ringBytes[k] {
                if prevBytes == wireBytes {
                    bump("duplicate")
                } else {
                    conflictKeys.insert(k)
                    bump("conflict")
                }
                return
            }
            if let hw = hwm[senderScope], k.mid < hw, hw - k.mid > UInt64(windowCapacity) {
                bump("lateWindow")
                return
            }
            // 首个有效副本立即生效
            ringBytes[k] = wireBytes
            ringOrder.append(k)
            executedPayload[k] = wireBytes
            bump("applied")
            hwm[senderScope] = max(hwm[senderScope] ?? 0, k.mid)
            while ringOrder.count > windowCapacity {
                let evict = ringOrder.removeFirst()
                ringBytes.removeValue(forKey: evict)
            }
        }
    }
}

private struct P1SimPacket {
    var dueUs: UInt64
    var order: Int
    var to: UInt32
    var link: String
    var bytes: [UInt8]
}

private final class P1LinkSimWorld {
    let links: [String] = ["ethernet", "wifi", "bluetooth"]
    let baseDelay: [String: UInt64] = ["ethernet": 2_000, "wifi": 6_000, "bluetooth": 16_000]
    var available: [UInt32: Set<String>] = [:] // pair member -> available link names
    var linkUp: [UInt32: [String: Bool]] = [:]
    var pending: [P1SimPacket] = []
    var orderSeq = 0
    var nowUs: UInt64 = 0
    var stats: [String: Int] = [:]
    var rng: P1IndPRNG
    var decodeDisagreements = 0
    var deliveredDecodable = 0
    var receivers: [UInt32: P1DedupOracle] = [:]

    init(seed: UInt64, linkPlan: [UInt32: Set<String>]) {
        rng = P1IndPRNG(seed: seed)
        for m in [UInt32(2), 3, 4, 5, 6] {
            let plan = linkPlan[m] ?? Set(links)
            available[m] = plan
            linkUp[m] = Dictionary(uniqueKeysWithValues: links.map { ($0, plan.contains($0)) })
            receivers[m] = P1DedupOracle(roomID: P1CodecCorpus.roomA)
        }
        receivers[1] = P1DedupOracle(roomID: P1CodecCorpus.roomA)
    }

    func priorityLink(from pairMember: UInt32, to peer: UInt32) -> String? {
        let pair = pairMember == 1 ? peer : pairMember
        for l in links {
            if linkUp[pair]?[l] == true { return l }
        }
        return nil
    }

    func sendCritical(from sender: UInt32, to peer: UInt32, frame: MatchRoomMultilinkProtocol.Frame,
                      dropLinks: Set<String> = [], oneWayDropLink: String? = nil, extraCopies: Int = 0) {
        guard let bytesData = try? MatchRoomMultilinkCodec.encode(frame) else {
            stats["encodeFailed", default: 0] += 1
            return
        }
        let pair = sender == 1 ? peer : sender
        for l in links where available[pair]?.contains(l) == true {
            if dropLinks.contains(l) { stats["linkDroppedCopies", default: 0] += 1; continue }
            if linkUp[pair]?[l] != true { continue }
            if oneWayDropLink == l && ((sender == 1 && oneWayDirectionIsHostToMember) || (sender != 1 && !oneWayDirectionIsHostToMember)) {
                stats["oneWayDroppedCopies", default: 0] += 1
                continue
            }
            let copies = 1 + max(0, extraCopies)
            for c in 0..<copies {
                let jitter = UInt64(rng.int(0, 3_000))
                let due = nowUs &+ (baseDelay[l] ?? 3_000) &+ jitter &+ UInt64(c) &* 5_000
                orderSeq += 1
                pending.append(P1SimPacket(dueUs: due, order: orderSeq, to: peer, link: l, bytes: Array(bytesData)))
            }
        }
    }

    var oneWayDirectionIsHostToMember = true

    func sendNonCritical(from sender: UInt32, to peer: UInt32, frame: MatchRoomMultilinkProtocol.Frame) {
        guard let chosen = priorityLink(from: sender, to: peer),
              let bytesData = try? MatchRoomMultilinkCodec.encode(frame) else {
            stats["nonCriticalNoLink", default: 0] += 1
            return
        }
        let jitter = UInt64(rng.int(0, 3_000))
        orderSeq += 1
        pending.append(P1SimPacket(dueUs: nowUs &+ (baseDelay[chosen] ?? 3_000) &+ jitter,
                                   order: orderSeq, to: peer, link: chosen, bytes: Array(bytesData)))
    }

    func injectRaw(to receiver: UInt32, from sender: UInt32, link: String, bytes: [UInt8], extraDelayUs: UInt64 = 0) {
        orderSeq += 1
        pending.append(P1SimPacket(dueUs: nowUs &+ extraDelayUs, order: orderSeq, to: receiver, link: link, bytes: bytes))
        _ = sender
    }

    func advance(by deltaUs: UInt64) {
        let target = nowUs &+ deltaUs
        let due = pending.filter { $0.dueUs <= target }.sorted { ($0.dueUs, $0.order) < ($1.dueUs, $1.order) }
        pending.removeAll { $0.dueUs <= target }
        for pkt in due {
            nowUs = max(nowUs, pkt.dueUs)
            deliver(pkt)
        }
        nowUs = max(nowUs, target)
    }

    func drain() {
        advance(by: 0)
        let rest = pending.sorted { ($0.dueUs, $0.order) < ($1.dueUs, $1.order) }
        pending.removeAll()
        for pkt in rest {
            nowUs = max(nowUs, pkt.dueUs)
            deliver(pkt)
        }
    }

    private func deliver(_ pkt: P1SimPacket) {
        guard let oracle = receivers[pkt.to] else { return }
        let prodRes = MatchRoomMultilinkCodec.decode(Data(pkt.bytes))
        let refF = P1RWire.decode(pkt.bytes)
        switch prodRes {
        case .success(let f):
            deliveredDecodable += 1
            guard let rf = refF, P1RFrame.fromProd(f) == rf else {
                decodeDisagreements += 1
                return
            }
            oracle.ingest(prodFrame: f, wireBytes: pkt.bytes)
            if case .ordinary(let msg) = f, msg.kind == .log || msg.kind == .diagnostic {
                stats["nonCriticalDelivered", default: 0] += 1
            }
        default:
            if refF != nil { decodeDisagreements += 1 }
            stats["deliveredDecodeRejected", default: 0] += 1
        }
    }


    func setLink(_ pair: UInt32, _ link: String, up: Bool) {
        linkUp[pair]?[link] = up
    }

    func setAllLinks(_ pair: UInt32, up: Bool) {
        for l in links { linkUp[pair]?[l] = up }
    }
}

private func p1ProdMessage(_ r: P1RMessage) -> MatchRoomMultilinkProtocol.Message {
    guard case .ordinary(let m)? = P1RFrame.ordinary(r).toProd() else { fatalError("invalid test fixture message") }
    return m
}

private func p1ProdIncident(_ r: P1RIncident) -> MatchRoomMultilinkProtocol.Incident {
    guard case .emergency(let inc)? = P1RFrame.emergency(r).toProd() else { fatalError("invalid test fixture incident") }
    return inc
}

private func p1ExpectEncodeError(_ frame: MatchRoomMultilinkProtocol.Frame, _ expected: MatchRoomEncodeError, _ label: String) {
    do {
        _ = try MatchRoomMultilinkCodec.encode(frame)
        check(false, "\(label) — expected encode to throw \(expected), succeeded")
    } catch let err as MatchRoomEncodeError {
        check(err == expected, "\(label) — expected encode error \(expected), got \(err)")
    } catch {
        check(false, "\(label) — unexpected error \(error)")
    }
}

func indP1CodecDifferentialAndFaultBytes() {
    // 1. 独立 CRC32C 参考自检 + 与生产 CRC32C 交叉一致
    check(P1IndCRC.checksum(Array("123456789".utf8)) == 0xE306_9283, "P1 independent CRC32C check vector 123456789")
    var crcPRNG = P1IndPRNG(seed: 0xCFCF_2026)
    var crcMismatches = 0
    for _ in 0..<200 {
        let b = crcPRNG.bytes(crcPRNG.int(0, 1500))
        if P1IndCRC.checksum(b) != CRC32C.checksum(b) { crcMismatches += 1 }
    }
    check(crcMismatches == 0, "P1 independent bitwise CRC32C matches production CRC32C on 200 random buffers")

    // 2. 文档金样本逐字节核对
    let memGold = P1IndHex.bytes("10000000000040008000000000000002")
    let readyGolden = P1IndHex.bytes("4d53524d0200080000390123456789abcdef000000021000000000004000800000000000000200000000000000010000000000000001000000000000000000000000011dd7354f")
    let incidentGolden = P1IndHex.bytes("4d53524d0202010000240123456789abcdef00000002100000000000400080000000000000020000000000000001c2732ee8")
    let v1HbGolden = P1IndHex.bytes("4d53524d01000d00000c0123456789abcdef0000000280a87c92")

    let expectedReady = P1RMessage(dirRaw: 0, room: 0x0123_4567_89AB_CDEF, sender: 2, membership: memGold,
                                   attachment: 1, messageID: 1, kindRaw: 8, revision: 0, fingerprint: 0,
                                   body: .ready(true))
    check(P1RWire.encode(.ordinary(expectedReady)) == readyGolden, "P1 doc ready golden matches independent writer")
    check(P1RWire.decode(readyGolden) == .ordinary(expectedReady), "P1 doc ready golden parsed by independent reader")
    if case .success(let gotReady) = MatchRoomMultilinkCodec.decode(Data(readyGolden)), let expReadyProd = P1RFrame.ordinary(expectedReady).toProd() {
        check(gotReady == expReadyProd, "P1 production codec decodes doc ready golden to exact expected frame")
    } else {
        check(false, "P1 production codec failed to decode doc ready golden")
    }
    if case .success(let f) = MatchRoomMultilinkCodec.decode(Data(readyGolden)) {
        check((try? MatchRoomMultilinkCodec.encode(f)).map { Array($0) } == readyGolden,
              "P1 production encode reproduces doc ready golden byte-for-byte")
    } else {
        check(false, "P1 production codec rejected doc ready golden")
    }

    let expectedIncident = P1RIncident(room: 0x0123_4567_89AB_CDEF, originMember: 2, originMembership: memGold, sequence: 1)
    check(P1RWire.encode(.emergency(expectedIncident)) == incidentGolden, "P1 doc incident golden matches independent writer")
    if case .success(let f) = MatchRoomMultilinkCodec.decode(Data(incidentGolden)) {
        check(f == P1RFrame.emergency(expectedIncident).toProd()
              && (try? MatchRoomMultilinkCodec.encode(f)).map { Array($0) } == incidentGolden,
              "P1 production codec round-trips doc emergency golden byte-for-byte")
    } else {
        check(false, "P1 production codec rejected doc incident golden")
    }

    let v1Msg = MatchRoomMessage.command(.heartbeat(roomID: MatchRoomID(rawValue: 0x0123_4567_89AB_CDEF), memberID: MatchRoomMemberID(rawValue: 2)))
    check(MatchRoomFrame.decode(Data(v1HbGolden)) == .success(v1Msg)
          && (try? MatchRoomFrame.encode(v1Msg)) == Data(v1HbGolden),
          "P1 v1 heartbeat golden unchanged and accepted by real v1 codec")
    if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkCodec.decode(Data(v1HbGolden)) {
        check(true, "P1 v2 codec rejects real v1 golden with unsupportedVersion(1)")
    } else {
        check(false, "P1 v2 codec did not reject v1 golden with unsupportedVersion(1)")
    }
    if case .failure(.unsupportedVersion(2)) = MatchRoomFrame.decode(Data(readyGolden)) {
        check(true, "P1 real v1 codec rejects real v2 golden with unsupportedVersion(2)")
    } else {
        check(false, "P1 real v1 codec did not reject v2 golden with unsupportedVersion(2)")
    }
    check(MatchRoomMultilinkCodec.version(of: Data(v1HbGolden)) == 1
          && MatchRoomMultilinkCodec.version(of: Data(readyGolden)) == 2
          && MatchRoomMultilinkCodec.version(of: Data("MSRN\u{02}xxxx".utf8)) == nil
          && MatchRoomMultilinkCodec.version(of: Data([0x4D, 0x53])) == nil,
          "P1 version(of:) inspects magic and version byte only")

    // 3. 基础合法语料：生产 encode 与独立参考 encode 逐字节一致，双解码 round-trip
    let bases = P1CodecCorpus.baseValidFrames()
    var baseEncodeMismatch = 0
    var baseRoundTripMismatch = 0
    var criticalFlagMismatch = 0
    for f in bases {
        guard let refBytes = P1RWire.encode(f), P1RWire.decode(refBytes) == f, let prodFrame = f.toProd() else {
            baseRoundTripMismatch += 1
            continue
        }
        guard let prodBytes = try? MatchRoomMultilinkCodec.encode(prodFrame), Array(prodBytes) == refBytes else {
            baseEncodeMismatch += 1
            continue
        }
        if case .success(let decoded) = MatchRoomMultilinkCodec.decode(prodBytes) {
            if decoded != prodFrame { baseRoundTripMismatch += 1 }
            if case .ordinary(let m) = decoded {
                if m.kind.isCritical != (m.kind != .log && m.kind != .diagnostic) { criticalFlagMismatch += 1 }
            }
        } else {
            baseRoundTripMismatch += 1
        }
    }
    check(baseEncodeMismatch == 0, "P1 production encode byte-identical to independent writer on \(bases.count) base frames (mismatches=\(baseEncodeMismatch))")
    check(baseRoundTripMismatch == 0, "P1 all base frames round-trip in both codecs (mismatches=\(baseRoundTripMismatch))")
    check(criticalFlagMismatch == 0 && MatchRoomMultilinkProtocol.MessageKind.allCases.count == 15
          && MatchRoomMultilinkProtocol.MessageKind.allCases.filter { !$0.isCritical }.count == 2,
          "P1 MessageKind critical classification: only log and diagnostic non-critical")

    // 4. encode 入口自身严格拒绝：malformed 与 tooLarge
    p1ExpectEncodeError(.ordinary(p1ProdMessage(P1CodecCorpus.hbMsg(dirRaw: 0, sender: 2, att: 0, seq: 1))),
                        MatchRoomEncodeError.malformed, "heartbeat attachment 0")
    var halfEcho = P1CodecCorpus.hbMsg(dirRaw: 0, sender: 2, att: 1, seq: 2)
    halfEcho.body = .heartbeat(P1RHeartbeat(attachment: 1, sequence: 2, echoAttachment: nil, echoSequence: 5, revision: halfEcho.revision, fingerprint: halfEcho.fingerprint))
    p1ExpectEncodeError(.ordinary(p1ProdMessage(halfEcho)), MatchRoomEncodeError.malformed, "half echo nil/5")
    p1ExpectEncodeError(.ordinary(p1ProdMessage(P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 2,
                        att: 1, mid: 3, kind: 8, body: .ready(true)).withKeyAttachment(0))),
                        MatchRoomEncodeError.malformed, "zero key attachment")

    let log954 = P1CodecCorpus.msg(dirRaw: 1, room: P1CodecCorpus.roomA, sender: 1, att: 1, mid: 50, kind: 14,
                                   body: .data([UInt8](repeating: 0x5A, count: 954)))
    if let enc954 = try? MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(log954))) {
        check(enc954.count == 1024 && MatchRoomMultilinkCodec.version(of: enc954) == 2,
              "P1 max-size log frame is exactly 1024 bytes and version 2")
    } else {
        check(false, "P1 max-size 954-byte log payload should encode")
    }
    let log955 = P1CodecCorpus.msg(dirRaw: 1, room: P1CodecCorpus.roomA, sender: 1, att: 1, mid: 51, kind: 14,
                                   body: .data([UInt8](repeating: 0x5A, count: 955)))
    p1ExpectEncodeError(.ordinary(p1ProdMessage(log955)), MatchRoomEncodeError.tooLarge, "log body 955 exceeds 1010 payload")

    // 5. 大规模差分模糊与变异 + 离线证据复核
    let seed: UInt64 = 0x2026_1228_5101
    guard let plan = P1CodecPlanCatalog.plan(catalogID: P1CodecPlanCatalog.fullCatalogID, seed: seed),
          let planAgain = P1CodecPlanCatalog.plan(catalogID: P1CodecPlanCatalog.fullCatalogID, seed: seed) else {
        check(false, "P1 full codec plan generation failed")
        return
    }
    check(plan.tokens == planAgain.tokens && !plan.tokens.isEmpty, "P1 codec plan deterministic for fixed seed")
    check(plan.mustReject.count > 4_000, "P1 must-reject negative slice non-vacuity (count=\(plan.mustReject.count))")

    let sha = P1IndSHA.evidenceSHA()
    check(sha.count == 40 && sha != String(repeating: "0", count: 40), "P1 run SHA available for evidence (len=\(sha.count), origin=\(P1IndSHA.originLabel(for: sha)))")
    let bundle = P1CodecOnline.buildBundleTokens(tokens: plan.tokens, runSHA: sha,
                                                 catalogID: P1CodecPlanCatalog.fullCatalogID, seed: seed)
    check(bundle.result.mustRejectViolations.isEmpty,
          "P1 must-reject slice all rejected (violations=\(bundle.result.mustRejectViolations.count), first=\(bundle.result.mustRejectViolations.first ?? "none"))")
    check(bundle.result.mismatches.isEmpty,
          "P1 full differential zero mismatches online (mismatches=\(bundle.result.failedCount), first=\(bundle.result.mismatches.first ?? "none"))")
    check(bundle.result.acceptedCount > 1_000 && bundle.result.rejectedCount > 10_000,
          "P1 differential covers both accepted and rejected paths non-trivially (accepted=\(bundle.result.acceptedCount), rejected=\(bundle.result.rejectedCount))")

    let dir = p1TempEvidenceRoot("codec-full")
    do {
        try P1IndBundleWriter.write(dir: dir, manifest: bundle.manifest, records: bundle.rows,
                                    summary: bundle.summary, cleanup: bundle.cleanup)
        let report = P1IndCodecEvidence.verify(dir: dir) { cID, s in
            P1CodecPlanCatalog.tokensFor(catalogID: cID, seed: s)
        }
        for p in report.problems.prefix(8) { print("    [P1-CODEC-OFFLINE-PROB] \(p)") }
        check(report.verdict == .pass && report.problems.isEmpty && report.failedCount == 0
              && report.checkedCount == plan.tokens.count,
              "P1 codec evidence passes offline independent replay verification (checked=\(report.checkedCount), verdict=\(report.verdict.rawValue))")
        check(report.allowsClaimingProductionPass(expectedTargetKind: P1CodecOnline.productionTargetKind),
              "P1 codec full evidence allows production P1 protocol pass claim")
    } catch {
        check(false, "P1 codec evidence write failed: \(error)")
    }
    _ = p1KeepEvidenceRoot(dir, subName: "codec-full")
    try? FileManager.default.removeItem(atPath: dir)
    print("  [indP1Codec] total \(plan.tokens.count), accepted \(bundle.result.acceptedCount), rejected \(bundle.result.rejectedCount), mustReject \(plan.mustReject.count)")

    // 6. 三链路故障字节传输：7 种链路组合 + 每台电脑不同链路组合（1 房主 + 5 成员）
    let profiles: [(String, [UInt32: Set<String>])] = [
        ("onlyEthernet", [2: ["ethernet"], 3: ["ethernet"], 4: ["ethernet"], 5: ["ethernet"], 6: ["ethernet"]]),
        ("onlyWifi", [2: ["wifi"], 3: ["wifi"], 4: ["wifi"], 5: ["wifi"], 6: ["wifi"]]),
        ("onlyBluetooth", [2: ["bluetooth"], 3: ["bluetooth"], 4: ["bluetooth"], 5: ["bluetooth"], 6: ["bluetooth"]]),
        ("ethWifi", [2: ["ethernet", "wifi"], 3: ["ethernet", "wifi"], 4: ["ethernet", "wifi"], 5: ["ethernet", "wifi"], 6: ["ethernet", "wifi"]]),
        ("ethBt", [2: ["ethernet", "bluetooth"], 3: ["ethernet", "bluetooth"], 4: ["ethernet", "bluetooth"], 5: ["ethernet", "bluetooth"], 6: ["ethernet", "bluetooth"]]),
        ("wifiBt", [2: ["wifi", "bluetooth"], 3: ["wifi", "bluetooth"], 4: ["wifi", "bluetooth"], 5: ["wifi", "bluetooth"], 6: ["wifi", "bluetooth"]]),
        ("threeLinks", [2: Set(["ethernet", "wifi", "bluetooth"]), 3: Set(["ethernet", "wifi", "bluetooth"]), 4: Set(["ethernet", "wifi", "bluetooth"]), 5: Set(["ethernet", "wifi", "bluetooth"]), 6: Set(["ethernet", "wifi", "bluetooth"])]),
        ("heterogeneous", [2: ["ethernet"], 3: ["wifi"], 4: ["bluetooth"], 5: ["ethernet", "wifi"], 6: ["wifi", "bluetooth"]]),
    ]

    var totalConflicts = 0
    var totalLateWindow = 0
    var totalOldAttIgnored = 0
    var totalOneWayDrops = 0
    var totalLinkDrops = 0
    var profileTransportOK = true

    for (pIdx, profile) in profiles.enumerated() {
        let (pName, lPlan) = profile
        let world = P1LinkSimWorld(seed: UInt64(9000 + pIdx * 131), linkPlan: lPlan)
        var nextMid = 1
        func allocMid() -> UInt64 { let v = UInt64(nextMid); nextMid += 1; return v }

        // A. 正常跨链路收发：关键全链路扇出、非关键仅优先链路一份
        var nonCriticalSent = 0
        for round in 0..<8 {
            for m in [2, 3, 4, 5, 6] as [UInt32] {
                let hostReadyState = P1CodecCorpus.lobbyState(ready: round % 2 == 0 ? [m] : [], rev: UInt64(round * 10) + UInt64(m))
                let stMsg = P1CodecCorpus.stateMsg(kind: 7, state: hostReadyState, mid: allocMid())
                world.sendCritical(from: 1, to: UInt32(m), frame: .ordinary(p1ProdMessage(stMsg)))
                let mReady = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: UInt32(m),
                                               membership: P1CodecCorpus.mem(UInt8(m)), att: 1, mid: allocMid(),
                                               kind: 8, body: .ready(round % 2 == 0))
                world.sendCritical(from: UInt32(m), to: 1, frame: .ordinary(p1ProdMessage(mReady)))
                let logMsg = P1CodecCorpus.msg(dirRaw: 1, room: P1CodecCorpus.roomA, sender: 1, att: 1,
                                               mid: allocMid(), kind: 14, body: .data([UInt8(m), UInt8(round)]))
                world.sendNonCritical(from: 1, to: UInt32(m), frame: .ordinary(p1ProdMessage(logMsg)))
                nonCriticalSent += 1
            }
            world.advance(by: 60_000)
        }
        world.drain()

        // B. 单链路、双链路、全链路断开与单向丢包故障
        let sortedL2 = p1LinkOrder(pPlan: lPlan[2]!)
        if let l1 = sortedL2.first {
            for k in 0..<2 {
                let stB = P1CodecCorpus.lobbyState(rev: UInt64(300 + k))
                let m = P1CodecCorpus.stateMsg(kind: 13, state: stB, mid: allocMid())
                world.sendCritical(from: 1, to: 2, frame: .ordinary(p1ProdMessage(m)), dropLinks: [l1])
            }
            world.advance(by: 30_000)
        }
        let sortedL3 = p1LinkOrder(pPlan: lPlan[3]!)
        let twoDrop = Set(sortedL3.prefix(2))
        if !twoDrop.isEmpty {
            for k in 0..<2 {
                let stB = P1CodecCorpus.lobbyState(rev: UInt64(400 + k))
                let m = P1CodecCorpus.stateMsg(kind: 13, state: stB, mid: allocMid())
                world.sendCritical(from: 1, to: 3, frame: .ordinary(p1ProdMessage(m)), dropLinks: twoDrop)
            }
            world.advance(by: 30_000)
        }
        // 成员 4 全链路黑洞（所有链路丢包但物理仍标记 up）
        for k in 0..<2 {
            let stB = P1CodecCorpus.lobbyState(rev: UInt64(500 + k))
            let m = P1CodecCorpus.stateMsg(kind: 13, state: stB, mid: allocMid())
            world.sendCritical(from: 1, to: 4, frame: .ordinary(p1ProdMessage(m)), dropLinks: Set(["ethernet", "wifi", "bluetooth"]))
        }
        world.advance(by: 30_000)
        // 成员 5 单向异常（成员 -> 房主方向丢弃某链路）
        if let oneLink = p1LinkOrder(pPlan: lPlan[5]!).first {
            world.oneWayDirectionIsHostToMember = false
            for k in 0..<3 {
                let hb = P1CodecCorpus.hbMsg(dirRaw: 0, sender: 5, att: 1, seq: UInt64(50 + k), mid: allocMid())
                world.sendCritical(from: 5, to: 1, frame: .ordinary(p1ProdMessage(hb)), oneWayDropLink: oneLink)
            }
            world.oneWayDirectionIsHostToMember = true
            world.advance(by: 30_000)
        }
        world.drain()

        // C. 多副本（每链路额外 2 副本）风暴下关键消息仍精确一次执行
        let oracle6 = world.receivers[6]!
        let executedBeforeStorm = oracle6.executedPayload.count
        let dupBeforeStorm = oracle6.decisionCounts["duplicate"] ?? 0
        for k in 0..<6 {
            let st = P1CodecCorpus.matchState(phaseRaw: 3, rev: UInt64(600 + k))
            let sm = P1CodecCorpus.stateMsg(kind: 11, state: st, mid: allocMid())
            world.sendCritical(from: 1, to: 6, frame: .ordinary(p1ProdMessage(sm)), extraCopies: 2)
        }
        world.drain()
        let deltaExecutedStorm = oracle6.executedPayload.count - executedBeforeStorm
        let deltaDupStorm = (oracle6.decisionCounts["duplicate"] ?? 0) - dupBeforeStorm
        if deltaExecutedStorm != 6 || deltaDupStorm < 12 {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) storm deltaExecuted=\(deltaExecutedStorm) deltaDup=\(deltaDupStorm)")
        }

        // D. 同键不同内容冲突（真实生产 Message 同 key 不同 body/revision，双端各自均可编码）
        let hostOr = world.receivers[1]!
        let confA = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 2,
                                      membership: P1CodecCorpus.mem(2), att: 1, mid: 700_001, kind: 8, body: .ready(true))
        var confB = confA
        confB.body = .ready(false)
        let encA = try? MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(confA)))
        let encB = try? MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(confB)))
        check(encA != nil && encB != nil && encA != encB, "P1 conflict fixture same key encodes to different valid frames")
        if let bA = encA.map({ Array($0) }), let bB = encB.map({ Array($0) }) {
            let cBefore = hostOr.decisionCounts["conflict"] ?? 0
            world.injectRaw(to: 1, from: 2, link: "ethernet", bytes: bA, extraDelayUs: 1_000)
            world.injectRaw(to: 1, from: 2, link: "wifi", bytes: bB, extraDelayUs: 9_000)
            // 第二对：反序到达，首个到达副本仍生效
            var cA2 = confA; cA2.messageID = 700_002
            var cB2 = confB; cB2.messageID = 700_002
            cA2.body = .ready(true); cB2.body = .ready(false)
            let bA2 = Array(try! MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(cA2))))
            let bB2 = Array(try! MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(cB2))))
            world.injectRaw(to: 1, from: 2, link: "wifi", bytes: bB2, extraDelayUs: 2_000)
            world.injectRaw(to: 1, from: 2, link: "ethernet", bytes: bA2, extraDelayUs: 12_000)
            world.advance(by: 30_000)
            world.drain()
            let cDelta = (hostOr.decisionCounts["conflict"] ?? 0) - cBefore
            totalConflicts += cDelta
            if cDelta != 2 { profileTransportOK = false; print("    [P1-LINK-FAIL] \(pName) conflict delta \(cDelta) != 2") }
            // executedPayload 保留首份字节：pair1 首份 bA 在，pair2 首份 bB2 在，后到的 loser bA2 未写入
            let vals = hostOr.executedPayload.values
            if !vals.contains(bA) || !vals.contains(bB2) || vals.contains(bA2) {
                profileTransportOK = false
                print("    [P1-LINK-FAIL] \(pName) executedPayload first-winner content check failed")
            }
        }

        // E. 窗口外迟到旧消息：80 条推进高水位后再注入早期 messageID
        let lateSenderAtt: UInt64 = 777
        for i in 1...80 {
            let m = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 6,
                                      membership: P1CodecCorpus.mem(6), att: lateSenderAtt, mid: UInt64(1_000 + i),
                                      kind: 8, body: .ready(i % 2 == 0))
            world.sendCritical(from: 6, to: 1, frame: .ordinary(p1ProdMessage(m)))
        }
        world.drain()
        let appliedBeforeLate = hostOr.decisionCounts["applied"] ?? 0
        let lateBefore = hostOr.decisionCounts["lateWindow"] ?? 0
        // 两条从未出现过的低 messageID（远低于当前 attachment 高水位与窗口容量）必判 lateWindow
        let lateUnseenA = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 6,
                                            membership: P1CodecCorpus.mem(6), att: lateSenderAtt, mid: 900,
                                            kind: 8, body: .ready(true))
        let lateUnseenB = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 6,
                                            membership: P1CodecCorpus.mem(6), att: lateSenderAtt, mid: 901,
                                            kind: 8, body: .ready(false))
        world.injectRaw(to: 1, from: 6, link: "ethernet",
                        bytes: Array(try! MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(lateUnseenA)))), extraDelayUs: 500)
        world.injectRaw(to: 1, from: 6, link: "bluetooth",
                        bytes: Array(try! MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(lateUnseenB)))), extraDelayUs: 800)
        world.drain()
        let lateDelta = (hostOr.decisionCounts["lateWindow"] ?? 0) - lateBefore
        totalLateWindow += lateDelta
        if lateDelta != 2 || (hostOr.decisionCounts["applied"] ?? 0) != appliedBeforeLate {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) late window delta=\(lateDelta)")
        }

        // F. 重连换 attachment 后旧 attachment 迟到消息被隔离
        hostOr.expectedAttachmentBySender[3] = 2
        let appliedBeforeOldAtt = hostOr.decisionCounts["applied"] ?? 0
        for k in 0..<3 {
            let oldM = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 3,
                                         membership: P1CodecCorpus.mem(3), att: 1, mid: UInt64(800_000 + k),
                                         kind: 8, body: .ready(true))
            let bytes = Array(try! MatchRoomMultilinkCodec.encode(.ordinary(p1ProdMessage(oldM))))
            world.injectRaw(to: 1, from: 3, link: "wifi", bytes: bytes, extraDelayUs: UInt64(k * 100))
        }
        world.drain()
        let oldAttDelta = hostOr.decisionCounts["oldAttachmentIgnored"] ?? 0
        totalOldAttIgnored += oldAttDelta
        if oldAttDelta < 3 || (hostOr.decisionCounts["applied"] ?? 0) != appliedBeforeOldAtt {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) old attachment gate delta=\(oldAttDelta)")
        }
        hostOr.expectedAttachmentBySender.removeValue(forKey: 3)

        // G. 急停独立序号域、三链路重复只执行一次、人工复位后旧副本不重复执行、新事件仍锁存
        let inc1 = P1RIncident(room: P1CodecCorpus.roomA, originMember: 2, originMembership: P1CodecCorpus.mem(2), sequence: 91)
        let inc2 = P1RIncident(room: P1CodecCorpus.roomA, originMember: 2, originMembership: P1CodecCorpus.mem(2), sequence: 92)
        let frameInc1 = MatchRoomMultilinkProtocol.Frame.emergency(p1ProdIncident(inc1))
        let ecBefore = hostOr.emergencyApplyCount
        world.sendCritical(from: 2, to: 1, frame: frameInc1, extraCopies: 2)
        world.drain()
        let afterFirstInc = hostOr.emergencyApplyCount
        if afterFirstInc != ecBefore + 1 || !hostOr.estopLatched {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) incident 1 not applied exactly once")
        }
        // 普通消息高 messageID / 高 revision 不吞后续新急停
        let highOrd = P1CodecCorpus.msg(dirRaw: 0, room: P1CodecCorpus.roomA, sender: 2, att: 55,
                                        mid: UInt64.max - 10, kind: 8, rev: UInt64.max - 1, body: .ready(true))
        world.sendCritical(from: 2, to: 1, frame: .ordinary(p1ProdMessage(highOrd)))
        // 本机人工复位后重放旧急停不重复锁存
        hostOr.manualLocalReset()
        if hostOr.estopLatched { profileTransportOK = false }
        let inc1Bytes = Array(try! MatchRoomMultilinkCodec.encode(frameInc1))
        for l in ["ethernet", "wifi", "bluetooth"] {
            world.injectRaw(to: 1, from: 2, link: l, bytes: inc1Bytes, extraDelayUs: 2_000)
        }
        world.drain()
        if hostOr.estopLatched || hostOr.emergencyApplyCount != afterFirstInc {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) old incident replay after local reset re-latched or re-executed")
        }
        // 新有效急停仍能锁存
        world.sendCritical(from: 2, to: 1, frame: .emergency(p1ProdIncident(inc2)))
        world.drain()
        if hostOr.emergencyApplyCount != afterFirstInc + 1 || !hostOr.estopLatched {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) new incident after reset failed to latch")
        }

        // 非空计数核对
        totalOneWayDrops += world.stats["oneWayDroppedCopies"] ?? 0
        totalLinkDrops += world.stats["linkDroppedCopies"] ?? 0
        if (world.stats["nonCriticalDelivered"] ?? 0) != nonCriticalSent {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) nonCriticalDelivered \(world.stats["nonCriticalDelivered"] ?? -1) != sent \(nonCriticalSent)")
        }
        if world.decodeDisagreements != 0 || world.deliveredDecodable == 0 || (world.stats["encodeFailed"] ?? 0) != 0 {
            profileTransportOK = false
            print("    [P1-LINK-FAIL] \(pName) decode disagreements \(world.decodeDisagreements)")
        }
        if oracle6.decisionCounts["applied"] ?? 0 == 0 {
            profileTransportOK = false
        }
    }

    check(profileTransportOK, "P1 8 link profiles (7 combos + heterogeneous) 3-link fault transport, dedup, conflict, late, attachment and estop checks all pass")
    check(totalConflicts == 16, "P1 same-key-different-content conflicts caught in all 8 link profiles (total=\(totalConflicts))")
    check(totalLateWindow == 16, "P1 window-external late messages ignored without re-execution in all 8 profiles (total=\(totalLateWindow))")
    check(totalOldAttIgnored >= 24, "P1 old attachment late packets isolated (total=\(totalOldAttIgnored))")
    check(totalOneWayDrops > 0 && totalLinkDrops > 0, "P1 fault non-vacuity: one-way drops (\(totalOneWayDrops)) and link drops (\(totalLinkDrops)) exercised")
}

private extension P1RMessage {
    func withKeyAttachment(_ att: UInt64) -> P1RMessage {
        var c = self; c.attachment = att; return c
    }
}

private func p1LinkOrder(pPlan: Set<String>) -> [String] {
    ["ethernet", "wifi", "bluetooth"].filter { pPlan.contains($0) }
}

func indP1DiscoveryMetaAndNegotiateDifferential() {
    // 1. 协商真值表 360 组合与独立参考实现逐点比对
    func refNegotiate(proposed: UInt8, caps: UInt8, locked: UInt8?) -> Result<UInt8, MatchRoomMultilinkProtocol.NegotiationError> {
        typealias Caps = MatchRoomMultilinkProtocol.Capabilities
        let c = Caps(rawValue: caps)
        guard c.isKnown else { return .failure(.unknownCapabilities) }
        guard proposed == 1 || proposed == 2 else { return .failure(.unsupportedVersion(proposed)) }
        if let l = locked, l != proposed { return .failure(.versionConflict(locked: l, proposed: proposed)) }
        if proposed == 1 {
            guard caps == 0 else { return .failure(.unknownCapabilities) }
            return .success(1)
        }
        guard c == .all else { return .failure(.missingCapabilities) }
        return .success(2)
    }
    let versions: [UInt8] = [0, 1, 2, 3, 255]
    let lockeds: [UInt8?] = [nil, 1, 2, 3]
    let capValues: [UInt8] = [0x00, 0x01, 0x02, 0x04, 0x03, 0x05, 0x06, 0x07, 0x08, 0xFF]
    var negMismatch = 0
    var negSuccessCount = 0
    for v in versions {
        for l in lockeds {
            for cr in capValues {
                let got = MatchRoomMultilinkProtocol.negotiate(
                    proposedVersion: v, capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: cr), lockedVersion: l)
                let exp = refNegotiate(proposed: v, caps: cr, locked: l)
                if got != exp {
                    negMismatch += 1
                    print("    [P1-NEG-FAIL] v=\(v) l=\(String(describing: l)) caps=\(cr) got=\(got) exp=\(exp)")
                }
                if case .success = got { negSuccessCount += 1 }
            }
        }
    }
    check(negMismatch == 0 && negSuccessCount > 0 && negSuccessCount < versions.count * lockeds.count * capValues.count,
          "P1 negotiate exhaustive 200-case truth table matches independent model (mismatches=\(negMismatch), successes=\(negSuccessCount))")

    // 2. 跨版本隔离：真实 v1 发现与 v1 RoomMeta 字节与 v2 互拒、未知版本在 CRC 之前拒绝
    let code = MatchRoomCode("004207")!
    let v1Query = try? MatchRoomDiscoveryPacket.query(nonce: 0x1122, roomCode: code).encode()
    let v1Resp = try? MatchRoomDiscoveryPacket.response(nonce: 0x1122, roomCode: code, port: 19_795, hostName: "DS").encode()
    let v2Query = try? MatchRoomMultilinkDiscoveryPacket.query(nonce: 0x1122, roomCode: code,
                                                               capabilities: .all).encode()
    check(v1Query != nil && v1Resp != nil && v2Query != nil, "P1 discovery cross-version fixtures encode")
    if let q1 = v1Query {
        if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkDiscoveryPacket.decode(q1) {
            check(true, "P1 discovery v2 rejects v1 query with unsupportedVersion(1)")
        } else {
            check(false, "P1 discovery v2 did not reject v1 query")
        }
        check(P1RDiscovery.decode(Array(q1)) == nil, "P1 independent MSRD parser rejects v1 query")
    }
    if let r1 = v1Resp {
        if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkDiscoveryPacket.decode(r1) {
            check(true, "P1 discovery v2 rejects v1 response with unsupportedVersion(1)")
        } else {
            check(false, "P1 discovery v2 did not reject v1 response")
        }
    }
    if let q2 = v2Query, let r1 = v1Resp {
        if case .failure(.unsupportedVersion(2)) = MatchRoomDiscoveryPacket.decode(q2) {
            check(true, "P1 discovery v1 rejects v2 query with unsupportedVersion(2)")
        } else {
            check(false, "P1 discovery v1 did not reject v2 query")
        }
        check(MatchRoomDiscoveryPacket.decode(v1Query!) == .success(.query(nonce: 0x1122, roomCode: code)),
              "P1 v1 query bytes still decode to original v1 query (v1 discovery unchanged)")
        _ = r1
    }
    if let q2 = v2Query {
        var badCRC = Array(q2); badCRC[badCRC.count - 1] ^= 0xFF
        // 构造 v=1 且 CRC 全错的报文：版本必须先于 CRC 被拒
        var v1BadCRC = badCRC; v1BadCRC[4] = 1
        if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkDiscoveryPacket.decode(Data(v1BadCRC)) {
            check(true, "P1 discovery checks version before CRC")
        } else {
            check(false, "P1 discovery version-before-CRC failed on discovery packet")
        }
    }

    let v1MetaBytes = try? MatchRoomBluetoothMeta(topology: .hostCentral, displayName: "DS").encode()
    let v2MetaBytes = try? MatchRoomMultilinkBluetoothMeta(topology: .hostCentral, displayName: "DS",
                                                           capabilities: .all).encode()
    check(v1MetaBytes != nil && v2MetaBytes != nil, "P1 BLE meta cross-version fixtures encode")
    if let v1m = v1MetaBytes {
        if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkBluetoothMeta.decode(v1m) {
            check(true, "P1 RoomMeta v2 rejects v1 RoomMeta with unsupportedVersion(1)")
        } else {
            check(false, "P1 RoomMeta v2 did not reject v1 RoomMeta")
        }
    }
    if let v2m = v2MetaBytes {
        if case .failure(.unsupportedVersion(2)) = MatchRoomBluetoothMeta.decode(v2m) {
            check(true, "P1 RoomMeta v1 rejects v2 RoomMeta with unsupportedVersion(2)")
        } else {
            check(false, "P1 RoomMeta v1 did not reject v2 RoomMeta")
        }
    }

    // 3. 编码器拒绝分支精确核对
    do {
        _ = try MatchRoomMultilinkDiscoveryPacket.response(nonce: 1, roomCode: code, port: 0,
                                                           hostName: "DS", capabilities: .all).encode()
        check(false, "P1 discovery zero port encode should throw")
    } catch let e as MatchRoomMultilinkDiscoveryEncodeError {
        check(e == .zeroPort, "P1 discovery zero port throws .zeroPort")
    } catch {
        check(false, "P1 discovery zero port unexpected error")
    }
    do {
        _ = try MatchRoomMultilinkDiscoveryPacket.query(nonce: 1, roomCode: code,
                                                        capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: 0x08)).encode()
        check(false, "P1 discovery unknown capability bits encode should throw")
    } catch let e as MatchRoomMultilinkDiscoveryEncodeError {
        check(e == .invalidCapabilities, "P1 discovery unknown capabilities throws .invalidCapabilities")
    } catch {
        check(false, "P1 discovery unknown caps unexpected error")
    }
    do {
        _ = try MatchRoomMultilinkBluetoothMeta(topology: .hostPeripheral, displayName: " bad",
                                                capabilities: .all).encode()
        check(false, "P1 RoomMeta leading-space name encode should throw")
    } catch let e as MatchRoomMultilinkBluetoothMetaEncodeError {
        check(e == .invalidDisplayName, "P1 RoomMeta invalid name throws .invalidDisplayName")
    } catch {
        check(false, "P1 RoomMeta invalid name unexpected error")
    }
    do {
        _ = try MatchRoomMultilinkBluetoothMeta(topology: .hostPeripheral, displayName: "DS",
                                                capabilities: MatchRoomMultilinkProtocol.Capabilities(rawValue: 0x80)).encode()
        check(false, "P1 RoomMeta unknown caps encode should throw")
    } catch let e as MatchRoomMultilinkBluetoothMetaEncodeError {
        check(e == .invalidCapabilities, "P1 RoomMeta unknown caps throws .invalidCapabilities")
    } catch {
        check(false, "P1 RoomMeta unknown caps unexpected error")
    }

    // 4. BLE v2 Service UUID 与 v1 及双拓扑完全隔离、前缀派生正确
    for topo in MatchRoomBluetoothTopology.allCases {
        let v2UUID = MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: code, topology: topo)
        let v1UUID = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: topo)
        let expectedPrefix = topo == .hostPeripheral ? "msrm-ble-v2:" : "msrm-ble-v2-member:"
        let refV5 = MatchRoomBluetoothUUID.v5(namespace: MatchRoomBluetoothDiscovery.namespaceUUID,
                                             name: expectedPrefix + code.rawValue)
        check(v2UUID == refV5 && v2UUID != v1UUID, "P1 BLE v2 service UUID matches msrm-ble-v2 prefix UUIDv5 and differs from v1 for \(topo)")
    }
    check(MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: code, topology: .hostPeripheral)
          != MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: code, topology: .hostCentral),
          "P1 BLE v2 hostPeripheral and hostCentral service UUIDs differ")
    let codeOther = MatchRoomCode("042070")!
    check(MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: code, topology: .hostPeripheral)
          != MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: codeOther, topology: .hostPeripheral),
          "P1 BLE v2 service UUID depends on exact 6-digit roomCode including leading zeros")

    // 5. MSRD v2 / RoomMeta v2 差分计划 + 离线证据复核
    let seed: UInt64 = 0x2026_1228_5102
    guard let plan = P1CodecPlanCatalog.plan(catalogID: P1CodecPlanCatalog.discoveryMetaCatalogID, seed: seed) else {
        check(false, "P1 discovery/meta plan generation failed")
        return
    }
    check(plan.mustReject.count > 1_000, "P1 discovery/meta must-reject slice non-vacuity (\(plan.mustReject.count))")
    let sha = P1IndSHA.evidenceSHA()
    let bundle = P1CodecOnline.buildBundleTokens(tokens: plan.tokens, runSHA: sha,
                                                 catalogID: P1CodecPlanCatalog.discoveryMetaCatalogID, seed: seed)
    check(bundle.result.mustRejectViolations.isEmpty,
          "P1 discovery/meta must-reject all rejected (violations=\(bundle.result.mustRejectViolations.first ?? "none"))")
    check(bundle.result.mismatches.isEmpty,
          "P1 discovery/meta differential zero mismatches online (failed=\(bundle.result.failedCount), first=\(bundle.result.mismatches.first ?? "none"))")
    check(bundle.result.acceptedCount > 500 && bundle.result.rejectedCount > 2_000,
          "P1 discovery/meta differential non-trivial accept/reject split (accepted=\(bundle.result.acceptedCount), rejected=\(bundle.result.rejectedCount))")

    let dir = p1TempEvidenceRoot("disc-meta")
    do {
        try P1IndBundleWriter.write(dir: dir, manifest: bundle.manifest, records: bundle.rows,
                                    summary: bundle.summary, cleanup: bundle.cleanup)
        let report = P1IndCodecEvidence.verify(dir: dir) { cID, s in
            P1CodecPlanCatalog.tokensFor(catalogID: cID, seed: s)
        }
        for p in report.problems.prefix(8) { print("    [P1-DISC-OFFLINE-PROB] \(p)") }
        check(report.verdict == .pass && report.problems.isEmpty && report.failedCount == 0
              && report.checkedCount == plan.tokens.count,
              "P1 discovery/meta evidence passes offline independent replay verification")
        check(report.allowsClaimingProductionPass(expectedTargetKind: P1CodecOnline.productionTargetKind),
              "P1 discovery/meta evidence allows production P1 protocol pass claim")
    } catch {
        check(false, "P1 discovery/meta evidence write failed: \(error)")
    }
    _ = p1KeepEvidenceRoot(dir, subName: "discovery-meta")
    try? FileManager.default.removeItem(atPath: dir)
    print("  [indP1DiscMeta] total \(plan.tokens.count), accepted \(bundle.result.acceptedCount), rejected \(bundle.result.rejectedCount)")
}

func runMultilinkP1ProductionRegressionTests() {
    runTest("indP1CodecDifferentialAndFaultBytes", indP1CodecDifferentialAndFaultBytes)
    runTest("indP1DiscoveryMetaAndNegotiateDifferential", indP1DiscoveryMetaAndNegotiateDifferential)
    runTest("indP1StateAndAttachmentModel", indP1StateAndAttachmentModel)
    runTest("indP1HeartbeatFaultAndOfflineReplay", indP1HeartbeatFaultAndOfflineReplay)
    runTest("indP1EvidenceAndOracleNegativeControls", indP1EvidenceAndOracleNegativeControls)
}
