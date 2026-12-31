import CoreGraphics
import DSCore
import Foundation

// MARK: - Protocol-Agnostic Topology Presentation Model (ADR-0031 P5/P6 & Red Book §2.5)
//
// Consumes real DSCore v1 room snapshots and ADR-0031 P5 v2 JSON state views without fabricating
// remote OS types, remote robot connections, multi-link paths, or unconfirmed E-Stop states.
// Isolated simulation presets are strictly marked `isSimulatedPreview = true` and never mixed
// with live room sessions.

enum RoomProtocolKind: String, Equatable, Sendable {
    case msrmV1 = "msrm-v1"
    case msrmV2 = "msrm-v2"
    case none = "none"
}

/// Practice-room-scoped bilingual copy for MSRM v2 parity strings not yet present in DSCore's shared table.
/// Reads `LanguageManager.shared.currentEffective` directly so both Chinese and English stay complete
/// with zero Chinese leakage in English mode and without touching `Sources/DSCore/*`.
enum PracticeRoomL10n {
    struct Entry: Equatable, Sendable {
        let zh: String
        let en: String
    }

    static let roomEstopActive = Entry(zh: "房间急停已触发", en: "Room E-Stop Active")
    static let originWithNameFormat = Entry(zh: "触发来源：%@ (#%d)", en: "Origin: %@ (#%d)")
    static let staleLastKnownLatchedFormat = Entry(
        zh: "最后已知急停已锁存（已过期）：%@",
        en: "Last-known E-Stop latched (expired): %@"
    )
    static let staleRemoteEvidenceListFormat = Entry(
        zh: "远端报告已过期：%@",
        en: "Stale remote evidence: %@"
    )
    static let staleRemoteEvidence = Entry(zh: "远端报告已过期", en: "Stale Remote Evidence")
    static let robotReportStale = Entry(zh: "机器人报告已过期", en: "Robot Report Stale")
    static let staleRemoteEvidenceFootnote = Entry(
        zh: "失联或超期成员的机器人/急停报告已过期并降级为未知，不代表该节点已停止或安全。",
        en: "Robot and E-Stop reports for disconnected or aged peers have expired and degraded to unknown; they are not confirmed stopped or safe."
    )
    static let staleSuffix = Entry(zh: "（已过期）", en: " (Stale)")
    static let protocolConflict = Entry(zh: "协议冲突", en: "Protocol Conflict")
    static let lastKnownLatched = Entry(zh: "最后已知：已锁存", en: "Last known: Latched")
    static let lastKnownNotLatched = Entry(zh: "最后已知：未锁存", en: "Last known: Not Latched")

    static let allEntries: [Entry] = [
        roomEstopActive,
        originWithNameFormat,
        staleLastKnownLatchedFormat,
        staleRemoteEvidenceListFormat,
        staleRemoteEvidence,
        robotReportStale,
        staleRemoteEvidenceFootnote,
        staleSuffix,
        protocolConflict,
        lastKnownLatched,
        lastKnownNotLatched,
    ]

    static func text(_ entry: Entry, _ args: CVarArg...) -> String {
        let format = LanguageManager.shared.currentEffective == .english ? entry.en : entry.zh
        return args.isEmpty ? format : String(format: format, arguments: args)
    }
}

enum RoomDataSourceKind: String, Equatable, Sendable {
    case v1Bridge
    case v2Authority
    case simulatedPreview
    case unavailable

    var localizedLabel: String {
        switch self {
        case .v1Bridge: return tr("v1 桥接")
        case .v2Authority: return tr("v2 权威视图")
        case .simulatedPreview: return tr("模拟数据")
        case .unavailable: return tr("实时不可用")
        }
    }
}

enum RoomPresenceState: String, Equatable, Sendable {
    case online
    case offline
    case unknown

    var localizedLabel: String {
        switch self {
        case .online: return tr("房间在线")
        case .offline: return tr("房间离线")
        case .unknown: return tr("在线状态未知")
        }
    }
}

enum RoomEvidenceSource: String, Equatable, Sendable {
    case localDirect
    case freshHeartbeat
    case hostReport
    case staleReport
    case unavailable

    var localizedLabel: String {
        switch self {
        case .localDirect: return tr("本机直采")
        case .freshHeartbeat: return tr("实时心跳")
        case .hostReport: return tr("房主上报")
        case .staleReport: return tr("状态已过期")
        case .unavailable: return tr("无底层证据")
        }
    }
}

enum RoomEmergencyState: String, Equatable, Sendable {
    case latched
    case notLatched
    case unknown
}

enum RoomEmergencyLastKnown: String, Equatable, Sendable {
    case latched
    case notLatched
}

enum RoomEmergencyDisplayKind: String, Equatable, Sendable {
    case localLatched
    case remoteLatched
    case staleExpired
    case unknown
    case notLatched

    func localizedLabel(lastKnown: RoomEmergencyLastKnown? = nil) -> String {
        switch self {
        case .localLatched: return tr("本机已锁存急停")
        case .remoteLatched: return tr("已收到远端急停锁存报告")
        case .staleExpired:
            return lastKnown == .latched
                ? tr("最后已知急停锁存状态已过期")
                : tr("最后已知急停状态已过期")
        case .unknown: return tr("对端急停状态未知")
        case .notLatched: return tr("未锁存")
        }
    }
}

enum RoomComputerPlatform: String, CaseIterable, Equatable, Sendable {
    case macOS
    case windows10
    case windows11
    case windowsOther
    case ubuntu
    case linuxOther
    case unknown

    /// Classifies OS strictly from structured OS fields (ADR-0031):
    /// NEVER guesses OS from device names or unreliable hints.
    static func classify(family: String?, version: String?, distribution: String?) -> RoomComputerPlatform {
        guard let rawFamily = family?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawFamily.isEmpty else {
            return .unknown
        }
        if rawFamily == "macos" || rawFamily == "darwin" {
            return .macOS
        }
        if rawFamily == "windows" {
            if let build = parseWindowsBuildNumber(version) {
                if build >= 22000 { return .windows11 }
                if build >= 10240 { return .windows10 }
            }
            return .windowsOther
        }
        if rawFamily == "linux" {
            let distro = distribution?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return distro == "ubuntu" ? .ubuntu : .linuxOther
        }
        return .unknown
    }

    private static func parseWindowsBuildNumber(_ version: String?) -> Int? {
        guard let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".")
        guard parts.count >= 3,
              let major = Int(parts[0]),
              let build = Int(parts[2]),
              major >= 10, build > 0 else { return nil }
        return build
    }

    var shortLabel: String {
        switch self {
        case .macOS: return "macOS"
        case .windows10: return "Win 10"
        case .windows11: return "Win 11"
        case .windowsOther: return "Windows"
        case .ubuntu: return "Ubuntu"
        case .linuxOther: return "Linux"
        case .unknown: return tr("未知系统")
        }
    }

    var fullLabel: String {
        switch self {
        case .macOS: return "macOS"
        case .windows10: return "Windows 10"
        case .windows11: return "Windows 11"
        case .windowsOther: return "Windows"
        case .ubuntu: return "Ubuntu"
        case .linuxOther: return "Linux"
        case .unknown: return tr("未知系统")
        }
    }
}

enum RoomLocalOSInfo {
    static var currentVersionString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.patchVersion > 0 {
            return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        return "\(v.majorVersion).\(v.minorVersion)"
    }
}

enum RoomLocalDeviceIdentityStore {
    private static let fileName = "room-device-id.txt"

    /// Strictly validates standard 36-char lowercase/uppercase UUID format (never accepts MAC/serial/team).
    static func normalizeUUID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 36, let uuid = UUID(uuidString: trimmed) else { return nil }
        return uuid.uuidString.lowercased()
    }

    static func loadOrCreate(directoryURL: URL? = nil) -> String {
        let baseURL = directoryURL ?? AppSupportDirectory().url
        let fileURL = baseURL.appendingPathComponent(fileName)
        if let existing = try? String(contentsOf: fileURL, encoding: .utf8),
           let normalized = normalizeUUID(existing) {
            return normalized
        }
        let generated = UUID().uuidString.lowercased()
        do {
            try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)
            let tmpURL = baseURL.appendingPathComponent(".\(fileName).\(UUID().uuidString).tmp")
            try generated.write(to: tmpURL, atomically: true, encoding: .utf8)
            do {
                try FileManager.default.linkItem(at: tmpURL, to: fileURL)
                try? FileManager.default.removeItem(at: tmpURL)
                return generated
            } catch {
                try? FileManager.default.removeItem(at: tmpURL)
                if let raced = try? String(contentsOf: fileURL, encoding: .utf8),
                   let normalized = normalizeUUID(raced) {
                    return normalized
                }
            }
        } catch {
            // Fall back to in-memory random UUID if storage directory is unavailable.
        }
        return generated
    }
}

enum RoomRobotConnectionState: String, CaseIterable, Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case interrupted
    case unknown

    var localizedLabel: String {
        switch self {
        case .disconnected: return tr("未连接")
        case .connecting: return tr("连接中")
        case .connected: return tr("正常连接")
        case .interrupted: return tr("连接中断")
        case .unknown: return tr("未知")
        }
    }
}

enum RoomRobotLinkMedium: String, CaseIterable, Equatable, Sendable {
    case ethernet
    case wifi
    case none
    case unknown

    var localizedLabel: String {
        switch self {
        case .ethernet: return tr("以太网")
        case .wifi: return "Wi-Fi"
        case .none: return tr("无链路")
        case .unknown: return tr("未知")
        }
    }
}

enum RoomPeerTransportKind: String, CaseIterable, Equatable, Sendable {
    case ethernet
    case wifi
    case bluetooth
    case lan

    var sortOrder: Int {
        switch self {
        case .ethernet: return 0
        case .wifi: return 1
        case .bluetooth: return 2
        case .lan: return 3
        }
    }

    var localizedLabel: String {
        switch self {
        case .ethernet: return tr("以太网")
        case .wifi: return "Wi-Fi"
        case .bluetooth: return tr("蓝牙")
        case .lan: return tr("局域网")
        }
    }
}

enum RoomPeerTransportStatus: String, CaseIterable, Equatable, Sendable {
    case connected
    case degraded
    case interrupted

    var localizedLabel: String {
        switch self {
        case .connected: return tr("正常")
        case .degraded: return tr("波动/重连中")
        case .interrupted: return tr("已中断")
        }
    }
}

struct RoomPeerTransport: Equatable, Hashable, Sendable {
    var kind: RoomPeerTransportKind
    var status: RoomPeerTransportStatus
    /// True when the underlying v2 link reported `protocolConflict`.
    var conflict: Bool = false

    var localizedStatusLabel: String {
        conflict ? PracticeRoomL10n.text(PracticeRoomL10n.protocolConflict) : status.localizedLabel
    }
}

struct RoomTopologyPeerLink: Identifiable, Equatable, Sendable {
    let id: String
    let fromID: String
    let toID: String
    var transports: [RoomPeerTransport]
    var isStale: Bool = false

    var overallStatus: RoomPeerTransportStatus {
        if transports.contains(where: { $0.status == .connected }) { return .connected }
        if transports.contains(where: { $0.status == .degraded }) { return .degraded }
        return .interrupted
    }
}

struct RoomTopologyMember: Identifiable, Equatable, Sendable {
    let id: String
    var deviceID: String? = nil
    var name: String
    var isHost: Bool
    var isLocal: Bool
    var isSimulated: Bool
    var platform: RoomComputerPlatform
    var osFamily: String = "unknown"
    var osVersion: String? = nil
    var osDistribution: String? = nil
    /// `nil` = unassigned (arranged along the dashed circle).
    var station: AllianceStation?
    var isReady: Bool
    var roomConnected: Bool
    var presenceState: RoomPresenceState = .online
    var presenceEvidence: RoomEvidenceSource = .unavailable
    var presenceStale: Bool = false
    /// True when any remote evidence (presence, robot, or E-Stop) is stale/expired (e.g. disconnected peer or aged report).
    /// Local direct facts are never stale.
    var remoteEvidenceStale: Bool = false
    var robotState: RoomRobotConnectionState
    var robotMedium: RoomRobotLinkMedium
    var robotEvidence: RoomEvidenceSource = .unavailable
    var robotStale: Bool = false
    var robotLabel: String?
    var emergencyState: RoomEmergencyState = .unknown
    var emergencyEvidence: RoomEvidenceSource = .unavailable
    var emergencyStale: Bool = false
    var emergencyOriginMemberID: UInt32? = nil
    var emergencyIncidentSequence: String? = nil
    var emergencyLastKnownState: RoomEmergencyLastKnown? = nil
    var updatedAtMs: String? = nil

    /// True when a remote member has stale/expired presence, robot, or E-Stop evidence. Local direct facts are never stale.
    var hasStaleRemoteEvidence: Bool {
        !isLocal && (remoteEvidenceStale || presenceStale || robotStale || emergencyStale)
    }

    static func classifyEmergencyDisplay(
        state: RoomEmergencyState,
        evidence: RoomEvidenceSource,
        stale: Bool
    ) -> RoomEmergencyDisplayKind {
        if state == .latched && evidence == .localDirect {
            return .localLatched
        }
        if stale || evidence == .staleReport {
            return .staleExpired
        }
        if state == .latched && (evidence == .hostReport || evidence == .freshHeartbeat) {
            return .remoteLatched
        }
        if state == .notLatched {
            return .notLatched
        }
        return .unknown
    }

    var emergencyDisplayKind: RoomEmergencyDisplayKind {
        Self.classifyEmergencyDisplay(
            state: emergencyState,
            evidence: emergencyEvidence,
            stale: emergencyStale
        )
    }

    var osDetailLabel: String {
        let base = platform.fullLabel
        if platform == .unknown { return base }
        if platform == .linuxOther, let distro = osDistribution?.trimmingCharacters(in: .whitespacesAndNewlines), !distro.isEmpty {
            let titled = distro.prefix(1).uppercased() + distro.dropFirst()
            if let version = osVersion, !version.isEmpty {
                return "\(titled) \(version)"
            }
            return titled
        }
        if let version = osVersion, !version.isEmpty {
            if platform == .windows10 || platform == .windows11 {
                return "\(base) (\(version))"
            }
            return "\(base) \(version)"
        }
        return base
    }
}

struct RoomEmergencyOriginInfo: Identifiable, Equatable, Sendable {
    let memberID: UInt32
    let displayName: String?

    var id: UInt32 { memberID }

    var localizedLabel: String {
        if let displayName, !displayName.isEmpty {
            return PracticeRoomL10n.text(PracticeRoomL10n.originWithNameFormat, displayName, Int(memberID))
        }
        return tr("触发成员 #%d", Int(memberID))
    }
}

/// Summarizes room-wide E-Stop latches, trigger origin(s), incident sequences, and stale remote evidence
/// without ever claiming unconfirmed "All Stopped" or exposing remote reset/clear semantics.
struct RoomTopologySafetySummary: Equatable, Sendable {
    let localLatched: [RoomTopologyMember]
    let remoteLatched: [RoomTopologyMember]
    let staleExpired: [RoomTopologyMember]
    let staleLastKnownLatched: [RoomTopologyMember]
    let staleRemoteEvidence: [RoomTopologyMember]
    let unknownPeers: [RoomTopologyMember]
    let activeOrigins: [RoomEmergencyOriginInfo]
    let incidentSequences: [String]
    let hasRoomWideEstop: Bool
    let shouldShowStrip: Bool

    static func summarize(_ snapshot: RoomTopologySnapshot) -> RoomTopologySafetySummary {
        var localLatched: [RoomTopologyMember] = []
        var remoteLatched: [RoomTopologyMember] = []
        var staleExpired: [RoomTopologyMember] = []
        var staleLastKnownLatched: [RoomTopologyMember] = []
        var staleRemoteEvidence: [RoomTopologyMember] = []
        var unknownPeers: [RoomTopologyMember] = []
        var originIDs = Set<UInt32>()
        var incidentSet = Set<String>()

        for member in snapshot.members {
            switch member.emergencyDisplayKind {
            case .localLatched:
                localLatched.append(member)
                if let origin = member.emergencyOriginMemberID { originIDs.insert(origin) }
                if let seq = member.emergencyIncidentSequence, !seq.isEmpty { incidentSet.insert(seq) }
            case .remoteLatched:
                remoteLatched.append(member)
                if let origin = member.emergencyOriginMemberID { originIDs.insert(origin) }
                if let seq = member.emergencyIncidentSequence, !seq.isEmpty { incidentSet.insert(seq) }
            case .staleExpired:
                staleExpired.append(member)
                if member.emergencyLastKnownState == .latched {
                    staleLastKnownLatched.append(member)
                    if let origin = member.emergencyOriginMemberID { originIDs.insert(origin) }
                    if let seq = member.emergencyIncidentSequence, !seq.isEmpty { incidentSet.insert(seq) }
                }
            case .unknown:
                unknownPeers.append(member)
            case .notLatched:
                break
            }

            if member.hasStaleRemoteEvidence {
                staleRemoteEvidence.append(member)
            }
        }

        let activeOrigins = originIDs.sorted().map { originID in
            RoomEmergencyOriginInfo(
                memberID: originID,
                displayName: snapshot.member(forOriginID: originID)?.name
            )
        }

        let incidentSequences = incidentSet.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            return lhs < rhs
        }

        let hasRoomWideEstop = !localLatched.isEmpty || !remoteLatched.isEmpty
        let shouldShowStrip = snapshot.isStale
            || hasRoomWideEstop
            || !staleExpired.isEmpty
            || !staleRemoteEvidence.isEmpty

        return RoomTopologySafetySummary(
            localLatched: localLatched,
            remoteLatched: remoteLatched,
            staleExpired: staleExpired,
            staleLastKnownLatched: staleLastKnownLatched,
            staleRemoteEvidence: staleRemoteEvidence,
            unknownPeers: unknownPeers,
            activeOrigins: activeOrigins,
            incidentSequences: incidentSequences,
            hasRoomWideEstop: hasRoomWideEstop,
            shouldShowStrip: shouldShowStrip
        )
    }
}

struct RoomTopologySnapshot: Equatable, Sendable {
    var isSimulatedPreview: Bool
    var protocolKind: RoomProtocolKind = .none
    var roomID: String? = nil
    var roomCode: String
    var revision: String = "0"
    var dataSource: RoomDataSourceKind = .simulatedPreview
    var updatedAtMs: String? = nil
    var isStale: Bool = false
    var localMemberID: String?
    var viewerIsHost: Bool
    var canAssignStations: Bool
    var canUnassignStations: Bool
    var canKickMembers: Bool
    var members: [RoomTopologyMember]
    var peerLinks: [RoomTopologyPeerLink]

    var safetySummary: RoomTopologySafetySummary {
        RoomTopologySafetySummary.summarize(self)
    }

    var hasStaleRemoteEvidence: Bool {
        members.contains(where: \.hasStaleRemoteEvidence)
    }

    func member(forOriginID originID: UInt32) -> RoomTopologyMember? {
        let exact = String(originID)
        if let matched = members.first(where: { $0.id == exact }) {
            return matched
        }
        if originID == 1, !members.contains(where: { $0.id == "1" }) {
            return members.first(where: \.isHost)
        }
        return nil
    }

    func isEmergencyOrigin(_ member: RoomTopologyMember) -> Bool {
        let kind = member.emergencyDisplayKind
        guard kind == .localLatched || kind == .remoteLatched,
              let originID = member.emergencyOriginMemberID else {
            return false
        }
        if member.id == String(originID) {
            return true
        }
        return originID == 1 && member.isHost && !members.contains(where: { $0.id == "1" })
    }
}

/// Read-only local DS observation injected from `DSModel` into `PracticeRoomState`.
/// Never grants robot control or bypasses `SafetyGate`.
struct PracticeRoomLocalObservation: Equatable, Sendable {
    var teamNumber: Int = 0
    var commState: DSClient.CommState = .idle
    var estopEngaged: Bool = false
    var canEnable: Bool = false

    var robotState: RoomRobotConnectionState {
        switch commState {
        case .connected: return .connected
        case .searching: return .connecting
        case .idle: return .disconnected
        }
    }

    var robotMedium: RoomRobotLinkMedium {
        switch commState {
        case .connected, .searching: return .unknown
        case .idle: return .none
        }
    }

    var robotLabel: String? {
        teamNumber > 0 ? String(teamNumber) : nil
    }
}

// MARK: - Live Protocol Adapters (v1 DSCore Snapshot + ADR-0031 P5 v2 JSON Contract)

enum RoomTopologyLiveAdapter {
    static func isValidUInt64Decimal(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty, raw.count <= 20 else { return false }
        if raw.count > 1 && raw.first == "0" { return false }
        guard raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return UInt64(raw) != nil
    }

    /// Maps an authentic DSCore v1 `MatchRoomSnapshot` into `RoomTopologySnapshot`.
    /// Preserves v1 single-link star topology (`.lan`), non-null stations (`canUnassignStations = false`),
    /// direct local macOS/robot/E-Stop status, and honest `.unknown` / stale degradation for remote peers.
    static func buildFromV1(
        snapshot: MatchRoomSnapshot,
        roomID: MatchRoomID?,
        revision: UInt64,
        localMemberID: MatchRoomMemberID?,
        viewerIsHost: Bool,
        isStale: Bool,
        canAssignStations: Bool,
        canKickMembers: Bool,
        localDeviceID: String?,
        localOSVersion: String,
        localObservation: PracticeRoomLocalObservation,
        updatedAtMs: UInt64?
    ) -> RoomTopologySnapshot {
        let updatedStr = updatedAtMs.map { String($0) }
        let localIDValue: UInt32? = viewerIsHost ? 1 : localMemberID?.rawValue

        let members: [RoomTopologyMember] = snapshot.members.map { info in
            let isLocal = localIDValue != nil && info.id.rawValue == localIDValue
            let remoteStale = !isLocal && isStale
            let presence: RoomPresenceState = isLocal
                ? .online
                : (remoteStale ? .unknown : (info.isConnected ? .online : .offline))
            let presenceEvidence: RoomEvidenceSource = isLocal
                ? .localDirect
                : (remoteStale ? .staleReport : (viewerIsHost ? .freshHeartbeat : .hostReport))

            let emergencyState: RoomEmergencyState = isLocal
                ? (localObservation.estopEngaged ? .latched : .notLatched)
                : .unknown
            let emergencyEvidence: RoomEvidenceSource = isLocal
                ? .localDirect
                : (remoteStale ? .staleReport : .unavailable)

            return RoomTopologyMember(
                id: String(info.id.rawValue),
                deviceID: isLocal ? localDeviceID : nil,
                name: info.name,
                isHost: info.isHost,
                isLocal: isLocal,
                isSimulated: false,
                platform: isLocal ? .macOS : .unknown,
                osFamily: isLocal ? "macOS" : "unknown",
                osVersion: isLocal ? localOSVersion : nil,
                osDistribution: nil,
                station: info.station,
                isReady: !isStale && info.isReady,
                roomConnected: presence == .online,
                presenceState: presence,
                presenceEvidence: presenceEvidence,
                presenceStale: remoteStale,
                remoteEvidenceStale: remoteStale,
                robotState: isLocal ? localObservation.robotState : .unknown,
                robotMedium: isLocal ? localObservation.robotMedium : .unknown,
                robotEvidence: isLocal ? .localDirect : (remoteStale ? .staleReport : .unavailable),
                robotStale: remoteStale,
                robotLabel: isLocal ? localObservation.robotLabel : nil,
                emergencyState: emergencyState,
                emergencyEvidence: emergencyEvidence,
                emergencyStale: remoteStale,
                emergencyOriginMemberID: (isLocal && localObservation.estopEngaged) ? localIDValue : nil,
                emergencyIncidentSequence: nil,
                emergencyLastKnownState: isLocal ? (localObservation.estopEngaged ? .latched : .notLatched) : nil,
                updatedAtMs: updatedStr
            )
        }

        // Authentic v1 star topology: host <-> each non-host member over single `.lan` path.
        // Never fabricates member-to-member direct links or Bluetooth/multi-link paths.
        var peerLinks: [RoomTopologyPeerLink] = []
        if let host = members.first(where: \.isHost) {
            for member in members where member.id != host.id {
                let status: RoomPeerTransportStatus
                if isStale {
                    status = .interrupted
                } else if member.presenceState == .online && host.presenceState == .online {
                    status = .connected
                } else {
                    status = .interrupted
                }
                peerLinks.append(RoomTopologyPeerLink(
                    id: "\(host.id)-\(member.id)",
                    fromID: host.id,
                    toID: member.id,
                    transports: [RoomPeerTransport(kind: .lan, status: status)],
                    isStale: isStale
                ))
            }
        }

        return RoomTopologySnapshot(
            isSimulatedPreview: false,
            protocolKind: .msrmV1,
            roomID: roomID.map { String($0.rawValue) },
            roomCode: snapshot.roomCode.rawValue,
            revision: String(revision),
            dataSource: .v1Bridge,
            updatedAtMs: updatedStr,
            isStale: isStale,
            localMemberID: localIDValue.map(String.init),
            viewerIsHost: viewerIsHost,
            canAssignStations: canAssignStations,
            canUnassignStations: false,
            canKickMembers: canKickMembers,
            members: members,
            peerLinks: peerLinks
        )
    }

    // MARK: ADR-0031 P5 JSON Contract Decoder (schemaVersion == 2)

    private struct WireRoomStateView: Decodable {
        struct WireOS: Decodable {
            var family: String?
            var version: String?
            var distribution: String?
        }
        struct WireDevice: Decodable {
            var deviceID: String?
            var displayName: String
            var os: WireOS
        }
        struct WirePresence: Decodable {
            var state: String
            var evidence: String
            var updatedAtMs: String?
            var stale: Bool
        }
        struct WireLink: Decodable {
            var peerMemberID: UInt32
            var kind: String
            var state: String
            var updatedAtMs: String?
            var stale: Bool
        }
        struct WireRobot: Decodable {
            var connection: String
            var linkKind: String
            var evidence: String
            var updatedAtMs: String?
            var stale: Bool
        }
        struct WireEmergency: Decodable {
            var state: String
            var evidence: String
            var originMemberID: UInt32?
            var incidentSequence: String?
            var updatedAtMs: String?
            var stale: Bool
            var lastKnownState: String?
        }
        struct WireMember: Decodable {
            var memberID: UInt32
            var device: WireDevice
            var isHost: Bool
            var station: Int?
            var ready: Bool
            var presence: WirePresence
            var roomLinks: [WireLink]
            var robot: WireRobot
            var emergency: WireEmergency
        }

        var schemaVersion: Int
        var roomID: String?
        var roomCode: String?
        var protocolVersion: String
        var localMemberID: UInt32?
        var revision: String
        var source: String
        var updatedAtMs: String?
        var stale: Bool
        var members: [WireMember]

        enum CodingKeys: String, CodingKey {
            case schemaVersion, roomID, roomCode
            case protocolVersion = "protocol"
            case localMemberID, revision, source, updatedAtMs, stale, members
        }
    }

    /// Parses ADR-0031 P5 `schemaVersion = 2` JSON into `RoomTopologySnapshot`.
    /// Preserves UInt64 decimal strings, classifies OS strictly from structured fields,
    /// deduplicates directed star links without fabricating links, and degrades stale remote state to `.unknown`.
    static func buildFromV2JSON(
        _ data: Data,
        localObservation: PracticeRoomLocalObservation,
        viewerIsHost: Bool,
        canAssignStations: Bool,
        canKickMembers: Bool,
        forceStale: Bool = false
    ) -> RoomTopologySnapshot? {
        guard let wire = try? JSONDecoder().decode(WireRoomStateView.self, from: data),
              wire.schemaVersion == 2,
              isValidUInt64Decimal(wire.revision) else {
            return nil
        }
        let protocolKind = RoomProtocolKind(rawValue: wire.protocolVersion) ?? .none
        guard protocolKind != .none, !wire.members.isEmpty else { return nil }
        let roomID: String? = isValidUInt64Decimal(wire.roomID) ? wire.roomID : nil
        let updatedAtMs: String? = isValidUInt64Decimal(wire.updatedAtMs) ? wire.updatedAtMs : nil
        let isV2 = protocolKind == .msrmV2
        let isStale = wire.stale || (!viewerIsHost && forceStale)

        let members: [RoomTopologyMember] = wire.members.map { wm in
            let isLocal = wire.localMemberID != nil && wm.memberID == wire.localMemberID
            let presenceStale = !isLocal && (isStale || wm.presence.stale || wm.presence.evidence == "staleReport")

            let presenceState: RoomPresenceState
            let presenceEvidence: RoomEvidenceSource
            if isLocal {
                presenceState = .online
                presenceEvidence = .localDirect
            } else if presenceStale {
                presenceState = .unknown
                presenceEvidence = .staleReport
            } else {
                presenceState = RoomPresenceState(rawValue: wm.presence.state) ?? .unknown
                presenceEvidence = RoomEvidenceSource(rawValue: wm.presence.evidence) ?? .unavailable
            }

            let robotState: RoomRobotConnectionState
            let robotMedium: RoomRobotLinkMedium
            let robotEvidence: RoomEvidenceSource
            let robotStale: Bool
            if isLocal {
                robotState = wm.robot.connection == "connected" ? .connected : localObservation.robotState
                if robotState == .disconnected {
                    robotMedium = .none
                } else {
                    robotMedium = RoomRobotLinkMedium(rawValue: wm.robot.linkKind) ?? localObservation.robotMedium
                }
                robotEvidence = .localDirect
                robotStale = false
            } else if isStale || wm.robot.stale || wm.robot.evidence == "staleReport" {
                robotState = .unknown
                robotMedium = .unknown
                robotEvidence = .staleReport
                robotStale = true
            } else {
                robotState = RoomRobotConnectionState(rawValue: wm.robot.connection) ?? .unknown
                robotMedium = robotState == .disconnected ? .none : (RoomRobotLinkMedium(rawValue: wm.robot.linkKind) ?? .unknown)
                robotEvidence = RoomEvidenceSource(rawValue: wm.robot.evidence) ?? .unavailable
                robotStale = false
            }

            let emergencyStale = !isLocal && (isStale || wm.emergency.stale || wm.emergency.evidence == "staleReport")
            let emergencyState: RoomEmergencyState
            let emergencyEvidence: RoomEvidenceSource
            if isLocal {
                let latched = localObservation.estopEngaged || wm.emergency.state == "latched"
                emergencyState = latched ? .latched : .notLatched
                emergencyEvidence = .localDirect
            } else if emergencyStale {
                emergencyState = .unknown
                emergencyEvidence = .staleReport
            } else {
                emergencyState = RoomEmergencyState(rawValue: wm.emergency.state) ?? .unknown
                emergencyEvidence = RoomEvidenceSource(rawValue: wm.emergency.evidence) ?? .unavailable
            }

            let emergencyOriginMemberID: UInt32? = isLocal
                ? (emergencyState == .latched ? (wm.emergency.originMemberID ?? wire.localMemberID) : nil)
                : wm.emergency.originMemberID

            let station: AllianceStation? = wm.station.flatMap { raw in
                (0...5).contains(raw) ? AllianceStation(rawValue: UInt8(raw)) : nil
            }
            let platform = RoomComputerPlatform.classify(
                family: wm.device.os.family,
                version: wm.device.os.version,
                distribution: wm.device.os.distribution
            )
            let seq: String? = isValidUInt64Decimal(wm.emergency.incidentSequence) ? wm.emergency.incidentSequence : nil
            let parsedLastKnown: RoomEmergencyLastKnown? = wm.emergency.lastKnownState.flatMap(RoomEmergencyLastKnown.init(rawValue:))
            let lastKnown: RoomEmergencyLastKnown? = isLocal
                ? (parsedLastKnown ?? (emergencyState == .latched ? .latched : .notLatched))
                : parsedLastKnown
            let remoteEvidenceStale = !isLocal && (presenceStale || robotStale || emergencyStale)

            return RoomTopologyMember(
                id: String(wm.memberID),
                deviceID: RoomLocalDeviceIdentityStore.normalizeUUID(wm.device.deviceID),
                name: wm.device.displayName,
                isHost: wm.isHost,
                isLocal: isLocal,
                isSimulated: false,
                platform: platform,
                osFamily: wm.device.os.family ?? "unknown",
                osVersion: wm.device.os.version,
                osDistribution: wm.device.os.distribution,
                station: station,
                // Fail-closed Ready clearing on host proof loss (#611 for v2, #629 for v1):
                // when `isStale` is true (host unreachable / rejoining / stale view), no node may display Ready.
                isReady: !isStale && wm.ready,
                roomConnected: presenceState == .online,
                presenceState: presenceState,
                presenceEvidence: presenceEvidence,
                presenceStale: presenceStale,
                remoteEvidenceStale: remoteEvidenceStale,
                robotState: robotState,
                robotMedium: robotMedium,
                robotEvidence: robotEvidence,
                robotStale: robotStale,
                robotLabel: isLocal ? localObservation.robotLabel : nil,
                emergencyState: emergencyState,
                emergencyEvidence: emergencyEvidence,
                emergencyStale: emergencyStale,
                emergencyOriginMemberID: emergencyOriginMemberID,
                emergencyIncidentSequence: seq,
                emergencyLastKnownState: lastKnown,
                updatedAtMs: isValidUInt64Decimal(wm.presence.updatedAtMs) ? wm.presence.updatedAtMs : updatedAtMs
            )
        }

        // Deduplicate directed links into undirected edges conservatively; never fabricate missing peer links.
        let validIDs = Set(wire.members.map(\.memberID))
        var edgeTransports: [String: (from: UInt32, to: UInt32, map: [RoomPeerTransportKind: (status: RoomPeerTransportStatus, conflict: Bool)], stale: Bool)] = [:]
        func statusRank(_ s: RoomPeerTransportStatus) -> Int {
            switch s {
            case .connected: return 3
            case .degraded: return 2
            case .interrupted: return 1
            }
        }
        for wm in wire.members {
            for link in wm.roomLinks {
                guard link.peerMemberID != wm.memberID,
                      validIDs.contains(link.peerMemberID),
                      let kind = RoomPeerTransportKind(rawValue: link.kind) else { continue }
                let low = min(wm.memberID, link.peerMemberID)
                let high = max(wm.memberID, link.peerMemberID)
                let key = "\(low)-\(high)"
                let mapped: RoomPeerTransportStatus = link.state == "available"
                    ? .connected
                    : (link.state == "connecting" ? .degraded : .interrupted)
                let isConflict = link.state == "protocolConflict"
                var entry = edgeTransports[key] ?? (low, high, [:], isStale)
                if link.stale || isStale { entry.stale = true }
                if let existing = entry.map[kind] {
                    let nextStatus = statusRank(mapped) < statusRank(existing.status) ? mapped : existing.status
                    entry.map[kind] = (nextStatus, existing.conflict || isConflict)
                } else {
                    entry.map[kind] = (mapped, isConflict)
                }
                edgeTransports[key] = entry
            }
        }

        let peerLinks: [RoomTopologyPeerLink] = edgeTransports
            .sorted { $0.key < $1.key }
            .map { key, entry in
                let sortedTransports = entry.map
                    .sorted { $0.key.sortOrder < $1.key.sortOrder }
                    .map { RoomPeerTransport(kind: $0.key, status: $0.value.status, conflict: $0.value.conflict) }
                return RoomTopologyPeerLink(
                    id: key,
                    fromID: String(entry.from),
                    toID: String(entry.to),
                    transports: sortedTransports,
                    isStale: entry.stale
                )
            }

        let dataSource: RoomDataSourceKind
        switch wire.source {
        case "v2Authority": dataSource = .v2Authority
        case "v1Bridge": dataSource = .v1Bridge
        default: dataSource = .unavailable
        }

        return RoomTopologySnapshot(
            isSimulatedPreview: false,
            protocolKind: protocolKind,
            roomID: roomID,
            roomCode: wire.roomCode ?? "------",
            revision: wire.revision,
            dataSource: dataSource,
            updatedAtMs: updatedAtMs,
            isStale: isStale,
            localMemberID: wire.localMemberID.map(String.init),
            viewerIsHost: viewerIsHost,
            canAssignStations: canAssignStations && !isStale,
            canUnassignStations: isV2 && canAssignStations && !isStale,
            canKickMembers: canKickMembers && !isStale,
            members: members,
            peerLinks: peerLinks
        )
    }
}

// MARK: - Deterministic Non-Overlapping Layout Engine

struct RoomTopologySlotPlacement: Identifiable, Equatable, Sendable {
    let station: AllianceStation
    let rect: CGRect
    let center: CGPoint
    let occupantID: String?
    var id: AllianceStation { station }
}

struct RoomTopologyComputerPlacement: Identifiable, Equatable, Sendable {
    let member: RoomTopologyMember
    let rect: CGRect
    let center: CGPoint
    let robotRect: CGRect
    let robotCenter: CGPoint
    let robotLineStart: CGPoint
    let robotLineEnd: CGPoint
    let robotBadgeCenter: CGPoint
    var id: String { member.id }
}

struct RoomTopologyPeerLinkPlacement: Identifiable, Equatable, Sendable {
    let link: RoomTopologyPeerLink
    let from: CGPoint
    let to: CGPoint
    let control: CGPoint
    var badgeRect: CGRect
    var badgeCenter: CGPoint
    let overallStatus: RoomPeerTransportStatus
    var id: String { link.id }
}

enum RoomTopologyLayoutMode: String, Equatable, Sendable {
    case wide
    case narrow
}

struct RoomTopologyLayout: Equatable, Sendable {
    let mode: RoomTopologyLayoutMode
    let width: CGFloat
    let height: CGFloat
    let circleCenter: CGPoint
    let circleRadius: CGFloat
    let redAllianceRect: CGRect
    let blueAllianceRect: CGRect
    let slots: [RoomTopologySlotPlacement]
    let computers: [RoomTopologyComputerPlacement]
    let peerLinks: [RoomTopologyPeerLinkPlacement]

    static func rectsOverlap(_ a: CGRect, _ b: CGRect, padding: CGFloat = 0) -> Bool {
        a.minX - padding < b.maxX &&
        a.maxX + padding > b.minX &&
        a.minY - padding < b.maxY &&
        a.maxY + padding > b.minY
    }

    static func compute(snapshot: RoomTopologySnapshot, width containerWidth: CGFloat) -> RoomTopologyLayout {
        let safeWidth = max(440, containerWidth.rounded())
        let mode: RoomTopologyLayoutMode = safeWidth >= 700 ? .wide : .narrow

        // Deterministic sort for unassigned ring: host first (12 o'clock) so star chords never cross.
        let unassigned = snapshot.members
            .filter { $0.station == nil }
            .sorted { lhs, rhs in
                if lhs.isHost != rhs.isHost { return lhs.isHost }
                return lhs.id < rhs.id
            }

        var assignedByStation: [AllianceStation: RoomTopologyMember] = [:]
        for member in snapshot.members {
            if let station = member.station, assignedByStation[station] == nil {
                assignedByStation[station] = member
            }
        }

        let robotW: CGFloat = mode == .wide ? (safeWidth >= 820 ? 54 : 50) : 50
        let robotH: CGFloat = 26

        let width = safeWidth
        let height: CGFloat
        let circleCenter: CGPoint
        var circleRadius: CGFloat
        let redAllianceRect: CGRect
        let blueAllianceRect: CGRect
        let circleNodeW: CGFloat
        let circleNodeH: CGFloat
        let slotNodeW: CGFloat
        let slotNodeH: CGFloat
        let outerRobotGap: CGFloat

        if mode == .wide {
            let compactWide = safeWidth < 810
            let outerPad: CGFloat = compactWide ? 6 : 8
            outerRobotGap = compactWide ? 28 : 34
            let allianceW: CGFloat = compactWide ? 116 : (safeWidth >= 1020 ? 144 : (safeWidth >= 860 ? 136 : 128))
            let allianceH: CGFloat = 356
            height = 468
            let allianceTop = ((height - allianceH) / 2).rounded()

            let redX = outerPad + robotW + outerRobotGap
            let blueX = width - outerPad - robotW - outerRobotGap - allianceW
            redAllianceRect = CGRect(x: redX, y: allianceTop, width: allianceW, height: allianceH)
            blueAllianceRect = CGRect(x: blueX, y: allianceTop, width: allianceW, height: allianceH)

            let centerLeft = redAllianceRect.maxX
            let centerRight = blueAllianceRect.minX
            let centerW = centerRight - centerLeft

            circleCenter = CGPoint(x: ((centerLeft + centerRight) / 2).rounded(), y: (height / 2).rounded())
            circleNodeW = compactWide ? 96 : (safeWidth >= 1020 ? 122 : 108)
            circleNodeH = 48
            slotNodeW = allianceW - 12
            slotNodeH = 62

            let maxRByWidth = floor((centerW / 2 - circleNodeW / 2 - 12) / 0.87)
            let minRFor6 = ceil((circleNodeH + 6) / 0.5)
            circleRadius = clamp(min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), min: min(minRFor6, 102), max: 124)
            if centerW >= 360 {
                circleRadius = clamp(min(maxRByWidth, safeWidth >= 1020 ? 124 : 110), min: minRFor6, max: 124)
            }
        } else {
            let outerPad: CGFloat = 8
            outerRobotGap = 28
            circleNodeW = safeWidth >= 520 ? 104 : 96
            circleNodeH = 46
            circleRadius = clamp(floor((safeWidth - 150) / 3.3), min: 102, max: 114)
            let topBandHeight = max(418, (circleRadius * 2 + robotH * 2 + 132).rounded())
            circleCenter = CGPoint(x: (safeWidth / 2).rounded(), y: (topBandHeight / 2).rounded())

            let columnGap: CGFloat = 12
            let halfW = floor((safeWidth - outerPad * 2 - columnGap) / 2)
            let allianceW = max(114, halfW - robotW - outerRobotGap)
            let allianceH: CGFloat = 316
            let allianceTop = topBandHeight + 14

            redAllianceRect = CGRect(x: outerPad + robotW + outerRobotGap, y: allianceTop, width: allianceW, height: allianceH)
            blueAllianceRect = CGRect(x: safeWidth - outerPad - robotW - outerRobotGap - allianceW, y: allianceTop, width: allianceW, height: allianceH)
            slotNodeW = allianceW - 10
            slotNodeH = 56
            height = allianceTop + allianceH + 14
        }

        // Build 6 alliance slots (Red 1-3, Blue 1-3).
        var slots: [RoomTopologySlotPlacement] = []
        let buildSlots: ([AllianceStation], CGRect) -> Void = { stations, rect in
            let headerH: CGFloat = 34
            let padX: CGFloat = 7
            let padBottom: CGFloat = 10
            let slotGap: CGFloat = 10
            let innerH = rect.height - headerH - padBottom
            let slotH = floor((innerH - slotGap * 2) / 3)
            let slotW = rect.width - padX * 2
            for (index, station) in stations.enumerated() {
                let sx = rect.minX + padX
                let sy = rect.minY + headerH + CGFloat(index) * (slotH + slotGap)
                let slotRect = CGRect(x: sx, y: sy, width: slotW, height: slotH)
                slots.append(RoomTopologySlotPlacement(
                    station: station,
                    rect: slotRect,
                    center: CGPoint(x: slotRect.midX, y: slotRect.midY),
                    occupantID: assignedByStation[station]?.id
                ))
            }
        }
        buildSlots([.red1, .red2, .red3], redAllianceRect)
        buildSlots([.blue1, .blue2, .blue3], blueAllianceRect)

        let slotByStation = Dictionary(uniqueKeysWithValues: slots.map { ($0.station, $0) })
        var computers: [RoomTopologyComputerPlacement] = []
        var computerByID: [String: RoomTopologyComputerPlacement] = [:]

        // 1) Unassigned computers around the dashed circle, robots strictly outside the circle.
        let angles = unassignedAngles(count: unassigned.count)
        let centerZoneMinX = mode == .wide ? redAllianceRect.maxX + 10 : 8
        let centerZoneMaxX = mode == .wide ? blueAllianceRect.minX - 10 : width - 8

        for (idx, member) in unassigned.enumerated() {
            let angle = angles[idx]
            let cosA = cos(angle)
            let sinA = sin(angle)
            let cx = (circleCenter.x + circleRadius * cosA).rounded()
            let cy = (circleCenter.y + circleRadius * sinA).rounded()
            let rect = CGRect(
                x: (cx - circleNodeW / 2).rounded(),
                y: (cy - circleNodeH / 2).rounded(),
                width: circleNodeW,
                height: circleNodeH
            )

            var rx: CGFloat
            var ry: CGFloat
            let radialDist = circleRadius + (abs(cosA) < 0.2 ? 76 : 86)
            if abs(cosA) < 0.15 {
                rx = cx
                let signY: CGFloat = sinA >= 0 ? 1 : -1
                ry = clamp(
                    circleCenter.y + signY * (circleRadius + circleNodeH / 2 + 34 + robotH / 2),
                    min: 12 + robotH / 2,
                    max: height - 12 - robotH / 2
                ).rounded()
            } else if abs(sinA) < 0.15 {
                let signX: CGFloat = cosA >= 0 ? 1 : -1
                rx = clamp(
                    circleCenter.x + signX * (circleRadius + circleNodeW / 2 + 36 + robotW / 2),
                    min: centerZoneMinX + robotW / 2,
                    max: centerZoneMaxX - robotW / 2
                ).rounded()
                ry = cy
            } else {
                let signX: CGFloat = cosA >= 0 ? 1 : -1
                let signY: CGFloat = sinA >= 0 ? 1 : -1
                let desiredRx = circleCenter.x + cosA * radialDist
                let clampedRx = clamp(desiredRx, min: centerZoneMinX + robotW / 2, max: centerZoneMaxX - robotW / 2)
                let desiredRy = circleCenter.y + sinA * radialDist
                let minClearY = signY < 0
                    ? rect.minY - 16 - robotH / 2
                    : rect.maxY + 16 + robotH / 2
                let fannedRy = signY < 0 ? min(desiredRy, minClearY) : max(desiredRy, minClearY)
                rx = clampedRx.rounded()
                ry = clamp(fannedRy, min: 12 + robotH / 2, max: height - 12 - robotH / 2).rounded()
                let extraOutX = signX > 0
                    ? min(18, centerZoneMaxX - robotW / 2 - rx)
                    : min(18, rx - (centerZoneMinX + robotW / 2))
                if extraOutX > 0 {
                    rx = (rx + signX * extraOutX).rounded()
                }
            }

            let robotRect = CGRect(
                x: (rx - robotW / 2).rounded(),
                y: (ry - robotH / 2).rounded(),
                width: robotW,
                height: robotH
            )
            let robotCenter = CGPoint(x: rx, y: ry)
            let lineStart = borderAnchor(rect: rect, toward: robotCenter)
            let lineEnd = borderAnchor(rect: robotRect, toward: CGPoint(x: cx, y: cy))
            let badgeCenter = CGPoint(
                x: ((lineStart.x + lineEnd.x) / 2).rounded(),
                y: ((lineStart.y + lineEnd.y) / 2).rounded()
            )
            let placement = RoomTopologyComputerPlacement(
                member: member,
                rect: rect,
                center: CGPoint(x: cx, y: cy),
                robotRect: robotRect,
                robotCenter: robotCenter,
                robotLineStart: lineStart,
                robotLineEnd: lineEnd,
                robotBadgeCenter: badgeCenter
            )
            computers.append(placement)
            computerByID[member.id] = placement
        }

        // 2) Assigned computers in Red/Blue slots, robots strictly outside the alliance rectangle.
        for member in snapshot.members {
            guard let station = member.station, let slot = slotByStation[station] else { continue }
            let nodeW = min(slotNodeW, slot.rect.width - 4)
            let nodeH = min(slotNodeH, slot.rect.height - 14)
            let cx = slot.center.x.rounded()
            let cy = (slot.rect.maxY - nodeH / 2 - 4).rounded()
            let rect = CGRect(
                x: (cx - nodeW / 2).rounded(),
                y: (cy - nodeH / 2).rounded(),
                width: nodeW,
                height: nodeH
            )

            let isRed = station.isRed
            let rx = isRed
                ? (redAllianceRect.minX - outerRobotGap - robotW / 2).rounded()
                : (blueAllianceRect.maxX + outerRobotGap + robotW / 2).rounded()
            let ry = cy
            let robotRect = CGRect(
                x: (rx - robotW / 2).rounded(),
                y: (ry - robotH / 2).rounded(),
                width: robotW,
                height: robotH
            )
            let robotCenter = CGPoint(x: rx, y: ry)
            let lineStart = CGPoint(x: isRed ? rect.minX : rect.maxX, y: cy)
            let lineEnd = CGPoint(x: isRed ? robotRect.maxX : robotRect.minX, y: ry)
            let badgeCenter = CGPoint(
                x: ((lineStart.x + lineEnd.x) / 2).rounded(),
                y: ((lineStart.y + lineEnd.y) / 2).rounded()
            )
            let placement = RoomTopologyComputerPlacement(
                member: member,
                rect: rect,
                center: CGPoint(x: cx, y: cy),
                robotRect: robotRect,
                robotCenter: robotCenter,
                robotLineStart: lineStart,
                robotLineEnd: lineEnd,
                robotBadgeCenter: badgeCenter
            )
            computers.append(placement)
            computerByID[member.id] = placement
        }

        // 3) Peer-to-peer links with lane-separated Bézier curves and collision-free badge placement.
        let validLinks = snapshot.peerLinks.filter { link in
            link.fromID != link.toID && computerByID[link.fromID] != nil && computerByID[link.toID] != nil
        }

        var fixedObstacles: [CGRect] = []
        for c in computers {
            fixedObstacles.append(c.rect)
            fixedObstacles.append(c.robotRect)
            fixedObstacles.append(CGRect(x: c.robotBadgeCenter.x - 11, y: c.robotBadgeCenter.y - 11, width: 22, height: 22))
        }

        let crossLinks = validLinks.filter { link in
            guard let a = computerByID[link.fromID]?.member.station,
                  let b = computerByID[link.toID]?.member.station else { return false }
            return a.isRed != b.isRed
        }

        var peerLinks: [RoomTopologyPeerLinkPlacement] = []
        for (idx, link) in validLinks.enumerated() {
            guard let a = computerByID[link.fromID], let b = computerByID[link.toID] else { continue }
            let aStation = a.member.station
            let bStation = b.member.station
            let bothUnassigned = aStation == nil && bStation == nil
            let sameRed = aStation?.isRed == true && bStation?.isRed == true
            let sameBlue = aStation?.isRed == false && bStation?.isRed == false
            let crossArena = aStation != nil && bStation != nil && !sameRed && !sameBlue

            var fromAnchor = borderAnchor(rect: a.rect, toward: b.center)
            var toAnchor = borderAnchor(rect: b.rect, toward: a.center)
            var control = CGPoint(x: (fromAnchor.x + toAnchor.x) / 2, y: (fromAnchor.y + toAnchor.y) / 2)
            var badgeT: CGFloat = 0.5

            if bothUnassigned {
                let midX = (fromAnchor.x + toAnchor.x) / 2
                let midY = (fromAnchor.y + toAnchor.y) / 2
                let dist = hypot(a.center.x - b.center.x, a.center.y - b.center.y)
                let pull: CGFloat = dist < circleRadius * 1.4 ? 0.34 : 0.08
                control = CGPoint(
                    x: (midX + (circleCenter.x - midX) * pull).rounded(),
                    y: (midY + (circleCenter.y - midY) * pull).rounded()
                )
                let deg = atan2(b.center.y - circleCenter.y, b.center.x - circleCenter.x) * 180 / .pi
                if abs(deg - 90) < 20 {
                    badgeT = 0.56
                } else if deg > 0 && deg < 180 {
                    badgeT = 0.60
                } else {
                    badgeT = 0.48
                }
            } else if sameRed || sameBlue {
                let dir: CGFloat = sameRed ? 1 : -1
                fromAnchor = CGPoint(x: sameRed ? a.rect.maxX : a.rect.minX, y: a.center.y)
                toAnchor = CGPoint(x: sameBlue ? b.rect.minX : b.rect.maxX, y: b.center.y)
                let slotSpan = abs((aStation?.number ?? 1) - (bStation?.number ?? 1))
                let bow: CGFloat = mode == .wide ? (slotSpan >= 2 ? 78 : 34) : (slotSpan >= 2 ? 32 : 16)
                control = CGPoint(
                    x: ((fromAnchor.x + toAnchor.x) / 2 + dir * bow).rounded(),
                    y: ((fromAnchor.y + toAnchor.y) / 2).rounded()
                )
                badgeT = 0.5
            } else if crossArena {
                let crossIdx = crossLinks.firstIndex(where: { $0.id == link.id }) ?? 0
                fromAnchor = CGPoint(x: aStation?.isRed == true ? a.rect.maxX : a.rect.minX, y: a.center.y)
                toAnchor = CGPoint(x: bStation?.isRed == true ? b.rect.maxX : b.rect.minX, y: b.center.y)
                let baseMidX = (fromAnchor.x + toAnchor.x) / 2
                let baseMidY = (fromAnchor.y + toAnchor.y) / 2
                let baseLane = (CGFloat(crossIdx) - CGFloat(crossLinks.count - 1) / 2) * 28
                let tryOffsets: [CGFloat] = [baseLane, baseLane + 44, baseLane - 44, baseLane + 86, baseLane - 86, baseLane + 128, baseLane - 128]
                var chosenCtrl = CGPoint(x: baseMidX.rounded(), y: (baseMidY + baseLane).rounded())
                for off in tryOffsets {
                    let cand = CGPoint(x: baseMidX.rounded(), y: clamp(baseMidY + off, min: 24, max: height - 24).rounded())
                    let samples: [CGFloat] = [0.25, 0.38, 0.5, 0.62, 0.75]
                    let hitsComputer = samples.contains { tSample in
                        let p = quadPoint(fromAnchor, cand, toAnchor, t: tSample)
                        let probe = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
                        return computers.contains { c in
                            c.member.id != a.member.id && c.member.id != b.member.id && rectsOverlap(probe, c.rect, padding: 4)
                        }
                    }
                    if !hitsComputer {
                        chosenCtrl = cand
                        break
                    }
                }
                control = chosenCtrl
                badgeT = clamp(0.46 + CGFloat(crossIdx % 3) * 0.06, min: 0.36, max: 0.66)
            } else {
                if let aStation {
                    fromAnchor = CGPoint(x: aStation.isRed ? a.rect.maxX : a.rect.minX, y: a.center.y)
                }
                if let bStation {
                    toAnchor = CGPoint(x: bStation.isRed ? b.rect.maxX : b.rect.minX, y: b.center.y)
                }
                let spread = CGFloat((idx % 3) - 1) * 18
                control = CGPoint(
                    x: ((fromAnchor.x + toAnchor.x) / 2).rounded(),
                    y: ((fromAnchor.y + toAnchor.y) / 2 + spread).rounded()
                )
                badgeT = 0.5
            }

            let badgeSize = peerBadgeSize(for: link)
            let idealCenter = quadPoint(fromAnchor, control, toAnchor, t: badgeT)
            let badgeRect = CGRect(
                x: (idealCenter.x - badgeSize.width / 2).rounded(),
                y: (idealCenter.y - badgeSize.height / 2).rounded(),
                width: badgeSize.width,
                height: badgeSize.height
            )
            peerLinks.append(RoomTopologyPeerLinkPlacement(
                link: link,
                from: fromAnchor,
                to: toAnchor,
                control: control,
                badgeRect: badgeRect,
                badgeCenter: CGPoint(x: idealCenter.x.rounded(), y: idealCenter.y.rounded()),
                overallStatus: link.overallStatus
            ))
        }

        // Deterministic collision-free badge solver (re-anchors control point so curve passes through badge).
        var placedBadgeRects: [CGRect] = []
        for idx in peerLinks.indices {
            let pl = peerLinks[idx]
            let size = pl.badgeRect.size
            let bothUnassigned = computerByID[pl.link.fromID]?.member.station == nil &&
                computerByID[pl.link.toID]?.member.station == nil
            let chordDx = pl.to.x - pl.from.x
            let chordDy = pl.to.y - pl.from.y
            let chordLen = max(1, hypot(chordDx, chordDy))
            var nx = -chordDy / chordLen
            var ny = chordDx / chordLen
            if bothUnassigned {
                let midX = (pl.from.x + pl.to.x) / 2
                let midY = (pl.from.y + pl.to.y) / 2
                if nx * (circleCenter.x - midX) + ny * (circleCenter.y - midY) < 0 {
                    nx = -nx
                    ny = -ny
                }
            }

            let ts: [CGFloat] = [0.5, 0.44, 0.56, 0.38, 0.62, 0.32, 0.68]
            let offsets: [CGFloat] = [0, 12, -12, 22, -22, 34, -34]

            func isClear(_ r: CGRect, requireInsideRing: Bool) -> Bool {
                if r.minX < 4 || r.minY < 4 || r.maxX > width - 4 || r.maxY > height - 4 { return false }
                if requireInsideRing {
                    if hypot(r.midX - circleCenter.x, r.midY - circleCenter.y) > circleRadius - 8 { return false }
                }
                for obs in fixedObstacles where rectsOverlap(r, obs, padding: 3) { return false }
                for other in placedBadgeRects where rectsOverlap(r, other, padding: 4) { return false }
                return true
            }

            var chosen: CGRect?
            if bothUnassigned {
                innerSearch: for off in offsets {
                    for t in ts {
                        let pt = quadPoint(pl.from, pl.control, pl.to, t: t)
                        let cand = CGRect(
                            x: (pt.x + nx * off - size.width / 2).rounded(),
                            y: (pt.y + ny * off - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: true) {
                            chosen = cand
                            break innerSearch
                        }
                    }
                }
            }
            if chosen == nil {
                searchLoop: for off in offsets {
                    for t in ts {
                        let pt = quadPoint(pl.from, pl.control, pl.to, t: t)
                        let cand = CGRect(
                            x: (pt.x + nx * off - size.width / 2).rounded(),
                            y: (pt.y + ny * off - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: false) {
                            chosen = cand
                            break searchLoop
                        }
                    }
                }
            }

            if chosen == nil {
                let origin = pl.badgeCenter
                spiral: for radius in stride(from: CGFloat(8), through: 120, by: 8) {
                    for step in 0..<16 {
                        let theta = CGFloat(step) * .pi * 2 / 16
                        let cand = CGRect(
                            x: (origin.x + cos(theta) * radius - size.width / 2).rounded(),
                            y: (origin.y + sin(theta) * radius - size.height / 2).rounded(),
                            width: size.width,
                            height: size.height
                        )
                        if isClear(cand, requireInsideRing: false) {
                            chosen = cand
                            break spiral
                        }
                    }
                }
            }

            if let chosen {
                peerLinks[idx].badgeRect = chosen
                peerLinks[idx].badgeCenter = CGPoint(x: chosen.midX.rounded(), y: chosen.midY.rounded())
                let newCtrl = CGPoint(
                    x: (2 * peerLinks[idx].badgeCenter.x - (pl.from.x + pl.to.x) / 2).rounded(),
                    y: (2 * peerLinks[idx].badgeCenter.y - (pl.from.y + pl.to.y) / 2).rounded()
                )
                peerLinks[idx] = RoomTopologyPeerLinkPlacement(
                    link: pl.link,
                    from: pl.from,
                    to: pl.to,
                    control: newCtrl,
                    badgeRect: chosen,
                    badgeCenter: peerLinks[idx].badgeCenter,
                    overallStatus: pl.overallStatus
                )
            }
            placedBadgeRects.append(peerLinks[idx].badgeRect)
        }

        return RoomTopologyLayout(
            mode: mode,
            width: width,
            height: height,
            circleCenter: circleCenter,
            circleRadius: circleRadius,
            redAllianceRect: redAllianceRect,
            blueAllianceRect: blueAllianceRect,
            slots: slots,
            computers: computers,
            peerLinks: peerLinks
        )
    }

    private static func clamp(_ v: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
        Swift.max(low, Swift.min(high, v))
    }

    private static func quadPoint(_ p0: CGPoint, _ pc: CGPoint, _ p1: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(
            x: u * u * p0.x + 2 * u * t * pc.x + t * t * p1.x,
            y: u * u * p0.y + 2 * u * t * pc.y + t * t * p1.y
        )
    }

    private static func borderAnchor(rect: CGRect, toward target: CGPoint) -> CGPoint {
        let cx = rect.midX
        let cy = rect.midY
        let dx = target.x - cx
        let dy = target.y - cy
        if abs(dx) < 0.001 && abs(dy) < 0.001 { return CGPoint(x: cx, y: cy) }
        let hw = rect.width / 2
        let hh = rect.height / 2
        let tx = abs(dx) > 0.001 ? hw / abs(dx) : CGFloat.infinity
        let ty = abs(dy) > 0.001 ? hh / abs(dy) : CGFloat.infinity
        let t = min(tx, ty)
        return CGPoint(x: cx + dx * t, y: cy + dy * t)
    }

    private static func peerBadgeSize(for link: RoomTopologyPeerLink) -> CGSize {
        let count = max(1, link.transports.count)
        return CGSize(width: CGFloat(14 + count * 15), height: 20)
    }

    private static func unassignedAngles(count: Int) -> [CGFloat] {
        switch count {
        case 0: return []
        case 1: return [-CGFloat.pi / 2]
        case 2: return [-CGFloat.pi / 2, CGFloat.pi / 2]
        case 3: return [-CGFloat.pi / 2, CGFloat.pi / 6, 5 * CGFloat.pi / 6]
        case 4: return [-3 * CGFloat.pi / 4, -CGFloat.pi / 4, CGFloat.pi / 4, 3 * CGFloat.pi / 4]
        default:
            let start = -CGFloat.pi / 2
            let step = (2 * CGFloat.pi) / CGFloat(count)
            return (0..<count).map { index -> CGFloat in
                start + CGFloat(index) * step
            }
        }
    }
}

// MARK: - Isolated Local Simulation Scenarios (SwiftUI Preview Only)

enum PracticeRoomSimulationPreset: String, CaseIterable, Identifiable, Sendable {
    case sixAllUnassigned
    case sixPartiallyAssigned
    case sixFullyAssigned
    case linkDropAndRobotFaults
    case v2EmergencyAndStale
    case oneHostUnassigned
    case memberPerspective

    var id: Self { self }

    var title: String {
        switch self {
        case .sixAllUnassigned: return tr("6 台全部未分配")
        case .sixPartiallyAssigned: return tr("6 台部分分配")
        case .sixFullyAssigned: return tr("6 台全部分配")
        case .linkDropAndRobotFaults: return tr("链路中断与机器人状态")
        case .v2EmergencyAndStale: return tr("急停锁存与过期未知")
        case .oneHostUnassigned: return tr("单机建房（未分配）")
        case .memberPerspective: return tr("普通成员视角")
        }
    }
}
