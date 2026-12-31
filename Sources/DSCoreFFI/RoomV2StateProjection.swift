import Foundation
import DSCore

// MARK: - ADR-0031 P5：MSRM v2 P2 汇聚器 → RoomV2StateInput 只读投影
//
// 本文件只做一件事：把生产 P2 汇聚器（MatchRoomMultilinkAggregator）的真实快照换算成 P5 输入，
// 再交给 RoomStateViewBuilder.buildFromV2 生成 RoomStateView。全程只读：
// - 不调用汇聚器任何 mutating 接口（含 poll），不建链路、不收发报文、不碰机器人和安全门；
// - 汇聚器不携带的数据（房间码、显示名、设备标识、系统版本、远端安全报告、墙钟时间）由调用方显式提供，
//   缺来源就输出 nil / unknown，不从房间在线、Ready、队号或网络类型推断；
// - 在线性只按心跳回显证明与状态确认期限判定，规则与汇聚器 poll 完全一致（只读镜像），不引入新的超时参数；
// - Ready 只在权威证据有效时输出：成员端房主证据失效后不沿用旧的 readyMembers（#611），只读、不替汇聚器清 Ready；
// - protocolConflict 的 presence 对外映射为 unknown，冲突详情保留在 diagnostics 与链路状态里；
// - 单调时钟只与本机墙钟锚点做差，绝不把单调时间当作 Unix 时间戳输出。

/// 远端成员的身份目录项。P2 汇聚器不保留显示名、设备标识和系统版本，由入房握手层（P3 / 宿主）提供。
public struct RoomV2PeerIdentity: Equatable, Sendable {
    public var displayName: String
    public var deviceID: String?
    public var os: RoomViewOS

    public init(displayName: String, deviceID: String? = nil, os: RoomViewOS = .unknown) {
        self.displayName = displayName
        self.deviceID = deviceID
        self.os = os
    }
}

/// 远端成员最近一次被采纳的安全报告。P2 汇聚器把 `safetyState` 作为 `.accepted` 透传而不保存，由调用方收集后交回。
public struct RoomV2PeerReportInput: Equatable, Sendable {
    public var robot: RoomV2RobotInput?
    public var emergency: RoomV2EmergencyInput?
    /// 报告被采纳的时刻（与汇聚器同一单调时钟）。nil 表示无法按 `reportLifetime` 判定时效。
    public var reportedAt: TimeInterval?

    public init(robot: RoomV2RobotInput?, emergency: RoomV2EmergencyInput?, reportedAt: TimeInterval?) {
        self.robot = robot
        self.emergency = emergency
        self.reportedAt = reportedAt
    }

    /// 由 P1 `SafetyReport` 构造机器人连接与急停锁存态。报告本身不带事件键，
    /// `originMemberID` / `incidentSequence` 需由调用方按已验证的急停事件补上。
    public init(safetyReport: MatchRoomMultilinkProtocol.SafetyReport, at reportedAt: TimeInterval?) {
        let connection: RoomV2RobotInput.Connection
        switch safetyReport.robotConnection {
        case .connected: connection = .connected
        case .disconnected: connection = .disconnected
        case .unknown: connection = .unknown
        }
        let linkKind: RoomV2RobotInput.LinkKind
        switch safetyReport.robotLinkKind {
        case .ethernet: linkKind = .ethernet
        case .wifi: linkKind = .wifi
        case .unknown: linkKind = .unknown
        }
        let state: RoomV2EmergencyInput.State
        switch safetyReport.emergency {
        case .latched: state = .latched
        case .notLatched: state = .notLatched
        case .unknown: state = .unknown
        }
        self.init(robot: RoomV2RobotInput(connection: connection, linkKind: linkKind),
                  emergency: RoomV2EmergencyInput(state: state),
                  reportedAt: reportedAt)
    }
}

/// 投影所需的、汇聚器自身不携带的上下文。全部只读，缺来源的项保持 nil。
public struct RoomV2ProjectionContext: Sendable {
    /// 本机显示名；nil 时输出 `#<memberID>` 占位并记诊断。
    public var localDisplayName: String?
    /// 本机持久随机安装标识（RoomLocalDeviceIdentity）；nil 表示未知。
    public var localDeviceID: String?
    /// 本机实测系统信息（RoomLocalOSDetector）。
    public var localOS: RoomViewOS
    /// 6 位房间码；汇聚器只保留 roomID。nil 时视图输出 null。
    public var roomCode: String?
    /// 墙钟锚点：汇聚器时钟读到 `now` 时对应的 Unix 毫秒。nil 时不输出任何 updatedAtMs。
    public var wallClockMs: UInt64?
    /// 本机机器人连接与本机急停锁存的只读观测（CoreBridge 锁内提供）。必填：没有来源就不该静默显示“未连接”。
    public var localObservation: RoomLocalObservation
    /// 本机急停事件键（本机安全适配层提供，用于 originMemberID / incidentSequence）；nil 表示没有事件键来源。
    public var localEmergency: RoomV2EmergencyInput?
    /// 本机机器人物理介质的可信来源；nil 表示 unknown。
    public var localRobotLinkKind: RoomV2RobotInput.LinkKind?
    /// 远端成员身份目录。
    public var peerDirectory: [MatchRoomMemberID: RoomV2PeerIdentity]
    /// 远端成员最近一次被采纳的安全报告。
    public var peerReports: [MatchRoomMemberID: RoomV2PeerReportInput]
    /// 远端报告的时效上限。尚无核定值，必须由调用方显式提供；nil 表示只按对端在线性判定。
    public var reportLifetime: TimeInterval?

    public init(
        localObservation: RoomLocalObservation,
        localDisplayName: String? = nil,
        localDeviceID: String? = nil,
        localOS: RoomViewOS = .unknown,
        roomCode: String? = nil,
        wallClockMs: UInt64? = nil,
        localEmergency: RoomV2EmergencyInput? = nil,
        localRobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
        peerDirectory: [MatchRoomMemberID: RoomV2PeerIdentity] = [:],
        peerReports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:],
        reportLifetime: TimeInterval? = nil
    ) {
        self.localDisplayName = localDisplayName
        self.localDeviceID = localDeviceID
        self.localOS = localOS
        self.roomCode = roomCode
        self.wallClockMs = wallClockMs
        self.localObservation = localObservation
        self.localEmergency = localEmergency
        self.localRobotLinkKind = localRobotLinkKind
        self.peerDirectory = peerDirectory
        self.peerReports = peerReports
        self.reportLifetime = reportLifetime
    }
}

/// 投影过程中保留的诊断信息。不进入 P5 JSON，供桥接层写日志、测试断言和后续 UI 接入使用。
public enum RoomV2ProjectionDiagnostic: Equatable, Sendable {
    /// 汇聚器时钟读数不是有限值，视图退回 idle。
    case invalidClock
    /// 汇聚器尚未采纳任何权威状态，视图退回 idle。
    case noAuthoritativeState
    /// 房间对象已因协议冲突终结；confirmedState 是终止前最后采纳的状态。
    case roomTerminated(MatchRoomMultilinkAbortReason)
    /// 成员端到房主的证据失效，全部远端状态按契约退化。reason 为 nil 表示汇聚器此前已判离线、快照不携带原因。
    case hostUnreachable(MatchRoomMultilinkAbortReason?)
    /// 成员端房主 presence 无法确认：状态指纹不一致、协议冲突，或本机还没有房主快照。
    case hostPresenceUnconfirmed
    /// 对端 presence 为 protocolConflict，对外映射为 unknown。
    case presenceProtocolConflict(MatchRoomMemberID)
    /// 对端 presence 为 unknown：心跳新鲜但状态指纹与已采纳权威状态不一致。
    case presenceUnconfirmed(MatchRoomMemberID)
    /// 对端已失联。reason 为 nil 表示汇聚器此前已判离线、快照不携带原因；非 nil 表示由只读在线性判定得出。
    case peerOffline(MatchRoomMemberID, reason: MatchRoomMultilinkAbortReason?)
    /// 成员端对非房主成员没有直接观测来源（星形拓扑：成员只连房主）。
    case peerNotObservable(MatchRoomMemberID)
    /// 没有该远端成员的身份目录项，显示名使用 `#<memberID>` 占位，设备标识与系统版本保持未知。
    case peerIdentityUnavailable(MatchRoomMemberID)
    /// 未提供本机显示名，显示名使用 `#<memberID>` 占位。
    case localIdentityUnavailable
    /// 在线对端尚无被采纳的安全报告，机器人与急停保持 unknown / unavailable。
    case peerReportUnavailable(MatchRoomMemberID)
    /// 远端报告已不再可信（对端失联、presence 无法确认，或超过 reportLifetime），退化为 unknown + 最后已知值。
    case peerReportExpired(MatchRoomMemberID)
    /// 一条房间路径处于 protocolConflict。
    case linkProtocolConflict(memberID: MatchRoomMemberID, kind: MatchRoomMultilinkPath.Kind, instanceID: UInt64)
    /// 权威状态的站位列表里没有本机；本机条目按本机快照补入。
    case localIdentityAbsentFromAuthority
    /// 未提供墙钟锚点，视图内所有 updatedAtMs 为 null。
    case wallClockUnavailable
}

/// 一次只读投影的结果。
public struct RoomV2Projection: Sendable {
    /// 交给 `RoomStateViewBuilder.buildFromV2` 的 P5 输入；没有权威状态时为 nil。
    public let input: RoomV2StateInput?
    /// 最终 P5 视图（schemaVersion = 2）。
    public let view: RoomStateView
    /// 成员端观察到的房主证据是否仍然有效；房主端恒为 true。
    public let hostFresh: Bool
    public let diagnostics: [RoomV2ProjectionDiagnostic]
}

/// 把生产 P2 汇聚器或 P3 适配器只读快照投影为 P5 只读状态。全部入口均为纯只读函数，不改变汇聚器或适配器状态。
public enum RoomV2StateProjector {
    /// - Parameters:
    ///   - aggregator: 生产 P2 汇聚器（值语义，本函数只读）。
    ///   - now: 与汇聚器同一注入时钟的当前读数。
    ///   - context: 汇聚器不携带的本机上下文与远端报告。
    public static func project(_ aggregator: MatchRoomMultilinkAggregator,
                               at now: TimeInterval,
                               context: RoomV2ProjectionContext) -> RoomV2Projection {
        let source = ProjectionSource(
            roomID: aggregator.roomID,
            localMemberID: aggregator.localMemberID,
            confirmedState: aggregator.confirmedState,
            terminationReason: aggregator.terminatedReason,
            timings: aggregator.timings,
            localSnapshot: aggregator.localSnapshot,
            peerSnapshot: { aggregator.peerSnapshot(for: $0) },
            pathSnapshots: { aggregator.pathSnapshots(for: $0) }
        )
        return project(source: source, at: now, context: context)
    }

    /// 把 P3 适配器单锁原子采集的只读快照投影为 P5 状态。
    /// 自动合入快照中的 `roomCode`、本机显示名与握手阶段记录的远端显示名（`context` 显式给出的字段优先）。
    /// 快照里的 `now` 为适配器单调时钟读数，只用于在线性与时效判定，绝不写入 `updatedAtMs`（#583）。
    public static func project(_ snapshot: MatchRoomMultilinkProjectionSnapshot,
                               context: RoomV2ProjectionContext) -> RoomV2Projection {
        let source = ProjectionSource(
            roomID: snapshot.roomID,
            localMemberID: snapshot.localMemberID,
            confirmedState: snapshot.confirmedState,
            terminationReason: snapshot.terminationReason,
            timings: snapshot.timings,
            localSnapshot: snapshot.localSnapshot,
            peerSnapshot: { snapshot.peerSnapshots[$0] },
            pathSnapshots: { snapshot.pathSnapshots[$0] ?? [] }
        )
        let resolvedContext = mergedContext(base: context, snapshot: snapshot)
        return project(source: source, at: snapshot.now, context: resolvedContext)
    }

    /// 从 P3 房主适配器单锁原子采样并投影为 P5 只读状态（零写入、不调用 `poll`）。
    public static func project(hostAdapter: MatchRoomMultilinkHostAdapter,
                               context: RoomV2ProjectionContext) -> RoomV2Projection {
        project(hostAdapter.projectionSnapshot(), context: context)
    }

    /// 从 P3 房主适配器单锁原子采样并投影为 P5 只读状态（零写入、不调用 `poll`）。
    public static func project(
        hostAdapter: MatchRoomMultilinkHostAdapter,
        localObservation: RoomLocalObservation,
        localDisplayName: String? = nil,
        localDeviceID: String? = nil,
        localOS: RoomViewOS = .unknown,
        wallClockMs: UInt64? = nil,
        localEmergency: RoomV2EmergencyInput? = nil,
        localRobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
        peerDirectory: [MatchRoomMemberID: RoomV2PeerIdentity] = [:],
        peerReports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:],
        reportLifetime: TimeInterval? = nil
    ) -> RoomV2Projection {
        let snapshot = hostAdapter.projectionSnapshot()
        let context = RoomV2ProjectionContext(
            localObservation: localObservation,
            localDisplayName: localDisplayName,
            localDeviceID: localDeviceID,
            localOS: localOS,
            roomCode: snapshot.roomCode.rawValue,
            wallClockMs: wallClockMs,
            localEmergency: localEmergency,
            localRobotLinkKind: localRobotLinkKind,
            peerDirectory: peerDirectory,
            peerReports: peerReports,
            reportLifetime: reportLifetime
        )
        return project(snapshot, context: context)
    }

    /// 从 P3 成员适配器单锁原子采样并投影为 P5 只读状态（零写入、不调用 `poll`）。
    public static func project(memberAdapter: MatchRoomMultilinkMemberAdapter,
                               context: RoomV2ProjectionContext) -> RoomV2Projection {
        project(memberAdapter.projectionSnapshot(), context: context)
    }

    /// 从 P3 成员适配器单锁原子采样并投影为 P5 只读状态（零写入、不调用 `poll`）。
    public static func project(
        memberAdapter: MatchRoomMultilinkMemberAdapter,
        localObservation: RoomLocalObservation,
        localDisplayName: String? = nil,
        localDeviceID: String? = nil,
        localOS: RoomViewOS = .unknown,
        wallClockMs: UInt64? = nil,
        localEmergency: RoomV2EmergencyInput? = nil,
        localRobotLinkKind: RoomV2RobotInput.LinkKind? = nil,
        peerDirectory: [MatchRoomMemberID: RoomV2PeerIdentity] = [:],
        peerReports: [MatchRoomMemberID: RoomV2PeerReportInput] = [:],
        reportLifetime: TimeInterval? = nil
    ) -> RoomV2Projection {
        let snapshot = memberAdapter.projectionSnapshot()
        let context = RoomV2ProjectionContext(
            localObservation: localObservation,
            localDisplayName: localDisplayName,
            localDeviceID: localDeviceID,
            localOS: localOS,
            roomCode: snapshot.roomCode.rawValue,
            wallClockMs: wallClockMs,
            localEmergency: localEmergency,
            localRobotLinkKind: localRobotLinkKind,
            peerDirectory: peerDirectory,
            peerReports: peerReports,
            reportLifetime: reportLifetime
        )
        return project(snapshot, context: context)
    }

    // MARK: 私有：统一投影核心、在线性、链路与成员条目

    private struct ProjectionSource {
        let roomID: MatchRoomID?
        let localMemberID: MatchRoomMemberID?
        let confirmedState: MatchRoomMultilinkProtocol.State?
        let terminationReason: MatchRoomMultilinkAbortReason?
        let timings: MatchRoomMultilinkAggregator.Timings
        let localSnapshot: MatchRoomMultilinkPeerSnapshot?
        let peerSnapshot: (MatchRoomMemberID) -> MatchRoomMultilinkPeerSnapshot?
        let pathSnapshots: (MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot]
    }

    private static func mergedContext(base: RoomV2ProjectionContext,
                                      snapshot: MatchRoomMultilinkProjectionSnapshot) -> RoomV2ProjectionContext {
        var merged = base
        if merged.roomCode == nil {
            merged.roomCode = snapshot.roomCode.rawValue
        }
        let explicitLocal = merged.localDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if explicitLocal == nil || explicitLocal?.isEmpty == true {
            merged.localDisplayName = snapshot.localDisplayName
                ?? snapshot.localMemberID.flatMap { snapshot.memberDisplayNames[$0] }
        }
        for (memberID, displayName) in snapshot.memberDisplayNames where memberID != snapshot.localMemberID {
            let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if var existing = merged.peerDirectory[memberID] {
                if existing.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    existing.displayName = displayName
                    merged.peerDirectory[memberID] = existing
                }
            } else {
                merged.peerDirectory[memberID] = RoomV2PeerIdentity(
                    displayName: displayName,
                    deviceID: nil,
                    os: .unknown
                )
            }
        }
        return merged
    }

    private static func project(source: ProjectionSource,
                                at now: TimeInterval,
                                context: RoomV2ProjectionContext) -> RoomV2Projection {
        var diagnostics: [RoomV2ProjectionDiagnostic] = []
        guard now.isFinite else {
            diagnostics.append(.invalidClock)
            return RoomV2Projection(input: nil, view: .idle, hostFresh: false, diagnostics: diagnostics)
        }
        guard let state = source.confirmedState,
              let roomID = source.roomID,
              let localID = source.localMemberID else {
            diagnostics.append(.noAuthoritativeState)
            return RoomV2Projection(input: nil, view: .idle, hostFresh: false, diagnostics: diagnostics)
        }
        if let reason = source.terminationReason { diagnostics.append(.roomTerminated(reason)) }
        if context.wallClockMs == nil { diagnostics.append(.wallClockUnavailable) }

        var memberIDs = state.assignments.map(\.memberID)
        if !memberIDs.contains(localID) {
            memberIDs.append(localID)
            memberIDs.sort()
            diagnostics.append(.localIdentityAbsentFromAuthority)
        }

        // 房主证据：房主端恒有效；成员端只看本机到房主的只读在线性。
        let hostFresh: Bool
        if localID == .host {
            hostFresh = true
        } else if let host = source.peerSnapshot(.host) {
            switch liveness(host, links: source.pathSnapshots(.host),
                            timings: source.timings, now: now) {
            case .live:
                hostFresh = true
            case .offline(let reason):
                hostFresh = false
                diagnostics.append(.hostUnreachable(reason))
            case .unconfirmed, .conflict:
                hostFresh = false
                diagnostics.append(.hostPresenceUnconfirmed)
            }
        } else {
            hostFresh = false
            diagnostics.append(.hostPresenceUnconfirmed)
        }

        let members = memberIDs.map { memberID in
            memberInput(memberID, memberIDs: memberIDs, state: state, source: source, localID: localID,
                        hostFresh: hostFresh, now: now, context: context, diagnostics: &diagnostics)
        }

        let input = RoomV2StateInput(
            roomID: roomID.rawValue,
            roomCode: context.roomCode ?? "",
            hostMemberID: MatchRoomMemberID.host.rawValue,
            localMemberID: localID.rawValue,
            revision: state.revision,
            updatedAtMs: context.wallClockMs,
            hostFresh: hostFresh,
            members: members,
            localObservation: context.localObservation
        )
        return RoomV2Projection(input: input, view: RoomStateViewBuilder.buildFromV2(input),
                                hostFresh: hostFresh, diagnostics: diagnostics)
    }

    /// 与 `MatchRoomMultilinkAggregator.poll` 同一套失联规则，但只读、不改状态。
    /// 汇聚器此前已判离线的对端快照不携带原因，reason 为 nil。
    private enum Liveness {
        case live
        case offline(MatchRoomMultilinkAbortReason?)
        case unconfirmed
        case conflict
    }

    private static func liveness(_ snapshot: MatchRoomMultilinkPeerSnapshot,
                                 links: [MatchRoomMultilinkPath.Snapshot],
                                 timings: MatchRoomMultilinkAggregator.Timings,
                                 now: TimeInterval) -> Liveness {
        switch snapshot.presence {
        case .protocolConflict: return .conflict
        case .unknown: return .unconfirmed
        case .offline: return .offline(nil)
        case .online: break
        }
        if !links.contains(where: { $0.state == .available }) { return .offline(.allLinksLost) }
        guard let fresh = snapshot.lastFreshPeerAt, !(now < fresh) else { return .offline(.heartbeatExpired) }
        if now - fresh >= timings.peerTimeout { return .offline(.heartbeatExpired) }
        guard let stateAt = snapshot.lastStateAt, !(now < stateAt) else { return .offline(.stateUnconfirmed) }
        if now - stateAt >= timings.stateConfirmationTimeout { return .offline(.stateUnconfirmed) }
        return .live
    }

    /// 同一对端同一类型链路只保留一条：取状态最好的那一代实例，被替换的旧实例不再对外呈现。
    private static func collapsedLinks(_ paths: [MatchRoomMultilinkPath.Snapshot],
                                       peerMemberID: MatchRoomMemberID,
                                       diagnostics: inout [RoomV2ProjectionDiagnostic]) -> [RoomV2LinkInput] {
        for path in paths where path.state == .protocolConflict {
            diagnostics.append(.linkProtocolConflict(memberID: path.link.memberID, kind: path.link.kind,
                                                     instanceID: path.link.instanceID))
        }
        return MatchRoomMultilinkPath.Kind.allCases.compactMap { kind -> RoomV2LinkInput? in
            let sameKind = paths.filter { $0.link.kind == kind }
            guard let best = sameKind.min(by: { lhs, rhs in
                let lhsRank = (linkStateRank[lhs.state] ?? Int.max, lhs.link.instanceID)
                let rhsRank = (linkStateRank[rhs.state] ?? Int.max, rhs.link.instanceID)
                return lhsRank.0 != rhsRank.0 ? lhsRank.0 < rhsRank.0 : lhsRank.1 < rhsRank.1
            }) else { return nil }
            return RoomV2LinkInput(peerMemberID: peerMemberID.rawValue, kind: linkKind(best.link.kind),
                                   state: linkState(best.state))
        }
    }

    private static let linkStateRank: [MatchRoomMultilinkPath.State: Int] = [
        .available: 0, .connecting: 1, .protocolConflict: 2, .down: 3,
    ]

    private static func linkKind(_ kind: MatchRoomMultilinkPath.Kind) -> RoomV2LinkInput.Kind {
        switch kind {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .bluetooth: return .bluetooth
        }
    }

    private static func linkState(_ state: MatchRoomMultilinkPath.State) -> RoomV2LinkInput.State {
        switch state {
        case .connecting: return .connecting
        case .available: return .available
        case .down: return .down
        case .protocolConflict: return .protocolConflict
        }
    }

    private static func memberInput(_ memberID: MatchRoomMemberID,
                                    memberIDs: [MatchRoomMemberID],
                                    state: MatchRoomMultilinkProtocol.State,
                                    source: ProjectionSource,
                                    localID: MatchRoomMemberID,
                                    hostFresh: Bool,
                                    now: TimeInterval,
                                    context: RoomV2ProjectionContext,
                                    diagnostics: inout [RoomV2ProjectionDiagnostic]) -> RoomV2MemberInput {
        let isLocal = (memberID == localID)
        let snapshot = isLocal ? source.localSnapshot : source.peerSnapshot(memberID)

        // 设备身份：本机来自上下文，远端来自身份目录；都没有就只剩占位与 unknown。
        let identity: RoomV2PeerIdentity?
        if isLocal {
            if let name = context.localDisplayName {
                identity = RoomV2PeerIdentity(displayName: name, deviceID: context.localDeviceID, os: context.localOS)
            } else {
                identity = RoomV2PeerIdentity(displayName: "#\(memberID.rawValue)",
                                              deviceID: context.localDeviceID, os: context.localOS)
                diagnostics.append(.localIdentityUnavailable)
            }
        } else {
            identity = context.peerDirectory[memberID]
            if identity == nil { diagnostics.append(.peerIdentityUnavailable(memberID)) }
        }

        // 在线性：本机是直接事实；远端按只读镜像规则；成员端看非房主成员没有来源。
        var presenceState: RoomV2MemberInput.PresenceState = .unknown
        var freshHeartbeat = false
        var live = false
        let observable: Bool
        if isLocal {
            presenceState = .online
            live = true
            observable = true
        } else if let snapshot {
            observable = true
            switch liveness(snapshot, links: source.pathSnapshots(memberID),
                            timings: source.timings, now: now) {
            case .live:
                presenceState = .online
                freshHeartbeat = (snapshot.lastFreshPeerAt != nil)
                live = true
            case .offline(let reason):
                presenceState = .offline
                diagnostics.append(.peerOffline(memberID, reason: reason))
            case .unconfirmed:
                diagnostics.append(.presenceUnconfirmed(memberID))
            case .conflict:
                diagnostics.append(.presenceProtocolConflict(memberID))
            }
        } else {
            observable = false
            diagnostics.append(.peerNotObservable(memberID))
        }

        // 站位与 Ready 只来自已确认的权威状态；对端失联或无法确认时不保留 Ready。
        let station = snapshot?.station
            ?? state.assignments.first(where: { $0.memberID == memberID })?.station
        // Ready 是房主确认过的事实，只在权威证据仍然有效时才输出（#611）：
        // - 成员端的房主证据失效（房主失联、路径全断、指纹不一致）后，旧的 readyMembers 不再代表当前状态，
        //   任何成员都不再显示 Ready——包括没有本地快照的第三方成员，以及本机（汇聚器的 localReady 要到 poll 才清）；
        // - 房主端的权威就在本机，恒有效；
        // - 有快照的条目还要求该快照仍 Ready 且在线；成员端看非房主成员只有权威状态这一个来源。
        // 只读：这里不替汇聚器清 Ready，只决定视图里怎么呈现。
        let authoritativeReady = state.readyMembers.contains(memberID)
        let ready = authoritativeReady && hostFresh && (snapshot.map { $0.isReady && live } ?? true)

        // 房间路径只描述本机真实注册的路径：本机条目列出到各对端的链路，
        // 对端条目列出同一批链路的另一端，成员端看非房主成员没有链路来源。
        let links: [RoomV2LinkInput]
        if isLocal {
            var collected: [RoomV2LinkInput] = []
            for peer in memberIDs where peer != localID {
                collected.append(contentsOf: collapsedLinks(source.pathSnapshots(peer),
                                                            peerMemberID: peer, diagnostics: &diagnostics))
            }
            links = collected
        } else if snapshot != nil {
            links = collapsedLinks(source.pathSnapshots(memberID), peerMemberID: localID,
                                   diagnostics: &diagnostics)
        } else {
            links = []
        }

        // 机器人与急停：本机只用本机直接观测；远端只用被采纳的安全报告，并按对端在线性 / reportLifetime 判定是否仍可信。
        let robot: RoomV2RobotInput?
        let emergency: RoomV2EmergencyInput?
        var reportStale = false
        if isLocal {
            robot = context.localRobotLinkKind.map { RoomV2RobotInput(connection: .unknown, linkKind: $0) }
            emergency = context.localEmergency
        } else if let report = context.peerReports[memberID] {
            // 可观测对端（本机直接持有其心跳账本）必须在线；不可观测对端只有显式时效内的报告才采信。
            let current: Bool
            if let lifetime = context.reportLifetime {
                let withinLifetime = report.reportedAt.map { $0.isFinite && now >= $0 && now - $0 < lifetime } ?? false
                current = withinLifetime && (observable ? live : true)
            } else {
                current = observable && live
            }
            robot = report.robot
            emergency = report.emergency
            if !current {
                reportStale = true
                diagnostics.append(.peerReportExpired(memberID))
            }
        } else {
            robot = nil
            emergency = nil
            if live { diagnostics.append(.peerReportUnavailable(memberID)) }
        }

        return RoomV2MemberInput(
            memberID: memberID.rawValue,
            deviceID: identity?.deviceID,
            displayName: identity?.displayName ?? "#\(memberID.rawValue)",
            os: identity?.os ?? .unknown,
            station: station,
            ready: ready,
            presenceState: presenceState,
            presenceUpdatedAtMs: isLocal ? context.wallClockMs
                : wallClockMs(snapshot?.lastFreshPeerAt, now: now, anchor: context.wallClockMs),
            freshHeartbeat: freshHeartbeat,
            links: links,
            robot: robot,
            emergency: emergency,
            remoteEvidenceStale: !isLocal && reportStale
        )
    }

    /// 用墙钟锚点换算本机单调时刻：anchor - (now - t) * 1000。t 晚于 now 或越界时返回 nil。
    private static func wallClockMs(_ t: TimeInterval?, now: TimeInterval, anchor: UInt64?) -> UInt64? {
        guard let anchor, let t, t.isFinite, now >= t else { return nil }
        let deltaMs = (now - t) * 1000
        guard deltaMs.isFinite else { return nil }
        let value = (Double(anchor) - deltaMs).rounded()
        guard value >= 0, value < Double(UInt64.max) else { return nil }
        return UInt64(value)
    }
}
