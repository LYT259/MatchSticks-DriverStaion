import Foundation
import DSCore

// 全局规则与 trace 只读索引。所有函数都是纯计算：输入同一批事件必得同一结果，供在线落盘与离线复核共同调用。

struct IndRuleResult {
    var ruleID: String
    var status: String
    var detail: String
    var evidenceSeqs: [Int]

    init(_ ruleID: String, status: String, detail: String, evidenceSeqs: [Int] = []) {
        self.ruleID = ruleID
        self.status = status
        self.detail = detail
        self.evidenceSeqs = evidenceSeqs
    }

    static func pass(_ id: String, _ detail: String, seqs: [Int] = []) -> IndRuleResult {
        IndRuleResult(id, status: "passed", detail: detail, evidenceSeqs: seqs)
    }

    static func fail(_ id: String, _ detail: String, seqs: [Int] = []) -> IndRuleResult {
        IndRuleResult(id, status: "failed", detail: detail, evidenceSeqs: seqs)
    }

    static func unverified(_ id: String, _ detail: String, seqs: [Int] = []) -> IndRuleResult {
        IndRuleResult(id, status: "unverified", detail: detail, evidenceSeqs: seqs)
    }

    var jsonObject: [String: Any] {
        [
            "ruleID": ruleID, "status": status, "detail": detail,
            "evidenceSeqs": evidenceSeqs.map { NSNumber(value: $0) },
        ]
    }
}

struct IndRuleContext {
    var scenarioID: String
    var roomID: UInt64
    var timings: IndSimTimings
    var params: [String: Any]
    var targetKind: String
}

final class IndScopeIndex {
    private(set) var kindByScope: [Int: String] = [:]
    private(set) var labelByScope: [Int: String] = [:]
    private(set) var nodeByScope: [Int: UInt32] = [:]
    private(set) var parentByScope: [Int: Int] = [0: 0]
    private(set) var endSeqByScope: [Int: Int] = [:]
    private(set) var startSeqByScope: [Int: Int] = [:]
    private(set) var orderedScopeIDs: [Int] = []
    private var ancestorsSetCache: [Int: Set<Int>] = [0: []]
    var violations: [String] = []
    var violationSeqs: [Int] = []

    init(events: [IndTraceEvent]) {
        var stacks: [Int: [Int]] = [:]
        for e in events {
            let tid = Int(e.uint("thread") ?? 0)
            var stack = stacks[tid] ?? []
            switch e.type {
            case "scopeBegin":
                let top = stack.last ?? 0
                guard let sid = e.int("scopeID"), sid == e.scope, sid > 0, stack.count < 64 else {
                    violations.append("bad scopeBegin at seq \(e.seq)")
                    violationSeqs.append(e.seq)
                    continue
                }
                let parent = e.int("parentScope") ?? -1
                if parent != top {
                    violations.append("scopeBegin parent mismatch at seq \(e.seq): recorded \(parent) actual \(top)")
                    violationSeqs.append(e.seq)
                }
                kindByScope[sid] = e.text("kind") ?? ""
                labelByScope[sid] = e.text("label") ?? ""
                if let node = e.uint("node") { nodeByScope[sid] = UInt32(truncatingIfNeeded: node) }
                parentByScope[sid] = top
                startSeqByScope[sid] = e.seq
                orderedScopeIDs.append(sid)
                stack.append(sid)
                stacks[tid] = stack
            case "scopeEnd":
                let top = stack.last ?? 0
                guard let closed = e.int("closedScope"), closed == top, !stack.isEmpty else {
                    violations.append("scopeEnd mismatch at seq \(e.seq)")
                    violationSeqs.append(e.seq)
                    break
                }
                stack.removeLast()
                stacks[tid] = stack
                endSeqByScope[closed] = e.seq
                let newTop = stack.last ?? 0
                if e.scope != newTop {
                    violations.append("scopeEnd outer scope mismatch at seq \(e.seq)")
                    violationSeqs.append(e.seq)
                }
            default:
                let top = stack.last ?? 0
                if e.scope != top {
                    violations.append("event scope \(e.scope) != thread \(tid) active scope \(top) at seq \(e.seq)")
                    violationSeqs.append(e.seq)
                }
            }
        }
        for (tid, st) in stacks where !st.isEmpty {
            violations.append("unclosed scopes on thread \(tid) at slice end: \(st)")
            violationSeqs.append(events.last?.seq ?? 0)
        }
        for sid in orderedScopeIDs {
            var set: Set<Int> = [sid]
            var cur = sid
            var steps = 0
            while cur != 0 && steps < 128 {
                guard let parent = parentByScope[cur], parent != cur else { break }
                set.insert(parent)
                cur = parent
                steps += 1
            }
            ancestorsSetCache[sid] = set
        }
    }

    func parentScope(of id: Int) -> Int? { parentByScope[id] }

    func isDescendant(_ scope: Int, of ancestor: Int) -> Bool {
        if ancestor == 0 { return scope == 0 }
        if scope == ancestor { return true }
        if let cached = ancestorsSetCache[scope] { return cached.contains(ancestor) }
        return false
    }

    func ancestorScopes(of scope: Int) -> [Int] {
        var result: [Int] = []
        var current = scope
        var steps = 0
        while current != 0 && steps < 128 {
            result.append(current)
            guard let parent = parentByScope[current], parent != current else { break }
            current = parent
            steps += 1
        }
        return result
    }

    func hasEnclosingScope(_ scope: Int, label: String? = nil, kind: String? = nil) -> Bool {
        for id in ancestorScopes(of: scope) {
            if let label, labelByScope[id] == label { return true }
            if let kind, kindByScope[id] == kind { return true }
        }
        return false
    }

    func nearestScope(_ scope: Int, kinds: Set<String>) -> Int? {
        for id in ancestorScopes(of: scope) where kinds.contains(kindByScope[id] ?? "") {
            return id
        }
        return nil
    }

    func eventsInFamily(_ all: [IndTraceEvent], scope sid: Int) -> [IndTraceEvent] {
        all.filter { $0.scope != 0 && isDescendant($0.scope, of: sid) }
    }
}

final class IndLinkTimeline {
    private struct Change {
        var seq: Int
        var member: UInt32
        var kind: IndLinkKind
        var instanceID: UInt64
        var available: Bool
    }

    private var changes: [Change] = []
    private var cursor = 0
    private var cursorSeq: Int = Int.min
    private var currentState: [String: (instanceID: UInt64, kind: IndLinkKind, available: Bool)] = [:]

    init(events: [IndTraceEvent]) {
        for e in events where e.type == "linkChanged" {
            guard let member = e.uint("member"), member <= UInt32.max,
                  let kindRaw = e.text("linkKind"), let kind = IndLinkKind(rawValue: kindRaw),
                  let instanceID = e.uint("instanceID"), let available = e.flag("available") else { continue }
            changes.append(Change(seq: e.seq, member: UInt32(member), kind: kind, instanceID: instanceID, available: available))
        }
    }

    private func stateAt(seq targetSeq: Int) -> [String: (instanceID: UInt64, kind: IndLinkKind, available: Bool)] {
        if targetSeq < cursorSeq {
            cursor = 0
            cursorSeq = Int.min
            currentState.removeAll(keepingCapacity: true)
        }
        while cursor < changes.count && changes[cursor].seq <= targetSeq {
            let c = changes[cursor]
            cursor += 1
            let key = "\(c.member):\(c.kind.rawValue)"
            if let old = currentState[key], old.instanceID > c.instanceID { continue }
            currentState[key] = (c.instanceID, c.kind, c.available)
        }
        cursorSeq = targetSeq
        return currentState
    }

    func availableLinks(forPairFrom from: UInt32, to: UInt32, atSeq seq: Int) -> [IndAvailableLink] {
        let state = stateAt(seq: seq)
        var out: [IndAvailableLink] = []
        if from == 1 {
            for kind in IndLinkKind.allCases {
                if let entry = state["\(to):\(kind.rawValue)"], entry.available {
                    out.append(IndAvailableLink(peer: to, kind: kind, instanceID: entry.instanceID))
                }
            }
        } else {
            for kind in IndLinkKind.allCases {
                if let entry = state["\(from):\(kind.rawValue)"], entry.available {
                    out.append(IndAvailableLink(peer: 1, kind: kind, instanceID: entry.instanceID))
                }
            }
        }
        return out.sorted { $0.kind.priority < $1.kind.priority }
    }

    func currentInstanceID(member: UInt32, kind: IndLinkKind, atSeq seq: Int) -> UInt64 {
        stateAt(seq: seq)["\(member):\(kind.rawValue)"]?.instanceID ?? 1
    }
}

final class IndSliceView {
    let events: [IndTraceEvent]
    let scopes: IndScopeIndex
    let links: IndLinkTimeline
    var nodeCreatedOffset: [UInt32: Int64] = [:]
    var checkpoints: [String: Int] = [:]
    private var snapshotsByNode: [UInt32: [(seq: Int, scope: Int, snap: IndNodeSnapshot)]] = [:]
    private var lastSnapshotBySeqNode: [(seq: Int, node: UInt32, snap: IndNodeSnapshot)] = []
    private var snapshotSeqsSorted: [Int] = []
    private var byType: [String: [IndTraceEvent]] = [:]
    private var snapshotBySeq: [Int: IndNodeSnapshot] = [:]
    private var familyIndices: [Int: [Int]] = [:]
    private var familyCache: [Int: [IndTraceEvent]] = [:]
    private(set) var deliverScopesWithEstopLatch: [Int] = []
    private var itemIDBySeq: [Int: Int] = [:]
    private var bytesHexByItem: [Int: String] = [:]
    private var digestByItem: [Int: String] = [:]
    private var envResultByItem: [Int: Result<IndEnvelope, IndEnvelopeDecodeError>] = [:]
    private var lastItemIDSeen: Int = -1

    init(events: [IndTraceEvent]) {
        self.events = events
        self.scopes = IndScopeIndex(events: events)
        self.links = IndLinkTimeline(events: events)
        for (eventPosition, e) in events.enumerated() {
            byType[e.type, default: []].append(e)
            if e.type == "netWrite" || e.type == "netInject" {
                if let item = e.int("itemID") {
                    itemIDBySeq[e.seq] = item
                    if let hex = e.text("bytesHex") {
                        bytesHexByItem[item] = hex
                        let bytes = indHexToBytes(hex)
                        digestByItem[item] = indDigest(bytes)
                        envResultByItem[item] = IndEnvelopeCodec.decode(bytes)
                    }
                }
            } else if e.type == "netDeliver", let item = e.int("itemID") {
                itemIDBySeq[e.seq] = item
            }
            if e.type == "nodeCreated", let node = e.uint("node"), let offset = e.signed("deviceClockOffsetNs") {
                nodeCreatedOffset[UInt32(truncatingIfNeeded: node)] = offset
            }
            if e.type == "checkpoint", let name = e.text("checkpoint") {
                checkpoints[name] = e.seq
            }
            if e.type == "nodeState", let nodeRaw = e.uint("node"), nodeRaw <= UInt32.max,
               let snap = IndNodeSnapshot.fromTraceFields(e.fields) {
                let node = UInt32(nodeRaw)
                snapshotsByNode[node, default: []].append((e.seq, e.scope, snap))
                snapshotBySeq[e.seq] = snap
                lastSnapshotBySeqNode.append((e.seq, node, snap))
            }
            let familyRoot: Int
            if e.scope != 0 {
                familyRoot = e.scope
            } else if let cs = e.uint("causalScope"), cs > 0, cs <= UInt64(Int.max) {
                familyRoot = Int(cs)
            } else {
                familyRoot = 0
            }
            if familyRoot != 0 {
                var ancChain: [Int] = []
                var cur = familyRoot
                var steps = 0
                while cur != 0 && steps < 64 {
                    ancChain.append(cur)
                    guard let p = scopes.parentScope(of: cur), p != cur else { break }
                    cur = p
                    steps += 1
                }
                for anc in ancChain {
                    familyIndices[anc, default: []].append(eventPosition)
                }
            }
        }
        snapshotSeqsSorted = lastSnapshotBySeqNode.map(\.seq)
        var seenDeliverScope: Set<Int> = []
        for e in byType["safetyOutput"] ?? [] where e.text("kind") == "estopLatch" {
            // safetyOutput 直接在 deliver 作用域或嵌套一层内发出，找最近的 deliver 祖先
            var cur = e.scope
            var steps = 0
            while cur != 0 && steps < 16 {
                if scopes.kindByScope[cur] == "deliver" {
                    if seenDeliverScope.insert(cur).inserted { deliverScopesWithEstopLatch.append(cur) }
                    break
                }
                guard let p = scopes.parentScope(of: cur) else { break }
                cur = p
                steps += 1
            }
        }
        deliverScopesWithEstopLatch.sort()
    }

    func eventsOfType(_ type: String) -> [IndTraceEvent] { byType[type] ?? [] }
    func familyEventsCached(_ sid: Int) -> [IndTraceEvent] {
        if let c = familyCache[sid] { return c }
        let built = (familyIndices[sid] ?? []).map { events[$0] }
        familyCache[sid] = built
        return built
    }
    func snapshotAtSeq(_ seq: Int) -> IndNodeSnapshot? { snapshotBySeq[seq] }
    func envelopeFor(_ e: IndTraceEvent) -> IndEnvelope? {
        guard let item = itemIDBySeq[e.seq], let r = envResultByItem[item], case .success(let env) = r else { return nil }
        return env
    }
    func envelopeResult(for e: IndTraceEvent) -> Result<IndEnvelope, IndEnvelopeDecodeError>? {
        guard let item = itemIDBySeq[e.seq] else { return nil }
        return envResultByItem[item]
    }
    func bytesHexString(for e: IndTraceEvent) -> String? {
        guard let item = itemIDBySeq[e.seq] else { return nil }
        return bytesHexByItem[item]
    }
    func digestFor(_ e: IndTraceEvent) -> String? {
        guard let item = itemIDBySeq[e.seq] else { return nil }
        return digestByItem[item]
    }
    func familyEvents(_ sid: Int) -> [IndTraceEvent] { familyEventsCached(sid) }

    func snapshotsForNode(atCheckpoint name: String) -> [UInt32: IndNodeSnapshot] {
        guard let cpSeq = checkpoints[name], let cpEvent = events.first(where: { $0.seq == cpSeq }) else { return [:] }
        let sid = cpEvent.scope
        var result: [UInt32: IndNodeSnapshot] = [:]
        for (node, list) in snapshotsByNode {
            for item in list where item.seq > cpSeq && (sid == 0 || item.scope == sid) {
                result[node] = item.snap
            }
        }
        return result
    }

    func checkpointSeq(_ name: String) -> Int? { checkpoints[name] }

    func lastSnapshots() -> [UInt32: IndNodeSnapshot] {
        var result: [UInt32: IndNodeSnapshot] = [:]
        for (node, list) in snapshotsByNode { if let last = list.last { result[node] = last.snap } }
        return result
    }

    func expectedClock(_ simTimeNs: UInt64, offset: Int64) -> UInt64? {
        let sum = Int64(bitPattern: simTimeNs) &+ offset
        guard sum >= 0 else { return nil }
        return UInt64(sum)
    }

    func snapshotAfterDelivery(_ deliverEvent: IndTraceEvent) -> IndNodeSnapshot? {
        guard let nodeRaw = deliverEvent.uint("to"), nodeRaw <= UInt32.max else { return nil }
        let node = UInt32(nodeRaw)
        guard let list = snapshotsByNode[node] else { return nil }
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].seq <= deliverEvent.seq { lo = mid + 1 } else { hi = mid }
        }
        let sid = deliverEvent.scope
        let endSeq = scopes.endSeqByScope[sid] ?? Int.max
        var idx = lo
        while idx < list.count && list[idx].seq <= endSeq {
            if list[idx].scope == sid || scopes.isDescendant(list[idx].scope, of: sid) {
                // 必须是 recipient 自己的 afterDeliver 快照（直接位于该 deliver 作用域内）
                if list[idx].scope == sid { return list[idx].snap }
            }
            idx += 1
        }
        return nil
    }

    func lastSnapshotBefore(node: UInt32, seq: Int) -> IndNodeSnapshot? {
        var lo = 0, hi = snapshotSeqsSorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if snapshotSeqsSorted[mid] < seq { lo = mid + 1 } else { hi = mid }
        }
        var idx = lo - 1
        while idx >= 0 {
            if lastSnapshotBySeqNode[idx].node == node { return lastSnapshotBySeqNode[idx].snap }
            idx -= 1
        }
        return nil
    }

    func directDecisions(_ sid: Int) -> [IndTraceEvent] { familyEvents(sid).filter { $0.type == "msgDecision" && $0.scope == sid } }

    func decisionsInScope(_ sid: Int) -> [IndTraceEvent] {
        familyEvents(sid).filter { $0.type == "msgDecision" }
    }

    func safetyInScope(_ sid: Int, kind: String? = nil) -> [IndTraceEvent] {
        familyEvents(sid).filter { $0.type == "safetyOutput" && (kind == nil || $0.text("kind") == kind) }
    }

    func writesInScope(_ sid: Int) -> [IndTraceEvent] {
        familyEvents(sid).filter { $0.type == "netWrite" }
    }
}

enum IndGlobalRules {
    static let allIDs = [
        "G-SCOPE-INTEGRITY",
        "G-CLOCK-CONSISTENCY",
        "G-NET-ACCOUNTING",
        "G-NET-DELIVERY-INTEGRITY",
        "G-ESTOP-ONCE-PER-INCIDENT",
        "G-ESTOP-SAFETY-FIRST",
        "G-ESTOP-LATCH-MONOTONIC",
        "G-RESET-LOCAL-ONLY",
        "G-SAFETY-SNAPSHOT-CONSISTENT",
        "G-NO-ENABLED-WHILE-ESTOP",
        "G-REMOTE-NEVER-ENABLES",
        "G-NO-READY-WHILE-ESTOP-OR-UNASSIGNED",
        "G-FRESHNESS-ONLY-VALID-PROOF",
        "G-DEDUP-LATE-CONSISTENCY",
        "G-DEDUP-ONE-APPLIED-PER-KEY",
        "G-REVISION-MONOTONIC",
        "G-ROOMLINKS-MATCH-LINKS",
        "G-ROBOT-REPORT-LOCAL-ONLY",
        "G-ROUTE-CRITICAL-AND-PRIORITY",
        "G-ESTOP-VALID-ORIGIN-ON-DELIVER",
        "G-HANDSHAKE-SINGLE-RECIPIENT",
        "G-ESTOP-INCIDENT-WRITE-AFTER-LATCH",
        "G-STALE-ATTACHMENT-REJECTED",
    ]

    static func evaluate(_ ruleID: String, view: IndSliceView, ctx: IndRuleContext) -> IndRuleResult? {
        switch ruleID {
        case "G-SCOPE-INTEGRITY": return scopeIntegrity(view)
        case "G-CLOCK-CONSISTENCY": return clockConsistency(view)
        case "G-NET-ACCOUNTING": return netAccounting(view)
        case "G-NET-DELIVERY-INTEGRITY": return netDeliveryIntegrity(view)
        case "G-ESTOP-ONCE-PER-INCIDENT": return estopOnce(view)
        case "G-ESTOP-SAFETY-FIRST": return estopSafetyFirst(view)
        case "G-ESTOP-LATCH-MONOTONIC": return estopLatchMonotonic(view)
        case "G-RESET-LOCAL-ONLY": return resetLocalOnly(view)
        case "G-SAFETY-SNAPSHOT-CONSISTENT": return snapshotConsistent(view)
        case "G-NO-ENABLED-WHILE-ESTOP": return noEnabledWhileEstop(view)
        case "G-REMOTE-NEVER-ENABLES": return remoteNeverEnables(view)
        case "G-NO-READY-WHILE-ESTOP-OR-UNASSIGNED": return noReadyWhileEstopOrUnassigned(view)
        case "G-FRESHNESS-ONLY-VALID-PROOF": return freshnessProof(view, ctx: ctx)
        case "G-DEDUP-LATE-CONSISTENCY": return dedupLateConsistency(view)
        case "G-DEDUP-ONE-APPLIED-PER-KEY": return dedupOneApplied(view)
        case "G-REVISION-MONOTONIC": return revisionMonotonic(view)
        case "G-ROOMLINKS-MATCH-LINKS": return roomLinksMatch(view)
        case "G-ROBOT-REPORT-LOCAL-ONLY": return robotReportLocalOnly(view)
        case "G-ROUTE-CRITICAL-AND-PRIORITY": return routeCriticalAndPriority(view)
        case "G-ESTOP-VALID-ORIGIN-ON-DELIVER": return estopValidOriginOnDeliver(view)
        case "G-HANDSHAKE-SINGLE-RECIPIENT": return handshakeSingleRecipient(view)
        case "G-ESTOP-INCIDENT-WRITE-AFTER-LATCH": return estopIncidentWriteAfterLatch(view)
        case "G-STALE-ATTACHMENT-REJECTED": return staleAttachmentRejected(view)
        default: return nil
        }
    }

    private static func scopeIntegrity(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-SCOPE-INTEGRITY"
        let errors = view.eventsOfType("traceStructureError")
        if !view.scopes.violations.isEmpty || !errors.isEmpty {
            return .fail(id, "scope/trace structure violations: \((view.scopes.violations + errors.map { $0.text("reason") ?? "traceStructureError" }).prefix(4))",
                         seqs: Array(view.scopes.violationSeqs.prefix(10)) + errors.prefix(4).map(\.seq))
        }
        return .pass(id, "scope nesting and closure valid (\(view.scopes.orderedScopeIDs.count) scopes)")
    }

    private static func clockConsistency(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-CLOCK-CONSISTENCY"
        var prevSimByThread: [UInt64: UInt64] = [:]
        var lastDeviceByThreadNode: [String: UInt64] = [:]
        for e in view.events {
            let tid = e.uint("thread") ?? 0
            if let prev = prevSimByThread[tid], e.simTimeNs < prev {
                return .fail(id, "simTimeNs decreased on thread \(tid) at seq \(e.seq): \(e.simTimeNs) < \(prev)", seqs: [e.seq])
            }
            prevSimByThread[tid] = e.simTimeNs
            if let nodeRaw = e.uint("node"), nodeRaw <= UInt32.max, let dc = e.uint("deviceClockNs") {
                let node = UInt32(nodeRaw)
                let deviceKey = "\(tid):\(node)"
                if let last = lastDeviceByThreadNode[deviceKey], dc < last {
                    return .fail(id, "deviceClockNs decreased on thread \(tid) node \(node) at seq \(e.seq)", seqs: [e.seq])
                }
                lastDeviceByThreadNode[deviceKey] = dc
                if let offset = view.nodeCreatedOffset[node], view.expectedClock(e.simTimeNs, offset: offset) != dc {
                    return .fail(id, "deviceClockNs != simTimeNs + offset on node \(node) at seq \(e.seq): \(dc) vs sim \(e.simTimeNs) offset \(offset)", seqs: [e.seq])
                }
            }
            if e.type == "netDeliver" {
                guard let sentSim = e.uint("sentSimTimeNs"), let recvSim = e.uint("recvSimTimeNs"),
                      let sentDC = e.uint("sentDeviceClockNs"), let recvDC = e.uint("recvDeviceClockNs"),
                      let from = e.uint("from"), let to = e.uint("to") else {
                    return .fail(id, "netDeliver missing timestamp fields at seq \(e.seq)", seqs: [e.seq])
                }
                guard sentSim <= recvSim, recvSim == e.simTimeNs else {
                    return .fail(id, "netDeliver timing inversion at seq \(e.seq)", seqs: [e.seq])
                }
                if let toOffset = view.nodeCreatedOffset[UInt32(truncatingIfNeeded: to)],
                   view.expectedClock(e.simTimeNs, offset: toOffset) != recvDC {
                    return .fail(id, "netDeliver recvDeviceClockNs mismatch at seq \(e.seq)", seqs: [e.seq])
                }
                if let fromOffset = view.nodeCreatedOffset[UInt32(truncatingIfNeeded: from)],
                   view.expectedClock(sentSim, offset: fromOffset) != sentDC {
                    return .fail(id, "netDeliver sentDeviceClockNs mismatch at seq \(e.seq)", seqs: [e.seq])
                }
            }
        }
        return .pass(id, "simulation and per-device monotonic clocks consistent (\(view.events.count) events)")
    }

    private static func netAccounting(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-NET-ACCOUNTING"
        var outcomesByItem: [Int: [IndTraceEvent]] = [:]
        var scheduledByItem: [Int: Int] = [:]
        var accountedByItem: [Int: Int] = [:]
        var seenCopyKeys: Set<String> = []
        var immediateZeroWrites = 0
        var immediateDrops = 0
        var lastSnapshotPending: Int?
        var injectItems: Set<Int> = []

        for e in view.events {
            switch e.type {
            case "netWrite":
                guard let item = e.int("itemID") else { return .fail(id, "netWrite missing itemID", seqs: [e.seq]) }
                if scheduledByItem[item] != nil { return .fail(id, "duplicate netWrite itemID \(item)", seqs: [e.seq]) }
                scheduledByItem[item] = 0
            case "netWriteOutcome":
                guard let item = e.int("itemID"), scheduledByItem[item] != nil, let copies = e.uint("scheduledCopies"), copies <= 100_000 else {
                    return .fail(id, "orphan or bad netWriteOutcome at seq \(e.seq)", seqs: [e.seq])
                }
                outcomesByItem[item, default: []].append(e)
                scheduledByItem[item] = Int(copies)
                if copies == 0 { immediateZeroWrites += 1 }
            case "netInject":
                guard let item = e.int("itemID") else { return .fail(id, "netInject missing itemID", seqs: [e.seq]) }
                injectItems.insert(item)
                scheduledByItem[item, default: 0] += 1
            case "netDeliver":
                guard let item = e.int("itemID"), let copy = e.uint("copyIndex") else {
                    return .fail(id, "netDeliver missing itemID/copyIndex at seq \(e.seq)", seqs: [e.seq])
                }
                let key = "\(item):\(copy)"
                if seenCopyKeys.contains(key) { return .fail(id, "same (itemID,copyIndex) delivered/dropped twice: \(key)", seqs: [e.seq]) }
                seenCopyKeys.insert(key)
                accountedByItem[item, default: 0] += 1
            case "netDrop":
                guard let item = e.int("itemID") else { return .fail(id, "netDrop missing itemID at seq \(e.seq)", seqs: [e.seq]) }
                if let copy = e.uint("copyIndex") {
                    let key = "\(item):\(copy)"
                    if seenCopyKeys.contains(key) { return .fail(id, "duplicate copy drop \(key)", seqs: [e.seq]) }
                    seenCopyKeys.insert(key)
                    accountedByItem[item, default: 0] += 1
                } else {
                    immediateDrops += 1
                }
            case "queueSnapshot":
                if let pending = e.int("pendingCopies") { lastSnapshotPending = pending }
            default:
                break
            }
        }

        for (item, list) in outcomesByItem where list.count != 1 {
            return .fail(id, "item \(item) has \(list.count) netWriteOutcome entries", seqs: list.map(\.seq))
        }
        for e in view.events where e.type == "netWrite" {
            guard let item = e.int("itemID") else { continue }
            if outcomesByItem[item] == nil {
                return .fail(id, "netWrite item \(item) has no netWriteOutcome", seqs: [e.seq])
            }
        }
        if immediateDrops != immediateZeroWrites {
            return .fail(id, "immediate netDrop count \(immediateDrops) != zero-schedule outcomes \(immediateZeroWrites)")
        }
        for (item, acc) in accountedByItem where acc > (scheduledByItem[item] ?? -1) {
            return .fail(id, "item \(item) accounted copies \(acc) exceed scheduled \(scheduledByItem[item] ?? -1)")
        }
        let totalScheduled = scheduledByItem.values.reduce(0, +)
        let totalAccounted = accountedByItem.values.reduce(0, +)
        guard let pending = lastSnapshotPending else {
            return .unverified(id, "scenario slice has no queueSnapshot at end")
        }
        if totalScheduled - totalAccounted != pending {
            return .fail(id, "packet conservation mismatch: scheduled \(totalScheduled) - accounted \(totalAccounted) != pending \(pending)")
        }
        _ = injectItems
        return .pass(id, "packet conservation exact (scheduled \(totalScheduled), delivered/dropped \(totalAccounted), still queued \(pending))")
    }

    private static func netDeliveryIntegrity(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-NET-DELIVERY-INTEGRITY"
        var writesByItem: [Int: IndTraceEvent] = [:]
        var injectByItem: [Int: IndTraceEvent] = [:]
        for e in view.events {
            if e.type == "netWrite" {
                if let item = e.int("itemID") { writesByItem[item] = e }
                if let hex = e.text("bytesHex"), let digest = e.text("payloadDigest") {
                    let computedDigest: String
                    let byteLen: Int
                    let decoded: Result<IndEnvelope, IndEnvelopeDecodeError>
                    if let cachedDigest = view.digestFor(e), let cachedEnv = view.envelopeResult(for: e) {
                        computedDigest = cachedDigest
                        byteLen = hex.utf8.count / 2
                        decoded = cachedEnv
                    } else {
                        let bytes = indHexToBytes(hex)
                        computedDigest = indDigest(bytes)
                        byteLen = bytes.count
                        decoded = IndEnvelopeCodec.decode(bytes)
                    }
                    if computedDigest != digest {
                        return .fail(id, "netWrite payloadDigest != digest(bytes) at seq \(e.seq)", seqs: [e.seq])
                    }
                    if let byteCount = e.uint("byteCount"), byteCount != UInt64(byteLen) {
                        return .fail(id, "netWrite byteCount mismatch at seq \(e.seq)", seqs: [e.seq])
                    }
                    if case .success(let env) = decoded {
                        if let msgKind = e.text("msgKind"), msgKind != env.kind.label {
                            return .fail(id, "netWrite msgKind \(msgKind) != decoded \(env.kind.label) at seq \(e.seq)", seqs: [e.seq])
                        }
                        if let hint = e.flag("criticalHint"), hint != env.kind.isCritical {
                            return .fail(id, "netWrite criticalHint misclassified for \(env.kind.label) at seq \(e.seq)", seqs: [e.seq])
                        }
                    }
                }
            } else if e.type == "netInject" {
                if let item = e.int("itemID") { injectByItem[item] = e }
            } else if e.type == "netDeliver" {
                guard let item = e.int("itemID"), let hex = view.bytesHexString(for: e),
                      let from = e.uint("from"), let to = e.uint("to"),
                      let kind = e.text("linkKind"), let inst = e.uint("linkInstanceID") else {
                    return .fail(id, "netDeliver missing required fields at seq \(e.seq)", seqs: [e.seq])
                }
                let sourceKind = e.text("sourceKind") ?? "write"
                let source: IndTraceEvent?
                if sourceKind == "inject" { source = injectByItem[item] } else { source = writesByItem[item] }
                guard let source, source.seq < e.seq else {
                    return .fail(id, "netDeliver at seq \(e.seq) has missing or later source itemID \(item)", seqs: [e.seq])
                }
                if source.text("bytesHex") != hex {
                    return .fail(id, "netDeliver bytes differ from source at seq \(e.seq)", seqs: [e.seq, source.seq])
                }
                if let pd = e.text("payloadDigest"), pd != (view.digestFor(e) ?? indDigest(indHexToBytes(hex))) {
                    return .fail(id, "netDeliver payloadDigest mismatch at seq \(e.seq)", seqs: [e.seq])
                }
                if source.text("linkKind") != kind || source.uint("linkInstanceID") != inst {
                    return .fail(id, "netDeliver link/instance differs from source at seq \(e.seq)", seqs: [e.seq, source.seq])
                }
                let expectedFrom = source.uint("node") ?? 0
                let expectedTo = sourceKind == "inject" ? (source.uint("target") ?? 0) : (source.uint("to") ?? 0)
                if from != expectedFrom || to != expectedTo {
                    return .fail(id, "netDeliver endpoints differ from source at seq \(e.seq)", seqs: [e.seq, source.seq])
                }
            }
        }
        return .pass(id, "every delivery matches its source write/inject bytes, endpoints and link")
    }

    private static func estopOnce(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ESTOP-ONCE-PER-INCIDENT"
        var counts: [String: Int] = [:]
        var totalByNode: [UInt32: Int] = [:]
        var lastReportedApplyByNode: [UInt32: Int] = [:]
        for e in view.events {
            if e.type == "safetyOutput", e.text("kind") == "estopLatch" {
                guard let node = e.uint("node"), let incidentID = e.text("incidentID"), !incidentID.isEmpty else {
                    return .fail(id, "estopLatch missing node/incidentID at seq \(e.seq)", seqs: [e.seq])
                }
                let key = "\(node):\(incidentID)"
                counts[key, default: 0] += 1
                if counts[key]! > 1 {
                    return .fail(id, "incident \(incidentID) executed local latch \(counts[key]!) times on node \(node)", seqs: [e.seq])
                }
                totalByNode[UInt32(truncatingIfNeeded: node)] = (totalByNode[UInt32(truncatingIfNeeded: node)] ?? 0) + 1
            } else if e.type == "nodeState" {
                if let node = e.uint("node"), let apply = e.int("estopApplyTotal") {
                    lastReportedApplyByNode[UInt32(truncatingIfNeeded: node)] = apply
                }
            }
        }
        for (node, total) in totalByNode where lastReportedApplyByNode[node] != total {
            return .fail(id, "node \(node) endpoint estopApplyTotal \(lastReportedApplyByNode[node] ?? -1) != trace count \(total)")
        }
        return .pass(id, "each distinct incident executes local latch at most once (\(counts.count) distinct latch records)")
    }

    private static func estopSafetyFirst(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ESTOP-SAFETY-FIRST"
        // 1) 发起端：originTrigger 所在作用域内，失能→锁存→中止全部先于任何网络写或阻塞写入口
        for milestone in view.eventsOfType("estopMilestone") where milestone.text("stage") == "originTrigger" {
            let sid = milestone.scope
            let family = view.familyEvents(sid)
            let incidentID = milestone.text("incidentID")
            let disable = family.first { $0.type == "safetyOutput" && $0.text("kind") == "disable" && $0.seq > milestone.seq }
            let latch = family.first { $0.type == "safetyOutput" && $0.text("kind") == "estopLatch" && $0.text("incidentID") == incidentID && $0.seq > milestone.seq }
            let abort = family.first { $0.type == "safetyOutput" && $0.text("kind") == "abortMatch" && $0.seq > milestone.seq }
            let localLatched = family.first { $0.type == "estopMilestone" && $0.text("stage") == "localLatched" && $0.seq > milestone.seq }
            guard let disable, let latch, let abort, let localLatched else {
                return .fail(id, "origin trigger at seq \(milestone.seq) missing local disable/latch/abort milestones before return", seqs: [milestone.seq])
            }
            if !(disable.seq < latch.seq && latch.seq < abort.seq && latch.seq < localLatched.seq) {
                return .fail(id, "origin local safety order wrong at seq \(milestone.seq): disable \(disable.seq), latch \(latch.seq), abort \(abort.seq)", seqs: [disable.seq, latch.seq, abort.seq])
            }
            let firstNet = family.filter { $0.type == "netWrite" || $0.type == "netBlockStart" }.map(\.seq).min()
            if let firstNet, !(abort.seq < firstNet && localLatched.seq < firstNet) {
                return .fail(id, "origin network write/block started before local safety completed (seq \(firstNet) <= \(max(abort.seq, localLatched.seq)))", seqs: [latch.seq, firstNet])
            }
        }

        // 2) 接收端：每次投递作用域内若执行了新急停锁存，则本机三件套必须全部先于该投递作用域内的任何网络写/转发
        for scopeID in view.deliverScopesWithEstopLatch {
            let family = view.familyEvents(scopeID)
            let latches = family.filter { $0.type == "safetyOutput" && $0.text("kind") == "estopLatch" }
            guard !latches.isEmpty else { continue }
            for latch in latches {
                guard let incidentID = latch.text("incidentID"),
                      let received = family.first(where: { $0.type == "estopMilestone" && $0.text("stage") == "received" && $0.text("incidentID") == incidentID && $0.seq < latch.seq }),
                      family.contains(where: { $0.type == "safetyOutput" && $0.text("kind") == "disable" && $0.seq >= received.seq && $0.seq < latch.seq }),
                      let abort = family.first(where: { $0.type == "safetyOutput" && $0.text("kind") == "abortMatch" && $0.seq > latch.seq }) else {
                    return .fail(id, "inbound latch at seq \(latch.seq) lacks received→disable→latch→abort sequence in scope", seqs: [latch.seq])
                }
                _ = received
                let sameIncWrites = family.compactMap { w -> Int? in
                    guard w.type == "netWrite", let env = view.envelopeFor(w), env.kind == .emergency,
                          case .incident(let inc, _) = env.payload, inc.canonicalString == incidentID else { return nil }
                    return w.seq
                }.min()
                let sameIncBlocks = family.filter { $0.type == "netBlockStart" && $0.seq > abort.seq }.map(\.seq).min()
                let firstRelevantNet = [sameIncWrites, sameIncBlocks].compactMap { $0 }.min()
                if let firstRelevantNet, !(abort.seq < firstRelevantNet) {
                    return .fail(id, "inbound emergency latched at \(latch.seq) but incident relay/write at \(firstRelevantNet) happened before safety bundle finished", seqs: [received.seq, latch.seq, abort.seq, firstRelevantNet])
                }
            }
        }
        return .pass(id, "local disable→estopLatch→abort strictly precedes all network writes/blocks on origin and receiver")
    }

    private static func estopLatchMonotonic(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ESTOP-LATCH-MONOTONIC"
        var latchedByNode: [UInt32: Bool] = [:]
        for e in view.events {
            if e.type == "safetyOutput" {
                guard let nodeRaw = e.uint("node"), nodeRaw <= UInt32.max else { continue }
                let node = UInt32(nodeRaw)
                switch e.text("kind") {
                case "estopLatch": latchedByNode[node] = true
                case "localEstopReset":
                    guard view.scopes.hasEnclosingScope(e.scope, label: "localManualEstopReset") else {
                        return .fail(id, "localEstopReset outside localManualEstopReset action scope at seq \(e.seq)", seqs: [e.seq])
                    }
                    latchedByNode[node] = false
                default: break
                }
            } else if e.type == "nodeState" {
                guard let nodeRaw = e.uint("node"), let snap = view.snapshotAtSeq(e.seq) else { continue }
                let node = UInt32(nodeRaw)
                if snap.estopLatched != (latchedByNode[node] ?? false) {
                    return .fail(id, "nodeState.estopLatched=\(snap.estopLatched) disagrees with local safety endpoint latch at seq \(e.seq)", seqs: [e.seq])
                }
            }
        }
        // SUT 自报急停位也不得在非人工复位作用域从 true 变 false
        var sutLatchedByNode: [UInt32: Bool] = [:]
        for e in view.eventsOfType("nodeState") {
            guard let nodeRaw = e.uint("node") else { continue }
            let node = UInt32(truncatingIfNeeded: nodeRaw)
            let cur = e.flag("sutEstopLatched") ?? false
            if sutLatchedByNode[node] == true && cur == false {
                if !view.scopes.hasEnclosingScope(e.scope, label: "localManualEstopReset") {
                    return .fail(id, "SUT estopLatched cleared at seq \(e.seq) without local manual reset", seqs: [e.seq])
                }
            }
            sutLatchedByNode[node] = cur
        }
        return .pass(id, "local estop latch monotonic except explicit local manual reset")
    }

    private static func resetLocalOnly(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-RESET-LOCAL-ONLY"
        for scopeID in view.scopes.orderedScopeIDs where view.scopes.labelByScope[scopeID] == "localManualEstopReset" {
            let family = view.familyEvents(scopeID)
            let writes = family.filter { $0.type == "netWrite" }
            if !writes.isEmpty {
                return .fail(id, "local manual estop reset emitted \(writes.count) network packets", seqs: writes.prefix(5).map(\.seq))
            }
            if let enable = family.first(where: { $0.type == "safetyOutput" && $0.text("kind") == "enable" }) {
                return .fail(id, "local manual estop reset emitted enable safety output", seqs: [enable.seq])
            }
            if let latch = family.first(where: { $0.type == "safetyOutput" && $0.text("kind") == "estopLatch" }) {
                return .fail(id, "estopLatch re-executed inside manual reset scope", seqs: [latch.seq])
            }
        }
        return .pass(id, "local manual estop reset is purely local: zero network writes, zero enable, zero re-latch")
    }

    private static func snapshotConsistent(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-SAFETY-SNAPSHOT-CONSISTENT"
        var enabledByNode: [UInt32: Bool] = [:]
        for e in view.events {
            if e.type == "safetyOutput" {
                guard let nodeRaw = e.uint("node") else { continue }
                let node = UInt32(truncatingIfNeeded: nodeRaw)
                if e.text("kind") == "enable" { enabledByNode[node] = true }
                if e.text("kind") == "disable" { enabledByNode[node] = false }
            } else if e.type == "nodeState" {
                guard let nodeRaw = e.uint("node"), view.snapshotAtSeq(e.seq) != nil else {
                    return .fail(id, "unparseable nodeState snapshot at seq \(e.seq)")
                }
                let node = UInt32(truncatingIfNeeded: nodeRaw)
                let enabled = e.flag("localEnabled") ?? false
                if enabled != (enabledByNode[node] ?? false) {
                    return .fail(id, "snapshot localEnabled \(enabled) != local endpoint enabled \(enabledByNode[node] ?? false) at seq \(e.seq)", seqs: [e.seq])
                }
            }
        }
        return .pass(id, "snapshot localEnabled matches recorded local safety commands")
    }

    private static func noEnabledWhileEstop(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-NO-ENABLED-WHILE-ESTOP"
        for e in view.events {
            if e.type == "nodeState", e.flag("localEnabled") == true && e.flag("estopLatched") == true {
                return .fail(id, "robot enabled while emergency latched at seq \(e.seq)", seqs: [e.seq])
            }
            if e.type == "safetyOutput", e.text("kind") == "enable", e.flag("latchedAfter") == true {
                return .fail(id, "enable safety output after estop latch at seq \(e.seq)", seqs: [e.seq])
            }
        }
        return .pass(id, "never enabled while emergency latched")
    }

    private static func remoteNeverEnables(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-REMOTE-NEVER-ENABLES"
        for e in view.eventsOfType("safetyOutput") where e.text("kind") == "enable" {
            if view.scopes.hasEnclosingScope(e.scope, kind: "deliver") || view.scopes.hasEnclosingScope(e.scope, kind: "linkEvent") {
                return .fail(id, "enable emitted synchronously inside network/link handling scope at seq \(e.seq)", seqs: [e.seq])
            }
        }
        return .pass(id, "no enable safety output originates from inbound packet or link-event scope")
    }

    private static func noReadyWhileEstopOrUnassigned(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-NO-READY-WHILE-ESTOP-OR-UNASSIGNED"
        for e in view.eventsOfType("nodeState") {
            let isReady = e.flag("isReady") ?? false
            let latched = (e.flag("estopLatched") ?? false) || (e.flag("sutEstopLatched") ?? false)
            let stationWrap = IndStrict.optionalInt(e.fields, "station")
            let hasStation = (stationWrap ?? nil) != nil
            if isReady && latched {
                return .fail(id, "isReady == true while estop latched at seq \(e.seq)", seqs: [e.seq])
            }
            if isReady && !hasStation {
                return .fail(id, "isReady == true while unassigned (station nil) at seq \(e.seq)", seqs: [e.seq])
            }
        }
        return .pass(id, "Ready never coexists with estop latch or unassigned station")
    }

    private static func freshnessProof(_ view: IndSliceView, ctx: IndRuleContext) -> IndRuleResult {
        let id = "G-FRESHNESS-ONLY-VALID-PROOF"
        var issuedHb: [UInt32: [UInt64: [UInt64: UInt64]]] = [:]
        for e in view.eventsOfType("netWrite") {
            guard let nodeRaw = e.uint("node"), let env = view.envelopeFor(e),
                  case .heartbeat(let hb) = env.payload else { continue }
            let node = UInt32(truncatingIfNeeded: nodeRaw)
            if issuedHb[node]?[hb.attachmentID]?[hb.sequence] == nil {
                issuedHb[node, default: [:]][hb.attachmentID, default: [:]][hb.sequence] = e.uint("deviceClockNs") ?? 0
            }
        }

        var hostAttachmentOnMember: [UInt32: UInt64] = [:]
        var lastSeenSnap: [UInt32: IndNodeSnapshot] = [:]
        var hbHighWater: [UInt32: UInt64] = [:]
        var hbHighWaterAtt: [UInt32: UInt64] = [:]
        let proofLifetime = ctx.timings.proofLifetimeNs

        for e in view.events {
            if e.type == "msgDecision", e.text("decision") == "joinAccepted", let nodeRaw = e.uint("node"), let att = e.uint("attachmentID") {
                hostAttachmentOnMember[UInt32(truncatingIfNeeded: nodeRaw)] = att
            }
            if e.type == "nodeState", let snap = view.snapshotAtSeq(e.seq) {
                lastSeenSnap[snap.memberID] = snap
                continue
            }
            guard e.type == "netDeliver" else { continue }
            guard let toRaw = e.uint("to"), toRaw <= UInt32.max else { continue }
            let to = UInt32(toRaw)
            guard let prevSnap = lastSeenSnap[to] else { continue }
            let post = view.snapshotAfterDelivery(e) ?? prevSnap
            let decoded: Result<IndEnvelope, IndEnvelopeDecodeError> = view.envelopeResult(for: e) ?? .failure(.truncated)
            let from = e.uint("from") ?? 0

            var expectedFresh = false
            var isJoinAcceptProof = false
            if to > 1, case .success(let env) = decoded, env.kind == .heartbeat, case .heartbeat(let hb) = env.payload {
                if from == 1, env.key.senderID == 1, let hostAtt = hostAttachmentOnMember[to], env.key.attachmentID == hostAtt {
                    let hw = hbHighWaterAtt[to] == hostAtt ? (hbHighWater[to] ?? 0) : 0
                    let seqFresh = hb.sequence > hw
                    hbHighWater[to] = max(hw, hb.sequence)
                    hbHighWaterAtt[to] = hostAtt
                    if seqFresh && prevSnap.stage == "inRoom",
                       hb.attachmentID == env.key.attachmentID,
                       hb.echoAttachmentID == prevSnap.attachmentID,
                       let echoSeq = hb.echoSequence,
                       let issuedNs = issuedHb[to]?[prevSnap.attachmentID]?[echoSeq],
                       let recvDC = e.uint("recvDeviceClockNs"), recvDC >= issuedNs,
                       recvDC - issuedNs <= proofLifetime {
                        expectedFresh = true
                    }
                }
            } else if to > 1, case .success(let env) = decoded, env.kind == .joinAccept, prevSnap.stage == "joining" {
                isJoinAcceptProof = post.lastFreshHostLocalNs != nil
                expectedFresh = isJoinAcceptProof
            }

            if to == 1 { continue }
            let lastFreshChanged: Bool = post.lastFreshHostLocalNs != prevSnap.lastFreshHostLocalNs
            if let newLF = post.lastFreshHostLocalNs, let oldLF = prevSnap.lastFreshHostLocalNs, newLF < oldLF {
                return .fail(id, "lastFreshHostLocalNs regressed on member \(to) at seq \(e.seq)", seqs: [e.seq])
            }
            let freshCountDelta = post.freshHeartbeatCount - prevSnap.freshHeartbeatCount
            let refreshed = lastFreshChanged || freshCountDelta > 0

            if isJoinAcceptProof {
                guard let newLF = post.lastFreshHostLocalNs, let recvDC = e.uint("recvDeviceClockNs"),
                      absDiffLE1(newLF, recvDC), freshCountDelta == 0 else {
                    return .fail(id, "joinAccept freshness proof mismatch at seq \(e.seq)", seqs: [e.seq])
                }
            } else if refreshed {
                guard expectedFresh, freshCountDelta > 0, lastFreshChanged, let newLF = post.lastFreshHostLocalNs,
                      let recvDC = e.uint("recvDeviceClockNs"), absDiffLE1(newLF, recvDC) else {
                    return .fail(id, "presence refreshed by non-fresh heartbeat/ordinary packet at seq \(e.seq)", seqs: [e.seq])
                }
            } else if expectedFresh {
                return .fail(id, "valid fresh bidirectional heartbeat proof did not refresh lastFresh at seq \(e.seq)", seqs: [e.seq])
            }

            let decisions = view.directDecisions(e.scope).filter { $0.text("decision") == "freshHeartbeat" && $0.uint("node") == UInt64(to) }
            if decisions.count != (freshCountDelta > 0 ? 1 : 0) {
                return .fail(id, "freshHeartbeat decision count \(decisions.count) disagrees with freshHeartbeatCount delta \(freshCountDelta) at seq \(e.seq)", seqs: decisions.map(\.seq) + [e.seq])
            }
        }
        return .pass(id, "only fresh bidirectional heartbeat proofs and initial joinAccept refresh online proof")
    }

    private static func absDiffLE1(_ a: UInt64, _ b: UInt64) -> Bool {
        return a >= b ? (a - b) <= 1 : (b - a) <= 1
    }

    private static func dedupLateConsistency(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-DEDUP-LATE-CONSISTENCY"
        var seenDigestByKeyNode: [String: String] = [:]
        for e in view.eventsOfType("netDeliver") {
            guard let toRaw = e.uint("to"), toRaw <= UInt32.max,
                  case .success(let env)? = view.envelopeResult(for: e) else { continue }
            if env.kind == .emergency { continue }
            let key = "\(toRaw):\(env.key.canonicalString)"
            let digest = view.digestFor(e) ?? ""
            guard let prevSnap = view.lastSnapshotBefore(node: UInt32(truncatingIfNeeded: toRaw), seq: e.seq) else { continue }
            let post = view.snapshotAfterDelivery(e) ?? prevSnap
            let decisions = view.directDecisions(e.scope).filter { $0.uint("node") == toRaw }
            let decision = decisions.last?.text("decision") ?? ""

            if let seen = seenDigestByKeyNode[key] {
                if seen == digest {
                    if env.kind != .heartbeat, post.revision != prevSnap.revision {
                        return .fail(id, "exact duplicate non-heartbeat key changed revision at seq \(e.seq)", seqs: [e.seq])
                    }
                    if env.kind != .heartbeat && !decision.isEmpty && decision != "duplicate" && decision != "rejected" && decision != "joinAccepted" {
                        return .fail(id, "exact duplicate non-heartbeat adjudicated as \(decision) at seq \(e.seq)", seqs: [e.seq])
                    }
                } else if env.kind != .heartbeat && env.kind != .emergency {
                    // 同键不同载荷：要么失能并中止/进入状态不一致处理，要么在门禁处把这一帧干净拒掉
                    // （decision == rejected 且不执行、不动 revision / acceptedCount）。门禁拒绝本身就是 fail-closed：
                    // 旧 attachment 帧即使撞上历史 messageID，也只该被丢掉，不该因此把当前健康局拖停。
                    do {
                        let conflictDelta = post.conflictCount > prevSnap.conflictCount
                        let abortedOrConflict = post.localEnabled == false
                            && (post.localAbortReason != nil || post.stage == "waitingReconnect" || conflictDelta)
                        let rejectedAtGate = decision == "rejected"
                            && post.revision == prevSnap.revision
                            && post.acceptedCount == prevSnap.acceptedCount
                        if !abortedOrConflict && !rejectedAtGate {
                            return .fail(id, "same message key with different content did not fail closed at seq \(e.seq)", seqs: [e.seq])
                        }
                    }
                }
            }
            seenDigestByKeyNode[key] = digest
            _ = decision
        }
        return .pass(id, "duplicate keys never re-apply revision; conflicting same-key content fails closed")
    }

    private static func dedupOneApplied(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-DEDUP-ONE-APPLIED-PER-KEY"
        var appliedCounts: [String: Int] = [:]
        for e in view.eventsOfType("msgDecision") {
            guard let node = e.uint("node"), let key = e.text("messageKey"), let decision = e.text("decision") else { continue }
            let executes = decision == "applied" || decision == "freshHeartbeat" || decision == "joinAccepted"
                || decision == "joinRequestAccepted" || decision == "reconnectAccepted"
            if executes {
                let compound = "\(node):\(key)"
                appliedCounts[compound, default: 0] += 1
                if appliedCounts[compound]! > 1 {
                    return .fail(id, "message key \(key) executed decision \(decision) more than once on node \(node)", seqs: [e.seq])
                }
            }
        }
        return .pass(id, "no message key executes an applied/effect decision more than once on the same node")
    }

    private static func revisionMonotonic(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-REVISION-MONOTONIC"
        var lastRev: [UInt32: UInt64] = [:]
        for e in view.eventsOfType("nodeState") {
            guard let nodeRaw = e.uint("node"), let rev = e.uint("revision") else { continue }
            let node = UInt32(truncatingIfNeeded: nodeRaw)
            if let prev = lastRev[node], rev < prev {
                if view.scopes.hasEnclosingScope(e.scope, label: "leaveGracefully")
                    || view.scopes.hasEnclosingScope(e.scope, label: "createHostRoom")
                    || view.scopes.hasEnclosingScope(e.scope, label: "startJoinSession") {
                    lastRev[node] = rev
                    continue
                }
                return .fail(id, "revision decreased on node \(node): \(prev) -> \(rev) at seq \(e.seq)", seqs: [e.seq])
            }
            lastRev[node] = rev
        }
        return .pass(id, "adopted authoritative revision never decreases")
    }

    private static func roomLinksMatch(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ROOMLINKS-MATCH-LINKS"
        let nonHostMembers = view.nodeCreatedOffset.keys.filter { $0 != 1 }
        for e in view.eventsOfType("nodeState") {
            if e.flag("alive") == false { continue }
            guard let nodeRaw = e.uint("node"), let rawLinks = e.fields["roomLinks"] as? [Any] else { continue }
            let node = UInt32(truncatingIfNeeded: nodeRaw)
            var seenPairs: Set<String> = []
            for item in rawLinks {
                guard let dict = item as? [String: Any], let peer = IndStrict.uint(dict, "peer"),
                      let kindStr = IndStrict.text(dict, "kind"), IndLinkKind(rawValue: kindStr) != nil,
                      let state = IndStrict.text(dict, "state") else {
                    return .fail(id, "malformed roomLinks entry at seq \(e.seq)", seqs: [e.seq])
                }
                if node == 1 {
                    if peer == 1 { return .fail(id, "host roomLinks contains self link at seq \(e.seq)", seqs: [e.seq]) }
                } else if peer != 1 {
                    return .fail(id, "member \(node) roomLinks fabricates direct peer \(peer) in star topology at seq \(e.seq)", seqs: [e.seq])
                }
                if state != "available" {
                    return .fail(id, "roomLinks lists non-available link in roomLinks array at seq \(e.seq)", seqs: [e.seq])
                }
                let pair = "\(peer):\(kindStr)"
                if seenPairs.contains(pair) {
                    return .fail(id, "duplicate (peer, kind) in roomLinks at seq \(e.seq)", seqs: [e.seq])
                }
                seenPairs.insert(pair)
            }
            // 与链路可用性时间线对账：roomLinks 的 (peer, kind) 集合须等于当前可用房间链路集合
            if node == 1 {
                var expectedSet: Set<String> = []
                for m in nonHostMembers {
                    for avail in view.links.availableLinks(forPairFrom: 1, to: m, atSeq: e.seq) {
                        expectedSet.insert("\(m):\(avail.kind.rawValue)")
                    }
                }
                if seenPairs != expectedSet {
                    return .fail(id, "host roomLinks \(seenPairs.sorted()) != link availability \(expectedSet.sorted()) at seq \(e.seq)", seqs: [e.seq])
                }
            } else {
                let expected = view.links.availableLinks(forPairFrom: node, to: 1, atSeq: e.seq)
                let expectedSet = Set(expected.map { "1:\($0.kind.rawValue)" })
                if seenPairs != expectedSet {
                    return .fail(id, "member \(node) roomLinks \(seenPairs.sorted()) != available \(expectedSet.sorted()) at seq \(e.seq)", seqs: [e.seq])
                }
            }
        }
        return .pass(id, "roomLinks truthfully lists exactly the available star room paths at every checkpoint")
    }

    private static func robotReportLocalOnly(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ROBOT-REPORT-LOCAL-ONLY"
        var lastConn: [UInt32: String] = [:]
        var lastKind: [UInt32: String] = [:]
        for e in view.eventsOfType("nodeState") {
            guard let nodeRaw = e.uint("node"), let conn = e.text("robotConnection"), let kind = e.text("robotLinkKind") else { continue }
            let node = UInt32(truncatingIfNeeded: nodeRaw)
            if kind != "ethernet" && kind != "wifi" && kind != "unknown" {
                return .fail(id, "robot linkKind \(kind) invalid (must be ethernet/wifi/unknown; bluetooth room link is never robot link)", seqs: [e.seq])
            }
            if let prev = lastConn[node], prev != conn, !view.scopes.hasEnclosingScope(e.scope, label: "setRobotLink") {
                return .fail(id, "robotConnection changed without local robot link action at seq \(e.seq)", seqs: [e.seq])
            }
            if let prev = lastKind[node], prev != kind, !view.scopes.hasEnclosingScope(e.scope, label: "setRobotLink") {
                return .fail(id, "robotLinkKind changed without local robot link action at seq \(e.seq)", seqs: [e.seq])
            }
            lastConn[node] = conn
            lastKind[node] = kind
        }
        return .pass(id, "robot connection/linkKind changes only via local direct robot report actions")
    }

    private static func routeCriticalAndPriority(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ROUTE-CRITICAL-AND-PRIORITY"
        var groups: [String: [IndTraceEvent]] = [:]
        var outcomesByItem: [Int: Bool] = [:]
        for e in view.eventsOfType("netWriteOutcome") {
            if let item = e.int("itemID"), let acc = e.flag("acceptedByLink") { outcomesByItem[item] = acc }
        }
        for e in view.eventsOfType("netWrite") {
            guard let from = e.uint("node"), let to = e.uint("to") else { continue }
            if from != 1 && to != 1 {
                return .fail(id, "star topology member \(from) wrote room message directly to member \(to) at seq \(e.seq)", seqs: [e.seq])
            }
            let batch = e.uint("batch") ?? 0
            guard let env = view.envelopeFor(e) else { continue }
            let key = "\(batch)|\(to)|\(env.key.canonicalString)|\(e.text("msgKind") ?? "")"
            groups[key, default: []].append(e)
        }

        for (groupKey, list) in groups {
            let sorted = list.sorted { $0.seq < $1.seq }
            guard let first = sorted.first, let env = view.envelopeFor(first),
                  let from = first.uint("node"), let to = first.uint("to") else { continue }
            let fromU = UInt32(truncatingIfNeeded: from), toU = UInt32(truncatingIfNeeded: to)
            let available = view.links.availableLinks(forPairFrom: fromU, to: fromU == 1 ? toU : 1, atSeq: first.seq)
            if env.kind == .joinRequest || env.kind == .reconnectRequest {
                for w in sorted {
                    guard let lk = w.text("linkKind"), let inst = w.uint("linkInstanceID"),
                          let memberNum = w.uint("node") else { continue }
                    let instNow = view.links.currentInstanceID(member: UInt32(truncatingIfNeeded: memberNum), kind: IndLinkKind(rawValue: lk) ?? .ethernet, atSeq: w.seq)
                    if inst != instNow {
                        return .fail(id, "handshake write on stale link instance in group \(groupKey)", seqs: [w.seq])
                    }
                }
                continue
            }
            if env.kind == .joinAccept {
                guard env.unicastOnly else {
                    return .fail(id, "joinAccept missing unicastOnly flag at seq \(first.seq)", seqs: [first.seq])
                }
                let availSet = Set(available.map { "\($0.kind.rawValue):\($0.instanceID)" })
                for w in sorted {
                    if w.uint("to") != to {
                        return .fail(id, "joinAccept addressed to multiple different members", seqs: [w.seq])
                    }
                    let lk = w.text("linkKind") ?? ""
                    let pair = "\(lk):\(w.uint("linkInstanceID") ?? 0)"
                    if !availSet.contains(pair) {
                        return .fail(id, "joinAccept written on unavailable link \(pair) at seq \(w.seq)", seqs: [w.seq])
                    }
                }
                continue
            }

            if env.kind.isCritical {
                let expectedSet = Set(available.map { "\($0.kind.rawValue):\($0.instanceID)" })

                let writtenKinds = sorted.compactMap { w -> String? in
                    guard let lk = w.text("linkKind"), let inst = w.uint("linkInstanceID") else { return nil }
                    return "\(lk):\(inst)"
                }
                let writtenSet = Set(writtenKinds)
                if writtenSet.count != writtenKinds.count {
                    return .fail(id, "critical message written twice on same link instance in group \(groupKey)", seqs: sorted.map(\.seq))
                }
                if writtenSet != expectedSet {
                    return .fail(id, "critical fanout set \(writtenSet.sorted()) != available links \(expectedSet.sorted()) in group \(groupKey)", seqs: sorted.map(\.seq))
                }
            } else {
                let orderedAvail = available // already priority sorted
                if sorted.count > orderedAvail.count {
                    return .fail(id, "non-critical fallback chain longer than available links in \(groupKey)", seqs: sorted.map(\.seq))
                }
                var seenSuccess = false
                for (idx, w) in sorted.enumerated() {
                    if idx < orderedAvail.count {
                        let exp = orderedAvail[idx]
                        if w.text("linkKind") != exp.kind.rawValue || w.uint("linkInstanceID") != exp.instanceID {
                            return .fail(id, "non-critical priority order violated at step \(idx) in \(groupKey)", seqs: sorted.map(\.seq))
                        }
                    }
                    let item = w.int("itemID") ?? -1
                    let accepted = outcomesByItem[item] ?? false
                    if seenSuccess {
                        return .fail(id, "non-critical sent again after an earlier link already accepted it in \(groupKey)", seqs: [w.seq])
                    }
                    if accepted { seenSuccess = true }
                }
            }
        }
        return .pass(id, "critical fanout hits all and only available associated links once; non-critical uses priority prefix")
    }

    private static func estopValidOriginOnDeliver(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ESTOP-VALID-ORIGIN-ON-DELIVER"
        for scopeID in view.deliverScopesWithEstopLatch {
            let latches = view.safetyInScope(scopeID, kind: "estopLatch")
            guard !latches.isEmpty else { continue }
            let deliveries = view.familyEvents(scopeID).filter { $0.type == "netDeliver" }
            for latch in latches {
                guard let latchNode = latch.uint("node"), let latchInc = latch.text("incidentID") else {
                    return .fail(id, "latch missing fields at seq \(latch.seq)", seqs: [latch.seq])
                }
                var matched = false
                for d in deliveries where d.uint("to") == latchNode {
                    guard let env = view.envelopeFor(d),
                          env.kind == .emergency, case .incident(let inc, let incRoom) = env.payload else { continue }
                    if incRoom == env.key.roomID && inc.canonicalString == latchInc {
                        matched = true
                        break
                    }
                }
                if !matched {
                    return .fail(id, "estopLatch at seq \(latch.seq) not caused by a decodable room incident with matching key in same deliver scope", seqs: [latch.seq])
                }
            }
        }
        return .pass(id, "every inbound-triggered latch corresponds to a decodable incident message with matching incident key")
    }
}

extension IndGlobalRules {
    static func estopIncidentWriteAfterLatch(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-ESTOP-INCIDENT-WRITE-AFTER-LATCH"
        // 每次本机 estopLatch 配对其前最近的 disable 与其后最近的 abortMatch（同一锁存段内），再核对本机发出的该 incident 的所有网络写都排在安全输出之后
        let outputs = view.eventsOfType("safetyOutput")
        let latches = outputs.filter { $0.text("kind") == "estopLatch" }
        var emergencyWritesByNodeInc: [String: [IndTraceEvent]] = [:]
        if !latches.isEmpty {
            for w in view.eventsOfType("netWrite") where w.seq > 0 {
                guard let node = w.uint("node"),
                      let env = view.envelopeFor(w), env.kind == .emergency,
                      case .incident(let inc, _) = env.payload else { continue }
                emergencyWritesByNodeInc["\(node)|\(inc.canonicalString)", default: []].append(w)
            }
        }
        var checkedWrites = 0
        for latch in latches {
            guard let node = latch.uint("node"), let incID = latch.text("incidentID") else { continue }
            let disableBefore = outputs.last(where: { $0.uint("node") == node && $0.text("kind") == "disable" && $0.seq < latch.seq })
            let abortAfter = outputs.first(where: { $0.uint("node") == node && $0.text("kind") == "abortMatch" && $0.seq > latch.seq })
            guard let disableSeq = disableBefore?.seq, let abortSeq = abortAfter?.seq, disableSeq < latch.seq, latch.seq < abortSeq else {
                return .fail(id, "latch at seq \(latch.seq) lacks disable-before/abort-after pairing on node \(node)", seqs: [latch.seq])
            }
            let writes = emergencyWritesByNodeInc["\(node)|\(incID)"] ?? []
            for w in writes {
                checkedWrites += 1
                guard w.seq > abortSeq else {
                    return .fail(id, "network write of incident \(incID) on node \(node) at seq \(w.seq) occurred before local safety bundle completed at \(abortSeq)", seqs: [disableSeq, latch.seq, abortSeq, w.seq])
                }
                if let wClock = w.uint("deviceClockNs"), let lClock = latch.uint("deviceClockNs"), wClock < lClock {
                    return .fail(id, "network write local clock precedes estopLatch local clock for incident \(incID)", seqs: [latch.seq, w.seq])
                }
            }
        }
        return .pass(id, "every local network write of an incident (\(checkedWrites) writes checked) follows that incident's local disable→latch→abort bundle on that node")
    }
}

extension IndGlobalRules {
    static func handshakeSingleRecipient(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-HANDSHAKE-SINGLE-RECIPIENT"
        var writeTargets: [String: Set<UInt64>] = [:]
        var deliverTargets: [String: Set<UInt64>] = [:]
        var kindsByKey: [String: IndMessageKind] = [:]
        for e in view.events where e.type == "netWrite" || e.type == "netDeliver" {
            guard let env = view.envelopeFor(e) else { continue }
            let k = env.key.canonicalString
            kindsByKey[k] = env.kind
            if e.type == "netWrite" {
                if let to = e.uint("to") { writeTargets[k, default: []].insert(to) }
            } else {
                if let to = e.uint("to") { deliverTargets[k, default: []].insert(to) }
            }
        }
        for (key, kind) in kindsByKey {
            if kind == .joinAccept {
                let targets = writeTargets[key] ?? []
                if targets.count > 1 {
                    return .fail(id, "joinAccept messageKey \(key) fanned out to multiple member IDs \(targets.sorted())")
                }
                if let dt = deliverTargets[key], !dt.isSubset(of: targets) {
                    return .fail(id, "joinAccept delivered to a member it was not written to (key \(key))")
                }
            } else if kind == .joinRequest || kind == .reconnectRequest {
                let targets = writeTargets[key] ?? []
                if !targets.isEmpty && targets != Set<UInt64>([1]) {
                    return .fail(id, "\(kind) must target host memberID 1 only, got \(targets.sorted())")
                }
                let dt = deliverTargets[key] ?? []
                if !dt.isEmpty && dt != Set<UInt64>([1]) {
                    return .fail(id, "\(kind) delivered to non-host targets \(dt.sorted())")
                }
            }
        }
        return .pass(id, "joinAccept strictly single-recipient and handshake requests target host only")
    }
}

extension IndGlobalRules {
    /// #584 的直接判据：旧 attachment 帧（以及尚无握手承诺就到的帧）必须在来源门禁处被拒绝，不能进入副本裁决。
    ///
    /// 「当前 attachment」取接收节点自己握手时承诺的值：房主发出 joinRequestAccepted / reconnectAccepted、
    /// 成员发出 joinAccepted 的那条消息键里的 attachmentID。此后来自同一对端、attachmentID 不等于承诺值的
    /// 普通帧与心跳，裁决只能是 rejected。判据逐帧成立，不看 Ready、revision 有没有变，也不看 messageID
    /// 落在滑动窗口的哪一侧——窗口位置只决定放行之后有没有可见后果，不决定帧该不该被放行。
    ///
    /// 握手帧自带新的 attachmentID，是承诺的来源，不在此列。急停帧也不在此列：ADR-0031 只约定旧 attachment
    /// 的开赛、Ready 和心跳不能补入，急停按独立事件键处理，生产 P4 引擎也不按 attachment 拒绝急停。
    static func staleAttachmentRejected(_ view: IndSliceView) -> IndRuleResult {
        let id = "G-STALE-ATTACHMENT-REJECTED"
        var committed: [UInt32: [UInt32: UInt64]] = [:]
        var checked = 0
        for e in view.events {
            if e.type == "msgDecision" {
                guard let nodeRaw = e.uint("node"), nodeRaw <= UInt32.max,
                      let fromRaw = e.uint("from"), fromRaw <= UInt32.max else { continue }
                switch e.text("decision") {
                case "joinRequestAccepted", "reconnectAccepted", "joinAccepted":
                    if let attachment = e.uint("attachmentID") {
                        committed[UInt32(nodeRaw), default: [:]][UInt32(fromRaw)] = attachment
                    }
                default:
                    break
                }
                continue
            }
            guard e.type == "netDeliver",
                  let toRaw = e.uint("to"), toRaw <= UInt32.max,
                  let fromRaw = e.uint("from"), fromRaw <= UInt32.max,
                  case .success(let env)? = view.envelopeResult(for: e),
                  env.kind != .joinRequest, env.kind != .reconnectRequest, env.kind != .joinAccept,
                  env.kind != .emergency else { continue }
            let to = UInt32(toRaw), from = UInt32(fromRaw)
            let expected = committed[to]?[from]
            guard expected != env.key.attachmentID else { continue }
            checked += 1
            let decisions = view.directDecisions(e.scope).filter { $0.uint("node") == toRaw }
            let verdicts = decisions.map { $0.text("decision") ?? "<missing>" }
            if decisions.isEmpty || !verdicts.allSatisfy({ $0 == "rejected" }) {
                let expectedText = expected.map(String.init) ?? "none"
                return .fail(id, "node \(to) let a frame through the attachment gate: \(env.kind) from \(from) with attachmentID \(env.key.attachmentID) (committed \(expectedText)), messageID \(env.key.messageID), adjudicated \(verdicts) at seq \(e.seq)",
                             seqs: [e.seq] + decisions.map(\.seq))
            }
        }
        return .pass(id, "\(checked) frames with an uncommitted attachmentID were all rejected at the source gate")
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { return true }; return false }
}
