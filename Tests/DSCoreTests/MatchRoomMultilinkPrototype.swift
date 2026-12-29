import Foundation
import DSCore

enum MatchRoomMultilinkLinkKind: String, CaseIterable, Hashable, Sendable {
    case ethernet
    case wifi
    case bluetooth

    var priority: Int {
        switch self {
        case .ethernet: return 0
        case .wifi: return 1
        case .bluetooth: return 2
        }
    }
}

enum MatchRoomMultilinkMessageKind: String, CaseIterable, Hashable, Sendable {
    case joinAccept
    case heartbeat
    case safetyState
    case station
    case ready
    case countdown
    case matchStart
    case phase
    case abort
    case emergency
    case log
    case diagnostic

    var isCritical: Bool {
        switch self {
        case .log, .diagnostic: return false
        default: return true
        }
    }

    /// 会触发业务操作的命令：去重记录同时保存权威处理结果，重复不得再次执行 Ready、开赛、中止
    var isCommand: Bool {
        switch self {
        case .ready, .matchStart, .abort: return true
        default: return false
        }
    }
}

enum MatchRoomMultilinkStage: String, Hashable, Sendable {
    case outside
    case joining
    case inRoom
    case waitingReconnect
}

enum MatchRoomMultilinkPresence: String, Hashable, Sendable {
    case online
    case offline
    case unknown
}

enum MatchRoomMultilinkConnection: String, Hashable, Sendable {
    case connected
    case disconnected
    case unknown
}

enum MatchRoomMultilinkRobotLinkKind: String, Hashable, Sendable {
    case ethernet
    case wifi
    case unknown
}

struct MatchRoomMultilinkOS: Hashable, Sendable {
    var family: String
    var version: String
    var distribution: String?
}

struct MatchRoomMultilinkDevice: Hashable, Sendable {
    var deviceID: String
    var displayName: String
    var os: MatchRoomMultilinkOS
}

struct MatchRoomMultilinkRobotReport: Hashable, Sendable {
    var connection: MatchRoomMultilinkConnection = .unknown
    var linkKind: MatchRoomMultilinkRobotLinkKind = .unknown
    var evidence: String = "unavailable"
}

struct MatchRoomMultilinkLinkStatus: Hashable, Sendable {
    var peer: MatchRoomMemberID
    var kind: MatchRoomMultilinkLinkKind
    var available: Bool
}

struct MatchRoomMultilinkTimings: Hashable, Sendable {
    var heartbeatInterval: TimeInterval = 1
    var proofLifetime: TimeInterval = 2
    var peerTimeout: TimeInterval = 5

    var isValid: Bool {
        heartbeatInterval > 0 && proofLifetime > heartbeatInterval && peerTimeout > proofLifetime
    }
}

struct MatchRoomMultilinkHeartbeat: Hashable, Sendable {
    var attachmentID: UInt64
    var sequence: UInt64
    var echoAttachmentID: UInt64?
    var echoSequence: UInt64?
    var revision: UInt64
    var stateFingerprint: String
}

/// 心跳发送者当前确认的权威状态（ADR-0031 §4）。接收方只作诊断，不回写本机 revision。
struct MatchRoomMultilinkConfirmedState: Hashable, Sendable {
    var revision: UInt64
    var stateFingerprint: String

    init(revision: UInt64, stateFingerprint: String) {
        self.revision = revision
        self.stateFingerprint = stateFingerprint
    }

    init(_ heartbeat: MatchRoomMultilinkHeartbeat) {
        self.init(revision: heartbeat.revision, stateFingerprint: heartbeat.stateFingerprint)
    }
}

/// 成员命令的权威处理结果（ADR-0031 §2：重复命令返回同一份结果，不再次执行 Ready、开赛、中止等操作）。
struct MatchRoomMultilinkCommandResult: Hashable, Sendable {
    enum Outcome: String, Hashable, Sendable {
        /// 首次处理执行了业务操作
        case applied
        /// 首次处理被 revision 门禁拦下，未执行
        case staleRevision
        /// 首次处理判定为状态冲突，已失能中止
        case conflict
    }

    var messageID: UInt64
    var outcome: Outcome
    /// 首次处理完成后的本机权威状态
    var revision: UInt64
    var stateFingerprint: String
}

/// 已到达 messageID 的区间表：只记「到过」这一事实，不存载荷。有序、互不相邻，条数有界；
/// 满了就合并间隔最近的两段（忘掉中间的缺口，被忘掉的旧编号此后按「收过」处理，照样不执行）。
struct MatchRoomMultilinkReceivedRanges: Sendable {
    private(set) var ranges: [ClosedRange<UInt64>] = []
    let capacity: Int

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func contains(_ messageID: UInt64) -> Bool {
        ranges.contains { $0.contains(messageID) }
    }

    mutating func insert(_ messageID: UInt64) {
        // 第一段 upperBound >= messageID - 1 的区间：可能与新编号相邻或重叠
        let predecessor = messageID > 0 ? messageID - 1 : messageID
        guard let index = ranges.firstIndex(where: { $0.upperBound >= predecessor }) else {
            ranges.append(messageID...messageID)
            mergeUntilBounded()
            return
        }
        if ranges[index].lowerBound > messageID, ranges[index].lowerBound - 1 > messageID {
            ranges.insert(messageID...messageID, at: index)
            mergeUntilBounded()
            return
        }
        let lower = min(ranges[index].lowerBound, messageID)
        var upper = max(ranges[index].upperBound, messageID)
        ranges.remove(at: index)
        while index < ranges.count, ranges[index].lowerBound <= upper || ranges[index].lowerBound - 1 <= upper {
            upper = max(upper, ranges[index].upperBound)
            ranges.remove(at: index)
        }
        ranges.insert(lower...upper, at: index)
        mergeUntilBounded()
    }

    private mutating func mergeUntilBounded() {
        while ranges.count > capacity {
            var closest = 0
            var closestGap = UInt64.max
            for index in 0..<(ranges.count - 1) {
                let gap = ranges[index + 1].lowerBound - ranges[index].upperBound
                if gap < closestGap {
                    closestGap = gap
                    closest = index
                }
            }
            ranges[closest] = ranges[closest].lowerBound...ranges[closest + 1].upperBound
            ranges.remove(at: closest + 1)
        }
    }
}

/// ADR-0031 §2 的有界滑动窗口：每个（发送者、membership、attachment）消息序列各一份，互不挤占。
/// 窗口随该序列已见的最大 messageID 前移；窗口外旧消息不执行——从未到达的记迟到，此前到达过的按重复副本处理。
struct MatchRoomMultilinkReplayWindow: Sendable {
    struct Entry: Sendable {
        /// 首个有效副本，供同键载荷比对
        var message: MatchRoomMultilinkMessage
        var commandResult: MatchRoomMultilinkCommandResult?
    }

    let membershipID: String
    let attachmentID: UInt64
    private(set) var highWaterMessageID: UInt64 = 0
    /// 窗口内普通消息的首个副本，只保留 (highWaterMessageID - capacity, highWaterMessageID] 区间
    private(set) var entries: [UInt64: Entry] = [:]
    /// 该序列里各类消息已到达的 messageID（心跳、急停、握手也计入）
    private(set) var received: MatchRoomMultilinkReceivedRanges
    /// 窗口外仍保留的命令及其首次处理结果，按 messageID 有界、最早的先淘汰
    private(set) var retainedCommands: [UInt64: Entry] = [:]

    init(membershipID: String, attachmentID: UInt64, receivedRangeCapacity: Int) {
        self.membershipID = membershipID
        self.attachmentID = attachmentID
        self.received = MatchRoomMultilinkReceivedRanges(capacity: receivedRangeCapacity)
    }

    func matches(_ key: MatchRoomMultilinkMessageKey) -> Bool {
        membershipID == key.membershipID && attachmentID == key.attachmentID
    }

    /// messageID 落在窗口下沿或更低：窗口里已没有它的副本记录
    func isOutsideWindow(_ messageID: UInt64, capacity: Int) -> Bool {
        highWaterMessageID > 0 && messageID < highWaterMessageID
            && highWaterMessageID - messageID >= UInt64(capacity)
    }

    mutating func noteReceived(_ messageID: UInt64, capacity: Int) {
        received.insert(messageID)
        highWaterMessageID = max(highWaterMessageID, messageID)
        entries = entries.filter { !isOutsideWindow($0.key, capacity: capacity) }
    }

    mutating func register(_ message: MatchRoomMultilinkMessage, capacity: Int) {
        entries[message.key.messageID] = Entry(message: message, commandResult: nil)
        noteReceived(message.key.messageID, capacity: capacity)
    }

    mutating func recordResult(_ message: MatchRoomMultilinkMessage, result: MatchRoomMultilinkCommandResult, capacity: Int) {
        entries[result.messageID]?.commandResult = result
        retainedCommands[result.messageID] = Entry(message: message, commandResult: result)
        while retainedCommands.count > capacity, let oldest = retainedCommands.keys.min() {
            retainedCommands.removeValue(forKey: oldest)
        }
    }

    mutating func settleResult(messageID: UInt64, revision: UInt64, stateFingerprint: String) {
        guard var retained = retainedCommands[messageID] else { return }
        retained.commandResult?.revision = revision
        retained.commandResult?.stateFingerprint = stateFingerprint
        retainedCommands[messageID] = retained
        entries[messageID]?.commandResult = retained.commandResult
    }
}

struct MatchRoomMultilinkIncident: Hashable, Sendable {
    var roomID: MatchRoomID
    var originMemberID: MatchRoomMemberID
    var originMembershipID: String
    var incidentSequence: UInt64
}

struct MatchRoomMultilinkStationAssignment: Hashable, Sendable {
    var memberID: MatchRoomMemberID
    var station: AllianceStation?
}

struct MatchRoomMultilinkStatePayload: Hashable, Sendable {
    var revision: UInt64
    var fingerprint: String
    var matchID: MatchRoomMatchID?
    var assignments: [MatchRoomMultilinkStationAssignment]
    var readyMembers: [MatchRoomMemberID]
    var participants: [MatchRoomMemberID] = []
    var phase: String? = nil
}

enum MatchRoomMultilinkPayload: Hashable, Sendable {
    case none
    case heartbeat(MatchRoomMultilinkHeartbeat)
    case incident(MatchRoomMultilinkIncident)
    case state(MatchRoomMultilinkStatePayload)
    case readyRequest(Bool)
}

struct MatchRoomMultilinkMessageKey: Hashable, Sendable {
    var roomID: MatchRoomID
    var senderID: MatchRoomMemberID
    var membershipID: String
    var attachmentID: UInt64
    var messageID: UInt64
}

struct MatchRoomMultilinkMessage: Hashable, Sendable {
    var key: MatchRoomMultilinkMessageKey
    var kind: MatchRoomMultilinkMessageKind
    var revision: UInt64
    var stateFingerprint: String
    var matchID: MatchRoomMatchID?
    var payload: MatchRoomMultilinkPayload = .none
}

final class MatchRoomMultilinkNode {
    let roomID: MatchRoomID
    let memberID: MatchRoomMemberID
    let membershipID: String
    let device: MatchRoomMultilinkDevice
    let timings: MatchRoomMultilinkTimings

    private(set) var stage: MatchRoomMultilinkStage
    var station: AllianceStation?
    var isReady = false
    var revision: UInt64 = 0
    var stateFingerprint = "0:lobby"
    var participatingMatchID: MatchRoomMatchID?
    var currentPhase: String?
    var currentParticipants: Set<MatchRoomMemberID> = []
    var localAbortReason: String?
    var emergencyLatched = false
    var emergencyApplyCount = 0
    var robot = MatchRoomMultilinkRobotReport()
    var roomLinks: [MatchRoomMultilinkLinkStatus] = []
    var presenceByPeer: [MatchRoomMemberID: MatchRoomMultilinkPresence] = [:]
    var lastFreshPeerAt: [MatchRoomMemberID: TimeInterval] = [:]
    var lastPacketAt: [MatchRoomMultilinkLinkKind: TimeInterval] = [:]
    var membershipByPeer: [MatchRoomMemberID: String] = [:]
    var attachmentByPeer: [MatchRoomMemberID: UInt64] = [:]
    private(set) var acceptedMessageCount = 0
    private(set) var duplicateMessageCount = 0
    private(set) var staleMessageCount = 0
    private(set) var rejectedMessageCount = 0
    private(set) var stateApplicationCount = 0
    private(set) var freshHeartbeatCount = 0
    /// 最近一条新鲜心跳所确认的对端状态，按对端记录（诊断信息，不回写本机 revision）
    private(set) var peerConfirmedState: [MatchRoomMemberID: MatchRoomMultilinkConfirmedState] = [:]
    /// 窗口外旧消息：只记迟到、不执行的条数（含在 staleMessageCount 里）
    private(set) var outsideWindowCount = 0
    /// 重复命令凭保留的首次结果被识别出来的条数
    private(set) var replayedCommandResultCount = 0
    /// 最近一条重复命令返回的首次权威处理结果
    private(set) var lastReplayedCommandResult: MatchRoomMultilinkCommandResult?
    private(set) var receivedIncident: MatchRoomMultilinkIncident?
    private(set) var receivedIncidentIsNew = false
    private(set) var incidentHistory: [MatchRoomMultilinkIncident] = []

    /// 负向回归专用（#561）：重新引入「房主拿成员心跳的 revision 判本局不一致」的旧行为
    var reintroducesHostHeartbeatJudgeBug = false
    /// 负向回归专用（#562）：重新引入「窗口淘汰后的未知键当作新消息执行」的旧行为
    var reintroducesEvictedReplayBug = false

    private var nextIncidentValue: UInt64 = 1
    private var seenIncidents: Set<MatchRoomMultilinkIncident> = []
    private var nextMessageValue: UInt64 = 1
    private var nextHeartbeatValue: UInt64 = 1
    private var issuedHeartbeats: [UInt64: TimeInterval] = [:]
    private var heartbeatHighWaterByPeer: [MatchRoomMemberID: (attachment: UInt64, sequence: UInt64)] = [:]
    private var latestHeartbeatByPeer: [MatchRoomMemberID: MatchRoomMultilinkHeartbeat] = [:]
    /// 每个对端一份滑动窗口，只保留该对端当前 membership / attachment 的那一份
    private var replayWindows: [MatchRoomMemberID: MatchRoomMultilinkReplayWindow] = [:]
    private(set) var attachmentID: UInt64 = 1

    /// 滑动窗口容量（每个发送者序列各自有界）
    let replayWindowCapacity: Int
    /// 窗口外仍保留的命令结果条数上限（每个发送者序列各自有界）
    let commandResultCapacity: Int
    /// 已到达编号区间表的段数上限（每个发送者序列各自有界）
    let receivedRangeCapacity: Int

    init(roomID: MatchRoomID, memberID: MatchRoomMemberID, membershipID: String,
         device: MatchRoomMultilinkDevice, stage: MatchRoomMultilinkStage,
         timings: MatchRoomMultilinkTimings = MatchRoomMultilinkTimings(),
         replayWindowCapacity: Int = 128, commandResultCapacity: Int = 64, receivedRangeCapacity: Int = 256) {
        precondition(timings.isValid)
        precondition(replayWindowCapacity > 0 && commandResultCapacity > 0 && receivedRangeCapacity > 0)
        self.roomID = roomID
        self.memberID = memberID
        self.membershipID = membershipID
        self.device = device
        self.stage = stage
        self.timings = timings
        self.replayWindowCapacity = replayWindowCapacity
        self.commandResultCapacity = commandResultCapacity
        self.receivedRangeCapacity = receivedRangeCapacity
    }

    var isHost: Bool { memberID == .host }

    /// 诊断视图：某对端当前序列的滑动窗口（高水位、窗口内副本、已到达区间、窗口外保留的命令结果）
    func replayWindowState(for peer: MatchRoomMemberID) -> MatchRoomMultilinkReplayWindow? {
        replayWindows[peer]
    }

    /// 对端开启新会话（入房 / 重连握手）或被移出房间时调用：旧序列的记录不得带进新序列
    func resetReplayWindow(for peer: MatchRoomMemberID) {
        replayWindows[peer] = nil
    }

    /// 不经普通裁决的消息（如房主侧收到的入房 / 重连请求）到达后调用：它的 messageID 同样属于该序列
    func noteReceived(_ key: MatchRoomMultilinkMessageKey) {
        withReplayWindow(matching: key) { $0.noteReceived(key.messageID, capacity: replayWindowCapacity) }
    }

    func makeMessage(_ kind: MatchRoomMultilinkMessageKind, peer: MatchRoomMemberID? = nil,
                     at now: TimeInterval? = nil) -> MatchRoomMultilinkMessage {
        let key = MatchRoomMultilinkMessageKey(roomID: roomID, senderID: memberID,
                                               membershipID: membershipID, attachmentID: attachmentID,
                                               messageID: nextMessageValue)
        nextMessageValue &+= 1
        var message = MatchRoomMultilinkMessage(key: key, kind: kind, revision: revision,
                                                stateFingerprint: stateFingerprint, matchID: participatingMatchID)
        if kind == .heartbeat, let peer, let now {
            let sequence = nextHeartbeatValue
            nextHeartbeatValue &+= 1
            issuedHeartbeats[sequence] = now
            issuedHeartbeats = issuedHeartbeats.filter { now - $0.value <= timings.peerTimeout }
            let latest = latestHeartbeatByPeer[peer]
            let heartbeat = MatchRoomMultilinkHeartbeat(attachmentID: attachmentID, sequence: sequence,
                                                        echoAttachmentID: latest?.attachmentID,
                                                        echoSequence: latest?.sequence,
                                                        revision: revision, stateFingerprint: stateFingerprint)
            message.payload = .heartbeat(heartbeat)
        }
        return message
    }

    func receiveOnJoin(_ message: MatchRoomMultilinkMessage, at now: TimeInterval) -> Bool {
        guard stage == .joining, message.kind == .joinAccept, message.key.roomID == roomID,
              message.key.senderID == .host else { return false }
        stage = .inRoom
        membershipByPeer[.host] = message.key.membershipID
        attachmentByPeer[.host] = message.key.attachmentID
        lastFreshPeerAt[.host] = now
        presenceByPeer[.host] = .online
        _ = admitOrdinary(message)
        acceptedMessageCount += 1
        return true
    }

    func receive(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID,
                 on link: MatchRoomMultilinkLinkKind, at now: TimeInterval) {
        receivedIncident = nil
        receivedIncidentIsNew = false
        lastReplayedCommandResult = nil
        lastPacketAt[link] = now
        guard message.key.senderID == sender else { reject(message); return }
        if stage == .joining {
            if !receiveOnJoin(message, at: now) { reject(message) }
            return
        }
        guard stage == .inRoom, validSource(message, from: sender) else { reject(message); return }
        if message.kind == .emergency {
            receiveEmergency(message, from: sender)
            return
        }
        if message.kind == .heartbeat {
            receiveHeartbeat(message, from: sender, at: now)
            return
        }
        receiveOrdinary(message, at: now)
    }

    func makeIncident() -> MatchRoomMultilinkIncident {
        let incident = MatchRoomMultilinkIncident(roomID: roomID, originMemberID: memberID,
                                                  originMembershipID: membershipID,
                                                  incidentSequence: nextIncidentValue)
        nextIncidentValue &+= 1
        return incident
    }

    @discardableResult
    func applyEmergency(_ incident: MatchRoomMultilinkIncident) -> Bool {
        guard seenIncidents.insert(incident).inserted else { return false }
        incidentHistory.append(incident)
        emergencyLatched = true
        emergencyApplyCount += 1
        loseSafety("roomEmergency")
        return true
    }

    private func receiveEmergency(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID) {
        guard case .incident(let incident) = message.payload, incident.roomID == roomID,
              incident.incidentSequence > 0,
              incident.originMembershipID == membershipByPeer[incident.originMemberID] else {
            reject(message)
            return
        }
        if isHost, sender != incident.originMemberID { reject(message); return }
        noteReceived(message.key)
        receivedIncident = incident
        receivedIncidentIsNew = applyEmergency(incident)
    }

    private func validSource(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID) -> Bool {
        guard message.key.roomID == roomID, message.key.membershipID == membershipByPeer[sender],
              message.key.attachmentID == attachmentByPeer[sender] else { return false }
        return isHost || sender == .host
    }

    private func receiveHeartbeat(_ message: MatchRoomMultilinkMessage,
                                  from sender: MatchRoomMemberID, at now: TimeInterval) {
        guard case .heartbeat(let heartbeat) = message.payload,
              heartbeat.attachmentID == message.key.attachmentID,
              heartbeat.revision == message.revision,
              heartbeat.stateFingerprint == message.stateFingerprint else { reject(message); return }
        // 心跳不经普通裁决，但它的 messageID 属于该序列，要计入已到达区间
        noteReceived(message.key)
        if let highWater = heartbeatHighWaterByPeer[sender],
           highWater.attachment == heartbeat.attachmentID, heartbeat.sequence <= highWater.sequence {
            if heartbeat.sequence == highWater.sequence { duplicateMessageCount += 1 } else { staleMessageCount += 1 }
            return
        }
        heartbeatHighWaterByPeer[sender] = (heartbeat.attachmentID, heartbeat.sequence)
        latestHeartbeatByPeer[sender] = heartbeat
        guard heartbeat.echoAttachmentID == attachmentID, let echoSequence = heartbeat.echoSequence,
              let issuedAt = issuedHeartbeats[echoSequence], now >= issuedAt,
              now - issuedAt <= timings.proofLifetime else { return }
        lastFreshPeerAt[sender] = now
        presenceByPeer[sender] = .online
        freshHeartbeatCount += 1
        peerConfirmedState[sender] = MatchRoomMultilinkConfirmedState(heartbeat)
        // 新鲜证明通过后才核对状态，且方向有别（ADR-0031 §2 信封表、状态机 §1）：
        // 成员核对房主心跳时，房主是权威，确认的状态与已采纳权威状态不一致就失能中止；
        // 房主收到成员心跳时，成员携带的 revision 只是它上次采纳的版本，多链路并发下落后一拍属正常在途，
        // 只记诊断，不据此停房主本局（#561）。双向新鲜度、身份与回显校验在上面照常执行。
        let stateDisagrees = heartbeat.revision != revision || heartbeat.stateFingerprint != stateFingerprint
        if participatingMatchID != nil, stateDisagrees, !isHost || reintroducesHostHeartbeatJudgeBug {
            enterReconnect("inconsistentState")
        }
    }

    private enum OrdinaryAdmission {
        /// 新消息（按序或窗口内合法乱序）：进入业务新鲜度与 revision 门禁
        case fresh
        /// 重复副本：不再次执行；命令带上首次权威处理结果
        case duplicate(MatchRoomMultilinkCommandResult?)
        /// 同键不同载荷：协议冲突
        case conflict
        /// 窗口外旧消息：只记迟到，不执行
        case late
    }

    /// 取出发送者当前 membership / attachment 的滑动窗口；换了序列就新建一份，旧序列的记录不带入
    @discardableResult
    private func withReplayWindow<R>(matching key: MatchRoomMultilinkMessageKey,
                                     _ body: (inout MatchRoomMultilinkReplayWindow) -> R) -> R {
        let capacity = receivedRangeCapacity
        var window: MatchRoomMultilinkReplayWindow
        if let current = replayWindows[key.senderID], current.matches(key) {
            window = current
        } else {
            window = MatchRoomMultilinkReplayWindow(membershipID: key.membershipID, attachmentID: key.attachmentID,
                                                    receivedRangeCapacity: capacity)
        }
        let result = body(&window)
        replayWindows[key.senderID] = window
        return result
    }

    /// 普通消息进入业务之前的副本裁决（ADR-0031 §2）。窗口、高水位与命令结果都按发送者序列隔离。
    private func admitOrdinary(_ message: MatchRoomMultilinkMessage) -> OrdinaryAdmission {
        let capacity = replayWindowCapacity
        let legacyFIFO = reintroducesEvictedReplayBug
        return withReplayWindow(matching: message.key) { window in
            let messageID = message.key.messageID
            if let entry = window.entries[messageID] {
                return entry.message == message ? .duplicate(entry.commandResult) : .conflict
            }
            if !legacyFIFO, window.isOutsideWindow(messageID, capacity: capacity) {
                // 副本记录已被窗口淘汰：到达过的按重复副本处理；从未到达过的只记迟到，
                // 并登记它已经到达，这样同一条迟到消息的后续副本按重复处理。两种都不执行。
                if !window.received.contains(messageID) {
                    window.noteReceived(messageID, capacity: capacity)
                    return .late
                }
                if let retained = window.retainedCommands[messageID] {
                    return retained.message == message ? .duplicate(retained.commandResult) : .conflict
                }
                return .duplicate(nil)
            }
            if !legacyFIFO, window.received.contains(messageID) {
                // 编号已被别种消息（心跳、急停、握手）用过：同键不同载荷
                return .conflict
            }
            // 新消息：按序到达，或窗口内合法乱序——登记后进入业务新鲜度与 revision 门禁
            window.register(message, capacity: capacity)
            return .fresh
        }
    }

    private func receiveOrdinary(_ message: MatchRoomMultilinkMessage, at now: TimeInterval) {
        switch admitOrdinary(message) {
        case .duplicate(let result):
            duplicateMessageCount += 1
            if let result {
                lastReplayedCommandResult = result
                replayedCommandResultCount += 1
            }
            return
        case .conflict:
            enterReconnect("inconsistentState")
            return
        case .late:
            staleMessageCount += 1
            outsideWindowCount += 1
            return
        case .fresh:
            break
        }
        var outcome = MatchRoomMultilinkCommandResult.Outcome.applied
        defer { recordCommandResult(message, outcome: outcome) }
        if case .state(let state) = message.payload {
            guard state.revision == message.revision, state.fingerprint == message.stateFingerprint else {
                outcome = .conflict
                enterReconnect("inconsistentState")
                return
            }
            if message.revision < revision {
                outcome = .staleRevision
                staleMessageCount += 1
                return
            }
            if message.revision == revision && stateApplicationCount > 0
                && message.stateFingerprint != stateFingerprint {
                outcome = .conflict
                enterReconnect("inconsistentState")
                return
            }
            if message.revision > revision || stateApplicationCount == 0 {
                revision = message.revision
                stateFingerprint = message.stateFingerprint
                participatingMatchID = localAbortReason == nil && state.participants.contains(memberID)
                    ? message.matchID : nil
                currentParticipants = Set(state.participants)
                currentPhase = state.phase
                if let assignment = state.assignments.first(where: { $0.memberID == memberID }) {
                    station = assignment.station
                }
                isReady = state.readyMembers.contains(memberID)
                stateApplicationCount += 1
            }
        }
        if message.kind == .matchStart, participatingMatchID == message.matchID {
            currentPhase = "auto"
        }
        if message.kind == .abort { loseSafety("abortedByHost") }
        acceptedMessageCount += 1
        _ = now
    }

    private func recordCommandResult(_ message: MatchRoomMultilinkMessage, outcome: MatchRoomMultilinkCommandResult.Outcome) {
        guard message.kind.isCommand else { return }
        let result = MatchRoomMultilinkCommandResult(messageID: message.key.messageID, outcome: outcome,
                                                      revision: revision, stateFingerprint: stateFingerprint)
        replayWindows[message.key.senderID]?.recordResult(message, result: result, capacity: commandResultCapacity)
    }

    /// 业务层执行完命令（例如房主处理 Ready 后广播了新状态）时，把首次结果定稿为那时的权威状态
    func settleCommandResult(from sender: MatchRoomMemberID, messageID: UInt64) {
        replayWindows[sender]?.settleResult(messageID: messageID, revision: revision, stateFingerprint: stateFingerprint)
    }

    private func reject(_ message: MatchRoomMultilinkMessage) {
        rejectedMessageCount += 1
        _ = message
    }

    func prepareRejoin() {
        beginAttachment()
        stage = .joining
        isReady = false
        participatingMatchID = nil
    }

    func beginAttachment() {
        attachmentID &+= 1
        nextMessageValue = 1
        nextHeartbeatValue = 1
        issuedHeartbeats.removeAll()
        heartbeatHighWaterByPeer.removeAll()
        latestHeartbeatByPeer.removeAll()
    }

    func loseSafety(_ reason: String) {
        localAbortReason = reason
        participatingMatchID = nil
        isReady = false
    }

    func enterReconnect(_ reason: String) {
        loseSafety(reason)
        if !isHost { stage = .waitingReconnect }
        presenceByPeer[.host] = .unknown
    }
}
