import Foundation
import DSCore

private func multilinkTransportV1Frame() -> Data {
    try! MatchRoomFrame.encode(.command(.heartbeat(roomID: MatchRoomID(rawValue: 7),
                                                  memberID: MatchRoomMemberID(rawValue: 2))))
}

private func multilinkTransportV2JoinFrame() -> Data {
    let membership = MatchRoomMultilinkProtocol.MembershipID(uuidString: "20000000-0000-4000-8000-000000000002")!
    let join = MatchRoomMultilinkProtocol.Join(roomCode: MatchRoomCode("000123")!, displayName: "Member",
                                               capabilities: .all, membershipID: membership, attachmentID: 1)
    let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0),
                                                    senderID: MatchRoomMemberID(rawValue: 0),
                                                    membershipID: membership, attachmentID: 1, messageID: 1)
    return try! MatchRoomMultilinkCodec.encode(.ordinary(.init(direction: .memberToHost, key: key,
                                                               kind: .join, revision: 0, stateFingerprint: 0,
                                                               body: .join(join))))
}

func matchRoomMultilinkEntryDispatchTests() {
    let v1 = multilinkTransportV1Frame()
    let v2 = multilinkTransportV2JoinFrame()
    var undecided = MatchRoomEntryFrameStream()
    check(undecided.feed([UInt8](v1.prefix(4))).isEmpty && undecided.lockedVersion == nil,
          "P3 entry waits for a complete version byte before dispatching")
    let v1Steps = undecided.feed([UInt8](v1.dropFirst(4)))
    check(v1Steps.count == 1 && undecided.lockedVersion == .v1, "P3 entry locks the first complete header to v1")
    if case .frame(let bytes, let version)? = v1Steps.first {
        check(bytes == v1 && version == .v1, "P3 v1 dispatch preserves every original frame byte")
        guard case .success = MatchRoomFrame.decode(bytes) else {
            check(false, "P3 v1 dispatch preserves compatibility with the existing decoder")
            return
        }
    } else {
        check(false, "P3 v1 dispatch emits a complete frame")
    }
    let afterLock = undecided.feed([UInt8](v2))
    check(afterLock.count == 1 && undecided.lockedVersion == .v1, "P3 a locked stream cannot change protocol version")
    if case .violated(.unsupportedVersion(2))? = afterLock.first {
        check(true, "P3 v2 on a v1 stream is an explicit version violation")
    } else {
        check(false, "P3 v2 on a v1 stream never falls back to v1 decoding")
    }
    check(undecided.feed([UInt8](v1)).isEmpty, "P3 a violating stream remains poisoned")

    var v2Stream = MatchRoomEntryFrameStream()
    var steps: [MatchRoomEntryFrameStream.Step] = []
    for byte in v2 { steps += v2Stream.feed([byte]) }
    check(steps.count == 1 && v2Stream.lockedVersion == .v2, "P3 fragmented v2 input still selects v2 exactly once")
    if case .frame(let bytes, let version)? = steps.first {
        guard case .success(.ordinary(let message))? = version == .v2 ? MatchRoomMultilinkCodec.decode(bytes) : nil else {
            check(false, "P3 v2 dispatch emits decodable MSRM v2")
            return
        }
        check(message.kind == .join, "P3 first handshake reaches the v2 boundary before peer registration")
    } else {
        check(false, "P3 v2 dispatch emits a complete frame")
    }

    var restricted = MatchRoomEntryFrameStream(lockedTo: .v2)
    let wrongVersion = restricted.feed([UInt8](v1))
    check(wrongVersion.count == 1 && restricted.lockedVersion == .v2,
          "P3 an explicitly v2 room rejects legacy traffic without changing rooms")
    if case .violated(.unsupportedVersion(1))? = wrongVersion.first {
        check(true, "P3 explicit v2 room reports v1 as unsupported")
    } else {
        check(false, "P3 explicit v2 room rejects v1")
    }

    var legacy = MatchRoomFrameStream()
    let legacySteps = legacy.feed([UInt8](v2))
    check(legacySteps.count == 1, "P3 original v1 stream retains its strict decoder boundary")
    if case .violated(.unsupportedVersion(2))? = legacySteps.first {
        check(true, "P3 original v1 stream still rejects v2")
    } else {
        check(false, "P3 original v1 stream does not silently accept v2")
    }
}
