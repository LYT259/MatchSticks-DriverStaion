import Foundation
import DSCore

// 场景运行与证据包组装。每个场景在独立 IndHarnessWorld 中运行，事件合并后统一编 seq，再用同一评估器出断言。

typealias IndNodeAdapterFactory = (IndNodeContext) -> IndSUTNodeAdapter

struct IndScenarioRunResult {
    var spec: IndScenarioSpec
    var world: IndHarnessWorld
    var parsedEvents: [IndTraceEvent]  // seq 已重编为整包 events.jsonl 的全局行号
    var traceParseProblems: [(rule: String, detail: String)]
    var cleanupEntry: [String: Any]
    var faultsJSON: [[String: Any]]
}

enum IndRuleContextFactory {
    static func make(spec: IndScenarioSpec, targetKind: String, slice: [IndTraceEvent]) -> IndRuleContext {
        var roomID: UInt64 = 0x1234_5678_9ABC_DEF0
        for e in slice where e.type == "scenarioBegin" {
            if let r = e.uint("roomID") { roomID = r; break }
        }
        return IndRuleContext(scenarioID: spec.id, roomID: roomID, timings: spec.timings,
                              params: spec.params, targetKind: targetKind)
    }
}

enum IndMatrixRunner {
    /// 运行一组场景并合并为一个内存证据包（不落地或按需落地）。
    static func buildBundle(specs: [IndScenarioSpec], catalogID: String,
                            target: [String: Any], negativeControl: String = "",
                            partial: Bool = false,
                            baselineSHAOverride: String? = nil,
                            factory: @escaping IndNodeAdapterFactory) -> IndEvidenceBundleData {
        var mergedEvents: [IndTraceEvent] = []
        var cleanups: [[String: Any]] = []
        var faults: [[String: Any]] = []
        var parseProblems: [(rule: String, detail: String)] = []

        for spec in specs {
            let world = IndHarnessWorld(seed: spec.seed, timings: spec.timings, scenarioID: spec.id,
                                        timingsLabel: spec.timingsLabel, factory: factory)
            IndScenarioRunners.run(spec: spec, world: world)
            world.recordAllSnapshots(reason: "finalBeforeEndMarker", force: true)
            world.emitScenarioEndMarker()
            let traceEvents = world.trace.events


            let cleanupEntry = world.cleanUpSimulation()
            cleanups.append(cleanupEntry)
            if let fArr = world.network.faultTimelineJSON()["faults"] as? [[String: Any]] {
                faults.append(contentsOf: fArr)
            }

            let baseSeq = mergedEvents.count
            var shifted: [IndTraceEvent] = []
            shifted.reserveCapacity(traceEvents.count)
            for (offset, e) in traceEvents.enumerated() {
                shifted.append(IndTraceEvent(seq: baseSeq + offset, scenario: spec.id, scope: e.scope,
                                             simTimeNs: e.simTimeNs, type: e.type, fields: e.fields))
            }
            mergedEvents.append(contentsOf: shifted)
        }

        // 合并后 faultID 按场景加前缀保证全包唯一；fault-timeline 直接从事件流同步生成。
        var renamedEvents: [IndTraceEvent] = []
        renamedEvents.reserveCapacity(mergedEvents.count)
        for e in mergedEvents {
            if (e.type == "faultInjected" || e.type == "faultCleared"), let origFID = e.text("faultID") {
                var f = e.fields
                f["faultID"] = "\(e.scenario)|\(origFID)"
                renamedEvents.append(IndTraceEvent(seq: e.seq, scenario: e.scenario, scope: e.scope,
                                                   simTimeNs: e.simTimeNs, type: e.type, fields: f))
            } else {
                renamedEvents.append(e)
            }
        }
        mergedEvents = renamedEvents

        var timelineEntries: [[String: Any]] = []
        for e in mergedEvents {
            if e.type == "faultInjected", let fid = e.text("faultID") {
                let params = (e.fields["parameters"] as? [String: Any]) ?? [:]
                timelineEntries.append([
                    "faultID": fid, "scenario": e.scenario,
                    "kind": e.text("faultKind") ?? "", "target": e.text("target") ?? "",
                    "parameters": params,
                    "startSeq": NSNumber(value: e.seq), "startSimTimeNs": NSNumber(value: e.simTimeNs),
                    "endSeq": NSNull(), "endSimTimeNs": NSNull(), "cleared": false,
                ])
            } else if e.type == "faultCleared", let fid = e.text("faultID") {
                for idx in timelineEntries.indices.reversed() where (timelineEntries[idx]["faultID"] as? String) == fid {
                    timelineEntries[idx]["endSeq"] = NSNumber(value: e.seq)
                    timelineEntries[idx]["endSimTimeNs"] = NSNumber(value: e.simTimeNs)
                    timelineEntries[idx]["cleared"] = true
                    break
                }
            }
        }
        faults = timelineEntries

        let finalEventsData = IndEventJSONL.serialize(mergedEvents)
        let parsedCanonical = IndEventJSONL.parse(finalEventsData)
        parseProblems.append(contentsOf: parsedCanonical.problems)
        let canonicalEvents = parsedCanonical.events

        var slicesByScenario: [String: [IndTraceEvent]] = [:]
        for e in canonicalEvents { slicesByScenario[e.scenario, default: []].append(e) }
        var assertions: [IndAssertionRecord] = []
        for spec in specs {
            let slice = slicesByScenario[spec.id] ?? []
            let view = IndSliceView(events: slice)
            let ctx = IndRuleContextFactory.make(spec: spec, targetKind: target["kind"] as? String ?? "", slice: slice)
            for ruleID in spec.allRuleIDs {
                let result = IndScenarioRules.evaluate(ruleID, view: view, ctx: ctx)
                assertions.append(IndAssertionRecord(scenario: spec.id, result: result))
            }
        }
        let assertionsData = IndAssertionRecord.makeJSONL(assertions)

        let passed = assertions.filter { $0.result.status == "passed" }.count
        let failed = assertions.filter { $0.result.status == "failed" }.count
        let unverified = assertions.filter { $0.result.status == "unverified" }.count
        let verdictString = failed > 0 ? "fail" : ((unverified > 0 || partial) ? "unverified" : "pass")

        // 汇总清理：忽略最后一个场景结束后端点 disable 事件对 trace 的影响（trace 已序列化完毕）
        let totalCleanup: [String: Any] = [
            "completed": cleanups.allSatisfy { ($0["completed"] as? Bool) == true },
            "processesLeft": cleanups.reduce(0) { $0 + (($1["processesLeft"] as? NSNumber)?.intValue ?? 0) },
            "socketsLeaked": cleanups.reduce(0) { $0 + (($1["socketsLeaked"] as? NSNumber)?.intValue ?? 0) },
            "threadsLeaked": cleanups.reduce(0) { $0 + (($1["threadsLeaked"] as? NSNumber)?.intValue ?? 0) },
            "enabledDevicesAfterCleanup": cleanups.reduce(0) { $0 + (($1["enabledDevicesAfterCleanup"] as? NSNumber)?.intValue ?? 0) },
            "openTraceScopes": cleanups.reduce(0) { $0 + (($1["openTraceScopes"] as? NSNumber)?.intValue ?? 0) },
            "scenariosCleaned": NSNumber(value: cleanups.count),
            "notes": "all scenario worlds shut down adapters and verified disabled, zero real sockets/threads/processes",
        ]

        let identity: (sha: String, source: String) = baselineSHAOverride.map { (sha: $0, source: "explicit-test-fixture") } ?? IndRunIdentity.gitSHA()
        let manifest: [String: Any] = [
            "schemaVersion": NSNumber(value: indEvidenceSchemaVersion),
            "catalogID": catalogID,
            "negativeControl": negativeControl,
            "partial": partial,
            "baselineSHA": identity.sha,
            "shaSource": identity.source,
            "buildConfiguration": IndRunIdentity.buildConfig(),
            "osName": IndRunIdentity.platformName(),
            "randomAlgorithm": "splitmix64",
            "digestAlgorithm": indEvidenceDigestAlgorithm,
            "target": target,
            "scenarioPlan": specs.map(\.planJSON),
        ]
        let summary: [String: Any] = [
            "schemaVersion": NSNumber(value: indEvidenceSchemaVersion),
            "catalogID": catalogID,
            "baselineSHA": identity.sha,
            "target": target,
            "negativeControl": negativeControl,
            "partial": partial,
            "scenarioCount": NSNumber(value: specs.count),
            "assertionCount": NSNumber(value: assertions.count),
            "passed": NSNumber(value: passed),
            "failed": NSNumber(value: failed),
            "unverified": NSNumber(value: unverified),
            "verdict": verdictString,
            "eventCount": NSNumber(value: canonicalEvents.count),
            "eventsDigest": indBulkDigest(finalEventsData),
            "assertionsDigest": indBulkDigest(assertionsData),
            "cleanup": totalCleanup,
            "evidenceClass": "simulation-only-separate-from-real-network-six-device-and-robot-bench",
            "createdWallClockUnixSeconds": NSNumber(value: Date().timeIntervalSince1970),
        ]
        let faultTimeline: [String: Any] = ["faults": faults]
        return IndEvidenceBundleData(manifest: manifest, eventsData: finalEventsData,
                                     assertionsData: assertionsData, faultTimeline: faultTimeline,
                                     summary: summary, cleanup: totalCleanup, canonicalEvents: canonicalEvents,
                                     assertions: assertions, parseProblems: parseProblems)
    }

    static func writeToTempAndVerify(_ bundle: IndEvidenceBundleData, writeTo outDir: String? = nil) -> (dir: String, report: IndVerifyReport, cleanupError: String?) {
        let fm = FileManager.default
        let dir: String
        if let outDir {
            dir = outDir
        } else {
            dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("mds-ind-evidence-\(UUID().uuidString)")
        }
        do {
            try IndEvidenceWriter.writeBundle(dir: dir, manifest: bundle.manifest, eventsData: bundle.eventsData,
                                              assertionsData: bundle.assertionsData, faultTimeline: bundle.faultTimeline,
                                              summary: bundle.summary, cleanup: bundle.cleanup)
        } catch {
            return (dir, IndVerifyReport(verdict: .cannotAnalyze, problems: [IndVerifyProblem(damaged: true, rule: "WRITE-FAILED", detail: "\(error)")],
                                         recomputedAssertions: [], scenarioStatuses: [:], assertionTotal: 0, passedCount: 0,
                                         failedCount: 0, unverifiedCount: 0, targetKind: "", baselineSHA: "", partial: false, negativeControl: ""), "\(error)")
        }
        let report = IndEvidenceVerifier.verify(directory: dir)
        if outDir == nil {
            try? fm.removeItem(atPath: dir)
        }
        return (dir, report, nil)
    }
}

struct IndEvidenceBundleData {
    var manifest: [String: Any]
    var eventsData: Data
    var assertionsData: Data
    var faultTimeline: [String: Any]
    var summary: [String: Any]
    var cleanup: [String: Any]
    var canonicalEvents: [IndTraceEvent]
    var assertions: [IndAssertionRecord]
    var parseProblems: [(rule: String, detail: String)]
}

enum IndRunHelpers {
    static func linkPlan(_ spec: IndScenarioSpec) -> [UInt32: Set<IndLinkKind>] {
        var out: [UInt32: Set<IndLinkKind>] = [:]
        if let raw = spec.params["planLinks"] as? [String: Any] {
            for (k, v) in raw {
                if let m = UInt32(k), let arr = v as? [String] {
                    out[m] = Set(arr.compactMap { IndLinkKind(rawValue: $0) })
                }
            }
        }
        return out
    }

    static func setAllRobotConnected(_ world: IndHarnessWorld, connected: Bool = true, kind: String = "ethernet") {
        for m in world.adapters.keys.sorted() {
            world.runAction(m, "setRobotLink") {
                world.adapter(m).setLocalRobotLink(connected: connected, kind: kind)
            }
            world.deliverAll(label: "robotReportDeliver")
        }
    }

    static func assignAllStations(_ world: IndHarnessWorld) {
        let stations: [Int] = [0, 1, 2, 3, 4, 5]
        for (index, m) in world.adapters.keys.sorted().enumerated() where index < stations.count {
            world.runAction(1, "hostAssignStation") {
                world.adapter(1).hostAssignStation(m, station: stations[index])
            }
            world.deliverAll(label: "stationDeliver")
        }
    }

    static func readyAll(_ world: IndHarnessWorld) {
        for m in world.adapters.keys.sorted() {
            world.runAction(m, "requestReadyTrue") {
                world.adapter(m).setLocalReadyRequest(true)
            }
            world.deliverAll(label: "readyRequestDeliver")
            world.exchangeHeartbeats(rounds: 1)
        }
        world.exchangeHeartbeats(rounds: 2)
    }

    static func prepareJoinedRoom(_ world: IndHarnessWorld, plan: [UInt32: Set<IndLinkKind>]? = nil) {
        let defaultPlan: [UInt32: Set<IndLinkKind>] = [2: Set(IndLinkKind.allCases), 3: Set(IndLinkKind.allCases),
                                                       4: Set(IndLinkKind.allCases), 5: Set(IndLinkKind.allCases),
                                                       6: Set(IndLinkKind.allCases)]
        world.setupLinks(plan ?? defaultPlan)
        world.joinAllMembers(linksPerMember: plan)
        world.deliverAll(label: "initialJoinDeliver")
        world.exchangeHeartbeats(rounds: 3)
    }

    static func prepareRunningMatch(_ world: IndHarnessWorld, phase: String = "teleop") {
        prepareJoinedRoom(world)
        assignAllStations(world)
        setAllRobotConnected(world)
        readyAll(world)
        world.runAction(1, "hostStartMatch") { world.adapter(1).hostStartMatch() }
        world.deliverAll(label: "startDeliver")
        if phase != "auto" {
            world.runAction(1, "hostAdvancePhase") { world.adapter(1).hostAdvancePhaseForScenario(phase) }
            world.deliverAll(label: "phaseDeliver")
        }
        world.exchangeHeartbeats(rounds: 3)
    }

    static func lastStatePayload(_ world: IndHarnessWorld, from: UInt32, to: UInt32) -> (env: IndEnvelope, state: IndStatePayload)? {
        for e in world.trace.events.reversed() where e.type == "netWrite" {
            guard e.uint("node") == UInt64(from), e.uint("to") == UInt64(to),
                  let hex = e.text("bytesHex"), case .success(let env) = IndEnvelopeCodec.decode(indHexToBytes(hex)),
                  case .state(let st) = env.payload else { continue }
            return (env, st)
        }
        return nil
    }

    static func makeCraftedEnvelope(from template: IndEnvelope, kind: IndMessageKind,
                                    messageID: UInt64? = nil, attachmentID: UInt64? = nil,
                                    revision: UInt64? = nil, fingerprint: UInt32? = nil,
                                    payload: IndPayload, senderOverride: UInt32? = nil,
                                    membershipOverride: String? = nil, caps: UInt32? = nil) -> IndEnvelope {
        var key = template.key
        if let messageID { key.messageID = messageID }
        if let attachmentID { key.attachmentID = attachmentID }
        if let senderOverride { key.senderID = senderOverride }
        if let membershipOverride { key.membershipID = membershipOverride }
        let rev = revision ?? template.revision
        let fp = fingerprint ?? template.stateFingerprint
        let payloadOut = payload
        return IndEnvelope(version: 2, kind: kind, key: key, revision: rev, stateFingerprint: fp,
                           matchID: template.matchID, capabilities: caps ?? template.capabilities,
                           unicastOnly: kind == .joinAccept || kind == .joinRequest || kind == .reconnectRequest,
                           payload: payloadOut)
    }

    static func injectEncoded(_ world: IndHarnessWorld, envelope: IndEnvelope, to target: UInt32, from claimed: UInt32,
                              linkKind: IndLinkKind = .ethernet, linkInstanceID: UInt64? = nil,
                              delayNs: UInt64 = 0, label: String = "inject") {
        let inst = linkInstanceID ?? world.network.currentInstanceID(member: target == 1 ? claimed : target, kind: linkKind)
        if let bytes = try? IndEnvelopeCodec.encode(envelope) {
            _ = world.network.injectBytes(to: target, from: claimed, linkKind: linkKind, linkInstanceID: inst,
                                          bytes: bytes, delayNs: delayNs, label: label)
        }
    }
}

