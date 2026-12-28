import Foundation
import DSCore

// P1 State / MembershipID / Attachment / HeartbeatLedger 守卫与状态机独立差分测试。
// 所有期望结果来自 P1RState 与公开规则独立实现，直接检查生产公开方法与返回值。

func indP1StateAndAttachmentModel() {
    typealias P1T = MatchRoomMultilinkProtocol

    // 1. State.initial 合法与非法成员集合
    check(P1T.State.initial(memberIDs: []) == nil && P1RState.initial(memberIDs: []) == nil,
          "P1 State.initial rejects empty member list")
    check(P1T.State.initial(memberIDs: [MatchRoomMemberID(rawValue: 2), MatchRoomMemberID(rawValue: 3)]) == nil
          && P1RState.initial(memberIDs: [2, 3]) == nil,
          "P1 State.initial rejects roster without host member 1")
    check(P1T.State.initial(memberIDs: [1, 1, 2].map { MatchRoomMemberID(rawValue: $0) }) == nil
          && P1RState.initial(memberIDs: [1, 1, 2]) == nil,
          "P1 State.initial rejects duplicate member IDs")
    check(P1T.State.initial(memberIDs: [1, 2, 3, 4, 5, 6, 7].map { MatchRoomMemberID(rawValue: $0) }) == nil
          && P1RState.initial(memberIDs: [1, 2, 3, 4, 5, 6, 7]) == nil,
          "P1 State.initial rejects more than 6 members")
    for ids in [[1], [1, 2], [3, 1, 2], [1, 2, 3, 4, 5, 6]] as [[UInt32]] {
        let prodInit = P1T.State.initial(memberIDs: ids.map { MatchRoomMemberID(rawValue: $0) })
        let refInit = P1RState.initial(memberIDs: ids)
        check(prodInit != nil && refInit != nil && prodInit!.isValid && refInit!.isValid
              && p1RStateFromProd(prodInit!) == refInit
              && prodInit!.fingerprint == refInit!.calculatedFingerprint,
              "P1 State.initial sealed state matches reference for members \(ids)")
    }

    // 2. 随机操作序列：assigning / settingReady 双模型逐步一致，且验证 ADR 站位与 Ready 规则
    var opMismatches = 0
    var invariantsViolations = 0
    var noOpReturnSelfCount = 0
    var appliedChangeCount = 0
    for runSeed in [UInt64(101), 202, 303, 404] {
        var rng = P1IndPRNG(seed: runSeed)
        let roster: [UInt32] = [1, 2, 3, 4, 5, 6]
        var refS = P1RState.initial(memberIDs: roster)!
        var prodS = p1RStateToProd(refS)!
        for _ in 0..<700 {
            let m = UInt32([1, 2, 3, 4, 5, 6, 7, 99][rng.int(0, 8)])
            if rng.chance(1, 2) {
                let stRaw = [UInt8(0), 1, 2, 3, 4, 5, 255][rng.int(0, 7)]
                let st: AllianceStation? = stRaw == 255 ? nil : AllianceStation(rawValue: stRaw)
                let prevStation = refS.assignments.first(where: { $0.member == m })?.station
                let prevReady = refS.ready.contains(m)
                let refNext = refS.assigning(m, to: stRaw == 255 ? nil : stRaw)
                let prodNext = prodS.assigning(MatchRoomMemberID(rawValue: m), to: st)
                if (refNext == nil) != (prodNext == nil) {
                    opMismatches += 1
                } else if let rn = refNext, let pn = prodNext {
                    if p1RStateFromProd(pn) != rn { opMismatches += 1 }
                    if prevReady && (stRaw == 255 ? nil : stRaw) != prevStation && rn.ready.contains(m) {
                        invariantsViolations += 1
                    }
                    refS = rn; prodS = pn
                }
            } else {
                let want = rng.chance(1, 2)
                let refNext = refS.settingReady(want, for: m)
                let prodNext = prodS.settingReady(want, for: MatchRoomMemberID(rawValue: m))
                if (refNext == nil) != (prodNext == nil) {
                    opMismatches += 1
                } else if let rn = refNext, let pn = prodNext {
                    if p1RStateFromProd(pn) != rn { opMismatches += 1 }
                    if rn == refS { noOpReturnSelfCount += 1 } else { appliedChangeCount += 1 }
                    refS = rn; prodS = pn
                }
            }
            if !prodS.isValid || prodS.revision != refS.revision || prodS.fingerprint != refS.fingerprint
                || prodS.calculatedFingerprint() != refS.calculatedFingerprint
                || prodS.canonicalEncoding().map({ Array($0) }) != refS.contentBytes {
                invariantsViolations += 1
            }
            // ADR-0031：Ready 必须已分配且只存在于大厅
            if !refS.ready.isEmpty && refS.phaseRaw != nil { invariantsViolations += 1 }
            for r in refS.ready {
                if refS.assignments.first(where: { $0.member == r })?.station == nil { invariantsViolations += 1 }
            }
        }
    }
    check(opMismatches == 0, "P1 State assigning/settingReady 2800 random ops match reference model (mismatches=\(opMismatches))")
    check(invariantsViolations == 0 && appliedChangeCount > 100 && noOpReturnSelfCount > 0,
          "P1 State invariants hold across random ops (violations=\(invariantsViolations), changes=\(appliedChangeCount), noOps=\(noOpReturnSelfCount))")

    // 显式站位/Ready 规则边界：改站位清 Ready、取消站位清 Ready、重站位冲突拒绝、未分配不能 Ready、非大厅拒绝
    do {
        var ref = P1RState.initial(memberIDs: [1, 2, 3])!
        var prod = p1RStateToProd(ref)!
        ref = ref.assigning(2, to: 3) ?? ref
        ref = ref.settingReady(true, for: 2) ?? ref
        prod = prod.assigning(MatchRoomMemberID(rawValue: 2), to: AllianceStation(rawValue: 3))
            .flatMap { $0.settingReady(true, for: MatchRoomMemberID(rawValue: 2)) } ?? prod
        check(prod.readyMembers.contains(MatchRoomMemberID(rawValue: 2)) && p1RStateFromProd(prod) == ref,
              "P1 assigned member can Ready in lobby")
        let refReassign = ref.assigning(2, to: 4)
        let prodReassign = prod.assigning(MatchRoomMemberID(rawValue: 2), to: AllianceStation(rawValue: 4))
        check(refReassign != nil && prodReassign != nil && !prodReassign!.readyMembers.contains(MatchRoomMemberID(rawValue: 2))
              && refReassign!.revision > ref.revision && prodReassign!.revision == refReassign!.revision
              && p1RStateFromProd(prodReassign!) == refReassign,
              "P1 changing station clears member Ready and increments revision")
        ref = refReassign!
        prod = prodReassign!
        // 重复站位拒绝（member 2 当前在站位 4，member 3 再分配站位 4 冲突）
        check(ref.assigning(3, to: 4) == nil && prod.assigning(MatchRoomMemberID(rawValue: 3), to: AllianceStation(rawValue: 4)) == nil,
              "P1 duplicate station assignment rejected (model)")
        // 未分配成员不能 Ready（member 3 仍未分配）
        check(ref.settingReady(true, for: 3) == nil && prod.settingReady(true, for: MatchRoomMemberID(rawValue: 3)) == nil,
              "P1 unassigned member cannot Ready")
        // 站位不变幂等返回 self（不增 revision）
        let sameRef = ref.assigning(2, to: 4)
        let sameProd = prod.assigning(MatchRoomMemberID(rawValue: 2), to: AllianceStation(rawValue: 4))
        check(sameRef?.revision == ref.revision && sameProd?.revision == prod.revision,
              "P1 assigning unchanged station is no-op without revision bump")
    }

    // 非大厅阶段 assigning/settingReady 均拒绝
    for phaseRaw in UInt8(0)...4 {
        let base = P1RState(revision: 3, fingerprint: 0, matchID: 12,
                            assignments: [1, 2, 3, 4, 5, 6].map { P1RStation(member: UInt32($0), station: UInt8($0 - 1)) },
                            ready: [], participants: [1, 2, 3], phaseRaw: phaseRaw).sealed()!
        let prodState = p1RStateToProd(base)!
        check(prodState.isValid && base.isValid, "P1 non-lobby state for phase \(phaseRaw) is valid fixture")
        check(base.assigning(2, to: 4) == nil
              && prodState.assigning(MatchRoomMemberID(rawValue: 2), to: AllianceStation(rawValue: 4)) == nil
              && base.settingReady(true, for: 2) == nil
              && prodState.settingReady(true, for: MatchRoomMemberID(rawValue: 2)) == nil,
              "P1 assigning/settingReady rejected outside lobby for phase \(phaseRaw)")
    }

    // 3. 语义冲突 State：sealed() 可算诊断指纹但 isValid=false，且生产 encode 拒绝
    var invalidStates: [P1RState] = []
    let validLobby = P1CodecCorpus.lobbyState(ready: [], rev: 2)
    let validMatch = P1CodecCorpus.matchState(phaseRaw: 3, rev: 4)
    var badFp = validLobby; badFp.fingerprint ^= 0x1
    invalidStates.append(badFp)
    var swapFirst = validLobby; swapFirst.assignments.swapAt(0, 1); swapFirst = swapFirst.sealed()!
    invalidStates.append(swapFirst)
    var dupStation = validLobby
    dupStation.assignments[1].station = dupStation.assignments[0].station
    invalidStates.append(dupStation.sealed()!)
    var readyUnassigned = validLobby; readyUnassigned.ready = [5]
    invalidStates.append(readyUnassigned.sealed()!)
    var readyInMatch = validMatch; readyInMatch.ready = [1]
    invalidStates.append(readyInMatch.sealed()!)
    var partInLobby = validLobby; partInLobby.participants = [1]
    invalidStates.append(partInLobby.sealed()!)
    var unsortedReady = validLobby; unsortedReady.ready = [2, 1]
    invalidStates.append(unsortedReady.sealed()!)
    var zeroMatchID = validMatch; zeroMatchID.matchID = 0
    invalidStates.append(zeroMatchID.sealed()!)
    var matchNoPhase = validLobby; matchNoPhase.matchID = 7
    invalidStates.append(matchNoPhase.sealed()!)
    var phaseNoMatch = validLobby; phaseNoMatch.phaseRaw = 1
    invalidStates.append(phaseNoMatch.sealed()!)
    var hostNotParticipant = validMatch; hostNotParticipant.participants = [2, 3]
    invalidStates.append(hostNotParticipant.sealed()!)
    var unsortedAssignments = validLobby
    unsortedAssignments.assignments[2].member = 1 // 重复且乱序
    invalidStates.append(unsortedAssignments.sealed()!)

    var invalidEncodeNotRejected = 0
    var invalidFlagMismatch = 0
    for (idx, rSt) in invalidStates.enumerated() {
        guard let prodSt = p1RStateToProd(rSt) else { invalidFlagMismatch += 1; continue }
        if rSt.isValid || prodSt.isValid { invalidFlagMismatch += 1 }
        for kind in [UInt8(7), 8, 13] {
            let msg = P1CodecCorpus.stateMsg(kind: kind, state: rSt, mid: UInt64(100 + idx))
            if let prodMsg = P1RFrame.ordinary(msg).toProd(), case .ordinary(let pm) = prodMsg {
                if pm.isWellFormed { invalidFlagMismatch += 1 }
                do {
                    _ = try MatchRoomMultilinkCodec.encode(.ordinary(pm))
                    invalidEncodeNotRejected += 1
                } catch let e as MatchRoomEncodeError {
                    if e != .malformed { invalidEncodeNotRejected += 1 }
                } catch {
                    invalidEncodeNotRejected += 1
                }
            } else {
                invalidEncodeNotRejected += 1
            }
        }
        // countdown / matchStart / phase / abort 相位不匹配同样拒绝
        for kind in [UInt8(9), 10, 11, 12] {
            let msg = P1CodecCorpus.stateMsg(kind: kind, state: rSt, mid: UInt64(200 + idx))
            if let prodMsg = P1RFrame.ordinary(msg).toProd(), case .ordinary(let pm) = prodMsg {
                if !pm.isWellFormed, (try? MatchRoomMultilinkCodec.encode(.ordinary(pm))) != nil {
                    invalidEncodeNotRejected += 1
                }
            }
        }
    }
    check(invalidFlagMismatch == 0, "P1 all 12 semantic-invalid states have isValid == false in prod and ref")
    check(invalidEncodeNotRejected == 0, "P1 encode rejects all semantic-invalid state messages with malformed (bad=\(invalidEncodeNotRejected))")

    // >6 数组不溢出 UInt8、返回 nil
    var sevenAssign = validLobby
    sevenAssign.assignments = (0..<7).map { P1RStation(member: UInt32($0 + 1), station: UInt8($0 == 6 ? 0 : $0)) }
    sevenAssign.assignments[6].station = nil
    let prodSeven = p1RStateToProd(sevenAssign)!
    check(sevenAssign.contentBytes == nil && sevenAssign.sealed() == nil && sevenAssign.calculatedFingerprint == nil
          && prodSeven.canonicalEncoding() == nil && prodSeven.sealed() == nil && prodSeven.calculatedFingerprint() == nil,
          "P1 >6 assignments return nil for canonicalEncoding/calculatedFingerprint/sealed without UInt8 overflow")

    // 4. 内存 Message.isWellFormed 与独立参考模型直接差分（不经 wire parser，覆盖直接 API 调用方）
    let baseMsgs: [P1RMessage] = basesOrdinaryForWellFormed()
    var rngWf = P1IndPRNG(seed: 0x15_0F1E)
    var wfMismatch = 0
    var wfChecked = 0
    for _ in 0..<8_000 {
        var m = baseMsgs[rngWf.int(0, baseMsgs.count)]
        for _ in 0..<rngWf.int(1, 5) {
            switch rngWf.int(0, 11) {
            case 0: m.room = rngWf.chance(1, 5) ? 0 : P1CodecCorpus.roomB
            case 1: m.sender = UInt32(rngWf.int(0, 5))
            case 2: m.attachment = rngWf.chance(1, 5) ? 0 : UInt64(rngWf.int(1, 5))
            case 3: m.messageID = rngWf.chance(1, 5) ? 0 : UInt64(rngWf.int(1, 100))
            case 4: m.kindRaw = UInt8(rngWf.int(1, 16))
            case 5: m.dirRaw = UInt8(rngWf.int(0, 2))
            case 6: m.revision = UInt64(rngWf.int(0, 10))
            case 7: m.fingerprint = UInt32(rngWf.int(0, 5))
            case 8: m.membership = rngWf.chance(1, 6) ? [UInt8](repeating: 0, count: 16) : P1CodecCorpus.mem(UInt8(rngWf.int(1, 200)))
            case 9: m.body = .ready(rngWf.chance(1, 2))
            case 10: m.body = .data(rngWf.bytes(rngWf.int(0, 20)))
            default: break
            }
        }
        guard case .ordinary(let prodMsg)? = P1RFrame.ordinary(m).toProd() else { continue }
        wfChecked += 1
        if prodMsg.isWellFormed != m.isWellFormed {
            wfMismatch += 1
            if wfMismatch <= 5 {
                print("    [P1-ISWELLFORMED-MISMATCH] kind=\(m.kindRaw) dir=\(m.dirRaw) sender=\(m.sender) prod=\(prodMsg.isWellFormed) ref=\(m.isWellFormed)")
            }
        }
    }
    check(wfChecked >= 7_500 && wfMismatch == 0,
          "P1 in-memory Message.isWellFormed matches independent spec predicate on \(wfChecked) random structs (mismatch=\(wfMismatch))")

    // 5. MembershipID 规则
    check(P1T.MembershipID(bytes: []) == nil
          && P1T.MembershipID(bytes: [UInt8](repeating: 1, count: 15)) == nil
          && P1T.MembershipID(bytes: [UInt8](repeating: 1, count: 17)) == nil
          && P1T.MembershipID(bytes: [UInt8](repeating: 0, count: 16)) == nil,
          "P1 MembershipID rejects non-16-byte and all-zero membership")
    let mBytes = P1CodecCorpus.mem(42)
    let memID = P1T.MembershipID(bytes: mBytes)
    check(memID != nil && P1T.MembershipID(uuidString: memID!.uuidString) == memID
          && P1T.MembershipID(uuidString: "00000000-0000-0000-0000-000000000000") == nil
          && P1T.MembershipID(uuidString: "not-a-uuid") == nil
          && memID!.uuidString.count == 36,
          "P1 MembershipID uuidString round-trip and rejects nil-UUID string")

    // 6. Attachment 生命周期与序号耗尽不回绕
    check(P1T.Attachment(membershipID: memID!, attachmentID: 0) == nil
          && P1T.Attachment(membershipID: memID!, attachmentID: 1, firstMessageID: 0) == nil,
          "P1 Attachment rejects zero attachmentID or firstMessageID")
    do {
        var att = P1T.Attachment(membershipID: memID!, attachmentID: 3)!
        var ids: [UInt64] = []
        for _ in 0..<5 {
            let k = try att.makeMessageKey(roomID: MatchRoomID(rawValue: 77), senderID: MatchRoomMemberID(rawValue: 2))
            ids.append(k.messageID)
            if k.attachmentID != 3 || k.membershipID != memID { check(false, "P1 Attachment key fields wrong") }
        }
        check(ids == [1, 2, 3, 4, 5], "P1 Attachment messageID increments monotonically within attachment")
        try att.reattach()
        let afterRe = try att.makeMessageKey(roomID: MatchRoomID(rawValue: 77), senderID: MatchRoomMemberID(rawValue: 2))
        check(att.attachmentID == 4 && afterRe.attachmentID == 4 && afterRe.messageID == 1 && afterRe.membershipID == memID,
              "P1 Attachment reattach bumps attachment, resets messageID to 1, keeps membershipID")
    } catch {
        check(false, "P1 Attachment unexpected error \(error)")
    }
    do {
        var att = P1T.Attachment(membershipID: memID!, attachmentID: 1, firstMessageID: UInt64.max - 1)!
        let k1 = try att.makeMessageKey(roomID: MatchRoomID(rawValue: 1), senderID: MatchRoomMemberID(rawValue: 2))
        check(k1.messageID == UInt64.max - 1, "P1 Attachment firstMessageID boundary key")
        do {
            _ = try att.makeMessageKey(roomID: MatchRoomID(rawValue: 1), senderID: MatchRoomMemberID(rawValue: 2))
            check(false, "P1 Attachment should throw exhausted at UInt64.max without wrap")
        } catch let e as P1T.SequenceError {
            check(e == .exhausted && att.nextMessageID == UInt64.max, "P1 Attachment throws SequenceError.exhausted without wrapping")
        } catch {
            check(false, "P1 Attachment wrong error on exhaustion")
        }
        try att.reattach()
        let k2 = try att.makeMessageKey(roomID: MatchRoomID(rawValue: 1), senderID: MatchRoomMemberID(rawValue: 2))
        check(k2.messageID == 1 && k2.attachmentID == 2, "P1 Attachment reattach recovers after messageID exhaustion")
    } catch {
        check(false, "P1 Attachment boundary unexpected error \(error)")
    }
    do {
        var maxAtt = P1T.Attachment(membershipID: memID!, attachmentID: UInt64.max)!
        do {
            try maxAtt.reattach()
            check(false, "P1 Attachment reattach at UInt64.max must throw")
        } catch let e as P1T.SequenceError {
            check(e == .exhausted && maxAtt.attachmentID == UInt64.max, "P1 Attachment attachmentID never wraps at UInt64.max")
        }
    } catch {
        check(false, "P1 Attachment maxAtt fixture failed")
    }

    // 7. HeartbeatLedger init 参数门禁与 makeMessage 抛错不消耗序号
    let hostMem = P1T.MembershipID(bytes: P1CodecCorpus.mem(1))!
    let m2Mem = P1T.MembershipID(bytes: P1CodecCorpus.mem(2))!
    func makeLedger(room: UInt64 = 9, localM: MatchRoomMemberID = .host, localMem: P1T.MembershipID = hostMem,
                    peerM: MatchRoomMemberID = MatchRoomMemberID(rawValue: 2), peerMem: P1T.MembershipID = m2Mem,
                    lAtt: UInt64 = 1, pAtt: UInt64 = 1, life: TimeInterval = 0.3,
                    firstSeq: UInt64 = 1) -> P1T.HeartbeatLedger? {
        P1T.HeartbeatLedger(roomID: MatchRoomID(rawValue: room), localMemberID: localM, localMembershipID: localMem,
                            peerMemberID: peerM, peerMembershipID: peerMem, localAttachmentID: lAtt,
                            peerAttachmentID: pAtt, proofLifetime: life, firstSequence: firstSeq)
    }
    let invalidInits: [P1T.HeartbeatLedger?] = [
        makeLedger(room: 0), makeLedger(lAtt: 0), makeLedger(pAtt: 0), makeLedger(life: 0), makeLedger(life: -0.1),
        makeLedger(life: .nan), makeLedger(life: .infinity), makeLedger(firstSeq: 0),
        makeLedger(localM: MatchRoomMemberID(rawValue: 0)),
        makeLedger(peerM: MatchRoomMemberID(rawValue: 0)),
        makeLedger(localM: .host, localMem: hostMem, peerM: .host, peerMem: hostMem),
        makeLedger(localM: MatchRoomMemberID(rawValue: 2), localMem: m2Mem, peerM: MatchRoomMemberID(rawValue: 3), peerMem: m2Mem),
    ]
    for (idx, l) in invalidInits.enumerated() {
        check(l == nil, "P1 HeartbeatLedger invalid init case \(idx) rejected")
    }
    check(makeLedger(localM: .host, peerM: MatchRoomMemberID(rawValue: 2)) != nil
          && makeLedger(localM: MatchRoomMemberID(rawValue: 3), localMem: m2Mem, peerM: .host, peerMem: hostMem) != nil,
          "P1 HeartbeatLedger accepts host-member and member-host directions")

    if var l = makeLedger() {
        let seq0 = l.nextSequence
        do {
            _ = try l.makeMessage(messageID: 1, at: .nan, revision: 0, stateFingerprint: 0)
            check(false, "P1 makeMessage at NaN must throw invalidTime")
        } catch let e as P1T.HeartbeatError {
            check(e == .invalidTime && l.nextSequence == seq0 && l.issuedHeartbeatCount == 0,
                  "P1 makeMessage NaN throws invalidTime without consuming sequence or issued record")
        } catch {
            check(false, "P1 makeMessage NaN wrong error \(error)")
        }
        do {
            _ = try l.makeMessage(messageID: 0, at: 1.0, revision: 0, stateFingerprint: 0)
            check(false, "P1 makeMessage messageID=0 must throw invalidMessageID")
        } catch let e as P1T.HeartbeatError {
            check(e == .invalidMessageID && l.nextSequence == seq0 && l.issuedHeartbeatCount == 0,
                  "P1 makeMessage messageID=0 throws invalidMessageID without state change")
        } catch {
            check(false, "P1 makeMessage messageID=0 wrong error")
        }
    } else {
        check(false, "P1 HeartbeatLedger valid init failed")
    }

    if var exhausted = makeLedger(firstSeq: UInt64.max) {
        do {
            _ = try exhausted.makeMessage(messageID: 1, at: 1.0, revision: 0, stateFingerprint: 0)
            check(false, "P1 HeartbeatLedger firstSequence=UInt64.max must exhaust immediately")
        } catch let e as P1T.HeartbeatError {
            check(e == .sequenceExhausted && exhausted.nextSequence == UInt64.max,
                  "P1 HeartbeatLedger sequence exhaustion never wraps UInt64")
        } catch {
            check(false, "P1 HeartbeatLedger exhaustion wrong error")
        }
    } else {
        check(false, "P1 HeartbeatLedger firstSequence UInt64.max init rejected unexpectedly")
    }
}

private func basesOrdinaryForWellFormed() -> [P1RMessage] {
    P1CodecCorpus.baseValidFrames().compactMap { f in
        if case .ordinary(let m) = f { return m }
        return nil
    }
}
