import Foundation

public enum MatchRoomMultilinkPath {
    public enum Kind: UInt8, CaseIterable, Hashable, Sendable {
        case ethernet = 0
        case wifi = 1
        case bluetooth = 2

        public var priority: Int { Int(rawValue) }
        public var jsonName: String {
            switch self {
            case .ethernet: return "ethernet"
            case .wifi: return "wifi"
            case .bluetooth: return "bluetooth"
            }
        }
    }

    public enum State: String, Hashable, Sendable {
        case connecting
        case available
        case down
        case protocolConflict
    }

    public struct LinkID: Hashable, Sendable {
        public var memberID: MatchRoomMemberID
        public var kind: Kind
        public var instanceID: UInt64
        public init(memberID: MatchRoomMemberID, kind: Kind, instanceID: UInt64) {
            self.memberID = memberID
            self.kind = kind
            self.instanceID = instanceID
        }
    }

    public struct Limits: Hashable, Sendable {
        public var maxFrames: Int
        public var maxBytes: Int
        public var maxAge: TimeInterval
        public init(maxFrames: Int, maxBytes: Int, maxAge: TimeInterval) {
            self.maxFrames = maxFrames
            self.maxBytes = maxBytes
            self.maxAge = maxAge
        }
        public var isValid: Bool {
            maxFrames > 0 && maxBytes > 0 && maxAge.isFinite && maxAge > 0
        }
    }

    public struct Outbound: Hashable, Sendable {
        public var id: UInt64
        public var link: LinkID
        public var encoded: Data
        public var isCritical: Bool
        public var enqueuedAt: TimeInterval
        public init(id: UInt64, link: LinkID, encoded: Data, isCritical: Bool, enqueuedAt: TimeInterval) {
            self.id = id
            self.link = link
            self.encoded = encoded
            self.isCritical = isCritical
            self.enqueuedAt = enqueuedAt
        }
    }

    public enum Effect: Hashable, Sendable {
        case enqueue(Outbound)
        case linkDown(LinkID, reason: String)
        case rejected(String)
    }

    public struct Snapshot: Hashable, Sendable {
        public var link: LinkID
        public var state: State
        public var lastPacketAt: TimeInterval?
        public var queuedFrames: Int
        public var queuedBytes: Int
        public init(link: LinkID, state: State, lastPacketAt: TimeInterval?, queuedFrames: Int, queuedBytes: Int) {
            self.link = link
            self.state = state
            self.lastPacketAt = lastPacketAt
            self.queuedFrames = queuedFrames
            self.queuedBytes = queuedBytes
        }
    }
}

public struct MatchRoomMultilinkPathRegistry: Sendable {
    private struct LinkKey: Hashable, Sendable {
        var memberID: MatchRoomMemberID
        var kind: MatchRoomMultilinkPath.Kind
    }

    private struct Link: Sendable {
        var id: MatchRoomMultilinkPath.LinkID
        var state: MatchRoomMultilinkPath.State = .available
        var lastPacketAt: TimeInterval?
        var outbox: [MatchRoomMultilinkPath.Outbound] = []
        var queuedBytes = 0
        var downReason: String?
    }

    public let limits: MatchRoomMultilinkPath.Limits
    private var links: [MatchRoomMultilinkPath.LinkID: Link] = [:]
    private var highestInstances: [LinkKey: UInt64] = [:]
    private var pendingEffects: [MatchRoomMultilinkPath.Effect] = []
    private var nextOutboundID: UInt64 = 1

    public init(limits: MatchRoomMultilinkPath.Limits) {
        precondition(limits.isValid, "invalid multilink queue limits")
        self.limits = limits
    }

    @discardableResult
    public mutating func register(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite, links[id]?.state != .down,
              links[id]?.state != .protocolConflict else { return false }
        let key = LinkKey(memberID: id.memberID, kind: id.kind)
        if links[id] == nil, let highest = highestInstances[key], id.instanceID <= highest { return false }
        if let highest = highestInstances[key], id.instanceID < highest { return false }
        if links[id] == nil { links[id] = Link(id: id) }
        activate(id)
        return true
    }

    @discardableResult
    public mutating func registerConnecting(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite, links[id] == nil else { return false }
        let key = LinkKey(memberID: id.memberID, kind: id.kind)
        if let highest = highestInstances[key], id.instanceID <= highest { return false }
        highestInstances[key] = id.instanceID
        links[id] = Link(id: id, state: .connecting)
        return true
    }

    @discardableResult
    public mutating func markAvailable(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard now.isFinite, let link = links[id], link.state != .down,
              link.state != .protocolConflict,
              highestInstances[LinkKey(memberID: id.memberID, kind: id.kind)] == id.instanceID else { return false }
        activate(id)
        return true
    }

    private mutating func activate(_ id: MatchRoomMultilinkPath.LinkID) {
        highestInstances[LinkKey(memberID: id.memberID, kind: id.kind)] = id.instanceID
        let siblings = links.values.map(\.id).filter {
            $0.memberID == id.memberID && $0.kind == id.kind && $0 != id
        }.sorted { $0.instanceID < $1.instanceID }
        for sibling in siblings { takeDown(sibling, state: .down, reason: "replaced") }
        links[id]?.state = .available
    }

    private mutating func takeDown(_ id: MatchRoomMultilinkPath.LinkID,
                                   state: MatchRoomMultilinkPath.State, reason: String,
                                   reports: Bool = true, retainOutboundIDs: Set<UInt64>? = nil) {
        guard var link = links[id], link.state != .down,
              !(link.state == .protocolConflict && state == .protocolConflict) else { return }
        if let retainOutboundIDs {
            link.outbox = link.outbox.filter { retainOutboundIDs.contains($0.id) }
            link.queuedBytes = link.outbox.reduce(0) { $0 + $1.encoded.count }
        } else {
            link.outbox.removeAll()
            link.queuedBytes = 0
        }
        link.downReason = reason
        link.state = state
        links[id] = link
        if reports && (retainOutboundIDs == nil || link.outbox.isEmpty) {
            pendingEffects.append(.linkDown(id, reason: reason))
        }
    }

    public mutating func remove(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) {
        guard now.isFinite else { return }
        takeDown(id, state: .down, reason: "removed")
    }

    public func availableLinks(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.LinkID] {
        links.values.filter { $0.id.memberID == memberID && $0.state == .available }.map(\.id).sorted {
            $0.kind.priority == $1.kind.priority ? $0.instanceID < $1.instanceID : $0.kind.priority < $1.kind.priority
        }
    }

    public func snapshot(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot] {
        links.values.filter { $0.id.memberID == memberID }.map {
            MatchRoomMultilinkPath.Snapshot(link: $0.id, state: $0.state, lastPacketAt: $0.lastPacketAt,
                                            queuedFrames: $0.outbox.count, queuedBytes: $0.queuedBytes)
        }.sorted {
            $0.link.kind.priority == $1.link.kind.priority
                ? $0.link.instanceID < $1.link.instanceID
                : $0.link.kind.priority < $1.link.kind.priority
        }
    }

    public mutating func notePacket(on id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) {
        guard now.isFinite, links[id]?.state == .available else { return }
        let previous = links[id]?.lastPacketAt ?? now
        links[id]?.lastPacketAt = max(previous, now)
    }

    func canEnqueue(_ frame: MatchRoomMultilinkProtocol.Frame,
                    to memberID: MatchRoomMemberID,
                    only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>? = nil) -> Bool {
        guard let encoded = try? MatchRoomMultilinkCodec.encode(frame) else { return false }
        let candidates = availableLinks(for: memberID).filter {
            allowedLinks?.contains($0) ?? true
        }
        return !candidates.isEmpty && candidates.allSatisfy { id in
            guard let link = links[id] else { return false }
            return link.outbox.count < limits.maxFrames
                && link.queuedBytes + encoded.count <= limits.maxBytes
        }
    }

    public mutating func send(_ frame: MatchRoomMultilinkProtocol.Frame,
                              to memberID: MatchRoomMemberID,
                              only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>? = nil,
                              at now: TimeInterval) -> [MatchRoomMultilinkPath.Effect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard let encoded = try? MatchRoomMultilinkCodec.encode(frame) else { return [.rejected("malformedFrame")] }
        let critical: Bool
        switch frame {
        case .ordinary(let message): critical = message.kind.isCritical
        case .emergency: critical = true
        }
        var effects: [MatchRoomMultilinkPath.Effect] = []
        for link in availableLinks(for: memberID) {
            if let allowedLinks, !allowedLinks.contains(link) { continue }
            if enqueue(encoded, on: link, critical: critical, at: now, effects: &effects), !critical { break }
        }
        return effects
    }

    private mutating func enqueue(_ encoded: Data, on id: MatchRoomMultilinkPath.LinkID,
                                  critical: Bool, at now: TimeInterval,
                                  effects: inout [MatchRoomMultilinkPath.Effect]) -> Bool {
        guard var link = links[id] else { return false }
        if link.outbox.count >= limits.maxFrames || link.queuedBytes + encoded.count > limits.maxBytes {
            takeDown(id, state: .down, reason: "queueOverflow", reports: false)
            effects.append(.linkDown(id, reason: "queueOverflow"))
            return false
        }
        let outbound = MatchRoomMultilinkPath.Outbound(id: nextOutboundID, link: id, encoded: encoded,
                                                       isCritical: critical, enqueuedAt: now)
        nextOutboundID &+= 1
        link.outbox.append(outbound)
        link.queuedBytes += encoded.count
        links[id] = link
        effects.append(.enqueue(outbound))
        return true
    }

    @discardableResult
    public mutating func complete(_ outboundID: UInt64, at now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        for id in Array(links.keys) {
            guard var link = links[id], let index = link.outbox.firstIndex(where: { $0.id == outboundID }) else { continue }
            let removed = link.outbox.remove(at: index)
            link.queuedBytes -= removed.encoded.count
            if link.state == .protocolConflict && link.outbox.isEmpty {
                link.state = .down
                links[id] = link
                pendingEffects.append(.linkDown(id, reason: link.downReason ?? "protocolConflict"))
            } else {
                links[id] = link
            }
            return true
        }
        return false
    }

    @discardableResult
    public mutating func fail(_ outboundID: UInt64, at now: TimeInterval,
                              reason: String) -> [MatchRoomMultilinkPath.Effect] {
        guard now.isFinite else { return [] }
        for id in Array(links.keys) {
            guard var link = links[id], let index = link.outbox.firstIndex(where: { $0.id == outboundID }) else { continue }
            let removed = link.outbox.remove(at: index)
            link.queuedBytes -= removed.encoded.count
            links[id] = link
            takeDown(id, state: .down, reason: reason, reports: false)
            return [.linkDown(id, reason: reason)]
        }
        return []
    }

    public mutating func markProtocolConflict(for memberID: MatchRoomMemberID, reason: String,
                                              retainOutboundIDs: Set<UInt64>? = nil) {
        let candidates: [MatchRoomMultilinkPath.LinkID] = links.values.map(\.id).filter {
            $0.memberID == memberID
        }
        let ids = candidates.sorted { first, second in
            first.kind.priority == second.kind.priority
                ? first.instanceID < second.instanceID : first.kind.priority < second.kind.priority
        }
        for id in ids { takeDown(id, state: .protocolConflict, reason: reason, retainOutboundIDs: retainOutboundIDs) }
    }

    public mutating func removePeer(memberID: MatchRoomMemberID) {
        links = links.filter { $0.key.memberID != memberID }
        pendingEffects.removeAll {
            if case .linkDown(let id, _) = $0 { return id.memberID == memberID }
            return false
        }
    }

    public mutating func poll(at now: TimeInterval) -> [MatchRoomMultilinkPath.Effect] {
        guard now.isFinite else { return [] }
        var effects = pendingEffects
        pendingEffects.removeAll()
        for (id, link) in links.sorted(by: {
            if $0.key.kind.priority != $1.key.kind.priority { return $0.key.kind.priority < $1.key.kind.priority }
            if $0.key.memberID != $1.key.memberID { return $0.key.memberID < $1.key.memberID }
            return $0.key.instanceID < $1.key.instanceID
        }) {
            guard link.state == .available || link.state == .protocolConflict,
                  let oldest = link.outbox.first, now >= oldest.enqueuedAt,
                  now - oldest.enqueuedAt > limits.maxAge else { continue }
            takeDown(id, state: .down, reason: "queueStalled", reports: false)
            effects.append(.linkDown(id, reason: "queueStalled"))
        }
        effects.sort { first, second in
            guard case .linkDown(let lhs, _) = first, case .linkDown(let rhs, _) = second else { return false }
            if lhs.kind.priority != rhs.kind.priority { return lhs.kind.priority < rhs.kind.priority }
            if lhs.memberID != rhs.memberID { return lhs.memberID < rhs.memberID }
            return lhs.instanceID < rhs.instanceID
        }
        return effects
    }
}
