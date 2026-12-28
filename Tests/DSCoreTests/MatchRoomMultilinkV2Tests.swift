import Foundation
import DSCore

private typealias MSRMv2 = MatchRoomMultilinkProtocol

private let msrmV2Room = MatchRoomID(rawValue: 0x0123_4567_89AB_CDEF)
private let msrmV2Member = MatchRoomMemberID(rawValue: 2)
private let msrmV2Code = MatchRoomCode("004207")!

private func msrmV2Membership(_ index: Int = 2) -> MSRMv2.MembershipID {
    MSRMv2.MembershipID(uuidString: String(format: "10000000-0000-4000-8000-%012x", index))!
}

private func msrmV2Key(sender: MatchRoomMemberID = msrmV2Member,
                       membership: Int = 2,
                       room: MatchRoomID = msrmV2Room,
                       attachment: UInt64 = 1,
                       message: UInt64 = 1) -> MSRMv2.MessageKey {
    MSRMv2.MessageKey(roomID: room, senderID: sender, membershipID: msrmV2Membership(membership),
                      attachmentID: attachment, messageID: message)
}

private func msrmV2InitialState() -> MSRMv2.State {
    MSRMv2.State.initial(memberIDs: [.host, msrmV2Member])!
}

private func msrmV2ReadyState() -> MSRMv2.State {
    var state = msrmV2InitialState()
    state = state.assigning(.host, to: .red1)!
    state = state.assigning(msrmV2Member, to: .blue1)!
    state = state.settingReady(true, for: .host)!
    return state.settingReady(true, for: msrmV2Member)!
}

private func msrmV2MatchState(phase: MSRMv2.Phase = .auto) -> MSRMv2.State {
    let ready = msrmV2ReadyState()
    return MSRMv2.State(revision: ready.revision + 1, matchID: MatchRoomMatchID(rawValue: 4),
                        assignments: ready.assignments, participants: [.host, msrmV2Member], phase: phase).sealed()!
}

private func msrmV2Message(kind: MSRMv2.MessageKind,
                           direction: MSRMv2.Direction = .memberToHost,
                           key: MSRMv2.MessageKey = msrmV2Key(),
                           revision: UInt64 = 0,
                           fingerprint: UInt32 = 0,
                           body: MSRMv2.Body) -> MSRMv2.Message {
    MSRMv2.Message(direction: direction, key: key, kind: kind, revision: revision,
                   stateFingerprint: fingerprint, body: body)
}

private func msrmV2StateMessage(_ kind: MSRMv2.MessageKind,
                                state: MSRMv2.State) -> MSRMv2.Message {
    msrmV2Message(kind: kind, direction: .hostToMember, key: msrmV2Key(sender: .host, membership: 1),
                  revision: state.revision, fingerprint: state.fingerprint, body: .state(state))
}

private func msrmV2Join() -> MSRMv2.Join {
    MSRMv2.Join(roomCode: msrmV2Code, displayName: "DS A", capabilities: .all,
                membershipID: msrmV2Membership(), attachmentID: 1)
}

private func msrmV2Heartbeat(attachment: UInt64 = 1,
                             sequence: UInt64 = 1,
                             echoAttachment: UInt64? = nil,
                             echoSequence: UInt64? = nil) -> MSRMv2.Heartbeat {
    MSRMv2.Heartbeat(attachmentID: attachment, sequence: sequence,
                     echoAttachmentID: echoAttachment, echoSequence: echoSequence,
                     revision: 9, stateFingerprint: 0xA1B2_C3D4)
}

private func msrmV2HeartbeatMessage(direction: MSRMv2.Direction = .memberToHost,
                                    sender: MatchRoomMemberID = msrmV2Member,
                                    membership: Int = 2,
                                    room: MatchRoomID = msrmV2Room,
                                    attachment: UInt64 = 1,
                                    messageID: UInt64 = 100,
                                    heartbeat: MSRMv2.Heartbeat) -> MSRMv2.Message {
    msrmV2Message(kind: .heartbeat, direction: direction,
                  key: msrmV2Key(sender: sender, membership: membership, room: room,
                                 attachment: attachment, message: messageID),
                  revision: heartbeat.revision, fingerprint: heartbeat.stateFingerprint,
                  body: .heartbeat(heartbeat))
}

private func msrmV2PeerHeartbeat(_ heartbeat: MSRMv2.Heartbeat,
                                 direction: MSRMv2.Direction = .hostToMember,
                                 sender: MatchRoomMemberID = .host,
                                 membership: Int = 1,
                                 room: MatchRoomID = msrmV2Room) -> MSRMv2.Message {
    msrmV2HeartbeatMessage(direction: direction, sender: sender, membership: membership, room: room,
                           attachment: heartbeat.attachmentID, heartbeat: heartbeat)
}

private func msrmV2HeartbeatBody(_ message: MSRMv2.Message?) -> MSRMv2.Heartbeat? {
    guard let message, case .heartbeat(let heartbeat) = message.body else { return nil }
    return heartbeat
}

private func msrmV2Ledger(localAttachment: UInt64 = 1,
                          peerAttachment: UInt64 = 7,
                          proofLifetime: TimeInterval = 2,
                          firstSequence: UInt64 = 1) -> MSRMv2.HeartbeatLedger {
    MSRMv2.HeartbeatLedger(roomID: msrmV2Room,
                           localMemberID: msrmV2Member, localMembershipID: msrmV2Membership(2),
                           peerMemberID: .host, peerMembershipID: msrmV2Membership(1),
                           localAttachmentID: localAttachment, peerAttachmentID: peerAttachment,
                           proofLifetime: proofLifetime, firstSequence: firstSequence)!
}

private func msrmV2Incident() -> MSRMv2.Incident {
    MSRMv2.Incident(roomID: msrmV2Room, originMemberID: msrmV2Member,
                    originMembershipID: msrmV2Membership(), incidentSequence: 1)
}

private func msrmV2ReferenceCRC(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1
        }
    }
    return crc ^ 0xFFFF_FFFF
}

private func msrmV2AppendCRC(_ data: Data) -> Data {
    let crc = msrmV2ReferenceCRC(data)
    return data + Data([UInt8(truncatingIfNeeded: crc >> 24), UInt8(truncatingIfNeeded: crc >> 16),
                        UInt8(truncatingIfNeeded: crc >> 8), UInt8(truncatingIfNeeded: crc)])
}

private func msrmV2RawFrame(channel: UInt8, type: UInt8, payload: [UInt8],
                            flags: UInt8 = 0, version: UInt8 = 2) -> Data {
    let data = Data([0x4D, 0x53, 0x52, 0x4D, version, channel, type, flags,
                     UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload)
    return msrmV2AppendCRC(data)
}

private func msrmV2RawDiscovery(kind: UInt8, payload: [UInt8], version: UInt8 = 2) -> Data {
    let data = Data([0x4D, 0x53, 0x52, 0x44, version, kind,
                     UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload)
    return msrmV2AppendCRC(data)
}

private func msrmV2Resign(_ data: Data) -> Data {
    msrmV2AppendCRC(data.prefix(data.count - 4))
}

private func msrmV2Patch(_ frame: Data, _ body: (inout [UInt8]) -> Void) -> Data {
    var bytes = [UInt8](frame)
    body(&bytes)
    return msrmV2Resign(Data(bytes))
}

private func msrmV2Hex(_ text: String) -> Data {
    var result = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        result.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return result
}

private func msrmV2ExpectDecodeFailure(_ data: Data, _ label: String) {
    if case .success(let frame) = MatchRoomMultilinkCodec.decode(data) {
        check(false, "\(label): unexpectedly decoded \(frame)")
    } else {
        check(true, label)
    }
}

private func msrmV2RoundTrip(_ frame: MSRMv2.Frame, _ label: String) {
    guard let encoded = try? MatchRoomMultilinkCodec.encode(frame) else {
        check(false, "\(label): encodes")
        return
    }
    check(MatchRoomMultilinkCodec.decode(encoded) == .success(frame), "\(label): strict round trip")
    check((try? MatchRoomMultilinkCodec.encode(frame)) == encoded, "\(label): deterministic encoding")
}

func matchRoomMultilinkV2RoundTripTests() {
    let initial = msrmV2InitialState()
    check(initial.assignments.allSatisfy { $0.station == nil } && initial.readyMembers.isEmpty,
          "P1 initial host and member are unassigned and not Ready")
    var assigned = initial.assigning(msrmV2Member, to: .red2)!
    check(assigned.settingReady(true, for: msrmV2Member) != nil,
          "P1 an assigned member may become Ready in the lobby")
    assigned = assigned.settingReady(true, for: msrmV2Member)!
    let moved = assigned.assigning(msrmV2Member, to: .blue1)!
    check(!moved.readyMembers.contains(msrmV2Member), "P1 changing station clears Ready")
    let unassigned = moved.assigning(msrmV2Member, to: nil)!
    check(!unassigned.readyMembers.contains(msrmV2Member) && unassigned.settingReady(true, for: msrmV2Member) == nil,
          "P1 unassigning clears Ready and unassigned members cannot become Ready")
    check(initial.settingReady(true, for: msrmV2Member) == nil,
          "P1 Ready is rejected before any station assignment")

    let join = msrmV2Join()
    let joinKey = msrmV2Key(sender: MatchRoomMemberID(rawValue: 0), room: MatchRoomID(rawValue: 0))
    let accept = MSRMv2.JoinAccept(memberID: msrmV2Member, membershipID: msrmV2Membership(), attachmentID: 1,
                                   capabilities: .all, state: initial)
    let heartbeat = msrmV2Heartbeat()
    let safety = MSRMv2.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched)
    let messages: [MSRMv2.Message] = [
        msrmV2Message(kind: .join, key: joinKey, body: .join(join)),
        msrmV2Message(kind: .rejoin, body: .join(join)),
        msrmV2Message(kind: .joinAccept, direction: .hostToMember, key: msrmV2Key(sender: .host, membership: 1),
                      revision: initial.revision, fingerprint: initial.fingerprint, body: .joinAccept(accept)),
        msrmV2Message(kind: .rejected, direction: .hostToMember, key: msrmV2Key(sender: .host, membership: 1),
                      body: .rejection(MSRMv2.Rejection(targetMemberID: msrmV2Member,
                                                        targetMembershipID: msrmV2Membership(),
                                                        targetAttachmentID: 1, requestMessageID: 1,
                                                        requestKind: .ready, reason: .stationRequired))),
        msrmV2Message(kind: .heartbeat, revision: 9, fingerprint: 0xA1B2_C3D4, body: .heartbeat(heartbeat)),
        msrmV2Message(kind: .heartbeat, direction: .hostToMember, key: msrmV2Key(sender: .host, membership: 1),
                      revision: 9, fingerprint: 0xA1B2_C3D4, body: .heartbeat(heartbeat)),
        msrmV2Message(kind: .safetyState, body: .safetyReport(safety)),
        msrmV2StateMessage(.safetyState, state: initial),
        msrmV2StateMessage(.station, state: initial),
        msrmV2Message(kind: .ready, body: .readyRequest(true)),
        msrmV2StateMessage(.ready, state: msrmV2ReadyState()),
        msrmV2StateMessage(.countdown, state: msrmV2MatchState(phase: .countdown)),
        msrmV2StateMessage(.matchStart, state: msrmV2MatchState()),
        msrmV2StateMessage(.phase, state: msrmV2MatchState(phase: .transition)),
        msrmV2StateMessage(.abort, state: msrmV2MatchState(phase: .finished)),
        msrmV2StateMessage(.snapshot, state: initial),
        msrmV2Message(kind: .log, body: .data(Data([0, 1, 2, 255]))),
        msrmV2Message(kind: .diagnostic, direction: .hostToMember,
                      key: msrmV2Key(sender: .host, membership: 1), body: .data(Data("diagnostic".utf8))),
    ]
    check(Set(messages.map(\.kind)) == Set(MSRMv2.MessageKind.allCases),
          "P1 every declared ordinary message kind has a round-trip fixture")
    for message in messages {
        check(message.isWellFormed, "P1 \(message.kind) fixture is well formed")
        msrmV2RoundTrip(.ordinary(message), "P1 \(message.kind) \(message.direction)")
    }
    msrmV2RoundTrip(.emergency(msrmV2Incident()), "P1 independent emergency incident")

    let prejoinRejection = MSRMv2.Rejection(targetMemberID: MatchRoomMemberID(rawValue: 0),
                                             targetMembershipID: msrmV2Membership(), targetAttachmentID: 1,
                                             requestMessageID: 1, requestKind: .join, reason: .roomNotFound)
    let prejoinMessage = msrmV2Message(kind: .rejected, direction: .hostToMember,
                                       key: msrmV2Key(sender: .host, membership: 1,
                                                      room: MatchRoomID(rawValue: 0)),
                                       body: .rejection(prejoinRejection))
    msrmV2RoundTrip(.ordinary(prejoinMessage), "P1 pre-join roomNotFound rejection")
    let olderRejection = MSRMv2.Rejection(targetMemberID: msrmV2Member,
                                          targetMembershipID: msrmV2Membership(), targetAttachmentID: 1,
                                          requestMessageID: 7, requestKind: .ready, reason: .notInLobby)
    let newerRejection = MSRMv2.Rejection(targetMemberID: msrmV2Member,
                                          targetMembershipID: msrmV2Membership(), targetAttachmentID: 2,
                                          requestMessageID: 7, requestKind: .ready, reason: .notInLobby)
    check(olderRejection != newerRejection
          && olderRejection.targetMembershipID == newerRejection.targetMembershipID,
          "P1 rejection identity distinguishes equal request IDs across attachments")

    let contradictory = [
        msrmV2HeartbeatMessage(direction: .hostToMember, sender: msrmV2Member, membership: 2,
                               heartbeat: msrmV2Heartbeat()),
        msrmV2HeartbeatMessage(direction: .memberToHost, sender: .host, membership: 1,
                               heartbeat: msrmV2Heartbeat()),
        msrmV2Message(kind: .log, direction: .hostToMember, body: .data(Data([1]))),
        msrmV2Message(kind: .ready, direction: .memberToHost,
                      key: msrmV2Key(sender: .host, membership: 1), body: .readyRequest(true)),
    ]
    for message in contradictory {
        check(!message.isWellFormed
              && (try? MatchRoomMultilinkCodec.encode(.ordinary(message))) == nil,
              "P1 direction and sender identity must agree: \(message.kind) \(message.direction)")
        let valid = msrmV2Message(kind: message.kind, direction: message.direction == .hostToMember
                                  ? .memberToHost : .hostToMember,
                                  key: message.key, revision: message.revision,
                                  fingerprint: message.stateFingerprint, body: message.body)
        if let data = try? MatchRoomMultilinkCodec.encode(.ordinary(valid)) {
            msrmV2ExpectDecodeFailure(msrmV2Patch(data) { $0[5] = message.direction.rawValue },
                                      "P1 wire direction contradicts sender for \(message.kind)")
        }
    }

    let base = msrmV2Key()
    let variants = [base,
                    msrmV2Key(room: MatchRoomID(rawValue: 99)),
                    msrmV2Key(sender: MatchRoomMemberID(rawValue: 3)),
                    msrmV2Key(membership: 3), msrmV2Key(attachment: 2), msrmV2Key(message: 2)]
    check(Set(variants).count == variants.count,
          "P1 room, sender, membership, attachment and message all participate in deduplication identity")
    check(!String(describing: MSRMv2.MessageKind.allCases).contains("emergency"),
          "P1 emergency is not an ordinary message kind")

    let largest = msrmV2Message(kind: .log, body: .data(Data(repeating: 0x5A, count: 954)))
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(largest)))?.count == MatchRoomProtocol.maxFrameSize,
          "P1 preserves the 1024-byte frame ceiling")
    let oversized = msrmV2Message(kind: .log, body: .data(Data(repeating: 0x5A, count: 955)))
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(oversized))) == nil,
          "P1 rejects a body that exceeds the shared frame ceiling")
}

func matchRoomMultilinkV2GoldenTests() {
    let v1Heartbeat = msrmV2Hex("4d53524d01000d00000c0123456789abcdef0000000280a87c92")
    let v1Message = MatchRoomMessage.command(.heartbeat(roomID: msrmV2Room, memberID: msrmV2Member))
    check((try? MatchRoomFrame.encode(v1Message)) == v1Heartbeat,
          "P1 cross-version golden: v1 heartbeat bytes remain unchanged")
    check(MatchRoomFrame.decode(v1Heartbeat) == .success(v1Message),
          "P1 cross-version golden: the existing v1 decoder accepts the original bytes")

    let ready = msrmV2Message(kind: .ready, body: .readyRequest(true))
    let readyBytes = msrmV2Hex("4d53524d0200080000390123456789abcdef000000021000000000004000800000000000000200000000000000010000000000000001000000000000000000000000011dd7354f")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(ready))) == readyBytes,
          "P1 cross-version golden: v2 ordinary envelope and Ready body")
    check(MatchRoomMultilinkCodec.decode(readyBytes) == .success(.ordinary(ready)),
          "P1 cross-version golden: v2 ordinary bytes decode to the same full identity")
    if case .failure(.unsupportedVersion(2)) = MatchRoomFrame.decode(readyBytes) {
        check(true, "P1 v1 rejects v2 instead of downgrading")
    } else {
        check(false, "P1 v1 rejects v2 instead of downgrading")
    }
    if case .failure(.unsupportedVersion(1)) = MatchRoomMultilinkCodec.decode(v1Heartbeat) {
        check(true, "P1 v2 rejects v1 instead of downgrading")
    } else {
        check(false, "P1 v2 rejects v1 instead of downgrading")
    }
    check(MatchRoomMultilinkCodec.version(of: v1Heartbeat) == 1
          && MatchRoomMultilinkCodec.version(of: readyBytes) == 2,
          "P1 shared-port dispatch can inspect only magic and version")

    let heartbeat = msrmV2Message(kind: .heartbeat, direction: .hostToMember,
                                  key: msrmV2Key(sender: .host, membership: 1, message: 2),
                                  revision: 9, fingerprint: 0xA1B2_C3D4, body: .heartbeat(msrmV2Heartbeat()))
    let heartbeatBytes = msrmV2Hex("4d53524d0201050000640123456789abcdef0000000110000000000040008000000000000001000000000000000100000000000000020000000000000009a1b2c3d400000000000000010000000000000001000000000000000000000000000000000000000000000009a1b2c3d401aa3d97")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(heartbeat))) == heartbeatBytes,
          "P1 heartbeat golden: independent sequence and empty echo are fixed on the wire")
    check(MatchRoomMultilinkCodec.decode(heartbeatBytes) == .success(.ordinary(heartbeat)),
          "P1 heartbeat golden decodes without treating it as a freshness proof")

    let incidentBytes = msrmV2Hex("4d53524d0202010000240123456789abcdef00000002100000000000400080000000000000020000000000000001c2732ee8")
    check((try? MatchRoomMultilinkCodec.encode(.emergency(msrmV2Incident()))) == incidentBytes,
          "P1 emergency golden: independent event key uses its own channel")
    check(MatchRoomMultilinkCodec.decode(incidentBytes) == .success(.emergency(msrmV2Incident())),
          "P1 emergency golden decodes before any ordinary deduplication semantics")

    let query = MatchRoomMultilinkDiscoveryPacket.query(nonce: 0x0102_0304_0506_0708,
                                                        roomCode: msrmV2Code, capabilities: .all)
    let queryBytes = msrmV2Hex("4d5352440201000f01020304050607083030343230370771d0b786")
    check((try? query.encode()) == queryBytes && MatchRoomMultilinkDiscoveryPacket.decode(queryBytes) == .success(query),
          "P1 discovery v2 golden carries explicit capabilities")
    let response = MatchRoomMultilinkDiscoveryPacket.response(nonce: 0x0102_0304_0506_0708,
                                                              roomCode: msrmV2Code, port: 19_795,
                                                              hostName: "DS", capabilities: .all)
    let responseBytes = msrmV2Hex("4d5352440202001401020304050607083030343230374d53070244538f9a4b63")
    check((try? response.encode()) == responseBytes
          && MatchRoomMultilinkDiscoveryPacket.decode(responseBytes) == .success(response),
          "P1 discovery response v2 golden keeps nonce, code, port and name compatible in meaning")

    let meta = MatchRoomMultilinkBluetoothMeta(topology: .hostCentral, displayName: "DS", capabilities: .all)
    let metaBytes = msrmV2Hex("020f024453")
    check((try? meta.encode()) == metaBytes && MatchRoomMultilinkBluetoothMeta.decode(metaBytes) == .success(meta),
          "P1 RoomMeta v2 golden carries topology and all three capability bits")
    let legacyMeta = MatchRoomBluetoothMeta(topology: .hostCentral, displayName: "DS")
    check((try? legacyMeta.encode()) == msrmV2Hex("0101024453"),
          "P1 RoomMeta v1 bytes remain unchanged")
}

func matchRoomMultilinkV2LifecycleTests() {
    check(MSRMv2.MembershipID(bytes: []) == nil
          && MSRMv2.MembershipID(bytes: [UInt8](repeating: 0, count: 16)) == nil,
          "P1 membership rejects missing and all-zero 128-bit identities")
    check(MSRMv2.MembershipID(uuidString: msrmV2Membership().uuidString) == msrmV2Membership(),
          "P1 membership UUID text round trip is canonical")
    var randomA = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 42))
    var randomB = MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: 42))
    let firstA = MSRMv2.MembershipID.random(using: &randomA)
    let firstB = MSRMv2.MembershipID.random(using: &randomB)
    check(firstA == firstB && MSRMv2.MembershipID.random(using: &randomA) != firstA,
          "P1 seeded membership generation is reproducible and new memberships do not reuse the old value")

    var attachment = MSRMv2.Attachment(membershipID: msrmV2Membership())!
    let first = try? attachment.makeMessageKey(roomID: msrmV2Room, senderID: msrmV2Member)
    let second = try? attachment.makeMessageKey(roomID: msrmV2Room, senderID: msrmV2Member)
    check(first?.attachmentID == 1 && first?.messageID == 1 && second?.messageID == 2,
          "P1 attachment starts with independent monotonically increasing ordinary message IDs")
    let membership = attachment.membershipID
    try? attachment.reattach()
    let reattached = try? attachment.makeMessageKey(roomID: msrmV2Room, senderID: msrmV2Member)
    check(attachment.membershipID == membership && reattached?.attachmentID == 2 && reattached?.messageID == 1,
          "P1 reconnect preserves membership, increments attachment and restarts only the new attachment sequence")
    check(reattached != first, "P1 an old attachment key cannot collide with the reattached key")
    check(MSRMv2.Attachment(membershipID: msrmV2Membership(), attachmentID: 0) == nil
          && MSRMv2.Attachment(membershipID: msrmV2Membership(), firstMessageID: 0) == nil,
          "P1 zero attachment and message IDs are invalid")
    var exhausted = MSRMv2.Attachment(membershipID: msrmV2Membership(), firstMessageID: .max)!
    check((try? exhausted.makeMessageKey(roomID: msrmV2Room, senderID: msrmV2Member)) == nil,
          "P1 message sequence exhaustion fails instead of wrapping")
    var lastAttachment = MSRMv2.Attachment(membershipID: msrmV2Membership(), attachmentID: .max)!
    check((try? lastAttachment.reattach()) == nil, "P1 attachment exhaustion fails instead of wrapping")
}

func matchRoomMultilinkV2HeartbeatTests() {
    // 仿真参数：仅验证注入时钟下的证明规则，不是正式心跳期限。
    let simulatedProofLifetime = 2.0
    var ledger = msrmV2Ledger(proofLifetime: simulatedProofLifetime)
    let first = try? ledger.makeMessage(messageID: 1, at: 1, revision: 9, stateFingerprint: 10)
    check(msrmV2HeartbeatBody(first)?.sequence == 1 && msrmV2HeartbeatBody(first)?.echoSequence == nil
          && first?.key.roomID == msrmV2Room && first?.key.senderID == msrmV2Member
          && first?.key.membershipID == msrmV2Membership(2),
          "P1 heartbeat has an independent sequence and a complete local envelope")
    let response = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 1,
                                                       echoAttachment: 1, echoSequence: 1))
    check(ledger.receive(response, at: 1.1) == .fresh && ledger.lastFreshPeerAt == 1.1,
          "P1 a current echo of an actually issued heartbeat refreshes freshness")
    let second = try? ledger.makeMessage(messageID: 2, at: 1.2, revision: 9, stateFingerprint: 10)
    check(msrmV2HeartbeatBody(second)?.sequence == 2
          && msrmV2HeartbeatBody(second)?.echoAttachmentID == 7
          && msrmV2HeartbeatBody(second)?.echoSequence == 1,
          "P1 the next heartbeat echoes the latest accepted peer sequence")
    check(ledger.receive(response, at: 1.2) == .duplicate && ledger.lastFreshPeerAt == 1.1,
          "P1 duplicate heartbeats do not refresh freshness twice")

    let noEcho = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 2))
    check(ledger.receive(noEcho, at: 1.3) == .missingProof && ledger.lastFreshPeerAt == 1.1,
          "P1 a new sequence without an echo elicits a response but proves no freshness")
    check(ledger.receive(response, at: 1.4) == .stale && ledger.lastFreshPeerAt == 1.1,
          "P1 a lower old sequence cannot refresh after a newer one")
    let expired = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 3,
                                                       echoAttachment: 1, echoSequence: 1))
    check(ledger.receive(expired, at: 4) == .expiredProof && ledger.lastFreshPeerAt == 1.1,
          "P1 expired echoes never refresh freshness")
    let unknown = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 4,
                                                       echoAttachment: 1, echoSequence: 999))
    check(ledger.receive(unknown, at: 4.1) == .unknownProof && ledger.lastFreshPeerAt == 1.1,
          "P1 forged or unknown echoes never refresh freshness")
    let oldAttachment = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 6, sequence: 5,
                                                             echoAttachment: 1, echoSequence: 2))
    check(ledger.receive(oldAttachment, at: 4.2) == .wrongAttachment,
          "P1 an old peer attachment is rejected before sequence or echo handling")

    let identityMutations: [(String, (inout MSRMv2.Message) -> Void)] = [
        ("room", { $0.key.roomID = MatchRoomID(rawValue: 99) }),
        ("sender", { $0.key.senderID = msrmV2Member }),
        ("membership", { $0.key.membershipID = msrmV2Membership(3) }),
        ("envelope attachment", { $0.key.attachmentID = 8 }),
        ("direction", { $0.direction = .memberToHost }),
    ]
    for (label, mutate) in identityMutations {
        var candidate = msrmV2Ledger(proofLifetime: simulatedProofLifetime)
        _ = try? candidate.makeMessage(messageID: 1, at: 1, revision: 9, stateFingerprint: 10)
        var forged = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 1,
                                                         echoAttachment: 1, echoSequence: 1))
        mutate(&forged)
        check(candidate.receive(forged, at: 1.1) != .fresh && candidate.lastFreshPeerAt == nil,
              "P1 \(label) mismatch cannot refresh freshness with an otherwise valid echo")
    }

    var futureLedger = msrmV2Ledger(proofLifetime: simulatedProofLifetime)
    _ = try? futureLedger.makeMessage(messageID: 1, at: 2, revision: 9, stateFingerprint: 10)
    let future = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 1,
                                                      echoAttachment: 1, echoSequence: 1))
    check(futureLedger.receive(future, at: 1) == .futureProof && futureLedger.lastFreshPeerAt == nil,
          "P1 a non-monotonic local timestamp cannot manufacture freshness")

    var nonMonotonicCalls = msrmV2Ledger(proofLifetime: simulatedProofLifetime)
    _ = try? nonMonotonicCalls.makeMessage(messageID: 1, at: 9, revision: 9, stateFingerprint: 10)
    _ = nonMonotonicCalls.receive(response, at: 10)
    _ = try? nonMonotonicCalls.makeMessage(messageID: 2, at: 9.5, revision: 9, stateFingerprint: 10)
    let earlierButValid = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 2,
                                                               echoAttachment: 1, echoSequence: 2))
    check(nonMonotonicCalls.receive(earlierButValid, at: 9.6) == .fresh
          && nonMonotonicCalls.lastFreshPeerAt == 10,
          "P1 out-of-order injected calls never move the freshness high-water backwards")

    check(ledger.beginAttachment(localAttachmentID: 2, peerAttachmentID: 7),
          "P1 local reattachment succeeds while the peer keeps its current attachment")
    check(ledger.localAttachmentID == 2 && ledger.peerAttachmentID == 7
          && ledger.lastFreshPeerAt == nil && ledger.latestPeerHeartbeat == nil,
          "P1 local reattachment resets local evidence without inventing a peer generation")
    let restarted = try? ledger.makeMessage(messageID: 3, at: 5, revision: 9, stateFingerprint: 10)
    check(msrmV2HeartbeatBody(restarted)?.attachmentID == 2
          && msrmV2HeartbeatBody(restarted)?.sequence == 1
          && msrmV2HeartbeatBody(restarted)?.echoSequence == nil,
          "P1 heartbeat sequence restarts only inside the new local attachment")
    let currentPeer = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 8,
                                                           echoAttachment: 2, echoSequence: 1))
    check(ledger.receive(currentPeer, at: 5.2) == .fresh && ledger.lastFreshPeerAt == 5.2,
          "P1 the unchanged peer attachment can prove freshness after local reattachment")
    check(ledger.receive(oldAttachment, at: 5.3) == .wrongAttachment,
          "P1 a pre-reconnect peer attachment cannot revive the new session")

    let nextBeforePeerReset = ledger.nextSequence
    let issuedBeforePeerReset = ledger.issuedHeartbeatCount
    check(ledger.resetPeerAttachment(8) && ledger.localAttachmentID == 2
          && ledger.nextSequence == nextBeforePeerReset
          && ledger.issuedHeartbeatCount == issuedBeforePeerReset
          && ledger.lastFreshPeerAt == nil && ledger.latestPeerHeartbeat == nil,
          "P1 peer reattachment preserves local sequence but clears peer freshness and echo state")
    check(ledger.receive(currentPeer, at: 5.4) == .wrongAttachment,
          "P1 the previous peer attachment is invalid after a peer-only transition")
    check(!ledger.beginAttachment(localAttachmentID: 2, peerAttachmentID: 8)
          && !ledger.resetPeerAttachment(7), "P1 heartbeat generations never move backwards")

    var highSequence = msrmV2Ledger(proofLifetime: simulatedProofLifetime)
    _ = try? highSequence.makeMessage(messageID: 1, at: 1, revision: 9, stateFingerprint: 10)
    _ = highSequence.receive(msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7,
                                                                  sequence: UInt64.max - 1)), at: 1.1)
    check(highSequence.receive(response, at: 1.2) == .stale && highSequence.lastFreshPeerAt == nil,
          "P1 an unproven huge sequence fails closed instead of reviving later freshness")

    var exhausted = msrmV2Ledger(peerAttachment: 1, proofLifetime: simulatedProofLifetime,
                                 firstSequence: .max)
    check((try? exhausted.makeMessage(messageID: 1, at: 1, revision: 0, stateFingerprint: 0)) == nil,
          "P1 heartbeat sequence exhaustion fails instead of wrapping")
    check(MSRMv2.HeartbeatLedger(roomID: msrmV2Room,
                                 localMemberID: msrmV2Member, localMembershipID: msrmV2Membership(2),
                                 peerMemberID: .host, peerMembershipID: msrmV2Membership(1),
                                 localAttachmentID: 1, peerAttachmentID: 1, proofLifetime: 0) == nil,
          "P1 proof lifetime is mandatory and has no unmeasured production default")
    check(MSRMv2.HeartbeatLedger(roomID: msrmV2Room,
                                 localMemberID: msrmV2Member, localMembershipID: msrmV2Membership(2),
                                 peerMemberID: MatchRoomMemberID(rawValue: 3),
                                 peerMembershipID: msrmV2Membership(3),
                                 localAttachmentID: 1, peerAttachmentID: 1,
                                 proofLifetime: simulatedProofLifetime) == nil,
          "P1 #563 a ledger without exactly one host is rejected at construction")
    var hostLedger = MSRMv2.HeartbeatLedger(roomID: msrmV2Room,
                                            localMemberID: .host, localMembershipID: msrmV2Membership(1),
                                            peerMemberID: msrmV2Member, peerMembershipID: msrmV2Membership(2),
                                            localAttachmentID: 1, peerAttachmentID: 7,
                                            proofLifetime: simulatedProofLifetime)!
    _ = try? hostLedger.makeMessage(messageID: 1, at: 1, revision: 9, stateFingerprint: 10)
    let memberResponse = msrmV2PeerHeartbeat(msrmV2Heartbeat(attachment: 7, sequence: 1,
                                                              echoAttachment: 1, echoSequence: 1),
                                              direction: .memberToHost,
                                              sender: msrmV2Member, membership: 2)
    check(hostLedger.receive(memberResponse, at: 1.1) == .fresh && hostLedger.lastFreshPeerAt == 1.1,
          "P1 #563 a host-side ledger accepts a member-direction heartbeat")
}

func matchRoomMultilinkV2NegotiationTests() {
    check(MSRMv2.Capabilities.multilink.rawValue == 1 && MSRMv2.Capabilities.roomEmergency.rawValue == 2
          && MSRMv2.Capabilities.optionalStation.rawValue == 4 && MSRMv2.Capabilities.all.rawValue == 7,
          "P1 capability wire bits are stable")
    check(MSRMv2.negotiate(proposedVersion: 2, capabilities: .all) == .success(2),
          "P1 complete v2 capabilities select only v2")
    check(MSRMv2.negotiate(proposedVersion: 1, capabilities: []) == .success(1),
          "P1 an explicitly legacy room remains v1")
    check(MSRMv2.negotiate(proposedVersion: 2, capabilities: [.multilink, .optionalStation])
          == .failure(.missingCapabilities),
          "P1 missing emergency capability rejects v2 without trying v1")
    check(MSRMv2.negotiate(proposedVersion: 2, capabilities: .all, lockedVersion: 1)
          == .failure(.versionConflict(locked: 1, proposed: 2)),
          "P1 a v1 room cannot become v2")
    check(MSRMv2.negotiate(proposedVersion: 1, capabilities: [], lockedVersion: 2)
          == .failure(.versionConflict(locked: 2, proposed: 1)),
          "P1 a v2 room cannot downgrade to v1")
    check(MSRMv2.negotiate(proposedVersion: 3, capabilities: .all) == .failure(.unsupportedVersion(3)),
          "P1 unknown versions are rejected")
    check(MSRMv2.negotiate(proposedVersion: 2, capabilities: MSRMv2.Capabilities(rawValue: 0x0F))
          == .failure(.unknownCapabilities), "P1 unknown capability bits are rejected")

    let query = MatchRoomMultilinkDiscoveryPacket.query(nonce: 1, roomCode: msrmV2Code,
                                                        capabilities: [.multilink, .roomEmergency])
    let response = MatchRoomMultilinkDiscoveryPacket.response(nonce: 2, roomCode: msrmV2Code, port: 19_795,
                                                              hostName: "Host", capabilities: .all)
    for packet in [query, response] {
        guard let data = try? packet.encode() else {
            check(false, "P1 discovery \(packet) encodes")
            continue
        }
        check(MatchRoomMultilinkDiscoveryPacket.decode(data) == .success(packet),
              "P1 discovery \(packet) round trip")
        for length in 0..<data.count {
            check(MatchRoomMultilinkDiscoveryPacket.decode(data.prefix(length)).isFailure,
                  "P1 discovery truncation \(length)/\(data.count) is rejected")
        }
    }
    let legacyQuery = MatchRoomDiscoveryPacket.query(nonce: 0x0102_0304_0506_0708, roomCode: msrmV2Code)
    let legacyBytes = msrmV2Hex("4d5352440101000e0102030405060708303034323037686b6948")
    check((try? legacyQuery.encode()) == legacyBytes, "P1 discovery v1 golden bytes remain unchanged")
    check(MatchRoomMultilinkDiscoveryPacket.decode(legacyBytes).isFailure,
          "P1 discovery v2 does not reinterpret v1")
    check(MatchRoomDiscoveryPacket.decode(msrmV2Hex("4d5352440201000f01020304050607083030343230370771d0b786")).isFailure,
          "P1 discovery v1 does not reinterpret v2")
    let unknownCapabilities = msrmV2RawDiscovery(kind: 1, payload: [1, 0, 0, 0, 0, 0, 0, 0]
        + Array("004207".utf8) + [0x80])
    check(MatchRoomMultilinkDiscoveryPacket.decode(unknownCapabilities).isFailure,
          "P1 discovery unknown capability bits are rejected")

    for topology in MatchRoomBluetoothTopology.allCases {
        let meta = MatchRoomMultilinkBluetoothMeta(topology: topology, displayName: "Driver",
                                                   capabilities: [.multilink, .optionalStation])
        guard let data = try? meta.encode() else {
            check(false, "P1 RoomMeta \(topology) encodes")
            continue
        }
        check(MatchRoomMultilinkBluetoothMeta.decode(data) == .success(meta),
              "P1 RoomMeta \(topology) round trip with a capability subset")
        for length in 0..<data.count {
            check(MatchRoomMultilinkBluetoothMeta.decode(data.prefix(length)).isFailure,
                  "P1 RoomMeta truncation \(length)/\(data.count) is rejected")
        }
    }
    check(MatchRoomMultilinkBluetoothMeta.decode(Data([2, 0x80, 1, 65])).isFailure,
          "P1 RoomMeta unknown flag bits are rejected")
    check(MatchRoomBluetoothMeta.decode(msrmV2Hex("020f024453")).isFailure
          && MatchRoomMultilinkBluetoothMeta.decode(msrmV2Hex("0101024453")).isFailure,
          "P1 RoomMeta versions never reinterpret each other")
    let legacyUUID = MatchRoomBluetoothDiscovery.serviceUUID(for: msrmV2Code, topology: .hostPeripheral)
    let v2UUID = MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: msrmV2Code, topology: .hostPeripheral)
    let expected = MatchRoomBluetoothUUID.v5(namespace: MatchRoomBluetoothDiscovery.namespaceUUID,
                                             name: "msrm-ble-v2:004207")
    check(v2UUID == expected && v2UUID != legacyUUID
          && v2UUID == MatchRoomMultilinkBluetoothDiscovery.serviceUUID(for: msrmV2Code, topology: .hostPeripheral),
          "P1 BLE v2 service identity is deterministic and isolated from v1")
}

func matchRoomMultilinkV2MalformedInputTests() {
    let ready = msrmV2Message(kind: .ready, body: .readyRequest(true))
    let heartbeat = msrmV2Message(kind: .heartbeat, direction: .hostToMember,
                                  key: msrmV2Key(sender: .host, membership: 1),
                                  revision: 9, fingerprint: 0xA1B2_C3D4, body: .heartbeat(msrmV2Heartbeat()))
    let frames: [(String, Data)] = [
        ("ordinary", try! MatchRoomMultilinkCodec.encode(.ordinary(ready))),
        ("heartbeat", try! MatchRoomMultilinkCodec.encode(.ordinary(heartbeat))),
        ("emergency", try! MatchRoomMultilinkCodec.encode(.emergency(msrmV2Incident()))),
    ]
    for (label, frame) in frames {
        for length in 0..<frame.count {
            msrmV2ExpectDecodeFailure(frame.prefix(length), "P1 \(label) truncation \(length)/\(frame.count)")
        }
        for bit in 0..<(frame.count * 8) {
            var damaged = frame
            damaged[bit / 8] ^= UInt8(1 << (bit % 8))
            msrmV2ExpectDecodeFailure(damaged, "P1 \(label) bit flip \(bit) is detected")
        }
        msrmV2ExpectDecodeFailure(frame + Data([0]), "P1 \(label) rejects trailing bytes")
    }

    let readyBytes = try! MatchRoomMultilinkCodec.encode(.ordinary(ready))
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { $0[5] = 0xFF }, "P1 unknown channel")
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { $0[6] = 0xFF }, "P1 unknown ordinary kind")
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { $0[7] = 1 }, "P1 reserved bit")
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { $0[66] = 2 }, "P1 noncanonical Boolean")
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { for i in 22..<38 { $0[i] = 0 } },
                              "P1 zero membership in an established message")
    msrmV2ExpectDecodeFailure(msrmV2Patch(readyBytes) { for i in 10..<18 { $0[i] = 0 } },
                              "P1 zero room in an established message")

    let heartbeatBytes = try! MatchRoomMultilinkCodec.encode(.ordinary(heartbeat))
    msrmV2ExpectDecodeFailure(msrmV2Patch(heartbeatBytes) { for i in 74..<82 { $0[i] = 0 } },
                              "P1 zero heartbeat sequence")
    msrmV2ExpectDecodeFailure(msrmV2Patch(heartbeatBytes) { $0[90] = 1 },
                              "P1 echo attachment and sequence must be both present or both absent")
    msrmV2ExpectDecodeFailure(msrmV2Patch(heartbeatBytes) { $0[106] ^= 1 },
                              "P1 heartbeat and envelope fingerprints must agree")
    let emergencyBytes = try! MatchRoomMultilinkCodec.encode(.emergency(msrmV2Incident()))
    msrmV2ExpectDecodeFailure(msrmV2Patch(emergencyBytes) { for i in 38..<46 { $0[i] = 0 } },
                              "P1 zero incident sequence")
    msrmV2ExpectDecodeFailure(msrmV2RawFrame(channel: 2, type: 2,
                                             payload: [UInt8](emergencyBytes.dropFirst(10).dropLast(4))),
                              "P1 unknown emergency type")

    var invalidState = msrmV2InitialState()
    invalidState.readyMembers = [msrmV2Member]
    invalidState = invalidState.sealed()!
    check(!invalidState.isValid
          && (try? MatchRoomMultilinkCodec.encode(.ordinary(msrmV2StateMessage(.ready, state: invalidState)))) == nil,
          "P1 Ready with an unassigned station is rejected by semantic validation")
    let stateBytes = try! MatchRoomMultilinkCodec.encode(.ordinary(msrmV2StateMessage(.station, state: msrmV2InitialState())))
    msrmV2ExpectDecodeFailure(msrmV2Patch(stateBytes) { $0[87] = 6 }, "P1 unknown station")
    msrmV2ExpectDecodeFailure(msrmV2Patch(stateBytes) { $0[stateBytes.count - 5] = 0xFE }, "P1 unknown phase")
    msrmV2ExpectDecodeFailure(msrmV2Patch(stateBytes) { $0[91] = 1 }, "P1 duplicate member assignment")
    msrmV2ExpectDecodeFailure(msrmV2Patch(stateBytes) { $0[82] = 7 }, "P1 excessive assignment count")

    msrmV2ExpectDecodeFailure(msrmV2RawFrame(channel: 0, type: 8, payload: [], version: 3),
                              "P1 unknown version before payload interpretation")
    let declaredTooLarge = Data([0x4D, 0x53, 0x52, 0x4D, 2, 0, 8, 0, 0x03, 0xF3, 0, 0, 0, 0])
    msrmV2ExpectDecodeFailure(declaredTooLarge, "P1 declared payload above 1010 is rejected before allocation")
    msrmV2ExpectDecodeFailure(Data(repeating: 0x5A, count: 1 << 20), "P1 one MiB of junk is rejected")

    var generator = MatchRoomSeededGenerator(seed: 0xC0FFEE)
    var decoded = 0
    for index in 0..<3_000 {
        let count = index % 160
        var bytes = Data()
        for _ in 0..<count { bytes.append(UInt8(truncatingIfNeeded: generator.next())) }
        if case .success = MatchRoomMultilinkCodec.decode(bytes) { decoded += 1 }
    }
    check(decoded == 0, "P1 3000 seeded arbitrary byte strings never decode into messages")
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

func matchRoomMultilinkV2ReviewRegressionTests() {
    let initial = msrmV2InitialState()
    check(initial.canonicalEncoding() == msrmV2Hex("000000000200000001ff00000002ff0000ff")
          && initial.calculatedFingerprint() == 0xC884_CCCC,
          "P1 review golden: canonical State bytes and independent CRC32C fingerprint")

    let join = msrmV2Join()
    let joinMessage = msrmV2Message(kind: .join,
                                    key: msrmV2Key(sender: MatchRoomMemberID(rawValue: 0),
                                                   room: MatchRoomID(rawValue: 0)), body: .join(join))
    let joinBytes = msrmV2Hex("4d53524d02000100005c00000000000000000000000010000000000040008000000000000002000000000000000100000000000000010000000000000000000000003030343230370444532041071000000000004000800000000000000200000000000000018ca29b37")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(joinMessage))) == joinBytes
          && MatchRoomMultilinkCodec.decode(joinBytes) == .success(.ordinary(joinMessage)),
          "P1 review golden: Join body has an independent byte vector")

    let accept = MSRMv2.JoinAccept(memberID: msrmV2Member, membershipID: msrmV2Membership(), attachmentID: 1,
                                   capabilities: .all, state: initial)
    let acceptMessage = msrmV2Message(kind: .joinAccept, direction: .hostToMember,
                                      key: msrmV2Key(sender: .host, membership: 1),
                                      revision: initial.revision, fingerprint: initial.fingerprint,
                                      body: .joinAccept(accept))
    let acceptBytes = msrmV2Hex("4d53524d0201030000730123456789abcdef0000000110000000000040008000000000000001000000000000000100000000000000010000000000000000c884cccc00000002100000000000400080000000000000020000000000000001070000000000000000c884cccc000000000200000001ff00000002ff0000ff174ab0b0")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(acceptMessage))) == acceptBytes
          && MatchRoomMultilinkCodec.decode(acceptBytes) == .success(.ordinary(acceptMessage)),
          "P1 review golden: JoinAccept carries a canonical initial State")

    let rejection = MSRMv2.Rejection(targetMemberID: msrmV2Member, targetMembershipID: msrmV2Membership(),
                                     targetAttachmentID: 1, requestMessageID: 7,
                                     requestKind: .ready, reason: .stationRequired)
    let rejectionMessage = msrmV2Message(kind: .rejected, direction: .hostToMember,
                                         key: msrmV2Key(sender: .host, membership: 1, message: 9),
                                         body: .rejection(rejection))
    let rejectionBytes = msrmV2Hex("4d53524d02010400005e0123456789abcdef0000000110000000000040008000000000000001000000000000000100000000000000090000000000000000000000000000000210000000000040008000000000000002000000000000000100000000000000070806a7b087dc")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(rejectionMessage))) == rejectionBytes
          && MatchRoomMultilinkCodec.decode(rejectionBytes) == .success(.ordinary(rejectionMessage)),
          "P1 review golden: Rejection includes complete request correlation")

    let echoHeartbeat = msrmV2Heartbeat(attachment: 1, sequence: 3, echoAttachment: 7, echoSequence: 9)
    let echoMessage = msrmV2HeartbeatMessage(direction: .hostToMember, sender: .host, membership: 1,
                                             attachment: 1, messageID: 2, heartbeat: echoHeartbeat)
    let echoBytes = msrmV2Hex("4d53524d0201050000640123456789abcdef0000000110000000000040008000000000000001000000000000000100000000000000020000000000000009a1b2c3d400000000000000010000000000000003000000000000000700000000000000090000000000000009a1b2c3d47b692113")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(echoMessage))) == echoBytes
          && MatchRoomMultilinkCodec.decode(echoBytes) == .success(.ordinary(echoMessage)),
          "P1 review golden: non-empty heartbeat echo has a fixed byte vector")

    let safety = MSRMv2.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched)
    let safetyMessage = msrmV2Message(kind: .safetyState, key: msrmV2Key(message: 4),
                                      revision: 12, fingerprint: 34, body: .safetyReport(safety))
    let safetyBytes = msrmV2Hex("4d53524d02000600003b0123456789abcdef000000021000000000004000800000000000000200000000000000010000000000000004000000000000000c000000220001015869b524")
    check((try? MatchRoomMultilinkCodec.encode(.ordinary(safetyMessage))) == safetyBytes
          && MatchRoomMultilinkCodec.decode(safetyBytes) == .success(.ordinary(safetyMessage)),
          "P1 review golden: SafetyReport remains three report-only bytes")

    let readyAccept = MSRMv2.JoinAccept(memberID: msrmV2Member, membershipID: msrmV2Membership(), attachmentID: 1,
                                        capabilities: .all, state: msrmV2ReadyState())
    let participantAccept = MSRMv2.JoinAccept(memberID: msrmV2Member, membershipID: msrmV2Membership(), attachmentID: 1,
                                              capabilities: .all, state: msrmV2MatchState())
    let missingAccept = MSRMv2.JoinAccept(memberID: MatchRoomMemberID(rawValue: 3),
                                          membershipID: msrmV2Membership(3), attachmentID: 1,
                                          capabilities: .all, state: initial)
    check(!readyAccept.isWellFormed && !participantAccept.isWellFormed && !missingAccept.isWellFormed,
          "P1 review: rejoin cannot preserve Ready, participation or an unknown member")
    var wrongEnvelope = acceptMessage
    wrongEnvelope.revision += 1
    check(!wrongEnvelope.isWellFormed
          && (try? MatchRoomMultilinkCodec.encode(.ordinary(wrongEnvelope))) == nil,
          "P1 review: JoinAccept envelope must match the authoritative State")

    var wrongJoinSender = joinMessage
    wrongJoinSender.key.senderID = .host
    var wrongJoinMembership = joinMessage
    wrongJoinMembership.key.membershipID = msrmV2Membership(3)
    var wrongJoinAttachment = joinMessage
    wrongJoinAttachment.key.attachmentID = 2
    var wrongJoinRevision = joinMessage
    wrongJoinRevision.revision = 1
    for invalid in [wrongJoinSender, wrongJoinMembership, wrongJoinAttachment, wrongJoinRevision] {
        check(!invalid.isWellFormed
              && (try? MatchRoomMultilinkCodec.encode(.ordinary(invalid))) == nil,
              "P1 review: Join identity, attachment and negotiation fields are mandatory")
    }
    msrmV2ExpectDecodeFailure(msrmV2Patch(joinBytes) { $0[71] = 0x58 },
                              "P1 review: non-numeric room code is rejected with valid CRC")
    msrmV2ExpectDecodeFailure(msrmV2Patch(joinBytes) { $0[73] = 0xFF },
                              "P1 review: invalid UTF-8 display name is rejected with valid CRC")

    for (offset, value) in [(66, 3), (67, 255), (68, 3)] {
        msrmV2ExpectDecodeFailure(msrmV2Patch(safetyBytes) { $0[offset] = UInt8(value) },
                                  "P1 review: unknown SafetyReport enum at \(offset)")
    }
    msrmV2ExpectDecodeFailure(msrmV2Patch(rejectionBytes) { $0[rejectionBytes.count - 5] = 0xFF },
                              "P1 review: unknown RejectReason")
    msrmV2ExpectDecodeFailure(msrmV2Patch(rejectionBytes) { for i in 94..<102 { $0[i] = 0 } },
                              "P1 review: zero requestMessageID")

    var wrongFingerprint = initial
    wrongFingerprint.fingerprint ^= 1
    check(!wrongFingerprint.isValid
          && (try? MatchRoomMultilinkCodec.encode(.ordinary(msrmV2StateMessage(.snapshot, state: wrongFingerprint)))) == nil,
          "P1 review: State fingerprint must match canonical content")
    var duplicateStations = msrmV2ReadyState()
    duplicateStations.assignments[1].station = duplicateStations.assignments[0].station
    duplicateStations = duplicateStations.sealed()!
    check(!duplicateStations.isValid, "P1 review: duplicate stations are invalid")
    var unsorted = msrmV2ReadyState()
    unsorted.assignments.reverse()
    unsorted.readyMembers.reverse()
    unsorted = unsorted.sealed()!
    check(!unsorted.isValid, "P1 review: assignments and Ready must be strictly sorted")
    var lobbyParticipants = initial
    lobbyParticipants.participants = [.host]
    lobbyParticipants = lobbyParticipants.sealed()!
    check(!lobbyParticipants.isValid, "P1 review: lobby participants must be empty")
    var matchWithoutPhase = initial
    matchWithoutPhase.matchID = MatchRoomMatchID(rawValue: 1)
    matchWithoutPhase = matchWithoutPhase.sealed()!
    var phaseWithoutMatch = initial
    phaseWithoutMatch.phase = .auto
    phaseWithoutMatch = phaseWithoutMatch.sealed()!
    check(!matchWithoutPhase.isValid && !phaseWithoutMatch.isValid,
          "P1 review: matchID and phase must either both be present or both be lobby markers")
    var missingHost = msrmV2MatchState()
    missingHost.participants = [msrmV2Member]
    missingHost = missingHost.sealed()!
    check(!missingHost.isValid, "P1 review: an active match requires the host participant")
    var unassignedParticipant = msrmV2MatchState()
    unassignedParticipant.assignments[1].station = nil
    unassignedParticipant = unassignedParticipant.sealed()!
    check(!unassignedParticipant.isValid, "P1 review: participants must all have stations")
    var readyDuringMatch = msrmV2MatchState()
    readyDuringMatch.readyMembers = [msrmV2Member]
    readyDuringMatch = readyDuringMatch.sealed()!
    check(!readyDuringMatch.isValid, "P1 review: Ready cannot remain outside the lobby")
    let oversized = MSRMv2.State(assignments: Array(repeating: MSRMv2.StationAssignment(memberID: .host, station: nil),
                                                      count: 256))
    check(oversized.canonicalEncoding() == nil && oversized.calculatedFingerprint() == nil
          && oversized.sealed() == nil && !oversized.isValid,
          "P1 review: oversized local State fails explicitly instead of trapping UInt8 conversion")

    let discoveryPayload = [UInt8](repeating: 0, count: 51)
    check(MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 3, payload: [])).isFailure,
          "P1 review: discovery unknown kind")
    check(MatchRoomMultilinkDiscoveryPacket.decode(Data(repeating: 0, count: 63)).isFailure
          && MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 1, payload: discoveryPayload)).isFailure,
          "P1 review: discovery datagram and declared payload limits")
    let responsePrefix: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 0] + Array("004207".utf8)
    check(MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 2,
          payload: responsePrefix + [0, 0, 7, 2, 68, 83])).isFailure,
          "P1 review: discovery zero port")
    check(MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 2,
          payload: responsePrefix + [0x4D, 0x53, 0x80, 2, 68, 83])).isFailure,
          "P1 review: discovery response unknown capabilities")
    check(MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 2,
          payload: responsePrefix + [0x4D, 0x53, 7, 0])).isFailure,
          "P1 review: discovery invalid name length")
    check(MatchRoomMultilinkDiscoveryPacket.decode(msrmV2RawDiscovery(kind: 2,
          payload: responsePrefix + [0x4D, 0x53, 7, 1, 0xFF])).isFailure,
          "P1 review: discovery invalid UTF-8 host name")

    let readyBytes = try! MatchRoomMultilinkCodec.encode(.ordinary(msrmV2Message(kind: .ready,
                                                                                  body: .readyRequest(true))))
    let validPayload = [UInt8](readyBytes.dropFirst(10).dropLast(4))
    var generator = MatchRoomSeededGenerator(seed: 0x560)
    var successfulStructured = 0
    for index in 0..<3_000 {
        let channel = index % 101 == 0 ? 0 : UInt8(truncatingIfNeeded: generator.next() % 4)
        let type = index % 101 == 0 ? 8 : UInt8(truncatingIfNeeded: generator.next() % 20)
        var payload = index % 101 == 0 ? validPayload : (0..<(index % 121)).map { _ in
            UInt8(truncatingIfNeeded: generator.next())
        }
        if index % 101 != 0, index % 7 == 0 { payload = validPayload }
        let data = msrmV2RawFrame(channel: channel, type: type, payload: payload)
        switch MatchRoomMultilinkCodec.decode(data) {
        case .success(let frame):
            successfulStructured += 1
            check((try? MatchRoomMultilinkCodec.encode(frame)) == data,
                  "P1 review: every structured-fuzz success re-encodes byte for byte")
        case .failure:
            check(true, "P1 review: structured malformed input \(index) rejected without a crash")
        }
    }
    check(successfulStructured > 20,
          "P1 review: structured fuzz exercises successful decodes as well as rejection paths (\(successfulStructured))")
}
