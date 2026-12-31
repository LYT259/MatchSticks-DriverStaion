import Foundation
import DSCore
import DSCoreRoomBenchEvidence

// Trace 与本地安全监控端点：所有事件按真实调用先后拿单调 seq，跨电脑不直接比较未校时的本地时钟。

let indTraceReservedKeys: Set<String> = ["seq", "scenario", "scope", "simTimeNs", "type"]

struct IndTraceEvent {
    var seq: Int
    var scenario: String
    var scope: Int
    var simTimeNs: UInt64
    var type: String
    var fields: [String: Any]

    func jsonObject() -> [String: Any] {
        var out: [String: Any] = [
            "seq": NSNumber(value: seq),
            "scenario": scenario,
            "scope": NSNumber(value: scope),
            "simTimeNs": NSNumber(value: simTimeNs),
            "type": type,
        ]
        for (key, value) in fields where !indTraceReservedKeys.contains(key) {
            out[key] = value
        }
        return out
    }
}

final class IndTraceRecorder {
    private let lock = NSLock()
    private var eventsStorage: [IndTraceEvent] = []
    private var scenarioStorage: String = "setup"
    private var stacksByThread: [Int: [Int]] = [:]
    private var nextScope: Int = 1
    private var nextThreadTag: Int = 1
    private var batchCounter: Int = 0

    var currentScenario: String {
        get { lock.lock(); defer { lock.unlock() }; return scenarioStorage }
        set { lock.lock(); scenarioStorage = newValue; lock.unlock() }
    }

    var events: [IndTraceEvent] {
        lock.lock(); defer { lock.unlock() }
        return eventsStorage
    }

    func nextNetworkBatch() {
        lock.lock(); batchCounter &+= 1; lock.unlock()
    }

    private func threadTagUnsafe() -> Int {
        if Thread.isMainThread { return 0 }
        let dict = Thread.current.threadDictionary
        if let existing = dict["ind.trace.threadTag"] as? Int { return existing }
        let tag = nextThreadTag
        nextThreadTag += 1
        dict["ind.trace.threadTag"] = tag
        return tag
    }

    private func activeScopeUnsafe(for threadTag: Int) -> Int {
        stacksByThread[threadTag]?.last ?? 0
    }

    var activeScope: Int {
        lock.lock(); defer { lock.unlock() }
        return activeScopeUnsafe(for: threadTagUnsafe())
    }

    @discardableResult
    func emit(_ type: String, simTimeNs: UInt64, fields: [String: Any] = [:]) -> Int {
        lock.lock(); defer { lock.unlock() }
        return emitUnsafe(type, simTimeNs: simTimeNs, fields: fields)
    }

    private func emitUnsafe(_ type: String, simTimeNs: UInt64, fields: [String: Any]) -> Int {
        let tag = threadTagUnsafe()
        let ownScope = activeScopeUnsafe(for: tag)
        let causalScope = ownScope != 0 ? ownScope : activeScopeUnsafe(for: 0)
        var f = fields
        f["thread"] = NSNumber(value: tag)
        f["batch"] = NSNumber(value: batchCounter)
        f["causalScope"] = NSNumber(value: causalScope)
        let seq = eventsStorage.count
        eventsStorage.append(IndTraceEvent(seq: seq, scenario: scenarioStorage,
                                           scope: ownScope,
                                           simTimeNs: simTimeNs, type: type, fields: f))
        return seq
    }

    @discardableResult
    func beginScope(kind: String, label: String, node: UInt32?, simTimeNs: UInt64) -> Int {
        lock.lock(); defer { lock.unlock() }
        let tag = threadTagUnsafe()
        let parent = activeScopeUnsafe(for: tag)
        let scopeID = nextScope
        nextScope += 1
        stacksByThread[tag, default: []].append(scopeID)
        var fields: [String: Any] = [
            "kind": kind, "label": label, "scopeID": NSNumber(value: scopeID),
            "parentScope": NSNumber(value: parent),
        ]
        if let node { fields["node"] = NSNumber(value: node) }
        _ = emitUnsafe("scopeBegin", simTimeNs: simTimeNs, fields: fields)
        return scopeID
    }

    func endScope(simTimeNs: UInt64) {
        lock.lock(); defer { lock.unlock() }
        let tag = threadTagUnsafe()
        guard var stack = stacksByThread[tag], let top = stack.popLast() else {
            _ = emitUnsafe("traceStructureError", simTimeNs: simTimeNs, fields: ["reason": "endScopeWithoutBegin"])
            return
        }
        stacksByThread[tag] = stack
        _ = emitUnsafe("scopeEnd", simTimeNs: simTimeNs, fields: ["closedScope": NSNumber(value: top)])
    }

    var unclosedScopeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return stacksByThread.values.reduce(0) { $0 + $1.count }
    }

    func endAllScopesForCleanup(simTimeNs: UInt64) {
        lock.lock(); defer { lock.unlock() }
        for (tag, stack) in stacksByThread where tag != 0 && !stack.isEmpty {
            stacksByThread[tag] = []
            _ = emitUnsafe("traceStructureError", simTimeNs: simTimeNs, fields: ["reason": "backgroundScopeLeftOpen"])
        }
        while let top = stacksByThread[0]?.popLast() {
            _ = emitUnsafe("scopeEnd", simTimeNs: simTimeNs, fields: ["closedScope": NSNumber(value: top)])
        }
    }

    func setField(_ key: String, value: Any, onEventAtSeq seq: Int) {
        lock.lock(); defer { lock.unlock() }
        if seq >= 0, seq < eventsStorage.count, eventsStorage[seq].seq == seq {
            eventsStorage[seq].fields[key] = value
            return
        }
        guard let idx = eventsStorage.firstIndex(where: { $0.seq == seq }) else { return }
        eventsStorage[idx].fields[key] = value
    }
}

func indCanonicalJSONLine(_ object: [String: Any]) -> Data {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          !data.isEmpty else {
        var fallback = Data("{\"__encodeError\":true}\n".utf8)
        fallback.removeLast()
        return fallback
    }
    return data
}

enum IndStrict {
    static func uint(_ object: [String: Any], _ key: String) -> UInt64? { EvidenceValue.unsignedInteger(object[key]) }
    static func signedInt64(_ object: [String: Any], _ key: String) -> Int64? {
        guard let number = object[key] as? NSNumber, !(object[key] is String) else { return nil }
        let ptr = number.objCType
        let first = ptr[0]
        guard first != 0, ptr[1] == 0 else { return nil }
        switch first {
        case 0x71 /* 'q' */, 0x69 /* 'i' */, 0x73 /* 's' */, 0x6C /* 'l' */:
            return number.int64Value
        case 0x51 /* 'Q' */, 0x49 /* 'I' */, 0x53 /* 'S' */, 0x4C /* 'L' */:
            let v = number.int64Value
            return v >= 0 ? v : nil
        default:
            return nil
        }
    }
    static func timestamp(_ object: [String: Any], _ key: String) -> UInt64? { EvidenceValue.timestamp(object[key]) }
    static func int(_ object: [String: Any], _ key: String) -> Int? {
        guard let value = EvidenceValue.unsignedInteger(object[key]), value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }
    static func flag(_ object: [String: Any], _ key: String) -> Bool? { EvidenceValue.flag(object[key]) }
    static func text(_ object: [String: Any], _ key: String) -> String? { EvidenceValue.text(object[key]) }
    static func object(_ object: [String: Any], _ key: String) -> [String: Any]? { EvidenceValue.object(object[key]) }
    static func array(_ object: [String: Any], _ key: String) -> [Any]? { EvidenceValue.array(object[key]) }
    static func optionalText(_ object: [String: Any], _ key: String) -> String?? {
        guard let value = object[key] else { return nil }
        if EvidenceValue.isNull(value) { return .some(nil) }
        guard let text = value as? String else { return nil }
        return .some(text)
    }
    static func optionalInt(_ object: [String: Any], _ key: String) -> Int?? {
        guard let value = object[key] else { return nil }
        if EvidenceValue.isNull(value) { return .some(nil) }
        guard let number = EvidenceValue.unsignedInteger(value), number <= UInt64(Int.max) else { return nil }
        return .some(Int(number))
    }
    static func optionalTimestamp(_ object: [String: Any], _ key: String) -> UInt64?? {
        guard let value = object[key] else { return nil }
        if EvidenceValue.isNull(value) { return .some(nil) }
        guard let ts = EvidenceValue.timestamp(value) else { return nil }
        return .some(ts)
    }
}

struct IndNodeSnapshot: Equatable {
    var memberID: UInt32
    var alive: Bool
    var stage: String
    var station: Int?
    var isReady: Bool
    var readyConsent: Bool
    var revision: UInt64
    var fingerprint: UInt32
    var localMatchState: String
    var matchID: UInt32?
    var localAbortReason: String?
    var localEnabled: Bool
    var robotConnection: String
    var robotLinkKind: String
    var estopLatched: Bool
    var sutEstopLatched: Bool
    var estopApplyTotal: Int
    var abortCount: Int
    var disableCount: Int
    var attachmentID: UInt64
    var membershipID: String
    var presenceHost: String
    var lastFreshHostLocalNs: UInt64?
    var freshHeartbeatCount: Int
    var acceptedCount: Int
    var duplicateCount: Int
    var staleOrLateCount: Int
    var rejectedCount: Int
    var conflictCount: Int
    var participantIDs: [Int]
    var roomLinks: [[String: Any]]

    func sameState(as other: IndNodeSnapshot) -> Bool {
        memberID == other.memberID && alive == other.alive && stage == other.stage
            && station == other.station && isReady == other.isReady && readyConsent == other.readyConsent
            && revision == other.revision && fingerprint == other.fingerprint
            && localMatchState == other.localMatchState && matchID == other.matchID
            && localAbortReason == other.localAbortReason && localEnabled == other.localEnabled
            && robotConnection == other.robotConnection && robotLinkKind == other.robotLinkKind
            && estopLatched == other.estopLatched && sutEstopLatched == other.sutEstopLatched
            && estopApplyTotal == other.estopApplyTotal && abortCount == other.abortCount
            && disableCount == other.disableCount && attachmentID == other.attachmentID
            && membershipID == other.membershipID && presenceHost == other.presenceHost
            && lastFreshHostLocalNs == other.lastFreshHostLocalNs
            && freshHeartbeatCount == other.freshHeartbeatCount
            && participantIDs == other.participantIDs && roomLinks.count == other.roomLinks.count
    }

    static func == (lhs: IndNodeSnapshot, rhs: IndNodeSnapshot) -> Bool {
        lhs.memberID == rhs.memberID && lhs.alive == rhs.alive && lhs.stage == rhs.stage
            && lhs.station == rhs.station && lhs.isReady == rhs.isReady && lhs.readyConsent == rhs.readyConsent
            && lhs.revision == rhs.revision && lhs.fingerprint == rhs.fingerprint
            && lhs.localMatchState == rhs.localMatchState && lhs.matchID == rhs.matchID
            && lhs.localAbortReason == rhs.localAbortReason && lhs.localEnabled == rhs.localEnabled
            && lhs.robotConnection == rhs.robotConnection && lhs.robotLinkKind == rhs.robotLinkKind
            && lhs.estopLatched == rhs.estopLatched && lhs.sutEstopLatched == rhs.sutEstopLatched
            && lhs.estopApplyTotal == rhs.estopApplyTotal && lhs.abortCount == rhs.abortCount
            && lhs.disableCount == rhs.disableCount && lhs.attachmentID == rhs.attachmentID
            && lhs.membershipID == rhs.membershipID && lhs.presenceHost == rhs.presenceHost
            && lhs.lastFreshHostLocalNs == rhs.lastFreshHostLocalNs
            && lhs.freshHeartbeatCount == rhs.freshHeartbeatCount
            && lhs.acceptedCount == rhs.acceptedCount && lhs.duplicateCount == rhs.duplicateCount
            && lhs.staleOrLateCount == rhs.staleOrLateCount && lhs.rejectedCount == rhs.rejectedCount
            && lhs.conflictCount == rhs.conflictCount && lhs.participantIDs == rhs.participantIDs
            && lhs.roomLinksJSON() == rhs.roomLinksJSON()
    }

    func roomLinksJSON() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: roomLinks, options: [.sortedKeys]) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    func jsonFields() -> [String: Any] {
        let fields: [String: Any] = [
            "node": NSNumber(value: memberID),
            "alive": alive,
            "stage": stage,
            "station": station.map { NSNumber(value: $0) } ?? NSNull(),
            "isReady": isReady,
            "readyConsent": readyConsent,
            "revision": NSNumber(value: revision),
            "fingerprint": NSNumber(value: fingerprint),
            "localMatchState": localMatchState,
            "matchID": matchID.map { NSNumber(value: $0) } ?? NSNull(),
            "localAbortReason": localAbortReason ?? NSNull(),
            "localEnabled": localEnabled,
            "robotConnection": robotConnection,
            "robotLinkKind": robotLinkKind,
            "estopLatched": estopLatched,
            "sutEstopLatched": sutEstopLatched,
            "estopApplyTotal": NSNumber(value: estopApplyTotal),
            "abortCount": NSNumber(value: abortCount),
            "disableCount": NSNumber(value: disableCount),
            "attachmentID": NSNumber(value: attachmentID),
            "membershipID": membershipID,
            "presenceHost": presenceHost,
            "lastFreshHostLocalNs": lastFreshHostLocalNs.map { NSNumber(value: $0) } ?? NSNull(),
            "freshHeartbeatCount": NSNumber(value: freshHeartbeatCount),
            "acceptedCount": NSNumber(value: acceptedCount),
            "duplicateCount": NSNumber(value: duplicateCount),
            "staleOrLateCount": NSNumber(value: staleOrLateCount),
            "rejectedCount": NSNumber(value: rejectedCount),
            "conflictCount": NSNumber(value: conflictCount),
            "participantIDs": participantIDs.map { NSNumber(value: $0) },
            "roomLinks": roomLinks,
        ]
        return fields
    }

    static func fromTraceFields(_ object: [String: Any]) -> IndNodeSnapshot? {
        guard let node = IndStrict.uint(object, "node"), node <= UInt32.max,
              let alive = IndStrict.flag(object, "alive"),
              let stage = IndStrict.text(object, "stage"),
              let stationWrap = IndStrict.optionalInt(object, "station"),
              let isReady = IndStrict.flag(object, "isReady"),
              let readyConsent = IndStrict.flag(object, "readyConsent"),
              let revision = IndStrict.uint(object, "revision"),
              let fingerprint = IndStrict.uint(object, "fingerprint"), fingerprint <= UInt64(UInt32.max),
              let localMatchState = IndStrict.text(object, "localMatchState"),
              let matchIDWrap = IndStrict.optionalInt(object, "matchID"),
              let abortWrap = IndStrict.optionalText(object, "localAbortReason"),
              let localEnabled = IndStrict.flag(object, "localEnabled"),
              let robotConnection = IndStrict.text(object, "robotConnection"),
              let robotLinkKind = IndStrict.text(object, "robotLinkKind"),
              let estopLatched = IndStrict.flag(object, "estopLatched"),
              let sutEstopLatched = IndStrict.flag(object, "sutEstopLatched"),
              let estopApplyTotal = IndStrict.int(object, "estopApplyTotal"),
              let abortCount = IndStrict.int(object, "abortCount"),
              let disableCount = IndStrict.int(object, "disableCount"),
              let attachmentID = IndStrict.uint(object, "attachmentID"),
              let membershipID = IndStrict.text(object, "membershipID"),
              let presenceHost = IndStrict.text(object, "presenceHost"),
              let lastFreshWrap = IndStrict.optionalTimestamp(object, "lastFreshHostLocalNs"),
              let freshHeartbeatCount = IndStrict.int(object, "freshHeartbeatCount"),
              let acceptedCount = IndStrict.int(object, "acceptedCount"),
              let duplicateCount = IndStrict.int(object, "duplicateCount"),
              let staleOrLateCount = IndStrict.int(object, "staleOrLateCount"),
              let rejectedCount = IndStrict.int(object, "rejectedCount"),
              let conflictCount = IndStrict.int(object, "conflictCount"),
              let participantRaw = IndStrict.array(object, "participantIDs"),
              let roomLinks = IndStrict.array(object, "roomLinks") else { return nil }

        var participants: [Int] = []
        for item in participantRaw {
            guard let value = EvidenceValue.unsignedInteger(item), value <= UInt64(Int.max) else { return nil }
            participants.append(Int(value))
        }
        var links: [[String: Any]] = []
        for item in roomLinks {
            guard let dict = item as? [String: Any],
                  IndStrict.uint(dict, "peer") != nil,
                  IndStrict.text(dict, "kind") != nil,
                  IndStrict.uint(dict, "instanceID") != nil,
                  IndStrict.text(dict, "state") != nil else { return nil }
            links.append(dict)
        }
        if let s = stationWrap, !(0...5).contains(s) { return nil }
        if let m = matchIDWrap, m > Int(UInt32.max) { return nil }
        return IndNodeSnapshot(
            memberID: UInt32(node), alive: alive, stage: stage, station: stationWrap,
            isReady: isReady, readyConsent: readyConsent, revision: revision,
            fingerprint: UInt32(fingerprint), localMatchState: localMatchState,
            matchID: matchIDWrap.map { UInt32($0) }, localAbortReason: abortWrap,
            localEnabled: localEnabled, robotConnection: robotConnection, robotLinkKind: robotLinkKind, estopLatched: estopLatched, sutEstopLatched: sutEstopLatched,
            estopApplyTotal: estopApplyTotal, abortCount: abortCount, disableCount: disableCount,
            attachmentID: attachmentID, membershipID: membershipID, presenceHost: presenceHost,
            lastFreshHostLocalNs: lastFreshWrap, freshHeartbeatCount: freshHeartbeatCount,
            acceptedCount: acceptedCount, duplicateCount: duplicateCount,
            staleOrLateCount: staleOrLateCount, rejectedCount: rejectedCount,
            conflictCount: conflictCount, participantIDs: participants.sorted(), roomLinks: links
        )
    }
}

/// 本机安全输出的落点监控：只忠实记录 SUT 调用了什么本机安全命令，不替 SUT 补失能或补中止，也不自动清急停。
final class IndLocalSafetyEndpoint {
    let memberID: UInt32
    private unowned let trace: IndTraceRecorder
    private let clockNs: () -> UInt64
    private let simTimeNs: () -> UInt64

    private(set) var enabled = false
    private(set) var estopLatched = false
    private(set) var estopApplyTotal = 0
    private(set) var abortCount = 0
    private(set) var disableCount = 0
    private(set) var enableCount = 0
    private(set) var appliedIncidentIDs: [String] = []
    private(set) var lastAbortReason: String?

    init(memberID: UInt32, trace: IndTraceRecorder,
         clockNs: @escaping () -> UInt64, simTimeNs: @escaping () -> UInt64) {
        self.memberID = memberID
        self.trace = trace
        self.clockNs = clockNs
        self.simTimeNs = simTimeNs
    }

    private func record(_ kind: String, reason: String, incidentID: String? = nil) {
        var fields: [String: Any] = [
            "node": NSNumber(value: memberID),
            "kind": kind,
            "reason": reason,
            "deviceClockNs": NSNumber(value: clockNs()),
            "incidentID": incidentID ?? NSNull(),
        ]
        fields["enabledAfter"] = enabled
        fields["latchedAfter"] = estopLatched
        trace.emit("safetyOutput", simTimeNs: simTimeNs(), fields: fields)
    }

    func enable(reason: String) {
        enabled = true
        enableCount += 1
        record("enable", reason: reason)
    }

    func disable(reason: String) {
        enabled = false
        disableCount += 1
        record("disable", reason: reason)
    }

    func latchEstop(incidentID: String, reason: String) {
        estopLatched = true
        estopApplyTotal += 1
        appliedIncidentIDs.append(incidentID)
        record("estopLatch", reason: reason, incidentID: incidentID)
    }

    func localManualReset(reason: String = "operatorLocalReset") {
        estopLatched = false
        record("localEstopReset", reason: reason)
    }

    func abortMatch(reason: String) {
        abortCount += 1
        lastAbortReason = reason
        record("abortMatch", reason: reason)
    }
}


extension IndTraceEvent {
    func uint(_ key: String) -> UInt64? { IndStrict.uint(fields, key) }
    func int(_ key: String) -> Int? { IndStrict.int(fields, key) }
    func signed(_ key: String) -> Int64? { IndStrict.signedInt64(fields, key) }
    func flag(_ key: String) -> Bool? { IndStrict.flag(fields, key) }
    func text(_ key: String) -> String? { IndStrict.text(fields, key) }
    func optInt(_ key: String) -> Int?? { IndStrict.optionalInt(fields, key) }
    func optTimestamp(_ key: String) -> UInt64?? { IndStrict.optionalTimestamp(fields, key) }
}
