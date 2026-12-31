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
    runTest("indStaleAttachmentGateRuleUnit", indStaleAttachmentGateRuleUnitTests)
    runTest("indEvidenceRunIdentitySHA", indEvidenceRunIdentitySHATests)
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
        (9, "旧连接迟到消息", ["fault.lateOldConnection.attachmentAndInstance", "fault.lateOldConnection.linkInstanceReplaceKeepsSiblings",
                            "fault.lateOldConnection.delayedOldReadyRevivesNothing", "fault.lateOldConnection.newAttachmentFrameBeforeRejoinHandshake"]),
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

// MARK: - 完整 P0 模型矩阵 + 离线复核（72 个场景全部通过；#561 / #562 两个 P0 模型缺陷已修复，由负向变异回归守着）

/// 原 72 个场景的 ID（任务一 10 + 任务二 34 + 任务三急停 21 + 安全 7）。目录今后加场景时，这 72 个仍单独计数、单独报告。
private let indOriginalP0MatrixIDs: [String] = [
    "links.onlyEthernet", "links.onlyWiFi", "links.onlyBluetooth", "links.ethernetWiFi", "links.ethernetBluetooth",
    "links.wifiBluetooth", "links.threeLinks", "links.mixedPerDeviceA", "links.mixedPerDeviceB", "links.unassociatedAndRadioOnlyWiFi",
    "fault.singleLinkLoss.ethernet", "fault.singleLinkLoss.wifi", "fault.singleLinkLoss.bluetooth",
    "fault.twoLinkLoss.ethernetWiFi", "fault.twoLinkLoss.ethernetBluetooth", "fault.twoLinkLoss.wifiBluetooth",
    "fault.allLinksHardLoss.member2", "fault.allMembersLinkLoss.HostAbort", "fault.silentBlackholeTimeout",
    "fault.oneWay.allLinksMemberToHost", "fault.oneWay.singleLinkContinues",
    "fault.flapping.singleLinkWhileTwoHealthy", "fault.flapping.twoLinksAlternatingWhileBtSteady",
    "fault.delayJitterLossReorder.moderateContinues", "fault.delayJitterLossReorder.staleLateIgnored", "fault.lossStormAllLinksTimeout",
    "fault.triplicateFanout.nonIdempotentDedup", "fault.duplicateMatchStartAfterAbort", "fault.windowEvictedReplay",
    "fault.sameKeyDifferentPayload.member", "fault.sameKeyDifferentPayload.hostCommand",
    "fault.lateOldConnection.attachmentAndInstance", "fault.lateOldConnection.linkInstanceReplaceKeepsSiblings",
    "fault.staleHeartbeat.replayLowSeqForgedExpiredOldAttachment",
    "fault.hostExit.gracefulClose", "fault.hostExit.crashSocketClosed", "fault.hostExit.crashSilentTimeout",
    "fault.slowMember.blockedWriteAndBoundedBacklog",
    "fault.reconnectIdentity.sameMatchNoResume", "fault.reconnectIdentity.newerMatchNotJoined", "fault.reconnectIdentity.wrongMembershipRejected",
    "fault.version.v1BytesToV2NodeClosesOnlyThatLink", "fault.version.unknownVersionsZeroTo255", "fault.version.unknownAndMissingCapabilityBits",
    "estop.origin.host", "estop.origin.normalReadyMember", "estop.origin.unassignedMember", "estop.origin.assignedNotReadyMember",
    "estop.origin.hostUnassigned",
    "estop.phase.lobby", "estop.phase.countdown", "estop.phase.auto", "estop.phase.transition", "estop.phase.teleop",
    "estop.phase.finished", "estop.phase.lobbyAfterFinished",
    "estop.simultaneousMultiple", "estop.highOrdinarySeqBeforeAndAfter", "estop.lowMessageIDKeyCollisionWithOrdinary",
    "estop.linkSwitchDuringPropagation", "estop.duplicateAndPeerNotLatchedDisplay", "estop.manualResetOldDupAndNewLatch",
    "estop.isolation.priorIncidentCatchup", "estop.isolation.localTriggerThenSyncLatchesOthers",
    "estop.isolation.localTriggerManualResetSuppressesOldCatchup",
    "safety.estopBeforeNetwork.originWritesBlocked", "safety.estopBeforeNetwork.hostRelayWritesBlocked",
    "safety.returnAndLifecycleNotBlockedByNetwork", "safety.noRemoteResetForceEnableOrAutoResume",
    "safety.robotLinkIndependentOfRoomLinks", "safety.stationAndReadyStateMachine", "safety.nonHostCannotForgeHostAuthority",
]

/// 测试侧附加断言（#561）：房主不得被成员在途的落后心跳误停。独立判定规则在这几个场景里只核对成员续赛，
/// 修复前房主被误停却没有一条规则报红，所以这里直接查各节点的终态。返回发现的问题，空数组表示通过。
private func indFalseHostStopProblems(_ events: [IndTraceEvent], scenario: String,
                                      healthyMembers: [UInt32], offlineMembers: [UInt32]) -> [String] {
    var last: [UInt32: IndNodeSnapshot] = [:]
    for e in events where e.scenario == scenario && e.type == "nodeState" {
        if let nodeRaw = e.uint("node"), let snap = IndNodeSnapshot.fromTraceFields(e.fields) {
            last[UInt32(truncatingIfNeeded: nodeRaw)] = snap
        }
    }
    func describe(_ id: UInt32) -> String {
        guard let s = last[id] else { return "node \(id) has no snapshot" }
        return "node \(id) stage=\(s.stage) enabled=\(s.localEnabled) state=\(s.localMatchState) matchID=\(s.matchID.map(String.init) ?? "nil") reason=\(s.localAbortReason ?? "nil") ready=\(s.isReady)/\(s.readyConsent) participants=\(s.participantIDs)"
    }
    var problems: [String] = []
    for id in [UInt32(1)] + healthyMembers {
        guard let s = last[id] else { problems.append("\(scenario): missing final snapshot for node \(id)"); continue }
        if s.localAbortReason != nil || !s.localEnabled || s.matchID == nil || s.localMatchState != "running" {
            problems.append("\(scenario): healthy node falsely stopped — \(describe(id))")
        }
    }
    for id in offlineMembers {
        guard let s = last[id] else { problems.append("\(scenario): missing final snapshot for node \(id)"); continue }
        if s.localEnabled || s.matchID != nil || s.isReady || s.readyConsent
            || !(s.localAbortReason?.contains("heartbeatExpired") ?? false) {
            problems.append("\(scenario): offline member not fail-closed — \(describe(id))")
        }
    }
    let expectedParticipants = [1] + healthyMembers.map(Int.init)
    if let host = last[1], Set(host.participantIDs) != Set(expectedParticipants) {
        problems.append("\(scenario): host participants \(host.participantIDs) != \(expectedParticipants)")
    }
    return problems
}

/// 测试侧附加断言（#562）：seed 2213 里成员 2 的 Ready 命令被挤出窗口后重放，房主只能执行一次，
/// 之后每份副本都按重复命令返回首次结果，房主 revision 不再前进。返回发现的问题，空数组表示通过。
private func indEvictedReplayProblems(_ events: [IndTraceEvent], scenario: String) -> [String] {
    let slice = events.filter { $0.scenario == scenario }
    let readyDecisions = slice.filter {
        $0.type == "msgDecision" && $0.uint("node") == 1 && $0.uint("from") == 2 && $0.text("msgKind") == "ready"
    }
    guard let first = readyDecisions.first else { return ["\(scenario): host never adjudicated a member ready command"] }
    guard let key = first.text("messageKey"), first.text("decision") == "applied" else {
        return ["\(scenario): first ready copy was \(first.text("decision") ?? "nil"), expected applied"]
    }
    var problems: [String] = []
    let replays = readyDecisions.filter { $0.seq != first.seq }
    let revisionAfterFirst = slice.first {
        $0.type == "nodeState" && $0.uint("node") == 1 && $0.seq > first.seq
    }?.uint("revision")
    let finalRevision = slice.last(where: { $0.type == "nodeState" && $0.uint("node") == 1 })?.uint("revision")
    if replays.count < 5 { problems.append("\(scenario): expected at least 5 replayed copies of the evicted ready command, saw \(replays.count)") }
    for e in replays {
        guard e.text("messageKey") == key, e.text("decision") == "duplicate" else {
            problems.append("\(scenario): replayed ready copy at seq \(e.seq) adjudicated \(e.text("decision") ?? "nil")")
            continue
        }
        let expected = revisionAfterFirst.map { "replayedCommandResult:applied:revision=\($0)" }
        if e.text("reason") != expected {
            problems.append("\(scenario): replayed ready copy at seq \(e.seq) returned '\(e.text("reason") ?? "")', expected \(expected ?? "nil")")
        }
    }
    if finalRevision != revisionAfterFirst {
        problems.append("\(scenario): host revision moved after the replays (\(revisionAfterFirst.map(String.init) ?? "nil") -> \(finalRevision.map(String.init) ?? "nil"))")
    }
    return problems
}

func indP0ModelFullMatrixOfflineVerifiedTests() {
    let specs = IndMatrixCatalog.fullSpecs()
    let specIDs = Set(specs.map(\.id))
    check(indOriginalP0MatrixIDs.count == 72 && Set(indOriginalP0MatrixIDs).count == 72
              && indOriginalP0MatrixIDs.allSatisfy(specIDs.contains),
          "catalog still contains every one of the original 72 P0 scenarios; current catalog has \(specs.count)")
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
    let bundleSource = (bundle.manifest["shaSource"] as? String) ?? ""
    let bundleSHA = (bundle.manifest["baselineSHA"] as? String) ?? ""
    let identityTrusted = IndRunIdentity.isTrustedEvidenceSource(bundleSource) && !bundleSHA.isEmpty && bundleSHA != "unknown"
    let expectedIdentityVerdict: IndVerifyVerdict = identityTrusted ? .pass : .unverified
    check(report.damagedProblems.isEmpty, "offline verifier found zero structural/omission/digest/consistency problems (\(report.damagedProblems.prefix(5).map { $0.rule }))")
    if identityTrusted {
        check(report.problems.isEmpty, "trusted identity bundle has zero verifier problems (\(report.problems.map { $0.rule }))")
    } else {
        check(report.problems.contains { $0.rule == "EVIDENCE-UNTRUSTED-SHA-SOURCE" && !$0.damaged },
              "untrusted identity bundle explicitly flagged by EVIDENCE-UNTRUSTED-SHA-SOURCE")
    }
    check(FileManager.default.fileExists(atPath: outDir + "/verification-report.json"),
          "offline report written to separate output directory")
    check(report.verdict == expectedIdentityVerdict && report.verdict.exitCode == expectedIdentityVerdict.exitCode,
          "P0 model matrix verdict is pass with trusted identity and unverified without it (got \(report.verdict.rawValue), source=\(bundleSource))")
    check(report.failedCount == 0 && report.unverifiedCount == 0 && report.passedCount == report.assertionTotal,
          "offline recomputation passes every assertion (\(report.passedCount)/\(report.assertionTotal), failed \(report.failedCount), unverified \(report.unverifiedCount))")
    check(!report.allowsClaimingPass(targetKind: "production"), "P0 model matrix never allows claiming production pass")
    check(report.allowsClaimingPass(targetKind: "p0-simulation-model") == identityTrusted,
          "P0 model allowsClaimingPass is true iff shaSource is trusted (source=\(bundleSource), allow=\(report.allowsClaimingPass(targetKind: "p0-simulation-model")))")
    if let summaryData = try? Data(contentsOf: URL(fileURLWithPath: targetVerifyDir + "/summary.json")),
       let summaryObj = (try? JSONSerialization.jsonObject(with: summaryData)) as? [String: Any] {
        check((summaryObj["verdict"] as? String) == expectedIdentityVerdict.rawValue
              && (identityTrusted || summaryObj["verdict"] as? String != "pass"),
              "persisted summary.json verdict matches identity trust (\(String(describing: summaryObj["verdict"])))")
    } else {
        check(false, "summary.json readable for identity verdict check")
    }

    // 落盘留证时，对归档位置的那一份再做一次只读离线复核，报告留在证据目录旁边，供独立验收对照
    if let persistedDir, let exportRoot = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_EVIDENCE_DIR"] {
        try? FileManager.default.createDirectory(atPath: (exportRoot as NSString).appendingPathComponent("offline-reports"),
                                                 withIntermediateDirectories: true)
        let reportDir = (exportRoot as NSString).appendingPathComponent("offline-reports/p0-model-matrix")
        indRemoveDir(reportDir)
        let archived = IndEvidenceVerifier.verify(directory: persistedDir, writeReportTo: reportDir)
        check(archived.verdict == expectedIdentityVerdict && archived.damagedProblems.isEmpty
              && archived.scenarioStatuses == report.scenarioStatuses
              && archived.passedCount == report.passedCount && archived.failedCount == 0 && archived.unverifiedCount == 0
              && archived.allowsClaimingPass(targetKind: "p0-simulation-model") == identityTrusted,
              "archived P0 matrix evidence re-verifies expected identity-aware verdict at archive location with identical scenario statuses (got \(archived.verdict.rawValue), \(archived.problems.prefix(3).map { $0.rule }))")
        check(FileManager.default.fileExists(atPath: reportDir + "/verification-report.json"),
              "archived offline report written beside the evidence")
    }

    // 在线记录与离线重算逐场景、逐条规则一致，且每条都通过
    check(Set(report.scenarioStatuses.keys) == specIDs, "offline report covers every scenario ID")
    let statusesByScenario = Dictionary(grouping: report.recomputedAssertions, by: \.scenario)
    for spec in specs {
        let records = bundle.assertions.filter { $0.scenario == spec.id }
        let expectedOnline: String = {
            if records.contains(where: { $0.result.status == "failed" }) { return "failed" }
            if records.contains(where: { $0.result.status == "unverified" }) { return "unverified" }
            return "passed"
        }()
        check(report.scenarioStatuses[spec.id] == expectedOnline,
              "online/offline scenario status agree for \(spec.id): \(report.scenarioStatuses[spec.id] ?? "nil") vs \(expectedOnline)")
        let offlineStatuses = Dictionary((statusesByScenario[spec.id] ?? []).map { ($0.result.ruleID, $0.result.status) },
                                         uniquingKeysWith: { first, _ in first })
        let ruleMismatches = records.filter { offlineStatuses[$0.result.ruleID] != $0.result.status }
            .map { "\($0.result.ruleID): online \($0.result.status) / offline \(offlineStatuses[$0.result.ruleID] ?? "missing")" }
        check(ruleMismatches.isEmpty && offlineStatuses.count == records.count,
              "online and offline agree rule by rule for \(spec.id) (\(records.count) rules; \(ruleMismatches))")
        let notPassed = records.filter { $0.result.status != "passed" }.map { "\($0.result.ruleID):\($0.result.status)" }
        check(expectedOnline == "passed" && notPassed.isEmpty,
              "P0 model scenario passes full ADR-0031 rule set: \(spec.id) (\(notPassed))")
    }

    // Refs #561 / #562：两个原缺陷场景全规则通过；修复前判红的三条规则逐条点名
    for (scenario, formerlyFailed) in [("fault.oneWay.allLinksMemberToHost", ["S-HOST-OFFLINE-BOOKKEEPING"]),
                                       ("fault.windowEvictedReplay", ["G-DEDUP-LATE-CONSISTENCY", "G-DEDUP-ONE-APPLIED-PER-KEY"])] {
        let statuses = Dictionary((statusesByScenario[scenario] ?? []).map { ($0.result.ruleID, $0.result.status) },
                                  uniquingKeysWith: { first, _ in first })
        check(formerlyFailed.allSatisfy { statuses[$0] == "passed" },
              "\(scenario): rules that used to catch the P0 model defect now pass — \(formerlyFailed.map { "\($0)=\(statuses[$0] ?? "missing")" })")
        check(!(statusesByScenario[scenario] ?? []).contains { $0.result.status != "passed" },
              "\(scenario): no failing or unverified rule remains (\((statusesByScenario[scenario] ?? []).filter { $0.result.status != "passed" }.map { $0.result.ruleID }))")
    }

    // Refs #561：房主不再被成员在途的落后心跳误停；真正离线的成员照旧标离线、清 Ready、移出当前局。
    // seed 2204 是单子里的固定复现；seed 2208（延迟抖动）修复前房主同样被误停，只是没有规则看房主。
    let seed2204Problems = indFalseHostStopProblems(bundle.canonicalEvents, scenario: "fault.oneWay.allLinksMemberToHost",
                                                     healthyMembers: [3, 4, 5, 6], offlineMembers: [2])
    check(seed2204Problems.isEmpty,
          "Refs #561 seed 2204: host and members 3-6 keep running; member 2 is offline, disabled, not Ready, out of the match (\(seed2204Problems))")
    let seed2208Problems = indFalseHostStopProblems(bundle.canonicalEvents, scenario: "fault.delayJitterLossReorder.moderateContinues",
                                                     healthyMembers: [2, 3, 4, 5, 6], offlineMembers: [])
    check(seed2208Problems.isEmpty,
          "Refs #561 seed 2208: host keeps running through delay/jitter/loss too (\(seed2208Problems))")

    // Refs #562：窗口淘汰后重放的 Ready 命令只返回首次结果，不再次执行
    let replayProblems = indEvictedReplayProblems(bundle.canonicalEvents, scenario: "fault.windowEvictedReplay")
    check(replayProblems.isEmpty, "Refs #562 seed 2213: evicted ready command executes once, replays return the first result (\(replayProblems))")

    // 旧连接迟到帧（seed 2216）：#584 起 G-STALE-ATTACHMENT-REJECTED 与 S-ATTACHMENT-GATE-ACCOUNTING 已在上面判过；
    // 这里再保留一份不经规则评估器的直接核对，双保险确认投给房主的旧 attachment 帧全在副本裁决前被拒
    let oldFrameProblems = indOldAttachmentFramesRejectedProblems(bundle.canonicalEvents,
                                                                   scenario: "fault.lateOldConnection.attachmentAndInstance")
    check(oldFrameProblems.isEmpty,
          "seed 2216: every old-attachment frame reaching the host is rejected before replay handling (\(oldFrameProblems))")

    // 通过数：原 72 个单独报告，目录若已加场景则完整矩阵也必须全过
    let originalPassed = indOriginalP0MatrixIDs.filter { report.scenarioStatuses[$0] == "passed" }.count
    check(originalPassed == 72, "all 72 original P0 model scenarios pass (got \(originalPassed)/72)")
    let passedScenarios = report.scenarioStatuses.values.filter { $0 == "passed" }.count
    check(passedScenarios == specs.count && specs.count >= 72, "latest full matrix passes \(passedScenarios)/\(specs.count)")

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
    print("  [indP0Matrix] \(passedScenarios)/\(specs.count) P0 model scenarios pass (original 72: \(originalPassed)/72); verdict \(report.verdict.rawValue); elapsed \(String(format: "%.2f", elapsed))s")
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
    // 这里通过参数显式注入夹具 SHA（跨平台无 setenv 调用）让门禁测试在有无 .git 的平台都确定一致，并单独断言 unknown SHA 必拒。
    let cohortSpecs = IndMatrixCatalog.cohortSpecs()
    let cleanBundle = IndMatrixRunner.buildBundle(
        specs: cohortSpecs, catalogID: IndScenarioCatalog.cohortCatalogID, target: indP0Target(),
        baselineSHAOverride: "0123456789abcdef0123456789abcdef01234567"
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

// MARK: - 行为负例：往 SUT 注入典型错误行为（含 #561 / #562 的原错误行为、#584 的伪造标签对照），证明判定器与离线复核都能抓到（不是看应用没崩）

private struct IndMutationCase {
    let mutation: P0BehaviorMutation
    let scenarioID: String
    let mustFailRules: [String]
    /// 这条变异下必须照样通过的规则：用来点明哪些判据对它是瞎的，证明各判据互补而不是重复
    var mustPassRules: [String] = []
}

/// 测试侧附加断言：投给房主的旧 attachment 帧必须在副本裁决之前就被拒绝。
/// #584 起这件事由独立规则 G-STALE-ATTACHMENT-REJECTED / S-ATTACHMENT-GATE-ACCOUNTING 判定（在线与离线重算都走规则）；
/// 这里保留一份不经规则评估器、直接读 trace 的同口径核对，给矩阵里的 seed 2216 再对一遍。返回发现的问题，空数组表示通过。
private func indOldAttachmentFramesRejectedProblems(_ events: [IndTraceEvent], scenario: String,
                                                     member: UInt32 = 2) -> [String] {
    let slice = events.filter { $0.scenario == scenario }
    guard let start = slice.first(where: { $0.type == "checkpoint" && $0.text("checkpoint") == "beforeOldFrames" })?.seq else {
        return ["\(scenario): missing beforeOldFrames checkpoint"]
    }
    let currentAttachment = slice.last(where: {
        $0.type == "nodeState" && $0.seq < start && $0.uint("node") == UInt64(member)
    })?.uint("attachmentID")
    guard let currentAttachment else { return ["\(scenario): member \(member) has no snapshot before beforeOldFrames"] }
    var problems: [String] = []
    var rejected = 0
    for e in slice where e.seq > start && e.type == "msgDecision" && e.uint("node") == 1 && e.uint("from") == UInt64(member) {
        guard let attachment = e.uint("attachmentID"), attachment != currentAttachment else { continue }
        if e.text("decision") == "rejected" {
            rejected += 1
        } else {
            problems.append("\(scenario): frame with old attachment \(attachment) (\(e.text("msgKind") ?? ""), messageID \(e.uint("messageID") ?? 0)) reached adjudication as '\(e.text("decision") ?? "")' at seq \(e.seq)")
        }
    }
    if rejected == 0 && problems.isEmpty {
        problems.append("\(scenario): no old-attachment frame reached the host after beforeOldFrames (non-vacuity failed)")
    }
    return problems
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
        // #584：放行 attachment 不匹配的帧，由两条直接判据抓——G-STALE-ATTACHMENT-REJECTED 逐帧看裁决，
        // S-ATTACHMENT-GATE-ACCOUNTING 对接收端自己的计数。三个场景是三种旧帧形态：
        // 伪造帧且编号落在窗口外（2216，修好 #562 后即使放行也不执行，只看后果的 S-STATE-FIELDS-EQUAL 是瞎的）、
        // 迟到的真实旧 Ready 且编号在窗口内（2231，放行就复活 Ready）、抢在重连握手前的新 attachment 心跳（2232，按「不等于」判）。
        // 2218 里那条 attachment 不对的心跳由同一条全局规则抓。
        IndMutationCase(mutation: .trustAnyAttachment, scenarioID: "fault.lateOldConnection.attachmentAndInstance",
                        mustFailRules: ["G-STALE-ATTACHMENT-REJECTED", "S-ATTACHMENT-GATE-ACCOUNTING"],
                        mustPassRules: ["S-STATE-FIELDS-EQUAL"]),
        IndMutationCase(mutation: .trustAnyAttachment, scenarioID: "fault.lateOldConnection.delayedOldReadyRevivesNothing",
                        mustFailRules: ["G-STALE-ATTACHMENT-REJECTED", "S-ATTACHMENT-GATE-ACCOUNTING",
                                        "S-CATCHUP-AND-REPLAY-OLD-MATCH"]),
        IndMutationCase(mutation: .trustAnyAttachment, scenarioID: "fault.lateOldConnection.newAttachmentFrameBeforeRejoinHandshake",
                        mustFailRules: ["G-STALE-ATTACHMENT-REJECTED", "S-ATTACHMENT-GATE-ACCOUNTING"],
                        mustPassRules: ["S-RECONNECT-IDENTITY"]),
        IndMutationCase(mutation: .trustAnyAttachment, scenarioID: "fault.staleHeartbeat.replayLowSeqForgedExpiredOldAttachment",
                        mustFailRules: ["G-STALE-ATTACHMENT-REJECTED"]),
        // 把裁决标签伪造成 rejected：逐帧看标签的那条规则被骗过，计数对账的那条必须抓到
        IndMutationCase(mutation: .staleAttachmentMislabelledRejected, scenarioID: "fault.lateOldConnection.attachmentAndInstance",
                        mustFailRules: ["S-ATTACHMENT-GATE-ACCOUNTING"],
                        mustPassRules: ["G-STALE-ATTACHMENT-REJECTED"]),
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
        // #561 / #562 的原错误行为重新引入后，当初抓到它们的规则必须仍然判红
        IndMutationCase(mutation: .hostJudgesMemberHeartbeatRevision, scenarioID: "fault.oneWay.allLinksMemberToHost",
                        mustFailRules: ["S-HOST-OFFLINE-BOOKKEEPING"]),
        IndMutationCase(mutation: .evictedReplayExecutesAgain, scenarioID: "fault.windowEvictedReplay",
                        mustFailRules: ["G-DEDUP-LATE-CONSISTENCY", "G-DEDUP-ONE-APPLIED-PER-KEY"]),
    ]

    let allSpecs = IndMatrixCatalog.fullSpecs()
    for mc in cases {
        guard let spec = allSpecs.first(where: { $0.id == mc.scenarioID }) else {
            check(false, "mutation case scenario \(mc.scenarioID) exists")
            continue
        }
        check(mc.mustFailRules.allSatisfy { spec.allRuleIDs.contains($0) }
              && mc.mustPassRules.allSatisfy { spec.allRuleIDs.contains($0) },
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
        let failedDetailsOnline = mutated.assertions.filter { $0.result.status != "passed" }
            .map { "\($0.result.ruleID)/\($0.result.status): \($0.result.detail.prefix(160))" }
        // 可选留证：每个变异运行的证据包写到调用方指定目录，供独立验收离线复核负向结果
        if let exportRoot = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_MULTILINK_EVIDENCE_DIR"], !exportRoot.isEmpty {
            // 同一变异会挂多个场景（如 trustAnyAttachment × 4）：按 变异/场景 分目录，互不覆盖且每个都是新目录
            let mutantDir = (exportRoot as NSString).appendingPathComponent("mutants/\(mc.mutation.rawValue)/\(mc.scenarioID)")
            do {
                try IndEvidenceWriter.writeBundle(dir: mutantDir, manifest: mutated.manifest, eventsData: mutated.eventsData,
                                                  assertionsData: mutated.assertionsData, faultTimeline: mutated.faultTimeline,
                                                  summary: mutated.summary, cleanup: mutated.cleanup)
                // 归档位置再复核一次，报告留在旁边；靠独立规则抓的变异，离线重算同样必须判 fail
                let reportDir = (exportRoot as NSString).appendingPathComponent("offline-reports/\(mc.mutation.rawValue)/\(mc.scenarioID)")
                indRemoveDir(reportDir)
                let archived = IndEvidenceVerifier.verify(directory: mutantDir, writeReportTo: reportDir)
                let archivedFailed = Set(archived.recomputedAssertions.filter { $0.result.status == "failed" }.map(\.result.ruleID))
                let archivedPassed = Set(archived.recomputedAssertions.filter { $0.result.status == "passed" }.map(\.result.ruleID))
                if !mc.mustFailRules.isEmpty || !mc.mustPassRules.isEmpty {
                    check(archived.verdict == .fail && Set(mc.mustFailRules).isSubset(of: archivedFailed)
                          && Set(mc.mustPassRules).isSubset(of: archivedPassed),
                          "archived mutant evidence for '\(mc.mutation.rawValue)' re-verifies .fail offline via \(mc.mustFailRules) and stays blind via \(mc.mustPassRules) (got \(archived.verdict.rawValue), failed \(archivedFailed.sorted().prefix(6)), passed-of-interest \(archivedPassed.intersection(Set(mc.mustPassRules)).sorted()))")
                }
            } catch {
                check(false, "export mutant evidence for '\(mc.mutation.rawValue)' failed (must be new or empty): \(error)")
            }
        }
        if !mc.mustFailRules.isEmpty {
            check(Set(mc.mustFailRules).isSubset(of: failedRulesOnline),
                  "mutation '\(mc.mutation.rawValue)' detected by online judge via \(mc.mustFailRules) (online failed: \(failedRulesOnline.sorted().prefix(8)); \(failedDetailsOnline.prefix(4)))")
        }
        if !mc.mustPassRules.isEmpty {
            let passedRulesOnline = Set(mutated.assertions.filter { $0.result.status == "passed" }.map(\.result.ruleID))
            check(Set(mc.mustPassRules).isSubset(of: passedRulesOnline),
                  "mutation '\(mc.mutation.rawValue)' is invisible to \(mc.mustPassRules) online — those criteria do not stand in for the detector rules (passed: \(passedRulesOnline.intersection(Set(mc.mustPassRules)).sorted()))")
        }

        let dir = indMakeTempDir("mutant-evidence")
        indRemoveDir(dir)
        defer { indRemoveDir(dir) }
        do {
            try IndEvidenceWriter.writeBundle(dir: dir, manifest: mutated.manifest, eventsData: mutated.eventsData,
                                              assertionsData: mutated.assertionsData, faultTimeline: mutated.faultTimeline,
                                              summary: mutated.summary, cleanup: mutated.cleanup)
            let report = IndEvidenceVerifier.verify(directory: dir)
            if !mc.mustFailRules.isEmpty {
                check(report.verdict == .fail && report.exitCode == 1,
                      "offline verifier rejects mutated behavior '\(mc.mutation.rawValue)' (got \(report.verdict.rawValue))")
                let failedRulesOffline = Set(report.recomputedAssertions.filter { $0.result.status == "failed" }.map(\.result.ruleID))
                check(Set(mc.mustFailRules).isSubset(of: failedRulesOffline),
                      "offline recomputation independently catches '\(mc.mutation.rawValue)' via \(mc.mustFailRules) (offline failed: \(failedRulesOffline.sorted().prefix(8)))")
                if !mc.mustPassRules.isEmpty {
                    let passedRulesOffline = Set(report.recomputedAssertions.filter { $0.result.status == "passed" }.map(\.result.ruleID))
                    check(Set(mc.mustPassRules).isSubset(of: passedRulesOffline),
                          "offline recomputation is likewise blind to '\(mc.mutation.rawValue)' via \(mc.mustPassRules) (passed: \(passedRulesOffline.intersection(Set(mc.mustPassRules)).sorted()))")
                }
            }
            // 任何变异证据都不得宣称通过：partial 运行本就不给 pass，这里对规则抓到的每个变异再钉一道
            check(!report.allowsClaimingPass(targetKind: "p0-simulation-model") && !report.allowsClaimingPass(targetKind: "production"),
                  "mutated behavior evidence never allows pass claims")
        } catch {
            check(false, "write mutant evidence failed: \(error)")
        }
        indRemoveDir(dir)
        check(!FileManager.default.fileExists(atPath: dir), "mutant evidence temp dir cleaned")
    }

    // #584「消息窗口变化」负对照：判据不能依赖旧帧的 messageID 落在滑动窗口哪一侧，也不能依赖接收端的窗口容量。
    // 用目录之外的临时参数跑 seed 2216：旧心跳 / 旧 Ready 的编号与到达顺序各换一种，窗口容量各换一档。
    // 这些组合不进目录（目录是离线复核的对照基准），所以只看在线判定：
    // 正常模型在每种组合下全规则通过；trustAnyAttachment 变异在每种组合下都被两条直接判据抓到。
    if let baseSpec = allSpecs.first(where: { $0.id == "fault.lateOldConnection.attachmentAndInstance" }) {
        struct WindowVariant {
            let name: String
            let params: [String: Any]
            let capacity: Int
            let staleFrames: Int
        }
        let variants: [WindowVariant] = [
            WindowVariant(name: "catalog-shape-capacity-1", params: [:], capacity: 1, staleFrames: 6),
            WindowVariant(name: "catalog-shape-capacity-4", params: [:], capacity: 4, staleFrames: 6),
            WindowVariant(name: "ready-first", params: ["oldFrameOrder": "readyFirst"], capacity: 128, staleFrames: 6),
            WindowVariant(name: "low-message-ids", params: ["oldHeartbeatMessageID": 2, "oldReadyMessageID": 1], capacity: 128, staleFrames: 6),
            WindowVariant(name: "wide-window-1m", params: [:], capacity: 1_000_000, staleFrames: 6),
            WindowVariant(name: "ready-only", params: ["oldFrameOrder": "readyOnly"], capacity: 128, staleFrames: 2),
            WindowVariant(name: "heartbeat-only", params: ["oldFrameOrder": "heartbeatOnly"], capacity: 128, staleFrames: 4),
        ]
        let gateRules = ["G-STALE-ATTACHMENT-REJECTED", "S-ATTACHMENT-GATE-ACCOUNTING"]
        for variant in variants {
            var spec = baseSpec
            for (key, value) in variant.params { spec.params[key] = value }
            spec.params["minStaleFrames"] = variant.staleFrames
            func run(_ mutation: P0BehaviorMutation) -> IndEvidenceBundleData {
                IndMatrixRunner.buildBundle(
                    specs: [spec], catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target(), partial: true
                ) { context in
                    let adapter = P0MultilinkNodeAdapter(context: context, replayWindowCapacity: variant.capacity)
                    adapter.mutation = mutation
                    return adapter
                }
            }
            let clean = run(.none)
            let cleanNotPassed = clean.assertions.filter { $0.result.status != "passed" }
                .map { "\($0.result.ruleID):\($0.result.status) \($0.result.detail.prefix(120))" }
            check(cleanNotPassed.isEmpty,
                  "window variant '\(variant.name)': fixed P0 model passes every rule (stale frames injected: \(variant.staleFrames)) (\(cleanNotPassed.prefix(3)))")

            let mutant = run(.trustAnyAttachment)
            let mutantFailed = Set(mutant.assertions.filter { $0.result.status == "failed" }.map(\.result.ruleID))
            check(Set(gateRules).isSubset(of: mutantFailed),
                  "window variant '\(variant.name)': letting stale-attachment frames through is caught by both gate criteria regardless of messageID, order or window capacity (failed: \(mutantFailed.sorted()))")
            // 对照：窗口位置确实左右「后果」——编号落在窗口外时只看后果的 S-STATE-FIELDS-EQUAL 看不见，落在窗口内时才看见。
            // 这正是 #584 的起因：规则必须看门禁，不能看后果。
            let consequenceSeen = mutantFailed.contains("S-STATE-FIELDS-EQUAL")
            if variant.name == "catalog-shape-capacity-1" || variant.name == "catalog-shape-capacity-4" {
                check(!consequenceSeen, "window variant '\(variant.name)': old Ready lands outside the replay window, so the consequence-only rule stays blind (that is the #584 gap)")
            } else if variant.name != "heartbeat-only" {
                check(consequenceSeen, "window variant '\(variant.name)': old Ready lands inside the replay window and executes, so the consequence-only rule happens to see it too")
            }
        }
    } else {
        check(false, "seed 2216 scenario exists for the #584 window negative controls")
    }

    // 负向回归（#561 的第二处静默命中）：fault.delayJitterLossReorder.moderateContinues 的规则只核对成员 2 续赛，
    // 修复前房主在同一场景也被误停，却没有任何独立规则报红。这里用测试侧的房主终态断言证明：
    // 修好的模型房主不停；旧行为一旦重新引入，这条断言就抓得住。
    if let spec = allSpecs.first(where: { $0.id == "fault.delayJitterLossReorder.moderateContinues" }) {
        func runImpairment(_ mutation: P0BehaviorMutation) -> IndEvidenceBundleData {
            IndMatrixRunner.buildBundle(
                specs: [spec], catalogID: IndScenarioCatalog.fullMatrixCatalogID, target: indP0Target(), partial: true
            ) { context in
                let adapter = P0MultilinkNodeAdapter(context: context)
                adapter.mutation = mutation
                return adapter
            }
        }
        let healthy: [UInt32] = [2, 3, 4, 5, 6]
        let fixedProblems = indFalseHostStopProblems(runImpairment(.none).canonicalEvents,
                                                     scenario: spec.id, healthyMembers: healthy, offlineMembers: [])
        check(fixedProblems.isEmpty,
              "fixed P0 model: host and every member keep running through delay/jitter/loss on seed \(spec.seed) (\(fixedProblems))")
        let regressed = runImpairment(.hostJudgesMemberHeartbeatRevision)
        let regressedProblems = indFalseHostStopProblems(regressed.canonicalEvents,
                                                         scenario: spec.id, healthyMembers: healthy, offlineMembers: [])
        check(regressedProblems.contains { $0.contains("healthy node falsely stopped — node 1") },
              "re-introduced #561 behavior is caught by the host end-state assertion on seed \(spec.seed) (\(regressedProblems))")
    } else {
        check(false, "impairment scenario exists for the #561 host end-state negative control")
    }
}

// MARK: - #584 直接判据的最小用例：不跑场景，手工拼 trace 逐条验证规则本身判红、判绿

/// 手工拼一段结构合法的 trace：每次投递占一个 deliver 作用域，netInject 带字节、netDeliver 投递、随后是接收端的裁决。
private struct IndGateTraceBuilder {
    private(set) var events: [IndTraceEvent] = []
    private var nextScope = 1
    private var nextItem = 1
    private(set) var lastDeliverSeq = 0

    private mutating func append(_ type: String, scope: Int, fields: [String: Any]) {
        events.append(IndTraceEvent(seq: events.count, scenario: "synthetic-gate", scope: scope,
                                    simTimeNs: UInt64(events.count) * 1_000_000, type: type, fields: fields))
    }

    /// 接收端在握手里承诺的 attachment（不走投递，直接记一条裁决）
    mutating func commit(node: UInt32, from: UInt32, decision: String, attachment: UInt64) {
        append("msgDecision", scope: 0, fields: [
            "node": node, "from": from, "linkKind": "ethernet", "linkInstanceID": 1, "decision": decision,
            "msgKind": "joinAccept", "messageKey": NSNull(), "roomID": 0, "messageID": 0,
            "attachmentID": attachment, "reason": "", "deviceClockNs": 0,
        ])
    }

    /// 检查点与快照：放在同一个非零 checkpoint 作用域里，与 world.mark 的结构一致
    mutating func checkpoint(_ name: String, snapshots: [IndNodeSnapshot]) {
        let scope = nextScope
        nextScope += 1
        append("scopeBegin", scope: 0, fields: ["kind": "checkpoint", "label": name,
                                                 "scopeID": scope, "parentScope": 0])
        append("checkpoint", scope: scope, fields: ["checkpoint": name])
        for snap in snapshots {
            var fields = snap.jsonFields()
            fields["reason"] = "checkpoint:\(name)"
            fields["deviceClockNs"] = 0
            append("nodeState", scope: scope, fields: fields)
        }
        append("scopeEnd", scope: 0, fields: ["closedScope": scope])
    }

    /// 一次投递。decisions 是接收端在同一 deliver 作用域里记下的裁决，空数组表示什么都没记
    mutating func deliver(node to: UInt32, from: UInt32, kind: IndMessageKind, attachment: UInt64,
                          messageID: UInt64 = 7, decisions: [String]) {
        let scope = nextScope
        nextScope += 1
        append("scopeBegin", scope: 0, fields: ["kind": "deliver", "label": "deliver:\(from)->\(to)",
                                                 "scopeID": scope, "parentScope": 0, "node": to])
        let item = nextItem
        nextItem += 1
        let envelope = IndEnvelope(version: 2, kind: kind,
            key: IndMessageKey(roomID: 0x1234_5678_9ABC_DEF0, senderID: from, membershipID: String(repeating: "ab", count: 16),
                               attachmentID: attachment, messageID: messageID),
            revision: 3, stateFingerprint: 0x0A0B_0C0D, matchID: nil, payload: .none)
        let bytes = (try? IndEnvelopeCodec.encode(envelope)) ?? []
        append("netInject", scope: scope, fields: [
            "itemID": item, "node": from, "target": to, "linkKind": "ethernet", "linkInstanceID": 1,
            "bytesHex": indBytesToHex(bytes), "payloadDigest": indDigest(bytes), "msgKind": kind.label,
            "deviceClockNs": 0,
        ])
        append("netDeliver", scope: scope, fields: [
            "itemID": item, "copyIndex": 0, "sourceKind": "inject", "from": from, "to": to,
            "linkKind": "ethernet", "linkInstanceID": 1, "payloadDigest": indDigest(bytes),
            "sentSimTimeNs": 0, "recvSimTimeNs": 0, "sentDeviceClockNs": 0, "recvDeviceClockNs": 0,
        ])
        lastDeliverSeq = events.count - 1
        for decision in decisions {
            append("msgDecision", scope: scope, fields: [
                "node": to, "from": from, "linkKind": "ethernet", "linkInstanceID": 1, "decision": decision,
                "msgKind": kind.label, "messageKey": envelope.key.canonicalString, "roomID": envelope.key.roomID,
                "messageID": messageID, "attachmentID": attachment, "reason": "", "deviceClockNs": 0,
            ])
        }
        append("scopeEnd", scope: 0, fields: ["closedScope": scope])
    }
}

func indStaleAttachmentGateRuleUnitTests() {
    let ruleID = "G-STALE-ATTACHMENT-REJECTED"
    let ctx = IndRuleContext(scenarioID: "synthetic-gate", roomID: 0x1234_5678_9ABC_DEF0, timings: IndSimTimings.profileA,
                             params: [:], targetKind: "p0-simulation-model")
    func judge(_ build: (inout IndGateTraceBuilder) -> Void) -> IndRuleResult {
        var builder = IndGateTraceBuilder()
        build(&builder)
        let first = IndScenarioRules.evaluate(ruleID, view: IndSliceView(events: builder.events), ctx: ctx)
        // 规则是纯计算：同一批 trace 两次评估逐字一致（在线落盘与离线重算比对的就是这个）
        let second = IndScenarioRules.evaluate(ruleID, view: IndSliceView(events: builder.events), ctx: ctx)
        if second.status != first.status || second.detail != first.detail || second.evidenceSeqs != first.evidenceSeqs {
            return .fail(ruleID, "rule is not deterministic: \(first.status)/\(first.detail) vs \(second.status)/\(second.detail)")
        }
        return first
    }
    func commitReconnect(_ b: inout IndGateTraceBuilder, attachment: UInt64 = 2) {
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: attachment)
    }

    // 判红：房主承诺了成员 2 的 attachment 2，之后 attachment 1 的帧只要不是 rejected，就是放行。
    // seed 2216 的变异运行里出现过的三种裁决逐条判红，另外补「什么都没记」
    for verdict in ["late", "duplicate", "unprovenHeartbeat", "applied"] {
        let result = judge { b in
            commitReconnect(&b)
            b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, messageID: 888_888, decisions: [verdict])
        }
        check(result.status == "failed" && result.evidenceSeqs.first != nil,
              "old-attachment Ready adjudicated '\(verdict)' fails the gate rule (\(result.status): \(result.detail.prefix(110)))")
    }
    let silent = judge { b in
        commitReconnect(&b)
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 999_999, decisions: [])
    }
    check(silent.status == "failed", "old-attachment heartbeat with no recorded verdict fails the gate rule (\(silent.status))")

    // 判绿：逐帧 rejected
    let rejected = judge { b in
        commitReconnect(&b)
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 999_998, decisions: ["rejected"])
    }
    check(rejected.status == "passed" && rejected.detail.hasPrefix("3 frames"),
          "three rejected stale frames pass the gate rule and are counted (\(rejected.status): \(rejected.detail))")

    // 判绿：attachment 等于承诺值的帧不受这条规则约束
    let matching = judge { b in
        commitReconnect(&b)
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 2, decisions: ["applied"])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 2, decisions: ["freshHeartbeat"])
    }
    check(matching.status == "passed" && matching.detail.hasPrefix("0 frames"),
          "frames on the committed attachment are outside the rule (\(matching.status): \(matching.detail))")

    // 判红：没有承诺就到的帧（对端从没握过手）也必须拒绝；判绿：拒绝了就通过
    let uncommitted = judge { b in
        b.deliver(node: 1, from: 3, kind: .ready, attachment: 2, decisions: ["applied"])
    }
    check(uncommitted.status == "failed", "frame from a peer with no handshake commitment is not admitted (\(uncommitted.status))")
    let uncommittedRejected = judge { b in
        b.deliver(node: 1, from: 3, kind: .ready, attachment: 2, decisions: ["rejected"])
    }
    check(uncommittedRejected.status == "passed", "rejecting an uncommitted frame passes (\(uncommittedRejected.status))")

    // 判红：按「不等于」判，不按「小于」——抢在重连握手前的新 attachment 帧同样要拒绝
    let premature = judge { b in
        commitReconnect(&b, attachment: 1)
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 2, messageID: 1, decisions: ["unprovenHeartbeat"])
    }
    check(premature.status == "failed", "a not-yet-committed newer attachment is also gated (\(premature.status))")

    // 承诺按对端分开：成员 2 承诺过，不代表成员 3 的帧也算有承诺
    let otherPeer = judge { b in
        commitReconnect(&b)
        b.deliver(node: 1, from: 3, kind: .heartbeat, attachment: 2, decisions: ["unprovenHeartbeat"])
    }
    check(otherPeer.status == "failed", "commitments are per peer (\(otherPeer.status))")

    // 承诺随握手更新：先 1 后 2，此后 attachment 1 的帧要拒绝、attachment 2 的帧不受约束
    let recommit = judge { b in
        b.commit(node: 1, from: 2, decision: "joinRequestAccepted", attachment: 1)
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, decisions: ["applied"])
        commitReconnect(&b, attachment: 2)
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 2, decisions: ["applied"])
    }
    check(recommit.status == "passed" && recommit.detail.hasPrefix("1 frames"),
          "commitment follows the latest handshake (\(recommit.status): \(recommit.detail))")

    // 成员一侧：joinAccepted 承诺的是房主的 attachment，之后房主的旧 attachment 帧同样要拒绝
    let member = judge { b in
        b.commit(node: 2, from: 1, decision: "joinAccepted", attachment: 4)
        b.deliver(node: 2, from: 1, kind: .matchStart, attachment: 3, decisions: ["duplicate"])
    }
    check(member.status == "failed", "member side gates the host's stale attachment too (\(member.status))")

    // 不在本规则范围：握手帧自带新 attachmentID，是承诺的来源；急停按独立事件键处理
    let outOfScope = judge { b in
        commitReconnect(&b)
        b.deliver(node: 1, from: 2, kind: .reconnectRequest, attachment: 3, decisions: ["reconnectAccepted"])
        b.deliver(node: 1, from: 2, kind: .emergency, attachment: 1, decisions: ["emergencyNew"])
        b.deliver(node: 2, from: 1, kind: .joinAccept, attachment: 9, decisions: ["joinAccepted"])
    }
    check(outOfScope.status == "passed" && outOfScope.detail.hasPrefix("0 frames"),
          "handshake and emergency frames are outside the gate rule (\(outOfScope.status): \(outOfScope.detail))")

    // S-ATTACHMENT-GATE-ACCOUNTING：不看标签本身信不信，而是拿接收端 rejectedCount 与裁决计数逐帧对账。
    // 与 G-STALE-ATTACHMENT-REJECTED 成对验证：伪造标签能骗过逐帧看标签的规则，但骗不过计数对账。
    let accountingID = "S-ATTACHMENT-GATE-ACCOUNTING"
    func gateSnap(rejected: Int, accepted: Int = 10, duplicate: Int = 2, staleLate: Int = 3,
                  fresh: Int = 5, revision: UInt64 = 7, attachment: UInt64 = 1) -> IndNodeSnapshot {
        IndNodeSnapshot(memberID: 1, alive: true, stage: "inRoom", station: 0, isReady: false,
                        readyConsent: false, revision: revision, fingerprint: 0x0A0B_0C0D,
                        localMatchState: "idle", matchID: nil, localAbortReason: nil, localEnabled: false,
                        robotConnection: "disconnected", robotLinkKind: "unknown", estopLatched: false,
                        sutEstopLatched: false, estopApplyTotal: 0, abortCount: 0, disableCount: 0,
                        attachmentID: attachment, membershipID: String(repeating: "ab", count: 16),
                        presenceHost: "online", lastFreshHostLocalNs: nil, freshHeartbeatCount: fresh,
                        acceptedCount: accepted, duplicateCount: duplicate, staleOrLateCount: staleLate,
                        rejectedCount: rejected, conflictCount: 0, participantIDs: [], roomLinks: [])
    }
    func judgeBoth(params: [String: Any], build: (inout IndGateTraceBuilder) -> Void) -> (IndRuleResult, IndRuleResult) {
        var builder = IndGateTraceBuilder()
        build(&builder)
        let view = IndSliceView(events: builder.events)
        let sCtx = IndRuleContext(scenarioID: "synthetic-gate", roomID: 0x1234_5678_9ABC_DEF0,
                                  timings: IndSimTimings.profileA, params: params, targetKind: "p0-simulation-model")
        let s1 = IndScenarioRules.evaluate(accountingID, view: view, ctx: sCtx)
        let s2 = IndScenarioRules.evaluate(accountingID, view: view, ctx: sCtx)
        let g = IndScenarioRules.evaluate(ruleID, view: view, ctx: ctx)
        if s1.status != s2.status || s1.detail != s2.detail || s1.evidenceSeqs != s2.evidenceSeqs {
            return (.fail(accountingID, "S-ATTACHMENT-GATE-ACCOUNTING not deterministic"), g)
        }
        return (s1, g)
    }
    let twoStaleParams: [String: Any] = [
        "staleSender": 2, "receivingNode": 1, "fromCheckpoint": "from", "toCheckpoint": "to", "minStaleFrames": 2,
    ]

    // 干净拒绝且计数对得上：全过。承诺参照取接收端（att=2），即使发送端快照里自己已是 att=3 也不混淆
    let cleanAccounting = judgeBoth(params: twoStaleParams) { b in
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 2)])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 900_001, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, messageID: 900_002, decisions: ["rejected"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 6, attachment: 2)])
    }
    check(cleanAccounting.0.status == "passed" && cleanAccounting.1.status == "passed",
          "S-ACCOUNTING passes clean rejection accounting keyed by receiver commitment (\(cleanAccounting.0.status): \(cleanAccounting.0.detail))")

    // 伪造标签：每帧标签都是 rejected（G-STALE 被骗过），但 rejectedCount 一格没动、duplicate/staleOrLate 动了
    let mislabelledAccounting = judgeBoth(params: twoStaleParams) { b in
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 2)])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 900_001, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .ready, attachment: 1, messageID: 900_002, decisions: ["rejected"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 4, duplicate: 3, staleLate: 4, attachment: 2)])
    }
    check(mislabelledAccounting.0.status == "failed" && mislabelledAccounting.1.status == "passed",
          "S-ACCOUNTING catches mislabelled 'rejected' frames that G-STALE cannot see (S=\(mislabelledAccounting.0.status), G=\(mislabelledAccounting.1.status))")

    // 非空证明：只到 1 帧但要求至少 2 帧，即使这 1 帧拒了且计数对上，也不准空转通过
    let nonVacuity = judgeBoth(params: twoStaleParams) { b in
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 2)])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 900_001, decisions: ["rejected"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 5, attachment: 2)])
    }
    check(nonVacuity.0.status == "failed" && nonVacuity.1.status == "passed",
          "S-ACCOUNTING fails closed on non-vacuity shortfall (S=\(nonVacuity.0.status))")

    // 窗口混入承诺内正常流量：计数没法逐帧对账，S-ACCOUNTING 拒绝判绿；该正常帧本身不受 G-STALE 约束
    let mixedWindow = judgeBoth(params: twoStaleParams) { b in
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 2)])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 1, messageID: 900_001, decisions: ["rejected"])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 2, messageID: 15, decisions: ["freshHeartbeat"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 5, fresh: 6, attachment: 2)])
    }
    check(mixedWindow.0.status == "failed" && mixedWindow.1.status == "passed",
          "S-ACCOUNTING refuses unreconcilable mixed windows (S=\(mixedWindow.0.status))")

    // 抢在握手前的新 attachment 帧：发送端快照已到 att=2，接收端承诺仍是 att=1；
    // 该帧排在 reconnectAccepted 之前且被拒、rejectedCount +1 → 两条规则都过；若排到 reconnectAccepted 之后则 S-ACCOUNTING 判红
    var prematureParams = twoStaleParams
    prematureParams["minStaleFrames"] = 1
    prematureParams["mustPrecedeDecision"] = "reconnectAccepted"
    let prematureOk = judgeBoth(params: prematureParams) { b in
        b.commit(node: 1, from: 2, decision: "joinRequestAccepted", attachment: 1)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 1)])
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 2, messageID: 777_777, decisions: ["rejected"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 5, attachment: 1)])
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
    }
    check(prematureOk.0.status == "passed" && prematureOk.1.status == "passed",
          "premature new-attachment frame before handshake is judged against the old receiver commitment (S=\(prematureOk.0.status), G=\(prematureOk.1.status))")
    let prematureTooLate = judgeBoth(params: prematureParams) { b in
        b.commit(node: 1, from: 2, decision: "joinRequestAccepted", attachment: 1)
        b.checkpoint("from", snapshots: [gateSnap(rejected: 4, attachment: 1)])
        b.commit(node: 1, from: 2, decision: "reconnectAccepted", attachment: 2)
        b.deliver(node: 1, from: 2, kind: .heartbeat, attachment: 2, messageID: 777_777, decisions: ["rejected"])
        b.checkpoint("to", snapshots: [gateSnap(rejected: 5, attachment: 1)])
    }
    check(prematureTooLate.0.status == "failed" && prematureTooLate.1.status == "passed",
          "mustPrecedeDecision fails when the frame actually arrived after reconnectAccepted (S=\(prematureTooLate.0.status))")
}

private extension Result {
    var isSuccessTest: Bool { if case .success = self { return true }; return false }
    var isRealSuccess: Bool { if case .success = self { return true }; return false }
}

// MARK: - #585 证据提交身份：源码树优先，不随启动 cwd 漂移，也不在无 .git 处伪造

func indEvidenceRunIdentitySHATests() {
    let fm = FileManager.default
    func join(_ a: String, _ b: String) -> String { (a as NSString).appendingPathComponent(b) }
    func mkdirs(_ path: String) {
        do {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
        } catch {
            check(false, "identity fixture mkdir failed at \(path): \(error)")
        }
    }
    func writeFile(_ path: String, _ content: String) {
        do {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                   withIntermediateDirectories: true, attributes: nil)
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            check(false, "identity fixture write failed at \(path): \(error)")
        }
    }
    let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
    func setMtimeOrFail(_ path: String, _ date: Date) {
        do { try fm.setAttributes([.modificationDate: date], ofItemAtPath: path) }
        catch { check(false, "fixture set mtime failed: \(error)") }
    }
    func idxHexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            if let b = UInt8(hex[i..<j], radix: 16) { out.append(b) }
            i = j
        }
        return out
    }
    func appendU32BE(_ v: UInt32, _ d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }
    func appendU16BE(_ v: UInt16, _ d: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { d.append(contentsOf: $0) }
    }
    @discardableResult
    func writeIndexEntries(_ wt: String, _ entries: [(String, UInt32, String)]) -> String {
        var data = Data([0x44, 0x49, 0x52, 0x43])
        appendU32BE(2, &data)
        appendU32BE(UInt32(entries.count), &data)
        for (path, size, sha1Hex) in entries {
            appendU32BE(1_700_000_000, &data); appendU32BE(0, &data)
            appendU32BE(1_700_000_000, &data); appendU32BE(0, &data)
            appendU32BE(1, &data); appendU32BE(1, &data); appendU32BE(0o100644, &data)
            appendU32BE(501, &data); appendU32BE(20, &data); appendU32BE(size, &data)
            data.append(contentsOf: idxHexBytes(sha1Hex))
            let pathBytes = Array(path.utf8)
            appendU16BE(UInt16(pathBytes.count & 0x0FFF), &data)
            data.append(contentsOf: pathBytes)
            let rawLen = 62 + pathBytes.count
            let rem = rawLen % 8
            data.append(contentsOf: [UInt8](repeating: 0, count: rem == 0 ? 8 : (8 - rem)))
        }
        data.append(contentsOf: [UInt8](repeating: 0, count: 20))
        let indexPath = join(wt, ".git/index")
        mkdirs((indexPath as NSString).deletingLastPathComponent)
        do { try data.write(to: URL(fileURLWithPath: indexPath), options: [.atomic]) }
        catch { check(false, "fixture index write failed: \(error)") }
        setMtimeOrFail(indexPath, oldDate)
        return indexPath
    }
    @discardableResult
    func writeIndexV2(_ wt: String, _ path: String, _ size: UInt32, _ sha1Hex: String) -> String {
        writeIndexEntries(wt, [(path, size, sha1Hex)])
    }
    func makeHeadRepo(_ wt: String, _ head: String) {
        writeFile(join(wt, ".git/HEAD"), head)
        setMtimeOrFail(join(wt, ".git/HEAD"), oldDate)
        writeIndexEntries(wt, [])
    }
    func makeBranchRepo(_ wt: String, _ branch: String, _ sha: String) {
        makeHeadRepo(wt, "ref: refs/heads/\(branch)\n")
        writeFile(join(wt, ".git/refs/heads/\(branch)"), "\(sha)\n")
        setMtimeOrFail(join(wt, ".git/refs/heads/\(branch)"), oldDate)
    }

    let root = indMakeTempDir("ind-sha585-fixtures")
    defer { indRemoveDir(root) }

    let shaA = String(repeating: "a", count: 40)
    let shaB = String(repeating: "b", count: 40)
    let shaC = String(repeating: "c", count: 40)
    let shaD = String(repeating: "d", count: 40)
    let shaE = String(repeating: "e", count: 40)
    let shaF = String(repeating: "f", count: 40)

    // 1. readGitSHA 直接读各种 .git 布局
    let detachedWT = join(root, "detached")
    makeHeadRepo(detachedWT, shaF.uppercased() + "\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: detachedWT) == shaF,
          "readGitSHA reads detached HEAD and lowercases uppercase hex")

    let looseWT = join(root, "loose")
    makeBranchRepo(looseWT, "feature/nested-branch", shaA)
    check(IndRunIdentity.readGitSHA(atWorkTree: looseWT) == shaA,
          "readGitSHA follows HEAD symref to nested loose ref path")

    // 相对 gitdir: 指针文件 + 相对 commondir + ref 只存在公共目录松散 ref 里
    let relWT = join(root, "wt-rel")
    let relGitDir = join(root, "gitdirs/wt2")
    let relCommon = join(root, "common-git")
    writeFile(join(relWT, ".git"), "gitdir: ../gitdirs/wt2\n")
    writeFile(join(relGitDir, "HEAD"), "ref: refs/heads/wt2\n")
    writeFile(join(relGitDir, "commondir"), "../../common-git\n")
    writeFile(join(relCommon, "refs/heads/wt2"), "\(shaC)\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: relWT) == shaC,
          "readGitSHA resolves relative gitdir: and relative commondir to find common loose ref")

    // 绝对 gitdir: 指针（Windows 路径前缀非 /，绝对指针用例只在类 Unix 跑）
    #if !os(Windows)
    let absWT = join(root, "wt-abs")
    let absGitDir = join(root, "gitdirs/wt-abs-git")
    writeFile(join(absWT, ".git"), "gitdir: \(absGitDir)\n")
    writeFile(join(absGitDir, "HEAD"), "ref: refs/heads/wt-abs\n")
    writeFile(join(absGitDir, "refs/heads/wt-abs"), "\(shaB)\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: absWT) == shaB,
          "readGitSHA resolves absolute gitdir: pointer to worktree gitdir HEAD ref")
    #endif

    // packed-refs：跳过注释行与 ^peeled 行，精确匹配分支名，且松散 ref 优先于 packed-refs
    let packWT = join(root, "wt-pack")
    let packGitDir = join(root, "gitdirs/pack")
    let packCommon = join(root, "common-pack")
    writeFile(join(packWT, ".git"), "gitdir: ../gitdirs/pack\n")
    writeFile(join(packGitDir, "HEAD"), "ref: refs/heads/packed-topic\n")
    writeFile(join(packGitDir, "commondir"), "../../common-pack\n")
    writeFile(join(packCommon, "packed-refs"),
              "# pack-refs with: peeled fully-peeled\n\(shaD) refs/tags/v1\n^\(shaA)\n\(shaE) refs/heads/packed-topic\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: packWT) == shaE,
          "readGitSHA finds ref in commonDir packed-refs ignoring comments and peeled lines")
    writeFile(join(looseWT, ".git/packed-refs"), "\(shaE) refs/heads/feature/nested-branch\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: looseWT) == shaA,
          "readGitSHA prefers loose ref over packed-refs for the same refname")

    let emptyWT = join(root, "no-git-here")
    mkdirs(emptyWT)
    check(IndRunIdentity.readGitSHA(atWorkTree: emptyWT) == nil, "readGitSHA returns nil without .git")

    let badPtrWT = join(root, "bad-pointer")
    writeFile(join(badPtrWT, ".git"), "not a gitdir pointer\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: badPtrWT) == nil, "readGitSHA returns nil for malformed .git file")

    let noHeadWT = join(root, "no-head")
    mkdirs(join(noHeadWT, ".git"))
    check(IndRunIdentity.readGitSHA(atWorkTree: noHeadWT) == nil, "readGitSHA returns nil when .git/HEAD missing")

    let danglingWT = join(root, "dangling-ref")
    makeHeadRepo(danglingWT, "ref: refs/heads/missing\n")
    check(IndRunIdentity.readGitSHA(atWorkTree: danglingWT) == nil, "readGitSHA returns nil when ref target is missing")

    // 2. resolveGitSHA：A 源码树与 B 工作目录各自有提交，验证不随 cwd 漂移
    let treeA = join(root, "tree-A")
    let treeB = join(root, "tree-B")
    makeBranchRepo(treeA, "main", shaA)
    makeHeadRepo(treeB, shaB)
    let srcAFile = join(treeA, "Tests/DSCoreTests/MatchRoomIndEvidence.swift")
    mkdirs((srcAFile as NSString).deletingLastPathComponent)
    let cwdBDeep = join(treeB, "x/y/z")
    mkdirs(cwdBDeep)

    let crossDir = IndRunIdentity.resolveGitSHA(sourceFilePath: srcAFile, cwd: cwdBDeep, env: [:])
    check(crossDir.sha == shaA && crossDir.source == "git-source-tree",
          "#585 cross-worktree launch records source tree SHA, not cwd worktree SHA (got \(crossDir.sha)/\(crossDir.source), want \(shaA))")

    mkdirs(join(treeA, "Sources/A/B/C"))
    let deepSrc = IndRunIdentity.resolveGitSHA(sourceFilePath: join(treeA, "Sources/A/B/C/File.swift"), cwd: treeB, env: [:])
    check(deepSrc.sha == shaA && deepSrc.source == "git-source-tree",
          "sourceFilePath walks up to enclosing git worktree root (\(deepSrc.sha)/\(deepSrc.source))")

    let archiveSrcOnly = join(root, "src-archive-only/Tests/DSCoreTests/File.swift")
    mkdirs((archiveSrcOnly as NSString).deletingLastPathComponent)
    let cwdFallback = IndRunIdentity.resolveGitSHA(sourceFilePath: archiveSrcOnly, cwd: cwdBDeep, env: [:])
    check(cwdFallback.sha == "unknown" && cwdFallback.source == "unavailable",
          "#585 rework: when source has no .git, never fall back to cwd worktree (\(cwdFallback.sha)/\(cwdFallback.source))")

    let missingSrc = join(root, "deleted-worktree/Tests/DSCoreTests/File.swift")
    let archiveCwd = join(root, "archive-cwd")
    mkdirs(archiveCwd)
    let missingBoth = IndRunIdentity.resolveGitSHA(sourceFilePath: missingSrc, cwd: archiveCwd, env: [:])
    check(missingBoth.sha == "unknown" && missingBoth.source == "unavailable",
          "deleted/missing source path with non-git cwd yields unknown/unavailable instead of guessing (\(missingBoth.sha)/\(missingBoth.source))")

    let movedTree = join(root, "moved-A")
    makeBranchRepo(movedTree, "main", shaC)
    let movedSrc = join(movedTree, "Tests/DSCoreTests/File.swift")
    mkdirs((movedSrc as NSString).deletingLastPathComponent)
    let movedResolved = IndRunIdentity.resolveGitSHA(sourceFilePath: movedSrc, cwd: cwdBDeep, env: [:])
    check(movedResolved.sha == shaC && movedResolved.source == "git-source-tree",
          "relocated source directory resolves its own git tree (\(movedResolved.sha)/\(movedResolved.source))")

    let archiveRoot = join(root, "pure-git-archive")
    let archiveFile = join(archiveRoot, "Tests/DSCoreTests/File.swift")
    mkdirs((archiveFile as NSString).deletingLastPathComponent)
    let pureArchive = IndRunIdentity.resolveGitSHA(sourceFilePath: archiveFile, cwd: archiveRoot, env: [:])
    check(pureArchive.sha == "unknown" && pureArchive.source == "unavailable",
          "git-archive layout with no .git in source or cwd resolves to unknown/unavailable (\(pureArchive.sha)/\(pureArchive.source))")

    let envForcedArchive = IndRunIdentity.resolveGitSHA(
        sourceFilePath: archiveFile, cwd: archiveRoot,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": shaD.uppercased()])
    check(envForcedArchive.sha == shaD && envForcedArchive.source == "env-explicit",
          "explicit MULTILINK_SHA works without .git and reports env-explicit")

    let envBeatsBoth = IndRunIdentity.resolveGitSHA(
        sourceFilePath: srcAFile, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": shaD.uppercased(), "GITHUB_SHA": shaE])
    check(envBeatsBoth.sha == shaD && envBeatsBoth.source == "env-explicit",
          "MULTILINK_SHA beats GITHUB_SHA and git trees")

    let ghBeatsGit = IndRunIdentity.resolveGitSHA(
        sourceFilePath: srcAFile, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": "not-a-sha", "GITHUB_SHA": shaE.uppercased()])
    check(ghBeatsGit.sha == shaE && ghBeatsGit.source == "github-actions-env",
          "GITHUB_SHA beats git trees when MULTILINK_SHA is absent or invalid")

    let badEnvFallsToSource = IndRunIdentity.resolveGitSHA(
        sourceFilePath: srcAFile, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": "bad", "GITHUB_SHA": "also-bad"])
    check(badEnvFallsToSource.sha == shaA && badEnvFallsToSource.source == "git-source-tree",
          "invalid env SHAs are ignored and fall through to source git SHA")

    // 当前真实进程的无参 gitSHA() 与 resolver 自洽；p4ProductionSHAOverride 只在 unknown 时给显式夹具
    let live = IndRunIdentity.gitSHA()
    let knownSources = ["env-explicit", "github-actions-env", "git-source-tree", "unavailable", "stale-after-build", "dirty-worktree"]
    check(knownSources.contains(live.source) && (live.sha == "unknown") == !IndRunIdentity.isTrustedEvidenceSource(live.source),
          "no-arg gitSHA() stays self-consistent on live process (sha=\(live.sha.prefix(8)), source=\(live.source))")
    let expectedOverride: String? = live.sha == "unknown" ? "0123456789abcdef0123456789abcdef01234567" : nil
    check(p4ProductionSHAOverride() == expectedOverride,
          "p4ProductionSHAOverride is nil on real identity and fixture only on unknown (Linux git archive)")

    // 3. P1IndSHA（P1/P2 证据 runSHA 共用）：同一「源码树优先」顺序与 40 位非全零约束
    check(P1IndSHA.gitSHA(sourceFilePath: srcAFile, cwd: cwdBDeep, env: [:]) == shaA,
          "P1IndSHA also prefers source tree over cwd worktree")
    check(P1IndSHA.gitSHA(sourceFilePath: srcAFile, cwd: cwdBDeep,
                          env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": shaD.uppercased()]) == shaD,
          "P1IndSHA accepts explicit uppercase 40-hex env SHA and lowercases it")
    let p1BadForced = P1IndSHA.gitSHA(
        sourceFilePath: srcAFile, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": String(repeating: "1", count: 64), "GITHUB_SHA": shaE])
    check(p1BadForced == shaE,
          "P1IndSHA rejects non-40-hex MULTILINK_SHA and falls through to valid GITHUB_SHA")
    let p1BothInvalid = P1IndSHA.gitSHA(
        sourceFilePath: srcAFile, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": String(repeating: "0", count: 40),
              "GITHUB_SHA": String(repeating: "2", count: 64)])
    check(p1BothInvalid == shaA,
          "P1IndSHA rejects all-zero 40-hex and 64-hex env SHAs, falls through to source git SHA")
    check(P1IndSHA.gitSHA(sourceFilePath: archiveFile, cwd: archiveRoot, env: [:]) == nil,
          "P1IndSHA returns nil on .git-less archive without env so caller can label fixture explicitly")
    check(P1IndSHA.gitSHA(sourceFilePath: archiveFile, cwd: archiveRoot, env: ["GITHUB_SHA": shaE.uppercased()]) == shaE,
          "P1IndSHA uses GITHUB_SHA on .git-less archive")

    // 4. #585 返工负对照：禁止 cwd 回退、构建后 HEAD/ref/packed-refs 移动、dirty 跟踪文件与不可信 shaSource 放行
    let trackedRel = "Tests/DSCoreTests/Tracked.swift"
    let cleanTrackedContent = "let trackedValue = 1\n"
    let cleanTrackedSHA1 = "7e626cc759e907aa594f061a01b5ef4a973b769a"
    let cleanTrackedSize: UInt32 = 21

    // 4a. cwd 指向无关 Git 仓库 B 深处，源码树无 .git 或已删除：一律 unknown/unavailable（P1 为 nil），绝不借用 cwd
    let delSrcInB = IndRunIdentity.resolveGitSHA(sourceFilePath: missingSrc, cwd: cwdBDeep, env: [:])
    check(delSrcInB.sha == "unknown" && delSrcInB.source == "unavailable",
          "#585 rework: deleted source tree never falls back to unrelated cwd repo B (\(delSrcInB.sha)/\(delSrcInB.source))")
    let archiveSrcInB = IndRunIdentity.resolveGitSHA(sourceFilePath: archiveSrcOnly, cwd: cwdBDeep, env: [:])
    check(archiveSrcInB.sha == "unknown" && archiveSrcInB.source == "unavailable",
          "#585 rework: .git-less archive source launched in unrelated git cwd B returns unknown/unavailable (\(archiveSrcInB.sha)/\(archiveSrcInB.source))")
    check(P1IndSHA.gitSHA(sourceFilePath: missingSrc, cwd: cwdBDeep, env: [:]) == nil,
          "#585 rework: P1IndSHA never falls back to cwd repo B for deleted source")
    check(P1IndSHA.gitSHA(sourceFilePath: archiveSrcOnly, cwd: cwdBDeep, env: [:]) == nil,
          "#585 rework: P1IndSHA never falls back to cwd repo B for .git-less archive source")
    let envStillWorksDeleted = IndRunIdentity.resolveGitSHA(
        sourceFilePath: missingSrc, cwd: cwdBDeep,
        env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": shaD])
    check(envStillWorksDeleted.sha == shaD && envStillWorksDeleted.source == "env-explicit",
          "#585 rework: explicit MULTILINK_SHA still overrides deleted source tree")

    // 4b. 构建后 HEAD / 松散 ref / packed-refs mtime 晚于二进制构建时间：判 stale-after-build 且 sha 不冒用当前 HEAD
    let futureDate = Date().addingTimeInterval(3600)
    let staleHeadWT = join(root, "stale-head-wt")
    makeBranchRepo(staleHeadWT, "main", shaA)
    writeIndexV2(staleHeadWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(staleHeadWT, trackedRel), cleanTrackedContent)
    setMtimeOrFail(join(staleHeadWT, trackedRel), oldDate)
    setMtimeOrFail(join(staleHeadWT, ".git/refs/heads/main"), oldDate)
    setMtimeOrFail(join(staleHeadWT, ".git/HEAD"), futureDate)
    let staleHeadSrc = join(staleHeadWT, "Tests/DSCoreTests/File.swift")
    let staleHeadRes = IndRunIdentity.resolveGitSHA(sourceFilePath: staleHeadSrc, cwd: staleHeadWT, env: [:])
    check(staleHeadRes.source == "stale-after-build" && staleHeadRes.sha == "unknown",
          "#585 rework: HEAD moved after binary build must be stale-after-build/unknown, got \(staleHeadRes.sha)/\(staleHeadRes.source)")
    check(P1IndSHA.gitSHA(sourceFilePath: staleHeadSrc, cwd: staleHeadWT, env: [:]) == nil,
          "#585 rework: P1IndSHA rejects HEAD moved after build")

    let staleRefWT = join(root, "stale-ref-wt")
    makeBranchRepo(staleRefWT, "main", shaA)
    writeIndexV2(staleRefWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(staleRefWT, trackedRel), cleanTrackedContent)
    setMtimeOrFail(join(staleRefWT, trackedRel), oldDate)
    setMtimeOrFail(join(staleRefWT, ".git/HEAD"), oldDate)
    setMtimeOrFail(join(staleRefWT, ".git/refs/heads/main"), futureDate)
    let staleRefRes = IndRunIdentity.resolveGitSHA(sourceFilePath: join(staleRefWT, trackedRel), cwd: staleRefWT, env: [:])
    check(staleRefRes.source == "stale-after-build" && staleRefRes.sha == "unknown",
          "#585 rework: loose branch ref moved after build must be stale-after-build/unknown, got \(staleRefRes.sha)/\(staleRefRes.source)")

    let stalePackedWT = join(root, "stale-packed-wt")
    makeHeadRepo(stalePackedWT, "ref: refs/heads/packed-main\n")
    writeFile(join(stalePackedWT, ".git/packed-refs"), "\(shaA) refs/heads/packed-main\n")
    writeIndexV2(stalePackedWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(stalePackedWT, trackedRel), cleanTrackedContent)
    setMtimeOrFail(join(stalePackedWT, trackedRel), oldDate)
    setMtimeOrFail(join(stalePackedWT, ".git/HEAD"), oldDate)
    setMtimeOrFail(join(stalePackedWT, ".git/packed-refs"), futureDate)
    let stalePackedRes = IndRunIdentity.resolveGitSHA(sourceFilePath: join(stalePackedWT, trackedRel), cwd: stalePackedWT, env: [:])
    check(stalePackedRes.source == "stale-after-build" && stalePackedRes.sha == "unknown",
          "#585 rework: packed-refs ref moved after build must be stale-after-build/unknown, got \(stalePackedRes.sha)/\(stalePackedRes.source)")

    // 干净且 HEAD/ref 早于构建的对照夹具：仍判 git-source-tree
    let cleanOldWT = join(root, "clean-old-wt")
    makeBranchRepo(cleanOldWT, "main", shaA)
    writeIndexV2(cleanOldWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(cleanOldWT, trackedRel), cleanTrackedContent)
    setMtimeOrFail(join(cleanOldWT, trackedRel), oldDate)
    setMtimeOrFail(join(cleanOldWT, ".git/HEAD"), oldDate)
    setMtimeOrFail(join(cleanOldWT, ".git/refs/heads/main"), oldDate)
    let cleanOldSrc = join(cleanOldWT, trackedRel)
    let cleanOldRes = IndRunIdentity.resolveGitSHA(sourceFilePath: cleanOldSrc, cwd: cwdBDeep, env: [:])
    check(cleanOldRes.sha == shaA && cleanOldRes.source == "git-source-tree",
          "#585 rework: clean source tree whose HEAD/ref predate binary keeps git-source-tree (\(cleanOldRes.sha)/\(cleanOldRes.source))")
    check(P1IndSHA.gitSHA(sourceFilePath: cleanOldSrc, cwd: cwdBDeep, env: [:]) == shaA,
          "#585 rework: P1IndSHA returns source tree sha for clean pre-build HEAD")

    // 4c. dirty 跟踪文件（HEAD/ref/index mtime 全早于构建，仅内容偏离 index）：异尺寸与同尺寸都必须判 dirty-worktree
    let dirtySizeWT = join(root, "dirty-size-wt")
    makeBranchRepo(dirtySizeWT, "main", shaA)
    writeIndexV2(dirtySizeWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(dirtySizeWT, trackedRel), "let trackedValue = 222 // dirty after build\n")
    setMtimeOrFail(join(dirtySizeWT, trackedRel), oldDate)
    setMtimeOrFail(join(dirtySizeWT, ".git/HEAD"), oldDate)
    setMtimeOrFail(join(dirtySizeWT, ".git/refs/heads/main"), oldDate)
    let dirtySizeRes = IndRunIdentity.resolveGitSHA(sourceFilePath: join(dirtySizeWT, trackedRel), cwd: dirtySizeWT, env: [:])
    check(dirtySizeRes.sha == "unknown" && dirtySizeRes.source == "dirty-worktree",
          "#585 rework: size-changed tracked dirty file yields dirty-worktree/unknown (\(dirtySizeRes.sha)/\(dirtySizeRes.source))")
    check(P1IndSHA.gitSHA(sourceFilePath: join(dirtySizeWT, trackedRel), cwd: dirtySizeWT, env: [:]) == nil,
          "#585 rework: P1IndSHA rejects dirty size-changed worktree")

    let dirtySameSizeWT = join(root, "dirty-samesize-wt")
    makeBranchRepo(dirtySameSizeWT, "main", shaA)
    writeIndexV2(dirtySameSizeWT, trackedRel, cleanTrackedSize, cleanTrackedSHA1)
    writeFile(join(dirtySameSizeWT, trackedRel), "let trackedValue = 9\n")
    setMtimeOrFail(join(dirtySameSizeWT, trackedRel), oldDate)
    setMtimeOrFail(join(dirtySameSizeWT, ".git/HEAD"), oldDate)
    setMtimeOrFail(join(dirtySameSizeWT, ".git/refs/heads/main"), oldDate)
    let dirtySameSizeRes = IndRunIdentity.resolveGitSHA(sourceFilePath: join(dirtySameSizeWT, trackedRel), cwd: dirtySameSizeWT, env: [:])
    check(dirtySameSizeRes.sha == "unknown" && dirtySameSizeRes.source == "dirty-worktree",
          "#585 rework: same-size content-modified tracked file detected via blob hash as dirty-worktree (\(dirtySameSizeRes.sha)/\(dirtySameSizeRes.source))")

    // 4d. IndEvidenceVerifier 对非可信 shaSource 一律拒判 pass 与 allowsClaimingPass；可信白名单仍放行
    let verifierBaseBundle = IndMatrixRunner.buildBundle(
        specs: IndMatrixCatalog.cohortSpecs(), catalogID: IndScenarioCatalog.cohortCatalogID, target: indP0Target(),
        baselineSHAOverride: shaE
    ) { P0MultilinkNodeAdapter(context: $0) }
    for (sourceTag, claimedSHA, trustedExpect) in [
        ("git-worktree", shaB, false),
        ("stale-after-build", shaB, false),
        ("dirty-worktree", shaA, false),
        ("unavailable", "unknown", false),
        ("unknown", shaB, false),
        ("git-source-tree", shaA, true),
        ("env-explicit", shaD, true),
        ("github-actions-env", shaE, true),
        ("explicit-test-fixture", shaE, true),
    ] {
        let vdir = indMakeTempDir("sha-source-gate-\(sourceTag)")
        indRemoveDir(vdir)
        try? IndEvidenceWriter.writeBundle(
            dir: vdir, manifest: verifierBaseBundle.manifest, eventsData: verifierBaseBundle.eventsData,
            assertionsData: verifierBaseBundle.assertionsData, faultTimeline: verifierBaseBundle.faultTimeline,
            summary: verifierBaseBundle.summary, cleanup: verifierBaseBundle.cleanup)
        if let mData = try? Data(contentsOf: URL(fileURLWithPath: vdir + "/manifest.json")),
           var m = (try? JSONSerialization.jsonObject(with: mData)) as? [String: Any],
           let sData = try? Data(contentsOf: URL(fileURLWithPath: vdir + "/summary.json")),
           var s = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any] {
            m["shaSource"] = sourceTag
            m["baselineSHA"] = claimedSHA
            s["baselineSHA"] = claimedSHA
            _ = writeJSONObj(m, to: vdir + "/manifest.json")
            _ = writeJSONObj(s, to: vdir + "/summary.json")
        }
        let vr = IndEvidenceVerifier.verify(directory: vdir)
        check(!trustedExpect || (vr.verdict == .pass && vr.allowsClaimingPass(targetKind: "p0-simulation-model")),
              "#585 shaSource '\(sourceTag)' (trusted) should pass and allow exact model scope, got \(vr.verdict.rawValue)")
        check(trustedExpect || (vr.verdict != .pass && !vr.allowsClaimingPass(targetKind: "p0-simulation-model")),
              "#585 shaSource '\(sourceTag)' (untrusted) must not verify pass or allow claiming pass, got \(vr.verdict.rawValue), allow=\(vr.allowsClaimingPass(targetKind: "p0-simulation-model"))")
        indRemoveDir(vdir)
    }

    // 4e. P1IndSHA.originLabel 与 IndRunIdentity.source 口径一致，不伪造来源标签；显式 executablePath mtime 门禁生效
    check(P1IndSHA.originLabel(for: shaA, sourceFilePath: srcAFile, cwd: cwdBDeep, env: [:]) == "git-source-tree",
          "#585 originLabel matches IndRunIdentity source for clean source tree")
    check(P1IndSHA.originLabel(for: shaD, sourceFilePath: archiveFile, cwd: cwdBDeep,
                               env: ["MATCHSTICKS_DRIVER_STAION_MULTILINK_SHA": shaD]) == "env-explicit",
          "#585 originLabel matches IndRunIdentity source env-explicit")
    check(P1IndSHA.originLabel(for: shaE, sourceFilePath: archiveFile, cwd: cwdBDeep,
                               env: ["GITHUB_SHA": shaE]) == "github-actions-env",
          "#585 originLabel matches IndRunIdentity source github-actions-env")
    check(P1IndSHA.originLabel(for: shaB, sourceFilePath: archiveFile, cwd: cwdBDeep, env: [:]) == "caller-or-env-supplied-sha",
          "#585 originLabel never labels cwd-B sha as git source when source tree has no identity")
    check(P1IndSHA.originLabel(for: shaA, sourceFilePath: staleHeadSrc, cwd: staleHeadWT, env: [:]) == "caller-or-env-supplied-sha",
          "#585 originLabel never labels stale-after-build sha as clean git source")
    check(P1IndSHA.originLabel(for: shaA, sourceFilePath: join(dirtySizeWT, trackedRel), cwd: dirtySizeWT, env: [:]) == "caller-or-env-supplied-sha",
          "#585 originLabel never labels dirty worktree sha as clean git source")
    check(P1IndSHA.originLabel(for: P1IndSHA.archiveFixtureSHA, sourceFilePath: archiveFile, cwd: cwdBDeep, env: [:])
          == "explicit-test-fixture-for-git-archive",
          "#585 originLabel marks explicit archive fixture honestly")

    let fakeBin = join(root, "fake-binary")
    writeFile(fakeBin, "fake-executable")
    setMtimeOrFail(fakeBin, Date(timeIntervalSince1970: 1_600_000_000))
    let olderThanHeadBin = IndRunIdentity.resolveGitSHA(sourceFilePath: srcAFile, cwd: srcAFile, env: [:], executablePath: fakeBin)
    check(olderThanHeadBin.source == "stale-after-build" && olderThanHeadBin.sha == "unknown",
          "#585 binary older than source HEAD/ref mtime must be stale-after-build (got \(olderThanHeadBin.sha)/\(olderThanHeadBin.source))")
    setMtimeOrFail(fakeBin, Date(timeIntervalSince1970: 1_800_000_000))
    let newerThanHeadBin = IndRunIdentity.resolveGitSHA(sourceFilePath: srcAFile, cwd: cwdBDeep, env: [:], executablePath: fakeBin)
    check(newerThanHeadBin.source == "git-source-tree" && newerThanHeadBin.sha == shaA,
          "#585 binary newer than clean source HEAD/ref mtime resolves clean source tree (\(newerThanHeadBin.sha)/\(newerThanHeadBin.source))")

    // 4f. #660：真实 Git 仓库与 linked worktree 中「已暂存但未提交（git add / git rm）」的改动（含构建前与构建后暂存）
    // 都必须判 dirty-worktree，绝不放行 git-source-tree；干净仓库执行 git status 刷新 index stat 缓存后仍保持可信。
    if let gitURL = IndRunIdentity.findGitExecutable() {
        func runGit(_ repoDir: String, _ args: [String]) -> (status: Int32, stdout: String) {
            let p = Process()
            p.executableURL = gitURL
            p.arguments = ["-C", repoDir, "-c", "core.hooksPath=", "-c", "user.name=Test",
                           "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"] + args
            let stripped: Set<String> = [
                "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
                "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
                "GIT_TEMPLATE_DIR",
            ]
            var env: [String: String] = [:]
            for (k, v) in ProcessInfo.processInfo.environment where !stripped.contains(k.uppercased()) {
                env[k] = v
            }
            p.environment = env
            let outPipe = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                return (-1, "")
            }
        }

        let realRepo = join(root, "real-git-660")
        mkdirs(realRepo)
        let realTracked = join(realRepo, "Tests/DSCoreTests/Tracked.swift")
        let realExtra = join(realRepo, "Tests/DSCoreTests/Extra.swift")
        writeFile(realTracked, "let v = 1\n")
        writeFile(realExtra, "let e = 1\n")
        let initRes = runGit(realRepo, ["init", "--template="])
        let addRes = runGit(realRepo, ["add", "."])
        let commitRes = runGit(realRepo, ["commit", "--no-verify", "-m", "init"])
        let headRes = runGit(realRepo, ["rev-parse", "HEAD"])
        let realHead = headRes.stdout.lowercased()
        check(initRes.status == 0 && addRes.status == 0 && commitRes.status == 0 && realHead.count == 40,
              "#660 real git fixture initialized cleanly (init=\(initRes.status), add=\(addRes.status), commit=\(commitRes.status), head=\(realHead))")

        let realBin = join(root, "real-git-660-bin")
        writeFile(realBin, "bin")
        let binAfterInit = Date().addingTimeInterval(30)
        setMtimeOrFail(realBin, binAfterInit)

        // 干净真实仓库：通过
        let realClean = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(realClean.sha == realHead && realClean.source == "git-source-tree",
              "#660 clean real git repo resolves git-source-tree (\(realClean.sha)/\(realClean.source))")

        // 干净仓库执行 git status 刷新 index（即便晚于 binaryMtime）：不产生误报
        _ = runGit(realRepo, ["status", "--porcelain"])
        let binBeforeStatus = Date().addingTimeInterval(-30)
        setMtimeOrFail(join(realRepo, ".git/HEAD"), Date().addingTimeInterval(-60))
        if let headRef = try? String(contentsOfFile: join(realRepo, ".git/HEAD"), encoding: .utf8),
           headRef.hasPrefix("ref: ") {
            let refRel = String(headRef.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            setMtimeOrFail(join(realRepo, ".git/\(refRel)"), Date().addingTimeInterval(-60))
        }
        setMtimeOrFail(join(realRepo, ".git/index"), Date().addingTimeInterval(10))
        setMtimeOrFail(realBin, binBeforeStatus)
        let afterStatus = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(afterStatus.sha == realHead && afterStatus.source == "git-source-tree",
              "#660 git status touching .git/index on clean repo does not false-positive (\(afterStatus.sha)/\(afterStatus.source))")

        // 构建前已 git add 的修改（工作区==index，binary 晚于全部 git 文件，但 index != HEAD）：必须判 dirty-worktree
        writeFile(realTracked, "let v = 2 // staged before build\n")
        check(runGit(realRepo, ["add", "Tests/DSCoreTests/Tracked.swift"]).status == 0, "#660 git add modified file succeeded")
        setMtimeOrFail(realBin, Date().addingTimeInterval(60))
        let stagedPreBuild = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(stagedPreBuild.sha == "unknown" && stagedPreBuild.source == "dirty-worktree",
              "#660 pre-build staged modification must be dirty-worktree/unknown (got \(stagedPreBuild.sha)/\(stagedPreBuild.source))")
        check(P1IndSHA.gitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin) == nil,
              "#660 P1IndSHA rejects pre-build staged modification")

        // 构建后 git add 的修改：同样必须判 dirty-worktree
        setMtimeOrFail(realBin, Date().addingTimeInterval(-30))
        let stagedPostBuild = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(stagedPostBuild.sha == "unknown" && stagedPostBuild.source == "dirty-worktree",
              "#660 post-build staged modification must be dirty-worktree/unknown (got \(stagedPostBuild.sha)/\(stagedPostBuild.source))")

        // 已暂存后再把工作区改回与 HEAD 相同（工作区==HEAD 但 index!=HEAD）：仍必须判 dirty-worktree
        writeFile(realTracked, "let v = 1\n")
        setMtimeOrFail(realBin, Date().addingTimeInterval(60))
        let stagedThenReverted = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(stagedThenReverted.sha == "unknown" && stagedThenReverted.source == "dirty-worktree",
              "#660 staged change reverted only in worktree must still be dirty-worktree/unknown (got \(stagedThenReverted.sha)/\(stagedThenReverted.source))")

        // 恢复已改文件后，测试已暂存新增文件（git add new.swift）
        check(runGit(realRepo, ["reset", "--hard", "HEAD"]).status == 0, "#660 reset before staged-add test")
        let stagedNewFile = join(realRepo, "Tests/DSCoreTests/StagedNew.swift")
        writeFile(stagedNewFile, "let stagedNew = true\n")
        check(runGit(realRepo, ["add", "Tests/DSCoreTests/StagedNew.swift"]).status == 0, "#660 git add new file succeeded")
        setMtimeOrFail(realBin, Date().addingTimeInterval(60))
        let stagedNewRes = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(stagedNewRes.sha == "unknown" && stagedNewRes.source == "dirty-worktree",
              "#660 staged new file must be dirty-worktree/unknown (got \(stagedNewRes.sha)/\(stagedNewRes.source))")

        // 恢复后测试已暂存删除（git rm）
        check(runGit(realRepo, ["reset", "--hard", "HEAD"]).status == 0, "#660 reset before staged-rm test")
        try? fm.removeItem(atPath: stagedNewFile)
        check(runGit(realRepo, ["rm", "Tests/DSCoreTests/Extra.swift"]).status == 0, "#660 git rm succeeded")
        setMtimeOrFail(realBin, Date().addingTimeInterval(60))
        let stagedRmRes = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(stagedRmRes.sha == "unknown" && stagedRmRes.source == "dirty-worktree",
              "#660 staged deletion must be dirty-worktree/unknown (got \(stagedRmRes.sha)/\(stagedRmRes.source))")

        // 提交该改动后重新构建：恢复 git-source-tree 并指向新提交 SHA
        check(runGit(realRepo, ["commit", "--no-verify", "-m", "remove extra"]).status == 0, "#660 commit after staged rm succeeded")
        let newHead = runGit(realRepo, ["rev-parse", "HEAD"]).stdout.lowercased()
        setMtimeOrFail(realBin, Date().addingTimeInterval(120))
        let committedRes = IndRunIdentity.resolveGitSHA(sourceFilePath: realTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(newHead != realHead && committedRes.sha == newHead && committedRes.source == "git-source-tree",
              "#660 clean repo after commit + rebuild resolves new HEAD (\(committedRes.sha)/\(committedRes.source))")

        // linked worktree（.git 为 gitdir: 指针文件）同样拦截已暂存修改
        let linkedWT = join(root, "real-git-660-wt")
        let wtAdd = runGit(realRepo, ["worktree", "add", "--detach", linkedWT, newHead])
        check(wtAdd.status == 0, "#660 real git worktree add succeeded (status=\(wtAdd.status))")
        let wtTracked = join(linkedWT, "Tests/DSCoreTests/Tracked.swift")
        setMtimeOrFail(realBin, Date().addingTimeInterval(180))
        let wtClean = IndRunIdentity.resolveGitSHA(sourceFilePath: wtTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(wtClean.sha == newHead && wtClean.source == "git-source-tree",
              "#660 clean linked worktree resolves git-source-tree (\(wtClean.sha)/\(wtClean.source))")
        writeFile(wtTracked, "let v = 99 // staged in linked worktree\n")
        check(runGit(linkedWT, ["add", "Tests/DSCoreTests/Tracked.swift"]).status == 0, "#660 git add in linked worktree succeeded")
        setMtimeOrFail(realBin, Date().addingTimeInterval(240))
        let wtStaged = IndRunIdentity.resolveGitSHA(sourceFilePath: wtTracked, cwd: cwdBDeep, env: [:], executablePath: realBin)
        check(wtStaged.sha == "unknown" && wtStaged.source == "dirty-worktree",
              "#660 staged edit in linked worktree must be dirty-worktree/unknown (got \(wtStaged.sha)/\(wtStaged.source))")
    } else {
        check(false, "#660 git executable must be discoverable for real staged-dirty regression")
    }
}
