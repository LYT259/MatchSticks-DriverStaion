import Foundation
import DSCore

private let bleTestPeerHost = MatchRoomBluetoothPeerID(rawValue: 1)
private let bleTestPeerMember = MatchRoomBluetoothPeerID(rawValue: 2)
private let bleTestMemberID = MatchRoomMemberID(rawValue: 2)

private final class BLEEffectLog {
    private(set) var all: [MatchRoomMultilinkEffect] = []
    func append(_ effects: [MatchRoomMultilinkEffect]) { all += effects }
}

private func bleTestMembership(_ id: UInt32) -> MatchRoomMultilinkProtocol.MembershipID {
    .init(uuidString: String(format: "40000000-0000-4000-8000-%012x", id))!
}

private func bleTestTimings() -> MatchRoomMultilinkAggregator.Timings {
    // 仿真参数：用于内存蓝牙和 TCP 回环，不是生产期限。
    .init(heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 0.5)
}

private func bleTestHost(clock: any MatchRoomClock = MatchRoomSystemClock()) -> MatchRoomMultilinkHostAdapter {
    MatchRoomMultilinkHostAdapter(roomID: MatchRoomID(rawValue: 0x1234_5678),
                                  roomCode: MatchRoomCode("000123")!, localMembershipID: bleTestMembership(1),
                                  timings: bleTestTimings(),
                                  queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
                                  clock: clock)
}

private func bleTestMember(clock: any MatchRoomClock = MatchRoomSystemClock()) -> MatchRoomMultilinkMemberAdapter {
    MatchRoomMultilinkMemberAdapter(roomCode: MatchRoomCode("000123")!, displayName: "Member",
                                    localMembershipID: bleTestMembership(2), timings: bleTestTimings(),
                                    queueLimits: .init(maxFrames: 16, maxBytes: 16_384, maxAge: 2), dedupWindow: 8,
                                    clock: clock)
}

private func bleTestJoinFrame() -> Data {
    let membership = bleTestMembership(2)
    let join = MatchRoomMultilinkProtocol.Join(roomCode: MatchRoomCode("000123")!, displayName: "Member",
                                               capabilities: .all, membershipID: membership, attachmentID: 1)
    let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0),
                                                    senderID: MatchRoomMemberID(rawValue: 0),
                                                    membershipID: membership, attachmentID: 1, messageID: 1)
    return try! MatchRoomMultilinkCodec.encode(.ordinary(.init(direction: .memberToHost, key: key,
                                                               kind: .join, revision: 0, stateFingerprint: 0,
                                                               body: .join(join))))
}

private func bleTestPump(_ bus: MatchRoomBluetoothSimulatedBus, until condition: () -> Bool) -> Bool {
    roomWireWait(6) {
        bus.pump()
        return condition()
    }
}

func matchRoomMultilinkBLEGateAndVersionTests() {
    let clock = MatchRoomSystemClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let driver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    bus.register(driver)
    do {
        _ = try MatchRoomBluetoothMultilinkConnection(driver: driver, peer: bleTestPeerMember,
                                                       gate: .productionDisabled, clock: clock)
        check(false, "P3 production Bluetooth remains closed after the adapter is implemented")
    } catch let error as MatchRoomMultilinkBluetoothError {
        check(error == .productionGateClosed, "P3 Bluetooth production gate has an explicit closed error")
    } catch {
        check(false, "P3 Bluetooth production gate uses its own explicit error")
    }

    let frame = bleTestJoinFrame()
    var fragmenter = MatchRoomBluetoothFragmenter()
    let fragments = try! fragmenter.fragment(frame, mtu: .minimumDegraded).get()
    var v2 = MatchRoomBluetoothReassembler(expectedVersion: 2)
    var completed: Data?
    for fragment in fragments {
        if case .success(.frame(let data)) = v2.receive(fragment, at: 0) { completed = data }
    }
    check(completed == frame, "P3 BT-SAR can reassemble an explicitly v2 frame at the minimum MTU")
    var legacy = MatchRoomBluetoothReassembler()
    guard case .failure(.unsupportedVersion(2)) = legacy.receive(fragments[0], at: 0) else {
        check(false, "P3 original BT-SAR default still rejects v2")
        return
    }
    check(true, "P3 original BT-SAR default remains v1")
}

func matchRoomMultilinkBLEWithTCPLifecycleTests() {
    let clock = MatchRoomSystemClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    let memberDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(hostDriver)
    bus.register(memberDriver)
    let host = bleTestHost()
    let member = bleTestMember()
    let hostBLE = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let memberBLE = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    host.attach(hostBLE, kind: .bluetooth, instanceID: 1, at: clock.now())
    memberBLE.open()
    member.attach(memberBLE, kind: .bluetooth, instanceID: 1, at: clock.now())
    let server = MatchRoomVersionedHostTransport(binding: .loopback, port: 0, multilink: host,
                                                pathClassifier: { _ in .ethernet })
    let endpoint = try! server.start()
    let tcp = try! MatchRoomTCPMultilinkConnection.connect(endpoint: endpoint, binding: .loopback)
    member.attach(tcp, kind: .ethernet, instanceID: 1, at: clock.now())
    tcp.start()
    check(bleTestPump(bus) { member.localMemberID == bleTestMemberID
          && host.pathSnapshots(for: bleTestMemberID).filter { $0.state == .available }.count == 2 },
          "P3 memory BLE and real TCP remain associated simultaneously")
    let now = clock.now()
    let memberStation = host.confirmedState!.assigning(bleTestMemberID, to: .red2)!
    check(host.update(memberStation, kind: .station, at: now), "P3 BLE/TCP member station")
    let hostStation = memberStation.assigning(.host, to: .red1)!
    check(host.update(hostStation, kind: .station, at: now), "P3 BLE/TCP host station")
    check(member.send(.ready, body: .readyRequest(true), at: now), "P3 BLE/TCP Ready request")
    check(bleTestPump(bus) { host.confirmedState?.readyMembers.contains(bleTestMemberID) == true },
          "P3 BLE/TCP Ready reaches host")
    let ready = host.confirmedState!.settingReady(true, for: .host)!
    check(host.update(ready, kind: .ready, at: now), "P3 BLE/TCP host Ready")
    check(bleTestPump(bus) { member.confirmedState?.readyMembers.contains(.host) == true
          && host.acknowledgeLocalReady() && member.acknowledgeLocalReady() },
          "P3 BLE/TCP Ready acknowledgement")
    let match = MatchRoomMultilinkProtocol.State(revision: ready.revision + 1,
        matchID: MatchRoomMatchID(rawValue: 1), assignments: ready.assignments,
        participants: [.host, bleTestMemberID], phase: .auto).sealed()!
    check(host.update(match, kind: .matchStart, at: clock.now())
          && bleTestPump(bus) { member.localSnapshot?.participatingMatchID == match.matchID },
          "P3 BLE/TCP match starts through the adapters")
    bus.hardDisconnect(between: bleTestPeerHost, and: bleTestPeerMember)
    check(member.localSnapshot?.participatingMatchID == match.matchID
          && host.pathSnapshots(for: bleTestMemberID).contains {
              $0.link.kind == .bluetooth && $0.state == .down
          }, "P3 Bluetooth loss alone leaves the healthy TCP session active")
    tcp.close()
    check(roomWireWait(2) { member.localSnapshot?.participatingMatchID == nil
          && member.localSnapshot?.isReady == false },
          "P3 loss of the remaining TCP path aborts and clears Ready")
    member.stop()
    host.stop()
    tcp.stopAndWait()
    server.stop()
    check(roomWireWait(4) { server.resources.isIdle && tcp.resources.isIdle },
          "P3 BLE/TCP shutdown releases the room transport resources")
}

func matchRoomMultilinkBLEAttachBeforeOpenTests() {
    let clock = MatchRoomLoopbackClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    let memberDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(hostDriver)
    bus.register(memberDriver)
    let host = bleTestHost(clock: clock)
    let member = bleTestMember(clock: clock)
    let hostBLE = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let memberBLE = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    host.attach(hostBLE, kind: .bluetooth, instanceID: 1, at: 0)
    member.attach(memberBLE, kind: .bluetooth, instanceID: 1, at: 0)
    memberBLE.open()
    check(bleTestPump(bus) { member.localMemberID == bleTestMemberID },
          "P3 initial join waits for BLE open instead of failing the new path")
    member.stop()
    host.stop()
}

func matchRoomMultilinkBLETimeoutTests() {
    let clock = MatchRoomLoopbackClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    let memberDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(hostDriver)
    bus.register(memberDriver)
    let host = bleTestHost(clock: clock)
    let member = bleTestMember(clock: clock)
    let hostBLE = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let memberBLE = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    memberBLE.open()
    host.attach(hostBLE, kind: .bluetooth, instanceID: 1, at: 0)
    member.attach(memberBLE, kind: .bluetooth, instanceID: 1, at: 0)
    check(bleTestPump(bus) { member.localMemberID == bleTestMemberID }, "P3 BLE timeout fixture joins")
    var fragmenter = MatchRoomBluetoothFragmenter(initialSequence: 1)
    let fragments = try! fragmenter.fragment(bleTestJoinFrame(), mtu: .minimumDegraded).get()
    _ = memberDriver.writeFragment(fragments[0], to: bleTestPeerHost)
    bus.pump()
    check(member.localSnapshot?.presence == .online, "P3 partial BLE frame is still open before its timeout")
    clock.time = 6
    bus.stepAll()
    check(member.localSnapshot?.presence == .offline
          && memberDriver.writeFragment(Data([0]), to: bleTestPeerHost) == .unavailable,
          "P3 bus.stepAll closes a stale partial BLE frame and releases its driver registration")
    member.stop()
    host.stop()
}

func matchRoomMultilinkBLEStandaloneCleanupTests() {
    let clock = MatchRoomSystemClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let driver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(driver)
    var connection: MatchRoomBluetoothMultilinkConnection? = try! MatchRoomBluetoothMultilinkConnection(
        driver: driver, peer: bleTestPeerHost, gate: .simulationOnly, clock: clock)
    weak let weakConnection = connection
    bus.setAdapterState(.poweredOff, for: bleTestPeerMember)
    connection = nil
    check(weakConnection == nil,
          "P3 standalone BLE termination breaks the driver-connection retain cycle")
}

private final class BLEReentrantDriver: MatchRoomBluetoothDriver {
    var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    let topology: MatchRoomBluetoothTopology = .hostPeripheral
    let canActivelyDisconnectPeer = true
    var connection: MatchRoomBluetoothMultilinkConnection?
    var writeResult: MatchRoomBluetoothWriteResult = .accepted
    var completesOpen = true
    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool { true }
    func stopAdvertising() {}
    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool { true }
    func stopScanning() {}
    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        if completesOpen { connection?.driverDidConnectLink() }
        return true
    }
    func closeLink(_ peer: MatchRoomBluetoothPeerID) {}
    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        connection?.driverDidBecomeReadyToWrite()
        let result = writeResult
        writeResult = .accepted
        return result
    }
    func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU { .typicalDLE }
}

func matchRoomMultilinkBLEReentrancyTests() {
    let driver = BLEReentrantDriver()
    let connection = try! MatchRoomBluetoothMultilinkConnection(driver: driver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly)
    driver.connection = connection
    check(connection.open(), "P3 reentrant driver opens")
    var completed = false
    connection.write(Data("frame".utf8)) { _ in completed = true }
    check(completed, "P3 a synchronous driver callback cannot deadlock BLE writing")
    connection.close()
}

func matchRoomMultilinkBLEInstanceReplacementTests() {
    let clock = MatchRoomSystemClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    let memberDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(hostDriver)
    bus.register(memberDriver)
    let host = bleTestHost()
    let member = bleTestMember()
    let events = BLEEffectLog()
    var actions: [String] = []
    hostDriver.onDriverAction = { actions.append("host:" + $0) }
    memberDriver.onDriverAction = { actions.append("member:" + $0) }
    member.onEffects = { events.append($0) }
    let oldHost = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let oldMember = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    host.attach(oldHost, kind: .bluetooth, instanceID: 1, at: clock.now())
    oldMember.open()
    member.attach(oldMember, kind: .bluetooth, instanceID: 1, at: clock.now())
    check(bleTestPump(bus) { member.localMemberID == bleTestMemberID }, "P3 BLE replacement fixture joins")
    let newHost = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let newMember = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    check(host.sendLog("before-replacement", to: bleTestMemberID, at: clock.now())
          && bleTestPump(bus) { events.all.contains {
              if case .accepted(let message) = $0, message.kind == .log { return true }
              return false
          } }, "P3 constructing a candidate does not steal the active connection's frames")
    host.attach(newHost, kind: .bluetooth, instanceID: 2, at: clock.now())
    newMember.open()
    member.attach(newMember, kind: .bluetooth, instanceID: 2, at: clock.now())
    check(bleTestPump(bus) { member.pathSnapshots().contains {
        $0.link.kind == .bluetooth && $0.link.instanceID == 2 && $0.state == .available
    } }, "P3 replacement BLE instances complete the same-attachment association: actions=\(actions) hostPaths=\(host.pathSnapshots(for: bleTestMemberID)) memberPaths=\(member.pathSnapshots()) member=\(member.localSnapshot as Any)")
    oldHost.close()
    oldMember.close()
    check(newHost.isConnected && newMember.isConnected,
          "P3 closing an old instance leaves the replacement BLE link connected")
    check(host.sendLog("after-replacement", to: bleTestMemberID, at: clock.now())
          && bleTestPump(bus) { events.all.contains {
              guard case .accepted(let message) = $0, message.kind == .log,
                    case .data(let data) = message.body else { return false }
              return String(decoding: data, as: UTF8.self) == "after-replacement"
          } }, "P3 the replacement instance continues bidirectional delivery after old-instance cleanup")
    member.stop()
    host.stop()
}

func matchRoomMultilinkBLEWriteStateTests() {
    let overflowDriver = BLEReentrantDriver()
    var limits = MatchRoomBluetoothLimits()
    limits.sendQueueBytes = MatchRoomProtocol.maxFrameSize
    let overflow = try! MatchRoomBluetoothMultilinkConnection(driver: overflowDriver, peer: bleTestPeerHost,
                                                              limits: limits, gate: .simulationOnly)
    overflowDriver.connection = overflow
    _ = overflow.open()
    var overflowOutcome: MatchRoomMultilinkWriteOutcome?
    overflow.write(Data(repeating: 0, count: MatchRoomProtocol.maxFrameSize + 1)) { overflowOutcome = $0 }
    check(overflowOutcome == .failed("sendQueueOverflow"),
          "P3 BLE queue overflow completes exactly the rejected write with failure")

    let driver = BLEReentrantDriver()
    let connection = try! MatchRoomBluetoothMultilinkConnection(driver: driver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly)
    driver.connection = connection
    driver.writeResult = .backpressured
    _ = connection.open()
    var outcome: MatchRoomMultilinkWriteOutcome?
    connection.write(Data("frame".utf8)) { outcome = $0 }
    connection.step(at: MatchRoomSystemClock().now())
    check(outcome == .completed && connection.isConnected,
          "P3 an early ready callback is not overwritten by a later backpressured return")
    connection.close()
}

func matchRoomMultilinkBLEHandshakeTimeoutTests() {
    let clock = MatchRoomLoopbackClock()
    let driver = BLEReentrantDriver()
    driver.completesOpen = false
    var limits = MatchRoomBluetoothLimits()
    limits.handshakeTimeout = 0.25 // 仿真参数，不是生产建链期限。
    let connection = try! MatchRoomBluetoothMultilinkConnection(driver: driver, peer: bleTestPeerHost,
                                                                limits: limits, gate: .simulationOnly, clock: clock)
    driver.connection = connection
    _ = connection.open()
    var outcome: MatchRoomMultilinkWriteOutcome?
    var closeReason: String?
    connection.onClose = { closeReason = $0 }
    connection.write(bleTestJoinFrame()) { outcome = $0 }
    connection.step(at: 0.2)
    check(outcome == nil, "P3 a silent BLE handshake remains pending within its simulation deadline")
    connection.step(at: 0.26)
    check(outcome == .failed("handshakeTimedOut") && closeReason == "handshakeTimedOut"
          && !connection.isConnected,
          "P3 a silent BLE open fails its buffered handshake and closes after the injected deadline")
}

func matchRoomMultilinkBLEChannelInjectionTests() {
    let clock = MatchRoomSystemClock()
    let bus = MatchRoomBluetoothSimulatedBus(clock: clock, baseLatency: 0, jitterMax: 0)
    let hostDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerHost, topology: .hostPeripheral)
    let memberDriver = MatchRoomBluetoothSimulatedDriver(peerID: bleTestPeerMember, topology: .hostPeripheral)
    bus.register(hostDriver)
    bus.register(memberDriver)
    let host = bleTestHost()
    let member = bleTestMember()
    var actions: [String] = []
    hostDriver.onDriverAction = { actions.append("host:" + $0) }
    memberDriver.onDriverAction = { actions.append("member:" + $0) }
    let oldHost = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let oldMember = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    host.attach(oldHost, kind: .bluetooth, instanceID: 1, at: clock.now())
    oldMember.open()
    member.attach(oldMember, kind: .bluetooth, instanceID: 1, at: clock.now())
    check(bleTestPump(bus) { member.localMemberID == bleTestMemberID }, "P3 directed-injection fixture joins")
    let newHost = try! MatchRoomBluetoothMultilinkConnection(driver: hostDriver, peer: bleTestPeerMember,
                                                              gate: .simulationOnly, clock: clock)
    let newMember = try! MatchRoomBluetoothMultilinkConnection(driver: memberDriver, peer: bleTestPeerHost,
                                                                gate: .simulationOnly, clock: clock)
    host.attach(newHost, kind: .bluetooth, instanceID: 2, at: clock.now())
    check(memberDriver.openLink(multilink: newMember, to: bleTestPeerHost,
                                targetChannel: newHost.simulationChannel),
          "P3 a directed candidate binds only its requested channel")
    member.attach(newMember, kind: .bluetooth, instanceID: 2, at: clock.now())
    check(bleTestPump(bus) { member.pathSnapshots().contains {
        $0.link.kind == .bluetooth && $0.link.instanceID == 2 && $0.state == .available
    } }, "P3 directed replacement becomes available")
    let newHostClose = newHost.onClose
    newHost.onClose = { reason in
        actions.append("newHostClosed:\(reason)")
        newHostClose?(reason)
    }
    let newMemberClose = newMember.onClose
    newMember.onClose = { reason in
        actions.append("newMemberClosed:\(reason)")
        newMemberClose?(reason)
    }
    check(newHost.isConnected && newMember.isConnected,
          "P3 directed replacement is connected before old-instance cleanup")
    oldHost.close()
    oldMember.close()
    let events = MultilinkEffectLog()
    host.onEffects = { events.append($0) }
    let message = MatchRoomMultilinkProtocol.Message(direction: .memberToHost,
        key: .init(roomID: host.roomID, senderID: bleTestMemberID,
                   membershipID: bleTestMembership(2), attachmentID: 1, messageID: 999),
        kind: .log, revision: host.confirmedState?.revision ?? 0,
        stateFingerprint: host.confirmedState?.fingerprint ?? 0,
        body: .data(Data("directed".utf8)))
    let data = try! MatchRoomMultilinkCodec.encode(.ordinary(message))
    var fragmenter = MatchRoomBluetoothFragmenter(initialSequence: 1)
    for fragment in try! fragmenter.fragment(data, mtu: .minimumDegraded).get() {
        check(memberDriver.writeFragment(multilink: newMember, fragment, to: bleTestPeerHost) == .accepted,
              "P3 a directed fragment is accepted on the replacement channel")
    }
    bus.pump()
    check(events.all.contains(where: {
        if case .accepted(let accepted) = $0, accepted.kind == .log { return true }
        return false
    }) && newHost.isConnected && newMember.isConnected,
          "P3 minimum-MTU directed injection reaches only the replacement instance: actions=\(actions) events=\(events.all) host=\(newHost.isConnected) member=\(newMember.isConnected) paths=\(host.pathSnapshots(for: bleTestMemberID))")
    member.stop()
    host.stop()
}
