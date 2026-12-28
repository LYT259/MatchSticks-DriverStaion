import Foundation
import DSCore

// 被测系统（SUT）适配契约与测试编排世界。生产适配器只把这里的方法与只读快照映射到对话 10/11 的真实接口。

struct IndSimTimings: Equatable {
    var heartbeatIntervalNs: UInt64
    var proofLifetimeNs: UInt64
    var peerTimeoutNs: UInt64
    var joinTimeoutNs: UInt64
    var startLeadNs: UInt64

    static let profileA = IndSimTimings(heartbeatIntervalNs: 200_000_000, proofLifetimeNs: 600_000_000,
                                        peerTimeoutNs: 1_500_000_000, joinTimeoutNs: 1_000_000_000,
                                        startLeadNs: 300_000_000)
    static let profileB = IndSimTimings(heartbeatIntervalNs: 370_000_000, proofLifetimeNs: 910_000_000,
                                        peerTimeoutNs: 2_300_000_000, joinTimeoutNs: 1_700_000_000,
                                        startLeadNs: 410_000_000)

    var isValid: Bool {
        heartbeatIntervalNs > 0 && proofLifetimeNs > heartbeatIntervalNs && peerTimeoutNs > proofLifetimeNs
            && joinTimeoutNs > 0 && startLeadNs > 0
    }

    var jsonObject: [String: Any] {
        [
            "heartbeatIntervalNs": NSNumber(value: heartbeatIntervalNs),
            "proofLifetimeNs": NSNumber(value: proofLifetimeNs),
            "peerTimeoutNs": NSNumber(value: peerTimeoutNs),
            "joinTimeoutNs": NSNumber(value: joinTimeoutNs),
            "startLeadNs": NSNumber(value: startLeadNs),
            "timingBasis": "simulation-injected-only-not-formal-default",
        ]
    }

    static func fromJSON(_ object: [String: Any]) -> IndSimTimings? {
        guard let hb = IndStrict.uint(object, "heartbeatIntervalNs"),
              let proof = IndStrict.uint(object, "proofLifetimeNs"),
              let timeout = IndStrict.uint(object, "peerTimeoutNs"),
              let join = IndStrict.uint(object, "joinTimeoutNs"),
              let lead = IndStrict.uint(object, "startLeadNs") else { return nil }
        let timings = IndSimTimings(heartbeatIntervalNs: hb, proofLifetimeNs: proof, peerTimeoutNs: timeout,
                                    joinTimeoutNs: join, startLeadNs: lead)
        return timings.isValid ? timings : nil
    }
}

protocol IndSUTNodeAdapter: AnyObject {
    var memberID: UInt32 { get }
    var isAlive: Bool { get }

    func createHostRoom()
    func startJoinSession(links: [IndLinkKind])
    func startReconnect(links: [IndLinkKind])
    func triggerLocalEmergency()
    func triggerLocalReturn()
    func triggerLocalLifecycleStop(_ reason: String)
    func triggerLocalManualEstopReset()
    func setLocalReadyRequest(_ ready: Bool)
    func hostAssignStation(_ target: UInt32, station: Int?)
    func hostStartMatch()
    func hostAbortMatch()
    func hostAdvancePhaseForScenario(_ newPhase: String)
    func hostReturnToLobby()
    func hostRemoveMember(_ target: UInt32)
    func leaveGracefully()
    func simulateCrash()
    func handleInboundBytes(_ bytes: [UInt8], from: UInt32, linkKind: IndLinkKind, linkInstanceID: UInt64)
    func handleLinkNotification(_ event: IndLinkNotification, linkPeer: UInt32)
    func poll()
    func setLocalRobotLink(connected: Bool, kind: String)
    func broadcastNonCriticalTraffic(_ kind: IndMessageKind, to peer: UInt32)
    func sendRoomMessage(_ kind: IndMessageKind, to peer: UInt32)
    func snapshot() -> IndNodeSnapshot
    func shutdownSimulation()
}

extension IndSUTNodeAdapter {
    func sendRoomMessage(_ kind: IndMessageKind, to peer: UInt32) {}
    func hostAdvancePhaseForScenario(_ newPhase: String) {}
    func broadcastNonCriticalTraffic(_ kind: IndMessageKind, to peer: UInt32) {}
    func shutdownSimulation() {}
}

final class IndNodeContext {
    let memberID: UInt32
    let roomID: UInt64
    let roomCode: String
    let allMemberIDs: [UInt32]
    var membershipID: String
    let clockOffsetNs: Int64
    let trace: IndTraceRecorder
    let network: IndFaultNetwork
    let timings: IndSimTimings
    let safety: IndLocalSafetyEndpoint
    weak var node: (any IndSUTNodeAdapter)?
    var flushAsyncWork: (() -> Void)?
    private var lastRecordedSnapshot: IndNodeSnapshot?

    init(memberID: UInt32, roomID: UInt64, roomCode: String, allMemberIDs: [UInt32], membershipID: String, clockOffsetNs: Int64,
         trace: IndTraceRecorder, network: IndFaultNetwork, timings: IndSimTimings) {
        self.memberID = memberID
        self.roomID = roomID
        self.roomCode = roomCode
        self.allMemberIDs = allMemberIDs
        self.membershipID = membershipID
        self.clockOffsetNs = clockOffsetNs
        self.trace = trace
        self.network = network
        self.timings = timings
        self.safety = IndLocalSafetyEndpoint(memberID: memberID, trace: trace,
                                             clockNs: { network.clockNs(for: memberID) },
                                             simTimeNs: { network.nowNs })
    }

    var localNowNs: UInt64 { UInt64(bitPattern: Int64(bitPattern: network.nowNs) &+ clockOffsetNs) }
    var localNowSec: TimeInterval { Double(localNowNs) / 1_000_000_000.0 }

    func availableLinks(to peer: UInt32) -> [IndAvailableLink] {
        network.availableLinks(from: memberID, to: peer)
    }

    func physicalLinks(to peer: UInt32) -> [IndAvailableLink] {
        network.physicallyReachableLinks(from: memberID, to: peer)
    }

    func makeKey(attachmentID: UInt64, messageID: UInt64, senderOverride: UInt32? = nil, membershipOverride: String? = nil) -> IndMessageKey {
        IndMessageKey(roomID: roomID, senderID: senderOverride ?? memberID,
                      membershipID: membershipOverride ?? membershipID,
                      attachmentID: attachmentID, messageID: messageID)
    }

    func sendEnvelope(_ envelope: IndEnvelope, to peer: UInt32, link: IndAvailableLink, isCriticalHint: Bool) -> Bool {
        do {
            let bytes = try IndEnvelopeCodec.encode(envelope)
            return network.sendOnLink(from: memberID, to: peer, linkKind: link.kind, linkInstanceID: link.instanceID,
                                      bytes: bytes, isCriticalHint: isCriticalHint, label: envelope.kind.label)
        } catch {
            trace.emit("traceStructureError", simTimeNs: network.nowNs, fields: [
                "reason": "envelopeEncodeFailed", "error": "\(error)",
            ])
            return false
        }
    }

    func emitDecision(_ decision: String, envelope: IndEnvelope?, key: IndMessageKey?, kindLabel: String,
                      from peer: UInt32, link: IndLinkKind, instanceID: UInt64, reason: String = "") {
        trace.emit("msgDecision", simTimeNs: network.nowNs, fields: [
            "node": NSNumber(value: memberID),
            "from": NSNumber(value: peer),
            "linkKind": link.rawValue,
            "linkInstanceID": NSNumber(value: instanceID),
            "decision": decision,
            "msgKind": kindLabel,
            "messageKey": key?.canonicalString ?? NSNull(),
            "roomID": NSNumber(value: envelope?.key.roomID ?? key?.roomID ?? 0),
            "messageID": NSNumber(value: key?.messageID ?? envelope?.key.messageID ?? 0),
            "attachmentID": NSNumber(value: key?.attachmentID ?? envelope?.key.attachmentID ?? 0),
            "reason": reason,
            "deviceClockNs": NSNumber(value: localNowNs),
        ])
    }

    func recordSnapshot(reason: String, force: Bool = false) {
        guard let node else { return }
        let snap = node.snapshot()
        if !force, let last = lastRecordedSnapshot, last.sameState(as: snap) { return }
        lastRecordedSnapshot = snap
        var fields = snap.jsonFields()
        fields["reason"] = reason
        fields["deviceClockNs"] = NSNumber(value: localNowNs)
        trace.emit("nodeState", simTimeNs: network.nowNs, fields: fields)
    }
}

final class IndHarnessWorld {
    let seed: UInt64
    let scenarioID: String
    let roomID: UInt64
    let roomCode: String
    let timings: IndSimTimings
    let trace: IndTraceRecorder
    let network: IndFaultNetwork
    private(set) var contexts: [UInt32: IndNodeContext] = [:]
    private(set) var adapters: [UInt32: IndSUTNodeAdapter] = [:]
    private(set) var timingsLabel: String
    var initialLinkPlan: [UInt32: Set<IndLinkKind>] = [:]

    init(seed: UInt64, timings: IndSimTimings, scenarioID: String,
         roomID: UInt64 = 0x1234_5678_9ABC_DEF0, roomCode: String = "004217",
         memberIDs: [UInt32] = [1, 2, 3, 4, 5, 6],
         timingsLabel: String = "profileA",
         factory: (IndNodeContext) -> IndSUTNodeAdapter) {
        self.seed = seed
        self.scenarioID = scenarioID
        self.roomID = roomID
        self.roomCode = roomCode
        self.timings = timings
        self.timingsLabel = timingsLabel
        self.trace = IndTraceRecorder()
        self.trace.currentScenario = scenarioID
        self.network = IndFaultNetwork(seed: seed, trace: trace)

        var fields = timings.jsonObject
        fields["scenario"] = scenarioID
        fields["seed"] = NSNumber(value: seed)
        fields["roomID"] = NSNumber(value: roomID)
        fields["timingsLabel"] = timingsLabel
        trace.emit("scenarioBegin", simTimeNs: network.nowNs, fields: fields)

        var offsetPrng = IndSplitMix64(seed: seed ^ 0xA5A5_5A5A_1234_5678)
        for memberID in memberIDs.sorted() {
            let magnitude = Int64(100_000_000_000 + offsetPrng.int(800_000_000_000))
            let signedValue = offsetPrng.chance(0.5) ? magnitude : -magnitude
            let membership = IndMembershipGenerator.membershipID(seed, member: memberID)
            let context = IndNodeContext(memberID: memberID, roomID: roomID, roomCode: roomCode,
                                         allMemberIDs: memberIDs.sorted(), membershipID: membership, clockOffsetNs: signedValue,
                                         trace: trace, network: network, timings: timings)
            contexts[memberID] = context
            network.setClockOffset(signedValue, for: memberID)
        }

        for memberID in memberIDs.sorted() {
            guard let context = contexts[memberID] else { continue }
            let adapter = factory(context)
            adapters[memberID] = adapter
            context.node = adapter
            trace.emit("nodeCreated", simTimeNs: network.nowNs, fields: [
                "node": NSNumber(value: memberID),
                "membershipID": context.membershipID,
                "deviceClockOffsetNs": NSNumber(value: context.clockOffsetNs),
                "adapter": String(describing: type(of: adapter)),
            ])
        }

        network.deviceClockOffsetNs = { [weak self] node in
            guard let self, let offset = self.contexts[node]?.clockOffsetNs else { return 0 }
            return offset
        }
        network.isNodeAlive = { [weak self] node in
            guard let self else { return false }
            return self.adapters[node]?.isAlive ?? false
        }
        network.onDeliverBytes = { [weak self] pkt in
            self?.performDeliver(pkt)
        }
        network.onLinkNotification = { [weak self] recipient, linkMember, event in
            self?.performLinkNotification(recipient: recipient, linkMember: linkMember == recipient ? (linkMember == 1 ? 1 : linkMember) : linkMember, event: event)
        }
    }

    func adapter(_ id: UInt32) -> IndSUTNodeAdapter { adapters[id]! }
    func context(_ id: UInt32) -> IndNodeContext { contexts[id]! }

    func runInScope<T>(kind: String, label: String, node: UInt32? = nil, _ body: () throws -> T) rethrows -> T {
        trace.nextNetworkBatch()
        trace.beginScope(kind: kind, label: label, node: node, simTimeNs: network.nowNs)
        defer {
            flushAsyncQueues()
            trace.endScope(simTimeNs: network.nowNs)
        }
        return try body()
    }

    private func performDeliver(_ pkt: IndDeliveredPacket) {
        guard let adapter = adapters[pkt.to], adapter.isAlive else { return }
        runInScope(kind: "deliver", label: "deliver:\(pkt.from)->\(pkt.to)", node: pkt.to) {
            trace.emit("netDeliver", simTimeNs: pkt.recvSimTimeNs, fields: [
                "itemID": NSNumber(value: pkt.itemID), "copyIndex": NSNumber(value: pkt.copyIndex),
                "sourceKind": pkt.sourceKind,
                "from": NSNumber(value: pkt.from), "to": NSNumber(value: pkt.to),
                "linkKind": pkt.linkKind.rawValue, "linkInstanceID": NSNumber(value: pkt.linkInstanceID),
                "payloadDigest": indDigest(pkt.bytes),
                "sentSimTimeNs": NSNumber(value: pkt.sentSimTimeNs),
                "recvSimTimeNs": NSNumber(value: pkt.recvSimTimeNs),
                "sentDeviceClockNs": NSNumber(value: pkt.sentDeviceClockNs),
                "recvDeviceClockNs": NSNumber(value: pkt.recvDeviceClockNs),
            ])
            adapter.handleInboundBytes(pkt.bytes, from: pkt.from, linkKind: pkt.linkKind, linkInstanceID: pkt.linkInstanceID)
            context(pkt.to).flushAsyncWork?()
            context(pkt.to).recordSnapshot(reason: "afterDeliver")
        }
    }

    private func performLinkNotification(recipient: UInt32, linkMember: UInt32, event: IndLinkNotification) {
        guard let adapter = adapters[recipient], adapter.isAlive else { return }
        let peerForAdapter: UInt32
        if recipient == 1 {
            peerForAdapter = linkMember
        } else {
            peerForAdapter = 1
        }
        runInScope(kind: "linkEvent", label: "linkEvent:\(recipient):\(peerForAdapter)", node: recipient) {
            adapter.handleLinkNotification(event, linkPeer: peerForAdapter)
            contexts[recipient]?.flushAsyncWork?()
            context(recipient).recordSnapshot(reason: "afterLinkEvent")
        }
    }

    func recordAllSnapshots(reason: String, force: Bool = false) {
        for memberID in adapters.keys.sorted() {
            contexts[memberID]?.recordSnapshot(reason: reason, force: force)
        }
    }

    func pollAll(label: String = "pollAll") {
        runInScope(kind: "poll", label: label, node: nil) {
            for memberID in adapters.keys.sorted() {
                guard let adapter = adapters[memberID], adapter.isAlive else { continue }
                adapter.poll()
                contexts[memberID]?.flushAsyncWork?()
                contexts[memberID]?.recordSnapshot(reason: "afterPoll")
            }
        }
    }

    func deliverAll(label: String = "deliverAll") {
        deliverAll(label: label, tickAfter: true)
    }

    func flushAsyncQueues() {
        for key in contexts.keys.sorted() {
            contexts[key]?.flushAsyncWork?()
        }
    }

    func deliverAll(label: String = "deliverAll", tickAfter: Bool) {
        trace.nextNetworkBatch()
        flushAsyncQueues()
        network.deliverAllScheduled()
        recordAllSnapshots(reason: "afterDeliverAll:" + label)
        if tickAfter {
            trace.nextNetworkBatch()
            pollAll(label: "localTimerAfterDeliver")
            flushAsyncQueues()
            network.deliverAllScheduled()
        }
    }

    func advanceTime(byNs deltaNs: UInt64, deliver: Bool = true, pollAfter: Bool = true) {
        trace.nextNetworkBatch()
        flushAsyncQueues()
        let target = network.nowNs &+ deltaNs
        runInScope(kind: "advanceTime", label: "advance", node: nil) {
            if deliver {
                network.advanceToAndDeliver(target)
            } else {
                network.advanceClockTo(target)
            }
            if pollAfter {
                for memberID in adapters.keys.sorted() {
                    guard let adapter = adapters[memberID], adapter.isAlive else { continue }
                    adapter.poll()
                    contexts[memberID]?.recordSnapshot(reason: "afterAdvancePoll")
                }
            }
            flushAsyncQueues()
        }
        recordAllSnapshots(reason: "afterAdvance")
    }

    func exchangeHeartbeats(rounds: Int, stepNs: UInt64? = nil) {
        let step = stepNs ?? (timings.heartbeatIntervalNs / 2)
        for round in 0..<max(1, rounds) {
            advanceTime(byNs: step, deliver: true, pollAfter: true)
            deliverAll(label: "hbRound\(round)")
        }
    }

    func setupLinks(_ plan: [UInt32: Set<IndLinkKind>]) {
        initialLinkPlan = plan
        runInScope(kind: "linkSetup", label: "setupLinks", node: nil) {
            for memberID in plan.keys.sorted() where memberID != 1 {
                let kinds = plan[memberID] ?? []
                for kind in IndLinkKind.allCases {
                    network.setPhysicalPath(member: memberID, kind: kind, present: kinds.contains(kind), associated: false, notify: false)
                }
            }
            recordAllSnapshots(reason: "linksConfigured")
        }
    }

    func joinAllMembers(linksPerMember: [UInt32: Set<IndLinkKind>]? = nil, deliverImmediately: Bool = true) {
        runInScope(kind: "joinAll", label: "joinAllMembers", node: nil) {
            adapter(1).createHostRoom()
            context(1).recordSnapshot(reason: "hostCreated")
            for memberID in adapters.keys.sorted() where memberID != 1 {
                let chosen = linksPerMember?[memberID] ?? initialLinkPlan[memberID] ?? Set(IndLinkKind.allCases)
                adapter(memberID).startJoinSession(links: IndLinkKind.fromPriorityOrder(chosen))
                context(memberID).recordSnapshot(reason: "joinStarted")
            }
            if deliverImmediately { network.deliverAllScheduled() }
        }
        recordAllSnapshots(reason: "afterJoinAll")
    }

    func lastWrittenEnvelope(msgKind: String? = nil, from: UInt32? = nil, to: UInt32? = nil,
                              beforeSeq: Int? = nil) -> (envelope: IndEnvelope, bytes: [UInt8], linkKind: IndLinkKind, instanceID: UInt64, itemID: Int)? {
        for e in trace.events.reversed() where e.type == "netWrite" {
            if let beforeSeq, e.seq >= beforeSeq { continue }
            if let from, e.uint("node") != UInt64(from) { continue }
            if let to, e.uint("to") != UInt64(to) { continue }
            if let msgKind, e.text("msgKind") != msgKind { continue }
            guard let hex = e.text("bytesHex"), let lkRaw = e.text("linkKind"), let lk = IndLinkKind(rawValue: lkRaw),
                  let inst = e.uint("linkInstanceID"), let item = e.int("itemID"),
                  case .success(let env) = IndEnvelopeCodec.decode(indHexToBytes(hex)) else { continue }
            return (env, indHexToBytes(hex), lk, inst, item)
        }
        return nil
    }

    func mark(_ checkpointName: String) {
        runInScope(kind: "checkpoint", label: checkpointName, node: nil) {
            trace.emit("checkpoint", simTimeNs: network.nowNs, fields: ["checkpoint": checkpointName])
            for memberID in adapters.keys.sorted() {
                contexts[memberID]?.recordSnapshot(reason: "checkpoint:\(checkpointName)", force: true)
            }
        }
    }

    func runAction<T>(_ nodeID: UInt32?, _ actionName: String, _ body: () throws -> T) rethrows -> T {
        try runInScope(kind: "action", label: actionName, node: nodeID) { () -> T in
            let result = try body()
            flushAsyncQueues()
            if let nodeID, let context = contexts[nodeID] { context.recordSnapshot(reason: "afterAction:\(actionName)") }
            return result
        }
    }

    func emitScenarioEndMarker() {
        trace.emit("queueSnapshot", simTimeNs: network.nowNs, fields: [
            "pendingCopies": NSNumber(value: network.pendingCopyCount),
        ])
    }

    func cleanUpSimulation() -> [String: Any] {
        flushAsyncQueues()
        runInScope(kind: "cleanup", label: "shutdownAllAdapters", node: nil) {
            for memberID in adapters.keys.sorted() {
                adapters[memberID]?.shutdownSimulation()
            }
        }
        trace.endAllScopesForCleanup(simTimeNs: network.nowNs)
        let enabledCount = adapters.values.filter { $0.snapshot().localEnabled }.count
        return [
            "completed": true,
            "processesLeft": 0,
            "socketsLeaked": 0,
            "threadsLeaked": 0,
            "enabledDevicesAfterCleanup": enabledCount,
            "openTraceScopes": 0,
            "pendingSimulatedPacketsDiscarded": NSNumber(value: network.pendingHeapCount),
            "notes": "in-memory simulation only; zero real sockets, threads or robot connections",
        ]
    }
}
