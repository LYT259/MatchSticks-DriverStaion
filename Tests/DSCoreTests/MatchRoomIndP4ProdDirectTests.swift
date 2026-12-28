import Foundation
import DSCore
import DSCoreFFI

// Stage C 直接生产测试：MSRM v2 50 字节急停线缆与 SafetyReport 桥、停机键全量真值表与安全门禁、
// 人工复位并发竞态、真实 CoreBridgeRoomSafetySink + CoreBridge 与独立回环 NI UDP 应答器。
// 回环 UDP 只绑定 127.0.0.1 临时端口（port 0），不连接真实机器人、不使用固定端口。

private func p4DirectMembership(_ seed: UInt8) -> MatchRoomMultilinkProtocol.MembershipID {
    var b: [UInt8] = [seed]
    for i in 1..<16 { b.append(UInt8((i &* 13 &+ Int(seed) &* 7 &+ 3) & 0xFF)) }
    return MatchRoomMultilinkProtocol.MembershipID(bytes: b)!
}

private func p4DirectIncidentBytes(room: UInt64 = 0x1234_5678_9ABC_DEF0, origin: UInt32 = 2,
                                   originMem: MatchRoomMultilinkProtocol.MembershipID,
                                   seq: UInt64) -> (MatchRoomMultilinkProtocol.Incident, Data) {
    let inc = MatchRoomMultilinkProtocol.Incident(roomID: MatchRoomID(rawValue: room),
                                                  originMemberID: MatchRoomMemberID(rawValue: origin),
                                                  originMembershipID: originMem,
                                                  incidentSequence: seq)
    return (inc, (try? MatchRoomMultilinkCodec.encode(.emergency(inc))) ?? Data())
}

private final class P4DirectSink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var latchedValue = false
    private var enabledValue = false
    private var latchCallsValue = 0
    private var clearCallsValue = 0
    private var disableCallsValue = 0
    private var abortCallsValue = 0

    var enabledMirror: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabledValue }
        set { lock.lock(); enabledValue = newValue; lock.unlock() }
    }

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        lock.lock(); defer { lock.unlock() }
        return MatchRoomLocalControlSnapshot(
            commConnected: true, watchdogHealthy: true, estopLatched: latchedValue,
            currentlyEnabled: enabledValue, globalEstopReady: true, remoteEstopReported: false,
            practiceActive: false, aiEngaged: false, autonomousMode: false
        )
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        lock.lock(); defer { lock.unlock() }
        enabledValue = false
        latchedValue = true
        latchCallsValue += 1
        disableCallsValue += 1
        abortCallsValue += 1
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        lock.lock(); defer { lock.unlock() }
        enabledValue = false
        disableCallsValue += 1
        abortCallsValue += 1
    }

    func applyLocalAutonomousStop() {
        lock.lock(); defer { lock.unlock() }
        enabledValue = false
        disableCallsValue += 1
        abortCallsValue += 1
    }

    func clearLocalEmergencyLatch() {
        lock.lock(); defer { lock.unlock() }
        latchedValue = false
        clearCallsValue += 1
    }

    func counts() -> (latched: Bool, latchCalls: Int, clearCalls: Int, disableCalls: Int, abortCalls: Int) {
        lock.lock(); defer { lock.unlock() }
        return (latchedValue, latchCallsValue, clearCallsValue, disableCallsValue, abortCallsValue)
    }
}

private final class P4DirectPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
    private let lock = NSLock()
    private var outboundsValue: [MatchRoomEmergencyOutbound] = []
    var blockGate: DispatchSemaphore?
    var enteredGate: DispatchSemaphore?

    func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        lock.lock()
        outboundsValue.append(outbound)
        let entered = enteredGate
        let block = blockGate
        lock.unlock()
        if let entered, let block {
            entered.signal()
            _ = block.wait(timeout: .now() + 5.0)
        }
    }

    func count() -> Int {
        lock.lock(); defer { lock.unlock() }
        return outboundsValue.count
    }

    func list() -> [MatchRoomEmergencyOutbound] {
        lock.lock(); defer { lock.unlock() }
        return outboundsValue
    }
}

private func p4DirectHarness(dispatchMode: MatchRoomSafetyDispatchMode, gatePort: Bool = false)
    -> (sink: P4DirectSink, port: P4DirectPort, p4: MatchRoomSafetyAdapter, entered: DispatchSemaphore?, unblock: DispatchSemaphore?) {
    let sink = P4DirectSink()
    let port = P4DirectPort()
    var entered: DispatchSemaphore?
    var unblock: DispatchSemaphore?
    if gatePort {
        let en = DispatchSemaphore(value: 0)
        let un = DispatchSemaphore(value: 0)
        entered = en; unblock = un
        port.enteredGate = en; port.blockGate = un
    }
    let p4 = MatchRoomSafetyAdapter(sink: sink, transportPort: port, dispatchMode: dispatchMode,
                                    synchronousTrace: true, now: { 1000.0 })
    return (sink, port, p4, entered, unblock)
}

func indP4ProdWireBytesAndSafetyReport() {
    let room = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
    let hostM = p4DirectMembership(1)
    let m2Mem = p4DirectMembership(2)
    let m3Mem = p4DirectMembership(3)
    let p4HostMem = MatchRoomMembershipID(hostM)
    let p4M2Mem = MatchRoomMembershipID(m2Mem)
    let p4M3Mem = MatchRoomMembershipID(m3Mem)

    // A. 成员收到房主转发的 50 字节急停帧：本机锁存、不二次转发、多链路重复只执行一次
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3), membershipID: MatchRoomMembershipID(m3Mem),
                                hostMembershipID: p4HostMem, attachmentID: 1)
        let (inc, bytes) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 1)
        check(bytes.count == 50, "P4 MSRM v2 emergency wire frame is 50 bytes")
        let r = h.p4.receiveMSRMv2WireFrame(bytes, receivedVia: .wifi, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        if case .success(.appliedNew(let got, let targets)) = r {
            check(got.originMemberID == inc.originMemberID && got.incidentSequence == 1 && targets.isEmpty,
                  "member wire appliedNew incident matches and member relay targets empty")
        } else {
            check(false, "member valid host-relayed wire expected appliedNew, got \(r)")
        }
        check(h.sink.counts().latched && h.p4.localMSRMv2SafetyReport().emergency == .latched && h.port.count() == 0,
              "member latches locally from wire and emits no re-broadcast")
        for lk in [MatchRoomEmergencyLinkKind.ethernet, .wifi, .bluetooth] {
            let dup = h.p4.receiveMSRMv2WireFrame(bytes, receivedVia: lk, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
            if case .success(.duplicateIgnored) = dup {} else { check(false, "duplicate wire on \(lk) must return duplicateIgnored") }
        }
        check(h.sink.counts().latchCalls == 1, "3-link duplicate wire frames execute local latch once")
    }

    // B. 房主收成员急停：relay targets 精确等于在线成员、Outbound 线缆编码与 P1 解码回环
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateHostRoom(roomID: room, membershipID: p4HostMem, attachmentID: 1)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p4M2Mem, online: true)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 3), membershipID: p4M3Mem, online: true)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 5), membershipID: MatchRoomMembershipID(p4DirectMembership(5)), online: false)
        let (_, bytes) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 7)
        let r = h.p4.receiveMSRMv2WireFrame(bytes, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem)
        if case .success(.appliedNew(_, let targets)) = r {
            check(Set(targets.map(\.rawValue)) == Set<UInt32>([2, 3]), "host relay targets equal online member IDs")
        } else {
            check(false, "host valid member wire expected appliedNew")
        }
        let outs = h.port.list()
        check(outs.count == 1, "host transport handoff called once")
        if let first = outs.first, let enc = try? first.encodeMSRMv2WireFrame(),
           case .success(.emergency(let dec)) = MatchRoomMultilinkCodec.decode(enc) {
            check(dec.originMemberID.rawValue == 2 && dec.incidentSequence == 7, "outbound wire encode round-trips via P1 codec")
        } else {
            check(false, "outbound wire encode/decode failed")
        }
    }

    // C. 普通 P1 帧（ready/heartbeat/双向 safetyState/普通状态/log）全部 notEmergencyFrame 且不清不触发锁存
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3), membershipID: MatchRoomMembershipID(m3Mem),
                                hostMembershipID: p4HostMem, attachmentID: 1)
        let (_, estopBytes) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 3)
        _ = h.p4.receiveMSRMv2WireFrame(estopBytes, receivedVia: .ethernet, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        let beforeLatches = h.sink.counts().latchCalls

        var ordinaryFrames: [MatchRoomMultilinkProtocol.Message] = []
        for dir in [MatchRoomMultilinkProtocol.Direction.memberToHost, .hostToMember] {
            let sender: MatchRoomMemberID = dir == .hostToMember ? .host : MatchRoomMemberID(rawValue: 2)
            let mem = dir == .hostToMember ? hostM : m2Mem
            let key = MatchRoomMultilinkProtocol.MessageKey(roomID: room, senderID: sender, membershipID: mem, attachmentID: 1, messageID: 12)
            ordinaryFrames.append(MatchRoomMultilinkProtocol.Message(direction: dir, key: key, kind: .ready, revision: 0, stateFingerprint: 0, body: .readyRequest(true)))
            ordinaryFrames.append(MatchRoomMultilinkProtocol.Message(direction: dir, key: key, kind: .heartbeat, revision: 0, stateFingerprint: 0,
                                                                     body: .heartbeat(MatchRoomMultilinkProtocol.Heartbeat(attachmentID: 1, sequence: 1, echoAttachmentID: nil, echoSequence: nil, revision: 0, stateFingerprint: 0))))
            ordinaryFrames.append(MatchRoomMultilinkProtocol.Message(direction: dir, key: key, kind: .log, revision: 0, stateFingerprint: 0, body: .data(Data([1, 2, 3]))))
        }
        for emergency in [MatchRoomMultilinkProtocol.EmergencyState.notLatched, .latched, .unknown] {
            let key = MatchRoomMultilinkProtocol.MessageKey(roomID: room, senderID: MatchRoomMemberID(rawValue: 2), membershipID: m2Mem, attachmentID: 1, messageID: 33)
            ordinaryFrames.append(MatchRoomMultilinkProtocol.Message(direction: .memberToHost, key: key, kind: .safetyState, revision: 0, stateFingerprint: 0,
                                                                     body: .safetyReport(MatchRoomMultilinkProtocol.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: emergency))))
        }
        if case .ordinary(let stMsg) = P1RFrame.ordinary(P1CodecCorpus.stateMsg(kind: 13, state: P1CodecCorpus.lobbyState(), mid: 77)).toProd() {
            ordinaryFrames.append(stMsg)
        }
        var nonEmergencyRejectCount = 0
        for m in ordinaryFrames where m.isWellFormed {
            if let data = try? MatchRoomMultilinkCodec.encode(.ordinary(m)) {
                let r = h.p4.receiveMSRMv2WireFrame(data, receivedVia: .bluetooth, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
                if case .failure(.notEmergencyFrame) = r { nonEmergencyRejectCount += 1 }
            }
        }
        check(nonEmergencyRejectCount >= 8 && nonEmergencyRejectCount == ordinaryFrames.filter(\.isWellFormed).count,
              "all well-formed ordinary MSRM v2 frames rejected by emergency wire API with .notEmergencyFrame (\(nonEmergencyRejectCount))")
        check(h.sink.counts().latched && h.sink.counts().latchCalls == beforeLatches,
              "ordinary frames on emergency wire API neither clear nor add local latch")
    }

    // D. 畸形输入大矩阵：截断、逐比特翻转、v1、错误版本、reserved、channel/type 错、尾随、零字段全部 failure 且零锁存
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateHostRoom(roomID: room, membershipID: p4HostMem, attachmentID: 1)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p4M2Mem, online: true)
        let (_, valid) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 1)
        let base = [UInt8](valid)
        var wireBytesCases: [[UInt8]] = []
        for cut in 0..<base.count { wireBytesCases.append(Array(base.prefix(cut))) }
        for idx in 0..<base.count {
            for bit in 0..<8 {
                var b = base; b[idx] ^= UInt8(1 << bit)
                wireBytesCases.append(b)
            }
        }
        wireBytesCases.append(P1IndHex.bytes("4d53524d01000d00000c0123456789abcdef0000000280a87c92")) // real v1 frame
        for ver in [UInt8(0), UInt8(3), UInt8(255)] {
            var b = base; b[4] = ver; b[0] = 0x4D // wrong version with valid CRC recompute
            b = P1RawByte.recomputedCRC(b)
            wireBytesCases.append(b)
        }
        do {
            var b = base; b[7] = 1
            wireBytesCases.append(P1RawByte.recomputedCRC(b)) // reserved byte nonzero with valid CRC
            var c = base; c[6] = 2
            wireBytesCases.append(P1RawByte.recomputedCRC(c)) // emergency channel wrong type
            var d = base; d[5] = 0
            wireBytesCases.append(P1RawByte.recomputedCRC(d)) // ordinary channel carrying emergency body
            var t = base; t.append(0)
            t[8] = 0; t[9] = 37
            wireBytesCases.append(P1RawByte.recomputedCRC(t)) // trailing byte declared
        }
        var zeroBody: [UInt8] = []
        zeroBody += P1RawByte.u64(UInt64(room.rawValue))
        zeroBody += P1RawByte.u32(2)
        zeroBody += m2Mem.bytes
        zeroBody += P1RawByte.u64(0)
        wireBytesCases.append(P1RawByte.frame(channel: 2, type: 1, payload: zeroBody)) // incidentSequence = 0

        var failuresOK = 0
        for b in wireBytesCases {
            let r = h.p4.receiveMSRMv2WireFrame(Data(b), receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem)
            if case .failure = r { failuresOK += 1 }
        }
        check(failuresOK == wireBytesCases.count && wireBytesCases.count >= 450,
              "all \(wireBytesCases.count) malformed/wrong-version/wrong-channel wire inputs rejected by P4 wire bridge (\(failuresOK))")
        check(h.sink.counts().latchCalls == 0 && !h.sink.counts().latched, "malformed wire inputs caused zero sink latch executions")

        let (_, wrongRoomBytes) = p4DirectIncidentBytes(room: 555_666, origin: 2, originMem: m2Mem, seq: 2)
        let rWrongRoom = h.p4.receiveMSRMv2WireFrame(wrongRoomBytes, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem)
        if case .success(.rejected(.roomMismatch)) = rWrongRoom {} else { check(false, "wrong room wire must be rejected .roomMismatch") }
        check(h.sink.counts().latchCalls == 0, "wrong room wire caused zero latch")
    }

    // E. 来源、角色、membership 伪造全部按精确原因拒绝
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateHostRoom(roomID: room, membershipID: p4HostMem, attachmentID: 1)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p4M2Mem, online: true)
        let (_, bOrigin2) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 11)

        func isRejected(_ r: Result<MatchRoomIncomingEmergencyResult, MatchRoomEmergencyWireDecodeError>, _ reason: MatchRoomEmergencyRejection) -> Bool {
            if case .success(.rejected(let got)) = r { return got == reason }
            return false
        }
        check(isRejected(h.p4.receiveMSRMv2WireFrame(bOrigin2, receivedVia: .ethernet, deliveredByMemberID: .host, deliveredByMembershipID: hostM), .hostSpoofedFromNetwork),
              "host rejects network frame with transportSenderID == host as hostSpoofedFromNetwork")
        check(isRejected(h.p4.receiveMSRMv2WireFrame(bOrigin2, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 3), deliveredByMembershipID: m3Mem), .memberRelayForbidden),
              "host rejects member 3 delivering incident originated by member 2 as memberRelayForbidden")
        let (_, bOrigin99) = p4DirectIncidentBytes(origin: 99, originMem: m2Mem, seq: 98)
        check(isRejected(h.p4.receiveMSRMv2WireFrame(bOrigin99, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 99), deliveredByMembershipID: m2Mem), .untrustedSender),
              "host rejects unregistered member 99 originating/delivering incident as untrustedSender")
        check(isRejected(h.p4.receiveMSRMv2WireFrame(bOrigin2, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m3Mem), .membershipMismatch),
              "host rejects transport membership mismatch as membershipMismatch")
        let (_, bBodyWrongMem) = p4DirectIncidentBytes(origin: 2, originMem: m3Mem, seq: 12)
        check(isRejected(h.p4.receiveMSRMv2WireFrame(bBodyWrongMem, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem), .membershipMismatch),
              "host rejects incident originMembershipID mismatch as membershipMismatch")
        check(h.sink.counts().latchCalls == 0, "forged host-bound wire frames caused zero latches")

        let hm = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        hm.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3), membershipID: MatchRoomMembershipID(m3Mem),
                                 hostMembershipID: p4HostMem, attachmentID: 1)
        hm.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p4M2Mem, online: true)
        check(isRejected(hm.p4.receiveMSRMv2WireFrame(bOrigin2, receivedVia: .wifi, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem), .memberRelayForbidden),
              "member rejects peer-direct emergency wire as memberRelayForbidden")
        check(isRejected(hm.p4.receiveMSRMv2WireFrame(bOrigin2, receivedVia: .wifi, deliveredByMemberID: .host, deliveredByMembershipID: m2Mem), .membershipMismatch),
              "member rejects host transport membership mismatch")
        check(hm.sink.counts().latchCalls == 0, "forged member-bound wire frames caused zero latches")
    }

    // F. 人工复位后旧副本（含 isReconnectReplay=true）不重复执行、新事件可锁存、对端 notLatched 报告绝不解锁
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3), membershipID: MatchRoomMembershipID(m3Mem),
                                hostMembershipID: p4HostMem, attachmentID: 1)
        let (_, b1) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 101)
        let (_, b2) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 102)
        _ = h.p4.receiveMSRMv2WireFrame(b1, receivedVia: .ethernet, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        check(h.p4.performManualLocalReset(), "manual local reset returns true on latched node")
        check(!h.sink.counts().latched && h.p4.localMSRMv2SafetyReport().emergency == .notLatched, "manual reset cleared latch")
        _ = h.p4.receiveMSRMv2WireFrame(b1, receivedVia: .wifi, deliveredByMemberID: .host, deliveredByMembershipID: hostM, isReconnectReplay: false)
        _ = h.p4.receiveMSRMv2WireFrame(b1, receivedVia: .bluetooth, deliveredByMemberID: .host, deliveredByMembershipID: hostM, isReconnectReplay: true)
        check(!h.sink.counts().latched && h.sink.counts().latchCalls == 1, "old duplicate after reset never re-latches even with isReconnectReplay=true")
        _ = h.p4.receiveMSRMv2WireFrame(b2, receivedVia: .wifi, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        check(h.sink.counts().latched && h.sink.counts().latchCalls == 2, "new incident after reset latches again")

        h.p4.recordPeerMSRMv2SafetyReport(MatchRoomMultilinkProtocol.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched), for: .host)
        check(h.sink.counts().latched && h.sink.counts().clearCalls == 1, "peer notLatched SafetyReport never clears local latch")

        let rep = h.p4.localMSRMv2SafetyReport(robotConnection: .connected, robotLinkKind: .wifi)
        let msg = MatchRoomMultilinkProtocol.Message(
            direction: .memberToHost,
            key: MatchRoomMultilinkProtocol.MessageKey(roomID: room, senderID: MatchRoomMemberID(rawValue: 3), membershipID: m3Mem, attachmentID: 1, messageID: 9),
            kind: .safetyState, revision: 0, stateFingerprint: 0, body: .safetyReport(rep))
        if let d = try? MatchRoomMultilinkCodec.encode(.ordinary(msg)),
           case .success(.ordinary(let dm)) = MatchRoomMultilinkCodec.decode(d), case .safetyReport(let dr) = dm.body {
            check(dr.emergency == .latched, "local SafetyReport wire round-trip reports latched")
        } else {
            check(false, "local SafetyReport wire round-trip failed")
        }
    }

    // G. 阻塞 Port 门禁（同步与默认异步两种模式都验证：本机安全包在阻塞的网络写期间已完成）
    for mode in [MatchRoomSafetyDispatchMode.synchronousAfterLocalSafety, .asyncBackground] {
        let h = p4DirectHarness(dispatchMode: mode, gatePort: true)
        h.p4.activateHostRoom(roomID: room, membershipID: p4HostMem, attachmentID: 1)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: p4M2Mem, online: true)
        h.p4.registerPeer(memberID: MatchRoomMemberID(rawValue: 3), membershipID: p4M3Mem, online: true)
        let (_, bytes) = p4DirectIncidentBytes(origin: 2, originMem: m2Mem, seq: 500)
        let resultLock = NSLock()
        var resultBox: Result<MatchRoomIncomingEmergencyResult, MatchRoomEmergencyWireDecodeError>?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let r = h.p4.receiveMSRMv2WireFrame(bytes, receivedVia: .ethernet, deliveredByMemberID: MatchRoomMemberID(rawValue: 2), deliveredByMembershipID: m2Mem)
            resultLock.lock(); resultBox = r; resultLock.unlock()
            done.signal()
        }
        let enteredOK = h.entered?.wait(timeout: .now() + 5.0) == .success
        check(enteredOK, "blocking port test entered network enqueue (\(mode))")
        let snapWhileBlocked = h.p4.readOnlySafetySnapshot()
        check(h.sink.counts().latched && h.sink.counts().latchCalls == 1 && snapWhileBlocked.localEmergencyState == "latched"
              && !snapWhileBlocked.canEnableLocalRobot,
              "while network enqueue is blocked (\(mode)), local latch/disable/abort already complete")
        h.unblock?.signal()
        let finishedOK = done.wait(timeout: .now() + 5.0) == .success
        check(finishedOK, "network call returns after unblock without hanging (\(mode))")
        h.p4.flushTransportQueueForTest()
        resultLock.lock(); let finalR = resultBox; resultLock.unlock()
        if case .success(.appliedNew)? = finalR {} else { check(false, "blocked gate wire result expected appliedNew (\(mode))") }
        check(h.sink.counts().latchCalls == 1, "sink latched once after drain (\(mode))")
    }
}

func indP4ProdStopKeyAndGates() {
    let room = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
    let hostM = p4DirectMembership(1)
    let m2Mem = p4DirectMembership(2)
    let p4HostMem = MatchRoomMembershipID(hostM)
    let keys: [CoreBridge.StopKey] = [.space, .enter, .backspace]
    let sources: [CoreBridge.StopKeySource] = [.foreground, .global]
    let phases = ["lobbyUnassigned", "lobbyReady", "countdown", "auto", "transition", "teleop", "finished"]
    let roles = ["host", "assignedReady", "unassigned", "notReady"]

    var spaceCases = 0
    var spaceViolations = 0
    var nonSpaceCases = 0
    var nonSpaceViolations = 0

    for phase in phases {
        for role in roles {
            for source in sources {
                for textFocused in [false, true] {
                    for commandModified in [false, true] {
                        for key in keys {
                            let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
                            let isHost = role == "host"
                            if isHost {
                                h.p4.activateHostRoom(roomID: room, membershipID: p4HostMem, attachmentID: 1)
                            } else {
                                h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 2), membershipID: MatchRoomMembershipID(m2Mem),
                                                        hostMembershipID: p4HostMem, attachmentID: 1)
                            }
                            // 设置站位与 Ready（分配角色在 lobby 内分配站位）
                            let assignStation = role != "unassigned" && !(phase == "lobbyUnassigned")
                            if assignStation { h.p4.setAssignedStation(.red1) }
                            if role == "assignedReady" || role == "host" {
                                if phase != "lobbyUnassigned" { _ = h.p4.setReadyConsent(true) }
                            }
                            if phase != "lobbyUnassigned" && phase != "lobbyReady" {
                                _ = h.p4.setReadyConsent(true)
                                _ = h.p4.tryArmMatch(matchID: 7, attachmentID: 1)
                                if phase != "countdown" { _ = h.p4.markMatchRunning(matchID: 7) }
                                if phase == "finished" { h.p4.markMatchFinished(matchID: 7) }
                            }
                            // 让一半场景处于使能中，覆盖使能中/失能中两类入口
                            if phase == "teleop" || phase == "auto" { h.sink.enabledMirror = true }

                            let action = h.p4.handleStopKey(key, source: source, textFocused: textFocused, commandModified: commandModified)
                            let snap = h.p4.readOnlySafetySnapshot()
                            if key == .space {
                                spaceCases += 1
                                let bad = action != .roomGlobalEmergency || snap.localEmergencyState != "latched"
                                    || snap.canEnableLocalRobot || !h.sink.counts().latched || h.sink.enabledMirror
                                    || h.p4.localMSRMv2SafetyReport().emergency != .latched
                                if bad {
                                    spaceViolations += 1
                                    if spaceViolations <= 3 {
                                        print("    [SPACE-VIOL] phase=\(phase) role=\(role) src=\(source) tf=\(textFocused) cm=\(commandModified) action=\(String(describing: action)) state=\(snap.localEmergencyState)")
                                    }
                                }
                            } else {
                                nonSpaceCases += 1
                                // Return / Backspace 在房内绝不升级为全场急停、绝不新发 Space 锁存或急停出站
                                let bad = action == .roomGlobalEmergency || snap.localEmergencyState == "latched"
                                    || h.sink.counts().latchCalls != 0 || h.port.count() != 0
                                if bad {
                                    nonSpaceViolations += 1
                                    if nonSpaceViolations <= 3 {
                                        print("    [NON-SPACE-VIOL] key=\(key) phase=\(phase) action=\(String(describing: action)) latched=\(snap.localEmergencyState)")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    check(spaceCases == 224 && spaceViolations == 0,
          "P4 handleStopKey in-room Space 224 combinations (host/member/unassigned/notReady × lobby..finished × text/cmd/source) ALL latch locally (violations=\(spaceViolations))")
    check(nonSpaceCases == 448 && nonSpaceCases + spaceCases == 672 && nonSpaceViolations == 0,
          "P4 handleStopKey Return/Backspace 448 combinations never escalate to room emergency or latch Space estop (violations=\(nonSpaceViolations))")

    // 非房间态 Space：前台普通按键走本机独立急停且不发房间网络；空闲全局 Space 不抢别应用按键（nil）
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        let a = h.p4.handleStopKey(.space, source: .foreground, textFocused: false, commandModified: false)
        check(a == .localEstopOnly && h.sink.counts().latched && h.port.count() == 0,
              "outside-room foreground Space triggers standalone local estop without room network outbound")
    }
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        let a = h.p4.handleStopKey(.space, source: .global, textFocused: false, commandModified: false)
        check(a == nil && h.sink.counts().latchCalls == 0 && h.port.count() == 0,
              "outside-room idle global Space is ignored per baseline shortcut rule and emits nothing")
    }

    // 站位/Ready/使能门禁与远程不可清除性
    do {
        let h = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 2), membershipID: MatchRoomMembershipID(m2Mem),
                                hostMembershipID: p4HostMem, attachmentID: 1)
        check(!h.p4.canRequestReady() && !h.p4.setReadyConsent(true), "unassigned member cannot Ready")
        h.p4.setAssignedStation(.red1)
        check(h.p4.canRequestReady() && h.p4.setReadyConsent(true) && h.p4.readOnlySafetySnapshot().readyConsent,
              "assigned member can set Ready in lobby")
        h.p4.setAssignedStation(.red2)
        check(!h.p4.readOnlySafetySnapshot().readyConsent, "station change clears Ready consent")

        let latchedRes = h.p4.triggerLocalRoomEmergency()
        check(latchedRes.localLatched && h.p4.readOnlySafetySnapshot().localEmergencyState == "latched", "local trigger latches P4")
        check(!h.p4.canRequestReady() && !h.p4.setReadyConsent(true) && h.p4.evaluateLocalEnableGate() != .allow
              && !h.p4.tryArmMatch(matchID: 9, attachmentID: 1),
              "latched state blocks Ready, enable gate and match arm")

        // 各类非人工复位入口与对端报告都不得清除本机锁存
        h.p4.onLocalSafetyGateRecovered()
        h.p4.markPeerOffline(.host)
        h.p4.onHostAbortedMatch(matchID: 9)
        h.p4.onAllRoomLinksLost(reason: .roomClosed)
        h.p4.recordPeerMSRMv2SafetyReport(MatchRoomMultilinkProtocol.SafetyReport(robotConnection: .disconnected, robotLinkKind: .unknown, emergency: .notLatched), for: .host)
        check(h.p4.readOnlySafetySnapshot().localEmergencyState == "latched" && h.sink.counts().latched,
              "gate recovery, peer offline, host abort, link loss and peer report never clear existing estop latch")

        // 销毁房间保留锁存、拒绝旧 roomID 网络事件、不再具备房间急停按键语境
        h.p4.destroyRoomSession()
        check(h.p4.readOnlySafetySnapshot().localEmergencyState == "latched", "destroyRoomSession preserves local latch")
        let (_, oldB) = p4DirectIncidentBytes(room: room.rawValue, origin: 2, originMem: m2Mem, seq: 999)
        let rOld = h.p4.receiveMSRMv2WireFrame(oldB, receivedVia: .ethernet, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        if case .success(.rejected(.sessionDestroyed)) = rOld {} else { check(false, "destroyed room rejects old roomID wire as sessionDestroyed, got \(rOld)") }
        check(h.sink.counts().latchCalls == 1, "old room event after destroy executes no new latch")
        let portBeforeDestroyKey = h.port.count()
        let afterDestroyKey = h.p4.handleStopKey(.space, source: .foreground)
        check(afterDestroyKey != .roomGlobalEmergency && h.port.count() == portBeforeDestroyKey,
              "Space after room destroy no longer acts as room emergency (action=\(String(describing: afterDestroyKey)), new outbound=\(h.port.count() - portBeforeDestroyKey))")

        // 未锁存节点上 Return / 房主中止 / 失联停机本身绝不伪造急停锁存
        let h2 = p4DirectHarness(dispatchMode: .synchronousAfterLocalSafety)
        h2.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 2), membershipID: MatchRoomMembershipID(m2Mem),
                                 hostMembershipID: p4HostMem, attachmentID: 1)
        h2.p4.triggerLocalReturnDisable()
        check(!h2.sink.counts().latched && h2.p4.localMSRMv2SafetyReport().emergency == .notLatched, "Return never latches Space estop")
        h2.p4.triggerLocalAutonomousStop()
        check(!h2.sink.counts().latched, "Backspace autonomous stop never latches Space estop")
        h2.p4.onHostAbortedMatch(matchID: 1)
        check(!h2.sink.counts().latched, "host abort match never latches Space estop")
        h2.p4.onAllRoomLinksLost(reason: .heartbeatExpired)
        check(!h2.sink.counts().latched && h2.p4.readOnlySafetySnapshot().readyConsent == false,
              "room link loss never forges Space estop latch and clears Ready")
        h2.p4.onRobotReportedEmergency(active: true)
        check(!h2.sink.counts().latched, "robot-reported emergency disables without conflating Space latch")
    }
}

// MARK: - 并发人工复位竞态与真实 CoreBridge 回环

private final class P4CoreOrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    func all() -> [String] { lock.lock(); defer { lock.unlock() }; return items }
    func reset() { lock.lock(); items.removeAll(); lock.unlock() }
}

private final class P4CoreRecordingPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
    private let log: P4CoreOrderLog
    init(log: P4CoreOrderLog) { self.log = log }
    func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        log.append("port.enqueue")
    }
}

private final class P4IndLoopbackRobot: @unchecked Sendable {
    struct Sample: Equatable { var enabled: Bool; var estop: Bool }
    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    private var samplesValue: [Sample] = []
    private var latchedByDS = false
    private var responseSeq: UInt16 = 0
    private(set) var controlPort: UInt16 = 0

    var samples: [Sample] { lock.lock(); defer { lock.unlock() }; return samplesValue }

    @discardableResult
    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        guard rxSock >= 0 else { return false }
        _ = SocketCompat.setNonBlocking(rxSock)
        SocketCompat.setReuseAddress(rxSock)
        var addr = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(rxSock, &addr) == 0, let bound = SocketCompat.localAddress(rxSock),
              SocketCompat.port(of: bound) > 0 else {
            SocketCompat.closeSocket(rxSock); rxSock = -1
            return false
        }
        controlPort = SocketCompat.port(of: bound)
        txSock = SocketCompat.udpSocket()
        guard txSock >= 0 else { SocketCompat.closeSocket(rxSock); rxSock = -1; return false }
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.005); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            lock.lock()
            samplesValue.append(Sample(enabled: packet.control.enabled, estop: packet.control.estop))
            if packet.control.estop { latchedByDS = true }
            if packet.request.restartCode && !packet.control.estop { latchedByDS = false }
            let estop = latchedByDS
            responseSeq &+= 1
            let seq = responseSeq
            lock.unlock()

            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var robot = RobotStatus()
            robot.estop = estop
            robot.enabled = packet.control.enabled && !estop
            robot.mode = packet.control.mode
            w.u8(robot.raw)
            var trace = RobotTrace()
            trace.isRoboRIO = true
            trace.hasRobotCode = true
            trace.disabled = !robot.enabled
            w.u8(trace.raw)
            w.u16be(0x0C40)
            w.u8(0)
            _ = SocketCompat.sendDatagram(txSock, w.data, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock); rxSock = -1 }
        if txSock >= 0 { SocketCompat.closeSocket(txSock); txSock = -1 }
    }
}

private func p4WaitBridgeHeartbeat(_ bridge: CoreBridge, timeout: TimeInterval = 3.0, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        bridge.heartbeat()
        if cond() { return true }
        Thread.sleep(forTimeInterval: 0.015)
    }
    bridge.heartbeat()
    return cond()
}

func indP4ProdConcurrencyAndCoreBridge() {
    let room = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
    let hostM = p4DirectMembership(1)
    let m3Mem = p4DirectMembership(3)

    // 1. 并发人工复位 vs 多链路重复线缆急停 vs 本机触发：不死锁，结束后新有效事件必然锁存（锁存胜出）
    for mode in [MatchRoomSafetyDispatchMode.synchronousAfterLocalSafety, .asyncBackground] {
        let h = p4DirectHarness(dispatchMode: mode)
        h.p4.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3), membershipID: MatchRoomMembershipID(m3Mem),
                                hostMembershipID: MatchRoomMembershipID(hostM), attachmentID: 1)
        let wireList: [Data] = (UInt64(1)...UInt64(4)).map {
            p4DirectIncidentBytes(origin: 2, originMem: p4DirectMembership(2), seq: $0).1
        }
        let group = DispatchGroup()
        for t in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                for i in 0..<40 {
                    let b = wireList[(i + t) % wireList.count]
                    _ = h.p4.receiveMSRMv2WireFrame(b, receivedVia: i % 2 == 0 ? .ethernet : .wifi,
                                                   deliveredByMemberID: .host, deliveredByMembershipID: hostM)
                }
                group.leave()
            }
        }
        group.enter()
        DispatchQueue.global().async {
            for _ in 0..<6 { _ = h.p4.triggerLocalRoomEmergency() }
            group.leave()
        }
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                for _ in 0..<25 { _ = h.p4.performManualLocalReset() }
                group.leave()
            }
        }
        let waitResult = group.wait(timeout: .now() + 20.0)
        check(waitResult == .success, "concurrent reset vs emergency stress finishes without deadlock (\(mode))")
        h.p4.flushTransportQueueForTest()
        h.p4.flushTraceQueueForTest()
        let latchCallsBeforeFinal = h.sink.counts().latchCalls
        let (_, finalBytes) = p4DirectIncidentBytes(origin: 2, originMem: p4DirectMembership(2), seq: 9000)
        let rf = h.p4.receiveMSRMv2WireFrame(finalBytes, receivedVia: .ethernet, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
        if case .success(.appliedNew) = rf {} else { check(false, "fresh incident after stress must applyNew (\(mode)), got \(rf)") }
        check(h.sink.counts().latched && h.p4.readOnlySafetySnapshot().localEmergencyState == "latched"
              && h.p4.localMSRMv2SafetyReport().emergency == .latched && h.sink.counts().latchCalls == latchCallsBeforeFinal + 1,
              "after concurrent reset races a new valid incident deterministically latches local safety (\(mode), latchCalls during stress=\(latchCallsBeforeFinal))")
    }

    // 2. 真实 CoreBridge + CoreBridgeRoomSafetySink 同步顺序：本机 sendDisableNow 全部先于房间网络派发
    do {
        let log = P4CoreOrderLog()
        let bridge = CoreBridge()
        bridge.setGlobalStopState(.ready)
        bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
        bridge.heartbeat()
        bridge.setDisableSenderForTest { reason in
            let snap = bridge.currentSnapshot
            log.append("core.sendDisableNow(enabled=\(snap.control.enabled),estop=\(snap.control.estop),reason=\(reason))")
        }
        bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
        check(bridge.currentSnapshot.control.enabled, "CoreBridge sync setup robot enabled")

        let adapter = MatchRoomSafetyAdapter(sink: CoreBridgeRoomSafetySink(core: bridge),
                                             transportPort: P4CoreRecordingPort(log: log),
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
        adapter.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 2),
                                   membershipID: MatchRoomMembershipID(p4DirectMembership(2)), hostMembershipID: MatchRoomMembershipID(hostM))
        log.reset()
        let a = adapter.handleStopKey(.space, source: .global)
        let entries = log.all()
        let lastDisable = entries.lastIndex { $0.hasPrefix("core.sendDisableNow(") }
        let firstPort = entries.firstIndex(of: "port.enqueue")
        check(a == .roomGlobalEmergency && firstPort != nil && lastDisable != nil && lastDisable! < firstPort!,
              "CoreBridge + adapter local sendDisableNow completes before transportPort handoff (entries=\(entries))")
        if let lastD = lastDisable {
            check(entries[lastD].contains("enabled=false,estop=true"),
                  "last local sendDisableNow already has enabled=false and estop=true")
        }
        bridge.stop()
    }

    // 3. 真实 CoreBridge + DSClient + 独立回环 NI UDP 应答器（127.0.0.1 临时端口）：线缆控制字与 MSRM v2 50B 帧实测
    let robot = P4IndLoopbackRobot()
    guard robot.start() else {
        check(false, "independent loopback NI responder failed to bind ephemeral 127.0.0.1 port")
        return
    }
    defer { robot.stop() }

    let client = DSClient()
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = robot.controlPort
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    let bridge = CoreBridge(client: client)
    bridge.setProbeSession(true)
    _ = bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.start()
    defer { bridge.stop() }

    check(p4WaitBridgeHeartbeat(bridge, timeout: 3.0) { (try? AIJSON.decode(bridge.pollJSON()))?["commState"] == "connected" },
          "CoreBridge + DSClient connected to independent loopback NI responder")
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(p4WaitBridgeHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { $0.enabled && !$0.estop } },
          "loopback NI responder observed real enabled robot packets")

    // 3a. 默认异步模式下本机 Space 当帧同步完成 CoreBridge 急停锁存与失能，随后线缆收到失能急停控制包
    let port = P4DirectPort()
    let coreAdapter = MatchRoomSafetyAdapter(sink: CoreBridgeRoomSafetySink(core: bridge), transportPort: port,
                                             dispatchMode: .asyncBackground, synchronousTrace: true)
    coreAdapter.activateMemberRoom(roomID: room, memberID: MatchRoomMemberID(rawValue: 3),
                                   membershipID: MatchRoomMembershipID(m3Mem), hostMembershipID: MatchRoomMembershipID(hostM))
    let a1 = coreAdapter.handleStopKey(.space, source: .global)
    check(a1 == .roomGlobalEmergency && !bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop,
          "default async adapter Space synchronously sets CoreBridge estop=true and enabled=false before returning")
    check(p4WaitBridgeHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { !$0.enabled && $0.estop } },
          "loopback NI responder receives enabled=0, estop=1 control packets after Space")
    check(!robot.samples.contains { $0.enabled && $0.estop }, "loopback wire never contains illegal enabled=1 and estop=1 packet")
    check(coreAdapter.evaluateLocalEnableGate() != .allow, "SafetyGate blocks enable during latched estop")

    coreAdapter.recordPeerMSRMv2SafetyReport(MatchRoomMultilinkProtocol.SafetyReport(robotConnection: .connected, robotLinkKind: .ethernet, emergency: .notLatched), for: .host)
    check(bridge.currentSnapshot.control.estop, "peer notLatched SafetyReport does not clear CoreBridge estop")

    check(coreAdapter.performManualLocalReset(), "CoreBridge manual local reset succeeds")
    check(!bridge.currentSnapshot.control.estop && !bridge.currentSnapshot.control.enabled,
          "after manual reset CoreBridge estop cleared and robot still disabled")
    coreAdapter.flushTransportQueueForTest()

    // 3b. 真实 50 字节 MSRM v2 房主急停线缆帧经 receiveMSRMv2WireFrame 驱动 CoreBridge 安全 sink：
    // 人工复位后机器人处于已失能未锁存态，线缆帧必须把 estop 从 false 新置为 true（无需也不假设自动重新使能）
    check(!bridge.currentSnapshot.control.estop && !bridge.currentSnapshot.control.enabled, "pre-wire state disabled and estop false")
    let samplesBeforeWire = robot.samples.count
    let (_, wireBytes) = p4DirectIncidentBytes(origin: 2, originMem: p4DirectMembership(2), seq: 77)
    let rw = coreAdapter.receiveMSRMv2WireFrame(wireBytes, receivedVia: .wifi, deliveredByMemberID: .host, deliveredByMembershipID: hostM)
    if case .success(.appliedNew) = rw {
        check(!bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop,
              "50B MSRM v2 wire frame immediately latches CoreBridge estop and disables before return")
        check(p4WaitBridgeHeartbeat(bridge, timeout: 2.0) { robot.samples.dropFirst(samplesBeforeWire).contains { !$0.enabled && $0.estop } },
              "loopback NI responder receives estop wire control packets from MSRM v2 frame")
        check(!robot.samples.contains { $0.enabled && $0.estop }, "no illegal enabled=1&&estop=1 packet across entire loopback session")
    } else {
        check(false, "CoreBridge adapter rejected valid MSRM v2 host wire frame: \(rw)")
    }
    // 确保无机器人进程/连接残留：defer 中 bridge.stop() 与 robot.stop() 释放套接字与线程
}
