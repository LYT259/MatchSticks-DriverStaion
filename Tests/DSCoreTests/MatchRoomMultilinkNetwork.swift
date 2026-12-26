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

enum MatchRoomMultilinkDeliveryOrder: Equatable {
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
    private(set) var hostRunning = true
    var packetsSent: [MatchRoomMultilinkPacket] = []
    var events: [MatchRoomMultilinkNetworkEvent] = []
    var onReadyRequest: ((MatchRoomMemberID, Bool, TimeInterval) -> Void)?
    var onMemberLoss: ((MatchRoomMemberID, String, TimeInterval) -> Void)?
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
        guard hostRunning || (from != .host && to != .host) else {
            events.append(.dropped(message.kind, from, to))
            return
        }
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
            onMemberLoss?(memberID, "allLinksLost", now)
            if hostRunning, activeLinks.values.allSatisfy(\.isEmpty), host.participatingMatchID != nil {
                host.loseSafety("allLinksLost")
                events.append(.safetyStop(.host, "allLinksLost"))
            }
        }
    }

    func poll(at now: TimeInterval) {
        self.now = max(self.now, now)
        guard hostRunning, let host = nodes[.host] else { return }
        var lost: Set<MatchRoomMemberID> = []
        for node in nodes.values where !node.isHost {
            if node.stage == .inRoom {
                let last = node.lastFreshPeerAt[.host] ?? 0
                if now - last >= node.timings.peerTimeout {
                    node.enterReconnect("heartbeatExpired")
                    lost.insert(node.memberID)
                }
            }
            if host.presenceByPeer[node.memberID] == .online {
                let last = host.lastFreshPeerAt[node.memberID] ?? 0
                if now - last >= node.timings.peerTimeout { lost.insert(node.memberID) }
            }
        }
        for memberID in lost.sorted() {
            guard let member = nodes[memberID] else { continue }
            member.enterReconnect("heartbeatExpired")
            host.presenceByPeer[memberID] = .offline
            events.append(.safetyStop(memberID, "heartbeatExpired"))
            onMemberLoss?(memberID, "heartbeatExpired", now)
        }
        if !lost.isEmpty, host.participatingMatchID != nil,
           nodes.values.filter({ !$0.isHost }).allSatisfy({ $0.stage != .inRoom }) {
            host.loseSafety("heartbeatExpired")
            events.append(.safetyStop(.host, "heartbeatExpired"))
        }
    }

    func crashHost(at now: TimeInterval) {
        self.now = max(self.now, now)
        hostRunning = false
        for memberID in activeLinks.keys.sorted() {
            for kind in activeLinks[memberID] ?? [] {
                setLink(kind, for: memberID, available: false)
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
        deliver(packet, at: now)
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
            deliver(packet, at: receivedAt)
            delivered += 1
        }
    }

    private func deliver(_ packet: MatchRoomMultilinkPacket, at now: TimeInterval) {
        guard hostRunning || (packet.from != .host && packet.to != .host) else { return }
        guard availableLinks(between: packet.from, and: packet.to).contains(packet.linkKind) else { return }
        guard let recipient = nodes[packet.to] else { return }
        let acceptedBefore = recipient.acceptedMessageCount
        recipient.receive(packet.message, from: packet.from, on: packet.linkKind, at: now)
        if recipient.isHost, recipient.acceptedMessageCount > acceptedBefore,
           packet.message.kind == .ready, case .readyRequest(let ready) = packet.message.payload {
            onReadyRequest?(packet.from, ready, now)
        }
        processIncident(recipient, at: now)
    }

    private func processIncident(_ node: MatchRoomMultilinkNode, at now: TimeInterval) {
        guard let incident = node.receivedIncident else { return }
        if node.receivedIncidentIsNew { events.append(.localLatch(node.memberID)) }
        if node.isHost { relayIncident(incident, at: now) }
    }

    func relayIncident(_ incident: MatchRoomMultilinkIncident, at now: TimeInterval) {
        guard hostRunning, let host = nodes[.host] else { return }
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
    private var stations: [MatchRoomMemberID: AllianceStation?] = [:]
    private var readyMembers: Set<MatchRoomMemberID> = []
    private var participants: Set<MatchRoomMemberID> = []
    private var phase: String?
    private var nextMatchValue: UInt32 = 1
    private(set) var currentMatchID: MatchRoomMatchID?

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
        for memberID in network.nodes.keys { stations[memberID] = nil }
        network.onReadyRequest = { [weak self] memberID, ready, now in
            self?.hostDidReceiveReady(memberID, ready: ready, at: now)
        }
        network.onMemberLoss = { [weak self] memberID, _, now in
            self?.memberDidLose(memberID, at: now)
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
    func assign(_ memberID: MatchRoomMemberID, to station: AllianceStation?,
                at now: TimeInterval) -> Bool {
        guard network.hostRunning, currentMatchID == nil, network.nodes[memberID] != nil else { return false }
        if let station, stations.contains(where: { $0.key != memberID && $0.value == station }) { return false }
        stations[memberID] = station
        readyMembers.remove(memberID)
        broadcastState(.station, at: now)
        return true
    }

    @discardableResult
    func requestReady(_ memberID: MatchRoomMemberID, ready: Bool,
                      at now: TimeInterval) -> Bool {
        guard let node = network.nodes[memberID], node.stage == .inRoom else { return false }
        if ready {
            guard currentMatchID == nil, assignedStation(memberID) != nil,
                  node.robot.connection == .connected, !node.emergencyLatched else { return false }
            node.localAbortReason = nil
        }
        if node.isHost {
            hostDidReceiveReady(memberID, ready: ready, at: now)
        } else {
            var message = node.makeMessage(.ready, peer: .host, at: now)
            message.payload = .readyRequest(ready)
            network.send(message, from: memberID, to: .host, at: now)
        }
        return true
    }

    @discardableResult
    func startMatch(at now: TimeInterval) -> Bool {
        guard let host = network.nodes[.host], currentMatchID == nil,
              assignedStation(.host) != nil, readyMembers.contains(.host), !host.emergencyLatched else { return false }
        let matchID = MatchRoomMatchID(rawValue: nextMatchValue)
        nextMatchValue = nextMatchValue == .max ? 1 : nextMatchValue + 1
        currentMatchID = matchID
        participants = readyMembers.filter { assignedStation($0) != nil }
        readyMembers.removeAll()
        phase = "countdown"
        broadcastState(.countdown, at: now)
        phase = "auto"
        broadcastState(.matchStart, at: now)
        return true
    }

    func advancePhase(_ newPhase: String, at now: TimeInterval) {
        guard currentMatchID != nil else { return }
        phase = newPhase
        broadcastState(.phase, at: now)
    }

    func returnDisable(_ memberID: MatchRoomMemberID, at now: TimeInterval) {
        guard let node = network.nodes[memberID] else { return }
        node.loseSafety("localDisable")
        if node.stage == .inRoom { _ = requestReady(memberID, ready: false, at: now) }
    }

    func abortMatch(at now: TimeInterval) {
        guard let host = network.nodes[.host], currentMatchID != nil else { return }
        host.loseSafety("abortedByHost")
        participants.removeAll()
        phase = "finished"
        broadcastState(.abort, at: now)
    }

    @discardableResult
    func triggerEmergency(from memberID: MatchRoomMemberID,
                          at now: TimeInterval) -> MatchRoomMultilinkIncident? {
        guard let origin = network.nodes[memberID],
              origin.stage == .inRoom || origin.stage == .waitingReconnect else { return nil }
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

    func prepareMatch() {
        deliverAll()
        for node in nodes {
            setRobotReport(for: node.memberID, connection: .connected, linkKind: .unknown)
        }
        deliverAll()
        for (offset, station) in AllianceStation.allCases.enumerated() {
            _ = assign(MatchRoomMemberID(rawValue: UInt32(offset + 1)), to: station, at: network.now + 0.01)
            deliverAll()
        }
        for index in 1...6 {
            _ = requestReady(MatchRoomMemberID(rawValue: UInt32(index)), ready: true, at: network.now + 0.01)
            deliverAll()
        }
    }

    func exchangeHeartbeat(for memberID: MatchRoomMemberID, at now: TimeInterval) {
        network.send(.heartbeat, from: .host, to: memberID, at: now)
        deliverAll()
        network.send(.heartbeat, from: memberID, to: .host, at: now + 0.1)
        deliverAll()
        network.send(.heartbeat, from: .host, to: memberID, at: now + 0.2)
        deliverAll()
    }

    func poll(at now: TimeInterval) {
        network.poll(at: now)
    }

    @discardableResult
    func reconnect(_ memberID: MatchRoomMemberID, links: Set<MatchRoomMultilinkLinkKind>,
                   at now: TimeInterval) -> Bool {
        guard network.hostRunning, let member = network.nodes[memberID], let host = network.nodes[.host],
              memberID != .host, member.stage == .waitingReconnect, !links.isEmpty else { return false }
        for link in links { network.setLink(link, for: memberID, available: true) }
        member.prepareRejoin()
        readyMembers.remove(memberID)
        participants.remove(memberID)
        host.attachmentByPeer[memberID] = member.attachmentID
        host.lastFreshPeerAt[memberID] = now
        host.presenceByPeer[memberID] = .online
        network.send(.joinAccept, from: .host, to: memberID, at: now)

        for incident in host.incidentHistory {
            var message = host.makeMessage(.emergency, peer: memberID, at: now + 0.02)
            message.payload = .incident(incident)
            network.send(message, from: .host, to: memberID, at: now + 0.02)
        }
        for incident in member.incidentHistory {
            var message = member.makeMessage(.emergency, peer: .host, at: now + 0.03)
            message.payload = .incident(incident)
            network.send(message, from: memberID, to: .host, at: now + 0.03)
        }
        broadcastState(.station, at: now + 0.04)
        return true
    }

    func crashHost(at now: TimeInterval) {
        network.crashHost(at: now)
    }

    func deliverAll(order: MatchRoomMultilinkDeliveryOrder = .scheduled) {
        network.deliverAll(order: order)
    }

    func deliverFirst(where predicate: (MatchRoomMultilinkPacket) -> Bool,
                      at now: TimeInterval) -> MatchRoomMultilinkPacket? {
        network.deliverFirst(where: predicate, at: now)
    }

    private func assignedStation(_ memberID: MatchRoomMemberID) -> AllianceStation? {
        stations[memberID] ?? nil
    }

    private func hostDidReceiveReady(_ memberID: MatchRoomMemberID, ready: Bool, at now: TimeInterval) {
        guard let node = network.nodes[memberID] else { return }
        if ready {
            guard currentMatchID == nil, assignedStation(memberID) != nil,
                  node.robot.connection == .connected, !node.emergencyLatched else { return }
            readyMembers.insert(memberID)
        } else {
            readyMembers.remove(memberID)
        }
        broadcastState(.ready, at: now)
    }

    private func memberDidLose(_ memberID: MatchRoomMemberID, at now: TimeInterval) {
        readyMembers.remove(memberID)
        participants.remove(memberID)
        if network.hostRunning { broadcastState(.safetyState, at: now) }
    }

    private func broadcastState(_ kind: MatchRoomMultilinkMessageKind, at now: TimeInterval) {
        guard let host = network.nodes[.host] else { return }
        host.revision &+= 1
        host.stateFingerprint = "\(host.revision):\(currentMatchID?.rawValue ?? 0):\(phase ?? "lobby")"
        host.station = stations[.host] ?? nil
        host.isReady = readyMembers.contains(.host)
        host.currentParticipants = participants
        host.currentPhase = phase
        host.participatingMatchID = host.localAbortReason == nil && participants.contains(.host) ? currentMatchID : nil
        let assignments = nodes.map {
            MatchRoomMultilinkStationAssignment(memberID: $0.memberID, station: stations[$0.memberID] ?? nil)
        }
        let state = MatchRoomMultilinkStatePayload(revision: host.revision, fingerprint: host.stateFingerprint,
                                                    matchID: currentMatchID, assignments: assignments,
                                                    readyMembers: readyMembers.sorted(),
                                                    participants: participants.sorted(), phase: phase)
        let recipients = nodes.filter { !$0.isHost && ($0.stage == .inRoom || $0.stage == .joining) }
        for recipient in recipients {
            var message = host.makeMessage(kind, peer: recipient.memberID, at: now)
            message.matchID = currentMatchID
            message.payload = .state(state)
            network.send(message, from: .host, to: recipient.memberID, at: now)
        }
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
