import Foundation

// MARK: - 联机房间全场急停语义状态机（ADR-0031 P4 纯协议域核心）
//
// 本文件只承载纯协议域的急停事件验证、独立去重历史、重连补送与对端安全视图：
// - 只依赖 Foundation，零套接字、零线程、零控制字、零机器人客户端、零安全门引用；
// - 独立于普通 messageID、revision、Ready、站位、倒计时与局次过滤；
// - 不定义线缆编解码格式（由 MSRM v2 协议层负责），仅定义安全事件语义与适配边界；
// - 严禁提供任何远程复位、远程解除锁存或远程强制激活入口。

/// 成员在单间房间生命周期内的 128 位随机身份（ADR-0031）。
/// 断线重连保持不变；用双 UInt64 定长存储，避免跨平台 UUID 序列化与精度差异。
public struct MatchRoomMembershipID: Sendable, Hashable, CustomStringConvertible {
    public let high: UInt64
    public let low: UInt64

    public static let zero = MatchRoomMembershipID(high: 0, low: 0)

    public init(high: UInt64, low: UInt64) {
        self.high = high
        self.low = low
    }

    public init(uuid: UUID) {
        let raw = uuid.uuid
        let bytes: [UInt8] = [
            raw.0, raw.1, raw.2, raw.3, raw.4, raw.5, raw.6, raw.7,
            raw.8, raw.9, raw.10, raw.11, raw.12, raw.13, raw.14, raw.15,
        ]
        self.high = Self.readUInt64BE(bytes, offset: 0)
        self.low = Self.readUInt64BE(bytes, offset: 8)
    }

    public init?(bytes: [UInt8]) {
        guard bytes.count == 16 else { return nil }
        self.high = Self.readUInt64BE(bytes, offset: 0)
        self.low = Self.readUInt64BE(bytes, offset: 8)
    }

    public init?(uuidString: String) {
        guard let parsed = UUID(uuidString: uuidString) else { return nil }
        self.init(uuid: parsed)
    }

    public var isZero: Bool { high == 0 && low == 0 }

    /// 大端 16 字节规范编码（供 MSRM v2 线缆层对接）。
    public var bytes: [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        for index in 0..<8 {
            out[index] = UInt8((high >> UInt64((7 - index) * 8)) & 0xFF)
            out[8 + index] = UInt8((low >> UInt64((7 - index) * 8)) & 0xFF)
        }
        return out
    }

    /// 小写规范 UUID 字符串（供后端只读 JSON 契约使用）。
    public var uuidString: String {
        let raw = bytes
        let hex = raw.map { byte in
            let hi = Self.hexDigit(byte >> 4)
            let lo = Self.hexDigit(byte & 0x0F)
            return "\(hi)\(lo)"
        }
        return [
            hex[0..<4].joined(),
            hex[4..<6].joined(),
            hex[6..<8].joined(),
            hex[8..<10].joined(),
            hex[10..<16].joined(),
        ].joined(separator: "-")
    }

    public var description: String { uuidString }

    private static func readUInt64BE(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        return value
    }

    private static func hexDigit(_ nibble: UInt8) -> Character {
        let table: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
        return table[Int(nibble & 0x0F)]
    }
}

/// 房间链路类型（与 ADR-0031 多路语义对齐）。
public enum MatchRoomEmergencyLinkKind: String, Sendable, Hashable, CaseIterable {
    case ethernet
    case wifi
    case bluetooth
}

/// 全场急停的独立事件键（ADR-0031）：
/// `(roomID, originMemberID, originMembershipID, incidentSequence)`。
/// `incidentSequence` 在发起成员的本次房间生命周期内从 1 起单调递增，
/// 完全独立于普通 `messageID`、`revision`、`attachmentID`、`matchID`、站位与 Ready 状态。
public struct MatchRoomEmergencyIncident: Sendable, Hashable, CustomStringConvertible {
    public let roomID: MatchRoomID
    public let originMemberID: MatchRoomMemberID
    public let originMembershipID: MatchRoomMembershipID
    public let incidentSequence: UInt64

    public init(roomID: MatchRoomID,
                originMemberID: MatchRoomMemberID,
                originMembershipID: MatchRoomMembershipID,
                incidentSequence: UInt64) {
        self.roomID = roomID
        self.originMemberID = originMemberID
        self.originMembershipID = originMembershipID
        self.incidentSequence = incidentSequence
    }

    /// 结构合法性：房间号、成员号、128 位成员生命周期号与事件序号均须非零。
    public var isValid: Bool {
        roomID.rawValue != 0
            && originMemberID.rawValue >= 1
            && !originMembershipID.isZero
            && incidentSequence >= 1
    }

    public var description: String {
        "emergency(room=\(roomID.rawValue), origin=\(originMemberID.rawValue), seq=\(incidentSequence))"
    }
}

/// 经传输/汇聚层来源关联后交付给安全事件状态机的入站急停信封。
/// `transportSenderID` 与 `transportMembershipID` 必须来自已建立关联的传输链路，
/// 不得仅信任载荷内自报身份。
public struct MatchRoomEmergencyEnvelope: Sendable, Hashable {
    public let envelopeRoomID: MatchRoomID
    public let transportSenderID: MatchRoomMemberID
    public let transportMembershipID: MatchRoomMembershipID
    public let attachmentID: UInt64
    public let linkKind: MatchRoomEmergencyLinkKind
    public let incident: MatchRoomEmergencyIncident
    /// 普通消息序号与版本号仅作诊断记录，绝不用于过滤有效急停。
    public let ordinaryMessageID: UInt64?
    public let ordinaryRevision: UInt64?
    public let isReconnectReplay: Bool

    public init(envelopeRoomID: MatchRoomID,
                transportSenderID: MatchRoomMemberID,
                transportMembershipID: MatchRoomMembershipID,
                attachmentID: UInt64,
                linkKind: MatchRoomEmergencyLinkKind,
                incident: MatchRoomEmergencyIncident,
                ordinaryMessageID: UInt64? = nil,
                ordinaryRevision: UInt64? = nil,
                isReconnectReplay: Bool = false) {
        self.envelopeRoomID = envelopeRoomID
        self.transportSenderID = transportSenderID
        self.transportMembershipID = transportMembershipID
        self.attachmentID = attachmentID
        self.linkKind = linkKind
        self.incident = incident
        self.ordinaryMessageID = ordinaryMessageID
        self.ordinaryRevision = ordinaryRevision
        self.isReconnectReplay = isReconnectReplay
    }
}

/// 无效急停信封的明确拒绝原因（fail-closed：拒绝时零状态变化、零锁存、零转发）。
public enum MatchRoomEmergencyRejection: String, Sendable, Hashable, CaseIterable {
    case notInRoom
    case sessionDestroyed
    case roomMismatch
    case invalidIncident
    case hostSpoofedFromNetwork
    case memberRelayForbidden
    case untrustedSender
    case membershipMismatch
}

/// 急停事件向外发出的纯值意图（由适配层在完成本机锁存与安全失能之后、于锁外交给多路传输层）。
public enum MatchRoomEmergencyOutbound: Sendable, Hashable {
    /// 成员向房主全部可用链路发送急停事件。
    case sendToHost(MatchRoomEmergencyIncident)
    /// 房主向全部在房成员的全部可用链路转发急停事件。
    case relayToMembers(MatchRoomEmergencyIncident, targets: [MatchRoomMemberID])
    /// 重连确认后，房主向刚接回的成员补送仍有效的急停事件。
    case replayToMember(MatchRoomEmergencyIncident, memberID: MatchRoomMemberID)
}

/// 急停状态机单步动作列表。约定顺序即安全执行顺序：
/// `.applyLocalLatch` 永远严格排在任何 `.dispatch` 之前。
public enum MatchRoomEmergencyAction: Sendable, Hashable {
    /// 首个有效事件到达或本机发起：立即通知本机安全适配层执行锁存、失能与本局中止。
    case applyLocalLatch(MatchRoomEmergencyIncident)
    /// 本机安全输出完成后，交给多路传输层的出站意图。
    case dispatch(MatchRoomEmergencyOutbound)
    /// 当前完全断链/分区：本机已锁存并保留历史，待重连确认后补送（绝不伪造远端已送达）。
    case deferUntilReconnect(MatchRoomEmergencyIncident)
    /// 已见过的重复事件：不重复产生状态变化，绝不解除锁存。
    case duplicateIgnored(MatchRoomEmergencyIncident)
    /// 校验未通过的无效事件。
    case rejected(MatchRoomEmergencyRejection)
}

/// 房间急停能力的会话阶段。
public enum MatchRoomEmergencySessionStage: String, Sendable, Hashable {
    /// 不在房间内。
    case outside
    /// 正在入房握手（尚未成功，尚无房间归属）。
    case joining
    /// 建房或入房已成功：全场急停能力立即就绪（不依赖站位、Ready、倒计时或开赛）。
    case inRoom
    /// 全部房间链路已丢失、仍保留房间身份等待重连：本机急停仍可立即触发并保留待补送历史。
    case reconnecting
    /// 房间对象已销毁或已退房：不再接受旧房间事件；本机既有急停锁存不受影响。
    case destroyed
}

/// 后端只读契约中的成员急停态（对齐 ADR-0031 UI 数据契约）。
public enum MatchRoomEmergencyPeerState: String, Sendable, Hashable {
    case latched
    case notLatched
    case unknown
}

/// 急停状态证据来源（严禁将断联、分区或猜测伪装成远端已执行）。
public enum MatchRoomEmergencyEvidence: String, Sendable, Hashable {
    case localDirect
    case hostReport
    case staleReport
    case unavailable
}

/// 单个成员的只读急停视图（非权威清除手段：对端上报的 notLatched 仅作展示，绝不解除本机锁存）。
public struct MatchRoomPeerEmergencyView: Codable, Sendable, Hashable {
    public var memberID: UInt32
    public var state: String
    public var evidence: String
    public var originMemberID: UInt32?
    /// 十进制字符串，避免 JavaScript 53 位精度截断。
    public var incidentSequence: String?

    public init(memberID: UInt32,
                state: MatchRoomEmergencyPeerState,
                evidence: MatchRoomEmergencyEvidence,
                originMemberID: UInt32? = nil,
                incidentSequence: UInt64? = nil) {
        self.memberID = memberID
        self.state = state.rawValue
        self.evidence = evidence.rawValue
        self.originMemberID = originMemberID
        self.incidentSequence = incidentSequence.map(String.init)
    }
}

/// 纯协议域的全场急停状态机（ADR-0031 `MatchRoomSafetyIncident`）。
///
/// 关键不变量：
/// 1. 建房或入房成功即具备全场急停能力，不检查站位、Ready、倒计时、开赛或参赛名单。
/// 2. 首个有效事件立即产出 `.applyLocalLatch`，严格排在任何 `.dispatch` 之前。
/// 3. 完全独立于普通 `messageID` 与 `revision`，高普通序号不会吞掉低序号急停。
/// 4. 去重历史在整个房间生命周期内保留，不因本机人工复位而清空。
/// 5. 没有任何远程复位、清除急停或强制激活方法。
public struct MatchRoomSafetyIncidentEngine: Sendable {
    public static let defaultMaxRetainedIncidents = 4_096

    public private(set) var stage: MatchRoomEmergencySessionStage = .outside
    public private(set) var roomID: MatchRoomID?
    public private(set) var localMemberID: MatchRoomMemberID?
    public private(set) var localMembershipID: MatchRoomMembershipID?
    public private(set) var hostMembershipID: MatchRoomMembershipID?
    public private(set) var attachmentID: UInt64 = 0

    /// 已知在房成员的生命周期标识表（用于校验来源与成员身份，不要求已分配站位或已 Ready）。
    public private(set) var memberMemberships: [MatchRoomMemberID: MatchRoomMembershipID] = [:]
    /// 当前被判定在线的远端成员（房主转发目标集合）。
    public private(set) var onlineMembers: Set<MatchRoomMemberID> = []
    /// 对端自报的只读急停展示视图（绝不作为本机解锁依据）。
    public private(set) var peerViews: [MatchRoomMemberID: MatchRoomPeerEmergencyView] = [:]

    /// 本房间内已处理过的唯一急停事件集合（本机人工复位绝不清空）。
    public private(set) var seenIncidents: Set<MatchRoomEmergencyIncident> = []
    /// 房主保留的全房间有效急停历史（重连补送用，保持到达顺序）。
    public private(set) var retainedRoomIncidents: [MatchRoomEmergencyIncident] = []
    /// 本机作为发起方保留的急停历史（分区/断链后重连补送用）。
    public private(set) var originatedIncidents: [MatchRoomEmergencyIncident] = []

    /// 诊断统计。
    public private(set) var acceptedIncidentCount: Int = 0
    public private(set) var duplicateIncidentCount: Int = 0
    public private(set) var rejectedIncidentCount: Int = 0

    private var seenIncidentOrder: [MatchRoomEmergencyIncident] = []
    private var nextIncidentSequence: UInt64 = 1
    private let maxRetainedIncidents: Int

    public init(maxRetainedIncidents: Int = MatchRoomSafetyIncidentEngine.defaultMaxRetainedIncidents) {
        self.maxRetainedIncidents = max(1, maxRetainedIncidents)
    }

    public var isHost: Bool { localMemberID == .host }

    /// 全场急停是否已就绪：建房或入房成功后即生效，直到房间销毁。
    public var isRoomEmergencyArmed: Bool {
        stage == .inRoom || stage == .reconnecting
    }

    // MARK: 房间生命周期接入

    public mutating func beginJoining() {
        guard stage == .outside || stage == .destroyed else { return }
        stage = .joining
    }

    /// 房主建房成功：立即具备全场急停能力（不依赖站位、Ready、倒计时或开赛）。
    public mutating func activateHost(roomID: MatchRoomID,
                                      membershipID: MatchRoomMembershipID,
                                      attachmentID: UInt64 = 1) {
        precondition(roomID.rawValue != 0 && !membershipID.isZero)
        resetForNewRoom()
        self.stage = .inRoom
        self.roomID = roomID
        self.localMemberID = .host
        self.localMembershipID = membershipID
        self.hostMembershipID = membershipID
        self.attachmentID = max(1, attachmentID)
        self.memberMemberships[.host] = membershipID
    }

    /// 成员入房成功：立即具备全场急停能力（不依赖站位、Ready、倒计时或开赛）。
    public mutating func activateMember(roomID: MatchRoomID,
                                        memberID: MatchRoomMemberID,
                                        membershipID: MatchRoomMembershipID,
                                        hostMembershipID: MatchRoomMembershipID,
                                        attachmentID: UInt64 = 1) {
        precondition(roomID.rawValue != 0 && memberID.rawValue > 1 && !membershipID.isZero && !hostMembershipID.isZero)
        resetForNewRoom()
        self.stage = .inRoom
        self.roomID = roomID
        self.localMemberID = memberID
        self.localMembershipID = membershipID
        self.hostMembershipID = hostMembershipID
        self.attachmentID = max(1, attachmentID)
        self.memberMemberships[.host] = hostMembershipID
        self.memberMemberships[memberID] = membershipID
        self.onlineMembers.insert(.host)
        self.peerViews[.host] = MatchRoomPeerEmergencyView(memberID: MatchRoomMemberID.host.rawValue,
                                                           state: .unknown, evidence: .unavailable)
    }

    /// 登记或更新房间成员生命周期标识（例如新成员成功入房或快照同步）。
    public mutating func registerPeer(memberID: MatchRoomMemberID,
                                      membershipID: MatchRoomMembershipID,
                                      online: Bool = true) {
        guard isRoomEmergencyArmed, memberID != localMemberID, !membershipID.isZero else { return }
        memberMemberships[memberID] = membershipID
        if online {
            onlineMembers.insert(memberID)
        } else {
            onlineMembers.remove(memberID)
        }
        if peerViews[memberID] == nil {
            peerViews[memberID] = MatchRoomPeerEmergencyView(memberID: memberID.rawValue,
                                                             state: .unknown, evidence: .unavailable)
        }
    }

    /// 标记对端离线（全部链路丢失但身份仍在保留期内）：
    /// 保留 `memberMemberships` 以便重连补送，同时如实降级对端急停视图（绝不伪造已急停或已解除）。
    public mutating func markPeerOffline(_ memberID: MatchRoomMemberID) {
        guard memberID != localMemberID else { return }
        onlineMembers.remove(memberID)
        downgradePeerViewOnLinkLoss(memberID)
    }

    /// 成员离房、被踢或保留到期：彻底移除其身份与转发资格。
    public mutating func removePeer(_ memberID: MatchRoomMemberID) {
        guard memberID != localMemberID else { return }
        onlineMembers.remove(memberID)
        memberMemberships.removeValue(forKey: memberID)
        peerViews.removeValue(forKey: memberID)
    }

    // MARK: 急停发起与接收

    /// 本机按下 Space 触发全场急停。
    /// 建房或入房成功后（含分区/等待重连期间）始终允许发起，不检查站位、Ready、倒计时或开赛。
    /// 返回动作序列严格保证 `.applyLocalLatch` 为第一项，随后才是网络发送或分区挂起。
    public mutating func originateLocalEmergency() -> [MatchRoomEmergencyAction] {
        guard isRoomEmergencyArmed, let roomID, let localMemberID, let localMembershipID else {
            rejectedIncidentCount += 1
            return [.rejected(stage == .destroyed ? .sessionDestroyed : .notInRoom)]
        }
        let sequence = nextIncidentSequence
        nextIncidentSequence = nextIncidentSequence == .max ? .max : nextIncidentSequence + 1
        let incident = MatchRoomEmergencyIncident(roomID: roomID,
                                                  originMemberID: localMemberID,
                                                  originMembershipID: localMembershipID,
                                                  incidentSequence: sequence)
        recordSeen(incident, originatedLocally: true)
        acceptedIncidentCount += 1

        var actions: [MatchRoomEmergencyAction] = [.applyLocalLatch(incident)]
        switch stage {
        case .inRoom:
            if isHost {
                let targets = onlineMembers.filter { $0 != .host }.sorted()
                if !targets.isEmpty {
                    actions.append(.dispatch(.relayToMembers(incident, targets: targets)))
                }
            } else {
                actions.append(.dispatch(.sendToHost(incident)))
            }
        case .reconnecting:
            // 完全断链/分区：仅保证本机立即锁存并保留待补送历史，绝不伪造其他成员已收到。
            actions.append(.deferUntilReconnect(incident))
        case .outside, .joining, .destroyed:
            break
        }
        return actions
    }

    /// 处理一条经多路传输层来源关联后交付的急停事件。
    /// - 在普通 `messageID` / `revision` / `Ready` / 局次门禁之前独立裁决；
    /// - 首个有效事件先产出 `.applyLocalLatch`，房主随后再产出 `.dispatch(.relayToMembers(...))`；
    /// - 重复事件产出 `.duplicateIgnored`，不产生额外状态变化，绝不解除锁存；
    /// - 无效事件产出 `.rejected(...)`，零状态变化。
    public mutating func receiveEmergency(_ envelope: MatchRoomEmergencyEnvelope) -> [MatchRoomEmergencyAction] {
        if let failure = validate(envelope) {
            rejectedIncidentCount += 1
            return [.rejected(failure)]
        }
        let incident = envelope.incident
        if seenIncidents.contains(incident) {
            duplicateIncidentCount += 1
            return [.duplicateIgnored(incident)]
        }

        recordSeen(incident, originatedLocally: false)
        acceptedIncidentCount += 1

        // 发起者触发或房主转发过该事件，说明对应来源已处于锁存态（仅作展示，绝不代替本机直接事实）。
        if incident.originMemberID != localMemberID {
            peerViews[incident.originMemberID] = MatchRoomPeerEmergencyView(
                memberID: incident.originMemberID.rawValue,
                state: .latched,
                evidence: .hostReport,
                originMemberID: incident.originMemberID.rawValue,
                incidentSequence: incident.incidentSequence
            )
        }

        var actions: [MatchRoomEmergencyAction] = [.applyLocalLatch(incident)]
        if isHost {
            // 房主在完成本机锁存通知后，向全部在房成员的全部可用链路转发。
            let targets = onlineMembers.filter { $0 != .host }.sorted()
            if !targets.isEmpty {
                actions.append(.dispatch(.relayToMembers(incident, targets: targets)))
            }
        }
        return actions
    }

    // MARK: 断链、重连补送与销毁

    /// 全部房间链路丢失：进入等待重连态，保留本房间去重与补送历史，
    /// 并将所有远端成员的急停视图诚实降级（绝不将失联伪装成远端已急停或已解除）。
    public mutating func markAllLinksLost() {
        guard stage == .inRoom else { return }
        stage = .reconnecting
        onlineMembers.removeAll()
        for peerID in Array(peerViews.keys) {
            downgradePeerViewOnLinkLoss(peerID)
        }
    }

    /// 成员端重连确认成功：恢复 `.inRoom`、换新 `attachmentID`，
    /// 保留既有去重历史，并返回需要优先向房主补送的本机急停事件。
    public mutating func confirmMemberReconnected(newAttachmentID: UInt64) -> [MatchRoomEmergencyOutbound] {
        guard stage == .reconnecting, !isHost else { return [] }
        stage = .inRoom
        attachmentID = max(attachmentID &+ 1, newAttachmentID)
        onlineMembers.insert(.host)
        return originatedIncidents.map { .sendToHost($0) }
    }

    /// 房主端确认某成员重连成功：恢复该成员在线资格，并返回须在普通大厅同步前优先补送的全部急停事件。
    public mutating func confirmHostPeerReconnected(_ memberID: MatchRoomMemberID,
                                                    membershipID: MatchRoomMembershipID) -> [MatchRoomEmergencyOutbound] {
        guard isHost, stage == .inRoom || stage == .reconnecting,
              memberID != .host, memberMemberships[memberID] == membershipID else { return [] }
        if stage == .reconnecting { stage = .inRoom }
        onlineMembers.insert(memberID)
        if peerViews[memberID] == nil {
            peerViews[memberID] = MatchRoomPeerEmergencyView(memberID: memberID.rawValue,
                                                             state: .unknown, evidence: .unavailable)
        }
        return retainedRoomIncidents.map { .replayToMember($0, memberID: memberID) }
    }

    /// 记录经房主带新鲜度转报的对端急停展示状态。
    /// 仅更新只读展示视图，绝不解除本机急停锁存。
    public mutating func recordPeerReportedEmergency(memberID: MatchRoomMemberID,
                                                     state: MatchRoomEmergencyPeerState,
                                                     evidence: MatchRoomEmergencyEvidence,
                                                     originMemberID: UInt32? = nil,
                                                     incidentSequence: UInt64? = nil) {
        guard stage == .inRoom, memberID != localMemberID, memberMemberships[memberID] != nil else { return }
        let safeEvidence: MatchRoomEmergencyEvidence = evidence == .localDirect ? .hostReport : evidence
        peerViews[memberID] = MatchRoomPeerEmergencyView(memberID: memberID.rawValue,
                                                         state: state,
                                                         evidence: safeEvidence,
                                                         originMemberID: originMemberID,
                                                         incidentSequence: incidentSequence)
    }

    /// 销毁房间会话：停止接收旧房间事件、清空成员转发目标；绝不产出任何清除本机锁存的动作。
    public mutating func destroy() {
        stage = .destroyed
        onlineMembers.removeAll()
        for peerID in Array(peerViews.keys) {
            downgradePeerViewOnLinkLoss(peerID)
        }
    }

    /// 当前所有远端成员的只读急停视图（按成员号升序）。
    public func orderedPeerViews() -> [MatchRoomPeerEmergencyView] {
        peerViews.keys.sorted().compactMap { peerViews[$0] }
    }

    // MARK: 内部校验与历史维护

    private func validate(_ envelope: MatchRoomEmergencyEnvelope) -> MatchRoomEmergencyRejection? {
        switch stage {
        case .destroyed:
            return .sessionDestroyed
        case .outside, .joining, .reconnecting:
            return .notInRoom
        case .inRoom:
            break
        }
        guard let roomID, let localMemberID, let localMembershipID, let hostMembershipID else {
            return .notInRoom
        }
        let incident = envelope.incident
        guard incident.isValid else { return .invalidIncident }
        guard envelope.envelopeRoomID == roomID, incident.roomID == roomID else { return .roomMismatch }

        if isHost {
            // 房主绝不接受来自网络、自称发送者是房主的帧。
            guard envelope.transportSenderID != .host else { return .hostSpoofedFromNetwork }
            // 成员只能发起自己的急停，不能冒充或代转他人急停。
            guard envelope.transportSenderID == incident.originMemberID else { return .memberRelayForbidden }
            guard let expectedMembership = memberMemberships[envelope.transportSenderID] else {
                return .untrustedSender
            }
            guard envelope.transportMembershipID == expectedMembership,
                  incident.originMembershipID == expectedMembership else {
                return .membershipMismatch
            }
            return nil
        } else {
            // 成员只接受本房间房主发起或由房主转发的事件，拒绝其他成员的直接伪造转发。
            guard envelope.transportSenderID == .host else { return .memberRelayForbidden }
            guard envelope.transportMembershipID == hostMembershipID else { return .membershipMismatch }
            if incident.originMemberID == .host {
                guard incident.originMembershipID == hostMembershipID else { return .membershipMismatch }
            } else if incident.originMemberID == localMemberID {
                guard incident.originMembershipID == localMembershipID else { return .membershipMismatch }
            } else if let knownOriginMembership = memberMemberships[incident.originMemberID] {
                guard incident.originMembershipID == knownOriginMembership else { return .membershipMismatch }
            }
            // 若新入房成员触发急停且房主转发跑赢普通成员名单快照：已验证传输来源确为本房间权威房主，
            // 且 incident 字段合法（非零 membershipID / 序号 >= 1），按 fail-closed 安全原则立即采纳。
            return nil
        }
    }

    private mutating func recordSeen(_ incident: MatchRoomEmergencyIncident, originatedLocally: Bool) {
        guard seenIncidents.insert(incident).inserted else { return }
        seenIncidentOrder.append(incident)
        retainedRoomIncidents.append(incident)
        if originatedLocally {
            originatedIncidents.append(incident)
        }
        if retainedRoomIncidents.count > maxRetainedIncidents {
            let excess = retainedRoomIncidents.count - maxRetainedIncidents
            retainedRoomIncidents.removeFirst(excess)
        }
        if originatedIncidents.count > maxRetainedIncidents {
            originatedIncidents.removeFirst(originatedIncidents.count - maxRetainedIncidents)
        }
        if seenIncidentOrder.count > maxRetainedIncidents {
            let originatedSet = Set(originatedIncidents)
            while seenIncidentOrder.count > maxRetainedIncidents {
                if let index = seenIncidentOrder.firstIndex(where: { !originatedSet.contains($0) }) {
                    let evicted = seenIncidentOrder.remove(at: index)
                    seenIncidents.remove(evicted)
                } else {
                    let evicted = seenIncidentOrder.removeFirst()
                    seenIncidents.remove(evicted)
                }
            }
        }
    }

    private mutating func downgradePeerViewOnLinkLoss(_ memberID: MatchRoomMemberID) {
        guard let existing = peerViews[memberID] else { return }
        if existing.state == MatchRoomEmergencyPeerState.latched.rawValue {
            // 失联前已观测到锁存：标记为 staleReport，绝不改成 notLatched（不伪造已解除）。
            peerViews[memberID] = MatchRoomPeerEmergencyView(
                memberID: memberID.rawValue,
                state: .latched,
                evidence: .staleReport,
                originMemberID: existing.originMemberID,
                incidentSequence: existing.incidentSequence.flatMap(UInt64.init)
            )
        } else {
            // 失联前未锁存或未知：降级为 unknown / unavailable，绝不伪造已急停，也不伪造仍未锁存。
            peerViews[memberID] = MatchRoomPeerEmergencyView(
                memberID: memberID.rawValue,
                state: .unknown,
                evidence: .unavailable
            )
        }
    }

    private mutating func resetForNewRoom() {
        roomID = nil
        localMemberID = nil
        localMembershipID = nil
        hostMembershipID = nil
        attachmentID = 0
        memberMemberships.removeAll()
        onlineMembers.removeAll()
        peerViews.removeAll()
        seenIncidents.removeAll()
        seenIncidentOrder.removeAll()
        retainedRoomIncidents.removeAll()
        originatedIncidents.removeAll()
        nextIncidentSequence = 1
    }
}

// MARK: - MSRM v2 Stage P1 协议与编解码正式对接（复用 MatchRoomMultilinkCodec，不另造帧格式）

/// 从 MSRM v2 二进制线缆帧解码全场急停事件时的失败原因。
public enum MatchRoomEmergencyWireDecodeError: Error, Equatable, Sendable {
    /// 帧校验合法，但属于普通频道消息而非独立急停事件频道。
    case notEmergencyFrame
    /// 底层 MSRM v2 编解码器拒绝了该帧（魔数、版本、长度、CRC 或字段不合法）。
    case protocolDecodeError(MatchRoomDecodeError)
    /// 急停事件字段不满足非零约束。
    case malformedIncident
}

public extension MatchRoomMembershipID {
    /// 与 MSRM v2 P1 `MatchRoomMultilinkProtocol.MembershipID` 逐字节无损互转。
    init(_ msrm: MatchRoomMultilinkProtocol.MembershipID) {
        self.init(bytes: msrm.bytes)!
    }

    var msrmV2MembershipID: MatchRoomMultilinkProtocol.MembershipID {
        MatchRoomMultilinkProtocol.MembershipID(bytes: bytes)!
    }
}

public extension MatchRoomEmergencyIncident {
    /// 从 MSRM v2 P1 急停事件构造；不满足非零约束时返回 nil。
    init?(_ msrm: MatchRoomMultilinkProtocol.Incident) {
        guard msrm.isWellFormed else { return nil }
        self.init(
            roomID: msrm.roomID,
            originMemberID: msrm.originMemberID,
            originMembershipID: MatchRoomMembershipID(msrm.originMembershipID),
            incidentSequence: msrm.incidentSequence
        )
    }

    var msrmV2Incident: MatchRoomMultilinkProtocol.Incident {
        MatchRoomMultilinkProtocol.Incident(
            roomID: roomID,
            originMemberID: originMemberID,
            originMembershipID: originMembershipID.msrmV2MembershipID,
            incidentSequence: incidentSequence
        )
    }

    /// 直接调用 P1 `MatchRoomMultilinkCodec` 编码标准 MSRM v2 急停线缆帧。
    func encodeMSRMv2WireFrame() throws -> Data {
        try MatchRoomMultilinkCodec.encode(.emergency(msrmV2Incident))
    }
}

public extension MatchRoomEmergencyOutbound {
    /// 出站意图对应的唯一急停事件键。
    var incident: MatchRoomEmergencyIncident {
        switch self {
        case .sendToHost(let inc): return inc
        case .relayToMembers(let inc, _): return inc
        case .replayToMember(let inc, _): return inc
        }
    }

    /// 直接将本机出站急停意图编码为标准 MSRM v2 急停线缆帧。
    func encodeMSRMv2WireFrame() throws -> Data {
        try incident.encodeMSRMv2WireFrame()
    }
}

public extension MatchRoomEmergencyEnvelope {
    /// 直接通过 P1 `MatchRoomMultilinkCodec` 解码并封装为急停入站信封；普通帧与畸形帧严格拒绝。
    static func decodeMSRMv2WireFrame(
        _ data: Data,
        receivedVia link: MatchRoomEmergencyLinkKind,
        deliveredByMemberID: MatchRoomMemberID,
        deliveredByMembershipID: MatchRoomMembershipID,
        attachmentID: UInt64 = 1,
        isReconnectReplay: Bool = false
    ) -> Result<MatchRoomEmergencyEnvelope, MatchRoomEmergencyWireDecodeError> {
        switch MatchRoomMultilinkCodec.decode(data) {
        case .failure(let error):
            return .failure(.protocolDecodeError(error))
        case .success(.ordinary):
            return .failure(.notEmergencyFrame)
        case .success(.emergency(let msrmIncident)):
            guard let incident = MatchRoomEmergencyIncident(msrmIncident) else {
                return .failure(.malformedIncident)
            }
            return .success(MatchRoomEmergencyEnvelope(
                envelopeRoomID: incident.roomID,
                transportSenderID: deliveredByMemberID,
                transportMembershipID: deliveredByMembershipID,
                attachmentID: attachmentID,
                linkKind: link,
                incident: incident,
                isReconnectReplay: isReconnectReplay
            ))
        }
    }
}

public extension MatchRoomEmergencyPeerState {
    init(_ msrm: MatchRoomMultilinkProtocol.EmergencyState) {
        switch msrm {
        case .latched: self = .latched
        case .notLatched: self = .notLatched
        case .unknown: self = .unknown
        }
    }

    var msrmV2EmergencyState: MatchRoomMultilinkProtocol.EmergencyState {
        switch self {
        case .latched: return .latched
        case .notLatched: return .notLatched
        case .unknown: return .unknown
        }
    }
}

public extension MatchRoomEmergencyLinkKind {
    /// 与 MSRM v2 P2 `MatchRoomMultilinkPath.Kind` 1:1 映射。
    init(_ pathKind: MatchRoomMultilinkPath.Kind) {
        switch pathKind {
        case .ethernet: self = .ethernet
        case .wifi: self = .wifi
        case .bluetooth: self = .bluetooth
        }
    }

    var msrmV2PathKind: MatchRoomMultilinkPath.Kind {
        switch self {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .bluetooth: return .bluetooth
        }
    }
}
