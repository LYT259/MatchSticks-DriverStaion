import Foundation
import DSCore

// MARK: - 联机练习房间 · MSRM v2 P3 显式门控 BLE 链路桥回归测试
//
// 纯软件内存仿真与确定性可控时钟（零物理蓝牙硬件、零固定端口、零机器人控制符号），覆盖：
//   1. 默认 `.productionDisabled` fail-closed 门禁、`.experimentalBridgeOptIn` 与 FFI 数值契约；
//   2. 小 MTU（20B / 23B / 185B）双向 MSRM v2 帧经 BT-SAR 完整往返与会话中 MTU 缩减；
//   3. 急停帧抢占队首（优先于排队中的批量帧与关键帧）及保留字节与反压驱逐；
//   4. 慢对端反压隔离、卡滞超时仅摘除慢对端、同步重入写就绪防死锁防丢唤醒；
//   5. 畸形 / 截断 / 乱序 / 重复 / 错序号 / 错版本 / 坏 CRC / 超时 / 同键冲突 fail-closed 与代次隔离；
//   6. 适配器断电 / 撤权 / 不支持 / 断链清理与恢复（零伪造急停、零旧半帧泄漏）；
//   7. 与真实 `MatchRoomMultilinkHostAdapter` / `MatchRoomMultilinkMemberAdapter` 的端到端多路容灾集成。

private final class BLEBridgeSimClock: MatchRoomClock, @unchecked Sendable {
    var time: TimeInterval = 100
    func now() -> TimeInterval { time }
}

private final class BLEBridgeLoopbackDriver: MatchRoomMultilinkBLELinkDriver, @unchecked Sendable {
    struct WireRecord {
        let peerID: MatchRoomBluetoothPeerID
        let fragment: Data
    }

    var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    let topology: MatchRoomBluetoothTopology
    var canActivelyDisconnectPeer: Bool
    var defaultPayloadLimit: Int

    private(set) var peerPayloadLimits: [MatchRoomBluetoothPeerID: Int] = [:]
    var backpressuredPeers: Set<MatchRoomBluetoothPeerID> = []
    var unavailablePeers: Set<MatchRoomBluetoothPeerID> = []
    var failOpenPeers: Set<MatchRoomBluetoothPeerID> = []
    private(set) var closedPeers: [MatchRoomBluetoothPeerID] = []
    private(set) var delivered: [WireRecord] = []
    private(set) var wireTrace: [WireRecord] = []
    private(set) var advertisingActive = false
    private(set) var scanningActive = false

    /// 可选同步钩子：用于在 `openLink` 或 `writeFragment` 内触发确定性重入或即时转发。
    var onOpenLink: ((MatchRoomBluetoothPeerID) -> Void)?
    var onWriteFragment: ((MatchRoomBluetoothPeerID, Data) -> MatchRoomBluetoothWriteResult?)?

    init(topology: MatchRoomBluetoothTopology = .hostPeripheral,
         canActivelyDisconnectPeer: Bool = true,
         defaultPayloadLimit: Int = MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU) {
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
        self.defaultPayloadLimit = defaultPayloadLimit
    }

    func setPayloadLimit(_ limit: Int, for peer: MatchRoomBluetoothPeerID) {
        peerPayloadLimits[peer] = limit
    }

    func drainDelivered() -> [WireRecord] {
        let copy = delivered
        delivered.removeAll(keepingCapacity: true)
        return copy
    }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, metaPayload: Data) -> Bool {
        guard adapterState == .poweredOn else { return false }
        advertisingActive = true
        return true
    }

    func stopAdvertising() {
        advertisingActive = false
    }

    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        guard adapterState == .poweredOn else { return false }
        scanningActive = true
        return true
    }

    func stopScanning() {
        scanningActive = false
    }

    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        guard adapterState == .poweredOn, !failOpenPeers.contains(peer) else { return false }
        unavailablePeers.remove(peer)
        onOpenLink?(peer)
        return true
    }

    func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        closedPeers.append(peer)
    }

    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        if let custom = onWriteFragment?(peer, fragment) {
            return custom
        }
        guard adapterState == .poweredOn, !unavailablePeers.contains(peer) else { return .unavailable }
        if backpressuredPeers.contains(peer) { return .backpressured }
        let record = WireRecord(peerID: peer, fragment: fragment)
        delivered.append(record)
        wireTrace.append(record)
        return .accepted
    }

    func negotiatedPayloadLimit(for peer: MatchRoomBluetoothPeerID) -> Int {
        peerPayloadLimits[peer] ?? defaultPayloadLimit
    }
}

/// 连接双端 `MatchRoomMultilinkBLEBridge` 的确定性内存空气通道（显式 `pump` 交付，便于按片观测与故障注入）。
private final class BLEBridgeAirPair {
    let hostPeerID = MatchRoomBluetoothPeerID(rawValue: 1)
    let memberPeerID = MatchRoomBluetoothPeerID(rawValue: 2)
    let clock: BLEBridgeSimClock
    let hostDriver: BLEBridgeLoopbackDriver
    let memberDriver: BLEBridgeLoopbackDriver
    let hostBridge: MatchRoomMultilinkBLEBridge
    let memberBridge: MatchRoomMultilinkBLEBridge

    init(clock: BLEBridgeSimClock,
         payloadLimit: Int = MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU,
         limits: MatchRoomMultilinkBLEBridgeLimits = MatchRoomMultilinkBLEBridgeLimits()) throws {
        self.clock = clock
        self.hostDriver = BLEBridgeLoopbackDriver(topology: .hostPeripheral, defaultPayloadLimit: payloadLimit)
        self.memberDriver = BLEBridgeLoopbackDriver(topology: .hostPeripheral, defaultPayloadLimit: payloadLimit)
        self.hostBridge = try MatchRoomMultilinkBLEBridge(driver: hostDriver,
                                                          limits: limits,
                                                          gate: .experimentalBridgeOptIn,
                                                          clock: clock)
        self.memberBridge = try MatchRoomMultilinkBLEBridge(driver: memberDriver,
                                                            limits: limits,
                                                            gate: .experimentalBridgeOptIn,
                                                            clock: clock)
    }

    func connectBoth(payloadLimit: Int? = nil) throws {
        if let payloadLimit {
            hostDriver.setPayloadLimit(payloadLimit, for: memberPeerID)
            memberDriver.setPayloadLimit(payloadLimit, for: hostPeerID)
        }
        try hostBridge.onPeerConnected(memberPeerID, mtuPayload: payloadLimit, at: clock.now())
        try memberBridge.onPeerConnected(hostPeerID, mtuPayload: payloadLimit, at: clock.now())
    }

    func wireOpenHooks() {
        memberDriver.onOpenLink = { [weak self] _ in
            guard let self else { return }
            _ = try? self.hostBridge.onPeerConnected(self.memberPeerID, at: self.clock.now())
            _ = try? self.memberBridge.onPeerConnected(self.hostPeerID, at: self.clock.now())
        }
        hostDriver.onOpenLink = { [weak self] _ in
            guard let self else { return }
            _ = try? self.hostBridge.onPeerConnected(self.memberPeerID, at: self.clock.now())
            _ = try? self.memberBridge.onPeerConnected(self.hostPeerID, at: self.clock.now())
        }
    }

    @discardableResult
    func pump(maxRounds: Int = 64) -> Int {
        var deliveredTotal = 0
        for _ in 0..<maxRounds {
            let fromHost = hostDriver.drainDelivered()
            let fromMember = memberDriver.drainDelivered()
            if fromHost.isEmpty && fromMember.isEmpty { break }
            for rec in fromHost {
                deliveredTotal += 1
                memberBridge.onFragment(rec.fragment, from: hostPeerID, at: clock.now())
            }
            for rec in fromMember {
                deliveredTotal += 1
                hostBridge.onFragment(rec.fragment, from: memberPeerID, at: clock.now())
            }
        }
        return deliveredTotal
    }
}

private func bleBridgeMembership(_ index: UInt32) -> MatchRoomMultilinkProtocol.MembershipID {
    .init(uuidString: String(format: "50000000-0000-4000-8000-%012x", index))!
}

private func bleBridgeMakeBulkFrame(roomID: UInt64 = 0x5001,
                                    sender: MatchRoomMemberID = .host,
                                    messageID: UInt64,
                                    payloadLength: Int,
                                    fillByte: UInt8) -> MatchRoomMultilinkProtocol.Frame {
    let direction: MatchRoomMultilinkProtocol.Direction = sender == .host ? .hostToMember : .memberToHost
    let message = MatchRoomMultilinkProtocol.Message(
        direction: direction,
        key: .init(roomID: MatchRoomID(rawValue: roomID),
                   senderID: sender,
                   membershipID: bleBridgeMembership(sender.rawValue),
                   attachmentID: 1,
                   messageID: messageID),
        kind: .diagnostic,
        revision: 0,
        stateFingerprint: 0,
        body: .data(Data(repeating: fillByte, count: payloadLength))
    )
    return .ordinary(message)
}

private func bleBridgeMakeHeartbeatFrame(roomID: UInt64 = 0x5001,
                                         sender: MatchRoomMemberID = .host,
                                         messageID: UInt64,
                                         sequence: UInt64) -> MatchRoomMultilinkProtocol.Frame {
    let direction: MatchRoomMultilinkProtocol.Direction = sender == .host ? .hostToMember : .memberToHost
    let message = MatchRoomMultilinkProtocol.Message(
        direction: direction,
        key: .init(roomID: MatchRoomID(rawValue: roomID),
                   senderID: sender,
                   membershipID: bleBridgeMembership(sender.rawValue),
                   attachmentID: 1,
                   messageID: messageID),
        kind: .heartbeat,
        revision: 1,
        stateFingerprint: 0xABCD_1234,
        body: .heartbeat(.init(attachmentID: 1, sequence: sequence,
                               echoAttachmentID: nil, echoSequence: nil,
                               revision: 1, stateFingerprint: 0xABCD_1234))
    )
    return .ordinary(message)
}

private func bleBridgeMakeJoinFrame(displayName: String = "Member") -> MatchRoomMultilinkProtocol.Frame {
    let membership = bleBridgeMembership(2)
    let join = MatchRoomMultilinkProtocol.Join(roomCode: MatchRoomCode("000123")!,
                                               displayName: displayName,
                                               capabilities: .all,
                                               membershipID: membership,
                                               attachmentID: 1)
    let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0),
                                                    senderID: MatchRoomMemberID(rawValue: 0),
                                                    membershipID: membership,
                                                    attachmentID: 1,
                                                    messageID: 1)
    return .ordinary(.init(direction: .memberToHost, key: key, kind: .join,
                           revision: 0, stateFingerprint: 0, body: .join(join)))
}

private func bleBridgeMakeEmergencyFrame(roomID: UInt64 = 0x5001,
                                         origin: MatchRoomMemberID = MatchRoomMemberID(rawValue: 2),
                                         sequence: UInt64 = 1) -> MatchRoomMultilinkProtocol.Frame {
    .emergency(.init(roomID: MatchRoomID(rawValue: roomID),
                     originMemberID: origin,
                     originMembershipID: bleBridgeMembership(origin.rawValue),
                     incidentSequence: sequence))
}

// MARK: 1. Fail-closed 门禁与 DSCoreBluetoothProtoFFI 数值契约

func matchRoomMultilinkBLEBridgeGateAndFFIContractTests() {
    let clock = BLEBridgeSimClock()
    let driver = BLEBridgeLoopbackDriver()

    // 1.1 默认门控必须为 .productionDisabled 且严格 fail-closed
    check(MatchRoomMultilinkBluetoothGate.defaultGate == .productionDisabled,
          "BLE bridge default gate is strictly .productionDisabled")
    check(!MatchRoomMultilinkBluetoothGate.productionDisabled.permitsMultilinkConnection
          && !MatchRoomMultilinkBluetoothGate.productionDisabled.permitsExperimentalBridge,
          ".productionDisabled permits neither multilink connection nor experimental bridge")
    check(MatchRoomMultilinkBluetoothGate.simulationOnly.permitsMultilinkConnection
          && !MatchRoomMultilinkBluetoothGate.simulationOnly.permitsExperimentalBridge,
          ".simulationOnly permits simulation connection but NOT experimental bridge")
    check(MatchRoomMultilinkBluetoothGate.experimentalBridgeOptIn.permitsMultilinkConnection
          && MatchRoomMultilinkBluetoothGate.experimentalBridgeOptIn.permitsExperimentalBridge,
          ".experimentalBridgeOptIn explicitly opts into both bridge and multilink connection")

    do {
        _ = try MatchRoomMultilinkBLEBridge(driver: driver, clock: clock)
        check(false, "default gate omitting parameter must fail closed")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        check(error == .productionGateClosed, "default gate throws .productionGateClosed")
    } catch {
        check(false, "unexpected error type for default gate: \(error)")
    }

    do {
        _ = try MatchRoomMultilinkBLEBridge(driver: driver, gate: .productionDisabled, clock: clock)
        check(false, "explicit .productionDisabled must fail closed")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        check(error == .productionGateClosed, "explicit .productionDisabled throws .productionGateClosed")
    } catch {
        check(false, "unexpected error type for .productionDisabled: \(error)")
    }

    do {
        _ = try MatchRoomMultilinkBLEBridge(driver: driver, gate: .simulationOnly, clock: clock)
        check(false, ".simulationOnly must not open experimental BLE bridge")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        check(error == .productionGateClosed, ".simulationOnly throws .productionGateClosed on bridge")
    } catch {
        check(false, "unexpected error type for .simulationOnly: \(error)")
    }

    // 1.2 适配器非 poweredOn 与非法 limits 均 fail-closed
    for badState in [MatchRoomBluetoothAdapterState.poweredOff, .unauthorized, .unsupported] {
        driver.adapterState = badState
        do {
            _ = try MatchRoomMultilinkBLEBridge(driver: driver, gate: .experimentalBridgeOptIn, clock: clock)
            check(false, "bridge init must fail closed when adapter is \(badState)")
        } catch let error as MatchRoomMultilinkBLEBridgeError {
            check(error == .adapterUnavailable, "adapter \(badState) throws .adapterUnavailable")
        } catch {
            check(false, "unexpected error for adapter \(badState): \(error)")
        }
    }
    driver.adapterState = .poweredOn

    var badLimits = MatchRoomMultilinkBLEBridgeLimits()
    badLimits.emergencyReserveBytes = badLimits.maxTotalQueuedBytes
    do {
        _ = try MatchRoomMultilinkBLEBridge(driver: driver, limits: badLimits,
                                            gate: .experimentalBridgeOptIn, clock: clock)
        check(false, "invalid bridge limits must throw .invalidLimits")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        check(error == .invalidLimits, "invalid limits throws .invalidLimits")
    } catch {
        check(false, "unexpected error for invalid limits: \(error)")
    }

    // 1.3 MatchRoomBluetoothMultilinkConnection 默认门控仍 fail-closed，显式 .experimentalBridgeOptIn 可经适配器接入
    let adapted = MatchRoomMultilinkBLEDriverAdapter(linkDriver: driver)
    do {
        _ = try MatchRoomBluetoothMultilinkConnection(driver: adapted, peer: MatchRoomBluetoothPeerID(rawValue: 9),
                                                       clock: clock)
        check(false, "MatchRoomBluetoothMultilinkConnection default gate must fail closed")
    } catch let error as MatchRoomMultilinkBluetoothError {
        check(error == .productionGateClosed, "MatchRoomBluetoothMultilinkConnection default gate throws .productionGateClosed")
    } catch {
        check(false, "unexpected error for default multilink connection gate: \(error)")
    }
    let optedConn = try? MatchRoomBluetoothMultilinkConnection(driver: adapted,
                                                                peer: MatchRoomBluetoothPeerID(rawValue: 9),
                                                                gate: .experimentalBridgeOptIn,
                                                                clock: clock)
    check(optedConn != nil, "MatchRoomBluetoothMultilinkConnection accepts explicit .experimentalBridgeOptIn")
    optedConn?.close()

    // 1.4 DSCoreBluetoothProtoFFI 数值编码契约（mds_ble_proto_ffi.h）
    check(MatchRoomMultilinkBLEFFIContract.decodeTopology(0) == .hostPeripheral
          && MatchRoomMultilinkBLEFFIContract.decodeTopology(1) == .hostCentral
          && MatchRoomMultilinkBLEFFIContract.decodeTopology(2) == nil,
          "FFI topology code mapping matches mds_ble_proto_ffi.h")
    check(MatchRoomMultilinkBLEFFIContract.decodeAdapterState(0) == .poweredOn
          && MatchRoomMultilinkBLEFFIContract.decodeAdapterState(1) == .poweredOff
          && MatchRoomMultilinkBLEFFIContract.decodeAdapterState(2) == .unauthorized
          && MatchRoomMultilinkBLEFFIContract.decodeAdapterState(3) == .unsupported
          && MatchRoomMultilinkBLEFFIContract.decodeAdapterState(4) == nil,
          "FFI adapter state code mapping matches mds_ble_proto_ffi.h")
    check(MatchRoomMultilinkBLEFFIContract.decodeWriteResult(0) == .accepted
          && MatchRoomMultilinkBLEFFIContract.decodeWriteResult(1) == .backpressured
          && MatchRoomMultilinkBLEFFIContract.decodeWriteResult(2) == .unavailable
          && MatchRoomMultilinkBLEFFIContract.decodeWriteResult(-1) == .unavailable
          && MatchRoomMultilinkBLEFFIContract.decodeWriteResult(99) == .unavailable,
          "FFI write result mapping is fail-closed for unknown values")
    check(MatchRoomMultilinkBLEFFIContract.decodeScanStopReason(0) == .restartBudgetExhausted
          && MatchRoomMultilinkBLEFFIContract.decodeScanStopReason(1) == .abnormalStop
          && MatchRoomMultilinkBLEFFIContract.decodeScanStopReason(2) == nil,
          "FFI scan stop reason mapping matches mds_ble_proto_ffi.h")
    check(MatchRoomMultilinkBLEFFIContract.decodeAdvertisingFailReason(0) == .gattSetupFailed
          && MatchRoomMultilinkBLEFFIContract.decodeAdvertisingFailReason(1) == .startAdvertisingFailed
          && MatchRoomMultilinkBLEFFIContract.decodeAdvertisingFailReason(2) == nil,
          "FFI advertising fail reason mapping matches mds_ble_proto_ffi.h")
    check(MatchRoomMultilinkBLEFFIContract.characteristicUUID(for: 0) == MatchRoomBluetoothDiscovery.roomMetaCharacteristicUUID
          && MatchRoomMultilinkBLEFFIContract.characteristicUUID(for: 1) == MatchRoomBluetoothDiscovery.clientToHostCharacteristicUUID
          && MatchRoomMultilinkBLEFFIContract.characteristicUUID(for: 2) == MatchRoomBluetoothDiscovery.hostToClientCharacteristicUUID
          && MatchRoomMultilinkBLEFFIContract.characteristicUUID(for: 3) == nil,
          "FFI characteristic UUID mapping matches ADR-0030")

    // MTU 钳制（与 crates/mds-ble/src/lib.rs 逐值一致）
    check(MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(23).writePayloadLimit == 20
          && MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(10).writePayloadLimit == 20
          && MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(188).writePayloadLimit == 185
          && MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(247).writePayloadLimit == 244
          && MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(517).writePayloadLimit == 512
          && MatchRoomMultilinkBLEFFIContract.clampATTMtuToPayload(1024).writePayloadLimit == 512,
          "ATT MTU clamping respects 20..512B GATT payload limits")
    check(MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(0).writePayloadLimit == 20
          && MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(20).writePayloadLimit == 20
          && MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(23).writePayloadLimit == 23
          && MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(185).writePayloadLimit == 185
          && MatchRoomMultilinkBLEFFIContract.clampPayloadLimit(900).writePayloadLimit == 512,
          "payload limit clamping handles 20/23/185B and bounds")

    // 1.5 FFI VTable 驱动与 RoomMeta v2 / 发现事件（#593 / #603）
    var rawAdapter: UInt8 = 0
    var rawWriteRC: Int32 = 0
    var lastUUID = ""
    var lastMeta = Data()
    let vtableDriver = MatchRoomMultilinkBLEFFIVTableDriver(
        topology: .hostPeripheral,
        vtable: MatchRoomMultilinkBLEFFIVTable(
            adapterStateCode: { rawAdapter },
            startAdvertising: { uuid, meta in
                lastUUID = uuid
                lastMeta = meta
                return 1
            },
            startScanning: { uuid in
                lastUUID = uuid
                return 1
            },
            writeFragment: { _, _ in rawWriteRC },
            negotiatedMTUPayload: { _ in 185 }
        )
    )
    rawAdapter = 99
    check(vtableDriver.adapterState == .unsupported, "unknown FFI adapter state fails closed to .unsupported")
    rawAdapter = 0
    rawWriteRC = -7
    check(vtableDriver.writeFragment(Data([1]), to: MatchRoomBluetoothPeerID(rawValue: 1)) == .unavailable,
          "unknown FFI write rc fails closed to .unavailable")
    rawWriteRC = 0

    let bridge = try! MatchRoomMultilinkBLEBridge(driver: vtableDriver, gate: .experimentalBridgeOptIn, clock: clock)
    let code = MatchRoomCode("000123")!
    check(bridge.startAdvertising(roomCode: code, displayName: "HostA"), "v2 BLE advertising starts via FFI vtable")
    check(lastUUID == MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: code, topology: .hostPeripheral).uuidString,
          "v2 BLE advertising uses MSRM v2 UUIDv5 namespace")
    check(MatchRoomMultilinkBluetoothMeta.decode(lastMeta) == .success(
        MatchRoomMultilinkBluetoothMeta(topology: .hostPeripheral, displayName: "HostA", capabilities: .all)
    ), "v2 BLE advertising emits valid RoomMeta v2")
    bridge.onAdvertisingFailed(.gattSetupFailed)
    check(bridge.advertisedUUID == nil, "async advertising failure clears advertisedUUID (#593)")

    check(bridge.startScanning(roomCode: code), "v2 BLE scanning starts")
    bridge.onScanStopped(.restartBudgetExhausted)
    check(bridge.scanningUUID == nil, "platform scan stop clears scanningUUID (#603)")

    let v1Meta = try! MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: "Legacy").encode()
    check(!bridge.onPeerDiscovered(MatchRoomBluetoothPeerID(rawValue: 5), metaPayload: v1Meta),
          "bridge discovery rejects v1 RoomMeta fail-closed")
    check(bridge.onPeerDiscovered(MatchRoomBluetoothPeerID(rawValue: 5), metaPayload: lastMeta),
          "bridge discovery accepts valid RoomMeta v2")

    // 1.6 诚实能力边界声明（不宣称 #552 物理 Windows BLE 或真机安全已验证）
    let boundary = MatchRoomMultilinkBLEBridge.prototypeBoundary
    check(boundary.prototypeOnly && !boundary.hardwareVerified
          && !boundary.physicalWindowsBLE552Verified && !boundary.realRobotSafetyVerified,
          "prototype boundary honestly reports non-hardware / non-#552 status")
    bridge.stop()
}

// MARK: 2. 小 MTU（20B / 23B / 185B）双向 MSRM v2 帧经 BT-SAR 往返与会话中 MTU 缩减

func matchRoomMultilinkBLEBridgeSmallMTURoundtripTests() {
    let smallMTUs: [(label: String, payloadLimit: Int)] = [
        ("20B-min-degraded-ATT23", 20),
        ("23B-small-payload", 23),
        ("185B-bounded-BLE", 185),
    ]

    for entry in smallMTUs {
        let clock = BLEBridgeSimClock()
        let pair = try! BLEBridgeAirPair(clock: clock, payloadLimit: entry.payloadLimit)
        try! pair.connectBoth(payloadLimit: entry.payloadLimit)

        let hostFrames: [MatchRoomMultilinkProtocol.Frame] = [
            bleBridgeMakeHeartbeatFrame(messageID: 1, sequence: 1),
            bleBridgeMakeBulkFrame(sender: .host, messageID: 2, payloadLength: 820, fillByte: 0x5A),
            bleBridgeMakeEmergencyFrame(origin: .host, sequence: 1),
        ]
        let memberFrames: [MatchRoomMultilinkProtocol.Frame] = [
            bleBridgeMakeJoinFrame(displayName: "RobotDriver"),
            bleBridgeMakeBulkFrame(sender: MatchRoomMemberID(rawValue: 2), messageID: 3, payloadLength: 640, fillByte: 0xA5),
            bleBridgeMakeEmergencyFrame(origin: MatchRoomMemberID(rawValue: 2), sequence: 2),
        ]

        var receivedAtMember: [MatchRoomMultilinkProtocol.Frame] = []
        var receivedAtHost: [MatchRoomMultilinkProtocol.Frame] = []

        for frame in hostFrames {
            check((try? pair.hostBridge.enqueueFrame(frame, to: pair.memberPeerID, at: clock.now())) == .enqueued,
                  "\(entry.label) host enqueues frame")
        }
        for frame in memberFrames {
            check((try? pair.memberBridge.enqueueFrame(frame, to: pair.hostPeerID, at: clock.now())) == .enqueued,
                  "\(entry.label) member enqueues frame")
        }

        for tick in 0..<256 {
            clock.time += 0.005
            let s1 = pair.hostBridge.flushRound(at: clock.now(), maxChunksPerPeer: 4)
            let s2 = pair.memberBridge.flushRound(at: clock.now(), maxChunksPerPeer: 4)
            for rec in pair.hostDriver.drainDelivered() {
                check(rec.fragment.count > MatchRoomBluetoothSAR.headerSize
                      && rec.fragment.count <= entry.payloadLimit,
                      "\(entry.label) host chunk \(rec.fragment.count)B respects MTU \(entry.payloadLimit)B")
                if let decoded = pair.memberBridge.onFragment(rec.fragment, from: pair.hostPeerID, at: clock.now()) {
                    receivedAtMember.append(decoded)
                }
            }
            for rec in pair.memberDriver.drainDelivered() {
                check(rec.fragment.count > MatchRoomBluetoothSAR.headerSize
                      && rec.fragment.count <= entry.payloadLimit,
                      "\(entry.label) member chunk \(rec.fragment.count)B respects MTU \(entry.payloadLimit)B")
                if let decoded = pair.hostBridge.onFragment(rec.fragment, from: pair.memberPeerID, at: clock.now()) {
                    receivedAtHost.append(decoded)
                }
            }
            if s1 == 0 && s2 == 0 && tick > 0 { break }
        }

        // 注意：急停帧会抢占同批排队的批量帧，因此比对集合相等且首位必须是急停帧。
        check(receivedAtMember.count == hostFrames.count
              && Set(receivedAtMember) == Set(hostFrames)
              && receivedAtMember.first == hostFrames.last,
              "\(entry.label) member receives all host MSRM v2 frames with emergency first")
        check(receivedAtHost.count == memberFrames.count
              && Set(receivedAtHost) == Set(memberFrames)
              && receivedAtHost.first == memberFrames.last,
              "\(entry.label) host receives all member MSRM v2 frames with emergency first")
        check(!pair.hostBridge.peerIsMidReassembly(pair.memberPeerID)
              && pair.hostBridge.peerReassemblyBufferedBytes(pair.memberPeerID) == 0
              && !pair.memberBridge.peerIsMidReassembly(pair.hostPeerID)
              && pair.memberBridge.peerReassemblyBufferedBytes(pair.hostPeerID) == 0,
              "\(entry.label) leaves clean reassembly buffers after bidirectional roundtrip")
        pair.hostBridge.stop()
        pair.memberBridge.stop()
    }

    // 会话中 MTU 缩减：帧间 185B -> 20B 无缝重新切片；帧中 185B -> 20B 立即 fail-closed 摘除
    let shrinkClock = BLEBridgeSimClock()
    let shrinkPair = try! BLEBridgeAirPair(clock: shrinkClock, payloadLimit: 185)
    try! shrinkPair.connectBoth(payloadLimit: 185)

    let firstFrame = bleBridgeMakeBulkFrame(messageID: 1, payloadLength: 450, fillByte: 0x11)
    check((try? shrinkPair.hostBridge.enqueueFrame(firstFrame, to: shrinkPair.memberPeerID, at: shrinkClock.now())) == .enqueued,
          "mid-session shrink fixture enqueues 185B frame")
    _ = shrinkPair.hostBridge.flushRound(at: shrinkClock.now(), maxChunksPerPeer: 64)
    var decodedAfterFirst = 0
    for rec in shrinkPair.hostDriver.drainDelivered() {
        if shrinkPair.memberBridge.onFragment(rec.fragment, from: shrinkPair.hostPeerID, at: shrinkClock.now()) != nil {
            decodedAfterFirst += 1
        }
    }
    check(decodedAfterFirst == 1, "initial 185B frame delivers cleanly before shrink")

    // 帧间缩减到 20B
    shrinkPair.hostDriver.setPayloadLimit(20, for: shrinkPair.memberPeerID)
    let afterShrinkBulk = bleBridgeMakeBulkFrame(messageID: 2, payloadLength: 260, fillByte: 0x22)
    let afterShrinkEmergency = bleBridgeMakeEmergencyFrame(origin: .host, sequence: 7)
    _ = try! shrinkPair.hostBridge.enqueueFrame(afterShrinkBulk, to: shrinkPair.memberPeerID, at: shrinkClock.now())
    _ = try! shrinkPair.hostBridge.enqueueFrame(afterShrinkEmergency, to: shrinkPair.memberPeerID, at: shrinkClock.now())
    _ = shrinkPair.hostBridge.flushRound(at: shrinkClock.now(), maxChunksPerPeer: 128)
    var maxPostShrinkChunk = 0
    var postShrinkDecoded: [MatchRoomMultilinkBLEFramePriority] = []
    for rec in shrinkPair.hostDriver.drainDelivered() {
        maxPostShrinkChunk = max(maxPostShrinkChunk, rec.fragment.count)
        if let frame = shrinkPair.memberBridge.onFragment(rec.fragment, from: shrinkPair.hostPeerID, at: shrinkClock.now()) {
            postShrinkDecoded.append(MatchRoomMultilinkBLEFramePriority.of(frame))
        }
    }
    check(maxPostShrinkChunk <= 20 && postShrinkDecoded == [.emergency, .bulk],
          "between-frame 185B->20B MTU shrink slices <=20B and preserves emergency preemption")
    check((shrinkPair.hostBridge.peerStats(shrinkPair.memberPeerID)?.mtuShrinkEvents ?? 0) >= 1,
          "MTU shrink is accounted in LinkStats")

    // 帧中缩减（发 1 片 185B 后骤降到 20B）必须 fail-closed
    shrinkPair.hostDriver.setPayloadLimit(185, for: shrinkPair.memberPeerID)
    let largeMid = bleBridgeMakeBulkFrame(messageID: 3, payloadLength: 700, fillByte: 0x44)
    _ = try! shrinkPair.hostBridge.enqueueFrame(largeMid, to: shrinkPair.memberPeerID, at: shrinkClock.now())
    _ = shrinkPair.hostBridge.flushRound(at: shrinkClock.now(), maxChunksPerPeer: 1)
    shrinkPair.hostDriver.setPayloadLimit(20, for: shrinkPair.memberPeerID)
    _ = shrinkPair.hostBridge.flushRound(at: shrinkClock.now(), maxChunksPerPeer: 16)
    let shrinkEvents = shrinkPair.hostBridge.drainEvents()
    let droppedForMtu = !shrinkPair.hostBridge.isPeerConnected(shrinkPair.memberPeerID)
        && shrinkEvents.contains(where: {
            if case .peerDropped(let peer, _, .mtuExceededInFlight) = $0 { return peer == shrinkPair.memberPeerID }
            return false
        })
    check(droppedForMtu, "mid-frame MTU shrink drops peer fail-closed with .mtuExceededInFlight")
    shrinkPair.hostBridge.stop()
    shrinkPair.memberBridge.stop()
}

// MARK: 3. 急停帧抢占队首（优先于排队批量帧与关键帧）及反压驱逐

func matchRoomMultilinkBLEBridgeEmergencyPreemptionTests() {
    for (label, mtu) in [("185B", 185), ("20B", 20)] {
        let clock = BLEBridgeSimClock()
        let pair = try! BLEBridgeAirPair(clock: clock, payloadLimit: mtu)
        try! pair.connectBoth(payloadLimit: mtu)

        // 先入队 8 条 600B 批量帧 + 2 条关键心跳帧，最后入队 1 条急停帧
        for i in 1...8 as ClosedRange<UInt64> {
            let bulk = bleBridgeMakeBulkFrame(messageID: i, payloadLength: 600, fillByte: UInt8(i))
            check((try? pair.hostBridge.enqueueFrame(bulk, to: pair.memberPeerID, at: clock.now())) == .enqueued,
                  "\(label) bulk frame \(i) enqueued")
        }
        for i in 9...10 as ClosedRange<UInt64> {
            let hb = bleBridgeMakeHeartbeatFrame(messageID: i, sequence: i)
            check((try? pair.hostBridge.enqueueFrame(hb, to: pair.memberPeerID, at: clock.now())) == .enqueued,
                  "\(label) critical heartbeat \(i) enqueued")
        }
        let emergency = bleBridgeMakeEmergencyFrame(origin: MatchRoomMemberID(rawValue: 2), sequence: 99)
        check((try? pair.hostBridge.enqueueFrame(emergency, to: pair.memberPeerID, at: clock.now())) == .enqueued,
              "\(label) emergency frame enqueued last")

        var priorities: [MatchRoomMultilinkBLEFramePriority] = []
        for _ in 0..<1500 {
            clock.time += 0.001
            let sent = pair.hostBridge.flushRound(at: clock.now(), maxChunksPerPeer: 1)
            for rec in pair.hostDriver.drainDelivered() {
                if let frame = pair.memberBridge.onFragment(rec.fragment, from: pair.hostPeerID, at: clock.now()) {
                    priorities.append(MatchRoomMultilinkBLEFramePriority.of(frame))
                }
            }
            if sent == 0 { break }
        }

        check(priorities.count == 11
              && priorities[0] == .emergency
              && priorities[1] == .critical
              && priorities[2] == .critical
              && priorities[3...].allSatisfy { $0 == .bulk },
              "\(label) emergency preempts all queued critical & bulk frames (got \(priorities))")
        pair.hostBridge.stop()
        pair.memberBridge.stop()
    }

    // 保留字节与反压驱逐：非急停上限打满时批量帧丢弃而不踢对端，急停帧仍可使用保留空间抢占
    var tight = MatchRoomMultilinkBLEBridgeLimits()
    tight.maxTotalQueuedBytes = 2560
    tight.emergencyReserveBytes = 512 // 非急停上限 2048B
    let clock = BLEBridgeSimClock()
    let pair = try! BLEBridgeAirPair(clock: clock, payloadLimit: 185, limits: tight)
    try! pair.connectBoth(payloadLimit: 185)

    // 装入 2 条 930B 载荷批量帧（每帧 1000B，共 2000B <= 2048B），第 3 条应触发 bulkDroppedBackpressure 且链路仍存活
    let b1 = bleBridgeMakeBulkFrame(messageID: 1, payloadLength: 930, fillByte: 1)
    let b2 = bleBridgeMakeBulkFrame(messageID: 2, payloadLength: 930, fillByte: 2)
    let b3 = bleBridgeMakeBulkFrame(messageID: 3, payloadLength: 930, fillByte: 3)
    check((try? pair.hostBridge.enqueueFrame(b1, to: pair.memberPeerID, at: clock.now())) == .enqueued,
          "tight cap admits first 1000B bulk frame")
    check((try? pair.hostBridge.enqueueFrame(b2, to: pair.memberPeerID, at: clock.now())) == .enqueued,
          "tight cap admits second 1000B bulk frame (2000B / 2048B)")
    check((try? pair.hostBridge.enqueueFrame(b3, to: pair.memberPeerID, at: clock.now())) == .bulkDroppedBackpressure,
          "excess bulk frame is shed under backpressure without dropping peer")
    check(pair.hostBridge.isPeerConnected(pair.memberPeerID),
          "bulk backpressure shedding preserves connected peer")

    // 仅剩 48B 非急停预算，114B 关键心跳入队必须驱逐 1 条尾部批量帧；随后急停帧必由保留空间受理并抢占首位
    let hb = bleBridgeMakeHeartbeatFrame(messageID: 4, sequence: 1)
    let em = bleBridgeMakeEmergencyFrame(origin: .host, sequence: 42)
    check((try? pair.hostBridge.enqueueFrame(hb, to: pair.memberPeerID, at: clock.now())) == .enqueued,
          "critical frame evicts tail bulk to stay within non-emergency cap")
    check((try? pair.hostBridge.enqueueFrame(em, to: pair.memberPeerID, at: clock.now())) == .enqueued,
          "emergency frame always succeeds via reserved budget")

    let stats = pair.hostBridge.peerStats(pair.memberPeerID)
    check((stats?.bulkDroppedBackpressure ?? 0) == 1 && (stats?.bulkEvictedForCritical ?? 0) == 1,
          "eviction and shedding counters match exact operations (stats=\(String(describing: stats)))")

    _ = pair.hostBridge.flushRound(at: clock.now(), maxChunksPerPeer: 128)
    var order: [MatchRoomMultilinkBLEFramePriority] = []
    for rec in pair.hostDriver.drainDelivered() {
        if let frame = pair.memberBridge.onFragment(rec.fragment, from: pair.hostPeerID, at: clock.now()) {
            order.append(MatchRoomMultilinkBLEFramePriority.of(frame))
        }
    }
    check(order == [.emergency, .critical, .bulk],
          "emergency transmits first, then critical, then surviving bulk (got \(order))")

    // 额外验证总预算吃紧时急停帧驱逐尾部批量/关键帧（bulkEvictedForEmergency / criticalEvictedForEmergency）
    var emTight = MatchRoomMultilinkBLEBridgeLimits()
    emTight.maxTotalQueuedBytes = 2048
    emTight.emergencyReserveBytes = 512 // 非急停上限 1536B
    let emPair = try! BLEBridgeAirPair(clock: clock, payloadLimit: 185, limits: emTight)
    try! emPair.connectBoth(payloadLimit: 185)
    // 填 13 条 114B 心跳（1482B <= 1536B）+ 10 条 50B 急停（500B -> 1982B <= 2048B）+ 2 条急停触发驱逐尾部关键帧
    for i in 1...13 as ClosedRange<UInt64> {
        check((try? emPair.hostBridge.enqueueFrame(bleBridgeMakeHeartbeatFrame(messageID: i, sequence: i),
                                                   to: emPair.memberPeerID, at: clock.now())) == .enqueued,
              "emTight critical \(i) enqueued")
    }
    for seq in 1...12 as ClosedRange<UInt64> {
        check((try? emPair.hostBridge.enqueueFrame(bleBridgeMakeEmergencyFrame(origin: .host, sequence: seq),
                                                   to: emPair.memberPeerID, at: clock.now())) == .enqueued,
              "emTight emergency \(seq) enqueued by evicting tail critical if needed")
    }
    check((emPair.hostBridge.peerStats(emPair.memberPeerID)?.criticalEvictedForEmergency ?? 0) >= 1
          && emPair.hostBridge.peerQueuedBytes(emPair.memberPeerID) <= emTight.maxTotalQueuedBytes,
          "emergency evicts tail critical frames when total queue budget is tight")
    emPair.hostBridge.stop()
    emPair.memberBridge.stop()

    pair.hostBridge.stop()
    pair.memberBridge.stop()
}

// MARK: 4. 慢对端反压隔离与重入写就绪安全

func matchRoomMultilinkBLEBridgeSlowPeerIsolationTests() {
    let clock = BLEBridgeSimClock()
    let driver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let txBridge = try! MatchRoomMultilinkBLEBridge(driver: driver, gate: .experimentalBridgeOptIn, clock: clock)
    let rxDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let rxBridge = try! MatchRoomMultilinkBLEBridge(driver: rxDriver, gate: .experimentalBridgeOptIn, clock: clock)

    let peer1 = MatchRoomBluetoothPeerID(rawValue: 11)
    let peer2 = MatchRoomBluetoothPeerID(rawValue: 12)
    let peer3 = MatchRoomBluetoothPeerID(rawValue: 13)
    for peer in [peer1, peer2, peer3] {
        try! txBridge.onPeerConnected(peer, mtuPayload: 185, at: clock.now())
        try! rxBridge.onPeerConnected(peer, mtuPayload: 185, at: clock.now())
    }

    // peer2 永久背压阻塞
    driver.backpressuredPeers.insert(peer2)

    let bulk = bleBridgeMakeBulkFrame(messageID: 1, payloadLength: 400, fillByte: 0x33)
    let emergency = bleBridgeMakeEmergencyFrame(origin: .host, sequence: 77)
    _ = try! txBridge.broadcast(bulk, at: clock.now())
    _ = try! txBridge.broadcast(emergency, at: clock.now())

    _ = txBridge.flushRound(at: clock.now() + 0.01, maxChunksPerPeer: 64)
    var emergencyPeers: [MatchRoomBluetoothPeerID] = []
    for rec in driver.drainDelivered() {
        if case .emergency = rxBridge.onFragment(rec.fragment, from: rec.peerID, at: clock.now() + 0.01) {
            emergencyPeers.append(rec.peerID)
        }
    }
    check(emergencyPeers == [peer1, peer3],
          "slow backpressured peer2 never blocks emergency delivery to healthy peer1 and peer3")
    check(txBridge.peerQueuedBytes(peer1) == 0 && txBridge.peerQueuedBytes(peer3) == 0
          && txBridge.peerQueuedBytes(peer2) > 0,
          "healthy peers drain completely while slow peer remains isolated in outbox")

    // 推进单调时钟越过 sendStallTimeout（默认 2.0s）：验证 flushRound 自身也能摘除背压卡滞的慢对端
    let flushStallDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let flushStallBridge = try! MatchRoomMultilinkBLEBridge(driver: flushStallDriver,
                                                            gate: .experimentalBridgeOptIn,
                                                            clock: clock)
    try! flushStallBridge.onPeerConnected(peer1, mtuPayload: 185, at: clock.now())
    try! flushStallBridge.onPeerConnected(peer2, mtuPayload: 185, at: clock.now())
    flushStallDriver.backpressuredPeers.insert(peer2)
    _ = try! flushStallBridge.broadcast(emergency, at: clock.now())
    _ = flushStallBridge.flushRound(at: clock.now() + 0.01, maxChunksPerPeer: 16)
    check(flushStallBridge.isPeerConnected(peer2) && flushStallBridge.peerQueuedBytes(peer2) > 0,
          "peer2 enters waitingWriteReady under backpressure before stall deadline")
    _ = flushStallBridge.flushRound(at: clock.now() + 2.05, maxChunksPerPeer: 16)
    let flushStallEvents = flushStallBridge.drainEvents()
    check(!flushStallBridge.isPeerConnected(peer2)
          && flushStallBridge.peerQueuedBytes(peer2) == 0
          && flushStallBridge.isPeerConnected(peer1)
          && flushStallEvents.contains(where: {
              if case .peerDropped(let p, _, .sendStalled) = $0 { return p == peer2 }
              return false
          }),
          "flushRound drops a backpressured slow peer once sendStallTimeout expires while leaving healthy peers intact")
    flushStallBridge.stop()

    // 推进单调时钟越过 sendStallTimeout（默认 2.0s）：仅摘除 peer2（经 step）
    clock.time += 2.05
    txBridge.step(at: clock.now())
    let p2Stats = txBridge.peerStats(peer2)
    check(!txBridge.isPeerConnected(peer2)
          && txBridge.peerQueuedBytes(peer2) == 0
          && (p2Stats?.backpressureEvents ?? 0) >= 1
          && (p2Stats?.stallDrops ?? 0) == 1
          && txBridge.isPeerConnected(peer1)
          && txBridge.isPeerConnected(peer3),
          "stall timeout drops ONLY slow peer2 and leaves healthy peer1 & peer3 connected")

    // 同步重入写就绪回调（ready 先于 .backpressured 返回）：绝不死锁、绝不丢唤醒
    let reentrantClock = BLEBridgeSimClock()
    let reentrantDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let reentrantBridge = try! MatchRoomMultilinkBLEBridge(driver: reentrantDriver,
                                                           gate: .experimentalBridgeOptIn,
                                                           clock: reentrantClock)
    let peerR = MatchRoomBluetoothPeerID(rawValue: 99)
    try! reentrantBridge.onPeerConnected(peerR, mtuPayload: 185, at: reentrantClock.now())
    var firstAttempt = true
    var acceptedChunks = 0
    reentrantDriver.onWriteFragment = { peer, _ in
        if firstAttempt {
            firstAttempt = false
            // 在返回 .backpressured 之前同步回调 onReadyToWrite
            _ = reentrantBridge.onReadyToWrite(for: peer, autoFlush: false, at: reentrantClock.now())
            return .backpressured
        }
        acceptedChunks += 1
        return .accepted
    }
    let conn = try! reentrantBridge.makeConnection(for: peerR)
    var writeOutcome: MatchRoomMultilinkWriteOutcome?
    let wire = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeHeartbeatFrame(messageID: 1, sequence: 1))
    conn.write(wire) { writeOutcome = $0 }
    check(writeOutcome == .completed && acceptedChunks == 1 && reentrantBridge.isPeerConnected(peerR),
          "synchronous ready-before-backpressured callback neither deadlocks nor loses wakeup")

    txBridge.stop()
    rxBridge.stop()
    reentrantBridge.stop()
}

// MARK: 5. 畸形 / 截断 / 乱序 / 超时 SAR 与 MSRM v2 帧 fail-closed 拒收及代次隔离

func matchRoomMultilinkBLEBridgeMalformedSARAndFrameTests() {
    let clock = BLEBridgeSimClock()
    let driver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 20)
    let bridge = try! MatchRoomMultilinkBLEBridge(driver: driver, gate: .experimentalBridgeOptIn, clock: clock)
    let healthyPeer = MatchRoomBluetoothPeerID(rawValue: 1)
    let badPeer = MatchRoomBluetoothPeerID(rawValue: 2)

    try! bridge.onPeerConnected(healthyPeer, mtuPayload: 20, at: clock.now())
    let validWire = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeBulkFrame(messageID: 1, payloadLength: 60, fillByte: 0x77))
    var sampleFrag = MatchRoomBluetoothFragmenter(initialSequence: 0)
    let validChunks = try! sampleFrag.fragment(validWire, mtu: .minimumDegraded).get()
    check(validChunks.count >= 4, "malformed test sample splits into >=4 fragments at 20B MTU")

    func runBadCase(_ label: String, inject: (MatchRoomMultilinkBLEBridge, MatchRoomBluetoothPeerID) -> Void,
                    expectReason: (MatchRoomMultilinkBLEPeerDropReason) -> Bool) {
        try! bridge.onPeerConnected(badPeer, mtuPayload: 20, at: clock.now())
        _ = bridge.drainEvents()
        inject(bridge, badPeer)
        let events = bridge.drainEvents()
        let dropped = !bridge.isPeerConnected(badPeer) && events.contains(where: {
            if case .peerDropped(let p, _, let reason) = $0, p == badPeer {
                return expectReason(reason)
            }
            return false
        })
        check(dropped, "malformed case [\(label)] drops badPeer fail-closed")
        check(bridge.isPeerConnected(healthyPeer), "malformed case [\(label)] never disturbs healthyPeer")
    }

    // 5.1 截断分片（<= 4B）
    runBadCase("truncated-4B", inject: { b, p in
        b.onFragment(Data([0x03, 0, 0, 1]), from: p, at: clock.now())
    }, expectReason: { if case .sarError(.truncatedFragment) = $0 { return true }; return false })

    // 5.2 保留标志位非零
    runBadCase("reserved-flags", inject: { b, p in
        var bad = validChunks[0]; bad[0] |= 0x04
        b.onFragment(bad, from: p, at: clock.now())
    }, expectReason: { if case .sarError(.reservedBitsSet) = $0 { return true }; return false })

    // 5.3 非法总片数（0）
    runBadCase("invalid-total-0", inject: { b, p in
        var bad = validChunks[0]; bad[3] = 0
        b.onFragment(bad, from: p, at: clock.now())
    }, expectReason: { if case .sarError(.invalidTotal(0)) = $0 { return true }; return false })

    // 5.4 乱序分片（先送第 1 片再送第 0 片）
    runBadCase("out-of-order-start", inject: { b, p in
        b.onFragment(validChunks[1], from: p, at: clock.now())
    }, expectReason: { if case .sarError(.unexpectedFragmentOrder) = $0 { return true }; return false })

    // 5.5 帧内乱序（送第 0 片后跳到第 2 片）
    runBadCase("out-of-order-mid", inject: { b, p in
        b.onFragment(validChunks[0], from: p, at: clock.now())
        b.onFragment(validChunks[2], from: p, at: clock.now())
    }, expectReason: { if case .sarError(.unexpectedFragmentOrder(expected: 1, actual: 2)) = $0 { return true }; return false })

    // 5.6 重复分片（连续送两次第 0 片）
    runBadCase("duplicate-frag0", inject: { b, p in
        b.onFragment(validChunks[0], from: p, at: clock.now())
        b.onFragment(validChunks[0], from: p, at: clock.now())
    }, expectReason: { if case .sarError(.unexpectedFragmentOrder(expected: 1, actual: 0)) = $0 { return true }; return false })

    // 5.7 帧序号跳变
    runBadCase("sequence-mismatch", inject: { b, p in
        var f0 = MatchRoomBluetoothFragmenter(initialSequence: 0)
        let hb = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeHeartbeatFrame(messageID: 50, sequence: 1))
        for c in try! f0.fragment(hb, mtu: .minimumDegraded).get() {
            b.onFragment(c, from: p, at: clock.now())
        }
        var jumped = MatchRoomBluetoothFragmenter(initialSequence: 7)
        let hb2 = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeHeartbeatFrame(messageID: 51, sequence: 2))
        b.onFragment(try! jumped.fragment(hb2, mtu: .minimumDegraded).get()[0], from: p, at: clock.now())
    }, expectReason: { if case .sarError(.sequenceMismatch(expected: 1, actual: 7)) = $0 { return true }; return false })

    // 5.8 MSRM v1 帧被 BT-SAR（expectedVersion == 2）拒绝，且 enqueueRawFrame 亦拒绝 v1
    let v1Heartbeat = try! MatchRoomFrame.encode(.command(.heartbeat(roomID: MatchRoomID(rawValue: 1),
                                                                     memberID: MatchRoomMemberID(rawValue: 2))))
    runBadCase("msrm-v1-rejected", inject: { b, p in
        var f = MatchRoomBluetoothFragmenter(initialSequence: 0)
        let chunks = try! f.fragment(v1Heartbeat, mtu: .minimumDegraded).get()
        b.onFragment(chunks[0], from: p, at: clock.now())
    }, expectReason: { if case .sarError(.unsupportedVersion(1)) = $0 { return true }; return false })
    do {
        _ = try bridge.enqueueRawFrame(v1Heartbeat, to: healthyPeer, at: clock.now())
        check(false, "enqueueRawFrame must reject v1 frame")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        if case .decodeFailed(.unsupportedVersion(1)) = error {
            check(true, "enqueueRawFrame rejects v1 frame with .unsupportedVersion(1)")
        } else {
            check(false, "unexpected decode error for v1 frame: \(error)")
        }
    } catch {
        check(false, "unexpected error for v1 enqueueRawFrame: \(error)")
    }

    // 5.9 损坏 CRC32C 经 BT-SAR 重组后由 MSRM v2 解码器 fail-closed 拒收
    runBadCase("bad-crc32c", inject: { b, p in
        var corrupted = validWire
        corrupted[corrupted.count - 1] ^= 0xFF
        var f = MatchRoomBluetoothFragmenter(initialSequence: 0)
        for c in try! f.fragment(corrupted, mtu: .minimumDegraded).get() {
            b.onFragment(c, from: p, at: clock.now())
        }
    }, expectReason: { if case .decodeError(.checksumMismatch) = $0 { return true }; return false })

    // 5.10 半帧重组超时
    runBadCase("reassembly-timeout", inject: { b, p in
        b.onFragment(validChunks[0], from: p, at: clock.now())
        check(b.peerIsMidReassembly(p) && b.peerReassemblyBufferedBytes(p) > 0,
              "partial frame is buffered before timeout")
        clock.time += bridge.limits.reassemblyTimeout + 0.1
        b.step(at: clock.now())
    }, expectReason: { if case .sarError(.reassemblyTimedOut) = $0 { return true }; return false })

    // 5.11 同键不同载荷冲突（protocolConflict）
    runBadCase("same-key-conflict", inject: { b, p in
        var f = MatchRoomBluetoothFragmenter(initialSequence: 0)
        let first = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeBulkFrame(messageID: 777, payloadLength: 20, fillByte: 0x01))
        let conflicting = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeBulkFrame(messageID: 777, payloadLength: 20, fillByte: 0x02))
        for c in try! f.fragment(first, mtu: .typicalDLE).get() { b.onFragment(c, from: p, at: clock.now()) }
        for c in try! f.fragment(conflicting, mtu: .typicalDLE).get() { b.onFragment(c, from: p, at: clock.now()) }
    }, expectReason: { $0 == .protocolConflict })

    // 5.12 代次隔离：重连后的旧代次延迟分片与旧代次 readyToWrite 不污染新链路
    let gen1 = try! bridge.onPeerConnected(badPeer, mtuPayload: 20, at: clock.now())
    bridge.onFragment(validChunks[0], from: badPeer, generation: gen1, at: clock.now())
    check(bridge.peerIsMidReassembly(badPeer), "gen1 starts partial reassembly")
    bridge.onPeerDisconnected(badPeer, generation: gen1)
    let gen2 = try! bridge.onPeerConnected(badPeer, mtuPayload: 20, at: clock.now())
    check(gen2 > gen1 && !bridge.peerIsMidReassembly(badPeer) && bridge.peerReassemblyBufferedBytes(badPeer) == 0,
          "reconnected gen2 starts with zero stale reassembly state")
    // 投喂 gen1 的后续坏分片与旧 readyToWrite：被代次门禁静默忽略，不伤 gen2
    check(bridge.onFragment(validChunks[1], from: badPeer, generation: gen1, at: clock.now()) == nil,
          "stale gen1 fragment is ignored")
    check(!bridge.onReadyToWrite(for: badPeer, generation: gen1, at: clock.now()),
          "stale gen1 readyToWrite is ignored")
    check(bridge.isPeerConnected(badPeer) && bridge.peerGeneration(badPeer) == gen2,
          "gen2 stays healthy after stale gen1 callbacks")

    bridge.stop()
}

// MARK: 6. 适配器断电 / 撤权 / 断链清理与恢复（零伪造急停）

func matchRoomMultilinkBLEBridgeAdapterRecoveryTests() {
    let clock = BLEBridgeSimClock()
    let pair = try! BLEBridgeAirPair(clock: clock, payloadLimit: 185)
    try! pair.connectBoth(payloadLimit: 185)

    var hostEvents: [MatchRoomMultilinkBLEBridgeEvent] = []
    pair.hostBridge.onEvent = { hostEvents.append($0) }

    // 启动广播并注入半帧 + 排队帧，随后模拟适配器关闭
    let code = MatchRoomCode("000123")!
    check(pair.hostBridge.startAdvertising(roomCode: code, displayName: "Host"), "advertising active before power-off")
    let hostLink = try! pair.hostBridge.makeConnection(for: pair.memberPeerID)
    var closeReason: String?
    hostLink.onClose = { closeReason = $0 }
    var sampleFrag = MatchRoomBluetoothFragmenter(initialSequence: 0)
    let partialWire = try! MatchRoomMultilinkCodec.encode(bleBridgeMakeBulkFrame(messageID: 1, payloadLength: 200, fillByte: 0x55))
    let partialChunks = try! sampleFrag.fragment(partialWire, mtu: .minimumDegraded).get()
    pair.hostBridge.onFragment(partialChunks[0], from: pair.memberPeerID, at: clock.now())
    check(pair.hostBridge.peerIsMidReassembly(pair.memberPeerID), "mid-frame buffered before power-off")

    // 依次验证 poweredOff / unauthorized / unsupported 均 fail-closed 且绝不伪造急停
    for nonReady in [MatchRoomBluetoothAdapterState.poweredOff, .unauthorized, .unsupported] {
        pair.hostDriver.adapterState = nonReady
        pair.hostBridge.onAdapterStateChanged(nonReady)
        check(!pair.hostBridge.isPeerConnected(pair.memberPeerID)
              && pair.hostBridge.activePeerIDs.isEmpty
              && pair.hostBridge.advertisedUUID == nil,
              "adapter \(nonReady) clears active BLE links and advertising")
        do {
            _ = try pair.hostBridge.makeConnection(for: pair.memberPeerID)
            check(false, "makeConnection must fail while adapter is \(nonReady)")
        } catch let error as MatchRoomMultilinkBLEBridgeError {
            check(error == .adapterUnavailable, "makeConnection throws .adapterUnavailable during \(nonReady)")
        } catch {
            check(false, "unexpected error during \(nonReady): \(error)")
        }
    }

    check(closeReason == "adapterUnavailable(poweredOff)", "hostLink closed with adapterUnavailable(poweredOff)")
    let forgedEmergency = hostEvents.contains(where: {
        if case .emergencyReceived = $0 { return true }
        return false
    })
    check(!forgedEmergency, "adapter power-off / unauthorized / unsupported NEVER forges an emergency event")

    // 适配器恢复 .poweredOn 后可干净重建新代次链路，且无旧半帧残留
    pair.hostDriver.adapterState = .poweredOn
    pair.hostBridge.onAdapterStateChanged(.poweredOn)
    pair.memberBridge.onPeerDisconnected(pair.hostPeerID)
    let newHostGen = try! pair.hostBridge.onPeerConnected(pair.memberPeerID, mtuPayload: 185, at: clock.now())
    let newMemberGen = try! pair.memberBridge.onPeerConnected(pair.hostPeerID, mtuPayload: 185, at: clock.now())
    check(newHostGen >= 2 && newMemberGen >= 2
          && !pair.hostBridge.peerIsMidReassembly(pair.memberPeerID)
          && pair.hostBridge.peerReassemblyBufferedBytes(pair.memberPeerID) == 0,
          "adapter recovery establishes clean new generation with zero stale half-frame")

    let recoveredHB = bleBridgeMakeHeartbeatFrame(messageID: 20, sequence: 1)
    check((try? pair.hostBridge.enqueueFrame(recoveredHB, to: pair.memberPeerID, at: clock.now())) == .enqueued,
          "recovered bridge accepts new MSRM v2 frame")
    _ = pair.hostBridge.flushRound(at: clock.now(), maxChunksPerPeer: 16)
    var recoveredFrames: [MatchRoomMultilinkProtocol.Frame] = []
    for rec in pair.hostDriver.drainDelivered() {
        if let f = pair.memberBridge.onFragment(rec.fragment, from: pair.hostPeerID, at: clock.now()) {
            recoveredFrames.append(f)
        }
    }
    check(recoveredFrames == [recoveredHB], "recovered BLE bridge cleanly round-trips MSRM v2 frame")

    // 待建链握手超时（attach 后底层永不完成 open）：fail-closed 且零伪造急停
    var hsLimits = MatchRoomMultilinkBLEBridgeLimits()
    hsLimits.handshakeTimeout = 0.3 // 仿真超时，非生产期限
    let silentDriver = BLEBridgeLoopbackDriver()
    let silentBridge = try! MatchRoomMultilinkBLEBridge(driver: silentDriver, limits: hsLimits,
                                                        gate: .experimentalBridgeOptIn, clock: clock)
    var silentEvents: [MatchRoomMultilinkBLEBridgeEvent] = []
    silentBridge.onEvent = { silentEvents.append($0) }
    let silentConn = try! silentBridge.makeConnection(for: MatchRoomBluetoothPeerID(rawValue: 77))
    var hsClose: String?
    var hsWrite: MatchRoomMultilinkWriteOutcome?
    silentConn.onClose = { hsClose = $0 }
    _ = silentConn.open()
    silentConn.write(try! MatchRoomMultilinkCodec.encode(bleBridgeMakeJoinFrame())) { hsWrite = $0 }
    clock.time += 0.2
    silentBridge.step(at: clock.now())
    check(hsWrite == nil && hsClose == nil, "pending handshake stays open within deadline")
    clock.time += 0.15
    silentBridge.step(at: clock.now())
    check(hsWrite == .failed("handshakeTimedOut") && hsClose == "handshakeTimedOut"
          && !silentEvents.contains(where: { if case .emergencyReceived = $0 { return true }; return false }),
          "silent handshake times out cleanly without forging emergency")

    // 驱动侧静默切到非 poweredOn（未额外调用 onAdapterStateChanged）：flushRound / step / open 均必须 fail-closed 清理且不伪造急停
    let silentOffPeer = MatchRoomBluetoothPeerID(rawValue: 81)
    let silentOffFlushDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let silentOffFlushBridge = try! MatchRoomMultilinkBLEBridge(driver: silentOffFlushDriver,
                                                                gate: .experimentalBridgeOptIn,
                                                                clock: clock)
    var silentOffFlushEvents: [MatchRoomMultilinkBLEBridgeEvent] = []
    silentOffFlushBridge.onEvent = { silentOffFlushEvents.append($0) }
    try! silentOffFlushBridge.onPeerConnected(silentOffPeer, mtuPayload: 185, at: clock.now())
    let silentOffFlushConn = try! silentOffFlushBridge.makeConnection(for: silentOffPeer)
    var silentOffFlushClose: String?
    silentOffFlushConn.onClose = { silentOffFlushClose = $0 }
    silentOffFlushDriver.adapterState = .poweredOff
    check(silentOffFlushBridge.flushRound(at: clock.now(), maxChunksPerPeer: 16) == 0
          && !silentOffFlushBridge.isPeerConnected(silentOffPeer)
          && silentOffFlushClose == "adapterUnavailable(poweredOff)"
          && !silentOffFlushEvents.contains(where: { if case .emergencyReceived = $0 { return true }; return false }),
          "flushRound detects driver adapter power-off and tears down BLE links fail-closed without forging emergency")
    silentOffFlushBridge.stop()

    let silentOffStepDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let silentOffStepBridge = try! MatchRoomMultilinkBLEBridge(driver: silentOffStepDriver,
                                                               gate: .experimentalBridgeOptIn,
                                                               clock: clock)
    var silentOffStepEvents: [MatchRoomMultilinkBLEBridgeEvent] = []
    silentOffStepBridge.onEvent = { silentOffStepEvents.append($0) }
    try! silentOffStepBridge.onPeerConnected(silentOffPeer, mtuPayload: 185, at: clock.now())
    let silentOffStepConn = try! silentOffStepBridge.makeConnection(for: silentOffPeer)
    var silentOffStepClose: String?
    silentOffStepConn.onClose = { silentOffStepClose = $0 }
    silentOffStepDriver.adapterState = .unauthorized
    silentOffStepBridge.step(at: clock.now())
    check(!silentOffStepBridge.isPeerConnected(silentOffPeer)
          && silentOffStepClose == "adapterUnavailable(unauthorized)"
          && !silentOffStepEvents.contains(where: { if case .emergencyReceived = $0 { return true }; return false }),
          "step detects driver adapter unauthorized state on idle peer and tears down cleanly without forging emergency")
    silentOffStepBridge.stop()

    let silentOffOpenDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let silentOffOpenBridge = try! MatchRoomMultilinkBLEBridge(driver: silentOffOpenDriver,
                                                               gate: .experimentalBridgeOptIn,
                                                               clock: clock)
    let silentOffOpenConn = try! silentOffOpenBridge.makeConnection(for: MatchRoomBluetoothPeerID(rawValue: 82))
    var silentOffOpenClose: String?
    silentOffOpenConn.onClose = { silentOffOpenClose = $0 }
    silentOffOpenDriver.adapterState = .poweredOff
    check(!silentOffOpenConn.open() && silentOffOpenClose == "adapterUnavailable(poweredOff)",
          "open() detects driver adapter power-off and closes with adapterUnavailable(poweredOff)")
    silentOffOpenBridge.stop()

    // 在已停止（但适配器仍 poweredOn）的桥接器上关闭/调用 open()：必须报告 stopped，绝非 adapterUnavailable(poweredOn)
    let stoppedPendingDriver = BLEBridgeLoopbackDriver(defaultPayloadLimit: 185)
    let stoppedPendingBridge = try! MatchRoomMultilinkBLEBridge(driver: stoppedPendingDriver,
                                                                gate: .experimentalBridgeOptIn,
                                                                clock: clock)
    let pendingConnBeforeStop = try! stoppedPendingBridge.makeConnection(for: MatchRoomBluetoothPeerID(rawValue: 83))
    var pendingStopClose: String?
    pendingConnBeforeStop.onClose = { pendingStopClose = $0 }
    stoppedPendingBridge.stop()
    check(pendingStopClose == "stopped" && !pendingConnBeforeStop.open(),
          "stopped bridge closes pending connection with 'stopped' and rejects open() even when adapter is poweredOn")

    pair.hostBridge.stop()
    pair.memberBridge.stop()
    silentBridge.stop()
}

// MARK: 7. 与 MatchRoomMultilinkHostAdapter & MatchRoomMultilinkMemberAdapter 端到端容灾集成

func matchRoomMultilinkBLEBridgeAdapterFailoverTests() {
    let clock = BLEBridgeSimClock()
    let timings = MatchRoomMultilinkAggregator.Timings(
        heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 0.5
    ) // 仿真参数，非生产期限
    let queueLimits = MatchRoomMultilinkPath.Limits(maxFrames: 16, maxBytes: 16_384, maxAge: 2)
    let roomID = MatchRoomID(rawValue: 0xBEEF_0002)
    let roomCode = MatchRoomCode("000123")!
    let memberID = MatchRoomMemberID(rawValue: 2)

    let host = MatchRoomMultilinkHostAdapter(roomID: roomID, roomCode: roomCode,
                                             localMembershipID: bleBridgeMembership(1),
                                             timings: timings, queueLimits: queueLimits,
                                             dedupWindow: 16, clock: clock)
    let member = MatchRoomMultilinkMemberAdapter(roomCode: roomCode, displayName: "BLEDriver",
                                                 localMembershipID: bleBridgeMembership(2),
                                                 timings: timings, queueLimits: queueLimits,
                                                 dedupWindow: 16, clock: clock)
    let hostEffects = MultilinkEffectLog()
    let memberEffects = MultilinkEffectLog()
    host.onEffects = { hostEffects.append($0) }
    member.onEffects = { memberEffects.append($0) }

    // 7.1 同时挂载以太网路径与 20B 最小 MTU 实验性 BLE 桥接路径
    let ethClient = MultilinkMemoryConnection()
    let ethServer = MultilinkMemoryConnection()
    ethClient.peer = ethServer
    ethServer.peer = ethClient

    let pair = try! BLEBridgeAirPair(clock: clock, payloadLimit: 20)
    pair.wireOpenHooks()
    let hostBLE1 = try! pair.hostBridge.makeConnection(for: pair.memberPeerID)
    let memberBLE1 = try! pair.memberBridge.makeConnection(for: pair.hostPeerID)

    host.attach(ethServer, kind: .ethernet, instanceID: 1, at: clock.now())
    member.attach(ethClient, kind: .ethernet, instanceID: 1, at: clock.now())
    host.attach(hostBLE1, kind: .bluetooth, instanceID: 1, at: clock.now())
    member.attach(memberBLE1, kind: .bluetooth, instanceID: 1, at: clock.now())
    check(memberBLE1.open(), "BLE bridge connection opens cleanly after attach")
    pair.pump()

    check(member.localMemberID == memberID
          && host.pathSnapshots(for: memberID).filter { $0.state == .available }.count == 2
          && member.pathSnapshots().filter { $0.state == .available }.count == 2,
          "host and member register both Ethernet and BLE bridge (20B MTU) simultaneously")

    // 分配站位、Ready、开赛（.auto）
    let s1 = host.confirmedState!.assigning(memberID, to: .red2)!
    let s2 = s1.assigning(.host, to: .red1)!
    check(host.update(s1, kind: .station, at: clock.now())
          && host.update(s2, kind: .station, at: clock.now()), "dual-path station assignment")
    pair.pump()
    check(member.send(.ready, body: .readyRequest(true), at: clock.now()), "member Ready over dual-path")
    pair.pump()
    let readyState = host.confirmedState!.settingReady(true, for: .host)!
    check(host.update(readyState, kind: .ready, at: clock.now()), "host Ready broadcast")
    pair.pump()
    check(host.acknowledgeLocalReady() && member.acknowledgeLocalReady(), "both acknowledge local Ready")
    let matchAuto = MatchRoomMultilinkProtocol.State(
        revision: readyState.revision + 1,
        matchID: MatchRoomMatchID(rawValue: 1),
        assignments: readyState.assignments,
        participants: [.host, memberID],
        phase: .auto
    ).sealed()!
    check(host.update(matchAuto, kind: .matchStart, at: clock.now()), "matchStart .auto")
    pair.pump()
    check(member.localSnapshot?.participatingMatchID == matchAuto.matchID,
          "member enters active match over Ethernet + BLE bridge")

    // 7.2 容灾 1：以太网断开，仅剩 20B MTU BLE 桥接链路继续维持比赛与阶段切换
    ethClient.drop()
    clock.time += 0.12
    host.poll(at: clock.now())
    member.poll(at: clock.now())
    pair.pump()
    check(member.localSnapshot?.participatingMatchID == matchAuto.matchID
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .ethernet && $0.state == .down }
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .bluetooth && $0.state == .available },
          "Ethernet loss fails over seamlessly to 20B MTU BLE bridge without dropping active match")

    let matchTeleop = MatchRoomMultilinkProtocol.State(
        revision: matchAuto.revision + 1,
        matchID: matchAuto.matchID,
        assignments: matchAuto.assignments,
        participants: matchAuto.participants,
        phase: .teleop
    ).sealed()!
    check(host.update(matchTeleop, kind: .phase, at: clock.now()), "host sends .teleop over BLE-only")
    pair.pump()
    check(member.confirmedState?.phase == .teleop,
          "member receives .teleop phase update across 20B MTU BT-SAR BLE bridge")

    // 7.3 重新拉起以太网（instanceID: 2），随后注入 BLE 适配器断电：
    //     必须只标记 BLE .down，绝不伪造急停，且不阻塞健康以太网继续维持比赛
    let ethClient2 = MultilinkMemoryConnection()
    let ethServer2 = MultilinkMemoryConnection()
    ethClient2.peer = ethServer2
    ethServer2.peer = ethClient2
    host.attach(ethServer2, kind: .ethernet, instanceID: 2, at: clock.now())
    member.attach(ethClient2, kind: .ethernet, instanceID: 2, at: clock.now())
    clock.time += 0.12
    host.poll(at: clock.now())
    member.poll(at: clock.now())
    pair.pump()
    check(host.pathSnapshots(for: memberID).contains { $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.state == .available },
          "Ethernet instance 2 recovers alongside active BLE bridge")

    let emergencyCountBeforeHost = hostEffects.all.filter { if case .emergency = $0 { return true }; return false }.count
    let emergencyCountBeforeMember = memberEffects.all.filter { if case .emergency = $0 { return true }; return false }.count

    pair.hostDriver.adapterState = .poweredOff
    pair.memberDriver.adapterState = .poweredOff
    pair.hostBridge.onAdapterStateChanged(.poweredOff)
    pair.memberBridge.onAdapterStateChanged(.poweredOff)
    clock.time += 0.12
    host.poll(at: clock.now())
    member.poll(at: clock.now())

    let emergencyCountAfterHost = hostEffects.all.filter { if case .emergency = $0 { return true }; return false }.count
    let emergencyCountAfterMember = memberEffects.all.filter { if case .emergency = $0 { return true }; return false }.count

    check(emergencyCountAfterHost == emergencyCountBeforeHost
          && emergencyCountAfterMember == emergencyCountBeforeMember,
          "BLE adapter power-off NEVER forges an emergency effect on host or member")
    check(member.localSnapshot?.participatingMatchID == matchAuto.matchID
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .bluetooth && $0.state == .down }
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.state == .available },
          "BLE adapter power-off marks ONLY BLE down and never blocks healthy Ethernet")
    check(host.sendLog("eth-still-healthy", to: memberID, at: clock.now())
          && memberEffects.all.contains(where: {
              guard case .accepted(let msg) = $0, msg.kind == .log,
                    case .data(let payload) = msg.body else { return false }
              return String(decoding: payload, as: UTF8.self) == "eth-still-healthy"
          }), "healthy Ethernet continues delivering MSRM v2 traffic immediately after BLE power-off")

    // 7.4 BLE 适配器恢复 .poweredOn 并以 instanceID: 2 重新挂接，先验证撤权 (.unauthorized) 同样不伪造急停，再恢复 instanceID: 3
    pair.hostDriver.adapterState = .poweredOn
    pair.memberDriver.adapterState = .poweredOn
    pair.hostBridge.onAdapterStateChanged(.poweredOn)
    pair.memberBridge.onAdapterStateChanged(.poweredOn)
    let hostBLE2 = try! pair.hostBridge.makeConnection(for: pair.memberPeerID)
    let memberBLE2 = try! pair.memberBridge.makeConnection(for: pair.hostPeerID)
    host.attach(hostBLE2, kind: .bluetooth, instanceID: 2, at: clock.now())
    member.attach(memberBLE2, kind: .bluetooth, instanceID: 2, at: clock.now())
    check(memberBLE2.open(), "recovered BLE bridge opens instance 2")
    pair.pump()
    check(host.pathSnapshots(for: memberID).contains { $0.link.kind == .bluetooth && $0.link.instanceID == 2 && $0.state == .available },
          "recovered BLE bridge instance 2 becomes available alongside Ethernet")

    pair.hostDriver.adapterState = .unauthorized
    pair.memberDriver.adapterState = .unauthorized
    pair.hostBridge.onAdapterStateChanged(.unauthorized)
    pair.memberBridge.onAdapterStateChanged(.unauthorized)
    clock.time += 0.12
    host.poll(at: clock.now())
    member.poll(at: clock.now())
    let emergencyAfterUnauthHost = hostEffects.all.filter { if case .emergency = $0 { return true }; return false }.count
    let emergencyAfterUnauthMember = memberEffects.all.filter { if case .emergency = $0 { return true }; return false }.count
    check(emergencyAfterUnauthHost == emergencyCountBeforeHost
          && emergencyAfterUnauthMember == emergencyCountBeforeMember
          && member.localSnapshot?.participatingMatchID == matchAuto.matchID
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .bluetooth && $0.link.instanceID == 2 && $0.state == .down }
          && host.pathSnapshots(for: memberID).contains { $0.link.kind == .ethernet && $0.link.instanceID == 2 && $0.state == .available },
          "BLE .unauthorized marks ONLY BLE down without forging emergency or blocking Ethernet")

    // 再次恢复 .poweredOn 并挂接 instanceID: 3，随后断开以太网验证恢复后的 BLE 可准确承载真实急停事件
    pair.hostDriver.adapterState = .poweredOn
    pair.memberDriver.adapterState = .poweredOn
    pair.hostBridge.onAdapterStateChanged(.poweredOn)
    pair.memberBridge.onAdapterStateChanged(.poweredOn)
    let hostBLE3 = try! pair.hostBridge.makeConnection(for: pair.memberPeerID)
    let memberBLE3 = try! pair.memberBridge.makeConnection(for: pair.hostPeerID)
    host.attach(hostBLE3, kind: .bluetooth, instanceID: 3, at: clock.now())
    member.attach(memberBLE3, kind: .bluetooth, instanceID: 3, at: clock.now())
    check(memberBLE3.open(), "recovered BLE bridge opens instance 3 after unauthorized recovery")
    pair.pump()
    check(host.pathSnapshots(for: memberID).contains { $0.link.kind == .bluetooth && $0.link.instanceID == 3 && $0.state == .available },
          "recovered BLE bridge instance 3 becomes available alongside Ethernet")

    ethClient2.drop()
    let realIncident = MatchRoomMultilinkProtocol.Incident(
        roomID: roomID, originMemberID: memberID,
        originMembershipID: bleBridgeMembership(2), incidentSequence: 1
    )
    check(member.sendEmergency(realIncident, at: clock.now()), "member sends genuine emergency over recovered BLE")
    pair.pump()
    check(host.containsIncident(realIncident) && hostEffects.all.contains(.emergency(realIncident)),
          "genuine emergency incident traverses recovered BLE bridge across 20B MTU SAR")

    member.stop()
    host.stop()
    pair.hostBridge.stop()
    pair.memberBridge.stop()
    do {
        _ = try pair.hostBridge.makeConnection(for: pair.memberPeerID)
        check(false, "stopped bridge must reject makeConnection")
    } catch let error as MatchRoomMultilinkBLEBridgeError {
        check(error == .stopped, "stopped bridge throws .stopped")
    } catch {
        check(false, "unexpected error after stop: \(error)")
    }
}

func runAllMatchRoomMultilinkBLEBridgeTests() {
    runTest("matchRoomMultilinkBLEBridgeGateAndFFIContract", matchRoomMultilinkBLEBridgeGateAndFFIContractTests)
    runTest("matchRoomMultilinkBLEBridgeSmallMTURoundtrip", matchRoomMultilinkBLEBridgeSmallMTURoundtripTests)
    runTest("matchRoomMultilinkBLEBridgeEmergencyPreemption", matchRoomMultilinkBLEBridgeEmergencyPreemptionTests)
    runTest("matchRoomMultilinkBLEBridgeSlowPeerIsolation", matchRoomMultilinkBLEBridgeSlowPeerIsolationTests)
    runTest("matchRoomMultilinkBLEBridgeMalformedSARAndFrame", matchRoomMultilinkBLEBridgeMalformedSARAndFrameTests)
    runTest("matchRoomMultilinkBLEBridgeAdapterRecovery", matchRoomMultilinkBLEBridgeAdapterRecoveryTests)
    runTest("matchRoomMultilinkBLEBridgeAdapterFailover", matchRoomMultilinkBLEBridgeAdapterFailoverTests)
}
