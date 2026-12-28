import Foundation

extension MatchRoomMultilinkProtocol.HeartbeatLedger {
    public var issuedHeartbeatCount: Int { issuedHeartbeats.count }

    public mutating func makeHeartbeat(at now: TimeInterval, revision: UInt64,
                                       stateFingerprint: UInt32) throws -> MatchRoomMultilinkProtocol.Heartbeat {
        guard now.isFinite else { throw MatchRoomMultilinkProtocol.HeartbeatError.invalidTime }
        guard nextSequence < .max else { throw MatchRoomMultilinkProtocol.HeartbeatError.sequenceExhausted }
        pruneIssued(at: now)
        let heartbeat = MatchRoomMultilinkProtocol.Heartbeat(
            attachmentID: localAttachmentID,
            sequence: nextSequence,
            echoAttachmentID: latestPeerHeartbeat?.attachmentID,
            echoSequence: latestPeerHeartbeat?.sequence,
            revision: revision,
            stateFingerprint: stateFingerprint
        )
        issuedHeartbeats[nextSequence] = now
        nextSequence += 1
        return heartbeat
    }

    public mutating func receive(_ heartbeat: MatchRoomMultilinkProtocol.Heartbeat,
                                 at now: TimeInterval) -> MatchRoomMultilinkProtocol.HeartbeatVerdict {
        guard now.isFinite, heartbeat.isWellFormed else { return .invalid }
        guard heartbeat.attachmentID == peerAttachmentID else { return .wrongAttachment }
        if heartbeat.sequence <= highestPeerSequence {
            return heartbeat.sequence == highestPeerSequence ? .duplicate : .stale
        }
        highestPeerSequence = heartbeat.sequence
        latestPeerHeartbeat = heartbeat

        let verdict: MatchRoomMultilinkProtocol.HeartbeatVerdict
        guard let echoAttachment = heartbeat.echoAttachmentID, let echoSequence = heartbeat.echoSequence else {
            pruneIssued(at: now)
            return .missingProof
        }
        guard echoAttachment == localAttachmentID, let issuedAt = issuedHeartbeats[echoSequence] else {
            verdict = .unknownProof
            pruneIssued(at: now)
            return verdict
        }
        if now < issuedAt {
            verdict = .futureProof
        } else if now - issuedAt > proofLifetime {
            verdict = .expiredProof
        } else {
            lastFreshPeerAt = max(lastFreshPeerAt ?? now, now)
            verdict = .fresh
        }
        pruneIssued(at: now)
        return verdict
    }

    public mutating func beginAttachment(localAttachmentID: UInt64, peerAttachmentID: UInt64) -> Bool {
        guard localAttachmentID > self.localAttachmentID, peerAttachmentID > self.peerAttachmentID else { return false }
        self.localAttachmentID = localAttachmentID
        self.peerAttachmentID = peerAttachmentID
        nextSequence = 1
        lastFreshPeerAt = nil
        latestPeerHeartbeat = nil
        highestPeerSequence = 0
        issuedHeartbeats.removeAll()
        return true
    }

    public mutating func resetPeerAttachment(_ attachmentID: UInt64) -> Bool {
        guard attachmentID > peerAttachmentID else { return false }
        peerAttachmentID = attachmentID
        latestPeerHeartbeat = nil
        highestPeerSequence = 0
        lastFreshPeerAt = nil
        return true
    }

    private mutating func pruneIssued(at now: TimeInterval) {
        issuedHeartbeats = issuedHeartbeats.filter { _, issuedAt in
            issuedAt > now || now - issuedAt <= proofLifetime
        }
    }
}
