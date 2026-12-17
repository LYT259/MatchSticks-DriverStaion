import Foundation

// MARK: - 联机练习房间：时钟、时间参数、输出与安全事件（ADR-0017 §4、§5）

/// 房间状态机的唯一时间来源：单调、只增不减、同一进程内可比。
/// 测试注入手动时钟逐步推进，不依赖真实等待；生产用 MatchRoomSystemClock。
public protocol MatchRoomClock: Sendable {
    func now() -> TimeInterval
}

public struct MatchRoomSystemClock: MatchRoomClock {
    public init() {}

    public func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}

/// 房间的时间参数。下面的默认值是暂定值，没有经过真实网络实测，属于 ADR-0017 的待确认项；
/// 全部可以注入，状态机里不写死任何一处。
public struct MatchRoomTimings: Sendable, Hashable {
    /// 成员心跳周期，也是房主广播权威快照的周期。
    public var heartbeatInterval: TimeInterval
    /// 开赛倒计时内房主重发快照的周期：丢一帧不该让谁错过开赛。
    public var armingInterval: TimeInterval
    /// 房主多久收不到成员报文判它失联。
    public var memberTimeout: TimeInterval
    /// 成员多久收不到房主报文判房主失联。
    public var hostTimeout: TimeInterval
    /// 房主失联后成员继续留在房间里等待的上限，超过即认定房间已经结束。
    /// 到点优先于还挂着的重连请求：不留到「发出时刻 + joinTimeout」，逾期到达的回复也不采纳。
    public var roomLostTimeout: TimeInterval
    /// 失联成员的身份（标识、站位、时长编辑授权）保留多久。
    public var reservationRetention: TimeInterval
    /// 同步开赛提前量：房主下发开赛到统一开赛时刻之间留给各成员准备的时间。
    public var startLead: TimeInterval
    /// 错过多久算「错过开赛」：帧迟到或本机卡顿，超过这个容差就不补入已经开始的局次。
    public var startTolerance: TimeInterval
    /// 入房 / 重连发出后等房主确认的上限。
    public var joinTimeout: TimeInterval

    public init(heartbeatInterval: TimeInterval = 1, armingInterval: TimeInterval = 0.2,
                memberTimeout: TimeInterval = 5, hostTimeout: TimeInterval = 5,
                roomLostTimeout: TimeInterval = 30, reservationRetention: TimeInterval = 120,
                startLead: TimeInterval = 5, startTolerance: TimeInterval = 0.5, joinTimeout: TimeInterval = 5) {
        self.heartbeatInterval = heartbeatInterval
        self.armingInterval = armingInterval
        self.memberTimeout = memberTimeout
        self.hostTimeout = hostTimeout
        self.roomLostTimeout = roomLostTimeout
        self.reservationRetention = reservationRetention
        self.startLead = startLead
        self.startTolerance = startTolerance
        self.joinTimeout = joinTimeout
    }

    /// 参数之间必须自洽：超时要长于心跳周期，等待上限要长于超时，提前量要在成员端接受的范围内。
    public var isValid: Bool {
        guard heartbeatInterval.isFinite, heartbeatInterval > 0 else { return false }
        guard armingInterval.isFinite, armingInterval > 0, armingInterval <= heartbeatInterval else { return false }
        guard joinTimeout.isFinite, joinTimeout > heartbeatInterval else { return false }
        guard memberTimeout.isFinite, memberTimeout > heartbeatInterval else { return false }
        guard hostTimeout.isFinite, hostTimeout > heartbeatInterval else { return false }
        guard roomLostTimeout.isFinite, roomLostTimeout > hostTimeout else { return false }
        guard reservationRetention.isFinite, reservationRetention > memberTimeout else { return false }
        guard startLead.isFinite, startTolerance.isFinite, startTolerance > 0, startTolerance < startLead else { return false }
        // 在 Double 里比，不先转成整数：先转 Int64 的话，大到离谱的有限值会溢出，进程直接崩溃。
        // 房主下发开赛时刻用的是毫秒截断值，这里按同样的截断判范围。
        let leadMs = (startLead * 1000).rounded(.towardZero)
        return leadMs >= Double(MatchRoomProtocol.acceptedLeadMs.lowerBound)
            && leadMs <= Double(MatchRoomProtocol.acceptedLeadMs.upperBound)
    }
}

// MARK: - 输出

/// 房间要求本机立即失能并中止本轮联机练习的原因。不等待房主确认，恢复后也不会自动使能。
public enum MatchRoomSafetyReason: Sendable, Hashable {
    /// 房主失联（心跳超时），房间状态无法确认。
    case hostLost
    /// 房主关闭了房间。
    case roomClosed
    /// 房主已把本机移出在册成员或本局参赛名单：本机不再被房主确认。
    case droppedByHost
    /// 房主发来的权威快照自相矛盾，房间状态无法确认。
    case inconsistentHostState
    /// 本机在比赛中途主动离房。
    case leftRoom
}

public enum MatchRoomJoinFailure: Sendable, Hashable {
    /// 等不到任何房主回应。
    case noResponse
    case rejected(MatchRoomRejectReason)
    /// 房主确认入房时发来的权威快照自相矛盾，不能当作房间状态。
    case inconsistentHost
}

public enum MatchRoomEndReason: Sendable, Hashable {
    case closedByHost
    case hostLost
    case left
    /// 重连时原身份已经不在房主那里（超过保留时间，或房主重开了房间）。
    case reservationLost
    case inconsistentHostState
}

/// 本机状态变化通知，给界面与日志用。
public enum MatchRoomLocalEvent: Sendable, Hashable {
    /// 已接受同步开赛，等待统一开赛时刻。
    case matchArmed(MatchRoomMatchID, startIn: TimeInterval)
    case matchStarted(MatchRoomMatchID)
    case phaseChanged(MatchRoomMatchID, MatchRoomPhase)
    /// 本机错过了统一开赛时刻（开赛帧迟到，或本机卡顿后醒来）：本局不参加，不补入。
    case startMissed(MatchRoomMatchID)
    /// 本局结束。收到它的本机必须让房间练习输出回到失能。
    case matchEnded(MatchRoomMatchID, MatchRoomMatchEndReason)
    /// 本机提交的命令被房主拒绝。
    case rejected(MatchRoomRejectReason)
    case joined(MatchRoomMemberID)
    /// 以原身份重新接上（掉线恢复，或错过开赛后退出本局）：保持未 Ready，不补入进行中的局次。
    case reattached
    case joinFailed(MatchRoomJoinFailure)
    case hostLost
    case roomEnded(MatchRoomEndReason)
    /// 收到无法解码的报文，已丢弃；它不算房主存活的证据。
    case frameRejected(MatchRoomDecodeError)
}

/// 状态机每一步吐出的东西，按发生顺序排列。
public enum MatchRoomOutput: Sendable, Hashable {
    /// 交给传输层发出的一条消息。
    case transmit(MatchRoomMessage)
    /// 安全事件：要求本机立即失能并中止本轮联机练习。本机不在任何局次里时 matchID 为 nil。
    case disableAndAbort(MatchRoomSafetyReason, matchID: MatchRoomMatchID?)
    case local(MatchRoomLocalEvent)
}
