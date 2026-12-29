import Foundation

public enum MatchRoomMultilinkAbortReason: String, Hashable, Sendable {
    case allLinksLost
    case heartbeatExpired
    case stateUnconfirmed
    case messageConflict
    case inconsistentState
    case reconnected
    case hostAborted
}

public enum MatchRoomMultilinkEffect: Hashable, Sendable {
    case accepted(MatchRoomMultilinkProtocol.Message)
    case heartbeatIgnored(MatchRoomMultilinkProtocol.MessageKey, MatchRoomMultilinkProtocol.HeartbeatVerdict)
    case duplicate(MatchRoomMultilinkProtocol.MessageKey)
    case late(MatchRoomMultilinkProtocol.MessageKey, reason: String)
    case rejected(String)
    case emergency(MatchRoomMultilinkProtocol.Incident)
    case clearReady(MatchRoomMemberID)
    case localDisableAndAbort(MatchRoomMemberID, MatchRoomMultilinkAbortReason)
    case peerOffline(MatchRoomMemberID, MatchRoomMultilinkAbortReason)
    case roomTerminated(MatchRoomMultilinkAbortReason)
    case removePeerFromMatch(MatchRoomMemberID, MatchRoomMatchID)
    case requestSnapshot(MatchRoomMemberID)
    case linkDown(MatchRoomMultilinkPath.LinkID, reason: String)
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

public struct MatchRoomMultilinkIncidentReplay: Hashable, Sendable {
    public var effects: [MatchRoomMultilinkEffect]
    public var cursor: MatchRoomMultilinkProtocol.Incident?
    public var remaining: Int
    public var pendingOutboundCount: Int
    public var requiresRestart: Bool
    public var isComplete: Bool { remaining == 0 && pendingOutboundCount == 0 && !requiresRestart }

    public init(effects: [MatchRoomMultilinkEffect], cursor: MatchRoomMultilinkProtocol.Incident?, remaining: Int,
                pendingOutboundCount: Int = 0, requiresRestart: Bool = false) {
        self.effects = effects
        self.cursor = cursor
        self.remaining = remaining
        self.pendingOutboundCount = pendingOutboundCount
        self.requiresRestart = requiresRestart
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
            heartbeatInterval.isFinite && proofLifetime.isFinite && peerTimeout.isFinite
                && stateConfirmationTimeout.isFinite && heartbeatInterval > 0
                && proofLifetime > heartbeatInterval && peerTimeout > proofLifetime
                && stateConfirmationTimeout > heartbeatInterval
        }
    }

    private enum OutboundScope: Hashable, Sendable {
        case ordinary
        case heartbeat(MatchRoomMemberID)
        case joinAccept(MatchRoomMemberID, UInt64)
        case commandResult(MatchRoomMemberID)

        var isHeartbeat: Bool {
            if case .heartbeat = self { return true }
            return false
        }
        var isJoinAccept: Bool {
            if case .joinAccept = self { return true }
            return false
        }
    }

    private enum StateGate: Sendable {
        case valid
        case late(String)
        case invalid(String)
    }

    private struct Receipt: Sendable {
        var encoded: Data
        var result: MatchRoomMultilinkProtocol.Message?
    }

    private struct Peer: Sendable {
        var memberID: MatchRoomMemberID
        var membershipID: MatchRoomMultilinkProtocol.MembershipID
        var attachmentID: UInt64
        var ledger: MatchRoomMultilinkProtocol.HeartbeatLedger
        var station: AllianceStation?
        var isReady = false
        var participatingMatchID: MatchRoomMatchID?
        var revision: UInt64 = 0
        var stateFingerprint: UInt32 = 0
        var expectedRevision: UInt64 = 0
        var expectedStateFingerprint: UInt32 = 0
        var hasAuthoritativeState = false
        var lastFreshPeerAt: TimeInterval?
        var lastStateAt: TimeInterval?
        var presence: MatchRoomMultilinkPresence = .unknown
        var invalidatedReason: MatchRoomMultilinkAbortReason?
        var pendingRejoinAttachment: UInt64?
        var lastPreparedRejoinAttachment: UInt64 = 0
        var pendingRejoinLinks: Set<MatchRoomMultilinkPath.LinkID> = []
        var pendingRejoinInstances: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
        var seen: [MatchRoomMultilinkProtocol.MessageKey: Receipt] = [:]
        var acceptedJoin: (key: MatchRoomMultilinkProtocol.MessageKey, encoded: Data)?
        var highestMessageID: UInt64 = 0
    }

    public let roomID: MatchRoomID
    public let localMemberID: MatchRoomMemberID
    public let localMembershipID: MatchRoomMultilinkProtocol.MembershipID
    public var localAttachmentID: UInt64 { localSequence.attachmentID }
    public var nextOutgoingMessageID: UInt64 { localSequence.nextMessageID }
    public let timings: Timings
    public let dedupWindow: Int
    public private(set) var confirmedState: MatchRoomMultilinkProtocol.State?
    public private(set) var terminatedReason: MatchRoomMultilinkAbortReason?
    private var peers: [MatchRoomMemberID: Peer] = [:]
    private var incidentHistory: Set<MatchRoomMultilinkProtocol.Incident> = []
    private var replayPendingOutboundIDs: [MatchRoomMemberID: Set<UInt64>] = [:]
    private var replayRequiresReset: Set<MatchRoomMemberID> = []
    private var registry: MatchRoomMultilinkPathRegistry
    private var localSequence: MatchRoomMultilinkProtocol.Attachment
    private var rejoinSequence: MatchRoomMultilinkProtocol.Attachment?
    private var pendingRejoinAttachment: UInt64?
    private var lastPreparedRejoinAttachment: UInt64 = 0
    private var pendingRejoinLinks: Set<MatchRoomMultilinkPath.LinkID> = []
    private var pendingRejoinRequestIDs: Set<UInt64> = []
    private var pendingRejoinInstances: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
    private var outboundMessages: [MatchRoomMultilinkProtocol.MessageKey: Data] = [:]
    private var outboundScopes: [MatchRoomMultilinkProtocol.MessageKey: OutboundScope] = [:]
    private var joinAcceptHistory: [MatchRoomMemberID: (key: MatchRoomMultilinkProtocol.MessageKey, encoded: Data, targetAttachmentID: UInt64)] = [:]
    private var rejoinMessages: [MatchRoomMultilinkProtocol.MessageKey: Data] = [:]
    private var localStation: AllianceStation?
    private var localReady = false
    private var localParticipatingMatchID: MatchRoomMatchID?
    private var localAbortedMatchID: MatchRoomMatchID?
    private var localAbortReason: MatchRoomMultilinkAbortReason?
    private var localReadyRecoveryRequired = false
    private var localLastStateAt: TimeInterval?
    private var highestMatchID: UInt32 = 0
    private var finishedThroughMatchID: UInt32 = 0
    private var currentParticipants: Set<MatchRoomMemberID> = []
    private var currentPhase: MatchRoomMultilinkProtocol.Phase?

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
        self.timings = timings
        self.dedupWindow = dedupWindow
        self.registry = MatchRoomMultilinkPathRegistry(limits: queueLimits)
        self.localSequence = MatchRoomMultilinkProtocol.Attachment(membershipID: localMembershipID,
                                                                   attachmentID: localAttachmentID)!
    }

    public mutating func prepareRejoin(attachmentID: UInt64) -> [MatchRoomMultilinkEffect] {
        guard terminatedReason == nil else { return [.rejected("roomTerminated")] }
        guard localMemberID != .host, attachmentID > max(localAttachmentID, lastPreparedRejoinAttachment),
              pendingRejoinAttachment == nil,
              let sequence = MatchRoomMultilinkProtocol.Attachment(membershipID: localMembershipID,
                                                                    attachmentID: attachmentID) else {
            return [.rejected("rejoinAttachment")]
        }
        let hadMatch = localParticipatingMatchID
        localAbortedMatchID = hadMatch ?? confirmedState?.matchID
        localAbortReason = .reconnected
        localReadyRecoveryRequired = true
        localReady = false
        localParticipatingMatchID = nil
        lastPreparedRejoinAttachment = attachmentID
        pendingRejoinAttachment = attachmentID
        pendingRejoinLinks = []
        pendingRejoinRequestIDs = []
        pendingRejoinInstances = [:]
        for kind in MatchRoomMultilinkPath.Kind.allCases {
            pendingRejoinInstances[kind] = registry.snapshot(for: .host)
                .filter { $0.link.kind == kind }.map(\.link.instanceID).max() ?? 0
        }
        rejoinSequence = sequence
        rejoinMessages = [:]
        var effects: [MatchRoomMultilinkEffect] = [.clearReady(localMemberID)]
        if hadMatch != nil { effects.append(.localDisableAndAbort(localMemberID, .reconnected)) }
        return effects
    }

    public mutating func cancelRejoin() {
        pendingRejoinAttachment = nil
        pendingRejoinLinks = []
        pendingRejoinRequestIDs = []
        pendingRejoinInstances = [:]
        rejoinSequence = nil
        rejoinMessages = [:]
        localReady = false
        localReadyRecoveryRequired = true
    }

    @discardableResult
    public mutating func acknowledgeLocalReady() -> Bool {
        guard localAbortReason == nil, pendingRejoinAttachment == nil, localStation != nil,
              localMemberID == .host || peers[.host]?.presence == .online else { return false }
        localReadyRecoveryRequired = false
        if let confirmedState { applyLocalState(confirmedState) }
        return true
    }

    public mutating func makeRejoin(roomCode: MatchRoomCode,
                                    displayName: String) -> MatchRoomMultilinkProtocol.Message? {
        guard localMemberID != .host, let pendingRejoinAttachment, let sequence = rejoinSequence else { return nil }
        let join = MatchRoomMultilinkProtocol.Join(roomCode: roomCode, displayName: displayName,
                                                   capabilities: .all, membershipID: localMembershipID,
                                                   attachmentID: pendingRejoinAttachment)
        let key = MatchRoomMultilinkProtocol.MessageKey(
            roomID: roomID, senderID: localMemberID, membershipID: localMembershipID,
            attachmentID: pendingRejoinAttachment, messageID: sequence.nextMessageID)
        let message = MatchRoomMultilinkProtocol.Message(direction: .memberToHost, key: key, kind: .rejoin,
                                                         revision: 0, stateFingerprint: 0, body: .join(join))
        guard message.isWellFormed, authorizeRejoinOutgoing(message) == nil else { return nil }
        pendingRejoinRequestIDs.insert(message.key.messageID)
        if pendingRejoinRequestIDs.count > dedupWindow {
            pendingRejoinRequestIDs = Set(pendingRejoinRequestIDs.sorted().suffix(dedupWindow))
        }
        return message
    }

    @discardableResult
    public mutating func addPeer(memberID: MatchRoomMemberID,
                                 membershipID: MatchRoomMultilinkProtocol.MembershipID,
                                 attachmentID: UInt64, at now: TimeInterval) -> Bool {
        guard terminatedReason == nil, peers[memberID] == nil, attachmentID != 0, now.isFinite,
              (localMemberID == .host) != (memberID == .host),
              confirmedState?.assignments.contains(where: { $0.memberID == memberID }) != false,
              confirmedState?.readyMembers.contains(memberID) != true,
              confirmedState?.participants.contains(memberID) != true,
              let ledger = MatchRoomMultilinkProtocol.HeartbeatLedger(
                roomID: roomID, localMemberID: localMemberID, localMembershipID: localMembershipID,
                peerMemberID: memberID, peerMembershipID: membershipID,
                localAttachmentID: localAttachmentID, peerAttachmentID: attachmentID,
                proofLifetime: timings.proofLifetime) else { return false }
        var peer = Peer(memberID: memberID, membershipID: membershipID, attachmentID: attachmentID,
                        ledger: ledger, lastFreshPeerAt: now, lastStateAt: now, presence: .online)
        if let confirmedState { applyRemoteState(confirmedState, to: &peer, at: now, acknowledged: false) }
        peers[memberID] = peer
        return true
    }

    @discardableResult
    public mutating func removePeer(memberID: MatchRoomMemberID) -> Bool {
        guard localMemberID == .host, peers.removeValue(forKey: memberID) != nil else { return false }
        joinAcceptHistory.removeValue(forKey: memberID)
        replayPendingOutboundIDs.removeValue(forKey: memberID)
        replayRequiresReset.remove(memberID)
        registry.removePeer(memberID: memberID)
        return true
    }

    @discardableResult
    public mutating func preparePeerRejoin(memberID: MatchRoomMemberID,
                                           membershipID: MatchRoomMultilinkProtocol.MembershipID,
                                           attachmentID: UInt64,
                                           links: Set<MatchRoomMultilinkPath.LinkID>,
                                           at now: TimeInterval) -> Bool {
        guard localMemberID == .host, now.isFinite, var peer = peers[memberID],
              terminatedReason == nil,
              peer.membershipID == membershipID,
              attachmentID > max(peer.attachmentID, peer.pendingRejoinAttachment ?? 0,
                                 peer.lastPreparedRejoinAttachment),
              !links.isEmpty else { return false }
        let snapshots = registry.snapshot(for: memberID)
        var baselines: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
        for link in links {
            guard link.memberID == memberID else { return false }
            let highest = snapshots.filter { $0.link.kind == link.kind }
                .map(\.link.instanceID).max() ?? 0
            guard link.instanceID > highest else { return false }
            baselines[link.kind] = highest
        }
        peer.pendingRejoinAttachment = attachmentID
        peer.pendingRejoinLinks = links
        peer.pendingRejoinInstances = baselines
        peers[memberID] = peer
        return true
    }

    public mutating func acceptInitialJoin(memberID: MatchRoomMemberID,
                                           membershipID: MatchRoomMultilinkProtocol.MembershipID,
                                           attachmentID: UInt64,
                                           only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>,
                                           at now: TimeInterval) -> (MatchRoomMultilinkProtocol.Message, [MatchRoomMultilinkEffect])? {
        guard localMemberID == .host, now.isFinite, let peer = peers[memberID], terminatedReason == nil,
              peer.membershipID == membershipID, peer.attachmentID == attachmentID,
              peer.pendingRejoinAttachment == nil, peer.invalidatedReason == nil, !allowedLinks.isEmpty,
              let state = confirmedState, !state.readyMembers.contains(memberID),
              !state.participants.contains(memberID) else { return nil }
        let accept = MatchRoomMultilinkProtocol.JoinAccept(memberID: memberID, membershipID: membershipID,
                                                           attachmentID: attachmentID, capabilities: .all, state: state)
        let key = MatchRoomMultilinkProtocol.MessageKey(
            roomID: roomID, senderID: localMemberID, membershipID: localMembershipID,
            attachmentID: localAttachmentID, messageID: localSequence.nextMessageID)
        let message = MatchRoomMultilinkProtocol.Message(direction: .hostToMember, key: key,
                                                         kind: .joinAccept, revision: state.revision,
                                                         stateFingerprint: state.fingerprint, body: .joinAccept(accept))
        guard authorizeOutgoing(message, scope: .joinAccept(memberID, attachmentID)) == nil else { return nil }
        let effects = route(.ordinary(message), to: memberID, only: allowedLinks, at: now)
        guard effects.contains(where: {
            if case .enqueue = $0 { return true }; return false
        }) else { return nil }
        return (message, effects)
    }

    public mutating func acceptRejoin(memberID: MatchRoomMemberID,
                                      membershipID: MatchRoomMultilinkProtocol.MembershipID,
                                      attachmentID: UInt64,
                                      only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>,
                                      at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard localMemberID == .host, now.isFinite, var peer = peers[memberID],
              terminatedReason == nil,
              peer.membershipID == membershipID, attachmentID > peer.attachmentID else {
            return [.rejected("joinAccept")]
        }
        guard peer.pendingRejoinAttachment == attachmentID else { return [.rejected("rejoinAttachment")] }
        let registeredLinks = Set(availableLinks(for: memberID).filter { allowedLinks.contains($0) })
        guard !allowedLinks.isEmpty, allowedLinks.isSubset(of: peer.pendingRejoinLinks),
              registeredLinks == allowedLinks else { return [.rejected("rejoinLink")] }
        guard let state = confirmedState, !state.readyMembers.contains(memberID),
              !state.participants.contains(memberID) else { return [.rejected("joinAcceptState")] }
        guard peer.ledger.resetPeerAttachment(attachmentID) else { return [.rejected("joinAttachment")] }
        let accept = MatchRoomMultilinkProtocol.JoinAccept(memberID: memberID, membershipID: membershipID,
                                                           attachmentID: attachmentID, capabilities: .all, state: state)
        let key = MatchRoomMultilinkProtocol.MessageKey(
            roomID: roomID, senderID: localMemberID, membershipID: localMembershipID,
            attachmentID: localAttachmentID, messageID: localSequence.nextMessageID)
        let message = MatchRoomMultilinkProtocol.Message(direction: .hostToMember, key: key,
                                                         kind: .joinAccept, revision: state.revision,
                                                         stateFingerprint: state.fingerprint, body: .joinAccept(accept))
        if let reason = authorizeOutgoing(message, scope: .joinAccept(memberID, attachmentID)) { return [.rejected(reason)] }
        var effects = route(.ordinary(message), to: memberID, only: allowedLinks, at: now)
        guard effects.contains(where: {
            if case .enqueue = $0 { return true }; return false
        }) else {
            effects.append(.rejected("joinAcceptUndeliverable"))
            return effects
        }
        peer.attachmentID = attachmentID
        peer.lastPreparedRejoinAttachment = max(peer.lastPreparedRejoinAttachment, attachmentID)
        peer.pendingRejoinAttachment = nil
        peer.pendingRejoinLinks = []
        peer.pendingRejoinInstances = [:]
        peer.seen.removeAll()
        peer.highestMessageID = 0
        peer.invalidatedReason = nil
        peer.isReady = false
        peer.participatingMatchID = nil
        peer.lastFreshPeerAt = now
        peer.lastStateAt = now
        peer.presence = .online
        applyRemoteState(state, to: &peer, at: now, acknowledged: false)
        peers[memberID] = peer
        return effects
    }

    @discardableResult
    public mutating func updateAuthoritativeState(_ state: MatchRoomMultilinkProtocol.State,
                                                  at now: TimeInterval) -> Bool {
        guard terminatedReason == nil, localMemberID == .host, now.isFinite, state.isValid,
              peers.keys.allSatisfy({ memberID in
                  state.assignments.contains(where: { $0.memberID == memberID })
              }) else {
            return false
        }
        switch stateGate(state) {
        case .valid: break
        case .late, .invalid: return false
        }
        if let confirmedState {
            guard state.revision > confirmedState.revision
                    || (state.revision == confirmedState.revision
                        && confirmedState.canonicalEncoding() == state.canonicalEncoding()) else { return false }
        }
        let previousRevision = confirmedState?.revision
        let previousAbortReason = localAbortReason
        confirmedState = state
        applyStateTracking(state)
        localLastStateAt = now
        applyLocalState(state)
        if state.matchID == nil, state.phase == nil, state.revision > (previousRevision ?? 0),
           let previousAbortReason, previousAbortReason != .messageConflict,
           previousAbortReason != .inconsistentState {
            localAbortedMatchID = nil
            localAbortReason = nil
            localReadyRecoveryRequired = true
            localReady = false
        }
        for memberID in peers.keys {
            guard var peer = peers[memberID] else { continue }
            applyRemoteState(state, to: &peer, at: now, acknowledged: false)
            peers[memberID] = peer
        }
        return true
    }

    @discardableResult
    public mutating func registerLink(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) -> Bool {
        guard terminatedReason == nil, let peer = peers[id.memberID] else { return false }
        if peer.invalidatedReason != nil, localMemberID != .host, pendingRejoinAttachment == nil { return false }
        if localMemberID == .host, peer.pendingRejoinAttachment != nil {
            guard peer.pendingRejoinLinks.contains(id),
                  id.instanceID > peer.pendingRejoinInstances[id.kind] ?? 0 else { return false }
        }
        if pendingRejoinAttachment != nil, id.instanceID <= pendingRejoinInstances[id.kind] ?? 0 { return false }
        let previousLinks = Set(availableLinks(for: id.memberID))
        guard registry.register(id, at: now) else { return false }
        let currentLinks = Set(availableLinks(for: id.memberID))
        for removed in previousLinks.subtracting(currentLinks) { handleRegistryLinkDown(removed) }
        if pendingRejoinAttachment != nil { pendingRejoinLinks.insert(id) }
        return true
    }

    public mutating func removeLink(_ id: MatchRoomMultilinkPath.LinkID, at now: TimeInterval) {
        pendingRejoinLinks.remove(id)
        handleRegistryLinkDown(id)
        registry.remove(id, at: now)
    }

    public func availableLinks(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.LinkID] {
        registry.availableLinks(for: memberID)
    }

    public func pathSnapshots(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot] {
        registry.snapshot(for: memberID)
    }

    public mutating func makeMessage(_ kind: MatchRoomMultilinkProtocol.MessageKind,
                                     body: MatchRoomMultilinkProtocol.Body) -> MatchRoomMultilinkProtocol.Message? {
        guard pendingRejoinAttachment == nil,
              kind != .join && kind != .rejoin && kind != .joinAccept && kind != .heartbeat else { return nil }
        if localMemberID != .host, peers[.host]?.invalidatedReason != nil { return nil }
        return makeOutgoingMessage(kind, body: body)
    }

    public mutating func makeStateMessage(
        _ kind: MatchRoomMultilinkProtocol.MessageKind
    ) -> MatchRoomMultilinkProtocol.Message? {
        guard localMemberID == .host, pendingRejoinAttachment == nil, let confirmedState else { return nil }
        return makeOutgoingMessage(kind, body: .state(confirmedState))
    }

    private mutating func makeOutgoingMessage(_ kind: MatchRoomMultilinkProtocol.MessageKind,
                                              body: MatchRoomMultilinkProtocol.Body) -> MatchRoomMultilinkProtocol.Message? {
        guard terminatedReason == nil else { return nil }
        let key = MatchRoomMultilinkProtocol.MessageKey(
            roomID: roomID, senderID: localMemberID, membershipID: localMembershipID,
            attachmentID: localAttachmentID, messageID: localSequence.nextMessageID)
        let message = MatchRoomMultilinkProtocol.Message(
            direction: localMemberID == .host ? .hostToMember : .memberToHost, key: key, kind: kind,
            revision: confirmedState?.revision ?? 0, stateFingerprint: confirmedState?.fingerprint ?? 0,
            body: body)
        return authorizeOutgoing(message) == nil ? message : nil
    }

    private mutating func authorizeOutgoing(_ message: MatchRoomMultilinkProtocol.Message,
                                            to recipient: MatchRoomMemberID? = nil,
                                            scope: OutboundScope = .ordinary) -> String? {
        authorize(message, sequence: &localSequence, cache: &outboundMessages, scopes: &outboundScopes,
                  joinAcceptHistory: &joinAcceptHistory, recipient: recipient, scope: scope)
    }

    private mutating func authorizeRejoinOutgoing(_ message: MatchRoomMultilinkProtocol.Message) -> String? {
        guard var sequence = rejoinSequence else { return "rejoinPending" }
        var cache = rejoinMessages
        var scopes: [MatchRoomMultilinkProtocol.MessageKey: OutboundScope] = [:]
        var joinAcceptHistory: [MatchRoomMemberID: (key: MatchRoomMultilinkProtocol.MessageKey, encoded: Data, targetAttachmentID: UInt64)] = [:]
        let result = authorize(message, sequence: &sequence, cache: &cache, scopes: &scopes,
                               joinAcceptHistory: &joinAcceptHistory, requiresScope: false)
        if result == nil {
            rejoinSequence = sequence
            rejoinMessages = cache
        }
        return result
    }

    private func authorize(_ message: MatchRoomMultilinkProtocol.Message,
                           sequence: inout MatchRoomMultilinkProtocol.Attachment,
                           cache: inout [MatchRoomMultilinkProtocol.MessageKey: Data],
                           scopes: inout [MatchRoomMultilinkProtocol.MessageKey: OutboundScope],
                           joinAcceptHistory: inout [MatchRoomMemberID: (key: MatchRoomMultilinkProtocol.MessageKey, encoded: Data, targetAttachmentID: UInt64)],
                           recipient: MatchRoomMemberID? = nil,
                           scope: OutboundScope = .ordinary,
                           requiresScope: Bool = true) -> String? {
        guard message.isWellFormed, let encoded = try? MatchRoomMultilinkCodec.encode(.ordinary(message)) else {
            return "malformedFrame"
        }
        if message.key.messageID == sequence.nextMessageID {
            if message.kind == .heartbeat, !scope.isHeartbeat { return "messageFactoryRequired" }
            if message.kind == .joinAccept, !scope.isJoinAccept { return "messageFactoryRequired" }
            guard let allocated = try? sequence.makeMessageKey(roomID: roomID, senderID: localMemberID),
                  allocated == message.key else { return "messageIDOutOfSequence" }
            cache[message.key] = encoded
            scopes[message.key] = scope
            if case .joinAccept(let memberID, let attachmentID) = scope {
                joinAcceptHistory[memberID] = (message.key, encoded, attachmentID)
            }
            let highest = sequence.nextMessageID - 1
            cache = cache.filter { key, _ in
                highest >= key.messageID && highest - key.messageID < UInt64(dedupWindow)
            }
            scopes = scopes.filter { key, _ in cache[key] != nil }
            return nil
        }
        if message.key.messageID < sequence.nextMessageID, cache[message.key] == encoded {
            if !requiresScope { return nil }
            guard let registered = scopes[message.key] else { return "messageFactoryRequired" }
            return scopeError(registered, recipient: recipient)
        }
        if message.kind == .joinAccept, scope == .ordinary || scope.isJoinAccept,
           let memberID = recipient, let previous = joinAcceptHistory[memberID], previous.key == message.key,
           previous.encoded == encoded {
            return scopeError(.joinAccept(memberID, previous.targetAttachmentID), recipient: recipient)
        }
        return message.key.messageID < sequence.nextMessageID ? "messageIDReused" : "messageIDOutOfSequence"
    }

    private func scopeError(_ scope: OutboundScope, recipient: MatchRoomMemberID?) -> String? {
        guard let recipient else { return nil }
        switch scope {
        case .ordinary:
            return nil
        case .heartbeat(let memberID):
            return recipient == memberID ? nil : "heartbeatTarget"
        case .joinAccept(let memberID, let attachmentID):
            return recipient == memberID && peers[memberID]?.attachmentID == attachmentID
                ? nil : "joinAcceptTarget"
        case .commandResult(let memberID):
            return recipient == memberID ? nil : "commandResultTarget"
        }
    }

    public mutating func send(_ frame: MatchRoomMultilinkProtocol.Frame,
                              to memberID: MatchRoomMemberID,
                              only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>? = nil,
                              at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard terminatedReason == nil else { return [.rejected("roomTerminated")] }
        guard let peer = peers[memberID] else { return [.rejected("unknownPeer")] }
        switch frame {
        case .ordinary(let message):
            if message.kind != .rejoin, let reason = peer.invalidatedReason {
                return [.rejected(reason.rawValue)]
            }
            guard message.key.roomID == roomID, message.key.senderID == localMemberID,
                  message.key.membershipID == localMembershipID else { return [.rejected("ordinarySource")] }
            if message.kind == .rejoin {
                guard message.key.attachmentID == pendingRejoinAttachment,
                      message.key.attachmentID == rejoinSequence?.attachmentID else {
                    return [.rejected("rejoinPending")]
                }
                if let reason = authorizeRejoinOutgoing(message) { return [.rejected(reason)] }
                let scopedLinks = allowedLinks ?? pendingRejoinLinks
                guard !scopedLinks.isEmpty, scopedLinks.isSubset(of: pendingRejoinLinks) else {
                    return [.rejected("rejoinLink")]
                }
                let effects = route(frame, to: memberID, only: scopedLinks, at: now)
                if effects.contains(where: {
                    if case .enqueue = $0 { return true }; return false
                }) {
                    pendingRejoinRequestIDs.insert(message.key.messageID)
                    if pendingRejoinRequestIDs.count > dedupWindow {
                        pendingRejoinRequestIDs = Set(pendingRejoinRequestIDs.sorted().suffix(dedupWindow))
                    }
                }
                return effects
            } else {
                guard pendingRejoinAttachment == nil else { return [.rejected("rejoinPending")] }
                guard message.key.attachmentID == localAttachmentID else { return [.rejected("ordinarySource")] }
                if let reason = authorizeOutgoing(message, to: memberID) { return [.rejected(reason)] }
            }
        case .emergency(let incident):
            guard incident.isWellFormed, incident.roomID == roomID, incident.originMemberID == localMemberID,
                  incident.originMembershipID == localMembershipID else { return [.rejected("emergencyOrigin")] }
            if incidentHistory.insert(incident).inserted { replayRequiresReset.formUnion(peers.keys) }
        }
        return route(frame, to: memberID, only: allowedLinks, at: now)
    }

    public func containsIncident(_ incident: MatchRoomMultilinkProtocol.Incident) -> Bool {
        incidentHistory.contains(incident)
    }

    public func incidentReplayPendingCount(for memberID: MatchRoomMemberID) -> Int {
        replayPendingOutboundIDs[memberID]?.count ?? 0
    }

    public func incidentReplayRequiresRestart(for memberID: MatchRoomMemberID) -> Bool {
        replayRequiresReset.contains(memberID)
    }

    public mutating func incidentReplayBatch(to memberID: MatchRoomMemberID,
                                             after cursor: MatchRoomMultilinkProtocol.Incident?,
                                             at now: TimeInterval) -> MatchRoomMultilinkIncidentReplay {
        guard terminatedReason == nil else {
            return MatchRoomMultilinkIncidentReplay(effects: [.rejected("roomTerminated")], cursor: cursor,
                                                    remaining: incidentHistory.count, requiresRestart: true)
        }
        let incidents = incidentHistory.sorted {
            if $0.originMemberID != $1.originMemberID { return $0.originMemberID < $1.originMemberID }
            if $0.incidentSequence != $1.incidentSequence { return $0.incidentSequence < $1.incidentSequence }
            return $0.originMembershipID.bytes.lexicographicallyPrecedes($1.originMembershipID.bytes)
        }
        var index = 0
        if let cursor {
            guard let previous = incidents.firstIndex(of: cursor) else {
                return replayResult([.rejected("incidentReplayCursor")], cursor: cursor,
                                    remaining: incidents.count, memberID: memberID)
            }
            index = previous + 1
        }
        if replayRequiresReset.contains(memberID) {
            if cursor != nil {
                return replayResult([.rejected("incidentReplayRestart")], cursor: cursor,
                                    remaining: incidents.count - index, memberID: memberID, requiresRestart: true)
            }
            replayRequiresReset.remove(memberID)
            replayPendingOutboundIDs[memberID] = []
        }
        guard now.isFinite else {
            return replayResult([.rejected("invalidTimestamp")], cursor: cursor,
                                remaining: incidents.count - index, memberID: memberID)
        }
        guard peers[memberID] != nil else {
            return replayResult([.rejected("unknownPeer")], cursor: cursor,
                                remaining: incidents.count - index, memberID: memberID)
        }
        var effects: [MatchRoomMultilinkEffect] = []
        var last = cursor
        while index < incidents.count {
            let incident = incidents[index]
            guard registry.canEnqueue(.emergency(incident), to: memberID) else { break }
            let sent = route(.emergency(incident), to: memberID, at: now)
            let outbounds = sent.compactMap { effect -> MatchRoomMultilinkPath.Outbound? in
                if case .enqueue(let outbound) = effect { return outbound }
                return nil
            }
            guard !outbounds.isEmpty else { break }
            effects.append(contentsOf: sent)
            replayPendingOutboundIDs[memberID, default: []].formUnion(outbounds.map(\.id))
            last = incident
            index += 1
        }
        return replayResult(effects, cursor: last, remaining: incidents.count - index, memberID: memberID)
    }

    private func replayResult(_ effects: [MatchRoomMultilinkEffect],
                              cursor: MatchRoomMultilinkProtocol.Incident?, remaining: Int,
                              memberID: MatchRoomMemberID,
                              requiresRestart: Bool = false) -> MatchRoomMultilinkIncidentReplay {
        MatchRoomMultilinkIncidentReplay(effects: effects, cursor: cursor, remaining: remaining,
                                         pendingOutboundCount: replayPendingOutboundIDs[memberID]?.count ?? 0,
                                         requiresRestart: requiresRestart)
    }

    public mutating func completeOutbound(_ id: UInt64, at now: TimeInterval) {
        guard registry.complete(id, at: now) else { return }
        for memberID in Array(replayPendingOutboundIDs.keys) {
            replayPendingOutboundIDs[memberID]?.remove(id)
        }
    }

    @discardableResult
    public mutating func failOutbound(_ id: UInt64, at now: TimeInterval,
                                      reason: String) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [] }
        for (memberID, outbounds) in replayPendingOutboundIDs where outbounds.contains(id) {
            replayRequiresReset.insert(memberID)
            replayPendingOutboundIDs[memberID] = []
        }
        return registry.fail(id, at: now, reason: reason).map {
            switch $0 {
            case .enqueue(let outbound): return .enqueue(outbound)
            case .linkDown(let id, let reason):
                handleRegistryLinkDown(id)
                return .linkDown(id, reason: reason)
            case .rejected(let reason): return .rejected(reason)
            }
        }
    }

    private mutating func handleRegistryLinkDown(_ id: MatchRoomMultilinkPath.LinkID) {
        replayRequiresReset.insert(id.memberID)
        replayPendingOutboundIDs[id.memberID] = []
    }

    private mutating func route(_ frame: MatchRoomMultilinkProtocol.Frame,
                                to memberID: MatchRoomMemberID,
                                only allowedLinks: Set<MatchRoomMultilinkPath.LinkID>? = nil,
                                at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        registry.send(frame, to: memberID, only: allowedLinks, at: now).map {
            switch $0 {
            case .enqueue(let outbound): return .enqueue(outbound)
            case .linkDown(let id, let reason):
                handleRegistryLinkDown(id)
                return .linkDown(id, reason: reason)
            case .rejected(let reason): return .rejected(reason)
            }
        }
    }

    public var localSnapshot: MatchRoomMultilinkPeerSnapshot {
        let presence: MatchRoomMultilinkPresence
        if localMemberID != .host {
            presence = peers[.host]?.presence ?? .offline
        } else if localAbortReason == .messageConflict || localAbortReason == .inconsistentState {
            presence = .protocolConflict
        } else {
            presence = .online
        }
        return MatchRoomMultilinkPeerSnapshot(
            membershipID: localMembershipID, attachmentID: localAttachmentID,
            station: localStation, isReady: localReady, participatingMatchID: localParticipatingMatchID,
            revision: confirmedState?.revision ?? 0, stateFingerprint: confirmedState?.fingerprint ?? 0,
            lastFreshPeerAt: localMemberID == .host ? nil : peers[.host]?.lastFreshPeerAt,
            lastStateAt: localMemberID == .host ? localLastStateAt : peers[.host]?.lastStateAt,
            presence: presence, seenMessageCount: 0)
    }

    public func peerSnapshot(for memberID: MatchRoomMemberID) -> MatchRoomMultilinkPeerSnapshot? {
        guard let peer = peers[memberID] else { return nil }
        return MatchRoomMultilinkPeerSnapshot(
            membershipID: peer.membershipID, attachmentID: peer.attachmentID, station: peer.station,
            isReady: peer.isReady, participatingMatchID: peer.participatingMatchID,
            revision: peer.revision, stateFingerprint: peer.stateFingerprint,
            lastFreshPeerAt: peer.lastFreshPeerAt, lastStateAt: peer.lastStateAt,
            presence: peer.presence, seenMessageCount: peer.seen.count)
    }

    public mutating func makeHeartbeat(to memberID: MatchRoomMemberID = .host,
                                       at now: TimeInterval) -> MatchRoomMultilinkProtocol.Message? {
        guard var peer = peers[memberID], terminatedReason == nil, pendingRejoinAttachment == nil,
              peer.invalidatedReason == nil, localSequence.nextMessageID < .max else { return nil }
        guard let message = try? peer.ledger.makeMessage(messageID: localSequence.nextMessageID, at: now,
                                                         revision: confirmedState?.revision ?? 0,
                                                         stateFingerprint: confirmedState?.fingerprint ?? 0) else {
            return nil
        }
        peers[memberID] = peer
        return authorizeOutgoing(message, to: memberID, scope: .heartbeat(memberID)) == nil ? message : nil
    }

    public mutating func makeHeartbeat(messageID: UInt64, to memberID: MatchRoomMemberID = .host,
                                       at now: TimeInterval) -> MatchRoomMultilinkProtocol.Message? {
        guard messageID == localSequence.nextMessageID else { return nil }
        return makeHeartbeat(to: memberID, at: now)
    }

    public mutating func receive(_ data: Data, on link: MatchRoomMultilinkPath.LinkID,
                                 at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard terminatedReason == nil else { return [.rejected("roomTerminated")] }
        guard availableLinks(for: link.memberID).contains(link) else { return [.rejected("unassociatedLink")] }
        switch MatchRoomMultilinkCodec.decode(data) {
        case .failure:
            return [.rejected("malformedFrame")]
        case .success(.emergency(let incident)):
            return receiveEmergency(incident, on: link, at: now)
        case .success(.ordinary(let message)):
            return receiveOrdinary(message, on: link, at: now)
        }
    }

    public mutating func receiveRejoinRejection(_ data: Data, on link: MatchRoomMultilinkPath.LinkID,
                                                at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        guard terminatedReason == nil, localMemberID != .host, pendingRejoinAttachment != nil,
              !availableLinks(for: link.memberID).contains(link) else { return [.rejected("unassociatedLink")] }
        guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(data),
              message.kind == .rejected else { return [.rejected("handshakeBoundary")] }
        return receiveOrdinary(message, on: link, at: now)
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
            guard link.memberID == .host else { return [.rejected("emergencySource")] }
            if incident.originMemberID == .host,
               incident.originMembershipID != peer.membershipID { return [.rejected("emergencyOrigin")] }
        }
        registry.notePacket(on: link, at: now)
        var effects: [MatchRoomMultilinkEffect] = []
        if incidentHistory.insert(incident).inserted {
            replayRequiresReset.formUnion(peers.keys)
            effects.append(.emergency(incident))
            if localMemberID == .host {
                for memberID in peers.keys.sorted() {
                    effects.append(contentsOf: route(.emergency(incident), to: memberID, at: now))
                }
            }
        }
        return effects
    }

    private mutating func receiveOrdinary(_ message: MatchRoomMultilinkProtocol.Message,
                                          on link: MatchRoomMultilinkPath.LinkID,
                                          at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        if message.kind == .join || message.kind == .rejoin { return [.rejected("handshakeBoundary")] }
        guard var peer = peers[link.memberID], message.key.roomID == roomID,
              message.key.senderID == link.memberID,
              message.key.membershipID == peer.membershipID else { return [.rejected("ordinarySource")] }
        if message.kind == .joinAccept, localMemberID == .host { return [.rejected("joinAcceptDirection")] }
        if message.key.attachmentID < peer.attachmentID { return [.late(message.key, reason: "oldAttachment")] }
        guard message.key.attachmentID == peer.attachmentID || message.kind == .joinAccept else {
            return [.rejected("unexpectedAttachment")]
        }
        registry.notePacket(on: link, at: now)
        let encoded = dataForComparison(message)
        if let previous = peer.seen[message.key] {
            if previous.encoded != encoded { return conflict(.messageConflict, for: link.memberID, at: now, request: message) }
            var effects: [MatchRoomMultilinkEffect] = [.duplicate(message.key)]
            if let result = previous.result, localMemberID == .host {
                effects.append(contentsOf: route(.ordinary(result), to: link.memberID, at: now))
            }
            return effects
        }
        if localMemberID != .host, message.kind == .rejected,
           case .rejection(let terminal) = message.body,
           terminal.reason == .inconsistentState, terminal.requestKind == .abort {
            guard terminal.targetMemberID == localMemberID,
                  terminal.targetMembershipID == localMembershipID,
                  terminal.targetAttachmentID == localAttachmentID else {
                return [.rejected("rejectionSource")]
            }
            if peer.highestMessageID > 0, message.key.messageID < peer.highestMessageID,
               peer.highestMessageID - message.key.messageID >= UInt64(dedupWindow) {
                return [.late(message.key, reason: "outsideWindow")]
            }
            peer.seen[message.key] = Receipt(encoded: encoded)
            peer.highestMessageID = max(peer.highestMessageID, message.key.messageID)
            peer.seen = peer.seen.filter { key, _ in
                peer.highestMessageID >= key.messageID
                    && peer.highestMessageID - key.messageID < UInt64(dedupWindow)
            }
            peers[link.memberID] = peer
            localAbortReason = .inconsistentState
            localReadyRecoveryRequired = true
            localReady = false
            localParticipatingMatchID = nil
            let terminalEffects: [MatchRoomMultilinkEffect] = [
                .localDisableAndAbort(localMemberID, .inconsistentState), .clearReady(localMemberID)
            ]
            return terminateRoom(.inconsistentState, at: now, effects: terminalEffects)
        }
        if message.kind == .joinAccept {
            if let previous = peer.acceptedJoin, previous.key == message.key, previous.encoded != encoded {
                return conflict(.messageConflict, for: link.memberID, at: now, request: message)
            }
            guard case .joinAccept(let accept) = message.body,
                  accept.memberID == localMemberID, accept.membershipID == localMembershipID,
                  accept.capabilities == .all else { return [.rejected("joinAccept")] }
            let isInitial = pendingRejoinAttachment == nil && !peer.hasAuthoritativeState
                && peer.invalidatedReason == nil && accept.attachmentID == localAttachmentID
            let isKnownReplica = pendingRejoinAttachment == nil && accept.attachmentID == localAttachmentID
                && peer.acceptedJoin?.key == message.key
            guard isInitial || accept.attachmentID == pendingRejoinAttachment || isKnownReplica else {
                return [.rejected("joinAccept")]
            }
            if !isInitial, !isKnownReplica, !pendingRejoinLinks.contains(link) { return [.rejected("rejoinLink")] }
            if isKnownReplica, peer.seen[message.key] == nil { return [.duplicate(message.key)] }
            if peer.hasAuthoritativeState, accept.state.revision < peer.revision {
                return [.late(message.key, reason: "oldRevision")]
            }
            if peer.hasAuthoritativeState, accept.state.revision == peer.revision,
               confirmedState?.canonicalEncoding() != accept.state.canonicalEncoding() {
                return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
            }
            if let matchID = accept.state.matchID?.rawValue {
                if matchID <= finishedThroughMatchID { return [.late(message.key, reason: "oldMatch")] }
                if matchID < highestMatchID {
                    return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
                }
                if matchID == highestMatchID, let currentPhase = currentPhase,
                   let phase = accept.state.phase, phase.rawValue < currentPhase.rawValue {
                    return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
                }
            }
            if message.key.attachmentID > peer.attachmentID {
                return receiveJoinAccept(message, on: link, at: now)
            }
        }
        if message.kind == .rejected, case .rejection(let rejection) = message.body,
           rejection.targetMemberID == localMemberID,
           rejection.targetMembershipID == localMembershipID,
           rejection.targetAttachmentID == pendingRejoinAttachment,
           rejection.requestKind == .rejoin,
           pendingRejoinRequestIDs.contains(rejection.requestMessageID) {
            if peer.highestMessageID > 0, message.key.messageID < peer.highestMessageID,
               peer.highestMessageID - message.key.messageID >= UInt64(dedupWindow) {
                return [.late(message.key, reason: "outsideWindow")]
            }
            peer.seen[message.key] = Receipt(encoded: encoded)
            peer.highestMessageID = max(peer.highestMessageID, message.key.messageID)
            peer.seen = peer.seen.filter { key, _ in
                peer.highestMessageID >= key.messageID
                    && peer.highestMessageID - key.messageID < UInt64(dedupWindow)
            }
            peers[link.memberID] = peer
            cancelRejoin()
            return [.accepted(message)]
        }
        if let reason = peer.invalidatedReason, message.kind != .joinAccept {
            return [.rejected(reason.rawValue)]
        }
        if peer.highestMessageID > 0, message.key.messageID < peer.highestMessageID,
           peer.highestMessageID - message.key.messageID >= UInt64(dedupWindow) {
            return [.late(message.key, reason: "outsideWindow")]
        }
        peer.seen[message.key] = Receipt(encoded: encoded)
        peer.highestMessageID = max(peer.highestMessageID, message.key.messageID)
        peer.seen = peer.seen.filter { key, _ in
            peer.highestMessageID >= key.messageID
                && peer.highestMessageID - key.messageID < UInt64(dedupWindow)
        }
        peers[link.memberID] = peer
        if message.kind == .joinAccept { return receiveJoinAccept(message, on: link, at: now) }
        if message.kind == .heartbeat { return receiveHeartbeat(message, on: link, at: now) }
        if case .state(let state) = message.body { return receiveState(state, message: message, on: link, at: now) }
        return [.accepted(message)]
    }

    @discardableResult
    public mutating func recordResult(_ response: MatchRoomMultilinkProtocol.Message,
                                      for key: MatchRoomMultilinkProtocol.MessageKey) -> MatchRoomMultilinkProtocol.Message? {
        guard localMemberID == .host, terminatedReason == nil, response.direction == .hostToMember, response.key.roomID == roomID,
              response.key.senderID == .host, response.key.membershipID == localMembershipID,
              response.key.attachmentID == localAttachmentID,
              var peer = peers[key.senderID], let receipt = peer.seen[key] else { return nil }
        if let existing = peer.seen[key]?.result { return existing }
        if case .rejection(let rejection) = response.body {
            guard rejection.targetMemberID == key.senderID,
                  rejection.targetMembershipID == key.membershipID,
                  rejection.targetAttachmentID == key.attachmentID,
                  rejection.requestMessageID == key.messageID,
                  case .success(.ordinary(let command)) = MatchRoomMultilinkCodec.decode(receipt.encoded),
                  rejection.requestKind == command.kind else { return nil }
        }
        var result = response
        result.key.messageID = localSequence.nextMessageID
        guard result.isWellFormed, authorizeOutgoing(result, to: key.senderID,
                                                    scope: .commandResult(key.senderID)) == nil else { return nil }
        peer.seen[key]?.result = result
        peers[key.senderID] = peer
        return result
    }

    private mutating func receiveHeartbeat(_ message: MatchRoomMultilinkProtocol.Message,
                                           on link: MatchRoomMultilinkPath.LinkID,
                                           at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[link.memberID] else { return [.rejected("heartbeatPeer")] }
        let verdict = peer.ledger.receive(message, at: now)
        guard verdict == .fresh else {
            peers[link.memberID] = peer
            return [.heartbeatIgnored(message.key, verdict)]
        }
        peer.lastFreshPeerAt = peer.ledger.lastFreshPeerAt
        guard message.revision == peer.expectedRevision,
              message.stateFingerprint == peer.expectedStateFingerprint else {
            if localMemberID == .host {
                if peer.participatingMatchID != nil {
                    return failPeer(link.memberID, reason: .inconsistentState, at: now)
                }
                peer.isReady = false
                peer.presence = .unknown
                peers[link.memberID] = peer
                return [.clearReady(link.memberID), .rejected("stateFingerprintMismatch")]
            }
            if localParticipatingMatchID != nil {
                return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
            }
            localReady = false
            localReadyRecoveryRequired = true
            peer.presence = .unknown
            peers[link.memberID] = peer
            return [.clearReady(localMemberID), .requestSnapshot(.host), .rejected("stateFingerprintMismatch")]
        }
        peer.presence = .online
        if let confirmedState {
            applyRemoteState(confirmedState, to: &peer, at: now)
        } else {
            peer.revision = peer.expectedRevision
            peer.stateFingerprint = peer.expectedStateFingerprint
            peer.lastStateAt = now
        }
        peers[link.memberID] = peer
        return [.accepted(message)]
    }

    private mutating func receiveState(_ state: MatchRoomMultilinkProtocol.State,
                                       message: MatchRoomMultilinkProtocol.Message,
                                       on link: MatchRoomMultilinkPath.LinkID,
                                       at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[link.memberID] else { return [.rejected("statePeer")] }
        if state.revision < peer.revision { return [.late(message.key, reason: "oldRevision")] }
        if peer.hasAuthoritativeState, state.revision == peer.revision,
           confirmedState?.canonicalEncoding() != state.canonicalEncoding() {
            return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
        }
        switch stateGate(state) {
        case .late(let reason): return [.late(message.key, reason: reason)]
        case .invalid: return conflict(.inconsistentState, for: link.memberID, at: now, request: message)
        case .valid: break
        }
        let previousMatch = localParticipatingMatchID
        let previousRevision = confirmedState?.revision
        let previousAbortReason = localAbortReason
        confirmedState = state
        applyStateTracking(state)
        applyLocalState(state)
        applyRemoteState(state, to: &peer, at: now)
        peers[link.memberID] = peer
        var effects: [MatchRoomMultilinkEffect] = []
        if let previousMatch, localParticipatingMatchID != previousMatch {
            localAbortReason = .hostAborted
            localAbortedMatchID = previousMatch
            localReadyRecoveryRequired = true
            localReady = false
            localParticipatingMatchID = nil
            effects.append(.localDisableAndAbort(localMemberID, .hostAborted))
            effects.append(.clearReady(localMemberID))
        }
        if state.matchID == nil, state.phase == nil, state.revision > (previousRevision ?? 0),
           pendingRejoinAttachment == nil, previousAbortReason != nil || previousMatch != nil,
           previousAbortReason.map({ $0 != .messageConflict && $0 != .inconsistentState }) ?? true {
            localAbortReason = nil
            localAbortedMatchID = nil
            localReadyRecoveryRequired = true
            localReady = false
        }
        effects.append(.accepted(message))
        return effects
    }

    private func stateGate(_ state: MatchRoomMultilinkProtocol.State) -> StateGate {
        guard let matchID = state.matchID, let phase = state.phase else { return .valid }
        if matchID.rawValue < highestMatchID || matchID.rawValue <= finishedThroughMatchID {
            return .late("oldMatch")
        }
        if matchID.rawValue > highestMatchID {
            return highestMatchID > finishedThroughMatchID ? .invalid("matchOverlap") : .valid
        }
        if let currentPhase, phase.rawValue < currentPhase.rawValue { return .invalid("phaseRegression") }
        return Set(state.participants).isSubset(of: currentParticipants)
            ? .valid : .invalid("participantsAdded")
    }

    private mutating func applyStateTracking(_ state: MatchRoomMultilinkProtocol.State) {
        guard let matchID = state.matchID, let phase = state.phase else {
            if highestMatchID > finishedThroughMatchID { finishedThroughMatchID = highestMatchID }
            currentPhase = nil
            currentParticipants = []
            return
        }
        highestMatchID = max(highestMatchID, matchID.rawValue)
        currentPhase = phase
        currentParticipants = Set(state.participants)
        if phase == .finished { finishedThroughMatchID = max(finishedThroughMatchID, matchID.rawValue) }
    }

    private mutating func applyRejoinSnapshot(_ state: MatchRoomMultilinkProtocol.State) {
        let previousHighest = highestMatchID
        if let matchID = state.matchID?.rawValue {
            if matchID > previousHighest {
                finishedThroughMatchID = max(finishedThroughMatchID, previousHighest)
                highestMatchID = matchID
            }
            if state.phase == .finished { finishedThroughMatchID = max(finishedThroughMatchID, matchID) }
        } else {
            finishedThroughMatchID = max(finishedThroughMatchID, previousHighest)
        }
        currentPhase = state.phase
        currentParticipants = Set(state.participants)
    }

    private mutating func receiveJoinAccept(_ message: MatchRoomMultilinkProtocol.Message,
                                            on link: MatchRoomMultilinkPath.LinkID,
                                            at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard case .joinAccept(let accept) = message.body,
              accept.memberID == localMemberID, accept.membershipID == localMembershipID,
              accept.capabilities == .all, var peer = peers[link.memberID] else {
            return [.rejected("joinAccept")]
        }
        let isInitialAttachment = pendingRejoinAttachment == nil && !peer.hasAuthoritativeState
            && peer.invalidatedReason == nil && accept.attachmentID == localAttachmentID
        guard isInitialAttachment || accept.attachmentID == pendingRejoinAttachment else {
            return [.rejected("joinAccept")]
        }
        if !isInitialAttachment, !pendingRejoinLinks.contains(link) { return [.rejected("rejoinLink")] }
        if peer.hasAuthoritativeState, accept.state.revision < peer.revision {
            return [.late(message.key, reason: "oldRevision")]
        }
        let hadMatch = localParticipatingMatchID
        if hadMatch != nil {
            localAbortReason = .reconnected
            localAbortedMatchID = hadMatch
        }
        if !isInitialAttachment {
            guard let newSequence = rejoinSequence,
                  peer.ledger.beginAttachment(localAttachmentID: accept.attachmentID,
                                              peerAttachmentID: message.key.attachmentID) else {
                return [.rejected("joinAttachment")]
            }
            localSequence = newSequence
            outboundMessages = rejoinMessages
            outboundScopes = [:]
            rejoinSequence = nil
            rejoinMessages = [:]
            pendingRejoinAttachment = nil
            pendingRejoinLinks = []
            pendingRejoinRequestIDs = []
            pendingRejoinInstances = [:]
        }
        if isInitialAttachment, peer.attachmentID != message.key.attachmentID {
            guard peer.ledger.resetPeerAttachment(message.key.attachmentID) else {
                return [.rejected("joinAttachment")]
            }
        }
        if peer.attachmentID != message.key.attachmentID {
            peer.attachmentID = message.key.attachmentID
            peer.seen = [message.key: Receipt(encoded: dataForComparison(message))]
            peer.highestMessageID = message.key.messageID
        }
        peer.invalidatedReason = nil
        peer.acceptedJoin = (message.key, dataForComparison(message))
        peer.lastFreshPeerAt = now
        peer.presence = .online
        applyRejoinSnapshot(accept.state)
        confirmedState = accept.state
        applyLocalState(accept.state)
        localAbortReason = nil
        localReadyRecoveryRequired = !isInitialAttachment
        localReady = false
        localParticipatingMatchID = nil
        applyRemoteState(accept.state, to: &peer, at: now)
        peers[link.memberID] = peer
        var effects: [MatchRoomMultilinkEffect] = [.clearReady(localMemberID)]
        if hadMatch != nil { effects.append(.localDisableAndAbort(localMemberID, .reconnected)) }
        effects.append(.accepted(message))
        return effects
    }

    private func applyRemoteState(_ state: MatchRoomMultilinkProtocol.State,
                                  to peer: inout Peer, at now: TimeInterval?,
                                  acknowledged: Bool = true) {
        peer.expectedRevision = state.revision
        peer.expectedStateFingerprint = state.fingerprint
        peer.hasAuthoritativeState = true
        if acknowledged, let now {
            peer.revision = state.revision
            peer.stateFingerprint = state.fingerprint
            peer.lastStateAt = now
        }
        peer.station = state.assignments.first(where: { $0.memberID == peer.memberID })?.station ?? nil
        peer.isReady = peer.invalidatedReason == nil && peer.presence != .unknown
            && state.readyMembers.contains(peer.memberID)
        peer.participatingMatchID = peer.invalidatedReason == nil && peer.presence != .unknown
            && state.phase != .finished && state.participants.contains(peer.memberID) ? state.matchID : nil
    }

    private mutating func applyLocalState(_ state: MatchRoomMultilinkProtocol.State) {
        localStation = state.assignments.first(where: { $0.memberID == localMemberID })?.station ?? nil
        localReady = !localReadyRecoveryRequired && localAbortReason == nil
            && state.readyMembers.contains(localMemberID)
        localParticipatingMatchID = !localReadyRecoveryRequired && localAbortReason == nil
            && state.phase != .finished && state.matchID != localAbortedMatchID
            && state.participants.contains(localMemberID) ? state.matchID : nil
    }

    private mutating func conflict(_ reason: MatchRoomMultilinkAbortReason,
                                   for memberID: MatchRoomMemberID,
                                   at now: TimeInterval,
                                   request message: MatchRoomMultilinkProtocol.Message) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[memberID] else { return [.rejected("unknownPeer")] }
        if let reason = peer.invalidatedReason { return [.rejected(reason.rawValue)] }
        peer.isReady = false
        peer.participatingMatchID = nil
        peer.invalidatedReason = reason
        peer.presence = .protocolConflict
        peers[memberID] = peer
        registry.markProtocolConflict(for: memberID, reason: reason.rawValue)
        localReady = false
        localAbortedMatchID = localParticipatingMatchID ?? confirmedState?.matchID
        localParticipatingMatchID = nil
        localAbortReason = reason
        localReadyRecoveryRequired = true
        var effects: [MatchRoomMultilinkEffect] = [
            .localDisableAndAbort(localMemberID, reason), .clearReady(localMemberID)
        ]
        guard localMemberID == .host else { return terminateRoom(reason, at: now, effects: effects) }
        effects.append(.clearReady(memberID))
        effects.append(.peerOffline(memberID, reason))
        guard let current = confirmedState, current.revision < .max else {
            return terminateRoom(reason, at: now, effects: effects)
        }
        let next: MatchRoomMultilinkProtocol.State?
        if current.matchID != nil {
            next = MatchRoomMultilinkProtocol.State(
                revision: current.revision + 1, matchID: current.matchID,
                assignments: current.assignments, participants: current.participants,
                phase: .finished).sealed()
        } else {
            var lobby = current
            lobby.revision += 1
            lobby.readyMembers = []
            next = lobby.sealed()
        }
        guard let next else { return terminateRoom(reason, at: now, effects: effects) }
        confirmedState = next
        applyStateTracking(next)
        applyLocalState(next)
        for otherID in peers.keys where otherID != memberID {
            guard var other = peers[otherID] else { continue }
            applyRemoteState(next, to: &other, at: nil, acknowledged: false)
            peers[otherID] = other
        }
        guard let stateMessage = makeStateMessage(next.matchID != nil ? .abort : .snapshot) else {
            return terminateRoom(reason, at: now, effects: effects)
        }
        for otherID in peers.keys.sorted() where otherID != memberID && peers[otherID]?.invalidatedReason == nil {
            effects.append(contentsOf: route(.ordinary(stateMessage), to: otherID, at: now))
            guard let other = peers[otherID] else { continue }
            let rejection = MatchRoomMultilinkProtocol.Rejection(
                targetMemberID: otherID, targetMembershipID: other.membershipID,
                targetAttachmentID: other.attachmentID, requestMessageID: stateMessage.key.messageID,
                requestKind: .abort, reason: .inconsistentState)
            if let terminal = makeMessage(.rejected, body: .rejection(rejection)) {
                effects.append(contentsOf: route(.ordinary(terminal), to: otherID, at: now))
            }
        }
        return terminateRoom(reason, at: now, effects: effects)
    }

    private mutating func terminateRoom(_ reason: MatchRoomMultilinkAbortReason,
                                        at now: TimeInterval,
                                        effects: [MatchRoomMultilinkEffect]) -> [MatchRoomMultilinkEffect] {
        localLastStateAt = now
        terminatedReason = reason
        for otherID in peers.keys.sorted() {
            guard var other = peers[otherID] else { continue }
            other.isReady = false
            other.participatingMatchID = nil
            other.invalidatedReason = reason
            other.presence = .protocolConflict
            peers[otherID] = other
            let retained: Set<UInt64>? = localMemberID == .host
                ? Set(effects.compactMap {
                    if case .enqueue(let outbound) = $0 { return outbound.id }
                    return nil
                })
                : nil
            registry.markProtocolConflict(for: otherID, reason: reason.rawValue,
                                          retainOutboundIDs: retained)
        }
        return effects + [.roomTerminated(reason)]
    }

    private mutating func failPeer(_ memberID: MatchRoomMemberID,
                                   reason: MatchRoomMultilinkAbortReason,
                                   at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard var peer = peers[memberID], peer.invalidatedReason == nil else { return [] }
        let match = peer.participatingMatchID
        peer.isReady = false
        peer.participatingMatchID = nil
        peer.invalidatedReason = reason
        peer.presence = .offline
        peers[memberID] = peer
        var effects: [MatchRoomMultilinkEffect] = []
        if localMemberID != .host {
            localAbortReason = reason
            localAbortedMatchID = localParticipatingMatchID ?? confirmedState?.matchID
            localReadyRecoveryRequired = true
            localReady = false
            localParticipatingMatchID = nil
            effects.append(.localDisableAndAbort(localMemberID, reason))
        }
        effects.append(.clearReady(localMemberID == .host ? memberID : localMemberID))
        if localMemberID == .host, let match { effects.append(.removePeerFromMatch(memberID, match)) }
        effects.append(.peerOffline(memberID, reason))
        if localMemberID == .host, localParticipatingMatchID != nil, localAbortReason == nil,
           peers.values.allSatisfy({ $0.invalidatedReason != nil }) {
            localAbortReason = reason
            localAbortedMatchID = localParticipatingMatchID
            localReady = false
            localParticipatingMatchID = nil
            effects.append(.localDisableAndAbort(localMemberID, reason))
            effects.append(.clearReady(localMemberID))
        }
        _ = now
        return effects
    }

    public mutating func poll(at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard now.isFinite else { return [.rejected("invalidTimestamp")] }
        let pathEffects = registry.poll(at: now)
        var effects: [MatchRoomMultilinkEffect] = pathEffects.map {
            switch $0 {
            case .enqueue(let outbound): return .enqueue(outbound)
            case .linkDown(let id, let reason):
                handleRegistryLinkDown(id)
                return .linkDown(id, reason: reason)
            case .rejected(let reason): return .rejected(reason)
            }
        }
        for memberID in peers.keys.sorted() {
            guard var peer = peers[memberID], peer.invalidatedReason == nil else { continue }
            let reason: MatchRoomMultilinkAbortReason?
            if registry.availableLinks(for: memberID).isEmpty {
                reason = .allLinksLost
            } else if peer.lastFreshPeerAt == nil || now < peer.lastFreshPeerAt!
                        || now - peer.lastFreshPeerAt! >= timings.peerTimeout {
                reason = .heartbeatExpired
            } else if peer.lastStateAt == nil || now < peer.lastStateAt!
                        || now - peer.lastStateAt! >= timings.stateConfirmationTimeout {
                reason = .stateUnconfirmed
            } else {
                reason = nil
            }
            if let reason {
                effects.append(contentsOf: failPeer(memberID, reason: reason, at: now))
            } else {
                if peer.presence != .unknown { peer.presence = .online }
                peers[memberID] = peer
            }
        }
        return effects
    }

    private func dataForComparison(_ message: MatchRoomMultilinkProtocol.Message) -> Data {
        (try? MatchRoomMultilinkCodec.encode(.ordinary(message))) ?? Data()
    }
}
