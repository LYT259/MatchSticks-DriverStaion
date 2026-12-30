import Foundation
import DSCore

// 任务一（链路组合）与任务二（14 类故障）的场景驱动编排。只调用 IndSUTNodeAdapter 与故障注入网络接口。

enum IndFaultScenarioRunners {
    static func run(key: String, spec: IndScenarioSpec, world: IndHarnessWorld) -> Bool {
        switch key {
        case "linkCombo": linkCombo(spec, world)
        case "unassociatedLinks": unassociatedLinks(spec, world)
        case "singleLinkLoss": singleLinkLoss(spec, world)
        case "twoLinkLoss": twoLinkLoss(spec, world)
        case "memberAllLinksLoss": memberAllLinksLoss(spec, world)
        case "allMembersLinkLoss": allMembersLinkLoss(spec, world)
        case "silentBlackholeTimeout": silentBlackholeTimeout(spec, world)
        case "oneWayFull": oneWayFull(spec, world)
        case "oneWayPartial": oneWayPartial(spec, world)
        case "flappingLink": flappingLink(spec, world)
        case "impairmentMix": impairmentMix(spec, world)
        case "reorderStaleState": reorderStaleState(spec, world)
        case "lossStorm": lossStorm(spec, world)
        case "triplicateFanout": triplicateFanout(spec, world)
        case "duplicateStartAfterAbort": duplicateStartAfterAbort(spec, world)
        case "windowEvictedReplay": windowEvictedReplay(spec, world)
        case "sameKeyConflict": sameKeyConflict(spec, world)
        case "oldAttachmentLate": oldAttachmentLate(spec, world)
        case "linkInstanceLate": linkInstanceLate(spec, world)
        case "staleHeartbeatProof": staleHeartbeatProof(spec, world)
        case "hostExit": hostExit(spec, world)
        case "slowMemberBacklog": slowMemberBacklog(spec, world)
        case "reconnectSameMatch": reconnectSameMatch(spec, world)
        case "reconnectNewerMatch": reconnectNewerMatch(spec, world)
        case "reconnectWrongMembership": reconnectWrongMembership(spec, world)
        case "delayedOldReady": delayedOldReady(spec, world)
        case "prematureNewAttachment": prematureNewAttachment(spec, world)
        case "versionFrames": versionFrames(spec, world)
        default: return false
        }
        return true
    }

    private static func linkCombo(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let plan = IndRunHelpers.linkPlan(spec)
        IndRunHelpers.prepareJoinedRoom(world, plan: plan)
        world.mark("initial")

        world.runAction(1, "probeCritical") {
            for m in 2...6 { world.adapter(1).sendRoomMessage(.heartbeat, to: UInt32(m)) }
        }
        world.runAction(1, "probeNonCritical") {
            for m in 2...6 {
                world.adapter(1).broadcastNonCriticalTraffic(.log, to: UInt32(m))
                world.adapter(1).broadcastNonCriticalTraffic(.diagnostic, to: UInt32(m))
            }
        }
        world.deliverAll(label: "probesDeliver")
        IndRunHelpers.assignAllStations(world)
        IndRunHelpers.setAllRobotConnected(world)
        IndRunHelpers.readyAll(world)
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll(label: "linkComboStartDeliver")
        world.exchangeHeartbeats(rounds: 1)
        world.mark("started")
    }

    private static func unassociatedLinks(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let full: [UInt32: Set<IndLinkKind>] = [2: Set(IndLinkKind.allCases), 3: Set(IndLinkKind.allCases),
                                                4: Set(IndLinkKind.allCases), 5: Set(IndLinkKind.allCases),
                                                6: Set(IndLinkKind.allCases)]
        world.setupLinks(full)
        world.network.setInterfaceFacts(member: 3, kind: .wifi, reachesHost: false)
        world.runInScope(kind: "joinAll", label: "customJoin", node: nil) {
            world.adapter(1).createHostRoom()
            world.context(1).recordSnapshot(reason: "hostCreated")
            world.runAction(2, "startJoinSession") { world.adapter(2).startJoinSession(links: [.ethernet]) }
            world.runAction(3, "startJoinSession") { world.adapter(3).startJoinSession(links: [.ethernet, .wifi, .bluetooth]) }
            for m in [UInt32(4), 5, 6] {
                let chosen: Set<IndLinkKind> = m == 4 ? [.bluetooth] : (m == 5 ? [.wifi, .bluetooth] : Set(IndLinkKind.allCases))
                world.runAction(m, "startJoinSession") { world.adapter(m).startJoinSession(links: Array(chosen)) }
            }
            world.network.deliverAllScheduled()
        }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 3)
        world.runAction(1, "probeCritical") {
            for m in 2...6 { world.adapter(1).sendRoomMessage(.heartbeat, to: UInt32(m)) }
        }
        world.runAction(1, "probeNonCritical") {
            for m in 2...6 {
                world.adapter(1).broadcastNonCriticalTraffic(.log, to: UInt32(m))
                world.adapter(1).broadcastNonCriticalTraffic(.diagnostic, to: UInt32(m))
            }
        }
        world.deliverAll()
        world.mark("initial")
    }

    private static func singleLinkLoss(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        guard let kindRaw = spec.paramStr("droppedKind"), let kind = IndLinkKind(rawValue: kindRaw) else { return }
        let member = UInt32(spec.paramInt("member") ?? 2)
        world.runAction(member, "dropLink") {
            world.network.disconnectPhysical(member: member, kind: kind, notify: true, reason: "singleLinkFault")
        }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 3)
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 1)
        world.mark("afterFault")
    }

    private static func twoLinkLoss(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        let dropped = spec.paramStrings("droppedKinds").compactMap { IndLinkKind(rawValue: $0) }
        let member = UInt32(spec.paramInt("member") ?? 2)
        world.runAction(member, "dropTwoLinks") {
            for kind in dropped { world.network.disconnectPhysical(member: member, kind: kind, notify: true, reason: "twoLinkFault") }
        }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 3)
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
        world.deliverAll()
        world.mark("afterTwoLoss")

        let survivorKinds = IndLinkKind.allCases.map(\.rawValue).filter { !spec.paramStrings("droppedKinds").contains($0) }
        for raw in survivorKinds {
            if let kind = IndLinkKind(rawValue: raw) {
                world.runAction(member, "dropRemainingLink") {
                    world.network.disconnectPhysical(member: member, kind: kind, notify: true, reason: "lastLinkFault")
                }
            }
        }
        world.deliverAll()
        world.mark("afterThirdLoss")
    }

    private static func memberAllLinksLoss(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        let victim = UInt32(spec.paramInt("victim") ?? 2)
        world.runAction(victim, "dropAllLinks") {
            for kind in IndLinkKind.allCases {
                world.network.disconnectPhysical(member: victim, kind: kind, notify: true, reason: "allLinksFault")
            }
        }
        world.deliverAll()
        world.mark("afterLoss")
    }

    private static func allMembersLinkLoss(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(nil, "dropAllMemberLinks") {
            for m in [UInt32(2), 3, 4, 5, 6] {
                for kind in IndLinkKind.allCases {
                    world.network.disconnectPhysical(member: m, kind: kind, notify: true, reason: "massLinkLoss")
                }
            }
        }
        world.deliverAll()
        world.mark("afterAllLost")
    }

    private static func silentBlackholeTimeout(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "fault:silentBlackhole") {
            for kind in IndLinkKind.allCases { world.network.setBlackhole(member: 2, kind: kind, enabled: true) }
        }
        let t = spec.timings
        let beforeDelta = t.peerTimeoutNs - t.heartbeatIntervalNs
        world.advanceTime(byNs: beforeDelta / 2, deliver: true, pollAfter: true)
        world.advanceTime(byNs: beforeDelta / 2, deliver: true, pollAfter: true)
        world.deliverAll()
        world.mark("beforeTimeout")

        world.advanceTime(byNs: t.heartbeatIntervalNs * 2, deliver: true, pollAfter: true)
        world.pollAll(label: "pollPastTimeout")
        world.deliverAll()
        world.mark("afterTimeout")
    }

    private static func oneWayFull(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "fault:oneWayAllLinks") {
            for kind in IndLinkKind.allCases {
                world.network.setDirectionalFault(member: 2, kind: kind, hostToMemberDrop: false, memberToHostDrop: true)
            }
        }
        let t = spec.timings
        for _ in 0..<4 {
            world.advanceTime(byNs: (t.peerTimeoutNs + t.heartbeatIntervalNs) / 3, deliver: true, pollAfter: true)
        }
        world.deliverAll()
        world.mark("afterOneWayTimeout")
    }

    private static func oneWayPartial(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "fault:oneWayEthernet") {
            world.network.setDirectionalFault(member: 2, kind: .ethernet, hostToMemberDrop: false, memberToHostDrop: true)
        }
        world.exchangeHeartbeats(rounds: 4)
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
        world.deliverAll()
        world.mark("afterOneWay")
    }

    private static func flappingLink(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        let flapKinds = spec.paramStrings("flapKinds").compactMap { IndLinkKind(rawValue: $0) }
        let t = spec.timings
        for cycle in 0..<8 {
            for kind in flapKinds {
                world.runAction(2, "flapDown") {
                    world.network.disconnectPhysical(member: 2, kind: kind, notify: true, reason: "flapDown")
                }
                world.advanceTime(byNs: t.heartbeatIntervalNs / 3, deliver: true, pollAfter: true)
                world.runAction(2, "flapUpNewInstance") {
                    world.network.restorePhysical(member: 2, kind: kind, newInstance: true, notify: true)
                }
                world.advanceTime(byNs: t.heartbeatIntervalNs / 4, deliver: true, pollAfter: true)
            }
            _ = cycle
        }
        world.deliverAll()
        world.mark("afterFlap")
    }

    private static func impairmentMix(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "fault:impairment") {
            world.network.setImpairment(member: 2, kind: .ethernet, latencyNs: 25_000_000, jitterNs: 20_000_000,
                                        lossProbability: 0.25, reorderExtraNs: 60_000_000, extraDuplicates: 0)
            world.network.setImpairment(member: 2, kind: .wifi, latencyNs: 15_000_000, jitterNs: 12_000_000,
                                        lossProbability: 0.2, reorderExtraNs: 40_000_000, extraDuplicates: 0)
        }
        let hb = spec.timings.heartbeatIntervalNs
        for round in 0..<16 {
            world.advanceTime(byNs: hb, deliver: true, pollAfter: true)
            if round % 3 == 0 {
                world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
            }
            world.deliverAll(label: "impairDeliver")
        }
        world.mark("afterImpairment")
    }

    private static func reorderStaleState(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        IndRunHelpers.assignAllStations(world)
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 1)
        guard let (baseEnv, baseState) = IndRunHelpers.lastStatePayload(world, from: 1, to: 2) else { return }
        let memberSnap = world.adapter(2).snapshot()
        let baseRev = memberSnap.revision
        var olderState = baseState
        olderState.revision = baseRev + 5
        olderState.fingerprint = CRC32C.checksum(Array("older-\(baseRev)".utf8))
        var newerState = baseState
        newerState.revision = baseRev + 10
        newerState.fingerprint = CRC32C.checksum(Array("newer-\(baseRev)".utf8))

        let maxMsgID = baseEnv.key.messageID + 2000
        let olderEnv = IndEnvelope(version: 2, kind: .station, key: IndMessageKey(roomID: baseEnv.key.roomID, senderID: 1,
            membershipID: baseEnv.key.membershipID, attachmentID: baseEnv.key.attachmentID, messageID: maxMsgID + 1),
            revision: olderState.revision, stateFingerprint: olderState.fingerprint, matchID: nil, payload: .state(olderState))
        let newerEnv = IndEnvelope(version: 2, kind: .station, key: IndMessageKey(roomID: baseEnv.key.roomID, senderID: 1,
            membershipID: baseEnv.key.membershipID, attachmentID: baseEnv.key.attachmentID, messageID: maxMsgID + 2),
            revision: newerState.revision, stateFingerprint: newerState.fingerprint, matchID: nil, payload: .state(newerState))

        world.runAction(nil, "injectOutOfOrderPair") {
            // 先发出的旧快照延迟更久，后发出的新快照先到达网络队列 → 乱序到达
            IndRunHelpers.injectEncoded(world, envelope: olderEnv, to: 2, from: 1, linkKind: .ethernet, delayNs: 60_000_000)
            IndRunHelpers.injectEncoded(world, envelope: newerEnv, to: 2, from: 1, linkKind: .ethernet, delayNs: 5_000_000)
        }
        world.advanceTime(byNs: 20_000_000, deliver: true, pollAfter: false)
        world.mark("afterNewerApplied")
        world.advanceTime(byNs: 100_000_000, deliver: true, pollAfter: false)
        world.mark("afterOlderLate")
    }

    private static func lossStorm(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "fault:lossStorm") {
            for kind in IndLinkKind.allCases {
                world.network.setImpairment(member: 2, kind: kind, lossProbability: 1.0)
            }
        }
        let step = spec.timings.peerTimeoutNs / 2 + spec.timings.heartbeatIntervalNs
        for _ in 0..<3 { world.advanceTime(byNs: step, deliver: true, pollAfter: true) }
        world.deliverAll()
        world.mark("afterLossStorm")
    }

    private static func triplicateFanout(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.runAction(nil, "fault:triplicateCopies") {
            for m in [UInt32(2), 3, 4, 5, 6] {
                for kind in IndLinkKind.allCases {
                    world.network.setImpairment(member: m, kind: kind, extraDuplicates: 2)
                }
            }
        }
        IndRunHelpers.assignAllStations(world)
        IndRunHelpers.setAllRobotConnected(world)
        IndRunHelpers.readyAll(world)
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.deliverAll()
        world.mark("final")
    }

    private static func duplicateStartAfterAbort(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "auto")
        guard let saved = world.lastWrittenEnvelope(msgKind: "matchStart", from: 1, to: 2) else { return }
        world.runAction(1, "hostAbortMatch") { world.adapter(1).hostAbortMatch() }
        world.deliverAll()
        world.mark("afterAbort")

        world.runAction(nil, "replayOldMatchStart") {
            for target in [UInt32(2), 3] {
                for kind in IndLinkKind.allCases {
                    _ = world.network.injectBytes(to: target, from: 1, linkKind: kind,
                                                  linkInstanceID: world.network.currentInstanceID(member: target, kind: kind),
                                                  bytes: saved.bytes, delayNs: 0, label: "replayMatchStart")
                }
            }
        }
        world.deliverAll()
        world.mark("afterReplay")
    }

    private static func windowEvictedReplay(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.deliverAll()
        // 先让成员发一条 Ready(false) 命令并捕获它的字节与键
        world.runAction(2, "requestReadyFalse") { world.adapter(2).setLocalReadyRequest(false) }
        guard let firstCmd = world.lastWrittenEnvelope(msgKind: "ready", from: 2, to: 1) else { return }
        world.deliverAll()
        // 发送 150 条不同 messageID 的普通消息挤满有界窗口
        world.runAction(2, "floodDistinctKeys") {
            for _ in 0..<150 { world.adapter(2).sendRoomMessage(.safetyState, to: 1) }
        }
        world.deliverAll()
        // 重放窗口外旧命令键字节：按 ADR-0031 窗口外旧消息只记迟到、不执行
        world.runAction(nil, "replayEvictedKey") {
            for kind in IndLinkKind.allCases {
                _ = world.network.injectBytes(to: 1, from: 2, linkKind: kind,
                                              linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                              bytes: firstCmd.bytes, delayNs: 0, label: "evictedReplay")
            }
        }
        world.deliverAll()
        world.mark("afterReplay")
    }

    private static func sameKeyConflict(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let targetMember = spec.paramInt("member") ?? 2
        if targetMember == 2 {
            IndRunHelpers.prepareJoinedRoom(world)
            world.runAction(1, "hostAssignStation") { world.adapter(1).hostAssignStation(2, station: 1) }
            world.deliverAll()
            world.exchangeHeartbeats(rounds: 1)
            guard let (baseEnv, baseState) = IndRunHelpers.lastStatePayload(world, from: 1, to: 2) else { return }
            world.mark("beforeConflict")

            var conflictState = baseState
            conflictState.fingerprint = baseState.fingerprint ^ 0x5A5A_5A5A
            conflictState.readyMembers = [2] // 与原快照内容不同（原未 Ready）
            var assignments = conflictState.assignments
            if let idx = assignments.firstIndex(where: { $0.memberID == 2 }) {
                assignments[idx] = IndStationAssignment(memberID: 2, station: 3)
            }
            conflictState.assignments = assignments
            let conflictEnv = IndEnvelope(version: 2, kind: baseEnv.kind, key: baseEnv.key,
                                          revision: baseEnv.revision, stateFingerprint: conflictState.fingerprint,
                                          matchID: baseEnv.matchID, unicastOnly: false, payload: .state(conflictState))
            world.runAction(nil, "injectSameKeyConflict") {
                IndRunHelpers.injectEncoded(world, envelope: conflictEnv, to: 2, from: 1, linkKind: .ethernet)
            }
            world.deliverAll()
            world.mark("afterConflict")
        } else {
            IndRunHelpers.prepareJoinedRoom(world)
            world.runAction(2, "requestReadyFalse") { world.adapter(2).setLocalReadyRequest(false) }
            world.deliverAll()
            guard let base = world.lastWrittenEnvelope(msgKind: "ready", from: 2, to: 1) else { return }
            world.mark("beforeConflict")
            let conflictEnv = IndEnvelope(version: 2, kind: .ready, key: base.envelope.key,
                                          revision: base.envelope.revision, stateFingerprint: base.envelope.stateFingerprint,
                                          matchID: base.envelope.matchID, unicastOnly: false, payload: .readyBool(true))
            world.runAction(nil, "injectSameKeyConflict") {
                IndRunHelpers.injectEncoded(world, envelope: conflictEnv, to: 1, from: 2, linkKind: .ethernet)
            }
            world.deliverAll()
            world.mark("afterConflict")
        }
    }

    private static func oldAttachmentLate(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        let oldMemberAttachment = world.adapter(2).snapshot().attachmentID
        guard let oldStart = world.lastWrittenEnvelope(msgKind: "matchStart", from: 1, to: 2),
              let oldHbMember = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 2, to: 1),
              case .heartbeat(let oldHbBody) = oldHbMember.envelope.payload else { return }

        world.runAction(2, "dropAllLinks") {
            for kind in IndLinkKind.allCases { world.network.disconnectPhysical(member: 2, kind: kind, notify: true) }
        }
        world.deliverAll()
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs, deliver: true, pollAfter: false)
        world.runAction(2, "startReconnect") { world.adapter(2).startReconnect(links: [.wifi, .bluetooth]) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.mark("afterRejoin")
        world.mark("beforeOldFrames")

        // 旧 attachment 心跳（哪怕换新的 messageID 与高 hb.sequence）发往房主；旧 matchStart 发往成员 2。
        // 目录里不设 oldHeartbeatMessageID / oldReadyMessageID / oldFrameOrder，走下面这组伪造形态；
        // #584 的窗口负对照用目录之外的参数改写编号与顺序，证明判据不依赖旧帧落在滑动窗口哪一侧。
        let oldHeartbeatMessageID = UInt64(spec.paramInt("oldHeartbeatMessageID") ?? 999_999)
        let oldReadyMessageID = UInt64(spec.paramInt("oldReadyMessageID") ?? 888_888)
        let oldFrameOrder = spec.paramStr("oldFrameOrder") ?? "heartbeatFirst"
        let fakeOldHbBody = IndHeartbeat(attachmentID: oldMemberAttachment, sequence: 999_999,
                                         echoAttachmentID: oldHbBody.echoAttachmentID, echoSequence: oldHbBody.echoSequence)
        let fakeOldHb = IndEnvelope(version: 2, kind: .heartbeat,
                                    key: IndMessageKey(roomID: world.roomID, senderID: 2,
                                                       membershipID: oldHbMember.envelope.key.membershipID,
                                                       attachmentID: oldMemberAttachment, messageID: oldHeartbeatMessageID),
                                    revision: oldHbMember.envelope.revision, stateFingerprint: oldHbMember.envelope.stateFingerprint,
                                    matchID: nil, payload: .heartbeat(fakeOldHbBody))

        world.runAction(nil, "injectOldAttachmentFrames") {
            let oldReadyEnv = IndEnvelope(version: 2, kind: .ready,
                key: IndMessageKey(roomID: world.roomID, senderID: 2, membershipID: oldHbMember.envelope.key.membershipID,
                                   attachmentID: oldMemberAttachment, messageID: oldReadyMessageID),
                revision: oldStart.envelope.revision, stateFingerprint: oldStart.envelope.stateFingerprint,
                matchID: nil, unicastOnly: false, payload: .readyBool(true))
            let rawOldHb = try? IndEnvelopeCodec.encode(fakeOldHb)
            // 每条链路按 oldFrameOrder 依次投递：heartbeatFirst = 旧心跳、旧 Ready、同一份旧心跳字节再投一次；
            // readyFirst = 旧 Ready 在前；readyOnly / heartbeatOnly 只投一种。重复副本同样要在门禁处被拒绝，不能被判成 duplicate。
            let sendsHeartbeat = oldFrameOrder != "readyOnly"
            let sendsReady = oldFrameOrder != "heartbeatOnly"
            for kind in [IndLinkKind.wifi, .bluetooth] {
                if sendsReady, oldFrameOrder == "readyFirst" {
                    IndRunHelpers.injectEncoded(world, envelope: oldReadyEnv, to: 1, from: 2, linkKind: kind)
                }
                if sendsHeartbeat { IndRunHelpers.injectEncoded(world, envelope: fakeOldHb, to: 1, from: 2, linkKind: kind) }
                if sendsReady, oldFrameOrder != "readyFirst" {
                    IndRunHelpers.injectEncoded(world, envelope: oldReadyEnv, to: 1, from: 2, linkKind: kind)
                }
                if sendsHeartbeat, let raw = rawOldHb {
                    _ = world.network.injectBytes(to: 1, from: 2, linkKind: kind,
                                                  linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                                  bytes: raw, delayNs: 0, label: "oldAttachmentHb")
                }
            }
            for kind in IndLinkKind.allCases {
                _ = world.network.injectBytes(to: 2, from: 1, linkKind: kind,
                                              linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                              bytes: oldStart.bytes, delayNs: 0, label: "oldMatchStart")
            }
        }
        world.network.deliverAllScheduled()
        world.recordAllSnapshots(reason: "afterOldFramesDelivered")
        world.mark("afterOldFrames")
    }

    private static func linkInstanceLate(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        var oldEthWrites: [Data] = []
        var seenHex: Set<String> = []
        for e in world.trace.events.reversed() where e.type == "netWrite" && e.text("linkKind") == "ethernet" && e.uint("to") == 2 {
            if let hex = e.text("bytesHex"), !seenHex.contains(hex) {
                seenHex.insert(hex)
                oldEthWrites.append(Data(indHexToBytes(hex)))
            }
            if oldEthWrites.count >= 3 { break }
        }
        let oldInstance = world.network.currentInstanceID(member: 2, kind: .ethernet)
        var newInstance = oldInstance
        world.runAction(2, "replaceEthernetInstance") {
            newInstance = world.network.replaceLinkInstance(member: 2, kind: .ethernet)
            world.network.setAssociation(member: 2, kind: .ethernet, hostSide: true, memberSide: true)
        }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.mark("beforeLate")

        world.runAction(nil, "injectOnOldLinkInstance") {
            for bytes in oldEthWrites {
                _ = world.network.injectBytes(to: 2, from: 1, linkKind: .ethernet, linkInstanceID: oldInstance,
                                              bytes: [UInt8](bytes), delayNs: 0, label: "oldLinkInstanceLate")
            }
        }
        world.network.deliverAllScheduled()
        world.recordAllSnapshots(reason: "afterOldInstanceDelivered")
        _ = newInstance
        world.mark("afterLate")
    }

    private static func staleHeartbeatProof(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.network.deliverAllScheduled()
        guard let oldHostHb = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 1, to: 2),
              case .heartbeat(let oldHostHbBody) = oldHostHb.envelope.payload,
              let memberLastHb = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 2, to: 1),
              case .heartbeat(let memberLastHbBody) = memberLastHb.envelope.payload else { return }

        let memberSnap = world.adapter(2).snapshot()
        let memberAttachment = memberSnap.attachmentID
        let hostAttachment = oldHostHb.envelope.key.attachmentID
        let baseSeq = max(oldHostHbBody.sequence, memberLastHbBody.sequence) + 500
        let baseMsgID = oldHostHb.envelope.key.messageID + 50_000

        world.mark("beforeStale")

        func hbEnv(keyMsgID: UInt64, keyAtt: UInt64, hbSeq: UInt64, hbAtt: UInt64,
                   echoAtt: UInt64?, echoSeq: UInt64?) -> IndEnvelope {
            IndEnvelope(version: 2, kind: .heartbeat,
                        key: IndMessageKey(roomID: world.roomID, senderID: 1, membershipID: oldHostHb.envelope.key.membershipID,
                                           attachmentID: keyAtt, messageID: keyMsgID),
                        revision: oldHostHb.envelope.revision, stateFingerprint: oldHostHb.envelope.stateFingerprint,
                        matchID: nil,
                        payload: .heartbeat(IndHeartbeat(attachmentID: hbAtt, sequence: hbSeq,
                                                         echoAttachmentID: echoAtt, echoSequence: echoSeq)))
        }

        // (a) 原帧三链路重放；(b) 低序号新 messageID；(c) 无回显新序号；(d) 伪造回显序号；(f) 错 attachment 心跳
        world.runAction(nil, "injectStaleAndForgedHeartbeats") {
            for kind in IndLinkKind.allCases {
                _ = world.network.injectBytes(to: 2, from: 1, linkKind: kind,
                                              linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                              bytes: oldHostHb.bytes, delayNs: 0, label: "replayHb")
            }
            let lowerSeq = max(1, oldHostHbBody.sequence - 1)
            let envB = hbEnv(keyMsgID: baseMsgID + 1, keyAtt: hostAttachment, hbSeq: lowerSeq, hbAtt: hostAttachment,
                             echoAtt: memberAttachment, echoSeq: memberLastHbBody.sequence)
            let envC = hbEnv(keyMsgID: baseMsgID + 2, keyAtt: hostAttachment, hbSeq: baseSeq + 1, hbAtt: hostAttachment,
                             echoAtt: nil, echoSeq: nil)
            let envD = hbEnv(keyMsgID: baseMsgID + 3, keyAtt: hostAttachment, hbSeq: baseSeq + 2, hbAtt: hostAttachment,
                             echoAtt: memberAttachment, echoSeq: 987_654_321)
            let wrongAtt = hostAttachment &+ 777
            let envF = hbEnv(keyMsgID: baseMsgID + 5, keyAtt: wrongAtt, hbSeq: baseSeq + 3, hbAtt: wrongAtt,
                             echoAtt: memberAttachment, echoSeq: memberLastHbBody.sequence)
            for env in [envB, envC, envD, envF] {
                IndRunHelpers.injectEncoded(world, envelope: env, to: 2, from: 1, linkKind: .bluetooth)
            }

            // (e) 真实本地已发心跳的回显，但到达时距本地发出已超过 proofLifetime：延迟 proofLifetime + 30ms 投递
            let envExpiredEcho = hbEnv(keyMsgID: baseMsgID + 4, keyAtt: hostAttachment, hbSeq: baseSeq + 4, hbAtt: hostAttachment,
                                       echoAtt: memberAttachment, echoSeq: memberLastHbBody.sequence)
            IndRunHelpers.injectEncoded(world, envelope: envExpiredEcho, to: 2, from: 1, linkKind: .wifi,
                                        delayNs: spec.timings.proofLifetimeNs &+ 30_000_000)
        }
        world.network.deliverAllScheduled()
        world.network.advanceClockBy(spec.timings.proofLifetimeNs &+ 60_000_000)
        world.network.deliverAllScheduled()
        world.mark("afterStale")

        // 普通报文继续到达更新诊断“刚收到字节”，但不刷新在线证明；推进过 peerTimeout 后必须判失联
        world.runAction(nil, "ordinaryFloodBeforeTimeout") {
            for i in 0..<12 {
                let envOrd = IndEnvelope(version: 2, kind: .safetyState,
                                         key: IndMessageKey(roomID: world.roomID, senderID: 1,
                                                            membershipID: oldHostHb.envelope.key.membershipID,
                                                            attachmentID: hostAttachment, messageID: baseMsgID + 100 &+ UInt64(i)),
                                         revision: memberSnap.revision, stateFingerprint: memberSnap.fingerprint,
                                         matchID: nil, payload: .none)
                IndRunHelpers.injectEncoded(world, envelope: envOrd, to: 2, from: 1, linkKind: .bluetooth)
            }
            world.network.deliverAllScheduled()
            world.network.advanceClockBy(spec.timings.peerTimeoutNs)
        }
        world.pollAll(label: "pollAfterOrdinaryFlood")
        world.deliverAll()
        world.mark("afterFloodTimeout")
    }

    private static func hostExit(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        let mode = spec.paramStr("mode") ?? "graceful"
        switch mode {
        case "graceful":
            world.runAction(1, "leaveGracefully") { world.adapter(1).leaveGracefully() }
            world.deliverAll()
        case "crashSocketClosed":
            world.runAction(1, "simulateCrash") { world.adapter(1).simulateCrash() }
            world.runAction(nil, "closeHostSockets") {
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        world.network.disconnectPhysical(member: m, kind: kind, notify: true, reason: "hostSocketClosed")
                    }
                }
            }
            world.deliverAll()
        default:
            world.runAction(1, "simulateCrash") { world.adapter(1).simulateCrash() }
            world.runAction(nil, "silentHostBlackhole") {
                for m in [UInt32(2), 3, 4, 5, 6] {
                    for kind in IndLinkKind.allCases {
                        world.network.setBlackhole(member: m, kind: kind, enabled: true)
                    }
                }
            }
            let t = spec.timings
            for _ in 0..<3 {
                world.advanceTime(byNs: (t.peerTimeoutNs + t.heartbeatIntervalNs) / 2, deliver: true, pollAfter: true)
            }
            world.deliverAll()
        }
        world.mark("afterExit")
    }

    private static func slowMemberBacklog(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(3, "fault:slowConsumerWriteBlock") {
            for kind in IndLinkKind.allCases {
                world.network.setNonCriticalQueueLimit(member: 3, kind: kind, limit: 3)
                world.network.setWriteBlock(member: 3, kind: kind, mode: .holdUntilReleased)
            }
        }
        world.runAction(1, "floodSlowMember") {
            for _ in 0..<25 { world.adapter(1).sendRoomMessage(.log, to: 3) }
        }
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("transition") }
        world.network.deliverAllScheduled()
        world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario("teleop") }
        world.network.deliverAllScheduled()

        world.runAction(3, "releaseHeldWrites") {
            for kind in IndLinkKind.allCases {
                world.network.setWriteBlock(member: 3, kind: kind, mode: .none)
                world.network.releaseHeldWrites(member: 3, kind: kind)
            }
        }
        world.deliverAll()
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs / 2, deliver: true, pollAfter: true)
        world.deliverAll()
        world.mark("afterBacklog")
    }

    private static func reconnectSameMatch(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        guard let oldStart = world.lastWrittenEnvelope(msgKind: "matchStart", from: 1, to: 2) else { return }
        world.runAction(2, "dropAllLinks") {
            for kind in IndLinkKind.allCases { world.network.disconnectPhysical(member: 2, kind: kind, notify: true) }
        }
        world.deliverAll()
        world.mark("beforeReconnect")
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs, deliver: true, pollAfter: true)
        world.runAction(2, "startReconnect") { world.adapter(2).startReconnect(links: [.wifi, .bluetooth]) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.mark("afterReconnect")

        world.runAction(nil, "replayOldMatchFrames") {
            for kind in IndLinkKind.allCases {
                _ = world.network.injectBytes(to: 2, from: 1, linkKind: kind,
                                              linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                              bytes: oldStart.bytes, delayNs: 0, label: "oldStartAfterRejoin")
            }
        }
        world.network.deliverAllScheduled()
        world.recordAllSnapshots(reason: "afterOldMatchReplay")
        world.mark("afterOldFrames")
    }

    private static func reconnectNewerMatch(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "dropAllLinks") {
            for kind in IndLinkKind.allCases { world.network.disconnectPhysical(member: 2, kind: kind, notify: true) }
        }
        world.deliverAll()
        world.mark("beforeReconnect")
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs, deliver: true, pollAfter: true)

        world.runAction(1, "hostAbortMatch") { world.adapter(1).hostAbortMatch() }
        world.deliverAll()
        world.runAction(1, "hostReturnToLobby") { world.adapter(1).hostReturnToLobby() }
        world.deliverAll()
        for m in [UInt32(1), 3, 4, 5, 6] {
            world.runAction(m, "requestReadyTrue") { world.adapter(m).setLocalReadyRequest(true) }
            world.deliverAll()
        }
        world.exchangeHeartbeats(rounds: 2)
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll()

        world.runAction(2, "startReconnect") { world.adapter(2).startReconnect(links: [.wifi]) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.mark("afterReconnect")
    }

    private static func reconnectWrongMembership(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        world.deliverAll()
        world.mark("beforeBad")
        let wrongMembership = String(repeating: "f", count: 32)
        let badKey = IndMessageKey(roomID: world.roomID, senderID: 2, membershipID: wrongMembership,
                                   attachmentID: 99, messageID: 777_777)
        let env = IndEnvelope(version: 2, kind: .reconnectRequest, key: badKey, revision: 0,
                              stateFingerprint: 0, matchID: nil, unicastOnly: true, payload: .none)
        world.runAction(nil, "injectWrongMembershipRejoin") {
            IndRunHelpers.injectEncoded(world, envelope: env, to: 1, from: 2, linkKind: .ethernet)
            world.network.deliverAllScheduled()
        }
        world.recordAllSnapshots(reason: "afterBad")
        world.mark("afterBad")
    }

    /// #584 边界一：迟到的真实旧 Ready。成员 2 在大厅里 Ready，断线重连后，重连前发出的 Ready(true) 副本才到房主。
    /// 这份副本的 messageID 很小，对放行它的接收端来说落在任何滑动窗口之内，会被当成新命令执行、把 Ready 复活。
    /// 与 seed 2216 的伪造帧不同：那里旧 Ready 恰好落在窗口外、即使放行也不执行，规则只看后果就会漏。
    private static func delayedOldReady(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareJoinedRoom(world)
        IndRunHelpers.assignAllStations(world)
        IndRunHelpers.setAllRobotConnected(world)
        world.runAction(2, "requestReadyTrue") { world.adapter(2).setLocalReadyRequest(true) }
        world.deliverAll(label: "readyDeliver")
        guard let oldReady = world.lastWrittenEnvelope(msgKind: "ready", from: 2, to: 1) else { return }
        world.exchangeHeartbeats(rounds: 1)

        world.runAction(2, "dropAllLinks") {
            for kind in IndLinkKind.allCases { world.network.disconnectPhysical(member: 2, kind: kind, notify: true) }
        }
        world.deliverAll()
        world.mark("beforeReconnect")
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs, deliver: true, pollAfter: false)
        world.runAction(2, "startReconnect") { world.adapter(2).startReconnect(links: [.wifi, .bluetooth]) }
        world.deliverAll()
        world.exchangeHeartbeats(rounds: 2)
        world.mark("afterReconnect")
        world.mark("beforeOldFrames")

        world.runAction(nil, "replayOldReadyAfterRejoin") {
            for kind in [IndLinkKind.wifi, .bluetooth] {
                _ = world.network.injectBytes(to: 1, from: 2, linkKind: kind,
                                              linkInstanceID: world.network.currentInstanceID(member: 2, kind: kind),
                                              bytes: oldReady.bytes, delayNs: 0, label: "oldReadyAfterRejoin")
            }
        }
        world.network.deliverAllScheduled()
        world.recordAllSnapshots(reason: "afterOldReadyReplay")
        world.mark("afterOldFrames")
    }

    /// #584 边界二：抢在重连握手前的新 attachment 帧。成员 2 调用 startReconnect 后已切到新 attachment 并发出
    /// reconnectRequest，但请求还在链路上未投递；此时一条带新 attachmentID 的心跳先于请求到达房主。
    /// 房主此刻承诺的还是旧 attachment，这帧必须被拒绝；判据是「不等于承诺值」，不是「小于」。
    /// 用 deliverSpecific 只投递这一帧，保证 beforePremature->afterPremature 窗口里只有它、reconnectAccepted 尚未发生；
    /// messageID 取 777_777 避免与随后新序列的握手/心跳撞键触发同键冲突判据。随后再投递全部完成握手。
    private static func prematureNewAttachment(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
        world.runAction(2, "dropAllLinks") {
            for kind in IndLinkKind.allCases { world.network.disconnectPhysical(member: 2, kind: kind, notify: true) }
        }
        world.deliverAll()
        world.mark("beforeReconnect")
        world.advanceTime(byNs: spec.timings.heartbeatIntervalNs, deliver: true, pollAfter: false)
        world.runAction(2, "startReconnect") { world.adapter(2).startReconnect(links: [.wifi]) }
        guard let lastHb = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 2, to: 1) else { return }
        let newAttachment = world.adapter(2).snapshot().attachmentID
        let premature = IndEnvelope(version: 2, kind: .heartbeat,
            key: IndMessageKey(roomID: world.roomID, senderID: 2, membershipID: lastHb.envelope.key.membershipID,
                               attachmentID: newAttachment, messageID: 777_777),
            revision: lastHb.envelope.revision, stateFingerprint: lastHb.envelope.stateFingerprint, matchID: nil,
            payload: .heartbeat(IndHeartbeat(attachmentID: newAttachment, sequence: 1, echoAttachmentID: nil, echoSequence: nil)))
        world.mark("beforePremature")
        var prematureItemID = -1
        world.runAction(nil, "injectPrematureNewAttachmentHeartbeat") {
            if let raw = try? IndEnvelopeCodec.encode(premature) {
                prematureItemID = world.network.injectBytes(to: 1, from: 2, linkKind: .wifi,
                                                            linkInstanceID: world.network.currentInstanceID(member: 2, kind: .wifi),
                                                            bytes: raw, delayNs: 0, label: "prematureNewAttachmentHb")
            }
        }
        if prematureItemID >= 0 {
            _ = world.network.deliverSpecific(itemID: prematureItemID)
        }
        world.recordAllSnapshots(reason: "afterPrematureFrame")
        world.mark("afterPremature")

        world.deliverAll()
        world.exchangeHeartbeats(rounds: 3)
        world.mark("afterReconnect")
    }

    private static func versionFrames(_ spec: IndScenarioSpec, _ world: IndHarnessWorld) {
        let mode = spec.paramStr("mode") ?? "v1Bytes"
        let member = UInt32(spec.paramInt("member") ?? 2)
        if mode == "v1Bytes" {
            IndRunHelpers.prepareRunningMatch(world, phase: "teleop")
            world.deliverAll()
            world.mark("beforeV")
            let v1Command = try? MatchRoomFrame.encode(.command(.createRoom(requestID: 1, hostName: "LegacyHost")))
            let v1Heartbeat = try? MatchRoomFrame.encode(.command(.heartbeat(roomID: MatchRoomID(rawValue: world.roomID),
                                                                            memberID: MatchRoomMemberID(rawValue: member))))
            world.runAction(nil, "injectV1BytesToV2Member") {
                for data in [v1Command, v1Heartbeat] {
                    if let data {
                        _ = world.network.injectBytes(to: member, from: 1, linkKind: .ethernet,
                                                      linkInstanceID: world.network.currentInstanceID(member: member, kind: .ethernet),
                                                      bytes: [UInt8](data), delayNs: 0, label: "msrmV1Frame")
                    }
                }
                world.network.deliverAllScheduled()
            }
            world.recordAllSnapshots(reason: "afterV1")
            world.mark("afterV")
        } else if mode == "badVersions" {
            IndRunHelpers.prepareJoinedRoom(world)
            world.deliverAll()
            world.mark("beforeV")
            world.runAction(nil, "injectBadVersions") {
                guard let template = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 1, to: member) else { return }
                for (i, version) in [UInt8(0), 3, 99, 255].enumerated() {
                    guard var raw = try? IndEnvelopeCodec.encode(template.envelope) else { continue }
                    raw[4] = version
                    // 重写 CRC32C，保证只有版本字段与 CRC 不同（版本先于 CRC 门禁验证）
                    let bytes = raw
                    let crc = CRC32C.checksum(Array(bytes[0..<(bytes.count - 4)]))
                    var fixed = Array(bytes[0..<(bytes.count - 4)])
                    fixed.append(UInt8((crc >> 24) & 0xFF))
                    fixed.append(UInt8((crc >> 16) & 0xFF))
                    fixed.append(UInt8((crc >> 8) & 0xFF))
                    fixed.append(UInt8(crc & 0xFF))
                    _ = world.network.injectBytes(to: member, from: 1, linkKind: .ethernet,
                                                  linkInstanceID: world.network.currentInstanceID(member: member, kind: .ethernet),
                                                  bytes: fixed, delayNs: UInt64(i) * 1_000_000, label: "badVersion")
                }
            }
            world.network.deliverAllScheduled()
            world.recordAllSnapshots(reason: "afterBadVersions")
            world.mark("afterV")
        } else {
            IndRunHelpers.prepareJoinedRoom(world)
            world.deliverAll()
            world.mark("beforeV")
            guard let template = world.lastWrittenEnvelope(msgKind: "heartbeat", from: 1, to: member) else { return }
            let capsList: [UInt32] = [IndCapability.requiredV2Mask | 0x100, IndCapability.multilink, 0]
            world.runAction(nil, "injectBadCapabilities") {
                for (i, caps) in capsList.enumerated() {
                    var env = template.envelope
                    env.key.messageID = template.envelope.key.messageID &+ UInt64(1000 + i)
                    env.capabilities = caps
                    if let raw = try? IndEnvelopeCodec.encode(env) {
                        _ = world.network.injectBytes(to: member, from: 1, linkKind: .bluetooth,
                                                      linkInstanceID: world.network.currentInstanceID(member: member, kind: .bluetooth),
                                                      bytes: raw, delayNs: 0, label: "badCapabilityFrame")
                    }
                }
            }
            world.network.deliverAllScheduled()
            world.recordAllSnapshots(reason: "afterBadCaps")
            world.mark("afterV")
        }
    }
}
