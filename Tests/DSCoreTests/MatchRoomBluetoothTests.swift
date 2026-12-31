import Foundation
import DSCore
import DSCoreBluetoothProtoFFI

// MARK: - 联机练习房间 · Stage P0 蓝牙协议仿真与安全边界回归测试（ADR-0030）
//
// 纯软件内存仿真、可控单调时钟、可复现随机种子，macOS / Linux / Windows 三平台逐字节同一套断言：
//   1. BT-SAR 分片重组：23B / 244B / 512B MTU × 26B / 547B / 563B / 1024B 帧，以及全部畸形与超时 fail-closed；
//   2. 6 码派生 UUIDv5（RFC 4122 向量 + 前导零 + 方向 A/B 隔离）与 RoomMeta 严校验及零凭据泄漏；
//   3. 1 房主 + 5 成员满员（6 台 DS）双拓扑完整闭环、严格单播防泄漏、慢对端背压隔离、全工况 fail-closed 且先于写回调。

private final class BluetoothSimClock: MatchRoomClock, @unchecked Sendable {
    var time: TimeInterval = 100
    func now() -> TimeInterval { time }
}

private func btBigEndianBytes(_ value: UInt64) -> [UInt8] {
    [
        UInt8((value >> 56) & 0xFF), UInt8((value >> 48) & 0xFF),
        UInt8((value >> 40) & 0xFF), UInt8((value >> 32) & 0xFF),
        UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
    ]
}

private func btLittleEndianBytes(_ value: UInt64) -> [UInt8] {
    Array(btBigEndianBytes(value).reversed())
}

private func btDataContainsSubsequence(_ haystack: Data, _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let bytes = [UInt8](haystack)
    for start in 0...(bytes.count - needle.count) {
        var matched = true
        for offset in 0..<needle.count where bytes[start + offset] != needle[offset] {
            matched = false
            break
        }
        if matched { return true }
    }
    return false
}

/// 构造满员 6 人全 32B 上限名的合法快照（.running 态 = 547B，.finished 态的 .joined = 563B）。
private func btMakeMaxSizedFrames() -> (heartbeat26: (MatchRoomMessage, Data),
                                        snapshot547: (MatchRoomMessage, Data),
                                        joined563: (MatchRoomMessage, Data),
                                        limit1024: Data) {
    let roomID = MatchRoomID(rawValue: 0x1122_3344_5566_7788)
    let code = MatchRoomCode("000123")!
    let stations = AllianceStation.allCases
    var members: [MatchRoomMemberInfo] = []
    var participants: [MatchRoomParticipant] = []
    for index in 0..<6 {
        let id = MatchRoomMemberID(rawValue: UInt32(index + 1))
        let name = String(repeating: Character(UnicodeScalar(65 + index)!), count: MatchRoomText.maxNameBytes)
        members.append(MatchRoomMemberInfo(id: id, name: name, station: stations[index],
                                           isHost: index == 0, isReady: false,
                                           editGrants: index == 0 ? [] : [.auto, .teleop],
                                           isConnected: true))
        participants.append(MatchRoomParticipant(id: id, name: name, station: stations[index]))
    }
    let match = MatchRoomMatch(id: MatchRoomMatchID(rawValue: 7), startAtMs: 90_000, participants: participants)
    let schedule = MatchRoomSchedule(autoSeconds: 15, transitionSeconds: 3, teleopSeconds: 135)

    let hbMsg: MatchRoomMessage = .command(.heartbeat(roomID: roomID, memberID: MatchRoomMemberID(rawValue: 2)))
    let hbData = (try? MatchRoomFrame.encode(hbMsg)) ?? Data()

    let runningSnapshot = MatchRoomSnapshot(roomCode: code, state: .running(match), schedule: schedule, members: members)
    let finishedSnapshot = MatchRoomSnapshot(roomCode: code, state: .finished(match, endReason: .completed),
                                             schedule: schedule, members: members)
    let snapHeader = MatchRoomEventHeader(roomID: roomID, revision: 42, hostNowMs: 85_000, audience: .broadcast)
    let runningSnapData = (try? MatchRoomFrame.encode(.event(.snapshot(header: snapHeader, value: runningSnapshot)))) ?? Data()
    check(runningSnapData.count == 546, "full 6-member running snapshot is 546B (got \(runningSnapData.count))")
    let snapMsg: MatchRoomMessage = .event(.snapshot(header: snapHeader, value: finishedSnapshot))
    let snapData = (try? MatchRoomFrame.encode(snapMsg)) ?? Data()

    let joinedHeader = MatchRoomEventHeader(roomID: roomID, revision: 43, hostNowMs: 245_000, audience: .sender)
    let joinedMsg: MatchRoomMessage = .event(.joined(header: joinedHeader,
                                                     memberID: MatchRoomMemberID(rawValue: 6),
                                                     resumeToken: MatchRoomResumeToken(rawValue: 0xDEAD_BEEF_CAFE_BABE),
                                                     requestID: 9,
                                                     snapshot: finishedSnapshot))
    let joinedData = (try? MatchRoomFrame.encode(joinedMsg)) ?? Data()

    // 精确 1024B 上限合法格式 MSRM 帧头（magic="MSRM", version=1, declared=1010, payload=1010B, trailer=4B）
    var maxFrame = Data(capacity: MatchRoomProtocol.maxFrameSize)
    maxFrame.append(contentsOf: Array("MSRM".utf8))
    maxFrame.append(MatchRoomProtocol.version)
    maxFrame.append(1) // event kind
    maxFrame.append(2) // snapshot type
    maxFrame.append(0) // reserved = 0
    let maxPayload = UInt16(MatchRoomProtocol.maxPayloadSize) // 1010
    maxFrame.append(UInt8(maxPayload >> 8))
    maxFrame.append(UInt8(maxPayload & 0xFF))
    for i in 0..<MatchRoomProtocol.maxPayloadSize {
        maxFrame.append(UInt8((i * 37 + 11) & 0xFF))
    }
    maxFrame.append(contentsOf: [0x12, 0x34, 0x56, 0x78]) // 4B 尾部占位（BT-SAR 按长度重组合法 1024B 帧）

    return ((hbMsg, hbData), (snapMsg, snapData), (joinedMsg, joinedData), maxFrame)
}

// MARK: 1. BT-SAR 分片与重组（正常往返）

func matchRoomBluetoothSARRoundTripTests() {
    // MTU 构造边界
    check(MatchRoomBluetoothMTU(attMTU: 22) == nil, "ATT MTU below 23B is rejected")
    check(MatchRoomBluetoothMTU(writePayloadLimit: 19) == nil, "write payload below 20B is rejected")
    check(MatchRoomBluetoothMTU(writePayloadLimit: 513) == nil, "write payload above 512B is rejected")
    check(MatchRoomBluetoothMTU(attMTU: 23) == .minimumDegraded, "ATT MTU 23B maps to 20B payload / 16B chunk")
    check(MatchRoomBluetoothMTU(attMTU: 247) == .typicalDLE, "ATT MTU 247B maps to 244B DLE payload")
    check(MatchRoomBluetoothMTU(attMTU: 517) == .maxSafeWrite, "ATT MTU 517B maps to 512B max safe write")
    check(MatchRoomBluetoothMTU(attMTU: 1024) == .maxSafeWrite, "ATT MTU > 517B clamps to GATT 512B attribute limit")

    let samples = btMakeMaxSizedFrames()
    check(samples.heartbeat26.1.count == 26, "heartbeat frame is exactly 26B (got \(samples.heartbeat26.1.count))")
    check(samples.snapshot547.1.count == 547, "full 6-member finished snapshot is 547B (got \(samples.snapshot547.1.count))")
    check(samples.joined563.1.count == 563, "full 6-member finished .joined is 563B (got \(samples.joined563.1.count))")
    check(samples.limit1024.count == 1024, "protocol max frame sample is 1024B")

    let mtus: [(String, MatchRoomBluetoothMTU, [Int])] = [
        ("23B-degraded", .minimumDegraded, [2, 35, 36, 64]), // ceil(26/16)=2, ceil(547/16)=35, ceil(563/16)=36, ceil(1024/16)=64
        ("244B-DLE", .typicalDLE, [1, 3, 3, 5]),              // ceil(26/240)=1, ceil(547/240)=3, ceil(563/240)=3, ceil(1024/240)=5
        ("512B-maxSafe", .maxSafeWrite, [1, 2, 2, 3]),        // ceil(26/508)=1, ceil(547/508)=2, ceil(563/508)=2, ceil(1024/508)=3
    ]

    for (mtuLabel, mtu, expectedCounts) in mtus {
        var fragmenter = MatchRoomBluetoothFragmenter()
        var reassembler = MatchRoomBluetoothReassembler()
        let cases: [(String, Data, MatchRoomMessage?, Int)] = [
            ("26B-heartbeat", samples.heartbeat26.1, samples.heartbeat26.0, expectedCounts[0]),
            ("547B-snapshot", samples.snapshot547.1, samples.snapshot547.0, expectedCounts[1]),
            ("563B-joined", samples.joined563.1, samples.joined563.0, expectedCounts[2]),
            ("1024B-limit", samples.limit1024, nil, expectedCounts[3]),
        ]
        var now: TimeInterval = 1.0
        for (caseLabel, rawFrame, expectedMsg, expectedFrags) in cases {
            guard case .success(let frags) = fragmenter.fragment(rawFrame, mtu: mtu) else {
                check(false, "\(mtuLabel) \(caseLabel) fragmented cleanly")
                continue
            }
            check(frags.count == expectedFrags,
                  "\(mtuLabel) \(caseLabel) splits into \(expectedFrags) fragments (got \(frags.count))")
            check(frags.allSatisfy { $0.count <= mtu.writePayloadLimit && $0.count > MatchRoomBluetoothSAR.headerSize },
                  "\(mtuLabel) \(caseLabel) every fragment respects write payload limit \(mtu.writePayloadLimit)B")

            var reassembled: Data?
            for (idx, frag) in frags.enumerated() {
                now += 0.01
                switch reassembler.receive(frag, at: now) {
                case .success(.incomplete):
                    check(idx < frags.count - 1, "\(mtuLabel) \(caseLabel) intermediate frag \(idx) is incomplete")
                case .success(.frame(let output)):
                    check(idx == frags.count - 1, "\(mtuLabel) \(caseLabel) completes on final frag \(idx)")
                    reassembled = output
                case .failure(let error):
                    check(false, "\(mtuLabel) \(caseLabel) unexpected SAR failure: \(error)")
                }
            }
            check(reassembled == rawFrame, "\(mtuLabel) \(caseLabel) round-trips byte-for-byte")
            check(!reassembler.isMidFrame && reassembler.bytesBuffered == 0,
                  "\(mtuLabel) \(caseLabel) leaves clean reassembler state")
            if let expectedMsg, let reassembled {
                check(MatchRoomFrame.decode(reassembled) == .success(expectedMsg),
                      "\(mtuLabel) \(caseLabel) decodes via MatchRoomFrame.decode identically")
            }
        }
    }

    // msgSeq 254 -> 255 -> 0 -> 1 正常回绕无误报
    var wrapFragmenter = MatchRoomBluetoothFragmenter(initialSequence: 254)
    var wrapReassembler = MatchRoomBluetoothReassembler(expectedInitialSequence: 254)
    for step in 0..<4 {
        guard case .success(let frags) = wrapFragmenter.fragment(samples.heartbeat26.1, mtu: .typicalDLE),
              frags.count == 1 else {
            check(false, "wrap step \(step) fragmented")
            continue
        }
        let expectedSeq = UInt8((254 + step) & 0xFF)
        check(frags[0][1] == expectedSeq, "wrap step \(step) carries msgSeq \(expectedSeq)")
        check(wrapReassembler.receive(frags[0], at: TimeInterval(step)) == .success(.frame(samples.heartbeat26.1)),
              "wrap step \(step) reassembles across 255->0 boundary")
    }

    // 分片器拒收空帧与超 1024B 帧
    var rejectFrag = MatchRoomBluetoothFragmenter()
    check(rejectFrag.fragment(Data(), mtu: .typicalDLE) == .failure(.emptyFrame), "empty frame rejected")
    check(rejectFrag.fragment(Data(repeating: 0xAA, count: 1025), mtu: .maxSafeWrite) == .failure(.frameTooLarge(1025)),
          "1025B frame rejected by fragmenter")
}

// MARK: 2. BT-SAR 畸形与攻击输入 fail-closed 拒收

func matchRoomBluetoothSARMalformedFailClosedTests() {
    let samples = btMakeMaxSizedFrames()
    var fragMaker = MatchRoomBluetoothFragmenter()
    guard case .success(let hbFrags23) = fragMaker.fragment(samples.heartbeat26.1, mtu: .minimumDegraded),
          hbFrags23.count == 2,
          case .success(let snapFrags244) = fragMaker.fragment(samples.snapshot547.1, mtu: .typicalDLE),
          snapFrags244.count == 3 else {
        check(false, "prepare valid multi-fragment samples")
        return
    }

    func expectPoisoned(_ label: String,
                        _ feed: (inout MatchRoomBluetoothReassembler) -> Result<MatchRoomBluetoothReassembler.Step, MatchRoomBluetoothSARError>,
                        matching predicate: (MatchRoomBluetoothSARError) -> Bool) {
        var reassembler = MatchRoomBluetoothReassembler(timeout: 5)
        let result = feed(&reassembler)
        if case .failure(let error) = result {
            check(predicate(error), "\(label): got \(error)")
        } else {
            check(false, "\(label): expected failure, got \(result)")
        }
        check(reassembler.isPoisoned && !reassembler.isMidFrame && reassembler.bytesBuffered == 0,
              "\(label): reassembler is poisoned and buffer cleared")
        // 已经 poisoned 后即使来合法单分片也必须持续拒收
        var cleanFrag = MatchRoomBluetoothFragmenter()
        if case .success(let legit) = cleanFrag.fragment(samples.heartbeat26.1, mtu: .typicalDLE) {
            check(reassembler.receive(legit[0], at: 100) == .failure(.streamPoisoned),
                  "\(label): subsequent valid fragment rejected while poisoned")
        }
    }

    // 1. 截断分片（无载荷 / 长度 < 5）
    expectPoisoned("truncated 0B", { $0.receive(Data(), at: 1) }) { $0 == .truncatedFragment }
    expectPoisoned("truncated 4B header-only", { $0.receive(Data([0x03, 0, 0, 1]), at: 1) }) { $0 == .truncatedFragment }

    // 2. 保留位非 0
    var badReserved = snapFrags244[0]
    badReserved[0] |= 0x04
    expectPoisoned("reserved bit 2 set", { $0.receive(badReserved, at: 1) }) {
        if case .reservedBitsSet = $0 { return true }; return false
    }
    var badReservedHigh = snapFrags244[0]
    badReservedHigh[0] |= 0x80
    expectPoisoned("reserved bit 7 set", { $0.receive(badReservedHigh, at: 1) }) {
        if case .reservedBitsSet = $0 { return true }; return false
    }

    // 3. total == 0 或 > 64
    var zeroTotal = snapFrags244[0]
    zeroTotal[3] = 0
    expectPoisoned("total == 0", { $0.receive(zeroTotal, at: 1) }) { $0 == .invalidTotal(0) }
    var hugeTotal = snapFrags244[0]
    hugeTotal[3] = 65
    expectPoisoned("total == 65 (> 64)", { $0.receive(hugeTotal, at: 1) }) { $0 == .invalidTotal(65) }

    // 4. fragIdx >= total
    var idxEqTotal = snapFrags244[0]
    idxEqTotal[2] = 3; idxEqTotal[3] = 3
    expectPoisoned("fragIdx == total", { $0.receive(idxEqTotal, at: 1) }) {
        $0 == .invalidFragmentIndex(index: 3, total: 3)
    }

    // 5. 缺 START / 缺 END / 非首片带 START / 非末片带 END
    var missingStart = snapFrags244[0]
    missingStart[0] = 0x00
    expectPoisoned("first frag missing START", { $0.receive(missingStart, at: 1) }) {
        if case .invalidFlags(expectedStart: true, expectedEnd: false, actual: 0x00) = $0 { return true }; return false
    }
    var missingEnd = snapFrags244[2]
    missingEnd[0] = 0x00
    expectPoisoned("final frag missing END", { r in
        _ = r.receive(snapFrags244[0], at: 1)
        _ = r.receive(snapFrags244[1], at: 1.01)
        return r.receive(missingEnd, at: 1.02)
    }) {
        if case .invalidFlags(expectedStart: false, expectedEnd: true, actual: 0x00) = $0 { return true }; return false
    }
    var midWithStart = snapFrags244[1]
    midWithStart[0] = MatchRoomBluetoothSAR.startFlag
    expectPoisoned("middle frag carrying START", { r in
        _ = r.receive(snapFrags244[0], at: 1)
        return r.receive(midWithStart, at: 1.01)
    }) {
        if case .invalidFlags(expectedStart: false, expectedEnd: false, actual: MatchRoomBluetoothSAR.startFlag) = $0 { return true }
        return false
    }
    var firstWithEnd = snapFrags244[0]
    firstWithEnd[0] = MatchRoomBluetoothSAR.startFlag | MatchRoomBluetoothSAR.endFlag
    expectPoisoned("multi-frag first carrying END", { $0.receive(firstWithEnd, at: 1) }) {
        if case .invalidFlags(expectedStart: true, expectedEnd: false, actual: 0x03) = $0 { return true }; return false
    }

    // 6. 乱序与漏片
    expectPoisoned("out-of-order starts at frag 1", { $0.receive(snapFrags244[1], at: 1) }) {
        $0 == .unexpectedFragmentOrder(expected: 0, actual: 1)
    }
    expectPoisoned("dropped middle frag (0 -> 2)", { r in
        _ = r.receive(snapFrags244[0], at: 1)
        return r.receive(snapFrags244[2], at: 1.01)
    }) {
        $0 == .unexpectedFragmentOrder(expected: 1, actual: 2)
    }
    expectPoisoned("duplicate frag 0 during reassembly", { r in
        _ = r.receive(snapFrags244[0], at: 1)
        return r.receive(snapFrags244[0], at: 1.01)
    }) {
        $0 == .unexpectedFragmentOrder(expected: 1, actual: 0)
    }

    // 7. msgSeq 跳变（半帧中途跳变 & 跨帧跳变）
    var jumpedMid = snapFrags244[1]
    jumpedMid[1] &+= 1
    expectPoisoned("mid-frame msgSeq jump", { r in
        _ = r.receive(snapFrags244[0], at: 1)
        return r.receive(jumpedMid, at: 1.01)
    }) {
        if case .sequenceMismatch = $0 { return true }; return false
    }
    expectPoisoned("inter-frame msgSeq skip", { r in
        var f = MatchRoomBluetoothFragmenter(initialSequence: 10)
        guard case .success(let first) = f.fragment(samples.heartbeat26.1, mtu: .typicalDLE),
              case .success(_) = f.fragment(samples.heartbeat26.1, mtu: .typicalDLE), // 丢掉 seq=11
              case .success(let third) = f.fragment(samples.heartbeat26.1, mtu: .typicalDLE) else {
            return .failure(.emptyFrame)
        }
        _ = r.receive(first[0], at: 1)
        return r.receive(third[0], at: 1.1)
    }) {
        $0 == .sequenceMismatch(expected: 11, actual: 12)
    }

    // 8. 首片魔数 / 版本 / 声明长度越界
    var badMagic = hbFrags23[0]
    badMagic[4] = 0x58 // 'X' != 'M'
    expectPoisoned("bad magic in first fragment", { $0.receive(badMagic, at: 1) }) {
        $0 == .notARoomFrame(byte: 0)
    }
    var badVersion = hbFrags23[0]
    badVersion[8] = 2 // MSRM version = 2
    expectPoisoned("unsupported MSRM version in first fragment", { $0.receive(badVersion, at: 1) }) {
        $0 == .unsupportedVersion(2)
    }
    var oversizedDeclared = hbFrags23[0]
    // header[8..9] 在分片中的偏移是 4 + 8 = 12, 13；写入 declared = 1011 (0x03F3)
    oversizedDeclared[12] = 0x03
    oversizedDeclared[13] = 0xF3
    expectPoisoned("oversized declared payload 1011 in first fragment", { $0.receive(oversizedDeclared, at: 1) }) {
        $0 == .oversizedDeclaredPayload(1011)
    }

    // 9. 累积超 1024B 与结束总长与声明不符
    expectPoisoned("accumulated bytes exceed 1024B", { r in
        // 构造 3 片 × 400B = 1200B（头声明 payload = 1010，前两片合法，第 3 片超 1024）
        var f0 = Data([MatchRoomBluetoothSAR.startFlag, 0, 0, 3])
        f0.append(samples.limit1024.prefix(400))
        var f1 = Data([0, 0, 1, 3])
        f1.append(samples.limit1024.dropFirst(400).prefix(400))
        var f2 = Data([MatchRoomBluetoothSAR.endFlag, 0, 2, 3])
        f2.append(Data(repeating: 0x55, count: 400))
        _ = r.receive(f0, at: 1)
        _ = r.receive(f1, at: 1.01)
        return r.receive(f2, at: 1.02)
    }) {
        $0 == .reassemblyLimitExceeded(1200)
    }
    expectPoisoned("END shorter than declared frame length", { r in
        // 首片声明完整 26B，但直接标为单片 END 且只有 16B
        var shortEnd = hbFrags23[0]
        shortEnd[0] = MatchRoomBluetoothSAR.startFlag | MatchRoomBluetoothSAR.endFlag
        shortEnd[3] = 1
        return r.receive(shortEnd, at: 1)
    }) {
        $0 == .declaredLengthMismatch(expected: 26, actual: 16)
    }

    // 10. 半帧超 5s 自动超时丢弃并报链路损坏
    var timeoutReassembler = MatchRoomBluetoothReassembler(timeout: 5)
    check(timeoutReassembler.receive(snapFrags244[0], at: 10.0) == .success(.incomplete), "half-frame buffered at t=10")
    check(timeoutReassembler.isMidFrame && timeoutReassembler.bytesBuffered == 240, "mid-frame buffer tracks 240B")
    check(timeoutReassembler.checkTimeout(at: 14.99) == nil, "not timed out before 5s")
    check(timeoutReassembler.checkTimeout(at: 15.0) == .reassemblyTimedOut, "times out at exact 5s boundary")
    check(timeoutReassembler.isPoisoned && !timeoutReassembler.isMidFrame && timeoutReassembler.bytesBuffered == 0,
          "timeout drops half-frame and poisons reassembler")
    check(timeoutReassembler.receive(snapFrags244[1], at: 15.01) == .failure(.streamPoisoned),
          "late fragment after timeout is rejected")

    // 晚到分片直接触发 receive 时的 5s 超时判定
    expectPoisoned("late fragment arrives after 5s timeout", { r in
        _ = r.receive(snapFrags244[0], at: 20.0)
        return r.receive(snapFrags244[1], at: 25.0)
    }) { $0 == .reassemblyTimedOut }
}

// MARK: 3. 6 码派生 UUIDv5 与 RoomMeta 发现

func matchRoomBluetoothDiscoveryUUIDAndMetaTests() {
    // RFC 4122 标准 UUIDv5 向量校验（与 Python uuid.uuid5 核对）
    let dnsNamespace = MatchRoomBluetoothUUID(uuidString: "6ba7b810-9dad-11d1-80b4-00c04fd430c8")!
    check(MatchRoomBluetoothUUID.v5(namespace: dnsNamespace, name: "www.widgets.com").uuidString
          == "21f7f8de-8051-5b89-8680-0195ef798b6a",
          "RFC 4122 UUIDv5 vector www.widgets.com matches")
    check(MatchRoomBluetoothUUID.v5(namespace: dnsNamespace, name: "python.org").uuidString
          == "886313e1-3b8a-5372-9b90-0c9aee199e5d",
          "RFC 4122 UUIDv5 vector python.org matches")

    // 固定命名空间与 6 位房间码（含前导零）确定性向量校验
    let codeLeadingZero = MatchRoomCode("000123")!
    let codeAllZero = MatchRoomCode("000000")!
    let codeRegular = MatchRoomCode("123456")!
    let uuidA000123 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeLeadingZero, topology: .hostPeripheral)
    let uuidB000123 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeLeadingZero, topology: .hostCentral)
    let uuidA000000 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeAllZero, topology: .hostPeripheral)
    let uuidB000000 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeAllZero, topology: .hostCentral)
    let uuidA123456 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeRegular, topology: .hostPeripheral)
    let uuidB123456 = MatchRoomBluetoothDiscovery.serviceUUID(for: codeRegular, topology: .hostCentral)

    check(uuidA000123.uuidString == "467848c2-dd42-5f58-85de-272d459be0a8",
          "direction A UUIDv5 for 000123 matches golden vector (got \(uuidA000123.uuidString))")
    check(uuidB000123.uuidString == "62f03fd8-efd6-524f-8fd0-b07be0ebba21",
          "direction B UUIDv5 for 000123 matches golden vector (got \(uuidB000123.uuidString))")
    check(uuidA000000.uuidString == "3ca00935-d9c1-5e08-913a-c9c89d313b79",
          "direction A UUIDv5 for 000000 matches golden vector")
    check(uuidB000000.uuidString == "52f81ef2-156f-567f-beb6-4d6dc772177e",
          "direction B UUIDv5 for 000000 matches golden vector")
    check(uuidA123456.uuidString == "ccb3d945-295d-5303-a18d-d1adf0d1dbbd",
          "direction A UUIDv5 for 123456 matches golden vector")
    check(uuidB123456.uuidString == "cad581cf-ea51-5f51-a2c2-4b0a5eb04e1f",
          "direction B UUIDv5 for 123456 matches golden vector")

    // 方向 A 与方向 B 独立前缀互不碰撞，前导零保留不丢失
    var seenUUIDs: Set<MatchRoomBluetoothUUID> = []
    for raw in ["000000", "000001", "000123", "001230", "012300", "123000", "123456", "999999"] {
        let code = MatchRoomCode(raw)!
        let a = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: .hostPeripheral)
        let b = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: .hostCentral)
        check(a != b, "direction A and B UUIDs differ for \(raw)")
        check((a.bytes[6] & 0xF0) == 0x50 && (a.bytes[8] & 0xC0) == 0x80, "direction A UUID sets RFC 4122 v5 & variant")
        check((b.bytes[6] & 0xF0) == 0x50 && (b.bytes[8] & 0xC0) == 0x80, "direction B UUID sets RFC 4122 v5 & variant")
        check(seenUUIDs.insert(a).inserted, "direction A UUID unique for \(raw)")
        check(seenUUIDs.insert(b).inserted, "direction B UUID unique for \(raw)")
    }

    // Legacy 31B 广播 AD 编码往返与长度约束
    let adA = MatchRoomBluetoothDiscovery.encodeLegacyAdvertisement(serviceUUID: uuidA000123)
    check(adA.count == 21 && adA.count <= MatchRoomBluetoothDiscovery.legacyAdvertisementMaxBytes,
          "Legacy AD payload is exactly 21B <= 31B (got \(adA.count))")
    check(MatchRoomBluetoothDiscovery.decodeLegacyAdvertisementServiceUUID(adA) == uuidA000123,
          "Legacy AD little-endian 128-bit Service UUID round-trips identically")
    check(MatchRoomBluetoothDiscovery.decodeLegacyAdvertisementServiceUUID(Data(repeating: 0, count: 32)) == nil,
          "AD payload > 31B is rejected")
    check(MatchRoomBluetoothDiscovery.decodeLegacyAdvertisementServiceUUID(Data([0x11, 0x07, 0x01, 0x02])) == nil,
          "truncated AD structure is rejected")

    // RoomMeta 正常编解码（方向 A / 方向 B / 32B 上限名 / 中文名）
    for (topology, name) in [
        (MatchRoomBluetoothTopology.hostPeripheral, "Host A"),
        (MatchRoomBluetoothTopology.hostCentral, "队员测试"),
        (MatchRoomBluetoothTopology.hostPeripheral, String(repeating: "H", count: 32)),
    ] {
        let meta = MatchRoomBluetoothMeta(topology: topology, displayName: name)
        guard let encoded = try? meta.encode() else {
            check(false, "RoomMeta encode succeeds for \(name)")
            continue
        }
        check(encoded.count == 3 + name.utf8.count && encoded.count <= MatchRoomBluetoothMeta.maxEncodedSize,
              "RoomMeta encoded size matches 3 + UTF-8 length <= 35B")
        check(MatchRoomBluetoothMeta.decode(encoded) == .success(meta),
              "RoomMeta round-trips for topology=\(topology) name=\(name)")
    }

    // RoomMeta 编码拒收非法名与未知版本
    check((try? MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: "").encode()) == nil,
          "RoomMeta rejects empty name on encode")
    check((try? MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: String(repeating: "A", count: 33)).encode()) == nil,
          "RoomMeta rejects >32B name on encode")
    check((try? MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: "Host", version: 2).encode()) == nil,
          "RoomMeta rejects unsupported version on encode")

    // RoomMeta 解码严格拒收所有畸形输入
    check(MatchRoomBluetoothMeta.decode(Data()) == .failure(.truncated), "empty RoomMeta truncated")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0])) == .failure(.truncated), "2B RoomMeta truncated")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 5, 0x41, 0x42])) == .failure(.truncated),
          "body shorter than nameLen rejected as truncated")
    check(MatchRoomBluetoothMeta.decode(Data([2, 0, 1, 0x41])) == .failure(.unsupportedVersion(2)),
          "unknown RoomMeta version rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0x02, 1, 0x41])) == .failure(.reservedFlagsSet(0x02)),
          "RoomMeta reserved flags bit rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 0])) == .failure(.invalidNameLength(0)),
          "RoomMeta nameLen 0 rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 33] + [UInt8](repeating: 0x41, count: 33))) == .failure(.tooLarge(36)),
          "RoomMeta > 35B rejected as tooLarge")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 33, 0x41])) == .failure(.invalidNameLength(33)),
          "RoomMeta declared nameLen 33 rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 2, 0x41, 0x42, 0x43])) == .failure(.trailingBytes),
          "RoomMeta trailing bytes rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 2, 0xFF, 0xFE])) == .failure(.invalidUTF8),
          "RoomMeta invalid UTF-8 rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 3, 0x20, 0x41, 0x20])) == .failure(.invalidDisplayName),
          "RoomMeta leading/trailing spaces rejected")
    check(MatchRoomBluetoothMeta.decode(Data([1, 0, 3, 0x41, 0x0A, 0x42])) == .failure(.invalidDisplayName),
          "RoomMeta newline control character rejected")

    // 字节级零泄漏断言：发现载荷（广播 AD + RoomMeta）绝不含 resumeToken、roomID 或明文房间码
    let fakeToken: UInt64 = 0xCAFE_BABE_1234_5678
    let fakeRoomID: UInt64 = 0x8765_4321_FEDC_BA98
    let metaBytes = (try? MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: "Host Alpha").encode()) ?? Data()
    for payload in [adA, metaBytes] {
        check(!btDataContainsSubsequence(payload, btBigEndianBytes(fakeToken)), "discovery payload omits BE resumeToken")
        check(!btDataContainsSubsequence(payload, btLittleEndianBytes(fakeToken)), "discovery payload omits LE resumeToken")
        check(!btDataContainsSubsequence(payload, btBigEndianBytes(fakeRoomID)), "discovery payload omits BE roomID")
        check(!btDataContainsSubsequence(payload, btLittleEndianBytes(fakeRoomID)), "discovery payload omits LE roomID")
        check(!btDataContainsSubsequence(payload, Array("000123".utf8)), "discovery payload omits plaintext roomCode")
    }
}

/// 异步建链驱动替身：`openLink` 只返回受理结果，连接/断链回调由测试显式驱动（模拟 macOS / Windows #551 异步建链）。
private final class AsyncOpenMockDriver: MatchRoomBluetoothDriver {
    let topology: MatchRoomBluetoothTopology
    var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    var canActivelyDisconnectPeer: Bool
    var openLinkResult = true
    var openedPeers: [MatchRoomBluetoothPeerID] = []
    var openAttempts: [MatchRoomBluetoothPeerID] = []
    var closedPeers: [MatchRoomBluetoothPeerID] = []
    var writtenFragments: [(Data, MatchRoomBluetoothPeerID)] = []
    var advertisingActive = false
    var scanningActive = false

    init(topology: MatchRoomBluetoothTopology, canActivelyDisconnectPeer: Bool = true) {
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
    }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        advertisingActive = true
        return adapterState == .poweredOn
    }
    func stopAdvertising() { advertisingActive = false }
    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        scanningActive = true
        return adapterState == .poweredOn
    }
    func stopScanning() { scanningActive = false }
    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        openAttempts.append(peer)
        guard openLinkResult else { return false }
        openedPeers.append(peer)
        return true
    }
    func closeLink(_ peer: MatchRoomBluetoothPeerID) { closedPeers.append(peer) }
    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        writtenFragments.append((fragment, peer))
        return .accepted
    }
    func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU { .typicalDLE }
}

// MARK: 4. 仿真测试夹具（支持方向 A 与方向 B）

private final class BluetoothSimRig {
    final class MemberNode {
        let key: String
        let peerID: MatchRoomBluetoothPeerID
        let driver: MatchRoomBluetoothSimulatedDriver
        let engine: MatchRoomBluetoothClientEngine
        var outputs: [MatchRoomOutput] = []
        var events: [MatchRoomBluetoothEngineEvent] = []
        var timeline: [String] = []

        init(key: String, peerID: MatchRoomBluetoothPeerID, topology: MatchRoomBluetoothTopology,
             seed: UInt64, clock: BluetoothSimClock, timings: MatchRoomTimings, limits: MatchRoomBluetoothLimits) {
            self.key = key
            self.peerID = peerID
            self.driver = MatchRoomBluetoothSimulatedDriver(peerID: peerID, topology: topology)
            self.engine = MatchRoomBluetoothClientEngine(
                driver: driver,
                random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
                clock: clock,
                timings: timings,
                limits: limits
            )
            driver.attach(client: engine)
            engine.onOutput = { [weak self] batch in
                self?.outputs += batch
                for item in batch {
                    if case .disableAndAbort(let reason, _) = item {
                        self?.timeline.append("disableAndAbort:\(reason)")
                    } else if case .local(let ev) = item {
                        self?.timeline.append("local:\(ev)")
                    }
                }
            }
            engine.onEvent = { [weak self] event in
                self?.events.append(event)
            }
            driver.onDriverAction = { [weak self] action in
                self?.timeline.append("driver:\(action)")
            }
        }
    }

    let clock = BluetoothSimClock()
    let bus: MatchRoomBluetoothSimulatedBus
    let topology: MatchRoomBluetoothTopology
    let timings: MatchRoomTimings
    let limits: MatchRoomBluetoothLimits
    let hostPeerID = MatchRoomBluetoothPeerID(rawValue: 1)
    let hostDriver: MatchRoomBluetoothSimulatedDriver
    let hostEngine: MatchRoomBluetoothHostEngine
    var hostOutputs: [MatchRoomOutput] = []
    var hostEvents: [MatchRoomBluetoothEngineEvent] = []
    var hostTimeline: [String] = []
    var members: [MemberNode] = []

    init(topology: MatchRoomBluetoothTopology,
         seed: UInt64 = 0xA030_0001,
         timings: MatchRoomTimings = MatchRoomTimings(heartbeatInterval: 1, armingInterval: 0.2,
                                                      memberTimeout: 5, hostTimeout: 5,
                                                      roomLostTimeout: 30, reservationRetention: 120,
                                                      startLead: 2, startTolerance: 0.5, joinTimeout: 5),
         limits: MatchRoomBluetoothLimits = MatchRoomBluetoothLimits(),
         hostCanActivelyDisconnect: Bool? = nil,
         defaultMTU: MatchRoomBluetoothMTU = .typicalDLE) {
        self.topology = topology
        self.timings = timings
        self.limits = limits
        self.bus = MatchRoomBluetoothSimulatedBus(clock: clock, seed: seed, defaultMTU: defaultMTU)
        self.hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: hostPeerID,
                                                            topology: topology,
                                                            canActivelyDisconnectPeer: hostCanActivelyDisconnect)
        self.hostEngine = MatchRoomBluetoothHostEngine(
            driver: hostDriver,
            random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed ^ 0x55AA)),
            clock: clock,
            timings: timings,
            limits: limits
        )
        hostDriver.attach(host: hostEngine)
        hostEngine.onOutput = { [weak self] batch in
            self?.hostOutputs += batch
            for item in batch {
                if case .disableAndAbort(let reason, _) = item {
                    self?.hostTimeline.append("disableAndAbort:\(reason)")
                } else if case .local(let ev) = item {
                    self?.hostTimeline.append("local:\(ev)")
                }
            }
        }
        hostEngine.onEvent = { [weak self] event in
            self?.hostEvents.append(event)
        }
        hostDriver.onDriverAction = { [weak self] action in
            self?.hostTimeline.append("driver:\(action)")
        }
        bus.register(hostDriver)
    }

    @discardableResult
    func addMember(_ key: String, seed: UInt64? = nil, mtu: MatchRoomBluetoothMTU? = nil) -> MemberNode {
        let peerID = MatchRoomBluetoothPeerID(rawValue: UInt64(members.count + 2))
        let node = MemberNode(key: key, peerID: peerID, topology: topology,
                              seed: seed ?? (0x2000 + UInt64(members.count + 1)),
                              clock: clock, timings: timings, limits: limits)
        bus.register(node.driver)
        if let mtu {
            bus.setMTU(mtu, between: hostPeerID, and: peerID)
        }
        members.append(node)
        return node
    }

    func advance(_ seconds: TimeInterval, step: TimeInterval = 0.05) {
        let steps = max(1, Int((seconds / step).rounded()))
        for _ in 0..<steps {
            clock.time += step
            bus.stepAll()
        }
    }

    func discoverAndJoinAll(code: MatchRoomCode) {
        // 遵守 maxHandshaking=4 护栏：分批完成 5 名成员发现与入房
        for node in members {
            switch topology {
            case .hostPeripheral:
                _ = node.engine.startDiscovery(code: code, at: clock.now())
                bus.pump()
                let hit = node.engine.discoveredHits.first(where: { $0.roomCode == code })
                _ = node.engine.join(code: code, name: "DS \(node.key)", targetPeer: hit?.peerID, at: clock.now())
            case .hostCentral:
                _ = node.engine.join(code: code, name: "DS \(node.key)", at: clock.now())
            }
            advance(0.15)
        }
    }
}

private final class Bt602Clock: MatchRoomClock, @unchecked Sendable {
    var t: TimeInterval = 100
    func now() -> TimeInterval { t }
}

private struct Bt602LinkKey: Hashable { let a: Int; let b: Int
    init(_ x: Int, _ y: Int) { a = min(x, y); b = max(x, y) }
}

/// 忠实模拟 Windows / macOS 平台契约的平台驱动：
/// - 每个扫描会话对每个对端只上报一次发现（Windows reported / macOS metaDelivered 行为）；
/// - openLink 异步完成（延迟若干 tick 才回调 connect，不阻塞调用线程）；
/// - writeFragment 按 GATT 链路搬运真实 BT-SAR 字节到对端 driverDidReceiveFragment。
private final class Bt602Platform {
    let topology: MatchRoomBluetoothTopology
    let clock = Bt602Clock()
    var ads: [Int: (uuid: MatchRoomBluetoothUUID, meta: Data)] = [:]
    var scans: [Int: (uuid: MatchRoomBluetoothUUID, session: Int)] = [:]
    var scanSessionCounter = 0
    var reportedInSession: [Int: Set<Int>] = [:]
    var links: Set<Bt602LinkKey> = []
    var pendingOpens: [(from: Int, to: Int, dueTick: Int)] = []
    var fragQueues: [Int: [(from: Int, data: Data)]] = [:]
    var tickCount = 0
    var connectDelayTicks = 2
    var failOpenFor: Set<Int> = []
    var failOpenRemaining: [Int: Int] = [:]
    var asyncFailOnceTargets: Set<Int> = []
    var hostWrites: [(toNode: Int, data: Data)] = []

    var hostEngine: MatchRoomBluetoothHostEngine?
    var clientEngines: [Int: MatchRoomBluetoothClientEngine] = [:]
    var nodeDrivers: [Int: Bt602NodeDriver] = [:]

    init(topology: MatchRoomBluetoothTopology) { self.topology = topology }

    // 节点 0 = 房主，1...5 = 成员。host 看到的 client i 句柄 = 100+i；client 看到的 host 句柄 = 1。
    func peerHandle(on node: Int, forOther other: Int) -> UInt64 {
        other == 0 ? 1 : UInt64(100 + other)
    }
    func nodeForPeerHandle(on node: Int, handle: UInt64) -> Int? {
        if node == 0 {
            guard handle >= 101, handle <= 100 + 5 else { return nil }
            return Int(handle) - 100
        } else {
            return handle == 1 ? 0 : nil
        }
    }

    func setAd(node: Int, uuid: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        guard let data = try? meta.encode() else { return false }
        ads[node] = (uuid, data)
        return true
    }

    func requestOpen(from: Int, to: Int) -> Bool {
        if failOpenFor.contains(to) { return false }
        if let n = failOpenRemaining[to], n > 0 {
            failOpenRemaining[to] = n - 1
            return false
        }
        if links.contains(Bt602LinkKey(from, to)) { return true }
        pendingOpens.append((from, to, tickCount + connectDelayTicks))
        return true
    }

    func closeLink(from: Int, other: Int) {
        links.remove(Bt602LinkKey(from, other))
        pendingOpens.removeAll { ($0.from == from && $0.to == other) || ($0.from == other && $0.to == from) }
        // 通知对端断链（与真实平台一致）
        if other == 0 {
            hostEngine?.driverDidDisconnectPeer(MatchRoomBluetoothPeerID(rawValue: peerHandle(on: 0, forOther: from)), at: clock.now())
        } else {
            clientEngines[other]?.driverDidDisconnectLink(peer: MatchRoomBluetoothPeerID(rawValue: peerHandle(on: other, forOther: 0)), reason: .peerDisconnected, at: clock.now())
        }
    }

    func write(from: Int, targetPeer: UInt64, bytes: Data) -> MatchRoomBluetoothWriteResult {
        guard let to = nodeForPeerHandle(on: from, handle: targetPeer), links.contains(Bt602LinkKey(from, to)) else { return .unavailable }
        if from == 0 { hostWrites.append((toNode: to, data: bytes)) }
        fragQueues[to, default: []].append((from, bytes))
        return .accepted
    }

    func pump() {
        tickCount += 1
        clock.t += 0.02

        // 1. 广播 ↔ 扫描匹配：每扫描会话每个对端最多上报一次发现
        for scanner in scans.keys.sorted() {
            guard let scan = scans[scanner] else { continue }
            for advertiser in ads.keys.sorted() where advertiser != scanner {
                guard let ad = ads[advertiser], ad.uuid == scan.uuid else { continue }
                var reported = reportedInSession[scanner] ?? []
                guard !reported.contains(advertiser) else { continue }
                guard case .success(let meta) = MatchRoomBluetoothMeta.decode(ad.meta) else { continue }
                reported.insert(advertiser)
                reportedInSession[scanner] = reported
                let ph = peerHandle(on: scanner, forOther: advertiser)
                if scanner == 0 {
                    hostEngine?.driverDidDiscoverPeer(MatchRoomBluetoothPeerID(rawValue: ph), meta: meta, at: clock.now())
                } else {
                    clientEngines[scanner]?.driverDidDiscoverHost(MatchRoomBluetoothPeerID(rawValue: ph), meta: meta, at: clock.now())
                }
            }
        }

        // 2. 到期的异步建链完成
        let due = pendingOpens.filter { $0.dueTick <= tickCount }
        pendingOpens.removeAll { $0.dueTick <= tickCount }
        for op in due {
            let key = Bt602LinkKey(op.from, op.to)
            if links.contains(key) { continue }
            let targetClient = op.from == 0 ? op.to : op.from
            if asyncFailOnceTargets.remove(targetClient) != nil {
                if op.from == 0 {
                    hostEngine?.driverDidDisconnectPeer(MatchRoomBluetoothPeerID(rawValue: UInt64(100 + targetClient)), at: clock.now())
                } else {
                    clientEngines[op.from]?.driverDidDisconnectLink(peer: MatchRoomBluetoothPeerID(rawValue: 1), reason: .peerDisconnected, at: clock.now())
                }
                continue
            }
            links.insert(key)
            let hPeer = peerHandle(on: 0, forOther: op.from == 0 ? op.to : op.from)
            let cNode = op.from == 0 ? op.to : op.from
            hostEngine?.driverDidConnectPeer(MatchRoomBluetoothPeerID(rawValue: hPeer), at: clock.now())
            clientEngines[cNode]?.driverDidConnectLink(MatchRoomBluetoothPeerID(rawValue: 1), at: clock.now())
        }

        // 3. 投递链路分片
        for node in fragQueues.keys.sorted() {
            let items = fragQueues[node] ?? []
            fragQueues[node] = []
            for item in items {
                guard links.contains(Bt602LinkKey(node, item.from)) else { continue }
                if node == 0 {
                    hostEngine?.driverDidReceiveFragment(item.data, from: MatchRoomBluetoothPeerID(rawValue: peerHandle(on: 0, forOther: item.from)), at: clock.now())
                } else {
                    clientEngines[node]?.driverDidReceiveFragment(item.data, from: MatchRoomBluetoothPeerID(rawValue: 1), at: clock.now())
                }
            }
        }

        // 4. 推进引擎 step
        hostEngine?.step(at: clock.now())
        for i in 1...5 { clientEngines[i]?.step(at: clock.now()) }
    }
}

private final class Bt602NodeDriver: MatchRoomBluetoothDriver {
    let platform: Bt602Platform
    let node: Int
    let topology: MatchRoomBluetoothTopology
    var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    var canActivelyDisconnectPeer: Bool
    var openedPeers: [MatchRoomBluetoothPeerID] = []
    var closedPeers: [MatchRoomBluetoothPeerID] = []

    init(platform: Bt602Platform, node: Int, topology: MatchRoomBluetoothTopology, canActivelyDisconnectPeer: Bool) {
        self.platform = platform
        self.node = node
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
    }
    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        platform.setAd(node: node, uuid: serviceUUID, meta: meta)
    }
    func stopAdvertising() { platform.ads.removeValue(forKey: node) }
    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        platform.scanSessionCounter += 1
        platform.scans[node] = (serviceUUID, platform.scanSessionCounter)
        platform.reportedInSession[node] = []
        return true
    }
    func stopScanning() { platform.scans.removeValue(forKey: node) }
    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        openedPeers.append(peer)
        guard let other = platform.nodeForPeerHandle(on: node, handle: peer.rawValue) else { return false }
        return platform.requestOpen(from: node, to: other)
    }
    func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        closedPeers.append(peer)
        if let other = platform.nodeForPeerHandle(on: node, handle: peer.rawValue) {
            platform.closeLink(from: node, other: other)
        }
    }
    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        platform.write(from: node, targetPeer: peer.rawValue, bytes: fragment)
    }
    func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU { .typicalDLE }
}

private func bt602RunConcurrentSim(topo: MatchRoomBluetoothTopology, failOpensForFirstTargets: Bool = false) -> (Bool, String) {
    let plat = Bt602Platform(topology: topo)
    let hDrv = Bt602NodeDriver(platform: plat, node: 0, topology: topo, canActivelyDisconnectPeer: topo == .hostCentral)
    let h = MatchRoomBluetoothHostEngine(driver: hDrv, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 602)), clock: plat.clock)
    plat.hostEngine = h
    plat.nodeDrivers[0] = hDrv
    final class EvBuf { var evs: [MatchRoomBluetoothEngineEvent] = [] }
    let ebuf = EvBuf()
    h.onEvent = { ebuf.evs.append($0) }
    _ = h.createRoom(name: "H602", at: plat.clock.now())
    guard let code = h.host.roomCode else { return (false, "no room code") }

    var drivers: [Bt602NodeDriver] = []
    for i in 1...5 {
        let d = Bt602NodeDriver(platform: plat, node: i, topology: topo, canActivelyDisconnectPeer: true)
        let c = MatchRoomBluetoothClientEngine(driver: d, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: UInt64(1000 + i))), clock: plat.clock)
        plat.clientEngines[i] = c
        plat.nodeDrivers[i] = d
        drivers.append(d)
    }
    // 全员同一时刻并发入房（方向 A 先开扫 → 发现后同一时刻 join；方向 B 同一时刻广播 join）
    let t0 = plat.clock.now()
    if topo == .hostPeripheral {
        for i in 1...5 { _ = plat.clientEngines[i]!.startDiscovery(code: code, at: t0) }
        plat.pump() // 完成全部 5 个对端的真实发现回调（每会话只报一次）
        let hits = (1...5).map { plat.clientEngines[$0]!.discoveredHits.first(where: { $0.roomCode == code })?.peerID }
        guard hits.allSatisfy({ $0 != nil }) else { return (false, "not all 5 clients discovered host via ads") }
        for i in 1...5 {
            _ = plat.clientEngines[i]!.join(code: code, name: "M\(i)", targetPeer: hits[i - 1], at: plat.clock.now())
        }
    } else {
        for i in 1...5 { _ = plat.clientEngines[i]!.join(code: code, name: "M\(i)", at: plat.clock.now()) }
    }

    var maxUnassociated = 0
    var ticksToAllJoin: Int? = nil
    for step in 1...250 {
        plat.pump()
        let unassoc = h.activePeerIDs.filter { h.associatedMemberID(for: $0) == nil }.count
        maxUnassociated = max(maxUnassociated, unassoc)
        if ticksToAllJoin == nil, (1...5).allSatisfy({ plat.clientEngines[$0]!.client.stage == .inRoom }) {
            ticksToAllJoin = step
            break
        }
    }
    let okMembers = h.host.members.count == 6
    let allIn = (1...5).allSatisfy { plat.clientEngines[$0]!.client.stage == .inRoom }
    let noRevoke = !(0..<1).contains(99) && h.revokedPeerIDs.isEmpty
    let summary = "topo=\(topo == .hostPeripheral ? "A" : "B") members=\(h.host.members.count) allIn=\(allIn) revoked=\(h.revokedPeerIDs.count) maxUnassoc=\(maxUnassociated) ticks=\(String(describing: ticksToAllJoin))"
    bt602UnicastAudit(plat, h, topo == .hostPeripheral ? "A" : "B")
    return (okMembers && allIn && noRevoke && maxUnassociated <= h.limits.maxHandshaking, summary)
}


private func bt602UnicastAudit(_ plat: Bt602Platform, _ h: MatchRoomBluetoothHostEngine, _ label: String) {
    for i in 1...5 {
        var reasm = MatchRoomBluetoothReassembler()
        var ts = plat.clock.now()
        var joinedSeen = 0
        for w in plat.hostWrites where w.toNode == i {
            ts += 0.001
            if case .success(.frame(let frame)) = reasm.receive(w.data, at: ts),
               case .success(.event(let ev)) = MatchRoomFrame.decode(frame),
               case .joined(_, let mid, _, _, _) = ev {
                joinedSeen += 1
                check(h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: UInt64(100 + i))) == mid,
                      "#602 \(label) reassembled .joined on link \(i) belongs to that peer's own memberID")
            }
        }
        check(joinedSeen == 1, "#602 \(label) link \(i) received exactly one .joined frame (got \(joinedSeen))")
    }
}

private func bt602ConcurrentJoinChecks() {
    for topo in [MatchRoomBluetoothTopology.hostPeripheral, .hostCentral] {
        let (ok, summary) = bt602RunConcurrentSim(topo: topo)
        check(ok, "#602 5-member simultaneous discovery+handshake fills all 6 seats cleanly: \(summary)")
    }
    do {
        let rig = BluetoothSimRig(topology: .hostPeripheral, seed: 0x0602_0001)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "ConcurrentHost", at: rig.clock.now()) else {
            check(false, "#602 sim bus host created room"); return
        }
        for i in 1...5 { _ = rig.addMember("M\(i)") }
        let t0 = rig.clock.now()
        for node in rig.members { _ = node.engine.startDiscovery(code: code, at: t0) }
        rig.bus.pump()
        let hits = rig.members.map { $0.engine.discoveredHits.first(where: { $0.roomCode == code })?.peerID }
        check(hits.allSatisfy { $0 != nil }, "#602 sim bus all 5 clients discovered host via real ads")
        for (idx, node) in rig.members.enumerated() {
            _ = node.engine.join(code: code, name: "DS \(node.key)", targetPeer: hits[idx], at: t0)
        }
        rig.advance(1.0)
        check(rig.hostEngine.host.members.count == 6, "#602 sim bus direction A 6 seats filled concurrently")
        for node in rig.members {
            check(node.engine.client.stage == .inRoom, "#602 sim bus direction A \(node.key) inRoom")
        }
        check(rig.hostEngine.revokedPeerIDs.isEmpty,
              "#602 sim bus direction A no joining member software-revoked")
    }

    // A. 方向 B：5 个成员同时被发现（每会话仅 1 次发现回调），第 5 个先同步 openLink=false 一次再成功；另测异步 open_link 失败一次后重排成功。
    for mode in ["syncFailOnce", "asyncFailOnce"] {
        let plat = Bt602Platform(topology: .hostCentral)
        let hDrv = Bt602NodeDriver(platform: plat, node: 0, topology: .hostCentral, canActivelyDisconnectPeer: true)
        let h = MatchRoomBluetoothHostEngine(driver: hDrv, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 6022)), clock: plat.clock)
        plat.hostEngine = h
        _ = h.createRoom(name: "HB", at: plat.clock.now())
        let code = h.host.roomCode!
        for i in 1...5 {
            let d = Bt602NodeDriver(platform: plat, node: i, topology: .hostCentral, canActivelyDisconnectPeer: true)
            let c = MatchRoomBluetoothClientEngine(driver: d, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: UInt64(2000 + i))), clock: plat.clock)
            plat.clientEngines[i] = c
        }
        if mode == "syncFailOnce" {
            plat.failOpenRemaining[5] = 1
        } else {
            plat.asyncFailOnceTargets.insert(5)
        }
        for i in 1...5 { _ = plat.clientEngines[i]!.join(code: code, name: "M\(i)", at: plat.clock.now()) }
        var allJoinedTick: Int? = nil
        for step in 1...300 {
            plat.pump()
            if (1...5).allSatisfy({ plat.clientEngines[$0]!.client.stage == .inRoom }) { allJoinedTick = step; break }
        }
        check(allJoinedTick != nil && h.host.members.count == 6,
              "#602 dirB \(mode) of queued 5th recovers via engine queue without second discovery (tick=\(String(describing: allJoinedTick)), members=\(h.host.members.count))")
        let opened105 = hDrv.openedPeers.filter { $0.rawValue == 105 }.count
        check(opened105 == 2, "#602 dirB \(mode) peer 5 opened exactly twice (1 failure + 1 retry), got \(opened105)")
        // 字节级单播审计：对每个成员重组房主发给它的全部 BT-SAR 字节流，出现的每个 .joined memberID 都必须等于它自己的 memberID。
        for i in 1...5 {
            var reasm = MatchRoomBluetoothReassembler()
            var t = plat.clock.now()
            for w in plat.hostWrites where w.toNode == i {
                t += 0.001
                if case .success(.frame(let frame)) = reasm.receive(w.data, at: t),
                   case .success(.event(let ev)) = MatchRoomFrame.decode(frame),
                   case .joined(_, let mid, _, _, _) = ev {
                    check(plat.clientEngines[i]!.client.localMember?.id == mid,
                          "#602 \(mode) unicast .joined for peer \(i) carries its own memberID only")
                }
            }
        }
    }

    // B. 持续 openLink=false 的对端最多尝试 3 次即停止，不无限重试。
    do {
        final class CountingFailDriver: MatchRoomBluetoothDriver {
            let topology: MatchRoomBluetoothTopology = .hostCentral
            var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
            var canActivelyDisconnectPeer: Bool { true }
            var calls: [MatchRoomBluetoothPeerID] = []
            func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool { true }
            func stopAdvertising() {}
            func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool { true }
            func stopScanning() {}
            func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool { calls.append(peer); return false }
            func closeLink(_ peer: MatchRoomBluetoothPeerID) {}
            func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult { .accepted }
            func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU { .typicalDLE }
        }
        let md = MatchRoomBluetoothMeta(topology: .hostCentral, displayName: "m")
        let badPeer = MatchRoomBluetoothPeerID(rawValue: 555)
        let cd = CountingFailDriver()
        let h2 = MatchRoomBluetoothHostEngine(driver: cd, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 1)))
        _ = h2.createRoom(name: "HB3", at: 0)
        h2.driverDidDiscoverPeer(badPeer, meta: md, at: 0)
        for k in 1...40 { h2.step(at: Double(k) * 0.5) }
        check(cd.calls.filter { $0 == badPeer }.count == 3,
              "#602 persistent failing peer attempted exactly max 3 times then stopped (got \(cd.calls.count))")
    }

    // C. 方向 A：队列容量上限（超限拒入并撤销）、排队中断链剪除、暂存分片防洪上限。
    do {
        var lim = MatchRoomBluetoothLimits()
        lim.maxHandshaking = 4
        lim.maxPendingHandshakes = 6 // 小上限便于测试（>= maxHandshaking 合法）
        let drv = AsyncOpenMockDriver(topology: .hostPeripheral, canActivelyDisconnectPeer: false)
        let h = MatchRoomBluetoothHostEngine(driver: drv, random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 6024)), limits: lim)
        var ev: [MatchRoomBluetoothEngineEvent] = []
        h.onEvent = { ev.append($0) }
        _ = h.createRoom(name: "HAQ", at: 0)
        // 前 4 个占满握手槽
        for pid in 1...4 { h.driverDidConnectPeer(MatchRoomBluetoothPeerID(rawValue: UInt64(pid)), at: 0) }
        // 接下来 6 个进队列（peer 10...15），再 2 个超队列容量（peer 16、17）被 handshakingLimit 拒绝并软件撤销
        for pid in 10...15 { h.driverDidConnectPeer(MatchRoomBluetoothPeerID(rawValue: UInt64(pid)), at: 0.1) }
        let queuedEvCount = ev.filter { if case .peerQueuedForHandshake = $0 { return true }; return false }.count
        check(queuedEvCount == 6, "#602 direction A queued events respect maxPendingHandshakes=6 (got \(queuedEvCount))")
        for pid in 16...17 { h.driverDidConnectPeer(MatchRoomBluetoothPeerID(rawValue: UInt64(pid)), at: 0.2) }
        check(h.revokedPeerIDs.contains(MatchRoomBluetoothPeerID(rawValue: 16)) && h.revokedPeerIDs.contains(MatchRoomBluetoothPeerID(rawValue: 17)),
              "#602 beyond queue cap falls back to explicit handshakingLimit revoke (anti-flood)")
        for pid in 10...15 {
            check(!h.revokedPeerIDs.contains(MatchRoomBluetoothPeerID(rawValue: UInt64(pid))), "#602 queued peer \(pid) NOT software-revoked")
        }

        // 队列里的 peer 12 断链 → 被剪除；peer 13 发 65 片小分片超过 64 片上限 → sendQueueOverflow 撤销。
        h.driverDidDisconnectPeer(MatchRoomBluetoothPeerID(rawValue: 12), at: 0.3)
        for k in 0..<65 {
            h.driverDidReceiveFragment(Data([0x03, UInt8(k & 0xFF), 0, 1, 0x4D]), from: MatchRoomBluetoothPeerID(rawValue: 13), at: 0.4)
        }
        check(ev.contains(.peerDropped(MatchRoomBluetoothPeerID(rawValue: 13), .sendQueueOverflow)),
              "#602 queued peer exceeding per-peer fragment buffer cap is dropped with sendQueueOverflow")
        check(!h.revokedPeerIDs.contains(MatchRoomBluetoothPeerID(rawValue: 14)),
              "#602 other queued peers unaffected by peer 13 flood isolation")

        // 排队中的 10 和 11 也各自发来真实 joinRoom（暂存在队列里，不应提前处理）。
        for pid in [10, 11] {
            let cmd = MatchRoomCommand.joinRoom(requestID: UInt32(pid), roomCode: h.host.roomCode!, name: "M\(pid)", resumeToken: MatchRoomResumeToken(rawValue: UInt64(1000 + pid)))
            var frag = MatchRoomBluetoothFragmenter()
            if let frame = try? MatchRoomFrame.encode(.command(cmd)), case .success(let frags) = frag.fragment(frame, mtu: .typicalDLE) {
                for f in frags { h.driverDidReceiveFragment(f, from: MatchRoomBluetoothPeerID(rawValue: UInt64(pid)), at: 0.45) }
            }
        }
        check(h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: 10)) == nil
                && h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: 11)) == nil,
              "#602 queued peers joinRoom held while handshaking slots full (no bypass of maxHandshaking)")

        // 让 1、2 两个握手位完成入房（构造真实 MSRM joinRoom 经 BT-SAR 分片），槽位空出后按 FIFO 接纳并回放 10、11 的 joinRoom。
        for pid in [1, 2] {
            let cmd = MatchRoomCommand.joinRoom(requestID: UInt32(pid), roomCode: h.host.roomCode!, name: "M\(pid)", resumeToken: MatchRoomResumeToken(rawValue: UInt64(1000 + pid)))
            var frag = MatchRoomBluetoothFragmenter()
            guard let frame = try? MatchRoomFrame.encode(.command(cmd)), case .success(let frags) = frag.fragment(frame, mtu: .typicalDLE) else {
                check(false, "build joinRoom frame failed"); continue
            }
            for f in frags { h.driverDidReceiveFragment(f, from: MatchRoomBluetoothPeerID(rawValue: UInt64(pid)), at: 0.5) }
        }
        check(h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: 10)) != nil
                && h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: 11)) != nil,
              "#602 queued peers 10 and 11 admitted in FIFO order after slots freed")
        check(h.associatedMemberID(for: MatchRoomBluetoothPeerID(rawValue: 12)) == nil
                && !h.activePeerIDs.contains(MatchRoomBluetoothPeerID(rawValue: 12)),
              "#602 disconnected queued peer 12 never admitted later")
    }
}

// MARK: 5. 6 机满员（1 房主 + 5 成员）方向 A / 方向 B 完整闭环 + 可复现性

func matchRoomBluetoothSimSixNodeFullCycleTests() {
    for topology in MatchRoomBluetoothTopology.allCases {
        let label = topology == .hostPeripheral ? "DirectionA(Host=Peripheral)" : "DirectionB(Host=Central)"
        let rig = BluetoothSimRig(topology: topology, seed: 0x0030_1111)
        let createResult = rig.hostEngine.createRoom(name: "Host Main", at: rig.clock.now())
        guard case .success(let code) = createResult else {
            check(false, "\(label): host created room")
            continue
        }

        // 缩短比赛时间表便于完整跑通 Auto(2s) -> Transition(1s) -> Teleop(2s) -> Finished -> Lobby
        rig.hostEngine.setDuration(2, for: .auto, at: rig.clock.now())
        rig.hostEngine.setDuration(1, for: .transition, at: rig.clock.now())
        rig.hostEngine.setDuration(2, for: .teleop, at: rig.clock.now())

        // 混配全部三种目标 MTU（23B 最小退化 / 244B DLE / 512B 最大安全写）
        let memberMTUs: [(String, MatchRoomBluetoothMTU)] = [
            ("M1", .minimumDegraded),
            ("M2", .typicalDLE),
            ("M3", .maxSafeWrite),
            ("M4", .typicalDLE),
            ("M5", .minimumDegraded),
        ]
        for (name, mtu) in memberMTUs {
            rig.addMember(name, mtu: mtu)
        }

        rig.discoverAndJoinAll(code: code)

        check(rig.hostEngine.host.members.count == 6,
              "\(label): all 6 stations filled (got \(rig.hostEngine.host.members.count))")
        for node in rig.members {
            check(node.engine.client.stage == .inRoom, "\(label): \(node.key) joined cleanly")
            if topology == .hostPeripheral {
                check(node.engine.discoveredHits.contains { $0.roomCode == code && $0.meta.displayName == "Host Main" },
                      "\(label): \(node.key) discovered host via 6-digit code")
            }
        }
        // 验证广播抓包均 ≤ 31B 且不含房间 ID
        if let roomID = rig.hostEngine.host.roomID?.rawValue {
            check(!rig.bus.capturedAdvertisements.isEmpty, "\(label): captured BLE advertisements")
            for cap in rig.bus.capturedAdvertisements {
                check(cap.advertisementData.count == 21 && cap.advertisementData.count <= 31,
                      "\(label): advertisement fits in 31B legacy packet")
                check(!btDataContainsSubsequence(cap.advertisementData, btBigEndianBytes(roomID)),
                      "\(label): advertisement never carries roomID")
                check(!btDataContainsSubsequence(cap.roomMetaData, btBigEndianBytes(roomID)),
                      "\(label): RoomMeta never carries roomID")
            }
        }

        // 全员 Ready
        rig.hostEngine.setReady(true, at: rig.clock.now())
        for node in rig.members {
            node.engine.setReady(true, at: rig.clock.now())
        }
        rig.advance(0.4)
        check(rig.hostEngine.host.members.allSatisfy(\.isReady), "\(label): all 6 nodes Ready in lobby")

        // 同步开赛（startLead = 2s，5Hz 武装倒数）
        let fragsBeforeArming = rig.bus.capturedFragments.count
        rig.hostEngine.startMatch(at: rig.clock.now())
        rig.advance(1.0) // 倒数中段（约 5 次 5Hz 广播 × 5 成员）
        let fragsDuringArming = rig.bus.capturedFragments.count - fragsBeforeArming
        check(fragsDuringArming >= 20, "\(label): 5Hz arming broadcasts delivered across 5 members (got \(fragsDuringArming) frags)")
        for node in rig.members {
            let sawArmed = node.outputs.contains {
                if case .local(.matchArmed(MatchRoomMatchID(rawValue: 1), startIn: _)) = $0 { return true }
                return false
            }
            check(sawArmed, "\(label): \(node.key) armed for match #1")
        }

        // 跨越起跑点 -> Auto -> Transition -> Teleop -> 自然结束
        rig.advance(1.5) // t = start + ~0.5s (Auto)
        check(rig.hostOutputs.contains(.local(.matchStarted(MatchRoomMatchID(rawValue: 1)))),
              "\(label): host started match #1")
        for node in rig.members {
            check(node.outputs.contains(.local(.matchStarted(MatchRoomMatchID(rawValue: 1)))),
                  "\(label): \(node.key) started match #1")
        }

        rig.advance(2.0) // 经过 Auto(2s) 进入 Transition
        for node in rig.members {
            check(node.outputs.contains(.local(.phaseChanged(MatchRoomMatchID(rawValue: 1), .transition))),
                  "\(label): \(node.key) transitioned to Transition")
        }

        rig.advance(1.2) // 经过 Transition(1s) 进入 Teleop
        for node in rig.members {
            check(node.outputs.contains(.local(.phaseChanged(MatchRoomMatchID(rawValue: 1), .teleop))),
                  "\(label): \(node.key) transitioned to Teleop")
        }

        rig.advance(2.5) // 走完 Teleop(2s) 自然结束
        check(rig.hostOutputs.contains(.local(.matchEnded(MatchRoomMatchID(rawValue: 1), .completed))),
              "\(label): host completed match #1")
        for node in rig.members {
            check(node.outputs.contains(.local(.matchEnded(MatchRoomMatchID(rawValue: 1), .completed))),
                  "\(label): \(node.key) completed match #1")
            check(!node.outputs.contains {
                if case .disableAndAbort = $0 { return true }; return false
            }, "\(label): \(node.key) had zero unexpected safety aborts in healthy match")
        }

        // 房主回大厅，全员同步回大厅
        rig.hostEngine.returnToLobby(at: rig.clock.now())
        rig.advance(0.4)
        check(rig.hostEngine.host.state.isLobby, "\(label): host returned to lobby")
        for node in rig.members {
            check(node.engine.client.roomState?.isLobby == true, "\(label): \(node.key) sees lobby after return")
        }
    }

    // 给定种子确定性复现检验
    func runSeededFingerprint(seed: UInt64) -> (String, Int, Int) {
        let rig = BluetoothSimRig(topology: .hostPeripheral, seed: seed)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "SeedHost", at: rig.clock.now()) else {
            return ("", 0, 0)
        }
        rig.addMember("A", seed: seed &+ 1, mtu: .minimumDegraded)
        rig.addMember("B", seed: seed &+ 2, mtu: .typicalDLE)
        rig.discoverAndJoinAll(code: code)
        rig.advance(0.5)
        return (code.rawValue, rig.bus.capturedFragments.count, rig.bus.capturedFragments.reduce(0) { $0 + $1.payload.count })
    }
    let firstRun = runSeededFingerprint(seed: 0x1234_ABCD)
    let secondRun = runSeededFingerprint(seed: 0x1234_ABCD)
    check(firstRun == secondRun && firstRun.1 > 0, "seeded Bluetooth simulation is 100% deterministic (\(firstRun))")

    // #602：5 名成员同一时刻并发「发现 + 异步建链 + 真实 BT-SAR 握手」（严格每扫描会话只报一次发现，不依赖重播报）。
    bt602ConcurrentJoinChecks()
}

// MARK: 6. audience == .sender 严格单播隔离与离线丢弃

func matchRoomBluetoothSimUnicastIsolationTests() {
    for topology in MatchRoomBluetoothTopology.allCases {
        let label = topology == .hostPeripheral ? "DirectionA" : "DirectionB"
        let rig = BluetoothSimRig(topology: topology, seed: 0x0030_2222)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "HostIso", at: rig.clock.now()) else {
            check(false, "\(label): host created room")
            continue
        }
        // 先让前 4 名成员入房
        for i in 1...4 { rig.addMember("M\(i)") }
        rig.discoverAndJoinAll(code: code)

        // 再加一个旁观者（只连上或扫描，未入房）
        let bystanderPeer = MatchRoomBluetoothPeerID(rawValue: 99)
        let bystanderDriver = MatchRoomBluetoothSimulatedDriver(peerID: bystanderPeer, topology: topology)
        rig.bus.register(bystanderDriver)
        if topology == .hostPeripheral {
            _ = bystanderDriver.startScanning(serviceUUID: MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: topology))
        }

        // 第 5 名成员用已知种子生成确定 resumeToken；我们先窥探它的种子算出的第一个 nonZero resumeToken
        let targetSeed: UInt64 = 0x9999_8888_7777_6666
        let expectedToken = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: targetSeed)).resumeToken()
        let tokenBE = btBigEndianBytes(expectedToken.rawValue)
        let tokenLE = btLittleEndianBytes(expectedToken.rawValue)

        let m5 = rig.addMember("M5", seed: targetSeed)
        let fragsCountBeforeM5 = rig.bus.capturedFragments.count
        switch topology {
        case .hostPeripheral:
            _ = m5.engine.startDiscovery(code: code, at: rig.clock.now())
            rig.bus.pump()
            _ = m5.engine.join(code: code, name: "DS M5", targetPeer: rig.hostPeerID, at: rig.clock.now())
        case .hostCentral:
            _ = m5.engine.join(code: code, name: "DS M5", at: rig.clock.now())
        }
        rig.advance(0.3)

        check(m5.engine.client.stage == .inRoom, "\(label): M5 joined successfully")

        // M5 自己收到的下发字节中确实包含自己的 resumeToken（重组后包含 .joined）
        let m5ReceivedFrags = rig.bus.capturedFragments[fragsCountBeforeM5...]
            .filter { $0.recipient == m5.peerID && $0.sender == rig.hostPeerID }
        var m5Reassembler = MatchRoomBluetoothReassembler()
        var m5SawOwnToken = false
        for (idx, frag) in m5ReceivedFrags.enumerated() {
            if case .success(.frame(let frame)) = m5Reassembler.receive(frag.payload, at: TimeInterval(idx) * 0.01),
               btDataContainsSubsequence(frame, tokenBE) {
                m5SawOwnToken = true
            }
        }
        check(m5SawOwnToken, "\(label): M5 received its own .joined resumeToken over unicast")

        // 其他 4 名成员与旁观者收到的每一片原始分片以及拼合后的字节流中，0 字节出现 M5 的 resumeToken！
        let otherPeers = rig.members.prefix(4).map(\.peerID) + [bystanderPeer]
        for otherPeer in otherPeers {
            let received = rig.bus.capturedFragments[fragsCountBeforeM5...].filter { $0.recipient == otherPeer }
            var combined = Data()
            for frag in received {
                check(!btDataContainsSubsequence(frag.payload, tokenBE) && !btDataContainsSubsequence(frag.payload, tokenLE),
                      "\(label): peer \(otherPeer) raw fragment contains 0 bytes of M5 resumeToken")
                combined.append(frag.payload.dropFirst(MatchRoomBluetoothSAR.headerSize))
            }
            check(!btDataContainsSubsequence(combined, tokenBE) && !btDataContainsSubsequence(combined, tokenLE),
                  "\(label): peer \(otherPeer) combined stream contains 0 bytes of M5 resumeToken")
        }

        // 广播包与 RoomMeta 中 0 字节出现 M5 的 resumeToken 与 roomID
        let roomID = rig.hostEngine.host.roomID?.rawValue ?? 0
        for cap in rig.bus.capturedAdvertisements {
            check(!btDataContainsSubsequence(cap.advertisementData, tokenBE)
                  && !btDataContainsSubsequence(cap.roomMetaData, tokenBE)
                  && !btDataContainsSubsequence(cap.advertisementData, btBigEndianBytes(roomID))
                  && !btDataContainsSubsequence(cap.roomMetaData, btBigEndianBytes(roomID)),
                  "\(label): discovery packets never leak resumeToken or roomID")
        }

        // 单播目标已离线：直接丢弃并记 .unicastUndeliverable，绝不降级广播给其他 4 名成员
        let offlinePeer = MatchRoomBluetoothPeerID(rawValue: 777)
        let detachedToken = MatchRoomResumeToken(rawValue: 0xABCD_EF01_2345_6789)
        let fragsBeforeOffline = rig.bus.capturedFragments.count
        let undeliverableBefore = rig.hostEvents.filter { $0 == .unicastUndeliverable }.count
        // 触发一个 sender-only 的 rejected 回复（错误房间码）给已经不在连接表的 offlinePeer
        rig.hostEngine.deliverCommandFromDetachedSource(
            .joinRoom(requestID: 99, roomCode: MatchRoomCode("999999")!, name: "Ghost", resumeToken: detachedToken),
            sender: .unassociated,
            sourcePeer: offlinePeer,
            at: rig.clock.now()
        )
        let undeliverableAfter = rig.hostEvents.filter { $0 == .unicastUndeliverable }.count
        check(undeliverableAfter == undeliverableBefore + 1,
              "\(label): offline unicast target records .unicastUndeliverable")
        let leakedToOthers = rig.bus.capturedFragments[fragsBeforeOffline...].filter { $0.sender == rig.hostPeerID }
        check(leakedToOthers.isEmpty,
              "\(label): undeliverable unicast emits 0 fragments to other peers (never falls back to broadcast)")

        // 驱动写返回 .unavailable（发送瞬间链路刚失效）：同样记 .unicastUndeliverable 且绝不广播
        let failingPeer = MatchRoomBluetoothPeerID(rawValue: 778)
        rig.hostEngine.driverDidConnectPeer(failingPeer, at: rig.clock.now())
        let fragsBeforeWriteFail = rig.bus.capturedFragments.count
        let undeliverableBeforeWriteFail = rig.hostEvents.filter { $0 == .unicastUndeliverable }.count
        rig.hostEngine.deliverCommandFromDetachedSource(
            .joinRoom(requestID: 100, roomCode: MatchRoomCode("999999")!, name: "Ghost2", resumeToken: detachedToken),
            sender: .unassociated,
            sourcePeer: failingPeer,
            at: rig.clock.now()
        )
        let undeliverableAfterWriteFail = rig.hostEvents.filter { $0 == .unicastUndeliverable }.count
        check(undeliverableAfterWriteFail == undeliverableBeforeWriteFail + 1,
              "\(label): write-unavailable unicast target records .unicastUndeliverable")
        let leakedAfterWriteFail = rig.bus.capturedFragments[fragsBeforeWriteFail...].filter { $0.sender == rig.hostPeerID }
        check(leakedAfterWriteFail.isEmpty,
              "\(label): write-unavailable unicast never degrades into broadcast")
    }
}

// MARK: 7. 慢对端背压与溢出隔离

func matchRoomBluetoothSimSlowPeerIsolationTests() {
    // 场景 A：方向 A（canActivelyDisconnectPeer = false，模拟 macOS/Windows Peripheral 无法物理强踢），慢对端发送队列溢出被软件拉黑隔离
    do {
        var tightLimits = MatchRoomBluetoothLimits()
        tightLimits.sendQueueFrames = 4
        tightLimits.sendQueueBytes = 4096
        let rig = BluetoothSimRig(topology: .hostPeripheral,
                                  seed: 0x0030_3331,
                                  limits: tightLimits,
                                  hostCanActivelyDisconnect: false)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "HostSlowA", at: rig.clock.now()) else {
            check(false, "SlowA host created room")
            return
        }
        rig.hostEngine.setDuration(2, for: .auto, at: rig.clock.now())
        rig.hostEngine.setDuration(1, for: .transition, at: rig.clock.now())
        rig.hostEngine.setDuration(2, for: .teleop, at: rig.clock.now())
        for i in 1...5 { rig.addMember("M\(i)") }
        rig.discoverAndJoinAll(code: code)

        let slowNode = rig.members[4]
        // 给 M5 开启永久背压，并连续变更状态制造 > 4 帧广播
        rig.bus.setBackpressure(true, from: rig.hostPeerID, to: slowNode.peerID)
        for sec in 10...18 {
            rig.hostEngine.setDuration(sec, for: .teleop, at: rig.clock.now())
            rig.advance(0.05)
        }

        check(rig.hostEvents.contains(.peerDropped(slowNode.peerID, .sendQueueOverflow)),
              "SlowA: overflowing peer dropped with .sendQueueOverflow")
        check(rig.hostEvents.contains(.peerRevokedInSoftware(slowNode.peerID)),
              "SlowA: Peripheral without physical disconnect revokes slow peer in software")
        check(rig.hostEngine.revokedPeerIDs.contains(slowNode.peerID),
              "SlowA: revokedPeerIDs tracks software-isolated peer")

        // 被软件拉黑的对端继续写入命令必须被彻底忽略，不能污染房主状态
        let revisionBefore = rig.hostEngine.host.revision
        slowNode.engine.setReady(true, at: rig.clock.now())
        rig.advance(0.2)
        check(rig.hostEngine.host.revision == revisionBefore,
              "SlowA: software-revoked peer cannot mutate host state")

        // 其余 4 名健康成员与房主不受阻塞，照常 Ready、开赛、同步起跑
        rig.hostEngine.setDuration(2, for: .teleop, at: rig.clock.now())
        rig.hostEngine.setReady(true, at: rig.clock.now())
        for healthy in rig.members.prefix(4) {
            healthy.engine.setReady(true, at: rig.clock.now())
        }
        rig.advance(0.3)
        rig.hostEngine.startMatch(at: rig.clock.now())
        rig.advance(2.5)
        for healthy in rig.members.prefix(4) {
            check(healthy.outputs.contains(.local(.matchStarted(MatchRoomMatchID(rawValue: 1)))),
                  "SlowA: healthy \(healthy.key) started match unaffected by overflowing M5")
        }
    }

    // 场景 B：方向 B（canActivelyDisconnectPeer = true），队首滞留超 sendStallTimeout (2s) 被摘牌断开，其余 4 成员健康运行
    do {
        var stallLimits = MatchRoomBluetoothLimits()
        stallLimits.sendStallTimeout = 2.0
        let rig = BluetoothSimRig(topology: .hostCentral,
                                  seed: 0x0030_3332,
                                  limits: stallLimits,
                                  hostCanActivelyDisconnect: true)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "HostStallB", at: rig.clock.now()) else {
            check(false, "StallB host created room")
            return
        }
        for i in 1...5 { rig.addMember("M\(i)") }
        rig.discoverAndJoinAll(code: code)

        let stalledNode = rig.members[3]
        rig.bus.setBackpressure(true, from: rig.hostPeerID, to: stalledNode.peerID)
        // 只推 1 帧，不超过队列长度上限，但一直卡住超过 2s 触发队首滞留超时
        rig.hostEngine.setDuration(25, for: .auto, at: rig.clock.now())
        rig.advance(2.2)

        check(rig.hostEvents.contains(.peerDropped(stalledNode.peerID, .sendStalled)),
              "StallB: stalled peer dropped with .sendStalled after 2s")
        check(!rig.hostEngine.activePeerIDs.contains(stalledNode.peerID),
              "StallB: stalled peer removed from activePeerIDs")
        for healthy in [rig.members[0], rig.members[1], rig.members[2], rig.members[4]] {
            check(healthy.engine.client.stage == .inRoom && healthy.engine.client.snapshot?.schedule.autoSeconds == 25,
                  "StallB: healthy \(healthy.key) received updated schedule uninterrupted")
        }
    }

    // 场景 C：短暂 OS 反压恢复后 BT-SAR 剩余分片无损续传
    do {
        let rig = BluetoothSimRig(topology: .hostPeripheral, seed: 0x0030_3333, defaultMTU: .minimumDegraded)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "HostRecover", at: rig.clock.now()) else {
            check(false, "Recover host created room")
            return
        }
        let m1 = rig.addMember("M1", mtu: .minimumDegraded)
        rig.discoverAndJoinAll(code: code)
        rig.bus.setBackpressure(true, from: rig.hostPeerID, to: m1.peerID)
        rig.hostEngine.setDuration(44, for: .teleop, at: rig.clock.now())
        rig.advance(0.5) // 仍在 2s 滞留门限内
        check(m1.engine.client.snapshot?.schedule.teleopSeconds != 44, "Recover: frame held while backpressured")
        rig.bus.setBackpressure(false, from: rig.hostPeerID, to: m1.peerID)
        rig.advance(0.3)
        check(m1.engine.client.stage == .inRoom && m1.engine.client.snapshot?.schedule.teleopSeconds == 44,
              "Recover: fragmented snapshot resumes and delivers intact once OS write readiness returns")
    }
}

// MARK: 8. 红线 3 全工况 fail-closed 与安全优先交付顺序

func matchRoomBluetoothSimFailClosedSafetyTests() {
    /// 辅助：搭一间 1 房主 + 1 成员正在比赛运行中（running, match #1）的仿真环境。
    func runningMatchRig(topology: MatchRoomBluetoothTopology = .hostPeripheral,
                         seed: UInt64) -> (BluetoothSimRig, BluetoothSimRig.MemberNode, MatchRoomCode) {
        let rig = BluetoothSimRig(topology: topology, seed: seed)
        guard case .success(let code) = rig.hostEngine.createRoom(name: "SafeHost", at: rig.clock.now()) else {
            fatalError("setup failed")
        }
        rig.hostEngine.setDuration(2, for: .auto, at: rig.clock.now())
        rig.hostEngine.setDuration(1, for: .transition, at: rig.clock.now())
        rig.hostEngine.setDuration(40, for: .teleop, at: rig.clock.now())
        let m1 = rig.addMember("M1")
        rig.discoverAndJoinAll(code: code)
        rig.hostEngine.setReady(true, at: rig.clock.now())
        m1.engine.setReady(true, at: rig.clock.now())
        rig.advance(0.3)
        rig.hostEngine.startMatch(at: rig.clock.now())
        rig.advance(2.3) // 已进入 Auto 运行态
        m1.outputs.removeAll()
        m1.timeline.removeAll()
        rig.hostOutputs.removeAll()
        rig.hostTimeline.removeAll()
        return (rig, m1, code)
    }

    // 1. 空闲态蓝牙关闭与授权撤销必须明确拒收建房、发现、入房
    do {
        let rig = BluetoothSimRig(topology: .hostPeripheral, seed: 0x0030_4401)
        let m1 = rig.addMember("M1")
        let dummyCode = MatchRoomCode("000123")!

        rig.bus.setAdapterState(.poweredOff, for: rig.hostPeerID)
        rig.bus.setAdapterState(.poweredOff, for: m1.peerID)
        check(rig.hostEngine.createRoom(name: "H") == .failure(.bluetoothPoweredOff),
              "idle createRoom rejected when Bluetooth poweredOff")
        check(m1.engine.startDiscovery(code: dummyCode) == .failure(.bluetoothPoweredOff),
              "idle discovery rejected when Bluetooth poweredOff")
        if case .failure(.bluetoothPoweredOff) = m1.engine.join(code: dummyCode, name: "M", targetPeer: rig.hostPeerID) {
            check(true, "idle join rejected when Bluetooth poweredOff")
        } else {
            check(false, "idle join rejected when Bluetooth poweredOff")
        }

        rig.bus.setAdapterState(.unauthorized, for: rig.hostPeerID)
        rig.bus.setAdapterState(.unauthorized, for: m1.peerID)
        check(rig.hostEngine.createRoom(name: "H") == .failure(.bluetoothUnauthorized),
              "idle createRoom rejected when Bluetooth unauthorized")
        check(m1.engine.startDiscovery(code: dummyCode) == .failure(.bluetoothUnauthorized),
              "idle discovery rejected when Bluetooth unauthorized")
        if case .failure(.bluetoothUnauthorized) = m1.engine.join(code: dummyCode, name: "M", targetPeer: rig.hostPeerID) {
            check(true, "idle join rejected when Bluetooth unauthorized")
        } else {
            check(false, "idle join rejected when Bluetooth unauthorized")
        }
    }

    // 2. 无线硬断链：立即产出 .disableAndAbort(.hostLost)，先于任何驱动动作；3s 内重连清 Ready 且不补入进行中局次
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4402)
        check(m1.engine.client.isParticipating, "hardDisconnect precondition: M1 participating in match #1")
        let originalStation = m1.engine.client.localMember?.station

        rig.bus.hardDisconnect(between: rig.hostPeerID, and: m1.peerID)
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "hardDisconnect immediately emits .disableAndAbort(.hostLost)")
        let abortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let firstDriverIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:") })
        check(abortIdx != nil && (firstDriverIdx == nil || abortIdx! < firstDriverIdx!),
              "hardDisconnect delivers .disableAndAbort before any driver callback (timeline=\(m1.timeline))")
        check(m1.engine.client.stage == .hostLost && !m1.engine.client.isParticipating,
              "hardDisconnect clears local active match")

        // 3 秒后（远小于 30s roomLostTimeout）链路恢复：重连成功、保留站位、清 Ready、绝不补入进行中局次
        rig.advance(3.0)
        check(m1.engine.attemptReconnect(at: rig.clock.now()), "reconnect within 30s initiates openLink")
        rig.advance(0.4)
        check(m1.engine.client.stage == .inRoom, "reconnected cleanly within 30s")
        check(m1.outputs.contains(.local(.reattached)), "emitted .reattached after reconnect")
        check(m1.engine.client.localMember?.station == originalStation, "station preserved across reconnect")
        check(m1.engine.client.isReady == false, "Ready is cleared after reconnect")
        check(m1.engine.client.isParticipating == false, "reconnected member is NOT auto-inserted into running match")
    }

    // 3. 赛中蓝牙关闭（poweredOff）：成员与房主均立即产出 .disableAndAbort 且严格先于任何写 / 断链 / 停广播回调
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4403)
        // 成员侧关闭蓝牙
        rig.bus.setAdapterState(.poweredOff, for: m1.peerID)
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "member poweredOff emits .disableAndAbort(.hostLost) immediately")
        let mAbortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let mDriverIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:") })
        check(mAbortIdx != nil && (mDriverIdx == nil || mAbortIdx! < mDriverIdx!),
              "member poweredOff delivers .disableAndAbort before driver close/stop callbacks (timeline=\(m1.timeline))")
        check(m1.engine.isReconnectSuspended, "member suspends reconnect while Bluetooth poweredOff")
        check(!m1.engine.attemptReconnect(at: rig.clock.now()), "reconnect blocked while Bluetooth poweredOff")

        // 房主侧关闭蓝牙（赛中从紧：房主立刻停机且先于驱动清理）
        rig.bus.setAdapterState(.poweredOff, for: rig.hostPeerID)
        check(rig.hostOutputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "host poweredOff during match emits .disableAndAbort(.hostLost) immediately")
        let hAbortIdx = rig.hostTimeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let hDriverIdx = rig.hostTimeline.firstIndex(where: { $0.hasPrefix("driver:") })
        check(hAbortIdx != nil && (hDriverIdx == nil || hAbortIdx! < hDriverIdx!),
              "host poweredOff delivers .disableAndAbort before driver stop/close callbacks (timeline=\(rig.hostTimeline))")
    }

    // 4. 赛中 TCC 授权撤销（unauthorized）：立即 .disableAndAbort 先于断链回调，销毁会话且恢复后绝不自动重连
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostCentral, seed: 0x0030_4404)
        rig.bus.setAdapterState(.unauthorized, for: m1.peerID)
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "member unauthorized emits .disableAndAbort(.hostLost) immediately")
        let abortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let driverIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:") })
        check(abortIdx != nil && (driverIdx == nil || abortIdx! < driverIdx!),
              "member unauthorized delivers .disableAndAbort before driver close/stop callbacks")
        check(m1.engine.isSessionDestroyed, "unauthorized destroys Bluetooth session")

        // 即使权限稍后恢复 poweredOn，已销毁会话绝不自动重连
        rig.bus.setAdapterState(.poweredOn, for: m1.peerID)
        check(!m1.engine.attemptReconnect(at: rig.clock.now()),
              "destroyed session refuses automatic reconnect even after poweredOn returns")

        // 房主赛中授权撤销：立即停机并销毁房间会话
        let (rigH, _, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4405)
        rigH.bus.setAdapterState(.unauthorized, for: rigH.hostPeerID)
        check(rigH.hostOutputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "host unauthorized during match emits .disableAndAbort(.hostLost)")
        check(!rigH.hostEngine.host.isHosting, "host unauthorized closes hosting session")
        let hAbortIdx = rigH.hostTimeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let hDriverIdx = rigH.hostTimeline.firstIndex(where: { $0.hasPrefix("driver:") })
        check(hAbortIdx != nil && (hDriverIdx == nil || hAbortIdx! < hDriverIdx!),
              "host unauthorized delivers .disableAndAbort before driver cleanup")
    }

    // 5. 房主静默失联（5s hostTimeout 兜底）：静默丢包不断链，到 5s 立即 .disableAndAbort 且先于 closeLink / 不抢写心跳
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4406)
        rig.bus.setSilentDrop(true, from: rig.hostPeerID, to: m1.peerID)
        // 清空时间线以便仅检查 5s 失联触发那一拍的交付顺序
        rig.advance(4.8)
        check(m1.engine.client.stage == .inRoom, "still inRoom right before 5s hostTimeout")
        m1.timeline.removeAll()
        rig.advance(0.4) // 跨过 5s hostTimeout
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "silent host triggers .disableAndAbort(.hostLost) at 5s hostTimeout")
        let abortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let closeIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:closeLink") })
        check(abortIdx != nil && closeIdx != nil && abortIdx! < closeIdx!,
              "hostTimeout delivers .disableAndAbort before closing silent link (timeline=\(m1.timeline))")
    }

    // 6. 重连超 30s（roomLostTimeout）：超期彻底退房，第 31s 恢复蓝牙与链路绝不重连、绝不发 rejoinRoom
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4407)
        rig.bus.setAdapterState(.poweredOff, for: m1.peerID)
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "30s timeout test: immediate .disableAndAbort on disconnect")
        // 推进 30.2s 超过 roomLostTimeout (30s)
        rig.advance(30.2, step: 0.2)
        check(m1.outputs.contains(.local(.roomEnded(.hostLost))),
              "exceeding 30s roomLostTimeout ends room with .hostLost")
        check(m1.engine.client.stage == .entry, "client returns to .entry after 30s timeout")

        // 第 31s 恢复蓝牙，尝试重连或强制建链都必须被拒且绝不发出任何字节
        let fragsBeforeLate = rig.bus.capturedFragments.count
        rig.bus.setAdapterState(.poweredOn, for: m1.peerID)
        check(!m1.engine.attemptReconnect(at: rig.clock.now()), "attemptReconnect returns false after 30s expiry")
        rig.advance(0.5)
        let lateClientFrags = rig.bus.capturedFragments[fragsBeforeLate...].filter { $0.sender == m1.peerID }
        check(lateClientFrags.isEmpty, "zero rejoin fragments sent after 30s roomLostTimeout")
    }

    // 7. 赛中主动离房（leave）与损坏 BT-SAR 分片：.disableAndAbort 严格先于阻塞写回调与断链
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4408)
        // 成员出站通道处于背压阻塞，主动 leave() 必须先交付 .disableAndAbort(.leftRoom)，再尝试写 leaveRoom 与断链
        rig.bus.setBackpressure(true, from: m1.peerID, to: rig.hostPeerID)
        m1.engine.leave(at: rig.clock.now())
        check(m1.outputs.contains(.disableAndAbort(.leftRoom, matchID: MatchRoomMatchID(rawValue: 1))),
              "leave during match emits .disableAndAbort(.leftRoom)")
        let abortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let writeIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:writeFragment") })
        let closeIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:closeLink") })
        check(abortIdx != nil && writeIdx != nil && closeIdx != nil && abortIdx! < writeIdx! && abortIdx! < closeIdx!,
              "leave delivers .disableAndAbort strictly before writeFragment and closeLink (timeline=\(m1.timeline))")

        // 赛中收到畸形 BT-SAR 分片：立即 .disableAndAbort(.hostLost) 先于 closeLink
        let (rigCorrupt, mCorrupt, _) = runningMatchRig(topology: .hostPeripheral, seed: 0x0030_4409)
        let badFragment = Data([0xFC, 0x00, 0x00, 0x01, 0x4D, 0x53, 0x52, 0x4D])
        mCorrupt.engine.driverDidReceiveFragment(badFragment, from: rigCorrupt.hostPeerID, at: rigCorrupt.clock.now())
        check(mCorrupt.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "corrupted BT-SAR fragment during match triggers immediate .disableAndAbort(.hostLost)")
        let cAbortIdx = mCorrupt.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let cCloseIdx = mCorrupt.timeline.firstIndex(where: { $0.hasPrefix("driver:closeLink") })
        check(cAbortIdx != nil && cCloseIdx != nil && cAbortIdx! < cCloseIdx!,
              "corrupted BT-SAR delivers .disableAndAbort before closeLink (timeline=\(mCorrupt.timeline))")
    }

    // 8. 成员端阻塞写队列滞留超时（sendStalled）与方向 B 期内断链重连清 Ready 不补入
    do {
        let (rig, m1, _) = runningMatchRig(topology: .hostCentral, seed: 0x0030_4410)
        // 给成员→房主方向施加永久背压，等心跳入队并卡住超过 sendStallTimeout (2s)
        rig.bus.setBackpressure(true, from: m1.peerID, to: rig.hostPeerID)
        rig.advance(1.1) // 触发至少 1 帧心跳入队并停在 backpressure
        m1.timeline.removeAll()
        rig.advance(2.2) // 跨过 sendStallTimeout (2s)
        check(m1.outputs.contains(.disableAndAbort(.hostLost, matchID: MatchRoomMatchID(rawValue: 1))),
              "member outbound sendStalled during match triggers immediate .disableAndAbort(.hostLost)")
        let sAbortIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("disableAndAbort:") })
        let sCloseIdx = m1.timeline.firstIndex(where: { $0.hasPrefix("driver:closeLink") })
        check(sAbortIdx != nil && sCloseIdx != nil && sAbortIdx! < sCloseIdx!,
              "member sendStalled delivers .disableAndAbort strictly before closeLink (timeline=\(m1.timeline))")

        // 解除背压并让方向 B 成员重新广播、房主扫描拉入（30s 内）
        rig.bus.setBackpressure(false, from: m1.peerID, to: rig.hostPeerID)
        rig.advance(0.5)
        check(m1.engine.attemptReconnect(at: rig.clock.now()), "Direction B reconnect restarts member advertising")
        rig.advance(0.5)
        check(m1.engine.client.stage == .inRoom && m1.outputs.contains(.local(.reattached)),
              "Direction B member reattaches within 30s")
        check(!m1.engine.client.isReady && !m1.engine.client.isParticipating,
              "Direction B reattached member has Ready cleared and does not join active match")
    }

    // 9. #594：方向 A 异步建链尚未连上就收到断链/建链失败 → 立即清 pendingJoin、明确报入房失败，
    //    且迟到的 PeerConnected 绝不续接陈旧 pendingJoin。
    do {
        let drv = AsyncOpenMockDriver(topology: .hostPeripheral)
        let eng = MatchRoomBluetoothClientEngine(
            driver: drv,
            random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 0x594))
        )
        var out: [MatchRoomOutput] = []
        var ev: [MatchRoomBluetoothEngineEvent] = []
        eng.onOutput = { out.append(contentsOf: $0) }
        eng.onEvent = { ev.append($0) }
        let code = MatchRoomCode("654321")!
        let hostPeer = MatchRoomBluetoothPeerID(rawValue: 501)

        let firstJoinAccepted: Bool = { if case .success = eng.join(code: code, name: "Member A", targetPeer: hostPeer, at: 10) { return true }; return false }()
        check(firstJoinAccepted
                && drv.openedPeers == [hostPeer] && eng.connectedPeerID == nil,
              "#594 precondition: openLink accepted asynchronously, link not yet connected")
        eng.driverDidDisconnectLink(peer: hostPeer, reason: .peerDisconnected, at: 10.1)
        check(eng.client.stage == .entry
                && out.contains { if case .local(.joinFailed) = $0 { return true }; return false },
              "#594 failed-to-connect disconnect produces explicit joinFailed output and stays at entry")
        check(ev.contains { if case .linkDown = $0 { return true }; return false },
              "#594 failed-to-connect disconnect emits linkDown diagnostic event")

        out.removeAll()
        ev.removeAll()
        eng.driverDidConnectLink(hostPeer, at: 10.5)
        check(eng.client.stage == .entry && out.isEmpty && drv.closedPeers.contains(hostPeer),
              "#594 late PeerConnected after failed open is closed and never resumes stale pendingJoin")

        // 其他对端的断链与连接都不能误清/误用本次 pendingJoin；目标对端随后连上仍可正常入房。
        let drv2 = AsyncOpenMockDriver(topology: .hostPeripheral)
        let eng2 = MatchRoomBluetoothClientEngine(driver: drv2)
        var out2: [MatchRoomOutput] = []
        eng2.onOutput = { out2.append(contentsOf: $0) }
        let otherPeer = MatchRoomBluetoothPeerID(rawValue: 999)
        _ = eng2.join(code: code, name: "Member A", targetPeer: hostPeer, at: 30)
        eng2.driverDidDisconnectLink(peer: otherPeer, reason: .peerDisconnected, at: 30.1)
        eng2.driverDidConnectLink(otherPeer, at: 30.2)
        check(out2.isEmpty && eng2.client.stage == .entry && drv2.closedPeers.contains(otherPeer),
              "#594 disconnect/connect from a different peer neither clears pendingJoin nor consumes it")
        eng2.driverDidConnectLink(hostPeer, at: 30.3)
        check(eng2.client.stage == .joining && eng2.connectedPeerID == hostPeer,
              "#594 target peer can still connect normally after unrelated peer callbacks")

        // 已连上健康链路时，别的链路迟到的断链不能误杀当前链路。
        eng2.driverDidDisconnectLink(peer: otherPeer, reason: .peerDisconnected, at: 30.4)
        check(eng2.connectedPeerID == hostPeer, "#594 stale disconnect for other peer never drops current connected link")

        // 同步 openLink 返回 false 的旧路径仍然报 linkOpenFailed 且不残留状态。
        let syncDrv = AsyncOpenMockDriver(topology: .hostPeripheral)
        syncDrv.openLinkResult = false
        let syncEng = MatchRoomBluetoothClientEngine(driver: syncDrv)
        let syncFailedLinkOpen: Bool = { if case .failure(.linkOpenFailed) = syncEng.join(code: code, name: "M", targetPeer: hostPeer, at: 20) { return true }; return false }()
        check(syncFailedLinkOpen
                && syncEng.client.stage == .entry,
              "#594 synchronous openLink=false still returns linkOpenFailed cleanly")
    }
}

// MARK: 9. Stage P1 原型 C ABI（DSCoreBluetoothProtoFFI）跨平台回归

private var q602Events: [String] = []

private final class ProtoFFICrossWire {
    var hostHandle: OpaquePointer?
    var clientHandle: OpaquePointer?
    var advertisedUUID: String?
    var advertisedMeta: Data?
    var hostOutputs: [String] = []
    var clientOutputs: [String] = []
    var hostEvents: [String] = []
    var clientEvents: [String] = []
    var hostToClientQueue: [(UInt64, Data)] = []
    var clientToHostQueue: [(UInt64, Data)] = []
    var linked = false
    var mtu: Int32 = 244

    func pump() {
        for _ in 0..<64 {
            var moved = false
            while !clientToHostQueue.isEmpty {
                moved = true
                let (peer, frag) = clientToHostQueue.removeFirst()
                if linked, let h = hostHandle {
                    frag.withUnsafeBytes { raw in
                        _ = mds_ble_host_on_fragment(h, peer, raw.bindMemory(to: UInt8.self).baseAddress, frag.count)
                    }
                }
            }
            while !hostToClientQueue.isEmpty {
                moved = true
                let (peer, frag) = hostToClientQueue.removeFirst()
                if linked, let c = clientHandle {
                    frag.withUnsafeBytes { raw in
                        _ = mds_ble_client_on_fragment(c, peer, raw.bindMemory(to: UInt8.self).baseAddress, frag.count)
                    }
                }
            }
            if !moved { break }
        }
    }
}

func matchRoomBluetoothProtoFFITests() {
    // 1. 纯发现与 RoomMeta C ABI 往返
    var uuidBuf = [CChar](repeating: 0, count: 64)
    let rcA = "000123".withCString { mds_ble_service_uuid($0, 0, &uuidBuf, uuidBuf.count) }
    check(rcA == 36 && String(cString: uuidBuf) == "467848c2-dd42-5f58-85de-272d459be0a8",
          "C ABI mds_ble_service_uuid Direction A matches golden vector")
    let rcB = "000123".withCString { mds_ble_service_uuid($0, 1, &uuidBuf, uuidBuf.count) }
    check(rcB == 36 && String(cString: uuidBuf) == "62f03fd8-efd6-524f-8fd0-b07be0ebba21",
          "C ABI mds_ble_service_uuid Direction B matches golden vector")
    check("bad".withCString { mds_ble_service_uuid($0, 0, &uuidBuf, uuidBuf.count) } < 0,
          "C ABI rejects invalid room code")

    for (kind, expected): (UInt8, String) in [
        (0, "0747efea-4b19-54f9-b3ab-2bb920583bd7"),
        (1, "cebee21d-d5c2-5167-8b69-ba2e5e371e6e"),
        (2, "e0c5a347-f201-5904-9d13-6455bf5911b3"),
    ] {
        let len = mds_ble_characteristic_uuid(kind, &uuidBuf, uuidBuf.count)
        check(len == 36 && String(cString: uuidBuf) == expected, "C ABI characteristic UUID kind=\(kind) matches")
    }

    var metaBuf = [UInt8](repeating: 0, count: 64)
    let encodedLen = "Host FFI".withCString { mds_ble_encode_room_meta(0, $0, &metaBuf, metaBuf.count) }
    check(encodedLen == 11, "C ABI RoomMeta encode returns 11B (got \(encodedLen))")
    var outTopo: UInt8 = 99
    var nameBuf = [CChar](repeating: 0, count: 64)
    let decodedLen = mds_ble_decode_room_meta(metaBuf, Int(encodedLen), &outTopo, &nameBuf, nameBuf.count)
    check(decodedLen == 8 && outTopo == 0 && String(cString: nameBuf) == "Host FFI",
          "C ABI RoomMeta decode round-trips cleanly")

    // 2. Host + Client 经纯 C ABI vtable 完成发现、入房、Ready、关房 fail-closed 往返
    let wire = ProtoFFICrossWire()
    let rawCtx = Unmanaged.passUnretained(wire).toOpaque()

    let hostVTable = MDSBleDriverVTable(
        startAdvertising: { ctx, uuid, metaPtr, metaLen in
            guard let ctx, let uuid, let metaPtr else { return 0 }
            let w = Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue()
            w.advertisedUUID = String(cString: uuid)
            w.advertisedMeta = Data(bytes: metaPtr, count: metaLen)
            return 1
        },
        stopAdvertising: { _ in },
        startScanning: { _, _ in 1 },
        stopScanning: { _ in },
        openLink: { _, _ in 1 },
        closeLink: { ctx, _ in
            guard let ctx else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().linked = false
        },
        writeFragment: { ctx, _, bytes, len in
            guard let ctx, let bytes else { return 2 }
            let w = Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue()
            guard w.linked else { return 2 }
            w.hostToClientQueue.append((1, Data(bytes: bytes, count: len)))
            return 0
        },
        negotiatedMTU: { ctx, _ in
            guard let ctx else { return 20 }
            return Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().mtu
        },
        onOutputJSON: { ctx, json in
            guard let ctx, let json else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().hostOutputs.append(String(cString: json))
        },
        onEventJSON: { ctx, json in
            guard let ctx, let json else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().hostEvents.append(String(cString: json))
        }
    )

    let clientVTable = MDSBleDriverVTable(
        startAdvertising: { _, _, _, _ in 1 },
        stopAdvertising: { _ in },
        startScanning: { _, _ in 1 },
        stopScanning: { _ in },
        openLink: { ctx, peer in
            guard let ctx else { return 0 }
            let w = Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue()
            w.linked = true
            if let h = w.hostHandle { _ = mds_ble_host_on_connect(h, 2) }
            if let c = w.clientHandle { _ = mds_ble_client_on_connect(c, peer) }
            return 1
        },
        closeLink: { ctx, _ in
            guard let ctx else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().linked = false
        },
        writeFragment: { ctx, _, bytes, len in
            guard let ctx, let bytes else { return 2 }
            let w = Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue()
            guard w.linked else { return 2 }
            w.clientToHostQueue.append((2, Data(bytes: bytes, count: len)))
            return 0
        },
        negotiatedMTU: { ctx, _ in
            guard let ctx else { return 20 }
            return Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().mtu
        },
        onOutputJSON: { ctx, json in
            guard let ctx, let json else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().clientOutputs.append(String(cString: json))
        },
        onEventJSON: { ctx, json in
            guard let ctx, let json else { return }
            Unmanaged<ProtoFFICrossWire>.fromOpaque(ctx).takeUnretainedValue().clientEvents.append(String(cString: json))
        }
    )

    guard let host = mds_ble_host_new(
            rawCtx, 0, 1, 0xCAFE_0001,
            hostVTable.startAdvertising, hostVTable.stopAdvertising,
            hostVTable.startScanning, hostVTable.stopScanning,
            hostVTable.openLink, hostVTable.closeLink,
            hostVTable.writeFragment, hostVTable.negotiatedMTU,
            hostVTable.onOutputJSON, hostVTable.onEventJSON),
          let client = mds_ble_client_new(
            rawCtx, 0, 0xCAFE_0002,
            clientVTable.startAdvertising, clientVTable.stopAdvertising,
            clientVTable.startScanning, clientVTable.stopScanning,
            clientVTable.openLink, clientVTable.closeLink,
            clientVTable.writeFragment, clientVTable.negotiatedMTU,
            clientVTable.onOutputJSON, clientVTable.onEventJSON) else {
        check(false, "C ABI created host and client handles")
        return
    }
    wire.hostHandle = host
    wire.clientHandle = client
    defer {
        mds_ble_client_free(client)
        mds_ble_host_free(host)
    }

    var codeBuf = [CChar](repeating: 0, count: 16)
    let createRC = "Host CABI".withCString { mds_ble_host_create_room(host, $0, &codeBuf, codeBuf.count) }
    let code = String(cString: codeBuf)
    check(createRC == 0 && code.count == 6, "C ABI host created room code=\(code)")
    check(wire.advertisedUUID != nil && wire.advertisedMeta != nil, "C ABI host triggered startAdvertising")

    let discRC = code.withCString { mds_ble_client_start_discovery(client, $0, nil) }
    check(discRC == 0, "C ABI client started discovery")
    // 周期 step() 不得提前中止 .entry 期的扫描发现（Stage P1 实机发现并修复）
    _ = mds_ble_client_step(client)
    _ = mds_ble_client_step(client)
    check(!wire.clientEvents.contains { $0.contains("\"event\":\"scanningStopped\"") },
          "C ABI step() during .entry discovery does not stop active scanning")
    if let meta = wire.advertisedMeta {
        let onDiscRC = meta.withUnsafeBytes { raw in
            mds_ble_client_on_discover(client, 1, raw.bindMemory(to: UInt8.self).baseAddress, meta.count)
        }
        check(onDiscRC == 0, "C ABI client accepted advertised RoomMeta")
    }
    let joinRC = code.withCString { cCode in
        "Member CABI".withCString { cName in
            mds_ble_client_join(client, cCode, cName, 0)
        }
    }
    check(joinRC == 0, "C ABI client join initiated")
    wire.pump()

    if let statusPtr = mds_ble_client_status_json(client) {
        let status = String(cString: statusPtr)
        mds_ble_free_string(statusPtr)
        check(status.contains("\"stage\":\"inRoom\"") && status.contains("\"memberID\":2"),
              "C ABI client reached inRoom as member #2 (got \(status))")
    } else {
        check(false, "C ABI client_status_json returned string")
    }

    _ = mds_ble_client_set_ready(client, 1)
    wire.pump()
    if let hostStatusPtr = mds_ble_host_status_json(host) {
        let hostStatus = String(cString: hostStatusPtr)
        mds_ble_free_string(hostStatusPtr)
        check(hostStatus.contains("\"isReady\":true") && hostStatus.contains("\"activePeers\":1"),
              "C ABI host sees member #2 Ready (got \(hostStatus))")
    } else {
        check(false, "C ABI host_status_json returned string")
    }

    // 断链触发 fail-closed disableAndAbort 经 C ABI JSON 输出
    _ = mds_ble_client_on_disconnect(client, 1, 0)
    check(wire.clientOutputs.contains { $0.contains("\"kind\":\"disableAndAbort\"") && $0.contains("\"reason\":\"hostLost\"") },
          "C ABI disconnect delivers disableAndAbort(hostLost) JSON (got \(wire.clientOutputs))")

    // #603：平台扫描停止事件（适配器仍 poweredOn，但扫描不再进行且不会自动重启）跨 C ABI 清理假扫描状态
    do {
        final class ScanBox {
            var stops = 0
            var events: [String] = []
            var outputs: [String] = []
        }
        let sbox = ScanBox()
        let sctx = Unmanaged.passUnretained(sbox).toOpaque()
        let hostB = mds_ble_host_new(
            sctx, 1, 1, 0x6030_0001,
            { _, _, _, _ in 1 }, { _ in },
            { _, _ in 1 }, { ctx in
                if let ctx { Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().stops += 1 }
            },
            { _, _ in 1 }, { _, _ in },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().outputs.append(String(cString: json))
            },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().events.append(String(cString: json))
            })
        let clientA = mds_ble_client_new(
            sctx, 0, 0x6030_0002,
            { _, _, _, _ in 1 }, { _ in },
            { _, _ in 1 }, { ctx in
                if let ctx { Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().stops += 1 }
            },
            { _, _ in 1 }, { _, _ in },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().outputs.append(String(cString: json))
            },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<ScanBox>.fromOpaque(ctx).takeUnretainedValue().events.append(String(cString: json))
            })
        guard let hostB, let clientA else {
            check(false, "#603 C ABI created separate host-B and client-A handles")
            return
        }
        defer {
            mds_ble_client_free(clientA)
            mds_ble_host_free(hostB)
        }

        func clientJSONStatus() -> String {
            guard let p = mds_ble_client_status_json(clientA) else { return "" }
            defer { mds_ble_free_string(p) }
            return String(cString: p)
        }
        func hostBJSONStatus() -> String {
            guard let p = mds_ble_host_status_json(hostB) else { return "" }
            defer { mds_ble_free_string(p) }
            return String(cString: p)
        }

        check("654321".withCString { mds_ble_client_start_discovery(clientA, $0, nil) } == 0,
              "#603 client started discovery")
        check(clientJSONStatus().contains("\"scanning\":true"),
              "#603 client status reports scanning=true while discovery active")
        sbox.events.removeAll()
        let clientStopsBefore = sbox.stops
        check(mds_ble_client_on_scan_stopped(clientA, 0) == 0,
              "#603 mds_ble_client_on_scan_stopped accepts reason code 0")
        check(clientJSONStatus().contains("\"scanning\":false"),
              "#603 client clears fake scanning state on platform scan stop")
        check(sbox.events.contains { $0.contains("\"event\":\"platformScanningStopped\"") && $0.contains("restartBudgetExhausted") }
                && sbox.events.contains { $0.contains("\"event\":\"scanningStopped\"") },
              "#603 client emits reasoned platformScanningStopped and standard scanningStopped events")
        check(sbox.stops == clientStopsBefore + 1 && sbox.outputs.isEmpty,
              "#603 scan stop cleans driver scanning once and does not emit room failure output")

        let evCountAfterStop = sbox.events.count
        _ = mds_ble_client_on_scan_stopped(clientA, 0)
        check(sbox.events.count == evCountAfterStop,
              "#603 duplicate platform scan stop is idempotent (no repeated stop events)")
        check(mds_ble_client_on_scan_stopped(clientA, 99) == -2 && sbox.events.count == evCountAfterStop,
              "#603 unknown scan stop reason code rejected without emitting events")

        check("654321".withCString { mds_ble_client_start_discovery(clientA, $0, nil) } == 0
                && clientJSONStatus().contains("\"scanning\":true"),
              "#603 caller can explicitly restart discovery after platform scan stop")

        var codeB = [CChar](repeating: 0, count: 16)
        check("Host B Scan".withCString { mds_ble_host_create_room(hostB, $0, &codeB, codeB.count) } == 0
                && hostBJSONStatus().contains("\"scanning\":true"),
              "#603 direction B host createRoom starts scanning (scanning=true)")
        sbox.events.removeAll()
        check(mds_ble_host_on_scan_stopped(hostB, 1) == 0
                && hostBJSONStatus().contains("\"scanning\":false")
                && hostBJSONStatus().contains("\"isHosting\":true")
                && sbox.events.contains { $0.contains("\"event\":\"platformScanningStopped\"") && $0.contains("abnormalStop") }
                && sbox.events.contains { $0.contains("\"event\":\"scanningStopped\"") }
                && sbox.outputs.allSatisfy { !$0.contains("disableAndAbort") },
              "#603 direction B host clears scanningUUID and emits scan stop events without closing room or disabling")

        let hostEventsBefore = wire.hostEvents.count
        check(mds_ble_host_on_scan_stopped(host, 1) == 0
                && wire.hostEvents.count == hostEventsBefore,
              "#603 scan stop on non-scanning direction A host is a no-op (advertisedUUID untouched)")
    }

    // #593：平台异步广播失败回传（startAdvertising 已受理返回 true，随后建树/启动失败）跨 C ABI 回传
    do {
        final class AdvBox {
            var starts = 0
            var stops = 0
            var closes = 0
            var events: [String] = []
            var outputs: [String] = []
        }
        let abox = AdvBox()
        let actx = Unmanaged.passUnretained(abox).toOpaque()
        let clientB = mds_ble_client_new(
            actx, 1, 0x5930_0001,
            { ctx, _, _, _ in
                if let ctx { Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().starts += 1 }
                return 1 // 模拟 Windows 异步建树：当场返回已受理
            },
            { ctx in
                if let ctx { Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().stops += 1 }
            },
            { _, _ in 0 }, { _ in },
            { _, _ in 0 },
            { ctx, _ in
                if let ctx { Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().closes += 1 }
            },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().outputs.append(String(cString: json))
            },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().events.append(String(cString: json))
            })
        let hostA = mds_ble_host_new(
            actx, 0, 0, 0x5930_0002,
            { _, _, _, _ in 1 }, { _ in },
            { _, _ in 0 }, { _ in },
            { _, _ in 0 }, { _, _ in },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().outputs.append(String(cString: json))
            },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<AdvBox>.fromOpaque(ctx).takeUnretainedValue().events.append(String(cString: json))
            })
        guard let clientB, let hostA else {
            check(false, "#593 C ABI created direction B client and direction A host handles")
            return
        }
        defer {
            mds_ble_client_free(clientB)
            mds_ble_host_free(hostA)
        }

        func cStatus() -> String {
            guard let p = mds_ble_client_status_json(clientB) else { return "" }
            defer { mds_ble_free_string(p) }
            return String(cString: p)
        }
        func hStatus() -> String {
            guard let p = mds_ble_host_status_json(hostA) else { return "" }
            defer { mds_ble_free_string(p) }
            return String(cString: p)
        }

        let joinRC = "654321".withCString { code in
            "Member B".withCString { name in mds_ble_client_join(clientB, code, name, 0) }
        }
        check(joinRC == 0 && cStatus().contains("\"advertising\":true"),
              "#593 async startAdvertising accepted and client marks advertising=true")
        for _ in 0..<10 { _ = mds_ble_client_step(clientB) }
        check(cStatus().contains("\"advertising\":true") && cStatus().contains("\"stage\":\"entry\""),
              "#593 step() runs freely while async advertising setup is in flight (no stall, no premature join fail)")

        abox.events.removeAll()
        abox.outputs.removeAll()
        let advStopsBefore = abox.stops
        check(mds_ble_client_on_advertising_failed(clientB, 0) == 0,
              "#593 mds_ble_client_on_advertising_failed accepts reason 0")
        check(cStatus().contains("\"advertising\":false") && cStatus().contains("\"stage\":\"entry\""),
              "#593 async advertising failure clears client advertisedUUID")
        check(abox.events.contains { $0.contains("\"event\":\"advertisingFailed\"") && $0.contains("gattSetupFailed") }
                && abox.events.contains { $0.contains("\"event\":\"advertisingStopped\"") },
              "#593 client emits advertisingFailed(reason) and advertisingStopped events")
        check(abox.outputs.filter { $0.contains("\"event\":\"joinFailed\"") }.count == 1
                && abox.stops == advStopsBefore + 1,
              "#593 pending join fails explicitly once on async advertising failure (no silent stall)")

        // 异步广播失败清理 pendingJoin 后，迟到的对端连接回调必须关闭且不得续接入房。
        let closesBeforeLate = abox.closes
        _ = mds_ble_client_on_connect(clientB, 77)
        check(abox.closes == closesBeforeLate + 1 && abox.closes > 0 && cStatus().contains("\"stage\":\"entry\""),
              "#593 late host connection after failed advertising is closed and never resumes stale join")

        let evAfterFirst = abox.events.count
        let outAfterFirst = abox.outputs.count
        _ = mds_ble_client_on_advertising_failed(clientB, 0)
        check(abox.events.count == evAfterFirst && abox.outputs.count == outAfterFirst,
              "#593 duplicate async advertising failure is idempotent")
        check(mds_ble_client_on_advertising_failed(clientB, 99) == -2 && abox.events.count == evAfterFirst,
              "#593 invalid advertising fail reason rejected")

        let retryRC = "654321".withCString { code in
            "Member B".withCString { name in mds_ble_client_join(clientB, code, name, 0) }
        }
        check(retryRC == 0 && cStatus().contains("\"advertising\":true"),
              "#593 client can retry advertising join after async failure")
        abox.events.removeAll()
        _ = mds_ble_client_on_advertising_failed(clientB, 1)
        check(cStatus().contains("\"advertising\":false")
                && abox.events.contains { $0.contains("startAdvertisingFailed") },
              "#593 reason 1 maps to startAdvertisingFailed")

        abox.events.removeAll()
        abox.outputs.removeAll()
        var codeA = [CChar](repeating: 0, count: 16)
        check("Host A Adv".withCString { mds_ble_host_create_room(hostA, $0, &codeA, codeA.count) } == 0
                && hStatus().contains("\"advertising\":true"),
              "#593 direction A host starts advertising")
        check(mds_ble_host_on_advertising_failed(hostA, 0) == 0
                && hStatus().contains("\"advertising\":false")
                && hStatus().contains("\"isHosting\":true")
                && abox.events.contains { $0.contains("\"event\":\"advertisingFailed\"") }
                && abox.outputs.allSatisfy { !$0.contains("disableAndAbort") },
              "#593 host async advertising failure clears advertisedUUID without faking adapter power state")
    }

    // #594：mds_ble_client_on_disconnect 带 peer_id 精确对号——建链未连上即断链立即报入房失败，拒绝陈旧/异端连接续接
    do {
        final class DiscBox {
            var closed: [UInt64] = []
            var outputs: [String] = []
            var events: [String] = []
        }
        let dbox = DiscBox()
        let dctx = Unmanaged.passUnretained(dbox).toOpaque()
        let ch = mds_ble_client_new(
            dctx, 0, 0x5940_0001,
            { _, _, _, _ in 1 }, { _ in },
            { _, _ in 1 }, { _ in },
            { _, _ in 1 }, // openLink 异步受理：不在这里回调 on_connect
            { ctx, peer in
                if let ctx { Unmanaged<DiscBox>.fromOpaque(ctx).takeUnretainedValue().closed.append(peer) }
            },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<DiscBox>.fromOpaque(ctx).takeUnretainedValue().outputs.append(String(cString: json))
            },
            { ctx, json in
                guard let ctx, let json else { return }
                Unmanaged<DiscBox>.fromOpaque(ctx).takeUnretainedValue().events.append(String(cString: json))
            })
        guard let ch else {
            check(false, "#594 C ABI client handle created")
            return
        }
        defer { mds_ble_client_free(ch) }

        func cStage() -> String {
            guard let p = mds_ble_client_status_json(ch) else { return "" }
            defer { mds_ble_free_string(p) }
            return String(cString: p)
        }

        check("654321".withCString { mds_ble_client_start_discovery(ch, $0, nil) } == 0, "#594 client discovery started")
        var metaBuf = [UInt8](repeating: 0, count: 64)
        let mlen = "Host 594".withCString { mds_ble_encode_room_meta(0, $0, &metaBuf, metaBuf.count) }
        check(mlen > 0, "#594 RoomMeta encoded")
        _ = metaBuf.withUnsafeBytes { raw in
            mds_ble_client_on_discover(ch, 42, raw.bindMemory(to: UInt8.self).baseAddress, Int(mlen))
        }
        let jrc = "654321".withCString { code in
            "M594".withCString { name in mds_ble_client_join(ch, code, name, 42) }
        }
        check(jrc == 0 && cStage().contains("\"stage\":\"entry\""), "#594 async join accepted for peer 42")

        // 别的对端 43 断链/连上都与 42 的 pendingJoin 无关。
        _ = mds_ble_client_on_disconnect(ch, 43, 0)
        check(dbox.outputs.isEmpty, "#594 disconnect of different peer 43 does not fail pending join to peer 42")
        _ = mds_ble_client_on_connect(ch, 43)
        check(dbox.closed.contains(43) && cStage().contains("\"stage\":\"entry\""),
              "#594 connect from non-target peer 43 is closed and does not consume pendingJoin")

        // 目标对端 42 建链失败断链：清 pendingJoin + 报 joinFailed + 发 linkDown。
        check(mds_ble_client_on_disconnect(ch, 42, 0) == 0, "#594 on_disconnect with peer 42 succeeds")
        check(dbox.outputs.filter { $0.contains("\"event\":\"joinFailed\"") }.count == 1
                && dbox.events.contains { $0.contains("\"event\":\"linkDown\"") },
              "#594 matching peer disconnect before link-up emits exactly one joinFailed and linkDown")

        // 迟到的 peer 42 连接绝不续接：被 closeLink 关掉且 stage 保持 entry、无新输出。
        let outCount = dbox.outputs.count
        _ = mds_ble_client_on_connect(ch, 42)
        check(dbox.closed.last == 42 && cStage().contains("\"stage\":\"entry\"") && dbox.outputs.count == outCount,
              "#594 late PeerConnected for failed target is closed and never resumes stale join")

        // peer_id = 0（未指定对端）也仍能清理 pendingJoin 并明确报失败。
        _ = "654321".withCString { code in
            "M594".withCString { name in mds_ble_client_join(ch, code, name, 42) }
        }
        _ = mds_ble_client_on_disconnect(ch, 0, 1)
        check(dbox.outputs.filter { $0.contains("\"event\":\"joinFailed\"") }.count == 2
                && dbox.events.contains { $0.contains("\"reason\":\"explicitDisconnect\"") },
              "#594 peer_id=0 unspecified disconnect still resolves pending join and preserves reasonCode")
    }

    // #602：方向 A 房主在 C ABI 路径下把超握手并发第 5 个对端排入队列并发出 peerQueuedForHandshake JSON 事件
    do {
        let qHost = mds_ble_host_new(
            nil, 0, 0, 0x6020_00C1,
            { _, _, _, _ in 1 }, { _ in },
            { _, _ in 0 }, { _ in },
            { _, _ in 0 }, { _, _ in },
            { _, _, _, _ in 0 }, { _, _ in 244 },
            nil,
            { _, json in
                guard let json else { return }
                q602Events.append(String(cString: json))
            })
        q602Events.removeAll()
        guard let qHost else {
            check(false, "#602 C ABI qHost created"); return
        }
        defer {
            mds_ble_host_free(qHost)
            q602Events.removeAll()
        }
        var codeQ = [CChar](repeating: 0, count: 16)
        check("Host Q".withCString { mds_ble_host_create_room(qHost, $0, &codeQ, codeQ.count) } == 0, "#602 C ABI host Q created")
        q602Events.removeAll()
        for pid: UInt64 in [3001, 3002, 3003, 3004, 3005] {
            _ = mds_ble_host_on_connect(qHost, pid)
        }
        check(q602Events.contains { $0.contains("\"event\":\"peerQueuedForHandshake\"") && $0.contains("\"peerID\":3005") },
              "#602 C ABI queued 5th peer emits peerQueuedForHandshake JSON event")
        let droppedQ = q602Events.filter { $0.contains("\"event\":\"peerDropped\"") }.count
        check(droppedQ == 0, "#602 C ABI queued 5th peer not dropped with handshakingLimit (got \(droppedQ))")
    }
}
