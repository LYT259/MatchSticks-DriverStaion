import DSCore
import Foundation
import Observation

enum PracticeRoomPhase: String, CaseIterable, Identifiable, Sendable {
    case auto, transition, teleop

    var id: Self { self }

    var corePhase: MatchRoomPhase {
        switch self {
        case .auto: return .auto
        case .transition: return .transition
        case .teleop: return .teleop
        }
    }

    init(corePhase: MatchRoomPhase) {
        switch corePhase {
        case .auto: self = .auto
        case .transition: self = .transition
        case .teleop: self = .teleop
        }
    }
}

enum PracticeRoomStage: Equatable, Sendable {
    case entry
    case connecting
    case lobby
    case armed
    case running
    case finished
}

enum PracticeRoomMode: Equatable, Sendable {
    /// 真实 DSCore 局域网联机房间（使用 MatchRoomHostTransport / MatchRoomClientTransport / Discovery）。
    case live
    /// 严格隔离的本地模拟预览模式（仅展示未接入协议的 v2 形态与急停场景，零网络/蓝牙/机器人调用）。
    case preview
}

struct PracticeRoomInterfaceOption: Identifiable, Equatable, Sendable {
    let name: String
    let index: UInt32
    let address: String
    let broadcast: String

    var id: String { "\(index):\(address)" }
}

struct PracticeRoomMember: Identifiable, Equatable, Sendable {
    let id: String
    var deviceID: String? = nil
    var name: String
    var isHost: Bool
    var station: AllianceStation?
    var isReady: Bool
    var platform: RoomComputerPlatform = .macOS
    var osFamily: String = "macOS"
    var osVersion: String? = nil
    var osDistribution: String? = nil
    var roomConnected: Bool = true
    var presenceState: RoomPresenceState = .online
    var presenceEvidence: RoomEvidenceSource = .unavailable
    var presenceStale: Bool = false
    var remoteEvidenceStale: Bool = false
    var robotState: RoomRobotConnectionState = .disconnected
    var robotMedium: RoomRobotLinkMedium = .none
    var robotEvidence: RoomEvidenceSource = .unavailable
    var robotStale: Bool = false
    var robotLabel: String? = nil
    var emergencyState: RoomEmergencyState = .unknown
    var emergencyEvidence: RoomEvidenceSource = .unavailable
    var emergencyStale: Bool = false
    var emergencyOriginMemberID: UInt32? = nil
    var emergencyIncidentSequence: String? = nil
    var emergencyLastKnownState: RoomEmergencyLastKnown? = nil
    var isSimulated: Bool = true

    var emergencyDisplayKind: RoomEmergencyDisplayKind {
        RoomTopologyMember.classifyEmergencyDisplay(
            state: emergencyState,
            evidence: emergencyEvidence,
            stale: emergencyStale
        )
    }

    func hasStaleRemoteEvidence(localMemberID: String?) -> Bool {
        let isLocal = (localMemberID != nil && id == localMemberID)
        return !isLocal && (remoteEvidenceStale || presenceStale || robotStale || emergencyStale)
    }
}

/// 联机练习房间状态管理器（SwiftUI 端 ADR-0031 P6）：
/// - 默认 `.live` 模式直接接入 DSCore 真实局域网房间传输（TCP 19795）、UDP 发现与本机 DSModel 只读观测；
/// - 绝不绕过 SafetyGate 自动使能机器人，房间安全中止时 fail-closed 调用 `onSafetyDisable`；
/// - `.preview` 模拟预览模式严格隔离，零网络/套接字占用，进入真实房间时自动退出预览。
@MainActor
@Observable
final class PracticeRoomState {
    // MARK: - Mode & Live Transport Config
    private(set) var mode: PracticeRoomMode = .live
    private(set) var displayNameInput: String = "Driver Station"
    private(set) var selectedInterfaceName: String = ""
    private(set) var availableInterfaces: [PracticeRoomInterfaceOption] = []
    private(set) var hostAddressInput: String = ""
    private(set) var discoveryRunning: Bool = false
    private(set) var discoveryCompletedEmpty: Bool = false
    private(set) var discoveryHits: [MatchRoomDiscoveryHit] = []
    private(set) var boundEndpointDescription: String = ""
    private(set) var liveLinkSummary: String = ""
    private(set) var isHostLostOrStale: Bool = false
    private(set) var statusBanner: String? = nil
    private(set) var errorBanner: String? = nil
    private(set) var localObservation: PracticeRoomLocalObservation = PracticeRoomLocalObservation()

    // MARK: - Shared Presentation State (Live or Isolated Preview)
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
    private(set) var previewTopologyOverride: RoomTopologySnapshot? = nil

    /// Fail-closed safety hook invoked whenever DSCore emits `.disableAndAbort`.
    /// Never called to enable the robot.
    var onSafetyDisable: (() -> Void)?

    // MARK: - Live DSCore Transport Handles (nil in preview mode & idle entry)
    @ObservationIgnored private let liveBindingOverride: MatchRoomTransportBinding?
    @ObservationIgnored private let livePort: UInt16
    @ObservationIgnored private let liveTimings: MatchRoomTimings
    @ObservationIgnored private let discoveryTimeout: TimeInterval
    @ObservationIgnored private let localDeviceID: String
    @ObservationIgnored private let localOSVersion: String
    @ObservationIgnored private var hostTransport: MatchRoomHostTransport?
    @ObservationIgnored private var discoveryResponder: MatchRoomDiscoveryResponder?
    @ObservationIgnored private var clientTransport: MatchRoomClientTransport?
    @ObservationIgnored private var discoverySearch: MatchRoomDiscoverySearch?
    @ObservationIgnored private var liveRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var liveTopologyCache: RoomTopologySnapshot?
    @ObservationIgnored private var liveUpdatedAtMs: UInt64?
    @ObservationIgnored private var liveRevision: UInt64 = 0
    @ObservationIgnored private var lastAppliedLiveKey: LiveProjectionKey?
    @ObservationIgnored private var displayNameUserEdited = false

    private struct LiveProjectionKey: Equatable {
        let snapshot: MatchRoomSnapshot
        let roomID: MatchRoomID?
        let revision: UInt64
        let localID: MatchRoomMemberID?
        let viewerIsHost: Bool
        let isStale: Bool
        let localObservation: PracticeRoomLocalObservation
        let updatedAtMs: UInt64?
    }

    init(
        previewMode: Bool = false,
        bindingOverride: MatchRoomTransportBinding? = nil,
        port: UInt16 = MatchRoomTransportDefaults.port,
        timings: MatchRoomTimings = MatchRoomTimings(),
        discoveryTimeout: TimeInterval = 1.5,
        deviceID: String? = nil,
        deviceIDDirectory: URL? = nil,
        localOSVersion: String? = nil
    ) {
        self.liveBindingOverride = bindingOverride
        self.livePort = port
        self.liveTimings = timings
        self.discoveryTimeout = discoveryTimeout
        self.localDeviceID = RoomLocalDeviceIdentityStore.normalizeUUID(deviceID)
            ?? (previewMode ? UUID().uuidString.lowercased() : RoomLocalDeviceIdentityStore.loadOrCreate(directoryURL: deviceIDDirectory))
        self.localOSVersion = localOSVersion ?? RoomLocalOSInfo.currentVersionString
        self.mode = previewMode ? .preview : .live
        resetState(preserveMode: true)
        if !previewMode {
            refreshInterfaces()
        }
    }

    deinit {
        liveRefreshTask?.cancel()
        discoverySearch?.cancel()
        discoveryResponder?.stop()
        _ = hostTransport?.stop()
        _ = clientTransport?.stop()
    }

    // MARK: - Derived Properties

    var isPreviewMode: Bool { mode == .preview }

    var isValidDisplayName: Bool {
        MatchRoomText.isValidName(displayNameInput)
    }

    var isValidHostAddress: Bool {
        let trimmed = hostAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || SocketCompat.parseIPv4(trimmed) != nil
    }

    var canJoin: Bool {
        let codeValid = codeInput.count == 6 && codeInput.allSatisfy { $0.isASCII && $0.isNumber }
        if isPreviewMode { return codeValid }
        guard codeValid, isValidDisplayName, isValidHostAddress else { return false }
        let trimmed = hostAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return true }
        return discoveryHits.contains { $0.roomCode.rawValue == codeInput }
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
        if isPreviewMode {
            return isHost && stage == .lobby && localMember?.isReady == true
        }
        return false
    }

    var remainingSeconds: Int {
        stage == .running ? duration(for: currentPhase) : 0
    }

    var actualBoundPort: UInt16? {
        hostTransport?.boundEndpoint?.port
    }

    /// 供独立拓扑可视化组件消费的只读展示快照。
    var topologySnapshot: RoomTopologySnapshot {
        if !isPreviewMode, let liveTopologyCache {
            return liveTopologyCache
        }
        if isPreviewMode, let previewTopologyOverride {
            return previewTopologyOverride
        }
        return RoomTopologySnapshot(
            isSimulatedPreview: isPreviewMode,
            protocolKind: isPreviewMode ? .msrmV2 : .none,
            roomID: nil,
            roomCode: roomCode,
            revision: String(liveRevision),
            dataSource: isPreviewMode ? .simulatedPreview : .unavailable,
            updatedAtMs: liveUpdatedAtMs.map(String.init),
            isStale: isHostLostOrStale,
            localMemberID: localMemberID,
            viewerIsHost: isHost,
            canAssignStations: isHost && stage == .lobby && !isHostLostOrStale,
            canUnassignStations: isPreviewMode && isHost && stage == .lobby && !isHostLostOrStale,
            canKickMembers: isHost && stage == .lobby && !isHostLostOrStale,
            members: members.map { member in
                let isLocal = member.id == localMemberID
                let remoteStale = !isLocal && (member.remoteEvidenceStale || member.presenceStale || member.robotStale || member.emergencyStale)
                return RoomTopologyMember(
                    id: member.id,
                    deviceID: member.deviceID,
                    name: member.name,
                    isHost: member.isHost,
                    isLocal: isLocal,
                    isSimulated: member.isSimulated,
                    platform: member.platform,
                    osFamily: member.osFamily,
                    osVersion: member.osVersion,
                    osDistribution: member.osDistribution,
                    station: member.station,
                    isReady: !isHostLostOrStale && member.isReady,
                    roomConnected: member.roomConnected,
                    presenceState: member.presenceState,
                    presenceEvidence: member.presenceEvidence,
                    presenceStale: member.presenceStale,
                    remoteEvidenceStale: remoteStale,
                    robotState: member.robotState,
                    robotMedium: member.robotMedium,
                    robotEvidence: member.robotEvidence,
                    robotStale: member.robotStale,
                    robotLabel: member.robotLabel,
                    emergencyState: member.emergencyState,
                    emergencyEvidence: member.emergencyEvidence,
                    emergencyStale: member.emergencyStale,
                    emergencyOriginMemberID: member.emergencyOriginMemberID,
                    emergencyIncidentSequence: member.emergencyIncidentSequence,
                    emergencyLastKnownState: member.emergencyLastKnownState
                )
            },
            peerLinks: peerLinks
        )
    }

    // MARK: - Local DSModel Read-Only Observation

    func syncLocalObservation(from model: DSModel) {
        updateLocalObservation(PracticeRoomLocalObservation(
            teamNumber: model.teamNumber,
            commState: model.commState,
            estopEngaged: model.estopEngaged,
            canEnable: model.canEnable
        ))
    }

    func updateLocalObservation(_ observation: PracticeRoomLocalObservation) {
        if !displayNameUserEdited && observation.teamNumber > 0 {
            displayNameInput = "Team \(observation.teamNumber)"
        }
        guard localObservation != observation else { return }
        localObservation = observation
        if !isPreviewMode && isInRoom {
            refreshLiveProjection()
        }
    }

    // MARK: - Inputs & Network Interface Enumeration

    func updateDisplayName(_ value: String) {
        displayNameUserEdited = true
        displayNameInput = value
    }

    func updateCodeInput(_ value: String) {
        codeInput = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
        discoveryCompletedEmpty = false
    }

    func updateHostAddressInput(_ value: String) {
        hostAddressInput = value
    }

    func selectInterface(_ name: String) {
        selectedInterfaceName = name
    }

    static func interfaceOptions(from candidates: [DirectInterface.Candidate]) -> [PracticeRoomInterfaceOption] {
        candidates.map { candidate in
            let broadcast = MatchRoomDiscoveryInterfaces.broadcastTargets(from: [candidate])
                .first?.broadcastAddress ?? ""
            return PracticeRoomInterfaceOption(
                name: candidate.name,
                index: candidate.index,
                address: SocketCompat.ipv4AddressString(candidate.address),
                broadcast: broadcast
            )
        }
    }

    func refreshInterfaces() {
        let mapped = Self.interfaceOptions(from: DirectInterface.ipv4Candidates())
        if availableInterfaces != mapped {
            availableInterfaces = mapped
        }
        if !selectedInterfaceName.isEmpty && !mapped.contains(where: { $0.name == selectedInterfaceName }) {
            selectedInterfaceName = ""
        }
    }

    func dismissBanners() {
        statusBanner = nil
        errorBanner = nil
    }

    // MARK: - Mode Switching (Strict Preview Isolation)

    func enterPreviewMode(preset: PracticeRoomSimulationPreset = .sixAllUnassigned) {
        stopLiveTransports()
        mode = .preview
        resetState(preserveMode: true)
        roomCode = "026451"
        stage = .lobby
        isHost = true
        localMemberID = "ds-h"
        loadDemoRoom(preset: preset)
        applyPreset(preset)
    }

    /// Strictly preview/test-only: loads a read-only `RoomTopologySnapshot` (such as one decoded via
    /// `RoomTopologyLiveAdapter.buildFromV2JSON`) into isolated preview mode without opening sockets
    /// or touching live room transport / robot control.
    func loadReadOnlyTopologyForPreview(_ snapshot: RoomTopologySnapshot) {
        stopLiveTransports()
        mode = .preview
        resetState(preserveMode: true)
        roomCode = snapshot.roomCode
        stage = .lobby
        isHost = snapshot.viewerIsHost
        localMemberID = snapshot.localMemberID
        isHostLostOrStale = snapshot.isStale
        peerLinks = snapshot.peerLinks
        members = snapshot.members.map { node in
            PracticeRoomMember(
                id: node.id,
                deviceID: node.deviceID,
                name: node.name,
                isHost: node.isHost,
                station: node.station,
                isReady: !snapshot.isStale && node.isReady,
                platform: node.platform,
                osFamily: node.osFamily,
                osVersion: node.osVersion,
                osDistribution: node.osDistribution,
                roomConnected: node.roomConnected,
                presenceState: node.presenceState,
                presenceEvidence: node.presenceEvidence,
                presenceStale: node.presenceStale,
                remoteEvidenceStale: node.hasStaleRemoteEvidence,
                robotState: node.robotState,
                robotMedium: node.robotMedium,
                robotEvidence: node.robotEvidence,
                robotStale: node.robotStale,
                robotLabel: node.robotLabel,
                emergencyState: node.emergencyState,
                emergencyEvidence: node.emergencyEvidence,
                emergencyStale: node.emergencyStale,
                emergencyOriginMemberID: node.emergencyOriginMemberID,
                emergencyIncidentSequence: node.emergencyIncidentSequence,
                emergencyLastKnownState: node.emergencyLastKnownState,
                isSimulated: node.isSimulated
            )
        }
        previewTopologyOverride = snapshot
        ensureValidSelectionAndPermissions()
    }

    func exitPreviewMode() {
        guard mode == .preview else { return }
        mode = .live
        resetState(preserveMode: true)
        refreshInterfaces()
    }

    func shutdown() {
        stopLiveTransports()
        resetState(preserveMode: true)
    }

    // MARK: - Room Lifecycle (Live DSCore vs Isolated Preview)

    func createRoom() {
        guard stage == .entry else { return }
        errorBanner = nil
        statusBanner = nil
        if isPreviewMode {
            codeInput = ""
            roomCode = "026451"
            stage = .lobby
            isHost = true
            localMemberID = "ds-h"
            loadDemoRoom(preset: .sixAllUnassigned)
            return
        }

        guard isValidDisplayName else {
            errorBanner = tr("显示名不能为空，最多 32 字节且不含控制字符。")
            return
        }
        stopLiveTransports()
        let binding = resolvedBinding()
        let config = MatchRoomHostTransport.Configuration.default(
            timings: liveTimings,
            binding: binding,
            port: livePort
        )
        let host = MatchRoomHostTransport(timings: liveTimings, configuration: config)
        host.onOutput = { [weak self] outputs in
            Task { @MainActor [weak self] in
                self?.handleLiveOutputs(outputs)
                self?.refreshLiveProjection()
            }
        }
        host.onEvent = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLiveProjection()
            }
        }

        do {
            let endpoint = try host.start()
            let outputs = host.createRoom(name: displayNameInput)
            hostTransport = host
            boundEndpointDescription = "\(endpoint.host):\(endpoint.port)"

            // Best-effort LAN UDP discovery responder on matching port/binding.
            let respConfig = MatchRoomDiscoveryResponder.Configuration(
                binding: binding,
                port: endpoint.port
            )
            let responder = MatchRoomDiscoveryResponder(
                configuration: respConfig,
                room: { [weak host] in host?.advertisedRoom }
            )
            if (try? responder.start()) != nil {
                discoveryResponder = responder
            }

            codeInput = ""
            isHost = true
            liveRevision = 1
            liveUpdatedAtMs = Self.nowEpochMs()
            handleLiveOutputs(outputs)
            refreshLiveProjection()
            startLiveRefreshLoop()
        } catch {
            _ = host.stop()
            errorBanner = tr("创建局域网房间失败：%@", String(describing: error))
        }
    }

    func startDiscovery() {
        guard !isPreviewMode, stage == .entry else { return }
        guard let code = MatchRoomCode(codeInput) else {
            errorBanner = tr("请输入完整的 6 位数字房间码。")
            return
        }
        errorBanner = nil
        discoverySearch?.cancel()
        discoveryHits = []
        discoveryCompletedEmpty = false

        var req = MatchRoomDiscoveryRequest(
            roomCode: code,
            port: livePort,
            binding: resolvedBinding(),
            timeout: discoveryTimeout
        )
        if case .loopback = resolvedBinding() {
            req.unicastHosts = ["127.0.0.1"]
            req.broadcast = false
        }
        let search = MatchRoomDiscoverySearch(req)
        search.onHit = { [weak self] hit in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.discoveryHits.contains(hit) {
                    self.discoveryHits.append(hit)
                }
            }
        }
        do {
            try search.start()
            discoverySearch = search
            discoveryRunning = true
            Task { @MainActor [weak self, weak search] in
                guard let search else { return }
                let finalHits = await Task.detached { search.wait() }.value
                guard let self, self.discoverySearch === search else { return }
                for hit in finalHits where !self.discoveryHits.contains(hit) {
                    self.discoveryHits.append(hit)
                }
                self.discoveryRunning = false
                self.discoveryCompletedEmpty = self.discoveryHits.isEmpty
                self.discoverySearch = nil
            }
        } catch {
            discoveryRunning = false
            errorBanner = tr("局域网搜索失败：%@", String(describing: error))
        }
    }

    func cancelDiscovery() {
        discoverySearch?.cancel()
        discoverySearch = nil
        discoveryRunning = false
    }

    func joinRoom(hit: MatchRoomDiscoveryHit? = nil) {
        guard stage == .entry else { return }
        errorBanner = nil
        statusBanner = nil

        if isPreviewMode {
            guard canJoin else { return }
            roomCode = codeInput
            stage = .lobby
            isHost = false
            localMemberID = "ds-b"
            loadDemoRoom(preset: .sixAllUnassigned)
            return
        }

        let targetCodeText = hit?.roomCode.rawValue ?? codeInput
        guard let code = MatchRoomCode(targetCodeText) else {
            errorBanner = tr("请输入完整的 6 位数字房间码。")
            return
        }
        guard isValidDisplayName else {
            errorBanner = tr("显示名不能为空，最多 32 字节且不含控制字符。")
            return
        }

        let endpoint: MatchRoomTransportEndpoint
        if let hit {
            endpoint = hit.endpoint
        } else {
            let trimmed = hostAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard SocketCompat.parseIPv4(trimmed) != nil else {
                    errorBanner = tr("房主 IP 必须是合法的 IPv4 地址。")
                    return
                }
                endpoint = MatchRoomTransportEndpoint(host: trimmed, port: livePort)
            } else if let matched = discoveryHits.first(where: { $0.roomCode == code }) {
                endpoint = matched.endpoint
            } else {
                errorBanner = tr("请先搜索局域网房间，或手动填写房主 IPv4 地址。")
                return
            }
        }

        stopLiveTransports()
        let config = MatchRoomClientTransport.Configuration.default(
            endpoint: endpoint,
            timings: liveTimings,
            binding: resolvedBinding()
        )
        let client = MatchRoomClientTransport(timings: liveTimings, configuration: config)
        client.onOutput = { [weak self] (outputs: [MatchRoomOutput]) in
            Task { @MainActor [weak self] in
                self?.handleLiveOutputs(outputs)
                self?.refreshLiveProjection()
            }
        }
        client.onEvent = { [weak self] (_: MatchRoomTransportEvent) in
            Task { @MainActor [weak self] in
                self?.refreshLiveProjection()
            }
        }
        client.onHostEvent = { [weak self] (_: MatchRoomEvent) in
            Task { @MainActor [weak self] in
                self?.refreshLiveProjection()
            }
        }

        do {
            try client.start()
            let outputs = client.join(code: code, name: displayNameInput)
            clientTransport = client
            roomCode = code.rawValue
            isHost = false
            stage = .connecting
            boundEndpointDescription = endpoint.description
            liveUpdatedAtMs = Self.nowEpochMs()
            handleLiveOutputs(outputs)
            refreshLiveProjection()
            startLiveRefreshLoop()
        } catch {
            _ = client.stop()
            errorBanner = tr("连接房间失败：%@", String(describing: error))
        }
    }

    func leaveRoom() {
        if !isPreviewMode {
            if let host = hostTransport {
                let outputs = host.closeRoom()
                handleLiveOutputs(outputs)
            } else if let client = clientTransport {
                let outputs = client.leave()
                handleLiveOutputs(outputs)
            }
            stopLiveTransports()
        }
        resetState(preserveMode: true)
    }

    // MARK: - Lobby & Schedule Mutations

    func toggleLocalReady() {
        guard stage == .lobby else { return }
        if isPreviewMode {
            guard let index = localMemberIndex else { return }
            members[index].isReady.toggle()
            return
        }
        guard !isHostLostOrStale else { return }
        let nextReady = !(localMember?.isReady ?? false)
        if let host = hostTransport {
            handleLiveOutputs(host.setReady(nextReady))
            refreshLiveProjection()
        } else if let client = clientTransport {
            handleLiveOutputs(client.setReady(nextReady))
            refreshLiveProjection()
        }
    }

    func assign(memberID: String, station: AllianceStation?) {
        guard isHost, stage == .lobby else { return }
        if isPreviewMode {
            guard let index = memberIndex(memberID) else { return }
            if let station {
                guard stationOwner(for: station, excluding: memberID) == nil else { return }
            }
            if members[index].station != station {
                members[index].station = station
                // ADR-0031: station change synchronously withdraws Ready.
                members[index].isReady = false
            }
            return
        }
        // Real v1 protocol requires non-nil station (0..5); reject unassign on v1 honestly.
        guard let station,
              let rawID = UInt32(memberID),
              let host = hostTransport else { return }
        handleLiveOutputs(host.assign(MatchRoomMemberID(rawValue: rawID), to: station))
        refreshLiveProjection()
    }

    func unassign(memberID: String) {
        assign(memberID: memberID, station: nil)
    }

    func kickMember(memberID: String) {
        guard isHost, stage == .lobby else { return }
        if isPreviewMode {
            guard let index = memberIndex(memberID), !members[index].isHost else { return }
            members.remove(at: index)
            peerLinks.removeAll { $0.fromID == memberID || $0.toID == memberID }
            editPermissions.removeValue(forKey: memberID)
            if permissionMemberID == memberID {
                permissionMemberID = members.first(where: { !$0.isHost })?.id ?? ""
            }
            return
        }
        guard let rawID = UInt32(memberID), rawID != 1, let host = hostTransport else { return }
        handleLiveOutputs(host.removeMember(MatchRoomMemberID(rawValue: rawID)))
        refreshLiveProjection()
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
        guard stage == .lobby, !isHostLostOrStale else { return false }
        if isHost { return true }
        if !isPreviewMode, let client = clientTransport {
            return client.canEdit(phase.corePhase)
        }
        guard let localMemberID else { return false }
        return editPermissions[localMemberID]?.contains(phase) == true
    }

    func duration(for phase: PracticeRoomPhase) -> Int {
        durations[phase] ?? 0
    }

    func setDuration(_ seconds: Int, for phase: PracticeRoomPhase) {
        guard stage == .lobby, canEdit(phase: phase), (1...999).contains(seconds) else { return }
        if isPreviewMode {
            durations[phase] = seconds
            return
        }
        if let host = hostTransport {
            handleLiveOutputs(host.setDuration(seconds, for: phase.corePhase))
            refreshLiveProjection()
        } else if let client = clientTransport {
            handleLiveOutputs(client.setDuration(seconds, for: phase.corePhase))
            refreshLiveProjection()
        }
    }

    func setPermission(_ allowed: Bool, memberID: String, phase: PracticeRoomPhase) {
        guard isHost, stage == .lobby,
              let index = memberIndex(memberID), !members[index].isHost else { return }
        if isPreviewMode {
            if allowed {
                editPermissions[memberID, default: []].insert(phase)
            } else {
                editPermissions[memberID]?.remove(phase)
            }
            return
        }
        guard let rawID = UInt32(memberID), let host = hostTransport else { return }
        handleLiveOutputs(host.setEditGrant(allowed, for: MatchRoomMemberID(rawValue: rawID), phase: phase.corePhase))
        refreshLiveProjection()
    }

    // MARK: - Preview-Only Match Flow Controls

    func startMatch() {
        guard isPreviewMode, canStart else { return }
        beginMatch()
    }

    func simulateHostStart() {
        guard isPreviewMode, !isHost, stage == .lobby, localMember?.isReady == true else { return }
        if let hostIndex = members.firstIndex(where: \.isHost) {
            members[hostIndex].isReady = true
        }
        beginMatch()
    }

    func advanceDemo() {
        guard isPreviewMode, stage == .running else { return }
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
        guard isPreviewMode, stage == .running else { return }
        stage = .finished
    }

    func returnToLobby() {
        if isPreviewMode {
            guard stage == .finished else { return }
            for index in members.indices {
                members[index].isReady = false
            }
            participantIDs = []
            currentPhase = .auto
            stage = .lobby
            return
        }
        if let host = hostTransport, stage == .finished {
            handleLiveOutputs(host.returnToLobby())
            refreshLiveProjection()
        }
    }

    // MARK: - Live State Projection

    func refreshLiveProjection() {
        guard !isPreviewMode else { return }

        if let host = hostTransport {
            let snap = host.snapshot
            let summary = tr("主持中")
            if liveLinkSummary != summary { liveLinkSummary = summary }
            if isHostLostOrStale { isHostLostOrStale = false }
            if let snap {
                applyLiveSnapshot(
                    snap,
                    roomID: host.roomID,
                    revision: liveRevision,
                    localID: MatchRoomMemberID(rawValue: 1),
                    viewerIsHost: true,
                    isStale: false
                )
            }
            return
        }

        if let client = clientTransport {
            let clientStage = client.stage
            let stale = (clientStage == .hostLost || clientStage == .rejoining)
            if isHostLostOrStale != stale { isHostLostOrStale = stale }
            switch clientStage {
            case .entry:
                let summary = tr("未连接")
                if liveLinkSummary != summary { liveLinkSummary = summary }
                if stage != .entry {
                    stopLiveTransports()
                    resetState(preserveMode: true)
                }
                return
            case .joining:
                let summary = tr("连接中")
                if liveLinkSummary != summary { liveLinkSummary = summary }
                if stage != .connecting { stage = .connecting }
            case .rejoining:
                let summary = tr("重连中")
                if liveLinkSummary != summary { liveLinkSummary = summary }
            case .hostLost:
                let summary = tr("房主失联")
                if liveLinkSummary != summary { liveLinkSummary = summary }
            case .inRoom:
                let summary = tr("已连接")
                if liveLinkSummary != summary { liveLinkSummary = summary }
            }

            if let snap = client.snapshot {
                applyLiveSnapshot(
                    snap,
                    roomID: client.roomID,
                    revision: client.revision ?? liveRevision,
                    localID: client.memberID,
                    viewerIsHost: false,
                    isStale: stale
                )
            }
            return
        }
    }

    func applyLiveSnapshotForTest(
        _ snap: MatchRoomSnapshot,
        roomID: MatchRoomID? = nil,
        revision: UInt64 = 1,
        localID: MatchRoomMemberID? = .host,
        viewerIsHost: Bool = true,
        isStale: Bool = false
    ) {
        applyLiveSnapshot(
            snap,
            roomID: roomID,
            revision: revision,
            localID: localID,
            viewerIsHost: viewerIsHost,
            isStale: isStale
        )
    }

    private func applyLiveSnapshot(
        _ snap: MatchRoomSnapshot,
        roomID: MatchRoomID?,
        revision: UInt64,
        localID: MatchRoomMemberID?,
        viewerIsHost: Bool,
        isStale: Bool
    ) {
        let key = LiveProjectionKey(
            snapshot: snap,
            roomID: roomID,
            revision: revision,
            localID: localID,
            viewerIsHost: viewerIsHost,
            isStale: isStale,
            localObservation: localObservation,
            updatedAtMs: liveUpdatedAtMs
        )
        if lastAppliedLiveKey == key && liveTopologyCache != nil {
            return
        }
        lastAppliedLiveKey = key

        let nextCode = snap.roomCode.rawValue
        if roomCode != nextCode { roomCode = nextCode }
        if isHost != viewerIsHost { isHost = viewerIsHost }
        let nextLocalID = viewerIsHost ? "1" : localID.map { String($0.rawValue) }
        if localMemberID != nextLocalID { localMemberID = nextLocalID }
        let nextDurations: [PracticeRoomPhase: Int] = [
            .auto: snap.schedule.autoSeconds,
            .transition: snap.schedule.transitionSeconds,
            .teleop: snap.schedule.teleopSeconds,
        ]
        if durations != nextDurations { durations = nextDurations }

        var nextGrants: [String: Set<PracticeRoomPhase>] = [:]
        for info in snap.members {
            nextGrants[String(info.id.rawValue)] = Set(info.editGrants.map(PracticeRoomPhase.init(corePhase:)))
        }
        if editPermissions != nextGrants { editPermissions = nextGrants }

        let nextStage: PracticeRoomStage
        let nextParticipantIDs: [String]
        switch snap.state {
        case .lobby:
            nextStage = .lobby
            nextParticipantIDs = []
        case .armed(let match):
            nextStage = .armed
            nextParticipantIDs = match.participants.map { String($0.id.rawValue) }
        case .running(let match):
            nextStage = .running
            nextParticipantIDs = match.participants.map { String($0.id.rawValue) }
        case .finished(let match, _):
            nextStage = .finished
            nextParticipantIDs = match.participants.map { String($0.id.rawValue) }
        }
        if stage != nextStage { stage = nextStage }
        if participantIDs != nextParticipantIDs { participantIDs = nextParticipantIDs }

        let inLobby = (nextStage == .lobby)
        let topo = RoomTopologyLiveAdapter.buildFromV1(
            snapshot: snap,
            roomID: roomID,
            revision: revision,
            localMemberID: localID,
            viewerIsHost: viewerIsHost,
            isStale: isStale,
            canAssignStations: viewerIsHost && inLobby && !isStale,
            canKickMembers: viewerIsHost && inLobby && !isStale,
            localDeviceID: localDeviceID,
            localOSVersion: localOSVersion,
            localObservation: localObservation,
            updatedAtMs: liveUpdatedAtMs
        )
        liveTopologyCache = topo
        if peerLinks != topo.peerLinks { peerLinks = topo.peerLinks }
        let nextMembers = topo.members.map { node in
            PracticeRoomMember(
                id: node.id,
                deviceID: node.deviceID,
                name: node.name,
                isHost: node.isHost,
                station: node.station,
                isReady: node.isReady,
                platform: node.platform,
                osFamily: node.osFamily,
                osVersion: node.osVersion,
                osDistribution: node.osDistribution,
                roomConnected: node.roomConnected,
                presenceState: node.presenceState,
                presenceEvidence: node.presenceEvidence,
                presenceStale: node.presenceStale,
                remoteEvidenceStale: node.remoteEvidenceStale,
                robotState: node.robotState,
                robotMedium: node.robotMedium,
                robotEvidence: node.robotEvidence,
                robotStale: node.robotStale,
                robotLabel: node.robotLabel,
                emergencyState: node.emergencyState,
                emergencyEvidence: node.emergencyEvidence,
                emergencyStale: node.emergencyStale,
                emergencyOriginMemberID: node.emergencyOriginMemberID,
                emergencyIncidentSequence: node.emergencyIncidentSequence,
                emergencyLastKnownState: node.emergencyLastKnownState,
                isSimulated: false
            )
        }
        if members != nextMembers { members = nextMembers }
        ensureValidSelectionAndPermissions()
    }

    private func handleLiveOutputs(_ outputs: [MatchRoomOutput]) {
        guard !outputs.isEmpty else { return }
        liveUpdatedAtMs = Self.nowEpochMs()
        liveRevision &+= 1
        for output in outputs {
            switch output {
            case .transmit:
                break
            case .disableAndAbort(let reason, _):
                // Fail-closed: immediately disable local robot if enabled; NEVER enable.
                onSafetyDisable?()
                statusBanner = tr("房间触发安全中止（%@），本机已保持失能。", String(describing: reason))
            case .local(let event):
                switch event {
                case .hostLost:
                    isHostLostOrStale = true
                    statusBanner = tr("房主已失联：远端状态已降级为未知，本机保持失能。")
                case .reattached:
                    isHostLostOrStale = false
                    statusBanner = tr("已凭原身份重新连接房间；准备状态保持未准备。")
                case .joinFailed(let failure):
                    errorBanner = tr("加入房间失败：%@", String(describing: failure))
                    stopLiveTransports()
                    resetState(preserveMode: true)
                case .roomEnded(let reason):
                    statusBanner = tr("房间已结束：%@", String(describing: reason))
                    stopLiveTransports()
                    resetState(preserveMode: true)
                case .rejected(let reason):
                    errorBanner = tr("房间操作被拒绝：%@", String(describing: reason))
                default:
                    break
                }
            }
        }
    }

    private func startLiveRefreshLoop() {
        liveRefreshTask?.cancel()
        liveRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, !self.isPreviewMode else { break }
                if self.hostTransport == nil && self.clientTransport == nil { break }
                self.refreshLiveProjection()
            }
        }
    }

    private func stopLiveTransports() {
        liveRefreshTask?.cancel()
        liveRefreshTask = nil
        discoverySearch?.cancel()
        discoverySearch = nil
        discoveryRunning = false
        discoveryResponder?.stop()
        discoveryResponder = nil
        _ = hostTransport?.stop()
        hostTransport = nil
        _ = clientTransport?.stop()
        clientTransport = nil
        liveTopologyCache = nil
        lastAppliedLiveKey = nil
    }

    private func resolvedBinding() -> MatchRoomTransportBinding {
        if let liveBindingOverride { return liveBindingOverride }
        if !selectedInterfaceName.isEmpty {
            return .interface(name: selectedInterfaceName)
        }
        return .any
    }

    private static func nowEpochMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }

    // MARK: - Isolated Local Simulation Controls (Preview Only)

    func applyPreset(_ preset: PracticeRoomSimulationPreset) {
        guard isPreviewMode, stage == .lobby else { return }
        previewTopologyOverride = nil
        activePreset = preset
        isHostLostOrStale = false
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
            isHost = true
            localMemberID = "ds-h"
            members = Self.baseSixMembers
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()

        case .sixPartiallyAssigned:
            isHost = true
            localMemberID = "ds-h"
            var list = Self.baseSixMembers
            list[0].station = .red1
            list[1].station = .blue1
            list[2].station = .red2
            list[3].station = .blue2
            members = list
            peerLinks = Self.baseSixPeerLinks
            ensureValidSelectionAndPermissions()

        case .sixFullyAssigned:
            isHost = true
            localMemberID = "ds-h"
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
            isHost = true
            localMemberID = "ds-h"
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
            list[3].presenceState = .online
            list[3].robotState = .disconnected
            list[3].robotMedium = .none
            list[4].station = .red3
            list[4].robotState = .interrupted
            list[4].robotMedium = .ethernet
            list[5].station = nil
            list[5].roomConnected = false
            list[5].presenceState = .offline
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

        case .v2EmergencyAndStale:
            isHost = true
            localMemberID = "ds-h"
            var list = Self.baseSixMembers
            list[0].station = .red1
            list[0].isReady = false
            list[0].emergencyState = .latched
            list[0].emergencyEvidence = .localDirect
            list[0].emergencyOriginMemberID = 1
            list[0].emergencyIncidentSequence = "90071992547409931"
            list[0].emergencyLastKnownState = .latched

            list[1].station = .blue1
            list[1].isReady = false
            list[1].emergencyState = .latched
            list[1].emergencyEvidence = .freshHeartbeat
            list[1].emergencyOriginMemberID = 1
            list[1].emergencyIncidentSequence = "90071992547409931"
            list[1].emergencyLastKnownState = .latched

            list[2].station = .red2
            list[2].isReady = false
            list[2].roomConnected = false
            list[2].presenceState = .offline
            list[2].presenceEvidence = .hostReport
            list[2].presenceStale = false
            list[2].remoteEvidenceStale = true
            list[2].robotState = .unknown
            list[2].robotMedium = .unknown
            list[2].robotEvidence = .staleReport
            list[2].robotStale = true
            list[2].emergencyState = .unknown
            list[2].emergencyEvidence = .staleReport
            list[2].emergencyStale = true
            list[2].emergencyOriginMemberID = 1
            list[2].emergencyIncidentSequence = "90071992547409931"
            list[2].emergencyLastKnownState = .latched

            list[3].station = .blue2
            list[3].isReady = false
            list[3].remoteEvidenceStale = true
            list[3].robotState = .unknown
            list[3].robotMedium = .unknown
            list[3].robotEvidence = .staleReport
            list[3].robotStale = true
            list[3].emergencyState = .unknown
            list[3].emergencyEvidence = .unavailable
            list[3].emergencyLastKnownState = nil

            list[4].station = nil
            list[4].isReady = false
            list[4].platform = .windowsOther
            list[4].osFamily = "windows"
            list[4].osVersion = nil
            list[4].emergencyState = .notLatched
            list[4].emergencyEvidence = .hostReport
            list[4].emergencyLastKnownState = .notLatched

            list[5].station = nil
            list[5].isReady = false
            list[5].platform = .unknown
            list[5].osFamily = "unknown"
            list[5].osVersion = nil
            list[5].emergencyState = .unknown
            list[5].emergencyEvidence = .unavailable

            members = list
            peerLinks = [
                RoomTopologyPeerLink(id: "ds-h-ds-a", fromID: "ds-h", toID: "ds-a", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .connected),
                    RoomPeerTransport(kind: .wifi, status: .connected),
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-b", fromID: "ds-h", toID: "ds-b", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .interrupted),
                    RoomPeerTransport(kind: .wifi, status: .interrupted, conflict: true),
                ], isStale: true),
                RoomTopologyPeerLink(id: "ds-h-ds-c", fromID: "ds-h", toID: "ds-c", transports: [
                    RoomPeerTransport(kind: .ethernet, status: .connected),
                    RoomPeerTransport(kind: .wifi, status: .degraded),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-d", fromID: "ds-h", toID: "ds-d", transports: [
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
                ]),
                RoomTopologyPeerLink(id: "ds-h-ds-e", fromID: "ds-h", toID: "ds-e", transports: [
                    RoomPeerTransport(kind: .wifi, status: .connected),
                    RoomPeerTransport(kind: .bluetooth, status: .connected),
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
        guard isPreviewMode, stage == .lobby else { return }
        previewTopologyOverride = nil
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
        guard isPreviewMode, stage == .lobby, let index = memberIndex(memberID) else { return }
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
        guard isPreviewMode, stage == .lobby, let index = peerLinks.firstIndex(where: { $0.id == linkID }) else { return }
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
        if isPreviewMode {
            for id in nonHostIDs where editPermissions[id] == nil {
                editPermissions[id] = Self.defaultPermissions[id] ?? []
            }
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

    private func resetState(preserveMode: Bool) {
        if !preserveMode { mode = .live }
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
        discoveryHits = []
        discoveryCompletedEmpty = false
        boundEndpointDescription = ""
        liveLinkSummary = ""
        isHostLostOrStale = false
        liveTopologyCache = nil
        lastAppliedLiveKey = nil
        previewTopologyOverride = nil
    }

    private static let baseSixMembers: [PracticeRoomMember] = [
        PracticeRoomMember(
            id: "ds-h", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31", name: "DS H", isHost: true, station: nil, isReady: false,
            platform: .macOS, osFamily: "macOS", osVersion: "26.2",
            roomConnected: true, presenceState: .online, presenceEvidence: .localDirect,
            robotState: .connected, robotMedium: .ethernet, robotEvidence: .localDirect, robotLabel: "1234",
            emergencyState: .notLatched, emergencyEvidence: .localDirect, emergencyLastKnownState: .notLatched
        ),
        PracticeRoomMember(
            id: "ds-a", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f32", name: "DS A", isHost: false, station: nil, isReady: true,
            platform: .windows11, osFamily: "windows", osVersion: "10.0.22631",
            roomConnected: true, presenceState: .online, presenceEvidence: .hostReport,
            robotState: .connected, robotMedium: .wifi, robotEvidence: .hostReport, robotLabel: "254",
            emergencyState: .notLatched, emergencyEvidence: .hostReport, emergencyLastKnownState: .notLatched
        ),
        PracticeRoomMember(
            id: "ds-b", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f33", name: "DS B", isHost: false, station: nil, isReady: false,
            platform: .windows10, osFamily: "windows", osVersion: "10.0.19045",
            roomConnected: true, presenceState: .online, presenceEvidence: .hostReport,
            robotState: .connecting, robotMedium: .wifi, robotEvidence: .hostReport, robotLabel: "1678",
            emergencyState: .notLatched, emergencyEvidence: .hostReport, emergencyLastKnownState: .notLatched
        ),
        PracticeRoomMember(
            id: "ds-c", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f34", name: "DS C", isHost: false, station: nil, isReady: true,
            platform: .ubuntu, osFamily: "linux", osVersion: "24.04", osDistribution: "ubuntu",
            roomConnected: true, presenceState: .online, presenceEvidence: .hostReport,
            robotState: .disconnected, robotMedium: .none, robotEvidence: .hostReport, robotLabel: "971",
            emergencyState: .notLatched, emergencyEvidence: .hostReport, emergencyLastKnownState: .notLatched
        ),
        PracticeRoomMember(
            id: "ds-d", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f35", name: "DS D", isHost: false, station: nil, isReady: false,
            platform: .macOS, osFamily: "macOS", osVersion: "15.5",
            roomConnected: true, presenceState: .online, presenceEvidence: .hostReport,
            robotState: .interrupted, robotMedium: .ethernet, robotEvidence: .hostReport, robotLabel: "1323",
            emergencyState: .notLatched, emergencyEvidence: .hostReport, emergencyLastKnownState: .notLatched
        ),
        PracticeRoomMember(
            id: "ds-e", deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f36", name: "DS E", isHost: false, station: nil, isReady: false,
            platform: .ubuntu, osFamily: "linux", osVersion: "24.04", osDistribution: "ubuntu",
            roomConnected: true, presenceState: .online, presenceEvidence: .hostReport,
            robotState: .unknown, robotMedium: .unknown, robotEvidence: .unavailable, robotLabel: "2910",
            emergencyState: .unknown, emergencyEvidence: .unavailable, emergencyLastKnownState: nil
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
