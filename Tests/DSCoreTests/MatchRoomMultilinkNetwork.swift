import Foundation
import DSCore

struct MatchRoomMultilinkPacket: Hashable, Sendable {
    var id: Int
    var message: MatchRoomMultilinkMessage
    var from: MatchRoomMemberID
    var to: MatchRoomMemberID
    var linkKind: MatchRoomMultilinkLinkKind
    var deliverAt: TimeInterval
}

enum MatchRoomMultilinkDeliveryOrder {
    case scheduled
    case reverse
}

enum MatchRoomMultilinkNetworkEvent: Hashable, Sendable {
    case queued(MatchRoomMultilinkMessageKind, MatchRoomMemberID, MatchRoomMemberID, MatchRoomMultilinkLinkKind)
    case dropped(MatchRoomMultilinkMessageKind, MatchRoomMemberID, MatchRoomMemberID)
    case safetyStop(MatchRoomMemberID, String)
    case localLatch(MatchRoomMemberID)
}

private struct MatchRoomMultilinkRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

final class MatchRoomMultilinkNetwork {
    let roomID: MatchRoomID
    private(set) var nodes: [MatchRoomMemberID: MatchRoomMultilinkNode] = [:]
    private(set) var activeLinks: [MatchRoomMemberID: Set<MatchRoomMultilinkLinkKind>] = [:]
    var packetsSent: [MatchRoomMultilinkPacket] = []
    var events: [MatchRoomMultilinkNetworkEvent] = []
    private(set) var now: TimeInterval = 0

    private var queue: [MatchRoomMultilinkPacket] = []
    private var nextPacketID = 0
    private var random: MatchRoomMultilinkRandom

    init(roomID: MatchRoomID, seed: UInt64) {
        self.roomID = roomID
        self.random = MatchRoomMultilinkRandom(seed: seed)
    }

    var queuedPackets: [MatchRoomMultilinkPacket] { queue }

    func register(_ node: MatchRoomMultilinkNode,
                  links: Set<MatchRoomMultilinkLinkKind> = []) {
        nodes[node.memberID] = node
        if let host = nodes[.host] {
            if node.isHost {
                for existing in nodes.values where !existing.isHost {
                    existing.membershipByPeer[.host] = node.membershipID
                    existing.attachmentByPeer[.host] = node.attachmentID
                    node.membershipByPeer[existing.memberID] = existing.membershipID
                    node.attachmentByPeer[existing.memberID] = existing.attachmentID
                }
            } else {
                host.membershipByPeer[node.memberID] = node.membershipID
                host.attachmentByPeer[node.memberID] = node.attachmentID
                node.membershipByPeer[.host] = host.membershipID
                node.attachmentByPeer[.host] = host.attachmentID
            }
        }
        for existing in nodes.values where existing.memberID != node.memberID {
            existing.membershipByPeer[node.memberID] = existing.membershipByPeer[node.memberID] ?? node.membershipID
            node.membershipByPeer[existing.memberID] = node.membershipByPeer[existing.memberID] ?? existing.membershipID
        }
        if !node.isHost {
            activeLinks[node.memberID] = links
            for kind in links { updateLink(member: node.memberID, kind: kind, available: true) }
        }
    }

    @discardableResult
    func send(_ kind: MatchRoomMultilinkMessageKind, from: MatchRoomMemberID,
              to: MatchRoomMemberID, at now: TimeInterval) -> MatchRoomMultilinkMessage? {
        guard let sender = nodes[from], nodes[to] != nil else { return nil }
        let message = sender.makeMessage(kind, peer: to, at: now)
        send(message, from: from, to: to, at: now)
        return message
    }

    func send(_ message: MatchRoomMultilinkMessage, from: MatchRoomMemberID,
              to: MatchRoomMemberID, at now: TimeInterval) {
        let available = availableLinks(between: from, and: to)
        let selected: [MatchRoomMultilinkLinkKind]
        if message.kind.isCritical {
            selected = available.sorted { $0.priority < $1.priority }
        } else if let first = available.min(by: { $0.priority < $1.priority }) {
            selected = [first]
        } else {
            selected = []
        }
        guard !selected.isEmpty else {
            events.append(.dropped(message.kind, from, to))
            return
        }
        for link in selected {
            nextPacketID += 1
            let jitter = Double(random.next() % 500) / 100_000
            let packet = MatchRoomMultilinkPacket(id: nextPacketID, message: message, from: from, to: to,
                                                  linkKind: link, deliverAt: now + baseDelay(link) + jitter)
            queue.append(packet)
            packetsSent.append(packet)
            events.append(.queued(message.kind, from, to, link))
        }
    }

    func availableLinks(between first: MatchRoomMemberID,
                        and second: MatchRoomMemberID) -> Set<MatchRoomMultilinkLinkKind> {
        if first == .host, second != .host { return activeLinks[second] ?? [] }
        if second == .host, first != .host { return activeLinks[first] ?? [] }
        return []
    }

    func setLink(_ kind: MatchRoomMultilinkLinkKind, for memberID: MatchRoomMemberID,
                 available: Bool) {
        guard memberID != .host, let member = nodes[memberID], let host = nodes[.host] else { return }
        var links = activeLinks[memberID] ?? []
        let changed = available ? links.insert(kind).inserted : links.remove(kind) != nil
        guard changed else { return }
        activeLinks[memberID] = links
        updateLink(member: memberID, kind: kind, available: available)

        if !available, links.isEmpty {
            member.enterReconnect("allLinksLost")
            member.presenceByPeer[.host] = .unknown
            host.presenceByPeer[memberID] = .offline
            events.append(.safetyStop(memberID, "allLinksLost"))
            if activeLinks.values.allSatisfy(\.isEmpty), host.participatingMatchID != nil {
                host.loseSafety("allLinksLost")
                events.append(.safetyStop(.host, "allLinksLost"))
            }
        }
    }

    @discardableResult
    func deliverFirst(where predicate: (MatchRoomMultilinkPacket) -> Bool,
                      at now: TimeInterval) -> MatchRoomMultilinkPacket? {
        let candidates = queue.indices.filter { predicate(queue[$0]) }
        guard let index = candidates.min(by: { queue[$0].deliverAt == queue[$1].deliverAt
            ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt }) else { return nil }
        let packet = queue.remove(at: index)
        self.now = max(self.now, now)
        guard availableLinks(between: packet.from, and: packet.to).contains(packet.linkKind) else { return packet }
        if let recipient = nodes[packet.to] {
            recipient.receive(packet.message, from: packet.from, on: packet.linkKind, at: now)
            processIncident(recipient, at: now)
        }
        return packet
    }

    func deliverAll(order: MatchRoomMultilinkDeliveryOrder = .scheduled) {
        let reverseDeliveryTime = max(now, queue.map(\.deliverAt).max() ?? now)
        var delivered = 0
        while !queue.isEmpty {
            precondition(delivered < 100_000, "unbounded simulated delivery")
            let index: Int
            switch order {
            case .scheduled:
                index = queue.indices.min { queue[$0].deliverAt == queue[$1].deliverAt
                    ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt } ?? 0
            case .reverse:
                index = queue.indices.max { queue[$0].deliverAt == queue[$1].deliverAt
                    ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt } ?? 0
            }
            let packet = queue.remove(at: index)
            let receivedAt = order == .reverse ? reverseDeliveryTime : max(now, packet.deliverAt)
            now = receivedAt
            guard availableLinks(between: packet.from, and: packet.to).contains(packet.linkKind) else { continue }
            if let recipient = nodes[packet.to] {
                recipient.receive(packet.message, from: packet.from, on: packet.linkKind, at: receivedAt)
                processIncident(recipient, at: receivedAt)
            }
            delivered += 1
        }
    }

    private func processIncident(_ node: MatchRoomMultilinkNode, at now: TimeInterval) {
        guard let incident = node.receivedIncident else { return }
        if node.receivedIncidentIsNew { events.append(.localLatch(node.memberID)) }
        if node.isHost { relayIncident(incident, at: now) }
    }

    func relayIncident(_ incident: MatchRoomMultilinkIncident, at now: TimeInterval) {
        guard let host = nodes[.host] else { return }
        let recipients = nodes.values.filter { !$0.isHost && $0.stage == .inRoom }.sorted { $0.memberID < $1.memberID }
        for recipient in recipients {
            var message = host.makeMessage(.emergency, peer: recipient.memberID, at: now)
            message.payload = .incident(incident)
            send(message, from: .host, to: recipient.memberID, at: now)
        }
    }

    private func updateLink(member: MatchRoomMemberID, kind: MatchRoomMultilinkLinkKind,
                            available: Bool) {
        guard let memberNode = nodes[member], let host = nodes[.host] else { return }
        memberNode.roomLinks.removeAll { $0.peer == .host && $0.kind == kind }
        host.roomLinks.removeAll { $0.peer == member && $0.kind == kind }
        if available {
            memberNode.roomLinks.append(MatchRoomMultilinkLinkStatus(peer: .host, kind: kind, available: true))
            host.roomLinks.append(MatchRoomMultilinkLinkStatus(peer: member, kind: kind, available: true))
        }
    }

    private func baseDelay(_ link: MatchRoomMultilinkLinkKind) -> TimeInterval {
        switch link {
        case .ethernet: return 0.01
        case .wifi: return 0.03
        case .bluetooth: return 0.08
        }
    }
}

final class MatchRoomMultilinkSixNodeFixture {
    let network: MatchRoomMultilinkNetwork

    init(seed: UInt64 = 1) {
        let roomID = MatchRoomID(rawValue: 0x1223_3445_5667_7889)
        network = MatchRoomMultilinkNetwork(roomID: roomID, seed: seed)
        let host = Self.makeNode(roomID: roomID, index: 1, stage: .inRoom)
        network.register(host)
        for index in 2...6 {
            let member = Self.makeNode(roomID: roomID, index: index, stage: .joining)
            network.register(member, links: Set(MatchRoomMultilinkLinkKind.allCases))
            host.lastFreshPeerAt[member.memberID] = 0
            host.presenceByPeer[member.memberID] = .online
            network.send(.joinAccept, from: .host, to: member.memberID, at: 0)
        }
    }

    var nodes: [MatchRoomMultilinkNode] {
        network.nodes.values.sorted { $0.memberID < $1.memberID }
    }

    func node(_ index: Int) -> MatchRoomMultilinkNode {
        network.nodes[MatchRoomMemberID(rawValue: UInt32(index))]!
    }

    func availableLinks(for memberID: MatchRoomMemberID) -> Set<MatchRoomMultilinkLinkKind> {
        network.availableLinks(between: .host, and: memberID)
    }

    func send(_ kind: MatchRoomMultilinkMessageKind, from: MatchRoomMemberID,
              to: MatchRoomMemberID, at now: TimeInterval) {
        network.send(kind, from: from, to: to, at: now)
    }

    func setLink(_ kind: MatchRoomMultilinkLinkKind, for memberID: MatchRoomMemberID,
                 available: Bool) {
        network.setLink(kind, for: memberID, available: available)
    }

    @discardableResult
    func triggerEmergency(from memberID: MatchRoomMemberID,
                          at now: TimeInterval) -> MatchRoomMultilinkIncident? {
        guard let origin = network.nodes[memberID], origin.stage == .inRoom else { return nil }
        let incident = origin.makeIncident()
        if origin.applyEmergency(incident) { network.events.append(.localLatch(memberID)) }
        if origin.isHost {
            network.relayIncident(incident, at: now)
        } else {
            var message = origin.makeMessage(.emergency, peer: .host, at: now)
            message.payload = .incident(incident)
            network.send(message, from: memberID, to: .host, at: now)
        }
        return incident
    }

    func setRobotReport(for memberID: MatchRoomMemberID, connection: MatchRoomMultilinkConnection,
                        linkKind: MatchRoomMultilinkRobotLinkKind) {
        guard let node = network.nodes[memberID] else { return }
        node.robot = MatchRoomMultilinkRobotReport(connection: connection, linkKind: linkKind,
                                                  evidence: "localDirect")
        if node.stage == .inRoom {
            network.send(.safetyState, from: memberID, to: .host, at: network.now)
        }
    }

    func deliverAll(order: MatchRoomMultilinkDeliveryOrder = .scheduled) {
        network.deliverAll(order: order)
    }

    func deliverFirst(where predicate: (MatchRoomMultilinkPacket) -> Bool,
                      at now: TimeInterval) -> MatchRoomMultilinkPacket? {
        network.deliverFirst(where: predicate, at: now)
    }
}

private extension MatchRoomMultilinkSixNodeFixture {
    static func makeNode(roomID: MatchRoomID, index: Int,
                         stage: MatchRoomMultilinkStage) -> MatchRoomMultilinkNode {
        let os: MatchRoomMultilinkOS
        switch index {
        case 1: os = MatchRoomMultilinkOS(family: "macOS", version: "26.2", distribution: nil)
        case 2: os = MatchRoomMultilinkOS(family: "windows", version: "10.0.19045", distribution: nil)
        case 3: os = MatchRoomMultilinkOS(family: "windows", version: "10.0.26200", distribution: nil)
        case 4: os = MatchRoomMultilinkOS(family: "linux", version: "6.17.0", distribution: "Ubuntu")
        case 5: os = MatchRoomMultilinkOS(family: "macOS", version: "15.7", distribution: nil)
        default: os = MatchRoomMultilinkOS(family: "linux", version: "unknown", distribution: nil)
        }
        let uuid = String(format: "00000000-0000-4000-8000-%012x", index)
        let device = MatchRoomMultilinkDevice(deviceID: uuid, displayName: "Driver \(index)", os: os)
        let membership = String(format: "10000000-0000-4000-8000-%012x", index)
        return MatchRoomMultilinkNode(roomID: roomID,
                                      memberID: MatchRoomMemberID(rawValue: UInt32(index)),
                                      membershipID: membership, device: device, stage: stage)
    }
}
