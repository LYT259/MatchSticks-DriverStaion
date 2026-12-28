import Foundation

extension MatchRoomMultilinkProtocol {
    public struct HeartbeatLedger: Hashable, Sendable {
        public let roomID: MatchRoomID
        public let localMemberID: MatchRoomMemberID
        public let localMembershipID: MembershipID
        public let peerMemberID: MatchRoomMemberID
        public let peerMembershipID: MembershipID
        public private(set) var localAttachmentID: UInt64
        public private(set) var peerAttachmentID: UInt64
        public let proofLifetime: TimeInterval
        public private(set) var nextSequence: UInt64
        public private(set) var lastFreshPeerAt: TimeInterval?
        public private(set) var latestPeerHeartbeat: Heartbeat?
        private var issuedHeartbeats: [UInt64: TimeInterval] = [:]
        private var highestPeerSequence: UInt64 = 0

        public init?(roomID: MatchRoomID,
                     localMemberID: MatchRoomMemberID, localMembershipID: MembershipID,
                     peerMemberID: MatchRoomMemberID, peerMembershipID: MembershipID,
                     localAttachmentID: UInt64, peerAttachmentID: UInt64,
                     proofLifetime: TimeInterval, firstSequence: UInt64 = 1) {
            guard roomID.rawValue != 0, localMemberID.rawValue != 0, peerMemberID.rawValue != 0,
                  localMemberID != peerMemberID,
                  (localMemberID == .host) != (peerMemberID == .host),
                  localAttachmentID != 0, peerAttachmentID != 0,
                  proofLifetime.isFinite, proofLifetime > 0, firstSequence != 0 else { return nil }
            self.roomID = roomID
            self.localMemberID = localMemberID
            self.localMembershipID = localMembershipID
            self.peerMemberID = peerMemberID
            self.peerMembershipID = peerMembershipID
            self.localAttachmentID = localAttachmentID
            self.peerAttachmentID = peerAttachmentID
            self.proofLifetime = proofLifetime
            self.nextSequence = firstSequence
        }

        public var issuedHeartbeatCount: Int { issuedHeartbeats.count }

        private var localDirection: Direction {
            localMemberID == .host ? .hostToMember : .memberToHost
        }

        private var peerDirection: Direction {
            localDirection == .hostToMember ? .memberToHost : .hostToMember
        }

        public mutating func makeMessage(messageID: UInt64, at now: TimeInterval,
                                         revision: UInt64, stateFingerprint: UInt32) throws -> Message {
            guard messageID != 0 else { throw HeartbeatError.invalidMessageID }
            guard now.isFinite else { throw HeartbeatError.invalidTime }
            guard nextSequence < .max else { throw HeartbeatError.sequenceExhausted }
            pruneIssued(at: now)
            let heartbeat = Heartbeat(attachmentID: localAttachmentID, sequence: nextSequence,
                                      echoAttachmentID: latestPeerHeartbeat?.attachmentID,
                                      echoSequence: latestPeerHeartbeat?.sequence,
                                      revision: revision, stateFingerprint: stateFingerprint)
            let key = MessageKey(roomID: roomID, senderID: localMemberID, membershipID: localMembershipID,
                                 attachmentID: localAttachmentID, messageID: messageID)
            issuedHeartbeats[nextSequence] = now
            nextSequence += 1
            return Message(direction: localDirection, key: key, kind: .heartbeat,
                           revision: revision, stateFingerprint: stateFingerprint, body: .heartbeat(heartbeat))
        }

        public mutating func receive(_ message: Message, at now: TimeInterval) -> HeartbeatVerdict {
            guard now.isFinite, message.isWellFormed, message.kind == .heartbeat,
                  message.direction == peerDirection,
                  message.key.roomID == roomID,
                  message.key.senderID == peerMemberID,
                  message.key.membershipID == peerMembershipID,
                  case .heartbeat(let heartbeat) = message.body else { return .invalid }
            guard message.key.attachmentID == peerAttachmentID,
                  heartbeat.attachmentID == peerAttachmentID else { return .wrongAttachment }
            if heartbeat.sequence <= highestPeerSequence {
                return heartbeat.sequence == highestPeerSequence ? .duplicate : .stale
            }
            highestPeerSequence = heartbeat.sequence
            latestPeerHeartbeat = heartbeat

            let verdict: HeartbeatVerdict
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
            guard localAttachmentID > self.localAttachmentID,
                  peerAttachmentID >= self.peerAttachmentID else { return false }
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
}
