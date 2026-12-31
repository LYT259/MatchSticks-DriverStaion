import Foundation
import DSCore

// MARK: - 联机练习房间：状态 JSON（ADR-0024 第 4 节）
//
// 这里的类型就是交给前端的契约：字段名即 JSON 键名（驼峰）。改字段即破坏性变更，须同步 ADR-0024 与
// app/src-tauri/tests/room_bridge.rs。

/// 房间套接字绑在本机的哪里。kind：any（0.0.0.0，按系统路由）/ loopback（127.0.0.1）/ interface（指定网卡）/ address（指定 IPv4 地址）。
public struct RoomStatusBinding: Codable, Equatable, Sendable {
    public var kind: String
    public var name: String?
    public var address: String?
}

/// 一块可选的比赛网卡：启用、非回环、非虚拟、带 IPv4 地址与掩码的物理网卡。
public struct RoomMatchInterface: Codable, Equatable, Sendable {
    public var name: String
    public var index: UInt32
    /// 网卡自己的 IPv4 地址。
    public var address: String
    /// 这块网卡的定向广播地址。
    public var broadcast: String
}

public struct RoomStatus: Codable, Equatable, Sendable {
    public struct LocalMember: Codable, Equatable, Sendable {
        public var name: String
        /// 0–5：red1…red3、blue1…blue3。
        public var station: Int
        public var isHost: Bool
        public var isReady: Bool
        public var editGrants: [String]
        public var isConnected: Bool
    }
    public struct Schedule: Codable, Equatable, Sendable {
        public var autoSeconds: Int
        public var transitionSeconds: Int
        public var teleopSeconds: Int
    }
    public struct Participant: Codable, Equatable, Sendable {
        public var id: Int
        public var name: String
        public var station: Int
    }
    /// 房主权威的房间状态。kind：lobby / armed / running / finished。
    public struct State: Codable, Equatable, Sendable {
        public var kind: String
        public var matchID: Int?
        /// finished 时：completed / abortedByHost。
        public var endReason: String?
        public var participants: [Participant]?
    }
    public struct Member: Codable, Equatable, Sendable {
        public var id: Int
        public var name: String
        public var station: Int
        public var isHost: Bool
        public var isReady: Bool
        public var editGrants: [String]
        public var isConnected: Bool
    }
    public struct Snapshot: Codable, Equatable, Sendable {
        public var roomCode: String
        public var schedule: Schedule
        public var state: State
        public var members: [Member]
    }
    /// 本机正在参与的联机局次。state：idle / armed / running / finished / aborted。
    public struct Run: Codable, Equatable, Sendable {
        public var state: String = "idle"
        public var matchID: Int?
        /// auto / transition / teleop。
        public var phase: String?
        /// 距统一开赛时刻还有多少秒（仅 armed）。
        public var startIn: Double?
        /// 距本局结束还有多少秒（仅 running）。
        public var remaining: Double?
        /// 距当前阶段结束还有多少秒（仅 running）。
        public var phaseRemaining: Double?
        /// 本机中止本局的原因码（state = aborted），见 ADR-0024 第 6 节。
        public var reason: String?
        /// 起跑或 Teleop 再使能被本地安全门拒绝的原因码（reason = startRefused / teleopRefused 时）。
        public var refusal: String?
    }
    public struct Ready: Codable, Equatable, Sendable {
        /// 操作员的 Ready 意图仍在：联机开赛只在这份同意存续期间才会让本机使能。
        public var consent: Bool = false
        public var canReady: Bool = false
        public var refusal: String?
    }
    /// 房主专属：发起开赛、中止本局、回大厅此刻能不能做。
    public struct Start: Codable, Equatable, Sendable {
        public var canStart: Bool = false
        public var refusal: String?
        public var canAbort: Bool = false
        public var canReturnToLobby: Bool = false
    }
    public struct Edit: Codable, Equatable, Sendable {
        public var auto: Bool = false
        public var transition: Bool = false
        public var teleop: Bool = false
    }
    public struct Hit: Codable, Equatable, Sendable {
        public var roomCode: String
        public var hostName: String
        public var address: String
        public var port: Int
    }
    public struct Discovery: Codable, Equatable, Sendable {
        public var running: Bool
        public var hits: [Hit]
    }
    public struct Failure: Codable, Equatable, Sendable {
        public var operation: String
        public var code: String
        public var detail: String?
    }
    public struct Event: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var kind: String
        public var value: String?
        public var detail: String?
    }

    /// none / host / member
    public var role: String = "none"
    /// idle / joining / rejoining / inRoom / hostLost / hosting
    public var stage: String = "idle"
    public var roomCode: String?
    public var port: Int?
    /// 成员端：房主的地址（发现或手填）与显示名。
    public var hostAddress: String?
    public var hostName: String?
    /// idle / waiting / connecting / connected
    public var link: String = "idle"
    public var binding: RoomStatusBinding = RoomStatusBinding(kind: "any")
    public var memberID: Int?
    public var local: LocalMember?
    public var snapshot: Snapshot?
    public var run: Run = Run()
    public var ready: Ready = Ready()
    public var start: Start?
    public var edit: Edit = Edit()
    /// 联机赛已武装或进行中：运行态配置锁与维护操作锁生效。
    public var controlsLocked: Bool = false
    public var discovery: Discovery?
    public var lastError: Failure?
    public var events: [Event] = []
    /// ADR-0031 P5 只读状态契约（schemaVersion = 2）：追加字段，旧消费者忽略即可保持完全兼容。
    public var view: RoomStateView = .idle
}

/// `v2_export_p7_bundle` 成功时的 P7 导出摘要（只含结构化元信息与校验和）。
public struct RoomP7ExportSummary: Codable, Equatable, Sendable {
    public var directory: String
    public var lineCount: Int
    public var truncated: Bool
    public var clockAnomalies: Int
    public var droppedEventCount: Int
    public var deviceSHA256: String
    public var eventsSHA256: String
    public var writtenAt: String
}

/// 一次房间命令的结果。ok 为 false 时 code 是 ADR-0024 第 5 节的错误码；room 是命令返回那一刻的完整房间状态。
public struct RoomReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var code: String?
    public var detail: String?
    public var room: RoomStatus
    /// host_create / v2_host_create / v2_member_join 成功：房间码与实际端口。
    public var roomCode: String?
    public var roomPort: Int?
    /// interfaces：可选的比赛网卡。
    public var interfaces: [RoomMatchInterface]?
    /// v2_host_create 成功：房间 ID（十进制 UInt64 字符串）；v1 响应始终为 nil（不输出键）。
    public var roomID: String? = nil
    /// v2_member_join / v2_member_add_path / v2_member_drop_path：路径介质与实例号（十进制 UInt64 字符串）。
    public var pathKind: String? = nil
    public var pathInstanceID: String? = nil
    /// v2_* 命令返回的 P4 本机只读安全快照；v1 响应始终为 nil（不输出键）。
    public var v2Safety: MatchRoomEmergencyReadOnlyState? = nil
    /// v2_export_p7_bundle 成功时的导出摘要；其他响应为 nil。
    public var p7Export: RoomP7ExportSummary? = nil
}

// MARK: - 本机联机局次

/// 本机正在参与的联机局次。这是 CoreBridge 的控制状态（归它的锁保护），不是交给前端的那份：
/// 交给前端的视图是 RoomStatus.Run。房间输出只能把它往前推，每到一个会使能的推进点都重新过本地安全门。
struct RoomRunState: Equatable {
    enum Step: Equatable {
        /// 不在任何局次里。
        case idle
        /// 已采纳同步开赛，等待统一开赛时刻。
        case armed
        /// 已起跑；roomPhase 是当前阶段。
        case running
        /// 时间表走完，或房主结束了这一局。
        case finished
        /// 本机中止了这一局：此后它不再产生任何使能请求。
        case aborted
    }

    var step: Step = .idle
    var matchID: UInt32?
    var roomPhase: MatchRoomPhase?
    /// 统一开赛时刻，房间时钟（单调）。
    var startAt: TimeInterval = 0
    var schedule: MatchRoomSchedule?
    /// 房间分配给本机的站位：起跑时同步到控制快照。
    var station: AllianceStation = .red1
    var reason: String?
    var refusal: String?
    /// 本机中止之后，房间里那一局是否已经结束。没结束的这段时间运行态锁继续生效：本机仍在那一局里，
    /// 只是不再使能；到 matchEnded（或离房、房主失联）为止。
    var roomMatchOver = true
    /// #203：权威快照是否出现过 ≥ 本局局次号的局次状态（armed / running / finished）。
    /// 错过开赛的成员从未武装过，手里的 lobby 快照可能是开赛前的旧帧——lobby 放锁需要这份证据。
    var sawRoomMatch = false

    /// 武装或进行中。
    var isActive: Bool { step == .armed || step == .running }

    /// 联机赛占着本机运行态：武装、进行中，或本机中止之后房间里那一局还没结束。
    /// 运行态配置锁、维护操作锁与「手动使能 / 单机 Practice 被拒」都从它来。
    var locksControl: Bool { isActive || (step == .aborted && !roomMatchOver) }

    mutating func reset() { self = RoomRunState() }
}

// MARK: - 配置

/// 房间传输的配置。生产用默认端口 19795 与系统路由；测试注入回环绑定、临时端口与短时间参数。
public struct MatchRoomConfiguration: Sendable {
    public var port: UInt16
    public var bind: MatchRoomTransportBinding
    public var timings: MatchRoomTimings
    public var tickInterval: TimeInterval
    public var reconnectInterval: TimeInterval
    public var discoveryTimeout: TimeInterval
    public var clock: any MatchRoomClock
    /// 只供只读视图记录 Unix 时间。锁内读取，注入的时钟须快速返回且不得回调桥接层。
    public var wallClockNow: @Sendable () -> TimeInterval
    public var random: MatchRoomRandomSource
    /// 本机持久安装 UUID（测试可直接注入；为 nil 时按 deviceIDStorageURL 加载或生成内存随机 UUID）。
    public var deviceID: String?
    /// 可选的持久设备标识文件路径（生产桌面宿主可指定到数据目录；默认 nil 避免测试污染正式目录）。
    public var deviceIDStorageURL: URL?
    /// 可选的本机 OS 覆盖（仅测试注入；默认自动实测当前宿主操作系统）。
    public var localOS: RoomViewOS?
    /// 显式 MSRM v2 运行时门控（默认 `.disabled` fail-closed；生产 v1 路径保持零变化）。
    public var v2Gate: RoomV2RuntimeGate
    /// 可选的 MSRM v2 多路时间参数覆盖（默认 nil，使用 `RoomV2RuntimeSession.Configuration` 默认值）。
    public var v2Timings: MatchRoomMultilinkAggregator.Timings?
    /// MSRM v2 急停出站派发模式（默认 `.asyncBackground` 隔离慢链路）。
    public var v2EmergencyDispatchMode: MatchRoomSafetyDispatchMode
    /// 可选的 MSRM v2 远端安全报告时效上限（默认 nil）。
    public var v2ReportLifetime: TimeInterval?
    /// 可选的 MSRM v2 本机机器人物理介质提示（默认 nil）。
    public var v2RobotLinkKind: RoomV2RobotInput.LinkKind?
    /// 可选的 MSRM v2 P7 证据采集器（默认 nil）。
    public var v2P7Exporter: RoomP7EvidenceExporter?
    /// 可选的 MSRM v2 房主端 TCP 链路分类器（默认 nil，由回环/测试按需注入）。
    public var v2PathClassifier: (@Sendable (MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)?

    public init(port: UInt16 = MatchRoomTransportDefaults.port,
                bind: MatchRoomTransportBinding = .any,
                timings: MatchRoomTimings = MatchRoomTimings(),
                tickInterval: TimeInterval? = nil,
                reconnectInterval: TimeInterval? = nil,
                discoveryTimeout: TimeInterval = 1.5,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                random: MatchRoomRandomSource = .system,
                deviceID: String? = nil,
                deviceIDStorageURL: URL? = nil,
                localOS: RoomViewOS? = nil,
                wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
                v2Gate: RoomV2RuntimeGate = .disabled,
                v2Timings: MatchRoomMultilinkAggregator.Timings? = nil,
                v2EmergencyDispatchMode: MatchRoomSafetyDispatchMode = .asyncBackground,
                v2ReportLifetime: TimeInterval? = nil,
                v2RobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
                v2P7Exporter: RoomP7EvidenceExporter? = nil,
                v2PathClassifier: (@Sendable (MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)? = nil) {
        self.port = port
        self.bind = bind
        self.timings = timings
        // 驱动周期与重连间隔跟传输层的默认配置走（ADR-0020）：周期取「等待开赛重发周期」与心跳周期的小者再除以四。
        self.tickInterval = tickInterval ?? MatchRoomHostTransport.Configuration.default(timings: timings).tickInterval
        self.reconnectInterval = reconnectInterval ?? min(timings.heartbeatInterval, 1)
        self.discoveryTimeout = discoveryTimeout
        self.clock = clock
        self.wallClockNow = wallClockNow
        self.random = random
        self.deviceID = deviceID
        self.deviceIDStorageURL = deviceIDStorageURL
        self.localOS = localOS
        self.v2Gate = v2Gate
        self.v2Timings = v2Timings
        self.v2EmergencyDispatchMode = v2EmergencyDispatchMode
        self.v2ReportLifetime = v2ReportLifetime
        self.v2RobotLinkKind = v2RobotLinkKind
        self.v2P7Exporter = v2P7Exporter
        self.v2PathClassifier = v2PathClassifier
    }

    /// 生产配置：端口 19795、按系统路由，时间参数取 ADR-0017 的默认值。
    public static var production: MatchRoomConfiguration { MatchRoomConfiguration() }
}

// MARK: - 原因码与名字

extension MatchRoomRejectReason {
    /// 机器可读的原因码（ADR-0024 第 5 节）：房间权威的拒绝沿用原名，桥接层不另起一套。
    var code: String {
        switch self {
        case .forbidden: return "forbidden"
        case .notAMember: return "notAMember"
        case .roomNotFound: return "roomNotFound"
        case .roomFull: return "roomFull"
        case .invalidName: return "invalidName"
        case .invalidDuration: return "invalidDuration"
        case .notEditable: return "notEditable"
        case .stationOccupied: return "stationOccupied"
        case .unknownMember: return "unknownMember"
        case .notInLobby: return "notInLobby"
        case .startNotAllowed: return "startNotAllowed"
        case .noActiveMatch: return "noActiveMatch"
        case .alreadyHosting: return "alreadyHosting"
        case .notHosting: return "notHosting"
        case .unknownResumeToken: return "unknownResumeToken"
        case .invalidRequest: return "invalidRequest"
        }
    }
}

extension MatchRoomPhase {
    /// 交给前端的名字：auto / transition / teleop。线上值 0 / 1 / 2，命令参数用数字。
    var jsonName: String {
        switch self {
        case .auto: return "auto"
        case .transition: return "transition"
        case .teleop: return "teleop"
        }
    }
}

extension MatchRoomTransportBinding {
    /// 状态 JSON 里的绑定描述。
    var jsonDescription: RoomStatusBinding {
        switch self {
        case .any: return RoomStatusBinding(kind: "any")
        case .loopback: return RoomStatusBinding(kind: "loopback")
        case .address(let address): return RoomStatusBinding(kind: "address", name: nil, address: address)
        case .interface(let name): return RoomStatusBinding(kind: "interface", name: name)
        }
    }
}

// MARK: - 桥接

/// 联机练习房间在控制宿主里的落点（ADR-0024）：持有房间传输与发现，把房间输出交给 CoreBridge，
/// 并替界面执行房间命令。它是网络与会话层；使能与否的裁决全在 CoreBridge。
///
/// 线程与锁：
/// - 传输层的本地操作可能阻塞（成员端往房主连接上写，最长等一个发送超时；关房 / 离房要等后台线程退出）。
///   它们一律在 CoreBridge 的锁之外调用，只排在命令线程之间（operationLock）。本机停机入口不经过这里，
///   所以永远不会排在一次卡着的房间网络操作后面。
/// - 传输层的回调在它自己的后台线程上发出，经 handle 交给 CoreBridge 的锁内裁决。
/// - 会话对象的读写在 CoreBridge 的锁内（状态渲染也在那把锁里读它们的视图）；读视图只拿传输层自己的
///   状态锁，那把锁从不跨着套接字调用持有。
public final class MatchRoomBridge: @unchecked Sendable {
    public enum Operation {
        public static let status = "status"
        public static let interfaces = "interfaces"
        public static let hostCreate = "host_create"
        public static let discoveryStart = "discovery_start"
        public static let discoveryCancel = "discovery_cancel"
        public static let join = "join"
        public static let leave = "leave"
        public static let kickMember = "kick_member"
        public static let setReady = "set_ready"
        public static let assignStation = "assign_station"
        public static let setEditGrant = "set_edit_grant"
        public static let setDuration = "set_duration"
        public static let startMatch = "start_match"
        public static let abortMatch = "abort_match"
        public static let returnToLobby = "return_to_lobby"
        public static let closeRoom = "close_room"
        public static let all: [String] = [status, interfaces, hostCreate, discoveryStart, discoveryCancel, join, leave,
                                           kickMember, setReady, assignStation, setEditGrant, setDuration, startMatch,
                                           abortMatch, returnToLobby, closeRoom]

        // 显式门控的 MSRM v2 生命周期命令（默认 fail-closed，仅在 v2Gate 显式开启时放行；不进入 v1 的 all 表）。
        public static let v2HostCreate = "v2_host_create"
        public static let v2MemberJoin = "v2_member_join"
        public static let v2MemberAddPath = "v2_member_add_path"
        public static let v2MemberDropPath = "v2_member_drop_path"
        public static let v2AssignStation = "v2_assign_station"
        public static let v2SetReady = "v2_set_ready"
        public static let v2StartMatch = "v2_start_match"
        public static let v2AbortMatch = "v2_abort_match"
        public static let v2ReturnToLobby = "v2_return_to_lobby"
        public static let v2TriggerSpaceEstop = "v2_trigger_space_estop"
        public static let v2TriggerReturnDisable = "v2_trigger_return_disable"
        public static let v2ResetLocalEstop = "v2_reset_local_estop"
        public static let v2Poll = "v2_poll"
        public static let v2ExportP7Bundle = "v2_export_p7_bundle"
        public static let v2Stop = "v2_stop"
        public static let v2All: [String] = [
            v2HostCreate, v2MemberJoin, v2MemberAddPath, v2MemberDropPath,
            v2AssignStation, v2SetReady, v2StartMatch, v2AbortMatch, v2ReturnToLobby,
            v2TriggerSpaceEstop, v2TriggerReturnDisable, v2ResetLocalEstop,
            v2Poll, v2ExportP7Bundle, v2Stop,
        ]
    }

    /// 桥接层自己的错误码（ADR-0024 第 5 节）。安全门的原因码沿用 CoreBridge.Refusal 的原名，
    /// 房间权威的拒绝沿用 MatchRoomRejectReason 的原名，这里不另起一套。
    enum Code {
        static let unknownOperation = "unknownOperation"
        static let invalidArgument = "invalidArgument"
        static let invalidRoomCode = "invalidRoomCode"
        static let invalidName = "invalidName"
        static let invalidAddress = "invalidAddress"
        static let invalidPhase = "invalidPhase"
        static let invalidStation = "invalidStation"
        static let invalidDuration = "invalidDuration"
        static let invalidMember = "invalidMember"
        static let notHosting = "notHosting"
        static let alreadyHosting = "alreadyHosting"
        static let notInRoom = "notInRoom"
        static let alreadyInRoom = "alreadyInRoom"
        static let notInLobby = "notInLobby"
        static let hostNotFound = "hostNotFound"
        static let hostNotReady = "hostNotReady"
        static let unknownInterface = "unknownInterface"
        static let interfaceUnsupported = "interfaceUnsupported"
        static let bindFailed = "bindFailed"
        static let socketFailed = "socketFailed"
        static let discoveryFailed = "discoveryFailed"
        static let bridgeError = "bridgeError"
        static let v2GateDisabled = "v2GateDisabled"
        static let v1Active = "v1Active"
        static let v2Active = "v2Active"
        static let v2NotActive = "v2NotActive"
        static let v2WrongRole = "v2WrongRole"
        static let v2InvalidPathKind = "v2InvalidPathKind"
        static let v2PathNotFound = "v2PathNotFound"
        static let v2OperationRejected = "v2OperationRejected"
        static let v2P7NotAttached = "v2P7NotAttached"
        static let v2P7ExportFailed = "v2P7ExportFailed"
    }

    /// 本机联机局次作废的原因码（run.reason，ADR-0024 第 6 节）。
    enum Abort {
        static let localDisable = "localDisable"
        static let localEstop = "localEstop"
        static let autonomousStop = "autonomousStop"
        static let startRefused = "startRefused"
        static let teleopRefused = "teleopRefused"
        static let startMissed = "startMissed"
        static let globalStopLost = "globalStopLost"
        static let safetyStop = "safetyStop"
        /// CoreBridge 的停机原因 → 房间侧的原因码。不认识的停机一律按 safetyStop 作废联机局次：往失能方向走。
        static func forStop(_ reason: String) -> String {
            switch reason {
            case "e-stop": return localEstop
            case "lifecycle: appQuit": return "lifecycleAppQuit"
            case "lifecycle: systemSleep": return "lifecycleSystemSleep"
            case "lifecycle: screenLocked": return "lifecycleScreenLocked"
            case "lifecycle: userSwitch": return "lifecycleUserSwitch"
            case "lifecycle: displaySleep": return "lifecycleDisplaySleep"
            case "lifecycle: windowClosed": return "lifecycleWindowClosed"
            case "link lost": return "robotLinkLost"
            case "remote E-Stop": return "remoteEstop"
            case "watchdog": return "watchdog"
            case "global stop lost": return "globalStopLost"
            default:
                // 房间自己要求的安全停机：原因码原样带回
                if reason.hasPrefix("room: ") { return String(reason.dropFirst("room: ".count)) }
                if reason.hasPrefix("auto-disabled") { return "autoDisabled" }
                return safetyStop
            }
        }

        /// 房间传输交来的安全事件 → 原因码。
        static func forSafety(_ reason: MatchRoomSafetyReason) -> String {
            switch reason {
            case .hostLost: return "roomHostLost"
            case .roomClosed: return "roomClosed"
            case .droppedByHost: return "roomDroppedByHost"
            case .inconsistentHostState: return "roomInconsistentHostState"
            case .leftRoom: return "roomLeftRoom"
            }
        }
    }

    public init(configuration: MatchRoomConfiguration, v2Gate: RoomV2RuntimeGate = .disabled) {
        self.configuration = configuration
        self.v2Gate = (v2Gate != .disabled) ? v2Gate : configuration.v2Gate
        if let explicit = RoomDeviceIDValidator.normalize(configuration.deviceID) {
            self.localDeviceID = explicit
        } else if let url = configuration.deviceIDStorageURL {
            self.localDeviceID = RoomLocalDeviceIdentity.loadOrCreate(at: url)
        } else {
            self.localDeviceID = RoomLocalDeviceIdentity.generate()
        }
        self.localOS = configuration.localOS ?? RoomLocalOSDetector.current()
    }

    /// MSRM v2 运行时门控状态（默认 `.disabled` fail-closed）。
    public let v2Gate: RoomV2RuntimeGate
    private let configuration: MatchRoomConfiguration
    private let localDeviceID: String
    private let localOS: RoomViewOS
    private weak var core: CoreBridge?
    /// 串行化房间命令：只排在命令线程之间，CoreBridge 的停机入口与 50 Hz 状态轮询都不经过它。
    private let operationLock = NSLock()
    /// 异步的房间收尾与 Ready 撤回排在这条串行队列上，不占生命周期回调的调用线程。
    private let queue = DispatchQueue(label: "matchsticks.driverstaion.room-bridge", qos: .userInitiated)
    /// 会话与状态的自有锁（#203）：桥接层持有房间传输 / 发现对象的生命周期。宿主（CoreBridge）进入 deinit 前
    /// `weak var core` 已被清零，收尾路径必须不再依赖它——传输与发现的引用归本锁，shutdown 脱离 core 独立完成。
    /// 锁序：operationLock → core.lock → stateLock → transport.state；stateLock 从不跨着传输层调用持有
    /// （stop() / start() / 写连接都在锁外）。用递归锁：renderLocked 之类在 core.lock 内逐段取它，
    /// 嵌套的落点函数（对账、事件环）不必先解锁，锁序仍是 core.lock → stateLock，绝不会反过来拿 core.lock。
    /// MSRM v2 锁序补充：绝不在持有 core.lock 或 stateLock 时调用 RoomV2RuntimeSession（其内部经
    /// CoreBridgeRoomSafetySink 获取 core.lock）；所有 v2 会话调用与投影采样一律在锁外完成，仅把纯值快照存入 stateLock。
    private let stateLock = NSRecursiveLock()

    /// 锁外采样后缓存的 MSRM v2 只读快照（纯值，供 renderLocked 在 core.lock → stateLock 内零阻塞读取）。
    private struct V2CachedState {
        var role: RoomV2RuntimeRole
        var roomCode: String?
        var port: Int?
        var localMemberID: Int?
        var projection: RoomV2Projection
        var safety: MatchRoomEmergencyReadOnlyState
        var timings: MatchRoomMultilinkAggregator.Timings
        var capturedAtMonotonic: TimeInterval
        var hostHeartbeatAgeAtCapture: TimeInterval
        var hostStateAgeAtCapture: TimeInterval
    }

    // 以下状态全部归 stateLock 保护（#203 之前归 CoreBridge.lock；CoreBridge 经 withRoomLock 进来自会再拿 stateLock）。
    private var host: MatchRoomHostTransport?
    private var responder: MatchRoomDiscoveryResponder?
    private var client: MatchRoomClientTransport?
    private var search: MatchRoomDiscoverySearch?
    private var discoveryStarted = false
    private var discoveryHits: [RoomStatus.Hit] = []
    /// 测试钩子（#435）：底层搜索 `start()` 成功后同步调用（调用线程持 `operationLock`，不持 `core.lock` / `stateLock`）。
    private var afterDiscoverySearchStartForTest: (() -> Void)?
    private var binding = RoomStatusBinding(kind: "any")
    private var hostName: String?
    private var lastError: RoomStatus.Failure?
    private var eventSeq: UInt64 = 0
    private var events: [RoomStatus.Event] = []
    private let eventLimit = 50
    /// 停机时挂起的房间收尾、Ready 撤回与空闲链路回收：锁内登记，锁外 drainPending 排到 queue 上。
    private var closePending = false
    private var unreadyPending = false
    private var retirePending = false
    /// 成员端：房主已经在快照里把本机标成 Ready（见 reconcileConsentLocked）。房主端不置真，也不靠它
    ///（#284：房主自己的命令被引擎拒绝时不收回同意）。
    private var readyAcknowledged = false
    /// 房主端最新权威修订号与房间状态最近更新时间戳（ADR-0031 P5；仅在权威输出或阶段变化时更新，读取不自增）。
    private var hostRevision: UInt64 = 0
    private var roomUpdatedAtMs: UInt64?
    /// 显式门控的 MSRM v2 运行时会话引用及只读状态缓存（全部归 stateLock 保护；调用会话方法必须在锁外）。
    private var v2Session: RoomV2RuntimeSession?
    private var v2SessionActiveFlag = false
    private var v2Epoch: UInt64 = 0
    private var v2CachedState: V2CachedState?
    private var v2MemberHostAddress: String?
    private var v2MemberHostPort: Int?

    /// 当前是否处于活跃的 MSRM v2 会话中（只读内存标志，不触碰 RoomV2RuntimeSession 锁）。
    public var isV2Active: Bool {
        withStateLock { v2SessionActiveFlag }
    }

    func attach(to core: CoreBridge) {
        self.core = core
    }

    func setAfterDiscoverySearchStartForTest(_ hook: (() -> Void)?) {
        withStateLock { afterDiscoverySearchStartForTest = hook }
    }

    /// 拿会话状态锁执行一段代码（只在需要读/写 host / client / search / 事件环等时用）。
    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    /// 一次命令的结果；code 为 nil 即成功。room 在最后统一渲染。
    private struct Outcome {
        var code: String?
        var detail: String?
        var roomCode: String?
        var roomPort: Int?
        var interfaces: [RoomMatchInterface]?
        var roomID: String?
        var pathKind: String?
        var pathInstanceID: String?
        var v2Safety: MatchRoomEmergencyReadOnlyState?
        var p7Export: RoomP7ExportSummary?
    }

    private struct ResolvedBinding {
        var transport: MatchRoomTransportBinding
        var status: RoomStatusBinding
    }

    private enum BindingResolution {
        case resolved(ResolvedBinding)
        case refused(Outcome)
    }

    // MARK: 命令入口

    /// 房间命令的统一入口（C ABI ds_core_room_call）。operation 见 Operation，arguments 是 JSON 对象。
    /// 返回 {ok, code, detail, room, …}；room 是命令返回那一刻的完整房间状态。
    public func perform(_ operation: String, jsonArguments: String) -> String {
        guard let core else {
            return encode(RoomReply(ok: false, code: Code.bridgeError, detail: "the bridge is shutting down",
                                    room: RoomStatus()))
        }
        operationLock.lock()
        defer { operationLock.unlock() }
        if operation != Operation.status, operation != Operation.interfaces {
            // 停机时挂起的房间收尾：命令线程先到就在这里兑现，之后新开的房间不会被随后的收尾关掉。
            if takeCloseRequest() { tearDown() }
            // #201：先把停机时挂起的 Ready 撤回发出去，再执行命令——房主安全停机瞬间调用 room_start_match
            // 时，startMatch 还会在 core.lock 内复核 roomConsent，绝不带着过期同意广播开赛。
            if takeUnreadyRequest() { withdrawReady() }
        }
        let outcome = dispatch(core, operation, jsonArguments)
        // 在拿 core.lock / stateLock 之前刷新活跃的 v2 只读投影缓存，严格遵守锁序不持有锁跨过 RoomV2RuntimeSession。
        refreshV2CacheOutsideLocks()
        let room = core.withRoomLock { renderLocked(core) }
        return encode(RoomReply(ok: outcome.code == nil, code: outcome.code, detail: outcome.detail, room: room,
                                roomCode: outcome.roomCode, roomPort: outcome.roomPort, interfaces: outcome.interfaces,
                                roomID: outcome.roomID, pathKind: outcome.pathKind, pathInstanceID: outcome.pathInstanceID,
                                v2Safety: outcome.v2Safety, p7Export: outcome.p7Export))
    }

    private func dispatch(_ core: CoreBridge, _ operation: String, _ jsonArguments: String) -> Outcome {
        switch operation {
        case Operation.status:
            return withArguments(core, operation, jsonArguments) { (_: NoArguments) in Outcome() }
        case Operation.interfaces:
            return withArguments(core, operation, jsonArguments) { (_: NoArguments) in Outcome(interfaces: Self.matchInterfaces()) }
        case Operation.hostCreate:
            return withV1Only(core, operation, jsonArguments) { self.hostCreate(core, $0) }
        case Operation.discoveryStart:
            return withV1Only(core, operation, jsonArguments) { self.discoveryStart(core, $0) }
        case Operation.discoveryCancel:
            return withArguments(core, operation, jsonArguments) { (_: NoArguments) in self.discoveryCancel(core) }
        case Operation.join:
            return withV1Only(core, operation, jsonArguments) { self.join(core, $0) }
        case Operation.leave:
            return withV1Only(core, operation, jsonArguments) { (_: NoArguments) in self.leave(core) }
        case Operation.kickMember:
            return withV1Only(core, operation, jsonArguments) { self.kickMember(core, $0) }
        case Operation.setReady:
            return withV1Only(core, operation, jsonArguments) { self.setReady(core, $0) }
        case Operation.assignStation:
            return withV1Only(core, operation, jsonArguments) { self.assignStation(core, $0) }
        case Operation.setEditGrant:
            return withV1Only(core, operation, jsonArguments) { self.setEditGrant(core, $0) }
        case Operation.setDuration:
            return withV1Only(core, operation, jsonArguments) { self.setDuration(core, $0) }
        case Operation.startMatch:
            return withV1Only(core, operation, jsonArguments) { (_: NoArguments) in self.startMatch(core) }
        case Operation.abortMatch:
            return withV1Only(core, operation, jsonArguments) { (_: NoArguments) in self.abortMatch(core) }
        case Operation.returnToLobby:
            return withV1Only(core, operation, jsonArguments) { (_: NoArguments) in self.returnToLobby(core) }
        case Operation.closeRoom:
            return withV1Only(core, operation, jsonArguments) { (_: NoArguments) in self.closeRoom(core) }
        case Operation.v2HostCreate:
            return withV2Gate(core, operation, jsonArguments) { self.v2HostCreate(core, $0) }
        case Operation.v2MemberJoin:
            return withV2Gate(core, operation, jsonArguments) { self.v2MemberJoin(core, $0) }
        case Operation.v2MemberAddPath:
            return withV2Gate(core, operation, jsonArguments) { self.v2MemberAddPath(core, $0) }
        case Operation.v2MemberDropPath:
            return withV2Gate(core, operation, jsonArguments) { self.v2MemberDropPath(core, $0) }
        case Operation.v2AssignStation:
            return withV2Gate(core, operation, jsonArguments) { self.v2AssignStation(core, $0) }
        case Operation.v2SetReady:
            return withV2Gate(core, operation, jsonArguments) { self.v2SetReady(core, $0) }
        case Operation.v2StartMatch:
            return withV2Gate(core, operation, jsonArguments) { self.v2StartMatch(core, $0) }
        case Operation.v2AbortMatch:
            return withV2Gate(core, operation, jsonArguments) { (_: NoArguments) in self.v2AbortMatch(core) }
        case Operation.v2ReturnToLobby:
            return withV2Gate(core, operation, jsonArguments) { (_: NoArguments) in self.v2ReturnToLobby(core) }
        case Operation.v2TriggerSpaceEstop:
            return withV2Gate(core, operation, jsonArguments) { self.v2TriggerSpaceEstop(core, $0) }
        case Operation.v2TriggerReturnDisable:
            return withV2Gate(core, operation, jsonArguments) { self.v2TriggerReturnDisable(core, $0) }
        case Operation.v2ResetLocalEstop:
            return withV2Gate(core, operation, jsonArguments) { (_: NoArguments) in self.v2ResetLocalEstop(core) }
        case Operation.v2Poll:
            return withV2Gate(core, operation, jsonArguments) { self.v2Poll(core, $0) }
        case Operation.v2ExportP7Bundle:
            return withV2Gate(core, operation, jsonArguments) { self.v2ExportP7Bundle(core, $0) }
        case Operation.v2Stop:
            return withV2Gate(core, operation, jsonArguments) { (_: NoArguments) in self.v2Stop(core) }
        default:
            return rejected(core, operation, Code.unknownOperation)
        }
    }

    // MARK: 命令参数
    //
    // 每条命令一份 Decodable：类型不对就地拒绝，原因码按出错的字段给。不用 JSONSerialization 的 NSNumber——
    // 它把 true 和 1 读成同一种对象，分清布尔与整数要靠 CoreFoundation 的类型判断，三平台不一致。
    // 契约之外的字段（例如夹带的 enabled / estop）一律忽略：房间命令没有使能、急停、模式这类参数。

    private struct NoArguments: Decodable {}

    private struct HostCreateArguments: Decodable {
        var hostName: String
        var interface: String?
        var port: Int?
        var loopback: Bool?
    }

    private struct DiscoveryArguments: Decodable {
        var roomCode: String
        var port: Int?
        var interface: String?
        var loopback: Bool?
        var timeout: Double?
    }

    private struct JoinArguments: Decodable {
        var roomCode: String
        var name: String
        var hostAddress: String?
        var port: Int?
        var interface: String?
        var loopback: Bool?
    }

    private struct ReadyArguments: Decodable {
        var ready: Bool
    }

    private struct KickArguments: Decodable {
        var memberID: Int
    }

    private struct AssignArguments: Decodable {
        var memberID: Int
        var station: Int?
    }

    private struct EditGrantArguments: Decodable {
        var memberID: Int
        var phase: Int
        var allowed: Bool
    }

    private struct DurationArguments: Decodable {
        var phase: Int
        var seconds: Int
    }

    // MARK: MSRM v2 命令参数（显式门控）

    private struct V2UInt64Argument: Decodable {
        let value: UInt64

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(Bool.self)) != nil {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "boolean is not a valid UInt64")
            }
            if let raw = try? container.decode(UInt64.self) {
                value = raw
            } else if let text = try? container.decode(String.self),
                      let parsed = RoomUInt64Decimal.parse(text) {
                value = parsed
            } else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "expected unsigned integer or canonical decimal string"
                )
            }
        }
    }

    private struct V2HostCreateArguments: Decodable {
        var displayName: String?
        var hostName: String?
        var roomCode: String?
        var interface: String?
        var port: Int?
        var loopback: Bool?
        var startTransport: Bool?
    }

    private struct V2MemberJoinArguments: Decodable {
        var roomCode: String
        var displayName: String?
        var name: String?
        var hostAddress: String?
        var port: Int?
        var pathKind: String?
        var interface: String?
        var loopback: Bool?
    }

    private struct V2MemberAddPathArguments: Decodable {
        var hostAddress: String?
        var port: Int?
        var pathKind: String
        var interface: String?
        var loopback: Bool?
    }

    private struct V2MemberDropPathArguments: Decodable {
        var pathKind: String?
        var instanceID: V2UInt64Argument?
        var all: Bool?
    }

    private struct V2AssignStationArguments: Decodable {
        var memberID: Int
        var station: Int?
    }

    private struct V2StartMatchArguments: Decodable {
        var matchID: Int?
        var phase: String?
    }

    private struct V2KeyScopeArguments: Decodable {
        var scope: String?
    }

    private struct V2PollArguments: Decodable {
        var force: Bool?
        var now: Double?
    }

    private struct V2ExportP7Arguments: Decodable {
        var directory: String
        var overwrite: Bool?
        var writtenAt: String?
    }

    // MARK: MSRM v2 显式门控与互斥辅助

    private func withV1Only<Arguments: Decodable>(_ core: CoreBridge, _ operation: String, _ jsonArguments: String,
                                                  _ body: (Arguments) -> Outcome) -> Outcome {
        withArguments(core, operation, jsonArguments) { arguments in
            if withStateLock({ v2SessionActiveFlag }) {
                return rejected(core, operation, Code.v2Active, "an MSRM v2 session is active; use v2_* operations")
            }
            return body(arguments)
        }
    }

    private func withV2Gate<Arguments: Decodable>(_ core: CoreBridge, _ operation: String, _ jsonArguments: String,
                                                  _ body: (Arguments) -> Outcome) -> Outcome {
        guard v2Gate == .experimentalLoopbackOrLAN else {
            return rejected(core, operation, Code.v2GateDisabled, "MSRM v2 runtime gate is disabled")
        }
        return withArguments(core, operation, jsonArguments, body)
    }

    private func isV1ActiveLocked() -> Bool {
        if host != nil { return true }
        if let client, client.stage != .entry { return true }
        if search?.isRunning == true { return true }
        return false
    }

    /// 懒创建 RoomV2RuntimeSession（绝不在持有 core.lock 或 stateLock 时调用）。
    private func ensureV2Session(_ core: CoreBridge) -> RoomV2RuntimeSession {
        if let existing = withStateLock({ v2Session }) {
            return existing
        }
        var v2Config = RoomV2RuntimeSession.Configuration(
            gate: v2Gate,
            clock: configuration.clock,
            wallClockNow: configuration.wallClockNow,
            random: configuration.random,
            localDeviceID: localDeviceID,
            localOS: localOS,
            localRobotLinkKind: configuration.v2RobotLinkKind,
            reportLifetime: configuration.v2ReportLifetime,
            emergencyDispatchMode: configuration.v2EmergencyDispatchMode
        )
        if let customTimings = configuration.v2Timings {
            v2Config.timings = customTimings
        }
        let created = RoomV2RuntimeSession(
            configuration: v2Config,
            safetySink: CoreBridgeRoomSafetySink(core: core),
            p7Exporter: configuration.v2P7Exporter
        )
        created.onMultilinkEffects = { [weak self] _ in
            self?.refreshV2CacheOutsideLocks()
        }
        created.onSafetyTrace = { [weak self] _ in
            self?.refreshV2CacheOutsideLocks()
        }
        return withStateLock {
            if let existing = v2Session {
                return existing
            }
            v2Session = created
            return created
        }
    }

    /// 在不持有 core.lock 与 stateLock 的前提下采样 v2 只读状态，供 renderLocked 锁内纯内存读取。
    private func refreshV2CacheOutsideLocks() {
        let context: (session: RoomV2RuntimeSession, epoch: UInt64)? = withStateLock {
            guard v2SessionActiveFlag, let session = v2Session else { return nil }
            return (session, v2Epoch)
        }
        guard let context else { return }
        let session = context.session
        let active = session.isActive
        guard active else {
            withStateLock {
                guard self.v2Session === session, self.v2Epoch == context.epoch else { return }
                self.v2SessionActiveFlag = false
                self.v2CachedState = nil
            }
            return
        }
        let projection = session.snapshotProjection()
        let role = session.role
        let roomCode = session.roomCode?.rawValue
        let port = session.hostEndpoint.map { Int($0.port) }
        let localMemberID = session.localMemberID.map { Int($0.rawValue) }
        let safety = session.readOnlySafetySnapshot()
        let capturedMono = configuration.clock.now()
        var hbAge: TimeInterval = 0
        if role == .member,
           let input = projection.input,
           let anchorMs = input.updatedAtMs,
           let hostMember = input.members.first(where: { $0.memberID == input.hostMemberID }),
           let hostPresenceMs = hostMember.presenceUpdatedAtMs,
           anchorMs >= hostPresenceMs {
            hbAge = Double(anchorMs - hostPresenceMs) / 1000.0
        }
        let cached = V2CachedState(
            role: role,
            roomCode: roomCode,
            port: port,
            localMemberID: localMemberID,
            projection: projection,
            safety: safety,
            timings: session.configuration.timings,
            capturedAtMonotonic: capturedMono,
            hostHeartbeatAgeAtCapture: hbAge,
            hostStateAgeAtCapture: 0
        )
        withStateLock {
            guard self.v2Session === session, self.v2Epoch == context.epoch, self.v2SessionActiveFlag else { return }
            self.v2CachedState = cached
        }
    }

    private enum V2SessionLookup {
        case active(RoomV2RuntimeSession)
        case refused(Outcome)
    }

    private func requireActiveV2Session(_ core: CoreBridge, _ operation: String,
                                        expectedRole: RoomV2RuntimeRole? = nil) -> V2SessionLookup {
        let checkResult: (v1Active: Bool, v2Active: Bool, session: RoomV2RuntimeSession?) = withStateLock {
            (isV1ActiveLocked(), v2SessionActiveFlag, v2Session)
        }
        if checkResult.v1Active {
            return .refused(rejected(core, operation, Code.v1Active, "an MSRM v1 session is active"))
        }
        guard checkResult.v2Active, let session = checkResult.session, session.isActive else {
            return .refused(rejected(core, operation, Code.v2NotActive, "no active MSRM v2 session"))
        }
        if let expectedRole, session.role != expectedRole {
            return .refused(rejected(core, operation, Code.v2WrongRole, "expected v2 role: \(expectedRole.rawValue)"))
        }
        return .active(session)
    }

    private static func v2PathKind(_ raw: String, allowBluetooth: Bool) -> MatchRoomMultilinkPath.Kind? {
        switch raw {
        case "ethernet": return .ethernet
        case "wifi": return .wifi
        case "bluetooth": return allowBluetooth ? .bluetooth : nil
        default: return nil
        }
    }

    private static func v2KeyScope(_ raw: String?, defaultScope: RoomP7KeyScope) -> RoomP7KeyScope? {
        guard let raw else { return defaultScope }
        switch raw {
        case "global": return .global
        case "foreground": return .foreground
        default: return nil
        }
    }

    private static func v2ErrorOutcome(_ error: RoomV2RuntimeError) -> (String, String?) {
        switch error {
        case .gateDisabled: return (Code.v2GateDisabled, "MSRM v2 runtime gate is disabled")
        case .alreadyActive: return (Code.v2Active, "an MSRM v2 session is already active")
        case .notActive: return (Code.v2NotActive, "no active MSRM v2 session")
        case .wrongRole(let expected): return (Code.v2WrongRole, "expected v2 role: \(expected.rawValue)")
        case .invalidConfiguration(let detail): return (Code.invalidArgument, detail)
        case .invalidDisplayName(let name): return (Code.invalidName, name)
        case .invalidEndpoint(let ep): return (Code.invalidAddress, ep)
        case .transportFailed(let detail): return (Code.socketFailed, detail)
        case .p7ExporterNotAttached: return (Code.v2P7NotAttached, "no P7 evidence exporter is attached")
        case .exportFailed(let err): return (Code.v2P7ExportFailed, "\(err)")
        }
    }

    // MARK: MSRM v2 生命周期命令（全部在锁外调用 RoomV2RuntimeSession）

    private func v2HostCreate(_ core: CoreBridge, _ arguments: V2HostCreateArguments) -> Outcome {
        let operation = Operation.v2HostCreate
        guard let rawName = arguments.displayName ?? arguments.hostName,
              MatchRoomText.isValidName(rawName) else {
            return rejected(core, operation, Code.invalidName)
        }
        var resolvedCode: MatchRoomCode?
        if let rawCode = arguments.roomCode {
            guard let parsed = MatchRoomCode(rawCode) else {
                return rejected(core, operation, Code.invalidRoomCode)
            }
            resolvedCode = parsed
        }
        let resolvedBinding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): resolvedBinding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }
        guard let port = Self.port(arguments.port, fallback: configuration.port) else {
            return rejected(core, operation, Code.invalidArgument, "port must be an integer in 0...65535")
        }
        let occupied: Outcome? = core.withRoomLock {
            withStateLock {
                if isV1ActiveLocked() {
                    return Outcome(code: Code.v1Active, detail: "an MSRM v1 session is active")
                }
                if v2SessionActiveFlag {
                    return Outcome(code: Code.v2Active, detail: "an MSRM v2 session is already active")
                }
                return nil
            }
        }
        if let occupied { return rejected(core, operation, occupied) }

        let session = ensureV2Session(core)
        let startEpoch: UInt64 = withStateLock {
            v2Epoch &+= 1
            v2SessionActiveFlag = true
            return v2Epoch
        }
        let info: RoomV2HostSessionInfo
        do {
            info = try session.createHost(
                displayName: rawName,
                roomCode: resolvedCode,
                binding: resolvedBinding.transport,
                port: UInt16(port),
                startTransport: arguments.startTransport ?? true,
                pathClassifier: configuration.v2PathClassifier
            )
        } catch let error as RoomV2RuntimeError {
            withStateLock {
                if v2Epoch == startEpoch {
                    v2Epoch &+= 1
                    v2SessionActiveFlag = false
                    v2CachedState = nil
                }
            }
            let mapped = Self.v2ErrorOutcome(error)
            return rejected(core, operation, mapped.0, mapped.1)
        } catch {
            withStateLock {
                if v2Epoch == startEpoch {
                    v2Epoch &+= 1
                    v2SessionActiveFlag = false
                    v2CachedState = nil
                }
            }
            return rejected(core, operation, Code.socketFailed, "\(error)")
        }

        core.withRoomLock {
            withStateLock {
                self.binding = resolvedBinding.status
                self.v2MemberHostAddress = nil
                self.v2MemberHostPort = nil
            }
            pushEventLocked("v2Stage", value: "hosting")
            core.appendLog("MSRM v2 room \(info.roomCode.rawValue) hosted")
        }
        return Outcome(
            roomCode: info.roomCode.rawValue,
            roomPort: info.endpoint.map { Int($0.port) },
            roomID: RoomUInt64Decimal.encode(info.roomID.rawValue),
            v2Safety: session.readOnlySafetySnapshot()
        )
    }

    private func v2MemberJoin(_ core: CoreBridge, _ arguments: V2MemberJoinArguments) -> Outcome {
        let operation = Operation.v2MemberJoin
        guard let code = MatchRoomCode(arguments.roomCode) else {
            return rejected(core, operation, Code.invalidRoomCode)
        }
        guard let rawName = arguments.displayName ?? arguments.name,
              MatchRoomText.isValidName(rawName) else {
            return rejected(core, operation, Code.invalidName)
        }
        let pathKindRaw = arguments.pathKind ?? "ethernet"
        guard let pathKind = Self.v2PathKind(pathKindRaw, allowBluetooth: false) else {
            return rejected(core, operation, Code.v2InvalidPathKind, "TCP pathKind must be ethernet or wifi")
        }
        let resolvedBinding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): resolvedBinding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }

        var endpoint: MatchRoomTransportEndpoint?
        var savedAddress: String?
        var savedPort: Int?
        if let givenAddress = arguments.hostAddress {
            guard !givenAddress.isEmpty, SocketCompat.parseIPv4(givenAddress) != nil else {
                return rejected(core, operation, Code.invalidAddress)
            }
            guard let resolvedPort = Self.port(arguments.port, fallback: configuration.port), resolvedPort > 0 else {
                return rejected(core, operation, Code.invalidArgument, "port must be an integer in 1...65535")
            }
            endpoint = MatchRoomTransportEndpoint(host: givenAddress, port: UInt16(resolvedPort))
            savedAddress = givenAddress
            savedPort = resolvedPort
        } else if arguments.port != nil {
            return rejected(core, operation, Code.invalidAddress, "hostAddress is required when port is provided")
        }

        let occupied: Outcome? = core.withRoomLock {
            withStateLock {
                if isV1ActiveLocked() {
                    return Outcome(code: Code.v1Active, detail: "an MSRM v1 session is active")
                }
                if v2SessionActiveFlag {
                    return Outcome(code: Code.v2Active, detail: "an MSRM v2 session is already active")
                }
                return nil
            }
        }
        if let occupied { return rejected(core, operation, occupied) }

        let session = ensureV2Session(core)
        let startState: (epoch: UInt64, previousBinding: RoomStatusBinding) = withStateLock {
            let prev = self.binding
            v2Epoch &+= 1
            v2SessionActiveFlag = true
            self.binding = resolvedBinding.status
            self.v2MemberHostAddress = savedAddress
            self.v2MemberHostPort = savedPort
            return (v2Epoch, prev)
        }
        let info: RoomV2MemberJoinInfo
        do {
            info = try session.joinMember(
                roomCode: code,
                displayName: rawName,
                endpoint: endpoint,
                binding: resolvedBinding.transport,
                pathKind: pathKind
            )
        } catch let error as RoomV2RuntimeError {
            withStateLock {
                if v2Epoch == startState.epoch {
                    v2Epoch &+= 1
                    v2SessionActiveFlag = false
                    v2CachedState = nil
                    self.binding = startState.previousBinding
                    v2MemberHostAddress = nil
                    v2MemberHostPort = nil
                }
            }
            let mapped = Self.v2ErrorOutcome(error)
            return rejected(core, operation, mapped.0, mapped.1)
        } catch {
            withStateLock {
                if v2Epoch == startState.epoch {
                    v2Epoch &+= 1
                    v2SessionActiveFlag = false
                    v2CachedState = nil
                    self.binding = startState.previousBinding
                    v2MemberHostAddress = nil
                    v2MemberHostPort = nil
                }
            }
            return rejected(core, operation, Code.socketFailed, "\(error)")
        }

        core.withRoomLock {
            pushEventLocked("v2Stage", value: "joining")
            core.appendLog("MSRM v2 member joining room \(info.roomCode.rawValue)")
        }
        return Outcome(
            roomCode: info.roomCode.rawValue,
            roomPort: savedPort,
            pathKind: info.initialPath?.kind.jsonName,
            pathInstanceID: info.initialPath.map { RoomUInt64Decimal.encode($0.instanceID) },
            v2Safety: session.readOnlySafetySnapshot()
        )
    }

    private func v2MemberAddPath(_ core: CoreBridge, _ arguments: V2MemberAddPathArguments) -> Outcome {
        let operation = Operation.v2MemberAddPath
        guard let kind = Self.v2PathKind(arguments.pathKind, allowBluetooth: false) else {
            return rejected(core, operation, Code.v2InvalidPathKind, "TCP pathKind must be ethernet or wifi")
        }
        let resolvedBinding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): resolvedBinding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }
        let savedEndpoint = withStateLock { (address: v2MemberHostAddress, port: v2MemberHostPort) }
        let address = arguments.hostAddress ?? savedEndpoint.address
        guard let address, !address.isEmpty, SocketCompat.parseIPv4(address) != nil else {
            return rejected(core, operation, Code.invalidAddress)
        }
        let rawPort = arguments.port ?? savedEndpoint.port
        guard let rawPort, (1...65_535).contains(rawPort) else {
            return rejected(core, operation, Code.invalidArgument, "port must be an integer in 1...65535")
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .member) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }

        let endpoint = MatchRoomTransportEndpoint(host: address, port: UInt16(rawPort))
        let handle: RoomV2MemberPathHandle
        do {
            handle = try session.connectMemberPath(endpoint: endpoint, binding: resolvedBinding.transport, kind: kind)
        } catch let error as RoomV2RuntimeError {
            let mapped = Self.v2ErrorOutcome(error)
            return rejected(core, operation, mapped.0, mapped.1)
        } catch {
            return rejected(core, operation, Code.socketFailed, "\(error)")
        }
        withStateLock {
            if v2MemberHostAddress == nil { v2MemberHostAddress = address }
            if v2MemberHostPort == nil { v2MemberHostPort = rawPort }
        }
        return Outcome(
            pathKind: handle.kind.jsonName,
            pathInstanceID: RoomUInt64Decimal.encode(handle.instanceID),
            v2Safety: session.readOnlySafetySnapshot()
        )
    }

    private func v2MemberDropPath(_ core: CoreBridge, _ arguments: V2MemberDropPathArguments) -> Outcome {
        let operation = Operation.v2MemberDropPath
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .member) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        if arguments.all == true {
            session.dropAllMemberPaths()
            return Outcome(v2Safety: session.readOnlySafetySnapshot())
        }
        guard let rawKind = arguments.pathKind,
              let kind = Self.v2PathKind(rawKind, allowBluetooth: true) else {
            return rejected(core, operation, Code.v2InvalidPathKind)
        }
        guard let instanceID = arguments.instanceID?.value, instanceID > 0 else {
            return rejected(core, operation, Code.invalidArgument, "instanceID must be a positive integer")
        }
        let handle = RoomV2MemberPathHandle(kind: kind, instanceID: instanceID)
        guard session.dropMemberPath(handle) else {
            return rejected(core, operation, Code.v2PathNotFound, "member path not found")
        }
        return Outcome(
            pathKind: handle.kind.jsonName,
            pathInstanceID: RoomUInt64Decimal.encode(handle.instanceID),
            v2Safety: session.readOnlySafetySnapshot()
        )
    }

    private func v2AssignStation(_ core: CoreBridge, _ arguments: V2AssignStationArguments) -> Outcome {
        let operation = Operation.v2AssignStation
        guard let memberID = Self.memberID(arguments.memberID) else {
            return rejected(core, operation, Code.invalidMember)
        }
        var station: AllianceStation?
        if let rawStation = arguments.station {
            guard let parsed = Self.station(rawStation) else {
                return rejected(core, operation, Code.invalidStation)
            }
            station = parsed
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .host) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        guard session.assignStation(station, for: memberID) else {
            return rejected(core, operation, Code.v2OperationRejected, "assignStation rejected")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2SetReady(_ core: CoreBridge, _ arguments: ReadyArguments) -> Outcome {
        let operation = Operation.v2SetReady
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        guard session.setReady(arguments.ready) else {
            return rejected(core, operation, Code.v2OperationRejected, "setReady rejected by safety gate or room state")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2StartMatch(_ core: CoreBridge, _ arguments: V2StartMatchArguments) -> Outcome {
        let operation = Operation.v2StartMatch
        var resolvedMatchID: MatchRoomMatchID?
        if let rawMatchID = arguments.matchID {
            guard let u32 = UInt32(exactly: rawMatchID), u32 >= 1 else {
                return rejected(core, operation, Code.invalidArgument, "matchID must be an integer >= 1")
            }
            resolvedMatchID = MatchRoomMatchID(rawValue: u32)
        }
        let resolvedPhase: MatchRoomMultilinkProtocol.Phase
        switch arguments.phase ?? "auto" {
        case "auto": resolvedPhase = .auto
        case "countdown": resolvedPhase = .countdown
        default: return rejected(core, operation, Code.invalidPhase)
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .host) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        guard session.startMatch(matchID: resolvedMatchID, phase: resolvedPhase) else {
            return rejected(core, operation, Code.v2OperationRejected, "startMatch rejected")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2AbortMatch(_ core: CoreBridge) -> Outcome {
        let operation = Operation.v2AbortMatch
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .host) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        guard session.abortMatch() else {
            return rejected(core, operation, Code.v2OperationRejected, "abortMatch rejected")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2ReturnToLobby(_ core: CoreBridge) -> Outcome {
        let operation = Operation.v2ReturnToLobby
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation, expectedRole: .host) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        guard session.returnToLobby() else {
            return rejected(core, operation, Code.v2OperationRejected, "returnToLobby rejected")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2TriggerSpaceEstop(_ core: CoreBridge, _ arguments: V2KeyScopeArguments) -> Outcome {
        let operation = Operation.v2TriggerSpaceEstop
        guard let scope = Self.v2KeyScope(arguments.scope, defaultScope: .global) else {
            return rejected(core, operation, Code.invalidArgument, "scope must be global or foreground")
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        // 本机优先：RoomV2RuntimeSession 经 MatchRoomSafetyAdapter + CoreBridgeRoomSafetySink 先同步锁存本机急停，再经 P3 多路扇出。
        _ = session.triggerLocalSpaceEstop(scope: scope)
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2TriggerReturnDisable(_ core: CoreBridge, _ arguments: V2KeyScopeArguments) -> Outcome {
        let operation = Operation.v2TriggerReturnDisable
        guard let scope = Self.v2KeyScope(arguments.scope, defaultScope: .foreground) else {
            return rejected(core, operation, Code.invalidArgument, "scope must be global or foreground")
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        session.triggerLocalReturnDisable(scope: scope)
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2ResetLocalEstop(_ core: CoreBridge) -> Outcome {
        let operation = Operation.v2ResetLocalEstop
        let checkResult: (v1Active: Bool, session: RoomV2RuntimeSession?) = withStateLock {
            (isV1ActiveLocked(), v2Session)
        }
        if checkResult.v1Active {
            return rejected(core, operation, Code.v1Active, "an MSRM v1 session is active")
        }
        guard let session = checkResult.session else {
            return rejected(core, operation, Code.v2NotActive, "no MSRM v2 session initialized")
        }
        // 仅限本机显式人工复位，绝不向房间网络发送复位帧。
        guard session.resetLocalEstop() else {
            return rejected(core, operation, Code.v2OperationRejected, "local E-stop latch was not cleared")
        }
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2Poll(_ core: CoreBridge, _ arguments: V2PollArguments) -> Outcome {
        let operation = Operation.v2Poll
        if let explicitNow = arguments.now, !explicitNow.isFinite {
            return rejected(core, operation, Code.invalidArgument, "now must be a finite number")
        }
        let session: RoomV2RuntimeSession
        switch requireActiveV2Session(core, operation) {
        case .active(let active): session = active
        case .refused(let failure): return failure
        }
        session.poll(at: arguments.now, force: arguments.force ?? false)
        return Outcome(v2Safety: session.readOnlySafetySnapshot())
    }

    private func v2ExportP7Bundle(_ core: CoreBridge, _ arguments: V2ExportP7Arguments) -> Outcome {
        let operation = Operation.v2ExportP7Bundle
        if withStateLock({ isV1ActiveLocked() }) {
            return rejected(core, operation, Code.v1Active, "an MSRM v1 session is active")
        }
        let dir = arguments.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty else {
            return rejected(core, operation, Code.invalidArgument, "directory must be a non-empty path")
        }
        let directoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        let overwrite = arguments.overwrite ?? false
        let session = withStateLock { v2Session }
        let result: RoomP7ExportResult
        do {
            if let session {
                result = try session.exportP7Bundle(to: directoryURL, overwrite: overwrite, writtenAt: arguments.writtenAt)
            } else if let exporter = configuration.v2P7Exporter {
                result = try exporter.export(to: directoryURL, overwrite: overwrite, writtenAt: arguments.writtenAt)
            } else {
                return rejected(core, operation, Code.v2P7NotAttached, "no P7 evidence exporter is attached")
            }
        } catch let error as RoomV2RuntimeError {
            let mapped = Self.v2ErrorOutcome(error)
            return rejected(core, operation, mapped.0, mapped.1)
        } catch let error as RoomP7ExportError {
            return rejected(core, operation, Code.v2P7ExportFailed, "\(error)")
        } catch {
            return rejected(core, operation, Code.v2P7ExportFailed, "\(error)")
        }
        let summary = RoomP7ExportSummary(
            directory: result.directoryURL.path,
            lineCount: result.lineCount,
            truncated: result.truncated,
            clockAnomalies: result.clockAnomalies,
            droppedEventCount: result.droppedEventCount,
            deviceSHA256: result.deviceSHA256,
            eventsSHA256: result.eventsSHA256,
            writtenAt: result.writtenAt
        )
        return Outcome(v2Safety: session?.readOnlySafetySnapshot(), p7Export: summary)
    }

    private func v2Stop(_ core: CoreBridge) -> Outcome {
        let operation = Operation.v2Stop
        let snapshot: (v1Active: Bool, wasActive: Bool, session: RoomV2RuntimeSession?) = withStateLock {
            let v1 = isV1ActiveLocked()
            if v1 { return (true, false, nil) }
            let active = v2SessionActiveFlag
            v2Epoch &+= 1
            v2SessionActiveFlag = false
            v2CachedState = nil
            v2MemberHostAddress = nil
            v2MemberHostPort = nil
            return (false, active, v2Session)
        }
        if snapshot.v1Active {
            return rejected(core, operation, Code.v1Active, "an MSRM v1 session is active")
        }
        // 在锁外停止会话；绝不解除既有的本机急停锁存。
        if let session = snapshot.session {
            session.stop()
        }
        if snapshot.wasActive {
            core.withRoomLock {
                pushEventLocked("v2Stage", value: "idle")
            }
        }
        return Outcome(v2Safety: snapshot.session?.readOnlySafetySnapshot())
    }

    private func stopV2SessionForShutdown() {
        let session: RoomV2RuntimeSession? = withStateLock {
            v2Epoch &+= 1
            v2SessionActiveFlag = false
            v2CachedState = nil
            v2MemberHostAddress = nil
            v2MemberHostPort = nil
            return v2Session
        }
        session?.stop()
    }

    // MARK: 命令：建房、发现、入房、离房

    private func hostCreate(_ core: CoreBridge, _ arguments: HostCreateArguments) -> Outcome {
        let operation = Operation.hostCreate
        guard MatchRoomText.isValidName(arguments.hostName) else {
            return rejected(core, operation, Code.invalidName)
        }
        let binding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): binding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }
        guard let port = Self.port(arguments.port, fallback: configuration.port) else {
            return rejected(core, operation, Code.invalidArgument, "port must be an integer in 0...65535")
        }
        let occupied = core.withRoomLock { () -> Outcome? in
            withStateLock {
                if host != nil { return Outcome(code: Code.alreadyHosting, detail: "already hosting a room") }
                if let client, client.stage != .entry { return Outcome(code: Code.alreadyInRoom, detail: "already in a room") }
                return nil
            }
        }
        if let occupied { return rejected(core, operation, occupied) }

        let transport = MatchRoomHostTransport(random: configuration.random, clock: configuration.clock,
                                               timings: configuration.timings,
                                               configuration: hostConfiguration(binding.transport, UInt16(port)))
        wire(transport)
        let endpoint: MatchRoomTransportEndpoint
        do {
            endpoint = try transport.start()
        } catch let error as MatchRoomTransportError {
            return rejected(core, operation, Self.code(error), error.description)
        } catch {
            return rejected(core, operation, Code.socketFailed, "\(error)")
        }
        let createdOutputs = transport.createRoom(name: arguments.hostName)
        if let reason = Self.rejection(in: createdOutputs) {
            transport.stop()
            return rejected(core, operation, reason.code)
        }
        let createdRevision = Self.maxRevision(in: createdOutputs) ?? 1

        // 局域网发现应答端：与房间数据同一个端口号（UDP）。起不来不算建房失败——手填房主地址仍然能入房，
        // 只把这间房从「凭房间码发现」里摘出去；如实记进日志。
        // 同一来源的应答间隔只在真实网络上有意义：回环上所有成员同一个地址，按它限速会把并发入房的成员挡在外面
        let responder = MatchRoomDiscoveryResponder(
            configuration: .init(binding: binding.transport, port: endpoint.port,
                                 perSourceInterval: binding.transport == .loopback ? 0 : 0.2),
            clock: configuration.clock, room: { [weak transport] in transport?.advertisedRoom })
        responder.onEvent = { [weak self] event in self?.noteDiscovery(event) }
        do {
            try responder.start()
        } catch {
            core.withRoomLock { core.appendLog("Room discovery responder failed: \(error)") }
        }
        core.withRoomLock {
            withStateLock {
                host = transport
                self.responder = responder
                self.binding = binding.status
                hostName = arguments.hostName
                hostRevision = createdRevision
                roomUpdatedAtMs = currentWallClockMillis()
            }
            core.roomResetLocked()
            pushEventLocked("stage", value: "hosting")
            core.appendLog("Room \(transport.roomCode?.rawValue ?? "------") hosted on \(endpoint)")
        }
        let roomCode = core.withRoomLock { transport.roomCode?.rawValue }
        return Outcome(roomCode: roomCode, roomPort: Int(endpoint.port))
    }

    private func discoveryStart(_ core: CoreBridge, _ arguments: DiscoveryArguments) -> Outcome {
        let operation = Operation.discoveryStart
        guard let code = MatchRoomCode(arguments.roomCode) else {
            return rejected(core, operation, Code.invalidRoomCode)
        }
        guard let port = Self.port(arguments.port, fallback: configuration.port), port > 0 else {
            return rejected(core, operation, Code.invalidArgument, "port must be an integer in 1...65535")
        }
        let timeout = arguments.timeout ?? configuration.discoveryTimeout
        guard timeout.isFinite, timeout > 0, timeout <= 30 else {
            return rejected(core, operation, Code.invalidArgument, "timeout must be a number in (0, 30]")
        }
        let binding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): binding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }
        // 绑在回环上就只向 127.0.0.1 单播（回环上的广播没有谁收得到）；绑在别处就发各网卡的定向广播
        let loopback = binding.transport == .loopback
        let occupied = core.withRoomLock { () -> Outcome? in
            withStateLock {
                if host != nil { return Outcome(code: Code.alreadyHosting, detail: "the host does not search for rooms") }
                if let client, client.stage != .entry { return Outcome(code: Code.alreadyInRoom, detail: "already in a room") }
                return nil
            }
        }
        if let occupied { return rejected(core, operation, occupied) }
        withStateLock { search }?.cancel()

        let request = MatchRoomDiscoveryRequest(roomCode: code, port: UInt16(port), binding: binding.transport,
                                                unicastHosts: loopback ? ["127.0.0.1"] : [], broadcast: !loopback,
                                                timeout: timeout)
        let started = MatchRoomDiscoverySearch(request, random: configuration.random, clock: configuration.clock)
        started.onHit = { [weak self, weak started] hit in
            guard let self, let started else { return }
            self.noteHit(hit, from: started)
        }
        started.onEvent = { [weak self] event in self?.noteDiscovery(event) }
        // 先登记新搜索并清掉上一轮命中，再启动搜索线程（#435）：start() 会起后台线程，回环应答可能立即到达；
        // 若先 start() 再清 discoveryHits，noteHit 已入账的命中会被随后的清空抹掉，而搜索层已按地址端口去重、
        // 不会再回调 onHit，结果日志有 found、discovery.hits 却永远为空。start() 仍在桥接锁外调用（锁序纪律）。
        // binding 与 discovery: started 事件等 start() 成功后再提交，失败回滚时恢复 previousBinding（#496）。
        var previousBinding = RoomStatusBinding(kind: "any")
        core.withRoomLock {
            withStateLock {
                previousBinding = self.binding
                search = started
                discoveryStarted = true
                discoveryHits = []
            }
        }
        do {
            try started.start()
        } catch let error as MatchRoomTransportError {
            rollbackDiscoveryStart(started, previousBinding: previousBinding)
            return rejected(core, operation, Code.discoveryFailed, error.description)
        } catch {
            rollbackDiscoveryStart(started, previousBinding: previousBinding)
            return rejected(core, operation, Code.discoveryFailed, "\(error)")
        }
        core.withRoomLock {
            let stillCurrent = withStateLock { () -> Bool in
                guard search === started else { return false }
                self.binding = binding.status
                return true
            }
            if stillCurrent { pushEventLocked("discovery", value: "started") }
        }
        let startHook = withStateLock { afterDiscoverySearchStartForTest }
        startHook?()
        return Outcome()
    }

    private func rollbackDiscoveryStart(_ started: MatchRoomDiscoverySearch, previousBinding: RoomStatusBinding) {
        started.cancel()
        core?.withRoomLock {
            withStateLock {
                guard search === started else { return }
                search = nil
                discoveryStarted = false
                discoveryHits = []
                self.binding = previousBinding
            }
        }
    }

    private func discoveryCancel(_ core: CoreBridge) -> Outcome {
        withStateLock { search }?.cancel()
        return Outcome()
    }

    private func join(_ core: CoreBridge, _ arguments: JoinArguments) -> Outcome {
        let operation = Operation.join
        guard let code = MatchRoomCode(arguments.roomCode) else {
            return rejected(core, operation, Code.invalidRoomCode)
        }
        guard MatchRoomText.isValidName(arguments.name) else {
            return rejected(core, operation, Code.invalidName)
        }
        // 手填的房主地址只认 IPv4 点分字面量，不做域名解析（与房间入口同一规矩）；空串等同没填
        var address: String?
        if let given = arguments.hostAddress, !given.isEmpty {
            guard SocketCompat.parseIPv4(given) != nil else { return rejected(core, operation, Code.invalidAddress) }
            address = given
        }
        guard let port = Self.port(arguments.port, fallback: configuration.port) else {
            return rejected(core, operation, Code.invalidArgument, "port must be an integer in 0...65535")
        }
        let binding: ResolvedBinding
        switch Self.resolveBinding(loopback: arguments.loopback, interface: arguments.interface, fallback: configuration.bind) {
        case .resolved(let value): binding = value
        case .refused(let outcome): return rejected(core, operation, outcome)
        }
        let occupied = core.withRoomLock { () -> Outcome? in
            withStateLock {
                if host != nil { return Outcome(code: Code.alreadyHosting, detail: "a host joins no other room") }
                if let client, client.stage != .entry { return Outcome(code: Code.alreadyInRoom, detail: "already in a room") }
                return nil
            }
        }
        if let occupied { return rejected(core, operation, occupied) }
        // 入口：给了房主地址就用它；没给就凭房间码取发现结果。两样都没有，不猜。
        let endpoint: MatchRoomTransportEndpoint
        let hit: RoomStatus.Hit?
        if let address {
            guard port > 0 else {
                return rejected(core, operation, Code.invalidArgument, "port is required with hostAddress")
            }
            endpoint = MatchRoomTransportEndpoint(host: address, port: UInt16(port))
            hit = nil
        } else {
            let found = core.withRoomLock { withStateLock { discoveryHits.first { $0.roomCode == arguments.roomCode } } }
            guard let found else { return rejected(core, operation, Code.hostNotFound) }
            endpoint = MatchRoomTransportEndpoint(host: found.address, port: UInt16(found.port))
            hit = found
        }
        // 上一间房已经结束、链路线程还停在空闲上：先收掉
        retireClient()

        let transport = MatchRoomClientTransport(
            random: configuration.random, clock: configuration.clock, timings: configuration.timings,
            configuration: .init(endpoint: endpoint, binding: binding.transport, tickInterval: configuration.tickInterval,
                                 reconnectInterval: configuration.reconnectInterval))
        wire(transport)
        do {
            try transport.start()
        } catch let error as MatchRoomTransportError {
            return rejected(core, operation, Self.code(error), error.description)
        } catch {
            return rejected(core, operation, Code.socketFailed, "\(error)")
        }
        core.withRoomLock {
            withStateLock {
                client = transport
                self.binding = binding.status
                hostName = hit?.hostName ?? address
                hostRevision = 0
                roomUpdatedAtMs = currentWallClockMillis()
            }
            core.roomResetLocked()
        }
        let outputs = transport.join(code: code, name: arguments.name)
        if let failure = Self.joinFailure(in: outputs) { return rejected(core, operation, failure.0, failure.1) }
        return Outcome()
    }

    /// 离房。不在房间里是空操作（成功）。
    private func leave(_ core: CoreBridge) -> Outcome {
        retireClient()
        return Outcome()
    }

    /// 房主把指定成员移出房间（同时移出当前局次、作废重连凭证并释放站位）。不能移出房主自己。
    private func kickMember(_ core: CoreBridge, _ arguments: KickArguments) -> Outcome {
        let operation = Operation.kickMember
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        guard let memberID = Self.memberID(arguments.memberID) else { return rejected(core, operation, Code.invalidMember) }
        let outputs = host.removeMember(memberID)
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    // MARK: 命令：Ready、站位、授权、时长、开赛与收尾

    /// Ready 先过本地安全门（CoreBridge 裁决），过了才发给房主。取消 Ready 总是允许。
    private func setReady(_ core: CoreBridge, _ arguments: ReadyArguments) -> Outcome {
        let operation = Operation.setReady
        let ready = arguments.ready
        // 门禁与前置状态在锁内一次看清。同意先于命令成立：房主收到 Ready 可能紧接着就开赛，
        // 开赛帧回来时本机必须已经带着这份同意，否则那一局会被当成「没有同意」放掉。
        var gate: (refusal: CoreBridge.Refusal?, generation: UInt64) = (nil, 0)
        if !ready {
            // #212：取消路径走 withRoomControl——中止联机局次若落下了使能位，当帧发布状态并锁外补发失能帧；
            // 撤回不登记挂起（withdrawReady: false）：紧随其后的同步 setReady(false) 就是那次撤回。
            core.withRoomControl { core in
                guard isInRoomLocked() else {
                    gate = (.notInRoom, core.roomConsentGeneration)
                    return
                }
                // #202：武装倒数期间取消 Ready：同意收回的同时同步中止本机局次（成员端与房主端一致），
                // 到开赛时刻不会再使能；roomStartLocked 的同意复核是第二道防线。
                core.roomStoppedLocked(reason: MatchRoomBridge.Abort.localDisable, withdrawReady: false)
                gate = (nil, core.roomConsentGeneration)
            }
        } else {
            gate = core.withRoomLock { () -> (refusal: CoreBridge.Refusal?, generation: UInt64) in
                if let refusal = core.roomReadyRefusalLocked() { return (refusal, core.roomConsentGeneration) }
                core.roomConsent = true
                withStateLock { readyAcknowledged = false }
                return (nil, core.roomConsentGeneration)
            }
        }
        if let refusal = gate.refusal { return rejected(core, operation, refusal.rawValue) }

        let current = core.withRoomLock { withStateLock { (host: host, client: client) } }
        var outputs: [MatchRoomOutput] = []
        if let host = current.host {
            outputs = host.setReady(ready)
            noteHostOutputs(outputs)
        } else if let client = current.client {
            outputs = client.setReady(ready)
        }
        let reason = Self.rejection(in: outputs)
        core.withRoomLock {
            withStateLock {
                if !ready || reason != nil {
                    core.roomConsent = false
                    readyAcknowledged = false
                    // #212：取消 Ready 的撤回本机已经直接发给房主了；期间没有新的停机（generation 未再变），
                    // 就不再排一次冗余的撤回（新停机留下的挂起不动）。
                    if !ready, core.roomConsentGeneration == gate.generation { unreadyPending = false }
                } else if core.roomConsentGeneration != gate.generation {
                    // 这次 Ready 发出去的路上停过机：同意已经收回，这一份不算，改撤回
                    unreadyPending = true
                } else {
                    unreadyPending = false
                }
            }
        }
        if let reason { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    /// 房主给成员换站位。station 0–5：red1…red3、blue1…blue3；v1 房间不支持 nil（未分配），返回 invalidStation。
    private func assignStation(_ core: CoreBridge, _ arguments: AssignArguments) -> Outcome {
        let operation = Operation.assignStation
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        guard let memberID = Self.memberID(arguments.memberID) else { return rejected(core, operation, Code.invalidMember) }
        guard let rawStation = arguments.station, let station = Self.station(rawStation) else {
            return rejected(core, operation, Code.invalidStation)
        }
        let outputs = host.assign(memberID, to: station)
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    /// 房主授予 / 撤销某个成员对某个阶段的时长编辑授权。
    private func setEditGrant(_ core: CoreBridge, _ arguments: EditGrantArguments) -> Outcome {
        let operation = Operation.setEditGrant
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        guard let memberID = Self.memberID(arguments.memberID) else { return rejected(core, operation, Code.invalidMember) }
        guard let phase = Self.phase(arguments.phase) else { return rejected(core, operation, Code.invalidPhase) }
        let outputs = host.setEditGrant(arguments.allowed, for: memberID, phase: phase)
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) {
            return rejected(core, operation, reason.code)
        }
        return Outcome()
    }

    /// 改共同时间表里某个阶段的时长（1–999 秒）。房主随时能改（大厅里）；成员要有该阶段的授权。
    private func setDuration(_ core: CoreBridge, _ arguments: DurationArguments) -> Outcome {
        let operation = Operation.setDuration
        guard let phase = Self.phase(arguments.phase) else { return rejected(core, operation, Code.invalidPhase) }
        guard MatchRoomSchedule.allowedSeconds.contains(arguments.seconds) else {
            return rejected(core, operation, Code.invalidDuration)
        }
        let seconds = arguments.seconds
        let current = core.withRoomLock { withStateLock { (host: host, client: client) } }
        if let host = current.host {
            let outputs = host.setDuration(seconds, for: phase)
            noteHostOutputs(outputs)
            if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
            return Outcome()
        }
        guard let client = current.client else { return rejected(core, operation, Code.notInRoom) }
        // #202：房主失联时改时长要报 hostLost（与 setReady / ADR-0024 §9 一致），不是 notInRoom
        if client.stage == .hostLost { return rejected(core, operation, CoreBridge.Refusal.hostLost.rawValue) }
        guard client.stage == .inRoom else { return rejected(core, operation, Code.notInRoom) }
        // 有没有授权由房主裁决；这里先按已采纳的权威快照挡一道，让命令当场给出原因码
        guard client.snapshot?.state.isLobby == true else { return rejected(core, operation, Code.notInLobby) }
        guard client.canEdit(phase) else { return rejected(core, operation, MatchRoomRejectReason.notEditable.code) }
        if let reason = Self.rejection(in: client.setDuration(seconds, for: phase)) { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    /// 房主发起同步开赛：只下发共同时间表与开赛时刻，不碰任何成员的使能。房主自己也按同一张时间表走。
    private func startMatch(_ core: CoreBridge) -> Outcome {
        let operation = Operation.startMatch
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        guard let before = host.snapshot else { return rejected(core, operation, Code.notHosting) }
        if let refusal = Self.startRefusal(before, canStart: host.canStart) {
            return rejected(core, operation, refusal)
        }
        // #201：同意只在 core.lock 内复核——本机安全停机（急停 / 失能 / 锁屏）会当场收回同意并登记撤回，
        // 房主安全停机瞬间调用 room_start_match 必须被拒，绝不带着过期同意广播全员开赛。
        guard core.withRoomLock({ withStateLock { core.roomConsent && !unreadyPending } }) else {
            return rejected(core, operation, Code.hostNotReady)
        }
        let outputs = host.startMatch()
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
        // 房主权威不发自己的 matchArmed：从权威快照里读这一局，本机同样只在 Ready 同意下武装。
        // 锁外读、锁内写：roomNoteMatchArmedLocked 必须持 core.lock（并发读写 logRing / roomRun / roomLastMatchID）。
        if let snapshot = host.snapshot, case .armed(let match) = snapshot.state,
           let me = snapshot.members.first(where: { $0.isHost }) {
            let matchID = match.id
            let startAt = TimeInterval(match.startAtMs) / 1000
            let schedule = snapshot.schedule
            let station = me.station
            core.withRoomLock {
                core.roomNoteMatchArmedLocked(id: matchID, startAt: startAt, schedule: schedule, station: station)
            }
        }
        return Outcome()
    }

    /// 房主中止本局：只有失能方向——所有参赛成员的本机练习输出随之结束。
    private func abortMatch(_ core: CoreBridge) -> Outcome {
        let operation = Operation.abortMatch
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        if let refusal = Self.noActiveMatch(host.snapshot) { return rejected(core, operation, refusal) }
        let outputs = host.abortMatch()
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    /// 上一局结束后回大厅，准备下一轮。
    private func returnToLobby(_ core: CoreBridge) -> Outcome {
        let operation = Operation.returnToLobby
        guard let host = core.withRoomLock({ withStateLock { host } }) else { return rejected(core, operation, Code.notHosting) }
        if let snapshot = host.snapshot, case .finished = snapshot.state {} else {
            return rejected(core, operation, MatchRoomRejectReason.noActiveMatch.code)
        }
        let outputs = host.returnToLobby()
        noteHostOutputs(outputs)
        if let reason = Self.rejection(in: outputs) { return rejected(core, operation, reason.code) }
        return Outcome()
    }

    /// 关房：成员先收到 roomClosed（当帧失能并中止），随后停监听、收掉全部连接。
    private func closeRoom(_ core: CoreBridge) -> Outcome {
        let operation = Operation.closeRoom
        guard core.withRoomLock({ withStateLock { host } }) != nil else { return rejected(core, operation, Code.notHosting) }
        closeHost()
        return Outcome()
    }

    // MARK: 收尾与挂起的工作

    /// 收掉房间的全部监听、连接与线程：开着房先关房（成员收到 roomClosed），在房间里先离房。
    /// 停传输要等后台线程退出，最长数秒——只许在 queue 或命令线程上调用。
    /// #203：不依赖 core——宿主进入 deinit 前 weak core 已被清零，收尾必须脱离它独立完成；
    /// 传输 / 发现引用归 stateLock，停的时候都在锁外，后台线程的回调此刻只会因 core == nil 而提前返回。
    /// 无条件收尾（取走挂起的登记只是防止命令线程重复关房）：deinit 路径上没有 stop() 打前站，登记未必在。
    func shutdown() {
        operationLock.lock()
        defer { operationLock.unlock() }
        _ = takeCloseRequest()
        tearDown()
    }

    /// 把收尾排到后台：桥接对象释放时用。桥接对象比 CoreBridge 活得久到收尾做完为止。
    func requestShutdown() {
        queue.async { self.shutdown() }
    }

    /// 锁外调用：有挂起的房间收尾 / Ready 撤回 / 空闲链路回收，就排到 queue 上。
    func drainPending() {
        let pending = withStateLock { closePending || unreadyPending || retirePending }
        guard pending else { return }
        queue.async { self.runPending() }
    }

    private func runPending() {
        operationLock.lock()
        defer { operationLock.unlock() }
        if takeCloseRequest() {
            tearDown()
            return
        }
        if takeUnreadyRequest() { withdrawReady() }
        if takeRetireRequest() {
            let client = withStateLock { self.client }
            if let client, client.stage == .entry { retireClient() }
        }
    }

    /// 停机时挂起的收尾：取走登记（只兑现一次）。调用方持有 operationLock。
    private func takeCloseRequest() -> Bool {
        withStateLock {
            let due = closePending
            closePending = false
            return due
        }
    }

    /// 停机时挂起的 Ready 撤回：取走登记（只兑现一次）。调用方持有 operationLock。
    private func takeUnreadyRequest() -> Bool {
        withStateLock {
            let due = unreadyPending
            unreadyPending = false
            return due
        }
    }

    /// 房间结束后的空闲链路回收：取走登记（只兑现一次）。调用方持有 operationLock。
    private func takeRetireRequest() -> Bool {
        withStateLock {
            let due = retirePending
            retirePending = false
            return due
        }
    }

    private func tearDown() {
        closeHost()
        retireClient()
        withStateLock { search }?.cancel()
        stopV2SessionForShutdown()
    }

    private func closeHost() {
        let host = withStateLock { host }
        guard let host else { return }
        // 开着房时先关房：roomClosed 与 disableAndAbort 经 handle 交回 CoreBridge；之后停发现应答与监听、等后台线程退出
        host.stop()
        withStateLock {
            let responder = self.responder
            self.responder = nil
            if self.host === host {
                self.host = nil
                hostRevision = 0
                roomUpdatedAtMs = nil
            }
            pushEventLocked("stage", value: "idle")
            return responder
        }?.stop()
    }

    /// 成员离房并停掉链路线程。在房间里时先发离房命令：disableAndAbort(.leftRoom) 与 roomEnded 经 handle 交回。
    private func retireClient() {
        let client = withStateLock { client }
        guard let client else { return }
        let wasInRoom = client.stage != .entry
        client.stop()
        withStateLock {
            if self.client === client {
                self.client = nil
                roomUpdatedAtMs = nil
            }
            retirePending = false
            if wasInRoom { pushEventLocked("stage", value: "idle") }
        }
    }

    /// 向房主撤回 Ready：停机之后，或 Ready 发出去的路上停过机。
    private func withdrawReady() {
        let current = withStateLock { (host: host, client: client) }
        if let host = current.host { _ = host.setReady(false) }
        if let client = current.client { _ = client.setReady(false) }
    }

    // MARK: CoreBridge 锁内的落点

    /// 退出 / 关窗：房间的监听与连接随后收掉。不在这个调用栈上做——停传输要等后台线程，而这里是生命周期回调。
    func noteCloseLocked() {
        withStateLock { closePending = true }
    }

    /// 同意收回之后向房主撤回 Ready。调用栈可能是控制环回调或停机入口，不能在那里发：登记后由 drainPending 排出去。
    func clearConsentLocked() {
        withStateLock { unreadyPending = true }
    }

    /// 测试钩子的落点（锁内）：同意成立、尚未被房主确认。
    func raiseConsentForTestLocked(_ core: CoreBridge) {
        core.roomConsent = true
        withStateLock { readyAcknowledged = false }
    }

    /// 成员端的 Ready 同意是否还站得住（锁内，每次出状态时对一遍房主的权威快照）。
    ///
    /// 同意是「操作员按了 Ready」的本机记录；房主认不认另说。房主没认的那一份必须自己收回，否则回到大厅后
    /// 本机一直以为控制权交出去了（手动使能、单机 Practice 被拒 roomReady），而房主并不把本机算作 Ready。
    /// - 还没确认过的同意：房间已经离开大厅而本机不在那一局的参赛名单里——开赛之后才到的那条 Ready，
    ///   房主不会接受了（被明确拒绝的那一种在 `.rejected` 里当场收回）。
    /// - 已确认过的同意不动：确认过就说明房主把它算进了参赛名单，本机随后的武装归 CoreBridge 裁决。
    /// - #202：不在房间里（入房失败、被移出后重连中等）时，本机记录的同意没有落点，立即对账清零——
    ///   大厅里被踢出的 Ready 成员会先进入 rejoining，快照还是旧的，不清理会瞬态残留 ready.consent = true。
    ///
    /// 只收回本机记录，不向房主发撤回：这几种情况下房主那一边本来就没有本机的 Ready。
    /// 武装或进行中的本机局次不在这里碰。
    private func reconcileConsentLocked(_ core: CoreBridge) {
        withStateLock {
            if let client, client.stage != .inRoom, client.stage != .hostLost, core.roomConsent {
                lowerConsentLocked(core, why: "notInRoom")
                return
            }
            guard core.roomConsent, !core.roomRun.isActive, let client, case .inRoom = client.stage,
                  let snapshot = client.snapshot, let memberID = client.memberID,
                  let me = snapshot.members.first(where: { $0.id == memberID }) else { return }
            if me.isReady {
                readyAcknowledged = true
                return
            }
            switch snapshot.state {
            case .lobby:
                break
            case .armed(let match), .running(let match), .finished(let match, _):
                if !match.participants.contains(where: { $0.id == memberID }) { lowerConsentLocked(core, why: "notListed") }
            }
        }
    }

    /// 本机已中止的局次是否已被权威快照越过（#203）：快照已结束、房主已经换到更新的局次，或（快照回到大厅且
    /// 本局确曾在权威快照里出现过）时，放开运行态锁。不再只等 .local(.matchEnded)——错过开赛 / 被房主移出后
    /// 客户端已经把 match = nil，再也不发 matchEnded；房主局终回大厅时成员若还锁着，就会永久卡死在 roomMatchActive。
    private func reconcileMatchOverLocked(_ core: CoreBridge) {
        withStateLock {
            guard core.roomRun.step == .aborted, !core.roomRun.roomMatchOver else { return }
            guard let snapshot = snapshotStateLocked() else { return }
            let over: Bool
            switch snapshot {
            case .finished(let match, _):
                // #217：只认「不早于被中止局次」的已结束快照——更旧的 finished 是过期帧，从紧仍锁着
                guard match.id.rawValue >= (core.roomRun.matchID ?? 0) else { return }
                over = true
            case .armed(let match), .running(let match):
                guard match.id.rawValue >= (core.roomRun.matchID ?? 0) else { return }
                core.roomRun.sawRoomMatch = true
                // 房主已经换到更新的局次：被中止的那一局必然已收尾（从紧：同号仍锁着）
                over = match.id.rawValue > (core.roomRun.matchID ?? 0)
            case .lobby:
                // 大厅快照只在「本局确曾出现过」之后才算数：错过开赛的成员手里可能还是开赛前的旧大厅帧
                over = core.roomRun.sawRoomMatch
            }
            if over {
                core.roomRun.roomMatchOver = true
                core.appendLog("Room match \(core.roomRun.matchID ?? 0) over (authoritative snapshot): controls unlocked")
            }
        }
    }

    /// 收回本机记录的 Ready 同意（锁内），记一条 readyWithdrawn 事件。
    private func lowerConsentLocked(_ core: CoreBridge, why reason: String) {
        core.roomConsent = false
        withStateLock { readyAcknowledged = false }
        pushEventLocked("readyWithdrawn", value: reason)
        core.appendLog("Room Ready consent withdrawn: \(reason)")
    }

    /// 房主的哪些拒绝可能是在回本机的 Ready。时长、站位那些请求被拒与 Ready 无关，不动同意。
    private static func reasonCanAnswerReady(_ reason: MatchRoomRejectReason) -> Bool {
        switch reason {
        case .notInLobby, .notAMember, .forbidden, .invalidRequest, .startNotAllowed: return true
        default: return false
        }
    }

    /// 本机联机局次作废（由 CoreBridge.roomAbortLocked 调用）：记事件、写日志、放中止音效。
    func noteStopLocked(reason code: String) {
        pushEventLocked(code.hasPrefix("room") ? "safetyAbort" : "localAbort", value: code)
        core?.pushEvent("sound", "matchStopped")
        core?.appendLog("Room match aborted: \(code)")
    }

    private func pushEventLocked(_ kind: String, value: String? = nil, detail: String? = nil) {
        withStateLock {
            eventSeq &+= 1
            events.append(RoomStatus.Event(seq: eventSeq, kind: kind, value: value, detail: detail))
            if events.count > eventLimit { events.removeFirst(events.count - eventLimit) }
        }
    }

    /// 本机此刻在不在一间房里：房主开着房，或成员已入房 / 失联等待中。
    func isInRoomLocked() -> Bool {
        withStateLock {
            if let v2 = v2CachedState {
                return v2.role == .host || v2.localMemberID != nil
            }
            if host != nil { return true }
            guard let client else { return false }
            return client.stage == .inRoom || client.stage == .hostLost
        }
    }

    /// Ready 的前置状态（安全门之前）：不在房间里、链路失联、房间不在大厅。
    func readyBlockedLocked() -> CoreBridge.Refusal? {
        withStateLock {
            if let v2 = v2CachedState {
                if v2.role == .member && v2.localMemberID == nil { return .notInRoom }
                if v2.role == .member && !v2HostFreshLocked(v2) { return .hostLost }
                if v2.safety.canSetReady { return nil }
                return .notInLobby
            }
            if let host { return host.snapshot?.state.isLobby == true ? nil : .notInLobby }
            guard let client else { return .notInRoom }
            switch client.stage {
            case .entry, .joining, .rejoining: return .notInRoom
            case .hostLost: return .hostLost
            case .inRoom: return client.snapshot?.state.isLobby == true ? nil : .notInLobby
            }
        }
    }

    /// 房主权威快照里的房间状态；不在房间里为 nil。调用方须已持有 stateLock（或经 withStateLock 进来）。
    func snapshotStateLocked() -> MatchRoomRoomState? {
        if let host { return host.snapshot?.state }
        return client?.snapshot?.state
    }

    /// 房间里的比赛武装或进行中（房主权威快照说了算）。本机参不参赛都一样。
    func roomMatchActiveLocked() -> Bool {
        withStateLock {
            if let v2 = v2CachedState {
                return v2.safety.localMatchState == "armed" || v2.safety.localMatchState == "running"
            }
            switch snapshotStateLocked() {
            case .armed, .running: return true
            case .lobby, .finished, nil: return false
            }
        }
    }

    private func v2HostFreshLocked(_ cached: V2CachedState) -> Bool {
        if cached.role == .host { return true }
        guard cached.projection.hostFresh else { return false }
        let nowMono = configuration.clock.now()
        guard nowMono.isFinite, nowMono >= cached.capturedAtMonotonic else { return false }
        let delta = nowMono - cached.capturedAtMonotonic
        return (delta + cached.hostHeartbeatAgeAtCapture) < cached.timings.peerTimeout
            && (delta + cached.hostStateAgeAtCapture) < cached.timings.stateConfirmationTimeout
    }

    /// 在 core.lock → stateLock 内基于缓存快照与实时单调钟/墙钟/本机观测生成只读 P5 视图（绝不调用 RoomV2RuntimeSession，
    /// 绝不调用 poll 或修改底层状态，严格遵守 #611 过期清 Ready 与 #583 单调钟/墙钟分离）。
    private func liveV2ViewLocked(from cached: V2CachedState, core: CoreBridge) -> (view: RoomStateView, hostFresh: Bool) {
        let liveHostFresh = v2HostFreshLocked(cached)
        guard var input = cached.projection.input else {
            return (cached.projection.view, liveHostFresh)
        }
        let liveWallMs = currentWallClockMillis()
        let coreObs = core.roomLocalObservationLocked(roomUpdatedAtMs: liveWallMs)
        let effectiveLatched = coreObs.localEstopLatched || cached.safety.localEmergencyState == "latched"
        let effectiveObs = RoomLocalObservation(
            robotCommState: coreObs.robotCommState,
            localEstopLatched: effectiveLatched,
            updatedAtMs: liveWallMs
        )
        if liveWallMs == input.updatedAtMs
            && liveHostFresh == input.hostFresh
            && effectiveObs.robotCommState == input.localObservation.robotCommState
            && effectiveObs.localEstopLatched == input.localObservation.localEstopLatched {
            return (cached.projection.view, liveHostFresh)
        }

        let nowMono = configuration.clock.now()
        let elapsedSinceCapture: TimeInterval = (nowMono.isFinite && nowMono >= cached.capturedAtMonotonic)
            ? (nowMono - cached.capturedAtMonotonic)
            : 0
        input.updatedAtMs = liveWallMs
        input.hostFresh = liveHostFresh
        input.localObservation = effectiveObs
        for idx in input.members.indices {
            let isLocal = input.members[idx].memberID == input.localMemberID
            if !liveHostFresh {
                input.members[idx].ready = false
            }
            if isLocal {
                input.members[idx].presenceUpdatedAtMs = liveWallMs
                if var emergency = input.members[idx].emergency {
                    emergency.state = effectiveLatched ? .latched : .notLatched
                    emergency.lastKnownState = emergency.state
                    emergency.updatedAtMs = liveWallMs
                    if !effectiveLatched {
                        emergency.originMemberID = nil
                        emergency.incidentSequence = nil
                    }
                    input.members[idx].emergency = emergency
                }
            } else if let liveWallMs {
                if cached.role == .member,
                   input.members[idx].memberID == input.hostMemberID,
                   input.members[idx].presenceUpdatedAtMs != nil {
                    let ageMs = (elapsedSinceCapture + cached.hostHeartbeatAgeAtCapture) * 1000
                    if ageMs.isFinite, ageMs >= 0, ageMs < Double(UInt64.max) {
                        let ageU64 = UInt64(ageMs.rounded())
                        input.members[idx].presenceUpdatedAtMs = liveWallMs >= ageU64 ? (liveWallMs - ageU64) : nil
                    } else {
                        input.members[idx].presenceUpdatedAtMs = nil
                    }
                }
            } else {
                input.members[idx].presenceUpdatedAtMs = nil
                if var emergency = input.members[idx].emergency {
                    emergency.updatedAtMs = nil
                    input.members[idx].emergency = emergency
                }
            }
        }
        return (RoomStateViewBuilder.buildFromV2(input), liveHostFresh)
    }

    /// 交给前端的完整房间状态（CoreBridge 的锁内）。只读传输层的视图：那些视图只拿传输层自己的状态锁。
    func renderLocked(_ core: CoreBridge) -> RoomStatus {
        // #203：每次出状态都对账一次权威快照，本机中止的局次一经越过就放开运行态锁
        reconcileMatchOverLocked(core)
        reconcileConsentLocked(core)
        var status = RoomStatus()
        var activeV2Safety: MatchRoomEmergencyReadOnlyState?
        var activeV2HostFresh = true
        var activeV2LocalLatched = false
        withStateLock {
            status.lastError = lastError
            status.events = events
            status.binding = binding
            if let v2 = v2CachedState {
                let live = liveV2ViewLocked(from: v2, core: core)
                activeV2Safety = v2.safety
                activeV2HostFresh = live.hostFresh
                activeV2LocalLatched = live.view.members
                    .first(where: { $0.memberID == live.view.localMemberID })?.emergency.state == "latched"
                switch v2.role {
                case .host:
                    status.role = "host"
                    status.stage = "hosting"
                    status.link = "idle"
                    status.roomCode = v2.roomCode
                    status.port = v2.port
                    status.memberID = v2.localMemberID
                case .member:
                    status.role = "member"
                    status.roomCode = v2.roomCode
                    status.port = v2.port ?? v2MemberHostPort
                    status.hostAddress = v2MemberHostAddress
                    status.memberID = v2.localMemberID
                    if v2.localMemberID == nil {
                        status.stage = "joining"
                        status.link = "connecting"
                    } else if live.hostFresh {
                        status.stage = "inRoom"
                        status.link = "connected"
                    } else {
                        status.stage = "hostLost"
                        status.link = "waiting"
                    }
                case .idle:
                    break
                }
                status.view = live.view
                return
            }
            var rawSnapshot: MatchRoomSnapshot?
            var rawRoomID: UInt64?
            var rawRevision: UInt64 = 0
            var rawLocalMemberID: UInt32?
            if let host {
                status.role = "host"
                status.stage = host.isHosting ? "hosting" : "idle"
                status.roomCode = host.roomCode?.rawValue
                status.port = host.boundEndpoint.map { Int($0.port) }
                rawRoomID = host.roomID?.rawValue
                rawRevision = hostRevision
                rawLocalMemberID = MatchRoomMemberID.host.rawValue
                if let snapshot = host.snapshot {
                    rawSnapshot = snapshot
                    status.snapshot = Self.json(snapshot)
                    if let me = snapshot.members.first(where: { $0.isHost }) { status.local = Self.localJSON(me) }
                    status.edit = RoomStatus.Edit(auto: true, transition: true, teleop: true)
                    var canReturnToLobby = false
                    if case .finished = snapshot.state { canReturnToLobby = true }
                    status.start = RoomStatus.Start(canStart: host.canStart,
                                                    refusal: Self.startRefusal(snapshot, canStart: host.canStart),
                                                    canAbort: Self.noActiveMatch(snapshot) == nil,
                                                    canReturnToLobby: canReturnToLobby)
                }
            } else if let client {
                switch client.stage {
                case .entry: break
                case .joining: status.stage = "joining"
                case .rejoining: status.stage = "rejoining"
                case .inRoom: status.stage = "inRoom"
                case .hostLost: status.stage = "hostLost"
                }
                status.role = status.stage == "idle" ? "none" : "member"
                // 已经回到入口（房间结束、入房失败）就不再报房主入口：那是上一间房的
                if client.stage != .entry {
                    switch client.linkState {
                    case .idle: break
                    case .waiting: status.link = "waiting"
                    case .connecting: status.link = "connecting"
                    case .connected: status.link = "connected"
                    }
                    status.roomCode = client.roomCode?.rawValue
                    status.port = Int(client.configuration.endpoint.port)
                    status.hostAddress = client.configuration.endpoint.host
                    status.hostName = hostName
                    status.memberID = client.memberID.map { Int($0.rawValue) }
                    rawRoomID = client.roomID?.rawValue
                    rawRevision = client.revision ?? 0
                    rawLocalMemberID = client.memberID?.rawValue
                    if let snapshot = client.snapshot, let memberID = client.memberID,
                       let me = snapshot.members.first(where: { $0.id == memberID }) {
                        rawSnapshot = snapshot
                        status.snapshot = Self.json(snapshot)
                        status.local = Self.localJSON(me)
                    }
                    status.edit = RoomStatus.Edit(auto: client.canEdit(.auto), transition: client.canEdit(.transition),
                                                  teleop: client.canEdit(.teleop))
                }
            }
            if discoveryStarted {
                status.discovery = RoomStatus.Discovery(running: search?.isRunning ?? false, hits: discoveryHits)
            }
            status.view = RoomStateViewBuilder.buildFromV1(
                roomID: rawRoomID,
                roomCode: status.roomCode,
                revision: rawRevision,
                role: status.role,
                stage: status.stage,
                link: status.link,
                localMemberID: rawLocalMemberID,
                localDeviceID: localDeviceID,
                localOS: localOS,
                snapshot: rawSnapshot,
                roomUpdatedAtMs: roomUpdatedAtMs,
                localObservation: core.roomLocalObservationLocked(roomUpdatedAtMs: roomUpdatedAtMs)
            )
        }
        if let v2Safety = activeV2Safety {
            var run = RoomStatus.Run()
            run.state = v2Safety.localMatchState
            run.matchID = v2Safety.localMatchID.map { Int($0) }
            run.reason = v2Safety.stopSemantics.lastStopDetail
            status.run = run
            let refusal = core.roomReadyRefusalLocked()
            let canReady = activeV2HostFresh && v2Safety.canSetReady && refusal == nil
            status.ready = RoomStatus.Ready(
                consent: (activeV2HostFresh && !activeV2LocalLatched) ? v2Safety.readyConsent : false,
                canReady: canReady,
                refusal: canReady ? nil : (refusal?.rawValue ?? Code.v2OperationRejected)
            )
            status.controlsLocked = core.roomRun.locksControl || roomMatchActiveLocked()
            return status
        }
        status.run = runLocked(core)
        let refusal = core.roomReadyRefusalLocked()
        status.ready = RoomStatus.Ready(consent: core.roomConsent, canReady: refusal == nil, refusal: refusal?.rawValue)
        status.controlsLocked = core.roomRun.locksControl || roomMatchActiveLocked()
        return status
    }

    /// 仅编码 ADR-0031 P5 状态契约视图 JSON（供 ds_core_room_view_json 使用，锁内调用）。
    func renderViewJSON(_ core: CoreBridge) -> String {
        let view = renderLocked(core).view
        guard let data = try? JSONEncoder().encode(view), let text = String(data: data, encoding: .utf8) else {
            return "{\"schemaVersion\":2,\"roomID\":null,\"roomCode\":null,\"protocol\":\"none\",\"localMemberID\":null,\"revision\":\"0\",\"source\":\"unavailable\",\"updatedAtMs\":null,\"stale\":false,\"members\":[]}"
        }
        return text
    }

    private func runLocked(_ core: CoreBridge) -> RoomStatus.Run {
        var run = RoomStatus.Run()
        let state = core.roomRun
        run.state = Self.stepName(state.step)
        run.matchID = state.matchID.map { Int($0) }
        run.reason = state.reason
        run.refusal = state.refusal
        run.phase = state.roomPhase?.jsonName
        guard let schedule = state.schedule else { return run }
        let elapsed = configuration.clock.now() - state.startAt
        let autoEnd = TimeInterval(schedule.autoSeconds)
        let teleopStart = autoEnd + TimeInterval(schedule.transitionSeconds)
        switch state.step {
        case .armed:
            run.startIn = max(0, -elapsed)
            run.phase = MatchRoomPhase.auto.jsonName
        case .running:
            run.remaining = max(0, TimeInterval(schedule.totalSeconds) - elapsed)
            switch state.roomPhase {
            case .auto: run.phaseRemaining = max(0, autoEnd - elapsed)
            case .transition: run.phaseRemaining = max(0, teleopStart - elapsed)
            case .teleop: run.phaseRemaining = run.remaining
            case nil: break
            }
        case .idle, .finished, .aborted:
            break
        }
        return run
    }

    // MARK: 房间输出

    /// 房间输出的唯一入口（传输层的回调线程；测试钩子不带来源）。逐条交给 CoreBridge 在它的锁内裁决：
    /// 会让本机使能的推进点在那里重新过本地安全门，停机入口登记的失能帧在锁外补发。
    func handle(_ outputs: [MatchRoomOutput], from source: AnyObject?) {
        guard let core, !outputs.isEmpty else { return }
        core.withRoomControl { core in
            // 已经换掉的传输对象迟到的输出不认
            if let source, !withStateLock({ source === host || source === client }) { return }
            withStateLock {
                if let rev = Self.maxRevision(in: outputs), source === host {
                    if rev > hostRevision { hostRevision = rev }
                }
                roomUpdatedAtMs = currentWallClockMillis()
            }
            for output in outputs { consume(output, core: core) }
        }
    }

    private func noteHostOutputs(_ outputs: [MatchRoomOutput]) {
        guard !outputs.isEmpty else { return }
        withStateLock {
            if let rev = Self.maxRevision(in: outputs), rev > hostRevision {
                hostRevision = rev
            }
            roomUpdatedAtMs = currentWallClockMillis()
        }
    }

    /// 仅用于 v1 视图的 updatedAtMs。期限和倒计时仍只读 configuration.clock。
    func currentWallClockMillis() -> UInt64? {
        let seconds = configuration.wallClockNow()
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let millis = (seconds * 1000).rounded()
        guard millis.isFinite, millis < 0x1p64 else { return nil }
        return UInt64(millis)
    }

    private static func maxRevision(in outputs: [MatchRoomOutput]) -> UInt64? {
        var highest: UInt64?
        for output in outputs {
            if case .transmit(let message) = output, case .event(let event) = message {
                let rev = event.header.revision
                if highest == nil || rev > highest! { highest = rev }
            }
        }
        return highest
    }

    private func consume(_ output: MatchRoomOutput, core: CoreBridge) {
        switch output {
        case .transmit:
            break
        case .disableAndAbort(let safety, _):
            let code = Abort.forSafety(safety)
            core.appendLog("Room safety stop: \(code)")
            core.roomSafetyStopLocked(code)
        case .local(let event):
            consume(event, core: core)
        }
    }

    private func consume(_ event: MatchRoomLocalEvent, core: CoreBridge) {
        switch event {
        case .matchArmed(let id, let startIn):
            // 成员端：开赛时刻、时间表与站位都是房主权威的。已采纳的本机时间线在，就用它的开赛时刻与时间表；
            // 否则按事件里的余量从现在算起、时间表取已采纳的权威快照。站位一律取权威快照里本机那一条。
            // 本函数由 handle 的 core.withRoomControl 持 core.lock 调用：下面的 roomNoteMatchArmedLocked 已持锁
            //（源码守卫 ⑮④ 把 consume(_ event: 列为唯一白名单）。
            let arm = withStateLock { () -> (startAt: TimeInterval, schedule: MatchRoomSchedule, station: AllianceStation)? in
                guard let client, let snapshot = client.snapshot, let memberID = client.memberID,
                      let me = snapshot.members.first(where: { $0.id == memberID }) else { return nil }
                let timeline = client.match.flatMap { $0.id == id ? $0 : nil }
                let startAt = timeline?.startAt ?? (configuration.clock.now() + startIn)
                let schedule = timeline?.schedule ?? snapshot.schedule
                return (startAt, schedule, me.station)
            }
            if let arm {
                core.roomNoteMatchArmedLocked(id: id, startAt: arm.startAt, schedule: arm.schedule, station: arm.station)
            }
            pushEventLocked("matchArmed", value: String(id.rawValue))
        case .matchStarted(let id):
            core.roomStartLocked(id: id)
            pushEventLocked("matchStarted", value: String(id.rawValue))
        case .phaseChanged(let id, let phase):
            core.roomNotePhaseChangedLocked(id: id, phase: phase)
            pushEventLocked("phaseChanged", value: phase.jsonName)
        case .startMissed(let id):
            core.roomNoteStartMissedLocked(id: id)
            // #212：错过开赛的成员从未武装过，sawRoomMatch 要随当前权威快照对账——
            // 快照已到这一局（armed / running）就立即记下，lobby 放锁才有证据。
            reconcileMatchOverLocked(core)
            pushEventLocked("startMissed", value: String(id.rawValue))
        case .matchEnded(let id, let reason):
            core.roomNoteMatchEndedLocked(id: id)
            pushEventLocked("matchEnded", value: reason == .completed ? "completed" : "abortedByHost")
        case .rejected(let reason):
            // 异步的房间裁决（例如成员改时长被房主拒）：命令当时已经返回，原因码经事件环交给前端
            pushEventLocked("rejected", value: reason.code)
            // 成员端：房主拒绝了本机还没被它确认的 Ready——典型是开赛之后才到的那一条：同意当场收回（见 reconcileConsentLocked）。
            // 已在快照里确认过的 Ready 不受别的请求被拒的影响。
            // #284：房主端不在这里收回同意。房主收到的 .rejected 回答的是房主自己刚提交的那条命令（大厅之外改站位、
            // 改授权、移出房主自己），原因码已经同步回给调用方。房主没有「发出去等别人确认」的 Ready，自己的 Ready
            // 被引擎拒绝是在 setReady 里同步处理的；房主端的 readyAcknowledged 也不会置真（reconcileConsentLocked
            // 只认成员端的快照），从前在武装期动一下站位，同意就被收回，到点本机局次 startRefused、成员照常起跑。
            // #212：readyAcknowledged 与传输引用归 stateLock，读它必须持锁（锁序 core.lock → stateLock）。
            let memberUnconfirmed = withStateLock { host == nil && client != nil && !readyAcknowledged }
            if core.roomConsent, memberUnconfirmed, Self.reasonCanAnswerReady(reason) {
                lowerConsentLocked(core, why: "rejected")
            }
        case .joined(let memberID):
            pushEventLocked("joined", value: String(memberID.rawValue))
        case .reattached:
            core.roomConsent = false
            // #217：接回必然带着本局开始之后的权威新快照——同局仍 armed / running 会继续锁着（局次号未越过），
            // 已结束或已回大厅则立即放锁；错过开赛后重连直返大厅不再因 sawRoomMatch 缺证据而永久卡死。
            if core.roomRun.step == .aborted, !core.roomRun.roomMatchOver {
                core.roomRun.sawRoomMatch = true
            }
            // #203：接回的那一刻就拿权威快照对账一次——被中止的局次若已结束 / 回大厅，当场放开运行态锁
            reconcileMatchOverLocked(core)
            pushEventLocked("reattached")
        case .joinFailed(let failure):
            // #212：lastError 与 retirePending 归 stateLock（rejected / drainPending 只持 stateLock 读写它们）
            withStateLock {
                lastError = RoomStatus.Failure(operation: Operation.join, code: Self.code(failure), detail: nil)
                retirePending = true
            }
            pushEventLocked("joinFailed", value: Self.code(failure))
        case .hostLost:
            core.roomNoteHostLostLocked()
            pushEventLocked("hostLost")
        case .roomEnded(let reason):
            core.roomNoteRoomEndedLocked()
            pushEventLocked("roomEnded", value: Self.name(reason))
            withStateLock { retirePending = true }
        case .frameRejected:
            break
        }
    }

    private func wire(_ transport: MatchRoomHostTransport) {
        transport.onOutput = { [weak self] outputs in self?.handle(outputs, from: transport) }
        transport.onEvent = { [weak self] event in self?.noteTransport(event) }
        transport.onCommand = { [weak self] command, sender, _ in self?.observe(command, sender) }
    }

    private func wire(_ transport: MatchRoomClientTransport) {
        transport.onOutput = { [weak self] outputs in self?.handle(outputs, from: transport) }
        transport.onEvent = { [weak self] event in self?.noteTransport(event) }
    }

    private func noteTransport(_ event: MatchRoomTransportEvent) {
        guard let core else { return }
        core.withRoomLock { core.appendLog("Room transport: \(event.description)") }
    }

    private func noteDiscovery(_ event: MatchRoomDiscoveryEvent) {
        guard let core else { return }
        core.withRoomLock { core.appendLog("Room discovery: \(event.description)") }
    }

    private func noteHit(_ hit: MatchRoomDiscoveryHit, from source: MatchRoomDiscoverySearch) {
        withStateLock {
            // 只收当前搜索的命中：被取消的旧搜索若还有已在途的回调，不得写进新搜索或已重启的命中表（#435）。
            guard search === source else { return }
            let entry = RoomStatus.Hit(roomCode: hit.roomCode.rawValue, hostName: hit.hostName,
                                       address: hit.address, port: Int(hit.port))
            if !discoveryHits.contains(entry) { discoveryHits.append(entry) }
            pushEventLocked("discovery", value: "hit", detail: hit.description)
        }
    }

    private func observe(_ command: MatchRoomCommand, _ sender: MatchRoomSender) {
        guard let core else { return }
        core.withRoomLock { core.roomCommandObserverForTest?(command, sender) }
    }

    // MARK: 工具（纯函数）

    private func rejected(_ core: CoreBridge, _ operation: String, _ outcome: Outcome) -> Outcome {
        rejected(core, operation, outcome.code ?? Code.bridgeError, outcome.detail)
    }

    /// 命令被拒：原因码当场回给调用方，也记进 lastError 与事件环（命令返回后前端还能查到）。
    private func rejected(_ core: CoreBridge, _ operation: String, _ code: String, _ detail: String? = nil) -> Outcome {
        withStateLock {
            lastError = RoomStatus.Failure(operation: operation, code: code, detail: detail)
            pushEventLocked("rejected", value: code, detail: operation)
        }
        return Outcome(code: code, detail: detail)
    }

    /// 解出一条命令的参数再执行。参数不是 JSON 对象、缺必填字段或类型不对时按出错的字段给原因码。
    private func withArguments<Arguments: Decodable>(_ core: CoreBridge, _ operation: String, _ jsonArguments: String,
                                                     _ body: (Arguments) -> Outcome) -> Outcome {
        guard let data = jsonArguments.data(using: .utf8) else { return rejected(core, operation, Code.invalidArgument) }
        do {
            return body(try JSONDecoder().decode(ArgumentBody<Arguments>.self, from: data).arguments)
        } catch let error as DecodingError {
            return rejected(core, operation, Self.code(for: error), "\(error)")
        } catch {
            return rejected(core, operation, Code.invalidArgument)
        }
    }

    /// 参数体必须先是 JSON 对象，再看字段。空结构体 `NoArguments` 解数组、null、标量都不报错，
    /// 无参命令光靠它是挡不住非对象参数体的；这里的 keyed container 遇到非对象一律抛错（codingPath 为空，
    /// 原因码落回 invalidArgument），字段层面的错误仍带着自己的 key。
    private struct ArgumentBody<Arguments: Decodable>: Decodable {
        let arguments: Arguments
        private enum CodingKeys: String, CodingKey { case unused }

        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: CodingKeys.self)
            arguments = try Arguments(from: decoder)
        }
    }

    /// 参数解码失败的原因码：按出错的字段给，前端好指到具体的输入框。
    private static func code(for error: DecodingError) -> String {
        let key: String?
        switch error {
        case .keyNotFound(let missing, _):
            key = missing.stringValue
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            key = context.codingPath.last?.stringValue
        @unknown default:
            key = nil
        }
        switch key {
        case "hostName", "name", "displayName": return Code.invalidName
        case "roomCode": return Code.invalidRoomCode
        case "hostAddress": return Code.invalidAddress
        case "phase": return Code.invalidPhase
        case "station": return Code.invalidStation
        case "seconds": return Code.invalidDuration
        case "memberID": return Code.invalidMember
        case "pathKind": return Code.v2InvalidPathKind
        default: return Code.invalidArgument
        }
    }

    /// 端口参数：没给用默认值；给了就必须是 0...65535 的整数。
    private static func port(_ value: Int?, fallback: UInt16) -> Int? {
        guard let value else { return Int(fallback) }
        return (0...65_535).contains(value) ? value : nil
    }

    private static func phase(_ value: Int) -> MatchRoomPhase? {
        guard (0...2).contains(value) else { return nil }
        return MatchRoomPhase(rawValue: UInt8(value))
    }

    private static func station(_ value: Int) -> AllianceStation? {
        guard (0...5).contains(value) else { return nil }
        return AllianceStation(rawValue: UInt8(value))
    }

    private static func memberID(_ value: Int) -> MatchRoomMemberID? {
        guard let raw = UInt32(exactly: value), raw >= 1 else { return nil }
        return MatchRoomMemberID(rawValue: raw)
    }

    /// 网卡参数：loopback = true 只绑回环（回环测试与 C ABI 用，不在前端契约里）；interface 指定一块可选的比赛网卡，
    /// 空串等同没选。两头都没给就用配置里的绑定（生产是按系统路由）。
    private static func resolveBinding(loopback: Bool?, interface: String?,
                                       fallback: MatchRoomTransportBinding) -> BindingResolution {
        if loopback == true {
            return .resolved(ResolvedBinding(transport: .loopback, status: MatchRoomTransportBinding.loopback.jsonDescription))
        }
        if let name = interface, !name.isEmpty {
            guard SocketCompat.supportsInterfaceBinding else {
                return .refused(Outcome(code: Code.interfaceUnsupported,
                                        detail: "binding to a named interface is not supported on this platform"))
            }
            guard matchInterfaces().contains(where: { $0.name == name }) else {
                return .refused(Outcome(code: Code.unknownInterface, detail: name))
            }
            return .resolved(ResolvedBinding(transport: .interface(name: name),
                                             status: MatchRoomTransportBinding.interface(name: name).jsonDescription))
        }
        return .resolved(ResolvedBinding(transport: fallback, status: fallback.jsonDescription))
    }

    /// 可选的比赛网卡：与发现广播同源——启用、非回环、非虚拟、带 IPv4 地址与掩码的物理网卡。
    static func matchInterfaces() -> [RoomMatchInterface] {
        let candidates = DirectInterface.ipv4Candidates()
        return MatchRoomDiscoveryInterfaces.broadcastTargets(from: candidates).compactMap { target in
            guard let candidate = candidates.first(where: { $0.index == target.interfaceIndex && $0.name == target.interfaceName }) else {
                return nil
            }
            return RoomMatchInterface(name: target.interfaceName, index: target.interfaceIndex,
                                      address: SocketCompat.ipv4AddressString(candidate.address),
                                      broadcast: target.broadcastAddress)
        }
    }

    private func hostConfiguration(_ binding: MatchRoomTransportBinding,
                                   _ port: UInt16) -> MatchRoomHostTransport.Configuration {
        var resolved = MatchRoomHostTransport.Configuration.default(timings: configuration.timings, binding: binding, port: port)
        resolved.tickInterval = configuration.tickInterval
        return resolved
    }

    private static func rejection(in outputs: [MatchRoomOutput]) -> MatchRoomRejectReason? {
        for output in outputs {
            if case .local(.rejected(let reason)) = output { return reason }
        }
        return nil
    }

    private static func joinFailure(in outputs: [MatchRoomOutput]) -> (String, String?)? {
        for output in outputs {
            if case .local(.joinFailed(let failure)) = output { return (code(failure), String(describing: failure)) }
        }
        return nil
    }

    private static func startRefusal(_ snapshot: MatchRoomSnapshot, canStart: Bool) -> String? {
        if snapshot.state.isLobby { return canStart ? nil : Code.hostNotReady }
        return Code.notInLobby
    }

    /// 没有武装或进行中的局次。
    private static func noActiveMatch(_ snapshot: MatchRoomSnapshot?) -> String? {
        switch snapshot?.state {
        case .armed, .running: return nil
        case .lobby, .finished, nil: return MatchRoomRejectReason.noActiveMatch.code
        }
    }

    private static func code(_ error: MatchRoomTransportError) -> String {
        switch error {
        case .invalidAddress: return Code.invalidAddress
        case .unknownInterface: return Code.unknownInterface
        case .interfaceBindingUnsupported: return Code.interfaceUnsupported
        case .socketCreationFailed, .listenFailed: return Code.socketFailed
        case .bindFailed: return Code.bindFailed
        case .invalidTickInterval, .invalidReconnectInterval, .invalidLimits: return Code.bridgeError
        }
    }

    private static func code(_ failure: MatchRoomJoinFailure) -> String {
        switch failure {
        case .noResponse: return "noResponse"
        case .rejected(let reason): return reason.code
        case .inconsistentHost: return "inconsistentHost"
        }
    }

    private static func name(_ reason: MatchRoomEndReason) -> String {
        switch reason {
        case .closedByHost: return "closedByHost"
        case .hostLost: return "hostLost"
        case .left: return "left"
        case .reservationLost: return "reservationLost"
        case .inconsistentHostState: return "inconsistentHostState"
        }
    }

    private static func stepName(_ step: RoomRunState.Step) -> String {
        switch step {
        case .idle: return "idle"
        case .armed: return "armed"
        case .running: return "running"
        case .finished: return "finished"
        case .aborted: return "aborted"
        }
    }

    private static func json(_ snapshot: MatchRoomSnapshot) -> RoomStatus.Snapshot {
        RoomStatus.Snapshot(roomCode: snapshot.roomCode.rawValue,
                            schedule: RoomStatus.Schedule(autoSeconds: snapshot.schedule.autoSeconds,
                                                          transitionSeconds: snapshot.schedule.transitionSeconds,
                                                          teleopSeconds: snapshot.schedule.teleopSeconds),
                            state: json(snapshot.state), members: snapshot.members.map(json))
    }

    private static func json(_ state: MatchRoomRoomState) -> RoomStatus.State {
        switch state {
        case .lobby: return RoomStatus.State(kind: "lobby")
        case .armed(let match): return RoomStatus.State(kind: "armed", matchID: Int(match.id.rawValue), endReason: nil, participants: match.participants.map(json))
        case .running(let match): return RoomStatus.State(kind: "running", matchID: Int(match.id.rawValue), endReason: nil, participants: match.participants.map(json))
        case .finished(let match, let reason):
            return RoomStatus.State(kind: "finished", matchID: Int(match.id.rawValue),
                                    endReason: reason == .completed ? "completed" : "abortedByHost",
                                    participants: match.participants.map(json))
        }
    }

    private static func json(_ participant: MatchRoomParticipant) -> RoomStatus.Participant {
        RoomStatus.Participant(id: Int(participant.id.rawValue), name: participant.name, station: Int(participant.station.rawValue))
    }

    private static func json(_ member: MatchRoomMemberInfo) -> RoomStatus.Member {
        RoomStatus.Member(id: Int(member.id.rawValue), name: member.name, station: Int(member.station.rawValue),
                          isHost: member.isHost, isReady: member.isReady, editGrants: phaseNames(member.editGrants),
                          isConnected: member.isConnected)
    }

    private static func localJSON(_ member: MatchRoomMemberInfo) -> RoomStatus.LocalMember {
        RoomStatus.LocalMember(name: member.name, station: Int(member.station.rawValue), isHost: member.isHost,
                               isReady: member.isReady, editGrants: phaseNames(member.editGrants),
                               isConnected: member.isConnected)
    }

    private static func phaseNames(_ grants: Set<MatchRoomPhase>) -> [String] {
        MatchRoomPhase.allCases.filter { grants.contains($0) }.map(\.jsonName)
    }

    // MARK: 编码

    private func encode(_ reply: RoomReply) -> String {
        guard let data = try? JSONEncoder().encode(reply), let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"code\":\"bridgeError\"}"
        }
        return text
    }
}
