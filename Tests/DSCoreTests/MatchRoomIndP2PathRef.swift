import Foundation
import DSCore

// Stage B-P2 独立参考模型：按 docs/protocol/msrm-v2-multilink-core.md 与 ADR-0031 独立实现链路注册表状态转移。
// 只用生产公开值类型（Effect/Outbound/Snapshot 枚举与结构体构造）承载比较结果，不调用生产注册表任何方法。

func p2RefEncodableFrameBytes(_ frame: MatchRoomMultilinkProtocol.Frame) -> [UInt8]? {
    guard let ref = P1RFrame.fromProd(frame) else { return nil }
    let ok: Bool
    switch ref {
    case .ordinary(let m): ok = m.isWellFormed
    case .emergency(let inc): ok = inc.isWellFormed
    }
    guard ok else { return nil }
    return P1RWire.encode(ref)
}

func p2AggEffectString(_ e: MatchRoomMultilinkEffect) -> String {
    func keyStr(_ k: MatchRoomMultilinkProtocol.MessageKey) -> String {
        "\(k.roomID.rawValue):\(k.senderID.rawValue):\(P1IndHex.hex(k.membershipID.bytes)):\(k.attachmentID):\(k.messageID)"
    }
    func incStr(_ i: MatchRoomMultilinkProtocol.Incident) -> String {
        "\(i.roomID.rawValue):\(i.originMemberID.rawValue):\(P1IndHex.hex(i.originMembershipID.bytes)):\(i.incidentSequence)"
    }
    switch e {
    case .accepted(let m):
        return "accepted(key=\(keyStr(m.key)),kind=\(m.kind.rawValue),rev=\(m.revision),fp=\(m.stateFingerprint))"
    case .heartbeatIgnored(let k, let v):
        return "heartbeatIgnored(key=\(keyStr(k)),v=\(String(describing: v)))"
    case .duplicate(let k):
        return "duplicate(key=\(keyStr(k)))"
    case .late(let k, let reason):
        return "late(key=\(keyStr(k)),r=\(reason))"
    case .rejected(let reason):
        return "rejected(\(reason))"
    case .emergency(let inc):
        return "emergency(key=\(incStr(inc)))"
    case .clearReady(let m):
        return "clearReady(m=\(m.rawValue))"
    case .localDisableAndAbort(let m, let r):
        return "localDisableAndAbort(m=\(m.rawValue),r=\(r.rawValue))"
    case .peerOffline(let m, let r):
        return "peerOffline(m=\(m.rawValue),r=\(r.rawValue))"
    case .roomTerminated(let r):
        return "roomTerminated(r=\(r.rawValue))"
    case .removePeerFromMatch(let m, let mid):
        return "removePeerFromMatch(m=\(m.rawValue),match=\(mid.rawValue))"
    case .requestSnapshot(let m):
        return "requestSnapshot(m=\(m.rawValue))"
    case .linkDown(let id, let r):
        return "linkDown(m=\(id.memberID.rawValue),k=\(id.kind.rawValue),i=\(id.instanceID),r=\(r))"
    case .enqueue(let o):
        return "enqueue(id=\(o.id),m=\(o.link.memberID.rawValue),k=\(o.link.kind.rawValue),i=\(o.link.instanceID),c=\(o.isCritical ? 1 : 0),n=\(o.encoded.count),hex=\(P1IndHex.dataHex(o.encoded)))"
    }
}

struct P2RefPathRegistry {
    typealias P = MatchRoomMultilinkPath

    private struct LState {
        var state: P.State
        var lastPacketAt: TimeInterval?
        var outbox: [P.Outbound] = []
        var queuedBytes: Int = 0
        var downReason: String?
    }

    let limits: P.Limits
    private var links: [P.LinkID: LState] = [:]
    private var highest: [String: UInt64] = [:]
    private var pending: [P.Effect] = []
    private var nextID: UInt64 = 1

    init(limits: P.Limits) { self.limits = limits }

    private func key(_ id: P.LinkID) -> String { "\(id.memberID.rawValue):\(id.kind.rawValue)" }

    func availableLinks(for memberID: MatchRoomMemberID) -> [P.LinkID] {
        let ids = links.filter { $0.key.memberID == memberID && $0.value.state == .available }.map(\.key)
        return ids.sorted { a, b in
            a.kind.priority != b.kind.priority ? a.kind.priority < b.kind.priority : a.instanceID < b.instanceID
        }
    }

    func snapshot(for memberID: MatchRoomMemberID) -> [P.Snapshot] {
        links.filter { $0.key.memberID == memberID }.map { (lid, st) in
            P.Snapshot(link: lid, state: st.state, lastPacketAt: st.lastPacketAt,
                       queuedFrames: st.outbox.count, queuedBytes: st.queuedBytes)
        }.sorted { a, b in
            a.link.kind.priority != b.link.kind.priority ? a.link.kind.priority < b.link.kind.priority : a.link.instanceID < b.link.instanceID
        }
    }

    private mutating func takeDown(_ id: P.LinkID, state: P.State, reason: String,
                                   reports: Bool = true, retainIDs: Set<UInt64>? = nil) {
        guard var st = links[id], st.state != .down else { return }
        if st.state == .protocolConflict && state == .protocolConflict { return }
        if let retainIDs {
            st.outbox = st.outbox.filter { retainIDs.contains($0.id) }
            st.queuedBytes = st.outbox.reduce(0) { $0 + $1.encoded.count }
        } else {
            st.outbox.removeAll()
            st.queuedBytes = 0
        }
        st.downReason = reason
        st.state = state
        links[id] = st
        if reports && (retainIDs == nil || st.outbox.isEmpty) {
            pending.append(.linkDown(id, reason: reason))
        }
    }

    private mutating func activate(_ id: P.LinkID) {
        highest[key(id)] = id.instanceID
        let siblings = links.keys.filter {
            $0.memberID == id.memberID && $0.kind == id.kind && $0 != id
        }.sorted { $0.instanceID < $1.instanceID }
        for s in siblings { takeDown(s, state: .down, reason: "replaced") }
        links[id]?.state = .available
    }

    mutating func register(_ id: P.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite, links[id]?.state != .down, links[id]?.state != .protocolConflict else { return false }
        let k = key(id)
        if links[id] == nil, let h = highest[k], id.instanceID <= h { return false }
        if let h = highest[k], id.instanceID < h { return false }
        if links[id] == nil {
            links[id] = LState(state: .available, lastPacketAt: nil, outbox: [], queuedBytes: 0, downReason: nil)
        }
        activate(id)
        return true
    }

    mutating func registerConnecting(_ id: P.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite, links[id] == nil else { return false }
        let k = key(id)
        if let h = highest[k], id.instanceID <= h { return false }
        highest[k] = id.instanceID
        links[id] = LState(state: .connecting, lastPacketAt: nil, outbox: [], queuedBytes: 0, downReason: nil)
        return true
    }

    mutating func markAvailable(_ id: P.LinkID, at now: TimeInterval) -> Bool {
        guard now.isFinite, let st = links[id], st.state != .down, st.state != .protocolConflict,
              highest[key(id)] == id.instanceID else { return false }
        activate(id)
        return true
    }

    mutating func remove(_ id: P.LinkID, at now: TimeInterval) {
        guard now.isFinite else { return }
        takeDown(id, state: .down, reason: "removed")
    }

    mutating func notePacket(on id: P.LinkID, at now: TimeInterval) {
        guard now.isFinite, var st = links[id], st.state == .available else { return }
        st.lastPacketAt = max(st.lastPacketAt ?? now, now)
        links[id] = st
    }

    private mutating func enqueue(_ encoded: [UInt8], on id: P.LinkID, critical: Bool,
                                  at now: TimeInterval, effects: inout [P.Effect]) -> Bool {
        guard var st = links[id] else { return false }
        if st.outbox.count >= limits.maxFrames || st.queuedBytes + encoded.count > limits.maxBytes {
            takeDown(id, state: .down, reason: "queueOverflow", reports: false)
            effects.append(.linkDown(id, reason: "queueOverflow"))
            return false
        }
        let out = P.Outbound(id: nextID, link: id, encoded: Data(encoded), isCritical: critical, enqueuedAt: now)
        nextID &+= 1
        st.outbox.append(out)
        st.queuedBytes += encoded.count
        links[id] = st
        effects.append(.enqueue(out))
        return true
    }

    mutating func send(_ frame: MatchRoomMultilinkProtocol.Frame, to memberID: MatchRoomMemberID,
                       only allowed: Set<P.LinkID>? = nil, at now: TimeInterval) -> [P.Effect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard let encoded = p2RefEncodableFrameBytes(frame) else { return [.rejected("malformedFrame")] }
        let critical: Bool
        switch frame {
        case .ordinary(let m): critical = m.kind != .log && m.kind != .diagnostic
        case .emergency: critical = true
        }
        var effects: [P.Effect] = []
        for lid in availableLinks(for: memberID) {
            if let allowed, !allowed.contains(lid) { continue }
            let ok = enqueue(encoded, on: lid, critical: critical, at: now, effects: &effects)
            if ok && !critical { break }
        }
        return effects
    }

    mutating func complete(_ outboundID: UInt64, at now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        for lid in Array(links.keys) {
            guard var st = links[lid], let idx = st.outbox.firstIndex(where: { $0.id == outboundID }) else { continue }
            let removed = st.outbox.remove(at: idx)
            st.queuedBytes -= removed.encoded.count
            if st.state == .protocolConflict && st.outbox.isEmpty {
                st.state = .down
                links[lid] = st
                pending.append(.linkDown(lid, reason: st.downReason ?? "protocolConflict"))
            } else {
                links[lid] = st
            }
            return true
        }
        return false
    }

    mutating func fail(_ outboundID: UInt64, at now: TimeInterval, reason: String) -> [P.Effect] {
        guard now.isFinite else { return [] }
        for lid in Array(links.keys) {
            guard var st = links[lid], let idx = st.outbox.firstIndex(where: { $0.id == outboundID }) else { continue }
            let removed = st.outbox.remove(at: idx)
            st.queuedBytes -= removed.encoded.count
            links[lid] = st
            takeDown(lid, state: .down, reason: reason, reports: false)
            return [.linkDown(lid, reason: reason)]
        }
        return []
    }

    mutating func markProtocolConflict(for memberID: MatchRoomMemberID, reason: String, retainIDs: Set<UInt64>?) {
        let candidates = links.keys.filter { $0.memberID == memberID }.sorted { a, b in
            a.kind.priority != b.kind.priority ? a.kind.priority < b.kind.priority : a.instanceID < b.instanceID
        }
        for id in candidates { takeDown(id, state: .protocolConflict, reason: reason, reports: true, retainIDs: retainIDs) }
    }

    mutating func removePeer(memberID: MatchRoomMemberID) {
        links = links.filter { $0.key.memberID != memberID }
        pending.removeAll { e in
            if case .linkDown(let id, _) = e { return id.memberID == memberID }
            return false
        }
    }

    mutating func poll(at now: TimeInterval) -> [P.Effect] {
        guard now.isFinite else { return [] }
        var effects = pending
        pending.removeAll()
        let sortedIDs = links.keys.sorted { a, b in
            if a.kind.priority != b.kind.priority { return a.kind.priority < b.kind.priority }
            if a.memberID != b.memberID { return a.memberID.rawValue < b.memberID.rawValue }
            return a.instanceID < b.instanceID
        }
        for lid in sortedIDs {
            guard let st = links[lid], st.state == .available || st.state == .protocolConflict,
                  let oldest = st.outbox.first, now >= oldest.enqueuedAt, now - oldest.enqueuedAt > limits.maxAge else { continue }
            takeDown(lid, state: .down, reason: "queueStalled", reports: false)
            effects.append(.linkDown(lid, reason: "queueStalled"))
        }
        effects.sort { lhs, rhs in
            guard case .linkDown(let l, _) = lhs, case .linkDown(let r, _) = rhs else { return false }
            if l.kind.priority != r.kind.priority { return l.kind.priority < r.kind.priority }
            if l.memberID != r.memberID { return l.memberID.rawValue < r.memberID.rawValue }
            return l.instanceID < r.instanceID
        }
        return effects
    }
}
