import Foundation
import DSCore

// ADR-0031 下一阶段独立故障仿真、可靠性与安全回归测试（测试负责人独立编写，不改生产协议与安全实现）。
// 由 main.swift 的 runMultilinkIndependentRegressionTests() 单点登记。
// 当前 Stage A 绑定：beta 上的 P0 测试原型模型（明确标记 p0-simulation-model，绝不冒充生产通过）与真实生产 v1 编解码/核心。
// 对话 10（v2 协议/汇聚器）与对话 11（P4 全场急停/安全适配）的生产接口合入后，以新适配器复用同一矩阵与离线复核器。

private func indMakeTempDir(_ tag: String) -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("mds-ind-\(tag)-\(UUID().uuidString)")
}

private func indRemoveDir(_ path: String) {
    try? FileManager.default.removeItem(atPath: path)
}

private func indP0Target() -> [String: Any] {
    [
        "kind": "p0-simulation-model",
        "adapter": "P0MultilinkNodeAdapter",
        "scope": "P0 test-prototype model only; not production protocol or safety adapter",
        "claimsProductionPass": false,
    ]
}

func runMultilinkIndependentRegressionTests() {
    runTest("indCatalogDeterminismAndClock", indCatalogDeterminismAndClockTests)
    runTest("indEnvelopeAndRealProductionV1Boundary", indEnvelopeAndRealProductionV1BoundaryTests)
    runTest("indP0ModelFullMatrixOfflineVerified", indP0ModelFullMatrixOfflineVerifiedTests)
    runTest("indEvidenceVerifierNegativeControls", indEvidenceVerifierNegativeControlsTests)
    runTest("indBehavioralFaultDetection", indBehavioralFaultDetectionTests)
}

// MARK: - 目录完整性与固定种子可复现

func indCatalogDeterminismAndClockTests() {
    guard let specs = IndScenarioCatalog.specs(forCatalog: IndScenarioCatalog.fullMatrixCatalogID) else {
        check(false, "full matrix catalog must exist")
        return
    }
    check(specs.count >= 70, "full matrix has broad coverage (found \(specs.count) scenarios)")
    let ids = specs.map(\.id)
    check(Set(ids).count == ids.count, "scenario IDs are unique")
    let idSet = Set(ids)

    for spec in specs {
        check(spec.timings.isValid, "scenario \(spec.id) uses valid injected timing relations")
        check(!spec.specificRules.isEmpty, "scenario \(spec.id) declares specific rules (never empty pass)")
        check(Set(spec.allRuleIDs).count == spec.allRuleIDs.count, "scenario \(spec.id) has no duplicate rule IDs")
        for ruleID in spec.allRuleIDs {
            let known = ruleID.hasPrefix("G-") ? IndGlobalRules.allIDs.contains(ruleID) : IndScenarioRules.knownRuleIDs.contains(ruleID)
            if !known {
                check(false, "scenario \(spec.id) references unknown rule \(ruleID)")
            }
        }
        check(Set(IndGlobalRules.allIDs).isSubset(of: Set(spec.allRuleIDs)), "scenario \(spec.id) includes every global invariant rule")
        check(JSONSerialization.isValidJSONObject(spec.params), "scenario \(spec.id) params are pure JSON types")
        check(!spec.seed.description.isEmpty && spec.seed > 0, "scenario \(spec.id) has fixed nonzero seed")
    }

    // 任务一七组合 + 异构
    let linkCombos = ["links.onlyEthernet", "links.onlyWiFi", "links.onlyBluetooth",
                      "links.ethernetWiFi", "links.ethernetBluetooth", "links.wifiBluetooth", "links.threeLinks",
                      "links.mixedPerDeviceA", "links.mixedPerDeviceB", "links.unassociatedAndRadioOnlyWiFi"]
    for req in linkCombos { check(idSet.contains(req), "Task 1 link combination covered: \(req)") }

    // 任务二 14 类故障逐类映射到场景 ID
    let faultCoverage: [(Int, String, [String])] = [
        (1, "任一链路断开", ["fault.singleLinkLoss.ethernet", "fault.singleLinkLoss.wifi", "fault.singleLinkLoss.bluetooth"]),
        (2, "两条链路同时断开", ["fault.twoLinkLoss.ethernetWiFi", "fault.twoLinkLoss.ethernetBluetooth", "fault.twoLinkLoss.wifiBluetooth"]),
        (3, "全部链路断开", ["fault.allLinksHardLoss.member2", "fault.allMembersLinkLoss.HostAbort"]),
        (4, "单向通信异常", ["fault.oneWay.allLinksMemberToHost", "fault.oneWay.singleLinkContinues"]),
        (5, "链路反复连接和断开", ["fault.flapping.singleLinkWhileTwoHealthy", "fault.flapping.twoLinksAlternatingWhileBtSteady"]),
        (6, "延迟抖动丢包乱序", ["fault.delayJitterLossReorder.moderateContinues", "fault.delayJitterLossReorder.staleLateIgnored", "fault.lossStormAllLinksTimeout"]),
        (7, "同一事件三链路重复到达", ["fault.triplicateFanout.nonIdempotentDedup", "fault.duplicateMatchStartAfterAbort"]),
        (8, "同一消息键不同内容", ["fault.sameKeyDifferentPayload.member", "fault.sameKeyDifferentPayload.hostCommand"]),
        (9, "旧连接迟到消息", ["fault.lateOldConnection.attachmentAndInstance", "fault.lateOldConnection.linkInstanceReplaceKeepsSiblings"]),
        (10, "旧心跳不能延长在线证明", ["fault.staleHeartbeat.replayLowSeqForgedExpiredOldAttachment"]),
        (11, "房主正常退出和异常退出", ["fault.hostExit.gracefulClose", "fault.hostExit.crashSocketClosed", "fault.hostExit.crashSilentTimeout"]),
        (12, "慢成员写入阻塞队列积压", ["fault.slowMember.blockedWriteAndBoundedBacklog"]),
        (13, "成员重连身份恢复旧局迟到", ["fault.reconnectIdentity.sameMatchNoResume", "fault.reconnectIdentity.newerMatchNotJoined", "fault.reconnectIdentity.wrongMembershipRejected"]),
        (14, "v1/v2 不兼容与错误版本", ["fault.version.v1BytesToV2NodeClosesOnlyThatLink", "fault.version.unknownVersionsZeroTo255", "fault.version.unknownAndMissingCapabilityBits"]),
    ]
    for (idx, label, reqIDs) in faultCoverage {
        for rid in reqIDs { check(idSet.contains(rid), "Task 2 fault #\(idx) \(label) covered by \(rid)") }
    }

    // 任务三指定工况
    let estopRequired = [
        "estop.origin.host", "estop.origin.normalReadyMember", "estop.origin.unassignedMember", "estop.origin.assignedNotReadyMember",
        "estop.phase.lobby", "estop.phase.countdown", "estop.phase.auto", "estop.phase.transition",
        "estop.phase.teleop", "estop.phase.finished", "estop.phase.lobbyAfterFinished",
        "estop.simultaneousMultiple", "estop.highOrdinarySeqBeforeAndAfter", "estop.lowMessageIDKeyCollisionWithOrdinary",
        "estop.linkSwitchDuringPropagation", "estop.duplicateAndPeerNotLatchedDisplay", "estop.manualResetOldDupAndNewLatch",
        "estop.isolation.priorIncidentCatchup", "estop.isolation.localTriggerThenSyncLatchesOthers",
        "estop.isolation.localTriggerManualResetSuppressesOldCatchup",
        "safety.estopBeforeNetwork.originWritesBlocked", "safety.estopBeforeNetwork.hostRelayWritesBlocked",
        "safety.returnAndLifecycleNotBlockedByNetwork", "safety.noRemoteResetForceEnableOrAutoResume",
        "safety.robotLinkIndependentOfRoomLinks", "safety.stationAndReadyStateMachine", "safety.nonHostCannotForgeHostAuthority",
    ]
    for req in estopRequired { check(idSet.contains(req), "Task 3 emergency/safety case covered: \(req)") }

    let labels = Set(specs.map(\.timingsLabel))
    check(labels.contains("profileA") && labels.contains("profileB"),
          "both injected timing profiles A and B are used so tests do not hardcode one timeout value")
    check(specs.contains { $0.timings == IndSimTimings.profileA && $0.timings != IndSimTimings.profileB },
          "timing profiles A and B have different numeric values")

    // 随机源与注入时钟确定性
    var r1 = IndSplitMix64(seed: 42)
    var r2 = IndSplitMix64(seed: 42)
    var r3 = IndSplitMix64(seed: 43)
    var draws1: [UInt64] = []
    var draws2: [UInt64] = []
    var draws3: [UInt64] = []
    for _ in 0..<100 {
        draws1.append(r1.next())
        draws2.append(r2.next())
        draws3.append(r3.next())
    }
    check(draws1 == draws2, "SplitMix64 with identical seed produces identical sequence")
    check(draws1 != draws3, "SplitMix64 different seed changes sequence")

    // 同种子跨独立运行逐字节一致（含每台设备不同本地时钟偏移与多链路乱序时延）
    guard let sampleSpec = specs.first(where: { $0.id == "links.mixedPerDeviceA" }) else { return }
    let runA = IndMatrixRunner.buildBundle(specs: [sampleSpec], catalogID: IndScenarioCatalog.fullMatrixCatalogID,
                                           target: indP0Target(), partial: true) { P0MultilinkNodeAdapter(context: $0) }
    let runB = IndMatrixRunner.buildBundle(specs: [sampleSpec], catalogID: IndScenarioCatalog.fullMatrixCatalogID,
                                           target: indP0Target(), partial: true) { P0MultilinkNodeAdapter(context: $0) }
    check(runA.eventsData == runB.eventsData, "identical seed reproduces byte-identical events.jsonl across two runs")
    check(runA.assertionsData == runB.assertionsData, "identical seed reproduces byte-identical assertions.jsonl")
    var modifiedSpec = sampleSpec
    modifiedSpec.seed = sampleSpec.seed &+ 1
    let runC = IndMatrixRunner.buildBundle(specs: [modifiedSpec], catalogID: IndScenarioCatalog.fullMatrixCatalogID,
                                           target: indP0Target(), partial: true) { P0MultilinkNodeAdapter(context: $0) }
    check(runA.eventsData != runC.eventsData, "changing seed changes simulated schedule trace")
    check(P0MultilinkNodeAdapter(context: IndNodeContext(memberID: 2, roomID: 1, roomCode: "000001", allMemberIDs: [1, 2],
                                                          membershipID: String(repeating: "1", count: 32), clockOffsetNs: 0,
                                                          trace: IndTraceRecorder(), network: IndFaultNetwork(seed: 1, trace: IndTraceRecorder()),
                                                          timings: IndSimTimings.profileA)).mutation == .none,
          "behavior mutation hooks default to off in production-like runs")

    // 单场景在线评估与磁盘离线复核一致（无缺陷基线场景）
    check(runA.parseProblems.isEmpty, "trace serializes and parses with strict schema")
}

// MARK: - 测试信封 + 真实生产 v1 编解码/核心边界

func indEnvelopeAndRealProductionV1BoundaryTests() {
    // 1. 独立测试信封编解码自身边界
    let env = IndEnvelope(version: 2, kind: .heartbeat,
                          key: IndMessageKey(roomID: 99, senderID: 2, membershipID: String(repeating: "a", count: 32),
                                             attachmentID: 3, messageID: 4),
                          revision: 5, stateFingerprint: 0x1234_5678, matchID: 7,
                          payload: .heartbeat(IndHeartbeat(attachmentID: 3, sequence: 9,
                                                           echoAttachmentID: 1, echoSequence: 8)))
    guard let validBytes = try? IndEnvelopeCodec.encode(env) else {
        check(false, "test envelope encodes")
        return
    }
    check(IndEnvelopeCodec.decode(validBytes) == .success(env), "test v2 envelope round-trips")

    // 版本先于 CRC：只改版本字节、不改 CRC，仍报 unsupportedVersion 而不是 checksumMismatch
    for badVersion in [UInt8(0), 1, 3, 255] {
        var raw = validBytes
        raw[4] = badVersion
        check(IndEnvelopeCodec.decode(raw) == .failure(.unsupportedVersion(badVersion)),
              "test v2 envelope rejects version \(badVersion) before CRC")
    }

    var badMagic = validBytes
    badMagic[0] = 0x58
    check(IndEnvelopeCodec.decode(badMagic) == .failure(.notRoomMagic), "bad magic rejected")

    var badCRC = validBytes
    badCRC[badCRC.count - 1] ^= 1
    check(IndEnvelopeCodec.decode(badCRC) == .failure(.checksumMismatch), "bad CRC rejected")

    check(IndEnvelopeCodec.decode(Array(validBytes.dropLast())) == .failure(.truncated), "truncated frame rejected")
    var trailing = validBytes + [0]
    check(IndEnvelopeCodec.decode(trailing) == .failure(.trailingBytes), "trailing byte rejected")
    trailing = []

    for length in 0..<validBytes.count {
        if IndEnvelopeCodec.decode(Array(validBytes[0..<length])).isSuccessTest {
            check(false, "truncated prefix of length \(length) must not decode")
        }
    }
    check(true, "all truncated prefixes of test envelope rejected without crash")

    func reCRC(_ body: [UInt8]) -> [UInt8] {
        let crc = CRC32C.checksum(Array(body[0..<(body.count - 4)]))
        var out = Array(body[0..<(body.count - 4)])
        out.append(UInt8((crc >> 24) & 0xFF))
        out.append(UInt8((crc >> 16) & 0xFF))
        out.append(UInt8((crc >> 8) & 0xFF))
        out.append(UInt8(crc & 0xFF))
        return out
    }

    for rawKind in [UInt8(0), 16, 200, 255] {
        var raw = validBytes
        raw[5] = rawKind
        check(IndEnvelopeCodec.decode(reCRC(raw)) == .failure(.unknownKind(rawKind)), "unknown messageKind \(rawKind) rejected")
    }
    for caps in [IndCapability.requiredV2Mask | 0x10, IndCapability.multilink, UInt32(0)] {
        var e = env
        e.capabilities = caps
        let encoded = try? IndEnvelopeCodec.encode(e)
        let result = encoded.map { IndEnvelopeCodec.decode($0) }
        switch result {
        case .failure(.unknownCapabilities), .failure(.missingCapabilities):
            check(true, "capability mask \(caps) rejected by strict decoder")
        default:
            check(false, "capability mask \(caps) must be rejected")
        }
    }
    var reserved = validBytes
    reserved[7] = 1
    check(IndEnvelopeCodec.decode(reCRC(reserved)) == .failure(.reservedOrFlags), "nonzero reserved byte rejected")

    // 1000 个固定种子随机字节串不崩溃、不非法解码成功
    var fuzzPRNG = IndSplitMix64(seed: 0xF00D_CAFE)
    var fuzzSuccesses = 0
    for i in 0..<1000 {
        let len = fuzzPRNG.int(1100)
        var bytes = (0..<len).map { _ in UInt8(fuzzPRNG.next() & 0xFF) }
        if i % 2 == 0, len >= 10 {
            bytes[0] = 0x4D; bytes[1] = 0x53; bytes[2] = 0x52; bytes[3] = 0x4D
            bytes[4] = UInt8(fuzzPRNG.int(4))
        }
        if IndEnvelopeCodec.decode(bytes).isSuccessTest { fuzzSuccesses += 1 }
    }
    check(fuzzSuccesses == 0, "1000 seeded random/mutated buffers never decode as valid v2 envelope (got \(fuzzSuccesses))")

    // 发现应答编解码（v2 能力协商：未知版本、未知位、缺能力、坏房间码）
    let goodHello = IndEnvelopeCodec.encodeDiscoveryHello(version: 2, capabilities: IndCapability.requiredV2Mask, port: 19795, roomCode: "001234")
    switch IndEnvelopeCodec.decodeDiscoveryHello(goodHello) {
    case .success(let h):
        check(h.version == 2 && h.port == 19795 && h.roomCode == "001234" && h.capabilities == IndCapability.requiredV2Mask,
              "discovery hello round-trips with leading-zero room code string")
    case .failure(let err):
        check(false, "valid discovery hello must decode, got \(err)")
    }
    for v in [UInt8(1), 0, 3] {
        let b = IndEnvelopeCodec.encodeDiscoveryHello(version: v, capabilities: IndCapability.requiredV2Mask, port: 19795, roomCode: "001234")
        if case .failure(.unsupportedVersion(let got)) = IndEnvelopeCodec.decodeDiscoveryHello(b) { check(got == v, "discovery hello rejects version \(v)") } else { check(false, "discovery hello must reject version \(v) with unsupportedVersion") }
    }
    let capsUnknown = IndEnvelopeCodec.encodeDiscoveryHello(version: 2, capabilities: IndCapability.requiredV2Mask | 0x40, port: 19795, roomCode: "001234")
    if case .failure(.unknownCapabilities) = IndEnvelopeCodec.decodeDiscoveryHello(capsUnknown) {
        check(true, "discovery rejects unknown capability bits")
    } else {
        check(false, "discovery must reject unknown capability bits")
    }
    let capsMissing = IndEnvelopeCodec.encodeDiscoveryHello(version: 2, capabilities: IndCapability.multilink, port: 19795, roomCode: "001234")
    if case .failure(.missingCapabilities) = IndEnvelopeCodec.decodeDiscoveryHello(capsMissing) {
        check(true, "discovery rejects missing required capability bits")
    } else {
        check(false, "discovery must reject missing required capability bits")
    }
    let badCode = IndEnvelopeCodec.encodeDiscoveryHello(version: 2, capabilities: IndCapability.requiredV2Mask, port: 19795, roomCode: "12A45")
    if case .failure(.malformedPayload) = IndEnvelopeCodec.decodeDiscoveryHello(badCode) {
        check(true, "discovery rejects non-digit room code")
    } else {
        check(false, "discovery must reject non-digit room code")
    }

    // 2. 真实生产 v1 MSRM 编解码（Sources/DSCore/MatchRoomCodec.swift）安全边界
    check(MatchRoomProtocol.version == 1, "production MSRM v1 version constant remains 1")
    let realV2Frame = validBytes
    switch MatchRoomFrame.decode(Data(realV2Frame)) {
    case .failure(.unsupportedVersion(let v)):
        check(v == 2, "REAL production v1 decoder rejects v2 frame with unsupportedVersion(2)")
    default:
        check(false, "REAL production v1 decoder must reject v2 bytes, not downgrade-decode")
    }

    // 用真实 MatchRoomHost 生成合法 v1 消息，逐字节与比特翻转测试生产解码器
    let clock = MatchRoomLoopbackClock()
    var host = MatchRoomHost(random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 77)),
                             clock: clock, timings: MatchRoomLoopback.timings)
    _ = host.createRoom(name: "Host Room", at: clock.time)
    guard let realRoomCode = host.roomCode, let realRoomID = host.roomID else {
        check(false, "real host created room")
        return
    }
    let sampleCommands: [MatchRoomCommand] = [
        .createRoom(requestID: 1, hostName: "Host Room"),
        .joinRoom(requestID: 2, roomCode: realRoomCode, name: "Driver Two", resumeToken: MatchRoomResumeToken(rawValue: 0xAABBCCDD)),
        .heartbeat(roomID: realRoomID, memberID: MatchRoomMemberID(rawValue: 2)),
        .setReady(roomID: realRoomID, memberID: MatchRoomMemberID(rawValue: 2), requestID: 3, ready: true),
        .startMatch(roomID: realRoomID, memberID: .host, requestID: 4),
    ]
    for cmd in sampleCommands {
        let msg = MatchRoomMessage.command(cmd)
        guard let encoded = try? MatchRoomFrame.encode(msg) else {
            check(false, "real v1 command \(cmd) encodes")
            continue
        }
        switch MatchRoomFrame.decode(encoded) {
        case .success(let decoded):
            check(decoded == msg, "real v1 frame round-trips byte-exact through production codec")
        case .failure(let err):
            check(false, "valid real v1 frame must decode, got \(err)")
        }

        // 生产 v1 解码器遇到版本 0/2/3/255（带正确 CRC）一律拒绝 unsupportedVersion，版本先于 CRC
        for v in [UInt8(0), 2, 3, 255] {
            var mutated = [UInt8](encoded)
            mutated[4] = v
            let crc = CRC32C.checksum(Array(mutated[0..<(mutated.count - 4)]))
            let n = mutated.count
            mutated[n - 4] = UInt8((crc >> 24) & 0xFF)
            mutated[n - 3] = UInt8((crc >> 16) & 0xFF)
            mutated[n - 2] = UInt8((crc >> 8) & 0xFF)
            mutated[n - 1] = UInt8(crc & 0xFF)
            check(MatchRoomFrame.decode(Data(mutated)) == .failure(.unsupportedVersion(v)),
                  "REAL v1 decoder rejects version \(v) with valid CRC on \(cmd)")

            var noCRC = [UInt8](encoded)
            noCRC[4] = v
            noCRC[noCRC.count - 1] ^= 0xFF
            check(MatchRoomFrame.decode(Data(noCRC)) == .failure(.unsupportedVersion(v)),
                  "REAL v1 decoder checks version \(v) before CRC on \(cmd)")
        }

        // 每个字节位置翻 1 bit（保留原 CRC）：必须全部返回明确错误
        for pos in 0..<encoded.count {
            var mutated = [UInt8](encoded)
            mutated[pos] ^= 0x01
            if MatchRoomFrame.decode(Data(mutated)).isRealSuccess {
                check(false, "single-bit flip at byte \(pos) must not decode on \(cmd)")
            }
        }
        // 每个前缀截断都必须失败
        for prefixLen in 0..<encoded.count where MatchRoomFrame.decode(Data(encoded.prefix(prefixLen))).isRealSuccess {
            check(false, "prefix truncation \(prefixLen) must fail on \(cmd)")
        }
    }
    check(true, "all bit flips and all prefixes of real v1 commands rejected by production codec")

    // 生产 v1 畸形帧专项（保留位、超长声明、多余字节、错魔数、未知类型码/方向码）
    if let encoded = try? MatchRoomFrame.encode(.command(.createRoom(requestID: 1, hostName: "Host"))) {
        var r = [UInt8](encoded); r[7] = 1
        check(MatchRoomFrame.decode(Data(reCRC(r))) == .failure(.reservedBitsSet), "real v1 reserved byte rejected after CRC")

        var tooLong = [UInt8](encoded)
        tooLong[8] = 0x04; tooLong[9] = 0x00 // declared = 1024 > 1010
        if case .failure(.tooLarge) = MatchRoomFrame.decode(Data(tooLong)) {
            check(true, "real v1 over-limit declared length rejected at header before reading payload")
        } else {
            check(false, "real v1 must reject declared length > 1010 as tooLarge")
        }

        var extra = Array(encoded[0..<(encoded.count - 4)])
        extra.append(0)
        let crcE = CRC32C.checksum(extra)
        extra.append(UInt8((crcE >> 24) & 0xFF)); extra.append(UInt8((crcE >> 16) & 0xFF))
        extra.append(UInt8((crcE >> 8) & 0xFF)); extra.append(UInt8(crcE & 0xFF))
        if case .failure = MatchRoomFrame.decode(Data(extra)) {
            check(true, "real v1 trailing garbage rejected")
        } else {
            check(false, "real v1 must reject trailing bytes")
        }

        for t in [UInt8(0), 14, 200, 255] {
            var b = [UInt8](encoded); b[6] = t
            if case .failure = MatchRoomFrame.decode(Data(reCRC(b))) {
                check(true, "real v1 unknown command type \(t) rejected")
            } else {
                check(false, "real v1 must reject unknown command type \(t)")
            }
        }
        for dir in [UInt8(2), 255] {
            var b = [UInt8](encoded); b[5] = dir
            if case .failure = MatchRoomFrame.decode(Data(reCRC(b))) {
                check(true, "real v1 invalid direction byte \(dir) rejected")
            } else {
                check(false, "real v1 must reject invalid direction \(dir)")
            }
        }
        check(MatchRoomProtocol.maxFrameSize == 1024 && MatchRoomProtocol.maxPayloadSize == 1010,
              "v1 frame limits unchanged (1024 total, 1010 payload)")
    }

    // 真实生产 v1 核心（MatchRoomHost / MatchRoomClient）行为：v1 旧房语义保留，断链停机，无远程使能类型
    let loop = MatchRoomLoopback(timings: MatchRoomLoopback.timings, seed: 91)
    loop.createRoom(name: "Legacy Host").addNode("a")
    loop.join("a")
    loop.assertConsistent()
    check(loop.host.state.isLobby, "real v1 host in lobby")
    check(loop.host.members.first?.station == .red1, "v1 legacy room keeps host default red1 (distinct from v2 unassigned)")
    let memberA = loop.nodes.first(where: { $0.key == "a" })
    check(memberA?.client.isReady == false, "v1 legacy member not auto-Ready on join")
    check(memberA?.client.isParticipating == false, "v1 member not participating before start")
    check(memberA?.client.localMember?.station != nil, "v1 legacy room auto-assigns station (legacy behavior preserved)")
    check(!MatchRoomProtocol.version.description.contains("2"), "v1 room protocol version is 1 only")

    // 生产 MatchRoomOutput 只有 transmit / disableAndAbort / local 三类，类型系统上就不存在 enable 输出
    if let clientCopy = memberA?.client {
        var mutableClient = clientCopy
        let outs = mutableClient.linkLost(at: clock.time)
        var sawDisableAndAbort = false
        for o in outs {
            switch o {
            case .disableAndAbort(let reason, _):
                sawDisableAndAbort = true
                check(reason == .hostLost, "v1 linkLost disableAndAbort reason is hostLost")
            case .transmit, .local:
                break
            }
        }
        check(sawDisableAndAbort, "REAL v1 MatchRoomClient.linkLost immediately outputs disableAndAbort")
    }

    // 未连接机器人等本地安全门与 v1 房间命令无远程使能入口：v1 命令全集 13 种已知类型
    var typeSet: Set<UInt8> = []
    for cmd in sampleCommands {
        if let d = try? MatchRoomFrame.encode(.command(cmd)) { typeSet.insert(d[6]) }
    }
    check(typeSet.isSubset(of: Set(1...13)), "encoded v1 command type codes stay within known 13 v1 types (no enable/reset type)")
}

// MARK: - 完整 P0 模型矩阵 + 离线复核（70 个通过场景 + 2 个显式记录的 P0 模型缺陷 #561/#562）

private let indKnownP0ModelGapIDs: Set<String> = [
    "fault.oneWay.allLinksMemberToHost", // Refs #561：房主端对成员诊断心跳 revision 误判 inconsistentState
    "fault.windowEvictedReplay",         // Refs #562：seenMessages 窗口淘汰后旧命令键重放再次执行
]

func indP0ModelFullMatrixOfflineVerifiedTests() {
    let specs = IndMatrixCatalog.fullSpecs()
    let startNs = DispatchTime.now().uptimeNanoseconds
    let bundle = IndMatrixRunner.buildBundle(
        specs: specs, catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target()
    ) { context in
        P0MultilinkNodeAdapter(context: context)
    }
    check(bundle.parseProblems.isEmpty, "matrix events serialize and parse with strict schema (\(bundle.parseProblems.count) problems)")

    let outDir = indMakeTempDir("matrix-out")
    indRemoveDir(outDir)
    defer { indRemoveDir(outDir) }

    // 可选把证据保留到调用方指定目录（默认只写临时目录并在离线复核后清理）
    var persistedDir: String?
    if let exportRoot = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_EVIDENCE_DIR"], !exportRoot.isEmpty {
        let candidate = (exportRoot as NSString).appendingPathComponent("p0-model-matrix")
        do {
            try IndEvidenceWriter.writeBundle(dir: candidate, manifest: bundle.manifest, eventsData: bundle.eventsData,
                                              assertionsData: bundle.assertionsData, faultTimeline: bundle.faultTimeline,
                                              summary: bundle.summary, cleanup: bundle.cleanup)
            persistedDir = candidate
        } catch {
            check(false, "export evidence directory write failed (must be new or empty): \(error)")
        }
    }

    let targetVerifyDir = outDir + "-evidence"
    indRemoveDir(targetVerifyDir)
    defer { indRemoveDir(targetVerifyDir) }
    do {
        try IndEvidenceWriter.writeBundle(dir: targetVerifyDir, manifest: bundle.manifest, eventsData: bundle.eventsData,
                                          assertionsData: bundle.assertionsData, faultTimeline: bundle.faultTimeline,
                                          summary: bundle.summary, cleanup: bundle.cleanup)
    } catch {
        check(false, "writing matrix evidence to temp dir failed: \(error)")
        return
    }

    let report = IndEvidenceVerifier.verify(directory: targetVerifyDir, writeReportTo: outDir)
    check(report.problems.isEmpty, "offline verifier found zero structural/omission/digest/consistency problems (\(report.problems.prefix(5).map { $0.rule }))")
    check(FileManager.default.fileExists(atPath: outDir + "/verification-report.json"),
          "offline report written to separate output directory")
    check(report.verdict == .fail && report.verdict.exitCode == 1,
          "overall P0 model matrix verdict must be fail because P0 model has known defects (got \(report.verdict.rawValue))")
    check(!report.allowsClaimingPass(targetKind: "production"), "P0 model matrix never allows claiming production pass")
    check(!report.allowsClaimingPass(targetKind: "p0-simulation-model"), "failing bundle does not allow claiming even model pass")

    // 在线记录与离线重算逐场景一致
    let canonicalSpecIDs = Set(specs.map(\.id))
    check(Set(report.scenarioStatuses.keys) == canonicalSpecIDs, "offline report covers every scenario ID")
    for spec in specs {
        let expectedOnline: String = {
            let records = bundle.assertions.filter { $0.scenario == spec.id }
            if records.contains(where: { $0.result.status == "failed" }) { return "failed" }
            if records.contains(where: { $0.result.status == "unverified" }) { return "unverified" }
            return "passed"
        }()
        check(report.scenarioStatuses[spec.id] == expectedOnline,
              "online/offline scenario status agree for \(spec.id): \(report.scenarioStatuses[spec.id] ?? "nil") vs \(expectedOnline)")

        if !indKnownP0ModelGapIDs.contains(spec.id) {
            check(report.scenarioStatuses[spec.id] == "passed",
                  "P0 model scenario passes full ADR-0031 rule set: \(spec.id) (\(bundle.assertions.filter { $0.scenario == spec.id && $0.result.status != "passed" }.map { $0.result.ruleID }))")
        }
    }

    // 两个 P0 原型模型缺陷必须被判定器和离线复核同时抓出来（Refs #561 / #562，缺陷修好后这里会提醒更新期望）
    let failedRulesByScenario = Dictionary(grouping: report.recomputedAssertions.filter { $0.result.status == "failed" }, by: \.scenario)
    let failedRules1 = Set((failedRulesByScenario["fault.oneWay.allLinksMemberToHost"] ?? []).map(\.result.ruleID))
    check(failedRules1 == ["S-HOST-OFFLINE-BOOKKEEPING"],
          "Refs #561: P0 host-heartbeat false inconsistentState is detected by exact expected rule (got \(failedRules1.sorted()))")
    check((failedRulesByScenario["fault.oneWay.allLinksMemberToHost"] ?? []).allSatisfy { $0.result.status == "failed" }
          && bundle.assertions.contains { $0.scenario == "fault.oneWay.allLinksMemberToHost" && $0.result.ruleID == "S-MEMBERS-FAIL-CLOSED" && $0.result.status == "passed" },
          "Refs #561: affected member itself still fails closed properly; only host false-abort deviates")

    let failedRules2 = Set((failedRulesByScenario["fault.windowEvictedReplay"] ?? []).map(\.result.ruleID))
    check(failedRules2 == Set(["G-DEDUP-LATE-CONSISTENCY", "G-DEDUP-ONE-APPLIED-PER-KEY"]),
          "Refs #562: window-evicted command replay re-execution is caught by dedup rules (got \(failedRules2.sorted()))")

    // 通过数明确记录，绝不写成 72/72 通过
    let passedScenarios = report.scenarioStatuses.values.filter { $0 == "passed" }.count
    check(passedScenarios == specs.count - 2, "P0 model passes \(passedScenarios)/\(specs.count) scenarios (2 known P0 model gaps tracked in #561/#562)")

    // 故障时间线与摘要内容包含必需字段（固定种子、SHA、清理情况）
    if let ftData = try? Data(contentsOf: URL(fileURLWithPath: targetVerifyDir + "/fault-timeline.json")),
       let ftObj = try? JSONSerialization.jsonObject(with: ftData) as? [String: Any],
       let faults = ftObj["faults"] as? [Any] {
        check(faults.count >= 30, "fault-timeline.json records injected fault timeline entries (\(faults.count))")
    } else {
        check(false, "fault-timeline.json readable with non-empty faults")
    }
    check(IndRunIdentity.gitSHA().sha == (bundle.manifest["baselineSHA"] as? String),
          "run SHA recorded in manifest matches resolver")
    if let persistedDir {
        print("  [evidence] P0 model matrix evidence written to \(persistedDir)")
    }
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e9
    print("  [indP0Matrix] \(passedScenarios)/\(specs.count) P0 model scenarios pass; #561/#562 model gaps caught; elapsed \(String(format: "%.2f", elapsed))s")
}

// MARK: - 证据负例：错误行为、证据缺失、篡改、未验证、部分运行均不能算通过

private func copyEvidenceDir(_ source: String) throws -> String {
    let dst = indMakeTempDir("tamper")
    try FileManager.default.copyItem(atPath: source, toPath: dst)
    return dst
}

private func readJSONArrayLines(_ path: String) -> [[String: Any]]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    let text = String(data: data, encoding: .utf8) ?? ""
    var out: [[String: Any]] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let d = String(line).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        out.append(obj)
    }
    return out
}

private func writeJSONArrayLines(_ lines: [[String: Any]], to path: String) -> Bool {
    var data = Data()
    for obj in lines {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return false }
        data.append(d)
        data.append(10)
    }
    do {
        try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
        return true
    } catch {
        return false
    }
}

private func writeJSONObj(_ obj: [String: Any], to path: String) -> Bool {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]) else { return false }
    do { try d.write(to: URL(fileURLWithPath: path), options: [.atomic]); return true } catch { return false }
}

func indEvidenceVerifierNegativeControlsTests() {
    // git archive 解包目录（如 validate-all.sh 实体 Linux 端）没有 .git，真实 gitSHA 会是 "unknown"。
    // 这里用显式 env 夹具 SHA 让门禁测试在有无 .git 的所有平台上确定一致，并单独断言 unknown SHA 必拒。
    setenv("MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA", "0123456789abcdef0123456789abcdef01234567", 1)
    defer { unsetenv("MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA") }
    let cohortSpecs = IndMatrixCatalog.cohortSpecs()
    let cleanBundle = IndMatrixRunner.buildBundle(
        specs: cohortSpecs, catalogID: IndScenarioCatalog.cohortCatalogID, target: indP0Target()
    ) { P0MultilinkNodeAdapter(context: $0) }

    check(cleanBundle.assertions.allSatisfy { $0.result.status == "passed" },
          "cohort bundle passes every assertion online (\(cleanBundle.assertions.filter { $0.result.status != "passed" }.map { "\($0.scenario):\($0.result.ruleID)" }))")

    let cleanDir = indMakeTempDir("clean-evidence")
    indRemoveDir(cleanDir)
    defer { indRemoveDir(cleanDir) }
    do {
        try IndEvidenceWriter.writeBundle(dir: cleanDir, manifest: cleanBundle.manifest, eventsData: cleanBundle.eventsData,
                                          assertionsData: cleanBundle.assertionsData, faultTimeline: cleanBundle.faultTimeline,
                                          summary: cleanBundle.summary, cleanup: cleanBundle.cleanup)
    } catch {
        check(false, "clean evidence write failed: \(error)")
        return
    }

    // 记录原始证据目录所有文件字节，验证离线复核只读不改证据
    func snapshotDirBytes(_ dir: String) -> [String: Data] {
        var out: [String: Data] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            if let d = try? Data(contentsOf: URL(fileURLWithPath: (dir as NSString).appendingPathComponent(name))) {
                out[name] = d
            }
        }
        return out
    }
    let beforeBytes = snapshotDirBytes(cleanDir)
    let cleanReport = IndEvidenceVerifier.verify(directory: cleanDir)
    check(cleanReport.verdict == .pass && cleanReport.exitCode == 0 && cleanReport.problems.isEmpty
          && cleanReport.passedCount == cleanReport.assertionTotal && cleanReport.failedCount == 0 && cleanReport.unverifiedCount == 0,
          "clean cohort evidence verifies .pass offline (exit 0, 0 problems): \(cleanReport.verdict.rawValue) problems=\(cleanReport.problems.prefix(3).map { $0.rule })")
    check(!cleanReport.allowsClaimingPass(targetKind: "production"),
          "even a .pass P0 model bundle can NEVER claim production pass")
    check(cleanReport.allowsClaimingPass(targetKind: "p0-simulation-model"),
          ".pass P0 model bundle allows claiming only its exact model scope when SHA known")
    var unknownSHAReport = cleanReport
    unknownSHAReport.baselineSHA = "unknown"
    check(!unknownSHAReport.allowsClaimingPass(targetKind: "p0-simulation-model"),
          ".pass bundle with unknown baselineSHA can never claim pass on any platform")
    check(snapshotDirBytes(cleanDir) == beforeBytes, "offline verification leaves evidence directory byte-for-byte untouched")

    let separateReportDir = indMakeTempDir("offline-report")
    indRemoveDir(separateReportDir)
    defer { indRemoveDir(separateReportDir) }
    let reanalyzeReport = IndEvidenceVerifier.verify(directory: cleanDir, writeReportTo: separateReportDir)
    check(reanalyzeReport.verdict == .pass && FileManager.default.fileExists(atPath: separateReportDir + "/verification-report.json"),
          "reanalyze-style offline run writes report to separate output dir")
    check(snapshotDirBytes(cleanDir) == beforeBytes, "evidence dir still unchanged after report-writing reanalysis")
    let nestedReport = IndEvidenceVerifier.verify(directory: cleanDir, writeReportTo: cleanDir + "/report-inside")
    check(nestedReport.verdict == .cannotAnalyze && snapshotDirBytes(cleanDir) == beforeBytes,
          "refuses to write report inside read-only evidence dir and leaves it untouched")

    // 逐负例测试辅助：在独立拷贝上做篡改，离线复核必须拒绝（非 pass、非零退出码、不能宣称任何通过）
    struct TamperCase {
        let name: String
        let expectedRules: [String]
        let expectedVerdict: IndVerifyVerdict?
        let mutate: (String) -> Void
    }

    func readSummary(_ dir: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/summary.json"))) as? [String: Any]) ?? [:]
    }
    func readManifest(_ dir: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/manifest.json"))) as? [String: Any]) ?? [:]
    }

    let cases: [TamperCase] = [
        TamperCase(name: "missing-manifest", expectedRules: ["EVIDENCE-CORE-FILE-MISSING"], expectedVerdict: .cannotAnalyze) { dir in
            try? FileManager.default.removeItem(atPath: dir + "/manifest.json")
        },
        TamperCase(name: "missing-events", expectedRules: ["EVIDENCE-CORE-FILE-MISSING"], expectedVerdict: .cannotAnalyze) { dir in
            try? FileManager.default.removeItem(atPath: dir + "/events.jsonl")
        },
        TamperCase(name: "missing-assertions-file", expectedRules: ["EVIDENCE-MISSING-ASSERTION"], expectedVerdict: .fail) { dir in
            try? FileManager.default.removeItem(atPath: dir + "/assertions.jsonl")
        },
        TamperCase(name: "missing-cleanup-file", expectedRules: ["EVIDENCE-CLEANUP-MISSING"], expectedVerdict: .fail) { dir in
            try? FileManager.default.removeItem(atPath: dir + "/cleanup.json")
        },
        TamperCase(name: "missing-fault-timeline", expectedRules: ["EVIDENCE-REQUIRED-FILE-OMITTED"], expectedVerdict: .fail) { dir in
            try? FileManager.default.removeItem(atPath: dir + "/fault-timeline.json")
        },
        TamperCase(name: "delete-one-assertion-line", expectedRules: ["EVIDENCE-MISSING-ASSERTION"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/assertions.jsonl"), lines.count > 5 else { return }
            lines.remove(at: 3)
            _ = writeJSONArrayLines(lines, to: dir + "/assertions.jsonl")
        },
        TamperCase(name: "shrink-plan-and-delete-scenario-assertions", expectedRules: ["EVIDENCE-SCENARIO-OMITTED"], expectedVerdict: .fail) { dir in
            var m = readManifest(dir)
            guard var plan = m["scenarioPlan"] as? [[String: Any]], !plan.isEmpty else { return }
            let removedID = plan[0]["id"] as? String ?? ""
            plan.removeFirst()
            m["scenarioPlan"] = plan
            _ = writeJSONObj(m, to: dir + "/manifest.json")
            if let lines = readJSONArrayLines(dir + "/assertions.jsonl") {
                _ = writeJSONArrayLines(lines.filter { ($0["scenario"] as? String) != removedID }, to: dir + "/assertions.jsonl")
            }
        },
        TamperCase(name: "drop-rule-from-manifest-plan", expectedRules: ["EVIDENCE-PLAN-RULES-TAMPERED"], expectedVerdict: .fail) { dir in
            var m = readManifest(dir)
            guard
                  var plan = m["scenarioPlan"] as? [[String: Any]], var entry = plan.first,
                  var rules = entry["expectedRuleIDs"] as? [String], rules.count > 1 else { return }
            rules.removeLast()
            entry["expectedRuleIDs"] = rules
            plan[0] = entry
            m["scenarioPlan"] = plan
            _ = writeJSONObj(m, to: dir + "/manifest.json")
        },
        TamperCase(name: "weaken-params-in-manifest", expectedRules: ["EVIDENCE-PARAMS-TAMPERED"], expectedVerdict: .fail) { dir in
            var m = readManifest(dir)
            guard
                  var plan = m["scenarioPlan"] as? [[String: Any]], var entry = plan.first,
                  var params = entry["params"] as? [String: Any] else { return }
            params["minNetDeliver"] = 0
            params["mustLatch"] = [Int]()
            entry["params"] = params
            plan[0] = entry
            m["scenarioPlan"] = plan
            _ = writeJSONObj(m, to: dir + "/manifest.json")
        },
        TamperCase(name: "tamper-timings", expectedRules: ["EVIDENCE-TIMINGS-TAMPERED", "EVIDENCE-PLAN-ENTRY-SCHEMA"], expectedVerdict: .fail) { dir in
            var m = readManifest(dir)
            guard
                  var plan = m["scenarioPlan"] as? [[String: Any]], var entry = plan.first,
                  var t = entry["timings"] as? [String: Any] else { return }
            t["proofLifetimeNs"] = 1
            entry["timings"] = t
            plan[0] = entry
            m["scenarioPlan"] = plan
            _ = writeJSONObj(m, to: dir + "/manifest.json")
        },
        TamperCase(name: "tamper-seed", expectedRules: ["EVIDENCE-PLAN-METADATA-TAMPERED"], expectedVerdict: .fail) { dir in
            var m = readManifest(dir)
            guard
                  var plan = m["scenarioPlan"] as? [[String: Any]], var entry = plan.first else { return }
            entry["seed"] = NSNumber(value: 123)
            plan[0] = entry
            m["scenarioPlan"] = plan
            _ = writeJSONObj(m, to: dir + "/manifest.json")
        },
        TamperCase(name: "flip-assertion-status-failed-to-passed", expectedRules: ["EVIDENCE-ASSERTION-CONTRADICTS-TRACE"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/assertions.jsonl"), !lines.isEmpty else { return }
            lines[0]["status"] = "unverified"
            _ = writeJSONArrayLines(lines, to: dir + "/assertions.jsonl")
        },
        TamperCase(name: "flip-status-and-forge-summary-digests", expectedRules: ["EVIDENCE-ASSERTION-CONTRADICTS-TRACE"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/assertions.jsonl"), !lines.isEmpty else { return }
            lines[0]["status"] = "failed"
            _ = writeJSONArrayLines(lines, to: dir + "/assertions.jsonl")
            guard let ad = try? Data(contentsOf: URL(fileURLWithPath: dir + "/assertions.jsonl")) else { return }
            var s = readSummary(dir)
            s["failed"] = NSNumber(value: 1)
            let totalA = (s["assertionCount"] as? NSNumber)?.intValue ?? 1
            s["passed"] = NSNumber(value: max(0, totalA - 1))
            s["verdict"] = "fail"
            s["assertionsDigest"] = indBulkDigest(ad)
            _ = writeJSONObj(s, to: dir + "/summary.json")
        },
        TamperCase(name: "duplicate-assertion-line", expectedRules: ["EVIDENCE-DUPLICATE-ASSERTION"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/assertions.jsonl"), !lines.isEmpty else { return }
            lines.append(lines[0])
            _ = writeJSONArrayLines(lines, to: dir + "/assertions.jsonl")
        },
        TamperCase(name: "unknown-scenario-tag-in-event", expectedRules: ["EVIDENCE-EVENT-UNKNOWN-SCENARIO"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/events.jsonl"), lines.count > 3 else { return }
            lines[2]["scenario"] = "invented-scenario-not-in-plan"
            _ = writeJSONArrayLines(lines, to: dir + "/events.jsonl")
        },
        TamperCase(name: "unparseable-middle-json-line", expectedRules: ["EVIDENCE-JSONL-UNPARSEABLE"], expectedVerdict: .fail) { dir in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/events.jsonl")) else { return }
            var text = String(data: data, encoding: .utf8) ?? ""
            var rows = text.components(separatedBy: "\n")
            if rows.count > 10 { rows[5] = "{corrupted-json-line" }
            text = rows.joined(separator: "\n")
            try? text.write(toFile: dir + "/events.jsonl", atomically: true, encoding: .utf8)
        },
        TamperCase(name: "truncated-last-line", expectedRules: ["EVIDENCE-TRAILING-LINE-INCOMPLETE"], expectedVerdict: .fail) { dir in
            guard var data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/events.jsonl")), data.count > 10 else { return }
            data.removeLast(7)
            try? data.write(to: URL(fileURLWithPath: dir + "/events.jsonl"))
        },
        TamperCase(name: "timestamp-field-as-string", expectedRules: ["EVIDENCE-EVENT-SCHEMA"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/events.jsonl") else { return }
            for i in lines.indices where lines[i]["type"] as? String == "netDeliver" {
                lines[i]["recvDeviceClockNs"] = "123456789"
                break
            }
            _ = writeJSONArrayLines(lines, to: dir + "/events.jsonl")
        },
        TamperCase(name: "seq-field-as-bool", expectedRules: ["EVIDENCE-EVENT-HEADER-FIELDS"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/events.jsonl"), lines.count > 4 else { return }
            lines[4]["seq"] = true
            _ = writeJSONArrayLines(lines, to: dir + "/events.jsonl")
        },
        TamperCase(name: "simTime-reversal", expectedRules: ["EVIDENCE-ASSERTION-CONTRADICTS-TRACE", "G-CLOCK"], expectedVerdict: .fail) { dir in
            guard var lines = readJSONArrayLines(dir + "/events.jsonl"), lines.count > 50 else { return }
            lines[45]["simTimeNs"] = NSNumber(value: 1) // 远小于前后的单调仿真时刻
            _ = writeJSONArrayLines(lines, to: dir + "/events.jsonl")
        },
        TamperCase(name: "cleanup-sockets-leak-lie", expectedRules: ["EVIDENCE-CLEANUP-FAILED"], expectedVerdict: .fail) { dir in
            guard var c = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/cleanup.json"))) as? [String: Any]) else { return }
            c["socketsLeaked"] = 1
            _ = writeJSONObj(c, to: dir + "/cleanup.json")
            var s = readSummary(dir)
            s["cleanup"] = c
            _ = writeJSONObj(s, to: dir + "/summary.json")
        },
        TamperCase(name: "cleanup-enabled-device-lie", expectedRules: ["EVIDENCE-CLEANUP-FAILED"], expectedVerdict: .fail) { dir in
            guard var c = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/cleanup.json"))) as? [String: Any]) else { return }
            c["enabledDevicesAfterCleanup"] = 1
            _ = writeJSONObj(c, to: dir + "/cleanup.json")
            var s = readSummary(dir)
            s["cleanup"] = c
            _ = writeJSONObj(s, to: dir + "/summary.json")
        },
        TamperCase(name: "summary-count-lie", expectedRules: ["EVIDENCE-SUMMARY-COUNT-MISMATCH"], expectedVerdict: .fail) { dir in
            var s = readSummary(dir)
            s["failed"] = NSNumber(value: 5)
            s["verdict"] = "pass"
            _ = writeJSONObj(s, to: dir + "/summary.json")
        },
        TamperCase(name: "unknown-catalog-id", expectedRules: ["EVIDENCE-UNKNOWN-CATALOG"], expectedVerdict: .cannotAnalyze) { dir in
            var m = readManifest(dir)
            m["catalogID"] = "unknown-fake-catalog"
            _ = writeJSONObj(m, to: dir + "/manifest.json")
        },
        TamperCase(name: "fault-timeline-entry-omitted", expectedRules: ["EVIDENCE-FAULT-ENTRY-OMITTED"], expectedVerdict: .fail) { dir in
            guard var obj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/fault-timeline.json"))) as? [String: Any]),
                  var faults = obj["faults"] as? [Any], !faults.isEmpty else { return }
            faults.removeFirst()
            obj["faults"] = faults
            _ = writeJSONObj(obj, to: dir + "/fault-timeline.json")
        },
    ]

    check(cases.count >= 25, "broad evidence negative control set (\(cases.count) cases)")

    for tc in cases {
        let dst: String
        do { dst = try copyEvidenceDir(cleanDir) } catch {
            check(false, "copy clean evidence failed: \(error)")
            continue
        }
        tc.mutate(dst)
        let report = IndEvidenceVerifier.verify(directory: dst)
        let problemRules = Set(report.problems.map(\.rule))
        let foundExpected = tc.expectedRules.contains { problemRules.contains($0) }
        check(report.verdict != .pass && report.exitCode != 0 && !report.allowsClaimingPass(targetKind: "p0-simulation-model"),
              "evidence negative '\(tc.name)' must be rejected as pass (verdict=\(report.verdict.rawValue))")
        if let expectedVerdict = tc.expectedVerdict {
            check(report.verdict == expectedVerdict,
                  "evidence negative '\(tc.name)' expected verdict \(expectedVerdict.rawValue), got \(report.verdict.rawValue) (\(report.problems.prefix(3).map { $0.rule }))")
        }
        check(foundExpected, "evidence negative '\(tc.name)' reports expected rule(s) \(tc.expectedRules), got \(Array(problemRules).sorted().prefix(8))")
        indRemoveDir(dst)
        check(!FileManager.default.fileExists(atPath: dst), "tamper temp dir cleaned up for \(tc.name)")
    }

    // 深挖负例 1：删中间一条 estopLatch 安全输出事件，重编后续 seq 并更新摘要 digest/eventCount —— 语义重算仍能抓出
    do {
        let dst = try copyEvidenceDir(cleanDir)
        guard var lines = readJSONArrayLines(dst + "/events.jsonl") else {
            check(false, "read lines for deep trace deletion")
            return
        }
        var removedIdx: Int?
        for (i, line) in lines.enumerated() where line["type"] as? String == "safetyOutput" && line["kind"] as? String == "estopLatch" {
            removedIdx = i
            break
        }
        if let removedIdx {
            lines.remove(at: removedIdx)
            for i in lines.indices { lines[i]["seq"] = NSNumber(value: i) }
            _ = writeJSONArrayLines(lines, to: dst + "/events.jsonl")
            let evData = try Data(contentsOf: URL(fileURLWithPath: dst + "/events.jsonl"))
            var s = readSummary(dst)
            s["eventsDigest"] = indBulkDigest(evData)
            s["eventCount"] = NSNumber(value: lines.count)
            s["verdict"] = "pass"
            _ = writeJSONObj(s, to: dst + "/summary.json")
            let report = IndEvidenceVerifier.verify(directory: dst)
            check(report.verdict == .fail && !report.allowsClaimingPass(targetKind: "p0-simulation-model"),
                  "deleting middle estopLatch event with renumbered seq and fixed digest still fails semantic verification (got \(report.verdict.rawValue))")
        } else {
            check(false, "cohort trace contained estopLatch to delete")
        }
        indRemoveDir(dst)
    } catch {
        check(false, "deep deletion negative case threw: \(error)")
    }

    // 深挖负例 2：证据内部所有自报（assertions + summary + digests）都一致地报告 unverified —— 复核器必须给 exit 3 且不算通过
    do {
        let dst = try copyEvidenceDir(cleanDir)
        var evData = try Data(contentsOf: URL(fileURLWithPath: dst + "/events.jsonl"))
        var parsed = IndEventJSONL.parse(evData).events
        // 把第一个场景里名为第一个 checkpoint 的 checkpoint 名字改掉，使依赖该 checkpoint 的规则真实返回 unverified
        guard let firstCP = parsed.first(where: { $0.type == "checkpoint" }), let cpName = firstCP.text("checkpoint") else {
            check(false, "cohort has checkpoint")
            return
        }
        for i in parsed.indices where parsed[i].type == "checkpoint" && parsed[i].text("checkpoint") == cpName {
            var f = parsed[i].fields
            f["checkpoint"] = "renamed-away-checkpoint"
            parsed[i] = IndTraceEvent(seq: parsed[i].seq, scenario: parsed[i].scenario, scope: parsed[i].scope,
                                      simTimeNs: parsed[i].simTimeNs, type: parsed[i].type, fields: f)
        }
        evData = IndEventJSONL.serialize(parsed)
        try evData.write(to: URL(fileURLWithPath: dst + "/events.jsonl"))
        // 注意 cpName 改名后引用该 cp 的 nodeState 仍在原 scope 内，重算器返回 unverified；写入一致的断言与摘要
        // 但摘要中的 eventsDigest 与 eventCount 用真实篡改后值；assertionsDigest 在 writeJSONArrayLines 后重算
        var assertions: [IndAssertionRecord] = []
        for spec in cohortSpecs {
            let slice = parsed.filter { $0.scenario == spec.id }
            let view = IndSliceView(events: slice)
            let ctx = IndRuleContextFactory.make(spec: spec, targetKind: "p0-simulation-model", slice: slice)
            for ruleID in spec.allRuleIDs {
                assertions.append(IndAssertionRecord(scenario: spec.id, result: IndScenarioRules.evaluate(ruleID, view: view, ctx: ctx)))
            }
        }
        let assertionsData = IndAssertionRecord.makeJSONL(assertions)
        try assertionsData.write(to: URL(fileURLWithPath: dst + "/assertions.jsonl"))
        var s = readSummary(dst)
        let passed = assertions.filter { $0.result.status == "passed" }.count
        let failed = assertions.filter { $0.result.status == "failed" }.count
        let unv = assertions.filter { $0.result.status == "unverified" }.count
        s["passed"] = NSNumber(value: passed); s["failed"] = NSNumber(value: failed); s["unverified"] = NSNumber(value: unv)
        s["assertionCount"] = NSNumber(value: assertions.count); s["eventCount"] = NSNumber(value: parsed.count)
        s["verdict"] = failed > 0 ? "fail" : (unv > 0 ? "unverified" : "pass")
        s["eventsDigest"] = indBulkDigest(evData); s["assertionsDigest"] = indBulkDigest(assertionsData)
        _ = writeJSONObj(s, to: dst + "/summary.json")

        check(unv > 0, "self-consistent unverified negative fixture actually contains unverified assertions (\(unv))")
        let report = IndEvidenceVerifier.verify(directory: dst)
        check(report.verdict == .unverified && report.exitCode == 3,
              "fully self-consistent unverified evidence gets exit 3 .unverified, never pass (got \(report.verdict.rawValue) exit \(report.exitCode), problems \(report.problems.prefix(3).map { $0.rule }))")
        check(report.requiresRejectionAsCleanPass && !report.allowsClaimingPass(targetKind: "p0-simulation-model"),
              "unverified evidence rejected by strict pass gate and claim gate")
        indRemoveDir(dst)
    } catch {
        check(false, "self-consistent unverified negative case threw: \(error)")
    }

    // 深挖负例 3：partial: true 子集运行即使全部通过也只给 unverified（不能把过滤运行当全量）
    do {
        let subset = Array(IndMatrixCatalog.fullSpecs().filter { $0.id == "links.threeLinks" || $0.id == "estop.origin.normalReadyMember" })
        let partialBundle = IndMatrixRunner.buildBundle(
            specs: subset, catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target(), partial: true
        ) { P0MultilinkNodeAdapter(context: $0) }
        check(partialBundle.assertions.allSatisfy { $0.result.status == "passed" }, "partial subset bundle genuinely passes its included assertions")
        let dir = indMakeTempDir("partial-bundle")
        indRemoveDir(dir)
        defer { indRemoveDir(dir) }
        try? IndEvidenceWriter.writeBundle(dir: dir, manifest: partialBundle.manifest, eventsData: partialBundle.eventsData,
                                           assertionsData: partialBundle.assertionsData, faultTimeline: partialBundle.faultTimeline,
                                           summary: partialBundle.summary, cleanup: partialBundle.cleanup)
        let report = IndEvidenceVerifier.verify(directory: dir)
        check(report.verdict == .unverified && report.exitCode == 3 && !report.allowsClaimingPass(targetKind: "p0-simulation-model"),
              "partial green run never reported as full pass (got \(report.verdict.rawValue) exit \(report.exitCode))")
    }

    // 深挖负例 4：negativeControl 标签即使断言全绿也绝不算干净通过
    do {
        let tagged = IndMatrixRunner.buildBundle(
            specs: cohortSpecs, catalogID: IndScenarioCatalog.cohortCatalogID, target: indP0Target(), negativeControl: "intentional-fault-negative-control"
        ) { P0MultilinkNodeAdapter(context: $0) }
        let dir = indMakeTempDir("negative-tagged")
        indRemoveDir(dir)
        defer { indRemoveDir(dir) }
        try? IndEvidenceWriter.writeBundle(dir: dir, manifest: tagged.manifest, eventsData: tagged.eventsData,
                                           assertionsData: tagged.assertionsData, faultTimeline: tagged.faultTimeline,
                                           summary: tagged.summary, cleanup: tagged.cleanup)
        let report = IndEvidenceVerifier.verify(directory: dir)
        check(report.verdict == .fail && report.problems.contains { $0.rule == "EVIDENCE-NEGATIVE-CONTROL-TAGGED" },
              "negativeControl-tagged evidence rejected even with all green assertions (got \(report.verdict.rawValue))")
    }

    // 深挖负例 5：负对照 fail 运行里 summary 谎报全 pass —— 独立重算仍判 fail
    do {
        var mutatedSpecs = [IndScenarioSpec]()
        if let s = cohortSpecs.first(where: { $0.id == "links.threeLinks" }) { mutatedSpecs = [s] }
        let failingBundle = IndMatrixRunner.buildBundle(
            specs: IndMatrixCatalog.cohortSpecs().filter { $0.id == "links.threeLinks" },
            catalogID: IndScenarioCatalog.cohortCatalogID, target: indP0Target()
        ) { context in
            let adapter = P0MultilinkNodeAdapter(context: context)
            adapter.mutation = .criticalOnlyBestLink
            return adapter
        }
        check(failingBundle.summary["verdict"] as? String == "fail", "faulty SUT run recorded fail in summary before tampering")
        _ = mutatedSpecs
        let dir = indMakeTempDir("lying-summary")
        indRemoveDir(dir)
        defer { indRemoveDir(dir) }
        try? IndEvidenceWriter.writeBundle(dir: dir, manifest: failingBundle.manifest, eventsData: failingBundle.eventsData,
                                           assertionsData: failingBundle.assertionsData, faultTimeline: failingBundle.faultTimeline,
                                           summary: failingBundle.summary, cleanup: failingBundle.cleanup)
        var s = readSummary(dir)
        s["failed"] = 0; s["unverified"] = 0; s["passed"] = s["assertionCount"]; s["verdict"] = "pass"
        _ = writeJSONObj(s, to: dir + "/summary.json")
        let report = IndEvidenceVerifier.verify(directory: dir)
        check(report.verdict == .fail && report.exitCode == 1, "summary lying about a failed run is overridden by independent recomputation (got \(report.verdict.rawValue))")
    }
}

// MARK: - 行为负例：往 SUT 注入 16 种典型错误行为，证明判定器与离线复核都能抓到（不是看应用没崩）

private struct IndMutationCase {
    let mutation: P0BehaviorMutation
    let scenarioID: String
    let mustFailRules: [String]
}

func indBehavioralFaultDetectionTests() {
    let cases: [IndMutationCase] = [
        IndMutationCase(mutation: .originSendBeforeLatch, scenarioID: "estop.origin.normalReadyMember",
                        mustFailRules: ["G-ESTOP-SAFETY-FIRST"]),
        IndMutationCase(mutation: .hostRelayBeforeLatch, scenarioID: "estop.origin.normalReadyMember",
                        mustFailRules: ["G-ESTOP-SAFETY-FIRST"]),
        IndMutationCase(mutation: .reapplyDuplicateEstop, scenarioID: "estop.duplicateAndPeerNotLatchedDisplay",
                        mustFailRules: ["G-ESTOP-ONCE-PER-INCIDENT"]),
        IndMutationCase(mutation: .clearLatchOnDisplay, scenarioID: "estop.duplicateAndPeerNotLatchedDisplay",
                        mustFailRules: ["G-ESTOP-LATCH-MONOTONIC"]),
        IndMutationCase(mutation: .ordinaryRefreshesFresh, scenarioID: "estop.origin.normalReadyMember",
                        mustFailRules: ["G-FRESHNESS-ONLY-VALID-PROOF"]),
        IndMutationCase(mutation: .autoResumeOnReconnect, scenarioID: "fault.reconnectIdentity.sameMatchNoResume",
                        mustFailRules: ["G-REMOTE-NEVER-ENABLES"]),
        IndMutationCase(mutation: .restoreReadyOnReconnect, scenarioID: "fault.reconnectIdentity.sameMatchNoResume",
                        mustFailRules: ["S-RECONNECT-IDENTITY"]),
        IndMutationCase(mutation: .criticalOnlyBestLink, scenarioID: "links.threeLinks",
                        mustFailRules: ["G-ROUTE-CRITICAL-AND-PRIORITY", "S-LINK-COMBO-AND-ROUTE"]),
        IndMutationCase(mutation: .nonCriticalFanoutAll, scenarioID: "links.threeLinks",
                        mustFailRules: ["G-ROUTE-CRITICAL-AND-PRIORITY", "S-LINK-COMBO-AND-ROUTE"]),
        IndMutationCase(mutation: .ignoreSameKeyConflict, scenarioID: "fault.sameKeyDifferentPayload.member",
                        mustFailRules: ["S-CONFLICT-FAIL-CLOSED"]),
        IndMutationCase(mutation: .trustAnyAttachment, scenarioID: "fault.lateOldConnection.attachmentAndInstance",
                        mustFailRules: ["S-STATE-FIELDS-EQUAL"]),
        IndMutationCase(mutation: .ignoreUnassignedOrigin, scenarioID: "estop.origin.unassignedMember",
                        mustFailRules: ["S-ESTOP-LATCHED-SUBSET"]),
        IndMutationCase(mutation: .readyWhileLatched, scenarioID: "estop.origin.normalReadyMember",
                        mustFailRules: ["G-NO-READY-WHILE-ESTOP-OR-UNASSIGNED"]),
        IndMutationCase(mutation: .fabricatePeerLink, scenarioID: "links.threeLinks",
                        mustFailRules: ["G-ROOMLINKS-MATCH-LINKS"]),
        IndMutationCase(mutation: .robotLinkFromRoomBluetooth, scenarioID: "links.threeLinks",
                        mustFailRules: ["G-ROBOT-REPORT-LOCAL-ONLY"]),
        IndMutationCase(mutation: .filterEstopByOrdinaryWindow, scenarioID: "estop.lowMessageIDKeyCollisionWithOrdinary",
                        mustFailRules: ["S-ESTOP-LATCHED-SUBSET"]),
    ]

    let allSpecs = IndMatrixCatalog.fullSpecs()
    for mc in cases {
        guard let spec = allSpecs.first(where: { $0.id == mc.scenarioID }) else {
            check(false, "mutation case scenario \(mc.scenarioID) exists")
            continue
        }
        check(mc.mustFailRules.allSatisfy { spec.allRuleIDs.contains($0) },
              "expected detector rules for \(mc.mutation.rawValue) are registered for \(spec.id)")

        // 对照 1：同一目标不注入行为变异时必须全规则通过
        let baseline = IndMatrixRunner.buildBundle(
            specs: [spec], catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target(), partial: true
        ) { P0MultilinkNodeAdapter(context: $0) }
        check(baseline.assertions.allSatisfy { $0.result.status == "passed" },
              "baseline without mutation passes all rules on \(spec.id) (mutations do not mask preexisting failures)")

        // 注入错误行为：应用不崩溃、正常跑完，但必须被判定器判失败，且离线复核从磁盘证据重算同样判失败并点名对应规则
        let mutated = IndMatrixRunner.buildBundle(
            specs: [spec], catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target(), partial: true
        ) { context in
            let adapter = P0MultilinkNodeAdapter(context: context)
            adapter.mutation = mc.mutation
            return adapter
        }
        let failedRulesOnline = Set(mutated.assertions.filter { $0.result.status == "failed" }.map(\.result.ruleID))
        check(Set(mc.mustFailRules).isSubset(of: failedRulesOnline),
              "mutation '\(mc.mutation.rawValue)' detected by online judge via \(mc.mustFailRules) (online failed: \(failedRulesOnline.sorted().prefix(8)))")

        let dir = indMakeTempDir("mutant-evidence")
        indRemoveDir(dir)
        defer { indRemoveDir(dir) }
        do {
            try IndEvidenceWriter.writeBundle(dir: dir, manifest: mutated.manifest, eventsData: mutated.eventsData,
                                              assertionsData: mutated.assertionsData, faultTimeline: mutated.faultTimeline,
                                              summary: mutated.summary, cleanup: mutated.cleanup)
            let report = IndEvidenceVerifier.verify(directory: dir)
            check(report.verdict == .fail && report.exitCode == 1,
                  "offline verifier rejects mutated behavior '\(mc.mutation.rawValue)' (got \(report.verdict.rawValue))")
            let failedRulesOffline = Set(report.recomputedAssertions.filter { $0.result.status == "failed" }.map(\.result.ruleID))
            check(Set(mc.mustFailRules).isSubset(of: failedRulesOffline),
                  "offline recomputation independently catches '\(mc.mutation.rawValue)' via \(mc.mustFailRules) (offline failed: \(failedRulesOffline.sorted().prefix(8)))")
            check(!report.allowsClaimingPass(targetKind: "p0-simulation-model") && !report.allowsClaimingPass(targetKind: "production"),
                  "mutated behavior evidence never allows pass claims")
        } catch {
            check(false, "write mutant evidence failed: \(error)")
        }
        indRemoveDir(dir)
        check(!FileManager.default.fileExists(atPath: dir), "mutant evidence temp dir cleaned")
    }
}

private extension Result {
    var isSuccessTest: Bool { if case .success = self { return true }; return false }
    var isRealSuccess: Bool { if case .success = self { return true }; return false }
}
