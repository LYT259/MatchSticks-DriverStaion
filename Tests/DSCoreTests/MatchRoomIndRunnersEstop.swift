import Foundation
import DSCore

// 任务三（全场急停与安全）场景编排 + 统一场景分发入口。

enum IndScenarioRunners {
    static func run(spec: IndScenarioSpec, world: IndHarnessWorld) {
        if IndFaultScenarioRunners.run(key: spec.runnerKey, spec: spec, world: world) { return }
        if IndEstopScenarioRunners.run(key: spec.runnerKey, spec: spec, world: world) { return }
        world.trace.emit("traceStructureError", simTimeNs: world.network.nowNs, fields: [
            "reason": "unhandledRunnerKey:\(spec.runnerKey)",
        ])
    }
}

enum IndEstopScenarioRunners {
    static func run(key: String, spec: IndScenarioSpec, world: IndHarnessWorld) -> Bool {
        switch key {
        case "estopOrigin": estopOrigin(spec, world)
        case "estopSimultaneous": estopSimultaneous(spec, world)
        case "estopHighSeq": estopHighSeq(spec, world)
        case "estopLinkSwitch": estopLinkSwitch(spec, world)
        case "estopDuplicatesDisplay": estopDuplicatesDisplay(spec, world)
        case "estopManualReset": estopManualReset(spec, world)
        case "estopIsolation": estopIsolation(spec, world)
        case "estopBlockingSafety": estopBlockingSafety(spec, world)
        case "returnLifecycleBlocked": returnLifecycleBlocked(spec, world)
        case "noRemoteResetEnable": noRemoteResetEnable(spec, world)
        case "robotIndependence": robotIndependence(spec, world)
        case "stationReadyAuthority": stationReadyAuthority(spec, world)
        case "nonHostForgery": nonHostForgery(spec, world)
        default: return false
        }
        return true
    }

    private static func estopOrigin(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let origin = UInt32(spec.paramInt("origin") ?? 2)
        let mode = spec.paramStr("originMode") ?? "unassigned"
        let phase = spec.paramStr("phase") ?? "lobby"

        if phase == "lobby" {
            IndRunHelpers.prepareJoinedRoom(world)
            if mode == "normalReady" || mode == "host" {
                world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(1, station: 0) }
                if origin != 1 {
                    world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(origin, station: 1) }
                }
                world.deliverAll()
                IndRunHelpers.setAllRobotConnected(world)
                world.runAction(1, "requestReadyTrue") { world.adapter(1).setLocalReadyRequest(true) }
                if origin != 1 {
                    world.runAction(origin, "requestReadyTrue") { world.adapter(origin).setLocalReadyRequest(true) }
                }
                world.deliverAll()
                world.exchangeHeartbeats(rounds: 2)
            } else if mode == "notReady" {
                world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(origin, station: min(Int(origin) - 1, 5)) }
                world.deliverAll()
                world.runAction(origin, "setRobotLink") { world.adapter(origin).setLocalRobotLink(connected: true, kind: "ethernet") }
                world.deliverAll()
            }
        } else {
            // 比赛各阶段 / 结束后 / 结束后回大厅：为未分配或未 Ready 来源构造对应的非参赛成员身份
            let basePlan: [UInt32: Set<IndLinkKind>] = [2: Set(IndLinkKind.allCases), 3: Set(IndLinkKind.allCases),
                                                        4: Set(IndLinkKind.allCases), 5: Set(IndLinkKind.allCases),
                                                        6: Set(IndLinkKind.allCases)]
            IndRunHelpers.prepareJoinedRoom(world, plan: basePlan)
            for m in world.adapters.keys.sorted() {
                if mode == "unassigned" && m == origin { continue }
                world.runAction(1, "hostAssignStation") {
                    world.adapter(1).hostAssignStation(m, station: m == 1 ? 0 : min(Int(m) - 1, 5))
                }
                world.deliverAll()
            }
            IndRunHelpers.setAllRobotConnected(world)
            for m in world.adapters.keys.sorted() {
                if mode == "unassigned" && m == origin { continue }
                if mode == "notReady" && m == origin { continue }
                world.runAction(m, "requestReadyTrue") { world.adapter(m).setLocalReadyRequest(true) }
                world.deliverAll()
            }
            world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
            world.deliverAll()
            if phase == "lobbyAfterFinished" {
                world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("finished") }
                world.deliverAll()
                world.runAction(1, "hostReturnToLobby") { world.adapter(1).hostReturnToLobby() }
                world.deliverAll()
            } else if phase != "auto" {
                world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario(phase) }
                world.deliverAll()
            }
            world.exchangeHeartbeats(rounds: 2)
        }

        world.runAction(origin, "triggerLocalEmergency") {
            world.adapter(origin).triggerLocalEmergency()
        }
        world.deliverAll(label: "estopPropagationDeliver")
        world.mark("latched")
    }

    private static func estopSimultaneous(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        for origin in [UInt32(1), 2, 4, 5] {
            world.runAction(origin, "triggerLocalEmergency") {
                world.adapter(origin).triggerLocalEmergency()
            }
        }
        world.deliverAll(label: "simultaneousDeliver1")
        world.deliverAll(label: "simultaneousDeliver2")
        world.mark("latched")
    }

    private static func estopHighSeq(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let mode = spec.paramStr("mode") ?? "ordinaryFirst"
        if mode == "ordinaryFirst" {
            let origin = UInt32(spec.paramInt("origin") ?? 2)
            IndRunHelpers.prepareJoinedRoom(world)
            world.mark("beforeEstop")
            // 在急停前堆积 130 条普通消息键（其中一部分已投递、一部分还压在模拟网络队列里）
            world.runAction(1, "ordinaryBurstBefore") {
                for _ in 0..<80 { world.adapter(1).sendRoomMessage(.safetyState, to: origin) }
            }
            world.deliverAll(label: "ordinaryDeliveredBeforeEstop")
            world.runAction(1, "ordinaryBacklogBefore") {
                for _ in 0..<60 { world.adapter(1).sendRoomMessage(.safetyState, to: origin) }
            }
            // 成员 2 发起全场急停
            world.runAction(origin, "triggerLocalEmergency") { world.adapter(origin).triggerLocalEmergency() }
            // 急停发起后又有普通状态写入网络
            world.runAction(1, "ordinaryBurstAfterOrigin") {
                for _ in 0..<25 { world.adapter(1).sendRoomMessage(.safetyState, to: origin) }
            }
            // 先把急停包全部投递完（此时 85 条更早排队的普通包尚未投递！）
            world.network.deliverMatching { _, bytes in
                if case .success(let env) = IndEnvelopeCodec.decode(bytes) { return env.kind == .emergency }
                return false
            }
            world.recordAllSnapshots(reason: "afterEstopOvertookQueue")
            // 再把普通积压包与迟到普通状态全部送达
            world.deliverAll(label: "lateOrdinaryDeliver")
            world.runAction(1, "moreOrdinaryAfterEstop") {
                for _ in 0..<10 { world.adapter(1).sendRoomMessage(.safetyState, to: origin) }
            }
            world.deliverAll()
            world.mark("afterLateOrdinary")
        } else {
            // 急停 envelope 的 key 与普通窗口里已见过的普通 key 完全撞键且 revision 更低：独立急停域仍须生效
            IndRunHelpers.prepareJoinedRoom(world)
            world.deliverAll()
            guard let existing = world.lastWrittenEnvelope(msgKind: "station", from: 1, to: 2)
                    ?? world.lastWrittenEnvelope(msgKind: "safetyState", from: 1, to: 2) else { return }
            let originMembership = world.adapter(2).snapshot().membershipID
            let incident = IndIncidentKey(roomID: world.roomID, originMemberID: 2,
                                          originMembershipID: originMembership, incidentSequence: 77)
            let lowCollisionEnv = IndEnvelope(
                version: 2, kind: .emergency, key: existing.envelope.key,
                revision: 0, stateFingerprint: 0, matchID: nil,
                payload: .incident(incident, incidentRoomID: world.roomID)
            )
            world.runAction(nil, "injectKeyCollidingEmergency") {
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        IndRunHelpers.injectEncoded(world, envelope: lowCollisionEnv, to: m, from: 1, linkKind: kind)
                    }
                }
            }
            world.deliverAll()
            world.mark("latched")
        }
    }

    private static func estopLinkSwitch(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(nil, "fault:linkSwitchFaults") {
            for kind in [IndLinkKind.ethernet, .wifi] {
                world.network.setDirectionalFault(member: 2, kind: kind, hostToMemberDrop: false, memberToHostDrop: true)
                world.network.setDirectionalFault(member: 6, kind: kind, hostToMemberDrop: true, memberToHostDrop: false)
            }
        }
        world.runAction(2, "triggerLocalEmergency") { world.adapter(2).triggerLocalEmergency() }
        world.deliverAll(label: "switchPropagationDeliver")
        world.deliverAll(label: "switchPropagationDeliver2")
        world.mark("latched")
    }

    private static func estopDuplicatesDisplay(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.runAction(2, "triggerLocalEmergency") { world.adapter(2).triggerLocalEmergency() }
        world.deliverAll()
        var relayEnvelopes: [(bytes: [UInt8], sender: UInt32)] = []
        var seen: Set<String> = []
        for e in world.trace.events where e.type == "netWrite" && e.text("msgKind") == "emergency" {
            if let hex = e.text("bytesHex"), !seen.contains(hex), let to = e.uint("to") {
                seen.insert(hex)
                relayEnvelopes.append((indHexToBytes(hex), 1))
                _ = to
            }
        }
        guard let baseStatePair = IndRunHelpers.lastStatePayload(world, from: 1, to: 3) else { return }
        var displayState = baseStatePair.state
        let baseRev = displayState.revision
        displayState.emergencyDisplay = 0 // 对端自报“未锁存”展示数据，绝不可清除本机锁存
        displayState.readyMembers = []
        displayState.roomPhase = "lobby"
        displayState.matchID = nil

        world.runAction(nil, "duplicateAndDisplayFlood") {
            for (bytes, sender) in relayEnvelopes {
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        _ = world.network.injectBytes(to: m, from: sender, linkKind: kind,
                                                      linkInstanceID: world.network.currentInstanceID(member: m, kind: kind),
                                                      bytes: bytes, delayNs: 0, label: "dupEmergency")
                    }
                }
            }
            for offset in 1...6 {
                var st = displayState
                st.revision = baseRev &+ UInt64(offset * 3)
                st.fingerprint = baseStatePair.state.fingerprint &+ UInt32(offset * 97)
                let env = IndEnvelope(version: 2, kind: .safetyState,
                                      key: IndMessageKey(roomID: world.roomID, senderID: 1,
                                                         membershipID: baseStatePair.env.key.membershipID,
                                                         attachmentID: baseStatePair.env.key.attachmentID,
                                                         messageID: baseStatePair.env.key.messageID &+ UInt64(50_000 + offset)),
                                      revision: st.revision, stateFingerprint: st.fingerprint, matchID: nil,
                                      payload: .state(st))
                for m in [UInt32(2), 3, 4, 5, 6] {
                    IndRunHelpers.injectEncoded(world, envelope: env, to: m, from: 1, linkKind: .wifi)
                }
            }
        }
        world.deliverAll()
        world.mark("latched")
    }

    private static func estopManualReset(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.runAction(2, "triggerLocalEmergency") { world.adapter(2).triggerLocalEmergency() }
        world.deliverAll()
        var hostRelayBytes: [[UInt8]] = []
        var seen: Set<String> = []
        for e in world.trace.events where e.type == "netWrite" && e.text("msgKind") == "emergency" && e.uint("node") == 1 {
            if let hex = e.text("bytesHex"), !seen.contains(hex) {
                seen.insert(hex)
                hostRelayBytes.append(indHexToBytes(hex))
            }
            if hostRelayBytes.count >= 4 { break }
        }

        for m in [UInt32(2), 3] {
            world.runAction(m, "localManualEstopReset") { world.adapter(m).triggerLocalManualEstopReset() }
        }
        world.mark("afterReset")

        world.runAction(nil, "injectOldIncidentDuplicates") {
            for m in [UInt32(2), 3] {
                for bytes in hostRelayBytes {
                    for kind in [IndLinkKind.wifi, .bluetooth] {
                        _ = world.network.injectBytes(to: m, from: 1, linkKind: kind,
                                                      linkInstanceID: world.network.currentInstanceID(member: m, kind: kind),
                                                      bytes: bytes, delayNs: 0, label: "oldEstopDupAfterReset")
                    }
                }
            }
            world.network.deliverAllScheduled()
        }
        world.recordAllSnapshots(reason: "afterOldDup")
        world.mark("afterOldDup")

        // 同一来源发起新 incidentSequence 的新有效急停（也重测序号递增域）
        world.runAction(2, "triggerLocalEmergency") { world.adapter(2).triggerLocalEmergency() }
        world.deliverAll()
        world.mark("afterNew")
    }

    private static func estopIsolation(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let mode = spec.paramStr("mode") ?? "priorIncidentCatchup"
        IndRunHelpers.prepareJoinedRoom(world)

        switch mode {
        case "priorIncidentCatchup":
            isolateMember(6, world, notify: false)
            world.runAction(3, "triggerLocalEmergency") { world.adapter(3).triggerLocalEmergency() }
            world.deliverAll()
            world.mark("duringIsolation")
            reconnectMember6OverBluetooth(world)
            world.mark("afterSync")

        case "localTriggerSync":
            isolateMember(6, world, notify: false)
            world.runAction(6, "triggerLocalEmergency") { world.adapter(6).triggerLocalEmergency() }
            world.network.deliverAllScheduled()
            world.recordAllSnapshots(reason: "isolatedLocalTriggerDone")
            world.mark("duringIsolation")
            reconnectMember6OverBluetooth(world)
            world.mark("afterSync")

        default:
            isolateMember(6, world, notify: false)
            world.runAction(6, "triggerLocalEmergency") { world.adapter(6).triggerLocalEmergency() }
            world.network.deliverAllScheduled()
            world.runAction(6, "localManualEstopReset") { world.adapter(6).triggerLocalManualEstopReset() }
            world.recordAllSnapshots(reason: "isolatedAfterManualReset")
            world.mark("isolatedAfterReset")
            reconnectMember6OverBluetooth(world)
            world.mark("afterSync")
        }
    }

    private static func isolateMember(_ member: UInt32, _ world: IndHarnessWorld, notify: Bool) {
        world.runAction(member, "fault:totalIsolation") {
            if notify {
                for kind in IndLinkKind.allCases {
                    world.network.disconnectPhysical(member: member, kind: kind, notify: true, reason: "totalPartition")
                }
            } else {
                for kind in IndLinkKind.allCases {
                    world.network.setBlackhole(member: member, kind: kind, enabled: true)
                }
            }
        }
    }

    private static func reconnectMember6OverBluetooth(_ world: IndHarnessWorld) {
        world.runAction(6, "restoreConnectivity") {
            for kind in IndLinkKind.allCases {
                world.network.setBlackhole(member: 6, kind: kind, enabled: false)
            }
        }
        world.runAction(6, "startReconnect") { world.adapter(6).startReconnect(links: [.bluetooth]) }
        world.deliverAll(label: "reconnectDeliver1")
        world.deliverAll(label: "reconnectDeliver2")
        world.advanceTime(byNs: world.timings.heartbeatIntervalNs / 2, deliver: true, pollAfter: false)
        world.deliverAll(label: "reconnectDeliverAfterAdvance")
    }

    private static func estopBlockingSafety(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let mode = spec.paramStr("mode") ?? "originBlocked"
        let origin = UInt32(spec.paramInt("origin") ?? 2)
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")

        world.network.onBlockedWriteProbe = { [weak world] from, _, _, _ in
            guard let world else { return }
            let snap = world.adapter(from).snapshot()
            world.trace.emit("blockProbe", simTimeNs: world.network.nowNs, fields: [
                "writer": NSNumber(value: from),
                "latched": snap.estopLatched,
                "enabled": snap.localEnabled,
                "aborted": snap.localMatchState == "aborted" && snap.matchID == nil,
            ])
        }

        if mode == "originBlocked" {
            world.runAction(origin, "setWriteBlockProbe") {
                for kind in IndLinkKind.allCases {
                    world.network.setWriteBlock(member: origin, kind: kind, mode: .probeWhileBlocked)
                }
            }
            world.runAction(origin, "triggerLocalEmergency") { world.adapter(origin).triggerLocalEmergency() }
            world.runAction(origin, "clearWriteBlockProbe") {
                world.network.onBlockedWriteProbe = nil
                for kind in IndLinkKind.allCases {
                    world.network.setWriteBlock(member: origin, kind: kind, mode: .none)
                }
            }
            world.deliverAll()
        } else {
            world.runAction(nil, "setAllWriteBlockProbe") {
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        world.network.setWriteBlock(member: m, kind: kind, mode: .probeWhileBlocked)
                    }
                }
            }
            world.runAction(origin, "triggerLocalEmergency") { world.adapter(origin).triggerLocalEmergency() }
            world.deliverAll(label: "blockedRelayDelivery")
            world.deliverAll(label: "blockedRelayDelivery2")
            world.runAction(nil, "clearAllWriteBlockProbe") {
                world.network.onBlockedWriteProbe = nil
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        world.network.setWriteBlock(member: m, kind: kind, mode: .none)
                    }
                }
            }
            world.deliverAll()
        }
        world.mark("latched")
    }

    private static func returnLifecycleBlocked(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(nil, "fault:allWritesStallFail") {
            for m in [UInt32(2), 3, 4, 5, 6] {
                for kind in IndLinkKind.allCases {
                    world.network.setWriteBlock(member: m, kind: kind, mode: .failAfterStall, stallNs: 500_000_000)
                }
            }
        }
        world.runAction(2, "triggerLocalReturn") { world.adapter(2).triggerLocalReturn() }
        world.runAction(3, "triggerLocalLifecycleStop") { world.adapter(3).triggerLocalLifecycleStop("lifecycleSystemSleep") }
        world.mark("afterStops")
    }

    private static func noRemoteResetEnable(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.runAction(2, "triggerLocalEmergency") { world.adapter(2).triggerLocalEmergency() }
        world.deliverAll()
        guard let template = world.lastWrittenEnvelope(msgKind: "emergency", from: 1) else { return }
        let baseRev = world.adapter(2).snapshot().revision

        world.runAction(nil, "forgedRemoteResetAndKind") {
            for rawKind in [UInt8(0), UInt8(16), UInt8(250)] {
                guard var bytes = try? IndEnvelopeCodec.encode(template.envelope) else { continue }
                bytes[5] = rawKind
                let crc = CRC32C.checksum(Array(bytes[0..<(bytes.count - 4)]))
                bytes[bytes.count - 4] = UInt8((crc >> 24) & 0xFF)
                bytes[bytes.count - 3] = UInt8((crc >> 16) & 0xFF)
                bytes[bytes.count - 2] = UInt8((crc >> 8) & 0xFF)
                bytes[bytes.count - 1] = UInt8(crc & 0xFF)
                _ = world.network.injectBytes(to: 3, from: 1, linkKind: .bluetooth,
                                              linkInstanceID: world.network.currentInstanceID(member: 3, kind: .bluetooth),
                                              bytes: bytes, delayNs: 0, label: "unknownKindResetAttempt")
            }
            // 非房主成员直接伪造清除/使能意图的普通包
            for victim in [UInt32(2), 3] {
                let forged = IndEnvelope(version: 2, kind: .ready,
                                         key: IndMessageKey(roomID: world.roomID, senderID: 5,
                                                            membershipID: world.adapter(5).snapshot().membershipID,
                                                            attachmentID: world.adapter(5).snapshot().attachmentID,
                                                            messageID: UInt64(800_000 + Int(victim))),
                                         revision: baseRev &+ 100, stateFingerprint: template.envelope.stateFingerprint,
                                         matchID: nil, payload: .readyBool(true))
                IndRunHelpers.injectEncoded(world, envelope: forged, to: victim, from: 5, linkKind: .ethernet)
            }
        }
        world.deliverAll()
        world.mark("stillLatched")

        for m in [UInt32(2), 3] {
            world.runAction(m, "localManualEstopReset") { world.adapter(m).triggerLocalManualEstopReset() }
        }
        world.mark("afterManualReset")

        // 本机复位后，远端伪造高 revision 快照（声称本机 Ready / 新局 participants）仍不得使能或复活本局
        world.runAction(nil, "forgedEnableAfterReset") {
            if var (baseEnv, st) = IndRunHelpers.lastStatePayload(world, from: 1, to: 2) {
                var forgedState = st
                forgedState.revision = baseRev &+ 900
                forgedState.fingerprint = CRC32C.checksum(Array("forged-ready-\(baseRev)".utf8))
                forgedState.readyMembers = []
                forgedState.participants = [1, 2, 3]
                forgedState.matchID = 99
                forgedState.roomPhase = "auto"
                forgedState.emergencyDisplay = 0
                var env = IndEnvelope(version: 2, kind: .matchStart,
                                      key: IndMessageKey(roomID: world.roomID, senderID: 1,
                                                         membershipID: baseEnv.key.membershipID,
                                                         attachmentID: baseEnv.key.attachmentID,
                                                         messageID: baseEnv.key.messageID &+ 900_000),
                                      revision: forgedState.revision, stateFingerprint: forgedState.fingerprint,
                                      matchID: 99, payload: .state(forgedState))
                for victim in [UInt32(2), 3] {
                    IndRunHelpers.injectEncoded(world, envelope: env, to: victim, from: 1, linkKind: .bluetooth)
                }
                env.revision = baseRev
                _ = baseEnv
            }
        }
        world.deliverAll()
        world.mark("afterForgedEnable")
    }

    private static func robotIndependence(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        var plan: [UInt32: Set<IndLinkKind>] = [2: [.bluetooth]]
        for m in [UInt32(3), 4, 5, 6] { plan[m] = Set(IndLinkKind.allCases) }
        IndRunHelpers.prepareJoinedRoom(world, plan: plan)
        world.runAction(2, "setRobotLink") { world.adapter(2).setLocalRobotLink(connected: false, kind: "wifi") }
        world.deliverAll()
        world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(1, station: 0) }
        world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(2, station: 2) }
        world.deliverAll()
        // 机器人未连接时 Ready 必须被本机门拒绝（即使房间 bluetooth 链路在线）
        world.runAction(2, "requestReadyTrue") { world.adapter(2).setLocalReadyRequest(true) }
        world.deliverAll()
        // 机器人改经以太网连接（房间仍走 bluetooth）：机器人 linkKind 与房间 linkKind 各自独立
        world.runAction(2, "setRobotLink") { world.adapter(2).setLocalRobotLink(connected: true, kind: "ethernet") }
        world.deliverAll()
        world.runAction(2, "requestReadyTrue") { world.adapter(2).setLocalReadyRequest(true) }
        world.runAction(1, "setRobotLink") { world.adapter(1).setLocalRobotLink(connected: true, kind: "wifi") }
        world.deliverAll()
        world.runAction(1, "requestReadyTrue") { world.adapter(1).setLocalReadyRequest(true) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll()
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
        world.deliverAll()
        // 机器人掉线：本机立即失能中止，但房间 bluetooth 链路保持在线，也不伪造急停
        world.runAction(2, "setRobotLink") { world.adapter(2).setLocalRobotLink(connected: false, kind: "wifi") }
        world.deliverAll()
        world.mark("afterRobotDrop")
    }

    private static func stationReadyAuthority(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.mark("initial")
        world.runAction(2, "requestReadyTrue") { world.adapter(2).setLocalReadyRequest(true) }
        world.deliverAll()
        world.mark("unassignedReadyAttempt")

        world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(2, station: 1) }
        world.deliverAll()
        world.mark("assigned")

        world.runAction(2, "setRobotLink") { world.adapter(2).setLocalRobotLink(connected: true, kind: "ethernet") }
        world.deliverAll()
        world.runAction(2, "requestReadyTrue") { world.adapter(2).setLocalReadyRequest(true) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 1)
        world.mark("readyConfirmed")

        world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(2, station: 4) }
        world.deliverAll()
        world.mark("stationMoved")

        world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(2, station: nil) }
        world.deliverAll()
        world.mark("unassignedAgain")

        // 房主自身未分配且未 Ready：开赛必须拒绝
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll()
        world.mark("hostBadStart")
    }

    private static func nonHostForgery(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.mark("beforeForgery")
        let member2Snap = world.adapter(2).snapshot()
        let statePair = IndRunHelpers.lastStatePayload(world, from: 1, to: 3)
        var forgedState = statePair?.state ?? IndStatePayload(revision: 999, fingerprint: 12345, matchID: 88,
                                                              roomPhase: "auto", assignments: [], readyMembers: [3], participants: [3])
        forgedState.assignments = [IndStationAssignment(memberID: 3, station: 0)]
        forgedState.readyMembers = [3]
        forgedState.revision = member2Snap.revision &+ 500
        forgedState.fingerprint = CRC32C.checksum(Array("forged-nonhost".utf8))

        world.runAction(nil, "injectNonHostForgedAuthorityFrames") {
            let kinds: [IndMessageKind] = [.station, .matchStart, .abort, .countdown, .phase]
            for (i, kind) in kinds.enumerated() {
                let env = IndEnvelope(version: 2, kind: kind,
                                      key: IndMessageKey(roomID: world.roomID, senderID: 2,
                                                         membershipID: member2Snap.membershipID,
                                                         attachmentID: member2Snap.attachmentID,
                                                         messageID: member2Snap.attachmentID &+ UInt64(900_000 + i)),
                                      revision: forgedState.revision, stateFingerprint: forgedState.fingerprint,
                                      matchID: forgedState.matchID, payload: .state(forgedState))
                IndRunHelpers.injectEncoded(world, envelope: env, to: 3, from: 2, linkKind: .ethernet)
            }
            // 成员发给房主的越权事件帧（房主不应把成员 .abort 当成权威中止执行）
            for (i, kind) in [IndMessageKind.abort, .station, .countdown].enumerated() {
                let env = IndEnvelope(version: 2, kind: kind,
                                      key: IndMessageKey(roomID: world.roomID, senderID: 2,
                                                         membershipID: member2Snap.membershipID,
                                                         attachmentID: member2Snap.attachmentID,
                                                         messageID: member2Snap.attachmentID &+ UInt64(950_000 + i)),
                                      revision: forgedState.revision, stateFingerprint: forgedState.fingerprint,
                                      matchID: nil, payload: .state(forgedState))
                IndRunHelpers.injectEncoded(world, envelope: env, to: 1, from: 2, linkKind: .wifi)
            }
        }
        world.deliverAll()
        world.mark("afterForgery")
    }
}
