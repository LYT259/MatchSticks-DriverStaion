import Foundation
import DSCore

// ADR-0031 P0：测试目录专用的确定性多路房间仿真。生产协议、UI 与机器人控制不接线。

private func multilinkID(_ value: Int) -> MatchRoomMemberID {
    MatchRoomMemberID(rawValue: UInt32(value))
}

private func multilinkPackets(_ fixture: MatchRoomMultilinkSixNodeFixture,
                              _ body: () -> Void) -> [MatchRoomMultilinkPacket] {
    fixture.network.packetsSent.removeAll(keepingCapacity: true)
    body()
    return fixture.network.packetsSent
}

func matchRoomMultilinkRoutingTests() {
    let fixture = MatchRoomMultilinkSixNodeFixture(seed: 7)
    fixture.deliverAll()
    check(fixture.nodes.count == 6, "P0 fixture contains one host and five members")
    check(fixture.nodes.map(\.memberID) == (1...6).map { MatchRoomMemberID(rawValue: UInt32($0)) },
          "member identities are stable and ordered")
    check(fixture.nodes.allSatisfy { $0.station == nil && !$0.isReady },
          "host and every first join begin unassigned and not Ready")
    check(fixture.nodes.allSatisfy { $0.stage == .inRoom },
          "all six nodes accepted the room before the scenario starts")
    check(fixture.node(1).isHost && fixture.nodes.dropFirst().allSatisfy { !$0.isHost },
          "host identity comes from room membership")
    check(fixture.node(2).device.os.family == "windows" && fixture.node(2).device.os.version == "10.0.19045",
          "Windows 10 report retains its measured version")
    check(fixture.node(3).device.os.version == "10.0.26200",
          "Windows version is not inferred from a marketing name")
    check(fixture.node(4).device.os.distribution == "Ubuntu", "Linux distribution remains explicit")

    for member in 2...6 {
        let id = MatchRoomMemberID(rawValue: UInt32(member))
        check(fixture.availableLinks(for: id) == Set(MatchRoomMultilinkLinkKind.allCases),
              "member \(member) keeps ethernet, wifi and bluetooth online together")
    }

    for kind in MatchRoomMultilinkMessageKind.allCases where kind.isCritical {
        let packets = multilinkPackets(fixture) {
            fixture.send(kind, from: .host, to: MatchRoomMemberID(rawValue: 2), at: 1)
        }
        check(packets.count == 3, "critical \(kind) uses all three available links")
        check(Set(packets.map(\.linkKind)) == Set(MatchRoomMultilinkLinkKind.allCases),
              "critical \(kind) has one copy per physical room link")
        check(Set(packets.map(\.message.key)).count == 1,
              "critical \(kind) copies share one message identity")
    }

    fixture.setLink(.ethernet, for: multilinkID(2), available: false)
    let twoLinkPackets = multilinkPackets(fixture) {
        fixture.send(.heartbeat, from: .host, to: multilinkID(2), at: 2)
    }
    check(Set(twoLinkPackets.map(\.linkKind)) == [.wifi, .bluetooth],
          "two remaining links are both used after ethernet exits")
    check(fixture.node(2).localAbortReason == nil && fixture.node(2).participatingMatchID == fixture.node(1).participatingMatchID,
          "single-link loss alone does not abort the local match")

    fixture.setLink(.wifi, for: multilinkID(2), available: false)
    let oneLinkPackets = multilinkPackets(fixture) {
        fixture.send(.ready, from: multilinkID(2), to: .host, at: 3)
    }
    check(oneLinkPackets.map(\.linkKind) == [.bluetooth], "the sole remaining bluetooth link is used")

    fixture.setLink(.ethernet, for: multilinkID(2), available: true)
    fixture.setLink(.wifi, for: multilinkID(2), available: true)
    for (offline, expected) in [(Set<MatchRoomMultilinkLinkKind>(), MatchRoomMultilinkLinkKind.ethernet),
                                ([.ethernet], .wifi), ([.ethernet, .wifi], .bluetooth)] {
        for kind in offline { fixture.setLink(kind, for: multilinkID(2), available: false) }
        let logs = multilinkPackets(fixture) {
            fixture.send(.log, from: .host, to: multilinkID(2), at: 4)
            fixture.send(.diagnostic, from: .host, to: multilinkID(2), at: 4)
        }
        check(logs.count == 2 && logs.allSatisfy { $0.linkKind == expected },
              "noncritical traffic selects \(expected) when \(offline) are unavailable")
    }

    let robotBefore = fixture.node(2).robot
    check(robotBefore.connection == .unknown && robotBefore.linkKind == .unknown,
          "unknown robot state is explicit rather than inferred from room links")
    fixture.setRobotReport(for: multilinkID(2), connection: .connected, linkKind: .wifi)
    check(fixture.availableLinks(for: multilinkID(2)) == [.bluetooth],
          "robot wifi report does not recreate a room wifi link")
    fixture.setLink(.bluetooth, for: multilinkID(2), available: false)
    check(fixture.node(2).robot.connection == .connected && fixture.node(2).robot.linkKind == .wifi,
          "room link loss does not overwrite the independent robot report")
}
