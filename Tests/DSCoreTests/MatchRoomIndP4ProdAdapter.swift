import Foundation
import DSCore
import DSCoreFFI

// ADR-0031 P4 正式生产安全适配器（MatchRoomSafetyAdapter）接入独立故障网络与本地安全监控端点的测试适配器。
// 安全输出直接来自 P4 调用的 MatchRoomLocalSafetySink；网络出站直接来自 P4 调用的 MatchRoomEmergencyTransportPort。

private func p4ProdMembership(fromHex hex: String) -> MatchRoomMembershipID {
    MatchRoomMembershipID(bytes: indHexToBytes(hex)) ?? MatchRoomMembershipID(high: 1, low: 1)
}

private func p4ProdIncidentKey(_ incident: MatchRoomEmergencyIncident) -> IndIncidentKey {
    IndIncidentKey(roomID: incident.roomID.rawValue, originMemberID: incident.originMemberID.rawValue,
                   originMembershipID: indBytesToHex(incident.originMembershipID.bytes),
                   incidentSequence: incident.incidentSequence)
}

private final class P4ProdSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private let context: IndNodeContext
    weak var owner: P4SafetyNodeAdapter?
    private var robotConnectedMirror = false
    private var robotLinkKindMirror = "unknown"
    private var remoteEstopMirror = false
    private var watchdogHealthyMirror = true
    private var globalEstopReadyMirror = true

    init(context: IndNodeContext) { self.context = context }

    func setRobotReport(connected: Bool, kind: String) {
        lock.lock()
        robotConnectedMirror = connected
        robotLinkKindMirror = kind
        lock.unlock()
    }

    func setRemoteEstopReported(_ active: Bool) {
        lock.lock()
        remoteEstopMirror = active
        lock.unlock()
    }

    func setGateHealth(watchdog: Bool, globalReady: Bool) {
        lock.lock()
        watchdogHealthyMirror = watchdog
        globalEstopReadyMirror = globalReady
        lock.unlock()
    }

    func robotReport() -> (Bool, String) {
        lock.lock(); defer { lock.unlock() }
        return (robotConnectedMirror, robotLinkKindMirror)
    }

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        lock.lock(); defer { lock.unlock() }
        return MatchRoomLocalControlSnapshot(
            commConnected: robotConnectedMirror,
            watchdogHealthy: watchdogHealthyMirror,
            estopLatched: context.safety.estopLatched,
            currentlyEnabled: context.safety.enabled,
            globalEstopReady: globalEstopReadyMirror,
            remoteEstopReported: remoteEstopMirror,
            practiceActive: false,
            aiEngaged: false,
            autonomousMode: false
        )
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        // 把 P4 的本机急停安全包映射到本地安全监控端点（失能、急停锁存、中止）。
        let incidentKey = owner?.currentTraceIncidentKey ?? "p4-latch:\(context.memberID):\(context.trace.activeScope)"
        context.safety.disable(reason: "roomGlobalEmergency")
        context.safety.latchEstop(incidentID: incidentKey, reason: detail)
        context.safety.abortMatch(reason: "roomGlobalEmergency")
        owner?.noteLocalAbort("roomGlobalEmergency", estop: true)
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        context.safety.disable(reason: semantic.rawValue)
        context.safety.abortMatch(reason: semantic.rawValue)
        owner?.noteLocalAbort(detail, estop: false)
    }

    func applyLocalAutonomousStop() {
        context.safety.disable(reason: "autonomousStop")
        context.safety.abortMatch(reason: "autonomousStop")
        owner?.noteLocalAbort("autonomousStop", estop: false)
    }

    func clearLocalEmergencyLatch() {
        // 只应由 P4 本机人工复位调用；若被网络路径误调用，锁存单调规则会因作用域不符判失败。
        context.safety.localManualReset()
    }
}

private final class P4ProdTransportPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
    weak var owner: P4SafetyNodeAdapter?
    private let replayDelayForTest: TimeInterval

    init(replayDelayForTest: TimeInterval = 0) {
        self.replayDelayForTest = replayDelayForTest
    }

    func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        // 仅在测试显式注入时拖慢 transportQueue 上的补送出站（墙钟延迟，不改仿真时钟）
        if replayDelayForTest > 0, case .replayToMember = outbound {
            Thread.sleep(forTimeInterval: replayDelayForTest)
        }
        owner?.emitOutbound(outbound)
    }
}

final class P4SafetyNodeAdapter: IndSUTNodeAdapter {
    let dispatchMode: MatchRoomSafetyDispatchMode
    let context: IndNodeContext
    let memberID: UInt32
    private(set) var isAlive = true
    private let isHost: Bool

    private let sink: P4ProdSafetySink
    private let port: P4ProdTransportPort
    private let p4: MatchRoomSafetyAdapter

    private(set) var currentTraceIncidentKey: String?
    private var ownMembership: MatchRoomMembershipID
    private var hostMembershipHex: String?
    private var currentAttachment: UInt64 = 1
    private var nextMessageID: UInt64 = 1
    private var localAbortReasonText: String?
    private var lastHostPhase = "lobby"
    private var lastMatchIDAuthority: UInt32?
    private var nextHostMatchID: UInt32 = 1

    // 房主普通会话视图（仅房主使用，成员通过线上状态信封同步）
    private var hostStations: [UInt32: Int] = [:]
    private var hostParticipants: Set<UInt32> = []
    private var hostRoomOpen = false
    private var processedHandshakeKeys: Set<String> = []

    private static let reconnectOrderRegressionLock = NSLock()
    nonisolated(unsafe) private static var didRunReconnectOrderRegression = false

    init(context: IndNodeContext, dispatchMode: MatchRoomSafetyDispatchMode, replayDelayForTest: TimeInterval = 0) {
        self.dispatchMode = dispatchMode
        self.context = context
        self.memberID = context.memberID
        self.isHost = context.memberID == 1
        let ownM = p4ProdMembership(fromHex: context.membershipID)
        self.ownMembership = ownM
        let sink = P4ProdSafetySink(context: context)
        let port = P4ProdTransportPort(replayDelayForTest: replayDelayForTest)
        self.sink = sink
        self.port = port
        self.p4 = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                         dispatchMode: dispatchMode,
                                         synchronousTrace: true,
                                         now: { context.localNowSec })
        sink.owner = self
        port.owner = self
        context.flushAsyncWork = { [weak self] in
            guard let self else { return }
            self.p4.flushTransportQueueForTest()
            self.p4.flushTraceQueueForTest()
        }

        p4.setTraceObserver { [weak self] event in
            guard let self else { return }
            switch event {
            case .localLatchRecorded(let incident):
                if let incident {
                    self.currentTraceIncidentKey = p4ProdIncidentKey(incident).canonicalString
                } else {
                    self.currentTraceIncidentKey = "standalone:\(self.memberID):\(self.context.trace.activeScope)"
                }
            case .localSafetySinkCompleted(let semantic, _):
                if semantic == .roomGlobalEmergency {
                    self.context.trace.emit("estopMilestone", simTimeNs: self.context.network.nowNs, fields: [
                        "node": NSNumber(value: self.memberID), "stage": "localLatched",
                        "incidentID": self.currentTraceIncidentKey ?? "",
                        "deviceClockNs": NSNumber(value: self.context.localNowNs),
                    ])
                }
            default:
                break
            }
        }
        Self.runReconnectOrderRegressionOnce()
    }

    // 不改动运行器注册文件的前提下挂进现有 P4 套件：借本进程首次构造 P4SafetyNodeAdapter 的机会，
    // 在完全独立的回归世界（独立 trace/network）里跑一次重连补送排序回归；嵌套构造本类时由锁与标记跳过，避免递归。
    private static func runReconnectOrderRegressionOnce() {
        reconnectOrderRegressionLock.lock()
        if didRunReconnectOrderRegression {
            reconnectOrderRegressionLock.unlock()
            return
        }
        didRunReconnectOrderRegression = true
        reconnectOrderRegressionLock.unlock()
        runP4ProdReconnectCatchupOrderRegressionChecks()
    }

    func noteLocalAbort(_ reason: String, estop: Bool) {
        localAbortReasonText = reason
        if estop { sink.setRemoteEstopReported(false) }
    }

    private let nextKeyLock = NSLock()
    private func nextKey() -> IndMessageKey {
        nextKeyLock.lock(); defer { nextKeyLock.unlock() }
        let msgID = nextMessageID
        nextMessageID &+= 1
        return IndMessageKey(roomID: context.roomID, senderID: memberID, membershipID: context.membershipID,
                             attachmentID: currentAttachment, messageID: msgID)
    }

    // MARK: - 生命周期

    func createHostRoom() {
        guard isAlive, isHost else { return }
        currentAttachment = 1
        p4.activateHostRoom(roomID: MatchRoomID(rawValue: context.roomID), membershipID: ownMembership, attachmentID: currentAttachment)
        hostRoomOpen = true
        hostStations.removeAll()
        hostParticipants.removeAll()
        hostRoomOpen = true
        lastHostPhase = "lobby"
        lastMatchIDAuthority = nil
        localAbortReasonText = nil
        setBookMembership(member: 1, hex: context.membershipID)
    }



    func startJoinSession(links: [IndLinkKind]) {
        guard isAlive, !isHost else { return }
        currentAttachment = 1
        p4.beginJoiningRoom()
        let chosen = Set(links)
        let sessionLinks = context.physicalLinks(to: 1).filter { chosen.contains($0.kind) }
        let env = IndEnvelope(version: 2, kind: .joinRequest, key: nextKey(), revision: 0,
                              stateFingerprint: 0, matchID: nil, unicastOnly: true, payload: .none)
        for link in sessionLinks { _ = context.sendEnvelope(env, to: 1, link: link, isCriticalHint: true) }
    }

    func startReconnect(links: [IndLinkKind]) {
        guard isAlive, !isHost, !links.isEmpty else { return }
        if p4.readOnlySafetySnapshot().sessionStage == "inRoom" {
            p4.onAllRoomLinksLost(reason: .allLinksLost)
        }
        for kind in links {
            let cur = context.network.currentInstanceID(member: memberID, kind: kind)
            if let inst = context.network.instance(member: memberID, kind: kind, instanceID: cur), !inst.isPathUp {
                context.network.restorePhysical(member: memberID, kind: kind, newInstance: true, notify: true)
            }
        }
        let chosen = Set(links)
        let sessionLinks = context.physicalLinks(to: 1).filter { chosen.contains($0.kind) }
        let env = IndEnvelope(version: 2, kind: .reconnectRequest, key: nextKey(), revision: 0,
                              stateFingerprint: 0, matchID: nil, unicastOnly: true, payload: .none)
        for link in sessionLinks { _ = context.sendEnvelope(env, to: 1, link: link, isCriticalHint: true) }
    }

    func leaveGracefully() {
        guard isAlive else { return }
        if isHost {
            for m in context.allMemberIDs where m != 1 {
                for k in IndLinkKind.allCases {
                    context.network.disconnectPhysical(member: m, kind: k, notify: true, reason: "hostGracefulClose")
                }
            }
            p4.onAllRoomLinksLost(reason: .roomClosed)
            p4.destroyRoomSession()
        } else {
            p4.destroyRoomSession()
            for k in IndLinkKind.allCases {
                context.network.disconnectPhysical(member: memberID, kind: k, notify: false, reason: "memberGracefulLeave")
            }
        }
    }

    func simulateCrash() {
        guard isAlive else { return }
        isAlive = false
        context.trace.emit("nodeCrashed", simTimeNs: context.network.nowNs, fields: [
            "node": NSNumber(value: memberID), "deviceClockNs": NSNumber(value: context.localNowNs),
        ])
    }

    // MARK: - 本机安全与状态入口

    func triggerLocalEmergency() {
        guard isAlive else { return }
        let originMilestoneSeq = context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
            "node": NSNumber(value: memberID), "stage": "originTrigger",
            "incidentID": "",
            "deviceClockNs": NSNumber(value: context.localNowNs),
        ])
        let result = p4.triggerLocalRoomEmergency()
        if let inc = result.incident {
            context.trace.setField("incidentID", value: p4ProdIncidentKey(inc).canonicalString, onEventAtSeq: originMilestoneSeq)
        }
        context.flushAsyncWork?()
    }

    func triggerLocalReturn() {
        guard isAlive else { return }
        p4.triggerLocalReturnDisable()
    }

    func triggerLocalLifecycleStop(_ reason: String) {
        guard isAlive else { return }
        p4.onLocalSafetyGateLost(reason: reason.contains("Sleep") || reason.contains("sleep") ? .lifecycleBoundary : .watchdogTripped)
    }

    func triggerLocalManualEstopReset() {
        guard isAlive else { return }
        _ = p4.performManualLocalReset()
    }

    func setLocalRobotLink(connected: Bool, kind: String) {
        guard isAlive else { return }
        sink.setRobotReport(connected: connected, kind: kind)
        if !connected {
            p4.onLocalSafetyGateLost(reason: .robotLinkLost)
        }
    }

    func setLocalReadyRequest(_ ready: Bool) {
        guard isAlive else { return }
        let ok = p4.setReadyConsent(ready)
        context.emitDecision(ok ? "applied" : "rejected", envelope: nil, key: nil, kindLabel: "readyConsentLocal",
                             from: memberID, link: .ethernet, instanceID: 0, reason: ready ? "requestTrue" : "requestFalse")
        if isHost {
            if ok { hostReadySet.insert(memberID) } else { hostReadySet.remove(memberID) }
            broadcastOrdinaryState(kind: .ready)
        }
        if !isHost {
            // 向房主报告 Ready 意愿（关键消息全链路扇出），房主端 P4 不代替本机 consent
            let env = IndEnvelope(version: 2, kind: .ready, key: nextKey(),
                                  revision: 0, stateFingerprint: 0, matchID: nil, payload: .readyBool(ready))
            sendCritical(env, to: 1)
        }
    }

    // MARK: - 房主会话辅助（通过普通关键消息分发站位/开赛/阶段/中止，成员端调用真实 P4 方法）

    private var hostReadySet: Set<UInt32> = []
    private var hostCurrentPhase: String = "lobby"

    func hostAssignStation(_ target: UInt32, station: Int?) {
        guard isAlive, isHost, hostRoomOpen, hostCurrentPhase == "lobby" else { return }
        if let station {
            guard (0...5).contains(station), hostStations.contains(where: { $0.key != target && $0.value == station }) == false else { return }
            hostStations[target] = station
        } else {
            hostStations.removeValue(forKey: target)
        }
        if target == 1 { p4.setAssignedStation(station.flatMap { AllianceStation(rawValue: UInt8($0)) }) }
        broadcastOrdinaryState(kind: .station)
    }

    func hostStartMatch() {
        guard isAlive, isHost, hostRoomOpen, hostCurrentPhase == "lobby" else { return }
        guard hostStations[1] != nil, hostReadySet.contains(1) else { return }
        guard p4.setReadyConsent(true), p4.readOnlySafetySnapshot().readyConsent else { return }
        let mid = nextHostMatchID
        nextHostMatchID &+= 1
        hostCurrentPhase = "countdown"
        lastHostPhase = "countdown"
        lastMatchIDAuthority = mid
        hostParticipants = hostReadySet.union([1]).filter { hostStations[$0] != nil }
        hostReadySet.removeAll()
        _ = p4.tryArmMatch(matchID: mid, attachmentID: currentAttachment)
        broadcastOrdinaryState(kind: .countdown)
        hostCurrentPhase = "auto"
        lastHostPhase = "auto"
        p4.markMatchRunning(matchID: mid)
        broadcastOrdinaryState(kind: .matchStart)
        tickLocalEnableInPollOnly()
    }

    func hostAdvancePhaseForScenario(_ newPhase: String) {
        guard isAlive, isHost, lastMatchIDAuthority != nil else { return }
        hostCurrentPhase = newPhase
        lastHostPhase = newPhase
        if newPhase == "finished" { p4.markMatchFinished(matchID: lastMatchIDAuthority!) }
        broadcastOrdinaryState(kind: .phase)
    }

    func hostAbortMatch() {
        guard isAlive, isHost, hostRoomOpen, lastMatchIDAuthority != nil else { return }
        let mid = lastMatchIDAuthority
        hostCurrentPhase = "finished"
        lastHostPhase = "finished"
        hostParticipants.removeAll()
        p4.onHostAbortedMatch(matchID: mid)
        broadcastOrdinaryState(kind: .abort)
    }

    func hostReturnToLobby() {
        guard isAlive, isHost, hostRoomOpen else { return }
        hostCurrentPhase = "lobby"
        lastHostPhase = "lobby"
        lastMatchIDAuthority = nil
        hostParticipants.removeAll()
        broadcastOrdinaryState(kind: .phase)
    }

    func hostRemoveMember(_ target: UInt32) {
        guard isAlive, isHost else { return }
        p4.removePeer(MatchRoomMemberID(rawValue: target))
        hostParticipants.remove(target)
        hostReadySet.remove(target)
        hostStations.removeValue(forKey: target)
        for k in IndLinkKind.allCases {
            context.network.disconnectPhysical(member: target, kind: k, notify: true, reason: "removedByHost")
        }
        broadcastOrdinaryState(kind: .safetyState)
    }

    private func currentAssignments() -> [IndStationAssignment] {
        context.allMemberIDs.map { IndStationAssignment(memberID: $0, station: hostStations[$0]) }
    }

    private func broadcastOrdinaryState(kind: IndMessageKind) {
        guard isHost, hostRoomOpen else { return }
        let st = IndStatePayload(revision: UInt64(nextMessageID) &+ UInt64(context.trace.events.count),
                                 fingerprint: CRC32C.checksum(Array("\(hostCurrentPhase):\(nextMessageID)".utf8)),
                                 matchID: lastMatchIDAuthority, roomPhase: hostCurrentPhase,
                                 assignments: currentAssignments(),
                                 readyMembers: hostReadySet.sorted(),
                                 participants: hostParticipants.sorted(), emergencyDisplay: 0,
                                 membershipRoster: context.allMemberIDs.map {
                                     IndMembershipEntry(memberID: $0, membershipID: $0 == 1 ? context.membershipID : "")
                                 })
        // 各成员的 membership 在房主 node 关联表中通过握手获得：从 p4 引擎不可得，使用关联目录 context
        var state = st
        state.membershipRoster = context.allMemberIDs.compactMap { m -> IndMembershipEntry? in
            guard let hex = getBookMembership(member: m) else { return nil }
            return IndMembershipEntry(memberID: m, membershipID: hex)
        }
        let env = IndEnvelope(version: 2, kind: kind, key: nextKey(), revision: state.revision,
                              stateFingerprint: state.fingerprint, matchID: state.matchID, payload: .state(state))
        for m in context.allMemberIDs where m != 1 {
            sendCritical(env, to: m)
        }
        _ = state.membershipRoster
    }

    // MARK: - 网络出站（由真实 P4 transportPort 回调触发）

    func emitOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        guard isAlive else { return }
        switch outbound {
        case .sendToHost(let incident):
            let key = nextKey()
            let env = IndEnvelope(version: 2, kind: .emergency, key: key,
                                  revision: 0, stateFingerprint: 0, matchID: nil,
                                  payload: .incident(p4ProdIncidentKey(incident), incidentRoomID: incident.roomID.rawValue))
            sendCritical(env, to: 1)
        case .relayToMembers(let incident, let targets):
            let key = nextKey()
            let env = IndEnvelope(version: 2, kind: .emergency, key: key,
                                  revision: 0, stateFingerprint: 0, matchID: nil,
                                  payload: .incident(p4ProdIncidentKey(incident), incidentRoomID: incident.roomID.rawValue))
            for target in targets.sorted() { sendCritical(env, to: target.rawValue) }
        case .replayToMember(let incident, let memberID):
            let key = nextKey()
            let env = IndEnvelope(version: 2, kind: .emergency, key: key,
                                  revision: 0, stateFingerprint: 0, matchID: nil,
                                  payload: .incident(p4ProdIncidentKey(incident), incidentRoomID: incident.roomID.rawValue))
            sendCritical(env, to: memberID.rawValue)
        }
    }

    private func sendCritical(_ envelope: IndEnvelope, to peer: UInt32) {
        let links = context.availableLinks(to: peer)
        for link in links { _ = context.sendEnvelope(envelope, to: peer, link: link, isCriticalHint: true) }
    }

    func sendRoomMessage(_ kind: IndMessageKind, to peer: UInt32) {
        guard isAlive else { return }
        if kind.isCritical {
            let env = IndEnvelope(version: 2, kind: kind, key: nextKey(), revision: 0, stateFingerprint: 0, matchID: nil, payload: .none)
            sendCritical(env, to: peer)
        } else {
            broadcastNonCriticalTraffic(kind, to: peer)
        }
    }

    func broadcastNonCriticalTraffic(_ kind: IndMessageKind, to peer: UInt32) {
        guard isAlive, kind == .log || kind == .diagnostic else { return }
        let env = IndEnvelope(version: 2, kind: kind, key: nextKey(), revision: 0, stateFingerprint: 0, matchID: nil, payload: .none)
        for link in context.availableLinks(to: peer) {
            if context.sendEnvelope(env, to: peer, link: link, isCriticalHint: false) { return }
        }
    }

    // MARK: - 入站处理

    func handleInboundBytes(_ bytes: [UInt8], from: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64) {
        guard isAlive else { return }
        if from == 1 || isHost {
            lastHostRxNs = context.network.nowNs
            linkLossNotified = false
        }
        switch IndEnvelopeCodec.decode(bytes) {
        case .failure(let error):
            context.emitDecision("decodeRejected", envelope: nil, key: nil, kindLabel: "undecodable",
                                 from: from, link: linkKind, instanceID: linkInstanceID, reason: error.description)
        case .success(let env):
            guard env.key.roomID == context.roomID, env.key.senderID == from, from != memberID else {
                context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID, reason: "sourceOrRoomMismatch")
                return
            }
            if env.kind == .joinRequest {
                guard isHost else { return }
                handleJoinOrReconnect(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, isReconnect: false)
                return
            }
            if env.kind == .reconnectRequest {
                guard isHost else { return }
                handleJoinOrReconnect(env, from: from, linkKind: linkKind, instanceID: linkInstanceID, isReconnect: true)
                return
            }
            if env.kind == .joinAccept {
                guard !isHost else {
                    context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID, reason: "unexpectedJoinAcceptOnHost")
                    return
                }
                handleJoinConfirm(env, from: from, linkKind: linkKind, instanceID: linkInstanceID)
                return
            }

            if isHost {
                // 房主只接受成员的 heartbeat/ready/emergency；其他成员直发命令拒绝
                if env.kind != .heartbeat && env.kind != .emergency && env.kind != .ready {
                    context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID, reason: "forbiddenDirectionToHost")
                    return
                }
            } else if from != 1 {
                context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID, reason: "nonHostAuthorityFrame")
                return
            }

            if env.kind == .emergency {
                guard case .incident(let indKey, _) = env.payload,
                      let membershipObj = MatchRoomMembershipID(bytes: indHexToBytes(indKey.originMembershipID)) else {
                    context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID, reason: "invalidIncidentPayload")
                    return
                }
                context.trace.emit("estopMilestone", simTimeNs: context.network.nowNs, fields: [
                    "node": NSNumber(value: memberID), "stage": "received",
                    "incidentID": indKey.canonicalString, "deviceClockNs": NSNumber(value: context.localNowNs),
                ])
                let envelopeForEngine = MatchRoomEmergencyEnvelope(
                    envelopeRoomID: MatchRoomID(rawValue: env.key.roomID),
                    transportSenderID: MatchRoomMemberID(rawValue: from),
                    transportMembershipID: p4ProdMembership(fromHex: env.key.membershipID),
                    attachmentID: env.key.attachmentID,
                    linkKind: p4LinkKind(linkKind),
                    incident: MatchRoomEmergencyIncident(roomID: MatchRoomID(rawValue: indKey.roomID),
                                                         originMemberID: MatchRoomMemberID(rawValue: indKey.originMemberID),
                                                         originMembershipID: membershipObj,
                                                         incidentSequence: indKey.incidentSequence),
                    ordinaryMessageID: env.key.messageID,
                    ordinaryRevision: env.revision,
                    isReconnectReplay: false
                )
                let result = p4.receiveNetworkEmergency(envelopeForEngine)
                switch result {
                case .appliedNew:
                    context.emitDecision("emergencyNew", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID)
                case .duplicateIgnored:
                    context.emitDecision("emergencyDuplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID)
                case .rejected:
                    context.emitDecision("rejected", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID, reason: "engineRejected")
                }
                context.flushAsyncWork?()
                return
            }

            if env.kind != .heartbeat {
                let ordinaryKey = env.key.canonicalString
                if processedHandshakeKeys.contains("ord|" + ordinaryKey) {
                    context.emitDecision("duplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID)
                    return
                }
                processedHandshakeKeys.insert("ord|" + ordinaryKey)
            }
            // 普通状态信封（由测试夹具里的会话普通层分发到真实 P4 本机方法；不计入引擎新鲜度）
            if isHost, env.kind == .ready, case .readyBool(let want) = env.payload {
                let keyStr = env.key.canonicalString
                if processedHandshakeKeys.contains("ready|" + keyStr) {
                    context.emitDecision("duplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                         from: from, link: linkKind, instanceID: linkInstanceID)
                    return
                }
                processedHandshakeKeys.insert("ready|" + keyStr)
                if want && hostStations[from] != nil && !p4.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched {
                    hostReadySet.insert(from)
                } else if !want {
                    hostReadySet.remove(from)
                }
                context.emitDecision("applied", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID)
                broadcastOrdinaryState(kind: .ready)
                return
            }
            if !isHost, case .state(let st) = env.payload {
                applyOrdinaryStateFromHost(st, kind: env.kind, env: env, from: from, link: linkKind, instanceID: linkInstanceID)
            } else {
                context.emitDecision("applied", envelope: env, key: env.key, kindLabel: env.kind.label,
                                     from: from, link: linkKind, instanceID: linkInstanceID)
            }
        }
    }

    private func applyOrdinaryStateFromHost(_ st: IndStatePayload, kind: IndMessageKind, env: IndEnvelope, from: UInt32, link: IndLinkKind, instanceID: UInt64) {
        lastHostPhase = st.roomPhase
        lastMatchIDAuthority = st.matchID
        for assignment in st.assignments where assignment.memberID == memberID {
            p4.setAssignedStation(assignment.station.flatMap { AllianceStation(rawValue: UInt8($0)) })
        }
        if st.roomPhase == "lobby" {
            // 回大厅：P4 本地 consent 已由停机/站位清掉，保持未 Ready 直至操作员本机再按 Ready
        } else if st.roomPhase == "countdown" || st.roomPhase == "auto" || st.roomPhase == "transition" || st.roomPhase == "teleop" {
            if let mid = st.matchID, st.participants.contains(memberID) {
                let snap = p4.readOnlySafetySnapshot()
                if snap.localMatchState != "running" && snap.localMatchState != "armed" {
                    if p4.tryArmMatch(matchID: mid, attachmentID: currentAttachment) {
                        p4.markMatchRunning(matchID: mid)
                    }
                }
            }
        } else if st.roomPhase == "finished" {
            if let mid = st.matchID { p4.markMatchFinished(matchID: mid) }
        }
        if kind == .abort {
            p4.onHostAbortedMatch(matchID: st.matchID)
        }
        context.emitDecision("applied", envelope: env, key: env.key, kindLabel: env.kind.label,
                             from: from, link: link, instanceID: instanceID)
    }

    private func handleJoinOrReconnect(_ env: IndEnvelope, from: UInt32, linkKind: IndLinkKind, instanceID: UInt64, isReconnect: Bool) {
        let keyStr = env.key.canonicalString
        if processedHandshakeKeys.contains(keyStr) {
            context.emitDecision("duplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID, reason: "dupHandshake")
            for kind in [linkKind] { context.network.setAssociation(member: from, kind: kind, hostSide: true, memberSide: true) }
            sendJoinAccept(to: from, reconnect: isReconnect)
            return
        }
        processedHandshakeKeys.insert(keyStr)
        if isReconnect {
            for kind in IndLinkKind.allCases {
                if context.network.instance(member: from, kind: kind,
                                            instanceID: context.network.currentInstanceID(member: from, kind: kind))?.isPathUp == true {
                    context.network.setAssociation(member: from, kind: kind, hostSide: true, memberSide: true)
                }
            }
            context.emitDecision("reconnectAccepted", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID)
            sendJoinAccept(to: from, reconnect: true)
            _ = p4.onHostPeerReconnected(memberID: MatchRoomMemberID(rawValue: from), membershipID: p4ProdMembership(fromHex: env.key.membershipID))
            // #641：.asyncBackground 下补送急停由 transportQueue 异步执行；先排空串行发送队列再发普通状态，
            // 保证 joinAccept → 补送急停 → 普通状态同步的线上写出顺序（S-CATCHUP-ORDER），也避免并发改网络夹具。
            context.flushAsyncWork?()
            broadcastOrdinaryState(kind: .safetyState)
            context.flushAsyncWork?()
            return
        } else {
            context.network.setAssociation(member: from, kind: linkKind, hostSide: true, memberSide: true)
            p4.registerPeer(memberID: MatchRoomMemberID(rawValue: from), membershipID: p4ProdMembership(fromHex: env.key.membershipID), online: true)
            setBookMembership(member: from, hex: env.key.membershipID)
            context.emitDecision("joinRequestAccepted", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID)
        }
        sendJoinAccept(to: from, reconnect: false)
        broadcastOrdinaryState(kind: .station)
        context.flushAsyncWork?()
    }

    private func sendJoinAccept(to member: UInt32, reconnect: Bool) {
        let env = IndEnvelope(version: 2, kind: .joinAccept, key: nextKey(), revision: 0,
                              stateFingerprint: 0, matchID: nil, unicastOnly: true,
                              payload: .bytes([reconnect ? 1 : 0]))
        for link in context.availableLinks(to: member) {
            _ = context.sendEnvelope(env, to: member, link: link, isCriticalHint: true)
        }
    }

    private func handleJoinConfirm(_ env: IndEnvelope, from: UInt32, linkKind: IndLinkKind, instanceID: UInt64) {
        let keyStr = env.key.canonicalString
        if processedHandshakeKeys.contains("jc|" + keyStr) {
            context.emitDecision("duplicate", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID)
            return
        }
        processedHandshakeKeys.insert("jc|" + keyStr)
        hostMembershipHex = env.key.membershipID
        lastHostRxNs = context.network.nowNs
        linkLossNotified = false
        var isReconnectConfirm = false
        if case .bytes(let b) = env.payload, b.first == 1 { isReconnectConfirm = true }
        if isReconnectConfirm {
            currentAttachment &+= 1
            _ = p4.onMemberReconnected(newAttachmentID: currentAttachment)
            setBookMembership(member: 1, hex: env.key.membershipID)
            context.emitDecision("joinAccepted", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID)
        } else {
            currentAttachment = 1
            p4.activateMemberRoom(roomID: MatchRoomID(rawValue: context.roomID),
                                  memberID: MatchRoomMemberID(rawValue: memberID),
                                  membershipID: ownMembership,
                                  hostMembershipID: ownHostMembership(env),
                                  attachmentID: currentAttachment)
            setBookMembership(member: 1, hex: env.key.membershipID)
            context.emitDecision("joinAccepted", envelope: env, key: env.key, kindLabel: env.kind.label,
                                 from: from, link: linkKind, instanceID: instanceID)
        }
        context.flushAsyncWork?()
    }

    private func ownHostMembership(_ env: IndEnvelope) -> MatchRoomMembershipID {
        MatchRoomMembershipID(bytes: indHexToBytes(env.key.membershipID)) ?? ownMembership
    }

    private func p4LinkKind(_ kind: IndLinkKind) -> MatchRoomEmergencyLinkKind {
        switch kind {
        case .ethernet: return .ethernet
        case .wifi: return .wifi
        case .bluetooth: return .bluetooth
        }
    }

    // MARK: - 链路、定时与快照

    func handleLinkNotification(_ event: IndLinkNotification, linkPeer: UInt32) {
        guard isAlive else { return }
        switch event {
        case .down(let kind, let instanceID, let reason):
            let ownerMember = isHost ? linkPeer : memberID
            let currentInstance = context.network.currentInstanceID(member: ownerMember, kind: kind)
            guard instanceID == currentInstance else { return }
            if isHost {
                if context.availableLinks(to: ownerMember).isEmpty {
                    p4.markPeerOffline(MatchRoomMemberID(rawValue: ownerMember))
                    hostParticipants.remove(ownerMember)
                    hostReadySet.remove(ownerMember)
                    let anyOnline = context.allMemberIDs.filter { $0 != 1 }.contains { !context.availableLinks(to: $0).isEmpty }
                    let localMatchActive = p4.readOnlySafetySnapshot().localMatchState == "armed" || p4.readOnlySafetySnapshot().localMatchState == "running"
                    if !anyOnline && localMatchActive {
                        p4.onAllRoomLinksLost(reason: .allLinksLost)
                    }
                    broadcastOrdinaryState(kind: .safetyState)
                }
            } else if context.availableLinks(to: 1).isEmpty {
                p4.onAllRoomLinksLost(reason: reason == "hostGracefulClose" || reason == "hostSocketClosed" ? .roomClosed : .allLinksLost)
            }
        case .up, .associationChanged:
            break
        }
    }

    private var lastHostRxNs: UInt64 = 0
    private var linkLossNotified = false

    func poll() {
        guard isAlive else { return }
        // 模拟传输层（P2/P3 未合入）的链路心跳超时监控：超过注入的 peerTimeoutNs 未收到房主任何包则通知 P4 onAllRoomLinksLost
        if !isHost, lastHostRxNs > 0, p4.readOnlySafetySnapshot().sessionStage == "inRoom" {
            let nowNs = context.network.nowNs
            if !linkLossNotified, nowNs > lastHostRxNs, nowNs - lastHostRxNs > context.timings.peerTimeoutNs {
                linkLossNotified = true
                p4.onAllRoomLinksLost(reason: .heartbeatExpired)
            }
        }
        tickLocalEnableInPollOnly()
    }

    private func tickLocalEnableInPollOnly() {
        guard isAlive else { return }
        let snap = p4.readOnlySafetySnapshot()
        let activeMatch = snap.localMatchState == "running"
        if activeMatch && snap.canEnableLocalRobot && !context.safety.estopLatched {
            if !context.safety.enabled { context.safety.enable(reason: "localP4RunningGatePass") }
        } else if context.safety.enabled {
            context.safety.disable(reason: "localP4GateClosed")
        }
    }

    func snapshot() -> IndNodeSnapshot {
        let ro = p4.readOnlySafetySnapshot()
        let activeMatch: UInt32? = (ro.localMatchState == "armed" || ro.localMatchState == "running") ? ro.localMatchID : nil
        let localMatchText = ro.localMatchState
        let stageText: String
        switch ro.sessionStage {
        case "inRoom": stageText = "inRoom"
        case "reconnecting": stageText = "waitingReconnect"
        case "joining": stageText = "joining"
        default: stageText = isAlive ? "outside" : "crashed"
        }
        var linkDicts: [[String: Any]] = []
        if isHost {
            for m in context.allMemberIDs where m != 1 {
                for l in context.availableLinks(to: m) {
                    linkDicts.append(["peer": NSNumber(value: m), "kind": l.kind.rawValue, "instanceID": NSNumber(value: l.instanceID), "state": "available"])
                }
            }
        } else {
            for l in context.availableLinks(to: 1) {
                linkDicts.append(["peer": NSNumber(value: 1), "kind": l.kind.rawValue, "instanceID": NSNumber(value: l.instanceID), "state": "available"])
            }
        }
        let rr = sink.robotReport()
        let presenceHost: String = isHost ? "online" : ((ro.sessionStage == "inRoom" && ro.stopSemantics.roomLinkLossActive == false) ? "online" : "unknown")
        let isReadyVal = ro.readyConsent
        return IndNodeSnapshot(
            memberID: memberID,
            alive: isAlive,
            stage: isAlive ? stageText : "crashed",
            station: ro.assignedStation,
            isReady: isReadyVal,
            readyConsent: ro.readyConsent,
            revision: UInt64(ro.seenIncidentCount),
            fingerprint: UInt32(ro.seenIncidentCount),
            localMatchState: localMatchText,
            matchID: activeMatch,
            localAbortReason: localAbortReasonText ?? ro.stopSemantics.lastStopDetail,
            localEnabled: context.safety.enabled,
            robotConnection: rr.0 ? "connected" : (rr.1 == "unknown" ? "unknown" : "disconnected"),
            robotLinkKind: rr.1,
            estopLatched: context.safety.estopLatched,
            sutEstopLatched: ro.localEmergencyState == "latched",
            estopApplyTotal: context.safety.estopApplyTotal,
            abortCount: context.safety.abortCount,
            disableCount: context.safety.disableCount,
            attachmentID: currentAttachment,
            membershipID: context.membershipID,
            presenceHost: presenceHost,
            lastFreshHostLocalNs: nil,
            freshHeartbeatCount: 0,
            acceptedCount: ro.seenIncidentCount,
            duplicateCount: p4.duplicateIncidentCount,
            staleOrLateCount: 0,
            rejectedCount: p4.rejectedIncidentCount,
            conflictCount: 0,
            participantIDs: isHost ? hostParticipants.sorted().map { Int($0) } : (activeMatch != nil ? [Int(memberID)] : []),
            roomLinks: linkDicts
        )
    }


    private var membershipBook: [UInt32: String] = [:]
    private let membershipBookLock = NSLock()

    private func setBookMembership(member: UInt32, hex: String) {
        membershipBookLock.lock(); defer { membershipBookLock.unlock() }
        membershipBook[member] = hex
    }

    private func getBookMembership(member: UInt32) -> String? {
        membershipBookLock.lock(); defer { membershipBookLock.unlock() }
        return membershipBook[member]
    }

    func shutdownSimulation() {
        context.safety.disable(reason: "simulationShutdown")
        p4.destroyRoomSession()
        isAlive = false
    }
}

func runP4ProdReconnectCatchupOrderRegressionChecks() {
    let specs = IndP4ProductionCatalog.specs().filter { $0.id == "estop.isolation.priorIncidentCatchup" }
    check(specs.count == 1, "#641 回归夹具定位 priorIncidentCatchup 场景（匹配 \(specs.count) 个）")
    guard specs.count == 1 else { return }

    // 在 transportQueue 上给 .replayToMember 补送注入 0.2s 墙钟延迟，稳定复现高负载下普通状态抢跑
    let bundle = IndMatrixRunner.buildBundle(
        specs: specs, catalogID: IndP4ProductionCatalog.asyncCatalogID,
        target: [
            "kind": IndP4ProductionCatalog.targetKind,
            "adapter": "MatchRoomSafetyAdapter",
            "dispatchMode": "asyncBackground",
            "scope": "reconnect catch-up ordering under injected transportQueue replay delay",
        ],
        partial: true,
        baselineSHAOverride: p4ProductionSHAOverride(),
        factory: { context in
            P4SafetyNodeAdapter(context: context, dispatchMode: .asyncBackground, replayDelayForTest: 0.2)
        }
    )

    let catchup = bundle.assertions.filter { $0.result.ruleID == "S-CATCHUP-ORDER" }
    let failed = bundle.assertions.filter { $0.result.status != "passed" }
    for r in failed.prefix(4) {
        print("  [P4-CATCHUP-ORDER-REGRESS] \(r.result.ruleID) \(r.result.status): \(r.result.detail)")
    }
    check(catchup.count == 1 && failed.isEmpty && catchup.allSatisfy { $0.result.status == "passed" },
          "#641 transportQueue 补送延迟 0.2s 下 S-CATCHUP-ORDER 与全部在线规则通过（失败 \(failed.count)/\(bundle.assertions.count)，S-CATCHUP-ORDER=\(catchup.map { $0.result.status })）")

    let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("p4-catchup-order-reg-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    do {
        try IndEvidenceWriter.writeBundle(dir: dir, manifest: bundle.manifest, eventsData: bundle.eventsData,
                                          assertionsData: bundle.assertionsData, faultTimeline: bundle.faultTimeline,
                                          summary: bundle.summary, cleanup: bundle.cleanup)
    } catch {
        check(false, "#641 回归证据写盘成功（\(error)）")
        return
    }
    // partial=true 子集证据：verifier 按声明的子集重算并如实标 partial，不会给整包 .pass；核对重算断言本身与零损坏
    let report = IndEvidenceVerifier.verify(directory: dir)
    let offlineCatchup = report.recomputedAssertions.filter { $0.result.ruleID == "S-CATCHUP-ORDER" }
    check(offlineCatchup.count == 1 && offlineCatchup.allSatisfy { $0.result.status == "passed" }
          && report.failedCount == 0 && report.damagedProblems.isEmpty,
          "#641 回归证据离线重算 S-CATCHUP-ORDER 通过（recomputed=\(offlineCatchup.map { $0.result.status }), failed=\(report.failedCount), damaged=\(report.damagedProblems.prefix(3).map { "\($0.rule): \($0.detail)" })）")
}
