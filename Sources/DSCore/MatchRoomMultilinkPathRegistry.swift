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
    private struct Link: Sendable {
        var id: MatchRoomMultilinkPath.LinkID
        var state: MatchRoomMultilinkPath.State = .available
        var lastPacketAt: TimeInterval?
        var outbox: [MatchRoomMultilinkPath.Outbound] = []
        var queuedBytes = 0
    }

    public let limits: MatchRoomMultilinkPath.Limits
    private var links: [MatchRoomMultilinkPath.LinkID: Link] = [:]
    private var nextOutboundID: UInt64 = 1

    public init(limits: MatchRoomMultilinkPath.Limits) {
        precondition(limits.isValid, "invalid multilink queue limits")
        self.limits = limits
    }

    @discardableResult
    public mutating func register(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite else { return false }
        let siblings = links.values.filter { $0.id.memberID == id.memberID && $0.id.kind == id.kind }
        if siblings.contains(where: { $0.id != id && $0.id.instanceID >= id.instanceID }) { return false }
        for sibling in siblings where sibling.id != id { links.removeValue(forKey: sibling.id) }
        if links[id] == nil { links[id] = Link(id: id, lastPacketAt: now) }
        links[id]?.state = .available
        return true
    }

    @discardableResult
    public mutating func registerConnecting(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard id.instanceID != 0, now.isFinite, links[id] == nil else { return false }
        let siblings = links.values.filter { $0.id.memberID == id.memberID && $0.id.kind == id.kind }
        if siblings.contains(where: { $0.id.instanceID >= id.instanceID }) { return false }
        for sibling in siblings { links.removeValue(forKey: sibling.id) }
        links[id] = Link(id: id, state: .connecting, lastPacketAt: now)
        return true
    }

    @discardableResult
    public mutating func markAvailable(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard now.isFinite, links[id] != nil else { return false }
        links[id]?.state = .available
        return true
    }

    public mutating func remove(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) {
        guard now.isFinite else { return }
        links.removeValue(forKey: id)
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
        guard now.isFinite, links[id] != nil else { return }
        let previous = links[id]?.lastPacketAt ?? now
        links[id]?.lastPacketAt = max(previous, now)
    }

    public mutating func send(_ frame: MatchRoomMultilinkProtocol.Frame,
                              to memberID: MatchRoomMemberID, at now: TimeInterval) -> [MatchRoomMultilinkPath.Effect] {
        guard now.isFinite, let encoded = try? MatchRoomMultilinkCodec.encode(frame) else { return [] }
        let critical: Bool
        switch frame {
        case .ordinary(let message): critical = message.kind.isCritical
        case .emergency: critical = true
        }
        var effects: [MatchRoomMultilinkPath.Effect] = []
        for link in availableLinks(for: memberID) {
            if enqueue(encoded, on: link, critical: critical, at: now, effects: &effects), !critical { break }
        }
        return effects
    }

    private mutating func enqueue(_ encoded: Data, on id: MatchRoomMultilinkPath.LinkID,
                                  critical: Bool, at now: TimeInterval,
                                  effects: inout [MatchRoomMultilinkPath.Effect]) -> Bool {
        guard var link = links[id] else { return false }
        if link.outbox.count >= limits.maxFrames || link.queuedBytes + encoded.count > limits.maxBytes {
            links.removeValue(forKey: id)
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

    public mutating func complete(_ outboundID: UInt64, at now: TimeInterval) {
        guard now.isFinite else { return }
        for id in Array(links.keys) {
            guard var link = links[id], let index = link.outbox.firstIndex(where: { $0.id == outboundID }) else { continue }
            let removed = link.outbox.remove(at: index)
            link.queuedBytes -= removed.encoded.count
            links[id] = link
            return
        }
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
            remove(id, at: now)
            return [.linkDown(id, reason: reason)]
        }
        return []
    }

    public mutating func poll(at now: TimeInterval) -> [MatchRoomMultilinkPath.Effect] {
        guard now.isFinite else { return [] }
        var effects: [MatchRoomMultilinkPath.Effect] = []
        for (id, link) in links {
            guard let oldest = link.outbox.first, now >= oldest.enqueuedAt,
                  now - oldest.enqueuedAt > limits.maxAge else { continue }
            effects.append(.linkDown(id, reason: "queueStalled"))
        }
        for effect in effects {
            if case .linkDown(let id, _) = effect { links.removeValue(forKey: id) }
        }
        return effects
    }
}
