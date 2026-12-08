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
        public var revision: UInt64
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
}

/// 一次房间命令的结果。ok 为 false 时 code 是 ADR-0024 第 5 节的错误码；room 是命令返回那一刻的完整房间状态。
public struct RoomReply: Codable, Equatable, Sendable {
    public var ok: Bool
    public var code: String?
    public var detail: String?
    public var room: RoomStatus
    /// host_create 成功：房间码与实际端口。
    public var roomCode: String?
    public var roomPort: Int?
    /// interfaces：可选的比赛网卡。
    public var interfaces: [RoomMatchInterface]?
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

    /// 联机赛已武装或进行中：运行态配置锁、维护操作锁与「手动使能被拒」都从它来。
    var isActive: Bool { step == .armed || step == .running }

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
    public var random: MatchRoomRandomSource

    public init(port: UInt16 = MatchRoomTransportDefaults.port,
                bind: MatchRoomTransportBinding = .any,
                timings: MatchRoomTimings = MatchRoomTimings(),
                tickInterval: TimeInterval? = nil,
                reconnectInterval: TimeInterval? = nil,
                discoveryTimeout: TimeInterval = 1.5,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                random: MatchRoomRandomSource = .system) {
        self.port = port
        self.bind = bind
        self.timings = timings
        // 驱动周期与重连间隔跟传输层的默认配置走（ADR-0020）：周期取「等待开赛重发周期」与心跳周期的小者再除以四。
        self.tickInterval = tickInterval ?? MatchRoomHostTransport.Configuration.default(timings: timings).tickInterval
        self.reconnectInterval = reconnectInterval ?? min(timings.heartbeatInterval, 1)
        self.discoveryTimeout = discoveryTimeout
        self.clock = clock
        self.random = random
    }

    /// 生产配置：端口 19795、按系统路由，时间参数取 ADR-0017 的默认值。
    public static var production: MatchRoomConfiguration { MatchRoomConfiguration() }
}

// MARK: - 桥接

/// 联机练习房间在控制宿主里的落点（ADR-0024）：持有房间传输与发现，把房间输出交给 CoreBridge，
/// 并替界面执行房间命令。它是网络与会话层；使能与否的裁决全在 CoreBridge。
public final class MatchRoomBridge: @unchecked Sendable {
    public enum Operation {
        public static let status = "status"
        public static let interfaces = "interfaces"
        public static let hostCreate = "host_create"
        public static let discoveryStart = "discovery_start"
        public static let discoveryCancel = "discovery_cancel"
        public static let join = "join"
        public static let leave = "leave"
        public static let setReady = "set_ready"
        public static let assignStation = "assign_station"
        public static let setEditGrant = "set_edit_grant"
        public static let setDuration = "set_duration"
        public static let startMatch = "start_match"
        public static let abortMatch = "abort_match"
        public static let returnToLobby = "return_to_lobby"
        public static let closeRoom = "close_room"
        public static let all: [String] = [status, interfaces, hostCreate, discoveryStart, discoveryCancel, join, leave,
                                           setReady, assignStation, setEditGrant, setDuration, startMatch, abortMatch,
                                           returnToLobby, closeRoom]
    }

    init(configuration: MatchRoomConfiguration) {
        self.configuration = configuration
    }

    private let configuration: MatchRoomConfiguration
    private weak var core: CoreBridge?

    func attach(to core: CoreBridge) {
        self.core = core
    }

    /// 收掉房间的全部监听、连接与线程。不在调用线程上等：停传输要等后台线程退出，最长数秒。
    func shutdown() {}

    /// 房间命令的统一入口（C ABI ds_core_room_call）。operation 见 Operation，arguments 是 JSON 对象。
    public func perform(_ operation: String, jsonArguments: String) -> String {
        encode(RoomReply(ok: false, code: "notImplemented", detail: nil, room: RoomStatus()))
    }

    private func encode(_ reply: RoomReply) -> String {
        guard let data = try? JSONEncoder().encode(reply), let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"code\":\"bridgeError\"}"
        }
        return text
    }
}
