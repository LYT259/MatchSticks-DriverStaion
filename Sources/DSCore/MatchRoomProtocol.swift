import Foundation

// MARK: - 联机练习房间协议 v1（ADR-0017）
//
// 拓扑是星形：房主（Host）是唯一权威，成员（Client）只向房主提交命令、只采纳房主的事件与权威快照。
// 传输层（UDP / TCP / 蓝牙）不在本文件范围。这里只定义「一条消息 ↔ 一段字节」，
// 任何传输把完整的一帧交给 MatchRoomFrame.decode 即可。
//
// 外部输入一律不可信：解码逐字段校验魔数、版本、保留位、长度、CRC32C、枚举值、取值范围、
// UTF-8 与负载上限；畸形输入返回明确的 MatchRoomDecodeError，不崩溃，也不猜。
//
// 安全边界：协议里没有任何使能、急停、模式或 Radio 配置字段。房间只同步时间表与协作状态，
// 永远不能让一台 DS 使能机器人；本地安全门与本地停机始终优先。

public enum MatchRoomProtocol {
    /// 协议版本。版本号在 CRC 之前判定：未知版本的帧不给任何降级解读。
    public static let version: UInt8 = 1
    static let magic: [UInt8] = Array("MSRM".utf8)
    static let headerSize = 10
    static let trailerSize = 4
    /// 整帧上限（含帧头与 CRC）。满员 6 人、名字都取上限 32 字节时，最长的快照帧是 547 字节。
    public static let maxFrameSize = 1024
    public static var maxPayloadSize: Int { maxFrameSize - headerSize - trailerSize }
    /// 成员上限 = 红蓝 1–3 共 6 个站位。
    public static let maxMembers = 6
    /// 成员端接受的「统一开赛提前量」范围（毫秒）。房主此刻已过开赛时刻的帧一律不补入。
    public static let acceptedLeadMs: ClosedRange<Int64> = 1...60_000

    static let commandKind: UInt8 = 0
    static let eventKind: UInt8 = 1
}

// MARK: - 标识

/// 房间标识：建房时随机生成。只用于把报文限定在同一个房间（同一场地可以同时有多个房间），不是安全凭证。
/// 「房主未开放房间」的拒绝帧没有房间可标识，roomID 取 0。
public struct MatchRoomID: Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }
}

/// 成员标识：房主按入房先后分配，从 1 起，房间内不复用。1 固定是房主自己。
public struct MatchRoomMemberID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let host = MatchRoomMemberID(rawValue: 1)

    public static func < (lhs: MatchRoomMemberID, rhs: MatchRoomMemberID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { "member#\(rawValue)" }
}

/// 局次号：房间内从 1 起，每次同步开赛 +1，只增不减，不复用。
public struct MatchRoomMatchID: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static func < (lhs: MatchRoomMatchID, rhs: MatchRoomMatchID) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { "match#\(rawValue)" }
}

/// 成员凭证：成员入房时自己生成并告知房主，房主只回给持凭证的那一台。掉线重连凭它取回原身份。
/// 它区分的是「同一台电脑回来了」，不防窃听——同一网段上的恶意设备不在 v1 的防护范围内。
public struct MatchRoomResumeToken: Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }
}

// MARK: - 共同时间表

/// 房间共用的三个阶段。顺序固定：Auto → Transition → Teleop。
public enum MatchRoomPhase: UInt8, Sendable, Hashable, CaseIterable {
    case auto = 0
    case transition = 1
    case teleop = 2

    /// 线上的授权位。
    public var wireBit: UInt8 { UInt8(1) << rawValue }
}

/// 全房间共用的比赛时间表。每个阶段 1–999 秒，默认 Auto 15 / Transition 3 / Teleop 135。
public struct MatchRoomSchedule: Sendable, Hashable {
    public static let allowedSeconds = 1...999

    public var autoSeconds: Int
    public var transitionSeconds: Int
    public var teleopSeconds: Int

    public init(autoSeconds: Int = 15, transitionSeconds: Int = 3, teleopSeconds: Int = 135) {
        self.autoSeconds = autoSeconds
        self.transitionSeconds = transitionSeconds
        self.teleopSeconds = teleopSeconds
    }

    public var isValid: Bool {
        Self.allowedSeconds.contains(autoSeconds) && Self.allowedSeconds.contains(transitionSeconds)
            && Self.allowedSeconds.contains(teleopSeconds)
    }

    public var totalSeconds: Int { autoSeconds + transitionSeconds + teleopSeconds }

    public func seconds(of phase: MatchRoomPhase) -> Int {
        switch phase {
        case .auto: return autoSeconds
        case .transition: return transitionSeconds
        case .teleop: return teleopSeconds
        }
    }

    public mutating func set(_ seconds: Int, for phase: MatchRoomPhase) {
        switch phase {
        case .auto: autoSeconds = seconds
        case .transition: transitionSeconds = seconds
        case .teleop: teleopSeconds = seconds
        }
    }

    /// 开赛后 elapsed 秒所处的阶段；尚未开始或已经结束返回 nil。
    public func phase(at elapsed: TimeInterval) -> MatchRoomPhase? {
        guard isValid, elapsed >= 0 else { return nil }
        if elapsed < TimeInterval(autoSeconds) { return .auto }
        if elapsed < TimeInterval(autoSeconds + transitionSeconds) { return .transition }
        if elapsed < TimeInterval(totalSeconds) { return .teleop }
        return nil
    }
}

// MARK: - 文本

public enum MatchRoomText {
    /// 显示名的 UTF-8 字节上限。
    public static let maxNameBytes = 32

    /// 合法显示名：非空、UTF-8 不超过 32 字节、首尾没有空白、不含控制字符与换行。
    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxNameBytes else { return false }
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return false
            default: break
            }
        }
        let whitespace = CharacterSet.whitespacesAndNewlines
        if let first = name.unicodeScalars.first, whitespace.contains(first) { return false }
        if let last = name.unicodeScalars.last, whitespace.contains(last) { return false }
        return true
    }

    /// 严格 UTF-8：解码后再编码必须逐字节一致（非法序列会被替换成 U+FFFD，因此不相等）。
    static func decodeName(_ raw: [UInt8]) -> String? {
        let text = String(decoding: raw, as: UTF8.self)
        guard Array(text.utf8) == raw else { return nil }
        return text
    }
}

// MARK: - 房间状态（房主权威，成员只读）

public struct MatchRoomParticipant: Sendable, Hashable {
    public let id: MatchRoomMemberID
    public let name: String
    public let station: AllianceStation

    public init(id: MatchRoomMemberID, name: String, station: AllianceStation) {
        self.id = id
        self.name = name
        self.station = station
    }
}

public enum MatchRoomMatchEndReason: UInt8, Sendable, Hashable, CaseIterable {
    /// 时间表走完。
    case completed = 0
    /// 房主中止。
    case abortedByHost = 1
}

/// 一局比赛：局次号、统一开赛时刻与开赛时冻结的 Ready 成员快照。
/// 参赛名单开赛后只会因成员失联或重连而缩小，永远不会补入。
public struct MatchRoomMatch: Sendable, Hashable {
    public let id: MatchRoomMatchID
    /// 统一开赛时刻，房主单调时钟的毫秒数，与事件头里的 hostNowMs 同一时间基。
    public let startAtMs: UInt64
    public var participants: [MatchRoomParticipant]

    public init(id: MatchRoomMatchID, startAtMs: UInt64, participants: [MatchRoomParticipant]) {
        self.id = id
        self.startAtMs = startAtMs
        self.participants = participants
    }

    /// 结构合法性：局次号从 1 起；参赛名单 1–6 人、成员标识互不重复、按升序、站位互不重复、房主在列。
    /// 房主必须 Ready 才能开赛，所以任何一局都有房主——没有房主的开赛帧不成立。
    public var isValid: Bool {
        guard id.rawValue >= 1, (1...MatchRoomProtocol.maxMembers).contains(participants.count) else { return false }
        guard participants.first?.id == .host else { return false }
        let ids = participants.map(\.id)
        guard ids == ids.sorted(), Set(ids).count == ids.count else { return false }
        // 站位互不重复。快照里还能靠成员名单交叉核对，单独一帧开赛帧只能靠这条。
        let stations = participants.map(\.station)
        guard Set(stations).count == stations.count else { return false }
        return participants.allSatisfy { MatchRoomText.isValidName($0.name) }
    }
}

/// 大厅 → 已下发同步开赛（等待统一时刻）→ 进行中 → 已结束 → 回到大厅。
public enum MatchRoomRoomState: Sendable, Hashable {
    case lobby
    case armed(MatchRoomMatch)
    case running(MatchRoomMatch)
    case finished(MatchRoomMatch, endReason: MatchRoomMatchEndReason)

    public var isLobby: Bool {
        if case .lobby = self { return true }
        return false
    }

    public var match: MatchRoomMatch? {
        switch self {
        case .lobby: return nil
        case .armed(let match), .running(let match): return match
        case .finished(let match, _): return match
        }
    }
}

public struct MatchRoomMemberInfo: Sendable, Hashable {
    public let id: MatchRoomMemberID
    public var name: String
    public var station: AllianceStation
    public var isHost: Bool
    public var isReady: Bool
    /// 房主授予的时长编辑授权。房主不需要授权，三个阶段都能改。
    public var editGrants: Set<MatchRoomPhase>
    /// false = 房主判定该成员失联，但身份仍保留一段时间的等待重连。
    public var isConnected: Bool

    public init(id: MatchRoomMemberID, name: String, station: AllianceStation, isHost: Bool, isReady: Bool,
                editGrants: Set<MatchRoomPhase> = [], isConnected: Bool = true) {
        self.id = id
        self.name = name
        self.station = station
        self.isHost = isHost
        self.isReady = isReady
        self.editGrants = editGrants
        self.isConnected = isConnected
    }
}

/// 房主权威状态快照。房主在每次状态变化后广播，并按心跳周期重发；成员只读。
public struct MatchRoomSnapshot: Sendable, Hashable {
    public var roomCode: MatchRoomCode
    public var state: MatchRoomRoomState
    public var schedule: MatchRoomSchedule
    /// 按成员标识升序，含失联但身份仍保留的成员。
    public var members: [MatchRoomMemberInfo]

    public init(roomCode: MatchRoomCode, state: MatchRoomRoomState, schedule: MatchRoomSchedule,
                members: [MatchRoomMemberInfo]) {
        self.roomCode = roomCode
        self.state = state
        self.schedule = schedule
        self.members = members
    }

    /// 语义一致性：解码通过只说明每个字段各自合法，这里核对字段之间不能自相矛盾。
    /// 不一致的快照代表「房间状态无法确认」，成员端按安全事件处理，不拿它当真。
    public var isValid: Bool {
        guard schedule.isValid, (1...MatchRoomProtocol.maxMembers).contains(members.count) else { return false }
        guard members.first?.id == .host, members.first?.isHost == true,
              members.dropFirst().allSatisfy({ !$0.isHost }) else { return false }
        guard members == members.sorted(by: { $0.id < $1.id }) else { return false }
        var ids: Set<MatchRoomMemberID> = []
        var stations: Set<AllianceStation> = []
        for member in members {
            guard MatchRoomText.isValidName(member.name), ids.insert(member.id).inserted,
                  stations.insert(member.station).inserted, member.isConnected || !member.isReady else { return false }
        }
        guard let match = state.match else { return state.isLobby }
        guard match.isValid else { return false }
        for participant in match.participants {
            guard let member = members.first(where: { $0.id == participant.id }), member.isConnected,
                  member.name == participant.name, member.station == participant.station else { return false }
        }
        return true
    }
}

// MARK: - 原因码（机器可读；界面文案由上层按语言生成）

public enum MatchRoomRejectReason: UInt8, Sendable, Hashable, CaseIterable {
    /// 只有房主能做的操作。
    case forbidden = 0
    /// 发送者不是本房间的在册（且未失联）成员。
    case notAMember = 1
    /// 房间码不匹配，或那台电脑没有开放房间。
    case roomNotFound = 2
    case roomFull = 3
    case invalidName = 4
    /// 时长不在 1–999 秒。
    case invalidDuration = 5
    /// 非大厅态只读，或没有该阶段的编辑授权。
    case notEditable = 6
    case stationOccupied = 7
    case unknownMember = 8
    /// Ready 只能在大厅切换。
    case notInLobby = 9
    /// 房主未 Ready，或房间不在大厅。
    case startNotAllowed = 10
    /// 没有可中止的局次，或上一局还没收尾。
    case noActiveMatch = 11
    case alreadyHosting = 12
    /// 房主端当前没有开放房间。
    case notHosting = 13
    /// 凭证不属于任何保留中的成员。
    case unknownResumeToken = 14
    /// 字段不合法，房间权威处理之前就被挡下。
    case invalidRequest = 15
}

public enum MatchRoomCloseReason: UInt8, Sendable, Hashable, CaseIterable {
    case closedByHost = 0
}

// MARK: - 命令（客户端 → 房主）

/// 成员或房主本地提交给房主权威的命令。房主与成员共用这一套词汇，
/// 「谁能做」由房主按发送者身份裁决，不靠命令里的任何字段。
public enum MatchRoomCommand: Sendable, Hashable {
    /// 心跳没有请求号，固定为 0。
    public static let heartbeatRequestID: UInt32 = 0

    case createRoom(requestID: UInt32, hostName: String)
    case joinRoom(requestID: UInt32, roomCode: MatchRoomCode, name: String, resumeToken: MatchRoomResumeToken)
    case rejoinRoom(requestID: UInt32, roomCode: MatchRoomCode, resumeToken: MatchRoomResumeToken)
    case leaveRoom(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)
    case setReady(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32, ready: Bool)
    case assignStation(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32,
                       target: MatchRoomMemberID, station: AllianceStation)
    case setEditGrant(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32,
                      target: MatchRoomMemberID, phase: MatchRoomPhase, allowed: Bool)
    case setDuration(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32,
                     phase: MatchRoomPhase, seconds: Int)
    case startMatch(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)
    case abortMatch(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)
    case returnToLobby(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)
    case closeRoom(roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)
    case heartbeat(roomID: MatchRoomID, memberID: MatchRoomMemberID)

    /// 只有房主端自己可以提交；成员经网络发来一律拒绝。
    public var isHostOnly: Bool {
        switch self {
        case .createRoom, .assignStation, .setEditGrant, .startMatch, .abortMatch, .returnToLobby, .closeRoom:
            return true
        case .joinRoom, .rejoinRoom, .leaveRoom, .setReady, .setDuration, .heartbeat:
            return false
        }
    }

    /// 已入房命令的信封（房间、发送者、请求号）。建房 / 入房 / 重连 / 心跳没有完整信封。
    public var envelope: (roomID: MatchRoomID, memberID: MatchRoomMemberID, requestID: UInt32)? {
        switch self {
        case .createRoom, .joinRoom, .rejoinRoom, .heartbeat:
            return nil
        case .leaveRoom(let roomID, let memberID, let requestID),
             .setReady(let roomID, let memberID, let requestID, _),
             .startMatch(let roomID, let memberID, let requestID),
             .abortMatch(let roomID, let memberID, let requestID),
             .returnToLobby(let roomID, let memberID, let requestID),
             .closeRoom(let roomID, let memberID, let requestID):
            return (roomID, memberID, requestID)
        case .assignStation(let roomID, let memberID, let requestID, _, _),
             .setEditGrant(let roomID, let memberID, let requestID, _, _, _),
             .setDuration(let roomID, let memberID, let requestID, _, _):
            return (roomID, memberID, requestID)
        }
    }

    public var requestID: UInt32? {
        switch self {
        case .heartbeat: return nil
        case .createRoom(let requestID, _), .joinRoom(let requestID, _, _, _), .rejoinRoom(let requestID, _, _):
            return requestID
        default: return envelope?.requestID
        }
    }

    /// 字段合法性：编解码与房主权威共用同一份判定。nil = 字段本身没有问题。
    /// 「有没有权限」「现在是什么房间状态」不在这里判，那是房主权威裁决的事。
    public var wellFormedIssue: MatchRoomRejectReason? {
        if let (roomID, memberID, requestID) = envelope {
            guard roomID.rawValue != 0, memberID.rawValue != 0, requestID != Self.heartbeatRequestID else {
                return .invalidRequest
            }
        }
        switch self {
        case .createRoom(let requestID, let hostName):
            guard requestID != Self.heartbeatRequestID else { return .invalidRequest }
            guard MatchRoomText.isValidName(hostName) else { return .invalidName }
        case .joinRoom(let requestID, _, let name, let token):
            guard requestID != Self.heartbeatRequestID, token.rawValue != 0 else { return .invalidRequest }
            guard MatchRoomText.isValidName(name) else { return .invalidName }
        case .rejoinRoom(let requestID, _, let token):
            guard requestID != Self.heartbeatRequestID, token.rawValue != 0 else { return .invalidRequest }
        case .heartbeat(let room, let memberID):
            guard room.rawValue != 0, memberID.rawValue != 0 else { return .invalidRequest }
        case .setDuration(_, _, _, _, let seconds):
            guard MatchRoomSchedule.allowedSeconds.contains(seconds) else { return .invalidDuration }
        case .assignStation(_, _, _, let target, _):
            guard target.rawValue != 0 else { return .invalidRequest }
        case .setEditGrant(_, _, _, let target, _, _):
            guard target.rawValue != 0 else { return .invalidRequest }
        case .leaveRoom, .setReady, .startMatch, .abortMatch, .returnToLobby, .closeRoom:
            break
        }
        return nil
    }
}

extension MatchRoomCommand {
    /// 请求号的下一个值：数到 UInt32.max 之后回绕，并跳过 0——0 固定属于心跳。
    /// 房主与成员端的请求号计数都走这一条规则：每发出一条带请求号的命令推进一次。
    public static func nextRequestID(after value: UInt32) -> UInt32 {
        let next = value &+ 1
        return next == heartbeatRequestID ? 1 : next
    }
}

// MARK: - 事件（房主 → 成员）

/// 一条房主事件的公共头。每一帧都带全，成员不依赖「上一帧」来解释这一帧。
public struct MatchRoomEventHeader: Sendable, Hashable {
    public var roomID: MatchRoomID
    /// 权威状态版本号：房主每次状态变化 +1。成员只采纳不低于已见版本号的事件，过期帧一律丢弃。
    public var revision: UInt64
    /// 发出这一帧时房主的单调时钟（毫秒）。统一开赛时刻与它同一时间基。
    public var hostNowMs: UInt64
    public var audience: MatchRoomAudience

    public init(roomID: MatchRoomID, revision: UInt64, hostNowMs: UInt64, audience: MatchRoomAudience) {
        self.roomID = roomID
        self.revision = revision
        self.hostNowMs = hostNowMs
        self.audience = audience
    }
}

/// 收件范围。v1 只有两种：回给触发它的那条命令的发送者，或向全房间广播。
public enum MatchRoomAudience: Sendable, Hashable {
    case sender
    case broadcast
}

public enum MatchRoomEvent: Sendable, Hashable {
    /// 入房 / 重连被确认：成员标识、凭证与权威快照。只发给当事人。
    case joined(header: MatchRoomEventHeader, memberID: MatchRoomMemberID, resumeToken: MatchRoomResumeToken,
                requestID: UInt32, snapshot: MatchRoomSnapshot)
    case snapshot(header: MatchRoomEventHeader, value: MatchRoomSnapshot)
    /// 命令被拒。memberID 是房主认定的发送者身份——各成员的请求号各自计数、会互相撞号，
    /// 成员端靠它筛掉「不是回给我的」拒绝；入房 / 重连的发送者还没有身份，为 0。只发给当事人。
    case rejected(header: MatchRoomEventHeader, memberID: MatchRoomMemberID, requestID: UInt32,
                  reason: MatchRoomRejectReason)
    /// 同步开赛：局次号、冻结的参赛名单、共同时间表与统一开赛时刻。
    case matchStarted(header: MatchRoomEventHeader, match: MatchRoomMatch, schedule: MatchRoomSchedule)
    case matchEnded(header: MatchRoomEventHeader, matchID: MatchRoomMatchID, reason: MatchRoomMatchEndReason)
    /// 房间关闭。收到即要求本机立即失能并中止本轮。
    case roomClosed(header: MatchRoomEventHeader, reason: MatchRoomCloseReason)

    public var header: MatchRoomEventHeader {
        switch self {
        case .joined(let header, _, _, _, _): return header
        case .snapshot(let header, _): return header
        case .rejected(let header, _, _, _): return header
        case .matchStarted(let header, _, _): return header
        case .matchEnded(let header, _, _): return header
        case .roomClosed(let header, _): return header
        }
    }
}

/// 线上传输的一条消息：成员 → 房主是命令，房主 → 成员是事件。
public enum MatchRoomMessage: Sendable, Hashable {
    case command(MatchRoomCommand)
    case event(MatchRoomEvent)

    public var isWellFormed: Bool {
        switch self {
        case .command(let command): return command.wellFormedIssue == nil
        case .event(let event): return event.isWellFormed
        }
    }
}

extension MatchRoomEvent {
    /// 语义合法性：字段各自合法之外，带快照 / 带局次的事件还必须自洽。
    public var isWellFormed: Bool {
        let hasRoom = header.roomID.rawValue != 0
        switch self {
        case .joined(_, let memberID, let token, let requestID, let snapshot):
            // 确认认下的成员必须在随附的权威快照里，不是房主，而且在线：
            // 房主不会为一个自己名单里没有的身份背书，这样的确认不是它发的。
            return hasRoom && memberID.rawValue != 0 && token.rawValue != 0
                && requestID != MatchRoomCommand.heartbeatRequestID && snapshot.isValid
                && snapshot.members.contains { $0.id == memberID && !$0.isHost && $0.isConnected }
        case .snapshot(_, let value):
            return hasRoom && value.isValid
        // 「房主未开放房间」的拒绝帧没有房间可标识，roomID 允许为 0。
        case .rejected(_, _, let requestID, _):
            return requestID != MatchRoomCommand.heartbeatRequestID
        case .matchStarted(_, let match, let schedule):
            return hasRoom && match.isValid && schedule.isValid
        case .matchEnded(_, let matchID, _):
            return hasRoom && matchID.rawValue >= 1
        case .roomClosed:
            return hasRoom
        }
    }
}
