import Foundation
import DSCore

enum MatchRoomMultilinkLinkKind: String, CaseIterable, Hashable, Sendable {
    case ethernet
    case wifi
    case bluetooth

    var priority: Int {
        switch self {
        case .ethernet: return 0
        case .wifi: return 1
        case .bluetooth: return 2
        }
    }
}

enum MatchRoomMultilinkMessageKind: String, CaseIterable, Hashable, Sendable {
    case joinAccept
    case heartbeat
    case safetyState
    case station
    case ready
    case countdown
    case matchStart
    case phase
    case abort
    case emergency
    case log
    case diagnostic

    var isCritical: Bool {
        switch self {
        case .log, .diagnostic: return false
        default: return true
        }
    }
}

enum MatchRoomMultilinkStage: String, Hashable, Sendable {
    case outside
    case joining
    case inRoom
    case waitingReconnect
}

enum MatchRoomMultilinkPresence: String, Hashable, Sendable {
    case online
    case offline
    case unknown
}

enum MatchRoomMultilinkConnection: String, Hashable, Sendable {
    case connected
    case disconnected
    case unknown
}

enum MatchRoomMultilinkRobotLinkKind: String, Hashable, Sendable {
    case ethernet
    case wifi
    case unknown
}

struct MatchRoomMultilinkOS: Hashable, Sendable {
    var family: String
    var version: String
    var distribution: String?
}

struct MatchRoomMultilinkDevice: Hashable, Sendable {
    var deviceID: String
    var displayName: String
    var os: MatchRoomMultilinkOS
}

struct MatchRoomMultilinkRobotReport: Hashable, Sendable {
    var connection: MatchRoomMultilinkConnection = .unknown
    var linkKind: MatchRoomMultilinkRobotLinkKind = .unknown
    var evidence: String = "unavailable"
}

struct MatchRoomMultilinkLinkStatus: Hashable, Sendable {
    var peer: MatchRoomMemberID
    var kind: MatchRoomMultilinkLinkKind
    var available: Bool
}

struct MatchRoomMultilinkTimings: Hashable, Sendable {
    var heartbeatInterval: TimeInterval = 1
    var proofLifetime: TimeInterval = 2
    var peerTimeout: TimeInterval = 5

    var isValid: Bool {
        heartbeatInterval > 0 && proofLifetime > heartbeatInterval && peerTimeout > proofLifetime
    }
}

struct MatchRoomMultilinkHeartbeat: Hashable, Sendable {
    var attachmentID: UInt64
    var sequence: UInt64
    var echoAttachmentID: UInt64?
    var echoSequence: UInt64?
    var revision: UInt64
    var stateFingerprint: String
}

struct MatchRoomMultilinkIncident: Hashable, Sendable {
    var roomID: MatchRoomID
    var originMemberID: MatchRoomMemberID
    var originMembershipID: String
    var incidentSequence: UInt64
}

struct MatchRoomMultilinkStationAssignment: Hashable, Sendable {
    var memberID: MatchRoomMemberID
    var station: AllianceStation?
}

struct MatchRoomMultilinkStatePayload: Hashable, Sendable {
    var revision: UInt64
    var fingerprint: String
    var matchID: MatchRoomMatchID?
    var assignments: [MatchRoomMultilinkStationAssignment]
    var readyMembers: [MatchRoomMemberID]
    var participants: [MatchRoomMemberID] = []
    var phase: String? = nil
}

enum MatchRoomMultilinkPayload: Hashable, Sendable {
    case none
    case heartbeat(MatchRoomMultilinkHeartbeat)
    case incident(MatchRoomMultilinkIncident)
    case state(MatchRoomMultilinkStatePayload)
    case readyRequest(Bool)
}

struct MatchRoomMultilinkMessageKey: Hashable, Sendable {
    var roomID: MatchRoomID
    var senderID: MatchRoomMemberID
    var membershipID: String
    var attachmentID: UInt64
    var messageID: UInt64
}

struct MatchRoomMultilinkMessage: Hashable, Sendable {
    var key: MatchRoomMultilinkMessageKey
    var kind: MatchRoomMultilinkMessageKind
    var revision: UInt64
    var stateFingerprint: String
    var matchID: MatchRoomMatchID?
    var payload: MatchRoomMultilinkPayload = .none
}

final class MatchRoomMultilinkNode {
    let roomID: MatchRoomID
    let memberID: MatchRoomMemberID
    let membershipID: String
    let device: MatchRoomMultilinkDevice
    let timings: MatchRoomMultilinkTimings

    private(set) var stage: MatchRoomMultilinkStage
    var station: AllianceStation?
    var isReady = false
    var revision: UInt64 = 0
    var stateFingerprint = "0:lobby"
    var participatingMatchID: MatchRoomMatchID?
    var currentPhase: String?
    var currentParticipants: Set<MatchRoomMemberID> = []
    var localAbortReason: String?
    var emergencyLatched = false
    var emergencyApplyCount = 0
    var robot = MatchRoomMultilinkRobotReport()
    var roomLinks: [MatchRoomMultilinkLinkStatus] = []
    var presenceByPeer: [MatchRoomMemberID: MatchRoomMultilinkPresence] = [:]
    var lastFreshPeerAt: [MatchRoomMemberID: TimeInterval] = [:]
    var lastPacketAt: [MatchRoomMultilinkLinkKind: TimeInterval] = [:]
    var membershipByPeer: [MatchRoomMemberID: String] = [:]
    var attachmentByPeer: [MatchRoomMemberID: UInt64] = [:]
    private(set) var acceptedMessageCount = 0
    private(set) var duplicateMessageCount = 0
    private(set) var staleMessageCount = 0
    private(set) var rejectedMessageCount = 0
    private(set) var stateApplicationCount = 0
    private(set) var freshHeartbeatCount = 0
    private(set) var receivedIncident: MatchRoomMultilinkIncident?
    private(set) var receivedIncidentIsNew = false
    private(set) var incidentHistory: [MatchRoomMultilinkIncident] = []

    private var nextIncidentValue: UInt64 = 1
    private var seenIncidents: Set<MatchRoomMultilinkIncident> = []
    private var nextMessageValue: UInt64 = 1
    private var nextHeartbeatValue: UInt64 = 1
    private var issuedHeartbeats: [UInt64: TimeInterval] = [:]
    private var heartbeatHighWaterByPeer: [MatchRoomMemberID: (attachment: UInt64, sequence: UInt64)] = [:]
    private var latestHeartbeatByPeer: [MatchRoomMemberID: MatchRoomMultilinkHeartbeat] = [:]
    private var seenMessages: [MatchRoomMultilinkMessageKey: MatchRoomMultilinkMessage] = [:]
    private var seenMessageOrder: [MatchRoomMultilinkMessageKey] = []
    private(set) var attachmentID: UInt64 = 1

    init(roomID: MatchRoomID, memberID: MatchRoomMemberID, membershipID: String,
         device: MatchRoomMultilinkDevice, stage: MatchRoomMultilinkStage,
         timings: MatchRoomMultilinkTimings = MatchRoomMultilinkTimings()) {
        precondition(timings.isValid)
        self.roomID = roomID
        self.memberID = memberID
        self.membershipID = membershipID
        self.device = device
        self.stage = stage
        self.timings = timings
    }

    var isHost: Bool { memberID == .host }

    func makeMessage(_ kind: MatchRoomMultilinkMessageKind, peer: MatchRoomMemberID? = nil,
                     at now: TimeInterval? = nil) -> MatchRoomMultilinkMessage {
        let key = MatchRoomMultilinkMessageKey(roomID: roomID, senderID: memberID,
                                               membershipID: membershipID, attachmentID: attachmentID,
                                               messageID: nextMessageValue)
        nextMessageValue &+= 1
        var message = MatchRoomMultilinkMessage(key: key, kind: kind, revision: revision,
                                                stateFingerprint: stateFingerprint, matchID: participatingMatchID)
        if kind == .heartbeat, let peer, let now {
            let sequence = nextHeartbeatValue
            nextHeartbeatValue &+= 1
            issuedHeartbeats[sequence] = now
            issuedHeartbeats = issuedHeartbeats.filter { now - $0.value <= timings.peerTimeout }
            let latest = latestHeartbeatByPeer[peer]
            let heartbeat = MatchRoomMultilinkHeartbeat(attachmentID: attachmentID, sequence: sequence,
                                                        echoAttachmentID: latest?.attachmentID,
                                                        echoSequence: latest?.sequence,
                                                        revision: revision, stateFingerprint: stateFingerprint)
            message.payload = .heartbeat(heartbeat)
        }
        return message
    }

    func receiveOnJoin(_ message: MatchRoomMultilinkMessage, at now: TimeInterval) -> Bool {
        guard stage == .joining, message.kind == .joinAccept, message.key.roomID == roomID,
              message.key.senderID == .host else { return false }
        stage = .inRoom
        membershipByPeer[.host] = message.key.membershipID
        attachmentByPeer[.host] = message.key.attachmentID
        lastFreshPeerAt[.host] = now
        presenceByPeer[.host] = .online
        remember(message)
        acceptedMessageCount += 1
        return true
    }

    func receive(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID,
                 on link: MatchRoomMultilinkLinkKind, at now: TimeInterval) {
        receivedIncident = nil
        receivedIncidentIsNew = false
        lastPacketAt[link] = now
        guard message.key.senderID == sender else { reject(message); return }
        if stage == .joining {
            if !receiveOnJoin(message, at: now) { reject(message) }
            return
        }
        guard stage == .inRoom, validSource(message, from: sender) else { reject(message); return }
        if message.kind == .emergency {
            receiveEmergency(message, from: sender)
            return
        }
        if message.kind == .heartbeat {
            receiveHeartbeat(message, from: sender, at: now)
            return
        }
        receiveOrdinary(message, at: now)
    }

    func makeIncident() -> MatchRoomMultilinkIncident {
        let incident = MatchRoomMultilinkIncident(roomID: roomID, originMemberID: memberID,
                                                  originMembershipID: membershipID,
                                                  incidentSequence: nextIncidentValue)
        nextIncidentValue &+= 1
        return incident
    }

    @discardableResult
    func applyEmergency(_ incident: MatchRoomMultilinkIncident) -> Bool {
        guard seenIncidents.insert(incident).inserted else { return false }
        incidentHistory.append(incident)
        emergencyLatched = true
        emergencyApplyCount += 1
        loseSafety("roomEmergency")
        return true
    }

    private func receiveEmergency(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID) {
        guard case .incident(let incident) = message.payload, incident.roomID == roomID,
              incident.incidentSequence > 0,
              incident.originMembershipID == membershipByPeer[incident.originMemberID] else {
            reject(message)
            return
        }
        if isHost, sender != incident.originMemberID { reject(message); return }
        receivedIncident = incident
        receivedIncidentIsNew = applyEmergency(incident)
    }

    private func validSource(_ message: MatchRoomMultilinkMessage, from sender: MatchRoomMemberID) -> Bool {
        guard message.key.roomID == roomID, message.key.membershipID == membershipByPeer[sender],
              message.key.attachmentID == attachmentByPeer[sender] else { return false }
        return isHost || sender == .host
    }

    private func receiveHeartbeat(_ message: MatchRoomMultilinkMessage,
                                  from sender: MatchRoomMemberID, at now: TimeInterval) {
        guard case .heartbeat(let heartbeat) = message.payload,
              heartbeat.attachmentID == message.key.attachmentID,
              heartbeat.revision == message.revision,
              heartbeat.stateFingerprint == message.stateFingerprint else { reject(message); return }
        if let highWater = heartbeatHighWaterByPeer[sender],
           highWater.attachment == heartbeat.attachmentID, heartbeat.sequence <= highWater.sequence {
            if heartbeat.sequence == highWater.sequence { duplicateMessageCount += 1 } else { staleMessageCount += 1 }
            return
        }
        heartbeatHighWaterByPeer[sender] = (heartbeat.attachmentID, heartbeat.sequence)
        latestHeartbeatByPeer[sender] = heartbeat
        guard heartbeat.echoAttachmentID == attachmentID, let echoSequence = heartbeat.echoSequence,
              let issuedAt = issuedHeartbeats[echoSequence], now >= issuedAt,
              now - issuedAt <= timings.proofLifetime else { return }
        lastFreshPeerAt[sender] = now
        presenceByPeer[sender] = .online
        freshHeartbeatCount += 1
        if participatingMatchID != nil,
           heartbeat.revision != revision || heartbeat.stateFingerprint != stateFingerprint {
            enterReconnect("inconsistentState")
        }
    }

    private func receiveOrdinary(_ message: MatchRoomMultilinkMessage, at now: TimeInterval) {
        if let previous = seenMessages[message.key] {
            if previous == message { duplicateMessageCount += 1 } else { enterReconnect("inconsistentState") }
            return
        }
        remember(message)
        if case .state(let state) = message.payload {
            guard state.revision == message.revision, state.fingerprint == message.stateFingerprint else {
                enterReconnect("inconsistentState")
                return
            }
            if message.revision < revision { staleMessageCount += 1; return }
            if message.revision == revision && stateApplicationCount > 0
                && message.stateFingerprint != stateFingerprint {
                enterReconnect("inconsistentState")
                return
            }
            if message.revision > revision || stateApplicationCount == 0 {
                revision = message.revision
                stateFingerprint = message.stateFingerprint
                participatingMatchID = localAbortReason == nil && state.participants.contains(memberID)
                    ? message.matchID : nil
                currentParticipants = Set(state.participants)
                currentPhase = state.phase
                if let assignment = state.assignments.first(where: { $0.memberID == memberID }) {
                    station = assignment.station
                }
                isReady = state.readyMembers.contains(memberID)
                stateApplicationCount += 1
            }
        }
        if message.kind == .matchStart, participatingMatchID == message.matchID {
            currentPhase = "auto"
        }
        if message.kind == .abort { loseSafety("abortedByHost") }
        acceptedMessageCount += 1
        _ = now
    }

    private func remember(_ message: MatchRoomMultilinkMessage) {
        seenMessages[message.key] = message
        seenMessageOrder.append(message.key)
        if seenMessageOrder.count > 128, let oldest = seenMessageOrder.first {
            seenMessageOrder.removeFirst()
            seenMessages.removeValue(forKey: oldest)
        }
    }

    private func reject(_ message: MatchRoomMultilinkMessage) {
        rejectedMessageCount += 1
        _ = message
    }

    func prepareRejoin() {
        beginAttachment()
        stage = .joining
        isReady = false
        participatingMatchID = nil
    }

    func beginAttachment() {
        attachmentID &+= 1
        nextMessageValue = 1
        nextHeartbeatValue = 1
        issuedHeartbeats.removeAll()
        heartbeatHighWaterByPeer.removeAll()
        latestHeartbeatByPeer.removeAll()
    }

    func loseSafety(_ reason: String) {
        localAbortReason = reason
        participatingMatchID = nil
        isReady = false
    }

    func enterReconnect(_ reason: String) {
        loseSafety(reason)
        if !isHost { stage = .waitingReconnect }
        presenceByPeer[.host] = .unknown
    }
}
