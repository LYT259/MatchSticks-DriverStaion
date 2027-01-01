import Foundation
import DSCore
import DSCoreFFI

// MARK: - MSRM v2 三链路融合测试（TCP 以太网 + TCP Wi-Fi + 实验性 BLE 链路桥）
//
// 全部套件运行在 `inIsolatedLane`（仅绑 `127.0.0.1:0` 临时端口、内存 BLE 链路仿真与 UUID 隔离目录，
// 零固定端口、零物理蓝牙硬件依赖、零全局状态）。
// 注：本文件仅覆盖软件契约、三链路故障切换与安全不变量验证，不宣称物理 Windows BLE（#552）或实体机器人台架已通过验证。

private final class BLETestClock: MatchRoomClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 200.0) {
        self.current = start
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by delta: TimeInterval) {
        lock.lock()
        current += delta
        lock.unlock()
    }
}

private final class BLETestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 1_767_230_000.0) {
        self.current = start
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ value: TimeInterval) {
        lock.lock()
        current = value
        lock.unlock()
    }
}

private final class BLETestSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var control: MatchRoomLocalControlSnapshot
    private var emergencies = 0
    private var disables = 0
    private var disableSemantics: [MatchRoomStopSemantic] = []
    private var clears = 0

    init(commConnected: Bool = true, watchdogHealthy: Bool = true, globalEstopReady: Bool = true) {
        self.control = MatchRoomLocalControlSnapshot(
            commConnected: commConnected,
            watchdogHealthy: watchdogHealthy,
            estopLatched: false,
            currentlyEnabled: false,
            globalEstopReady: globalEstopReady,
            remoteEstopReported: false
        )
    }

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return control
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        _ = detail
        lock.lock()
        control.estopLatched = true
        control.currentlyEnabled = false
        control.practiceActive = false
        emergencies += 1
        lock.unlock()
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        _ = detail
        lock.lock()
        control.currentlyEnabled = false
        control.practiceActive = false
        disables += 1
        disableSemantics.append(semantic)
        lock.unlock()
    }

    func applyLocalAutonomousStop() {
        lock.lock()
        control.currentlyEnabled = false
        lock.unlock()
    }

    func clearLocalEmergencyLatch() {
        lock.lock()
        control.estopLatched = false
        clears += 1
        lock.unlock()
    }

    var estopLatched: Bool {
        lock.lock()
        defer { lock.unlock() }
        return control.estopLatched
    }

    var emergencyCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return emergencies
    }

    var disableCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return disables
    }

    var recordedDisableSemantics: [MatchRoomStopSemantic] {
        lock.lock()
        defer { lock.unlock() }
        return disableSemantics
    }
}

private final class BLETestPathClassifier: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [MatchRoomMultilinkPath.Kind]

    init(_ kinds: [MatchRoomMultilinkPath.Kind]) {
        self.kinds = kinds
    }

    func classify(_ interface: MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind? {
        _ = interface
        lock.lock()
        defer { lock.unlock() }
        return kinds.isEmpty ? .ethernet : kinds.removeFirst()
    }
}

private final class BLETestTraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MatchRoomSafetyTraceEvent] = []

    func append(_ event: MatchRoomSafetyTraceEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var snapshot: [MatchRoomSafetyTraceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class BLETestHandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: RoomV2MemberPathHandle?

    var handle: RoomV2MemberPathHandle? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}

private final class BLETestLinkDriver: MatchRoomMultilinkBLELinkDriver, @unchecked Sendable {
    struct OutboundChunk: Sendable {
        let peerID: MatchRoomBluetoothPeerID
        let fragment: Data
    }

    private let lock = NSLock()
    private var adapterStateStorage: MatchRoomBluetoothAdapterState
    let topology: MatchRoomBluetoothTopology
    let canActivelyDisconnectPeer: Bool
    private var defaultPayloadLimitStorage: Int
    private var peerPayloadLimits: [MatchRoomBluetoothPeerID: Int] = [:]
    private var backpressuredPeersStorage: Set<MatchRoomBluetoothPeerID> = []
    private var unavailablePeersStorage: Set<MatchRoomBluetoothPeerID> = []
    private var failOpenPeersStorage: Set<MatchRoomBluetoothPeerID> = []
    private var outboundStorage: [OutboundChunk] = []
    private var advertisingStarts = 0
    private var scanningStarts = 0
    private var openLinkAttempts = 0
    private var writeAttempts = 0
    private var closedPeersStorage: [MatchRoomBluetoothPeerID] = []
    private var onOpenLinkStorage: (@Sendable (MatchRoomBluetoothPeerID) -> Void)?

    init(
        topology: MatchRoomBluetoothTopology = .hostPeripheral,
        adapterState: MatchRoomBluetoothAdapterState = .poweredOn,
        canActivelyDisconnectPeer: Bool = true,
        defaultPayloadLimit: Int = MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU
    ) {
        self.topology = topology
        self.adapterStateStorage = adapterState
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer
        self.defaultPayloadLimitStorage = defaultPayloadLimit
    }

    var adapterState: MatchRoomBluetoothAdapterState {
        get {
            lock.lock()
            defer { lock.unlock() }
            return adapterStateStorage
        }
        set {
            lock.lock()
            adapterStateStorage = newValue
            lock.unlock()
        }
    }

    var onOpenLink: (@Sendable (MatchRoomBluetoothPeerID) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return onOpenLinkStorage
        }
        set {
            lock.lock()
            onOpenLinkStorage = newValue
            lock.unlock()
        }
    }

    var totalDriverSideEffects: Int {
        lock.lock()
        defer { lock.unlock() }
        return advertisingStarts + scanningStarts + openLinkAttempts + writeAttempts
    }

    func setPayloadLimit(_ limit: Int, for peerID: MatchRoomBluetoothPeerID) {
        lock.lock()
        peerPayloadLimits[peerID] = limit
        lock.unlock()
    }

    func setBackpressured(_ enabled: Bool, for peerID: MatchRoomBluetoothPeerID) {
        lock.lock()
        if enabled {
            backpressuredPeersStorage.insert(peerID)
        } else {
            backpressuredPeersStorage.remove(peerID)
        }
        lock.unlock()
    }

    func setFailOpen(_ enabled: Bool, for peerID: MatchRoomBluetoothPeerID) {
        lock.lock()
        if enabled {
            failOpenPeersStorage.insert(peerID)
        } else {
            failOpenPeersStorage.remove(peerID)
        }
        lock.unlock()
    }

    func drainOutbound() -> [OutboundChunk] {
        lock.lock()
        let copy = outboundStorage
        outboundStorage.removeAll(keepingCapacity: true)
        lock.unlock()
        return copy
    }

    func popFirstOutbound(for peerID: MatchRoomBluetoothPeerID? = nil) -> OutboundChunk? {
        lock.lock()
        defer { lock.unlock() }
        if let peerID {
            guard let idx = outboundStorage.firstIndex(where: { $0.peerID == peerID }) else { return nil }
            return outboundStorage.remove(at: idx)
        }
        guard !outboundStorage.isEmpty else { return nil }
        return outboundStorage.removeFirst()
    }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, metaPayload: Data) -> Bool {
        _ = serviceUUID
        _ = metaPayload
        lock.lock()
        defer { lock.unlock() }
        guard adapterStateStorage == .poweredOn else { return false }
        advertisingStarts += 1
        return true
    }

    func stopAdvertising() {}

    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        _ = serviceUUID
        lock.lock()
        defer { lock.unlock() }
        guard adapterStateStorage == .poweredOn else { return false }
        scanningStarts += 1
        return true
    }

    func stopScanning() {}

    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        let callback: (@Sendable (MatchRoomBluetoothPeerID) -> Void)?
        lock.lock()
        openLinkAttempts += 1
        guard adapterStateStorage == .poweredOn, !failOpenPeersStorage.contains(peer) else {
            lock.unlock()
            return false
        }
        unavailablePeersStorage.remove(peer)
        callback = onOpenLinkStorage
        lock.unlock()
        callback?(peer)
        return true
    }

    func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        lock.lock()
        closedPeersStorage.append(peer)
        lock.unlock()
    }

    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        lock.lock()
        defer { lock.unlock() }
        writeAttempts += 1
        guard adapterStateStorage == .poweredOn, !unavailablePeersStorage.contains(peer) else {
            return .unavailable
        }
        if backpressuredPeersStorage.contains(peer) {
            return .backpressured
        }
        outboundStorage.append(OutboundChunk(peerID: peer, fragment: fragment))
        return .accepted
    }

    func negotiatedPayloadLimit(for peer: MatchRoomBluetoothPeerID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return peerPayloadLimits[peer] ?? defaultPayloadLimitStorage
    }
}

/// 星形 BLE 空气通道：连接 1 个房主 BLE 桥与多个成员 BLE 桥，支持真实多线程 TCP 混合模式与逐片确定性抽水。
private final class BLETestStarFabric: @unchecked Sendable {
    private struct MemberSlot {
        let peerOnHost: MatchRoomBluetoothPeerID
        let hostPeerOnMember: MatchRoomBluetoothPeerID
        let driver: BLETestLinkDriver
        let bridgeProvider: @Sendable () -> MatchRoomMultilinkBLEBridge?
        let payloadLimit: Int
    }

    private let lock = NSLock()
    let hostDriver: BLETestLinkDriver
    private let hostBridgeProvider: @Sendable () -> MatchRoomMultilinkBLEBridge?
    private let nowProvider: @Sendable () -> TimeInterval
    private var slotsByHostPeer: [MatchRoomBluetoothPeerID: MemberSlot] = [:]

    init(
        hostDriver: BLETestLinkDriver,
        hostBridgeProvider: @escaping @Sendable () -> MatchRoomMultilinkBLEBridge?,
        now: @escaping @Sendable () -> TimeInterval
    ) {
        self.hostDriver = hostDriver
        self.hostBridgeProvider = hostBridgeProvider
        self.nowProvider = now
    }

    func registerMember(
        peerOnHost: MatchRoomBluetoothPeerID,
        hostPeerOnMember: MatchRoomBluetoothPeerID = MatchRoomBluetoothPeerID(rawValue: 1),
        driver: BLETestLinkDriver,
        payloadLimit: Int = MatchRoomMultilinkBLEFFIContract.boundedBLEPayloadMTU,
        bridgeProvider: @escaping @Sendable () -> MatchRoomMultilinkBLEBridge?
    ) {
        hostDriver.setPayloadLimit(payloadLimit, for: peerOnHost)
        driver.setPayloadLimit(payloadLimit, for: hostPeerOnMember)
        let slot = MemberSlot(
            peerOnHost: peerOnHost,
            hostPeerOnMember: hostPeerOnMember,
            driver: driver,
            bridgeProvider: bridgeProvider,
            payloadLimit: payloadLimit
        )
        lock.lock()
        slotsByHostPeer[peerOnHost] = slot
        lock.unlock()

        driver.onOpenLink = { [weak self] _ in
            guard let self else { return }
            guard self.hostDriver.adapterState == .poweredOn, driver.adapterState == .poweredOn else { return }
            guard let hostBridge = self.hostBridgeProvider(), let memberBridge = bridgeProvider() else { return }
            let ts = self.nowProvider()
            _ = try? hostBridge.onPeerConnected(peerOnHost, mtuPayload: payloadLimit, at: ts)
            _ = try? memberBridge.onPeerConnected(hostPeerOnMember, mtuPayload: payloadLimit, at: ts)
        }
    }

    @discardableResult
    func pump(maxRounds: Int = 128) -> Int {
        var delivered = 0
        for _ in 0..<maxRounds {
            let slots: [MemberSlot] = {
                lock.lock()
                defer { lock.unlock() }
                return slotsByHostPeer.values.sorted { $0.peerOnHost.rawValue < $1.peerOnHost.rawValue }
            }()
            let fromHost = hostDriver.drainOutbound()
            var movedThisRound = 0
            let ts = nowProvider()

            for chunk in fromHost {
                let slot: MemberSlot? = {
                    lock.lock()
                    defer { lock.unlock() }
                    return slotsByHostPeer[chunk.peerID]
                }()
                if let memberBridge = slot?.bridgeProvider() {
                    _ = memberBridge.onFragment(chunk.fragment, from: slot!.hostPeerOnMember, at: ts)
                    movedThisRound += 1
                    delivered += 1
                }
            }

            if let hostBridge = hostBridgeProvider() {
                for slot in slots {
                    let fromMember = slot.driver.drainOutbound()
                    for chunk in fromMember {
                        _ = hostBridge.onFragment(chunk.fragment, from: slot.peerOnHost, at: ts)
                        movedThisRound += 1
                        delivered += 1
                    }
                }
            }

            if movedThisRound == 0 { break }
        }
        return delivered
    }

    /// 逐片从指定成员向房主投递，收集按真实到站顺序重组解码出的 MSRM v2 帧。
    func pumpMemberToHostCapturingFrames(
        peerOnHost: MatchRoomBluetoothPeerID,
        maxSteps: Int = 512
    ) -> [MatchRoomMultilinkProtocol.Frame] {
        let slot: MemberSlot? = {
            lock.lock()
            defer { lock.unlock() }
            return slotsByHostPeer[peerOnHost]
        }()
        guard let slot, let hostBridge = hostBridgeProvider(), let memberBridge = slot.bridgeProvider() else {
            return []
        }
        var decoded: [MatchRoomMultilinkProtocol.Frame] = []
        for _ in 0..<maxSteps {
            let ts = nowProvider()
            _ = memberBridge.flushRound(at: ts, maxChunksPerPeer: 1)
            guard let chunk = slot.driver.popFirstOutbound() else { break }
            if let frame = hostBridge.onFragment(chunk.fragment, from: peerOnHost, at: ts) {
                decoded.append(frame)
            }
        }
        return decoded
    }

    /// 逐片从房主向指定成员投递，收集按真实到站顺序重组解码出的 MSRM v2 帧。
    func pumpHostToMemberCapturingFrames(
        peerOnHost: MatchRoomBluetoothPeerID,
        maxSteps: Int = 512
    ) -> [MatchRoomMultilinkProtocol.Frame] {
        let slot: MemberSlot? = {
            lock.lock()
            defer { lock.unlock() }
            return slotsByHostPeer[peerOnHost]
        }()
        guard let slot, let hostBridge = hostBridgeProvider(), let memberBridge = slot.bridgeProvider() else {
            return []
        }
        var decoded: [MatchRoomMultilinkProtocol.Frame] = []
        for _ in 0..<maxSteps {
            let ts = nowProvider()
            _ = hostBridge.flushRound(at: ts, maxChunksPerPeer: 1)
            guard let chunk = hostDriver.popFirstOutbound(for: peerOnHost) else { break }
            if let frame = memberBridge.onFragment(chunk.fragment, from: slot.hostPeerOnMember, at: ts) {
                decoded.append(frame)
            }
        }
        return decoded
    }
}

private func bleTestWait(
    _ timeout: TimeInterval = 4.0,
    step: TimeInterval = 0.01,
    pump: (() -> Void)? = nil,
    until condition: () -> Bool
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        pump?()
        if condition() { return true }
        Thread.sleep(forTimeInterval: step)
    }
    pump?()
    return condition()
}

private func bleTestSessionConfig(
    seed: UInt64,
    clock: any MatchRoomClock = MatchRoomSystemClock(),
    wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
    dispatchMode: MatchRoomSafetyDispatchMode = .asyncBackground,
    synchronousTrace: Bool = false,
    robotLinkKind: RoomV2RobotInput.LinkKind? = .ethernet
) -> RoomV2RuntimeSession.Configuration {
    // 仿真回环与实验性 BLE 桥测试参数，非真实多机或硬件核定值。
    RoomV2RuntimeSession.Configuration(
        gate: .experimentalLoopbackOrLAN,
        timings: MatchRoomMultilinkAggregator.Timings(
            heartbeatInterval: 0.12,
            proofLifetime: 0.6,
            peerTimeout: 2.5,
            stateConfirmationTimeout: 2.0
        ),
        queueLimits: MatchRoomMultilinkPath.Limits(maxFrames: 64, maxBytes: 65_536, maxAge: 2.0),
        dedupWindow: 64,
        handshakeTimeout: 6.0,
        connectTimeout: 2.0,
        sendTimeoutMs: 250,
        clock: clock,
        wallClockNow: wallClockNow,
        random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
        localDeviceID: String(format: "8b2d3e4f-0000-4000-8000-%012x", seed),
        localOS: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
        localRobotLinkKind: robotLinkKind,
        reportLifetime: nil,
        emergencyDispatchMode: dispatchMode,
        synchronousSafetyTrace: synchronousTrace
    )
}

private func bleTestMakeBulkDiagnosticFrame(
    roomID: MatchRoomID,
    sender: MatchRoomMemberID,
    membership: MatchRoomMultilinkProtocol.MembershipID,
    messageID: UInt64,
    payloadLength: Int,
    fillByte: UInt8
) -> MatchRoomMultilinkProtocol.Frame {
    let direction: MatchRoomMultilinkProtocol.Direction = sender == .host ? .hostToMember : .memberToHost
    let message = MatchRoomMultilinkProtocol.Message(
        direction: direction,
        key: MatchRoomMultilinkProtocol.MessageKey(
            roomID: roomID,
            senderID: sender,
            membershipID: membership,
            attachmentID: 1,
            messageID: messageID
        ),
        kind: .diagnostic,
        revision: 0,
        stateFingerprint: 0,
        body: .data(Data(repeating: fillByte, count: payloadLength))
    )
    return .ordinary(message)
}

private func bleTestFindPython39() -> URL? {
    let fm = FileManager.default
    let env = ProcessInfo.processInfo.environment
    #if os(Windows)
    let separator: Character = ";"
    let names = ["python3.exe", "python.exe"]
    let fallbacks: [String] = []
    #else
    let separator: Character = ":"
    let names = ["python3"]
    let fallbacks = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
    #endif

    var candidates: [String] = []
    if let pathVal = env.first(where: { $0.key.caseInsensitiveCompare("PATH") == .orderedSame })?.value {
        for rawDir in pathVal.split(separator: separator) {
            let dir = String(rawDir).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dir.isEmpty else { continue }
            for name in names {
                candidates.append((dir as NSString).appendingPathComponent(name))
            }
        }
    }
    candidates.append(contentsOf: fallbacks)

    var seen = Set<String>()
    for path in candidates where seen.insert(path).inserted {
        guard fm.isExecutableFile(atPath: path) else { continue }
        let url = URL(fileURLWithPath: path)
        let res = bleTestRunPython(executable: url, arguments: ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"])
        if res.exitCode == 0 { return url }
    }
    return nil
}

private func bleTestRunPython(executable: URL, arguments: [String]) -> (exitCode: Int32, output: String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    process.environment = env

    let pipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    } catch {
        return (-1, "launch failed: \(error)")
    }
}

// MARK: - 1. 双层 Fail-Closed 门控、角色/参数校验与静态锁序/边界守卫

func roomV2RuntimeSessionBLEGateAndLockOrderTests() {
    // 1.1 默认门控全部 fail-closed
    check(RoomV2RuntimeSession.Configuration().gate == .disabled,
          "RoomV2RuntimeSession default gate remains .disabled")
    check(RoomV2BLEBridgeConfiguration().gate == .productionDisabled,
          "RoomV2BLEBridgeConfiguration default gate is .productionDisabled")

    let disabledSink = BLETestSafetySink()
    let disabledSession = RoomV2RuntimeSession(safetySink: disabledSink)
    let probeDriver = BLETestLinkDriver()
    let optInBLE = RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn)
    let externalBridge = try! MatchRoomMultilinkBLEBridge(
        driver: probeDriver,
        gate: .experimentalBridgeOptIn,
        clock: BLETestClock()
    )
    defer { externalBridge.stop() }

    do {
        _ = try disabledSession.enableHostBLEBridge(driver: probeDriver, config: optInBLE)
        check(false, "enableHostBLEBridge must throw .gateDisabled when session gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "enableHostBLEBridge throws .gateDisabled when session gate is .disabled")
    } catch {
        check(false, "unexpected error for disabled enableHostBLEBridge: \(error)")
    }

    do {
        try disabledSession.attachHostBLEBridge(externalBridge)
        check(false, "attachHostBLEBridge must throw .gateDisabled when session gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "attachHostBLEBridge throws .gateDisabled when session gate is .disabled")
    } catch {
        check(false, "unexpected error for disabled attachHostBLEBridge: \(error)")
    }

    do {
        _ = try disabledSession.attachHostBLEPeer(MatchRoomBluetoothPeerID(rawValue: 2))
        check(false, "attachHostBLEPeer must throw .gateDisabled when session gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "attachHostBLEPeer throws .gateDisabled when session gate is .disabled")
    } catch {
        check(false, "unexpected error for disabled attachHostBLEPeer: \(error)")
    }

    do {
        _ = try disabledSession.connectMemberBLEPath(driver: probeDriver, config: optInBLE)
        check(false, "connectMemberBLEPath(driver:) must throw .gateDisabled when session gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "connectMemberBLEPath(driver:) throws .gateDisabled when session gate is .disabled")
    } catch {
        check(false, "unexpected error for disabled connectMemberBLEPath(driver:): \(error)")
    }

    do {
        _ = try disabledSession.connectMemberBLEPath(bridge: externalBridge)
        check(false, "connectMemberBLEPath(bridge:) must throw .gateDisabled when session gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "connectMemberBLEPath(bridge:) throws .gateDisabled when session gate is .disabled")
    } catch {
        check(false, "unexpected error for disabled connectMemberBLEPath(bridge:): \(error)")
    }

    check(probeDriver.totalDriverSideEffects == 0 && disabledSession.transportResourcesIdle
          && disabledSink.emergencyCallCount == 0 && disabledSession.hostBLEBridge == nil,
          "disabled gate BLE rejections perform zero driver calls or safety side effects")

    // 1.2 会话开启 .experimentalLoopbackOrLAN，但 BLE 配置仍默认 .productionDisabled / .simulationOnly 时亦必须 fail-closed
    let hostSink = BLETestSafetySink()
    let memberSink = BLETestSafetySink()
    let host = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 701), safetySink: hostSink)
    let member = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 702), safetySink: memberSink)
    defer {
        member.stop()
        host.stop()
    }

    // 空闲会话拒绝 BLE 接入（.notActive）
    do {
        _ = try host.enableHostBLEBridge(driver: probeDriver, config: optInBLE)
        check(false, "idle session must reject enableHostBLEBridge with .notActive")
    } catch RoomV2RuntimeError.notActive {
        check(true, "idle session rejects enableHostBLEBridge with .notActive")
    } catch {
        check(false, "unexpected error on idle enableHostBLEBridge: \(error)")
    }

    guard let hostInfo = try? host.createHost(displayName: "BLE Gate Host", startTransport: false) else {
        check(false, "host created for gate checks")
        return
    }
    check((try? member.joinMember(roomCode: hostInfo.roomCode, displayName: "BLE Gate Member", endpoint: nil)) != nil,
          "member created for gate checks")

    for closedGate in [MatchRoomMultilinkBluetoothGate.productionDisabled, .simulationOnly] {
        let closedConfig = RoomV2BLEBridgeConfiguration(gate: closedGate)
        do {
            _ = try host.enableHostBLEBridge(driver: probeDriver, config: closedConfig)
            check(false, "host BLE bridge must reject \(closedGate)")
        } catch RoomV2RuntimeError.gateDisabled {
            check(true, "host BLE bridge rejects \(closedGate) with .gateDisabled")
        } catch {
            check(false, "unexpected error on host BLE \(closedGate): \(error)")
        }

        do {
            _ = try member.connectMemberBLEPath(driver: probeDriver, config: closedConfig)
            check(false, "member BLE path must reject \(closedGate)")
        } catch RoomV2RuntimeError.gateDisabled {
            check(true, "member BLE path rejects \(closedGate) with .gateDisabled")
        } catch {
            check(false, "unexpected error on member BLE \(closedGate): \(error)")
        }
    }

    // 角色错配拒绝
    do {
        _ = try member.enableHostBLEBridge(driver: probeDriver, config: optInBLE)
        check(false, "member session must reject enableHostBLEBridge with .wrongRole")
    } catch RoomV2RuntimeError.wrongRole(expected: .host) {
        check(true, "member session rejects enableHostBLEBridge with .wrongRole(.host)")
    } catch {
        check(false, "unexpected error for wrong role on host BLE: \(error)")
    }

    do {
        _ = try host.connectMemberBLEPath(driver: probeDriver, config: optInBLE)
        check(false, "host session must reject connectMemberBLEPath with .wrongRole")
    } catch RoomV2RuntimeError.wrongRole(expected: .member) {
        check(true, "host session rejects connectMemberBLEPath with .wrongRole(.member)")
    } catch {
        check(false, "unexpected error for wrong role on member BLE: \(error)")
    }

    // 适配器离线 / 撤权 / 非法参数均 fail-closed
    for badAdapter in [MatchRoomBluetoothAdapterState.poweredOff, .unauthorized, .unsupported] {
        let badDriver = BLETestLinkDriver(adapterState: badAdapter)
        do {
            _ = try host.enableHostBLEBridge(driver: badDriver, config: optInBLE)
            check(false, "host BLE must fail closed when adapter is \(badAdapter)")
        } catch RoomV2RuntimeError.transportFailed {
            check(true, "host BLE fails closed with .transportFailed when adapter is \(badAdapter)")
        } catch {
            check(false, "unexpected error for host adapter \(badAdapter): \(error)")
        }
    }

    var badLimits = MatchRoomMultilinkBLEBridgeLimits()
    badLimits.emergencyReserveBytes = badLimits.maxTotalQueuedBytes
    do {
        _ = try host.enableHostBLEBridge(
            driver: probeDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, limits: badLimits)
        )
        check(false, "invalid BLE limits must fail closed")
    } catch RoomV2RuntimeError.invalidConfiguration {
        check(true, "invalid BLE limits throws .invalidConfiguration")
    } catch {
        check(false, "unexpected error for invalid BLE limits: \(error)")
    }

    // 重复启用房主 BLE 桥被拒绝；dropMemberBLEPath 绝不误删非蓝牙路径句柄
    let hostBLE = try? host.enableHostBLEBridge(driver: probeDriver, config: optInBLE)
    check(hostBLE != nil && host.hostBLEBridge === hostBLE, "host enables experimental BLE bridge cleanly")
    do {
        _ = try host.enableHostBLEBridge(driver: probeDriver, config: optInBLE)
        check(false, "duplicate enableHostBLEBridge must throw .alreadyActive")
    } catch RoomV2RuntimeError.alreadyActive {
        check(true, "duplicate enableHostBLEBridge throws .alreadyActive")
    } catch {
        check(false, "unexpected error for duplicate enableHostBLEBridge: \(error)")
    }

    let ethFakeHandle = RoomV2MemberPathHandle(kind: .ethernet, instanceID: 1)
    check(!member.dropMemberBLEPath(ethFakeHandle), "dropMemberBLEPath refuses non-bluetooth path handle")

    // 成员端 autoOpen 失败时必须干净回滚（零残留句柄与桥状态）
    let failOpenDriver = BLETestLinkDriver()
    let failPeer = MatchRoomBluetoothPeerID(rawValue: 1)
    failOpenDriver.setFailOpen(true, for: failPeer)
    do {
        _ = try member.connectMemberBLEPath(
            driver: failOpenDriver,
            config: RoomV2BLEBridgeConfiguration(
                gate: .experimentalBridgeOptIn,
                startScanning: true,
                autoOpen: true,
                peerID: failPeer
            )
        )
        check(false, "connectMemberBLEPath must throw .transportFailed when openLink returns false")
    } catch RoomV2RuntimeError.transportFailed {
        check(true, "connectMemberBLEPath rolls back cleanly with .transportFailed when openLink fails")
    } catch {
        check(false, "unexpected error on failed BLE openLink: \(error)")
    }
    check(member.transportResourcesIdle, "failed BLE openLink leaves member transportResourcesIdle")

    host.stop()
    member.stop()
    check(hostBLE?.isStopped == true && host.hostBLEBridge == nil
          && host.transportResourcesIdle && member.transportResourcesIdle,
          "stop() cleanly stops host BLE bridge and leaves transportResourcesIdle")

    // 验证 attachHostBLEBridge（外部已构造桥）+ attachHostBLEPeer（先 attach 后 onPeerConnected）端到端握手与 stop() 清理
    do {
        let extClock = BLETestClock(start: 150.0)
        let extHostSink = BLETestSafetySink()
        let extMemberSink = BLETestSafetySink()
        let extHost = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 705, clock: extClock), safetySink: extHostSink)
        let extMember = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 706, clock: extClock), safetySink: extMemberSink)
        defer {
            extMember.stop()
            extHost.stop()
        }
        guard let info = try? extHost.createHost(displayName: "ExtHost", startTransport: false) else {
            check(false, "external BLE bridge host created")
            return
        }
        let hDriver = BLETestLinkDriver(defaultPayloadLimit: 185)
        let mDriver = BLETestLinkDriver(defaultPayloadLimit: 185)
        let extHostBridge = try! MatchRoomMultilinkBLEBridge(driver: hDriver, gate: .experimentalBridgeOptIn, clock: extClock)
        let extMemberBridge = try! MatchRoomMultilinkBLEBridge(driver: mDriver, gate: .experimentalBridgeOptIn, clock: extClock)
        let peerID = MatchRoomBluetoothPeerID(rawValue: 77)

        check((try? extHost.attachHostBLEBridge(extHostBridge, startAdvertising: true)) != nil,
              "attachHostBLEBridge attaches pre-built experimental bridge")
        check((try? extHost.attachHostBLEPeer(peerID)) != nil,
              "attachHostBLEPeer pre-attaches peer before onPeerConnected")
        let fabric = BLETestStarFabric(hostDriver: hDriver, hostBridgeProvider: { extHost.hostBLEBridge }, now: { extClock.now() })
        fabric.registerMember(peerOnHost: peerID, driver: mDriver, payloadLimit: 185, bridgeProvider: { extMemberBridge })

        check((try? extMember.joinMember(roomCode: info.roomCode, displayName: "ExtMember", endpoint: nil)) != nil,
              "external BLE member created")
        check((try? extMember.connectMemberBLEPath(bridge: extMemberBridge)) != nil,
              "external BLE member connected via pre-built bridge")
        _ = fabric.pump()
        check(extMember.localMemberID == MatchRoomMemberID(rawValue: 2)
              && extHost.pathSnapshots(for: MatchRoomMemberID(rawValue: 2)).contains { $0.link.kind == .bluetooth && $0.state == .available },
              "attachHostBLEBridge + attachHostBLEPeer completes join and marks .bluetooth available")
        extMember.stop()
        extHost.stop()
        check(extHostBridge.isStopped && extMemberBridge.isStopped
              && extHost.transportResourcesIdle && extMember.transportResourcesIdle,
              "stop() cleanly stops externally attached host & member BLE bridges")
    }

    // 1.3 静态源码守卫：验证 `RoomV2RuntimeSession.swift` 保持严格 2 条 import、零平台蓝牙/机器人控制符号，
    //     且 `withStateLock { ... }` 块内绝不调用任何 P3/BLE/P4/P7 锁外对象方法（无锁反转）。
    let sourceURL = dsTestsRepoRoot().appendingPathComponent("Sources/DSCoreFFI/RoomV2RuntimeSession.swift")
    guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
        check(false, "RoomV2RuntimeSession.swift readable for BLE lock-order static guard")
        return
    }
    let forbiddenPlatformBLE = [
        "CoreBluetooth", "CBCentralManager", "CBPeripheralManager", "CBPeripheral",
        "zbus", "BlueZ", "WinRT", "mds_ble",
    ]
    var bleImportViolations: [String] = []
    for (idx, line) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
        let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
        for sym in forbiddenPlatformBLE where code.contains(sym) {
            bleImportViolations.append("line \(idx + 1): \(sym)")
        }
    }
    check(bleImportViolations.isEmpty,
          bleImportViolations.isEmpty
            ? "RoomV2RuntimeSession.swift has zero platform Bluetooth framework references"
            : "RoomV2RuntimeSession.swift forbidden BLE symbols: \(bleImportViolations)")

    // 检查所有 withStateLock { ... } 闭包内不含跨层锁调用
    let forbiddenInStateLock = [
        ".step(", ".flushRound(", ".makeConnection(", ".startAdvertising(", ".startScanning(",
        ".stopAdvertising(", ".stopScanning(", ".onPeerConnected(", ".onFragment(",
        ".isConnected", ".generation", ".open(", ".close(", ".stopAndWait(",
        "host.poll(", "member.poll(", "host.attach(", "member.attach(",
        "safetyAdapter.", "exporter.",
    ]
    var lockViolations: [String] = []
    let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    var inStateLockBlock = false
    var braceDepth = 0
    for (idx, rawLine) in lines.enumerated() {
        let code = rawLine.range(of: "//").map { String(rawLine[..<$0.lowerBound]) } ?? rawLine
        if !inStateLockBlock, let range = code.range(of: "withStateLock") {
            let tail = String(code[range.upperBound...])
            if let openBrace = tail.firstIndex(of: "{") {
                inStateLockBlock = true
                braceDepth = 0
                let afterOpen = String(tail[openBrace...])
                for ch in afterOpen {
                    if ch == "{" { braceDepth += 1 }
                    else if ch == "}" { braceDepth -= 1 }
                }
                for sym in forbiddenInStateLock where afterOpen.contains(sym) {
                    // 允许访问本文件纯值结构体 HostBLEPeerRecord.generation（字段读取），禁访问 connection.generation
                    if sym == ".generation" && !afterOpen.contains("connection.generation") && !afterOpen.contains("conn.generation") {
                        continue
                    }
                    lockViolations.append("line \(idx + 1): \(sym)")
                }
                if braceDepth <= 0 { inStateLockBlock = false }
            }
        } else if inStateLockBlock {
            for sym in forbiddenInStateLock where code.contains(sym) {
                if sym == ".generation" && !code.contains("connection.generation") && !code.contains("conn.generation") {
                    continue
                }
                lockViolations.append("line \(idx + 1): \(sym)")
            }
            for ch in code {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth -= 1 }
            }
            if braceDepth <= 0 { inStateLockBlock = false }
        }
    }
    check(lockViolations.isEmpty,
          lockViolations.isEmpty
            ? "RoomV2RuntimeSession.swift static lock-order guard passed (stateLock never crosses P3/BLE/P4/P7)"
            : "RoomV2RuntimeSession.swift lock-order violations: \(lockViolations.prefix(6))")
}

// MARK: - 2. 三链路融合（TCP Ethernet + TCP Wi-Fi + BLE 20B MTU）：双 TCP 全断后 BLE 无缝续命 + P5 投影

func roomV2RuntimeSessionBLEThreeLinkHybridFailoverTests() {
    let hostSink = BLETestSafetySink()
    let memberASink = BLETestSafetySink()
    let memberBSink = BLETestSafetySink()

    let host = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 711), safetySink: hostSink)
    let memberA = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 712), safetySink: memberASink)
    let memberB = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 713), safetySink: memberBSink)
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    let classifier = BLETestPathClassifier([.ethernet, .wifi, .ethernet])
    guard let hostInfo = try? host.createHost(
        displayName: "Hybrid Host",
        binding: .loopback,
        port: 0,
        pathClassifier: classifier.classify
    ), let endpoint = hostInfo.endpoint else {
        check(false, "3-link hybrid host created")
        return
    }

    let hostBLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
    guard let hostBLE = try? host.enableHostBLEBridge(
        driver: hostBLEDriver,
        config: RoomV2BLEBridgeConfiguration(
            gate: .experimentalBridgeOptIn,
            startAdvertising: true
        )
    ) else {
        check(false, "host enabled BLE bridge with advertising")
        return
    }
    check(hostBLE.advertisedUUID != nil, "host BLE bridge started RoomMeta v2 advertising")

    let peerAOnHost = MatchRoomBluetoothPeerID(rawValue: 101)
    let peerBOnHost = MatchRoomBluetoothPeerID(rawValue: 102)
    let memberABLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 20)
    let memberBBLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)

    let handleABLEBox = BLETestHandleBox()
    let handleBBLEBox = BLETestHandleBox()
    let fabric = BLETestStarFabric(
        hostDriver: hostBLEDriver,
        hostBridgeProvider: { host.hostBLEBridge },
        now: { host.configuration.clock.now() }
    )
    fabric.registerMember(
        peerOnHost: peerAOnHost,
        driver: memberABLEDriver,
        payloadLimit: 20, // 20B 最小降级 ATT MTU，验证 BT-SAR 多片重组贯穿三链路运行时
        bridgeProvider: { handleABLEBox.handle.flatMap { memberA.memberBLEBridge(for: $0) } }
    )
    fabric.registerMember(
        peerOnHost: peerBOnHost,
        driver: memberBBLEDriver,
        payloadLimit: 185,
        bridgeProvider: { handleBBLEBox.handle.flatMap { memberB.memberBLEBridge(for: $0) } }
    )

    // 1) 成员 A 依次接入 TCP Ethernet、TCP Wi-Fi 与实验性 BLE 桥（20B MTU）
    guard let joinA = try? memberA.joinMember(
        roomCode: hostInfo.roomCode,
        displayName: "Hybrid Member A",
        endpoint: endpoint,
        binding: .loopback,
        pathKind: .ethernet
    ), let ethHandleA = joinA.initialPath else {
        check(false, "member A joined over TCP ethernet")
        return
    }
    check(bleTestWait(4) {
        guard let idA = memberA.localMemberID else { return false }
        return host.pathSnapshots(for: idA).contains { $0.link.kind == .ethernet && $0.state == .available }
    }, "member A ethernet path available before Wi-Fi")

    guard let wifiHandleA = try? memberA.connectMemberPath(endpoint: endpoint, binding: .loopback, kind: .wifi) else {
        check(false, "member A attached TCP wifi path")
        return
    }
    guard let idA = memberA.localMemberID else {
        check(false, "member A obtained ID")
        return
    }
    check(bleTestWait(4) {
        host.pathSnapshots(for: idA).contains { $0.link.kind == .wifi && $0.state == .available }
    }, "member A wifi path available before BLE")

    // 先挂接 BLE 路径（autoOpen: false -> 拿到 handle 供 fabric 查找 -> 手动 open 或提前连好桥）
    guard let bleA = try? memberA.connectMemberBLEPath(
        driver: memberABLEDriver,
        config: RoomV2BLEBridgeConfiguration(
            gate: .experimentalBridgeOptIn,
            startScanning: true,
            autoOpen: false,
            peerID: MatchRoomBluetoothPeerID(rawValue: 1)
        )
    ) else {
        check(false, "member A attached experimental BLE bridge path")
        return
    }
    handleABLEBox.handle = bleA
    let memberABridge = memberA.memberBLEBridge(for: bleA)
    check(memberABridge != nil && memberABridge?.scanningUUID != nil,
          "member A BLE bridge accessible and scanning started")
    _ = try? hostBLE.onPeerConnected(peerAOnHost, mtuPayload: 20, at: host.configuration.clock.now())
    _ = try? memberABridge?.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 20, at: memberA.configuration.clock.now())

    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberA.poll()
    }) {
        let paths = host.pathSnapshots(for: idA)
        return paths.contains { $0.link.kind == .ethernet && $0.state == .available }
            && paths.contains { $0.link.kind == .wifi && $0.state == .available }
            && paths.contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "member A simultaneously holds ALL 3 links (.ethernet + .wifi + .bluetooth 20B MTU) available")

    // 2) 成员 B 接入 TCP Ethernet + 实验性 BLE 桥
    check((try? memberB.joinMember(
        roomCode: hostInfo.roomCode,
        displayName: "Hybrid Member B",
        endpoint: endpoint,
        binding: .loopback,
        pathKind: .ethernet
    )) != nil && bleTestWait(4) { memberB.localMemberID != nil },
          "member B joined over TCP ethernet")
    guard let idB = memberB.localMemberID else {
        check(false, "member B obtained ID")
        return
    }
    guard let bleB = try? memberB.connectMemberBLEPath(
        driver: memberBBLEDriver,
        config: RoomV2BLEBridgeConfiguration(
            gate: .experimentalBridgeOptIn,
            autoOpen: false,
            peerID: MatchRoomBluetoothPeerID(rawValue: 1)
        )
    ) else {
        check(false, "member B attached experimental BLE path")
        return
    }
    handleBBLEBox.handle = bleB
    let memberBBridge = memberB.memberBLEBridge(for: bleB)
    _ = try? hostBLE.onPeerConnected(peerBOnHost, mtuPayload: 185, at: host.configuration.clock.now())
    _ = try? memberBBridge?.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 185, at: memberB.configuration.clock.now())
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberB.poll()
    }) {
        let paths = host.pathSnapshots(for: idB)
        return paths.contains { $0.link.kind == .ethernet && $0.state == .available }
            && paths.contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "member B holds both .ethernet and .bluetooth available")

    // 验证 3 链路态下 P5 视图完整呈现
    let triViewHost = host.snapshotView()
    let triLinksA = triViewHost.members.first(where: { $0.memberID == idA.rawValue })?.roomLinks ?? []
    check(triLinksA.contains { $0.kind == "ethernet" && $0.state == "available" }
          && triLinksA.contains { $0.kind == "wifi" && $0.state == "available" }
          && triLinksA.contains { $0.kind == "bluetooth" && $0.state == "available" },
          "P5 host view surfaces all 3 active link kinds (ethernet, wifi, bluetooth) for member A")

    // 3) 分配站位、全员 Ready、启动第 1 局比赛
    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "stations assigned in 3-link hybrid room")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1
    }, "stations synced to both members")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        Set(host.confirmedState?.readyMembers ?? []) == Set([.host, idA, idB])
    }, "host confirmed all 3 Ready")
    check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "host starts match 1")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        memberA.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
            && memberB.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
            && memberA.readOnlySafetySnapshot().localMatchState == "running"
            && memberB.readOnlySafetySnapshot().localMatchState == "running"
    }, "all 3 nodes running match 1 over hybrid 3-link topology")

    // 4) 断开成员 A 的【全部两条 TCP 链路】（Ethernet + Wi-Fi），仅保留 20B MTU BLE 桥！
    check(memberA.dropMemberPath(ethHandleA) && memberA.dropMemberPath(wifiHandleA),
          "dropped BOTH TCP ethernet and TCP wifi paths on member A")
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberA.poll()
        memberB.poll()
    }) {
        let paths = host.pathSnapshots(for: idA)
        return paths.contains { $0.link.kind == .ethernet && $0.state == .down }
            && paths.contains { $0.link.kind == .wifi && $0.state == .down }
            && paths.contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "host observes member A ethernet=.down, wifi=.down, bluetooth=.available")

    // 连续推进多个心跳周期，确认房间与比赛经 20B MTU BLE 桥持续存活、零误停、零急停
    for _ in 0..<4 {
        Thread.sleep(forTimeInterval: 0.13)
        host.poll()
        memberA.poll()
        memberB.poll()
        _ = fabric.pump()
    }
    check(memberA.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
          && memberA.readOnlySafetySnapshot().localMatchState == "running"
          && host.readOnlySafetySnapshot().localMatchState == "running"
          && memberB.readOnlySafetySnapshot().localMatchState == "running",
          "dropping BOTH TCP links keeps member A room & running match seamlessly alive over BLE-only")
    check(memberASink.disableCallCount == 0 && memberASink.emergencyCallCount == 0
          && hostSink.emergencyCallCount == 0 && memberBSink.emergencyCallCount == 0,
          "dual-TCP drop with surviving BLE triggers zero disable and zero E-stop")

    // 验证 BLE-only 期间 P5 投影诚实呈现 .bluetooth 活跃链路，并能穿透 20B MTU 上报安全报告
    check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .wifi),
          "member A publishes safety report over BLE-only surviving link")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        let entryA = host.snapshotView().members.first(where: { $0.memberID == idA.rawValue })
        return entryA?.robot.connection == "connected" && entryA?.robot.linkKind == "wifi"
    }, "host P5 projection receives member A safety report across BLE-only 20B MTU link")

    let hostProj = host.snapshotProjection()
    let memberAProj = memberA.snapshotProjection()
    let hostLinksA: [RoomViewLink] = hostProj.view.members.first(where: { $0.memberID == idA.rawValue })?.roomLinks ?? []
    let memberALinksHost: [RoomViewLink] = memberAProj.view.members.first(where: { $0.memberID == MatchRoomMemberID.host.rawValue })?.roomLinks ?? []
    check(hostProj.hostFresh && !hostProj.view.stale
          && hostLinksA.contains { $0.kind == "ethernet" && $0.state == "down" }
          && hostLinksA.contains { $0.kind == "wifi" && $0.state == "down" }
          && hostLinksA.contains { $0.kind == "bluetooth" && $0.state == "available" },
          "host P5 projection accurately shows ethernet/wifi down and bluetooth available")
    check(memberAProj.hostFresh && !memberAProj.view.stale
          && memberALinksHost.contains { $0.kind == "bluetooth" && $0.state == "available" },
          "member A P5 projection accurately shows fresh host over bluetooth active link")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(bleTestWait(4) {
        host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle
            && hostBLE.isStopped && memberABridge?.isStopped == true && memberBBridge?.isStopped == true
    }, "3-link hybrid failover test cleanly stops all TCP sockets and BLE bridges")
}

// MARK: - 3. BLE-only Space 全场急停（队首抢占、本机优先、#688 .unknown 存在态转发、零远端复位与 Return 隔离）

func roomV2RuntimeSessionBLESpaceEstopPreemptionAndIssue688Tests() {
    // Part A：成员在 BLE-only 链路 + 排队批量帧背压下触发 Space 全场急停 -> 本机优先 + 队首抢占 + 全员锁存 + 零远端复位
    do {
        let monoClock = BLETestClock(start: 300.0)
        let wallClock = BLETestWallClock(start: 1_767_231_000.0)
        let hostSink = BLETestSafetySink()
        let memberASink = BLETestSafetySink()
        let memberBSink = BLETestSafetySink()

        let host = RoomV2RuntimeSession(
            configuration: bleTestSessionConfig(
                seed: 721,
                clock: monoClock,
                wallClockNow: { wallClock.now() },
                synchronousTrace: true
            ),
            safetySink: hostSink
        )
        let memberA = RoomV2RuntimeSession(
            configuration: bleTestSessionConfig(
                seed: 722,
                clock: monoClock,
                wallClockNow: { wallClock.now() },
                synchronousTrace: true
            ),
            safetySink: memberASink
        )
        let memberB = RoomV2RuntimeSession(
            configuration: bleTestSessionConfig(
                seed: 723,
                clock: monoClock,
                wallClockNow: { wallClock.now() },
                synchronousTrace: true
            ),
            safetySink: memberBSink
        )
        defer {
            memberB.stop()
            memberA.stop()
            host.stop()
        }

        let traceA = BLETestTraceRecorder()
        let traceHost = BLETestTraceRecorder()
        memberA.onSafetyTrace = { traceA.append($0) }
        host.onSafetyTrace = { traceHost.append($0) }

        guard let hostInfo = try? host.createHost(displayName: "BLE EStop Host", startTransport: false) else {
            check(false, "BLE estop host created")
            return
        }
        let hostBLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        guard let hostBLE = try? host.enableHostBLEBridge(
            driver: hostBLEDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn)
        ) else {
            check(false, "host BLE bridge enabled")
            return
        }

        let peerA = MatchRoomBluetoothPeerID(rawValue: 201)
        let peerB = MatchRoomBluetoothPeerID(rawValue: 202)
        let memberADriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        let memberBDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)

        let memberABridge = try! MatchRoomMultilinkBLEBridge(
            driver: memberADriver,
            gate: .experimentalBridgeOptIn,
            clock: monoClock
        )
        let memberBBridge = try! MatchRoomMultilinkBLEBridge(
            driver: memberBDriver,
            gate: .experimentalBridgeOptIn,
            clock: monoClock
        )
        let fabric = BLETestStarFabric(
            hostDriver: hostBLEDriver,
            hostBridgeProvider: { host.hostBLEBridge },
            now: { monoClock.now() }
        )
        fabric.registerMember(peerOnHost: peerA, driver: memberADriver, payloadLimit: 185, bridgeProvider: { memberABridge })
        fabric.registerMember(peerOnHost: peerB, driver: memberBDriver, payloadLimit: 185, bridgeProvider: { memberBBridge })

        guard let joinA = try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "BLE Origin A", endpoint: nil),
              (try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "BLE Peer B", endpoint: nil)) != nil else {
            check(false, "BLE-only members initialized")
            return
        }
        check((try? memberA.connectMemberBLEPath(bridge: memberABridge, peerID: MatchRoomBluetoothPeerID(rawValue: 1))) != nil,
              "member A connected via BLE-only bridge")
        _ = fabric.pump()
        check((try? memberB.connectMemberBLEPath(bridge: memberBBridge, peerID: MatchRoomBluetoothPeerID(rawValue: 1))) != nil,
              "member B connected via BLE-only bridge")
        _ = fabric.pump()
        guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
            check(false, "BLE-only members received JoinAccept")
            return
        }

        // 先在成员 A 的 BLE 桥上施加背压并排入 6 条 600B 批量诊断帧，再按 Space 全场急停
        // （使用独立测试 roomID 隔离 P2 业务去重窗口，只检验 BLE 桥层面的急停队首抢占，不污染会话 messageID 序列）
        let hostPeerID = MatchRoomBluetoothPeerID(rawValue: 1)
        let syntheticBulkRoomID = MatchRoomID(rawValue: hostInfo.roomID.rawValue ^ 0x1111_0000)
        memberADriver.setBackpressured(true, for: hostPeerID)
        for idx in 1...6 as ClosedRange<UInt64> {
            let bulk = bleTestMakeBulkDiagnosticFrame(
                roomID: syntheticBulkRoomID,
                sender: idA,
                membership: joinA.membershipID,
                messageID: 9000 + idx,
                payloadLength: 600,
                fillByte: UInt8(idx)
            )
            check((try? memberABridge.enqueueFrame(bulk, to: hostPeerID, at: monoClock.now())) == .enqueued,
                  "bulk diagnostic frame \(idx) enqueued on member A BLE bridge")
        }

        let estopRes = memberA.triggerLocalSpaceEstop(scope: .global)
        check(estopRes.localLatched && memberASink.estopLatched && memberASink.emergencyCallCount == 1,
              "member A Space E-stop synchronously latches local safety sink before BLE fan-out")
        memberA.flushSafetyQueuesForTest()

        // 验证本机优先顺序
        let snapTraceA = traceA.snapshot
        let idxLatch = snapTraceA.firstIndex { if case .localLatchRecorded = $0 { return true }; return false }
        let idxSinkStart = snapTraceA.firstIndex { if case .localSafetySinkStarted(.roomGlobalEmergency, _) = $0 { return true }; return false }
        let idxSinkDone = snapTraceA.firstIndex { if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }; return false }
        let idxTxStart = snapTraceA.firstIndex { if case .transportEnqueueStarted = $0 { return true }; return false }
        check(idxLatch != nil && idxSinkStart != nil && idxSinkDone != nil && idxTxStart != nil
              && idxLatch! < idxSinkStart! && idxSinkStart! < idxSinkDone! && idxSinkDone! < idxTxStart!,
              "member A preserves strict local-first latch order before BLE emergency enqueue")

        // 解除成员 A BLE 背压并逐片投递给房主：首条到达的帧必须是 .emergency（队首抢占 6 条批量帧！）
        memberADriver.setBackpressured(false, for: hostPeerID)
        _ = memberABridge.onReadyToWrite(for: hostPeerID, autoFlush: false, at: monoClock.now())
        let hostReceivedFrames = fabric.pumpMemberToHostCapturingFrames(peerOnHost: peerA)
        let priorities = hostReceivedFrames.map { MatchRoomMultilinkBLEFramePriority.of($0) }
        check(!priorities.isEmpty && priorities[0] == .emergency && priorities.filter { $0 == .bulk }.count == 6,
              "emergency frame preempts all 6 queued bulk frames head-of-line on BLE (order=\(priorities))")

        // 冲刷房主转发到成员 B 的 BLE 帧
        host.flushSafetyQueuesForTest()
        _ = fabric.pump()
        check(hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched
              && host.readOnlySafetySnapshot().localEmergencyState == "latched"
              && memberB.readOnlySafetySnapshot().localEmergencyState == "latched"
              && host.readOnlySafetySnapshot().activeLatchOriginMemberID == idA.rawValue
              && memberB.readOnlySafetySnapshot().activeLatchOriginMemberID == idA.rawValue,
              "member A Space E-stop over BLE-only latches ALL 3 nodes with origin=\(idA.rawValue)")

        // 零远端复位：成员 A 手动复位并上报 notLatched，房主与成员 B 仍必须锁存；房主复位也不解锁成员 B
        check(memberA.resetLocalEstop() && !memberASink.estopLatched, "member A manually resets its own latch")
        check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
              "member A publishes notLatched report over BLE")
        monoClock.advance(by: 0.15)
        host.poll()
        memberA.poll()
        memberB.poll()
        _ = fabric.pump()
        check(hostSink.estopLatched && memberBSink.estopLatched,
              "member A manual reset and BLE notLatched report NEVER unlock host or member B")

        check(host.resetLocalEstop() && !hostSink.estopLatched, "host manually resets local E-stop")
        check(host.assignStation(.red1, for: .host)
              && host.assignStation(.red2, for: idA)
              && host.assignStation(.blue1, for: idB),
              "host assigns stations over BLE after host reset")
        _ = fabric.pump()
        check(memberBSink.estopLatched && memberB.readOnlySafetySnapshot().localEmergencyState == "latched"
              && !memberB.setReady(true) && memberB.safetyAdapter.evaluateLocalEnableGate() != .allow,
              "host reset and station sync over BLE NEVER unlock latched member B or force-enable it")

        // Part B：Issue #688 回归（BLE-only 对端处于 .unknown 修订态 + 房主 BLE 排队批量帧）
        check(memberB.resetLocalEstop(), "member B manually resets before #688 BLE test")
        check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready over BLE")
        _ = fabric.pump()
        for _ in 0..<2 {
            monoClock.advance(by: 0.15)
            host.poll()
            memberA.poll()
            memberB.poll()
            _ = fabric.pump()
        }
        let baseline = host.snapshotProjection()
        check(baseline.hostFresh && !baseline.view.stale
              && baseline.view.members.allSatisfy { $0.presence.state == "online" && $0.ready },
              "BLE-only 3-node baseline reaches .online and all Ready")

        // 施加房主 -> 成员 A / 成员 B 的 BLE 写背压，让 station 更新滞留在房主 BLE 出站队列，
        // 成员 A 与 B 仍持有旧修订号并经 BLE 上行发送新鲜心跳，使房主将两者精确置为 .unknown presence！
        hostBLEDriver.setBackpressured(true, for: peerA)
        hostBLEDriver.setBackpressured(true, for: peerB)
        check(host.assignStation(.red3, for: idA), "host bumps revision while BLE outbound to both peers is backpressured")

        monoClock.advance(by: 0.15)
        memberA.poll()
        memberB.poll()
        _ = fabric.pump()

        let unknownProj = host.snapshotProjection()
        let unknownA = unknownProj.view.members.first(where: { $0.memberID == idA.rawValue })
        let unknownB = unknownProj.view.members.first(where: { $0.memberID == idB.rawValue })
        check(unknownA?.presence.state == "unknown" && unknownB?.presence.state == "unknown"
              && unknownA?.ready == false && unknownB?.ready == false
              && unknownA?.roomLinks.contains { $0.kind == "bluetooth" && $0.state == "available" } == true
              && unknownB?.roomLinks.contains { $0.kind == "bluetooth" && $0.state == "available" } == true
              && unknownProj.view.updatedAtMs == "1767231000000",
              "#688 BLE-only precondition: both peers are .unknown in host P5 with live .bluetooth link and wall-clock updatedAtMs")

        // 在房主 BLE 队列中额外排入 4 条 500B 批量诊断帧，随后房主在 .unknown 态下按下 Space 全场急停！
        for idx in 1...4 as ClosedRange<UInt64> {
            let bulk = bleTestMakeBulkDiagnosticFrame(
                roomID: syntheticBulkRoomID,
                sender: .host,
                membership: hostInfo.membershipID,
                messageID: 9500 + idx,
                payloadLength: 500,
                fillByte: UInt8(0xA0 + idx)
            )
            check((try? hostBLE.enqueueFrame(bulk, to: peerA, at: monoClock.now())) == .enqueued,
                  "host queues bulk frame \(idx) ahead of emergency on BLE peer A")
        }

        let hostEstopRes = host.triggerLocalSpaceEstop(scope: .global)
        host.flushSafetyQueuesForTest()
        if case .relayToMembers(let incident, let targets) = hostEstopRes.outbound {
            check(incident.originMemberID == .host && targets == [idA, idB],
                  "#688 BLE fix: host Space E-stop relays to BOTH .unknown-presence BLE peers (targets=\(targets.map(\.rawValue)))")
        } else {
            check(false, "#688 BLE fix violated: host Space E-stop omitted .relayToMembers (outbound=\(String(describing: hostEstopRes.outbound)))")
        }

        let hTrace = traceHost.snapshot
        let hLatch = hTrace.lastIndex { if case .localLatchRecorded = $0 { return true }; return false }
        let hSinkStart = hTrace.lastIndex { if case .localSafetySinkStarted(.roomGlobalEmergency, _) = $0 { return true }; return false }
        let hSinkDone = hTrace.lastIndex { if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }; return false }
        let hTxStart = hTrace.lastIndex { if case .transportEnqueueStarted = $0 { return true }; return false }
        check(hLatch != nil && hSinkStart != nil && hSinkDone != nil && hTxStart != nil
              && hLatch! < hSinkStart! && hSinkStart! < hSinkDone! && hSinkDone! < hTxStart!,
              "host Space E-stop maintains local-first ordering before BLE relay")

        // 解除房主 BLE 背压并逐片投递给成员 A：
        // 正在进行中的 station 帧完成后，急停帧必须立刻抢占排队的全部 4 条批量帧率先到达成员 A！
        hostBLEDriver.setBackpressured(false, for: peerA)
        hostBLEDriver.setBackpressured(false, for: peerB)
        _ = hostBLE.onReadyToWrite(for: peerA, autoFlush: false, at: monoClock.now())
        _ = hostBLE.onReadyToWrite(for: peerB, autoFlush: false, at: monoClock.now())
        let memberAReceived = fabric.pumpHostToMemberCapturingFrames(peerOnHost: peerA)
        _ = fabric.pump()
        let firstEmergencyIdx = memberAReceived.firstIndex { if case .emergency = $0 { return true }; return false }
        let firstBulkIdx = memberAReceived.firstIndex {
            if case .ordinary(let m) = $0, m.kind == .diagnostic { return true }
            return false
        }
        check(firstEmergencyIdx != nil && firstBulkIdx != nil && firstEmergencyIdx! < firstBulkIdx!,
              "host Space E-stop preempts queued BLE bulk frames toward .unknown-presence member A (emIdx=\(String(describing: firstEmergencyIdx)), bulkIdx=\(String(describing: firstBulkIdx)))")
        check(hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched
              && memberA.readOnlySafetySnapshot().activeLatchOriginMemberID == 1
              && memberB.readOnlySafetySnapshot().activeLatchOriginMemberID == 1,
              "BOTH .unknown-presence BLE peers latch host Space E-stop")

        // 房主本机复位绝不能解锁成员 A/B
        check(host.resetLocalEstop() && !hostSink.estopLatched
              && memberASink.estopLatched && memberBSink.estopLatched,
              "host local reset never unlocks BLE-latched members")

        // Part C：BLE-only 下的 Return 本机失能不锁存急停、不广播全场急停
        check(memberA.resetLocalEstop() && memberB.resetLocalEstop(), "members reset before BLE Return check")
        check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready before BLE match")
        _ = fabric.pump()
        check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "host starts BLE match 1")
        _ = fabric.pump()
        check(memberA.readOnlySafetySnapshot().localMatchState == "running"
              && memberB.readOnlySafetySnapshot().localMatchState == "running",
              "both BLE members running match 1")

        let estopCountBeforeA = memberASink.emergencyCallCount
        let estopCountBeforeHost = hostSink.emergencyCallCount
        let estopCountBeforeB = memberBSink.emergencyCallCount
        memberA.triggerLocalReturnDisable(scope: .foreground)
        monoClock.advance(by: 0.15)
        host.poll()
        memberA.poll()
        memberB.poll()
        _ = fabric.pump()
        check(memberASink.disableCallCount == 1
              && memberASink.emergencyCallCount == estopCountBeforeA && !memberASink.estopLatched
              && memberA.readOnlySafetySnapshot().localMatchState == "aborted"
              && hostSink.emergencyCallCount == estopCountBeforeHost && !hostSink.estopLatched
              && memberBSink.emergencyCallCount == estopCountBeforeB && !memberBSink.estopLatched
              && host.readOnlySafetySnapshot().localMatchState == "running"
              && memberB.readOnlySafetySnapshot().localMatchState == "running",
              "BLE-only Return disable stops ONLY member A locally without latching or broadcasting E-stop")
    }
}

// MARK: - 4. BLE 适配器断电 / 撤权 / 断链不伤 TCP 且不伪造急停 + BLE-only 断链与未 poll 过期清 Ready（#611 / #583）

func roomV2RuntimeSessionBLEAdapterFaultAndStaleReadyTests() {
    // Part A：TCP + BLE 并联运行中，BLE 适配器 .poweredOff / .unauthorized / disableHostBLEBridge：
    //         仅标记 .bluetooth 为 .down，绝不伪造急停，TCP 比赛无缝继续，恢复 .poweredOn 后可重建 BLE 实例 2
    do {
        let hostSink = BLETestSafetySink()
        let memberASink = BLETestSafetySink()

        let host = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 731), safetySink: hostSink)
        let memberA = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 732), safetySink: memberASink)
        defer {
            memberA.stop()
            host.stop()
        }

        guard let hostInfo = try? host.createHost(displayName: "Fault Host", binding: .loopback, port: 0),
              let endpoint = hostInfo.endpoint else {
            check(false, "fault-isolation host created")
            return
        }
        let hostBLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        guard let hostBLE = try? host.enableHostBLEBridge(
            driver: hostBLEDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn)
        ) else {
            check(false, "fault-isolation host BLE enabled")
            return
        }

        let peerA = MatchRoomBluetoothPeerID(rawValue: 301)
        let memberDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        let handleBLEBox = BLETestHandleBox()
        let fabric = BLETestStarFabric(
            hostDriver: hostBLEDriver,
            hostBridgeProvider: { host.hostBLEBridge },
            now: { host.configuration.clock.now() }
        )
        fabric.registerMember(
            peerOnHost: peerA,
            driver: memberDriver,
            payloadLimit: 185,
            bridgeProvider: { handleBLEBox.handle.flatMap { memberA.memberBLEBridge(for: $0) } }
        )

        guard let joinA = try? memberA.joinMember(
            roomCode: hostInfo.roomCode,
            displayName: "Fault Member A",
            endpoint: endpoint,
            binding: .loopback,
            pathKind: .ethernet
        ), let ethHandle = joinA.initialPath else {
            check(false, "member A joined over TCP")
            return
        }
        check(bleTestWait(4) { memberA.localMemberID != nil }, "member A received JoinAccept")
        guard let idA = memberA.localMemberID else { return }

        guard let ble1 = try? memberA.connectMemberBLEPath(
            driver: memberDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, autoOpen: false)
        ) else {
            check(false, "member A connected BLE instance 1")
            return
        }
        handleBLEBox.handle = ble1
        let bridge1 = memberA.memberBLEBridge(for: ble1)!
        _ = try? hostBLE.onPeerConnected(peerA, mtuPayload: 185, at: host.configuration.clock.now())
        _ = try? bridge1.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 185, at: memberA.configuration.clock.now())
        check(bleTestWait(4, pump: {
            _ = fabric.pump()
            host.poll()
            memberA.poll()
        }) {
            let paths = host.pathSnapshots(for: idA)
            return paths.contains { $0.link.kind == .ethernet && $0.state == .available }
                && paths.contains { $0.link.kind == .bluetooth && $0.state == .available }
        }, "both TCP ethernet and BLE instance 1 available")

        check(host.assignStation(.red1, for: .host) && host.assignStation(.red2, for: idA), "stations assigned")
        check(bleTestWait(3, pump: { _ = fabric.pump() }) { memberA.localSnapshot?.station == .red2 }, "station synced")
        check(host.setReady(true) && memberA.setReady(true), "both Ready")
        check(bleTestWait(3, pump: { _ = fabric.pump() }) {
            Set(host.confirmedState?.readyMembers ?? []) == Set([.host, idA])
        }, "Ready confirmed")
        check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "match 1 started")
        check(bleTestWait(3, pump: { _ = fabric.pump() }) {
            memberA.readOnlySafetySnapshot().localMatchState == "running"
        }, "member A running match 1")

        // A1) 成员侧 BLE 适配器静默切 .poweredOff，由 memberA.poll() 自动检测并摘除 BLE，零急停、TCP 比赛持续！
        memberDriver.adapterState = .poweredOff
        hostBLE.onPeerDisconnected(peerA)
        memberA.poll() // 注意：即使未过 heartbeatInterval，poll() 也必须推进 BLE step() 立刻检出断电！
        host.poll()
        check(bleTestWait(3, pump: {
            host.poll()
            memberA.poll()
        }) {
            memberA.pathSnapshots(for: .host).contains { $0.link.kind == .bluetooth && $0.state == .down }
                && host.pathSnapshots(for: idA).contains { $0.link.kind == .bluetooth && $0.state == .down }
        }, "member BLE .poweredOff detected by poll() marks ONLY .bluetooth .down on both sides")
        check(memberA.readOnlySafetySnapshot().localMatchState == "running"
              && host.readOnlySafetySnapshot().localMatchState == "running"
              && memberASink.emergencyCallCount == 0 && hostSink.emergencyCallCount == 0
              && memberASink.disableCallCount == 0 && !memberASink.estopLatched && !hostSink.estopLatched,
              "BLE .poweredOff while TCP stays up forges ZERO E-stop and keeps match running cleanly")
        let afterOffView = memberA.snapshotView()
        let hostLinksFromA: [RoomViewLink] = afterOffView.members.first(where: { $0.memberID == MatchRoomMemberID.host.rawValue })?.roomLinks ?? []
        check(!afterOffView.stale
              && hostLinksFromA.contains { $0.kind == "ethernet" && $0.state == "available" }
              && hostLinksFromA.contains { $0.kind == "bluetooth" && $0.state == "down" },
              "P5 reflects ethernet available and bluetooth down with stale=false")

        // A2) 恢复成员侧 BLE 适配器 .poweredOn，丢弃旧句柄后重连 BLE 实例 2，随后再测试 .unauthorized 同样不伪造急停
        check(memberA.dropMemberBLEPath(ble1), "dropped dead BLE handle 1")
        memberDriver.adapterState = .poweredOn
        guard let ble2 = try? memberA.connectMemberBLEPath(
            driver: memberDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, autoOpen: false)
        ) else {
            check(false, "member A reconnected BLE instance 2 after adapter recovery")
            return
        }
        check(ble2.instanceID == 2, "recovered BLE path gets monotonic instanceID 2 (got \(ble2.instanceID))")
        handleBLEBox.handle = ble2
        let bridge2 = memberA.memberBLEBridge(for: ble2)!
        _ = try? hostBLE.onPeerConnected(peerA, mtuPayload: 185, at: host.configuration.clock.now())
        _ = try? bridge2.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 185, at: memberA.configuration.clock.now())
        check(bleTestWait(4, pump: {
            _ = fabric.pump()
            host.poll()
            memberA.poll()
        }) {
            host.pathSnapshots(for: idA).contains { $0.link.kind == .bluetooth && $0.link.instanceID >= 2 && $0.state == .available }
        }, "recovered BLE instance 2 becomes available alongside TCP ethernet")

        // 撤权（.unauthorized）同样绝不伪造急停也不中断 TCP
        memberDriver.adapterState = .unauthorized
        bridge2.onAdapterStateChanged(.unauthorized)
        hostBLE.onPeerDisconnected(peerA)
        check(memberA.readOnlySafetySnapshot().localMatchState == "running"
              && memberASink.emergencyCallCount == 0 && hostSink.emergencyCallCount == 0
              && memberA.pathSnapshots(for: .host).contains { $0.link.kind == .ethernet && $0.state == .available },
              "BLE .unauthorized never forges E-stop or disrupts healthy TCP")

        // 房主调用 disableHostBLEBridge 也不伤 TCP
        host.disableHostBLEBridge()
        check(host.hostBLEBridge == nil && hostBLE.isStopped
              && host.readOnlySafetySnapshot().localMatchState == "running"
              && memberA.readOnlySafetySnapshot().localMatchState == "running",
              "disableHostBLEBridge cleanly tears down BLE while preserving live TCP match")

        // 最后断开 TCP 验证普通清理
        check(memberA.dropMemberPath(ethHandle), "dropped final TCP path cleanly")
        memberA.stop()
        host.stop()
        check(bleTestWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle },
              "adapter fault test released all resources")
    }

    // Part B：BLE-only 链路断开（全链丢失）与未 poll 单调钟过期（#611）+ 墙钟分离（#583）
    do {
        let monoClock = BLETestClock(start: 400.0)
        let wallClock = BLETestWallClock(start: 1_767_232_000.0)
        let hostSink = BLETestSafetySink()
        let memberSink = BLETestSafetySink()

        let host = RoomV2RuntimeSession(
            configuration: bleTestSessionConfig(seed: 741, clock: monoClock, wallClockNow: { wallClock.now() }),
            safetySink: hostSink
        )
        let member = RoomV2RuntimeSession(
            configuration: bleTestSessionConfig(seed: 742, clock: monoClock, wallClockNow: { wallClock.now() }),
            safetySink: memberSink
        )
        defer {
            member.stop()
            host.stop()
        }

        guard let hostInfo = try? host.createHost(displayName: "Stale BLE Host", startTransport: false) else {
            check(false, "stale BLE host created")
            return
        }
        let hostDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        let memberDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
        _ = try! host.enableHostBLEBridge(
            driver: hostDriver,
            config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn)
        )
        let memberBridge = try! MatchRoomMultilinkBLEBridge(
            driver: memberDriver,
            gate: .experimentalBridgeOptIn,
            clock: monoClock
        )
        let peerA = MatchRoomBluetoothPeerID(rawValue: 401)
        let fabric = BLETestStarFabric(
            hostDriver: hostDriver,
            hostBridgeProvider: { host.hostBLEBridge },
            now: { monoClock.now() }
        )
        fabric.registerMember(peerOnHost: peerA, driver: memberDriver, payloadLimit: 185, bridgeProvider: { memberBridge })

        check((try? member.joinMember(roomCode: hostInfo.roomCode, displayName: "Stale BLE Member", endpoint: nil)) != nil,
              "BLE-only member created")
        guard let bleHandle = try? member.connectMemberBLEPath(bridge: memberBridge) else {
            check(false, "BLE-only member connected")
            return
        }
        _ = fabric.pump()
        guard let idA = member.localMemberID else {
            check(false, "BLE-only member joined")
            return
        }
        check(host.assignStation(.red1, for: .host) && host.assignStation(.red2, for: idA), "stations assigned over BLE")
        _ = fabric.pump()
        check(host.setReady(true) && member.setReady(true), "both Ready over BLE")
        for _ in 0..<2 {
            monoClock.advance(by: 0.15)
            host.poll()
            member.poll()
            _ = fabric.pump()
        }

        let freshProj = member.snapshotProjection()
        check(freshProj.hostFresh && !freshProj.view.stale
              && freshProj.view.updatedAtMs == "1767232000000"
              && freshProj.view.members.allSatisfy(\.ready),
              "BLE-only fresh projection reports wallClock updatedAtMs and Ready=true")

        // 墙钟倒退或 NaN 绝不影响 BLE 单调在线性，绝不泄露单调钟（#583）
        wallClock.set(1_767_200_000.0)
        let backProj = member.snapshotProjection()
        check(backProj.hostFresh && !backProj.view.stale && backProj.view.updatedAtMs == "1767200000000",
              "wall-clock backward jump does not break BLE monotonic liveness (#583)")
        wallClock.set(.nan)
        let nanProj = member.snapshotProjection()
        check(nanProj.hostFresh && !nanProj.view.stale && nanProj.view.updatedAtMs == nil
              && nanProj.diagnostics.contains(.wallClockUnavailable),
              "NaN wall clock yields nil updatedAtMs without leaking monotonic clock (#583)")

        // 未调用 poll 推进单调钟超过 peerTimeout：只读投影立刻清除展示 Ready 且零修改底层状态（#611）
        wallClock.set(1_767_232_100.0)
        monoClock.advance(by: 5.0)
        check(member.localSnapshot?.isReady == true && member.confirmedState?.readyMembers.count == 2,
              "underlying BLE member Ready state is still intact prior to read-only projection")
        let unpolledStale = member.snapshotProjection()
        check(!unpolledStale.hostFresh && unpolledStale.view.stale
              && unpolledStale.view.updatedAtMs == "1767232100000"
              && unpolledStale.view.members.allSatisfy { !$0.ready },
              "unpolled BLE-only stale projection clears displayed Ready for all members (#611)")
        check(member.localSnapshot?.isReady == true && member.confirmedState?.readyMembers.count == 2,
              "read-only BLE projection never mutates underlying localSnapshot or confirmedState (#611)")

        // 真实断开 BLE-only 链路：诚实离线 + 清除展示 Ready + 零伪造急停
        check(member.dropMemberBLEPath(bleHandle), "dropped BLE-only link")
        host.hostBLEBridge?.onPeerDisconnected(peerA)
        host.poll(force: true)
        member.poll(force: true)
        let droppedMemberProj = member.snapshotProjection()
        let droppedHostProj = host.snapshotProjection()
        check(!droppedMemberProj.hostFresh && droppedMemberProj.view.stale
              && droppedMemberProj.view.members.allSatisfy { !$0.ready }
              && memberSink.emergencyCallCount == 0
              && member.readOnlySafetySnapshot().localEmergencyState == "notLatched",
              "BLE-only link drop produces honest stale/cleared-Ready view and ZERO forged E-stop")
        check(droppedHostProj.view.members.first(where: { $0.memberID == idA.rawValue })?.presence.state == "offline"
              && droppedHostProj.view.members.first(where: { $0.memberID == idA.rawValue })?.ready == false,
              "host honestly projects disconnected BLE-only peer as .offline and not Ready")
    }
}

// MARK: - 5. 三链路混合会话 P7 证据自动采集、导出与 room_p7.py validate 校验

func roomV2RuntimeSessionBLEHybridP7ExportAndValidateTests() {
    let runID = "v2-runtime-ble-hybrid-p7-01"
    let appVersion = "0.2.1-v2ble"
    let commitSHA = "b1e0cafe1234b1e0cafe1234b1e0cafe1234b1e0"
    let stamp = "2026-01-01T00:00:00Z"
    let platform = RoomP7PlatformInfo.current()

    func makeMeta(label: String, role: RoomP7DeviceRole, memberID: Int) -> RoomP7DeviceMetadata {
        RoomP7DeviceMetadata(
            testRunID: runID,
            label: label,
            kind: .ds,
            role: role,
            memberID: memberID,
            platform: platform,
            app: RoomP7AppBuildInfo(version: appVersion, commitSHA: commitSHA),
            bluetoothRole: role == .host ? .peripheral : .central,
            interfaces: RoomP7Interfaces(ethernet: true, wifi: true, bluetooth: true),
            clock: RoomP7ClockInfo(
                domain: RoomP7Format.defaultClockDomain,
                probeDomain: RoomP7Format.defaultClockDomain,
                pausesDuringSleep: true
            ),
            synthetic: true,
            capturedAt: stamp
        )
    }

    guard let expHost = try? RoomP7EvidenceExporter(device: makeMeta(label: "D1", role: .host, memberID: 1)),
          let expA = try? RoomP7EvidenceExporter(device: makeMeta(label: "D2", role: .member, memberID: 2)),
          let expB = try? RoomP7EvidenceExporter(device: makeMeta(label: "D3", role: .member, memberID: 3)) else {
        check(false, "P7 exporters initialized for hybrid 3-link session")
        return
    }

    // B01 = P7 矩阵中的「三路：以太网 + Wi-Fi + 蓝牙」场景
    _ = expHost.beginScenario("B01", instance: 1)
    _ = expA.beginScenario("B01", instance: 1)
    _ = expB.beginScenario("B01", instance: 1)

    let hostSink = BLETestSafetySink()
    let sinkA = BLETestSafetySink()
    let sinkB = BLETestSafetySink()

    let host = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 751), safetySink: hostSink, p7Exporter: expHost)
    let memberA = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 752), safetySink: sinkA, p7Exporter: expA)
    let memberB = RoomV2RuntimeSession(configuration: bleTestSessionConfig(seed: 753), safetySink: sinkB, p7Exporter: expB)

    let classifier = BLETestPathClassifier([.ethernet, .wifi, .ethernet])
    guard let hostInfo = try? host.createHost(
        displayName: "P7 Hybrid Host",
        binding: .loopback,
        port: 0,
        pathClassifier: classifier.classify
    ), let endpoint = hostInfo.endpoint else {
        check(false, "P7 hybrid host created")
        host.stop()
        return
    }

    let hostBLEDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
    guard let hostBLE = try? host.enableHostBLEBridge(
        driver: hostBLEDriver,
        config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, startAdvertising: true)
    ) else {
        check(false, "P7 hybrid host enabled BLE bridge")
        host.stop()
        return
    }

    let peerA = MatchRoomBluetoothPeerID(rawValue: 501)
    let peerB = MatchRoomBluetoothPeerID(rawValue: 502)
    let memberADriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
    let memberBDriver = BLETestLinkDriver(topology: .hostPeripheral, defaultPayloadLimit: 185)
    let handleABLEBox = BLETestHandleBox()
    let handleBBLEBox = BLETestHandleBox()

    let fabric = BLETestStarFabric(
        hostDriver: hostBLEDriver,
        hostBridgeProvider: { host.hostBLEBridge },
        now: { host.configuration.clock.now() }
    )
    fabric.registerMember(
        peerOnHost: peerA,
        driver: memberADriver,
        payloadLimit: 185,
        bridgeProvider: { handleABLEBox.handle.flatMap { memberA.memberBLEBridge(for: $0) } }
    )
    fabric.registerMember(
        peerOnHost: peerB,
        driver: memberBDriver,
        payloadLimit: 185,
        bridgeProvider: { handleBBLEBox.handle.flatMap { memberB.memberBLEBridge(for: $0) } }
    )

    guard let joinA = try? memberA.joinMember(
        roomCode: hostInfo.roomCode,
        displayName: "P7 Hybrid Member A",
        endpoint: endpoint,
        binding: .loopback,
        pathKind: .ethernet
    ), let ethA = joinA.initialPath else {
        check(false, "P7 member A ethernet joined")
        memberA.stop(); host.stop()
        return
    }
    check(bleTestWait(4) {
        guard let idA = memberA.localMemberID else { return false }
        return host.pathSnapshots(for: idA).contains { $0.link.kind == .ethernet && $0.state == .available }
    }, "P7 member A ethernet available")

    guard let wifiA = try? memberA.connectMemberPath(endpoint: endpoint, binding: .loopback, kind: .wifi),
          let idA = memberA.localMemberID else {
        check(false, "P7 member A wifi attached")
        memberA.stop(); host.stop()
        return
    }
    check(bleTestWait(4) {
        host.pathSnapshots(for: idA).contains { $0.link.kind == .wifi && $0.state == .available }
    }, "P7 member A wifi available")

    guard let bleA = try? memberA.connectMemberBLEPath(
        driver: memberADriver,
        config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, autoOpen: false)
    ) else {
        check(false, "P7 member A BLE attached")
        memberA.stop(); host.stop()
        return
    }
    handleABLEBox.handle = bleA
    let bridgeA = memberA.memberBLEBridge(for: bleA)!
    _ = try? hostBLE.onPeerConnected(peerA, mtuPayload: 185, at: host.configuration.clock.now())
    _ = try? bridgeA.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 185, at: memberA.configuration.clock.now())
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberA.poll()
    }) {
        host.pathSnapshots(for: idA).contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "P7 member A bluetooth path available")

    check((try? memberB.joinMember(
        roomCode: hostInfo.roomCode,
        displayName: "P7 Hybrid Member B",
        endpoint: endpoint,
        binding: .loopback,
        pathKind: .ethernet
    )) != nil && bleTestWait(4) { memberB.localMemberID != nil },
          "P7 member B ethernet joined")
    guard let idB = memberB.localMemberID else {
        memberB.stop(); memberA.stop(); host.stop()
        return
    }
    guard let bleB = try? memberB.connectMemberBLEPath(
        driver: memberBDriver,
        config: RoomV2BLEBridgeConfiguration(gate: .experimentalBridgeOptIn, autoOpen: false)
    ) else {
        check(false, "P7 member B BLE attached")
        memberB.stop(); memberA.stop(); host.stop()
        return
    }
    handleBBLEBox.handle = bleB
    let bridgeB = memberB.memberBLEBridge(for: bleB)!
    _ = try? hostBLE.onPeerConnected(peerB, mtuPayload: 185, at: host.configuration.clock.now())
    _ = try? bridgeB.onPeerConnected(MatchRoomBluetoothPeerID(rawValue: 1), mtuPayload: 185, at: memberB.configuration.clock.now())
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberB.poll()
    }) {
        host.pathSnapshots(for: idB).contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "P7 member B bluetooth path available")

    // 站位 -> Ready -> 开赛 -> 断成员 A 双 TCP -> 纯 BLE 心跳 -> 成员 B Return -> 成员 A 纯 BLE Space 急停 -> 本机复位
    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "P7 hybrid stations assigned")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1
    }, "P7 hybrid stations synced")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "P7 hybrid Ready set")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        Set(host.confirmedState?.readyMembers ?? []) == Set([.host, idA, idB])
    }, "P7 hybrid Ready confirmed")
    check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "P7 hybrid match started")
    check(bleTestWait(3, pump: { _ = fabric.pump() }) {
        memberA.readOnlySafetySnapshot().localMatchState == "running"
            && memberB.readOnlySafetySnapshot().localMatchState == "running"
    }, "P7 hybrid match running")

    check(memberA.dropMemberPath(ethA) && memberA.dropMemberPath(wifiA), "P7 dropped both TCP paths on D2")
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.poll()
        memberA.poll()
    }) {
        let paths = host.pathSnapshots(for: idA)
        return paths.contains { $0.link.kind == .ethernet && $0.state == .down }
            && paths.contains { $0.link.kind == .wifi && $0.state == .down }
            && paths.contains { $0.link.kind == .bluetooth && $0.state == .available }
    }, "P7 D2 transitioned to BLE-only")

    for _ in 0..<3 {
        host.poll(force: true)
        memberA.poll(force: true)
        memberB.poll(force: true)
        _ = fabric.pump()
        Thread.sleep(forTimeInterval: 0.06)
    }

    memberB.triggerLocalReturnDisable(scope: .foreground)
    _ = memberA.triggerLocalSpaceEstop(scope: .global)
    memberA.flushSafetyQueuesForTest()
    check(bleTestWait(4, pump: {
        _ = fabric.pump()
        host.flushSafetyQueuesForTest()
    }) {
        hostSink.estopLatched && sinkA.estopLatched && sinkB.estopLatched
    }, "P7 hybrid Space E-stop over BLE-only latched all 3 nodes")
    check(memberA.resetLocalEstop(), "P7 hybrid manual local reset recorded")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(bleTestWait(4) {
        host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle
            && hostBLE.isStopped && bridgeA.isStopped && bridgeB.isStopped
    }, "P7 hybrid session released all TCP and BLE resources")

    _ = expHost.endScenario("B01", instance: 1)
    _ = expA.endScenario("B01", instance: 1)
    _ = expB.endScenario("B01", instance: 1)

    let fm = FileManager.default
    let workRoot = fm.temporaryDirectory.appendingPathComponent("v2-runtime-ble-p7-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? fm.removeItem(at: workRoot) }
    try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

    let exportsDir = workRoot.appendingPathComponent("exports", isDirectory: true)
    let dirD1 = exportsDir.appendingPathComponent("D1", isDirectory: true)
    let dirD2 = exportsDir.appendingPathComponent("D2", isDirectory: true)
    let dirD3 = exportsDir.appendingPathComponent("D3", isDirectory: true)

    guard let res1 = try? host.exportP7Bundle(to: dirD1, overwrite: false, writtenAt: stamp),
          let res2 = try? memberA.exportP7Bundle(to: dirD2, overwrite: false, writtenAt: stamp),
          let res3 = try? memberB.exportP7Bundle(to: dirD3, overwrite: false, writtenAt: stamp) else {
        check(false, "exportP7Bundle succeeded for all 3 hybrid nodes")
        return
    }
    check(res1.lineCount > 0 && res2.lineCount > 0 && res3.lineCount > 0
          && !res1.truncated && !res2.truncated && !res3.truncated
          && res1.clockAnomalies == 0 && res2.clockAnomalies == 0 && res3.clockAnomalies == 0,
          "hybrid P7 exports are non-empty, untruncated, and have 0 clock anomalies")

    for (label, dir) in [("D1", dirD1), ("D2", dirD2), ("D3", dirD3)] {
        let verify = RoomP7EvidenceExporter.verifyExportDirectory(dir, expectedTestRunID: runID, expectedLabel: label)
        check(verify.isValid, "offline verifyExportDirectory passed for hybrid \(label) (problems=\(verify.problems))")
    }

    if let d1Text = try? String(contentsOf: dirD1.appendingPathComponent("events.jsonl"), encoding: .utf8),
       let d2Text = try? String(contentsOf: dirD2.appendingPathComponent("events.jsonl"), encoding: .utf8) {
        let d1Lines = d1Text.split(whereSeparator: \.isNewline).map(String.init)
        let d2Lines = d2Text.split(whereSeparator: \.isNewline).map(String.init)
        let combined = d1Lines + d2Lines

        check(combined.contains { $0.contains("\"type\":\"iface\"") && $0.contains("\"kind\":\"bluetooth\"") },
              "hybrid P7 events record bluetooth iface availability")
        check(combined.contains { $0.contains("\"type\":\"link\"") && $0.contains("\"kind\":\"bluetooth\"") && $0.contains("\"state\":\"available\"") },
              "hybrid P7 events record bluetooth link becoming available")
        check(d2Lines.contains { $0.contains("\"kind\":\"emergency\"") && $0.contains("\"dir\":\"tx\"") && $0.contains("\"links\":[\"bluetooth\"]") },
              "D2 P7 events record emergency TX over BLE-only surviving link")
        check(d1Lines.contains { $0.contains("\"kind\":\"emergency\"") && $0.contains("\"dir\":\"rx\"") && $0.contains("\"link\":\"bluetooth\"") },
              "D1 P7 events record emergency RX arriving via bluetooth link")

        let spaceKeyIdx = d2Lines.firstIndex { $0.contains("\"type\":\"key\"") && $0.contains("\"key\":\"space\"") }
        let localLatchIdx = d2Lines.firstIndex { $0.contains("\"type\":\"latch\"") && $0.contains("\"latched\":true") && $0.contains("\"source\":\"localKey\"") }
        let estopSafetyIdx = d2Lines.firstIndex { $0.contains("\"type\":\"safety\"") && $0.contains("\"output\":\"estop\"") }
        let emergencyTxIdx = d2Lines.firstIndex { $0.contains("\"kind\":\"emergency\"") && $0.contains("\"dir\":\"tx\"") }
        check(spaceKeyIdx != nil && localLatchIdx != nil && estopSafetyIdx != nil && emergencyTxIdx != nil
              && spaceKeyIdx! < localLatchIdx! && localLatchIdx! < estopSafetyIdx! && estopSafetyIdx! < emergencyTxIdx!,
              "D2 hybrid P7 events preserve causal local-first order: key(space) < latch < safety(estop) < msg(tx,emergency)")
    } else {
        check(false, "hybrid exported events.jsonl readable")
    }

    let scriptURL = dsTestsRepoRoot().appendingPathComponent("scripts/room-p7/room_p7.py")
    guard FileManager.default.fileExists(atPath: scriptURL.path) else {
        check(false, "scripts/room-p7/room_p7.py exists")
        return
    }
    guard let python = bleTestFindPython39() else {
        check(true, "python3 >= 3.9 unavailable; offline Swift P7 verification passed")
        return
    }

    let bundleDir = workRoot.appendingPathComponent("bundle", isDirectory: true)
    let devicesSpecURL = workRoot.appendingPathComponent("six-devices.json")
    let distJSON = platform.distribution.map { "\"\($0)\"" } ?? "null"
    let specDevices = (1...6).map { idx in
        "{\"label\":\"D\(idx)\",\"platform\":{\"family\":\"\(platform.family.rawValue)\",\"version\":\"\(platform.version)\",\"distribution\":\(distJSON)}}"
    }.joined(separator: ",")
    let specJSON = "{\"bluetoothDirection\":\"A\",\"devices\":[\(specDevices)]}\n"
    do {
        try Data(specJSON.utf8).write(to: devicesSpecURL)
    } catch {
        check(false, "write six-devices.json failed: \(error)")
        return
    }

    let planRes = bleTestRunPython(executable: python, arguments: [
        scriptURL.path, "plan",
        "--out", bundleDir.path,
        "--run-id", runID,
        "--app-version", appVersion,
        "--commit-sha", commitSHA,
        "--scenarios", "B01",
        "--devices", devicesSpecURL.path,
        "--synthetic",
    ])
    check(planRes.exitCode == 0, "room_p7.py plan B01 succeeded (exit \(planRes.exitCode)): \(planRes.output)")

    let validateRes = bleTestRunPython(executable: python, arguments: [
        scriptURL.path, "validate", bundleDir.path,
        "--device", "D1=\(dirD1.path)",
        "--device", "D2=\(dirD2.path)",
        "--device", "D3=\(dirD3.path)",
    ])
    check(validateRes.exitCode == 0,
          "room_p7.py validate passed on hybrid 3-link BLE+TCP P7 exports (exit \(validateRes.exitCode)): \(validateRes.output)")
}

func runAllRoomV2RuntimeSessionBLETests() {
    runTest("roomV2RuntimeSessionBLEGateAndLockOrder", roomV2RuntimeSessionBLEGateAndLockOrderTests)
    runTest("roomV2RuntimeSessionBLEThreeLinkHybridFailover", roomV2RuntimeSessionBLEThreeLinkHybridFailoverTests)
    runTest("roomV2RuntimeSessionBLESpaceEstopPreemptionAndIssue688", roomV2RuntimeSessionBLESpaceEstopPreemptionAndIssue688Tests)
    runTest("roomV2RuntimeSessionBLEAdapterFaultAndStaleReady", roomV2RuntimeSessionBLEAdapterFaultAndStaleReadyTests)
    runTest("roomV2RuntimeSessionBLEHybridP7ExportAndValidate", roomV2RuntimeSessionBLEHybridP7ExportAndValidateTests)
}
