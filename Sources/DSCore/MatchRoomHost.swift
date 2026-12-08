import Foundation

// MARK: - 房主权威状态机（ADR-0017 §3）
//
// 房主是房间唯一的权威。本地操作与网络命令构造出同一种 MatchRoomCommand，
// 全部经 receive(_:from:at:) 这一个入口裁决：「谁能做」只看命令从哪里来（MatchRoomSender），
// 不看命令里的任何字段。成员越权发来的命令一律拒绝，房间状态不被污染。
//
// 房间协议只同步时间表与协作状态，不接触使能、急停、模式或 Radio 配置；
// 这里输出的任何东西都不能、也不会让一台 DS 使能机器人。

/// 命令从哪里来。传输层负责把网络来源关联到在册成员；房主自己的身份只存在于房主端。
public enum MatchRoomSender: Sendable, Hashable {
    /// 房主端自己的操作。
    case local
    /// 传输层已把来源关联到在册成员。
    case member(MatchRoomMemberID)
    /// 来源尚未关联成员（入房、重连）。
    case unassociated
}

public struct MatchRoomHost: Sendable {
    public init(random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings()) {
        precondition(timings.isValid, "MatchRoomTimings 参数之间不自洽（超时须长于心跳周期等）")
        self.random = random
        self.clock = clock
        self.timings = timings
    }

    private struct Record {
        let id: MatchRoomMemberID
        let resumeToken: MatchRoomResumeToken
        var name: String
        var station: AllianceStation
        var isHost: Bool
        var isReady = false
        var editGrants: Set<MatchRoomPhase> = []
        var isConnected = true
        var lastSeen: TimeInterval
        var disconnectedSince: TimeInterval?

        var info: MatchRoomMemberInfo {
            MatchRoomMemberInfo(id: id, name: name, station: station, isHost: isHost, isReady: isReady,
                                editGrants: editGrants, isConnected: isConnected)
        }
    }

    /// 房主自己作为参赛者时跟随的本机时间线。
    private struct LocalTimeline {
        let matchID: MatchRoomMatchID
        let startAt: TimeInterval
        var phase: MatchRoomPhase?
    }

    // MARK: 只读视图

    public private(set) var roomID: MatchRoomID?
    public private(set) var roomCode: MatchRoomCode?
    /// 权威状态版本号：每次状态变化 +1。
    public private(set) var revision: UInt64 = 0
    public private(set) var schedule = MatchRoomSchedule()
    public private(set) var state: MatchRoomRoomState = .lobby
    public private(set) var isClosed = false

    /// 没有开放房间（还没建房，或已经关闭）。
    public var isHosting: Bool { roomID != nil && !isClosed }
    public var hostMemberID: MatchRoomMemberID? { isHosting ? .host : nil }
    public var members: [MatchRoomMemberInfo] { roster.map(\.info) }
    public var currentMatch: MatchRoomMatch? { state.match }
    /// 开赛门禁：房主已 Ready，且房间在大厅。
    public var canStart: Bool {
        guard isHosting, state.isLobby else { return false }
        return roster.first { $0.id == .host }?.isReady == true
    }
    public var snapshot: MatchRoomSnapshot? { isHosting ? currentSnapshot() : nil }

    private var roster: [Record] = []
    private var nextMatchID: UInt32 = 1
    private var nextMemberValue: UInt32 = 2
    private var nextRequestValue: UInt32 = 1
    private var lastSnapshotSentAt: TimeInterval?
    private var localTimeline: LocalTimeline?
    private let random: MatchRoomRandomSource
    private let clock: any MatchRoomClock
    public let timings: MatchRoomTimings

    // MARK: 房主本地操作
    // 每一个都构造一条普通的 MatchRoomCommand，走与网络命令完全相同的权威入口。

    @discardableResult
    public mutating func createRoom(name: String, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.createRoom(requestID: nextRequestID(), hostName: name), at: now)
    }

    @discardableResult
    public mutating func setReady(_ ready: Bool, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.setReady(roomID: currentRoomID, memberID: .host, requestID: nextRequestID(), ready: ready), at: now)
    }

    /// 给成员换站位。目标站位已被别人占用时拒绝；只有大厅里可以改。
    @discardableResult
    public mutating func assign(_ target: MatchRoomMemberID, to station: AllianceStation,
                                at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.assignStation(roomID: currentRoomID, memberID: .host, requestID: nextRequestID(),
                              target: target, station: station), at: now)
    }

    /// 授予 / 撤销某个成员对某个阶段的时长编辑授权。只有大厅里可以改。
    @discardableResult
    public mutating func setEditGrant(_ allowed: Bool, for target: MatchRoomMemberID, phase: MatchRoomPhase,
                                      at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.setEditGrant(roomID: currentRoomID, memberID: .host, requestID: nextRequestID(),
                             target: target, phase: phase, allowed: allowed), at: now)
    }

    @discardableResult
    public mutating func setDuration(_ seconds: Int, for phase: MatchRoomPhase,
                                     at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.setDuration(roomID: currentRoomID, memberID: .host, requestID: nextRequestID(),
                            phase: phase, seconds: seconds), at: now)
    }

    @discardableResult
    public mutating func startMatch(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.startMatch(roomID: currentRoomID, memberID: .host, requestID: nextRequestID()), at: now)
    }

    /// 中止当前局次。只有失能方向：所有参赛成员的本机练习输出随之结束。
    @discardableResult
    public mutating func abortMatch(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.abortMatch(roomID: currentRoomID, memberID: .host, requestID: nextRequestID()), at: now)
    }

    /// 上一局结束后回到大厅，准备下一轮。
    @discardableResult
    public mutating func returnToLobby(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.returnToLobby(roomID: currentRoomID, memberID: .host, requestID: nextRequestID()), at: now)
    }

    /// 关闭房间。所有成员会收到 roomClosed 并立即失能、中止本轮。
    @discardableResult
    public mutating func closeRoom(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        submit(.closeRoom(roomID: currentRoomID, memberID: .host, requestID: nextRequestID()), at: now)
    }

    /// 房主把指定成员移出房间：同时移出当前局次、作废其重连凭证、释放站位并广播新快照。不能移出房主自己。
    @discardableResult
    public mutating func removeMember(_ target: MatchRoomMemberID, at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        guard isHosting else { return [.local(.rejected(.notHosting))] }
        guard target != .host else { return [.local(.rejected(.forbidden))] }
        guard let index = roster.firstIndex(where: { $0.id == target }) else {
            return [.local(.rejected(.unknownMember))]
        }
        _ = dropFromCurrentMatch(target, onlyWhileActive: false)
        roster.remove(at: index)
        return changed(at: now)
    }

    // MARK: 权威入口

    /// 处理一条命令。本地操作与网络命令都走这里，裁决只看发送者身份。
    public mutating func receive(_ command: MatchRoomCommand, from sender: MatchRoomSender,
                                 at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        // 房主端自己提交、但当前没有开放房间：直接说明原因（先于字段检查，否则房间标识 0 会报成字段不合法）
        if sender == .local, !isHosting, !isCreating(command) {
            return [.local(.rejected(.notHosting))]
        }
        // 字段不合法的命令到不了裁决；心跳没有请求号，无从回应，直接丢弃。
        if let issue = command.wellFormedIssue {
            guard let requestID = command.requestID else { return [] }
            return reject(issue, requestID: requestID, from: sender, at: now)
        }

        switch command {
        case .createRoom(let requestID, let hostName):
            guard sender == .local else { return reject(.forbidden, requestID: requestID, from: sender, at: now) }
            guard !isHosting else { return reject(.alreadyHosting, requestID: requestID, from: sender, at: now) }
            return openRoom(hostName: hostName, at: now)

        case .joinRoom(let requestID, let code, let name, let token):
            // 入房、重连、心跳只来自网络：房主自己的身份只存在于房主端，不经命令进入名单。
            guard sender != .local else { return [.local(.rejected(.notAMember))] }
            guard isHosting else { return reject(.notHosting, requestID: requestID, from: sender, at: now) }
            guard code == roomCode else { return reject(.roomNotFound, requestID: requestID, from: sender, at: now) }
            if let index = memberIndex(resumeToken: token) {
                // 同一个凭证重复入房：仍在线就只重发确认，不动任何状态；已失联按重连处理。
                if roster[index].isConnected { return [acknowledge(index, requestID: requestID, at: now)] }
                return readmit(index, requestID: requestID, at: now)
            }
            guard MatchRoomText.isValidName(name) else { return reject(.invalidName, requestID: requestID, from: sender, at: now) }
            guard let station = freeStation() else { return reject(.roomFull, requestID: requestID, from: sender, at: now) }
            let record = Record(id: nextMemberID(), resumeToken: token, name: name, station: station,
                                isHost: false, lastSeen: now)
            roster.append(record)
            roster.sort { $0.id < $1.id }
            revision += 1
            let index = roster.firstIndex { $0.id == record.id } ?? 0
            return [acknowledge(index, requestID: requestID, at: now), snapshotOutput(at: now)]

        case .rejoinRoom(let requestID, let code, let token):
            guard sender != .local else { return [.local(.rejected(.notAMember))] }
            guard isHosting else { return reject(.notHosting, requestID: requestID, from: sender, at: now) }
            guard code == roomCode else { return reject(.roomNotFound, requestID: requestID, from: sender, at: now) }
            guard let index = memberIndex(resumeToken: token) else {
                return reject(.unknownResumeToken, requestID: requestID, from: sender, at: now)
            }
            return readmit(index, requestID: requestID, at: now)

        case .heartbeat(let room, let member):
            guard sender == .member(member), room == roomID else { return [] }
            // 失联的成员只能经重连接回；光有心跳不够，它未必知道自己掉出过房间。
            guard let index = roster.firstIndex(where: { $0.id == member }), roster[index].isConnected else { return [] }
            roster[index].lastSeen = now
            return []

        case .leaveRoom, .setReady, .assignStation, .setEditGrant, .setDuration, .startMatch, .abortMatch,
             .returnToLobby, .closeRoom:
            guard let envelope = command.envelope else { return [] }
            // 别的房间、或已关闭的旧房间发来的命令：无从回应，忽略。
            guard envelope.roomID == roomID else { return [] }
            let member = envelope.memberID
            let requestID = envelope.requestID
            // 发送者身份必须与命令里的成员一致；房主的身份只存在于房主端自己。
            switch sender {
            case .local:
                guard member == .host else { return reject(.notAMember, requestID: requestID, from: sender, at: now) }
            case .member(let senderID):
                guard senderID == member, member != .host else {
                    return reject(.notAMember, requestID: requestID, from: sender, at: now)
                }
            case .unassociated:
                return reject(.notAMember, requestID: requestID, from: sender, at: now)
            }
            guard let index = roster.firstIndex(where: { $0.id == member }), roster[index].isConnected else {
                return reject(.notAMember, requestID: requestID, from: sender, at: now)
            }
            if command.isHostOnly, member != .host {
                return reject(.forbidden, requestID: requestID, from: sender, at: now)
            }

            switch command {
            case .leaveRoom:
                if member == .host { return closeRoom(at: now) }
                _ = dropFromCurrentMatch(member, onlyWhileActive: false)
                roster.remove(at: index)
                return changed(at: now)

            case .setReady(_, _, _, let ready):
                // 命令没有「替谁」参数：谁发的就是谁自己的 Ready，房主也代替不了别人。
                guard state.isLobby else { return reject(.notInLobby, requestID: requestID, from: sender, at: now) }
                guard roster[index].isReady != ready else { return [] }
                roster[index].isReady = ready
                return changed(at: now)

            case .assignStation(_, _, _, let target, let station):
                guard state.isLobby else { return reject(.notInLobby, requestID: requestID, from: sender, at: now) }
                guard let targetIndex = roster.firstIndex(where: { $0.id == target }) else {
                    return reject(.unknownMember, requestID: requestID, from: sender, at: now)
                }
                if roster[targetIndex].station == station { return [] }
                guard !roster.contains(where: { $0.station == station }) else {
                    return reject(.stationOccupied, requestID: requestID, from: sender, at: now)
                }
                roster[targetIndex].station = station
                return changed(at: now)

            case .setEditGrant(_, _, _, let target, let phase, let allowed):
                guard state.isLobby else { return reject(.notInLobby, requestID: requestID, from: sender, at: now) }
                guard target != .host else { return reject(.forbidden, requestID: requestID, from: sender, at: now) }
                guard let targetIndex = roster.firstIndex(where: { $0.id == target }) else {
                    return reject(.unknownMember, requestID: requestID, from: sender, at: now)
                }
                if roster[targetIndex].editGrants.contains(phase) == allowed { return [] }
                if allowed {
                    roster[targetIndex].editGrants.insert(phase)
                } else {
                    roster[targetIndex].editGrants.remove(phase)
                }
                return changed(at: now)

            case .setDuration(_, _, _, let phase, let seconds):
                guard state.isLobby else { return reject(.notEditable, requestID: requestID, from: sender, at: now) }
                guard member == .host || roster[index].editGrants.contains(phase) else {
                    return reject(.notEditable, requestID: requestID, from: sender, at: now)
                }
                guard schedule.seconds(of: phase) != seconds else { return [] }
                schedule.set(seconds, for: phase)
                return changed(at: now)

            case .startMatch:
                guard state.isLobby else { return reject(.startNotAllowed, requestID: requestID, from: sender, at: now) }
                guard roster[index].isReady else {
                    return reject(.startNotAllowed, requestID: requestID, from: sender, at: now)
                }
                return startMatch(at: now)

            case .abortMatch:
                guard isActive(state), let match = state.match else {
                    return reject(.noActiveMatch, requestID: requestID, from: sender, at: now)
                }
                return endMatch(match, reason: .abortedByHost, at: now)

            case .returnToLobby:
                guard case .finished = state else {
                    return reject(.noActiveMatch, requestID: requestID, from: sender, at: now)
                }
                state = .lobby
                return changed(at: now)

            case .closeRoom:
                return closeRoom(at: now)

            case .heartbeat, .createRoom, .joinRoom, .rejoinRoom:
                return []
            }
        }
    }

    /// 周期推进：成员心跳超时、身份保留到期、局次按时间表推进、周期性广播权威快照。
    /// 由传输层定期调用；测试用注入时钟一步步推进，不依赖真实等待。
    public mutating func poll(at now: TimeInterval? = nil) -> [MatchRoomOutput] {
        let now = resolve(now)
        guard isHosting else { return [] }
        var outputs: [MatchRoomOutput] = []
        var changed = false

        // 成员心跳超时：标记失联、清 Ready、移出当前局次；身份保留一段时间等它回来。
        for index in roster.indices {
            if roster[index].isHost {
                roster[index].lastSeen = now
                continue
            }
            guard roster[index].isConnected, now - roster[index].lastSeen >= timings.memberTimeout else { continue }
            roster[index].isConnected = false
            roster[index].disconnectedSince = now
            roster[index].isReady = false
            _ = dropFromCurrentMatch(roster[index].id, onlyWhileActive: false)
            changed = true
        }
        // 身份保留到期：记录删除，站位让出来。
        let retention = timings.reservationRetention
        let before = roster.count
        roster.removeAll { record in
            guard !record.isConnected, let since = record.disconnectedSince else { return false }
            return now - since >= retention
        }
        if roster.count != before { changed = true }

        // 房间状态按本机时钟推进。本机挂起或卡顿后醒来，时钟可能已经跳过统一开赛时刻：
        // 这时不能先转成「进行中」再补发开赛——那一局要么早已结束，要么本机已不可能按统一时刻开始。直接结束。
        switch state {
        case .lobby, .finished:
            break
        case .armed(let match):
            let start = localStart(of: match)
            if now >= start + TimeInterval(schedule.totalSeconds) {
                // 时钟跳过了整局：按时间表走完收尾，不补发任何开赛与阶段事件。
                outputs += endMatch(match, reason: .completed, at: now)
            } else if now > start + timings.startTolerance {
                // 跳过了统一开赛时刻，而且超出了容差（与成员端「错过开赛」同一条线）：这一局作废。
                outputs += endMatch(match, reason: .abortedByHost, at: now)
            } else if now >= start {
                state = .running(match)
                changed = true
            }
        case .running(let match):
            if now >= localStart(of: match) + TimeInterval(schedule.totalSeconds) {
                outputs += endMatch(match, reason: .completed, at: now)
            }
        }
        outputs += advanceLocalTimeline(at: now)

        let interval = isActive(state) ? timings.armingInterval : timings.heartbeatInterval
        if changed {
            // 权威状态变了（成员失联、身份到期、局次推进）：版本号 +1 并立刻广播。
            // 不递增的话，这份快照与变化之前的快照版本号相同，成员分不出新旧：
            // 变化之前的旧快照晚到也会被采纳，把已经掉线的成员「拉回在线」。
            revision += 1
            outputs.append(snapshotOutput(at: now))
        } else if let last = lastSnapshotSentAt, now - last < interval {
            // 还没到下一次广播
        } else {
            outputs.append(snapshotOutput(at: now))
        }
        return outputs
    }

    // MARK: - 内部：建房与局次

    private mutating func openRoom(hostName: String, at now: TimeInterval) -> [MatchRoomOutput] {
        roomID = random.roomID()
        roomCode = random.roomCode()
        roster = [Record(id: .host, resumeToken: random.resumeToken(), name: hostName, station: .red1,
                         isHost: true, lastSeen: now)]
        state = .lobby
        schedule = MatchRoomSchedule()
        nextMatchID = 1
        nextMemberValue = 2
        localTimeline = nil
        lastSnapshotSentAt = nil
        isClosed = false
        revision = 1
        return []
    }

    private mutating func startMatch(at now: TimeInterval) -> [MatchRoomOutput] {
        // 开赛这一刻冻结 Ready 成员快照；之后名单只会因失联或重连缩小，不会补入。
        let participants = roster.filter { $0.isConnected && $0.isReady }
            .map { MatchRoomParticipant(id: $0.id, name: $0.name, station: $0.station) }
        let matchID = MatchRoomMatchID(rawValue: nextMatchID)
        nextMatchID = nextMatchID == .max ? 1 : nextMatchID + 1
        // 统一开赛时刻 = 房主当前毫秒数 + 提前量。两步都是饱和运算：时钟读数再离谱也不会溢出。
        let (startAt, overflow) = Self.milliseconds(now).addingReportingOverflow(Self.milliseconds(timings.startLead))
        let match = MatchRoomMatch(id: matchID, startAtMs: overflow ? .max : startAt, participants: participants)
        state = .armed(match)
        for index in roster.indices { roster[index].isReady = false }
        localTimeline = LocalTimeline(matchID: matchID, startAt: localStart(of: match))
        revision += 1
        return [.transmit(.event(.matchStarted(header: header(.broadcast, at: now), match: match, schedule: schedule))),
                snapshotOutput(at: now)]
    }

    private mutating func endMatch(_ match: MatchRoomMatch, reason: MatchRoomMatchEndReason,
                                   at now: TimeInterval) -> [MatchRoomOutput] {
        state = .finished(match, endReason: reason)
        revision += 1
        var outputs: [MatchRoomOutput] = [
            .transmit(.event(.matchEnded(header: header(.broadcast, at: now), matchID: match.id, reason: reason))),
        ]
        if localTimeline != nil {
            localTimeline = nil
            outputs.append(.local(.matchEnded(match.id, reason)))
        }
        outputs.append(snapshotOutput(at: now))
        return outputs
    }

    private mutating func closeRoom(at now: TimeInterval) -> [MatchRoomOutput] {
        // 关房也是一次权威状态变化：版本号 +1，关房帧带着新的版本号发出。
        revision += 1
        var outputs: [MatchRoomOutput] = [
            .transmit(.event(.roomClosed(header: header(.broadcast, at: now), reason: .closedByHost))),
        ]
        if let timeline = localTimeline {
            outputs.append(.disableAndAbort(.roomClosed, matchID: timeline.matchID))
        }
        isClosed = true
        localTimeline = nil
        outputs.append(.local(.roomEnded(.closedByHost)))
        return outputs
    }

    private mutating func advanceLocalTimeline(at now: TimeInterval) -> [MatchRoomOutput] {
        guard var timeline = localTimeline else { return [] }
        var outputs: [MatchRoomOutput] = []
        if timeline.phase == nil, now >= timeline.startAt {
            timeline.phase = .auto
            outputs.append(.local(.matchStarted(timeline.matchID)))
        }
        if timeline.phase != nil, let phase = schedule.phase(at: now - timeline.startAt), phase != timeline.phase {
            timeline.phase = phase
            outputs.append(.local(.phaseChanged(timeline.matchID, phase)))
        }
        localTimeline = timeline
        return outputs
    }

    /// 把成员移出当前局次的参赛名单，返回是否真的移出了。
    /// onlyWhileActive 为 false 时连已结束的那一局也移出——快照要求参赛者都在线，失联的必须摘掉。
    private mutating func dropFromCurrentMatch(_ member: MatchRoomMemberID, onlyWhileActive: Bool) -> Bool {
        switch state {
        case .lobby:
            return false
        case .finished:
            if onlyWhileActive { return false }
        case .armed, .running:
            break
        }
        guard var match = state.match, let index = match.participants.firstIndex(where: { $0.id == member }) else {
            return false
        }
        match.participants.remove(at: index)
        switch state {
        case .armed: state = .armed(match)
        case .running: state = .running(match)
        case .finished(_, let reason): state = .finished(match, endReason: reason)
        case .lobby: break
        }
        return true
    }

    // MARK: - 内部：入房与重连

    /// 重连：原身份回来。站位与时长编辑授权原样保留，Ready 清零，并从进行中的局次里移出——不补入。
    private mutating func readmit(_ index: Int, requestID: UInt32, at now: TimeInterval) -> [MatchRoomOutput] {
        let wasConnected = roster[index].isConnected
        let wasReady = roster[index].isReady
        roster[index].isConnected = true
        roster[index].disconnectedSince = nil
        roster[index].lastSeen = now
        roster[index].isReady = false
        let removedFromMatch = dropFromCurrentMatch(roster[index].id, onlyWhileActive: true)
        if wasConnected, !wasReady, !removedFromMatch { return [acknowledge(index, requestID: requestID, at: now)] }
        revision += 1
        return [acknowledge(index, requestID: requestID, at: now), snapshotOutput(at: now)]
    }

    // MARK: - 内部：工具

    private var currentRoomID: MatchRoomID { roomID ?? MatchRoomID(rawValue: 0) }

    private mutating func submit(_ command: MatchRoomCommand, at now: TimeInterval?) -> [MatchRoomOutput] {
        receive(command, from: .local, at: now)
    }

    private mutating func nextRequestID() -> UInt32 {
        let value = nextRequestValue
        nextRequestValue = MatchRoomCommand.nextRequestID(after: value)
        return value
    }

    private func isCreating(_ command: MatchRoomCommand) -> Bool {
        if case .createRoom = command { return true }
        return false
    }

    private func isActive(_ state: MatchRoomRoomState) -> Bool {
        switch state {
        case .armed, .running: return true
        case .lobby, .finished: return false
        }
    }

    /// 局次在本机单调时钟上的开赛时刻。
    private func localStart(of match: MatchRoomMatch) -> TimeInterval { TimeInterval(match.startAtMs) / 1000 }

    private func hostNowMs(at now: TimeInterval) -> UInt64 { Self.milliseconds(now) }

    /// 本机时钟（秒）→ 房主单调毫秒数：向零截断，饱和不溢出。
    /// 时钟读数来自注入的 MatchRoomClock：负数、NaN、不足 1 毫秒都记 0，超出 UInt64 毫秒范围的停在上限。
    private static func milliseconds(_ seconds: TimeInterval) -> UInt64 {
        guard seconds > 0 else { return 0 }
        let value = (seconds * 1000).rounded(.towardZero)
        guard value.isFinite else { return .max }
        guard value >= 1 else { return 0 }
        return value >= Double(UInt64.max) ? .max : UInt64(value)
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }

    /// 新成员的标识：房间内单调递增，离开的成员的号不再发给别人。
    /// 否则同一个号会先后指两个人：传输层按地址关联身份时，旧成员的报文就可能算到新成员头上。
    private mutating func nextMemberID() -> MatchRoomMemberID {
        var value = nextMemberValue
        nextMemberValue = nextMemberValue &+ 1
        // 回绕时跳过 0（未关联）与 1（房主）
        while value < 2 {
            value = nextMemberValue
            nextMemberValue = nextMemberValue &+ 1
        }
        return MatchRoomMemberID(rawValue: value)
    }

    private func freeStation() -> AllianceStation? {
        AllianceStation.allCases.first { station in !roster.contains { $0.station == station } }
    }

    /// 凭证对应的成员记录。房主自己也有一枚凭证，但它只存在于房主端：
    /// 网络上的入房 / 重连拿它来认，谁也认不出来——否则对方会被当成房主自己接回。
    private func memberIndex(resumeToken token: MatchRoomResumeToken) -> Int? {
        roster.firstIndex { !$0.isHost && $0.resumeToken == token }
    }

    private func currentSnapshot() -> MatchRoomSnapshot {
        MatchRoomSnapshot(roomCode: roomCode ?? MatchRoomCode(verified: "000000"), state: state,
                          schedule: schedule, members: roster.map(\.info))
    }

    private func header(_ audience: MatchRoomAudience, at now: TimeInterval) -> MatchRoomEventHeader {
        MatchRoomEventHeader(roomID: roomID ?? MatchRoomID(rawValue: 0), revision: revision,
                             hostNowMs: hostNowMs(at: now), audience: audience)
    }

    /// 入房 / 重连确认：只发给当事人，带上权威快照，当事人一步拿到全部状态。
    private func acknowledge(_ index: Int, requestID: UInt32, at now: TimeInterval) -> MatchRoomOutput {
        .transmit(.event(.joined(header: header(.sender, at: now), memberID: roster[index].id,
                             resumeToken: roster[index].resumeToken, requestID: requestID,
                             snapshot: currentSnapshot())))
    }

    /// 权威状态发生变化：版本号 +1，立刻广播快照。
    private mutating func changed(at now: TimeInterval) -> [MatchRoomOutput] {
        revision += 1
        return [snapshotOutput(at: now)]
    }

    private mutating func snapshotOutput(at now: TimeInterval) -> MatchRoomOutput {
        lastSnapshotSentAt = now
        return .transmit(.event(.snapshot(header: header(.broadcast, at: now), value: currentSnapshot())))
    }

    private func reject(_ reason: MatchRoomRejectReason, requestID: UInt32, from sender: MatchRoomSender,
                        at now: TimeInterval) -> [MatchRoomOutput] {
        guard sender != .local else { return [.local(.rejected(reason))] }
        var memberID = MatchRoomMemberID(rawValue: 0)
        if case .member(let id) = sender { memberID = id }
        return [.transmit(.event(.rejected(header: header(.sender, at: now), memberID: memberID,
                                             requestID: requestID, reason: reason)))]
    }
}
