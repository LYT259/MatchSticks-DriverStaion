import Foundation

public enum MatchRoomMultilinkProtocol {
    public static let version: UInt8 = 2
    public static let maxFrameSize = MatchRoomProtocol.maxFrameSize
    public static let maxPayloadSize = MatchRoomProtocol.maxPayloadSize
    public static let ordinaryEnvelopeSize = 56

    public struct Capabilities: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let multilink = Capabilities(rawValue: 1)
        public static let roomEmergency = Capabilities(rawValue: 2)
        public static let optionalStation = Capabilities(rawValue: 4)
        public static let all: Capabilities = [.multilink, .roomEmergency, .optionalStation]
        public var isKnown: Bool { rawValue & ~Self.all.rawValue == 0 }
    }

    public enum NegotiationError: Error, Hashable, Sendable {
        case unsupportedVersion(UInt8)
        case missingCapabilities
        case unknownCapabilities
        case versionConflict(locked: UInt8, proposed: UInt8)
    }

    public static func negotiate(proposedVersion: UInt8, capabilities: Capabilities,
                                 lockedVersion: UInt8? = nil) -> Result<UInt8, NegotiationError> {
        guard capabilities.isKnown else { return .failure(.unknownCapabilities) }
        guard proposedVersion == MatchRoomProtocol.version || proposedVersion == version else {
            return .failure(.unsupportedVersion(proposedVersion))
        }
        if let lockedVersion, lockedVersion != proposedVersion {
            return .failure(.versionConflict(locked: lockedVersion, proposed: proposedVersion))
        }
        switch proposedVersion {
        case MatchRoomProtocol.version:
            guard capabilities.isEmpty else { return .failure(.unknownCapabilities) }
        case version:
            guard capabilities == .all else { return .failure(.missingCapabilities) }
        default:
            return .failure(.unsupportedVersion(proposedVersion))
        }
        return .success(proposedVersion)
    }

    public struct MembershipID: Hashable, Sendable, CustomStringConvertible {
        public let bytes: [UInt8]
        public init?(bytes: [UInt8]) {
            guard bytes.count == 16, bytes.contains(where: { $0 != 0 }) else { return nil }
            self.bytes = bytes
        }
        public init?(uuidString: String) {
            guard let value = MatchRoomBluetoothUUID(uuidString: uuidString) else { return nil }
            self.init(bytes: value.bytes)
        }
        public static func random(using random: inout MatchRoomRandomSource) -> MembershipID {
            let words = [MatchRoomRandom.nonZero(using: &random), random.next()]
            let bytes = words.flatMap { word in
                (0..<8).map { shift in UInt8(truncatingIfNeeded: word >> ((7 - shift) * 8)) }
            }
            return MembershipID(bytes: bytes)!
        }
        public var uuidString: String { MatchRoomBluetoothUUID(bytes: bytes)!.uuidString }
        public var description: String { uuidString }
    }

    public struct MessageKey: Hashable, Sendable {
        public var roomID: MatchRoomID
        public var senderID: MatchRoomMemberID
        public var membershipID: MembershipID
        public var attachmentID: UInt64
        public var messageID: UInt64
        public init(roomID: MatchRoomID, senderID: MatchRoomMemberID, membershipID: MembershipID,
                    attachmentID: UInt64, messageID: UInt64) {
            self.roomID = roomID
            self.senderID = senderID
            self.membershipID = membershipID
            self.attachmentID = attachmentID
            self.messageID = messageID
        }
    }

    public enum Direction: UInt8, Hashable, Sendable {
        case memberToHost = 0
        case hostToMember = 1
    }

    public enum MessageKind: UInt8, Hashable, Sendable, CaseIterable {
        case join = 1
        case rejoin = 2
        case joinAccept = 3
        case rejected = 4
        case heartbeat = 5
        case safetyState = 6
        case station = 7
        case ready = 8
        case countdown = 9
        case matchStart = 10
        case phase = 11
        case abort = 12
        case snapshot = 13
        case log = 14
        case diagnostic = 15

        public var isCritical: Bool { self != .log && self != .diagnostic }
    }

    public struct StationAssignment: Hashable, Sendable {
        public var memberID: MatchRoomMemberID
        public var station: AllianceStation?
        public init(memberID: MatchRoomMemberID, station: AllianceStation?) {
            self.memberID = memberID
            self.station = station
        }
    }

    public enum Phase: UInt8, Hashable, Sendable, CaseIterable {
        case countdown = 0
        case auto = 1
        case transition = 2
        case teleop = 3
        case finished = 4
    }

    public struct State: Hashable, Sendable {
        public var revision: UInt64
        public var fingerprint: UInt32
        public var matchID: MatchRoomMatchID?
        public var assignments: [StationAssignment]
        public var readyMembers: [MatchRoomMemberID]
        public var participants: [MatchRoomMemberID]
        public var phase: Phase?

        public init(revision: UInt64 = 0, fingerprint: UInt32 = 0, matchID: MatchRoomMatchID? = nil,
                    assignments: [StationAssignment] = [], readyMembers: [MatchRoomMemberID] = [],
                    participants: [MatchRoomMemberID] = [], phase: Phase? = nil) {
            self.revision = revision
            self.fingerprint = fingerprint
            self.matchID = matchID
            self.assignments = assignments
            self.readyMembers = readyMembers
            self.participants = participants
            self.phase = phase
        }

        public static func initial(memberIDs: [MatchRoomMemberID], revision: UInt64 = 0) -> State? {
            let sorted = memberIDs.sorted()
            guard (1...MatchRoomProtocol.maxMembers).contains(sorted.count), sorted.first == .host,
                  Set(sorted).count == sorted.count else { return nil }
            return State(revision: revision,
                         assignments: sorted.map { StationAssignment(memberID: $0, station: nil) }).sealed()
        }

        private var hasValidStructure: Bool {
            guard (1...MatchRoomProtocol.maxMembers).contains(assignments.count), assignments.first?.memberID == .host,
                  msrmV2StrictlySorted(assignments.map(\.memberID)) else { return false }
            let stations = assignments.compactMap(\.station)
            guard Set(stations).count == stations.count else { return false }
            guard msrmV2StrictlySorted(readyMembers), msrmV2StrictlySorted(participants) else { return false }
            let assigned = Set(assignments.filter { $0.station != nil }.map(\.memberID))
            guard readyMembers.allSatisfy(assigned.contains), participants.allSatisfy(assigned.contains) else { return false }
            guard readyMembers.isEmpty || phase == nil else { return false }
            switch (matchID, phase) {
            case (nil, nil):
                return participants.isEmpty
            case (let id?, _?):
                return id.rawValue != 0 && participants.contains(.host)
            default:
                return false
            }
        }

        public var isValid: Bool {
            hasValidStructure && calculatedFingerprint().map { $0 == fingerprint } == true
        }

        public func canonicalEncoding() -> Data? {
            guard assignments.count <= MatchRoomProtocol.maxMembers,
                  readyMembers.count <= MatchRoomProtocol.maxMembers,
                  participants.count <= MatchRoomProtocol.maxMembers else { return nil }
            var writer = ByteWriter()
            writer.msrmV2StateContent(self)
            return writer.data
        }

        public func calculatedFingerprint() -> UInt32? {
            canonicalEncoding().map { CRC32C.checksum($0) }
        }

        public func sealed() -> State? {
            guard let fingerprint = calculatedFingerprint() else { return nil }
            var copy = self
            copy.fingerprint = fingerprint
            return copy
        }

        public func assigning(_ memberID: MatchRoomMemberID, to station: AllianceStation?) -> State? {
            guard phase == nil, matchID == nil, participants.isEmpty, revision < .max,
                  let index = assignments.firstIndex(where: { $0.memberID == memberID }) else { return nil }
            if let station, assignments.contains(where: { $0.memberID != memberID && $0.station == station }) {
                return nil
            }
            if assignments[index].station == station { return self }
            var copy = self
            copy.assignments[index].station = station
            copy.readyMembers.removeAll { $0 == memberID }
            copy.revision += 1
            return copy.sealed()
        }

        public func settingReady(_ ready: Bool, for memberID: MatchRoomMemberID) -> State? {
            guard phase == nil, matchID == nil, revision < .max,
                  let assignment = assignments.first(where: { $0.memberID == memberID }) else { return nil }
            if ready, assignment.station == nil { return nil }
            var copy = self
            if ready {
                if copy.readyMembers.contains(memberID) { return self }
                copy.readyMembers.append(memberID)
                copy.readyMembers.sort()
            } else {
                guard copy.readyMembers.contains(memberID) else { return self }
                copy.readyMembers.removeAll { $0 == memberID }
            }
            copy.revision += 1
            return copy.sealed()
        }
    }

    public struct Heartbeat: Hashable, Sendable {
        public var attachmentID: UInt64
        public var sequence: UInt64
        public var echoAttachmentID: UInt64?
        public var echoSequence: UInt64?
        public var revision: UInt64
        public var stateFingerprint: UInt32
        public init(attachmentID: UInt64, sequence: UInt64, echoAttachmentID: UInt64?, echoSequence: UInt64?,
                    revision: UInt64, stateFingerprint: UInt32) {
            self.attachmentID = attachmentID
            self.sequence = sequence
            self.echoAttachmentID = echoAttachmentID
            self.echoSequence = echoSequence
            self.revision = revision
            self.stateFingerprint = stateFingerprint
        }
        public var isWellFormed: Bool {
            guard attachmentID != 0, sequence != 0 else { return false }
            switch (echoAttachmentID, echoSequence) {
            case (nil, nil): return true
            case (let attachment?, let sequence?): return attachment != 0 && sequence != 0
            default: return false
            }
        }
    }

    public struct Incident: Hashable, Sendable {
        public var roomID: MatchRoomID
        public var originMemberID: MatchRoomMemberID
        public var originMembershipID: MembershipID
        public var incidentSequence: UInt64
        public init(roomID: MatchRoomID, originMemberID: MatchRoomMemberID,
                    originMembershipID: MembershipID, incidentSequence: UInt64) {
            self.roomID = roomID
            self.originMemberID = originMemberID
            self.originMembershipID = originMembershipID
            self.incidentSequence = incidentSequence
        }
        public var isWellFormed: Bool {
            roomID.rawValue != 0 && originMemberID.rawValue != 0 && incidentSequence != 0
        }
    }

    public struct Join: Hashable, Sendable {
        public var roomCode: MatchRoomCode
        public var displayName: String
        public var capabilities: Capabilities
        public var membershipID: MembershipID
        public var attachmentID: UInt64
        public init(roomCode: MatchRoomCode, displayName: String, capabilities: Capabilities,
                    membershipID: MembershipID, attachmentID: UInt64) {
            self.roomCode = roomCode
            self.displayName = displayName
            self.capabilities = capabilities
            self.membershipID = membershipID
            self.attachmentID = attachmentID
        }
        public var isWellFormed: Bool {
            MatchRoomText.isValidName(displayName) && capabilities == .all && attachmentID != 0
        }
    }

    public struct JoinAccept: Hashable, Sendable {
        public var memberID: MatchRoomMemberID
        public var membershipID: MembershipID
        public var attachmentID: UInt64
        public var capabilities: Capabilities
        public var state: State
        public init(memberID: MatchRoomMemberID, membershipID: MembershipID, attachmentID: UInt64,
                    capabilities: Capabilities, state: State) {
            self.memberID = memberID
            self.membershipID = membershipID
            self.attachmentID = attachmentID
            self.capabilities = capabilities
            self.state = state
        }
        public var isWellFormed: Bool {
            memberID.rawValue > MatchRoomMemberID.host.rawValue && attachmentID != 0 && capabilities == .all
                && state.isValid && state.assignments.contains(where: { $0.memberID == memberID })
                && !state.readyMembers.contains(memberID) && !state.participants.contains(memberID)
        }
    }

    public enum RejectReason: UInt8, Hashable, Sendable, CaseIterable {
        case unsupportedVersion = 0
        case missingCapabilities = 1
        case roomNotFound = 2
        case roomFull = 3
        case invalidRequest = 4
        case unknownMembership = 5
        case stationRequired = 6
        case notInLobby = 7
        case forbidden = 8
        case inconsistentState = 9
    }

    public struct Rejection: Hashable, Sendable {
        public var targetMemberID: MatchRoomMemberID
        public var targetMembershipID: MembershipID
        public var targetAttachmentID: UInt64
        public var requestMessageID: UInt64
        public var requestKind: MessageKind
        public var reason: RejectReason
        public init(targetMemberID: MatchRoomMemberID, targetMembershipID: MembershipID,
                    targetAttachmentID: UInt64, requestMessageID: UInt64,
                    requestKind: MessageKind, reason: RejectReason) {
            self.targetMemberID = targetMemberID
            self.targetMembershipID = targetMembershipID
            self.targetAttachmentID = targetAttachmentID
            self.requestMessageID = requestMessageID
            self.requestKind = requestKind
            self.reason = reason
        }
        public var isWellFormed: Bool {
            targetAttachmentID != 0 && requestMessageID != 0
                && (requestKind == .join || targetMemberID.rawValue != 0)
        }
    }

    public enum RobotConnection: UInt8, Hashable, Sendable {
        case connected = 0
        case disconnected = 1
        case unknown = 2
    }

    public enum RobotLinkKind: UInt8, Hashable, Sendable {
        case ethernet = 0
        case wifi = 1
        case unknown = 2
    }

    public enum EmergencyState: UInt8, Hashable, Sendable {
        case latched = 0
        case notLatched = 1
        case unknown = 2
    }

    public struct SafetyReport: Hashable, Sendable {
        public var robotConnection: RobotConnection
        public var robotLinkKind: RobotLinkKind
        public var emergency: EmergencyState
        public init(robotConnection: RobotConnection, robotLinkKind: RobotLinkKind, emergency: EmergencyState) {
            self.robotConnection = robotConnection
            self.robotLinkKind = robotLinkKind
            self.emergency = emergency
        }
    }

    public enum Body: Hashable, Sendable {
        case join(Join)
        case joinAccept(JoinAccept)
        case rejection(Rejection)
        case heartbeat(Heartbeat)
        case state(State)
        case readyRequest(Bool)
        case safetyReport(SafetyReport)
        case data(Data)
    }

    public struct Message: Hashable, Sendable {
        public var direction: Direction
        public var key: MessageKey
        public var kind: MessageKind
        public var revision: UInt64
        public var stateFingerprint: UInt32
        public var body: Body
        public init(direction: Direction, key: MessageKey, kind: MessageKind,
                    revision: UInt64, stateFingerprint: UInt32, body: Body) {
            self.direction = direction
            self.key = key
            self.kind = kind
            self.revision = revision
            self.stateFingerprint = stateFingerprint
            self.body = body
        }

        private func matchesEnvelope(_ state: State) -> Bool {
            state.isValid && state.revision == revision && state.fingerprint == stateFingerprint
        }

        private var isHostEvent: Bool {
            direction == .hostToMember && key.senderID == .host && key.roomID.rawValue != 0
        }

        public var isWellFormed: Bool {
            guard key.attachmentID != 0, key.messageID != 0 else { return false }
            if direction == .hostToMember, key.senderID != .host { return false }
            if kind != .join, direction == .memberToHost, key.senderID.rawValue <= MatchRoomMemberID.host.rawValue {
                return false
            }
            switch kind {
            case .join:
                guard direction == .memberToHost, key.senderID.rawValue == 0, revision == 0, stateFingerprint == 0,
                      case .join(let join) = body else { return false }
                return join.isWellFormed && join.membershipID == key.membershipID && join.attachmentID == key.attachmentID
            case .rejoin:
                guard direction == .memberToHost, key.roomID.rawValue != 0,
                      key.senderID.rawValue > MatchRoomMemberID.host.rawValue,
                      revision == 0, stateFingerprint == 0, case .join(let join) = body else { return false }
                return join.isWellFormed && join.membershipID == key.membershipID && join.attachmentID == key.attachmentID
            case .joinAccept:
                guard isHostEvent, case .joinAccept(let accept) = body else { return false }
                return accept.isWellFormed && matchesEnvelope(accept.state)
            case .rejected:
                guard direction == .hostToMember, key.senderID == .host,
                      case .rejection(let rejection) = body, rejection.isWellFormed else { return false }
                return key.roomID.rawValue != 0
                    || (rejection.reason == .roomNotFound && rejection.requestKind == .join)
            case .heartbeat:
                guard key.roomID.rawValue != 0, key.senderID.rawValue != 0, case .heartbeat(let heartbeat) = body else {
                    return false
                }
                return heartbeat.isWellFormed && heartbeat.attachmentID == key.attachmentID
                    && heartbeat.revision == revision && heartbeat.stateFingerprint == stateFingerprint
            case .safetyState:
                if direction == .memberToHost, key.roomID.rawValue != 0, key.senderID.rawValue != 0,
                   case .safetyReport = body { return true }
                guard isHostEvent, case .state(let state) = body else { return false }
                return matchesEnvelope(state)
            case .ready:
                if direction == .memberToHost, key.roomID.rawValue != 0, key.senderID.rawValue != 0,
                   case .readyRequest = body { return true }
                guard isHostEvent, case .state(let state) = body, state.phase == nil else { return false }
                return matchesEnvelope(state)
            case .station:
                guard isHostEvent, case .state(let state) = body, state.phase == nil else { return false }
                return matchesEnvelope(state)
            case .countdown:
                guard isHostEvent, case .state(let state) = body, state.phase == .countdown else { return false }
                return matchesEnvelope(state)
            case .matchStart:
                guard isHostEvent, case .state(let state) = body, state.phase == .auto else { return false }
                return matchesEnvelope(state)
            case .phase:
                guard isHostEvent, case .state(let state) = body,
                      state.phase == .auto || state.phase == .transition || state.phase == .teleop else { return false }
                return matchesEnvelope(state)
            case .abort:
                guard isHostEvent, case .state(let state) = body, state.phase == .finished else { return false }
                return matchesEnvelope(state)
            case .snapshot:
                guard isHostEvent, case .state(let state) = body else { return false }
                return matchesEnvelope(state)
            case .log, .diagnostic:
                guard key.roomID.rawValue != 0, key.senderID.rawValue != 0, case .data = body else { return false }
                return true
            }
        }
    }

    public enum Frame: Hashable, Sendable {
        case ordinary(Message)
        case emergency(Incident)
    }

    public enum SequenceError: Error, Hashable, Sendable {
        case exhausted
    }

    public struct Attachment: Hashable, Sendable {
        public let membershipID: MembershipID
        public private(set) var attachmentID: UInt64
        public private(set) var nextMessageID: UInt64
        public init?(membershipID: MembershipID, attachmentID: UInt64 = 1, firstMessageID: UInt64 = 1) {
            guard attachmentID != 0, firstMessageID != 0 else { return nil }
            self.membershipID = membershipID
            self.attachmentID = attachmentID
            self.nextMessageID = firstMessageID
        }
        public mutating func makeMessageKey(roomID: MatchRoomID, senderID: MatchRoomMemberID) throws -> MessageKey {
            guard nextMessageID < .max else { throw SequenceError.exhausted }
            let key = MessageKey(roomID: roomID, senderID: senderID, membershipID: membershipID,
                                 attachmentID: attachmentID, messageID: nextMessageID)
            nextMessageID += 1
            return key
        }
        public mutating func reattach() throws {
            guard attachmentID < .max else { throw SequenceError.exhausted }
            attachmentID += 1
            nextMessageID = 1
        }
    }

    public enum HeartbeatError: Error, Hashable, Sendable {
        case invalidTime
        case invalidMessageID
        case sequenceExhausted
    }

    public enum HeartbeatVerdict: Hashable, Sendable {
        case fresh
        case missingProof
        case unknownProof
        case expiredProof
        case futureProof
        case duplicate
        case stale
        case wrongAttachment
        case invalid
    }
}

private func msrmV2StrictlySorted(_ values: [MatchRoomMemberID]) -> Bool {
    zip(values, values.dropFirst()).allSatisfy { $0 < $1 }
}

extension ByteWriter {
    mutating func msrmV2U64(_ value: UInt64) {
        u32be(UInt32(truncatingIfNeeded: value >> 32))
        u32be(UInt32(truncatingIfNeeded: value))
    }

    mutating func msrmV2StateContent(_ state: MatchRoomMultilinkProtocol.State) {
        u32be(state.matchID?.rawValue ?? 0)
        u8(UInt8(state.assignments.count))
        for assignment in state.assignments {
            u32be(assignment.memberID.rawValue)
            u8(assignment.station?.rawValue ?? 0xFF)
        }
        u8(UInt8(state.readyMembers.count))
        for member in state.readyMembers { u32be(member.rawValue) }
        u8(UInt8(state.participants.count))
        for member in state.participants { u32be(member.rawValue) }
        u8(state.phase?.rawValue ?? 0xFF)
    }
}
