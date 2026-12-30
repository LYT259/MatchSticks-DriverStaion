import Foundation
import DSCore

// MARK: - 联机房间全场急停本机安全状态机与 P4 安全适配层（ADR-0031 Stage P4）
//
// 职责边界：
// 1. 严格区分协议层（MatchRoomSafetyIncidentEngine）、传输层（MatchRoomEmergencyTransportPort）、
//    本机安全行为（MatchRoomLocalSafetySink / CoreBridgeRoomSafetySink）以及实体机器人最终状态。
// 2. 本机优先：按下全局 Space 或收到首个有效房主急停事件时，先同步完成本机急停锁存、安全失能与
//    本机比赛中止（含 AI 控制切断与既有失能补帧），随后在所有安全锁之外将出站事件交给多路传输层。
// 3. 锁纪律：lock 顺序严格为 actuationLock → safetyLock；safetyLock 仅保护纯内存状态；
//    绝不在任何锁内执行网络传输、慢成员写入、日志落盘或 UI 回调。
// 4. 安全底线：
//    - 无远程复位、无远程强制使能、网络不能清除本机急停锁存；
//    - 绝不绕过既有 SafetyGate，本适配器无任何将机器人置为使能的入口；
//    - 保持 AI 控制期间的人类最高停机权限；
//    - 严格区分六类停机语义，绝不将房间失联伪装成远端已执行急停；
//    - 本轮不启用正式生产控制路径，不连接真实机器人（遵循 ADR-0031 P4 阶段边界）。
// 5. 时钟域（Issue #583）：单调时钟（开机以来的秒）只服务期限、顺序与 `currentClockSeconds`；
//    对外 `updatedAtMs` 是 P5 契约里的 Unix 毫秒，只由墙钟生成。两者分别注入、互不替代，
//    墙钟再怎么跳变也进不了任何安全判断（ADR-0031 §4：跨电脑单调时钟不能直接比较，单调时间不能当时间戳）。

// MARK: - 停机语义与停机键策略（扩展 ADR-0014 / ADR-0021 以支持 v2 房间全周期 Space 全场急停）

/// 明确区分的六类停机语义（红皮书 §2.5 与 ADR-0031）：
/// 不得互相混用，更不得将失联伪装成远端已执行急停。
public enum MatchRoomStopSemantic: String, Codable, Sendable, Hashable, CaseIterable {
    /// Return / 本机失能按钮：仅本机失能并中止本局，不锁存急停，不发全场急停。
    case localDisable
    /// 房主中止本局：中止全房间当前局次，不锁存急停。
    case hostAbortedMatch
    /// Space 全场急停（本机发起或收到有效房主转发）：本机锁存、失能并中止。
    case roomGlobalEmergency
    /// 房间失联停机（全链路丢失 / 心跳超期 / 房主崩溃 / 房间关闭 / 状态冲突）：本机失能、中止、清 Ready，不伪造急停。
    case roomLinkLoss
    /// 本机安全门失效（看门狗 / 全局停机监听丢失 / 回环豁免失效 / 生命周期边界 / 机器人断联）：本机失能并中止，不伪造急停。
    case localSafetyGateLoss
    /// 机器人自身回传急停：当帧失能并中止、门禁持续拒绝，不与 Space 全场急停混用，也不自动向房间广播。
    case robotReportedEmergency
}

public enum MatchRoomStopKeyAction: String, Sendable, Equatable {
    /// 建房或入房成功后的 v2 房间 Space：本机立即锁存停机并向房间传播全场急停。
    case roomGlobalEmergency
    /// 非 v2 房间（或尚未建房/入房）的既有本机 Space 急停。
    case localEstopOnly
    /// Return / Enter：仅本机失能并中止本局，绝不触发全场急停。
    case localDisableOnly
    /// Backspace（已使能 Autonomous）：仅本机 A-Stop。
    case autonomousStop
}

public enum MatchRoomStopKeyPolicy {
    /// 停机键真值表：
    /// - 当 `roomEmergencyArmed == true`（建房或入房成功后的 v2 房间，直至房间销毁）时，
    ///   任意来源（前台 / 全局）、任意焦点（含输入框）、任意修饰键、任意比赛/Ready/站位状态下，
    ///   按下 Space 均立即判定为 `.roomGlobalEmergency`；
    /// - Return 仅执行本机失能，绝不升级为全场急停；
    /// - `roomEmergencyArmed == false` 时与既有 `CoreBridge.stopAction` 完全同真值表。
    public static func action(key: CoreBridge.StopKey,
                              source: CoreBridge.StopKeySource,
                              enabled: Bool,
                              practice: Bool,
                              roomMatchActive: Bool,
                              aiEngaged: Bool,
                              autonomous: Bool,
                              roomEmergencyArmed: Bool,
                              textFocused: Bool,
                              commandModified: Bool) -> MatchRoomStopKeyAction? {
        if key == .space && roomEmergencyArmed {
            return .roomGlobalEmergency
        }
        let driving = practice || roomMatchActive || aiEngaged
        guard let base = CoreBridge.stopAction(key: key, source: source, enabled: enabled, practice: driving,
                                               autonomous: autonomous, textFocused: textFocused,
                                               commandModified: commandModified) else {
            return nil
        }
        switch base {
        case .estop: return .localEstopOnly
        case .disable: return .localDisableOnly
        case .autonomousStop: return .autonomousStop
        }
    }
}

// MARK: - 外部协同接口（对话 10 传输接口 / 本机安全落点 / 对话 12 只读安全状态）

/// 对话 10（MSRM v2 多路汇聚器 / 传输层）对接端口。
/// 适配层保证仅在完成本机急停锁存与安全失能之后、且已释放全部安全锁时调用。
public protocol MatchRoomEmergencyTransportPort: AnyObject, Sendable {
    func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound)
}

/// 本机控制与安全门的只读快照（用于门禁评估与只读状态视图，零写入权限）。
public struct MatchRoomLocalControlSnapshot: Sendable, Equatable {
    public var commConnected: Bool
    public var watchdogHealthy: Bool
    public var estopLatched: Bool
    public var currentlyEnabled: Bool
    public var globalEstopReady: Bool
    public var remoteEstopReported: Bool
    public var practiceActive: Bool
    public var aiEngaged: Bool
    public var autonomousMode: Bool

    public init(commConnected: Bool = false,
                watchdogHealthy: Bool = true,
                estopLatched: Bool = false,
                currentlyEnabled: Bool = false,
                globalEstopReady: Bool = true,
                remoteEstopReported: Bool = false,
                practiceActive: Bool = false,
                aiEngaged: Bool = false,
                autonomousMode: Bool = false) {
        self.commConnected = commConnected
        self.watchdogHealthy = watchdogHealthy
        self.estopLatched = estopLatched
        self.currentlyEnabled = currentlyEnabled
        self.globalEstopReady = globalEstopReady
        self.remoteEstopReported = remoteEstopReported
        self.practiceActive = practiceActive
        self.aiEngaged = aiEngaged
        self.autonomousMode = autonomousMode
    }

    public var safetyGateState: SafetyGate.State {
        SafetyGate.State(commConnected: commConnected,
                         watchdogHealthy: watchdogHealthy,
                         estopEngaged: estopLatched,
                         currentlyEnabled: currentlyEnabled,
                         globalEstopReady: globalEstopReady,
                         remoteEstopReported: remoteEstopReported)
    }
}

/// 本机既有安全执行落点（只含单向停机与显式本机人工复位，无任何使能入口）。
public protocol MatchRoomLocalSafetySink: AnyObject, Sendable {
    func readControlSnapshot() -> MatchRoomLocalControlSnapshot
    /// 同步执行本机急停锁存、安全失能、AI 切断、本机练习/联机局次中止与失能帧补发。
    func applyLocalEmergencyLatchAndStop(detail: String)
    /// 同步执行本机失能、AI 切断、本机练习/联机局次中止与失能帧补发，不改变急停锁存位。
    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String)
    /// 同步执行 Autonomous A-Stop。
    func applyLocalAutonomousStop()
    /// 仅限本机操作员显式人工复位，绝不由网络事件调用。
    func clearLocalEmergencyLatch()
}

/// 面向真实 `CoreBridge` 的本机安全落点实现。
/// 复用既有 `CoreBridge` 的 `triggerEstop` / `triggerDisable` / `triggerAutonomousStop` / `clearEstop`
/// 与 `SafetyGate` 判定，不绕过任何物理安全门，不新增任何使能路径。
public final class CoreBridgeRoomSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    public let core: CoreBridge

    private struct PolledView: Decodable {
        var commState: String
        var enabled: Bool
        var estopLatched: Bool
        var mode: Int
        var remoteEstopReported: Bool
        var watchdogHealthy: Bool
        var globalStopReady: Bool
        var stopGateExempt: Bool
        struct PracticeView: Decodable { var active: Bool }
        var practice: PracticeView
    }

    public init(core: CoreBridge) {
        self.core = core
    }

    public func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        let json = core.pollJSON()
        guard let data = json.data(using: .utf8),
              let view = try? JSONDecoder().decode(PolledView.self, from: data) else {
            return MatchRoomLocalControlSnapshot(commConnected: false, watchdogHealthy: false,
                                                 estopLatched: true, currentlyEnabled: false,
                                                 globalEstopReady: false, remoteEstopReported: false)
        }
        let aiEngaged = core.withRoomLock { core.ai.engaged }
        return MatchRoomLocalControlSnapshot(
            commConnected: view.commState == "connected",
            watchdogHealthy: view.watchdogHealthy,
            estopLatched: view.estopLatched,
            currentlyEnabled: view.enabled,
            globalEstopReady: view.globalStopReady || view.stopGateExempt,
            remoteEstopReported: view.remoteEstopReported,
            practiceActive: view.practice.active,
            aiEngaged: aiEngaged,
            autonomousMode: view.mode == Int(NIMode.autonomous.rawValue)
        )
    }

    public func applyLocalEmergencyLatchAndStop(detail: String) {
        _ = detail
        core.triggerEstop()
    }

    public func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        _ = (semantic, detail)
        core.triggerDisable()
    }

    public func applyLocalAutonomousStop() {
        core.triggerAutonomousStop()
    }

    public func clearLocalEmergencyLatch() {
        core.clearEstop()
    }
}

/// 房间失联细分原因（归属于 `MatchRoomStopSemantic.roomLinkLoss`，绝不伪装成急停）。
public enum MatchRoomLinkLossReason: String, Codable, Sendable, Hashable {
    case allLinksLost
    case heartbeatExpired
    case hostCrash
    case roomClosed
    case inconsistentState

    /// 将 MSRM v2 P2 汇聚器中止原因映射为房间失联原因；`.hostAborted` 返回 nil，交由独立 `hostAbortedMatch` 语义处理。
    public init?(multilinkAbortReason: MatchRoomMultilinkAbortReason) {
        switch multilinkAbortReason {
        case .allLinksLost, .reconnected:
            self = .allLinksLost
        case .heartbeatExpired:
            self = .heartbeatExpired
        case .stateUnconfirmed, .messageConflict, .inconsistentState:
            self = .inconsistentState
        case .hostAborted:
            return nil
        }
    }
}

/// 消费一批 MSRM v2 P2 `MatchRoomMultilinkEffect` 后的结构化安全结果。
/// 安全顺序保证：所有本机锁存、失能与中止动作均已完成且已释放全部安全锁后，才交出 `outboundsToSend`。
public struct MatchRoomMultilinkEffectOutcome: Equatable, Sendable {
    public var appliedEmergencies: [MatchRoomEmergencyIncident]
    public var duplicateEmergencies: [MatchRoomEmergencyIncident]
    public var rejectedEmergencies: [MatchRoomEmergencyRejection]
    public var localStopSemantics: [MatchRoomStopSemantic]
    public var clearedLocalReady: Bool
    public var offlinePeers: [MatchRoomMemberID]
    public var roomTerminatedReason: MatchRoomMultilinkAbortReason?
    public var outboundsToSend: [MatchRoomMultilinkPath.Outbound]

    public init(appliedEmergencies: [MatchRoomEmergencyIncident] = [],
                duplicateEmergencies: [MatchRoomEmergencyIncident] = [],
                rejectedEmergencies: [MatchRoomEmergencyRejection] = [],
                localStopSemantics: [MatchRoomStopSemantic] = [],
                clearedLocalReady: Bool = false,
                offlinePeers: [MatchRoomMemberID] = [],
                roomTerminatedReason: MatchRoomMultilinkAbortReason? = nil,
                outboundsToSend: [MatchRoomMultilinkPath.Outbound] = []) {
        self.appliedEmergencies = appliedEmergencies
        self.duplicateEmergencies = duplicateEmergencies
        self.rejectedEmergencies = rejectedEmergencies
        self.localStopSemantics = localStopSemantics
        self.clearedLocalReady = clearedLocalReady
        self.offlinePeers = offlinePeers
        self.roomTerminatedReason = roomTerminatedReason
        self.outboundsToSend = outboundsToSend
    }
}

/// 本机安全门失效细分原因（归属于 `MatchRoomStopSemantic.localSafetyGateLoss`）。
public enum MatchRoomLocalSafetyGateLossReason: String, Codable, Sendable, Hashable {
    case watchdogTripped
    case globalStopUnavailable
    case loopbackExemptionLost
    case lifecycleBoundary
    case robotLinkLost
}

/// 本机联机局次安全态。
public enum MatchRoomLocalMatchSafetyState: Equatable, Sendable {
    case idle
    case armed(matchID: UInt32)
    case running(matchID: UInt32)
    case aborted(matchID: UInt32?, semantic: MatchRoomStopSemantic)
    case finished(matchID: UInt32)

    public var isActive: Bool {
        switch self {
        case .armed, .running: return true
        case .idle, .aborted, .finished: return false
        }
    }

    public var matchID: UInt32? {
        switch self {
        case .idle: return nil
        case .armed(let id), .running(let id), .finished(let id): return id
        case .aborted(let id, _): return id
        }
    }

    public var stateName: String {
        switch self {
        case .idle: return "idle"
        case .armed: return "armed"
        case .running: return "running"
        case .aborted: return "aborted"
        case .finished: return "finished"
        }
    }
}

/// 急停传播送达的诚实状态（严禁把本地发送或分区伪装成远端已确认或真实机器人已物理停车）。
public enum MatchRoomEmergencyDeliveryStatus: String, Codable, Sendable, Hashable {
    /// 尚未发起或转发全场急停。
    case none
    /// 已在完成本机安全输出后交给多路传输层，尚未收到对端自报锁存确认。
    case dispatchedUnconfirmed
    /// 完全断链/分区期间由本机发起：仅保证本机已锁存，未送达任何远端，等待重连补送。
    case partitionedLocalOnly
    /// 至少观测到一个远端成员的带新鲜度自报锁存视图（仍不代表真实机器人已物理停止）。
    case peerReportsObserved
}

/// 传输派发策略：生产安全默认后台异步派发，隔离慢成员/阻塞写入；确定性仿真测试可选同步（仍严格后于本机安全输出）。
public enum MatchRoomSafetyDispatchMode: Sendable, Equatable {
    case asyncBackground
    case synchronousAfterLocalSafety
}

/// 供测试夹具和独立验收观测的有序安全事件轨迹（在所有安全锁之外回调，不阻塞本机停机）。
public enum MatchRoomSafetyTraceEvent: Equatable, Sendable {
    case localLatchRecorded(MatchRoomEmergencyIncident?)
    case localSafetySinkStarted(MatchRoomStopSemantic, String)
    case localSafetySinkCompleted(MatchRoomStopSemantic, String)
    case transportEnqueueStarted(MatchRoomEmergencyOutbound)
    case transportEnqueueCompleted(MatchRoomEmergencyOutbound)
    case deferredUntilReconnect(MatchRoomEmergencyIncident)
    case duplicateEmergencyIgnored(MatchRoomEmergencyIncident)
    case invalidEmergencyRejected(MatchRoomEmergencyRejection)
    case manualResetCompleted
}

/// 面向对话 12（P5 只读后端状态契约）的只读安全快照。
/// 所有 UInt64 均以十进制字符串输出，避免 JavaScript 精度丢失；零可写/解锁字段。
public struct MatchRoomEmergencyReadOnlyState: Codable, Equatable, Sendable {
    public struct StopSemanticsFlags: Codable, Equatable, Sendable {
        public var lastStopSemantic: String?
        public var lastStopDetail: String?
        public var localDisableActive: Bool
        public var hostAbortedMatchActive: Bool
        public var roomGlobalEmergencyLatched: Bool
        public var roomLinkLossActive: Bool
        public var localSafetyGateLossActive: Bool
        public var robotReportedEmergencyActive: Bool
    }

    public var schemaVersion: Int
    public var sessionStage: String
    public var roomID: String?
    public var localMemberID: UInt32?
    public var roomEmergencyArmed: Bool
    /// 本机急停态（直接事实）：latched / notLatched。
    public var localEmergencyState: String
    public var localEmergencyEvidence: String
    public var activeLatchOriginMemberID: UInt32?
    public var activeLatchIncidentSequence: String?
    public var activeLatchRoomID: String?
    public var deliveryStatus: String
    public var localMatchState: String
    public var localMatchID: UInt32?
    public var assignedStation: Int?
    public var readyConsent: Bool
    public var canEnableLocalRobot: Bool
    public var canSetReady: Bool
    public var seenIncidentCount: Int
    public var pendingReplayCount: Int
    public var localLatchTransitionCount: Int
    public var localSafetyActuationCount: Int
    public var manualResetCount: Int
    public var stopSemantics: StopSemanticsFlags
    public var peerEmergencies: [MatchRoomPeerEmergencyView]
}

/// 入站网络急停的处理结果。
public enum MatchRoomIncomingEmergencyResult: Equatable, Sendable {
    case appliedNew(MatchRoomEmergencyIncident, relayedTargets: [MatchRoomMemberID])
    case duplicateIgnored(MatchRoomEmergencyIncident)
    case rejected(MatchRoomEmergencyRejection)
}

/// 本机触发急停的结果。
public struct MatchRoomLocalEmergencyResult: Equatable, Sendable {
    public let localLatched: Bool
    public let incident: MatchRoomEmergencyIncident?
    public let outbound: MatchRoomEmergencyOutbound?
    public let deferredUntilReconnect: Bool
}

// MARK: - P4 本机安全状态机与安全适配层

public final class MatchRoomSafetyAdapter: @unchecked Sendable {
    private let safetyLock = NSLock()
    /// 仅串行化本机安全落点调用（CoreBridge 停机 / 复位），绝不跨越网络传输、日志或 UI。
    /// 锁序严格为 actuationLock → safetyLock；任何路径禁止在持有 safetyLock 时获取 actuationLock。
    private let actuationLock = NSLock()
    private let transportQueue = DispatchQueue(label: "matchsticks.driverstaion.room-emergency-tx", qos: .userInitiated)
    private let traceQueue = DispatchQueue(label: "matchsticks.driverstaion.room-safety-trace", qos: .utility)

    private let sink: any MatchRoomLocalSafetySink
    private let dispatchMode: MatchRoomSafetyDispatchMode
    private let synchronousTrace: Bool
    /// 单调时钟：开机以来的秒，与 `MatchRoomSystemClock` 同源。只用来读 `currentClockSeconds`，绝不换算成时间戳输出。
    private let now: @Sendable () -> TimeInterval
    /// 墙钟：Unix 纪元以来的秒。只用来生成对外 `updatedAtMs`；校时会让它前跳或后跳，所以绝不做任何安全判断的依据。
    private let wallClockNow: @Sendable () -> TimeInterval

    private var transportPort: (any MatchRoomEmergencyTransportPort)?
    private var traceObserver: (@Sendable (MatchRoomSafetyTraceEvent) -> Void)?

    // 以下状态全部归 safetyLock 保护
    private var engine = MatchRoomSafetyIncidentEngine()
    private var localEmergencyLatched = false
    private var latchGeneration: UInt64 = 0
    private var activeLatchIncident: MatchRoomEmergencyIncident?
    private var localMatchState: MatchRoomLocalMatchSafetyState = .idle
    private var assignedStation: AllianceStation?
    private var readyConsent = false
    private var currentAttachmentID: UInt64 = 0
    private var lastAbortedMatchID: UInt32 = 0
    private var rejectedOldMatchStarts = 0

    // 六类停机语义严格分列，绝不互相覆盖或伪装
    private var lastStopSemantic: MatchRoomStopSemantic?
    private var lastStopDetail: String?
    private var localDisableActive = false
    private var hostAbortedMatchActive = false
    private var roomLinkLossActive = false
    private var localSafetyGateLossActive = false
    private var robotReportedEmergencyActive = false

    private var deliveryStatus: MatchRoomEmergencyDeliveryStatus = .none
    private var localLatchTransitionCount = 0
    private var localSafetyActuationCount = 0
    private var manualResetCount = 0

    /// - Parameters:
    ///   - now: 单调时钟（开机以来的秒），只供 `currentClockSeconds` 读取。
    ///   - wallClockNow: 墙钟（Unix 纪元以来的秒），只供 `localV2EmergencyInput` / `peerV2EmergencyInput` /
    ///     `localRoomObservation` 生成 `updatedAtMs`。测试分别注入两把可控时钟，不依赖真实等待。
    public init(sink: any MatchRoomLocalSafetySink,
                transportPort: (any MatchRoomEmergencyTransportPort)? = nil,
                dispatchMode: MatchRoomSafetyDispatchMode = .asyncBackground,
                synchronousTrace: Bool = false,
                now: @escaping @Sendable () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
                wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.sink = sink
        self.transportPort = transportPort
        self.dispatchMode = dispatchMode
        self.synchronousTrace = synchronousTrace
        self.now = now
        self.wallClockNow = wallClockNow
        let initial = sink.readControlSnapshot()
        self.localEmergencyLatched = initial.estopLatched
        self.robotReportedEmergencyActive = initial.remoteEstopReported
    }

    public func setTransportPort(_ port: (any MatchRoomEmergencyTransportPort)?) {
        withSafetyLock { transportPort = port }
    }

    public func setTraceObserver(_ observer: (@Sendable (MatchRoomSafetyTraceEvent) -> Void)?) {
        withSafetyLock { traceObserver = observer }
    }

    /// 仅供测试：等待后台异步传输派发队列排空。
    public func flushTransportQueueForTest() {
        transportQueue.sync {}
    }

    /// 仅供测试：等待异步轨迹回调队列排空。
    public func flushTraceQueueForTest() {
        traceQueue.sync {}
    }

    // MARK: 房间生命周期（建房/入房成功即武装全场急停，不依赖站位、Ready、倒计时或开赛）

    public func beginJoiningRoom() {
        withSafetyLock {
            engine.beginJoining()
            assignedStation = nil
            readyConsent = false
            localMatchState = .idle
            roomLinkLossActive = false
        }
    }

    /// 房主建房成功：立即具备全场急停能力；初始站位为未分配、未 Ready；
    /// 若本机此前已处于急停锁存，建房不会自动解除锁存。
    public func activateHostRoom(roomID: MatchRoomID,
                                 membershipID: MatchRoomMembershipID,
                                 attachmentID: UInt64 = 1) {
        withSafetyLock {
            engine.activateHost(roomID: roomID, membershipID: membershipID, attachmentID: attachmentID)
            currentAttachmentID = engine.attachmentID
            assignedStation = nil
            readyConsent = false
            localMatchState = .idle
            lastAbortedMatchID = 0
            roomLinkLossActive = false
            hostAbortedMatchActive = false
            deliveryStatus = .none
        }
    }

    /// 成员入房成功：立即具备全场急停能力；初始站位为未分配、未 Ready；
    /// 若本机此前已处于急停锁存，入房不会自动解除锁存。
    public func activateMemberRoom(roomID: MatchRoomID,
                                   memberID: MatchRoomMemberID,
                                   membershipID: MatchRoomMembershipID,
                                   hostMembershipID: MatchRoomMembershipID,
                                   attachmentID: UInt64 = 1) {
        withSafetyLock {
            engine.activateMember(roomID: roomID, memberID: memberID, membershipID: membershipID,
                                  hostMembershipID: hostMembershipID, attachmentID: attachmentID)
            currentAttachmentID = engine.attachmentID
            assignedStation = nil
            readyConsent = false
            localMatchState = .idle
            lastAbortedMatchID = 0
            roomLinkLossActive = false
            hostAbortedMatchActive = false
            deliveryStatus = .none
        }
    }

    public func registerPeer(memberID: MatchRoomMemberID,
                             membershipID: MatchRoomMembershipID,
                             online: Bool = true) {
        withSafetyLock {
            engine.registerPeer(memberID: memberID, membershipID: membershipID, online: online)
        }
    }

    public func markPeerOffline(_ memberID: MatchRoomMemberID) {
        withSafetyLock { engine.markPeerOffline(memberID) }
    }

    public func removePeer(_ memberID: MatchRoomMemberID) {
        withSafetyLock { engine.removePeer(memberID) }
    }

    /// 房主分配、变更或取消本机站位：按 ADR-0031 变更站位必然清零 Ready。
    public func setAssignedStation(_ station: AllianceStation?) {
        withSafetyLock {
            if assignedStation != station {
                assignedStation = station
                readyConsent = false
            }
        }
    }

    /// 评估本机是否允许置 Ready：须在房、已分配站位、无活跃局次、无本机/远端急停、通过 SafetyGate。
    public func canRequestReady() -> Bool {
        let control = sink.readControlSnapshot()
        return withSafetyLock {
            canRequestReadyLocked(control: control)
        }
    }

    @discardableResult
    public func setReadyConsent(_ ready: Bool) -> Bool {
        if !ready {
            withSafetyLock { readyConsent = false }
            return true
        }
        let control = sink.readControlSnapshot()
        return withSafetyLock {
            guard canRequestReadyLocked(control: control) else { return false }
            readyConsent = true
            localDisableActive = false
            hostAbortedMatchActive = false
            return true
        }
    }

    /// 武装一局比赛：要求当前 attachment 匹配、局次新于已中止局次、已分配站位、已 Ready 且安全门放行。
    /// 重连后保持未 Ready，禁止自动恢复旧局。
    @discardableResult
    public func tryArmMatch(matchID: UInt32, attachmentID: UInt64) -> Bool {
        let control = sink.readControlSnapshot()
        return withSafetyLock {
            guard engine.stage == .inRoom,
                  attachmentID == currentAttachmentID,
                  matchID > lastAbortedMatchID,
                  readyConsent,
                  assignedStation != nil,
                  !localMatchState.isActive,
                  !localEmergencyLatched,
                  !robotReportedEmergencyActive,
                  !roomLinkLossActive,
                  !localSafetyGateLossActive,
                  SafetyGate.canEnable(control.safetyGateState) else {
                rejectedOldMatchStarts += 1
                return false
            }
            readyConsent = false
            localMatchState = .armed(matchID: matchID)
            localDisableActive = false
            hostAbortedMatchActive = false
            return true
        }
    }

    @discardableResult
    public func markMatchRunning(matchID: UInt32) -> Bool {
        let control = sink.readControlSnapshot()
        return withSafetyLock {
            guard case .armed(let armedID) = localMatchState, armedID == matchID,
                  engine.stage == .inRoom,
                  !localEmergencyLatched,
                  !robotReportedEmergencyActive,
                  !roomLinkLossActive,
                  !localSafetyGateLossActive,
                  SafetyGate.canEnable(control.safetyGateState) else { return false }
            localMatchState = .running(matchID: matchID)
            return true
        }
    }

    public func markMatchFinished(matchID: UInt32) {
        withSafetyLock {
            if localMatchState.matchID == matchID && localMatchState.isActive {
                localMatchState = .finished(matchID: matchID)
            }
        }
    }

    /// 通过既有物理安全门评估本机是否允许使能（本适配器绝不直接置使能，也绝不绕过 SafetyGate）。
    public func evaluateLocalEnableGate() -> SafetyGate.Decision {
        let control = sink.readControlSnapshot()
        let effectiveState: SafetyGate.State = withSafetyLock {
            var state = control.safetyGateState
            if localEmergencyLatched { state.estopEngaged = true }
            if robotReportedEmergencyActive { state.remoteEstopReported = true }
            if localSafetyGateLossActive { state.globalEstopReady = false }
            return state
        }
        return SafetyGate.evaluateEnable(effectiveState)
    }

    // MARK: 一、本机优先：停机键入口与本机触发全场急停

    /// 统一停机键入口：
    /// - 在已建房或入房成功的 v2 房间内，按下全局或前台 Space（即使未开赛、未倒计时、未分配站位、
    ///   未 Ready、非房主、非参赛成员、焦点在输入框或带修饰键、AI 正在控制）均立即触发本机锁存停机并广播急停；
    /// - Return 仅执行本机失能，绝不触发全场急停。
    @discardableResult
    public func handleStopKey(_ key: CoreBridge.StopKey,
                              source: CoreBridge.StopKeySource,
                              textFocused: Bool = false,
                              commandModified: Bool = false) -> MatchRoomStopKeyAction? {
        let control = sink.readControlSnapshot()
        let context: (roomMatchActive: Bool, roomEmergencyArmed: Bool) = withSafetyLock {
            (localMatchState.isActive, engine.isRoomEmergencyArmed)
        }
        guard let action = MatchRoomStopKeyPolicy.action(
            key: key,
            source: source,
            enabled: control.currentlyEnabled,
            practice: control.practiceActive,
            roomMatchActive: context.roomMatchActive,
            aiEngaged: control.aiEngaged,
            autonomous: control.autonomousMode,
            roomEmergencyArmed: context.roomEmergencyArmed,
            textFocused: textFocused,
            commandModified: commandModified
        ) else {
            return nil
        }
        switch action {
        case .roomGlobalEmergency:
            _ = triggerLocalRoomEmergency()
        case .localEstopOnly:
            _ = triggerLocalStandaloneEmergency()
        case .localDisableOnly:
            triggerLocalReturnDisable()
        case .autonomousStop:
            triggerLocalAutonomousStop()
        }
        return action
    }

    /// 任意在房成员按下 Space 触发全场急停（核心本机优先路径）：
    /// 1. 在短锁 `safetyLock` 内立即进入急停锁存态、中止本机局次、清 Ready 并生成事件键（零网络操作）；
    /// 2. 在 `actuationLock` 下同步调用本机既有安全落点完成失能、AI 切断、Practice 中止与失能补帧；
    /// 3. 释放全部锁后，才将急停出站事件交给多路传输层（默认后台异步派发，慢成员/阻塞写入绝不拖延本机停机）。
    @discardableResult
    public func triggerLocalRoomEmergency() -> MatchRoomLocalEmergencyResult {
        var incident: MatchRoomEmergencyIncident?
        var outbound: MatchRoomEmergencyOutbound?
        var deferred = false

        withSafetyLock {
            recordLocalEmergencyLatchLocked(semanticDetail: "localSpaceRoomEmergency")
            if engine.isRoomEmergencyArmed {
                let actions = engine.originateLocalEmergency()
                for action in actions {
                    switch action {
                    case .applyLocalLatch(let created):
                        incident = created
                        activeLatchIncident = created
                    case .dispatch(let send):
                        outbound = send
                        deliveryStatus = .dispatchedUnconfirmed
                    case .deferUntilReconnect(let created):
                        incident = created
                        activeLatchIncident = created
                        deferred = true
                        deliveryStatus = .partitionedLocalOnly
                    case .duplicateIgnored, .rejected:
                        break
                    }
                }
            }
        }

        emitTrace(.localLatchRecorded(incident))
        executeLocalEmergencySink(detail: "localSpaceRoomEmergency")

        if deferred, let incident {
            emitTrace(.deferredUntilReconnect(incident))
        }
        if let outbound {
            handoffOutbound(outbound)
        }
        return MatchRoomLocalEmergencyResult(localLatched: true,
                                             incident: incident,
                                             outbound: outbound,
                                             deferredUntilReconnect: deferred)
    }

    /// 非 v2 房间状态下的常规本机急停（不产生房间网络事件）。
    @discardableResult
    public func triggerLocalStandaloneEmergency() -> MatchRoomLocalEmergencyResult {
        withSafetyLock {
            recordLocalEmergencyLatchLocked(semanticDetail: "localStandaloneEmergency")
        }
        emitTrace(.localLatchRecorded(nil))
        executeLocalEmergencySink(detail: "localStandaloneEmergency")
        return MatchRoomLocalEmergencyResult(localLatched: true,
                                             incident: nil,
                                             outbound: nil,
                                             deferredUntilReconnect: false)
    }

    // MARK: 二、有效事件接收（独立于普通 messageID / revision / Ready / 局次过滤）

    /// 接收一条来自多路汇聚/传输层的急停事件：
    /// - 校验当前房间与传输来源身份；
    /// - 首个有效事件立即先完成本机锁存与安全失能，随后（仅房主）在锁外向全员转发；
    /// - 重复事件不重复产生状态变化，更绝不解除锁存；
    /// - 无效事件直接拒绝，零状态变化。
    @discardableResult
    public func receiveNetworkEmergency(_ envelope: MatchRoomEmergencyEnvelope) -> MatchRoomIncomingEmergencyResult {
        receiveNetworkEmergencyInternal(envelope, handoffToPort: true)
    }

    private func receiveNetworkEmergencyInternal(_ envelope: MatchRoomEmergencyEnvelope,
                                                 handoffToPort: Bool) -> MatchRoomIncomingEmergencyResult {
        enum Decision {
            case applyNew(MatchRoomEmergencyIncident, outbound: MatchRoomEmergencyOutbound?, relayTargets: [MatchRoomMemberID])
            case duplicate(MatchRoomEmergencyIncident)
            case reject(MatchRoomEmergencyRejection)
        }

        let decision: Decision = withSafetyLock {
            let actions = engine.receiveEmergency(envelope)
            var accepted: MatchRoomEmergencyIncident?
            var relay: MatchRoomEmergencyOutbound?
            var relayTargets: [MatchRoomMemberID] = []
            for action in actions {
                switch action {
                case .rejected(let reason):
                    return .reject(reason)
                case .duplicateIgnored(let dup):
                    return .duplicate(dup)
                case .applyLocalLatch(let created):
                    accepted = created
                    recordLocalEmergencyLatchLocked(semanticDetail: "remoteRoomEmergency")
                    activeLatchIncident = created
                case .dispatch(let outbound):
                    relay = outbound
                    if case .relayToMembers(_, let targets) = outbound {
                        relayTargets = targets
                    }
                    deliveryStatus = .dispatchedUnconfirmed
                case .deferUntilReconnect:
                    break
                }
            }
            guard let accepted else { return .reject(.invalidIncident) }
            return .applyNew(accepted, outbound: relay, relayTargets: relayTargets)
        }

        switch decision {
        case .reject(let reason):
            emitTrace(.invalidEmergencyRejected(reason))
            return .rejected(reason)
        case .duplicate(let incident):
            emitTrace(.duplicateEmergencyIgnored(incident))
            return .duplicateIgnored(incident)
        case .applyNew(let incident, let outbound, let relayTargets):
            emitTrace(.localLatchRecorded(incident))
            // 严格顺序：先同步执行本机锁存与安全失能，再转发给房间其他成员！
            executeLocalEmergencySink(detail: "remoteRoomEmergency:\(incident.description)")
            if handoffToPort, let outbound {
                handoffOutbound(outbound)
            }
            return .appliedNew(incident, relayedTargets: relayTargets)
        }
    }

    /// 正式对接 MSRM v2 P2 多路汇聚器（`MatchRoomMultilinkAggregator`）：
    /// 按两阶段严格顺序消费 `receive(...)` / `poll(at:)` / `prepareRejoin(...)` 产出的效果列表：
    /// - 第一阶段（纯本机安全优先，不触发任何网络发送）：先同步处理 `.emergency`，再处理本机 `.localDisableAndAbort`、
    ///   `.clearReady`、`.peerOffline` 与 `.roomTerminated`（房主中止与房间失联严格区分；房间退役绝不解除既有急停锁存；
    ///   单路 `.linkDown` 不误判为全链路失联）；
    /// - 第二阶段（本机安全已落完且全部安全锁已释放）：按原序交出 `.enqueue` 出站帧给外部传输回调或调用方。
    @discardableResult
    public func consumeMultilinkEffects(
        _ effects: [MatchRoomMultilinkEffect],
        fromLink: MatchRoomMultilinkPath.LinkID? = nil,
        deliveredByMembershipID: MatchRoomMultilinkProtocol.MembershipID? = nil,
        attachmentID: UInt64 = 1,
        outboundSink: ((MatchRoomMultilinkPath.Outbound) -> Void)? = nil
    ) -> MatchRoomMultilinkEffectOutcome {
        var outcome = MatchRoomMultilinkEffectOutcome()
        let localID = withSafetyLock { engine.localMemberID }
        let hasEnqueuedOutbound = effects.contains {
            if case .enqueue = $0 { return true }
            return false
        }
        var localDisabledInBatch = false

        // 第一阶段 A：急停事件最高优先级，先于其他任何效果与网络转发立即执行本机锁存与安全失能。
        for effect in effects {
            guard case .emergency(let msrmIncident) = effect else { continue }
            guard let mapped = MatchRoomEmergencyIncident(msrmIncident) else {
                emitTrace(.invalidEmergencyRejected(.invalidIncident))
                outcome.rejectedEmergencies.append(.invalidIncident)
                continue
            }
            let senderID = fromLink?.memberID ?? mapped.originMemberID
            let senderMembership = deliveredByMembershipID.map(MatchRoomMembershipID.init) ?? mapped.originMembershipID
            let linkKind = fromLink.map { MatchRoomEmergencyLinkKind($0.kind) } ?? .ethernet
            let envelope = MatchRoomEmergencyEnvelope(
                envelopeRoomID: mapped.roomID,
                transportSenderID: senderID,
                transportMembershipID: senderMembership,
                attachmentID: attachmentID,
                linkKind: linkKind,
                incident: mapped
            )
            // 若该批效果里已包含 P2 汇聚器生成的 .enqueue 转发帧，则不在本层重复派发 transportPort，交由第二阶段统一出站。
            let result = receiveNetworkEmergencyInternal(envelope, handoffToPort: !hasEnqueuedOutbound)
            switch result {
            case .appliedNew(let incident, _):
                outcome.appliedEmergencies.append(incident)
                outcome.localStopSemantics.append(.roomGlobalEmergency)
                localDisabledInBatch = true
            case .duplicateIgnored(let incident):
                outcome.duplicateEmergencies.append(incident)
            case .rejected(let reason):
                outcome.rejectedEmergencies.append(reason)
            }
        }

        // 第一阶段 B：非急停安全与生命周期效果（房主中止 / 全链路失联 / 清 Ready / 对端离线 / 房间退役）。
        for effect in effects {
            switch effect {
            case .localDisableAndAbort(let memberID, let reason):
                guard localID == nil || memberID == localID else { continue }
                if let linkReason = MatchRoomLinkLossReason(multilinkAbortReason: reason) {
                    onAllRoomLinksLost(reason: linkReason)
                    outcome.localStopSemantics.append(.roomLinkLoss)
                } else {
                    onHostAbortedMatch()
                    outcome.localStopSemantics.append(.hostAbortedMatch)
                }
                localDisabledInBatch = true
            case .clearReady(let memberID):
                guard localID == nil || memberID == localID else { continue }
                setReadyConsent(false)
                outcome.clearedLocalReady = true
            case .peerOffline(let memberID, _):
                markPeerOffline(memberID)
                outcome.offlinePeers.append(memberID)
            case .roomTerminated(let reason):
                outcome.roomTerminatedReason = reason
                if !localDisabledInBatch {
                    if let linkReason = MatchRoomLinkLossReason(multilinkAbortReason: reason) {
                        onAllRoomLinksLost(reason: linkReason)
                        outcome.localStopSemantics.append(.roomLinkLoss)
                    } else {
                        onHostAbortedMatch()
                        outcome.localStopSemantics.append(.hostAbortedMatch)
                    }
                    localDisabledInBatch = true
                }
                // 销毁房间会话：停止接收旧房间事件，绝不解除已存在的本机急停锁存。
                destroyRoomSession()
            case .enqueue(let outbound):
                outcome.outboundsToSend.append(outbound)
            case .emergency, .accepted, .heartbeatIgnored, .duplicate, .late, .rejected,
                 .removePeerFromMatch, .requestSnapshot, .linkDown:
                // 单路 .linkDown 仅代表该链路退出，只要房间尚有健康链路即绝不触发全链路停机。
                break
            }
        }

        // 第二阶段：全部本机安全输出已落完且不在任何安全锁内，再按原序交付给传输层写出。
        if let outboundSink {
            for outbound in outcome.outboundsToSend {
                outboundSink(outbound)
            }
        }
        return outcome
    }

    /// 本机按下 Space 触发全场急停并通过 P2 `MatchRoomMultilinkAggregator` 路由出站：
    /// 1. 先同步完成本机急停锁存、安全失能与本局中止（并释放全部安全锁）；
    /// 2. 随后才在安全锁外把出站急停事件交给 `MatchRoomMultilinkAggregator.send(.emergency(...))` 进行多路复制；
    /// 3. 任何阻塞写出、慢链路或单路溢出均不得拖延本机停机。
    @discardableResult
    public func triggerLocalEmergency(
        through aggregator: inout MatchRoomMultilinkAggregator,
        at now: TimeInterval,
        outboundSink: ((MatchRoomMultilinkPath.Outbound) -> Void)? = nil
    ) -> (result: MatchRoomLocalEmergencyResult, outboundsToSend: [MatchRoomMultilinkPath.Outbound]) {
        let localResult = triggerLocalRoomEmergency()
        guard let outbound = localResult.outbound else {
            return (localResult, [])
        }
        let routed = dispatchOutbound(outbound, through: &aggregator, at: now, outboundSink: outboundSink)
        return (localResult, routed)
    }

    /// 将本机安全完成后的出站急停意图交给 P2 `MatchRoomMultilinkAggregator` 路由（必须在安全锁外调用）。
    @discardableResult
    public func dispatchOutbound(
        _ outbound: MatchRoomEmergencyOutbound,
        through aggregator: inout MatchRoomMultilinkAggregator,
        at now: TimeInterval,
        outboundSink: ((MatchRoomMultilinkPath.Outbound) -> Void)? = nil
    ) -> [MatchRoomMultilinkPath.Outbound] {
        var effects: [MatchRoomMultilinkEffect] = []
        switch outbound {
        case .sendToHost(let incident):
            effects.append(contentsOf: aggregator.send(.emergency(incident.msrmV2Incident), to: .host, at: now))
        case .relayToMembers(let incident, let targets):
            for target in targets {
                effects.append(contentsOf: aggregator.send(.emergency(incident.msrmV2Incident), to: target, at: now))
            }
        case .replayToMember(_, let memberID):
            let batch = aggregator.incidentReplayBatch(to: memberID, after: nil, at: now)
            effects.append(contentsOf: batch.effects)
        }
        var outbounds: [MatchRoomMultilinkPath.Outbound] = []
        for effect in effects {
            if case .enqueue(let item) = effect {
                outbounds.append(item)
            }
        }
        if let outboundSink {
            for item in outbounds {
                outboundSink(item)
            }
        }
        return outbounds
    }

    /// 正式对接 MSRM v2 P1 急停事件结构：由多路传输层在连接级来源校验后直接交付。
    @discardableResult
    public func receiveMSRMv2EmergencyIncident(
        _ incident: MatchRoomMultilinkProtocol.Incident,
        receivedVia link: MatchRoomEmergencyLinkKind,
        deliveredByMemberID: MatchRoomMemberID,
        deliveredByMembershipID: MatchRoomMultilinkProtocol.MembershipID,
        attachmentID: UInt64 = 1,
        isReconnectReplay: Bool = false
    ) -> MatchRoomIncomingEmergencyResult {
        guard let mapped = MatchRoomEmergencyIncident(incident) else {
            emitTrace(.invalidEmergencyRejected(.invalidIncident))
            return .rejected(.invalidIncident)
        }
        let envelope = MatchRoomEmergencyEnvelope(
            envelopeRoomID: mapped.roomID,
            transportSenderID: deliveredByMemberID,
            transportMembershipID: MatchRoomMembershipID(deliveredByMembershipID),
            attachmentID: attachmentID,
            linkKind: link,
            incident: mapped,
            isReconnectReplay: isReconnectReplay
        )
        return receiveNetworkEmergency(envelope)
    }

    /// 正式对接 MSRM v2 P1 二进制线缆帧：直接复用 `MatchRoomMultilinkCodec` 严格解码，仅对独立急停频道触发本机安全。
    @discardableResult
    public func receiveMSRMv2WireFrame(
        _ wireData: Data,
        receivedVia link: MatchRoomEmergencyLinkKind,
        deliveredByMemberID: MatchRoomMemberID,
        deliveredByMembershipID: MatchRoomMultilinkProtocol.MembershipID,
        attachmentID: UInt64 = 1,
        isReconnectReplay: Bool = false
    ) -> Result<MatchRoomIncomingEmergencyResult, MatchRoomEmergencyWireDecodeError> {
        switch MatchRoomEmergencyEnvelope.decodeMSRMv2WireFrame(
            wireData,
            receivedVia: link,
            deliveredByMemberID: deliveredByMemberID,
            deliveredByMembershipID: MatchRoomMembershipID(deliveredByMembershipID),
            attachmentID: attachmentID,
            isReconnectReplay: isReconnectReplay
        ) {
        case .failure(let error):
            return .failure(error)
        case .success(let envelope):
            return .success(receiveNetworkEmergency(envelope))
        }
    }

    /// 导出本机当前急停锁存状态供 MSRM v2 P1 `SafetyReport`（`safetyState` 消息）只读上报；绝不包含远程复位语义。
    public func localMSRMv2SafetyReport(
        robotConnection: MatchRoomMultilinkProtocol.RobotConnection = .unknown,
        robotLinkKind: MatchRoomMultilinkProtocol.RobotLinkKind = .unknown
    ) -> MatchRoomMultilinkProtocol.SafetyReport {
        let state: MatchRoomMultilinkProtocol.EmergencyState = withSafetyLock {
            localEmergencyLatched ? .latched : .notLatched
        }
        return MatchRoomMultilinkProtocol.SafetyReport(
            robotConnection: robotConnection,
            robotLinkKind: robotLinkKind,
            emergency: state
        )
    }

    /// 接收对端通过 MSRM v2 P1 `SafetyReport` 汇报的急停只读视图；绝不影响或解除本机既有锁存。
    public func recordPeerMSRMv2SafetyReport(
        _ report: MatchRoomMultilinkProtocol.SafetyReport,
        for memberID: MatchRoomMemberID,
        evidence: MatchRoomEmergencyEvidence = .hostReport
    ) {
        recordPeerReportedEmergency(
            memberID: memberID,
            state: MatchRoomEmergencyPeerState(report.emergency),
            evidence: evidence
        )
    }

    /// 接收带新鲜度的对端自报急停展示数据。
    /// 安全底线：对端自报 notLatched 仅作展示，绝不解除本机急停锁存，也绝不清除去重历史。
    public func recordPeerReportedEmergency(memberID: MatchRoomMemberID,
                                            state: MatchRoomEmergencyPeerState,
                                            evidence: MatchRoomEmergencyEvidence,
                                            originMemberID: UInt32? = nil,
                                            incidentSequence: UInt64? = nil) {
        withSafetyLock {
            engine.recordPeerReportedEmergency(memberID: memberID, state: state, evidence: evidence,
                                               originMemberID: originMemberID, incidentSequence: incidentSequence)
            if state == .latched && evidence == .hostReport && deliveryStatus == .dispatchedUnconfirmed {
                deliveryStatus = .peerReportsObserved
            }
        }
    }

    // MARK: 三、断线、重连补送与房间销毁边界

    /// 全部房间链路丢失（或心跳超期 / 房主崩溃 / 房间关闭 / 状态冲突）：
    /// 本机立即失能、中止本局、清除 Ready；不伪造本机或远端急停锁存，也不清除既有本机急停锁存。
    public func onAllRoomLinksLost(reason: MatchRoomLinkLossReason) {
        withSafetyLock {
            engine.markAllLinksLost()
            roomLinkLossActive = true
            lastStopSemantic = .roomLinkLoss
            lastStopDetail = reason.rawValue
            readyConsent = false
            abortLocalMatchLocked(semantic: .roomLinkLoss)
            if deliveryStatus == .dispatchedUnconfirmed {
                deliveryStatus = .partitionedLocalOnly
            }
        }
        executeLocalDisableSink(semantic: .roomLinkLoss, detail: reason.rawValue)
    }

    /// 成员重连确认成功：保持未 Ready、禁止自动恢复旧局，按 ADR-0031 优先补送本机仍有效的急停事件。
    @discardableResult
    public func onMemberReconnected(newAttachmentID: UInt64) -> [MatchRoomEmergencyOutbound] {
        let replays: [MatchRoomEmergencyOutbound] = withSafetyLock {
            let list = engine.confirmMemberReconnected(newAttachmentID: newAttachmentID)
            currentAttachmentID = engine.attachmentID
            readyConsent = false
            roomLinkLossActive = false
            if !list.isEmpty {
                deliveryStatus = .dispatchedUnconfirmed
            }
            return list
        }
        for outbound in replays {
            handoffOutbound(outbound)
        }
        return replays
    }

    /// 房主确认成员重连成功：优先补送房间内全部已保留的有效急停事件，再恢复普通大厅同步。
    @discardableResult
    public func onHostPeerReconnected(memberID: MatchRoomMemberID,
                                      membershipID: MatchRoomMembershipID) -> [MatchRoomEmergencyOutbound] {
        let replays: [MatchRoomEmergencyOutbound] = withSafetyLock {
            let list = engine.confirmHostPeerReconnected(memberID, membershipID: membershipID)
            roomLinkLossActive = false
            return list
        }
        for outbound in replays {
            handoffOutbound(outbound)
        }
        return replays
    }

    /// 房间对象销毁或主动离房：停止接收旧 roomID 事件；
    /// 安全底线：绝不自动解除本机已经存在的急停锁存。
    public func destroyRoomSession() {
        let hadActiveMatch: Bool = withSafetyLock {
            let active = localMatchState.isActive
            engine.destroy()
            assignedStation = nil
            readyConsent = false
            if active {
                roomLinkLossActive = true
                lastStopSemantic = .roomLinkLoss
                lastStopDetail = "roomDestroyed"
                abortLocalMatchLocked(semantic: .roomLinkLoss)
            }
            return active
        }
        if hadActiveMatch {
            executeLocalDisableSink(semantic: .roomLinkLoss, detail: "roomDestroyed")
        }
    }

    // MARK: 四、其余四类独立停机语义（严格不与 Space 全场急停混用）

    /// Return / 本机失能：仅本机失能并中止本局、撤回 Ready；不锁存急停，不发全场急停，不解除已有锁存。
    public func triggerLocalReturnDisable() {
        withSafetyLock {
            localDisableActive = true
            lastStopSemantic = .localDisable
            lastStopDetail = "localDisable"
            readyConsent = false
            abortLocalMatchLocked(semantic: .localDisable)
        }
        executeLocalDisableSink(semantic: .localDisable, detail: "localDisable")
    }

    /// Autonomous A-Stop（Backspace）：仅本机失能并中止本局，不锁存急停，不发全场急停。
    public func triggerLocalAutonomousStop() {
        withSafetyLock {
            localDisableActive = true
            lastStopSemantic = .localDisable
            lastStopDetail = "autonomousStop"
            readyConsent = false
            abortLocalMatchLocked(semantic: .localDisable)
        }
        emitTrace(.localSafetySinkStarted(.localDisable, "autonomousStop"))
        actuationLock.lock()
        sink.applyLocalAutonomousStop()
        actuationLock.unlock()
        emitTrace(.localSafetySinkCompleted(.localDisable, "autonomousStop"))
    }

    /// 房主中止本局：中止本机参与的本局并清 Ready；不锁存急停，不伪造急停事件。
    public func onHostAbortedMatch(matchID: UInt32? = nil) {
        withSafetyLock {
            hostAbortedMatchActive = true
            lastStopSemantic = .hostAbortedMatch
            lastStopDetail = "abortedByHost"
            readyConsent = false
            if let matchID {
                lastAbortedMatchID = max(lastAbortedMatchID, matchID)
            }
            abortLocalMatchLocked(semantic: .hostAbortedMatch)
        }
        executeLocalDisableSink(semantic: .hostAbortedMatch, detail: "abortedByHost")
    }

    /// 本机安全门失效（看门狗 / 全局停机监听失效 / 回环豁免失效 / 生命周期边界 / 机器人掉线）：
    /// 立即本机失能、中止本局并撤回 Ready；不锁存急停，不向房间广播急停。
    public func onLocalSafetyGateLost(reason: MatchRoomLocalSafetyGateLossReason) {
        withSafetyLock {
            localSafetyGateLossActive = true
            lastStopSemantic = .localSafetyGateLoss
            lastStopDetail = reason.rawValue
            readyConsent = false
            abortLocalMatchLocked(semantic: .localSafetyGateLoss)
        }
        executeLocalDisableSink(semantic: .localSafetyGateLoss, detail: reason.rawValue)
    }

    /// 本机安全门恢复健康（仅清除安全门失效标记，绝不自动重新使能，绝不自动恢复 Ready 或旧局，绝不清除急停锁存）。
    public func onLocalSafetyGateRecovered() {
        withSafetyLock {
            localSafetyGateLossActive = false
        }
    }

    /// 机器人自身回传急停（ADR-0018）：
    /// 当帧失能、中止本局并清 Ready；与 Space 全场急停严格分离，不锁存本机 Space 急停位，不向房间广播急停。
    public func onRobotReportedEmergency(active: Bool) {
        if !active {
            withSafetyLock { robotReportedEmergencyActive = false }
            return
        }
        withSafetyLock {
            robotReportedEmergencyActive = true
            lastStopSemantic = .robotReportedEmergency
            lastStopDetail = "robotReportedEmergency"
            readyConsent = false
            abortLocalMatchLocked(semantic: .robotReportedEmergency)
        }
        executeLocalDisableSink(semantic: .robotReportedEmergency, detail: "robotReportedEmergency")
    }

    // MARK: 五、仅限本机的人工急停复位（保留协议去重历史，不发任何网络消息）

    /// 本机操作员显式人工复位急停锁存：
    /// - 绝不通过网络触发，绝不发送任何网络复位消息；
    /// - 保留房间协议层的去重历史与重连补送历史，确保旧副本不能借复位再次锁存，
    ///   而新的有效急停事件仍可立即再次锁存；
    /// - 若复位过程中并发到来新的急停锁存，按 fail-closed 重新锁存（锁存永远胜出）。
    @discardableResult
    public func performManualLocalReset() -> Bool {
        actuationLock.lock()
        defer { actuationLock.unlock() }

        let sinkLatched = sink.readControlSnapshot().estopLatched
        let shouldClear: Bool = withSafetyLock {
            guard localEmergencyLatched || sinkLatched else { return false }
            localEmergencyLatched = false
            activeLatchIncident = nil
            manualResetCount += 1
            return true
        }
        guard shouldClear else { return false }

        sink.clearLocalEmergencyLatch()

        // 并发竞态兜底：若在 clearLocalEmergencyLatch 期间另一线程触发了新急停，立即重新锁存。
        let racedNewLatch = withSafetyLock { localEmergencyLatched }
        if racedNewLatch {
            sink.applyLocalEmergencyLatchAndStop(detail: "concurrentLatchDuringReset")
            return false
        }
        emitTrace(.manualResetCompleted)
        return true
    }

    // MARK: 只读安全快照（供对话 12 P5 状态契约与测试断言）

    public func readOnlySafetySnapshot() -> MatchRoomEmergencyReadOnlyState {
        let control = sink.readControlSnapshot()
        return withSafetyLock {
            let effectiveLatched = localEmergencyLatched || control.estopLatched
            let effectiveRobotEmergency = robotReportedEmergencyActive || control.remoteEstopReported
            var gateState = control.safetyGateState
            if effectiveLatched { gateState.estopEngaged = true }
            if effectiveRobotEmergency { gateState.remoteEstopReported = true }
            if localSafetyGateLossActive { gateState.globalEstopReady = false }

            let pendingReplays = engine.stage == .reconnecting
                ? (engine.isHost ? engine.retainedRoomIncidents.count : engine.originatedIncidents.count)
                : 0
            let flags = MatchRoomEmergencyReadOnlyState.StopSemanticsFlags(
                lastStopSemantic: lastStopSemantic?.rawValue,
                lastStopDetail: lastStopDetail,
                localDisableActive: localDisableActive,
                hostAbortedMatchActive: hostAbortedMatchActive,
                roomGlobalEmergencyLatched: effectiveLatched && activeLatchIncident != nil,
                roomLinkLossActive: roomLinkLossActive,
                localSafetyGateLossActive: localSafetyGateLossActive,
                robotReportedEmergencyActive: effectiveRobotEmergency
            )
            return MatchRoomEmergencyReadOnlyState(
                schemaVersion: 2,
                sessionStage: engine.stage.rawValue,
                roomID: engine.roomID.map { String($0.rawValue) },
                localMemberID: engine.localMemberID?.rawValue,
                roomEmergencyArmed: engine.isRoomEmergencyArmed,
                localEmergencyState: effectiveLatched
                    ? MatchRoomEmergencyPeerState.latched.rawValue
                    : MatchRoomEmergencyPeerState.notLatched.rawValue,
                localEmergencyEvidence: MatchRoomEmergencyEvidence.localDirect.rawValue,
                activeLatchOriginMemberID: activeLatchIncident?.originMemberID.rawValue,
                activeLatchIncidentSequence: activeLatchIncident.map { String($0.incidentSequence) },
                activeLatchRoomID: activeLatchIncident.map { String($0.roomID.rawValue) },
                deliveryStatus: deliveryStatus.rawValue,
                localMatchState: localMatchState.stateName,
                localMatchID: localMatchState.matchID,
                assignedStation: assignedStation.map { Int($0.rawValue) },
                readyConsent: readyConsent,
                canEnableLocalRobot: SafetyGate.canEnable(gateState),
                canSetReady: canRequestReadyLocked(control: control),
                seenIncidentCount: engine.seenIncidents.count,
                pendingReplayCount: pendingReplays,
                localLatchTransitionCount: localLatchTransitionCount,
                localSafetyActuationCount: localSafetyActuationCount,
                manualResetCount: manualResetCount,
                stopSemantics: flags,
                peerEmergencies: engine.orderedPeerViews()
            )
        }
    }

    public var rejectedOldMatchStartCount: Int {
        withSafetyLock { rejectedOldMatchStarts }
    }

    public var seenIncidentCount: Int {
        withSafetyLock { engine.seenIncidents.count }
    }

    public var duplicateIncidentCount: Int {
        withSafetyLock { engine.duplicateIncidentCount }
    }

    public var rejectedIncidentCount: Int {
        withSafetyLock { engine.rejectedIncidentCount }
    }

    /// 单调时钟读数（开机以来的秒）。仅供期限、顺序类调用方使用；它不是时间戳，不得写进任何对外时间字段。
    public var currentClockSeconds: TimeInterval { now() }

    // MARK: P5 只读状态契约直连投影（对接 RoomStatusContract.swift）

    /// 将本机急停观测投影为 P5 `RoomV2EmergencyInput`，供 `RoomStateViewBuilder.buildFromV2` 直接消费。
    /// `updatedAtMs` 取观测时刻的墙钟；墙钟读数无法换算时为 nil（契约：未知时为 nil），状态本身照常输出。
    public func localV2EmergencyInput() -> RoomV2EmergencyInput {
        let control = sink.readControlSnapshot()
        let updatedMs = currentWallClockMillis()
        return withSafetyLock {
            let latched = localEmergencyLatched || control.estopLatched
            let state: RoomV2EmergencyInput.State = latched ? .latched : .notLatched
            return RoomV2EmergencyInput(
                state: state,
                originMemberID: latched ? (activeLatchIncident?.originMemberID.rawValue ?? engine.localMemberID?.rawValue) : nil,
                incidentSequence: latched ? activeLatchIncident?.incidentSequence : nil,
                updatedAtMs: updatedMs,
                lastKnownState: state
            )
        }
    }

    /// 将指定远端成员的急停视图投影为 P5 `RoomV2EmergencyInput`（失联/未知时诚实退化，绝不伪造已急停或已解除）。
    /// `updatedAtMs` 取观测时刻的墙钟；从未登记的对端与未知状态不带时间戳。
    public func peerV2EmergencyInput(for memberID: MatchRoomMemberID) -> RoomV2EmergencyInput {
        let updatedMs = currentWallClockMillis()
        return withSafetyLock {
            guard let view = engine.peerViews[memberID] else {
                return RoomV2EmergencyInput(state: .unknown, updatedAtMs: nil, lastKnownState: nil)
            }
            let parsedState = RoomV2EmergencyInput.State(rawValue: view.state) ?? .unknown
            let isStale = view.evidence == MatchRoomEmergencyEvidence.staleReport.rawValue
            let seq = view.incidentSequence.flatMap(UInt64.init)
            if isStale {
                return RoomV2EmergencyInput(
                    state: .unknown,
                    originMemberID: view.originMemberID,
                    incidentSequence: seq,
                    updatedAtMs: updatedMs,
                    lastKnownState: parsedState == .unknown ? nil : parsedState
                )
            }
            return RoomV2EmergencyInput(
                state: parsedState,
                originMemberID: view.originMemberID,
                incidentSequence: seq,
                updatedAtMs: parsedState == .unknown ? nil : updatedMs,
                lastKnownState: parsedState == .unknown ? nil : parsedState
            )
        }
    }

    /// 将本机直接事实投影为 P5 `RoomViewEmergency`（`evidence = "localDirect"`）。
    public func localRoomViewEmergency() -> RoomViewEmergency {
        let input = localV2EmergencyInput()
        return RoomViewEmergency(
            state: input.state.rawValue,
            evidence: MatchRoomEmergencyEvidence.localDirect.rawValue,
            originMemberID: input.originMemberID,
            incidentSequence: input.incidentSequence.map(RoomUInt64Decimal.encode),
            updatedAtMs: input.updatedAtMs.map(RoomUInt64Decimal.encode),
            stale: false,
            lastKnownState: input.lastKnownState?.rawValue
        )
    }

    /// 将本机机器人连接与急停观测投影为 P5 `RoomLocalObservation`。
    /// `updatedAtMs` 取观测时刻的墙钟；墙钟读数无法换算时为 nil。
    public func localRoomObservation() -> RoomLocalObservation {
        let control = sink.readControlSnapshot()
        let latched = withSafetyLock { localEmergencyLatched || control.estopLatched }
        return RoomLocalObservation(
            robotCommState: control.commConnected ? "connected" : "disconnected",
            localEstopLatched: latched,
            updatedAtMs: currentWallClockMillis()
        )
    }

    /// 把墙钟秒换算成 P5 契约的 Unix 毫秒。只在所有安全锁之外、由三个只读投影调用。
    /// NaN、无穷、负数与超出 UInt64 的读数都是「不知道」，返回 nil 并由契约输出 null；
    /// 绝不退化成 0（那是 1970 年，是一个错误的时间点），也绝不让 `UInt64(...)` 陷阱。
    /// 秒 × 1000 先于整数换算做范围判断：有限且不小于 0 且小于 2^64 的结果才能安全转换。
    private func currentWallClockMillis() -> UInt64? {
        let seconds = wallClockNow()
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let millis = seconds * 1000
        guard millis.isFinite, millis >= 0, millis < 0x1p64 else { return nil }
        return UInt64(millis.rounded())
    }

    // MARK: 内部辅助

    private func withSafetyLock<T>(_ body: () -> T) -> T {
        safetyLock.lock()
        defer { safetyLock.unlock() }
        return body()
    }

    private func canRequestReadyLocked(control: MatchRoomLocalControlSnapshot) -> Bool {
        guard engine.stage == .inRoom,
              assignedStation != nil,
              !localMatchState.isActive,
              !localEmergencyLatched,
              !robotReportedEmergencyActive,
              !roomLinkLossActive,
              !localSafetyGateLossActive,
              !control.currentlyEnabled,
              !control.practiceActive,
              !control.aiEngaged else { return false }
        var gateState = control.safetyGateState
        if localEmergencyLatched { gateState.estopEngaged = true }
        if robotReportedEmergencyActive { gateState.remoteEstopReported = true }
        return SafetyGate.canEnable(gateState)
    }

    private func recordLocalEmergencyLatchLocked(semanticDetail: String) {
        if !localEmergencyLatched {
            localLatchTransitionCount += 1
        }
        localEmergencyLatched = true
        latchGeneration &+= 1
        localSafetyActuationCount += 1
        lastStopSemantic = .roomGlobalEmergency
        lastStopDetail = semanticDetail
        readyConsent = false
        abortLocalMatchLocked(semantic: .roomGlobalEmergency)
    }

    private func abortLocalMatchLocked(semantic: MatchRoomStopSemantic) {
        if let activeID = localMatchState.matchID {
            lastAbortedMatchID = max(lastAbortedMatchID, activeID)
            if localMatchState.isActive {
                localMatchState = .aborted(matchID: activeID, semantic: semantic)
            }
        }
    }

    private func executeLocalEmergencySink(detail: String) {
        emitTrace(.localSafetySinkStarted(.roomGlobalEmergency, detail))
        actuationLock.lock()
        sink.applyLocalEmergencyLatchAndStop(detail: detail)
        actuationLock.unlock()
        emitTrace(.localSafetySinkCompleted(.roomGlobalEmergency, detail))
    }

    private func executeLocalDisableSink(semantic: MatchRoomStopSemantic, detail: String) {
        emitTrace(.localSafetySinkStarted(semantic, detail))
        actuationLock.lock()
        sink.applyLocalDisableAndAbort(semantic: semantic, detail: detail)
        actuationLock.unlock()
        emitTrace(.localSafetySinkCompleted(semantic, detail))
    }

    /// 必须在所有安全锁之外调用：把急停出站意图交给多路传输层。
    private func handoffOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        let port = withSafetyLock { transportPort }
        guard let port else { return }
        switch dispatchMode {
        case .asyncBackground:
            transportQueue.async { [weak self] in
                self?.emitTrace(.transportEnqueueStarted(outbound))
                port.enqueueEmergencyOutbound(outbound)
                self?.emitTrace(.transportEnqueueCompleted(outbound))
            }
        case .synchronousAfterLocalSafety:
            emitTrace(.transportEnqueueStarted(outbound))
            port.enqueueEmergencyOutbound(outbound)
            emitTrace(.transportEnqueueCompleted(outbound))
        }
    }

    private func emitTrace(_ event: MatchRoomSafetyTraceEvent) {
        let observer = withSafetyLock { traceObserver }
        guard let observer else { return }
        if synchronousTrace {
            observer(event)
        } else {
            traceQueue.async { observer(event) }
        }
    }
}
