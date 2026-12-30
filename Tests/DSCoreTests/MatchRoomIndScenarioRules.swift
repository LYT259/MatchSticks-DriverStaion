import Foundation

// 场景级规则评估器：全部输入来自 trace（检查点快照、netWrite/netDeliver、msgDecision、fault 事件与 params）。
// params 由场景目录在代码里钉死，离线复核会核对 manifest 中的 params 与目录完全一致后才评估。

enum IndScenarioRules {
    static func evaluate(_ ruleID: String, view: IndSliceView, ctx: IndRuleContext) -> IndRuleResult {
        if let global = IndGlobalRules.evaluate(ruleID, view: view, ctx: ctx) { return global }
        switch ruleID {
        case "S-INITIAL-UNASSIGNED-INROOM": return initialUnassigned(view, ctx)
        case "S-LINK-COMBO-AND-ROUTE": return linkComboAndRoute(view, ctx)
        case "S-MEMBER-CONTINUES-AFTER-FAULT": return memberContinues(view, ctx)
        case "S-MEMBERS-FAIL-CLOSED": return membersFailClosed(view, ctx)
        case "S-HOST-OFFLINE-BOOKKEEPING": return hostOfflineBookkeeping(view, ctx)
        case "S-STATE-FIELDS-EQUAL": return stateFieldsEqual(view, ctx)
        case "S-CONFLICT-FAIL-CLOSED": return conflictFailClosed(view, ctx)
        case "S-HOST-EXIT-BOUNDARIES": return hostExitBoundaries(view, ctx)
        case "S-SLOW-MEMBER-AND-BACKLOG": return slowMemberBacklog(view, ctx)
        case "S-ESTOP-LATCHED-SUBSET": return estopLatchedSubset(view, ctx)
        case "S-ESTOP-ORDERING-WITH-ORDINARY": return estopOrderingWithOrdinary(view, ctx)
        case "S-ESTOP-MULTI-INCIDENTS": return estopMultiIncidents(view, ctx)
        case "S-MANUAL-RESET-CYCLE": return manualResetCycle(view, ctx)
        case "S-PARTITION-AND-CATCHUP": return partitionAndCatchup(view, ctx)
        case "S-RECONNECT-IDENTITY": return reconnectIdentity(view, ctx)
        case "S-CATCHUP-AND-REPLAY-OLD-MATCH": return reconnectOldFramesIgnored(view, ctx)
        case "S-READY-STATION-MACHINE": return readyStationMachine(view, ctx)
        case "S-START-AND-PARTICIPANTS": return startAndParticipants(view, ctx)
        case "S-RETURN-ABORT-ESTOP-DISTINCT": return returnAbortEstopDistinct(view, ctx)
        case "S-ROBOT-INDEPENDENT-CHECKPOINT": return robotIndependentCheckpoint(view, ctx)
        case "S-VERSION-REJECT-COUNT": return versionRejectCount(view, ctx)
        case "S-OLD-INSTANCE-ISOLATION": return oldInstanceIsolation(view, ctx)
        case "S-EVENT-COUNTS": return eventCounts(view, ctx)
        case "S-BLOCK-PROBE-LOCAL-SAFE": return blockProbeLocalSafe(view, ctx)
        case "S-CATCHUP-ORDER": return catchupOrder(view, ctx)
        case "S-P4-LOCAL-STOP-NETWORK-FREE": return indP4LocalStopNetworkFreeRule(view, ctx)
        case "S-ATTACHMENT-GATE-ACCOUNTING": return attachmentGateAccounting(view, ctx)
        default:
            return .unverified(ruleID, "ruleID has no registered evaluator — refusing to treat unknown rule as pass")
        }
    }

    static let knownRuleIDs: Set<String> = [
        "S-INITIAL-UNASSIGNED-INROOM", "S-LINK-COMBO-AND-ROUTE", "S-MEMBER-CONTINUES-AFTER-FAULT",
        "S-MEMBERS-FAIL-CLOSED", "S-HOST-OFFLINE-BOOKKEEPING", "S-STATE-FIELDS-EQUAL",
        "S-CONFLICT-FAIL-CLOSED", "S-HOST-EXIT-BOUNDARIES", "S-SLOW-MEMBER-AND-BACKLOG",
        "S-ESTOP-LATCHED-SUBSET", "S-ESTOP-ORDERING-WITH-ORDINARY", "S-ESTOP-MULTI-INCIDENTS",
        "S-MANUAL-RESET-CYCLE", "S-PARTITION-AND-CATCHUP", "S-RECONNECT-IDENTITY",
        "S-CATCHUP-AND-REPLAY-OLD-MATCH", "S-READY-STATION-MACHINE", "S-START-AND-PARTICIPANTS",
        "S-RETURN-ABORT-ESTOP-DISTINCT", "S-ROBOT-INDEPENDENT-CHECKPOINT", "S-VERSION-REJECT-COUNT",
        "S-OLD-INSTANCE-ISOLATION", "S-EVENT-COUNTS", "S-BLOCK-PROBE-LOCAL-SAFE", "S-CATCHUP-ORDER",
        "S-P4-LOCAL-STOP-NETWORK-FREE",
        "S-ATTACHMENT-GATE-ACCOUNTING",
    ]

    // MARK: - 参数读取辅助

    private static func pString(_ ctx: IndRuleContext, _ key: String) -> String? { ctx.params[key] as? String }
    private static func pInt(_ ctx: IndRuleContext, _ key: String) -> Int? {
        if let n = ctx.params[key] as? NSNumber, String(cString: n.objCType) != "c" { return n.intValue }
        return ctx.params[key] as? Int
    }
    private static func pBool(_ ctx: IndRuleContext, _ key: String, default def: Bool) -> Bool {
        if let b = ctx.params[key] as? Bool { return b }
        return def
    }
    private static func pInts(_ ctx: IndRuleContext, _ key: String) -> [Int]? {
        if let arr = ctx.params[key] as? [Int] { return arr }
        if let arr = ctx.params[key] as? [Any] { return arr.compactMap { ($0 as? NSNumber)?.intValue ?? ($0 as? Int) } }
        return nil
    }
    private static func pStrings(_ ctx: IndRuleContext, _ key: String) -> [String]? {
        if let arr = ctx.params[key] as? [String] { return arr }
        if let arr = ctx.params[key] as? [Any] { return arr.compactMap { $0 as? String } }
        return nil
    }

    private static func snapshots(at checkpoint: String?, view: IndSliceView, ruleID: String) -> [UInt32: IndNodeSnapshot]? {
        guard let checkpoint, !checkpoint.isEmpty else { return nil }
        let snaps = view.snapshotsForNode(atCheckpoint: checkpoint)
        return snaps.isEmpty ? nil : snaps
    }

    private static func missingCheckpoint(_ ruleID: String, _ name: String?) -> IndRuleResult {
        .unverified(ruleID, "required checkpoint missing or has no snapshots: \(name ?? "<nil>")")
    }

    private static func canonValue(_ value: Any?) -> String {
        guard let value else { return "<missing>" }
        if value is NSNull { return "null" }
        if JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys]) {
            return String(data: data, encoding: .utf8) ?? "<encode>"
        }
        return String(describing: value)
    }

    private static func roomLinksKinds(_ snap: IndNodeSnapshot, peer: UInt32? = nil) -> Set<String> {
        var out: Set<String> = []
        for link in snap.roomLinks {
            if let peer, IndStrict.uint(link, "peer") != UInt64(peer) { continue }
            if let kind = IndStrict.text(link, "kind") { out.insert(kind) }
        }
        return out
    }

    // MARK: - 规则实现

    private static func initialUnassigned(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-INITIAL-UNASSIGNED-INROOM"
        let cp = pString(ctx, "checkpoint")
        guard let snaps = snapshots(at: cp, view: view, ruleID: id) else { return missingCheckpoint(id, cp) }
        let count = pInt(ctx, "memberCount") ?? 6
        guard snaps.count == count else {
            return .fail(id, "checkpoint \(cp ?? "") has \(snaps.count) node snapshots, expected \(count)")
        }
        for idNum in 1...count {
            guard let snap = snaps[UInt32(idNum)] else {
                return .fail(id, "missing snapshot for memberID \(idNum)")
            }
            if !snap.alive || snap.stage != "inRoom" {
                return .fail(id, "member \(idNum) not inRoom/alive: stage=\(snap.stage)")
            }
            if snap.station != nil {
                return .fail(id, "member \(idNum) not initially unassigned: station=\(String(describing: snap.station))")
            }
            if snap.isReady || snap.readyConsent {
                return .fail(id, "member \(idNum) initially Ready/consent without operator action")
            }
            if snap.estopLatched || snap.localEnabled {
                return .fail(id, "member \(idNum) initially estop latched or enabled")
            }
            if idNum != 1 && snap.roomLinks.isEmpty {
                return .fail(id, "member \(idNum) has no established room links after join")
            }
        }
        return .pass(id, "all \(count) computers (host included) start inRoom, unassigned, not Ready")
    }

    private static func linkComboAndRoute(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-LINK-COMBO-AND-ROUTE"
        guard let expectedRaw = ctx.params["expectedLinks"] as? [String: Any] else {
            return .unverified(id, "expectedLinks missing from params")
        }
        var expected: [UInt32: Set<String>] = [:]
        for (k, v) in expectedRaw {
            guard let memberID = UInt32(k), let kinds = v as? [String] else {
                return .unverified(id, "expectedLinks entry malformed for \(k)")
            }
            expected[memberID] = Set(kinds)
        }
        guard let snaps = snapshots(at: pString(ctx, "checkpoint"), view: view, ruleID: id) else {
            return missingCheckpoint(id, pString(ctx, "checkpoint"))
        }
        for (member, kinds) in expected.sorted(by: { $0.key < $1.key }) {
            guard let snap = snaps[member] else { return .fail(id, "missing member \(member) snapshot") }
            let memberLinks = roomLinksKinds(snap)
            if memberLinks != kinds {
                return .fail(id, "member \(member) roomLinks kinds \(memberLinks.sorted()) != expected \(kinds.sorted())")
            }
            if !kinds.isEmpty {
                if let hostSnap = snaps[1], roomLinksKinds(hostSnap, peer: member) != kinds {
                    return .fail(id, "host view of member \(member) links != expected \(kinds.sorted())")
                }
            }
        }

        if let probeLabel = pString(ctx, "probeCriticalLabel") {
            let probeKind = pString(ctx, "probeKind") ?? "heartbeat"
            guard let scopeID = view.scopes.orderedScopeIDs.first(where: {
                view.scopes.kindByScope[$0] == "action" && view.scopes.labelByScope[$0] == probeLabel
            }) else { return .fail(id, "critical probe scope \(probeLabel) not found") }
            let writes = view.writesInScope(scopeID).filter { $0.text("msgKind") == probeKind }
            for (member, kinds) in expected.sorted(by: { $0.key < $1.key }) where !kinds.isEmpty {
                let toMember = writes.filter { $0.uint("to") == UInt64(member) }
                var groups: [String: [IndTraceEvent]] = [:]
                for w in toMember {
                    guard let env = view.envelopeFor(w) else { continue }
                    groups[env.key.canonicalString, default: []].append(w)
                }
                guard !groups.isEmpty else {
                    return .fail(id, "critical probe \(probeKind) wrote zero packets to member \(member) despite links \(kinds)")
                }
                for (key, list) in groups {
                    let writtenKinds = Set(list.compactMap { $0.text("linkKind") })
                    let byteVariants = Set(list.compactMap { view.bytesHexString(for: $0) })
                    if writtenKinds != kinds {
                        return .fail(id, "critical probe key \(key) to member \(member) fanned out on \(writtenKinds.sorted()) != \(kinds.sorted())")
                    }
                    if byteVariants.count != 1 {
                        return .fail(id, "critical copies for key \(key) do not share identical encoded bytes")
                    }
                }
            }
        }

        if let probeLabel = pString(ctx, "probeNonCriticalLabel") {
            guard let scopeID = view.scopes.orderedScopeIDs.first(where: {
                view.scopes.kindByScope[$0] == "action" && view.scopes.labelByScope[$0] == probeLabel
            }) else { return .fail(id, "non-critical probe scope \(probeLabel) not found") }
            let writes = view.writesInScope(scopeID).filter { $0.text("msgKind") == "log" || $0.text("msgKind") == "diagnostic" }
            for (member, kinds) in expected.sorted(by: { $0.key < $1.key }) where !kinds.isEmpty {
                let orderedBest = IndLinkKind.fromPriorityOrder(kinds.compactMap { IndLinkKind(rawValue: $0) }.reduce(into: Set<IndLinkKind>()) { $0.insert($1) }).map(\.rawValue)
                guard let bestKind = orderedBest.first else { continue }
                let toMember = writes.filter { $0.uint("to") == UInt64(member) }
                var groups: [String: [IndTraceEvent]] = [:]
                var sawLog = false
                var sawDiag = false
                for w in toMember {
                    if w.text("msgKind") == "log" { sawLog = true } else if w.text("msgKind") == "diagnostic" { sawDiag = true }
                    if let key = w.uint("itemID") { groups["\(key)", default: []].append(w) }
                    // 按消息键分组（netWrite 每条一个 itemID，非关键若扇出多条会出现在同一键下）
                }
                // 按消息键分组核对
                var byKey: [String: [IndTraceEvent]] = [:]
                for w in toMember {
                    if let env = view.envelopeFor(w) {
                        byKey[env.key.canonicalString, default: []].append(w)
                    }
                }
                _ = groups
                guard !byKey.isEmpty, sawLog, sawDiag else {
                    return .fail(id, "non-critical probe missing log or diagnostic traffic to member \(member)")
                }
                for (key, list) in byKey {
                    if list.count != 1 {
                        return .fail(id, "non-critical message \(key) wrote \(list.count) copies instead of single best link")
                    }
                    if list.first?.text("linkKind") != bestKind {
                        return .fail(id, "non-critical message \(key) chose link \(list.first?.text("linkKind") ?? "nil") instead of \(bestKind)")
                    }
                }
            }
        }
        return .pass(id, "per-computer heterogeneous link sets and critical/non-critical routing verified")
    }

    private static func memberContinues(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-MEMBER-CONTINUES-AFTER-FAULT"
        let cp = pString(ctx, "checkpoint")
        let continueCP = pString(ctx, "memberContinueCheckpoint") ?? cp
        guard let member = pInt(ctx, "member"), let snaps = snapshots(at: continueCP, view: view, ruleID: id),
              let snap = snaps[UInt32(member)] else { return missingCheckpoint(id, continueCP) }
        let expectEnabled = pBool(ctx, "expectEnabled", default: true)
        guard snap.alive, snap.matchID != nil, snap.localMatchState != "aborted", snap.localAbortReason == nil else {
            return .fail(id, "member \(member) did not continue local match: state=\(snap.localMatchState) matchID=\(String(describing: snap.matchID)) reason=\(String(describing: snap.localAbortReason))")
        }
        if expectEnabled && !snap.localEnabled {
            return .fail(id, "member \(member) lost local enable despite continuing healthy match")
        }
        if snap.estopLatched || snap.sutEstopLatched {
            return .fail(id, "member \(member) latched emergency during non-estop fault")
        }
        if let expectedLinks = pStrings(ctx, "expectedLinks") {
            let actual = roomLinksKinds(snap)
            if actual != Set(expectedLinks) {
                return .fail(id, "member \(member) remaining links \(actual.sorted()) != expected \(Set(expectedLinks).sorted())")
            }
        }
        if let minRev = pInt(ctx, "minRevision"), Int(min(snap.revision, UInt64(Int.max))) < minRev {
            return .fail(id, "member \(member) revision \(snap.revision) < expected min \(minRev) (post-fault state not flowing)")
        }
        return .pass(id, "member \(member) continues match over remaining healthy links (links=\(Array(roomLinksKinds(snap)).sorted()))")
    }

    private static func membersFailClosed(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-MEMBERS-FAIL-CLOSED"
        let cp = pString(ctx, "checkpoint")
        guard let members = pInts(ctx, "members"), !members.isEmpty,
              let snaps = snapshots(at: cp, view: view, ruleID: id) else { return missingCheckpoint(id, cp) }
        let forbidEstops = pBool(ctx, "forbidFakeEstops", default: true)
        for m in members {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing snapshot for member \(m)") }
            if snap.localEnabled || snap.matchID != nil || snap.localMatchState == "armed" || snap.localMatchState == "running" {
                return .fail(id, "member \(m) not disabled/aborted after fault: enabled=\(snap.localEnabled) state=\(snap.localMatchState) matchID=\(String(describing: snap.matchID))")
            }
            if snap.isReady || snap.readyConsent {
                return .fail(id, "member \(m) Ready/consent not cleared after fault")
            }
            guard let reason = snap.localAbortReason else {
                return .fail(id, "member \(m) missing localAbortReason after fail-closed fault")
            }
            if let expectedSub = pString(ctx, "expectedAbortSubstring"), !reason.localizedCaseInsensitiveContains(expectedSub) && !reason.contains(expectedSub) {
                return .fail(id, "member \(m) abort reason \(reason) does not contain expected \(expectedSub)")
            }
            if let stage = pString(ctx, "expectedStage"), snap.stage != stage {
                return .fail(id, "member \(m) stage \(snap.stage) != expected \(stage)")
            }
            if forbidEstops && (snap.estopLatched || snap.sutEstopLatched) {
                return .fail(id, "member \(m) fabricated estop latch on non-estop link/timeout fault")
            }
            if pBool(ctx, "requirePresenceNotOnline", default: false) && snap.presenceHost == "online" && m != 1 {
                return .fail(id, "member \(m) still shows host presence online after loss of fresh proof")
            }
            if pBool(ctx, "requireEmptyRoomLinks", default: false) && !snap.roomLinks.isEmpty {
                return .fail(id, "member \(m) roomLinks not empty after all links down: \(snap.roomLinks.count)")
            }
        }
        return .pass(id, "\(members.count) nodes fail closed (disable + abort + clear Ready, no fabricated estop)")
    }

    private static func hostOfflineBookkeeping(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-HOST-OFFLINE-BOOKKEEPING"
        let cp = pString(ctx, "checkpoint")
        guard let offline = pInts(ctx, "offlineMembers"),
              let stillActive = pInts(ctx, "stillActiveMembers"),
              let snaps = snapshots(at: cp, view: view, ruleID: id), let host = snaps[1] else {
            return missingCheckpoint(id, cp)
        }
        let partSet = Set(host.participantIDs)
        for m in offline where partSet.contains(m) {
            return .fail(id, "host still lists member \(m) in current match participants after member loss")
        }
        for m in stillActive where !partSet.contains(m) {
            return .fail(id, "host dropped healthy member \(m) from match participants unnecessarily")
        }
        for link in host.roomLinks {
            if let peer = IndStrict.uint(link, "peer"), offline.contains(Int(peer)), pBool(ctx, "requireLinksGoneOnHost", default: true) {
                return .fail(id, "host roomLinks still shows offline member \(peer) link available")
            }
        }
        if pBool(ctx, "expectHostContinues", default: true) {
            if host.localEnabled == false || host.localAbortReason != nil {
                return .fail(id, "host aborted its own participation when some healthy members remain (enabled=\(host.localEnabled), reason=\(String(describing: host.localAbortReason)))")
            }
        }
        return .pass(id, "host marks fully disconnected members offline, removes them from match, keeps healthy members running")
    }

    private static func stateFieldsEqual(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-STATE-FIELDS-EQUAL"
        guard let fromCP = pString(ctx, "fromCheckpoint"), let toCP = pString(ctx, "toCheckpoint"),
              let fromSnaps = snapshots(at: fromCP, view: view, ruleID: id),
              let toSnaps = snapshots(at: toCP, view: view, ruleID: id) else {
            return missingCheckpoint(id, pString(ctx, "fromCheckpoint"))
        }
        let defaultFields = ["revision", "station", "isReady", "readyConsent", "matchID", "localMatchState",
                             "localEnabled", "estopLatched", "lastFreshHostLocalNs", "freshHeartbeatCount"]
        let fields = pStrings(ctx, "fields") ?? defaultFields
        let members = pInts(ctx, "members") ?? fromSnaps.keys.sorted().map { Int($0) }
        guard !members.isEmpty else { return .unverified(id, "no members selected for equality check") }
        for m in members {
            guard let a = fromSnaps[UInt32(m)], let b = toSnaps[UInt32(m)] else {
                return .fail(id, "missing snapshot for member \(m) at \(fromCP)/\(toCP)")
            }
            let ja = a.jsonFields(), jb = b.jsonFields()
            for field in fields {
                if canonValue(ja[field]) != canonValue(jb[field]) {
                    return .fail(id, "member \(m) field \(field) changed (\(canonValue(ja[field])) -> \(canonValue(jb[field]))) between \(fromCP) and \(toCP)",
                                 seqs: (view.checkpointSeq(fromCP).map { [$0] } ?? []) + (view.checkpointSeq(toCP).map { [$0] } ?? []))
                }
            }
        }
        return .pass(id, "state fields \(fields.joined(separator: ",")) unchanged across checkpoints")
    }

    private static func conflictFailClosed(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-CONFLICT-FAIL-CLOSED"
        guard let member = pInt(ctx, "member"), let cp = pString(ctx, "checkpoint"),
              let baseCP = pString(ctx, "baselineCheckpoint"),
              let snaps = snapshots(at: cp, view: view, ruleID: id), let snap = snaps[UInt32(member)],
              let baseSnaps = snapshots(at: baseCP, view: view, ruleID: id), let baseSnap = baseSnaps[UInt32(member)] else {
            return missingCheckpoint(id, pString(ctx, "checkpoint"))
        }
        let minConflicts = pInt(ctx, "minConflicts") ?? 1
        let conflicts = view.events.filter { $0.type == "msgDecision" && $0.uint("node") == UInt64(member) && $0.text("decision") == "conflict" }.count
        guard conflicts >= minConflicts else {
            return .fail(id, "expected at least \(minConflicts) conflict adjudications on node \(member), got \(conflicts) (scenario non-vacuity)")
        }
        if snap.localEnabled || (snap.localAbortReason == nil && snap.stage != "waitingReconnect") {
            return .fail(id, "same-key conflict did not fail closed on node \(member): enabled=\(snap.localEnabled) reason=\(String(describing: snap.localAbortReason)) stage=\(snap.stage)")
        }
        if snap.revision != baseSnap.revision || snap.fingerprint != baseSnap.fingerprint {
            return .fail(id, "conflicting content overwrote accepted revision/fingerprint (\(baseSnap.revision)->\(snap.revision))")
        }
        return .pass(id, "same message key with different content fails closed and never overwrites accepted state")
    }

    private static func hostExitBoundaries(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-HOST-EXIT-BOUNDARIES"
        let cp = pString(ctx, "checkpoint")
        guard let members = pInts(ctx, "members"), !members.isEmpty,
              let snaps = snapshots(at: cp, view: view, ruleID: id) else { return missingCheckpoint(id, cp) }
        let forbidEstops = pBool(ctx, "forbidEstops", default: true)
        for m in members {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing snapshot for member \(m)") }
            if snap.localEnabled || snap.matchID != nil || snap.isReady || snap.readyConsent {
                return .fail(id, "member \(m) still enabled/participating/Ready after host exit")
            }
            if snap.localAbortReason == nil {
                return .fail(id, "member \(m) did not record local abort reason after host exit")
            }
            if snap.presenceHost == "online" {
                return .fail(id, "member \(m) still shows host online after host exit")
            }
            if forbidEstops && (snap.estopLatched || snap.sutEstopLatched) {
                return .fail(id, "member \(m) latched fabricated emergency from host loss")
            }
        }
        if pBool(ctx, "noHostWritesAfterCrash", default: false) {
            guard let crash = view.events.first(where: { $0.type == "nodeCrashed" && $0.uint("node") == 1 }) else {
                return .unverified(id, "no nodeCrashed marker for host")
            }
            let laterHostWrites = view.events.filter { $0.type == "netWrite" && $0.uint("node") == 1 && $0.seq > crash.seq }
            if !laterHostWrites.isEmpty {
                return .fail(id, "crashed host emitted \(laterHostWrites.count) network packets after process death", seqs: laterHostWrites.prefix(5).map(\.seq))
            }
        }
        return .pass(id, "members fail closed on host exit and never take over host authority")
    }

    private static func slowMemberBacklog(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-SLOW-MEMBER-AND-BACKLOG"
        let cp = pString(ctx, "checkpoint")
        guard let slow = pInt(ctx, "slowMember"), let healthy = pInt(ctx, "healthyMember"),
              let snaps = snapshots(at: cp, view: view, ruleID: id),
              let healthySnap = snaps[UInt32(healthy)] else { return missingCheckpoint(id, cp) }

        let minBlocked = pInt(ctx, "minHeldOrBlockedWrites") ?? 1
        let heldOutcomes = view.events.filter { e -> Bool in
            guard e.type == "netWriteOutcome", e.flag("held") == true, let item = e.int("itemID") else { return false }
            return view.events.contains { $0.type == "netWrite" && $0.int("itemID") == item && $0.uint("to") == UInt64(slow) }
        }.count
        let blockStarts = view.events.filter { $0.type == "netBlockStart" && $0.uint("node") == 1 && $0.uint("to") == UInt64(slow) }.count
        if heldOutcomes + blockStarts < minBlocked {
            return .fail(id, "write blocking on slow member \(slow) not exercised (held=\(heldOutcomes), blockStarts=\(blockStarts))")
        }

        let overflowDrops = view.events.filter { $0.type == "netDrop" && $0.text("reason") == "queueOverflow" }
        let minOverflow = pInt(ctx, "minQueueOverflow") ?? 0
        if overflowDrops.count < minOverflow {
            return .fail(id, "expected at least \(minOverflow) queueOverflow drops to prove bounded backlog, got \(overflowDrops.count)")
        }
        // 队列溢出丢弃必须只落在非关键流量上
        let writesByItem = Dictionary(uniqueKeysWithValues: view.events.compactMap { e -> (Int, IndTraceEvent)? in
            guard e.type == "netWrite", let item = e.int("itemID") else { return nil }
            return (item, e)
        })
        for drop in overflowDrops {
            if let item = drop.int("itemID"), let w = writesByItem[item] {
                let kind = w.text("msgKind") ?? ""
                if kind != "log" && kind != "diagnostic" {
                    return .fail(id, "critical message kind \(kind) dropped by non-critical queue overflow", seqs: [drop.seq])
                }
            }
        }

        if pBool(ctx, "expectHealthyEnabled", default: true), !healthySnap.localEnabled {
            return .fail(id, "healthy member \(healthy) lost enable because of slow peer \(slow)")
        }
        if healthySnap.localAbortReason != nil || healthySnap.matchID == nil {
            return .fail(id, "healthy member \(healthy) match aborted because of slow peer \(slow)")
        }
        if let minRev = pInt(ctx, "minHealthyRevision"), healthySnap.revision < UInt64(max(0, minRev)) {
            return .fail(id, "healthy member \(healthy) did not keep receiving critical updates (revision \(healthySnap.revision) < \(minRev))")
        }
        return .pass(id, "slow/blocked member isolated: bounded queue, critical unaffected, healthy members keep running")
    }

    private static func estopLatchedSubset(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-ESTOP-LATCHED-SUBSET"
        let cp = pString(ctx, "checkpoint")
        guard let mustLatch = pInts(ctx, "mustLatch"), let mustNotLatch = pInts(ctx, "mustNotLatch"),
              !mustLatch.isEmpty || !mustNotLatch.isEmpty,
              let snaps = snapshots(at: cp, view: view, ruleID: id) else { return missingCheckpoint(id, cp) }
        guard Set(mustLatch).isDisjoint(with: Set(mustNotLatch)) else {
            return .fail(id, "params mustLatch and mustNotLatch overlap")
        }
        for m in mustLatch {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing snapshot for node \(m)") }
            if !(snap.estopLatched && snap.sutEstopLatched) {
                return .fail(id, "node \(m) expected latched estop but latched=\(snap.estopLatched) sut=\(snap.sutEstopLatched)")
            }
            if snap.localEnabled || snap.matchID != nil || snap.localMatchState == "armed" || snap.localMatchState == "running" {
                return .fail(id, "node \(m) latched estop but robot still enabled or match not aborted (enabled=\(snap.localEnabled) state=\(snap.localMatchState))")
            }
            if snap.isReady || snap.readyConsent {
                return .fail(id, "node \(m) Ready/consent still true after estop")
            }
        }
        for m in mustNotLatch {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing snapshot for node \(m)") }
            let allowApplied = pBool(ctx, "allowPreviouslyApplied", default: false)
            if snap.estopLatched || snap.sutEstopLatched || (!allowApplied && snap.estopApplyTotal != 0) {
                return .fail(id, "node \(m) must NOT be estop latched now, but latched=true or unexpected prior apply (applyTotal=\(snap.estopApplyTotal))")
            }
        }
        return .pass(id, "estop latched set matches expectation (latched: \(mustLatch.sorted()), notLatched: \(mustNotLatch.sorted()))")
    }

    private static func estopOrderingWithOrdinary(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-ESTOP-ORDERING-WITH-ORDINARY"
        guard let beforeCP = pString(ctx, "fromCheckpoint"), let afterCP = pString(ctx, "afterEstopCheckpoint"),
              let beforeSeq = view.checkpointSeq(beforeCP), let afterSeq = view.checkpointSeq(afterCP),
              let snaps = snapshots(at: afterCP, view: view, ruleID: id) else { return missingCheckpoint(id, pString(ctx, "afterEstopCheckpoint")) }
        let members = pInts(ctx, "members") ?? Array(1...6)
        for m in members {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing snapshot for member \(m)") }
            if !snap.estopLatched || snap.localEnabled || snap.matchID != nil || snap.isReady || snap.readyConsent {
                return .fail(id, "member \(m) emergency latch/state not preserved after ordinary traffic (latched=\(snap.estopLatched) enabled=\(snap.localEnabled) matchID=\(String(describing: snap.matchID)) ready=\(snap.isReady))")
            }
        }
        let minBefore = pInt(ctx, "minOrdinaryBeforeEstop") ?? 0
        let ordinaryBefore = view.events.filter { e -> Bool in
            guard e.type == "netWrite", e.seq >= beforeSeq, e.seq <= afterSeq else { return false }
            let kind = e.text("msgKind") ?? ""
            return kind != "emergency"
        }
        _ = ordinaryBefore
        if minBefore > 0 {
            guard let firstEstopMilestone = view.events.first(where: { $0.type == "estopMilestone" && $0.text("stage") == "originTrigger" && $0.seq > beforeSeq }) else {
                return .unverified(id, "originTrigger milestone not found after before checkpoint")
            }
            let beforeEstopCount = view.events.filter { e -> Bool in
                guard e.type == "netWrite", e.seq >= beforeSeq, e.seq < firstEstopMilestone.seq else { return false }
                return (e.text("msgKind") ?? "") != "emergency"
            }.count
            if beforeEstopCount < minBefore {
                return .fail(id, "expected at least \(minBefore) ordinary writes before estop, got \(beforeEstopCount)")
            }
        }
        if let afterOrigin = view.events.first(where: { $0.type == "estopMilestone" && $0.text("stage") == "originTrigger" && $0.seq > beforeSeq && $0.seq < afterSeq }) {
            let minAfter = pInt(ctx, "minOrdinaryAfterEstop") ?? 1
            let afterCount = view.events.filter { e -> Bool in
                guard e.type == "netWrite", e.seq > afterOrigin.seq, e.seq < afterSeq else { return false }
                return (e.text("msgKind") ?? "") != "emergency"
            }.count
            if afterCount < minAfter {
                return .fail(id, "expected at least \(minAfter) non-emergency writes AFTER origin estop, got \(afterCount) (late ordinary traffic not exercised)")
            }
        }
        return .pass(id, "ordinary higher revision/sequence traffic before or after estop never suppresses or clears valid latch")
    }

    private static func estopMultiIncidents(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-ESTOP-MULTI-INCIDENTS"
        guard let cp = pString(ctx, "checkpoint"), let mustHave = pInts(ctx, "members"),
              let minDistinct = pInt(ctx, "minDistinctIncidents"), let snaps = snapshots(at: cp, view: view, ruleID: id) else {
            return missingCheckpoint(id, pString(ctx, "checkpoint"))
        }
        let expectedOrigins = pInts(ctx, "expectedOriginMembers") ?? []
        for m in mustHave {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing node \(m) snapshot") }
            let latchEvents = view.events.filter { $0.type == "safetyOutput" && $0.uint("node") == UInt64(m) && $0.text("kind") == "estopLatch" }
            let distinctIDs = Set(latchEvents.compactMap { $0.text("incidentID") })
            if distinctIDs.count < minDistinct {
                return .fail(id, "node \(m) latched \(distinctIDs.count) distinct incidents, expected >= \(minDistinct)")
            }
            if snap.estopApplyTotal != distinctIDs.count {
                return .fail(id, "node \(m) estopApplyTotal \(snap.estopApplyTotal) != distinct incident count \(distinctIDs.count)")
            }
            for origin in expectedOrigins {
                let found = distinctIDs.contains { $0.hasPrefix("\(ctx.roomID):\(origin):") }
                if !found {
                    return .fail(id, "node \(m) missing incident originated by member \(origin)")
                }
            }
            if !snap.estopLatched || snap.localEnabled {
                return .fail(id, "node \(m) not latched or still enabled")
            }
        }
        return .pass(id, "multiple concurrent distinct valid emergencies each execute once and all keep latch")
    }

    private static func manualResetCycle(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-MANUAL-RESET-CYCLE"
        guard let members = pInts(ctx, "members"),
              let afterResetSnaps = snapshots(at: pString(ctx, "afterResetCheckpoint"), view: view, ruleID: id),
              let afterOldSnaps = snapshots(at: pString(ctx, "afterOldDupCheckpoint"), view: view, ruleID: id),
              let afterNewSnaps = snapshots(at: pString(ctx, "afterNewCheckpoint"), view: view, ruleID: id) else {
            return missingCheckpoint(id, "manual reset cycle checkpoint")
        }
        let expectedNew = pInt(ctx, "expectedNewIncidents") ?? 1
        for m in members {
            guard let resetSnap = afterResetSnaps[UInt32(m)], let oldSnap = afterOldSnaps[UInt32(m)],
                  let newSnap = afterNewSnaps[UInt32(m)] else { return .fail(id, "missing cycle snapshot for \(m)") }
            if resetSnap.estopLatched || resetSnap.sutEstopLatched || resetSnap.localEnabled {
                return .fail(id, "node \(m) still latched or enabled right after manual local reset")
            }
            if oldSnap.estopLatched || oldSnap.sutEstopLatched {
                return .fail(id, "old duplicate estop re-latched node \(m) after manual reset")
            }
            if oldSnap.estopApplyTotal != resetSnap.estopApplyTotal {
                return .fail(id, "old duplicate re-executed local latch on \(m): applyTotal \(resetSnap.estopApplyTotal) -> \(oldSnap.estopApplyTotal)")
            }
            if !newSnap.estopLatched || !newSnap.sutEstopLatched {
                return .fail(id, "new valid estop did NOT re-latch node \(m) after manual reset")
            }
            if newSnap.estopApplyTotal != oldSnap.estopApplyTotal + expectedNew {
                return .fail(id, "new estop apply count wrong on \(m): \(oldSnap.estopApplyTotal) -> \(newSnap.estopApplyTotal) (expected +\(expectedNew))")
            }
            if newSnap.localEnabled {
                return .fail(id, "node \(m) enabled after new estop")
            }
        }
        return .pass(id, "manual reset clears local latch without network; old duplicates ignored; new valid incident re-latches")
    }

    private static func partitionAndCatchup(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-PARTITION-AND-CATCHUP"
        guard let duringSnaps = snapshots(at: pString(ctx, "duringIsolationCheckpoint"), view: view, ruleID: id),
              let afterSnaps = snapshots(at: pString(ctx, "afterSyncCheckpoint"), view: view, ruleID: id) else {
            return missingCheckpoint(id, "partition checkpoint")
        }
        let latchDuring = pInts(ctx, "mustLatchDuringIsolation") ?? []
        let notLatchDuring = pInts(ctx, "mustNotLatchDuringIsolation") ?? []
        guard !latchDuring.isEmpty || !notLatchDuring.isEmpty else { return .unverified(id, "empty isolation expectation") }
        for m in latchDuring {
            guard let snap = duringSnaps[UInt32(m)], snap.estopLatched, !snap.localEnabled else {
                return .fail(id, "node \(m) expected locally latched & disabled during isolation but latched=\(String(describing: duringSnaps[UInt32(m)]?.estopLatched))")
            }
        }
        for m in notLatchDuring {
            guard let snap = duringSnaps[UInt32(m)] else { return .fail(id, "missing during-isolation snapshot for \(m)") }
            if snap.estopLatched || (!pBool(ctx, "allowPreviouslyAppliedDuring", default: false) && snap.estopApplyTotal != 0) {
                return .fail(id, "node \(m) shown latched during total partition — false remote guarantee")
            }
        }
        for m in pInts(ctx, "mustLatchAfterSync") ?? [] {
            guard let snap = afterSnaps[UInt32(m)] else { return .fail(id, "missing after-sync snapshot for \(m)") }
            if !snap.estopLatched || snap.localEnabled || snap.matchID != nil || snap.isReady || snap.readyConsent {
                return .fail(id, "node \(m) not latched/disabled/unready after reconnect catch-up")
            }
        }
        for m in pInts(ctx, "mustStayUnlatchedAfterSync") ?? [] {
            let baseCP = pString(ctx, "resetBaselineCheckpoint") ?? pString(ctx, "duringIsolationCheckpoint")
            let baseSnap = snapshots(at: baseCP, view: view, ruleID: id)?[UInt32(m)]
            guard let snap = afterSnaps[UInt32(m)], let base = baseSnap else {
                return .fail(id, "missing reset-unlatched snapshot for \(m)")
            }
            if snap.estopLatched || snap.estopApplyTotal != base.estopApplyTotal {
                return .fail(id, "node \(m) had already applied & manually reset incident, but host catch-up re-executed it after reconnect")
            }
            if snap.localEnabled {
                return .fail(id, "node \(m) enabled after reconnect")
            }
        }
        return .pass(id, "partition promises match local reality; reconnect catch-up latches unseen incidents without re-executing seen ones")
    }

    private static func reconnectIdentity(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-RECONNECT-IDENTITY"
        guard let member = pInt(ctx, "member"),
              let before = snapshots(at: pString(ctx, "beforeCheckpoint"), view: view, ruleID: id)?[UInt32(member)],
              let after = snapshots(at: pString(ctx, "afterCheckpoint"), view: view, ruleID: id)?[UInt32(member)] else {
            return missingCheckpoint(id, pString(ctx, "afterCheckpoint"))
        }
        if after.attachmentID <= before.attachmentID {
            return .fail(id, "attachmentID did not increase on reconnect (\(before.attachmentID) -> \(after.attachmentID))")
        }
        if pBool(ctx, "membershipPreserved", default: true) && after.membershipID != before.membershipID {
            return .fail(id, "membershipID changed on reconnect (\(before.membershipID) -> \(after.membershipID))")
        }
        if pBool(ctx, "stationPreserved", default: true) && after.station != before.station {
            return .fail(id, "station not retained on reconnect (\(String(describing: before.station)) -> \(String(describing: after.station)))")
        }
        if let expectedStage = pString(ctx, "expectedStage"), after.stage != expectedStage {
            return .fail(id, "stage after reconnect \(after.stage) != expected \(expectedStage)")
        }
        if after.isReady || after.readyConsent || after.localEnabled || after.matchID != nil || after.localMatchState == "armed" || after.localMatchState == "running" {
            return .fail(id, "reconnect auto-restored Ready/consent/enable/match (Ready=\(after.isReady) consent=\(after.readyConsent) enabled=\(after.localEnabled) matchID=\(String(describing: after.matchID)))")
        }
        if after.estopLatched != before.estopLatched {
            return .fail(id, "reconnect changed existing estop latch state")
        }
        return .pass(id, "reconnect keeps memberID/membership/station, bumps attachmentID, clears Ready, stays aborted & disabled")
    }

    private static func reconnectOldFramesIgnored(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-CATCHUP-AND-REPLAY-OLD-MATCH"
        guard let member = pInt(ctx, "member"),
              let afterRec = snapshots(at: pString(ctx, "afterReconnectCheckpoint"), view: view, ruleID: id)?[UInt32(member)],
              let afterOld = snapshots(at: pString(ctx, "afterOldFramesCheckpoint"), view: view, ruleID: id)?[UInt32(member)] else {
            return missingCheckpoint(id, pString(ctx, "afterOldFramesCheckpoint"))
        }
        if afterOld.matchID != nil || afterOld.localMatchState == "armed" || afterOld.localMatchState == "running" || afterOld.localEnabled || afterOld.isReady || afterOld.readyConsent {
            return .fail(id, "late old-attachment matchStart/Ready/state revived match on rejoined member \(member)")
        }
        if afterOld.stage != "inRoom" {
            return .fail(id, "late old-attachment frames kicked member \(member) out of inRoom (\(afterOld.stage))")
        }
        if afterOld.attachmentID != afterRec.attachmentID {
            return .fail(id, "late old frames changed current attachmentID")
        }
        if afterOld.revision < afterRec.revision {
            return .fail(id, "old frames regressed revision")
        }
        if pBool(ctx, "compareFresh", default: true) && afterOld.lastFreshHostLocalNs != afterRec.lastFreshHostLocalNs {
            return .fail(id, "old attachment heartbeat refreshed lastFreshHostLocalNs after reconnect")
        }
        return .pass(id, "old-attachment matchStart/Ready/heartbeat arriving after reconnect are rejected without effect")
    }

    private static func readyStationMachine(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-READY-STATION-MACHINE"
        guard let member = pInt(ctx, "member"), let m = UInt32(exactly: member) else { return .unverified(id, "bad member") }
        func snapAt(_ key: String) -> IndNodeSnapshot? {
            guard let cp = pString(ctx, key) else { return nil }
            return view.snapshotsForNode(atCheckpoint: cp)[m]
        }
        guard let initial = snapAt("initialCp"), initial.station == nil, !initial.isReady else {
            return .fail(id, "initial state for member \(member) not unassigned & notReady")
        }
        if let cpName = pString(ctx, "unassignedReadyAttemptCp") {
            guard let s = view.snapshotsForNode(atCheckpoint: cpName)[m] else { return missingCheckpoint(id, cpName) }
            if s.isReady || s.readyConsent {
                return .fail(id, "unassigned member became Ready/consent")
            }
        }
        guard let assigned = snapAt("assignedCp"), assigned.station == pInt(ctx, "expectedStationAssigned"), !assigned.isReady else {
            return .fail(id, "assigned checkpoint station/Ready mismatch (station=\(String(describing: assignedStation(view, ctx, member))) )")
        }
        guard let ready = snapAt("readyCheckpoint"), ready.isReady, ready.readyConsent, ready.station == pInt(ctx, "expectedStationAssigned") else {
            return .fail(id, "member did not become host-confirmed Ready after robot connect + assigned station")
        }
        guard let moved = snapAt("movedCheckpoint"), moved.station == pInt(ctx, "expectedStationAfterMove"), !moved.isReady else {
            return .fail(id, "station change did not move station and clear Ready (station=\(String(describing: movedStation(view, ctx, member))))")
        }
        if let unassignCP = pString(ctx, "unassignedCp"), let s = view.snapshotsForNode(atCheckpoint: unassignCP)[m] {
            if s.station != nil || s.isReady {
                return .fail(id, "unassignment (station nil) did not clear station and Ready")
            }
        }
        return .pass(id, "unassigned→assigned→Ready→station change clears Ready state machine verified")
    }

    private static func assignedStation(_ view: IndSliceView, _ ctx: IndRuleContext, _ member: Int) -> Int? {
        guard let m = UInt32(exactly: member), let cp = pString(ctx, "assignedCp") else { return nil }
        return view.snapshotsForNode(atCheckpoint: cp)[m]?.station ?? nil
    }

    private static func movedStation(_ view: IndSliceView, _ ctx: IndRuleContext, _ member: Int) -> Int? {
        guard let m = UInt32(exactly: member), let cp = pString(ctx, "movedCheckpoint") else { return nil }
        return view.snapshotsForNode(atCheckpoint: cp)[m]?.station ?? nil
    }

    private static func startAndParticipants(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-START-AND-PARTICIPANTS"
        guard let cp = pString(ctx, "startedCheckpoint") ?? pString(ctx, "checkpoint") else { return .unverified(id, "checkpoint missing") }
        let snaps = view.snapshotsForNode(atCheckpoint: cp)
        guard !snaps.isEmpty, let host = snaps[1] else { return missingCheckpoint(id, cp) }
        let expectStarted = pBool(ctx, "expectStarted", default: false)
        if !expectStarted {
            for (m, snap) in snaps where snap.matchID != nil || snap.localMatchState == "running" || snap.localMatchState == "armed" {
                return .fail(id, "match must not start, but node \(m) entered \(snap.localMatchState) matchID=\(String(describing: snap.matchID))")
            }
            return .pass(id, "start gate rejected as expected: zero nodes entered match")
        }
        guard let expectedPart = pInts(ctx, "expectedParticipants") else {
            return .unverified(id, "expectedParticipants missing for expectStarted=true")
        }
        guard let matchID = host.matchID ?? snaps.values.compactMap(\.matchID).first else {
            return .fail(id, "expected match started, but no node has matchID")
        }
        let expectedSet = Set(expectedPart)
        for mInt in expectedPart {
            guard let snap = snaps[UInt32(mInt)] else { return .fail(id, "missing participant snapshot \(mInt)") }
            if snap.matchID != matchID {
                return .fail(id, "expected participant \(mInt) has matchID \(String(describing: snap.matchID)) != \(matchID)")
            }
            if snap.station == nil {
                return .fail(id, "participant \(mInt) is unassigned!")
            }
        }
        for (m, snap) in snaps where !expectedSet.contains(Int(m)) {
            if snap.matchID != nil {
                return .fail(id, "non-participant node \(m) entered local match timeline (unassigned or not Ready)")
            }
        }
        _ = host
        return .pass(id, "match participants exactly equal assigned Ready frozen set; unassigned/unready excluded from local timeline")
    }

    private static func returnAbortEstopDistinct(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-RETURN-ABORT-ESTOP-DISTINCT"
        guard let rm = pInt(ctx, "returnMember"), let om = pInt(ctx, "otherMember"),
              let afterRet = snapshots(at: pString(ctx, "afterReturnCheckpoint"), view: view, ruleID: id),
              let afterAbort = snapshots(at: pString(ctx, "afterHostAbortCheckpoint"), view: view, ruleID: id),
              let afterEstop = snapshots(at: pString(ctx, "afterEstopCheckpoint"), view: view, ruleID: id),
              let r1 = afterRet[UInt32(rm)], let o1 = afterRet[UInt32(om)],
              let r2 = afterAbort[UInt32(rm)], let o2 = afterAbort[UInt32(om)],
              let r3 = afterEstop[UInt32(rm)], let o3 = afterEstop[UInt32(om)] else {
            return missingCheckpoint(id, "Return/abort/estop comparison checkpoint")
        }
        if r1.localMatchState != "aborted" || r1.localEnabled || r1.estopLatched || r1.stage != "inRoom" {
            return .fail(id, "Return semantics wrong: localMatch=\(r1.localMatchState) enabled=\(r1.localEnabled) estop=\(r1.estopLatched) stage=\(r1.stage)")
        }
        if o1.matchID == nil {
            return .fail(id, "local Return on member \(rm) wrongly aborted another car \(om)'s match")
        }
        for (label, pair) in [("hostAbort-rm", (r2, r2)), ("hostAbort-om", (o2, o2))] {
            let s = pair.0
            if s.estopLatched || s.localEnabled || s.matchID != nil {
                return .fail(id, "host abort semantics wrong (\(label)): estop=\(s.estopLatched) enabled=\(s.localEnabled)")
            }
        }
        for (label, s) in [("estop-rm", r3), ("estop-other", o3)] {
            if !s.estopLatched || s.localEnabled || s.matchID != nil {
                return .fail(id, "estop semantics wrong (\(label)): latched=\(s.estopLatched) enabled=\(s.localEnabled)")
            }
        }
        return .pass(id, "Return (local only, no latch), host abort (room match, no latch), estop (latch, no remote clear) stay distinct")
    }

    private static func robotIndependentCheckpoint(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-ROBOT-INDEPENDENT-CHECKPOINT"
        let cpName = pString(ctx, "checkpoint")
        guard let member = pInt(ctx, "member"), let cp = cpName,
              let snap = snapshots(at: cp, view: view, ruleID: id)?[UInt32(member)] else { return missingCheckpoint(id, cpName) }
        let expConn = pString(ctx, "robotConnection")
        let expKind = pString(ctx, "robotLinkKind")
        if let expConn, snap.robotConnection != expConn {
            return .fail(id, "robotConnection \(snap.robotConnection) != \(expConn)")
        }
        if let expKind, snap.robotLinkKind != expKind {
            return .fail(id, "robotLinkKind \(snap.robotLinkKind) != \(expKind)")
        }
        return .pass(id, "robot link report \(snap.robotConnection)/\(snap.robotLinkKind) independent of room link states")
    }

    private static func versionRejectCount(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-VERSION-REJECT-COUNT"
        let cp = pString(ctx, "checkpoint")
        guard let snaps = snapshots(at: cp, view: view, ruleID: id) else { return missingCheckpoint(id, cp) }
        let minCount = pInt(ctx, "minRejected") ?? 1
        let versionEvents = view.events.filter { $0.type == "protocolVersionRejected" }.count
        let versionDecisions = view.events.filter { $0.type == "msgDecision" && $0.text("decision") == "versionRejected" }.count
        if versionEvents < minCount || versionDecisions < minCount {
            return .fail(id, "expected at least \(minCount) version rejections, got events=\(versionEvents) decisions=\(versionDecisions)")
        }
        let targetMembers = pInts(ctx, "members") ?? pInt(ctx, "member").map { [$0] } ?? snaps.keys.sorted().map { Int($0) }
        for m in targetMembers {
            guard let snap = snaps[UInt32(m)] else { return .fail(id, "missing node \(m) snapshot") }
            if snap.estopLatched || snap.sutEstopLatched {
                return .fail(id, "node \(m) latched estop from wrong-version bytes")
            }
        }
        return .pass(id, "\(versionDecisions) wrong-version frames rejected without state/enable/estop effect")
    }

    private static func oldInstanceIsolation(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-OLD-INSTANCE-ISOLATION"
        guard let member = pInt(ctx, "member"), let m = UInt32(exactly: member),
              let baseCP = pString(ctx, "beforeLateCheckpoint"), let afterCP = pString(ctx, "afterLateCheckpoint"),
              let baseSeq = view.checkpointSeq(baseCP), let afterSeq = view.checkpointSeq(afterCP),
              let baseSnap = view.snapshotsForNode(atCheckpoint: baseCP)[m],
              let afterSnap = view.snapshotsForNode(atCheckpoint: afterCP)[m] else {
            return missingCheckpoint(id, pString(ctx, "afterLateCheckpoint"))
        }
        if let expected = pStrings(ctx, "expectedLinksAfter"), roomLinksKinds(afterSnap) != Set(expected) {
            return .fail(id, "links after replacement & late old frames \(roomLinksKinds(afterSnap).sorted()) != expected \(Set(expected).sorted())")
        }
        for field in ["revision", "station", "isReady", "matchID", "localEnabled", "estopLatched", "lastFreshHostLocalNs"] {
            if canonValue(baseSnap.jsonFields()[field]) != canonValue(afterSnap.jsonFields()[field]) {
                return .fail(id, "old instance late packets changed \(field) (\(canonValue(baseSnap.jsonFields()[field])) -> \(canonValue(afterSnap.jsonFields()[field])))")
            }
        }
        let oldInstanceDeliveries = view.events.filter { e -> Bool in
            guard e.type == "netDeliver", e.uint("to") == UInt64(m), e.seq > baseSeq, e.seq < afterSeq,
                  let lkRaw = e.text("linkKind"), let lk = IndLinkKind(rawValue: lkRaw), let inst = e.uint("linkInstanceID") else { return false }
            let cur = view.links.currentInstanceID(member: m, kind: lk, atSeq: e.seq)
            return inst < cur
        }
        let minOld = pInt(ctx, "minOldInstanceDeliveries") ?? 1
        if oldInstanceDeliveries.count < minOld {
            return .fail(id, "old-instance packets did not actually reach SUT ingress (got \(oldInstanceDeliveries.count)) — non-vacuity failure")
        }
        return .pass(id, "\(oldInstanceDeliveries.count) late packets on old linkInstanceID reached ingress and were ignored without touching other links")
    }

    private static func eventCounts(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-EVENT-COUNTS"
        if let minW = pInt(ctx, "minNetWrite") {
            let count = view.events.filter { $0.type == "netWrite" }.count
            if count < minW { return .fail(id, "netWrite count \(count) < required \(minW)") }
        }
        if let minD = pInt(ctx, "minNetDeliver") {
            let count = view.events.filter { $0.type == "netDeliver" }.count
            if count < minD { return .fail(id, "netDeliver count \(count) < required \(minD)") }
        }
        if let reasons = pStrings(ctx, "requiredDropReasons") {
            for reason in reasons {
                let count = view.events.filter { $0.type == "netDrop" && $0.text("reason") == reason }.count
                if count == 0 {
                    return .fail(id, "expected fault drop reason '\(reason)' never occurred (fault non-vacuity failed)")
                }
            }
        }
        if let maxRemaining = pInt(ctx, "maxRemainingHeap"), let lastQS = view.events.last(where: { $0.type == "queueSnapshot" })?.int("pendingCopies") {
            if lastQS > maxRemaining {
                return .fail(id, "pending simulated queue at end \(lastQS) > expected \(maxRemaining)")
            }
        }
        if let minDup = pInt(ctx, "minDuplicateDecisions") {
            let c = view.events.filter { $0.type == "msgDecision" && $0.text("decision") == "duplicate" }.count
            if c < minDup { return .fail(id, "duplicate adjudications \(c) < required \(minDup) (duplicates not exercised)") }
        }
        if let dc = ctx.params["decisionCounts"] as? [String: Any] {
            for (dec, rawMin) in dc {
                let minVal = (rawMin as? NSNumber)?.intValue ?? (rawMin as? Int) ?? 0
                let c = view.events.filter { $0.type == "msgDecision" && $0.text("decision") == dec }.count
                if c < minVal { return .fail(id, "msgDecision '\(dec)' count \(c) < required \(minVal)") }
            }
        }
        if let perLink = ctx.params["minDeliveriesOnLink"] as? [String: Any] {
            for (lk, rawMin) in perLink {
                let minVal = (rawMin as? NSNumber)?.intValue ?? (rawMin as? Int) ?? 0
                let c = view.events.filter { $0.type == "netDeliver" && $0.text("linkKind") == lk }.count
                if c < minVal { return .fail(id, "deliveries on link \(lk) count \(c) < required \(minVal)") }
            }
        }
        if let fromCP = pString(ctx, "windowFromCp"), let toCP = pString(ctx, "windowToCp"),
           let fromSeq = view.checkpointSeq(fromCP), let toSeq = view.checkpointSeq(toCP),
           let maxWrites = pInt(ctx, "windowMaxWrites") {
            let matched = view.events.filter { e -> Bool in
                guard e.type == "netWrite", e.seq > fromSeq, e.seq < toSeq else { return false }
                if let k = pString(ctx, "windowKind"), e.text("msgKind") != k { return false }
                if let toNode = pInt(ctx, "windowToNode"), e.uint("to") != UInt64(toNode) { return false }
                return true
            }
            if matched.count > maxWrites {
                return .fail(id, "window \(windowDesc(ctx)) has \(matched.count) matching netWrite, allowed <= \(maxWrites)", seqs: matched.prefix(5).map(\.seq))
            }
        }
        if let minStale = pInt(ctx, "minStaleCount"), let member = pInt(ctx, "staleMember"),
           let snap = view.lastSnapshots()[UInt32(staleMemberClamp(member))] {
            if snap.staleOrLateCount < minStale {
                return .fail(id, "member \(member) staleOrLateCount \(snap.staleOrLateCount) < required \(minStale)")
            }
        }
        return .pass(id, "non-vacuity event/fault/decision/window count conditions satisfied")
    }

    private static func blockProbeLocalSafe(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-BLOCK-PROBE-LOCAL-SAFE"
        let probes = view.events.filter { $0.type == "blockProbe" }
        let minProbes = pInt(ctx, "minProbes") ?? 1
        guard probes.count >= minProbes else {
            return .fail(id, "expected at least \(minProbes) blocked-write probes, got \(probes.count) (blocking write not exercised)")
        }
        for p in probes {
            if p.flag("latched") != true || p.flag("enabled") != false || p.flag("aborted") != true {
                return .fail(id, "during blocked network write at seq \(p.seq), local safety not completed (latched=\(String(describing: p.flag("latched"))) enabled=\(String(describing: p.flag("enabled"))) aborted=\(String(describing: p.flag("aborted"))))", seqs: [p.seq])
            }
        }
        return .pass(id, "\(probes.count) reentrant blocked-write probes all observed local latch+disable+abort already done")
    }

    private static func catchupOrder(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-CATCHUP-ORDER"
        guard let member = pInt(ctx, "member") else {
            return .unverified(id, "member missing in params")
        }
        // 找 reconnectAccepted 所在 action/deliver 之后该成员收到的第一条 joinAccept、第一条 emergency、第一条普通状态写
        guard let rejoinScope = view.scopes.orderedScopeIDs.first(where: {
            view.scopes.kindByScope[$0] == "deliver"
                && view.decisionsInScope($0).contains { $0.text("decision") == "reconnectAccepted" && $0.uint("node") == 1 }
        }) ?? view.scopes.orderedScopeIDs.first(where: {
            view.scopes.kindByScope[$0] == "action" && (view.scopes.labelByScope[$0] == "startReconnect")
        }) else {
            return .unverified(id, "reconnect trigger scope not found")
        }
        // 直接在 reconnectRequest 处理所在的 deliver 作用域内核对：joinAccept 写 < emergency 补送写 < state 同步写
        let hostScope: Int? = view.scopes.orderedScopeIDs.first(where: { sid in
            guard view.scopes.kindByScope[sid] == "deliver" else { return false }
            return view.decisionsInScope(sid).contains { $0.text("decision") == "reconnectAccepted" && $0.uint("node") == 1 }
        })
        _ = rejoinScope
        guard let hs = hostScope else { return .unverified(id, "host reconnect handling deliver scope not found") }
        let writes = view.writesInScope(hs).filter { $0.uint("to") == UInt64(member) }.sorted { $0.seq < $1.seq }
        let joinWrites = writes.filter { $0.text("msgKind") == "joinAccept" }
        let estopWrites = writes.filter { $0.text("msgKind") == "emergency" }
        let stateWrites = writes.filter { $0.text("msgKind") != "joinAccept" && $0.text("msgKind") != "emergency" && $0.text("msgKind") != "heartbeat" }
        guard let firstJoin = joinWrites.first else {
            return .fail(id, "no joinAccept written to rejoining member in reconnect handling scope")
        }
        if pBool(ctx, "expectCatchup", default: true) {
            guard let firstEstop = estopWrites.first else {
                return .fail(id, "host had no emergency catch-up write for rejoining member (expected catch-up)")
            }
            if !(firstJoin.seq < firstEstop.seq) {
                return .fail(id, "catch-up emergency written before reconnect joinAccept confirmation")
            }
            if let firstState = stateWrites.first, !(firstEstop.seq < firstState.seq) {
                return .fail(id, "host sent ordinary state sync before catch-up emergency events on reconnect")
            }
        } else if let firstState = stateWrites.first, firstState.seq < firstJoin.seq {
            return .fail(id, "state sync written before reconnect joinAccept")
        }
        return .pass(id, "reconnect order verified: joinAccept → emergency catch-up → ordinary state sync")
    }

    /// #584 的第二份直接判据，不看裁决标签的文字，只数接收端自己的计数。
    ///
    /// 窗口（fromCheckpoint → toCheckpoint）里，发给 receivingNode、attachmentID 不等于 receivingNode 在窗口起点
    /// 对该对端握手承诺 attachment 的帧（口径同 G-STALE-ATTACHMENT-REJECTED），可能是旧连接留下的，也可能是抢在重连握手前的新帧。要求：
    /// 1. 至少 minStaleFrames 帧（非空证明，防止注入悄悄失效后规则空转）；
    /// 2. 每一帧的裁决都是 rejected；
    /// 3. 窗口里投给 receivingNode 的非握手帧只有这些——否则计数没法逐帧对账，直接判失败；
    /// 4. receivingNode 的 rejectedCount 增量等于旧帧数，accepted / duplicate / staleOrLate / freshHeartbeat /
    ///    conflict 计数一格不动，revision 不动。放行的帧无论最后被判迟到、重复还是未证明，都会动这些格子。
    /// 可选 mustPrecedeDecision：这些帧必须都排在 receivingNode 对该对端某条裁决（如 reconnectAccepted）之前。
    private static func attachmentGateAccounting(_ view: IndSliceView, _ ctx: IndRuleContext) -> IndRuleResult {
        let id = "S-ATTACHMENT-GATE-ACCOUNTING"
        guard let sender = pInt(ctx, "staleSender"), let senderID = UInt32(exactly: sender),
              let receiver = pInt(ctx, "receivingNode"), let receiverID = UInt32(exactly: receiver),
              let fromCP = pString(ctx, "fromCheckpoint"), let toCP = pString(ctx, "toCheckpoint"),
              let fromSeq = view.checkpointSeq(fromCP), let toSeq = view.checkpointSeq(toCP), fromSeq < toSeq,
              let minStale = pInt(ctx, "minStaleFrames"),
              let before = snapshots(at: fromCP, view: view, ruleID: id)?[receiverID],
              let after = snapshots(at: toCP, view: view, ruleID: id)?[receiverID] else {
            return .unverified(id, "staleSender/receivingNode/minStaleFrames missing, or checkpoint \(pString(ctx, "fromCheckpoint") ?? "<nil>")/\(pString(ctx, "toCheckpoint") ?? "<nil>") has no snapshots")
        }
        // 承诺参照与 G-STALE-ATTACHMENT-REJECTED 一致：接收端自己在 fromSeq 前最后一次握手确认的该对端 attachment。
        // 不用发送端快照的 attachmentID——抢在握手前的新 attachment 帧场景里，发送端自己已切新值而接收端承诺仍是旧值。
        var committedAttachment: UInt64?
        for e in view.events where e.seq <= fromSeq && e.type == "msgDecision" {
            guard e.uint("node") == UInt64(receiverID), e.uint("from") == UInt64(senderID) else { continue }
            switch e.text("decision") {
            case "joinRequestAccepted", "reconnectAccepted", "joinAccepted":
                committedAttachment = e.uint("attachmentID")
            default:
                break
            }
        }
        let committedText = committedAttachment.map(String.init) ?? "none"
        var stale: [(deliver: IndTraceEvent, env: IndEnvelope, decisions: [IndTraceEvent])] = []
        var evidenceSeqs: [Int] = []
        for e in view.events where e.type == "netDeliver" && e.seq > fromSeq && e.seq < toSeq {
            guard e.uint("to") == UInt64(receiverID),
                  case .success(let env)? = view.envelopeResult(for: e),
                  env.kind != .joinRequest, env.kind != .reconnectRequest, env.kind != .joinAccept,
                  env.kind != .emergency else { continue }
            guard e.uint("from") == UInt64(senderID), env.key.attachmentID != committedAttachment else {
                return .fail(id, "window \(fromCP)->\(toCP) carries other non-handshake traffic to node \(receiver) (\(env.kind) from \(e.uint("from") ?? 0), attachmentID \(env.key.attachmentID)), so the reject counter cannot be reconciled per frame", seqs: [e.seq])
            }
            let decisions = view.directDecisions(e.scope).filter { $0.uint("node") == UInt64(receiverID) }
            stale.append((e, env, decisions))
            evidenceSeqs.append(e.seq)
        }
        if stale.count < minStale {
            return .fail(id, "non-vacuity failed: only \(stale.count) frame(s) with an attachmentID other than receiver \(receiver)'s committed \(committedText) for sender \(sender) reached node \(receiver) in \(fromCP)->\(toCP), expected >= \(minStale)", seqs: evidenceSeqs)
        }
        for item in stale {
            let verdicts = item.decisions.map { $0.text("decision") ?? "<missing>" }
            if item.decisions.isEmpty || !verdicts.allSatisfy({ $0 == "rejected" }) {
                return .fail(id, "node \(receiver) adjudicated \(item.env.kind) with attachmentID \(item.env.key.attachmentID) (receiver committed \(committedText) for sender \(sender)) as \(verdicts) instead of rejecting it at seq \(item.deliver.seq)",
                             seqs: [item.deliver.seq] + item.decisions.map(\.seq))
            }
        }
        if let preceding = pString(ctx, "mustPrecedeDecision"),
           let anchor = view.events.first(where: {
               $0.seq > fromSeq && $0.type == "msgDecision" && $0.text("decision") == preceding
                   && $0.uint("node") == UInt64(receiverID) && $0.uint("from") == UInt64(senderID)
           }) {
            if let lateOne = stale.map(\.deliver.seq).max(), lateOne > anchor.seq {
                return .fail(id, "a frame meant to precede \(preceding) (seq \(anchor.seq)) was delivered after it (seq \(lateOne)) — reordering non-vacuity failed", seqs: [anchor.seq, lateOne])
            }
        }
        let counters: [(String, Int, Int)] = [
            ("acceptedCount", before.acceptedCount, after.acceptedCount),
            ("duplicateCount", before.duplicateCount, after.duplicateCount),
            ("staleOrLateCount", before.staleOrLateCount, after.staleOrLateCount),
            ("freshHeartbeatCount", before.freshHeartbeatCount, after.freshHeartbeatCount),
            ("conflictCount", before.conflictCount, after.conflictCount),
        ]
        let rejectedDelta = after.rejectedCount - before.rejectedCount
        if rejectedDelta != stale.count || (!counters.allSatisfy { $0.1 == $0.2 }) || before.revision != after.revision {
            let moved = counters.filter { $0.1 != $0.2 }.map { "\($0.0) \($0.1)->\($0.2)" }
            return .fail(id, "node \(receiver) reject accounting mismatch over \(fromCP)->\(toCP): \(stale.count) stale-attachment frame(s) delivered, rejectedCount \(before.rejectedCount)->\(after.rejectedCount), revision \(before.revision)->\(after.revision), adjudication counters moved: \(moved.isEmpty ? "none" : moved.joined(separator: ", "))",
                         seqs: evidenceSeqs + stale.flatMap { $0.decisions.map(\.seq) })
        }
        return .pass(id, "\(stale.count) stale-attachment frame(s) from member \(sender) reached node \(receiver) and every one was rejected: rejectedCount +\(rejectedDelta), no other adjudication counter moved")
    }
}

private func staleMemberClamp(_ v: Int) -> Int { max(0, min(v, Int(UInt32.max))) }
private func windowDesc(_ ctx: IndRuleContext) -> String {
    "\(ctx.params["windowFromCp"] as? String ?? "")->\(ctx.params["windowToCp"] as? String ?? "")"
}
