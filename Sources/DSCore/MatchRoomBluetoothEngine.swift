import Foundation

// MARK: - 联机练习房间 Stage P0 纯 Swift 蓝牙承载原型引擎与内存 BLE 仿真（ADR-0030）
//
// 职责：
//   - 基于抽象 BLE 驱动协议承载 ADR-0017 的 MatchRoomHost / MatchRoomClient，无缝支持方向 A（房主 = Peripheral）
//     与方向 B（房主 = Central）两种物理角色拓扑；
//   - 每条对端连接各自持有独立的 BT-SAR 分片器、重组器与有界出站队列，逐片遵守 OS 反压；
//   - 严格单播隔离（audience == .sender 绝不降级广播，目标离线丢弃并记 .unicastUndeliverable）；
//   - 全工况 fail-closed：无线硬断链、蓝牙关闭、授权撤销、房主失联、重连超 30s 与慢对端溢出均立即产出
//     .disableAndAbort，且安全事件严格先于蓝牙写 / 断链回调交付。
//
// 安全边界：仅 import Foundation，零平台框架、零线程、零套接字、绝不触碰任何机器人控制或安全门符号。

/// 抽象对端句柄（替代 IPv4 地址，永不伪装成 IP 字面量）。
public struct MatchRoomBluetoothPeerID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public static func < (lhs: MatchRoomBluetoothPeerID, rhs: MatchRoomBluetoothPeerID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { "ble-peer#\(rawValue)" }
}

/// 跨平台蓝牙适配器与授权状态。
public enum MatchRoomBluetoothAdapterState: Sendable, Hashable {
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
}

/// 平台扫描停止原因（适配器仍处于 poweredOn，但扫描已不再进行且不会自动重启，#603）。
public enum MatchRoomBluetoothScanStopReason: Sendable, Hashable, CustomStringConvertible {
    case restartBudgetExhausted
    case abnormalStop

    public var description: String {
        switch self {
        case .restartBudgetExhausted: return "restartBudgetExhausted"
        case .abnormalStop: return "abnormalStop"
        }
    }
}

/// 异步广播失败原因（startAdvertising 已受理返回 true 后，建树或启动广播失败，#593）。
public enum MatchRoomBluetoothAdvertisingFailReason: Sendable, Hashable, CustomStringConvertible {
    case gattSetupFailed
    case startAdvertisingFailed

    public var description: String {
        switch self {
        case .gattSetupFailed: return "gattSetupFailed"
        case .startAdvertisingFailed: return "startAdvertisingFailed"
        }
    }
}

public enum MatchRoomBluetoothError: Error, Sendable, Hashable, CustomStringConvertible {
    case bluetoothPoweredOff
    case bluetoothUnauthorized
    case bluetoothUnsupported
    case invalidLimits
    case invalidName
    case advertisingFailed
    case scanningFailed
    case linkOpenFailed
    case targetPeerMissing
    case alreadyActive

    public var description: String {
        switch self {
        case .bluetoothPoweredOff: return "bluetooth adapter is powered off"
        case .bluetoothUnauthorized: return "bluetooth permission unauthorized"
        case .bluetoothUnsupported: return "bluetooth low energy unsupported"
        case .invalidLimits: return "invalid bluetooth transport limits"
        case .invalidName: return "invalid display name"
        case .advertisingFailed: return "failed to start BLE advertising"
        case .scanningFailed: return "failed to start BLE scanning"
        case .linkOpenFailed: return "failed to open BLE link"
        case .targetPeerMissing: return "no discovered BLE host peer for room code"
        case .alreadyActive: return "bluetooth session already active"
        }
    }
}

/// BLE 传输层收紧护栏（ADR-0030 §4、§8）。
public struct MatchRoomBluetoothLimits: Sendable, Hashable {
    public var maxConnections: Int = 6
    public var maxHandshaking: Int = 4
    /// 握手并发槽位占满时的有界待握手队列容量（方向 B 待建链发现、方向 A 待接纳订阅者共用，#602）。
    public var maxPendingHandshakes: Int = 16
    public var handshakeTimeout: TimeInterval = 6
    public var reassemblyTimeout: TimeInterval = MatchRoomBluetoothSAR.defaultReassemblyTimeout
    public var sendQueueFrames: Int = 64
    public var sendQueueBytes: Int = 32_768
    public var sendStallTimeout: TimeInterval = 2

    public init() {}

    public var isValid: Bool {
        maxConnections >= MatchRoomProtocol.maxMembers
            && maxHandshaking > 0 && maxHandshaking <= maxConnections
            && maxPendingHandshakes >= maxHandshaking && maxPendingHandshakes <= 1024
            && handshakeTimeout.isFinite && handshakeTimeout > 0
            && reassemblyTimeout.isFinite && reassemblyTimeout > 0
            && sendQueueFrames > 0 && sendQueueBytes >= MatchRoomProtocol.maxFrameSize
            && sendStallTimeout.isFinite && sendStallTimeout > 0
    }
}

/// 单个 BT-SAR 分片提交给 BLE 驱动的结果。
public enum MatchRoomBluetoothWriteResult: Sendable, Hashable {
    /// 已接收并送入底层发送路径。
    case accepted
    /// 本机 BLE 发送缓冲已满，需等待对端写就绪回调后再续传。
    case backpressured
    /// 目标链路已不可用或已断开。
    case unavailable
}

/// 房主侧摘除 / 断开一条对端链路的原因。
public enum MatchRoomBluetoothPeerDropReason: Sendable, Hashable {
    case peerDisconnected
    case adapterUnavailable(MatchRoomBluetoothAdapterState)
    case connectionLimit
    case handshakingLimit
    case handshakeTimedOut
    case sarError(MatchRoomBluetoothSARError)
    case frameRejected(MatchRoomDecodeError)
    case eventFromPeer
    case sendQueueOverflow
    case sendStalled
    case writeUnavailable
    case superseded
    case memberRemoved
    case roomClosed
}

/// 成员侧断开与房主链路的原因。
public enum MatchRoomBluetoothClientDropReason: Sendable, Hashable {
    case explicitDisconnect
    case peerDisconnected
    case adapterUnavailable(MatchRoomBluetoothAdapterState)
    case sarError(MatchRoomBluetoothSARError)
    case frameRejected(MatchRoomDecodeError)
    case commandFromHost
    case sendQueueOverflow
    case sendStalled
    case writeUnavailable
    case hostSilent
    case notNeeded
}

/// 蓝牙原型引擎的观测事件（日志、诊断与回归测试断言用）。
public enum MatchRoomBluetoothEngineEvent: Sendable, Hashable {
    case advertisingStarted(MatchRoomBluetoothUUID)
    case advertisingStopped
    /// 平台异步广播失败（区别于上层主动停播的 `.advertisingStopped`），`advertisedUUID` 已被清除。
    case advertisingFailed(MatchRoomBluetoothAdvertisingFailReason)
    case scanningStarted(MatchRoomBluetoothUUID)
    case scanningStopped
    /// 平台在适配器仍供电时停止扫描且放弃自动重启（区别于上层主动停扫的 `.scanningStopped`）。
    case platformScanningStopped(MatchRoomBluetoothScanStopReason)
    case peerDiscovered(MatchRoomBluetoothPeerID, MatchRoomBluetoothMeta)
    case peerConnected(MatchRoomBluetoothPeerID)
    /// 握手并发已满，对端已排入有界待握手队列等待槽位（区别于安全违规的软件拉黑，#602）。
    case peerQueuedForHandshake(MatchRoomBluetoothPeerID)
    case peerDropped(MatchRoomBluetoothPeerID, MatchRoomBluetoothPeerDropReason)
    /// 平台无法物理强踢单个 Central（例如 macOS / Windows 方向 A Peripheral）时，软件层已撤销并隔离该对端。
    case peerRevokedInSoftware(MatchRoomBluetoothPeerID)
    /// 只回给当事人的单播事件无法投递（目标对端已离线或已撤销）：直接丢弃，绝不改走广播。
    case unicastUndeliverable
    case linkUp(MatchRoomBluetoothPeerID)
    case linkDown(MatchRoomBluetoothClientDropReason)
    case adapterStateChanged(MatchRoomBluetoothAdapterState)
}

/// 6 码蓝牙发现命中结果：只含定位句柄与公开元数据，绝不含重连凭证与房间标识。
public struct MatchRoomBluetoothDiscoveryHit: Sendable, Hashable {
    public let peerID: MatchRoomBluetoothPeerID
    public let roomCode: MatchRoomCode
    public let meta: MatchRoomBluetoothMeta
    public let discoveredAt: TimeInterval

    public init(peerID: MatchRoomBluetoothPeerID, roomCode: MatchRoomCode,
                meta: MatchRoomBluetoothMeta, discoveredAt: TimeInterval) {
        self.peerID = peerID
        self.roomCode = roomCode
        self.meta = meta
        self.discoveredAt = discoveredAt
    }
}

/// 抽象 BLE 平台驱动协议：Stage P0 由内存总线实现，未来 Stage P1/P2 由 Rust 蓝牙 crate 经 C ABI 实现。
public protocol MatchRoomBluetoothDriver: AnyObject {
    var adapterState: MatchRoomBluetoothAdapterState { get }
    var topology: MatchRoomBluetoothTopology { get }
    /// 是否支持物理单向断开单个对端（方向 B 为 true；方向 A 在 macOS / Windows Peripheral 上可为 false）。
    var canActivelyDisconnectPeer: Bool { get }

    func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool
    func stopAdvertising()
    func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool
    func stopScanning()
    func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool
    func closeLink(_ peer: MatchRoomBluetoothPeerID)
    /// 单对端严格单播写一个 BT-SAR 分片。
    func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult
    func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU
}

// MARK: - 每对端独立有界出站队列（带 BT-SAR 分片与 OS 反压）

struct MatchRoomBluetoothPeerOutbox: Sendable {
    private struct QueuedFrame: Sendable {
        let data: Data
        let enqueuedAt: TimeInterval
    }

    enum EnqueueResult: Sendable, Hashable {
        case enqueued
        case overflow
    }

    enum FlushResult: Sendable, Hashable {
        case drained
        case pausedByBackpressure
        case stalled
        case unavailable
        case sarFailure(MatchRoomBluetoothSARError)
    }

    private let maxFrames: Int
    private let maxBytes: Int
    private let stallTimeout: TimeInterval

    private var fragmenter = MatchRoomBluetoothFragmenter()
    private var pendingFrames: [QueuedFrame] = []
    private var queuedByteCount = 0
    private var inFlightFragments: [Data] = []
    private var nextFragmentIndex = 0
    private var inFlightEnqueuedAt: TimeInterval?
    private var inFlightFrameBytes = 0
    private var waitingWriteReady = false

    init(limits: MatchRoomBluetoothLimits) {
        self.maxFrames = limits.sendQueueFrames
        self.maxBytes = limits.sendQueueBytes
        self.stallTimeout = limits.sendStallTimeout
    }

    var isEmpty: Bool {
        pendingFrames.isEmpty && inFlightFragments.isEmpty
    }

    var isBackpressured: Bool { waitingWriteReady }

    var queuedFrameCount: Int {
        pendingFrames.count + (inFlightFragments.isEmpty ? 0 : 1)
    }

    var totalQueuedBytes: Int {
        queuedByteCount + inFlightFrameBytes
    }

    var oldestEnqueuedAt: TimeInterval? {
        inFlightEnqueuedAt ?? pendingFrames.first?.enqueuedAt
    }

    func isStalled(at now: TimeInterval) -> Bool {
        guard let oldest = oldestEnqueuedAt, now.isFinite else { return false }
        return now - oldest >= stallTimeout
    }

    mutating func enqueue(_ frame: Data, at now: TimeInterval) -> EnqueueResult {
        if queuedFrameCount + 1 > maxFrames || totalQueuedBytes + frame.count > maxBytes {
            return .overflow
        }
        pendingFrames.append(QueuedFrame(data: frame, enqueuedAt: now.isFinite ? now : 0))
        queuedByteCount += frame.count
        return .enqueued
    }

    mutating func markWriteReady() {
        waitingWriteReady = false
    }

    mutating func clear() {
        pendingFrames.removeAll()
        queuedByteCount = 0
        inFlightFragments.removeAll()
        nextFragmentIndex = 0
        inFlightEnqueuedAt = nil
        inFlightFrameBytes = 0
        waitingWriteReady = false
    }

    mutating func flush(to peer: MatchRoomBluetoothPeerID,
                        via driver: any MatchRoomBluetoothDriver,
                        at now: TimeInterval) -> FlushResult {
        if isStalled(at: now) { return .stalled }
        if waitingWriteReady { return .pausedByBackpressure }

        while true {
            if isStalled(at: now) { return .stalled }
            if inFlightFragments.isEmpty {
                guard !pendingFrames.isEmpty else { return .drained }
                let next = pendingFrames.removeFirst()
                queuedByteCount -= next.data.count
                let mtu = driver.negotiatedMTU(for: peer)
                switch fragmenter.fragment(next.data, mtu: mtu) {
                case .success(let frags):
                    inFlightFragments = frags
                    nextFragmentIndex = 0
                    inFlightEnqueuedAt = next.enqueuedAt
                    inFlightFrameBytes = next.data.count
                case .failure(let error):
                    return .sarFailure(error)
                }
            }

            while nextFragmentIndex < inFlightFragments.count {
                let fragment = inFlightFragments[nextFragmentIndex]
                switch driver.writeFragment(fragment, to: peer) {
                case .accepted:
                    nextFragmentIndex += 1
                case .backpressured:
                    waitingWriteReady = true
                    return .pausedByBackpressure
                case .unavailable:
                    return .unavailable
                }
            }

            inFlightFragments.removeAll(keepingCapacity: true)
            nextFragmentIndex = 0
            inFlightEnqueuedAt = nil
            inFlightFrameBytes = 0
        }
    }
}

private func adapterError(for state: MatchRoomBluetoothAdapterState) -> MatchRoomBluetoothError? {
    switch state {
    case .poweredOn: return nil
    case .poweredOff: return .bluetoothPoweredOff
    case .unauthorized: return .bluetoothUnauthorized
    case .unsupported: return .bluetoothUnsupported
    }
}

// MARK: - 房主蓝牙承载原型引擎

public final class MatchRoomBluetoothHostEngine {
    private final class PeerState {
        let id: MatchRoomBluetoothPeerID
        let openedAt: TimeInterval
        var memberID: MatchRoomMemberID?
        var reassembler: MatchRoomBluetoothReassembler
        var outbox: MatchRoomBluetoothPeerOutbox
        var revoked = false

        init(id: MatchRoomBluetoothPeerID, openedAt: TimeInterval, limits: MatchRoomBluetoothLimits) {
            self.id = id
            self.openedAt = openedAt
            self.reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)
            self.outbox = MatchRoomBluetoothPeerOutbox(limits: limits)
        }
    }

    public let driver: any MatchRoomBluetoothDriver
    public let timings: MatchRoomTimings
    public let limits: MatchRoomBluetoothLimits

    public var onOutput: (([MatchRoomOutput]) -> Void)?
    public var onEvent: ((MatchRoomBluetoothEngineEvent) -> Void)?

    public private(set) var host: MatchRoomHost
    public private(set) var advertisedUUID: MatchRoomBluetoothUUID?
    public private(set) var scanningUUID: MatchRoomBluetoothUUID?
    public private(set) var revokedPeerIDs: Set<MatchRoomBluetoothPeerID> = []

    public var activePeerIDs: [MatchRoomBluetoothPeerID] {
        peers.values.filter { !$0.revoked }.map(\.id).sorted()
    }

    public func associatedMemberID(for peer: MatchRoomBluetoothPeerID) -> MatchRoomMemberID? {
        guard let state = peers[peer], !state.revoked else { return nil }
        return state.memberID
    }

    private struct PendingDiscoveryItem {
        let peer: MatchRoomBluetoothPeerID
        let attempts: Int
        let retryAt: TimeInterval
        let enqueuedAt: TimeInterval
    }

    private struct QueuedPeerItem {
        let peer: MatchRoomBluetoothPeerID
        let queuedAt: TimeInterval
        var fragments: [Data]
        var bufferedBytes: Int
    }

    private let clock: any MatchRoomClock
    private var peers: [MatchRoomBluetoothPeerID: PeerState] = [:]
    private var openingPeers: Set<MatchRoomBluetoothPeerID> = []
    /// #602 方向 B：已发现但因握手槽位/连接上限暂未发起 open_link 的有界 FIFO 队列（按对端去重）。
    private var pendingDiscoveries: [PendingDiscoveryItem] = []
    /// #602 方向 B：每个对端在本次关联成功前的累计 open_link 尝试数（上限防无限重试）。
    private var peerOpenAttempts: [MatchRoomBluetoothPeerID: Int] = [:]
    /// #602 方向 A：已订阅但因握手并发已满而待接纳的对端 FIFO 及其有界暂存分片（绝不进软件黑名单）。
    private var queuedPeersOrder: [MatchRoomBluetoothPeerID] = []
    private var queuedPeers: [MatchRoomBluetoothPeerID: QueuedPeerItem] = [:]
    /// 防止 open_link 同步回调或回放分片时重入 drain 循环。
    private var isDrainingPending = false

    private let maxOpenAttemptsPerPeer = 3
    private let openRetryInterval: TimeInterval = 0.5
    private let maxQueuedInboundFragments = 64
    private var maxQueuedInboundBytes: Int { MatchRoomProtocol.maxFrameSize * 2 }

    public init(driver: any MatchRoomBluetoothDriver,
                random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings(),
                limits: MatchRoomBluetoothLimits = MatchRoomBluetoothLimits()) {
        precondition(limits.isValid, "MatchRoomBluetoothLimits 参数不自洽")
        self.driver = driver
        self.clock = clock
        self.timings = timings
        self.limits = limits
        self.host = MatchRoomHost(random: random, clock: clock, timings: timings)
    }

    // MARK: 房主本地操作

    @discardableResult
    public func createRoom(name: String, at now: TimeInterval? = nil) -> Result<MatchRoomCode, MatchRoomBluetoothError> {
        guard limits.isValid else { return .failure(.invalidLimits) }
        if let err = adapterError(for: driver.adapterState) { return .failure(err) }
        guard !host.isHosting else { return .failure(.alreadyActive) }
        guard MatchRoomText.isValidName(name) else { return .failure(.invalidName) }

        let ts = resolve(now)
        let outputs = host.createRoom(name: name, at: ts)
        deliverLocalOutputs(outputs)
        guard let code = host.roomCode else { return .failure(.alreadyActive) }

        let serviceUUID = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: driver.topology)
        switch driver.topology {
        case .hostPeripheral:
            let meta = MatchRoomBluetoothMeta(topology: .hostPeripheral, displayName: name)
            guard driver.startAdvertising(serviceUUID: serviceUUID, meta: meta) else {
                _ = host.closeRoom(at: ts)
                return .failure(.advertisingFailed)
            }
            advertisedUUID = serviceUUID
            emit(.advertisingStarted(serviceUUID))
        case .hostCentral:
            guard driver.startScanning(serviceUUID: serviceUUID) else {
                _ = host.closeRoom(at: ts)
                return .failure(.scanningFailed)
            }
            scanningUUID = serviceUUID
            emit(.scanningStarted(serviceUUID))
        }
        return .success(code)
    }

    public func setReady(_ ready: Bool, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.setReady(ready, at: ts), sourcePeer: nil, at: ts)
    }

    public func assign(_ target: MatchRoomMemberID, to station: AllianceStation, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.assign(target, to: station, at: ts), sourcePeer: nil, at: ts)
    }

    public func setEditGrant(_ allowed: Bool, for target: MatchRoomMemberID, phase: MatchRoomPhase,
                             at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.setEditGrant(allowed, for: target, phase: phase, at: ts), sourcePeer: nil, at: ts)
    }

    public func setDuration(_ seconds: Int, for phase: MatchRoomPhase, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.setDuration(seconds, for: phase, at: ts), sourcePeer: nil, at: ts)
    }

    public func startMatch(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.startMatch(at: ts), sourcePeer: nil, at: ts)
    }

    public func abortMatch(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.abortMatch(at: ts), sourcePeer: nil, at: ts)
    }

    public func returnToLobby(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.returnToLobby(at: ts), sourcePeer: nil, at: ts)
    }

    public func removeMember(_ target: MatchRoomMemberID, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyHostOutputs(host.removeMember(target, at: ts), sourcePeer: nil, at: ts)
        reconcileMembers(at: ts)
    }

    public func closeRoom(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        let outputs = host.closeRoom(at: ts)
        // 安全优先：先把本机的 disableAndAbort / local 事件交付上层，再做蓝牙写和断链。
        deliverLocalOutputs(outputs)
        if driver.adapterState == .poweredOn {
            transmitHostMessages(outputs, sourcePeer: nil, at: ts)
        }
        stopRadioDiscovery()
        let activeIDs = Array(peers.keys).sorted()
        for peerID in activeIDs {
            dropPeer(peerID, reason: .roomClosed)
        }
        clearPendingHandshakeQueues()
    }

    /// 测试与诊断专用入口：直接向权威状态机提交来自某句柄的命令，用于构造「单播目标在回复瞬间已离线」场景。
    public func deliverCommandFromDetachedSource(_ command: MatchRoomCommand,
                                                 sender: MatchRoomSender,
                                                 sourcePeer: MatchRoomBluetoothPeerID,
                                                 at now: TimeInterval? = nil) {
        let ts = resolve(now)
        let outputs = host.receive(command, from: sender, at: ts)
        applyHostOutputs(outputs, sourcePeer: sourcePeer, at: ts)
    }

    // MARK: BLE 驱动事件回调

    /// 方向 B（房主 = Central）：扫描发现广播中的成员后主动发起连接；槽位满时排入有界待握手队列（#602）。
    public func driverDidDiscoverPeer(_ peer: MatchRoomBluetoothPeerID,
                                      meta: MatchRoomBluetoothMeta,
                                      at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard host.isHosting, driver.adapterState == .poweredOn, driver.topology == .hostCentral else { return }
        guard meta.topology == .hostCentral else { return }
        emit(.peerDiscovered(peer, meta))
        guard peers[peer] == nil, !openingPeers.contains(peer), !revokedPeerIDs.contains(peer) else { return }
        if !pendingDiscoveries.contains(where: { $0.peer == peer }) {
            let attempts = peerOpenAttempts[peer] ?? 0
            if attempts < maxOpenAttemptsPerPeer, pendingDiscoveries.count < limits.maxPendingHandshakes {
                pendingDiscoveries.append(PendingDiscoveryItem(peer: peer, attempts: attempts, retryAt: ts, enqueuedAt: ts))
            }
        }
        drainPendingHandshakes(at: ts)
    }

    public func driverDidConnectPeer(_ peer: MatchRoomBluetoothPeerID, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        openingPeers.remove(peer)
        guard host.isHosting, driver.adapterState == .poweredOn else {
            disconnectOrRevoke(peer, reason: .adapterUnavailable(driver.adapterState))
            return
        }
        if peers[peer] != nil { return }
        if activeNonRevokedCount >= limits.maxConnections {
            disconnectOrRevoke(peer, reason: .connectionLimit)
            return
        }
        if handshakingCount >= limits.maxHandshaking {
            if driver.topology == .hostPeripheral, !revokedPeerIDs.contains(peer) {
                // #602 方向 A：第 5 个订阅者只是撞上握手并发上限，不软件拉黑也不物理强断；进有界待接纳队列。
                if queuedPeers[peer] != nil {
                    return
                }
                guard queuedPeers.count < limits.maxPendingHandshakes else {
                    disconnectOrRevoke(peer, reason: .handshakingLimit)
                    return
                }
                queuedPeers[peer] = QueuedPeerItem(peer: peer, queuedAt: ts, fragments: [], bufferedBytes: 0)
                queuedPeersOrder.append(peer)
                emit(.peerQueuedForHandshake(peer))
                return
            }
            disconnectOrRevoke(peer, reason: .handshakingLimit)
            return
        }
        revokedPeerIDs.remove(peer)
        peers[peer] = PeerState(id: peer, openedAt: ts, limits: limits)
        emit(.peerConnected(peer))
        drainPendingHandshakes(at: ts)
    }

    public func driverDidDisconnectPeer(_ peer: MatchRoomBluetoothPeerID, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        if queuedPeers.removeValue(forKey: peer) != nil {
            queuedPeersOrder.removeAll { $0 == peer }
        }
        let removedOpening = openingPeers.remove(peer)
        guard let existing = peers.removeValue(forKey: peer) else {
            // #602 方向 B：异步 open_link 尚未连上就失败回调 PeerDisconnected 时，在有界次数内重新排队。
            if removedOpening != nil, host.isHosting, driver.adapterState == .poweredOn,
               driver.topology == .hostCentral, !revokedPeerIDs.contains(peer) {
                let attempts = peerOpenAttempts[peer] ?? 0
                if attempts < maxOpenAttemptsPerPeer, pendingDiscoveries.count < limits.maxPendingHandshakes {
                    pendingDiscoveries.append(
                        PendingDiscoveryItem(peer: peer, attempts: attempts, retryAt: ts + openRetryInterval, enqueuedAt: ts)
                    )
                }
                drainPendingHandshakes(at: ts)
            }
            return
        }
        existing.outbox.clear()
        revokedPeerIDs.remove(peer)
        emit(.peerDropped(peer, .peerDisconnected))
        drainPendingHandshakes(at: ts)
    }

    public func driverDidReceiveFragment(_ fragment: Data,
                                         from peer: MatchRoomBluetoothPeerID,
                                         at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard host.isHosting, driver.adapterState == .poweredOn else { return }
        if var queued = queuedPeers[peer] {
            // #602 方向 A：待接纳对端只暂存有界原始分片，不在槽位之外推进状态机；超暂存上限按泛洪撤销。
            guard queued.fragments.count + 1 <= maxQueuedInboundFragments,
                  queued.bufferedBytes + fragment.count <= maxQueuedInboundBytes else {
                queuedPeers.removeValue(forKey: peer)
                queuedPeersOrder.removeAll { $0 == peer }
                disconnectOrRevoke(peer, reason: .sendQueueOverflow)
                return
            }
            queued.fragments.append(fragment)
            queued.bufferedBytes += fragment.count
            queuedPeers[peer] = queued
            return
        }
        guard let state = peers[peer], !state.revoked else { return }

        switch state.reassembler.receive(fragment, at: ts) {
        case .success(.incomplete):
            return
        case .failure(let sarError):
            dropPeer(peer, reason: .sarError(sarError))
            return
        case .success(.frame(let frameData)):
            switch MatchRoomFrame.decode(frameData) {
            case .failure(let decodeError):
                dropPeer(peer, reason: .frameRejected(decodeError))
            case .success(.event):
                dropPeer(peer, reason: .eventFromPeer)
            case .success(.command(let command)):
                let sender: MatchRoomSender = state.memberID.map { .member($0) } ?? .unassociated
                let outputs = host.receive(command, from: sender, at: ts)
                applyHostOutputs(outputs, sourcePeer: peer, at: ts)
                reconcileMembers(at: ts)
                drainPendingHandshakes(at: ts)
            }
        }
    }

    public func driverDidBecomeReadyToWrite(to peer: MatchRoomBluetoothPeerID, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard driver.adapterState == .poweredOn, let state = peers[peer], !state.revoked else { return }
        state.outbox.markWriteReady()
        flushPeer(state, at: ts)
    }

    public func driverDidChangeAdapterState(_ newState: MatchRoomBluetoothAdapterState,
                                            at now: TimeInterval? = nil) {
        let ts = resolve(now)
        emit(.adapterStateChanged(newState))
        guard newState != .poweredOn else { return }

        // 安全优先：房主正在跑联机赛时，蓝牙关闭或撤权必须先交付 .disableAndAbort，再触碰任何蓝牙清理。
        var urgentSafety: [MatchRoomOutput] = []
        if host.isHosting {
            if let activeMatch = activeMatchInHost() {
                urgentSafety.append(.disableAndAbort(.hostLost, matchID: activeMatch.id))
            }
        }
        if !urgentSafety.isEmpty {
            onOutput?(urgentSafety)
        }

        if host.isHosting {
            if activeMatchInHost() != nil {
                deliverLocalOutputs(host.abortMatch(at: ts))
            }
            if host.state.isLobby {
                deliverLocalOutputs(host.setReady(false, at: ts))
            }
            if newState == .unauthorized || newState == .unsupported {
                let closeOutputs = host.closeRoom(at: ts)
                let nonSafety = closeOutputs.filter { output in
                    if case .disableAndAbort = output { return false }
                    return true
                }
                deliverLocalOutputs(nonSafety)
            }
        }

        stopRadioDiscovery()
        let activeIDs = Array(peers.keys).sorted()
        for peerID in activeIDs {
            dropPeer(peerID, reason: .adapterUnavailable(newState))
        }
        clearPendingHandshakeQueues()
    }

    /// 平台异步广播失败（startAdvertising 受理后建树 / 启动失败，#593）：清除假「广播中」状态并通知上层。
    /// 适配器级别的原因会另外经 `driverDidChangeAdapterState` 走既有安全链；重复通知幂等。
    public func driverDidFailAdvertising(_ reason: MatchRoomBluetoothAdvertisingFailReason) {
        guard advertisedUUID != nil else { return }
        advertisedUUID = nil
        driver.stopAdvertising()
        emit(.advertisingFailed(reason))
        emit(.advertisingStopped)
    }

    /// 平台扫描已停止且不会再自动重启（适配器仍 poweredOn）：清除假「扫描中」状态并通知上层。
    /// 上层可按需重新开扫；重复通知幂等，绝不重复发停止事件，也不因扫描停摆误关房。
    public func driverDidStopScanning(_ reason: MatchRoomBluetoothScanStopReason) {
        guard scanningUUID != nil else { return }
        scanningUUID = nil
        driver.stopScanning()
        emit(.platformScanningStopped(reason))
        emit(.scanningStopped)
    }

    /// 周期推进：驱动房主权威 poll、握手超时、半帧超时、发送滞留超时与队列刷新。
    public func step(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard host.isHosting else { return }
        guard driver.adapterState == .poweredOn else { return }

        let outputs = host.poll(at: ts)
        applyHostOutputs(outputs, sourcePeer: nil, at: ts)

        let peerIDs = Array(peers.keys).sorted()
        for peerID in peerIDs {
            guard let state = peers[peerID], !state.revoked else { continue }
            if state.memberID == nil, ts - state.openedAt >= limits.handshakeTimeout {
                dropPeer(peerID, reason: .handshakeTimedOut)
                continue
            }
            if let sarError = state.reassembler.checkTimeout(at: ts) {
                dropPeer(peerID, reason: .sarError(sarError))
                continue
            }
            if state.outbox.isStalled(at: ts) {
                dropPeer(peerID, reason: .sendStalled)
                continue
            }
            if !state.outbox.isEmpty, !state.outbox.isBackpressured {
                flushPeer(state, at: ts)
            }
        }
        reconcileMembers(at: ts)
        drainPendingHandshakes(at: ts)
    }

    // MARK: 内部路由与隔离

    private var activeNonRevokedCount: Int {
        peers.values.filter { !$0.revoked }.count
    }

    private var handshakingCount: Int {
        peers.values.filter { !$0.revoked && $0.memberID == nil }.count
    }

    private func activeMatchInHost() -> MatchRoomMatch? {
        switch host.state {
        case .armed(let match), .running(let match): return match
        case .lobby, .finished: return nil
        }
    }

    private func applyHostOutputs(_ outputs: [MatchRoomOutput],
                                  sourcePeer: MatchRoomBluetoothPeerID?,
                                  at now: TimeInterval) {
        // 严格顺序：本机安全事件与本地通知先于一切蓝牙发送交付。
        deliverLocalOutputs(outputs)
        guard driver.adapterState == .poweredOn else { return }
        transmitHostMessages(outputs, sourcePeer: sourcePeer, at: now)
    }

    private func deliverLocalOutputs(_ outputs: [MatchRoomOutput]) {
        let nonTransmit = outputs.filter { output in
            if case .transmit = output { return false }
            return true
        }
        guard !nonTransmit.isEmpty else { return }
        // .disableAndAbort 永远排在本批次最前交付
        let ordered = nonTransmit.filter {
            if case .disableAndAbort = $0 { return true }
            return false
        } + nonTransmit.filter {
            if case .disableAndAbort = $0 { return false }
            return true
        }
        onOutput?(ordered)
    }

    private func transmitHostMessages(_ outputs: [MatchRoomOutput],
                                      sourcePeer: MatchRoomBluetoothPeerID?,
                                      at now: TimeInterval) {
        for output in outputs {
            guard case .transmit(let message) = output else { continue }
            guard case .event(let event) = message else { continue }
            guard let frameData = try? MatchRoomFrame.encode(message) else { continue }

            switch event.header.audience {
            case .sender:
                // 单播硬边界：只发给触发命令的唯一对端，目标离线或已撤销一律丢弃并记 .unicastUndeliverable，绝不降级广播。
                guard let targetPeerID = sourcePeer,
                      let targetState = peers[targetPeerID],
                      !targetState.revoked else {
                    emit(.unicastUndeliverable)
                    continue
                }
                if case .joined(_, let memberID, _, _, _) = event {
                    associate(memberID: memberID, with: targetState)
                }
                enqueueAndFlush(frameData, to: targetState, isUnicast: true, at: now)

            case .broadcast:
                let recipients = peers.values
                    .filter { !$0.revoked && $0.memberID != nil }
                    .sorted { $0.id < $1.id }
                for recipient in recipients {
                    enqueueAndFlush(frameData, to: recipient, isUnicast: false, at: now)
                }
            }
        }
    }

    private func associate(memberID: MatchRoomMemberID, with newPeer: PeerState) {
        let oldPeerIDs = peers.values
            .filter { $0.id != newPeer.id && $0.memberID == memberID }
            .map(\.id)
            .sorted()
        for oldID in oldPeerIDs {
            dropPeer(oldID, reason: .superseded)
        }
        newPeer.memberID = memberID
        peerOpenAttempts.removeValue(forKey: newPeer.id)
    }

    // MARK: #602 有界待握手队列（方向 B 待建链发现、方向 A 待接纳订阅者）

    private func clearPendingHandshakeQueues() {
        openingPeers.removeAll()
        pendingDiscoveries.removeAll()
        peerOpenAttempts.removeAll()
        queuedPeersOrder.removeAll()
        queuedPeers.removeAll()
    }

    private func drainPendingHandshakes(at now: TimeInterval) {
        guard !isDrainingPending else { return }
        guard host.isHosting, driver.adapterState == .poweredOn else { return }
        isDrainingPending = true
        defer { isDrainingPending = false }

        switch driver.topology {
        case .hostCentral:
            drainPendingDiscoveries(at: now)
        case .hostPeripheral:
            drainQueuedPeers(at: now)
        }
    }

    private func drainPendingDiscoveries(at now: TimeInterval) {
        let queueTTL = limits.handshakeTimeout * 2
        pendingDiscoveries.removeAll { now - $0.enqueuedAt >= queueTTL }

        // 每个候选在循环开始都从队列移除；同步 openLink=false 的重排项 retryAt = now + 正间隔（> now），
        // 所以单次 drain 循环必然有限终止，绝不自旋。
        while handshakingCount + openingPeers.count < limits.maxHandshaking,
              activeNonRevokedCount + openingPeers.count < limits.maxConnections {
            guard let idx = pendingDiscoveries.firstIndex(where: { $0.retryAt <= now }) else { return }
            let item = pendingDiscoveries.remove(at: idx)
            guard peers[item.peer] == nil, !openingPeers.contains(item.peer), !revokedPeerIDs.contains(item.peer) else {
                continue
            }
            peerOpenAttempts[item.peer] = item.attempts + 1
            openingPeers.insert(item.peer)
            if !driver.openLink(to: item.peer) {
                openingPeers.remove(item.peer)
                let nextAttempts = item.attempts + 1
                if nextAttempts < maxOpenAttemptsPerPeer, host.isHosting, driver.adapterState == .poweredOn {
                    pendingDiscoveries.append(
                        PendingDiscoveryItem(
                            peer: item.peer,
                            attempts: nextAttempts,
                            retryAt: now + openRetryInterval,
                            enqueuedAt: item.enqueuedAt
                        )
                    )
                }
            }
        }
    }

    private func drainQueuedPeers(at now: TimeInterval) {
        let queueTTL = min(limits.handshakeTimeout, timings.joinTimeout)
        let expired = queuedPeersOrder.filter { pid in
            guard let item = queuedPeers[pid] else { return false }
            return now - item.queuedAt >= queueTTL
        }.sorted()
        for pid in expired {
            queuedPeers.removeValue(forKey: pid)
            queuedPeersOrder.removeAll { $0 == pid }
            disconnectOrRevoke(pid, reason: .handshakeTimedOut)
        }

        while handshakingCount < limits.maxHandshaking,
              activeNonRevokedCount < limits.maxConnections,
              !queuedPeersOrder.isEmpty {
            let peer = queuedPeersOrder.removeFirst()
            guard let item = queuedPeers.removeValue(forKey: peer) else { continue }
            guard host.isHosting, driver.adapterState == .poweredOn,
                  !revokedPeerIDs.contains(peer), peers[peer] == nil else { continue }
            peers[peer] = PeerState(id: peer, openedAt: now, limits: limits)
            emit(.peerConnected(peer))
            for frag in item.fragments {
                guard peers[peer] != nil, peers[peer]?.revoked == false else { break }
                driverDidReceiveFragment(frag, from: peer, at: now)
            }
        }
    }

    private func enqueueAndFlush(_ frameData: Data, to peer: PeerState, isUnicast: Bool, at now: TimeInterval) {
        switch peer.outbox.enqueue(frameData, at: now) {
        case .enqueued:
            flushPeer(peer, isUnicast: isUnicast, at: now)
        case .overflow:
            if isUnicast { emit(.unicastUndeliverable) }
            dropPeer(peer.id, reason: .sendQueueOverflow)
        }
    }

    private func flushPeer(_ peer: PeerState, isUnicast: Bool = false, at now: TimeInterval) {
        switch peer.outbox.flush(to: peer.id, via: driver, at: now) {
        case .drained, .pausedByBackpressure:
            return
        case .stalled:
            if isUnicast { emit(.unicastUndeliverable) }
            dropPeer(peer.id, reason: .sendStalled)
        case .unavailable:
            if isUnicast { emit(.unicastUndeliverable) }
            dropPeer(peer.id, reason: .writeUnavailable)
        case .sarFailure(let err):
            if isUnicast { emit(.unicastUndeliverable) }
            dropPeer(peer.id, reason: .sarError(err))
        }
    }

    private func reconcileMembers(at now: TimeInterval) {
        guard host.isHosting else { return }
        let validIDs = Set(host.members.map(\.id))
        let stalePeerIDs = peers.values
            .filter { state in
                guard !state.revoked, let memberID = state.memberID else { return false }
                return !validIDs.contains(memberID)
            }
            .map(\.id)
            .sorted()
        for peerID in stalePeerIDs {
            if let state = peers[peerID], !state.outbox.isEmpty, !state.outbox.isBackpressured {
                _ = state.outbox.flush(to: peerID, via: driver, at: now)
            }
            dropPeer(peerID, reason: .memberRemoved)
        }
    }

    private func dropPeer(_ peerID: MatchRoomBluetoothPeerID, reason: MatchRoomBluetoothPeerDropReason) {
        guard let state = peers[peerID] else { return }
        state.outbox.clear()
        state.memberID = nil
        if driver.canActivelyDisconnectPeer {
            peers.removeValue(forKey: peerID)
            revokedPeerIDs.remove(peerID)
            emit(.peerDropped(peerID, reason))
            driver.closeLink(peerID)
        } else {
            // 模拟 macOS / Windows 方向 A Peripheral 无法物理强踢单个 Central：
            // 立即在软件层拉黑、清空发送队列、摘除成员关联并拒收一切后续写入。
            state.revoked = true
            revokedPeerIDs.insert(peerID)
            emit(.peerDropped(peerID, reason))
            emit(.peerRevokedInSoftware(peerID))
        }
    }

    private func disconnectOrRevoke(_ peerID: MatchRoomBluetoothPeerID, reason: MatchRoomBluetoothPeerDropReason) {
        emit(.peerDropped(peerID, reason))
        if driver.canActivelyDisconnectPeer {
            driver.closeLink(peerID)
        } else {
            revokedPeerIDs.insert(peerID)
            emit(.peerRevokedInSoftware(peerID))
        }
    }

    private func stopRadioDiscovery() {
        if advertisedUUID != nil {
            advertisedUUID = nil
            driver.stopAdvertising()
            emit(.advertisingStopped)
        }
        if scanningUUID != nil {
            scanningUUID = nil
            driver.stopScanning()
            emit(.scanningStopped)
        }
    }

    private func emit(_ event: MatchRoomBluetoothEngineEvent) {
        onEvent?(event)
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }
}

// MARK: - 成员蓝牙承载原型引擎

public final class MatchRoomBluetoothClientEngine {
    private struct PendingJoin {
        let code: MatchRoomCode
        let name: String
        /// 方向 A 指定建链目标；方向 B（成员广播等房主连入）为 nil。
        let targetPeer: MatchRoomBluetoothPeerID?
    }

    public let driver: any MatchRoomBluetoothDriver
    public let timings: MatchRoomTimings
    public let limits: MatchRoomBluetoothLimits

    public var onOutput: (([MatchRoomOutput]) -> Void)?
    public var onEvent: ((MatchRoomBluetoothEngineEvent) -> Void)?

    public private(set) var client: MatchRoomClient
    public private(set) var discoveredHits: [MatchRoomBluetoothDiscoveryHit] = []
    public private(set) var connectedPeerID: MatchRoomBluetoothPeerID?
    public private(set) var targetHostPeerID: MatchRoomBluetoothPeerID?
    public private(set) var advertisedUUID: MatchRoomBluetoothUUID?
    public private(set) var scanningUUID: MatchRoomBluetoothUUID?
    public private(set) var isReconnectSuspended = false
    public private(set) var isSessionDestroyed = false

    private let clock: any MatchRoomClock
    private var discoveryCode: MatchRoomCode?
    private var pendingJoin: PendingJoin?
    private var reassembler: MatchRoomBluetoothReassembler
    private var outbox: MatchRoomBluetoothPeerOutbox

    public init(driver: any MatchRoomBluetoothDriver,
                random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings(),
                limits: MatchRoomBluetoothLimits = MatchRoomBluetoothLimits()) {
        precondition(limits.isValid, "MatchRoomBluetoothLimits 参数不自洽")
        self.driver = driver
        self.clock = clock
        self.timings = timings
        self.limits = limits
        self.client = MatchRoomClient(random: random, clock: clock, timings: timings)
        self.reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)
        self.outbox = MatchRoomBluetoothPeerOutbox(limits: limits)
    }

    // MARK: 成员本地操作

    /// 按 6 位房间码启动附近发现（方向 A：扫描房主广播；方向 B：开启成员广播等待房主拉入）。
    @discardableResult
    public func startDiscovery(code: MatchRoomCode,
                               displayName: String? = nil,
                               at now: TimeInterval? = nil) -> Result<MatchRoomBluetoothUUID, MatchRoomBluetoothError> {
        if let err = adapterError(for: driver.adapterState) { return .failure(err) }
        stopRadioDiscovery()
        isSessionDestroyed = false
        discoveryCode = code
        discoveredHits.removeAll()

        let uuid = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: driver.topology)
        switch driver.topology {
        case .hostPeripheral:
            guard driver.startScanning(serviceUUID: uuid) else { return .failure(.scanningFailed) }
            scanningUUID = uuid
            emit(.scanningStarted(uuid))
        case .hostCentral:
            let label = displayName ?? "DS Member"
            guard MatchRoomText.isValidName(label) else { return .failure(.invalidName) }
            let meta = MatchRoomBluetoothMeta(topology: .hostCentral, displayName: label)
            guard driver.startAdvertising(serviceUUID: uuid, meta: meta) else { return .failure(.advertisingFailed) }
            advertisedUUID = uuid
            emit(.advertisingStarted(uuid))
        }
        return .success(uuid)
    }

    public func stopDiscovery() {
        discoveryCode = nil
        stopRadioDiscovery()
    }

    /// 凭 6 位房间码入房。
    /// - 方向 A（房主 = Peripheral）：使用指定 `targetPeer` 或最近一次同码发现命中发起连接，连上后发 `joinRoom`。
    /// - 方向 B（房主 = Central）：广播带成员前缀的服务 UUID 与自身 `RoomMeta`，待房主主动建链后发 `joinRoom`。
    @discardableResult
    public func join(code: MatchRoomCode,
                     name: String,
                     targetPeer: MatchRoomBluetoothPeerID? = nil,
                     at now: TimeInterval? = nil) -> Result<Void, MatchRoomBluetoothError> {
        if let err = adapterError(for: driver.adapterState) { return .failure(err) }
        guard client.stage == .entry else { return .failure(.alreadyActive) }
        guard MatchRoomText.isValidName(name) else { return .failure(.invalidName) }

        isSessionDestroyed = false
        isReconnectSuspended = false

        switch driver.topology {
        case .hostPeripheral:
            let resolvedPeer = targetPeer ?? discoveredHits.last(where: { $0.roomCode == code })?.peerID
            guard let peer = resolvedPeer else {
                return .failure(.targetPeerMissing)
            }
            pendingJoin = PendingJoin(code: code, name: name, targetPeer: peer)
            targetHostPeerID = peer
            stopRadioDiscovery()
            guard driver.openLink(to: peer) else {
                pendingJoin = nil
                return .failure(.linkOpenFailed)
            }
            return .success(())

        case .hostCentral:
            pendingJoin = PendingJoin(code: code, name: name, targetPeer: nil)
            stopRadioDiscovery()
            let uuid = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: .hostCentral)
            let meta = MatchRoomBluetoothMeta(topology: .hostCentral, displayName: name)
            guard driver.startAdvertising(serviceUUID: uuid, meta: meta) else {
                pendingJoin = nil
                return .failure(.advertisingFailed)
            }
            advertisedUUID = uuid
            emit(.advertisingStarted(uuid))
            return .success(())
        }
    }

    /// 房主失联等待期内主动尝试重连（受 `roomLostTimeout = 30s`、蓝牙供电与权限门禁约束）。
    @discardableResult
    public func attemptReconnect(at now: TimeInterval? = nil) -> Bool {
        let ts = resolve(now)
        guard !isSessionDestroyed, !isReconnectSuspended, driver.adapterState == .poweredOn else { return false }
        guard client.stage == .hostLost else { return false }
        if client.roomLostDeadlinePassed(at: ts) {
            let outputs = client.poll(at: ts)
            deliverLocalOutputs(outputs)
            stopRadioDiscovery()
            return false
        }
        switch driver.topology {
        case .hostPeripheral:
            guard let peer = targetHostPeerID else { return false }
            return driver.openLink(to: peer)
        case .hostCentral:
            guard let code = client.roomCode else { return false }
            let name = client.localMember?.name ?? pendingJoin?.name ?? "DS Member"
            let uuid = MatchRoomBluetoothDiscovery.serviceUUID(for: code, topology: .hostCentral)
            let meta = MatchRoomBluetoothMeta(topology: .hostCentral, displayName: name)
            if advertisedUUID == nil {
                guard driver.startAdvertising(serviceUUID: uuid, meta: meta) else { return false }
                advertisedUUID = uuid
                emit(.advertisingStarted(uuid))
            }
            return true
        }
    }

    public func setReady(_ ready: Bool, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyClientOutputs(client.setReady(ready), at: ts)
    }

    public func setDuration(_ seconds: Int, for phase: MatchRoomPhase, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        applyClientOutputs(client.setDuration(seconds, for: phase), at: ts)
    }

    public func leave(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        let outputs = client.leave()
        // 安全优先：.disableAndAbort(.leftRoom) 先于任何蓝牙写与断链交付。
        deliverLocalOutputs(outputs)
        if driver.adapterState == .poweredOn, connectedPeerID != nil {
            transmitClientMessages(outputs, at: ts)
        }
        pendingJoin = nil
        stopRadioDiscovery()
        if let peer = connectedPeerID {
            connectedPeerID = nil
            outbox.clear()
            reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)
            emit(.linkDown(.notNeeded))
            driver.closeLink(peer)
        }
    }

    // MARK: BLE 驱动事件回调

    /// 方向 A（成员 = Central）：扫描发现匹配服务 UUID 的房主并读出 `RoomMeta`。
    public func driverDidDiscoverHost(_ peer: MatchRoomBluetoothPeerID,
                                      meta: MatchRoomBluetoothMeta,
                                      at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard driver.adapterState == .poweredOn, driver.topology == .hostPeripheral else { return }
        guard meta.topology == .hostPeripheral, let code = discoveryCode else { return }
        emit(.peerDiscovered(peer, meta))
        let hit = MatchRoomBluetoothDiscoveryHit(peerID: peer, roomCode: code, meta: meta, discoveredAt: ts)
        if !discoveredHits.contains(where: { $0.peerID == peer && $0.roomCode == code }) {
            discoveredHits.append(hit)
        }
    }

    public func driverDidConnectLink(_ peer: MatchRoomBluetoothPeerID, at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard !isSessionDestroyed, !isReconnectSuspended, driver.adapterState == .poweredOn else {
            driver.closeLink(peer)
            return
        }

        switch client.stage {
        case .entry:
            guard let pending = pendingJoin else {
                driver.closeLink(peer)
                return
            }
            if let expected = pending.targetPeer, expected != peer {
                // 非本次入房目标对端的连接（如扫描读元数据留下的旧链路 / 迟到连接）绝不消费 pendingJoin（#594）。
                driver.closeLink(peer)
                return
            }
            pendingJoin = nil
            connectedPeerID = peer
            targetHostPeerID = peer
            stopRadioDiscovery()
            resetLinkPipeline()
            emit(.linkUp(peer))
            applyClientOutputs(client.join(code: pending.code, name: pending.name, at: ts), at: ts)

        case .hostLost:
            // #317 / #377 对等门禁：建链完成瞬间立即核查 30s 总期限，已过期绝不发 rejoinRoom。
            if client.roomLostDeadlinePassed(at: ts) {
                let outputs = client.linkRestored(at: ts)
                deliverLocalOutputs(outputs)
                stopRadioDiscovery()
                driver.closeLink(peer)
                return
            }
            connectedPeerID = peer
            targetHostPeerID = peer
            stopRadioDiscovery()
            resetLinkPipeline()
            emit(.linkUp(peer))
            applyClientOutputs(client.linkRestored(at: ts), at: ts)

        case .joining, .rejoining, .inRoom:
            if connectedPeerID != peer {
                driver.closeLink(peer)
            }
        }
    }

    /// 底层链路断开或异步建链失败回调。`peer` 为断开的对端（nil 表示调用方未指定对端，按当前链路/待入房目标处理）。
    /// 修复 #594：尚未连上（connectedPeerID == nil）且 pendingJoin 仍在时收到匹配对端的断链，
    /// 立即清理 pendingJoin、产出 `.linkDown` 与 `.local(.joinFailed(.noResponse))`，避免静默卡死或被迟到连接误续接。
    public func driverDidDisconnectLink(peer: MatchRoomBluetoothPeerID? = nil,
                                        reason: MatchRoomBluetoothClientDropReason = .peerDisconnected,
                                        at now: TimeInterval? = nil) {
        let ts = resolve(now)
        if connectedPeerID == nil {
            if client.stage == .entry, let pending = pendingJoin {
                let expected = pending.targetPeer ?? targetHostPeerID
                let matches = peer == nil || expected == nil || expected == peer
                if matches {
                    pendingJoin = nil
                    targetHostPeerID = nil
                    emit(.linkDown(reason))
                    deliverLocalOutputs([.local(.joinFailed(.noResponse))])
                }
            }
            return
        }
        if let peer, peer != connectedPeerID {
            // 当前已有健康链路时，其他链路迟到的断链通知不得误杀当前连接。
            return
        }
        dropLinkFailClosed(reason: reason, at: ts, callCloseLink: false)
    }

    public func driverDidReceiveFragment(_ fragment: Data,
                                         from peer: MatchRoomBluetoothPeerID,
                                         at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard driver.adapterState == .poweredOn, connectedPeerID == peer else { return }

        switch reassembler.receive(fragment, at: ts) {
        case .success(.incomplete):
            return
        case .failure(let sarError):
            dropLinkFailClosed(reason: .sarError(sarError), at: ts, callCloseLink: true)
            return
        case .success(.frame(let frameData)):
            switch MatchRoomFrame.decode(frameData) {
            case .failure(let decodeError):
                dropLinkFailClosed(reason: .frameRejected(decodeError), at: ts, callCloseLink: true)
            case .success(.command):
                dropLinkFailClosed(reason: .commandFromHost, at: ts, callCloseLink: true)
            case .success(.event):
                let outputs = client.receive(frameData, at: ts)
                applyClientOutputs(outputs, at: ts)
                if client.stage == .entry {
                    closeCurrentLinkOnly(reason: .notNeeded)
                }
            }
        }
    }

    public func driverDidBecomeReadyToWrite(at now: TimeInterval? = nil) {
        let ts = resolve(now)
        guard driver.adapterState == .poweredOn, let peer = connectedPeerID else { return }
        outbox.markWriteReady()
        flushOutbox(to: peer, at: ts)
    }

    public func driverDidChangeAdapterState(_ newState: MatchRoomBluetoothAdapterState,
                                            at now: TimeInterval? = nil) {
        let ts = resolve(now)
        emit(.adapterStateChanged(newState))

        switch newState {
        case .poweredOn:
            if !isSessionDestroyed {
                isReconnectSuspended = false
                if client.stage == .hostLost || client.stage == .rejoining,
                   client.roomLostDeadlinePassed(at: ts) {
                    let outputs = client.poll(at: ts)
                    deliverLocalOutputs(outputs)
                    stopRadioDiscovery()
                }
            }

        case .poweredOff:
            isReconnectSuspended = true
            pendingJoin = nil
            dropLinkFailClosed(reason: .adapterUnavailable(.poweredOff), at: ts, callCloseLink: true)
            stopRadioDiscovery()

        case .unauthorized, .unsupported:
            isSessionDestroyed = true
            isReconnectSuspended = true
            pendingJoin = nil
            let wasInRoom = client.stage == .inRoom
            let activeMatchID = client.match?.id
            if wasInRoom {
                dropLinkFailClosed(reason: .adapterUnavailable(newState), at: ts, callCloseLink: true)
            } else {
                if client.stage == .hostLost || client.stage == .rejoining {
                    onOutput?([.disableAndAbort(.hostLost, matchID: activeMatchID)])
                }
                closeCurrentLinkOnly(reason: .adapterUnavailable(newState))
            }
            stopRadioDiscovery()
        }
    }

    /// 平台异步广播失败（startAdvertising 受理后建树 / 启动失败，#593）：清除假「广播中」状态。
    /// 若成员正处于方向 B 等待房主拉入的入房阶段（pendingJoin != nil 且尚未连上），清掉 pendingJoin
    /// 并向调用方产出明确入房失败（`.local(.joinFailed(.noResponse))`），避免静默卡住或被迟到链路续接。
    public func driverDidFailAdvertising(_ reason: MatchRoomBluetoothAdvertisingFailReason) {
        guard advertisedUUID != nil else { return }
        advertisedUUID = nil
        driver.stopAdvertising()
        emit(.advertisingFailed(reason))
        emit(.advertisingStopped)
        if client.stage == .entry, pendingJoin != nil, connectedPeerID == nil {
            pendingJoin = nil
            targetHostPeerID = nil
            deliverLocalOutputs([.local(.joinFailed(.noResponse))])
        }
    }

    /// 平台扫描已停止且不会再自动重启（适配器仍 poweredOn）：清除假「扫描中」状态并通知上层。
    public func driverDidStopScanning(_ reason: MatchRoomBluetoothScanStopReason) {
        guard scanningUUID != nil else { return }
        scanningUUID = nil
        driver.stopScanning()
        emit(.platformScanningStopped(reason))
        emit(.scanningStopped)
    }

    /// 周期推进：检查半帧超时、发送滞留超时与成员端状态机（心跳、5s 房主超时、30s 总期限、时间线）。
    public func step(at now: TimeInterval? = nil) {
        let ts = resolve(now)

        if connectedPeerID != nil {
            if let sarError = reassembler.checkTimeout(at: ts) {
                dropLinkFailClosed(reason: .sarError(sarError), at: ts, callCloseLink: true)
            } else if outbox.isStalled(at: ts) {
                dropLinkFailClosed(reason: .sendStalled, at: ts, callCloseLink: true)
            }
        }

        let stageBefore = client.stage
        let outputs = client.poll(at: ts)
        // 安全优先：.disableAndAbort 与 .local 先交付，后做蓝牙写 / 断链。
        deliverLocalOutputs(outputs)

        if client.stage == .entry {
            if stageBefore != .entry {
                // 状态机刚从活动会话 / 失联等待期退回 .entry（例如 30s 总期限已过）：彻底停止发现并断开链路。
                pendingJoin = nil
                stopRadioDiscovery()
                closeCurrentLinkOnly(reason: .notNeeded)
            } else if pendingJoin == nil, connectedPeerID != nil {
                // 无待入房流程却残留底层链路：兜底清理，但绝不打断 .entry 期的扫码发现或方向 B 等待建链。
                closeCurrentLinkOnly(reason: .notNeeded)
            }
            return
        }

        if stageBefore == .inRoom, client.stage == .hostLost {
            // 静默哑链路触发 5s hostTimeout：安全事件已交付，立即断开死链路。
            closeCurrentLinkOnly(reason: .hostSilent)
            return
        }

        if driver.adapterState == .poweredOn, let peer = connectedPeerID {
            transmitClientMessages(outputs, at: ts)
            if !outbox.isEmpty, !outbox.isBackpressured {
                flushOutbox(to: peer, at: ts)
            }
        }
    }

    // MARK: 内部 fail-closed 与队列管理

    private func resetLinkPipeline() {
        reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)
        outbox.clear()
    }

    private func applyClientOutputs(_ outputs: [MatchRoomOutput], at now: TimeInterval) {
        deliverLocalOutputs(outputs)
        guard driver.adapterState == .poweredOn, connectedPeerID != nil else { return }
        transmitClientMessages(outputs, at: now)
    }

    private func deliverLocalOutputs(_ outputs: [MatchRoomOutput]) {
        let nonTransmit = outputs.filter { output in
            if case .transmit = output { return false }
            return true
        }
        guard !nonTransmit.isEmpty else { return }
        let ordered = nonTransmit.filter {
            if case .disableAndAbort = $0 { return true }
            return false
        } + nonTransmit.filter {
            if case .disableAndAbort = $0 { return false }
            return true
        }
        onOutput?(ordered)
    }

    private func transmitClientMessages(_ outputs: [MatchRoomOutput], at now: TimeInterval) {
        for output in outputs {
            guard case .transmit(let message) = output else { continue }
            guard case .command = message else { continue }
            guard let peer = connectedPeerID else { return }
            guard let frameData = try? MatchRoomFrame.encode(message) else { continue }
            switch outbox.enqueue(frameData, at: now) {
            case .enqueued:
                flushOutbox(to: peer, at: now)
            case .overflow:
                dropLinkFailClosed(reason: .sendQueueOverflow, at: now, callCloseLink: true)
                return
            }
        }
    }

    private func flushOutbox(to peer: MatchRoomBluetoothPeerID, at now: TimeInterval) {
        switch outbox.flush(to: peer, via: driver, at: now) {
        case .drained, .pausedByBackpressure:
            return
        case .stalled:
            dropLinkFailClosed(reason: .sendStalled, at: now, callCloseLink: true)
        case .unavailable:
            dropLinkFailClosed(reason: .writeUnavailable, at: now, callCloseLink: true)
        case .sarFailure(let err):
            dropLinkFailClosed(reason: .sarError(err), at: now, callCloseLink: true)
        }
    }

    /// 统一 fail-closed 断链入口：先让状态机产出并交付 `.disableAndAbort`，再发诊断事件与关闭底层链路。
    private func dropLinkFailClosed(reason: MatchRoomBluetoothClientDropReason,
                                    at now: TimeInterval,
                                    callCloseLink: Bool) {
        let oldPeer = connectedPeerID
        connectedPeerID = nil
        outbox.clear()
        reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)

        if client.stage == .inRoom {
            deliverLocalOutputs(client.linkLost(at: now))
        } else if client.stage == .rejoining, client.roomLostDeadlinePassed(at: now) {
            deliverLocalOutputs(client.poll(at: now))
        }

        if oldPeer != nil {
            emit(.linkDown(reason))
            if callCloseLink, let peer = oldPeer {
                driver.closeLink(peer)
            }
        }
    }

    private func closeCurrentLinkOnly(reason: MatchRoomBluetoothClientDropReason) {
        guard let oldPeer = connectedPeerID else { return }
        connectedPeerID = nil
        outbox.clear()
        reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout)
        emit(.linkDown(reason))
        driver.closeLink(oldPeer)
    }

    private func stopRadioDiscovery() {
        if advertisedUUID != nil {
            advertisedUUID = nil
            driver.stopAdvertising()
            emit(.advertisingStopped)
        }
        if scanningUUID != nil {
            scanningUUID = nil
            driver.stopScanning()
            emit(.scanningStopped)
        }
    }

    private func emit(_ event: MatchRoomBluetoothEngineEvent) {
        onEvent?(event)
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }
}

// MARK: - 纯内存 BLE 仿真总线（Stage P0 三平台可复现多机仿真器）

/// 内存 BLE 节点驱动，挂载到 `MatchRoomBluetoothSimulatedBus` 上，可同时模拟方向 A 与方向 B。
public final class MatchRoomBluetoothSimulatedDriver: MatchRoomBluetoothDriver {
    public let peerID: MatchRoomBluetoothPeerID
    public let topology: MatchRoomBluetoothTopology
    public var adapterState: MatchRoomBluetoothAdapterState = .poweredOn
    public var canActivelyDisconnectPeer: Bool

    /// 观测回调：记录驱动层每一次写分片、断链、启停广播/扫描，用于断言安全停机严格先于写/断链回调。
    public var onDriverAction: ((String) -> Void)?

    fileprivate weak var bus: MatchRoomBluetoothSimulatedBus?
    fileprivate var hostEngine: MatchRoomBluetoothHostEngine?
    fileprivate var clientEngine: MatchRoomBluetoothClientEngine?
    var multilinkConnections: [MatchRoomBluetoothPeerID: [UUID: MatchRoomBluetoothMultilinkConnection]] = [:]

    public init(peerID: MatchRoomBluetoothPeerID,
                topology: MatchRoomBluetoothTopology,
                canActivelyDisconnectPeer: Bool? = nil) {
        self.peerID = peerID
        self.topology = topology
        self.canActivelyDisconnectPeer = canActivelyDisconnectPeer ?? (topology == .hostCentral)
    }

    public func attach(host: MatchRoomBluetoothHostEngine) {
        self.hostEngine = host
        self.clientEngine = nil
    }

    public func attach(client: MatchRoomBluetoothClientEngine) {
        self.clientEngine = client
        self.hostEngine = nil
    }

    func attach(multilink connection: MatchRoomBluetoothMultilinkConnection, peer: MatchRoomBluetoothPeerID) {
        multilinkConnections[peer, default: [:]][connection.simulationChannel] = connection
    }

    func detach(multilink connection: MatchRoomBluetoothMultilinkConnection, peer: MatchRoomBluetoothPeerID) {
        if multilinkConnections[peer]?[connection.simulationChannel] === connection {
            multilinkConnections[peer]?.removeValue(forKey: connection.simulationChannel)
        }
    }

    func legacyMultilinkConnection(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMultilinkConnection? {
        guard multilinkConnections[peer]?.count == 1 else { return nil }
        return multilinkConnections[peer]?.values.first
    }

    public func startAdvertising(serviceUUID: MatchRoomBluetoothUUID, meta: MatchRoomBluetoothMeta) -> Bool {
        onDriverAction?("startAdvertising")
        guard adapterState == .poweredOn, let bus else { return false }
        return bus.startAdvertising(from: peerID, serviceUUID: serviceUUID, meta: meta)
    }

    public func stopAdvertising() {
        onDriverAction?("stopAdvertising")
        bus?.stopAdvertising(from: peerID)
    }

    public func startScanning(serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        onDriverAction?("startScanning")
        guard adapterState == .poweredOn, let bus else { return false }
        return bus.startScanning(from: peerID, serviceUUID: serviceUUID)
    }

    public func stopScanning() {
        onDriverAction?("stopScanning")
        bus?.stopScanning(from: peerID)
    }

    public func openLink(to peer: MatchRoomBluetoothPeerID) -> Bool {
        onDriverAction?("openLink:\(peer.rawValue)")
        guard adapterState == .poweredOn, let bus else { return false }
        return bus.openLink(from: peerID, to: peer)
    }

    public func openLink(multilink connection: MatchRoomBluetoothMultilinkConnection,
                         to peer: MatchRoomBluetoothPeerID, targetChannel: UUID? = nil) -> Bool {
        onDriverAction?("openLink:\(peer.rawValue)")
        guard adapterState == .poweredOn, let bus else { return false }
        return bus.openLink(multilink: connection, from: peerID, to: peer, targetChannel: targetChannel)
    }

    public func closeLink(_ peer: MatchRoomBluetoothPeerID) {
        onDriverAction?("closeLink:\(peer.rawValue)")
        bus?.closeLink(from: peerID, to: peer)
    }

    public func closeLink(multilink connection: MatchRoomBluetoothMultilinkConnection,
                   to peer: MatchRoomBluetoothPeerID) {
        onDriverAction?("closeLink:\(peer.rawValue)")
        bus?.closeLink(multilink: connection, from: peerID, to: peer)
    }

    public func writeFragment(multilink connection: MatchRoomBluetoothMultilinkConnection,
                       _ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        onDriverAction?("writeFragment:\(peer.rawValue)")
        guard adapterState == .poweredOn, let bus else { return .unavailable }
        return bus.writeFragment(multilink: connection, fragment, from: peerID, to: peer)
    }

    public func writeFragment(_ fragment: Data, to peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        onDriverAction?("writeFragment:\(peer.rawValue)")
        guard adapterState == .poweredOn, let bus else { return .unavailable }
        return bus.writeFragment(fragment, from: peerID, to: peer)
    }

    public func negotiatedMTU(for peer: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU {
        bus?.mtu(between: peerID, and: peer) ?? .typicalDLE
    }
}

/// 可控时钟与可复现种子的纯内存 BLE 空气接口仿真器。
/// 支持方向 A / B、每链路独立 MTU、背压阻塞、静默哑链路、无线硬断链、蓝牙关闭、撤权以及全字节旁观抓包。
public final class MatchRoomBluetoothSimulatedBus {
    public struct CapturedAdvertisement: Sendable, Hashable {
        public let advertiser: MatchRoomBluetoothPeerID
        public let advertisementData: Data
        public let roomMetaData: Data
    }

    public struct CapturedWireFragment: Sendable, Hashable {
        public let sender: MatchRoomBluetoothPeerID
        public let recipient: MatchRoomBluetoothPeerID
        public let payload: Data
    }

    private struct Advertisement {
        let serviceUUID: MatchRoomBluetoothUUID
        let adData: Data
        let metaData: Data
    }

    private struct LinkPair: Hashable {
        let a: MatchRoomBluetoothPeerID
        let b: MatchRoomBluetoothPeerID

        init(_ first: MatchRoomBluetoothPeerID, _ second: MatchRoomBluetoothPeerID) {
            if first <= second {
                a = first; b = second
            } else {
                a = second; b = first
            }
        }
    }

    private struct MultilinkLink: Hashable {
        let pair: LinkPair
        let id: UUID
        let aChannel: UUID
        let bChannel: UUID

        init(initiator: MatchRoomBluetoothPeerID, target: MatchRoomBluetoothPeerID,
             channel: UUID, targetChannel: UUID) {
            pair = LinkPair(initiator, target)
            id = channel
            if initiator <= target {
                aChannel = channel
                bChannel = targetChannel
            } else {
                aChannel = targetChannel
                bChannel = channel
            }
        }

        func channel(for peer: MatchRoomBluetoothPeerID) -> UUID? {
            if pair.a == peer { return aChannel }
            if pair.b == peer { return bChannel }
            return nil
        }
    }

    private struct DirectedLink: Hashable {
        let from: MatchRoomBluetoothPeerID
        let to: MatchRoomBluetoothPeerID
    }

    private struct InFlightPacket {
        let sender: MatchRoomBluetoothPeerID
        let recipient: MatchRoomBluetoothPeerID
        let payload: Data
        let deliverAt: TimeInterval
        let order: UInt64
        let channel: MultilinkLink?

        init(sender: MatchRoomBluetoothPeerID, recipient: MatchRoomBluetoothPeerID, payload: Data,
             deliverAt: TimeInterval, order: UInt64, channel: MultilinkLink? = nil) {
            self.sender = sender
            self.recipient = recipient
            self.payload = payload
            self.deliverAt = deliverAt
            self.order = order
            self.channel = channel
        }
    }

    public let clock: any MatchRoomClock
    public var defaultMTU: MatchRoomBluetoothMTU
    public var baseLatency: TimeInterval
    public var jitterMax: TimeInterval

    /// 空中广播全量抓包记录（用于字节级审计发现载荷零泄漏）。
    public private(set) var capturedAdvertisements: [CapturedAdvertisement] = []
    /// 空中单播分片全量抓包记录（按精确接收方归档，用于字节级验证单播隔离）。
    public private(set) var capturedFragments: [CapturedWireFragment] = []

    private var rng: MatchRoomSeededGenerator
    private var drivers: [MatchRoomBluetoothPeerID: MatchRoomBluetoothSimulatedDriver] = [:]
    private var advertisements: [MatchRoomBluetoothPeerID: Advertisement] = [:]
    private var scanners: [MatchRoomBluetoothPeerID: MatchRoomBluetoothUUID] = [:]
    private var links: Set<LinkPair> = []
    private var multilinkLinks: Set<MultilinkLink> = []
    private var customMTUs: [LinkPair: MatchRoomBluetoothMTU] = [:]
    private var backpressuredDirections: Set<DirectedLink> = []
    private var silentDropDirections: Set<DirectedLink> = []
    private var lastDeliverAt: [DirectedLink: TimeInterval] = [:]
    private var inFlight: [InFlightPacket] = []
    private var nextPacketOrder: UInt64 = 1

    public init(clock: any MatchRoomClock,
                seed: UInt64 = 0xB1E0_0030,
                defaultMTU: MatchRoomBluetoothMTU = .typicalDLE,
                baseLatency: TimeInterval = 0.015,
                jitterMax: TimeInterval = 0.010) {
        self.clock = clock
        self.rng = MatchRoomSeededGenerator(seed: seed)
        self.defaultMTU = defaultMTU
        self.baseLatency = baseLatency
        self.jitterMax = jitterMax
    }

    public func register(_ driver: MatchRoomBluetoothSimulatedDriver) {
        driver.bus = self
        drivers[driver.peerID] = driver
    }

    public func setMTU(_ mtu: MatchRoomBluetoothMTU,
                       between first: MatchRoomBluetoothPeerID,
                       and second: MatchRoomBluetoothPeerID) {
        customMTUs[LinkPair(first, second)] = mtu
    }

    public func setBackpressure(_ blocked: Bool,
                                from sender: MatchRoomBluetoothPeerID,
                                to recipient: MatchRoomBluetoothPeerID) {
        let key = DirectedLink(from: sender, to: recipient)
        if blocked {
            backpressuredDirections.insert(key)
        } else {
            let wasBlocked = backpressuredDirections.remove(key) != nil
            if wasBlocked, let driver = drivers[sender], driver.adapterState == .poweredOn {
                let now = clock.now()
                driver.hostEngine?.driverDidBecomeReadyToWrite(to: recipient, at: now)
                driver.clientEngine?.driverDidBecomeReadyToWrite(at: now)
                let pair = LinkPair(sender, recipient)
                let channels = multilinkLinks.filter { $0.pair == pair }
                for channel in channels {
                    if let channelID = channel.channel(for: sender) {
                        driver.multilinkConnections[recipient]?[channelID]?.driverDidBecomeReadyToWrite(at: now)
                    }
                }
                if channels.isEmpty, let connection = driver.legacyMultilinkConnection(for: recipient) {
                    connection.driverDidBecomeReadyToWrite(at: now)
                }
            }
        }
    }

    public func setSilentDrop(_ dropping: Bool,
                              from sender: MatchRoomBluetoothPeerID,
                              to recipient: MatchRoomBluetoothPeerID) {
        let key = DirectedLink(from: sender, to: recipient)
        if dropping {
            silentDropDirections.insert(key)
        } else {
            silentDropDirections.remove(key)
        }
    }

    /// 注入无线硬断链：清除空中分片并立即通知双向断链。
    public func hardDisconnect(between first: MatchRoomBluetoothPeerID, and second: MatchRoomBluetoothPeerID) {
        let pair = LinkPair(first, second)
        let legacyRemoved = links.remove(pair) != nil
        let channels = multilinkLinks.filter { $0.pair == pair }
        guard legacyRemoved || !channels.isEmpty else { return }
        multilinkLinks.subtract(channels)
        inFlight.removeAll { LinkPair($0.sender, $0.recipient) == pair }
        lastDeliverAt.removeValue(forKey: DirectedLink(from: first, to: second))
        lastDeliverAt.removeValue(forKey: DirectedLink(from: second, to: first))
        let now = clock.now()
        if let firstDriver = drivers[first] {
            firstDriver.hostEngine?.driverDidDisconnectPeer(second, at: now)
            firstDriver.clientEngine?.driverDidDisconnectLink(peer: second, reason: .peerDisconnected, at: now)
        }
        if let secondDriver = drivers[second] {
            secondDriver.hostEngine?.driverDidDisconnectPeer(first, at: now)
            secondDriver.clientEngine?.driverDidDisconnectLink(peer: first, reason: .peerDisconnected, at: now)
        }
        for channel in channels {
            if let channelID = channel.channel(for: first) {
                drivers[first]?.multilinkConnections[second]?[channelID]?
                    .driverDidDisconnectLink(reason: .peerDisconnected, at: now)
            }
            if let channelID = channel.channel(for: second) {
                drivers[second]?.multilinkConnections[first]?[channelID]?
                    .driverDidDisconnectLink(reason: .peerDisconnected, at: now)
            }
        }
    }

    /// 注入本机蓝牙状态变化（例如 `poweredOff` / `unauthorized` / 恢复 `poweredOn`）。
    public func setAdapterState(_ state: MatchRoomBluetoothAdapterState, for peer: MatchRoomBluetoothPeerID) {
        guard let driver = drivers[peer] else { return }
        driver.adapterState = state
        let now = clock.now()
        if state != .poweredOn {
            advertisements.removeValue(forKey: peer)
            scanners.removeValue(forKey: peer)
            let affectedPeers = Set(links.compactMap { pair -> MatchRoomBluetoothPeerID? in
                if pair.a == peer { return pair.b }
                if pair.b == peer { return pair.a }
                return nil
            } + multilinkLinks.compactMap { link -> MatchRoomBluetoothPeerID? in
                if link.pair.a == peer { return link.pair.b }
                if link.pair.b == peer { return link.pair.a }
                return nil
            }).sorted()
            for remote in affectedPeers {
                links.remove(LinkPair(peer, remote))
                multilinkLinks = multilinkLinks.filter { $0.pair != LinkPair(peer, remote) }
                inFlight.removeAll { LinkPair($0.sender, $0.recipient) == LinkPair(peer, remote) }
                lastDeliverAt.removeValue(forKey: DirectedLink(from: peer, to: remote))
                lastDeliverAt.removeValue(forKey: DirectedLink(from: remote, to: peer))
            }
            // 先通知本机状态变化（本机立刻先交付 disableAndAbort），再通知对端断链。
            driver.hostEngine?.driverDidChangeAdapterState(state, at: now)
            driver.clientEngine?.driverDidChangeAdapterState(state, at: now)
            for connection in Array(driver.multilinkConnections.values.flatMap { $0.values }) {
                connection.driverDidChangeAdapterState(state, at: now)
            }
            for remote in affectedPeers {
                if let remoteDriver = drivers[remote] {
                    remoteDriver.hostEngine?.driverDidDisconnectPeer(peer, at: now)
                    remoteDriver.clientEngine?.driverDidDisconnectLink(peer: peer, reason: .peerDisconnected, at: now)
                    remoteDriver.multilinkConnections[peer]?.values.forEach {
                        $0.driverDidDisconnectLink(reason: .peerDisconnected, at: now)
                    }
                }
            }
        } else {
            driver.hostEngine?.driverDidChangeAdapterState(state, at: now)
            driver.clientEngine?.driverDidChangeAdapterState(state, at: now)
            for connection in Array(driver.multilinkConnections.values.flatMap { $0.values }) {
                connection.driverDidChangeAdapterState(state, at: now)
            }
        }
    }

    /// 投递所有在当前时刻 `clock.now()` 已到达的空中分片，并完成当前广播 ↔ 扫描匹配。
    public func pump() {
        let now = clock.now()
        matchAdvertisements(at: now)
        for _ in 0..<256 {
            let ready = inFlight
                .filter { $0.deliverAt <= now }
                .sorted { lhs, rhs in
                    if lhs.deliverAt != rhs.deliverAt { return lhs.deliverAt < rhs.deliverAt }
                    return lhs.order < rhs.order
                }
            if ready.isEmpty { break }
            let deliveredOrders = Set(ready.map(\.order))
            inFlight.removeAll { deliveredOrders.contains($0.order) }
            for packet in ready {
                guard let target = drivers[packet.recipient], target.adapterState == .poweredOn else { continue }
                if let channel = packet.channel {
                    guard multilinkLinks.contains(channel), let channelID = channel.channel(for: packet.recipient) else { continue }
                    target.multilinkConnections[packet.sender]?[channelID]?.driverDidReceiveFragment(packet.payload, at: now)
                } else {
                    guard links.contains(LinkPair(packet.sender, packet.recipient)) else { continue }
                    target.hostEngine?.driverDidReceiveFragment(packet.payload, from: packet.sender, at: now)
                    target.clientEngine?.driverDidReceiveFragment(packet.payload, from: packet.sender, at: now)
                    target.legacyMultilinkConnection(for: packet.sender)?.driverDidReceiveFragment(packet.payload, at: now)
                }
            }
            matchAdvertisements(at: now)
        }
    }

    /// 驱动总线上全部已挂载引擎推进一次周期并投递到期分片。
    public func stepAll() {
        let now = clock.now()
        pump()
        for peerID in drivers.keys.sorted() {
            guard let driver = drivers[peerID] else { continue }
            driver.hostEngine?.step(at: now)
            driver.clientEngine?.step(at: now)
            for connection in Array(driver.multilinkConnections.values.flatMap { $0.values }) {
                connection.step(at: now)
            }
        }
        pump()
    }

    /// 读取指定接收方曾经在空气中收到过的全部分片字节数组（便于单播隔离与防泄漏字节级扫描）。
    public func receivedWirePayloads(for recipient: MatchRoomBluetoothPeerID) -> [Data] {
        capturedFragments.filter { $0.recipient == recipient }.map(\.payload)
    }

    // MARK: 供驱动调用的内部接口

    fileprivate func startAdvertising(from peer: MatchRoomBluetoothPeerID,
                                      serviceUUID: MatchRoomBluetoothUUID,
                                      meta: MatchRoomBluetoothMeta) -> Bool {
        guard let metaData = try? meta.encode() else { return false }
        let adData = MatchRoomBluetoothDiscovery.encodeLegacyAdvertisement(serviceUUID: serviceUUID)
        advertisements[peer] = Advertisement(serviceUUID: serviceUUID, adData: adData, metaData: metaData)
        capturedAdvertisements.append(CapturedAdvertisement(advertiser: peer,
                                                            advertisementData: adData,
                                                            roomMetaData: metaData))
        return true
    }

    fileprivate func stopAdvertising(from peer: MatchRoomBluetoothPeerID) {
        advertisements.removeValue(forKey: peer)
    }

    fileprivate func startScanning(from peer: MatchRoomBluetoothPeerID,
                                   serviceUUID: MatchRoomBluetoothUUID) -> Bool {
        scanners[peer] = serviceUUID
        return true
    }

    fileprivate func stopScanning(from peer: MatchRoomBluetoothPeerID) {
        scanners.removeValue(forKey: peer)
    }

    fileprivate func openLink(from initiator: MatchRoomBluetoothPeerID,
                              to target: MatchRoomBluetoothPeerID) -> Bool {
        guard initiator != target,
              let initiatorDriver = drivers[initiator], initiatorDriver.adapterState == .poweredOn,
              let targetDriver = drivers[target], targetDriver.adapterState == .poweredOn else {
            return false
        }
        let pair = LinkPair(initiator, target)
        links.insert(pair)
        let now = clock.now()
        initiatorDriver.hostEngine?.driverDidConnectPeer(target, at: now)
        initiatorDriver.clientEngine?.driverDidConnectLink(target, at: now)
        initiatorDriver.legacyMultilinkConnection(for: target)?.driverDidConnectLink(at: now)
        targetDriver.hostEngine?.driverDidConnectPeer(initiator, at: now)
        targetDriver.clientEngine?.driverDidConnectLink(initiator, at: now)
        targetDriver.legacyMultilinkConnection(for: initiator)?.driverDidConnectLink(at: now)
        return true
    }

    fileprivate func openLink(multilink connection: MatchRoomBluetoothMultilinkConnection,
                              from initiator: MatchRoomBluetoothPeerID,
                              to target: MatchRoomBluetoothPeerID, targetChannel: UUID? = nil) -> Bool {
        guard initiator != target,
              let initiatorDriver = drivers[initiator], initiatorDriver.adapterState == .poweredOn,
              let targetDriver = drivers[target], targetDriver.adapterState == .poweredOn,
              initiatorDriver.multilinkConnections[target]?[connection.simulationChannel] === connection else {
            return false
        }
        let candidates = targetDriver.multilinkConnections[initiator]?.values.filter {
            $0.canAcceptSimulatedLink && (targetChannel == nil || $0.simulationChannel == targetChannel)
        } ?? []
        guard candidates.count == 1, let targetConnection = candidates.first else { return false }
        let link = MultilinkLink(initiator: initiator, target: target,
                                 channel: connection.simulationChannel,
                                 targetChannel: targetConnection.simulationChannel)
        multilinkLinks.insert(link)
        let now = clock.now()
        connection.driverDidConnectLink(at: now)
        targetConnection.driverDidConnectLink(at: now)
        return true
    }

    fileprivate func closeLink(from initiator: MatchRoomBluetoothPeerID,
                               to target: MatchRoomBluetoothPeerID) {
        let pair = LinkPair(initiator, target)
        guard links.remove(pair) != nil else { return }
        inFlight.removeAll { $0.channel == nil && LinkPair($0.sender, $0.recipient) == pair }
        lastDeliverAt.removeValue(forKey: DirectedLink(from: initiator, to: target))
        lastDeliverAt.removeValue(forKey: DirectedLink(from: target, to: initiator))
        let now = clock.now()
        if let targetDriver = drivers[target] {
            targetDriver.hostEngine?.driverDidDisconnectPeer(initiator, at: now)
            targetDriver.clientEngine?.driverDidDisconnectLink(peer: initiator, reason: .peerDisconnected, at: now)
            targetDriver.legacyMultilinkConnection(for: initiator)?
                .driverDidDisconnectLink(reason: .peerDisconnected, at: now)
        }
    }

    fileprivate func closeLink(multilink connection: MatchRoomBluetoothMultilinkConnection,
                               from initiator: MatchRoomBluetoothPeerID,
                               to target: MatchRoomBluetoothPeerID) {
        let pair = LinkPair(initiator, target)
        guard let link = multilinkLinks.first(where: {
            $0.pair == pair && $0.channel(for: initiator) == connection.simulationChannel
        }) else { return }
        multilinkLinks.remove(link)
        inFlight.removeAll { $0.channel == link }
        let now = clock.now()
        if let channel = link.channel(for: target) {
            drivers[target]?.multilinkConnections[initiator]?[channel]?
                .driverDidDisconnectLink(reason: .peerDisconnected, at: now)
        }
    }

    fileprivate func writeFragment(_ fragment: Data,
                                   from sender: MatchRoomBluetoothPeerID,
                                   to recipient: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        let pair = LinkPair(sender, recipient)
        if links.contains(pair) {
            return sendFragment(fragment, from: sender, to: recipient, channel: nil)
        }
        let candidates = multilinkLinks.filter { $0.pair == pair }
        guard candidates.count == 1, let channel = candidates.first else { return .unavailable }
        return sendFragment(fragment, from: sender, to: recipient, channel: channel)
    }

    fileprivate func writeFragment(multilink connection: MatchRoomBluetoothMultilinkConnection,
                                   _ fragment: Data, from sender: MatchRoomBluetoothPeerID,
                                   to recipient: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothWriteResult {
        let pair = LinkPair(sender, recipient)
        guard let channel = multilinkLinks.first(where: {
            $0.pair == pair && $0.channel(for: sender) == connection.simulationChannel
        }) else { return .unavailable }
        return sendFragment(fragment, from: sender, to: recipient, channel: channel)
    }

    private func sendFragment(_ fragment: Data, from sender: MatchRoomBluetoothPeerID,
                              to recipient: MatchRoomBluetoothPeerID,
                              channel: MultilinkLink?) -> MatchRoomBluetoothWriteResult {
        guard let targetDriver = drivers[recipient], targetDriver.adapterState == .poweredOn else {
            return .unavailable
        }
        let directed = DirectedLink(from: sender, to: recipient)
        if backpressuredDirections.contains(directed) { return .backpressured }
        capturedFragments.append(CapturedWireFragment(sender: sender, recipient: recipient, payload: fragment))
        if silentDropDirections.contains(directed) { return .accepted }
        let jitter: TimeInterval
        if jitterMax > 0 {
            let unit = Double(rng.next() & 0xFFFF) / Double(0xFFFF)
            jitter = unit * jitterMax
        } else {
            jitter = 0
        }
        let rawDeliverAt = clock.now() + max(0, baseLatency) + jitter
        let deliverAt = max(rawDeliverAt, lastDeliverAt[directed] ?? 0)
        lastDeliverAt[directed] = deliverAt
        let order = nextPacketOrder
        nextPacketOrder &+= 1
        inFlight.append(InFlightPacket(sender: sender, recipient: recipient, payload: fragment,
                                       deliverAt: deliverAt, order: order, channel: channel))
        return .accepted
    }

    fileprivate func mtu(between first: MatchRoomBluetoothPeerID,
                         and second: MatchRoomBluetoothPeerID) -> MatchRoomBluetoothMTU {
        customMTUs[LinkPair(first, second)] ?? defaultMTU
    }

    private func matchAdvertisements(at now: TimeInterval) {
        let scannerIDs = scanners.keys.sorted()
        let advertiserIDs = advertisements.keys.sorted()
        for scannerID in scannerIDs {
            guard let targetUUID = scanners[scannerID],
                  let scannerDriver = drivers[scannerID], scannerDriver.adapterState == .poweredOn else { continue }
            for advertiserID in advertiserIDs where advertiserID != scannerID {
                guard let ad = advertisements[advertiserID],
                      let decodedUUID = MatchRoomBluetoothDiscovery.decodeLegacyAdvertisementServiceUUID(ad.adData),
                      decodedUUID == targetUUID else { continue }
                guard case .success(let meta) = MatchRoomBluetoothMeta.decode(ad.metaData) else { continue }
                scannerDriver.clientEngine?.driverDidDiscoverHost(advertiserID, meta: meta, at: now)
                scannerDriver.hostEngine?.driverDidDiscoverPeer(advertiserID, meta: meta, at: now)
            }
        }
    }
}
