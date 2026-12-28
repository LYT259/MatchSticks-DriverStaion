import Foundation

public enum MatchRoomMultilinkAbortReason: String, Hashable, Sendable {
    case allLinksLost
    case heartbeatExpired
    case stateUnconfirmed
    case messageConflict
    case inconsistentState
    case reconnected
}

public enum MatchRoomMultilinkEffect: Hashable, Sendable {
    case accepted(MatchRoomMultilinkProtocol.Message)
    case duplicate(MatchRoomMultilinkProtocol.MessageKey)
    case late(MatchRoomMultilinkProtocol.MessageKey, reason: String)
    case rejected(String)
    case emergency(MatchRoomMultilinkProtocol.Incident)
    case clearReady(MatchRoomMemberID)
    case localDisableAndAbort(MatchRoomMemberID, MatchRoomMultilinkAbortReason)
    case peerOffline(MatchRoomMemberID, MatchRoomMultilinkAbortReason)
    case enqueue(MatchRoomMultilinkPath.Outbound)
}

public enum MatchRoomMultilinkPresence: String, Hashable, Sendable {
    case online
    case offline
    case unknown
    case protocolConflict
}

public struct MatchRoomMultilinkPeerSnapshot: Hashable, Sendable {
    public var membershipID: MatchRoomMultilinkProtocol.MembershipID
    public var attachmentID: UInt64
    public var station: AllianceStation?
    public var isReady: Bool
    public var participatingMatchID: MatchRoomMatchID?
    public var revision: UInt64
    public var stateFingerprint: UInt32
    public var lastFreshPeerAt: TimeInterval?
    public var lastStateAt: TimeInterval?
    public var presence: MatchRoomMultilinkPresence
    public var seenMessageCount: Int

    public init(membershipID: MatchRoomMultilinkProtocol.MembershipID, attachmentID: UInt64,
                station: AllianceStation?, isReady: Bool, participatingMatchID: MatchRoomMatchID?,
                revision: UInt64, stateFingerprint: UInt32, lastFreshPeerAt: TimeInterval?,
                lastStateAt: TimeInterval?, presence: MatchRoomMultilinkPresence, seenMessageCount: Int) {
        self.membershipID = membershipID
        self.attachmentID = attachmentID
        self.station = station
        self.isReady = isReady
        self.participatingMatchID = participatingMatchID
        self.revision = revision
        self.stateFingerprint = stateFingerprint
        self.lastFreshPeerAt = lastFreshPeerAt
        self.lastStateAt = lastStateAt
        self.presence = presence
        self.seenMessageCount = seenMessageCount
    }
}

public struct MatchRoomMultilinkAggregator: Sendable {
    public struct Timings: Hashable, Sendable {
        public var heartbeatInterval: TimeInterval
        public var proofLifetime: TimeInterval
        public var peerTimeout: TimeInterval
        public var stateConfirmationTimeout: TimeInterval

        public init(heartbeatInterval: TimeInterval, proofLifetime: TimeInterval,
                    peerTimeout: TimeInterval, stateConfirmationTimeout: TimeInterval) {
            self.heartbeatInterval = heartbeatInterval
            self.proofLifetime = proofLifetime
            self.peerTimeout = peerTimeout
            self.stateConfirmationTimeout = stateConfirmationTimeout
        }

        public var isValid: Bool {
            heartbeatInterval > 0 && proofLifetime > heartbeatInterval
                && peerTimeout > proofLifetime && stateConfirmationTimeout > 0
        }
    }

    private struct Peer: Sendable {
        var membershipID: MatchRoomMultilinkProtocol.MembershipID
        var attachmentID: UInt64
        var ledger: MatchRoomMultilinkProtocol.HeartbeatLedger
        var station: AllianceStation?
        var isReady = false
        var participatingMatchID: MatchRoomMatchID?
        var revision: UInt64 = 0
        var stateFingerprint: UInt32 = 0
        var hasAuthoritativeState = false
        var lastFreshPeerAt: TimeInterval?
        var lastStateAt: TimeInterval?
        var presence: MatchRoomMultilinkPresence = .unknown
        var invalidatedReason: String?
        var seen: [MatchRoomMultilinkProtocol.MessageKey: Data] = [:]
        var seenOrder: [MatchRoomMultilinkProtocol.MessageKey] = []
        var highestMessageID: UInt64 = 0
        var incidentHistory: Set<MatchRoomMultilinkProtocol.Incident> = []
    }

    public let roomID: MatchRoomID
    public let localMemberID: MatchRoomMemberID
    public let localMembershipID: MatchRoomMultilinkProtocol.MembershipID
    public private(set) var localAttachmentID: UInt64
    public let timings: Timings
    public let dedupWindow: Int
    private var peers: [MatchRoomMemberID: Peer] = [:]
    private var knownMemberships: [MatchRoomMemberID: MatchRoomMultilinkProtocol.MembershipID] = [:]
    private var registry: MatchRoomMultilinkPathRegistry

    public init(roomID: MatchRoomID, localMemberID: MatchRoomMemberID,
                localMembershipID: MatchRoomMultilinkProtocol.MembershipID,
                localAttachmentID: UInt64, timings: Timings,
                queueLimits: MatchRoomMultilinkPath.Limits, dedupWindow: Int) {
        precondition(roomID.rawValue != 0 && localMemberID.rawValue != 0 && localAttachmentID != 0
                     && timings.isValid && queueLimits.isValid && dedupWindow > 0,
                     "invalid multilink aggregator configuration")
        self.roomID = roomID
        self.localMemberID = localMemberID
        self.localMembershipID = localMembershipID
        self.localAttachmentID = localAttachmentID
        self.timings = timings
        self.dedupWindow = dedupWindow
        self.registry = MatchRoomMultilinkPathRegistry(limits: queueLimits)
    }

    @discardableResult
    public mutating func addPeer(memberID: MatchRoomMemberID,
                                 membershipID: MatchRoomMultilinkProtocol.MembershipID,
                                 attachmentID: UInt64, at now: TimeInterval) -> Bool {
        guard peers[memberID] == nil, attachmentID != 0, now.isFinite,
              (localMemberID == .host) != (memberID == .host),
              let ledger = MatchRoomMultilinkProtocol.HeartbeatLedger(
                roomID: roomID, localMemberID: localMemberID, localMembershipID: localMembershipID,
                peerMemberID: memberID, peerMembershipID: membershipID,
                localAttachmentID: localAttachmentID, peerAttachmentID: attachmentID,
                proofLifetime: timings.proofLifetime) else { return false }
        peers[memberID] = Peer(membershipID: membershipID, attachmentID: attachmentID, ledger: ledger,
                               lastFreshPeerAt: now, lastStateAt: now, presence: .online)
        knownMemberships[memberID] = membershipID
        return true
    }

    public mutating func registerMembership(_ memberID: MatchRoomMemberID,
                                   membershipID: MatchRoomMultilinkProtocol.MembershipID) {
        knownMemberships[memberID] = membershipID
    }

    @discardableResult
    public mutating func registerLink(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard peers[id.memberID] != nil else { return false }
        return registry.register(id, at: now)
    }

    public mutating func removeLink(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) {
        registry.remove(id, at: now)
    }

    public func availableLinks(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.LinkID] {
        registry.availableLinks(for: memberID)
    }

    public mutating func send(_ frame: MatchRoomMultilinkProtocol.Frame,
                     to memberID: MatchRoomMemberID, at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        registry.send(frame, to: memberID, at: now).map {
            switch $0 {
            case .enqueue(let outbound): return .enqueue(outbound)
            case .linkDown(let id, let reason): return .rejected("\(id.kind.jsonName):\(reason)")
            }
        }
    }

    public func peerSnapshot(for memberID: MatchRoomMemberID) -> MatchRoomMultilinkPeerSnapshot? {
        guard let peer = peers[memberID] else { return nil }
        return MatchRoomMultilinkPeerSnapshot(membershipID: peer.membershipID,
                                              attachmentID: peer.attachmentID, station: peer.station,
                                              isReady: peer.isReady, participatingMatchID: peer.participatingMatchID,
                                              revision: peer.revision, stateFingerprint: peer.stateFingerprint,
                                              lastFreshPeerAt: peer.lastFreshPeerAt, lastStateAt: peer.lastStateAt,
                                              presence: peer.presence, seenMessageCount: peer.seen.count)
    }

    public mutating func makeHeartbeat(messageID: UInt64, to memberID: MatchRoomMemberID = .host,
                                       at now: TimeInterval) -> MatchRoomMultilinkProtocol.Message? {
        guard var peer = peers[memberID] else { return nil }
        let message = try? peer.ledger.makeMessage(messageID: messageID, at: now,
                                                   revision: peer.revision, stateFingerprint: peer.stateFingerprint)
        peers[memberID] = peer
        return message
    }

    public mutating func receive(_ data: Data, on link: MatchRoomMultilinkPath.LinkID,
                                 at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard availableLinks(for: link.memberID).contains(link) else { return [.rejected("unassociatedLink")] }
        switch MatchRoomMultilinkCodec.decode(data) {
        case .failure:
            return [.rejected("malformedFrame")]
        case .success(.emergency(let incident)):
            registry.notePacket(on: link, at: now)
            return receiveEmergency(incident, on: link, at: now)
        case .success(.ordinary(let message)):
            registry.notePacket(on: link, at: now)
            return receiveOrdinary(message, on: link, at: now)
        }
    }

    private mutating func receiveEmergency(_ incident: MatchRoomMultilinkProtocol.Incident,
                                  on link: MatchRoomMultilinkPath.LinkID,
                                  at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard incident.roomID == roomID, let peer = peers[link.memberID] else {
            return [.rejected("emergencySource")]
        }
        if localMemberID == .host {
            guard incident.originMemberID == link.memberID,
                  incident.originMembershipID == peer.membershipID else { return [.rejected("emergencyOrigin")] }
        } else {
            guard link.memberID == .host,
                  knownMemberships[incident.originMemberID] == incident.originMembershipID else {
                return [.rejected("emergencyOrigin")]
            }
        }
        var effects: [MatchRoomMultilinkEffect] = []
        var mutablePeer = peer
        if mutablePeer.incidentHistory.insert(incident).inserted {
            effects.append(.emergency(incident))
        }
        if localMemberID == .host {
            for memberID in peers.keys.sorted() {
                effects.append(contentsOf: self.send(.emergency(incident), to: memberID, at: now))
            }
        }
        peers[link.memberID] = mutablePeer
        return effects
    }

    private mutating func receiveOrdinary(_ message: MatchRoomMultilinkProtocol.Message,
                                 on link: MatchRoomMultilinkPath.LinkID,
                                 at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[link.memberID], message.key.roomID == roomID,
              message.key.senderID == link.memberID,
              message.key.membershipID == peer.membershipID else { return [.rejected("ordinarySource")] }
        if message.kind == .joinAccept {
            return receiveJoinAccept(message, on: link, at: now)
        }
        guard message.key.attachmentID == peer.attachmentID else {
            return [.late(message.key, reason: "oldAttachment")]
        }
        if let reason = peer.invalidatedReason { return [.rejected(reason)] }
        if let previous = peer.seen[message.key] {
            if previous == dataForComparison(message) { return [.duplicate(message.key)] }
            peers[link.memberID] = peer
            return conflict(.messageConflict, for: &peer)
        }
        if peer.highestMessageID > 0, message.key.messageID < peer.highestMessageID,
           peer.highestMessageID - message.key.messageID >= UInt64(dedupWindow) {
            return [.late(message.key, reason: "outsideWindow")]
        }
        peer.seen[message.key] = dataForComparison(message)
        peer.seenOrder.append(message.key)
        peer.highestMessageID = max(peer.highestMessageID, message.key.messageID)
        while peer.seenOrder.count > dedupWindow, let oldest = peer.seenOrder.first {
            peer.seenOrder.removeFirst()
            peer.seen.removeValue(forKey: oldest)
        }
        peers[link.memberID] = peer

        if message.kind == .heartbeat {
            return receiveHeartbeat(message, on: link, at: now)
        }
        if case .state(let state) = message.body {
            return receiveState(state, message: message, on: link, at: now)
        }
        return [.accepted(message)]
    }

    private mutating func receiveHeartbeat(_ message: MatchRoomMultilinkProtocol.Message,
                                  on link: MatchRoomMultilinkPath.LinkID,
                                  at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[link.memberID] else { return [.rejected("heartbeatPeer")] }
        let verdict = peer.ledger.receive(message, at: now)
        if verdict == .fresh { peer.lastFreshPeerAt = peer.ledger.lastFreshPeerAt }
        if peer.participatingMatchID != nil,
           (message.revision != peer.revision || message.stateFingerprint != peer.stateFingerprint) {
            peers[link.memberID] = peer
            return conflict(.inconsistentState, for: &peer)
        }
        if peer.participatingMatchID == nil,
           (message.revision != peer.revision || message.stateFingerprint != peer.stateFingerprint) {
            peer.isReady = false
            peer.presence = .unknown
            peers[link.memberID] = peer
            return [.clearReady(link.memberID), .rejected("stateFingerprintMismatch")]
        }
        peers[link.memberID] = peer
        return verdict == .invalid || verdict == .wrongAttachment
            ? [.rejected("heartbeatProof")] : [.accepted(message)]
    }

    private mutating func receiveState(_ state: MatchRoomMultilinkProtocol.State,
                              message: MatchRoomMultilinkProtocol.Message,
                              on link: MatchRoomMultilinkPath.LinkID,
                              at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[link.memberID] else { return [.rejected("statePeer")] }
        if state.revision < peer.revision { return [.late(message.key, reason: "oldRevision")] }
        if peer.hasAuthoritativeState, state.revision == peer.revision,
           state.fingerprint != peer.stateFingerprint {
            peers[link.memberID] = peer
            return conflict(.inconsistentState, for: &peer)
        }
        apply(state, to: &peer, at: now)
        peers[link.memberID] = peer
        return [.accepted(message)]
    }

    private mutating func receiveJoinAccept(_ message: MatchRoomMultilinkProtocol.Message,
                                   on link: MatchRoomMultilinkPath.LinkID,
                                   at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard case .joinAccept(let accept) = message.body,
              accept.memberID == localMemberID, accept.membershipID == localMembershipID,
              accept.capabilities == .all, var peer = peers[link.memberID],
              accept.attachmentID > peer.attachmentID else { return [.rejected("joinAccept")] }
        let hadMatch = peer.participatingMatchID != nil
        guard peer.ledger.resetPeerAttachment(accept.attachmentID) else { return [.rejected("joinAttachment")] }
        peer.attachmentID = accept.attachmentID
        peer.seen.removeAll()
        peer.seenOrder.removeAll()
        peer.highestMessageID = 0
        peer.invalidatedReason = nil
        peer.isReady = false
        peer.participatingMatchID = nil
        peer.lastFreshPeerAt = now
        peer.presence = .online
        apply(accept.state, to: &peer, at: now)
        peers[link.memberID] = peer
        var effects: [MatchRoomMultilinkEffect] = [.clearReady(link.memberID)]
        if hadMatch { effects.append(.localDisableAndAbort(link.memberID, .reconnected)) }
        effects.append(.accepted(message))
        return effects
    }

    private func apply(_ state: MatchRoomMultilinkProtocol.State,
                       to peer: inout Peer, at now: TimeInterval) {
        peer.revision = state.revision
        peer.stateFingerprint = state.fingerprint
        peer.hasAuthoritativeState = true
        peer.lastStateAt = now
        peer.station = state.assignments.first(where: { $0.memberID == localMemberID })?.station ?? nil
        peer.isReady = state.readyMembers.contains(localMemberID)
        peer.participatingMatchID = state.participants.contains(localMemberID) ? state.matchID : nil
        peer.presence = .online
    }

    private func conflict(_ reason: MatchRoomMultilinkAbortReason,
                          for peer: inout Peer) -> [MatchRoomMultilinkEffect] {
        peer.isReady = false
        peer.participatingMatchID = nil
        peer.invalidatedReason = reason.rawValue
        peer.presence = .protocolConflict
        return [.localDisableAndAbort(localMemberID, reason), .clearReady(localMemberID)]
    }

    public mutating func poll(at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        var effects: [MatchRoomMultilinkEffect] = registry.poll(at: now).map {
            if case .linkDown(let id, let reason) = $0 { return .rejected("\(id.kind.jsonName):\(reason)") }
            return .rejected("linkLifecycle")
        }
        for memberID in peers.keys.sorted() {
            guard var peer = peers[memberID], peer.invalidatedReason == nil else { continue }
            let reason: MatchRoomMultilinkAbortReason?
            if registry.availableLinks(for: memberID).isEmpty {
                reason = .allLinksLost
            } else if peer.lastFreshPeerAt == nil
                        || now < peer.lastFreshPeerAt!
                        || now - peer.lastFreshPeerAt! >= timings.peerTimeout {
                reason = .heartbeatExpired
            } else if peer.lastStateAt == nil
                        || now < peer.lastStateAt!
                        || now - peer.lastStateAt! >= timings.stateConfirmationTimeout {
                reason = .stateUnconfirmed
            } else {
                reason = nil
            }
            guard let reason else {
                peer.presence = .online
                peers[memberID] = peer
                continue
            }
            peer.isReady = false
            peer.participatingMatchID = nil
            peer.presence = .offline
            peers[memberID] = peer
            effects.append(.localDisableAndAbort(memberID, reason))
            effects.append(.clearReady(memberID))
            effects.append(.peerOffline(memberID, reason))
        }
        return effects
    }

    private func dataForComparison(_ message: MatchRoomMultilinkProtocol.Message) -> Data {
        (try? MatchRoomMultilinkCodec.encode(.ordinary(message))) ?? Data()
    }
}
