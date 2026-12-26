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
}

enum MatchRoomMultilinkPayload: Hashable, Sendable {
    case none
    case heartbeat(MatchRoomMultilinkHeartbeat)
    case incident(MatchRoomMultilinkIncident)
    case state(MatchRoomMultilinkStatePayload)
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
    var localAbortReason: String?
    var emergencyLatched = false
    var emergencyApplyCount = 0
    var robot = MatchRoomMultilinkRobotReport()
    var roomLinks: [MatchRoomMultilinkLinkStatus] = []
    var presenceByPeer: [MatchRoomMemberID: MatchRoomMultilinkPresence] = [:]
    var lastFreshPeerAt: [MatchRoomMemberID: TimeInterval] = [:]
    var lastPacketAt: [MatchRoomMultilinkLinkKind: TimeInterval] = [:]

    private var nextMessageValue: UInt64 = 1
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

    func makeMessage(_ kind: MatchRoomMultilinkMessageKind) -> MatchRoomMultilinkMessage {
        let key = MatchRoomMultilinkMessageKey(roomID: roomID, senderID: memberID,
                                               membershipID: membershipID, attachmentID: attachmentID,
                                               messageID: nextMessageValue)
        nextMessageValue &+= 1
        return MatchRoomMultilinkMessage(key: key, kind: kind, revision: revision,
                                         stateFingerprint: stateFingerprint, matchID: participatingMatchID)
    }

    func receiveOnJoin(_ message: MatchRoomMultilinkMessage, at now: TimeInterval) -> Bool {
        guard stage == .joining, message.kind == .joinAccept, message.key.roomID == roomID,
              message.key.senderID == .host else { return false }
        stage = .inRoom
        lastFreshPeerAt[.host] = now
        presenceByPeer[.host] = .online
        return true
    }

    func notePacket(_ message: MatchRoomMultilinkMessage, on link: MatchRoomMultilinkLinkKind, at now: TimeInterval) {
        lastPacketAt[link] = now
        if stage == .joining {
            _ = receiveOnJoin(message, at: now)
        }
    }

    func beginAttachment() {
        attachmentID &+= 1
        nextMessageValue = 1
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
