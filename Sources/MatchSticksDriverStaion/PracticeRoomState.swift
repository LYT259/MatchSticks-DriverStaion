import DSCore
import Observation

enum PracticeRoomPhase: String, CaseIterable, Identifiable {
    case auto, transition, teleop

    var id: Self { self }
}

enum PracticeRoomStage {
    case entry, lobby, running, finished
}

struct PracticeRoomMember: Identifiable, Equatable {
    let id: String
    var name: String
    var isHost: Bool
    var station: AllianceStation?
    var isReady: Bool
    var platform: RoomComputerPlatform = .macOS
    var roomConnected: Bool = true
    var robotState: RoomRobotConnectionState = .disconnected
    var robotMedium: RoomRobotLinkMedium = .none
    var robotLabel: String? = nil
    var isSimulated: Bool = true
}

/// 联机练习房间的本地内存状态：只驱动 SwiftUI 本地预览与演示流程，不涉及网络、蓝牙或机器人控制。
@MainActor
@Observable
final class PracticeRoomState {
    private(set) var codeInput = ""
    private(set) var roomCode = ""
    private(set) var stage: PracticeRoomStage = .entry
    private(set) var isHost = false
    private(set) var localMemberID: String?
    private(set) var members: [PracticeRoomMember] = []
    private(set) var peerLinks: [RoomTopologyPeerLink] = []
    private(set) var durations: [PracticeRoomPhase: Int] = [:]
    private(set) var editPermissions: [String: Set<PracticeRoomPhase>] = [:]
    private(set) var permissionMemberID = "ds-a"
    private(set) var currentPhase: PracticeRoomPhase = .auto
    private(set) var participantIDs: [String] = []
    private(set) var activePreset: PracticeRoomSimulationPreset = .sixAllUnassigned

    init() {
        resetToEntry()
    }

    var canJoin: Bool {
        codeInput.count == 6 && codeInput.allSatisfy { $0.isASCII && $0.isNumber }
    }

    var isInRoom: Bool {
        stage != .entry
    }

    var localMember: PracticeRoomMember? {
        guard let localMemberID else { return nil }
        return members.first { $0.id == localMemberID }
    }

    var participants: [PracticeRoomMember] {
        members.filter { participantIDs.contains($0.id) }
    }

    var readyParticipants: [PracticeRoomMember] {
        members.filter(\.isReady)
    }

    var canStart: Bool {
        isHost && stage == .lobby && localMember?.isReady == true
    }

    var remainingSeconds: Int {
        stage == .running ? duration(for: currentPhase) : 0
    }

    /// 供独立拓扑可视化组件消费的只读展示快照（保持清晰接口以便后续接入真实协议）。
    var topologySnapshot: RoomTopologySnapshot {
        RoomTopologySnapshot(
            isSimulatedPreview: true,
            roomCode: roomCode,
            localMemberID: localMemberID,
            viewerIsHost: isHost,
            canAssignStations: isHost && stage == .lobby,
            canUnassignStations: isHost && stage == .lobby,
            canKickMembers: isHost && stage == .lobby,
            members: members.map { member in
                RoomTopologyMember(
                    id: member.id,
                    name: member.name,
                    isHost: member.isHost,
                    isLocal: member.id == localMemberID,
                    isSimulated: member.isSimulated,
                    platform: member.platform,
                    station: member.station,
                    isReady: member.isReady,
                    roomConnected: member.roomConnected,
                    robotState: member.robotState,
                    robotMedium: member.robotMedium,
                    robotLabel: member.robotLabel
                )
            },
            peerLinks: peerLinks
        )
    }

    func updateCodeInput(_ value: String) {
        codeInput = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
    }

    /// 房主建房后默认进入未分配状态（不默认占红 1）。
    func createRoom() {
        guard stage == .entry else { return }
        codeInput = ""
        roomCode = "026451"
        stage = .lobby
        isHost = true
        localMemberID = "ds-h"
        loadDemoRoom(preset: .sixAllUnassigned)
    }

    /// 成员入房后默认进入未分配状态（房主与新成员均不默认占红 1）。
    func joinRoom() {
        guard stage == .entry, canJoin else { return }
        roomCode = codeInput
        stage = .lobby
        isHost = false
        localMemberID = "ds-b"
        loadDemoRoom(preset: .sixAllUnassigned)
    }

    func leaveRoom() {
        resetToEntry()
    }

    func toggleLocalReady() {
        guard stage == .lobby, let index = localMemberIndex else { return }
        members[index].isReady.toggle()
    }

    func assign(memberID: String, station: AllianceStation?) {
        guard isHost, stage == .lobby, let index = memberIndex(memberID) else { return }
        if let station {
            guard stationOwner(for: station, excluding: memberID) == nil else { return }
        }
        members[index].station = station
    }

    func unassign(memberID: String) {
        assign(memberID: memberID, station: nil)
    }

    func kickMember(memberID: String) {
        guard isHost, stage == .lobby,
              let index = memberIndex(memberID), !members[index].isHost else { return }
        members.remove(at: index)
        peerLinks.removeAll { $0.fromID == memberID || $0.toID == memberID }
        editPermissions.removeValue(forKey: memberID)
        if permissionMemberID == memberID {
            permissionMemberID = members.first(where: { !$0.isHost })?.id ?? ""
        }
    }

    func stationOwner(for station: AllianceStation, excluding: String? = nil) -> PracticeRoomMember? {
        members.first { $0.station == station && $0.id != excluding }
    }

    func selectPermissionMember(memberID: String) {
        guard isHost, stage == .lobby,
              let index = memberIndex(memberID), !members[index].isHost else { return }
        permissionMemberID = memberID
    }

    func canEdit(phase: PracticeRoomPhase) -> Bool {
        guard stage == .lobby else { return false }
        if isHost { return true }
        guard let localMemberID else { return false }
        return editPermissions[localMemberID]?.contains(phase) == true
    }

    func duration(for phase: PracticeRoomPhase) -> Int {
        durations[phase] ?? 0
    }

    func setDuration(_ seconds: Int, for phase: PracticeRoomPhase) {
        guard stage == .lobby, canEdit(phase: phase), (1...999).contains(seconds) else { return }
        durations[phase] = seconds
    }

    func setPermission(_ allowed: Bool, memberID: String, phase: PracticeRoomPhase) {
        guard isHost, stage == .lobby,
              let index = memberIndex(memberID), !members[index].isHost else { return }
        if allowed {
            editPermissions[memberID, default: []].insert(phase)
        } else {
            editPermissions[memberID]?.remove(phase)
        }
    }

    func startMatch() {
        guard canStart else { return }
        beginMatch()
    }

    /// 演示用：非房主在本地预览房主发起同步开赛后的状态。
    /// 远端房主会先准备再开赛，因此先把 DS H 标为 Ready，再按 Ready 快照开赛。
    func simulateHostStart() {
        guard !isHost, stage == .lobby, localMember?.isReady == true else { return }
        if let hostIndex = members.firstIndex(where: \.isHost) {
            members[hostIndex].isReady = true
        }
        beginMatch()
    }

    func advanceDemo() {
        guard stage == .running else { return }
        switch currentPhase {
        case .auto:
            currentPhase = .transition
        case .transition:
            currentPhase = .teleop
        case .teleop:
            stage = .finished
        }
    }

    func finishDemo() {
        guard stage == .running else { return }
        stage = .finished
    }

    func returnToLobby() {
        guard stage == .finished else { return }
        for index in members.indices {
            members[index].isReady = false
        }
        participantIDs = []
        currentPhase = .auto
        stage = .lobby
    }

    // MARK: - Isolated Local Simulation Controls (Preview Only)

    func applyPreset(_ preset: PracticeRoomSimulationPreset) {
        guard stage == .lobby else { return }
        activePreset = preset
        switch preset {
        case .oneHostUnassigned:
            isHost = true
            localMemberID = "ds-h"
            var host = Self.baseSixMembers[0]
            host.station = nil
            host.isReady = false
            host.robotState = .disconnected
            host.robotMedium = .none
            members = [host]
            peerLinks = []
            permissionMemberID = ""

        case .sixAllUnassigned:
            members = Self.baseSixMembers
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()

        case .sixPartiallyAssigned:
            var list = Self.baseSixMembers
            list[0].station = .red1
            list[1].station = .blue1
            list[2].station = .red2
            list[3].station = .blue2
            // list[4], list[5] remain unassigned on the dashed circle
            members = list
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()

        case .sixFullyAssigned:
            var list = Self.baseSixMembers
            list[0].station = .red1
            list[2].station = .red2
            list[4].station = .red3
            list[1].station = .blue1
            list[3].station = .blue2
            list[5].station = .blue3
            members = list
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()

        case .linkDropAndRobotFaults:
            var list = Self.baseSixMembers
            list[0].station = .red1
            list[0].robotState = .connected
            list[0].robotMedium = .ethernet
            list[1].station = .blue1
            list[1].robotState = .connected
            list[1].robotMedium = .wifi
            list[2].station = .red2
            list[2].robotState = .connecting
            list[2].robotMedium = .wifi
            list[3].station = .blue2
            list[3].roomConnected = true
            list[3].robotState = .disconnected
            list[3].robotMedium = .none
            list[4].station = .red3
            list[4].robotState = .interrupted
            list[4].robotMedium = .ethernet
            list[5].station = nil
            list[5].roomConnected = false
            list[5].isReady = false
            list[5].robotState = .unknown
            list[5].robotMedium = .unknown
            members = list
            peerLinks = [
                RoomTopologyPeerLink(id: "ds-h-ds-a", fromID: "ds-h", toID: "ds-a", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .interrupted),
                    RoomPeerTransport(kind: .wifi, status: .connected),
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-b", fromID: "ds-h", toID: "ds-b", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .connected),
                    RoomPeerTransport(kind: .wifi, status: .degraded),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-c", fromID: "ds-h", toID: "ds-c", transports: [
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-d", fromID: "ds-h", toID: "ds-d", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .connected),
                    RoomPeerTransport(kind: .wifi, status: .connected),
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-e", fromID: "ds-h", toID: "ds-e", transports: [
                    RoomPeerTransport(kind: .wifi, status: .interrupted),
                    RoomPeerTransport(kind: .bluetooth, status: .interrupted),
                ]),
            ]
            ensureValidSelectionAndPermissions()

        case .memberPerspective:
            isHost = false
            localMemberID = "ds-b"
            var list = Self.baseSixMembers
            list[0].station = nil
            list[1].station = .blue1
            list[2].station = .red1
            list[3].station = nil
            list[4].station = .blue2
            list[5].station = nil
            members = list
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()
        }
    }

    func setSimulatedMemberCount(_ count: Int) {
        guard stage == .lobby else { return }
        let clamped = max(1, min(6, count))
        let existingByID = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
        var nextMembers: [PracticeRoomMember] = []
        for idx in 0..<clamped {
            let template = Self.baseSixMembers[idx]
            if let existing = existingByID[template.id] {
                nextMembers.append(existing)
            } else {
                var added = template
                added.station = nil
                nextMembers.append(added)
            }
        }
        members = nextMembers
        let activeIDs = Set(nextMembers.map(\.id))
        let existingLinkByID = Dictionary(uniqueKeysWithValues: peerLinks.map { ($0.id, $0) })
        peerLinks = Self.baseSixPeerLinks
            .filter { activeIDs.contains($0.fromID) && activeIDs.contains($0.toID) }
            .map { existingLinkByID[$0.id] ?? $0 }
        if let local = localMemberID, !activeIDs.contains(local) {
            localMemberID = nextMembers.first?.id
            isHost = (localMemberID == "ds-h")
        }
        ensureValidSelectionAndPermissions()
    }

    func cycleSimulatedRobotState(memberID: String) {
        guard stage == .lobby, let index = memberIndex(memberID) else { return }
        let cycle: [(RoomRobotConnectionState, RoomRobotLinkMedium)] = [
            (.connected, .ethernet),
            (.connected, .wifi),
            (.connecting, .wifi),
            (.interrupted, .ethernet),
            (.disconnected, .none),
            (.unknown, .unknown),
        ]
        let current = (members[index].robotState, members[index].robotMedium)
        let currentIdx = cycle.firstIndex { $0.0 == current.0 && $0.1 == current.1 } ?? -1
        let next = cycle[(currentIdx + 1) % cycle.count]
        members[index].robotState = next.0
        members[index].robotMedium = next.1
    }

    func toggleSimulatedPeerTransport(linkID: String, kind: RoomPeerTransportKind) {
        guard stage == .lobby, let index = peerLinks.firstIndex(where: { $0.id == linkID }) else { return }
        var transports = peerLinks[index].transports
        if let existingIdx = transports.firstIndex(where: { $0.kind == kind }) {
            if transports[existingIdx].status == .connected {
                transports[existingIdx].status = .interrupted
            } else {
                transports.remove(at: existingIdx)
                if transports.isEmpty {
                    transports = [RoomPeerTransport(kind: kind, status: .interrupted)]
                }
            }
        } else {
            transports.append(RoomPeerTransport(kind: kind, status: .connected))
        }
        transports.sort { $0.kind.sortOrder < $1.kind.sortOrder }
        peerLinks[index].transports = transports
    }

    private var localMemberIndex: Int? {
        guard let localMemberID else { return nil }
        return memberIndex(localMemberID)
    }

    private func memberIndex(_ memberID: String) -> Int? {
        members.firstIndex { $0.id == memberID }
    }

    private func beginMatch() {
        participantIDs = readyParticipants.map(\.id)
        currentPhase = .auto
        stage = .running
    }

    private func ensureValidSelectionAndPermissions() {
        let nonHostIDs = members.filter { !$0.isHost }.map(\.id)
        if !nonHostIDs.contains(permissionMemberID) {
            permissionMemberID = nonHostIDs.first ?? ""
        }
        for id in nonHostIDs where editPermissions[id] == nil {
            editPermissions[id] = Self.defaultPermissions[id] ?? []
        }
    }

    private func loadDemoRoom(preset: PracticeRoomSimulationPreset) {
        durations = Self.defaultDurations
        editPermissions = Self.defaultPermissions
        permissionMemberID = "ds-a"
        currentPhase = .auto
        participantIDs = []
        activePreset = preset
        members = Self.baseSixMembers
        peerLinks = Self.baseSixPeerLinks
        ensureValidSelectionAndPermissions()
    }

    private func resetToEntry() {
        codeInput = ""
        roomCode = ""
        stage = .entry
        isHost = false
        localMemberID = nil
        members = []
        peerLinks = []
        durations = Self.defaultDurations
        editPermissions = Self.defaultPermissions
        permissionMemberID = "ds-a"
        currentPhase = .auto
        participantIDs = []
        activePreset = .sixAllUnassigned
    }

    private static let baseSixMembers: [PracticeRoomMember] = [
        PracticeRoomMember(
            id: "ds-h", name: "DS H", isHost: true, station: nil, isReady: false,
            platform: .macOS, roomConnected: true, robotState: .connected, robotMedium: .ethernet, robotLabel: "1234"
        ),
        PracticeRoomMember(
            id: "ds-a", name: "DS A", isHost: false, station: nil, isReady: true,
            platform: .windows11, roomConnected: true, robotState: .connected, robotMedium: .wifi, robotLabel: "254"
        ),
        PracticeRoomMember(
            id: "ds-b", name: "DS B", isHost: false, station: nil, isReady: false,
            platform: .windows10, roomConnected: true, robotState: .connecting, robotMedium: .wifi, robotLabel: "1678"
        ),
        PracticeRoomMember(
            id: "ds-c", name: "DS C", isHost: false, station: nil, isReady: true,
            platform: .ubuntu, roomConnected: true, robotState: .disconnected, robotMedium: .none, robotLabel: "971"
        ),
        PracticeRoomMember(
            id: "ds-d", name: "DS D", isHost: false, station: nil, isReady: false,
            platform: .macOS, roomConnected: true, robotState: .interrupted, robotMedium: .ethernet, robotLabel: "1323"
        ),
        PracticeRoomMember(
            id: "ds-e", name: "DS E", isHost: false, station: nil, isReady: false,
            platform: .ubuntu, roomConnected: true, robotState: .unknown, robotMedium: .unknown, robotLabel: "2910"
        ),
    ]

    private static let baseSixPeerLinks: [RoomTopologyPeerLink] = [
        RoomTopologyPeerLink(id: "ds-h-ds-a", fromID: "ds-h", toID: "ds-a", transports: [
            RoomPeerTransport(kind: .ethernet, status: .connected),
            RoomPeerTransport(kind: .wifi, status: .connected),
            RoomPeerTransport(kind: .bluetooth, status: .connected),
        ]),
        RoomTopologyPeerLink(id: "ds-h-ds-b", fromID: "ds-h", toID: "ds-b", transports: [
            RoomPeerTransport(kind: .wifi, status: .connected),
            RoomPeerTransport(kind: .bluetooth, status: .connected),
        ]),
        RoomTopologyPeerLink(id: "ds-h-ds-c", fromID: "ds-h", toID: "ds-c", transports: [
            RoomPeerTransport(kind: .ethernet, status: .connected),
            RoomPeerTransport(kind: .wifi, status: .connected),
        ]),
        RoomTopologyPeerLink(id: "ds-h-ds-d", fromID: "ds-h", toID: "ds-d", transports: [
            RoomPeerTransport(kind: .bluetooth, status: .connected),
        ]),
        RoomTopologyPeerLink(id: "ds-h-ds-e", fromID: "ds-h", toID: "ds-e", transports: [
            RoomPeerTransport(kind: .ethernet, status: .interrupted),
            RoomPeerTransport(kind: .wifi, status: .connected),
            RoomPeerTransport(kind: .bluetooth, status: .connected),
        ]),
    ]

    private static let defaultDurations: [PracticeRoomPhase: Int] = [
        .auto: 15,
        .transition: 3,
        .teleop: 135,
    ]

    private static let defaultPermissions: [String: Set<PracticeRoomPhase>] = [
        "ds-h": [],
        "ds-a": [.auto],
        "ds-b": [.transition],
        "ds-c": [],
        "ds-d": [],
        "ds-e": [],
    ]
}
