import Foundation

// MARK: - 成员端本地视图与状态机（ADR-0017 §3、§5）
//
// 成员端只做三件事：把本地操作发给房主、采纳房主的权威快照、按本机单调时钟跟随共同时间表。
// 房间里没有「我以为」的状态——Ready、站位、授权、时间表全部以房主快照为准。
//
// 失联一律往失能方向走：房主失联、房间关闭、被房主移出，都向外输出
// MatchRoomOutput.disableAndAbort（要求本机立即失能并中止本轮联机练习），不等待房主确认。
// 恢复之后保持未 Ready，不补入进行中的局次，也不会发出任何使能信号——房间协议根本没有这种输出。
// 房主失联后留在房间里的等待有总期限（roomLostTimeout）：到点认定房间结束，不再重连，也不采纳之后才到的房主报文。

public enum MatchRoomClientStage: Sendable, Hashable {
    /// 不在任何房间里。
    case entry
    /// 已发出入房请求，等房主确认。
    case joining
    /// 已凭原身份发出重连，等房主确认。
    case rejoining
    /// 在房间里，房主可达（大厅 / 等待开赛 / 参赛中 / 观战 / 上一局已结束）。
    case inRoom
    /// 房主失联：已经要求本机失能并中止，仍留在房间里等房主回来，最多等到房间丢失总期限。
    case hostLost
}

/// 本机正在参与的局次：按本机单调时钟跟随共同时间表。
public struct MatchRoomLocalMatch: Sendable, Hashable {
    public let id: MatchRoomMatchID
    public let schedule: MatchRoomSchedule
    /// 统一开赛时刻换算到本机单调时钟。
    public let startAt: TimeInterval
    public let participants: [MatchRoomParticipant]
    /// nil = 还没到统一开赛时刻。
    public internal(set) var phase: MatchRoomPhase?

    public var endAt: TimeInterval { startAt + TimeInterval(schedule.totalSeconds) }
}

public struct MatchRoomClient: Sendable {
    public init(random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings()) {
        precondition(timings.isValid, "MatchRoomTimings 参数之间不自洽（超时须长于心跳周期等）")
        self.random = random
        self.clock = clock
        self.timings = timings
    }

    private struct Pending {
        let requestID: UInt32
        let sentAt: TimeInterval
        let isRejoin: Bool
    }

    private enum PendingFailure {
        case noResponse
        case rejected(MatchRoomRejectReason)
        case inconsistentHost
    }

    // MARK: 只读视图

    public private(set) var stage: MatchRoomClientStage = .entry
    public private(set) var roomID: MatchRoomID?
    public private(set) var roomCode: MatchRoomCode?
    public private(set) var memberID: MatchRoomMemberID?
    /// 已采纳的最高权威状态版本号。
    public private(set) var revision: UInt64?
    /// 最近一次采纳的房主权威快照。
    public private(set) var snapshot: MatchRoomSnapshot?
    /// 本机参与中的局次。不在任何局次里（大厅、观战、失联）为 nil。
    public private(set) var match: MatchRoomLocalMatch?

    public var isInRoom: Bool { stage == .inRoom || stage == .hostLost }
    public var roomState: MatchRoomRoomState? { snapshot?.state }
    public var localMember: MatchRoomMemberInfo? {
        guard let memberID else { return nil }
        return snapshot?.members.first { $0.id == memberID }
    }
    public var isReady: Bool { localMember?.isReady ?? false }
    public var isParticipating: Bool { match != nil }
    public var currentPhase: MatchRoomPhase? { match?.phase }

    /// 成员端只能改房主授权过的阶段，而且只在大厅里。
    public func canEdit(_ phase: MatchRoomPhase) -> Bool {
        guard stage == .inRoom, roomState?.isLobby == true else { return false }
        return localMember?.editGrants.contains(phase) ?? false
    }

    private var resumeToken: MatchRoomResumeToken?
    private var pending: Pending?
    /// 已发出、还没被拒绝的请求号。只留最近几个，用来把房主的拒绝对应回本机的命令。
    private var outstanding: [UInt32] = []
    private var nextRequestValue: UInt32 = 1
    private var lastHostFrameAt: TimeInterval = 0
    private var hostLostSince: TimeInterval = 0
    private var lastHeartbeatAt: TimeInterval?
    /// 处理过的最高局次号：采纳过的、作废过的都算。只认权威快照与已采纳的开赛帧。
    private var latestMatchID: MatchRoomMatchID?
    /// 房主时钟偏移样本的滑动窗口；当前的估计是它给出的最小值。
    private var clockWindow = MatchRoomClockWindow()
    private let random: MatchRoomRandomSource
    private let clock: any MatchRoomClock
    public let timings: MatchRoomTimings

    /// 房主时钟偏移样本的观察窗口（秒）。
    private static let clockFilterWindow: TimeInterval = 5

    // MARK: 本地操作

    /// 凭六位房间码入房。房间码原样发送，前导零不会被改写。
    @discardableResult
    public mutating func join(code: MatchRoomCode, name: String, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        guard stage == .entry else { return [] }
        guard MatchRoomText.isValidName(name) else { return [.local(.joinFailed(.rejected(.invalidName)))] }
        let token = random.resumeToken()
        let requestID = nextRequestID()
        roomCode = code
        resumeToken = token
        pending = Pending(requestID: requestID, sentAt: now, isRejoin: false)
        stage = .joining
        return [.transmit(.command(.joinRoom(requestID: requestID, roomCode: code, name: name, resumeToken: token)))]
    }

    /// 主动离房。在任何阶段都可以离；正在参赛时先要求本机失能。
    @discardableResult
    public mutating func leave() -> [MatchRoomOutput] {
        switch stage {
        case .entry:
            return []
        case .joining, .rejoining:
            reset()
            return [.local(.roomEnded(.left))]
        case .inRoom, .hostLost:
            break
        }
        var outputs: [MatchRoomOutput] = []
        if let current = match {
            outputs.append(.disableAndAbort(.leftRoom, matchID: current.id))
        }
        if stage == .inRoom, let roomID, let memberID {
            outputs.append(.transmit(.command(.leaveRoom(roomID: roomID, memberID: memberID,
                                                     requestID: nextRequestID()))))
        }
        reset()
        outputs.append(.local(.roomEnded(.left)))
        return outputs
    }

    /// 切换本机 Ready。房主裁决（只在大厅里有效），结果以之后的权威快照为准。
    @discardableResult
    public mutating func setReady(_ ready: Bool) -> [MatchRoomOutput] {
        guard stage == .inRoom, let roomID, let memberID else { return [] }
        return dispatch(.setReady(roomID: roomID, memberID: memberID, requestID: nextRequestID(), ready: ready))
    }

    /// 修改共同时间表里某个阶段的时长（1–999 秒）。有没有授权由房主裁决。
    @discardableResult
    public mutating func setDuration(_ seconds: Int, for phase: MatchRoomPhase) -> [MatchRoomOutput] {
        guard stage == .inRoom, let roomID, let memberID else { return [] }
        return dispatch(.setDuration(roomID: roomID, memberID: memberID, requestID: nextRequestID(),
                                     phase: phase, seconds: seconds))
    }

    /// 房主才是权威：这里只拦字段不合法的命令，其余一律发给房主裁决，等它的快照或拒绝。
    private mutating func dispatch(_ command: MatchRoomCommand) -> [MatchRoomOutput] {
        if let issue = command.wellFormedIssue { return [.local(.rejected(issue))] }
        if let requestID = command.requestID {
            outstanding.append(requestID)
            if outstanding.count > 8 { outstanding.removeFirst() }
        }
        return [.transmit(.command(command))]
    }

    // MARK: 接收房主报文

    /// 传输层解码成功后把消息交给成员端。
    /// 成员端不执行任何命令——哪怕有人把「开赛」当命令直接发给它，也不产生任何效果。
    public mutating func receive(_ message: MatchRoomMessage, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        switch message {
        case .command:
            return []
        case .event(let event):
            return handle(event, at: now)
        }
    }

    /// 解码并处理一段外部字节。无法解码的报文丢弃并上报，它不算房主存活的证据。
    @discardableResult
    public mutating func receive(_ data: Data, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        switch MatchRoomFrame.decode(data) {
        case .success(let message): return receive(message, at: now)
        case .failure(let error): return [.local(.frameRejected(error))]
        }
    }

    private mutating func handle(_ event: MatchRoomEvent, at now: TimeInterval) -> [MatchRoomOutput] {
        switch stage {
        case .entry:
            return []
        case .joining:
            return handleWhilePending(event, at: now)
        case .rejoining:
            // #317：总期限优先于一切房主报文。重连的回复逾期才到，房间在到点那一刻就已经结束了，不能凭它接回去。
            guard !roomLostDeadlinePassed(at: now) else { return endRoomForLostHost() }
            return handleWhilePending(event, at: now)
        case .inRoom:
            return handleInRoom(event, at: now)
        case .hostLost:
            // #317：到点之后才到的房主报文（快照、关房、拒绝）同样不理：不凭它重连，也不改写结束的原因。
            guard !roomLostDeadlinePassed(at: now) else { return endRoomForLostHost() }
            return handleInRoom(event, at: now)
        }
    }

    private mutating func handleWhilePending(_ event: MatchRoomEvent, at now: TimeInterval) -> [MatchRoomOutput] {
        guard let pending else { return [] }
        switch event {
        // 确认必须回显本机自己生成的凭证：各成员的请求号各自计数、会撞号，光凭请求号，
        // 一个成员会把别人的入房确认（连同别人的身份与凭证）当成自己的。
        case .joined(let header, let member, let token, let requestID, let value)
        where requestID == pending.requestID && token == resumeToken:
            // 随附的权威快照必须是本机要进的那个房间。房间码对不上，对端就不是自己要找的房主：
            // 不能拿它的快照当房间状态，更不能按它给的成员号行事。
            guard value.isValid, value.roomCode == roomCode else { return abandonPending(.inconsistentHost) }
            // 重连的确认必须还是原来那个房间。房间码相同、房间标识却变了，就是另一间房（房主重开，或别的房主撞码）：
            // 本机原来的成员号在那间房里未必是同一台机器，不能凭它接着行事。初次入房还没有房间标识可比。
            guard !pending.isRejoin || header.roomID == roomID else { return abandonPending(.inconsistentHost) }
            roomID = header.roomID
            memberID = member
            resumeToken = token
            revision = header.revision
            snapshot = value
            stage = .inRoom
            lastHostFrameAt = now
            lastHeartbeatAt = nil
            self.pending = nil
            adoptClock(header, at: now)
            return [.local(pending.isRejoin ? .reattached : .joined(member))]
        // 入房 / 重连的发送者还没有身份：回给它的拒绝不带成员号，带成员号的是回给在册成员的。
        case .rejected(_, let memberID, let requestID, let reason) where requestID == pending.requestID:
            guard memberID.rawValue == 0 else { return [] }
            return abandonPending(.rejected(reason))
        case .roomClosed where !pending.isRejoin:
            return abandonPending(.rejected(.roomNotFound))
        // #455：重连途中房主关了房。本房间的关房帧就是权威的结束，不必等重连被拒才走；
        // 与房间里、失联等待中收到它时同样收尾：交一次关房停机，按 closedByHost 结束。
        // 只认本房间、不低于已采纳版本号的帧（与房间里同一道门禁）；总期限已过的不走这里，上面已经按房间丢失结束了（#317）。
        case .roomClosed where event.header.roomID == roomID && event.header.revision >= (revision ?? 0):
            return endRoom(.closedByHost, safety: .roomClosed)
        default:
            return []
        }
    }

    private mutating func handleInRoom(_ event: MatchRoomEvent, at now: TimeInterval) -> [MatchRoomOutput] {
        let header = event.header
        // 同一场地可以同时有多个房间：不是本房间的广播一律不理。
        guard header.roomID == roomID else { return [] }
        // 任何本房间的合法报文都证明房主还活着，哪怕它的版本号已经过期。
        lastHostFrameAt = now
        // 时钟估计则只采信被采纳的帧（见 adoptClock）：被丢弃的帧碰不得它。

        switch event {
        case .joined:
            return []
        case .rejected(_, let memberID, let requestID, let reason):
            // 只认房主明确回给本机身份的拒绝：别的成员的请求号可能与本机还在等的那条相同。
            guard memberID == self.memberID, let index = outstanding.firstIndex(of: requestID) else { return [] }
            outstanding.remove(at: index)
            // 回给在册成员的拒绝不看版本号：哪怕晚于更新的快照到达，它回答的那条请求仍然在等结果。
            if header.revision >= (revision ?? 0) { adoptClock(header, at: now) }
            return [.local(.rejected(reason))]
        default:
            break
        }
        // 过期、乱序、重放的帧：版本号低于已见的一律丢弃。
        // 版本号只在事件真的被采纳时才前进——被忽略的帧不能把版本号抬高，
        // 否则一帧伪造的高版本号会让成员此后把房主的真帧全当成过期帧。
        guard header.revision >= (revision ?? 0) else { return [] }

        switch event {
        case .snapshot(_, let value):
            guard value.isValid else { return endRoom(.inconsistentHostState, safety: .inconsistentHostState) }
            adoptClock(header, at: now)
            let unseen = latestMatchID
            snapshot = value
            revision = header.revision
            if stage == .hostLost { return beginRejoin(at: now) }
            guard localMember?.isConnected == true else {
                // 房主已把本机标成失联：本局不再被房主确认——立即失能并中止，再凭原身份接回。
                var outputs: [MatchRoomOutput] = []
                if let current = match {
                    outputs.append(.disableAndAbort(.droppedByHost, matchID: current.id))
                    match = nil
                }
                return outputs + beginRejoin(at: now)
            }
            // 本机还在跟随的那一局必须和这份权威状态对得上：对不上就先收尾，再谈别的。
            let aligned = alignMatch(with: value.state)
            // 房主把本机列在某一局里，而本机还没采纳过这一局的开始。开赛帧丢了也没关系：
            // 权威快照带着同一局的全部信息——还在等待开赛就照常开始，开赛时刻已经过了就作废。
            // 不这样处理，本机会一直不参赛，而房主仍把它当作参赛者。
            // 只有仍在进行的局次（等待开赛 / 比赛中）可以这样补。已结束那一局的名单里也可能有本机：
            // 那不是「还没开始」，本机既不能被它武装起来，也不算错过开赛——无从作废，更不必为此重连。
            var ongoing: MatchRoomMatch?
            if case .armed(let listed) = value.state { ongoing = listed }
            if case .running(let listed) = value.state { ongoing = listed }
            if let listed = ongoing, listed.participants.contains(where: { $0.id == memberID }),
               listed.id.rawValue > (unseen?.rawValue ?? 0) {
                return aligned + arm(listed, schedule: value.schedule, header: header, at: now)
            }
            if let matchID = value.state.match?.id { noteLatest(matchID) }
            return aligned

        case .matchStarted(_, let started, let schedule):
            // 房间状态必须还是大厅（这一局是全新的一局），或已经是这一局的「等待开赛」（快照先到）。
            switch snapshot?.state {
            case .lobby:
                break
            case .armed(let known) where known.id == started.id:
                break
            default:
                return []
            }
            return arm(started, schedule: schedule, header: header, at: now)

        case .matchEnded(_, let matchID, let reason):
            // 只对本机正在跟随的那一局生效；别的局次的结束帧一律不理。
            guard let current = match, current.id == matchID else { return [] }
            adoptClock(header, at: now)
            match = nil
            revision = header.revision
            return [.local(.matchEnded(matchID, reason))]

        case .roomClosed:
            return endRoom(.closedByHost, safety: .roomClosed)

        case .joined, .rejected:
            return []
        }
    }

    /// 采纳一局的开始，把统一开赛时刻换算到本机时钟。开赛帧与随后的权威快照走同一套门禁。
    private mutating func arm(_ started: MatchRoomMatch, schedule: MatchRoomSchedule,
                              header: MatchRoomEventHeader, at now: TimeInterval) -> [MatchRoomOutput] {
        // 已经在跟着一局走时，重复或过期的开赛不重新武装、不打断。
        // 只有开赛那一刻在 Ready 快照里的成员才参赛：迟到的、没 Ready 的、失联后回来的名单里都没有它。
        guard match == nil, stage == .inRoom, let memberID,
              started.participants.contains(where: { $0.id == memberID }) else { return [] }
        // 局次号只认权威快照与已采纳的开赛帧：旧的、重放的、作废过的一律不理。
        guard started.id.rawValue > (latestMatchID?.rawValue ?? 0) else { return [] }
        // 统一开赛时刻相对房主此刻已经过去：这一局对本机已经作废，不补入。这一步只看帧里的两个数，
        // 不依赖时钟估计，也就不必先采信这一帧。
        guard started.startAtMs > header.hostNowMs else { return missStart(started.id, at: now) }
        // 距开赛的余量必须在合理范围内：离谱的提前期与「刚下发开赛」的事实对不上，不予采纳。
        // 余量大到放不进 Int64 的帧同属此类——它没过去，不能当作「错过开赛」处理。
        // 先过这一道再采信这一帧的时钟：被丢弃的帧碰不得时钟估计，否则一帧 hostNowMs 离谱的伪造开赛帧
        // 会把估计带偏，让之后真正的开赛被误判成迟到。
        guard let lead = Int64(exactly: started.startAtMs - header.hostNowMs),
              MatchRoomProtocol.acceptedLeadMs.contains(lead) else { return [] }
        // 走到这里这一帧已被采纳（本机照它武装或作废），它的时钟可以采信。
        // 先采信再换算开赛时刻：带着开赛时刻的这一帧，是手里最新的一份样本。
        adoptClock(header, at: now)
        let startAt = TimeInterval(started.startAtMs) / 1000 + (bestClockOffset ?? 0)
        // 换算到本机之后开赛时刻已经过去（时钟估计与房主对不上，或本机卡顿后醒来）：同样不补入。
        // 成员端自己不参赛还不够——要立刻告诉房主把自己移出本局，否则房主仍把它当作参赛者。
        guard startAt > now else { return missStart(started.id, at: now) }
        revision = max(revision ?? 0, header.revision)
        noteLatest(started.id)
        match = MatchRoomLocalMatch(id: started.id, schedule: schedule, startAt: startAt,
                                    participants: started.participants)
        return [.local(.matchArmed(started.id, startIn: startAt - now))]
    }

    /// 把本机还在跟随的那一局与房主的权威状态对齐。结束帧可能丢：快照说这一局已经结束、已经回到大厅、
    /// 名单里已经没有本机、或者房主已经换到别的局次——本机就不能再按自己的时间表跑下去。
    private mutating func alignMatch(with state: MatchRoomRoomState) -> [MatchRoomOutput] {
        guard let current = match else { return [] }
        if let listed = state.match {
            if listed.id < current.id {
                // 房主手里的局次反而比本机的旧：对不上，不理（与结束帧同样的规矩）。
                return []
            }
            if listed.id == current.id {
                if case .finished(_, let reason) = state {
                    // 就是本机跟随的这一局结束了：按房主给的原因收尾。本机曾在这一局里，所以只报结束，不报失能。
                    match = nil
                    return [.local(.matchEnded(current.id, reason))]
                }
                // 房主手里还是这一局（等待开赛 / 比赛中）：名单里还有本机就一致，没有就不再被房主确认。
                if listed.participants.contains(where: { $0.id == memberID }) { return [] }
            }
            // 房主已经换到更新的局次：那一局怎么结束的本机无从得知，不能拿新局次的原因冒充。
        }
        // 走到这里，房主都不再确认本机还在原来那一局里（换了局次、名单里没有本机、或已回到大厅）：立即失能并中止。
        match = nil
        return [.disableAndAbort(.droppedByHost, matchID: current.id)]
    }

    // MARK: 周期推进

    /// 传输层已经确定与房主的连接断了（接口掉线、连接被重置）：不必等超时，立刻按房主失联处理。
    /// 只会往失能方向走——传输层误报的后果是多一次失能，不会多一次使能。
    @discardableResult
    public mutating func linkLost(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        guard stage == .inRoom else { return [] }
        return enterHostLost(at: resolve(now))
    }

    /// 传输层重新接通了房主（断链后重连成功）时调用。房主失联状态下立刻凭原身份重连，不等房主的下一帧：
    /// 新连接在房主那里还没有关联到成员，房主不会主动发来任何东西，等是等不到的。
    /// 只会发出一条重连命令，不会产生任何使能信号；其余阶段什么都不做。
    /// 房间丢失总期限已到时不重连，改为当场结束房间（#317）。
    @discardableResult
    public mutating func linkRestored(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        guard stage == .hostLost else { return [] }
        let now = resolve(now)
        // #317：周期推进还没轮到它时链路先接通了，过期的房间也在这里当场结束，不发重连。
        if roomLostDeadlinePassed(at: now) { return endRoomForLostHost() }
        return beginRejoin(at: now)
    }

    /// 入房超时、房主失联、房间结束倒计时、心跳与本机时间线。由传输层定期调用；
    /// 测试用注入时钟一步步推进，不依赖真实等待。
    public mutating func poll(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        switch stage {
        case .entry:
            return []
        case .joining, .rejoining:
            // #317：房间丢失总期限优先于单次重连请求的超时。临近上限才发出的重连，不能把成员留到
            // 「发出时刻 + 请求超时」。只对重连判：首次入房没有失联起点，只受请求超时约束。
            if stage == .rejoining, roomLostDeadlinePassed(at: now) { return endRoomForLostHost() }
            guard let pending, now - pending.sentAt >= timings.joinTimeout else { return [] }
            if pending.isRejoin {
                // 房主又没回应了：回到失联等待，下一次收到它的报文再重连（总期限还没到，上面已经判过）。
                self.pending = nil
                stage = .hostLost
                lastHeartbeatAt = nil
                return heartbeatIfDue(at: now)
            }
            return abandonPending(.noResponse)
        case .inRoom:
            var outputs: [MatchRoomOutput] = []
            if now - lastHostFrameAt >= timings.hostTimeout {
                outputs += enterHostLost(at: now)
            }
            outputs += heartbeatIfDue(at: now)
            outputs += advanceTimeline(at: now)
            return outputs
        case .hostLost:
            if roomLostDeadlinePassed(at: now) { return endRoomForLostHost() }
            return heartbeatIfDue(at: now)
        }
    }

    private mutating func advanceTimeline(at now: TimeInterval) -> [MatchRoomOutput] {
        guard var current = match else { return [] }
        var outputs: [MatchRoomOutput] = []
        if current.phase == nil {
            guard now >= current.startAt else { return [] }
            // 本机卡顿后醒来已经过了开赛时刻：不中途跳进 Auto / Teleop，本局作废。
            if now > current.startAt + timings.startTolerance { return missStart(current.id, at: now) }
            current.phase = .auto
            outputs.append(.local(.matchStarted(current.id)))
        }
        if current.phase != nil, let phase = current.schedule.phase(at: now - current.startAt), phase != current.phase {
            current.phase = phase
            outputs.append(.local(.phaseChanged(current.id, phase)))
        }
        // 时间表走完就结束，不等房主：房主的 matchEnded 丢了，本机也不会多跑一秒。
        if now >= current.endAt {
            match = nil
            outputs.append(.local(.matchEnded(current.id, .completed)))
        } else {
            match = current
        }
        return outputs
    }

    private mutating func heartbeatIfDue(at now: TimeInterval) -> [MatchRoomOutput] {
        guard let roomID, let memberID else { return [] }
        if let last = lastHeartbeatAt, now - last < timings.heartbeatInterval { return [] }
        lastHeartbeatAt = now
        return [.transmit(.command(.heartbeat(roomID: roomID, memberID: memberID)))]
    }

    /// 房主失联：房间状态无法确认。立刻要求本机失能并中止本轮，不等待房主确认。
    private mutating func enterHostLost(at now: TimeInterval) -> [MatchRoomOutput] {
        var outputs: [MatchRoomOutput] = [.disableAndAbort(.hostLost, matchID: match?.id)]
        match = nil
        stage = .hostLost
        hostLostSince = now
        lastHeartbeatAt = nil
        outputs.append(.local(.hostLost))
        return outputs
    }

    /// 错过统一开赛时刻：本局不参加，并经重连让房主把自己移出本局参赛名单。
    /// 这条路线上本机从未进入比赛，所以不产生失能事件。
    private mutating func missStart(_ matchID: MatchRoomMatchID, at now: TimeInterval) -> [MatchRoomOutput] {
        match = nil
        // 这一局记为已处理：之后重传的开赛帧与快照不会再触发第二次。
        noteLatest(matchID)
        return [.local(.startMissed(matchID))] + beginRejoin(at: now)
    }

    /// 凭原身份重新接回：站位与授权由房主保留，Ready 已被房主清零，进行中的局次不会补入。
    private mutating func beginRejoin(at now: TimeInterval) -> [MatchRoomOutput] {
        if stage == .inRoom { hostLostSince = now }
        guard let roomCode, let resumeToken else {
            reset()
            return [.local(.roomEnded(.reservationLost))]
        }
        let requestID = nextRequestID()
        pending = Pending(requestID: requestID, sentAt: now, isRejoin: true)
        stage = .rejoining
        return [.transmit(.command(.rejoinRoom(requestID: requestID, roomCode: roomCode, resumeToken: resumeToken)))]
    }

    private mutating func endRoom(_ reason: MatchRoomEndReason, safety: MatchRoomSafetyReason) -> [MatchRoomOutput] {
        let outputs: [MatchRoomOutput] = [.disableAndAbort(safety, matchID: match?.id)]
        reset()
        return outputs + [.local(.roomEnded(reason))]
    }

    /// 房间丢失总期限是否已到：从房主失联那一刻起，留在房间里等待的上限（ADR-0017 §4）。
    /// 到点即认定房间结束。它优先于单次重连请求的超时，也优先于任何逾期到达的房主报文（#317）。
    /// 传输层在建连完成与发送缓存握手前也查这一条，不等下一次周期推进（#377）。
    public func roomLostDeadlinePassed(at now: TimeInterval? = nil) -> Bool {
        guard stage == .hostLost || stage == .rejoining else { return false }
        return resolve(now) - hostLostSince >= timings.roomLostTimeout
    }

    /// 总期限已到：认定房间结束，退回入口，不留任何房间状态。
    /// 失能在失联那一刻已经要求过，这里只报结束，不再重复。
    /// 不走 abandonPending：它靠还挂着的请求分辨重连与首次入房（#285），而到点这条路与请求是否还挂着无关。
    private mutating func endRoomForLostHost() -> [MatchRoomOutput] {
        reset()
        return [.local(.roomEnded(.hostLost))]
    }

    /// 入房 / 重连失败：回到入口，不留任何房间状态。
    private mutating func abandonPending(_ failure: PendingFailure) -> [MatchRoomOutput] {
        let wasRejoin = pending?.isRejoin ?? false
        reset()
        guard wasRejoin else {
            switch failure {
            case .noResponse: return [.local(.joinFailed(.noResponse))]
            case .rejected(let reason): return [.local(.joinFailed(.rejected(reason)))]
            case .inconsistentHost: return [.local(.joinFailed(.inconsistentHost))]
            }
        }
        switch failure {
        case .noResponse: return [.local(.roomEnded(.hostLost))]
        case .rejected: return [.local(.roomEnded(.reservationLost))]
        case .inconsistentHost: return [.local(.roomEnded(.inconsistentHostState))]
        }
    }

    // MARK: 工具

    /// 采纳一帧房主报文时给它记一个时钟样本。只有通过了版本号与身份校验、本机确实照它行事的帧才到这里：
    /// 被丢弃的帧（过期版本号、名单里没有本机、别的局次）碰不得时钟估计——
    /// 否则一帧伪造的报文就能把统一开赛时刻整体带偏。
    private mutating func adoptClock(_ header: MatchRoomEventHeader, at now: TimeInterval) {
        noteHostClock(header.hostNowMs, at: now)
    }

    /// 房主时钟 → 本机时钟的偏移样本。网络延迟只会让样本偏大，所以取最近几秒里最小的那个，最接近真值。
    /// 已有估计时，离估计太远的样本不采：两个单调钟之间的偏移只会缓慢漂移，跳变只可能来自不可信的报文——
    /// 不设这道门，一帧伪造的报文就能把估计带偏，让之后真正的开赛被误判成迟到。
    private mutating func noteHostClock(_ hostNowMs: UInt64, at now: TimeInterval) {
        clockWindow.note(now - TimeInterval(hostNowMs) / 1000, at: now,
                         window: Self.clockFilterWindow, maxJump: Self.maxClockOffsetJump)
    }

    /// 时钟偏移估计允许的最大跳变（秒）。
    private static let maxClockOffsetJump: TimeInterval = 2

    /// 当前估计：观察窗口里最小的那个偏移。
    private var bestClockOffset: TimeInterval? { clockWindow.best }

    private mutating func noteLatest(_ matchID: MatchRoomMatchID) {
        if let latest = latestMatchID, latest > matchID { return }
        latestMatchID = matchID
    }

    private mutating func nextRequestID() -> UInt32 {
        let value = nextRequestValue
        nextRequestValue = MatchRoomCommand.nextRequestID(after: value)
        return value
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }

    private mutating func reset() {
        roomID = nil
        roomCode = nil
        memberID = nil
        resumeToken = nil
        revision = nil
        snapshot = nil
        match = nil
        pending = nil
        outstanding.removeAll()
        lastHostFrameAt = 0
        hostLostSince = 0
        lastHeartbeatAt = nil
        latestMatchID = nil
        clockWindow.removeAll()
        stage = .entry
    }
}

/// 房主时钟偏移样本的滑动窗口：最近 `window` 秒内样本的最小值，每记一个样本只花均摊常数时间。
///
/// 最小值用单调双端队列维护，底下是一个环形缓冲：过期的从队头出，新样本把队尾所有不小于它的样本顶出去，
/// 两头都不搬移元素。窗口里稳住上万个样本时，单帧耗时也不随样本数变（#151）——
/// 旧写法每收一帧都要把整个窗口扫一遍找最小值，再把数组头上过期的样本一个个往前挪。
/// 结果与「全部样本存下来再取最小值」逐步相同：留下的永远是窗口内、且在它之后入队的样本都不比它小的那些。
private struct MatchRoomClockWindow {
    private struct Sample {
        var at: TimeInterval
        var offset: TimeInterval
    }

    private var ring: [Sample] = []
    /// 队头在 ring 里的下标；逻辑上的第 i 个样本在 (head + i) % ring.count。
    private var head = 0
    private var count = 0
    /// 最近一个记下的样本，哪怕它已经被顶出队列：「同一样本不记两次」要拿它比。
    private var lastNoted: Sample?

    /// 窗口内的最小偏移；窗口空着时为 nil。
    var best: TimeInterval? {
        count > 0 ? ring[head].offset : nil
    }

    mutating func removeAll() {
        ring.removeAll(keepingCapacity: true)
        head = 0
        count = 0
        lastNoted = nil
    }

    /// 记一个样本：先清掉观察窗口之外的旧样本，再过跳变门限与「同一样本不记两次」。
    mutating func note(_ offset: TimeInterval, at now: TimeInterval, window: TimeInterval, maxJump: TimeInterval) {
        // 先清再判跳变，顺序不能反：一个迟迟不走的坏样本（比如第一帧迟到留下的）会一直把正常样本挡在门外，
        // 也就没有任何东西再去触发清理，估计永远卡死。
        while count > 0, now - front.at > window { popFront() }
        if let best = best, abs(offset - best) > maxJump { return }
        // 快照与紧跟其后的开赛帧常带着同一份帧头：同一样本不记两次。
        if let last = lastNoted, last.at == now, last.offset == offset { return }
        // 队尾不小于新样本的，以后都不可能再成为最小值
        while count > 0, back.offset >= offset { count -= 1 }
        pushBack(Sample(at: now, offset: offset))
        lastNoted = Sample(at: now, offset: offset)
    }

    private var front: Sample { ring[head] }

    private var back: Sample { ring[(head + count - 1) % ring.count] }

    private mutating func popFront() {
        head = (head + 1) % ring.count
        count -= 1
    }

    private mutating func pushBack(_ sample: Sample) {
        if count == ring.count {
            var grown = [Sample](repeating: Sample(at: 0, offset: 0), count: max(16, ring.count * 2))
            for index in 0..<count { grown[index] = ring[(head + index) % ring.count] }
            ring = grown
            head = 0
        }
        ring[(head + count) % ring.count] = sample
        count += 1
    }
}
