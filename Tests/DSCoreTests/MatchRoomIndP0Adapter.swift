import Foundation
import DSCore

// Stage A 适配器之一：把 beta 上已有的 P0 测试模型 MatchRoomMultilinkNode 接到独立故障网络与本地安全端点。
// target.kind 恒为 p0-simulation-model：结果只代表 P0 原型模型，绝不代表对话 10/11 的生产实现已通过。

enum P0BehaviorMutation: String {
    case none
    case originSendBeforeLatch
    case hostRelayBeforeLatch
    case reapplyDuplicateEstop
    case clearLatchOnDisplay
    case ordinaryRefreshesFresh
    case autoResumeOnReconnect
    case restoreReadyOnReconnect
    case criticalOnlyBestLink
    case nonCriticalFanoutAll
    case ignoreSameKeyConflict
    case trustAnyAttachment
    case ignoreUnassignedOrigin
    case readyWhileLatched
    case fabricatePeerLink
    case robotLinkFromRoomBluetooth
    case filterEstopByOrdinaryWindow
    /// 负向回归（#561）：房主重新拿成员心跳的 revision 判本局不一致并中止
    case hostJudgesMemberHeartbeatRevision
    /// 负向回归（#562）：窗口淘汰后的旧命令键重放被当成新命令再次执行
    case evictedReplayExecutesAgain
    /// 负向对照（#584）：放行 attachment 不匹配的帧，但把裁决标签伪造成 rejected——标签看不出，接收端计数对不上
    case staleAttachmentMislabelledRejected
}

final class P0MultilinkNodeAdapter: IndSUTNodeAdapter {
    let context: IndNodeContext
    var mutation: P0BehaviorMutation = .none {
        // node 在建房 / 入房 / 退房时会重建，模型级变异必须跟着重设
        didSet { applyModelMutations() }
    }
    let memberID: UInt32
    private(set) var isAlive = true
    private var node: MatchRoomMultilinkNode
    private let isHost: Bool

    private var localReadyConsent = false
    private var timelineConsentMatchID: UInt32?
    private var pendingConsentForNextMatch = false
    private var localMatchStateText = "idle"
    private var lastHeartbeatSentLocalNs: UInt64 = 0
    private var joinFreshnessLocalSec: TimeInterval = 0
    private var extraRejectedCount = 0
    private var conflictObservedCount = 0
    private var isRejoinSession = false
    private var reconnectReadyBugActive = false
    private var mutationSeenDigests: [String: String] = [:]
    private var observedMaxOrdinaryMsgID: UInt64 = 0
    private var lastRoomPhaseLabel = "lobby"

    // 仅房主使用的权威状态（成员适配器从不读取这里）
    private var hostRoomOpen = false
    private var hostStations: [UInt32: Int] = [:]
    private var hostReady: Set<UInt32> = []
    private var hostParticipants: Set<UInt32> = []
    private var hostCurrentMatchID: UInt32?
    private var hostNextMatchID: UInt32 = 1
    private var hostRoomPhase = "lobby"
    private var hostKnownMembers: Set<UInt32> = []
    private var hostOfflineMembers: Set<UInt32> = []
    private var hostReportedRobotConnected: [UInt32: Bool] = [:]
    private var hostReportedEmergency: Set<UInt32> = []
    private var hostLastMemberJoinLocalSec: [UInt32: TimeInterval] = [:]
    private var pendingSessionLinks: [UInt32: Set<IndLinkKind>] = [:]
    private var processedHandshakeKeys: Set<String> = []


    /// 接收端每个发送者序列的滑动窗口容量；默认与 P0 模型一致，#584 的窗口负对照按档位改写
    let replayWindowCapacity: Int

    init(context: IndNodeContext, replayWindowCapacity: Int = 128) {
        self.context = context
        self.memberID = context.memberID
        self.isHost = context.memberID == 1
        self.replayWindowCapacity = replayWindowCapacity
        self.node = Self.buildNode(context: context, memberID: memberID,
                                   stage: .outside, membership: context.membershipID,
                                   replayWindowCapacity: replayWindowCapacity)
    }

    /// 把模型级负向变异写到当前 node 上（适配器其余变异在各处理分支里就地判断）
    private func applyModelMutations() {
        node.reintroducesHostHeartbeatJudgeBug = mutation == .hostJudgesMemberHeartbeatRevision
        node.reintroducesEvictedReplayBug = mutation == .evictedReplayExecutesAgain
    }

    /// 重建 node 的统一入口：保留本机急停锁存与机器人直连报告这两项本机事实
    private func rebuildNode(stage: MatchRoomMultilinkStage) {
        let previousLatch = context.safety.estopLatched
        let previousRobot = node.robot
        node = Self.buildNode(context: context, memberID: memberID, stage: stage, membership: context.membershipID,
                              replayWindowCapacity: replayWindowCapacity)
        node.emergencyLatched = previousLatch
        node.robot = previousRobot
        applyModelMutations()
    }

    private static func buildNode(context: IndNodeContext, memberID: UInt32,
                                  stage: MatchRoomMultilinkStage, membership: String,
                                  replayWindowCapacity: Int) -> MatchRoomMultilinkNode {
        let timings = context.timings
        return MatchRoomMultilinkNode(
            roomID: MatchRoomID(rawValue: context.roomID),
            memberID: MatchRoomMemberID(rawValue: memberID),
            membershipID: membership,
            device: MatchRoomMultilinkDevice(deviceID: "dev-\(memberID)", displayName: "Node \(memberID)",
                                             os: MatchRoomMultilinkOS(family: "sim", version: "1", distribution: nil)),
            stage: stage,
            timings: MatchRoomMultilinkTimings(heartbeatInterval: TimeInterval(timings.heartbeatIntervalNs) / 1e9,
                                               proofLifetime: TimeInterval(timings.proofLifetimeNs) / 1e9,
                                               peerTimeout: TimeInterval(timings.peerTimeoutNs) / 1e9),
            replayWindowCapacity: replayWindowCapacity
        )
    }

    private static func p0Key(_ key: IndMessageKey) -> MatchRoomMultilinkMessageKey {
        MatchRoomMultilinkMessageKey(roomID: MatchRoomID(rawValue: key.roomID), senderID: MatchRoomMemberID(rawValue: key.senderID),
                                     membershipID: key.membershipID, attachmentID: key.attachmentID, messageID: key.messageID)
    }

    // MARK: - 会话入口

    func createHostRoom() {
        guard isAlive, isHost else { return }
        rebuildNode(stage: .inRoom)
        hostRoomOpen = true
        hostKnownMembers = [1]
        hostStations.removeAll()
        hostReady.removeAll()
        hostParticipants.removeAll()
        hostCurrentMatchID = nil
        hostRoomPhase = "lobby"
        hostOfflineMembers.removeAll()
        hostReportedEmergency.removeAll()
        hostReportedRobotConnected = [1: localRobotConnectedNow()]
        lastRoomPhaseLabel = "lobby"
        node.station = nil
        node.isReady = false
        lastHeartbeatSentLocalNs = context.localNowNs
        refreshRoomLinks()
    }

    func startJoinSession(links: [IndLinkKind]) {
        guard isAlive, !isHost else { return }
        rebuildNode(stage: .joining)
        localReadyConsent = false
        timelineConsentMatchID = nil
        pendingConsentForNextMatch = false
        localMatchStateText = "idle"
        isRejoinSession = false
        lastRoomPhaseLabel = "lobby"
        let chosen = Set(links)
        let sessionLinks = context.physicalLinks(to: 1).filter { chosen.contains($0.kind) }
        let keyMsg = node.makeMessage(.joinAccept)
        let joinEnvelope = IndEnvelope(version: 2, kind: .joinRequest, key: keyMsg.keyAsInd, revision: 0,
                                       stateFingerprint: 0, matchID: nil, unicastOnly: true, payload: .none)
        for link in sessionLinks {
            _ = context.sendEnvelope(joinEnvelope, to: 1, link: link, isCriticalHint: true)
        }
        refreshRoomLinks()
    }

    func startReconnect(links: [IndLinkKind]) {
        guard isAlive, !isHost, !links.isEmpty else { return }
        for kind in links { restorePhysicalIfNeeded(kind) }
        node.prepareRejoin()
        localReadyConsent = false
        timelineConsentMatchID = nil
        pendingConsentForNextMatch = false
        localMatchStateText = "aborted"
        isRejoinSession = true
        let chosen = Set(links)
        let sessionLinks = context.physicalLinks(to: 1).filter { chosen.contains($0.kind) }
        let keyMsg = node.makeMessage(.joinAccept)
        let envelope = IndEnvelope(version: 2, kind: .reconnectRequest, key: keyMsg.keyAsInd, revision: 0,
                                   stateFingerprint: 0, matchID: nil, unicastOnly: true, payload: .none)
        for link in sessionLinks {
            _ = context.sendEnvelope(envelope, to: 1, link: link, isCriticalHint: true)
        }
        refreshRoomLinks()
    }

    private func restorePhysicalIfNeeded(_ kind: IndLinkKind) {
        let current = context.network.currentInstanceID(member: memberID, kind: kind)
        if let inst = context.network.instance(member: memberID, kind: kind, instanceID: current), !inst.isPathUp {
            context.network.restorePhysical(member: memberID, kind: kind, newInstance: true, notify: true)
        }
    }

    func leaveGracefully() {
        guard isAlive else { return }
        if isHost {
            broadcastState(kind: .abort, roomPhaseOverride: "hostClosed", matchIDOverride: nil, forceAbortPayload: true)
            hostRoomOpen = false
            hostKnownMembers.removeAll()
            for member in context.allMemberIDs where member != 1 {
                for kind in IndLinkKind.allCases {
                    context.network.disconnectPhysical(member: member, kind: kind, notify: true, reason: "hostGracefulClose")
                }
            }
            node.loseSafety("hostClosed")
            context.safety.disable(reason: "hostGracefulClose")
            context.safety.abortMatch(reason: "hostGracefulClose")
            localReadyConsent = false
            timelineConsentMatchID = nil
            localMatchStateText = "aborted"
            rebuildNode(stage: .outside)
            node.localAbortReason = "hostClosed"
        } else {
            sendReadyRequest(false)
            for kind in IndLinkKind.allCases {
                context.network.disconnectPhysical(member: memberID, kind: kind, notify: true, reason: "memberGracefulLeave")
            }
            node.loseSafety("leftRoom")
            context.safety.disable(reason: "memberLeftRoom")
            context.safety.abortMatch(reason: "memberLeftRoom")
            localReadyConsent = false
            timelineConsentMatchID = nil
            localMatchStateText = "aborted"
            rebuildNode(stage: .outside)
            node.localAbortReason = "leftRoom"
        }
        refreshRoomLinks()
    }

    func simulateCrash() {
        guard isAlive else { return }
        isAlive = false
        localReadyConsent = false
        timelineConsentMatchID = nil
        context.trace.emit("nodeCrashed", simTimeNs: context.network.nowNs, fields: [
            "node": NSNumber(value: memberID), "deviceClockNs": NSNumber(value: context.localNowNs),
        ])
    }

    // MARK: - 本机安全入口

    func triggerLocalEmergency() {
        guard isAlive, node.stage == .inRoom || node.stage == .waitingReconnect else { return }
        if mutation == .ignoreUnassignedOrigin && node.station == nil { return }
        let incident = node.makeIncident()
        let canonical = indIncidentString(incident)
        if mutation == .originSendBeforeLatch {
            // 负例注入：先写网络再本机锁存（违反 ADR-0031 不变量 4）
            context.emitDecision("localEstopOrigin", envelope: nil, key: nil, kindLabel: "emergency",
                                 from: memberID, link: .ethernet, instanceID: 0, reason: canonical)
            emitOriginNetworkOnly(incident)
        }
        context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
            "node": NSNumber(value: memberID), "stage": "originTrigger",
            "incidentID": canonical, "deviceClockNs": NSNumber(value: context.localNowNs),
        ])
        _ = node.applyEmergency(incident)
        performLocalEstopSafetyBundle(incidentID: canonical, reason: "roomEmergency")
        context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
            "node": NSNumber(value: memberID), "stage": "localLatched",
            "incidentID": canonical, "deviceClockNs": NSNumber(value: context.localNowNs),
        ])
        context.emitDecision("localEstopOrigin", envelope: nil, key: nil, kindLabel: "emergency",
                             from: memberID, link: .ethernet, instanceID: 0, reason: canonical)

        if mutation != .originSendBeforeLatch { emitOriginNetworkOnly(incident) }
        refreshRoomLinks()
    }

    private func emitOriginNetworkOnly(_ incident: MatchRoomMultilinkIncident) {
        if isHost {
            hostReportedEmergency.insert(memberID)
            hostReady.remove(1)
            node.isReady = false
            relayIncidentToRoom(incident)
        } else {
            let msg = makeP0MessageForIncident(incident)
            let env = toEnvelope(msg, kindOverride: .emergency)
            sendCritical(env, to: 1)
        }
    }

    private func performLocalEstopSafetyBundle(incidentID: String, reason: String) {
        context.safety.disable(reason: reason)
        context.safety.latchEstop(incidentID: incidentID, reason: reason)
        context.safety.abortMatch(reason: reason)
        localReadyConsent = false
        timelineConsentMatchID = nil
        pendingConsentForNextMatch = false
        localMatchStateText = "aborted"
    }

    private func performLocalAbortSafetyBundle(reason: String) {
        context.safety.disable(reason: reason)
        context.safety.abortMatch(reason: reason)
        localReadyConsent = false
        timelineConsentMatchID = nil
        pendingConsentForNextMatch = false
        localMatchStateText = "aborted"
    }

    func triggerLocalReturn() {
        guard isAlive else { return }
        node.loseSafety("localDisable")
        performLocalAbortSafetyBundle(reason: "localDisable")
        if node.stage == .inRoom { sendReadyRequest(false) }
        tickLocalTimeline(allowEnable: false)
    }

    func triggerLocalLifecycleStop(_ reason: String) {
        guard isAlive else { return }
        node.loseSafety(reason)
        performLocalAbortSafetyBundle(reason: reason)
        if node.stage == .inRoom { sendReadyRequest(false) }
        tickLocalTimeline(allowEnable: false)
    }

    func triggerLocalManualEstopReset() {
        guard isAlive else { return }
        context.safety.localManualReset()
        node.emergencyLatched = false
        tickLocalTimeline(allowEnable: false)
    }

    func setLocalRobotLink(connected: Bool, kind: String) {
        guard isAlive else { return }
        let conn: MatchRoomMultilinkConnection = connected ? .connected : .disconnected
        let linkKind: MatchRoomMultilinkRobotLinkKind = kind == "ethernet" ? .ethernet : (kind == "wifi" ? .wifi : .unknown)
        node.robot = MatchRoomMultilinkRobotReport(connection: conn, linkKind: linkKind, evidence: "localDirect")
        if !connected && (node.participatingMatchID != nil || context.safety.enabled) {
            node.loseSafety("robotLinkLost")
            performLocalAbortSafetyBundle(reason: "robotLinkLost")
        }
        if node.stage == .inRoom {
            var msg = node.makeMessage(.safetyState)
            msg.payload = .none
            var env = toEnvelope(msg)
            env.payload = .bytes([connected ? 1 : 0])
            if isHost {
                hostReportedRobotConnected[1] = connected
                broadcastState(kind: .safetyState)
            } else {
                sendCritical(env, to: 1)
            }
        }
        tickLocalTimeline(allowEnable: false)
    }

    func setLocalReadyRequest(_ ready: Bool) {
        guard isAlive else { return }
        if ready {
            let allowed = node.stage == .inRoom && node.station != nil && !safetyIsEstopLatched()
                && localRobotConnectedNow() && hostRoomIsLobbyForLocal()
            guard allowed else { return }
            localReadyConsent = true
            pendingConsentForNextMatch = true
            if hostRoomIsLobbyForLocal() { node.localAbortReason = nil }
            if isHost {
                hostDidReceiveReady(1, ready: true)
            } else {
                sendReadyRequest(true)
            }
        } else {
            localReadyConsent = false
            pendingConsentForNextMatch = false
            if isHost {
                hostDidReceiveReady(1, ready: false)
            } else if node.stage == .inRoom {
                sendReadyRequest(false)
            }
        }
        refreshRoomLinks()
    }

    private func safetyIsEstopLatched() -> Bool { context.safety.estopLatched || node.emergencyLatched }
    private func localRobotConnectedNow() -> Bool { node.robot.connection == .connected }

    private func hostRoomIsLobbyForLocal() -> Bool {
        if isHost { return hostRoomPhase == "lobby" && hostCurrentMatchID == nil }
        return lastRoomPhaseLabel == "lobby"
    }

    private func sendReadyRequest(_ ready: Bool) {
        var msg = node.makeMessage(.ready)
        msg.payload = .readyRequest(ready)
        let env = toEnvelope(msg)
        sendCritical(env, to: 1)
    }

    // MARK: - 房主权威命令

    func hostAssignStation(_ target: UInt32, station: Int?) {
        guard isAlive, isHost, hostRoomOpen, hostRoomPhase == "lobby" else { return }
        if let station {
            guard (0...5).contains(station), hostKnownMembers.contains(target), !hostOfflineMembers.contains(target) else { return }
            if hostStations.contains(where: { $0.key != target && $0.value == station }) { return }
            hostStations[target] = station
        } else {
            hostStations.removeValue(forKey: target)
        }
        hostReady.remove(target)
        if target == 1 {
            node.station = station.flatMap { AllianceStation(rawValue: UInt8($0)) }
            node.isReady = false
        }
        broadcastState(kind: .station)
    }

    func hostStartMatch() {
        guard isAlive, isHost, hostRoomOpen, hostRoomPhase == "lobby", hostCurrentMatchID == nil else { return }
        guard hostStations[1] != nil, hostReady.contains(1), !safetyIsEstopLatched() else { return }
        let matchID = hostNextMatchID
        hostNextMatchID = hostNextMatchID == .max ? 1 : hostNextMatchID + 1
        hostCurrentMatchID = matchID
        hostParticipants = Set(hostReady.filter { hostStations[$0] != nil })
        hostReady.removeAll()
        hostRoomPhase = "countdown"
        node.localAbortReason = nil
        node.participatingMatchID = hostParticipants.contains(1) ? MatchRoomMatchID(rawValue: matchID) : nil
        node.currentParticipants = Set(hostParticipants.map { MatchRoomMemberID(rawValue: $0) })
        node.currentPhase = "countdown"
        node.isReady = false
        localMatchStateText = "armed"
        if hostParticipants.contains(1) { timelineConsentMatchID = matchID }
        broadcastState(kind: .countdown, roomPhaseOverride: "countdown", matchIDOverride: matchID)
        hostRoomPhase = "auto"
        node.currentPhase = "auto"
        broadcastState(kind: .matchStart, roomPhaseOverride: "auto", matchIDOverride: matchID)
        tickLocalTimeline(allowEnable: false)
    }

    func hostAdvancePhaseForScenario(_ newPhase: String) {
        guard isAlive, isHost, hostCurrentMatchID != nil else { return }
        hostRoomPhase = newPhase
        node.currentPhase = newPhase
        if newPhase == "finished" {
            node.participatingMatchID = nil
            localMatchStateText = "finished"
            if context.safety.enabled { context.safety.disable(reason: "matchFinished") }
        }
        broadcastState(kind: .phase, roomPhaseOverride: newPhase, matchIDOverride: hostCurrentMatchID)
        tickLocalTimeline(allowEnable: false)
    }

    func hostAbortMatch() {
        guard isAlive, isHost, hostRoomOpen, hostCurrentMatchID != nil else { return }
        hostParticipants.removeAll()
        hostRoomPhase = "finished"
        node.loseSafety("abortedByHost")
        node.currentPhase = "finished"
        node.currentParticipants = []
        localMatchStateText = "aborted"
        context.safety.disable(reason: "abortedByHost")
        context.safety.abortMatch(reason: "abortedByHost")
        localReadyConsent = false
        timelineConsentMatchID = nil
        broadcastState(kind: .abort, roomPhaseOverride: "finished", matchIDOverride: nil)
    }

    func hostReturnToLobby() {
        guard isAlive, isHost, hostRoomOpen else { return }
        guard hostCurrentMatchID == nil || hostRoomPhase == "finished" || hostRoomPhase == "lobby" || hostRoomPhase == "aborted" else { return }
        hostCurrentMatchID = nil
        hostParticipants.removeAll()
        hostRoomPhase = "lobby"
        node.participatingMatchID = nil
        node.currentPhase = nil
        node.currentParticipants = []
        localMatchStateText = "idle"
        broadcastState(kind: .phase, roomPhaseOverride: "lobby", matchIDOverride: nil)
    }

    func hostRemoveMember(_ target: UInt32) {
        guard isAlive, isHost, hostRoomOpen, target != 1 else { return }
        hostReady.remove(target)
        hostParticipants.remove(target)
        hostStations.removeValue(forKey: target)
        hostKnownMembers.remove(target)
        hostOfflineMembers.remove(target)
        node.membershipByPeer.removeValue(forKey: MatchRoomMemberID(rawValue: target))
        node.attachmentByPeer.removeValue(forKey: MatchRoomMemberID(rawValue: target))
        node.resetReplayWindow(for: MatchRoomMemberID(rawValue: target))
        for kind in IndLinkKind.allCases {
            context.network.disconnectPhysical(member: target, kind: kind, notify: true, reason: "removedByHost")
        }
        broadcastState(kind: .safetyState)
    }

    private func hostDidReceiveReady(_ member: UInt32, ready: Bool) {
        guard isHost, hostRoomOpen else { return }
        if ready {
            let assigned = hostStations[member] != nil
            let online = !hostOfflineMembers.contains(member)
            let robotOK = hostReportedRobotConnected[member] ?? false
            let noIncident = !hostReportedEmergency.contains(member)
            if hostRoomPhase == "lobby", assigned, online, robotOK, noIncident {
                hostReady.insert(member)
            }
        } else {
            hostReady.remove(member)
        }
        if member == 1 { node.isReady = hostReady.contains(1) }
        broadcastState(kind: .ready)
    }

    private func hostMemberShouldBeInCurrentMatch(_ member: UInt32) -> Bool {
        hostParticipants.contains(member) && !hostOfflineMembers.contains(member)
    }

    private func broadcastState(kind: IndMessageKind, roomPhaseOverride: String? = nil,
                                matchIDOverride: UInt32? = nil, forceAbortPayload: Bool = false) {
        guard isHost, hostRoomOpen else { return }
        node.revision &+= 1
        let phase = roomPhaseOverride ?? hostRoomPhase
        let matchID: UInt32?
        if matchIDOverride != nil { matchID = matchIDOverride }
        else { matchID = (phase == "lobby" || phase == "hostClosed" || phase == "aborted") ? nil : hostCurrentMatchID }
        let fp = hostComputeFingerprint(matchID: matchID, phase: phase)
        node.stateFingerprint = indFingerprintString(fp)
        node.currentPhase = phase == "lobby" ? nil : phase
        node.currentParticipants = Set(hostParticipants.filter { hostMemberShouldBeInCurrentMatch($0) }.map { MatchRoomMemberID(rawValue: $0) })
        node.isReady = hostReady.contains(1)
        node.station = hostStations[1].flatMap { AllianceStation(rawValue: UInt8($0)) }
        if forceAbortPayload || node.localAbortReason != nil {
            node.participatingMatchID = nil
        } else {
            node.participatingMatchID = hostParticipants.contains(1) ? (matchID.map { MatchRoomMatchID(rawValue: $0) }) : nil
        }

        let assignments = context.allMemberIDs.map { IndStationAssignment(memberID: $0, station: hostStations[$0]) }
        let roster = hostKnownMembers.sorted().compactMap { member -> IndMembershipEntry? in
            guard let mID = node.membershipByPeer[MatchRoomMemberID(rawValue: member)] else { return nil }
            return IndMembershipEntry(memberID: member, membershipID: mID)
        }
        let payloadState = IndStatePayload(
            revision: node.revision, fingerprint: fp, matchID: matchID, roomPhase: phase,
            assignments: assignments, readyMembers: hostReady.sorted(),
            participants: hostParticipants.filter { hostMemberShouldBeInCurrentMatch($0) }.sorted(),
            emergencyDisplay: context.safety.estopLatched ? 1 : 0, membershipRoster: roster
        )
        let keyMsg = node.makeMessage(p0Kind(kind))
        let env = IndEnvelope(version: 2, kind: kind, key: keyMsg.keyAsInd, revision: node.revision,
                              stateFingerprint: fp, matchID: matchID, unicastOnly: false, payload: .state(payloadState))
        let recipients = context.allMemberIDs.filter { $0 != 1 && hostKnownMembers.contains($0) && !hostOfflineMembers.contains($0) }
        for member in recipients.sorted() {
            sendCritical(env, to: member)
        }
        if phase == "lobby" { lastRoomPhaseLabel = "lobby" } else { lastRoomPhaseLabel = phase }
    }

    private func hostComputeFingerprint(matchID: UInt32?, phase: String) -> UInt32 {
        var parts: [String] = []
        for member in context.allMemberIDs {
            parts.append("\(member)=\(hostStations[member] ?? -1):\(hostReady.contains(member) ? 1 : 0):\(hostMemberShouldBeInCurrentMatch(member) ? 1 : 0)")
        }
        let canonical = "\(matchID ?? 0)|\(phase)|\(parts.joined(separator: ","))"
        return CRC32C.checksum(Array(canonical.utf8))
    }

    // MARK: - 急停传播

    private func makeP0MessageForIncident(_ incident: MatchRoomMultilinkIncident) -> MatchRoomMultilinkMessage {
        var msg = node.makeMessage(.emergency)
        msg.payload = .incident(incident)
        return msg
    }

    private func relayIncidentToRoom(_ incident: MatchRoomMultilinkIncident) {
        guard isHost, isAlive, hostRoomOpen || node.stage == .inRoom else { return }
        let msg = makeP0MessageForIncident(incident)
        let env = toEnvelope(msg, kindOverride: .emergency)
        let recipients = context.allMemberIDs.filter { $0 != 1 && hostKnownMembers.contains($0) }
        for member in recipients.sorted() {
            sendCritical(env, to: member)
        }
    }

    // MARK: - 路由

    private func sendCritical(_ envelope: IndEnvelope, to peer: UInt32) {
        let links = mutation == .criticalOnlyBestLink ? Array(context.availableLinks(to: peer).prefix(1)) : context.availableLinks(to: peer)
        for link in links {
            _ = context.sendEnvelope(envelope, to: peer, link: link, isCriticalHint: true)
        }
    }

    private func sendNonCritical(_ envelope: IndEnvelope, to peer: UInt32) {
        let links = context.availableLinks(to: peer)
        if mutation == .nonCriticalFanoutAll {
            for link in links { _ = context.sendEnvelope(envelope, to: peer, link: link, isCriticalHint: false) }
            return
        }
        for link in links {
            let ok = context.sendEnvelope(envelope, to: peer, link: link, isCriticalHint: false)
            if ok { return }
        }
    }

    func sendRoomMessage(_ kind: IndMessageKind, to peer: UInt32) {
        guard isAlive, node.stage == .inRoom || isHost else { return }
        if kind == .heartbeat {
            sendHeartbeatOnce(to: peer, force: true)
            return
        }
        if kind.isCritical {
            var msg = node.makeMessage(p0Kind(kind))
            msg.payload = .none
            sendCritical(toEnvelope(msg, kindOverride: kind), to: peer)
        } else {
            broadcastNonCriticalTraffic(kind, to: peer)
        }
    }

    func broadcastNonCriticalTraffic(_ kind: IndMessageKind, to peer: UInt32) {
        guard isAlive, kind == .log || kind == .diagnostic else { return }
        let msg = node.makeMessage(p0Kind(kind))
        let env = toEnvelope(msg)
        sendNonCritical(env, to: peer)
    }

    private func refreshRoomLinks() {
        var statuses: [MatchRoomMultilinkLinkStatus] = []
        if isHost {
            for member in context.allMemberIDs where member != 1 {
                for link in context.availableLinks(to: member) {
                    if let kind = MatchRoomMultilinkLinkKind(rawValue: link.kind.rawValue) {
                        statuses.append(MatchRoomMultilinkLinkStatus(peer: MatchRoomMemberID(rawValue: member), kind: kind, available: true))
                    }
                }
            }
        } else {
            for link in context.availableLinks(to: 1) {
                if let kind = MatchRoomMultilinkLinkKind(rawValue: link.kind.rawValue) {
                    statuses.append(MatchRoomMultilinkLinkStatus(peer: .host, kind: kind, available: true))
                }
            }
        }
        node.roomLinks = statuses.sorted {
            if $0.peer.rawValue != $1.peer.rawValue { return $0.peer.rawValue < $1.peer.rawValue }
            return $0.kind.priority < $1.kind.priority
        }
    }

    // MARK: - 入站字节与裁决

    func handleInboundBytes(_ bytes: [UInt8], from: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64) {
        guard isAlive else { return }
        switch IndEnvelopeCodec.decode(bytes) {
        case .failure(let error):
            extraRejectedCount += 1
            let decisionLabel: String
            if case .unsupportedVersion(let v) = error {
                decisionLabel = "versionRejected"
                context.trace.emit("protocolVersionRejected", simTimeNs: context.network.nowNs, fields: [
                    "node": NSNumber(value: memberID), "peer": NSNumber(value: from),
                    "linkKind": linkKind.rawValue, "receivedVersion": NSNumber(value: v),
                    "deviceClockNs": NSNumber(value: context.localNowNs),
                ])
            } else {
                decisionLabel = "decodeRejected"
            }
            context.trace.emit("msgDecision", simTimeNs: context.network.nowNs, fields: [
                "node": NSNumber(value: memberID), "from": NSNumber(value: from),
                "linkKind": linkKind.rawValue, "linkInstanceID": NSNumber(value: linkInstanceID),
                "decision": decisionLabel, "msgKind": "undecodable", "reason": error.description,
                "deviceClockNs": NSNumber(value: context.localNowNs),
            ])
            if case .unsupportedVersion = error {
                context.network.disconnectPhysical(member: isHost ? from : memberID, kind: linkKind, notify: true, reason: "protocolVersionConflict")
            }
            return
        case .success(let env):
            processEnvelope(env, from: from, linkKind: linkKind, linkInstanceID: linkInstanceID)
        }
    }

    private func processEnvelope(_ env: IndEnvelope, from: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64) {
        guard env.key.roomID == context.roomID, env.key.senderID == from, from != memberID else {
            extraRejectedCount += 1
            context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: linkInstanceID, reason: "sourceOrRoomMismatch")
            return
        }

        if env.kind != .emergency { observedMaxOrdinaryMsgID = max(observedMaxOrdinaryMsgID, env.key.messageID) }
        if env.kind == .emergency && mutation == .filterEstopByOrdinaryWindow && env.key.messageID <= observedMaxOrdinaryMsgID {
            return
        }
        if mutation == .ignoreSameKeyConflict, env.kind != .heartbeat, env.kind != .emergency {
            let dig = "\(env.kind.rawValue):\(env.revision):\(env.stateFingerprint):\(indDigest(IndEnvelopeCodec.bodyPayloadBytes(kind: env.kind, payload: env.payload)))"
            if let prev = mutationSeenDigests[env.key.canonicalString], prev != dig {
                return
            }
            if mutationSeenDigests.count < 8192 { mutationSeenDigests[env.key.canonicalString] = dig }
        }

        if env.kind == .joinRequest || env.kind == .reconnectRequest {
            if isHost { handleHandshakeRequest(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, isReconnect: env.kind == .reconnectRequest) }
            else { rejectSimple(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, reason: "unexpectedHandshakeDirection") }
            return
        }

        if env.kind == .emergency, case .incident(let incident, _) = env.payload {
            context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
                "node": NSNumber(value: memberID), "stage": "received",
                "incidentID": incident.canonicalString,
                "deviceClockNs": NSNumber(value: context.localNowNs),
            ])
        }

        if isHost {
            let allowedMemberKinds: Set<IndMessageKind> = [.heartbeat, .ready, .emergency, .safetyState]
            guard allowedMemberKinds.contains(env.kind) else {
                rejectSimple(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, reason: "forbiddenDirectionToHost")
                return
            }
            if env.kind == .ready, case .readyBool = env.payload {
                // 合法成员 Ready 命令负载，继续走 node.receive 裁决
            } else if env.kind == .ready {
                rejectSimple(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, reason: "malformedReadyPayload")
                return
            }
        } else if from != 1 {
            rejectSimple(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, reason: "nonHostAuthorityFrame")
            return
        }

        // #584：这两个变异只作用于「来源 attachment 门禁」一处——把 attachment 不等于本端握手承诺值的
        // 非握手、非急停帧放进 node.receive，调用后立即恢复 attachmentByPeer，不改变模型对后续合法帧的承诺。
        // staleAttachmentMislabelledRejected 进一步把这类帧的裁决标签伪造成 rejected（内部真计数照常变化）。
        let sender = MatchRoomMemberID(rawValue: from)
        let committedAttachment = node.attachmentByPeer[sender]
        let gatedFrameKind = env.kind != .joinRequest && env.kind != .reconnectRequest
            && env.kind != .joinAccept && env.kind != .emergency
        let bypassAttachmentGate = (mutation == .trustAnyAttachment || mutation == .staleAttachmentMislabelledRejected)
            && node.stage == .inRoom && gatedFrameKind
            && committedAttachment != env.key.attachmentID
        let p0Message = toP0Message(env)
        let link = MatchRoomMultilinkLinkKind(rawValue: linkKind.rawValue)!

        if node.stage == .joining {
            let ok = node.receiveOnJoin(p0Message, at: context.localNowSec)
            if ok {
                joinFreshnessLocalSec = context.localNowSec
                localReadyConsent = false
                timelineConsentMatchID = nil
                if mutation == .autoResumeOnReconnect {
                    node.localAbortReason = nil
                    localMatchStateText = "running"
                    context.safety.enable(reason: "autoResumeAfterReconnect")
                }
                if mutation == .restoreReadyOnReconnect {
                    node.isReady = true
                    localReadyConsent = true
                    reconnectReadyBugActive = true
                }
                lastHeartbeatSentLocalNs = 0
                refreshRoomLinks()
                context.emitDecision("joinAccepted", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID)
                if isRejoinSession {
                    let ownIncidents = node.incidentHistory.filter { $0.originMemberID == MatchRoomMemberID(rawValue: memberID) }
                    for own in ownIncidents {
                        let envInc = toEnvelope(makeP0MessageForIncident(own), kindOverride: .emergency)
                        sendCritical(envInc, to: 1)
                    }
                    isRejoinSession = false
                }
                sendHeartbeatOnce(to: 1, force: true)
            } else {
                extraRejectedCount += 1
                context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID, reason: "joinAcceptRejected")
            }
            tickLocalTimeline(allowEnable: false)
            return
        }

        let beforeAccepted = node.acceptedMessageCount
        let beforeDup = node.duplicateMessageCount
        let beforeStale = node.staleMessageCount
        let beforeRejected = node.rejectedMessageCount
        let beforeFresh = node.freshHeartbeatCount
        let beforeAbortReason = node.localAbortReason
        let beforeStage = node.stage
        let beforeMatch = node.participatingMatchID
        let beforeStation = node.station
        let beforeSafetyApply = context.safety.estopApplyTotal
        if bypassAttachmentGate { node.attachmentByPeer[sender] = env.key.attachmentID }
        node.receive(p0Message, from: sender, on: link, at: context.localNowSec)
        if bypassAttachmentGate { node.attachmentByPeer[sender] = committedAttachment }

        let acceptedDelta = node.acceptedMessageCount - beforeAccepted
        let dupDelta = node.duplicateMessageCount - beforeDup
        let staleDelta = node.staleMessageCount - beforeStale
        let rejectedDelta = node.rejectedMessageCount - beforeRejected
        let freshDelta = node.freshHeartbeatCount - beforeFresh

        if !isHost, beforeMatch == nil, let startedMatch = node.participatingMatchID,
           node.localAbortReason == nil, !safetyIsEstopLatched(),
           localReadyConsent && pendingConsentForNextMatch {
            timelineConsentMatchID = startedMatch.rawValue
            pendingConsentForNextMatch = false
        }

        if node.receivedIncident != nil {
            let inc = node.receivedIncident!
            let canonical = indIncidentString(inc)
            let alreadyAppliedLocally = context.safety.appliedIncidentIDs.contains(canonical)
            if isHost && mutation == .hostRelayBeforeLatch {
                hostReportedEmergency.insert(inc.originMemberID.rawValue)
                relayIncidentToRoom(inc)
            }
            if node.emergencyLatched && (!alreadyAppliedLocally || mutation == .reapplyDuplicateEstop) {
                performLocalEstopSafetyBundle(incidentID: canonical, reason: "roomEmergency")
            }
            context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
                "node": NSNumber(value: memberID), "stage": "adjudicated",
                "incidentID": canonical,
                "isNew": context.safety.estopApplyTotal > beforeSafetyApply,
                "deviceClockNs": NSNumber(value: context.localNowNs),
            ])
            context.emitDecision(context.safety.estopApplyTotal > beforeSafetyApply ? "emergencyNew" : "emergencyDuplicate",
                                 envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: linkInstanceID)
            if isHost {
                hostReportedEmergency.insert(inc.originMemberID.rawValue)
                hostReady.remove(inc.originMemberID.rawValue)
                if mutation != .hostRelayBeforeLatch { relayIncidentToRoom(inc) }
            }
            tickLocalTimeline(allowEnable: false)
            refreshRoomLinks()
            return
        }

        if mutation == .ordinaryRefreshesFresh, env.kind != .heartbeat, node.stage == .inRoom {
            if isHost { node.lastFreshPeerAt[sender] = context.localNowSec }
            else { node.lastFreshPeerAt[.host] = context.localNowSec }
        }
        if mutation == .readyWhileLatched, !isHost, node.emergencyLatched, env.kind != .heartbeat {
            node.isReady = true
        }
        if mutation == .clearLatchOnDisplay, case .state(let stDisp) = env.payload, stDisp.emergencyDisplay == 0, context.safety.estopLatched {
            context.safety.localManualReset(reason: "bugClearOnDisplay")
            node.emergencyLatched = false
        }

        var decision = "applied"
        var reason = ""
        if rejectedDelta > 0 {
            decision = "rejected"
        } else if env.kind == .heartbeat {
            if freshDelta > 0 { decision = "freshHeartbeat" }
            else if dupDelta > 0 { decision = "duplicate" }
            else if staleDelta > 0 { decision = "late" }
            else { decision = "unprovenHeartbeat" }
        } else if dupDelta > 0 {
            decision = "duplicate"
            // 重复命令返回的是首次权威处理结果（ADR-0031 §2），本次没有再执行
            if let replayed = node.lastReplayedCommandResult {
                reason = "replayedCommandResult:\(replayed.outcome.rawValue):revision=\(replayed.revision)"
            }
        } else if staleDelta > 0 {
            decision = "late"
        } else if acceptedDelta == 0 {
            if node.localAbortReason != beforeAbortReason && node.localAbortReason == "inconsistentState" {
                decision = "conflict"
                conflictObservedCount += 1
                reason = "sameKeyDifferentContent"
            } else {
                decision = "late"
            }
        }

        if node.localAbortReason != beforeAbortReason, let newAbort = node.localAbortReason {
            performLocalAbortSafetyBundle(reason: newAbort)
        } else if node.stage == .waitingReconnect && beforeStage != .waitingReconnect {
            performLocalAbortSafetyBundle(reason: node.localAbortReason ?? "stateLost")
        } else if beforeMatch != nil && node.participatingMatchID == nil && decision != "duplicate" {
            node.loseSafety("removedFromMatch")
            performLocalAbortSafetyBundle(reason: "removedFromMatch")
        }

        if isHost, env.kind == .ready, case .readyBool(let want) = env.payload {
            if acceptedDelta > 0, dupDelta == 0, rejectedDelta == 0 {
                hostDidReceiveReady(from, ready: want)
                // Ready 的权威处理结果是这次广播后的状态；定稿后，重复命令返回的就是这一份
                node.settleCommandResult(from: sender, messageID: env.key.messageID)
            }
        }

        if isHost, env.kind == .safetyState, decision == "applied", acceptedDelta > 0,
           case .bytes(let b) = env.payload, let flag = b.first {
            hostReportedRobotConnected[from] = (flag == 1)
        }

        if !isHost, decision == "applied" || decision == "late" {
            if case .state(let st) = env.payload, acceptedDelta > 0 {
                applyRosterAndPhaseObservation(st)
            }
        }
        if !isHost, node.station != beforeStation || (localReadyConsent && !node.isReady && decision == "applied") {
            localReadyConsent = false
            pendingConsentForNextMatch = false
        }

        if mutation == .staleAttachmentMislabelledRejected, bypassAttachmentGate, rejectedDelta == 0 {
            decision = "rejected"
            reason = "mislabelled:really=\(decision)"
        }
        context.emitDecision(decision, envelope: env, key: env.key, kindLabel: env.kind.label,
                             from: from, link: linkKind, instanceID: linkInstanceID, reason: reason)
        tickLocalTimeline(allowEnable: false)
        refreshRoomLinks()
    }

    private func rejectSimple(_ env: IndEnvelope, from: UInt32, linkKind: IndLinkKind, instanceID: UInt64, reason: String) {
        extraRejectedCount += 1
        context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                             from: from, link: linkKind, instanceID: instanceID, reason: reason)
    }

    private func applyRosterAndPhaseObservation(_ st: IndStatePayload) {
        for entry in st.membershipRoster {
            node.membershipByPeer[MatchRoomMemberID(rawValue: entry.memberID)] = entry.membershipID
        }
        lastRoomPhaseLabel = st.roomPhase
        if node.localAbortReason == nil {
            if st.roomPhase == "lobby" { localMatchStateText = "idle" }
            else if st.roomPhase == "finished" { localMatchStateText = "finished" }
        }
    }

    private func handleHandshakeRequest(_ env: IndEnvelope, from: UInt32, linkKind: IndLinkKind, instanceID: UInt64, isReconnect: Bool) {
        let senderKey = MatchRoomMemberID(rawValue: from)
        if isReconnect {
            guard let known = node.membershipByPeer[senderKey], known == env.key.membershipID, hostKnownMembers.contains(from) else {
                context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: instanceID, reason: "unknownOrMismatchedMembership")
                return
            }
        }
        pendingSessionLinks[from, default: []].insert(linkKind)
        let keyStr = env.key.canonicalString
        if processedHandshakeKeys.contains(keyStr) {
            context.emitDecision("duplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID, reason: "duplicateHandshake")
            for kind in (pendingSessionLinks[from] ?? [linkKind]).sorted(by: { $0.priority < $1.priority }) {
                context.network.setAssociation(member: from, kind: kind, hostSide: true, memberSide: true)
            }
            sendJoinAccept(to: from)
            return
        }
        processedHandshakeKeys.insert(keyStr)
        node.membershipByPeer[senderKey] = env.key.membershipID
        node.attachmentByPeer[senderKey] = env.key.attachmentID
        // 该成员开启新会话：它上一段序列的副本记录与命令结果不得带进新序列
        node.resetReplayWindow(for: senderKey)
        node.noteReceived(Self.p0Key(env.key))
        hostKnownMembers.insert(from)
        hostOfflineMembers.remove(from)
        hostLastMemberJoinLocalSec[from] = context.localNowSec
        hostReady.remove(from)
        if isReconnect { hostParticipants.remove(from) }
        node.presenceByPeer[senderKey] = .online
        context.emitDecision(isReconnect ? "reconnectAccepted" : "joinRequestAccepted", envelope: env, key: env.key,
                             kindLabel: env.kind.label, from: from, link: linkKind, instanceID: instanceID)
        let sessionKinds = pendingSessionLinks[from] ?? [linkKind]
        for kind in sessionKinds.sorted(by: { $0.priority < $1.priority }) {
            context.network.setAssociation(member: from, kind: kind, hostSide: true, memberSide: true)
        }
        sendJoinAccept(to: from)

        if isReconnect {
            for seen in node.incidentHistory {
                let envInc = toEnvelope(makeP0MessageForIncident(seen), kindOverride: .emergency)
                let links = context.availableLinks(to: from).filter { sessionKinds.contains($0.kind) }
                for link in links {
                    _ = context.sendEnvelope(envInc, to: from, link: link, isCriticalHint: true)
                }
            }
        }
        broadcastState(kind: isReconnect ? .safetyState : .station)
        refreshRoomLinks()
    }

    private func sendJoinAccept(to member: UInt32) {
        let msg = node.makeMessage(.joinAccept)
        let env = toEnvelope(msg, unicastOnly: true)
        let sessionSet = pendingSessionLinks[member]
        let links = context.availableLinks(to: member).filter { sessionSet == nil || sessionSet!.contains($0.kind) }
        for link in links {
            _ = context.sendEnvelope(env, to: member, link: link, isCriticalHint: true)
        }
    }

    // MARK: - 链路与定时

    func handleLinkNotification(_ event: IndLinkNotification, linkPeer: UInt32) {
        guard isAlive else { return }
        switch event {
        case .down(let kind, let instanceID, let reason):
            let ownerMember = isHost ? linkPeer : memberID
            let currentInstance = context.network.currentInstanceID(member: ownerMember, kind: kind)
            context.trace.emit("linkDownObserved", simTimeNs: context.network.nowNs, fields: [
                "node": NSNumber(value: memberID), "linkKind": kind.rawValue,
                "instanceID": NSNumber(value: instanceID), "currentInstanceID": NSNumber(value: currentInstance),
                "reason": reason,
            ])
            guard instanceID == currentInstance else {
                context.emitDecision("ignoredOldInstanceDown", envelope: nil, key: nil, kindLabel: "linkDown",
                                     from: linkPeer, link: kind, instanceID: instanceID)
                refreshRoomLinks()
                return
            }
            if isHost {
                handleHostLinkDown(forMember: ownerMember)
            } else {
                let remaining = context.availableLinks(to: 1)
                if remaining.isEmpty && (node.stage == .inRoom || node.stage == .joining || node.stage == .waitingReconnect) {
                    if node.stage == .joining {
                        node.loseSafety("allLinksLost")
                        context.safety.disable(reason: "allLinksLost")
                        context.safety.abortMatch(reason: "allLinksLost")
                        localMatchStateText = "aborted"
                    } else {
                        node.enterReconnect("allLinksLost")
                        performLocalAbortSafetyBundle(reason: "allLinksLost")
                    }
                    context.trace.emit("safetyStopTrigger", simTimeNs: context.network.nowNs, fields: [
                        "node": NSNumber(value: memberID), "trigger": "allLinksLost",
                        "deviceClockNs": NSNumber(value: context.localNowNs),
                    ])
                }
            }
        case .up, .associationChanged:
            break
        }
        refreshRoomLinks()
    }

    private func handleHostLinkDown(forMember member: UInt32) {
        guard hostKnownMembers.contains(member) else { return }
        guard context.availableLinks(to: member).isEmpty else { return }
        markHostMemberOffline(member)
    }

    private func markHostMemberOffline(_ member: UInt32) {
        hostOfflineMembers.insert(member)
        hostReady.remove(member)
        hostParticipants.remove(member)
        node.presenceByPeer[MatchRoomMemberID(rawValue: member)] = .offline
        broadcastState(kind: .safetyState)
        checkHostAllMemberPathsLost()
        refreshRoomLinks()
    }

    private func checkHostAllMemberPathsLost() {
        let nonHostMembers = context.allMemberIDs.filter { $0 != 1 }
        guard !nonHostMembers.isEmpty else { return }
        let anyOnlineMember = nonHostMembers.contains { hostKnownMembers.contains($0) && !hostOfflineMembers.contains($0) }
        let matchActive = hostCurrentMatchID != nil && ["countdown", "auto", "transition", "teleop"].contains(hostRoomPhase)
        if !anyOnlineMember && matchActive {
            hostRoomPhase = "aborted"
            hostParticipants.removeAll()
            node.loseSafety("allLinksLost")
            performLocalAbortSafetyBundle(reason: "allLinksLost")
            localMatchStateText = "aborted"
        }
    }

    func poll() {
        guard isAlive else { return }
        let nowNs = context.localNowNs
        let timeoutNs = context.timings.peerTimeoutNs
        if node.stage == .inRoom {
            if nowNs &- lastHeartbeatSentLocalNs >= context.timings.heartbeatIntervalNs || lastHeartbeatSentLocalNs == 0 {
                lastHeartbeatSentLocalNs = nowNs
                if isHost {
                    for member in context.allMemberIDs where member != 1 && hostKnownMembers.contains(member) && !hostOfflineMembers.contains(member) {
                        sendHeartbeatOnce(to: member, force: false)
                    }
                } else {
                    sendHeartbeatOnce(to: 1, force: false)
                }
            }

            if !isHost {
                let nowSec = context.localNowSec
                let lastFresh = node.lastFreshPeerAt[.host] ?? joinFreshnessLocalSec
                if nowSec - lastFresh >= TimeInterval(timeoutNs) / 1e9 {
                    node.enterReconnect("heartbeatExpired")
                    performLocalAbortSafetyBundle(reason: "heartbeatExpired")
                    context.trace.emit("safetyStopTrigger", simTimeNs: context.network.nowNs, fields: [
                        "node": NSNumber(value: memberID), "trigger": "heartbeatExpired",
                        "lastFreshDeviceClockNs": NSNumber(value: UInt64(max(0, lastFresh * 1e9))),
                        "nowDeviceClockNs": NSNumber(value: nowNs),
                        "timeoutNs": NSNumber(value: timeoutNs),
                        "deviceClockNs": NSNumber(value: nowNs),
                    ])
                }
            } else {
                var changed = false
                for member in context.allMemberIDs where member != 1 && hostKnownMembers.contains(member) && !hostOfflineMembers.contains(member) {
                    let lastFresh = node.lastFreshPeerAt[MatchRoomMemberID(rawValue: member)] ?? hostLastMemberJoinLocalSec[member] ?? 0
                    if context.localNowSec - lastFresh >= TimeInterval(timeoutNs) / 1e9 {
                        hostOfflineMembers.insert(member)
                        hostReady.remove(member)
                        hostParticipants.remove(member)
                        node.presenceByPeer[MatchRoomMemberID(rawValue: member)] = .offline
                        changed = true
                        context.trace.emit("memberTimeoutByHost", simTimeNs: context.network.nowNs, fields: [
                            "node": NSNumber(value: 1), "member": NSNumber(value: member),
                            "lastFreshDeviceClockNs": NSNumber(value: UInt64(max(0, lastFresh * 1e9))),
                            "nowDeviceClockNs": NSNumber(value: nowNs), "timeoutNs": NSNumber(value: timeoutNs),
                            "deviceClockNs": NSNumber(value: nowNs),
                        ])
                    }
                }
                if changed {
                    broadcastState(kind: .safetyState)
                    checkHostAllMemberPathsLost()
                }
            }
        }
        refreshRoomLinks()
        tickLocalTimeline(allowEnable: true)
    }

    private func sendHeartbeatOnce(to peer: UInt32, force: Bool) {
        guard node.stage == .inRoom || isHost else { return }
        if !force && context.availableLinks(to: peer).isEmpty { return }
        let peerID = MatchRoomMemberID(rawValue: peer)
        let msg = node.makeMessage(.heartbeat, peer: peerID, at: context.localNowSec)
        let env = toEnvelope(msg, kindOverride: .heartbeat)
        sendCritical(env, to: peer)
    }

    private func tickLocalTimeline(allowEnable: Bool = true) {
        guard isAlive else { return }
        if let activeMatch = node.participatingMatchID, node.localAbortReason == nil, !safetyIsEstopLatched(),
           localRobotConnectedNow() {
            if timelineConsentMatchID == nil && localReadyConsent && pendingConsentForNextMatch {
                timelineConsentMatchID = activeMatch.rawValue
                pendingConsentForNextMatch = false
            }
            let phase = node.currentPhase ?? lastRoomPhaseLabel
            if timelineConsentMatchID == activeMatch.rawValue {
                if phase == "auto" || phase == "teleop" {
                    if !context.safety.enabled && allowEnable { context.safety.enable(reason: "localTimelinePhase") }
                    localMatchStateText = "running"
                } else if phase == "transition" || phase == "countdown" {
                    if context.safety.enabled { context.safety.disable(reason: "phaseDisabledInterval") }
                    localMatchStateText = phase == "countdown" ? "armed" : "running"
                } else if phase == "finished" {
                    if context.safety.enabled { context.safety.disable(reason: "matchFinished") }
                    localMatchStateText = "finished"
                }
                return
            }
        }
        if context.safety.enabled {
            context.safety.disable(reason: "safetyGateClosed")
        }
        if node.localAbortReason != nil && node.participatingMatchID == nil {
            localMatchStateText = "aborted"
        }
        if mutation == .restoreReadyOnReconnect && reconnectReadyBugActive && node.station != nil {
            localReadyConsent = true
        }
        if mutation == .readyWhileLatched && node.emergencyLatched {
            node.isReady = true
        }
    }

    // MARK: - 快照与类型转换

    func snapshot() -> IndNodeSnapshot {
        if isAlive { refreshRoomLinks() }
        let lastFreshHost = isHost ? nil : node.lastFreshPeerAt[.host].map { UInt64(max(0, ($0 * 1_000_000_000).rounded())) }
        let links = (isAlive ? node.roomLinks : []).map { status -> [String: Any] in
            [
                "peer": NSNumber(value: status.peer.rawValue),
                "kind": status.kind.rawValue,
                "instanceID": NSNumber(value: context.network.currentInstanceID(member: isHost ? status.peer.rawValue : memberID, kind: IndLinkKind(rawValue: status.kind.rawValue)!)),
                "state": status.available ? "available" : "down",
            ]
        }
        var mutatedLinks = links
        if mutation == .fabricatePeerLink && !isHost {
            mutatedLinks.append(["peer": NSNumber(value: 3), "kind": "bluetooth", "instanceID": NSNumber(value: 1), "state": "available"])
        }
        let presenceHost = isHost ? "online" : (node.presenceByPeer[.host]?.rawValue ?? "unknown")
        return IndNodeSnapshot(
            memberID: memberID,
            alive: isAlive,
            stage: isAlive ? node.stage.rawValue : "crashed",
            station: node.station.map { Int($0.rawValue) },
            isReady: node.isReady,
            readyConsent: localReadyConsent,
            revision: node.revision,
            fingerprint: indWireFP(fromP0String: node.stateFingerprint),
            localMatchState: localMatchStateText,
            matchID: node.participatingMatchID?.rawValue,
            localAbortReason: node.localAbortReason,
            localEnabled: context.safety.enabled,
            robotConnection: node.robot.connection.rawValue,
            robotLinkKind: (mutation == .robotLinkFromRoomBluetooth && !roomLinksKindsContainEthOnly()) ? "bluetooth" : node.robot.linkKind.rawValue,
            estopLatched: context.safety.estopLatched,
            sutEstopLatched: node.emergencyLatched,
            estopApplyTotal: context.safety.estopApplyTotal,
            abortCount: context.safety.abortCount,
            disableCount: context.safety.disableCount,
            attachmentID: node.attachmentID,
            membershipID: node.membershipID,
            presenceHost: isAlive ? presenceHost : "unknown",
            lastFreshHostLocalNs: lastFreshHost,
            freshHeartbeatCount: node.freshHeartbeatCount,
            acceptedCount: node.acceptedMessageCount,
            duplicateCount: node.duplicateMessageCount,
            staleOrLateCount: node.staleMessageCount,
            rejectedCount: node.rejectedMessageCount + extraRejectedCount,
            conflictCount: conflictObservedCount,
            participantIDs: node.currentParticipants.map { Int($0.rawValue) }.sorted(),
            roomLinks: mutatedLinks
        )
    }

    private func roomLinksKindsContainEthOnly() -> Bool { node.roomLinks.allSatisfy { $0.kind == .ethernet } }

    func shutdownSimulation() {
        context.safety.disable(reason: "simulationShutdown")
        localReadyConsent = false
        timelineConsentMatchID = nil
        isAlive = false
    }

    private func indIncidentString(_ inc: MatchRoomMultilinkIncident) -> String {
        IndIncidentKey(roomID: inc.roomID.rawValue, originMemberID: inc.originMemberID.rawValue,
                       originMembershipID: inc.originMembershipID, incidentSequence: inc.incidentSequence).canonicalString
    }

    private func p0Kind(_ kind: IndMessageKind) -> MatchRoomMultilinkMessageKind {
        switch kind {
        case .joinAccept: return .joinAccept
        case .heartbeat: return .heartbeat
        case .safetyState: return .safetyState
        case .station: return .station
        case .ready: return .ready
        case .countdown: return .countdown
        case .matchStart: return .matchStart
        case .phase: return .phase
        case .abort: return .abort
        case .emergency: return .emergency
        case .log: return .log
        case .diagnostic: return .diagnostic
        case .joinRequest, .reconnectRequest: return .joinAccept
        case .returnToLobby: return .phase
        }
    }

    private func toEnvelope(_ m: MatchRoomMultilinkMessage, kindOverride: IndMessageKind? = nil,
                            unicastOnly: Bool = false) -> IndEnvelope {
        let kind = kindOverride ?? IndMessageKind.stateOrPhaseFallback(m.kind)
        let payload = fromP0Payload(m.payload)
        let fp: UInt32
        if case .state(let st) = payload { fp = st.fingerprint } else { fp = indWireFP(fromP0String: m.stateFingerprint) }
        return IndEnvelope(version: 2, kind: kind,
                           key: m.keyAsInd, revision: m.revision, stateFingerprint: fp,
                           matchID: m.matchID?.rawValue, unicastOnly: unicastOnly, payload: payload)
    }

    private func fromP0Payload(_ payload: MatchRoomMultilinkPayload) -> IndPayload {
        switch payload {
        case .none: return .none
        case .readyRequest(let b): return .readyBool(b)
        case .heartbeat(let hb):
            return .heartbeat(IndHeartbeat(attachmentID: hb.attachmentID, sequence: hb.sequence,
                                           echoAttachmentID: hb.echoAttachmentID, echoSequence: hb.echoSequence))
        case .incident(let inc):
            let key = IndIncidentKey(roomID: inc.roomID.rawValue, originMemberID: inc.originMemberID.rawValue,
                                     originMembershipID: inc.originMembershipID, incidentSequence: inc.incidentSequence)
            return .incident(key, incidentRoomID: inc.roomID.rawValue)
        case .state(let s):
            return .state(IndStatePayload(
                revision: s.revision, fingerprint: indWireFP(fromP0String: s.fingerprint),
                matchID: s.matchID?.rawValue, roomPhase: s.phase ?? "lobby",
                assignments: s.assignments.map { IndStationAssignment(memberID: $0.memberID.rawValue, station: $0.station.map { Int($0.rawValue) }) },
                readyMembers: s.readyMembers.map(\.rawValue), participants: s.participants.map(\.rawValue),
                emergencyDisplay: 0, membershipRoster: []
            ))
        }
    }

    private func toP0Message(_ env: IndEnvelope) -> MatchRoomMultilinkMessage {
        let mappedKind: MatchRoomMultilinkMessageKind = env.kind == .returnToLobby ? .phase : p0Kind(env.kind)
        let p0Key = MatchRoomMultilinkMessageKey(roomID: MatchRoomID(rawValue: env.key.roomID),
                                                 senderID: MatchRoomMemberID(rawValue: env.key.senderID),
                                                 membershipID: env.key.membershipID,
                                                 attachmentID: env.key.attachmentID,
                                                 messageID: env.key.messageID)
        let payload: MatchRoomMultilinkPayload
        switch env.payload {
        case .none, .bytes: payload = .none
        case .readyBool(let b): payload = .readyRequest(b)
        case .heartbeat(let hb):
            payload = .heartbeat(MatchRoomMultilinkHeartbeat(attachmentID: hb.attachmentID, sequence: hb.sequence,
                                                              echoAttachmentID: hb.echoAttachmentID, echoSequence: hb.echoSequence,
                                                              revision: env.revision,
                                                              stateFingerprint: indFingerprintString(env.stateFingerprint)))
        case .incident(let inc, _):
            payload = .incident(MatchRoomMultilinkIncident(roomID: MatchRoomID(rawValue: inc.roomID),
                                                            originMemberID: MatchRoomMemberID(rawValue: inc.originMemberID),
                                                            originMembershipID: inc.originMembershipID,
                                                            incidentSequence: inc.incidentSequence))
        case .state(let st):
            payload = .state(MatchRoomMultilinkStatePayload(
                revision: st.revision, fingerprint: indFingerprintString(st.fingerprint),
                matchID: st.matchID.map { MatchRoomMatchID(rawValue: $0) },
                assignments: st.assignments.map {
                    MatchRoomMultilinkStationAssignment(memberID: MatchRoomMemberID(rawValue: $0.memberID),
                                                        station: $0.station.flatMap { AllianceStation(rawValue: UInt8($0)) })
                },
                readyMembers: st.readyMembers.map { MatchRoomMemberID(rawValue: $0) },
                participants: st.participants.map { MatchRoomMemberID(rawValue: $0) },
                phase: st.roomPhase == "lobby" ? nil : st.roomPhase
            ))
        }
        return MatchRoomMultilinkMessage(key: p0Key, kind: mappedKind, revision: env.revision,
                                         stateFingerprint: indFingerprintString(env.stateFingerprint),
                                         matchID: env.matchID.map { MatchRoomMatchID(rawValue: $0) },
                                         payload: payload)
    }
}

private extension IndMessageKind {
    static func stateOrPhaseFallback(_ kind: MatchRoomMultilinkMessageKind) -> IndMessageKind {
        switch kind {
        case .joinAccept: return .joinAccept
        case .heartbeat: return .heartbeat
        case .safetyState: return .safetyState
        case .station: return .station
        case .ready: return .ready
        case .countdown: return .countdown
        case .matchStart: return .matchStart
        case .phase: return .phase
        case .abort: return .abort
        case .emergency: return .emergency
        case .log: return .log
        case .diagnostic: return .diagnostic
        }
    }
}

private extension MatchRoomMultilinkMessage {
    var keyAsInd: IndMessageKey {
        IndMessageKey(roomID: key.roomID.rawValue, senderID: key.senderID.rawValue,
                      membershipID: key.membershipID, attachmentID: key.attachmentID, messageID: key.messageID)
    }
}

func indFingerprintString(_ fp: UInt32) -> String { "u32:" + indHexString(UInt64(fp), width: 8) }

func indWireFP(fromP0String text: String) -> UInt32 {
    if text.hasPrefix("u32:"), let value = UInt32(text.dropFirst(4), radix: 16) { return value }
    return CRC32C.checksum(Array(text.utf8))
}
