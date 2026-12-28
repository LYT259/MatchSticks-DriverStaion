import Foundation
import DSCore

private typealias MSRMv2 = MatchRoomMultilinkProtocol

private let routingRoom = MatchRoomID(rawValue: 0x1234_5678_9ABC_DEF0)
private let routingMember = MatchRoomMemberID(rawValue: 2)
private let routingOtherMember = MatchRoomMemberID(rawValue: 3)

private func routingMembership(_ index: Int = 2) -> MSRMv2.MembershipID {
    MSRMv2.MembershipID(uuidString: String(format: "20000000-0000-4000-8000-%012x", index))!
}

private func routingKey(_ member: MatchRoomMemberID = routingMember, messageID: UInt64 = 1) -> MSRMv2.MessageKey {
    MSRMv2.MessageKey(roomID: routingRoom, senderID: member, membershipID: routingMembership(Int(member.rawValue)),
                      attachmentID: 1, messageID: messageID)
}

private func routingMessage(_ kind: MSRMv2.MessageKind, member: MatchRoomMemberID = routingMember,
                            messageID: UInt64 = 1) -> MSRMv2.Message {
    MSRMv2.Message(direction: .memberToHost, key: routingKey(member, messageID: messageID),
                   kind: kind, revision: 0, stateFingerprint: 0,
                   body: kind == .ready ? .readyRequest(true) : .data(Data("payload".utf8)))
}

private func routingIncident() -> MSRMv2.Incident {
    MSRMv2.Incident(roomID: routingRoom, originMemberID: routingMember,
                    originMembershipID: routingMembership(), incidentSequence: 1)
}

private func routingLink(_ kind: MatchRoomMultilinkPath.Kind, member: MatchRoomMemberID = routingMember,
                         instance: UInt64 = 1) -> MatchRoomMultilinkPath.LinkID {
    MatchRoomMultilinkPath.LinkID(memberID: member, kind: kind, instanceID: instance)
}

private func routingLinks(_ effects: [MatchRoomMultilinkPath.Effect]) -> [MatchRoomMultilinkPath.LinkID] {
    effects.compactMap {
        if case .enqueue(let outbound) = $0 { return outbound.link }
        return nil
    }
}

private func routingSendData(_ effects: [MatchRoomMultilinkPath.Effect]) -> [Data] {
    effects.compactMap {
        if case .enqueue(let outbound) = $0 { return outbound.encoded }
        return nil
    }
}

func matchRoomMultilinkPathRegistryTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    check(registry.register(routingLink(.ethernet), at: 0)
          && registry.register(routingLink(.wifi), at: 0)
          && registry.register(routingLink(.bluetooth), at: 0),
          "P2 ethernet, wifi and bluetooth register independently")
    check(registry.availableLinks(for: routingMember).map(\.kind) == [.ethernet, .wifi, .bluetooth],
          "P2 all three associated link kinds are available together")

    check(registry.register(routingLink(.ethernet, instance: 2), at: 0.1),
          "P2 a newer ethernet instance replaces only ethernet")
    let afterReplacement = registry.availableLinks(for: routingMember)
    check(afterReplacement.contains(routingLink(.ethernet, instance: 2))
          && !afterReplacement.contains(routingLink(.ethernet, instance: 1))
          && afterReplacement.contains(routingLink(.wifi)) && afterReplacement.contains(routingLink(.bluetooth)),
          "P2 same-kind replacement never evicts healthy wifi or bluetooth")
    check(!registry.register(routingLink(.ethernet, instance: 1), at: 0.2),
          "P2 an old connection instance cannot replace the current one")
    check(registry.availableLinks(for: routingMember).contains(routingLink(.ethernet, instance: 2)),
          "P2 rejected stale replacement leaves the healthy instance intact")

    registry.remove(routingLink(.wifi), at: 0.3)
    check(registry.availableLinks(for: routingMember).map(\.kind) == [.ethernet, .bluetooth],
          "P2 removing one kind leaves the other kinds online")
    check(registry.availableLinks(for: routingOtherMember).isEmpty,
          "P2 link state is isolated per member")

    _ = registry.register(routingLink(.ethernet, instance: 3), at: 0.4)
    let connected = registry.availableLinks(for: routingMember)
    check(connected.contains(routingLink(.ethernet, instance: 3))
          && !connected.contains(routingLink(.ethernet, instance: 2)),
          "P2 replacement converges on the newest associated instance")

    var pending = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    _ = pending.registerConnecting(routingLink(.wifi), at: 0)
    check(pending.availableLinks(for: routingMember).isEmpty,
          "P2 a connecting path is not routable before source association")
    _ = pending.markAvailable(routingLink(.wifi), at: 0.1)
    check(pending.availableLinks(for: routingMember) == [routingLink(.wifi)],
          "P2 an explicitly associated path becomes available")
}

func matchRoomMultilinkRouterTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 16, maxBytes: 4_096, maxAge: 2))
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        _ = registry.register(routingLink(kind), at: 0)
    }
    let critical = registry.send(.ordinary(routingMessage(.ready)), to: routingMember, at: 0)
    check(routingLinks(critical).count == 3
          && Set(routingSendData(critical)).count == 1,
          "P2 a critical message fans out to all links with identical encoded bytes")
    check(routingSendData(critical).allSatisfy { !($0.isEmpty) },
          "P2 critical sends contain real MSRM v2 frames")

    let emergency = registry.send(.emergency(routingIncident()), to: routingMember, at: 0)
    check(routingLinks(emergency).count == 3 && Set(routingSendData(emergency)).count == 1,
          "P2 independent emergency uses the same all-link fanout without joining ordinary identity")

    let ethernetLog = registry.send(.ordinary(routingMessage(.log, messageID: 10)), to: routingMember, at: 0)
    check(routingLinks(ethernetLog) == [routingLink(.ethernet)],
          "P2 noncritical traffic prefers ethernet")
    registry.remove(routingLink(.ethernet), at: 0.1)
    let wifiLog = registry.send(.ordinary(routingMessage(.log, messageID: 11)), to: routingMember, at: 0.1)
    check(routingLinks(wifiLog) == [routingLink(.wifi)], "P2 noncritical traffic falls back to wifi")
    registry.remove(routingLink(.wifi), at: 0.2)
    let bluetoothLog = registry.send(.ordinary(routingMessage(.log, messageID: 12)), to: routingMember, at: 0.2)
    check(routingLinks(bluetoothLog) == [routingLink(.bluetooth)], "P2 noncritical traffic falls back to bluetooth")
    registry.remove(routingLink(.bluetooth), at: 0.3)
    check(registry.send(.ordinary(routingMessage(.log, messageID: 13)), to: routingMember, at: 0.3).isEmpty,
          "P2 no associated route means no noncritical send")
}

func matchRoomMultilinkFlowControlTests() {
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    _ = registry.register(routingLink(.ethernet), at: 0)
    _ = registry.register(routingLink(.wifi), at: 0)
    _ = registry.register(routingLink(.bluetooth), at: 0)
    _ = registry.register(routingLink(.ethernet, member: routingOtherMember), at: 0)

    let first = registry.send(.ordinary(routingMessage(.ready, messageID: 1)), to: routingMember, at: 0)
    let second = registry.send(.ordinary(routingMessage(.ready, messageID: 2)), to: routingMember, at: 0)
    for effect in first + second {
        guard case .enqueue(let outbound) = effect, outbound.link.kind != .ethernet else { continue }
        registry.complete(outbound.id, at: 0)
    }
    let overflow = registry.send(.ordinary(routingMessage(.ready, messageID: 3)), to: routingMember, at: 0)
    check(!routingLinks(overflow).contains(routingLink(.ethernet))
          && routingLinks(overflow).contains(routingLink(.wifi))
          && routingLinks(overflow).contains(routingLink(.bluetooth)),
          "P2 a full ethernet queue drops only ethernet while critical copies continue on wifi and bluetooth")
    check(registry.availableLinks(for: routingOtherMember) == [routingLink(.ethernet, member: routingOtherMember)],
          "P2 one member's slow queue never disconnects another member")

    var stalledRegistry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 2))
    _ = stalledRegistry.register(routingLink(.ethernet), at: 0)
    _ = stalledRegistry.register(routingLink(.wifi), at: 0)
    _ = stalledRegistry.register(routingLink(.bluetooth), at: 0)
    _ = stalledRegistry.register(routingLink(.ethernet, member: routingOtherMember), at: 0)
    _ = stalledRegistry.send(.ordinary(routingMessage(.ready)), to: routingMember, at: 0)
    let stalled = stalledRegistry.poll(at: 3)
    check(stalled.count == 3 && stalledRegistry.availableLinks(for: routingMember).isEmpty
          && stalledRegistry.availableLinks(for: routingOtherMember).count == 1,
          "P2 an undrained head beyond the injected stall lifetime is isolated per link")

    var capped = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 1, maxBytes: 4_096, maxAge: 10))
    _ = capped.register(routingLink(.ethernet), at: 0)
    _ = capped.send(.ordinary(routingMessage(.log, messageID: 1)), to: routingMember, at: 0)
    let capOverflow = capped.send(.ordinary(routingMessage(.log, messageID: 2)), to: routingMember, at: 0)
    check(capOverflow.contains(where: {
        if case .linkDown(let link, _) = $0 { return link == routingLink(.ethernet) }
        return false
    }) && capped.availableLinks(for: routingMember).isEmpty,
          "P2 per-link frame cap fails the overflowing link instead of hiding the overflow")

    var draining = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: 4_096, maxAge: 10))
    _ = draining.register(routingLink(.ethernet), at: 0)
    let queued = draining.send(.ordinary(routingMessage(.log, messageID: 1)), to: routingMember, at: 0)
    guard case .enqueue(let outbound)? = queued.first else {
        check(false, "P2 queue drain fixture has an outbound ID")
        return
    }
    draining.complete(outbound.id, at: 0.1)
    check(!draining.send(.ordinary(routingMessage(.log, messageID: 3)), to: routingMember, at: 0.1).isEmpty,
          "P2 completing the oldest outbound releases queue capacity")
}

func matchRoomMultilinkByteBudgetTests() {
    let frame = MSRMv2.Frame.ordinary(routingMessage(.log))
    let encoded = try! MatchRoomMultilinkCodec.encode(frame)
    var registry = MatchRoomMultilinkPathRegistry(limits: .init(maxFrames: 2, maxBytes: encoded.count, maxAge: 2))
    _ = registry.register(routingLink(.ethernet), at: 0)
    _ = registry.register(routingLink(.wifi), at: 0)
    let first = registry.send(frame, to: routingMember, at: 0)
    check(first.contains(where: {
        if case .enqueue = $0 { return true }
        return false
    }), "P2 a frame exactly at the byte budget is admitted")
    let overflow = registry.send(.ordinary(routingMessage(.log, messageID: 2)), to: routingMember, at: 0)
    check(overflow.contains(where: {
        if case .linkDown(let link, _) = $0 { return link == routingLink(.ethernet) }
        return false
    }), "P2 one byte beyond the budget isolates the overflowing link")
    check(routingLinks(overflow) == [routingLink(.wifi)],
          "P2 noncritical traffic selects the next healthy path after a byte overflow")
}
