import Foundation
import DSCore

// MARK: - ADR-0031 MSRM v2 显式门控运行时会话（P3 多路 TCP + 实验性 BLE 桥 + P4 安全适配 + P5 只读投影 + P7 可选证据导出）
//
// 职责与边界：
// 1. 仅导入 `Foundation` 与 `DSCore`；不接触 `MatchRoomBridge`（桌面 v1 生产路径保持零改动）、
//    `CoreBridge`、`DSClient`、`ControlWord`、`RadioProbe` 或任何 UI/网络/系统蓝牙框架。
// 2. 显式门控（`RoomV2RuntimeGate` 与 `MatchRoomMultilinkBluetoothGate`）：
//    - 会话门控默认 `.disabled`（fail-closed），绝不隐式激活任何套接字或会话；
//      只有显式开启 `.experimentalLoopbackOrLAN` 时才允许建房、入房或建立连接；
//    - 实验性 BLE 链路桥额外要求 `MatchRoomMultilinkBluetoothGate.experimentalBridgeOptIn`（默认 `.productionDisabled`），
//      适配器断电 / 撤权 / 断链仅摘除 BLE 路径，绝不伪造急停，也不中断健康 TCP 路径。
// 3. 安全底线（不可妥协）：
//    - Space 全场急停经 `MatchRoomSafetyAdapter` 先同步执行本机急停锁存与安全失能，
//      释放全部安全锁后再经 P3 多路链路（含 BLE 队首优先队列）扇出；绝不提供或接受远程复位与远程强制使能；
//    - 持有活跃 `.bluetooth`（或 TCP）路径的已连通对端即使处于 `.unknown` 修订确认态，仍留在房主 Space 急停转发集合中（#688）；
//    - Return（本机失能）与房主中止本局（host-abort）绝不升级为全场急停，绝不锁存急停或发送急停帧；
//    - 房主失联或权威证据过期时，P5 投影按 #611 清除展示 Ready，只读不篡改底层状态；
//    - 单调时钟（`clock`）与墙钟（`wallClockNow` / `updatedAtMs`）严格分域（#583），单调时间绝不写入 `updatedAtMs`。
// 4. 锁纪律：`stateLock` 为纯叶子锁，仅保护纯内存元数据，绝不在持有 `stateLock` 时调用 P3 适配器、TCP 传输、
//    BLE 链路桥/连接、P4 安全适配层或 P7 磁盘导出，彻底杜绝与 P3 `deliveryLock` / BLE `lock` / P4 `actuationLock` 的锁序反转。

/// MSRM v2 运行时会话的显式门控。
/// 默认 `.disabled`（fail-closed），确保 v2 运行时不会在未显式选择的情况下激活。
public enum RoomV2RuntimeGate: String, Equatable, Hashable, Sendable {
    /// 默认关闭：拒绝建房、入房及所有网络与链路激活。
    case disabled
    /// 显式启用的实验性回环或局域网会话模式（不影响桌面 v1 生产默认路径）。
    case experimentalLoopbackOrLAN
}

/// 运行时会话的当前角色。
public enum RoomV2RuntimeRole: String, Equatable, Hashable, Sendable {
    case idle
    case host
    case member
}

/// 运行时会话的结构化错误。
public enum RoomV2RuntimeError: Error, Equatable, Sendable {
    case gateDisabled
    case alreadyActive
    case notActive
    case wrongRole(expected: RoomV2RuntimeRole)
    case invalidConfiguration(String)
    case invalidDisplayName(String)
    case invalidEndpoint(String)
    case transportFailed(String)
    case p7ExporterNotAttached
    case exportFailed(RoomP7ExportError)
}

/// 房主建房结果。
public struct RoomV2HostSessionInfo: Equatable, Sendable {
    public let roomID: MatchRoomID
    public let roomCode: MatchRoomCode
    public let endpoint: MatchRoomTransportEndpoint?
    public let localMemberID: MatchRoomMemberID
    public let membershipID: MatchRoomMultilinkProtocol.MembershipID

    public init(
        roomID: MatchRoomID,
        roomCode: MatchRoomCode,
        endpoint: MatchRoomTransportEndpoint?,
        localMemberID: MatchRoomMemberID,
        membershipID: MatchRoomMultilinkProtocol.MembershipID
    ) {
        self.roomID = roomID
        self.roomCode = roomCode
        self.endpoint = endpoint
        self.localMemberID = localMemberID
        self.membershipID = membershipID
    }
}

/// 成员端单条链路的唯一句柄，用于多路管理与可控单路断开测试。
public struct RoomV2MemberPathHandle: Hashable, Sendable {
    public let kind: MatchRoomMultilinkPath.Kind
    public let instanceID: UInt64

    public init(kind: MatchRoomMultilinkPath.Kind, instanceID: UInt64) {
        self.kind = kind
        self.instanceID = instanceID
    }
}

/// 成员入房启动结果。
public struct RoomV2MemberJoinInfo: Equatable, Sendable {
    public let roomCode: MatchRoomCode
    public let membershipID: MatchRoomMultilinkProtocol.MembershipID
    public let initialPath: RoomV2MemberPathHandle?

    public init(
        roomCode: MatchRoomCode,
        membershipID: MatchRoomMultilinkProtocol.MembershipID,
        initialPath: RoomV2MemberPathHandle?
    ) {
        self.roomCode = roomCode
        self.membershipID = membershipID
        self.initialPath = initialPath
    }
}

/// 实验性 BLE 链路桥的显式门控配置（默认 fail-closed，绝不隐式激活任何蓝牙传输）。
/// 仅用于软件契约与三链路（TCP 以太网 + TCP Wi-Fi + 实验性 BLE 桥）融合验证，
/// 不宣称物理 Windows BLE（#552）或实体机器人台架已通过验证。
public struct RoomV2BLEBridgeConfiguration: Sendable, Hashable {
    /// 显式 BLE 桥接门控；默认 `.productionDisabled`（fail-closed），仅显式指定 `.experimentalBridgeOptIn` 时放行。
    public var gate: MatchRoomMultilinkBluetoothGate
    /// BLE 链路队列与超时护栏（原型暂定值，非真实硬件核定期限）。
    public var limits: MatchRoomMultilinkBLEBridgeLimits
    /// 房主端启用 BLE 桥时是否启动 RoomMeta v2 广播（默认 `false`）。
    public var startAdvertising: Bool
    /// 成员端接入 BLE 路径时是否启动扫描（默认 `false`）。
    public var startScanning: Bool
    /// 成员端接入 BLE 路径时是否自动调用 `connection.open()`（默认 `true`）。
    public var autoOpen: Bool
    /// 成员端连接的远端房主 BLE 对端标识（默认 `1`）。
    public var peerID: MatchRoomBluetoothPeerID
    /// 每次 `poll` 推进 BLE 桥冲刷时每个活跃对端的最大分片数（默认 `64`）。
    public var maxFlushChunksPerPeer: Int

    public init(
        gate: MatchRoomMultilinkBluetoothGate = .productionDisabled,
        limits: MatchRoomMultilinkBLEBridgeLimits = MatchRoomMultilinkBLEBridgeLimits(),
        startAdvertising: Bool = false,
        startScanning: Bool = false,
        autoOpen: Bool = true,
        peerID: MatchRoomBluetoothPeerID = MatchRoomBluetoothPeerID(rawValue: 1),
        maxFlushChunksPerPeer: Int = 64
    ) {
        self.gate = gate
        self.limits = limits
        self.startAdvertising = startAdvertising
        self.startScanning = startScanning
        self.autoOpen = autoOpen
        self.peerID = peerID
        self.maxFlushChunksPerPeer = maxFlushChunksPerPeer
    }
}

/// 显式门控的 MSRM v2 统一运行时会话控制器（支持房主与成员两种角色）。
public final class RoomV2RuntimeSession: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// 显式门控；默认 `.disabled`（fail-closed）。
        public var gate: RoomV2RuntimeGate
        /// 暂定实验/回环多路时间参数（非真实多机网络核定默认值）。
        public var timings: MatchRoomMultilinkAggregator.Timings
        public var queueLimits: MatchRoomMultilinkPath.Limits
        public var dedupWindow: Int
        public var handshakeTimeout: TimeInterval
        public var connectTimeout: TimeInterval
        public var sendTimeoutMs: Int
        /// 单调时钟：仅服务于在线性、心跳与时效判定，绝不写入任何 `updatedAtMs`（#583）。
        public var clock: any MatchRoomClock
        /// 墙钟（Unix 秒）：仅用于生成 P5 视图的 `updatedAtMs`，绝不参与安全或超时判定（#583）。
        public var wallClockNow: @Sendable () -> TimeInterval
        public var random: MatchRoomRandomSource
        public var localDeviceID: String?
        public var localOS: RoomViewOS
        public var localRobotLinkKind: RoomV2RobotInput.LinkKind?
        /// 远端安全报告时效上限；无核定值前默认 `nil`（仅按对端在线性判定）。
        public var reportLifetime: TimeInterval?
        /// 急停出站派发模式：默认 `.asyncBackground` 隔离慢链路，确保本机停机优先。
        public var emergencyDispatchMode: MatchRoomSafetyDispatchMode
        /// 是否同步向外部 `onSafetyTrace` 派发轨迹回调（默认 `false` 异步派发，避免阻塞本机停机）。
        public var synchronousSafetyTrace: Bool

        public init(
            gate: RoomV2RuntimeGate = .disabled,
            timings: MatchRoomMultilinkAggregator.Timings = MatchRoomMultilinkAggregator.Timings(
                heartbeatInterval: 0.2,
                proofLifetime: 0.6,
                peerTimeout: 1.5,
                stateConfirmationTimeout: 1.0
            ),
            queueLimits: MatchRoomMultilinkPath.Limits = MatchRoomMultilinkPath.Limits(
                maxFrames: 64,
                maxBytes: 65_536,
                maxAge: 2.0
            ),
            dedupWindow: Int = 64,
            handshakeTimeout: TimeInterval = 6.0,
            connectTimeout: TimeInterval = 1.0,
            sendTimeoutMs: Int = 250,
            clock: any MatchRoomClock = MatchRoomSystemClock(),
            wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
            random: MatchRoomRandomSource = .system,
            localDeviceID: String? = nil,
            localOS: RoomViewOS = RoomLocalOSDetector.current(),
            localRobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
            reportLifetime: TimeInterval? = nil,
            emergencyDispatchMode: MatchRoomSafetyDispatchMode = .asyncBackground,
            synchronousSafetyTrace: Bool = false
        ) {
            self.gate = gate
            self.timings = timings
            self.queueLimits = queueLimits
            self.dedupWindow = dedupWindow
            self.handshakeTimeout = handshakeTimeout
            self.connectTimeout = connectTimeout
            self.sendTimeoutMs = sendTimeoutMs
            self.clock = clock
            self.wallClockNow = wallClockNow
            self.random = random
            self.localDeviceID = localDeviceID
            self.localOS = localOS
            self.localRobotLinkKind = localRobotLinkKind
            self.reportLifetime = reportLifetime
            self.emergencyDispatchMode = emergencyDispatchMode
            self.synchronousSafetyTrace = synchronousSafetyTrace
        }

        fileprivate func validate() throws {
            guard timings.isValid else {
                throw RoomV2RuntimeError.invalidConfiguration("invalid multilink timings")
            }
            guard queueLimits.isValid else {
                throw RoomV2RuntimeError.invalidConfiguration("invalid multilink queue limits")
            }
            guard dedupWindow > 0 else {
                throw RoomV2RuntimeError.invalidConfiguration("dedupWindow must be > 0")
            }
            guard handshakeTimeout.isFinite, handshakeTimeout > 0 else {
                throw RoomV2RuntimeError.invalidConfiguration("handshakeTimeout must be finite and > 0")
            }
            guard connectTimeout.isFinite, connectTimeout > 0 else {
                throw RoomV2RuntimeError.invalidConfiguration("connectTimeout must be finite and > 0")
            }
            guard sendTimeoutMs > 0 else {
                throw RoomV2RuntimeError.invalidConfiguration("sendTimeoutMs must be > 0")
            }
        }
    }

    private enum ActiveRuntime {
        case idle
        case starting
        case host(MatchRoomMultilinkHostAdapter, MatchRoomVersionedHostTransport?)
        case member(MatchRoomMultilinkMemberAdapter)
    }

    private struct P7StateDigest: Equatable {
        let revision: UInt64
        let fingerprint: UInt32
        let matchID: UInt32
        let phase: MatchRoomMultilinkProtocol.Phase?
    }

    private struct P7LinkKey: Hashable {
        let peer: UInt32
        let kind: MatchRoomMultilinkPath.Kind
        let instanceID: UInt64
    }

    private struct HostBLEBridgeState {
        let bridge: MatchRoomMultilinkBLEBridge
        let ownedBySession: Bool
        let maxFlushChunksPerPeer: Int
        let previousOnEvent: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    }

    private struct HostBLEPeerRecord {
        let connection: MatchRoomMultilinkBLEBridgeConnection
        let generation: UInt64?
        let instanceID: UInt64
    }

    private struct MemberBLEPathState {
        let bridge: MatchRoomMultilinkBLEBridge
        let connection: MatchRoomMultilinkBLEBridgeConnection
        let peerID: MatchRoomBluetoothPeerID
        let ownedBySession: Bool
        let maxFlushChunksPerPeer: Int
    }

    private struct MemberBLEBridgeHook {
        let bridge: MatchRoomMultilinkBLEBridge
        let previousOnEvent: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    }

    private struct BLEPollTarget {
        let bridge: MatchRoomMultilinkBLEBridge
        let maxFlushChunksPerPeer: Int
    }

    /// 保证并发 TCP 读线程采样 `engine.now()` 绝不领先于正在进入 `adapter.poll(at:)` 的时间戳，
    /// 彻底消除多核调度下微秒级时序竞态引发的误报 `heartbeatExpired`（`now < lastFreshPeerAt`），
    /// 同时严格保持单调不减。仅用于单调时钟域，绝不参与墙钟（#583）。
    private final class SessionAdapterClock: MatchRoomClock, @unchecked Sendable {
        private let upstream: any MatchRoomClock
        private let lock = NSLock()
        private var lastReturned: TimeInterval?
        private var activePollCeiling: TimeInterval?

        init(upstream: any MatchRoomClock) {
            self.upstream = upstream
        }

        func now() -> TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            let raw = upstream.now()
            guard raw.isFinite else { return raw }
            var candidate = raw
            if let ceiling = activePollCeiling, candidate > ceiling {
                candidate = ceiling
            }
            if let prev = lastReturned, candidate < prev {
                candidate = prev
            }
            lastReturned = candidate
            return candidate
        }

        func beginPoll(explicitNow: TimeInterval?) -> TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            let raw = explicitNow ?? upstream.now()
            guard raw.isFinite else { return raw }
            let effective: TimeInterval
            if explicitNow != nil {
                effective = raw
            } else if let prev = lastReturned, raw < prev {
                effective = prev
            } else {
                effective = raw
            }
            if let prev = lastReturned {
                lastReturned = max(prev, effective)
            } else {
                lastReturned = effective
            }
            activePollCeiling = effective
            return effective
        }

        func endPoll() {
            lock.lock()
            activePollCeiling = nil
            lock.unlock()
        }

        func reset() {
            lock.lock()
            lastReturned = nil
            activePollCeiling = nil
            lock.unlock()
        }
    }

    public let configuration: Configuration
    public let safetyAdapter: MatchRoomSafetyAdapter
    public var gate: RoomV2RuntimeGate { configuration.gate }

    private let adapterClock: SessionAdapterClock
    private let pollLock = NSLock()
    private let stateLock = NSLock()
    private let traceDispatchQueue = DispatchQueue(label: "matchsticks.driverstaion.room-v2-runtime-trace", qos: .utility)

    // 以下状态均受 stateLock 保护；绝不持 stateLock 调用适配器、传输层、安全适配层或磁盘导出。
    private var activeRuntime: ActiveRuntime = .idle
    private var localDisplayNameValue: String?
    private var localMembershipIDValue: MatchRoomMultilinkProtocol.MembershipID?
    private var knownHostMembershipID: MatchRoomMultilinkProtocol.MembershipID?
    private var memberSafetyActivated = false
    private var lastMemberAttachmentID: UInt64 = 0
    private var nextMatchSequence: UInt32 = 1
    private var lastAdapterPollAt: TimeInterval?

    private var memberConnections: [RoomV2MemberPathHandle: any MatchRoomMultilinkLinkConnection] = [:]
    private var retiredMemberTCPConnections: [MatchRoomTCPMultilinkConnection] = []
    private var nextMemberInstanceByKind: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
    private var nextHostInstanceByKind: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
    private var hostBLEBridgeState: HostBLEBridgeState?
    private var hostBLEConnections: [MatchRoomBluetoothPeerID: HostBLEPeerRecord] = [:]
    private var memberBLEPaths: [RoomV2MemberPathHandle: MemberBLEPathState] = [:]
    private var memberBLEBridgeHooks: [ObjectIdentifier: MemberBLEBridgeHook] = [:]

    private var peerDirectory: [MatchRoomMemberID: RoomV2PeerIdentity] = [:]
    private var peerReports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:]
    private var hostPeerAttachments: [MatchRoomMemberID: (membershipID: MatchRoomMultilinkProtocol.MembershipID, attachmentID: UInt64)] = [:]
    private var p7ExporterValue: RoomP7EvidenceExporter?

    // P7 结构化变化去重状态（避免重复 poll 刷出重复的 station/ready/state/link/presence/iface 事件）
    private var lastP7StateDigest: P7StateDigest?
    private var lastP7Stations: [MatchRoomMemberID: AllianceStation?] = [:]
    private var lastP7ReadyMembers: Set<MatchRoomMemberID> = []
    private var lastP7LinkStates: [P7LinkKey: MatchRoomMultilinkPath.State] = [:]
    private var lastP7Presence: [MatchRoomMemberID: MatchRoomMultilinkPresence] = [:]
    private var lastP7BLEIfaceAvailable: Bool?
    private var pendingLatchIncidents: [MatchRoomEmergencyIncident?] = []

    private var safetyTraceCallback: (@Sendable (MatchRoomSafetyTraceEvent) -> Void)?
    private var multilinkEffectsCallback: (@Sendable ([MatchRoomMultilinkEffect]) -> Void)?
    private var bleBridgeEventCallback: (@Sendable (MatchRoomMultilinkBLEBridgeEvent) -> Void)?

    public var onSafetyTrace: (@Sendable (MatchRoomSafetyTraceEvent) -> Void)? {
        get { withStateLock { safetyTraceCallback } }
        set { withStateLock { safetyTraceCallback = newValue } }
    }

    public var onMultilinkEffects: (@Sendable ([MatchRoomMultilinkEffect]) -> Void)? {
        get { withStateLock { multilinkEffectsCallback } }
        set { withStateLock { multilinkEffectsCallback = newValue } }
    }

    /// 可选的实验性 BLE 链路桥事件回调（绝不在持 `stateLock` 时触发）。
    public var onBLEBridgeEvent: (@Sendable (MatchRoomMultilinkBLEBridgeEvent) -> Void)? {
        get { withStateLock { bleBridgeEventCallback } }
        set { withStateLock { bleBridgeEventCallback = newValue } }
    }

    public init(
        configuration: Configuration = Configuration(),
        safetySink: any MatchRoomLocalSafetySink,
        p7Exporter: RoomP7EvidenceExporter? = nil
    ) {
        self.configuration = configuration
        self.p7ExporterValue = p7Exporter
        let wrappedClock = SessionAdapterClock(upstream: configuration.clock)
        self.adapterClock = wrappedClock
        // 安全适配层始终开启内部同步轨迹以便按真实执行顺序采集 O(1) P7 事件；
        // 对外 `onSafetyTrace` 仍遵守 `configuration.synchronousSafetyTrace` 异步/同步策略。
        self.safetyAdapter = MatchRoomSafetyAdapter(
            sink: safetySink,
            transportPort: nil,
            dispatchMode: configuration.emergencyDispatchMode,
            synchronousTrace: true,
            now: { wrappedClock.now() },
            wallClockNow: configuration.wallClockNow
        )
        self.safetyAdapter.setTraceObserver { [weak self] event in
            self?.handleSafetyTrace(event)
        }
    }

    deinit {
        stop()
    }

    // MARK: - 只读状态查询

    public var role: RoomV2RuntimeRole {
        withStateLock {
            switch activeRuntime {
            case .host: return .host
            case .member: return .member
            case .idle, .starting: return .idle
            }
        }
    }

    public var isActive: Bool {
        withStateLock {
            switch activeRuntime {
            case .host, .member: return true
            case .idle, .starting: return false
            }
        }
    }

    public var roomID: MatchRoomID? {
        switch currentAdapter() {
        case .host(let host, _): return host.roomID
        case .member(let member): return member.projectionSnapshot().roomID
        case .idle, .starting: return nil
        }
    }

    public var roomCode: MatchRoomCode? {
        switch currentAdapter() {
        case .host(let host, _): return host.roomCode
        case .member(let member): return member.roomCode
        case .idle, .starting: return nil
        }
    }

    public var localMemberID: MatchRoomMemberID? {
        switch currentAdapter() {
        case .host(let host, _): return host.localMemberID
        case .member(let member): return member.localMemberID
        case .idle, .starting: return nil
        }
    }

    public var hostEndpoint: MatchRoomTransportEndpoint? {
        switch currentAdapter() {
        case .host(_, let transport): return transport?.boundEndpoint
        case .member, .idle, .starting: return nil
        }
    }

    public var confirmedState: MatchRoomMultilinkProtocol.State? {
        switch currentAdapter() {
        case .host(let host, _): return host.confirmedState
        case .member(let member): return member.confirmedState
        case .idle, .starting: return nil
        }
    }

    public var localSnapshot: MatchRoomMultilinkPeerSnapshot? {
        switch currentAdapter() {
        case .host(let host, _): return host.localSnapshot
        case .member(let member): return member.localSnapshot
        case .idle, .starting: return nil
        }
    }

    public func pathSnapshots(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot] {
        switch currentAdapter() {
        case .host(let host, _): return host.pathSnapshots(for: memberID)
        case .member(let member): return memberID == .host ? member.pathSnapshots() : []
        case .idle, .starting: return []
        }
    }

    public func readOnlySafetySnapshot() -> MatchRoomEmergencyReadOnlyState {
        safetyAdapter.readOnlySafetySnapshot()
    }

    /// 当前房主端挂载的实验性 BLE 链路桥（未启用或非房主角色时为 `nil`）。
    public var hostBLEBridge: MatchRoomMultilinkBLEBridge? {
        withStateLock { hostBLEBridgeState?.bridge }
    }

    /// 查询成员端指定 `.bluetooth` 路径句柄背后的实验性 BLE 链路桥。
    public func memberBLEBridge(for handle: RoomV2MemberPathHandle) -> MatchRoomMultilinkBLEBridge? {
        withStateLock { memberBLEPaths[handle]?.bridge }
    }

    public var transportResourcesIdle: Bool {
        let (transport, activeTCP, retiredTCP, hostBLE, memberBLEBridges): (
            MatchRoomVersionedHostTransport?,
            [MatchRoomTCPMultilinkConnection],
            [MatchRoomTCPMultilinkConnection],
            MatchRoomMultilinkBLEBridge?,
            [MatchRoomMultilinkBLEBridge]
        ) = withStateLock {
            let t: MatchRoomVersionedHostTransport?
            if case .host(_, let hostTransport) = activeRuntime {
                t = hostTransport
            } else {
                t = nil
            }
            let active = memberConnections.values.compactMap { $0 as? MatchRoomTCPMultilinkConnection }
            let bleBridges = Array(memberBLEPaths.values.map(\.bridge))
            return (t, active, retiredMemberTCPConnections, hostBLEBridgeState?.bridge, bleBridges)
        }
        if let transport, !transport.resources.isIdle { return false }
        for conn in activeTCP where !conn.resources.isIdle { return false }
        for conn in retiredTCP where !conn.resources.isIdle { return false }
        if let hostBLE, !hostBLE.isStopped { return false }
        for bridge in memberBLEBridges where !bridge.isStopped { return false }
        return true
    }

    public func setP7Exporter(_ exporter: RoomP7EvidenceExporter?) {
        withStateLock { p7ExporterValue = exporter }
    }

    public func setPeerIdentity(_ identity: RoomV2PeerIdentity, for memberID: MatchRoomMemberID) {
        withStateLock { peerDirectory[memberID] = identity }
    }

    public func flushSafetyQueuesForTest() {
        safetyAdapter.flushTransportQueueForTest()
        safetyAdapter.flushTraceQueueForTest()
        traceDispatchQueue.sync {}
    }

    // MARK: - 1. 建房（Host）

    @discardableResult
    public func createHost(
        displayName: String,
        roomID: MatchRoomID? = nil,
        roomCode: MatchRoomCode? = nil,
        membershipID: MatchRoomMultilinkProtocol.MembershipID? = nil,
        binding: MatchRoomTransportBinding = .loopback,
        port: UInt16 = 0,
        startTransport: Bool = true,
        pathClassifier: ((MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)? = nil
    ) throws -> RoomV2HostSessionInfo {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        try configuration.validate()
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MatchRoomText.isValidName(trimmedName) else {
            throw RoomV2RuntimeError.invalidDisplayName(displayName)
        }

        try reserveStartSlot()
        do {
            var rng = configuration.random
            let resolvedRoomID = roomID ?? rng.roomID()
            guard resolvedRoomID.rawValue != 0 else {
                throw RoomV2RuntimeError.invalidConfiguration("roomID must be non-zero")
            }
            let resolvedCode = roomCode ?? rng.roomCode()
            let resolvedMembership = membershipID ?? MatchRoomMultilinkProtocol.MembershipID.random(using: &rng)

            adapterClock.reset()
            let hostAdapter = MatchRoomMultilinkHostAdapter(
                roomID: resolvedRoomID,
                roomCode: resolvedCode,
                localMembershipID: resolvedMembership,
                timings: configuration.timings,
                queueLimits: configuration.queueLimits,
                dedupWindow: configuration.dedupWindow,
                clock: adapterClock,
                localDisplayName: trimmedName
            )
            hostAdapter.onEffects = { [weak self] effects in
                self?.handleHostEffects(effects)
            }

            var hostTransport: MatchRoomVersionedHostTransport?
            var boundEndpoint: MatchRoomTransportEndpoint?
            if startTransport {
                let classifier = pathClassifier ?? { _ in .ethernet }
                let transport = MatchRoomVersionedHostTransport(
                    binding: binding,
                    port: port,
                    multilink: hostAdapter,
                    handshakeTimeout: configuration.handshakeTimeout,
                    pathClassifier: classifier
                )
                do {
                    boundEndpoint = try transport.start()
                } catch {
                    hostAdapter.stop()
                    throw RoomV2RuntimeError.transportFailed("\(error)")
                }
                hostTransport = transport
            }

            withStateLock {
                activeRuntime = .host(hostAdapter, hostTransport)
                localDisplayNameValue = trimmedName
                localMembershipIDValue = resolvedMembership
                knownHostMembershipID = resolvedMembership
                memberSafetyActivated = false
                lastMemberAttachmentID = 1
                nextMatchSequence = 1
                lastAdapterPollAt = nil
                nextMemberInstanceByKind.removeAll()
                nextHostInstanceByKind.removeAll()
                resetP7TrackersLocked()
                peerReports.removeAll()
                hostPeerAttachments.removeAll()
            }

            safetyAdapter.setTransportPort(MatchRoomMultilinkSafetyPort(host: hostAdapter))
            safetyAdapter.activateHostRoom(
                roomID: resolvedRoomID,
                membershipID: MatchRoomMembershipID(resolvedMembership),
                attachmentID: 1
            )

            recordP7(.room(state: .inRoom, role: .host, memberID: Int(MatchRoomMemberID.host.rawValue), attachmentID: 1))
            syncP7FromSnapshot(hostAdapter.projectionSnapshot())

            return RoomV2HostSessionInfo(
                roomID: resolvedRoomID,
                roomCode: resolvedCode,
                endpoint: boundEndpoint,
                localMemberID: .host,
                membershipID: resolvedMembership
            )
        } catch {
            releaseFailedStartSlot()
            throw error
        }
    }

    // MARK: - 2. 入房（Member）

    @discardableResult
    public func joinMember(
        roomCode: MatchRoomCode,
        displayName: String,
        endpoint: MatchRoomTransportEndpoint? = nil,
        binding: MatchRoomTransportBinding = .loopback,
        pathKind: MatchRoomMultilinkPath.Kind = .ethernet,
        membershipID: MatchRoomMultilinkProtocol.MembershipID? = nil
    ) throws -> RoomV2MemberJoinInfo {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        try configuration.validate()
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MatchRoomText.isValidName(trimmedName) else {
            throw RoomV2RuntimeError.invalidDisplayName(displayName)
        }
        if let endpoint {
            guard endpoint.isValid, endpoint.port != 0 else {
                throw RoomV2RuntimeError.invalidEndpoint("\(endpoint.host):\(endpoint.port)")
            }
            guard pathKind != .bluetooth else {
                throw RoomV2RuntimeError.invalidConfiguration("TCP connection pathKind cannot be bluetooth")
            }
        }

        try reserveStartSlot()
        do {
            var rng = configuration.random
            let resolvedMembership = membershipID ?? MatchRoomMultilinkProtocol.MembershipID.random(using: &rng)
            adapterClock.reset()
            let memberAdapter = MatchRoomMultilinkMemberAdapter(
                roomCode: roomCode,
                displayName: trimmedName,
                localMembershipID: resolvedMembership,
                timings: configuration.timings,
                queueLimits: configuration.queueLimits,
                dedupWindow: configuration.dedupWindow,
                clock: adapterClock
            )
            memberAdapter.onEffects = { [weak self] effects in
                self?.handleMemberEffects(effects)
            }

            withStateLock {
                activeRuntime = .member(memberAdapter)
                localDisplayNameValue = trimmedName
                localMembershipIDValue = resolvedMembership
                knownHostMembershipID = nil
                memberSafetyActivated = false
                lastMemberAttachmentID = 0
                lastAdapterPollAt = nil
                nextMemberInstanceByKind.removeAll()
                nextHostInstanceByKind.removeAll()
                resetP7TrackersLocked()
                peerReports.removeAll()
                hostPeerAttachments.removeAll()
            }

            safetyAdapter.setTransportPort(MatchRoomMultilinkSafetyPort(member: memberAdapter))
            safetyAdapter.beginJoiningRoom()
            recordP7(.room(state: .joining, role: .member, memberID: 0, attachmentID: 1))

            var initialHandle: RoomV2MemberPathHandle?
            if let endpoint {
                do {
                    initialHandle = try connectMemberPath(endpoint: endpoint, binding: binding, kind: pathKind)
                } catch {
                    stop()
                    throw error
                }
            }

            return RoomV2MemberJoinInfo(
                roomCode: roomCode,
                membershipID: resolvedMembership,
                initialPath: initialHandle
            )
        } catch {
            releaseFailedStartSlot()
            throw error
        }
    }

    // MARK: - 3. 多路链路接入与单路可控断开

    /// 成员端新增一条真实 TCP 多路链路（例如在已有 Ethernet 基础上并联 Wi-Fi，或全断后以新实例号重连）。
    @discardableResult
    public func connectMemberPath(
        endpoint: MatchRoomTransportEndpoint,
        binding: MatchRoomTransportBinding = .loopback,
        kind: MatchRoomMultilinkPath.Kind
    ) throws -> RoomV2MemberPathHandle {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard endpoint.isValid, endpoint.port != 0 else {
            throw RoomV2RuntimeError.invalidEndpoint("\(endpoint.host):\(endpoint.port)")
        }
        guard kind != .bluetooth else {
            throw RoomV2RuntimeError.invalidConfiguration("TCP pathKind cannot be bluetooth")
        }
        guard case .member(let memberAdapter) = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .member) : RoomV2RuntimeError.notActive
        }

        let connection: MatchRoomTCPMultilinkConnection
        do {
            connection = try MatchRoomTCPMultilinkConnection.connect(
                endpoint: endpoint,
                binding: binding,
                connectTimeout: configuration.connectTimeout,
                sendTimeoutMs: configuration.sendTimeoutMs,
                handshakeTimeout: configuration.handshakeTimeout
            )
        } catch {
            throw RoomV2RuntimeError.transportFailed("\(error)")
        }

        let instanceID = allocateMemberInstanceID(for: kind)
        let handle = RoomV2MemberPathHandle(kind: kind, instanceID: instanceID)
        withStateLock {
            memberConnections[handle] = connection
        }

        recordP7(.link(
            peer: Int(MatchRoomMemberID.host.rawValue),
            kind: RoomP7LinkKind(multilinkKind: kind),
            inst: Int(clamping: instanceID),
            state: .connecting,
            reason: "tcpDial"
        ))

        memberAdapter.attach(connection, kind: kind, instanceID: instanceID, at: adapterClock.now())
        connection.start()
        return handle
    }

    /// 成员端接入自定义或内存/原型链路连接（不限定 TCP）。
    @discardableResult
    public func attachMemberLink(
        _ connection: any MatchRoomMultilinkLinkConnection,
        kind: MatchRoomMultilinkPath.Kind,
        instanceID: UInt64? = nil,
        at now: TimeInterval? = nil
    ) throws -> RoomV2MemberPathHandle {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard case .member(let memberAdapter) = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .member) : RoomV2RuntimeError.notActive
        }
        let resolvedInstance = instanceID ?? allocateMemberInstanceID(for: kind)
        let handle = RoomV2MemberPathHandle(kind: kind, instanceID: resolvedInstance)
        withStateLock {
            memberConnections[handle] = connection
            if let existing = nextMemberInstanceByKind[kind], existing < resolvedInstance {
                nextMemberInstanceByKind[kind] = resolvedInstance
            } else if nextMemberInstanceByKind[kind] == nil {
                nextMemberInstanceByKind[kind] = resolvedInstance
            }
        }
        memberAdapter.attach(connection, kind: kind, instanceID: resolvedInstance, at: now ?? adapterClock.now())
        return handle
    }

    /// 房主端接入自定义或内存/原型链路连接。
    public func attachHostLink(
        _ connection: any MatchRoomMultilinkLinkConnection,
        kind: MatchRoomMultilinkPath.Kind,
        instanceID: UInt64? = nil,
        at now: TimeInterval? = nil
    ) throws {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard case .host(let hostAdapter, _) = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .host) : RoomV2RuntimeError.notActive
        }
        let resolvedInstance = instanceID ?? allocateHostInstanceID(for: kind)
        hostAdapter.attach(connection, kind: kind, instanceID: resolvedInstance, at: now ?? adapterClock.now())
    }

    /// 断开成员端单条指定链路（不停止整个会话，也不影响其余健康链路）。
    @discardableResult
    public func dropMemberPath(_ handle: RoomV2MemberPathHandle) -> Bool {
        let removed: (
            connection: any MatchRoomMultilinkLinkConnection,
            bleState: MemberBLEPathState?,
            detachedHook: MemberBLEBridgeHook?
        )? = withStateLock {
            guard let conn = memberConnections.removeValue(forKey: handle) else { return nil }
            if let tcp = conn as? MatchRoomTCPMultilinkConnection {
                retiredMemberTCPConnections.append(tcp)
            }
            let bleState = memberBLEPaths.removeValue(forKey: handle)
            var detachedHook: MemberBLEBridgeHook?
            if let bleState {
                let bridgeID = ObjectIdentifier(bleState.bridge)
                let stillReferenced = memberBLEPaths.values.contains { ObjectIdentifier($0.bridge) == bridgeID }
                if !stillReferenced {
                    detachedHook = memberBLEBridgeHooks.removeValue(forKey: bridgeID)
                }
            }
            let key = P7LinkKey(peer: MatchRoomMemberID.host.rawValue, kind: handle.kind, instanceID: handle.instanceID)
            lastP7LinkStates[key] = .down
            return (conn, bleState, detachedHook)
        }
        guard let removed else { return false }
        removed.connection.close()
        if let detachedHook = removed.detachedHook {
            detachedHook.bridge.onEvent = detachedHook.previousOnEvent
        }
        if let bleState = removed.bleState, bleState.ownedBySession {
            bleState.bridge.stop()
        }
        recordP7(.link(
            peer: Int(MatchRoomMemberID.host.rawValue),
            kind: RoomP7LinkKind(multilinkKind: handle.kind),
            inst: Int(clamping: handle.instanceID),
            state: .down,
            reason: "localDrop"
        ))
        return true
    }

    /// 断开成员端全部现有链路（用于模拟完全断链或房主不可达）。
    public func dropAllMemberPaths() {
        let handles: [RoomV2MemberPathHandle] = withStateLock { Array(memberConnections.keys) }
        for handle in handles {
            _ = dropMemberPath(handle)
        }
    }

    // MARK: - 3b. 实验性 BLE 链路桥接入（房主端与成员端，三链路融合）

    /// 房主端按显式门控启用实验性 BLE 链路桥（与 TCP 以太网 / Wi-Fi 监听并行运行，实现三链路融合）。
    /// 默认 fail-closed：仅当会话门控为 `.experimentalLoopbackOrLAN`、`config.gate == .experimentalBridgeOptIn`
    /// 且当前角色为 `.host` 时放行；在 `stop()` 时自动停止并释放。
    @discardableResult
    public func enableHostBLEBridge(
        driver: any MatchRoomMultilinkBLELinkDriver,
        config: RoomV2BLEBridgeConfiguration = RoomV2BLEBridgeConfiguration()
    ) throws -> MatchRoomMultilinkBLEBridge {
        try validateExperimentalBLEGate(config: config)
        guard case .host = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .host) : RoomV2RuntimeError.notActive
        }
        guard withStateLock({ hostBLEBridgeState == nil }) else {
            throw RoomV2RuntimeError.alreadyActive
        }
        let bridge = try mapBLEBridgeError {
            try MatchRoomMultilinkBLEBridge(
                driver: driver,
                limits: config.limits,
                gate: config.gate,
                clock: adapterClock
            )
        }
        do {
            try installHostBLEBridge(
                bridge,
                startAdvertising: config.startAdvertising,
                maxFlushChunksPerPeer: config.maxFlushChunksPerPeer,
                ownedBySession: true
            )
        } catch {
            bridge.stop()
            throw error
        }
        return bridge
    }

    /// 房主端挂接外部已构造的显式门控 `MatchRoomMultilinkBLEBridge`（与 TCP 监听并行运行；`stop()` 时统一停止）。
    public func attachHostBLEBridge(
        _ bridge: MatchRoomMultilinkBLEBridge,
        startAdvertising: Bool = false,
        maxFlushChunksPerPeer: Int = 64
    ) throws {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard bridge.gate.permitsExperimentalBridge else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard maxFlushChunksPerPeer > 0 else {
            throw RoomV2RuntimeError.invalidConfiguration("maxFlushChunksPerPeer must be > 0")
        }
        guard case .host = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .host) : RoomV2RuntimeError.notActive
        }
        guard !bridge.isStopped else {
            throw RoomV2RuntimeError.transportFailed("bleBridgeStopped")
        }
        guard bridge.adapterState == .poweredOn, bridge.driver.adapterState == .poweredOn else {
            throw RoomV2RuntimeError.transportFailed("bleAdapterUnavailable")
        }
        try installHostBLEBridge(
            bridge,
            startAdvertising: startAdvertising,
            maxFlushChunksPerPeer: maxFlushChunksPerPeer,
            ownedBySession: false
        )
    }

    /// 房主端为指定 BLE 对端预先派发并挂接 `.bluetooth` 链路端点（支持先 attach 后 `onPeerConnected`，
    /// 也支持在对端已连接后显式绑定；动态入站对端也会在 `onPeerConnected` 时自动挂接）。
    @discardableResult
    public func attachHostBLEPeer(
        _ peerID: MatchRoomBluetoothPeerID,
        instanceID: UInt64? = nil,
        at now: TimeInterval? = nil
    ) throws -> MatchRoomMultilinkBLEBridgeConnection {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        if let instanceID, instanceID == 0 {
            throw RoomV2RuntimeError.invalidConfiguration("instanceID must be > 0")
        }
        let lookup: (host: MatchRoomMultilinkHostAdapter, bridge: MatchRoomMultilinkBLEBridge)? = withStateLock {
            guard case .host(let hostAdapter, _) = activeRuntime else { return nil }
            guard let bridge = hostBLEBridgeState?.bridge else { return nil }
            return (hostAdapter, bridge)
        }
        guard let lookup else {
            switch currentAdapter() {
            case .host:
                throw RoomV2RuntimeError.transportFailed("hostBLEBridgeNotEnabled")
            case .member:
                throw RoomV2RuntimeError.wrongRole(expected: .host)
            case .idle, .starting:
                throw RoomV2RuntimeError.notActive
            }
        }

        let conn = try mapBLEBridgeError {
            try lookup.bridge.makeConnection(for: peerID)
        }
        let boundGen = conn.generation

        let resolvedInstance: UInt64? = withStateLock {
            guard case .host = activeRuntime, hostBLEBridgeState?.bridge === lookup.bridge else {
                return nil
            }
            let inst: UInt64
            if let explicit = instanceID {
                inst = explicit
                let currentMax = nextHostInstanceByKind[.bluetooth] ?? 0
                if explicit > currentMax {
                    nextHostInstanceByKind[.bluetooth] = explicit
                }
            } else {
                inst = allocateHostInstanceIDLocked(for: .bluetooth)
            }
            hostBLEConnections[peerID] = HostBLEPeerRecord(
                connection: conn,
                generation: boundGen,
                instanceID: inst
            )
            return inst
        }
        guard let resolvedInstance else {
            conn.close()
            throw RoomV2RuntimeError.notActive
        }

        lookup.host.attach(conn, kind: .bluetooth, instanceID: resolvedInstance, at: now ?? adapterClock.now())
        return conn
    }

    /// 房主端停用实验性 BLE 桥（仅停止 BLE 广播与 BLE 路径，绝不影响仍在运行的 TCP 路径与本机急停锁存）。
    public func disableHostBLEBridge() {
        let detached: (state: HostBLEBridgeState?, emitIfaceDown: Bool) = withStateLock {
            let previous = hostBLEBridgeState
            hostBLEBridgeState = nil
            hostBLEConnections.removeAll()
            let emitDown = (previous != nil) && (lastP7BLEIfaceAvailable == true)
            if emitDown {
                lastP7BLEIfaceAvailable = false
            }
            return (previous, emitDown)
        }
        if let previous = detached.state {
            previous.bridge.onEvent = previous.previousOnEvent
            previous.bridge.stop()
        }
        if detached.emitIfaceDown {
            recordP7(.iface(kind: .bluetooth, available: false))
        }
        if case .host(let hostAdapter, _) = currentAdapter() {
            syncP7FromSnapshot(hostAdapter.projectionSnapshot())
        }
    }

    /// 成员端通过 `MatchRoomMultilinkBLELinkDriver` 新增一条显式门控的实验性 BLE 路径
    /// （可与已有 TCP 以太网 / Wi-Fi 路径并联实现三链路融合，也可在 `endpoint == nil` 时作为唯一链路入房）。
    @discardableResult
    public func connectMemberBLEPath(
        driver: any MatchRoomMultilinkBLELinkDriver,
        config: RoomV2BLEBridgeConfiguration = RoomV2BLEBridgeConfiguration()
    ) throws -> RoomV2MemberPathHandle {
        try validateExperimentalBLEGate(config: config)
        guard case .member = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .member) : RoomV2RuntimeError.notActive
        }
        let bridge = try mapBLEBridgeError {
            try MatchRoomMultilinkBLEBridge(
                driver: driver,
                limits: config.limits,
                gate: config.gate,
                clock: adapterClock
            )
        }
        do {
            return try installMemberBLEPath(
                bridge: bridge,
                peerID: config.peerID,
                autoOpen: config.autoOpen,
                startScanning: config.startScanning,
                maxFlushChunksPerPeer: config.maxFlushChunksPerPeer,
                ownedBySession: true
            )
        } catch {
            bridge.stop()
            throw error
        }
    }

    /// 成员端挂接外部已构造的显式门控 `MatchRoomMultilinkBLEBridge` 作为 `.bluetooth` 多路路径。
    @discardableResult
    public func connectMemberBLEPath(
        bridge: MatchRoomMultilinkBLEBridge,
        peerID: MatchRoomBluetoothPeerID = MatchRoomBluetoothPeerID(rawValue: 1),
        autoOpen: Bool = true,
        startScanning: Bool = false,
        maxFlushChunksPerPeer: Int = 64
    ) throws -> RoomV2MemberPathHandle {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard bridge.gate.permitsExperimentalBridge else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard maxFlushChunksPerPeer > 0 else {
            throw RoomV2RuntimeError.invalidConfiguration("maxFlushChunksPerPeer must be > 0")
        }
        guard case .member = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .member) : RoomV2RuntimeError.notActive
        }
        guard !bridge.isStopped else {
            throw RoomV2RuntimeError.transportFailed("bleBridgeStopped")
        }
        guard bridge.adapterState == .poweredOn, bridge.driver.adapterState == .poweredOn else {
            throw RoomV2RuntimeError.transportFailed("bleAdapterUnavailable")
        }
        return try installMemberBLEPath(
            bridge: bridge,
            peerID: peerID,
            autoOpen: autoOpen,
            startScanning: startScanning,
            maxFlushChunksPerPeer: maxFlushChunksPerPeer,
            ownedBySession: false
        )
    }

    /// 断开成员端单条 `.bluetooth` BLE 路径（不影响其余健康 TCP 路径，不伪造急停）。
    @discardableResult
    public func dropMemberBLEPath(_ handle: RoomV2MemberPathHandle) -> Bool {
        guard handle.kind == .bluetooth else { return false }
        return dropMemberPath(handle)
    }

    // MARK: - 4. 周期推进、站位、Ready 与局次控制

    /// 推进多路适配器心跳与超时状态机，并同步 P7 状态增量。
    /// 默认按 `configuration.timings.heartbeatInterval` 节流，防止高频轮询（如 50Hz UI 帧）洪泛心跳或击穿去重窗口；
    /// 传入 `force: true` 可强制立即推进一次。
    public func poll(at now: TimeInterval? = nil, force: Bool = false) {
        pollLock.lock()
        defer { pollLock.unlock() }
        let timestamp = adapterClock.beginPoll(explicitNow: now)
        defer { adapterClock.endPoll() }
        guard timestamp.isFinite else { return }

        // 先推进所有活跃实验性 BLE 桥的适配器状态检测、半帧重组/滞留/握手超时与待续传分片；
        // 绝不持有 stateLock，且不受 P3 心跳节流间隔阻碍。
        let bleTargets = snapshotBLEPollTargets()
        for target in bleTargets {
            target.bridge.step(at: timestamp)
        }

        let shouldPollAdapter: Bool = withStateLock {
            guard !force, let last = lastAdapterPollAt else {
                lastAdapterPollAt = timestamp
                return true
            }
            if timestamp < last || timestamp - last >= configuration.timings.heartbeatInterval {
                lastAdapterPollAt = timestamp
                return true
            }
            return false
        }

        if shouldPollAdapter {
            switch currentAdapter() {
            case .host(let host, _):
                host.poll(at: timestamp)
            case .member(let member):
                member.poll(at: timestamp)
            case .idle, .starting:
                break
            }
        }

        let postTargets = shouldPollAdapter ? snapshotBLEPollTargets() : bleTargets
        for target in postTargets {
            _ = target.bridge.flushRound(at: timestamp, maxChunksPerPeer: target.maxFlushChunksPerPeer)
        }

        if shouldPollAdapter || !bleTargets.isEmpty || !postTargets.isEmpty {
            switch currentAdapter() {
            case .host(let host, _):
                syncP7FromSnapshot(host.projectionSnapshot())
            case .member(let member):
                syncP7FromSnapshot(member.projectionSnapshot())
            case .idle, .starting:
                break
            }
        }
    }

    /// 房主分配、变更或取消指定成员的站位（按 ADR-0031 变更站位必然清零该成员 Ready）。
    @discardableResult
    public func assignStation(_ station: AllianceStation?, for memberID: MatchRoomMemberID) -> Bool {
        guard case .host(let host, _) = currentAdapter(),
              let current = host.confirmedState,
              let next = current.assigning(memberID, to: station) else {
            return false
        }
        let updated = host.update(next, kind: .station, at: adapterClock.now())
        guard updated else { return false }
        if memberID == .host {
            safetyAdapter.setAssignedStation(station)
        }
        syncP7FromSnapshot(host.projectionSnapshot())
        return true
    }

    /// 设置本机 Ready 同意：置 true 必须通过 P4 `MatchRoomSafetyAdapter` 与 `SafetyGate` 门禁。
    @discardableResult
    public func setReady(_ ready: Bool) -> Bool {
        let now = adapterClock.now()
        switch currentAdapter() {
        case .host(let host, _):
            if !ready {
                safetyAdapter.setReadyConsent(false)
                let currentRev = host.confirmedState?.revision ?? 0
                recordP7(.ready(member: Int(MatchRoomMemberID.host.rawValue), ready: false, revision: currentRev, source: .local))
                if let current = host.confirmedState, current.readyMembers.contains(.host),
                   let next = current.settingReady(false, for: .host) {
                    _ = host.update(next, kind: .ready, at: now)
                    syncP7FromSnapshot(host.projectionSnapshot())
                }
                return true
            }
            guard safetyAdapter.setReadyConsent(true) else { return false }
            guard let current = host.confirmedState,
                  let next = current.settingReady(true, for: .host) else {
                safetyAdapter.setReadyConsent(false)
                return false
            }
            _ = host.acknowledgeLocalReady()
            guard host.update(next, kind: .ready, at: now) else {
                safetyAdapter.setReadyConsent(false)
                return false
            }
            recordP7(.ready(member: Int(MatchRoomMemberID.host.rawValue), ready: true, revision: next.revision, source: .local))
            syncP7FromSnapshot(host.projectionSnapshot())
            return true

        case .member(let member):
            guard let localID = member.localMemberID else {
                safetyAdapter.setReadyConsent(false)
                return false
            }
            let currentRev = member.confirmedState?.revision ?? 0
            if !ready {
                safetyAdapter.setReadyConsent(false)
                recordP7(.ready(member: Int(localID.rawValue), ready: false, revision: currentRev, source: .local))
                _ = member.send(.ready, body: .readyRequest(false), at: now)
                return true
            }
            guard safetyAdapter.setReadyConsent(true) else { return false }
            guard member.acknowledgeLocalReady(),
                  member.send(.ready, body: .readyRequest(true), at: now) else {
                safetyAdapter.setReadyConsent(false)
                return false
            }
            recordP7(.ready(member: Int(localID.rawValue), ready: true, revision: currentRev, source: .local))
            return true

        case .idle, .starting:
            return false
        }
    }

    /// 房主移除指定成员并同步清理 P4 转发资格。
    public func removePeer(_ memberID: MatchRoomMemberID) {
        guard case .host(let host, _) = currentAdapter(), memberID != .host else { return }
        host.removePeer(memberID)
        safetyAdapter.removePeer(memberID)
        withStateLock {
            peerReports.removeValue(forKey: memberID)
            peerDirectory.removeValue(forKey: memberID)
            hostPeerAttachments.removeValue(forKey: memberID)
        }
        syncP7FromSnapshot(host.projectionSnapshot())
    }

    /// 房主发起一局比赛（用于多路单路掉线不断局与房主中止不升级急停等集成验证）。
    @discardableResult
    public func startMatch(
        matchID: MatchRoomMatchID? = nil,
        phase: MatchRoomMultilinkProtocol.Phase = .auto
    ) -> Bool {
        guard phase == .countdown || phase == .auto,
              case .host(let host, _) = currentAdapter(),
              let current = host.confirmedState,
              current.phase == nil,
              current.matchID == nil,
              current.revision < .max,
              current.readyMembers.contains(.host) else {
            return false
        }
        let participants = current.readyMembers.sorted()
        let resolvedMatchID: MatchRoomMatchID = withStateLock {
            let value = matchID?.rawValue ?? nextMatchSequence
            nextMatchSequence = max(nextMatchSequence, value == .max ? .max : value + 1)
            return MatchRoomMatchID(rawValue: value)
        }
        guard resolvedMatchID.rawValue != 0 else { return false }
        guard safetyAdapter.tryArmMatch(matchID: resolvedMatchID.rawValue, attachmentID: 1) else {
            return false
        }
        if phase == .auto {
            guard safetyAdapter.markMatchRunning(matchID: resolvedMatchID.rawValue) else {
                safetyAdapter.onHostAbortedMatch(matchID: resolvedMatchID.rawValue)
                return false
            }
        }
        guard let next = MatchRoomMultilinkProtocol.State(
            revision: current.revision + 1,
            matchID: resolvedMatchID,
            assignments: current.assignments,
            readyMembers: [],
            participants: participants,
            phase: phase
        ).sealed() else {
            safetyAdapter.onHostAbortedMatch(matchID: resolvedMatchID.rawValue)
            return false
        }
        let kind: MatchRoomMultilinkProtocol.MessageKind = phase == .countdown ? .countdown : .matchStart
        guard host.update(next, kind: kind, at: adapterClock.now()) else {
            safetyAdapter.onHostAbortedMatch(matchID: resolvedMatchID.rawValue)
            return false
        }
        recordP7(.match(state: phase == .countdown ? .armed : .running, matchID: UInt64(resolvedMatchID.rawValue)))
        syncP7FromSnapshot(host.projectionSnapshot())
        return true
    }

    /// 房主中止当前比赛：向全员广播 `.abort` 并仅执行本机失能与中止，绝不锁存急停，绝不发全场急停。
    @discardableResult
    public func abortMatch() -> Bool {
        guard case .host(let host, _) = currentAdapter(),
              let current = host.confirmedState,
              let matchID = current.matchID,
              let phase = current.phase,
              phase != .finished,
              current.revision < .max,
              let next = MatchRoomMultilinkProtocol.State(
                revision: current.revision + 1,
                matchID: matchID,
                assignments: current.assignments,
                readyMembers: [],
                participants: current.participants,
                phase: .finished
              ).sealed() else {
            return false
        }
        safetyAdapter.onHostAbortedMatch(matchID: matchID.rawValue)
        guard host.update(next, kind: .abort, at: adapterClock.now()) else {
            return false
        }
        recordP7(.match(state: .aborted, matchID: UInt64(matchID.rawValue), reason: "abortedByHost"))
        syncP7FromSnapshot(host.projectionSnapshot())
        return true
    }

    /// 房主把已结束的局次回退到大厅。
    @discardableResult
    public func returnToLobby() -> Bool {
        guard case .host(let host, _) = currentAdapter(),
              let current = host.confirmedState,
              current.phase == .finished,
              current.revision < .max,
              let next = MatchRoomMultilinkProtocol.State(
                revision: current.revision + 1,
                matchID: nil,
                assignments: current.assignments,
                readyMembers: [],
                participants: [],
                phase: nil
              ).sealed() else {
            return false
        }
        let ok = host.update(next, kind: .snapshot, at: adapterClock.now())
        if ok {
            syncP7FromSnapshot(host.projectionSnapshot())
        }
        return ok
    }

    /// 成员端发送本机只读安全报告（仅作展示，绝不构成远程复位或清除急停）。
    @discardableResult
    public func publishLocalSafetyReport(
        robotConnection: MatchRoomMultilinkProtocol.RobotConnection? = nil,
        robotLinkKind: MatchRoomMultilinkProtocol.RobotLinkKind? = nil
    ) -> Bool {
        guard case .member(let member) = currentAdapter(), member.localMemberID != nil else { return false }
        let obs = safetyAdapter.localRoomObservation()
        let resolvedConn: MatchRoomMultilinkProtocol.RobotConnection = robotConnection ?? (
            obs.robotCommState == "connected" ? .connected : .disconnected
        )
        let resolvedKind: MatchRoomMultilinkProtocol.RobotLinkKind = robotLinkKind ?? {
            switch configuration.localRobotLinkKind {
            case .ethernet: return .ethernet
            case .wifi: return .wifi
            case .unknown, nil: return .unknown
            }
        }()
        let report = safetyAdapter.localMSRMv2SafetyReport(
            robotConnection: resolvedConn,
            robotLinkKind: resolvedKind
        )
        return member.send(.safetyState, body: .safetyReport(report), at: adapterClock.now())
    }

    // MARK: - 5. 本机安全动作（本机优先、单向停机、绝无远程复位/强制使能）

    /// 按下 Space 触发全场急停：
    /// 1. 经 P4 `MatchRoomSafetyAdapter` 先同步执行本机急停锁存与安全失能；
    /// 2. 全部安全锁释放后，才经 `MatchRoomMultilinkSafetyPort` 在 P3 多路链路上扇出急停事件。
    @discardableResult
    public func triggerLocalSpaceEstop(scope: RoomP7KeyScope = .global) -> MatchRoomLocalEmergencyResult {
        recordP7(.key(key: .space, scope: scope))
        return safetyAdapter.triggerLocalRoomEmergency()
    }

    /// 按下 Return 仅本机失能：中止本机局次、清本机 Ready，绝不锁存急停，绝不发送全场急停。
    public func triggerLocalReturnDisable(scope: RoomP7KeyScope = .foreground) {
        recordP7(.key(key: .return, scope: scope))
        safetyAdapter.triggerLocalReturnDisable()
        let now = adapterClock.now()
        switch currentAdapter() {
        case .host(let host, _):
            if let current = host.confirmedState, current.phase == nil, current.readyMembers.contains(.host),
               let next = current.settingReady(false, for: .host) {
                _ = host.update(next, kind: .ready, at: now)
                syncP7FromSnapshot(host.projectionSnapshot())
            }
        case .member(let member):
            if let localID = member.localMemberID,
               member.confirmedState?.phase == nil,
               member.confirmedState?.readyMembers.contains(localID) == true {
                _ = member.send(.ready, body: .readyRequest(false), at: now)
            }
        case .idle, .starting:
            break
        }
    }

    /// 仅限本机操作员显式人工复位本机急停锁存：绝不向网络发送任何复位指令，也不影响其他成员。
    @discardableResult
    public func resetLocalEstop() -> Bool {
        safetyAdapter.performManualLocalReset()
    }

    // MARK: - 6. P5 只读状态投影（单锁原子、零写入、不调用 poll、严格分离单调钟与墙钟）

    /// 返回完整的 P5 投影结果（含 `view`、`hostFresh` 与 `diagnostics`）。
    /// 全程只读：不调用 `poll`，不修改底层适配器状态；房主失联或超时自动按 #611 清零展示 Ready。
    public func snapshotProjection() -> RoomV2Projection {
        let stateSnapshot = withStateLock {
            (
                runtime: activeRuntime,
                localDisplayName: localDisplayNameValue,
                peerDirectory: peerDirectory,
                peerReports: peerReports
            )
        }

        let localObservation = safetyAdapter.localRoomObservation()
        let localEmergency = safetyAdapter.localV2EmergencyInput()
        let wallClockMs = currentWallClockMillis()

        switch stateSnapshot.runtime {
        case .host(let host, _):
            return RoomV2StateProjector.project(
                hostAdapter: host,
                localObservation: localObservation,
                localDisplayName: stateSnapshot.localDisplayName,
                localDeviceID: configuration.localDeviceID,
                localOS: configuration.localOS,
                wallClockMs: wallClockMs,
                localEmergency: localEmergency,
                localRobotLinkKind: configuration.localRobotLinkKind,
                peerDirectory: stateSnapshot.peerDirectory,
                peerReports: stateSnapshot.peerReports,
                reportLifetime: configuration.reportLifetime
            )
        case .member(let member):
            return RoomV2StateProjector.project(
                memberAdapter: member,
                localObservation: localObservation,
                localDisplayName: stateSnapshot.localDisplayName,
                localDeviceID: configuration.localDeviceID,
                localOS: configuration.localOS,
                wallClockMs: wallClockMs,
                localEmergency: localEmergency,
                localRobotLinkKind: configuration.localRobotLinkKind,
                peerDirectory: stateSnapshot.peerDirectory,
                peerReports: stateSnapshot.peerReports,
                reportLifetime: configuration.reportLifetime
            )
        case .idle, .starting:
            return RoomV2Projection(
                input: nil,
                view: .idle,
                hostFresh: false,
                diagnostics: [.noAuthoritativeState]
            )
        }
    }

    /// 返回 P5 `RoomStateView`（`schemaVersion = 2`）只读视图。
    public func snapshotView() -> RoomStateView {
        snapshotProjection().view
    }

    // MARK: - 7. P7 证据导出

    @discardableResult
    public func exportP7Bundle(
        to directoryURL: URL,
        overwrite: Bool = false,
        writtenAt: String? = nil
    ) throws -> RoomP7ExportResult {
        guard let exporter = withStateLock({ p7ExporterValue }) else {
            throw RoomV2RuntimeError.p7ExporterNotAttached
        }
        do {
            return try exporter.export(to: directoryURL, overwrite: overwrite, writtenAt: writtenAt)
        } catch let error as RoomP7ExportError {
            throw RoomV2RuntimeError.exportFailed(error)
        } catch {
            throw RoomV2RuntimeError.exportFailed(.ioFailed("\(error)"))
        }
    }

    // MARK: - 8. 停机与资源释放（绝不解除既有本机急停锁存）

    public func stop() {
        let detached: (
            runtime: ActiveRuntime,
            connections: [any MatchRoomMultilinkLinkConnection],
            retiredTCP: [MatchRoomTCPMultilinkConnection],
            hostBLE: HostBLEBridgeState?,
            memberBLEStates: [MemberBLEPathState],
            memberBLEHooks: [MemberBLEBridgeHook],
            emitBLEIfaceDown: Bool
        ) = withStateLock {
            let previous = activeRuntime
            activeRuntime = .idle
            let conns = Array(memberConnections.values)
            memberConnections.removeAll()
            let retired = retiredMemberTCPConnections
            retiredMemberTCPConnections.removeAll()
            let previousHostBLE = hostBLEBridgeState
            hostBLEBridgeState = nil
            hostBLEConnections.removeAll()
            let previousMemberBLE = Array(memberBLEPaths.values)
            memberBLEPaths.removeAll()
            let previousMemberHooks = Array(memberBLEBridgeHooks.values)
            memberBLEBridgeHooks.removeAll()
            let emitBLEDown = (lastP7BLEIfaceAvailable == true)
            localDisplayNameValue = nil
            localMembershipIDValue = nil
            knownHostMembershipID = nil
            memberSafetyActivated = false
            lastMemberAttachmentID = 0
            lastAdapterPollAt = nil
            nextMemberInstanceByKind.removeAll()
            nextHostInstanceByKind.removeAll()
            hostPeerAttachments.removeAll()
            resetP7TrackersLocked()
            return (previous, conns, retired, previousHostBLE, previousMemberBLE, previousMemberHooks, emitBLEDown)
        }

        safetyAdapter.setTransportPort(nil)

        // 先解除 BLE 桥事件钩子，避免停机清理回调重入已关闭会话。
        if let hostBLE = detached.hostBLE {
            hostBLE.bridge.onEvent = hostBLE.previousOnEvent
        }
        for hook in detached.memberBLEHooks {
            hook.bridge.onEvent = hook.previousOnEvent
        }

        switch detached.runtime {
        case .host(let host, let transport):
            host.onEffects = nil
            host.stop()
            transport?.stop()
        case .member(let member):
            member.onEffects = nil
            member.stop()
        case .idle, .starting:
            break
        }

        if let hostBLE = detached.hostBLE {
            hostBLE.bridge.stop()
        }

        for conn in detached.connections {
            if let tcp = conn as? MatchRoomTCPMultilinkConnection {
                tcp.stopAndWait()
            } else {
                conn.close()
            }
        }
        for tcp in detached.retiredTCP {
            tcp.stopAndWait()
        }

        var stoppedBLEIDs = Set<ObjectIdentifier>()
        for entry in detached.memberBLEStates {
            let id = ObjectIdentifier(entry.bridge)
            if stoppedBLEIDs.insert(id).inserted {
                entry.bridge.stop()
            }
        }

        safetyAdapter.destroyRoomSession()

        if detached.emitBLEIfaceDown {
            recordP7(.iface(kind: .bluetooth, available: false))
        }
        switch detached.runtime {
        case .host, .member:
            recordP7(.room(state: .outside, role: .none, memberID: 0, attachmentID: 0))
        case .idle, .starting:
            break
        }
    }

    // MARK: - 私有：P3 效果消费（房主端与成员端）

    /// 判定对端是否仍具备房主 Space 全场急停转发的传输可达性（与 P5 大厅修订确认 / 展示新鲜度严格分域）：
    /// - `.online` 与 `.unknown`（大厅修订刚递增、在途旧修订心跳尚未回显确认但心跳仍新鲜）只要仍持有 `.available` 路径，
    ///   就必须留在房主急停扇出目标集合中，绝不能因修订号瞬时未确认而被踢出急停转发（Issue #688）；
    /// - `.offline`、`.protocolConflict` 或已无任何 `.available` 路径的对端不得视为急停转发可达。
    private static func isPeerReachableForEmergencyRelay(
        _ peerSnapshot: MatchRoomMultilinkPeerSnapshot,
        paths: [MatchRoomMultilinkPath.Snapshot]
    ) -> Bool {
        switch peerSnapshot.presence {
        case .online, .unknown:
            return paths.contains(where: { $0.state == .available })
        case .offline, .protocolConflict:
            return false
        }
    }

    private func handleHostEffects(_ effects: [MatchRoomMultilinkEffect]) {
        guard case .host(let host, _) = currentAdapter() else { return }
        let snapshot = host.projectionSnapshot()

        // 0) 同步所有已认证成员到 P4 安全适配层，确保急停来源验证表与扇出目标实时完整。
        //    此处 `online` 仅表示急停扇出的传输可达性，绝不改变 P5 投影对 `.unknown` / `.offline` 的诚实降级。
        for (memberID, peerSnap) in snapshot.peerSnapshots where memberID != .host {
            let paths = snapshot.pathSnapshots[memberID] ?? []
            let relayReachable = Self.isPeerReachableForEmergencyRelay(peerSnap, paths: paths)
            let previous = withStateLock { () -> (membershipID: MatchRoomMultilinkProtocol.MembershipID, attachmentID: UInt64)? in
                let prev = hostPeerAttachments[memberID]
                if relayReachable || prev == nil || prev!.membershipID != peerSnap.membershipID {
                    hostPeerAttachments[memberID] = (membershipID: peerSnap.membershipID, attachmentID: peerSnap.attachmentID)
                }
                return prev
            }
            let isRejoin = relayReachable
                && previous != nil
                && previous!.membershipID == peerSnap.membershipID
                && peerSnap.attachmentID > previous!.attachmentID

            safetyAdapter.registerPeer(
                memberID: memberID,
                membershipID: MatchRoomMembershipID(peerSnap.membershipID),
                online: relayReachable
            )
            if isRejoin {
                _ = safetyAdapter.onHostPeerReconnected(
                    memberID: memberID,
                    membershipID: MatchRoomMembershipID(peerSnap.membershipID)
                )
            }
        }

        var localDisabledInBatch = false

        // 1) 最高优先级：急停事件先于一切普通效果与出站写出同步完成本机锁存与安全失能。
        //    注意：MatchRoomMultilinkAdapterEngine 在写任何 socket 之前先调用 onEffects，
        //    因此此处同步完成本机安全输出后，房主才会向其他成员 TCP 连接写出转发帧。
        for effect in effects {
            guard case .emergency(let incident) = effect else { continue }
            let peerSnap = snapshot.peerSnapshots[incident.originMemberID]
            let deliveredMembership = peerSnap?.membershipID ?? incident.originMembershipID
            let attachmentID = peerSnap?.attachmentID ?? 1
            let linkKind = snapshot.pathSnapshots[incident.originMemberID]?
                .first(where: { $0.state == .available })?.link.kind
                ?? snapshot.pathSnapshots[incident.originMemberID]?.first?.link.kind
                ?? .ethernet

            let result = safetyAdapter.receiveMSRMv2EmergencyIncident(
                incident,
                receivedVia: MatchRoomEmergencyLinkKind(linkKind),
                deliveredByMemberID: incident.originMemberID,
                deliveredByMembershipID: deliveredMembership,
                attachmentID: attachmentID
            )
            let isDup: Bool
            switch result {
            case .appliedNew(let applied, _):
                isDup = false
                localDisabledInBatch = true
                recordPeerEmergencyLatch(
                    memberID: applied.originMemberID,
                    originMemberID: applied.originMemberID.rawValue,
                    incidentSequence: applied.incidentSequence,
                    at: snapshot.now
                )
            case .duplicateIgnored:
                isDup = true
            case .rejected:
                isDup = false
            }
            recordP7(.msg(.emergencyRx(
                link: RoomP7LinkKind(multilinkKind: linkKind),
                dup: isDup,
                late: false,
                conflict: false,
                origin: Int(incident.originMemberID.rawValue),
                incidentSeq: incident.incidentSequence
            )))
        }

        // 2) 普通安全效果、心跳/急停消息与生命周期事件。
        for effect in effects {
            switch effect {
            case .accepted(let message):
                recordAcceptedMessageP7(message, snapshot: snapshot)
                if message.kind == .safetyState, case .safetyReport(let report) = message.body {
                    let senderID = message.key.senderID
                    let input = RoomV2PeerReportInput(safetyReport: report, at: snapshot.now)
                    withStateLock { peerReports[senderID] = input }
                    safetyAdapter.recordPeerMSRMv2SafetyReport(report, for: senderID)
                }
            case .enqueue(let outbound):
                recordEnqueuedOutboundP7(outbound)
            case .localDisableAndAbort(let memberID, let reason):
                guard memberID == .host else { continue }
                applyNonEmergencyLocalStop(reason: reason, matchID: snapshot.confirmedState?.matchID?.rawValue)
                localDisabledInBatch = true
            case .clearReady(let memberID):
                if memberID == .host {
                    safetyAdapter.setReadyConsent(false)
                }
            case .peerOffline(let memberID, let reason):
                safetyAdapter.markPeerOffline(memberID)
                recordP7(.presence(peer: Int(memberID.rawValue), state: .offline, evidence: reason.rawValue))
                withStateLock { lastP7Presence[memberID] = .offline }
            case .linkDown(let linkID, let reason):
                recordLinkDownP7(linkID, reason: reason)
            case .roomTerminated(let reason):
                if !localDisabledInBatch {
                    applyNonEmergencyLocalStop(reason: reason, matchID: snapshot.confirmedState?.matchID?.rawValue)
                    localDisabledInBatch = true
                }
                safetyAdapter.destroyRoomSession()
            case .emergency, .heartbeatIgnored, .duplicate, .late, .rejected, .removePeerFromMatch, .requestSnapshot:
                break
            }
        }

        // 3) 同步权威状态、站位、Ready、路径与在线性变更到 P7。
        syncP7FromSnapshot(snapshot)

        if let callback = withStateLock({ multilinkEffectsCallback }) {
            callback(effects)
        }
    }

    private func handleMemberEffects(_ effects: [MatchRoomMultilinkEffect]) {
        guard case .member(let member) = currentAdapter() else { return }
        let snapshot = member.projectionSnapshot()

        // 0) 先处理初次入房 / 重连确认（joinAccept），确保本批或后续到达的急停进入 `.inRoom` 安全态。
        for effect in effects {
            guard case .accepted(let message) = effect,
                  message.kind == .joinAccept,
                  case .joinAccept(let accept) = message.body else { continue }
            activateOrReconnectMemberSafety(
                roomID: message.key.roomID,
                memberID: accept.memberID,
                memberMembershipID: accept.membershipID,
                hostMembershipID: message.key.membershipID,
                attachmentID: accept.attachmentID,
                state: accept.state
            )
        }

        // 兜底：若已持有房间权威快照但尚未激活 P4 成员态，立即激活。
        if let roomID = snapshot.roomID,
           let localID = snapshot.localMemberID,
           let localSnap = snapshot.localSnapshot,
           let hostSnap = snapshot.peerSnapshots[.host],
           let state = snapshot.confirmedState {
            let needsInit = withStateLock { !memberSafetyActivated }
            if needsInit {
                activateOrReconnectMemberSafety(
                    roomID: roomID,
                    memberID: localID,
                    memberMembershipID: localSnap.membershipID,
                    hostMembershipID: hostSnap.membershipID,
                    attachmentID: localSnap.attachmentID,
                    state: state
                )
            }
        }

        var localDisabledInBatch = false
        let currentAttachment = snapshot.localSnapshot?.attachmentID ?? withStateLock { max(1, lastMemberAttachmentID) }

        // 1) 最高优先级：急停事件先同步执行本机锁存与安全失能。
        for effect in effects {
            guard case .emergency(let incident) = effect else { continue }
            guard let hostMembershipID = snapshot.peerSnapshots[.host]?.membershipID
                    ?? withStateLock({ knownHostMembershipID }) else { continue }
            let linkKind = snapshot.pathSnapshots[.host]?
                .first(where: { $0.state == .available })?.link.kind
                ?? snapshot.pathSnapshots[.host]?.first?.link.kind
                ?? .ethernet

            let result = safetyAdapter.receiveMSRMv2EmergencyIncident(
                incident,
                receivedVia: MatchRoomEmergencyLinkKind(linkKind),
                deliveredByMemberID: .host,
                deliveredByMembershipID: hostMembershipID,
                attachmentID: currentAttachment
            )
            let isDup: Bool
            switch result {
            case .appliedNew(let applied, _):
                isDup = false
                localDisabledInBatch = true
                if applied.originMemberID != snapshot.localMemberID {
                    recordPeerEmergencyLatch(
                        memberID: applied.originMemberID,
                        originMemberID: applied.originMemberID.rawValue,
                        incidentSequence: applied.incidentSequence,
                        at: snapshot.now
                    )
                }
            case .duplicateIgnored:
                isDup = true
            case .rejected:
                isDup = false
            }
            recordP7(.msg(.emergencyRx(
                link: RoomP7LinkKind(multilinkKind: linkKind),
                dup: isDup,
                late: false,
                conflict: false,
                origin: Int(incident.originMemberID.rawValue),
                incidentSeq: incident.incidentSequence
            )))
        }

        // 2) 非急停安全效果优先于普通赛程状态同步，确保 hostAborted 正确写入 .aborted 语义而非 .finished。
        var sawAbortMessage = false
        for effect in effects {
            switch effect {
            case .accepted(let message):
                if message.kind == .abort { sawAbortMessage = true }
                recordAcceptedMessageP7(message, snapshot: snapshot)
            case .enqueue(let outbound):
                recordEnqueuedOutboundP7(outbound)
            case .localDisableAndAbort(let memberID, let reason):
                guard snapshot.localMemberID == nil || memberID == snapshot.localMemberID else { continue }
                applyNonEmergencyLocalStop(reason: reason, matchID: snapshot.confirmedState?.matchID?.rawValue)
                localDisabledInBatch = true
                if MatchRoomLinkLossReason(multilinkAbortReason: reason) != nil {
                    recordP7(.room(
                        state: .reconnecting,
                        role: .member,
                        memberID: Int(memberID.rawValue),
                        attachmentID: currentAttachment
                    ))
                }
            case .clearReady(let memberID):
                guard snapshot.localMemberID == nil || memberID == snapshot.localMemberID else { continue }
                safetyAdapter.setReadyConsent(false)
            case .peerOffline(let memberID, let reason):
                if memberID == .host {
                    if !localDisabledInBatch {
                        let linkReason = MatchRoomLinkLossReason(multilinkAbortReason: reason) ?? .allLinksLost
                        safetyAdapter.onAllRoomLinksLost(reason: linkReason)
                        localDisabledInBatch = true
                        recordP7(.room(
                            state: .reconnecting,
                            role: .member,
                            memberID: Int(snapshot.localMemberID?.rawValue ?? 0),
                            attachmentID: currentAttachment
                        ))
                    }
                } else {
                    safetyAdapter.markPeerOffline(memberID)
                }
                recordP7(.presence(peer: Int(memberID.rawValue), state: .offline, evidence: reason.rawValue))
                withStateLock { lastP7Presence[memberID] = .offline }
            case .linkDown(let linkID, let reason):
                recordLinkDownP7(linkID, reason: reason)
            case .roomTerminated(let reason):
                if !localDisabledInBatch {
                    applyNonEmergencyLocalStop(reason: reason, matchID: snapshot.confirmedState?.matchID?.rawValue)
                    localDisabledInBatch = true
                }
                safetyAdapter.destroyRoomSession()
            case .emergency, .heartbeatIgnored, .duplicate, .late, .rejected, .removePeerFromMatch, .requestSnapshot:
                break
            }
        }

        // 2b) 同步本机站位与赛程阶段到 P4 安全适配层（不覆盖刚触发的中止语义）。
        if let localID = snapshot.localMemberID, let state = snapshot.confirmedState {
            let assignedStation = state.assignments.first(where: { $0.memberID == localID })?.station
            safetyAdapter.setAssignedStation(assignedStation)
            if !localDisabledInBatch,
               let matchID = state.matchID?.rawValue,
               let phase = state.phase,
               state.participants.contains(localID) {
                let safetySnap = safetyAdapter.readOnlySafetySnapshot()
                switch phase {
                case .countdown:
                    if safetySnap.localMatchID != matchID {
                        _ = safetyAdapter.tryArmMatch(matchID: matchID, attachmentID: currentAttachment)
                    }
                case .auto, .transition, .teleop:
                    if safetySnap.localMatchID != matchID {
                        _ = safetyAdapter.tryArmMatch(matchID: matchID, attachmentID: currentAttachment)
                        _ = safetyAdapter.markMatchRunning(matchID: matchID)
                    } else if safetySnap.localMatchState == "armed" {
                        _ = safetyAdapter.markMatchRunning(matchID: matchID)
                    }
                case .finished:
                    if sawAbortMessage {
                        safetyAdapter.onHostAbortedMatch(matchID: matchID)
                    } else {
                        safetyAdapter.markMatchFinished(matchID: matchID)
                    }
                }
            }
        }

        // 3) 同步权威状态、站位、Ready、路径与在线性变更到 P7。
        syncP7FromSnapshot(snapshot)

        if let callback = withStateLock({ multilinkEffectsCallback }) {
            callback(effects)
        }
    }

    private func activateOrReconnectMemberSafety(
        roomID: MatchRoomID,
        memberID: MatchRoomMemberID,
        memberMembershipID: MatchRoomMultilinkProtocol.MembershipID,
        hostMembershipID: MatchRoomMultilinkProtocol.MembershipID,
        attachmentID: UInt64,
        state: MatchRoomMultilinkProtocol.State
    ) {
        enum Transition {
            case initial
            case reconnect
            case none
        }
        let transition: Transition = withStateLock {
            knownHostMembershipID = hostMembershipID
            if !memberSafetyActivated {
                memberSafetyActivated = true
                lastMemberAttachmentID = attachmentID
                return .initial
            }
            if attachmentID > lastMemberAttachmentID {
                lastMemberAttachmentID = attachmentID
                return .reconnect
            }
            return .none
        }

        switch transition {
        case .initial:
            safetyAdapter.activateMemberRoom(
                roomID: roomID,
                memberID: memberID,
                membershipID: MatchRoomMembershipID(memberMembershipID),
                hostMembershipID: MatchRoomMembershipID(hostMembershipID),
                attachmentID: attachmentID
            )
            let station = state.assignments.first(where: { $0.memberID == memberID })?.station
            safetyAdapter.setAssignedStation(station)
            recordP7(.room(state: .inRoom, role: .member, memberID: Int(memberID.rawValue), attachmentID: attachmentID))
        case .reconnect:
            _ = safetyAdapter.onMemberReconnected(newAttachmentID: attachmentID)
            let station = state.assignments.first(where: { $0.memberID == memberID })?.station
            safetyAdapter.setAssignedStation(station)
            recordP7(.room(state: .inRoom, role: .member, memberID: Int(memberID.rawValue), attachmentID: attachmentID))
        case .none:
            break
        }
    }

    private func applyNonEmergencyLocalStop(reason: MatchRoomMultilinkAbortReason, matchID: UInt32?) {
        if let linkReason = MatchRoomLinkLossReason(multilinkAbortReason: reason) {
            safetyAdapter.onAllRoomLinksLost(reason: linkReason)
        } else {
            safetyAdapter.onHostAbortedMatch(matchID: matchID)
        }
    }

    private func recordPeerEmergencyLatch(
        memberID: MatchRoomMemberID,
        originMemberID: UInt32,
        incidentSequence: UInt64,
        at now: TimeInterval
    ) {
        let updatedMs = currentWallClockMillis()
        let emergency = RoomV2EmergencyInput(
            state: .latched,
            originMemberID: originMemberID,
            incidentSequence: incidentSequence,
            updatedAtMs: updatedMs,
            lastKnownState: .latched
        )
        withStateLock {
            let existingRobot = peerReports[memberID]?.robot
            peerReports[memberID] = RoomV2PeerReportInput(
                robot: existingRobot,
                emergency: emergency,
                reportedAt: now
            )
        }
    }

    // MARK: - 私有：P4 安全轨迹 → P7 精确因果顺序记录

    private func handleSafetyTrace(_ event: MatchRoomSafetyTraceEvent) {
        switch event {
        case .localLatchRecorded(let incident):
            withStateLock {
                pendingLatchIncidents.append(incident)
            }
        case .localSafetySinkCompleted(let semantic, let detail):
            if semantic == .roomGlobalEmergency {
                let incident = withStateLock { () -> MatchRoomEmergencyIncident? in
                    pendingLatchIncidents.isEmpty ? nil : pendingLatchIncidents.removeFirst()
                }
                let isRemote = detail.hasPrefix("remoteRoomEmergency")
                let source: RoomP7LatchSource = isRemote ? .remoteEvent : .localKey
                let origin = incident.map { Int($0.originMemberID.rawValue) }
                let seq = incident?.incidentSequence
                recordP7(.latch(latched: true, source: source, origin: origin, incidentSeq: seq))
                recordP7(.safety(output: .estop, reason: isRemote ? "remoteRoomEmergency" : "roomGlobalEmergency"))
            } else {
                recordP7(.safety(output: .disable, reason: semantic.rawValue))
            }
        case .manualResetCompleted:
            recordP7(.latch(latched: false, source: .manualReset, origin: nil, incidentSeq: nil))
        case .localSafetySinkStarted, .transportEnqueueStarted, .transportEnqueueCompleted,
             .deferredUntilReconnect, .duplicateEmergencyIgnored, .invalidEmergencyRejected:
            break
        }

        if let observer = withStateLock({ safetyTraceCallback }) {
            if configuration.synchronousSafetyTrace {
                observer(event)
            } else {
                traceDispatchQueue.async { observer(event) }
            }
        }
    }

    // MARK: - 私有：P7 事件自动采集辅助

    private func recordP7(_ payload: RoomP7EventPayload) {
        guard let exporter = withStateLock({ p7ExporterValue }) else { return }
        // 传 `at: nil` 让 `RoomP7EvidenceExporter` 在其内部锁内读取单调时钟，
        // 避免多线程并发调用时出现跨线程时间顺序倒置引发误报 `clockAnomalies`。
        _ = exporter.record(payload, at: nil, wallClockMs: nil)
    }

    private func recordAcceptedMessageP7(
        _ message: MatchRoomMultilinkProtocol.Message,
        snapshot: MatchRoomMultilinkProjectionSnapshot
    ) {
        guard message.kind == .heartbeat, case .heartbeat(let hb) = message.body else { return }
        let peerID = message.key.senderID
        let linkKind = snapshot.pathSnapshots[peerID]?
            .first(where: { $0.state == .available })?.link.kind
            ?? snapshot.pathSnapshots[peerID]?.first?.link.kind
        recordP7(.msg(.heartbeatRx(
            link: linkKind.map { RoomP7LinkKind(multilinkKind: $0) },
            dup: false,
            late: false,
            conflict: false,
            sender: Int(message.key.senderID.rawValue),
            attachment: message.key.attachmentID,
            messageID: message.key.messageID,
            hbSeq: hb.sequence,
            echoSeq: hb.echoSequence ?? 0,
            revision: hb.revision,
            fp: UInt64(hb.stateFingerprint)
        )))
    }

    private func recordEnqueuedOutboundP7(_ outbound: MatchRoomMultilinkPath.Outbound) {
        guard withStateLock({ p7ExporterValue != nil }) else { return }
        let linkKind = RoomP7LinkKind(multilinkKind: outbound.link.kind)
        let target = Int(outbound.link.memberID.rawValue)
        switch MatchRoomMultilinkCodec.decode(outbound.encoded) {
        case .success(.emergency(let incident)):
            recordP7(.msg(.emergencyTx(
                links: [linkKind],
                target: target,
                origin: Int(incident.originMemberID.rawValue),
                incidentSeq: incident.incidentSequence
            )))
        case .success(.ordinary(let message)) where message.kind == .heartbeat:
            guard case .heartbeat(let hb) = message.body else { return }
            recordP7(.msg(.heartbeatTx(
                links: [linkKind],
                target: target,
                sender: Int(message.key.senderID.rawValue),
                attachment: message.key.attachmentID,
                messageID: message.key.messageID,
                hbSeq: hb.sequence,
                echoSeq: hb.echoSequence ?? 0,
                revision: hb.revision,
                fp: UInt64(hb.stateFingerprint)
            )))
        default:
            break
        }
    }

    private func recordLinkDownP7(_ linkID: MatchRoomMultilinkPath.LinkID, reason: String) {
        let key = P7LinkKey(peer: linkID.memberID.rawValue, kind: linkID.kind, instanceID: linkID.instanceID)
        let shouldEmit: Bool = withStateLock {
            if lastP7LinkStates[key] == .down { return false }
            lastP7LinkStates[key] = .down
            return true
        }
        guard shouldEmit else { return }
        recordP7(.link(
            peer: Int(linkID.memberID.rawValue),
            kind: RoomP7LinkKind(multilinkKind: linkID.kind),
            inst: Int(clamping: linkID.instanceID),
            state: .down,
            reason: Self.sanitizeP7Reason(reason, fallback: "linkDown")
        ))
    }

    private func syncP7FromSnapshot(_ snapshot: MatchRoomMultilinkProjectionSnapshot) {
        guard withStateLock({ p7ExporterValue != nil }) else { return }
        var toRecord: [RoomP7EventPayload] = []

        withStateLock {
            if let state = snapshot.confirmedState {
                let digest = P7StateDigest(
                    revision: state.revision,
                    fingerprint: state.fingerprint,
                    matchID: state.matchID?.rawValue ?? 0,
                    phase: state.phase
                )
                if lastP7StateDigest != digest {
                    lastP7StateDigest = digest
                    toRecord.append(.state(
                        revision: state.revision,
                        fp: UInt64(state.fingerprint),
                        matchID: UInt64(state.matchID?.rawValue ?? 0),
                        phase: Self.p7Phase(of: state.phase)
                    ))
                }

                for assignment in state.assignments {
                    let previous = lastP7Stations[assignment.memberID]
                    if previous == nil || previous! != assignment.station {
                        lastP7Stations[assignment.memberID] = assignment.station
                        toRecord.append(.station(
                            member: Int(assignment.memberID.rawValue),
                            station: assignment.station.map { Int($0.rawValue) },
                            revision: state.revision
                        ))
                    }
                }

                let currentReady = Set(state.readyMembers)
                let changedReady = currentReady.symmetricDifference(lastP7ReadyMembers).sorted()
                for memberID in changedReady {
                    toRecord.append(.ready(
                        member: Int(memberID.rawValue),
                        ready: currentReady.contains(memberID),
                        revision: state.revision,
                        source: .host
                    ))
                }
                lastP7ReadyMembers = currentReady
            }

            for memberID in snapshot.pathSnapshots.keys.sorted() {
                let paths = snapshot.pathSnapshots[memberID] ?? []
                for path in paths.sorted(by: {
                    if $0.link.kind != $1.link.kind { return $0.link.kind.rawValue < $1.link.kind.rawValue }
                    return $0.link.instanceID < $1.link.instanceID
                }) {
                    let key = P7LinkKey(
                        peer: path.link.memberID.rawValue,
                        kind: path.link.kind,
                        instanceID: path.link.instanceID
                    )
                    if lastP7LinkStates[key] != path.state {
                        lastP7LinkStates[key] = path.state
                        let reason: String? = path.state == .available ? "associated" : nil
                        toRecord.append(.link(
                            peer: Int(path.link.memberID.rawValue),
                            kind: RoomP7LinkKind(multilinkKind: path.link.kind),
                            inst: Int(clamping: path.link.instanceID),
                            state: RoomP7LinkState(multilinkState: path.state),
                            reason: reason
                        ))
                    }
                }
            }

            for memberID in snapshot.peerSnapshots.keys.sorted() {
                guard let peer = snapshot.peerSnapshots[memberID] else { continue }
                if lastP7Presence[memberID] != peer.presence {
                    lastP7Presence[memberID] = peer.presence
                    let mapped: RoomP7PresenceState
                    let evidence: String
                    switch peer.presence {
                    case .online:
                        mapped = .online
                        evidence = peer.lastFreshPeerAt != nil ? "freshHeartbeat" : "joinAccept"
                    case .offline:
                        mapped = .offline
                        evidence = "linkLoss"
                    case .unknown:
                        mapped = .unknown
                        evidence = "unconfirmed"
                    case .protocolConflict:
                        mapped = .unknown
                        evidence = "protocolConflict"
                    }
                    toRecord.append(.presence(peer: Int(memberID.rawValue), state: mapped, evidence: evidence))
                }
            }
        }

        for payload in toRecord {
            recordP7(payload)
        }
    }

    private static func p7Phase(of phase: MatchRoomMultilinkProtocol.Phase?) -> RoomP7Phase {
        switch phase {
        case nil: return .lobby
        case .countdown: return .countdown
        case .auto: return .auto
        case .transition: return .transition
        case .teleop: return .teleop
        case .finished: return .finished
        }
    }

    private static func sanitizeP7Reason(_ raw: String, fallback: String) -> String {
        let allowed = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D || v == 0x5F
        }
        let cleaned = String(String.UnicodeScalarView(allowed.prefix(48)))
        if cleaned.isEmpty || cleaned.count >= 32 {
            return fallback
        }
        return cleaned
    }

    // MARK: - 私有：时钟与锁辅助

    /// 墙钟（Unix 秒）换算为 Unix 毫秒；仅用于 P5 视图 `updatedAtMs`，单调时钟绝不进入此处（#583）。
    private func currentWallClockMillis() -> UInt64? {
        let seconds = configuration.wallClockNow()
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let millis = seconds * 1000
        guard millis.isFinite, millis >= 0, millis < 0x1p64 else { return nil }
        return UInt64(millis.rounded())
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    private func currentAdapter() -> ActiveRuntime {
        withStateLock { activeRuntime }
    }

    private func reserveStartSlot() throws {
        try withStateLock {
            guard case .idle = activeRuntime else {
                throw RoomV2RuntimeError.alreadyActive
            }
            activeRuntime = .starting
        }
    }

    private func releaseFailedStartSlot() {
        withStateLock {
            if case .starting = activeRuntime {
                activeRuntime = .idle
            }
        }
    }

    private func allocateMemberInstanceID(for kind: MatchRoomMultilinkPath.Kind) -> UInt64 {
        withStateLock {
            allocateMemberInstanceIDLocked(for: kind)
        }
    }

    private func allocateMemberInstanceIDLocked(for kind: MatchRoomMultilinkPath.Kind) -> UInt64 {
        let next = (nextMemberInstanceByKind[kind] ?? 0) + 1
        nextMemberInstanceByKind[kind] = next
        return next
    }

    private func allocateHostInstanceID(for kind: MatchRoomMultilinkPath.Kind) -> UInt64 {
        withStateLock {
            allocateHostInstanceIDLocked(for: kind)
        }
    }

    private func allocateHostInstanceIDLocked(for kind: MatchRoomMultilinkPath.Kind) -> UInt64 {
        let next = (nextHostInstanceByKind[kind] ?? 0) + 1
        nextHostInstanceByKind[kind] = next
        return next
    }

    private func resetP7TrackersLocked() {
        lastP7StateDigest = nil
        lastP7Stations.removeAll()
        lastP7ReadyMembers.removeAll()
        lastP7LinkStates.removeAll()
        lastP7Presence.removeAll()
        lastP7BLEIfaceAvailable = nil
        pendingLatchIncidents.removeAll()
    }

    // MARK: - 私有：实验性 BLE 桥接装配、事件消费与轮询目标快照（严格无锁反转）

    private func validateExperimentalBLEGate(config: RoomV2BLEBridgeConfiguration) throws {
        guard gate == .experimentalLoopbackOrLAN else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard config.gate.permitsExperimentalBridge else {
            throw RoomV2RuntimeError.gateDisabled
        }
        guard config.limits.isValid else {
            throw RoomV2RuntimeError.invalidConfiguration("invalid BLE bridge limits")
        }
        guard config.maxFlushChunksPerPeer > 0 else {
            throw RoomV2RuntimeError.invalidConfiguration("maxFlushChunksPerPeer must be > 0")
        }
    }

    private func mapBLEBridgeError<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as MatchRoomMultilinkBLEBridgeError {
            switch error {
            case .productionGateClosed:
                throw RoomV2RuntimeError.gateDisabled
            case .invalidLimits:
                throw RoomV2RuntimeError.invalidConfiguration("invalid BLE bridge limits")
            default:
                throw RoomV2RuntimeError.transportFailed("\(error)")
            }
        } catch let error as RoomV2RuntimeError {
            throw error
        } catch {
            throw RoomV2RuntimeError.transportFailed("\(error)")
        }
    }

    private func installHostBLEBridge(
        _ bridge: MatchRoomMultilinkBLEBridge,
        startAdvertising: Bool,
        maxFlushChunksPerPeer: Int,
        ownedBySession: Bool
    ) throws {
        let previousOnEvent = bridge.onEvent
        let installed: (host: MatchRoomMultilinkHostAdapter, displayName: String?) = try withStateLock {
            guard case .host(let hostAdapter, _) = activeRuntime else {
                let activeNow: Bool
                switch activeRuntime {
                case .host, .member: activeNow = true
                case .idle, .starting: activeNow = false
                }
                throw activeNow ? RoomV2RuntimeError.wrongRole(expected: .host) : RoomV2RuntimeError.notActive
            }
            guard hostBLEBridgeState == nil else {
                throw RoomV2RuntimeError.alreadyActive
            }
            hostBLEBridgeState = HostBLEBridgeState(
                bridge: bridge,
                ownedBySession: ownedBySession,
                maxFlushChunksPerPeer: maxFlushChunksPerPeer,
                previousOnEvent: previousOnEvent
            )
            return (hostAdapter, localDisplayNameValue)
        }

        bridge.onEvent = { [weak self, weak bridge] event in
            self?.handleHostBLEBridgeEvent(bridge: bridge, event: event, previous: previousOnEvent)
        }

        if startAdvertising {
            let started = bridge.startAdvertising(
                roomCode: installed.host.roomCode,
                displayName: installed.displayName ?? "Host"
            )
            if !started {
                withStateLock {
                    if hostBLEBridgeState?.bridge === bridge {
                        hostBLEBridgeState = nil
                        hostBLEConnections.removeAll()
                    }
                }
                bridge.onEvent = previousOnEvent
                throw RoomV2RuntimeError.transportFailed("bleAdvertisingFailed")
            }
        }

        recordP7BLEIfaceIfChanged(available: true)

        // 若桥接器在挂接前已有活跃对端，立即为每个活跃对端派发并挂接 P3 `.bluetooth` 端点。
        for peerID in bridge.activePeerIDs {
            ensureHostBLEPeerAttached(
                peerID: peerID,
                expectedGeneration: bridge.peerGeneration(peerID),
                bridge: bridge
            )
        }
    }

    private func installMemberBLEPath(
        bridge: MatchRoomMultilinkBLEBridge,
        peerID: MatchRoomBluetoothPeerID,
        autoOpen: Bool,
        startScanning: Bool,
        maxFlushChunksPerPeer: Int,
        ownedBySession: Bool
    ) throws -> RoomV2MemberPathHandle {
        guard case .member(let memberAdapter) = currentAdapter() else {
            throw isActive ? RoomV2RuntimeError.wrongRole(expected: .member) : RoomV2RuntimeError.notActive
        }

        if startScanning {
            guard bridge.startScanning(roomCode: memberAdapter.roomCode) else {
                throw RoomV2RuntimeError.transportFailed("bleScanningFailed")
            }
        }

        let conn: MatchRoomMultilinkBLEBridgeConnection
        do {
            conn = try mapBLEBridgeError {
                try bridge.makeConnection(for: peerID)
            }
        } catch {
            if startScanning && !ownedBySession {
                bridge.stopScanning()
            }
            throw error
        }

        let bridgeID = ObjectIdentifier(bridge)
        let needsHookCheck = withStateLock { memberBLEBridgeHooks[bridgeID] == nil }
        let capturedPreviousOnEvent: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)? = needsHookCheck ? bridge.onEvent : nil

        let installed: (
            member: MatchRoomMultilinkMemberAdapter,
            handle: RoomV2MemberPathHandle,
            shouldInstallHook: Bool
        )? = withStateLock {
            guard case .member(let currentMember) = activeRuntime else { return nil }
            let instanceID = allocateMemberInstanceIDLocked(for: .bluetooth)
            let handle = RoomV2MemberPathHandle(kind: .bluetooth, instanceID: instanceID)
            memberConnections[handle] = conn
            memberBLEPaths[handle] = MemberBLEPathState(
                bridge: bridge,
                connection: conn,
                peerID: peerID,
                ownedBySession: ownedBySession,
                maxFlushChunksPerPeer: maxFlushChunksPerPeer
            )
            let shouldInstall: Bool
            if memberBLEBridgeHooks[bridgeID] == nil {
                memberBLEBridgeHooks[bridgeID] = MemberBLEBridgeHook(
                    bridge: bridge,
                    previousOnEvent: capturedPreviousOnEvent
                )
                shouldInstall = true
            } else {
                shouldInstall = false
            }
            return (currentMember, handle, shouldInstall)
        }

        guard let installed else {
            conn.close()
            if startScanning && !ownedBySession {
                bridge.stopScanning()
            }
            throw RoomV2RuntimeError.notActive
        }

        if installed.shouldInstallHook {
            bridge.onEvent = { [weak self, weak bridge] event in
                self?.handleMemberBLEBridgeEvent(bridge: bridge, event: event, previous: capturedPreviousOnEvent)
            }
        }

        recordP7BLEIfaceIfChanged(available: true)
        recordP7(.link(
            peer: Int(MatchRoomMemberID.host.rawValue),
            kind: .bluetooth,
            inst: Int(clamping: installed.handle.instanceID),
            state: .connecting,
            reason: "bleDial"
        ))

        installed.member.attach(conn, kind: .bluetooth, instanceID: installed.handle.instanceID, at: adapterClock.now())

        if autoOpen {
            let opened = conn.open()
            if !opened {
                let detachedHook: MemberBLEBridgeHook? = withStateLock {
                    _ = memberConnections.removeValue(forKey: installed.handle)
                    _ = memberBLEPaths.removeValue(forKey: installed.handle)
                    let stillReferenced = memberBLEPaths.values.contains { ObjectIdentifier($0.bridge) == bridgeID }
                    let key = P7LinkKey(
                        peer: MatchRoomMemberID.host.rawValue,
                        kind: .bluetooth,
                        instanceID: installed.handle.instanceID
                    )
                    lastP7LinkStates[key] = .down
                    return stillReferenced ? nil : memberBLEBridgeHooks.removeValue(forKey: bridgeID)
                }
                if let detachedHook {
                    detachedHook.bridge.onEvent = detachedHook.previousOnEvent
                }
                if startScanning && !ownedBySession {
                    bridge.stopScanning()
                }
                recordP7(.link(
                    peer: Int(MatchRoomMemberID.host.rawValue),
                    kind: .bluetooth,
                    inst: Int(clamping: installed.handle.instanceID),
                    state: .down,
                    reason: "bleOpenFailed"
                ))
                throw RoomV2RuntimeError.transportFailed("bleOpenFailed")
            }
        }

        return installed.handle
    }

    private func ensureHostBLEPeerAttached(
        peerID: MatchRoomBluetoothPeerID,
        expectedGeneration: UInt64?,
        bridge: MatchRoomMultilinkBLEBridge
    ) {
        let preCheck: (host: MatchRoomMultilinkHostAdapter, existing: MatchRoomMultilinkBLEBridgeConnection?)? = withStateLock {
            guard case .host(let hostAdapter, _) = activeRuntime,
                  hostBLEBridgeState?.bridge === bridge else {
                return nil
            }
            return (hostAdapter, hostBLEConnections[peerID]?.connection)
        }
        guard let preCheck else { return }

        // 绝不在持 stateLock 时访问 conn.generation / conn.isConnected（后者会获取 bridge.lock）。
        if let existing = preCheck.existing,
           existing.isConnected,
           let expectedGeneration,
           existing.generation == expectedGeneration {
            return
        }

        guard let conn = try? bridge.makeConnection(for: peerID) else { return }
        guard let boundGen = conn.generation, conn.isConnected else {
            conn.close()
            return
        }

        let attachSpec: (host: MatchRoomMultilinkHostAdapter, instanceID: UInt64)? = withStateLock {
            guard case .host(let hostAdapter, _) = activeRuntime,
                  hostBLEBridgeState?.bridge === bridge else {
                return nil
            }
            if let existing = hostBLEConnections[peerID], existing.generation == boundGen {
                return nil
            }
            let inst = allocateHostInstanceIDLocked(for: .bluetooth)
            hostBLEConnections[peerID] = HostBLEPeerRecord(
                connection: conn,
                generation: boundGen,
                instanceID: inst
            )
            return (hostAdapter, inst)
        }
        guard let attachSpec else {
            conn.close()
            return
        }

        attachSpec.host.attach(conn, kind: .bluetooth, instanceID: attachSpec.instanceID, at: adapterClock.now())
    }

    private func handleHostBLEBridgeEvent(
        bridge: MatchRoomMultilinkBLEBridge?,
        event: MatchRoomMultilinkBLEBridgeEvent,
        previous: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    ) {
        if let bridge {
            switch event {
            case .peerConnected(let peerID, let generation, _):
                ensureHostBLEPeerAttached(peerID: peerID, expectedGeneration: generation, bridge: bridge)
            case .peerDropped(let peerID, let generation, let reason):
                let existing = withStateLock { hostBLEConnections[peerID]?.connection }
                if let existing {
                    let existingGen = existing.generation
                    if existingGen == nil || existingGen == generation {
                        withStateLock {
                            if hostBLEConnections[peerID]?.connection === existing {
                                hostBLEConnections.removeValue(forKey: peerID)
                            }
                        }
                    }
                }
                recordP7BLEBadFrameIfNeeded(reason: reason)
            case .adapterStateChanged(let state):
                recordP7BLEIfaceIfChanged(available: state == .poweredOn)
            default:
                break
            }
        }
        previous?(event)
        withStateLock({ bleBridgeEventCallback })?(event)
    }

    private func handleMemberBLEBridgeEvent(
        bridge: MatchRoomMultilinkBLEBridge?,
        event: MatchRoomMultilinkBLEBridgeEvent,
        previous: ((MatchRoomMultilinkBLEBridgeEvent) -> Void)?
    ) {
        if bridge != nil {
            switch event {
            case .peerDropped(_, _, let reason):
                recordP7BLEBadFrameIfNeeded(reason: reason)
            case .adapterStateChanged(let state):
                recordP7BLEIfaceIfChanged(available: state == .poweredOn)
            default:
                break
            }
        }
        previous?(event)
        withStateLock({ bleBridgeEventCallback })?(event)
    }

    private func snapshotBLEPollTargets() -> [BLEPollTarget] {
        withStateLock {
            var seen = Set<ObjectIdentifier>()
            var result: [BLEPollTarget] = []
            if let hostBLE = hostBLEBridgeState {
                let id = ObjectIdentifier(hostBLE.bridge)
                if seen.insert(id).inserted {
                    result.append(BLEPollTarget(
                        bridge: hostBLE.bridge,
                        maxFlushChunksPerPeer: hostBLE.maxFlushChunksPerPeer
                    ))
                }
            }
            for entry in memberBLEPaths.values {
                let id = ObjectIdentifier(entry.bridge)
                if seen.insert(id).inserted {
                    result.append(BLEPollTarget(
                        bridge: entry.bridge,
                        maxFlushChunksPerPeer: entry.maxFlushChunksPerPeer
                    ))
                }
            }
            return result
        }
    }

    private func recordP7BLEIfaceIfChanged(available: Bool) {
        let shouldEmit: Bool = withStateLock {
            guard p7ExporterValue != nil else { return false }
            if lastP7BLEIfaceAvailable == available { return false }
            lastP7BLEIfaceAvailable = available
            return true
        }
        guard shouldEmit else { return }
        recordP7(.iface(kind: .bluetooth, available: available))
    }

    private func recordP7BLEBadFrameIfNeeded(reason: MatchRoomMultilinkBLEPeerDropReason) {
        switch reason {
        case .sarError, .decodeError, .protocolConflict:
            recordP7(.badFrame(
                link: "bluetooth",
                action: .rejected,
                detail: Self.sanitizeP7Reason(reason.description, fallback: "bleBadFrame")
            ))
        default:
            break
        }
    }
}
