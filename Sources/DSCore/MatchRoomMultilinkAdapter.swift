import Foundation

public enum MatchRoomMultilinkWriteOutcome: Sendable, Hashable {
    case completed
    case failed(String)
}

public protocol MatchRoomMultilinkLinkConnection: AnyObject {
    var onFrame: ((Data) -> Void)? { get set }
    var onClose: ((String) -> Void)? { get set }
    func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void)
    func close()
}

/// P3 适配器在单把内部状态锁内原子采集的只读投影快照。
/// 全程零写入、不调用 `poll`，保证时钟读数 `now`、权威状态、本机与对端快照、路径快照、终结状态与显示名目录来自同一瞬间。
/// `now` 为适配器单调时钟读数，仅用于在线性与时效判定，绝不能作为 Unix 墙钟时间戳输出。
public struct MatchRoomMultilinkProjectionSnapshot: Sendable, Equatable {
    public enum Role: String, Hashable, Sendable {
        case host
        case member
    }

    public let role: Role
    public let roomID: MatchRoomID?
    public let roomCode: MatchRoomCode
    public let localMemberID: MatchRoomMemberID?
    public let now: TimeInterval
    public let timings: MatchRoomMultilinkAggregator.Timings
    public let confirmedState: MatchRoomMultilinkProtocol.State?
    public let localSnapshot: MatchRoomMultilinkPeerSnapshot?
    public let peerSnapshots: [MatchRoomMemberID: MatchRoomMultilinkPeerSnapshot]
    public let pathSnapshots: [MatchRoomMemberID: [MatchRoomMultilinkPath.Snapshot]]
    public let terminationReason: MatchRoomMultilinkAbortReason?
    public var terminated: Bool { terminationReason != nil }
    public let isStopped: Bool
    public let localDisplayName: String?
    public let memberDisplayNames: [MatchRoomMemberID: String]

    public init(role: Role,
                roomID: MatchRoomID?,
                roomCode: MatchRoomCode,
                localMemberID: MatchRoomMemberID?,
                now: TimeInterval,
                timings: MatchRoomMultilinkAggregator.Timings,
                confirmedState: MatchRoomMultilinkProtocol.State?,
                localSnapshot: MatchRoomMultilinkPeerSnapshot?,
                peerSnapshots: [MatchRoomMemberID: MatchRoomMultilinkPeerSnapshot],
                pathSnapshots: [MatchRoomMemberID: [MatchRoomMultilinkPath.Snapshot]],
                terminationReason: MatchRoomMultilinkAbortReason?,
                isStopped: Bool,
                localDisplayName: String? = nil,
                memberDisplayNames: [MatchRoomMemberID: String] = [:]) {
        self.role = role
        self.roomID = roomID
        self.roomCode = roomCode
        self.localMemberID = localMemberID
        self.now = now
        self.timings = timings
        self.confirmedState = confirmedState
        self.localSnapshot = localSnapshot
        self.peerSnapshots = peerSnapshots
        self.pathSnapshots = pathSnapshots
        self.terminationReason = terminationReason
        self.isStopped = isStopped
        self.localDisplayName = localDisplayName
        self.memberDisplayNames = memberDisplayNames
    }

    public func peerSnapshot(for memberID: MatchRoomMemberID) -> MatchRoomMultilinkPeerSnapshot? {
        peerSnapshots[memberID]
    }

    public func pathSnapshots(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot] {
        pathSnapshots[memberID] ?? []
    }
}

private final class MatchRoomMultilinkAdapterEndpoint {
    let connection: any MatchRoomMultilinkLinkConnection
    let kind: MatchRoomMultilinkPath.Kind
    let instanceID: UInt64
    var link: MatchRoomMultilinkPath.LinkID?
    var pending: [MatchRoomMultilinkAdapterWrite] = []
    var active: MatchRoomMultilinkAdapterWrite?
    var nextWriteToken: UInt64 = 1
    var closing = false

    init(connection: any MatchRoomMultilinkLinkConnection, kind: MatchRoomMultilinkPath.Kind, instanceID: UInt64) {
        self.connection = connection
        self.kind = kind
        self.instanceID = instanceID
    }
}

private struct MatchRoomMultilinkAdapterWrite {
    let data: Data
    let outboundID: UInt64?
    let memberID: MatchRoomMemberID?
    let closeAfter: Bool
}

private enum MatchRoomMultilinkAdapterAction {
    case write(MatchRoomMultilinkAdapterEndpoint, MatchRoomMultilinkAdapterWrite, UInt64)
    case retire(MatchRoomMultilinkAdapterEndpoint)
}

private struct MatchRoomMultilinkAdapterAssociation {
    let endpoint: MatchRoomMultilinkAdapterEndpoint
    let link: MatchRoomMultilinkPath.LinkID
    let replaced: [(identity: ObjectIdentifier, endpoint: MatchRoomMultilinkAdapterEndpoint,
                    link: MatchRoomMultilinkPath.LinkID)]
}

private final class MatchRoomMultilinkAdapterEngine: @unchecked Sendable {
    var aggregator: MatchRoomMultilinkAggregator?
    private var effectsCallback: (([MatchRoomMultilinkEffect]) -> Void)?
    var onEffects: (([MatchRoomMultilinkEffect]) -> Void)? {
        get {
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            return effectsCallback
        }
        set {
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            effectsCallback = newValue
        }
    }
    var onDetach: ((inout MatchRoomMultilinkAggregator?) -> [MatchRoomMultilinkEffect])?
    var onOutboundSettled: ((MatchRoomMemberID, inout MatchRoomMultilinkAggregator?) -> [MatchRoomMultilinkEffect])?
    let now: () -> TimeInterval

    private let deliveryLock = NSRecursiveLock()
    private let rawLimits: MatchRoomMultilinkPath.Limits
    private let lock = NSLock()
    private let requiresUniqueInstances: Bool
    private var stopped = false
    private var endpoints: [ObjectIdentifier: MatchRoomMultilinkAdapterEndpoint] = [:]
    private var links: [MatchRoomMultilinkPath.LinkID: ObjectIdentifier] = [:]
    private var highestInstances: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
    private var pendingRetirements: [MatchRoomMultilinkPath.LinkID:
        [(identity: ObjectIdentifier, endpoint: MatchRoomMultilinkAdapterEndpoint,
          link: MatchRoomMultilinkPath.LinkID)]] = [:]
    private var actions: [MatchRoomMultilinkAdapterAction] = []
    private var delivered: [MatchRoomMultilinkEffect] = []

    init(aggregator: MatchRoomMultilinkAggregator?, rawLimits: MatchRoomMultilinkPath.Limits,
         now: @escaping () -> TimeInterval = { MatchRoomSystemClock().now() }) {
        self.aggregator = aggregator
        self.rawLimits = rawLimits
        self.now = now
        requiresUniqueInstances = aggregator?.localMemberID != .host
    }

    func read<T>(_ body: (MatchRoomMultilinkAggregator?) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(aggregator)
    }

    @discardableResult
    func perform<T>(_ body: (inout MatchRoomMultilinkAggregator?) -> (T, [MatchRoomMultilinkEffect])) -> T {
        deliveryLock.lock()
        defer { deliveryLock.unlock() }
        lock.lock()
        actions = []
        delivered = []
        var core = aggregator
        let (result, effects) = body(&core)
        aggregator = core
        applyLocked(effects)
        for endpoint in endpoints.values { pumpLocked(endpoint) }
        let actions = self.actions
        let effectsToDeliver = delivered
        self.actions = []
        self.delivered = []
        lock.unlock()
        if !effectsToDeliver.isEmpty { onEffects?(effectsToDeliver) }
        for action in actions {
            switch action {
            case .write(let endpoint, let write, let token):
                guard self.canWrite(endpoint, token: token) else { continue }
                endpoint.connection.write(write.data) { [weak self, weak endpoint] outcome in
                    guard let self, let endpoint else { return }
                    self.complete(endpoint, token: token, outcome: outcome)
                }
            case .retire(let endpoint):
                endpoint.connection.close()
            }
        }
        return result
    }

    private func canWrite(_ endpoint: MatchRoomMultilinkAdapterEndpoint, token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return endpoints[ObjectIdentifier(endpoint.connection)] === endpoint
            && endpoint.nextWriteToken == token &+ 1 && endpoint.active != nil
    }

    func attach(_ connection: any MatchRoomMultilinkLinkConnection, kind: MatchRoomMultilinkPath.Kind,
                instanceID: UInt64, at now: TimeInterval,
                prepare: (inout MatchRoomMultilinkAggregator?, MatchRoomMultilinkAdapterEndpoint)
                    -> [MatchRoomMultilinkEffect]) {
        guard instanceID != 0, now.isFinite, !isStopped else {
            connection.close()
            return
        }
        perform { [weak self] core in
            guard let self else { return ((), []) }
            let identity = ObjectIdentifier(connection)
            guard self.endpoints[identity] == nil else { return ((), []) }
            let endpoint = MatchRoomMultilinkAdapterEndpoint(connection: connection, kind: kind, instanceID: instanceID)
            guard !self.stopped else {
                self.actions.append(.retire(endpoint))
                return ((), [])
            }
            guard !self.requiresUniqueInstances || instanceID > self.highestInstances[kind] ?? 0 else {
                self.actions.append(.retire(endpoint))
                return ((), [])
            }
            if self.requiresUniqueInstances { self.highestInstances[kind] = instanceID }
            self.endpoints[identity] = endpoint
            connection.onFrame = { [weak self, weak endpoint] data in
                guard let self, let endpoint else { return }
                self.receive(data, from: endpoint)
            }
            connection.onClose = { [weak self, weak endpoint] reason in
                guard let self, let endpoint else { return }
                self.drop(endpoint, reason: reason)
            }
            return ((), prepare(&core, endpoint))
        }
    }

    var receiveFrame: ((Data, MatchRoomMultilinkAdapterEndpoint, inout MatchRoomMultilinkAggregator?)
        -> [MatchRoomMultilinkEffect])?

    private func receive(_ data: Data, from endpoint: MatchRoomMultilinkAdapterEndpoint) {
        perform { [weak self] core in
            guard let self, self.endpoints[ObjectIdentifier(endpoint.connection)] === endpoint,
                  !endpoint.closing, let receiveFrame = self.receiveFrame else { return ((), []) }
            let effects = receiveFrame(data, endpoint, &core)
            self.confirmRetirement(on: endpoint, effects: effects)
            return ((), effects)
        }
    }

    private func drop(_ endpoint: MatchRoomMultilinkAdapterEndpoint, reason: String) {
        perform { [weak self] core in
            guard let self else { return ((), []) }
            return ((), self.removeLocked(endpoint, reason: reason, core: &core))
        }
    }

    func associateLocked(_ endpoint: MatchRoomMultilinkAdapterEndpoint, memberID: MatchRoomMemberID,
                         at now: TimeInterval, core: inout MatchRoomMultilinkAggregator) -> MatchRoomMultilinkAdapterAssociation? {
        var aggregator = core
        let id = MatchRoomMultilinkPath.LinkID(memberID: memberID, kind: endpoint.kind, instanceID: endpoint.instanceID)
        guard endpoint.link == nil || endpoint.link == id, !endpoint.closing else { return nil }
        let replaced = aggregator.availableLinks(for: memberID).filter {
            $0.kind == endpoint.kind && $0 != id
        }
        guard aggregator.registerLink(id, at: now) else { return nil }
        core = aggregator
        var retired: [(identity: ObjectIdentifier, endpoint: MatchRoomMultilinkAdapterEndpoint,
                       link: MatchRoomMultilinkPath.LinkID)] = []
        for old in replaced {
            if let identity = links.removeValue(forKey: old), let previous = endpoints[identity] {
                previous.link = nil
                retired.append((identity, previous, old))
            }
        }
        if let previous = endpoint.link { links.removeValue(forKey: previous) }
        endpoint.link = id
        links[id] = ObjectIdentifier(endpoint.connection)
        return MatchRoomMultilinkAdapterAssociation(endpoint: endpoint, link: id, replaced: retired)
    }

    func commit(_ association: MatchRoomMultilinkAdapterAssociation) {
        if !requiresUniqueInstances, !association.replaced.isEmpty {
            var replaced = association.replaced
            for old in association.replaced {
                replaced += pendingRetirements.removeValue(forKey: old.link) ?? []
            }
            pendingRetirements[association.link] = replaced
            return
        }
        for old in association.replaced where endpoints[old.identity] === old.endpoint {
            closeLocked(old.endpoint)
        }
    }

    private func confirmRetirement(on endpoint: MatchRoomMultilinkAdapterEndpoint,
                                   effects: [MatchRoomMultilinkEffect]) {
        guard effects.contains(where: {
            if case .accepted = $0 { return true }
            return false
        }), let link = endpoint.link, let replaced = pendingRetirements.removeValue(forKey: link) else { return }
        for old in replaced { closeLocked(old.endpoint) }
    }

    func rollback(_ association: MatchRoomMultilinkAdapterAssociation) {
        let endpoint = association.endpoint
        if let previous = endpoint.link { links.removeValue(forKey: previous) }
        endpoint.link = nil
        for old in association.replaced where endpoints[old.identity] === old.endpoint {
            old.endpoint.link = old.link
            links[old.link] = old.identity
        }
    }

    func enqueueRawLocked(_ data: Data, on endpoint: MatchRoomMultilinkAdapterEndpoint, closeAfter: Bool = false) {
        guard !endpoint.closing else { return }
        if closeAfter {
            endpoint.closing = true
            endpoint.connection.onFrame = nil
        }
        let bytes = endpoint.pending.reduce(0) { $0 + $1.data.count }
        guard endpoint.pending.count < rawLimits.maxFrames, bytes + data.count <= rawLimits.maxBytes else {
            closeLocked(endpoint)
            return
        }
        endpoint.pending.append(MatchRoomMultilinkAdapterWrite(data: data, outboundID: nil, memberID: nil, closeAfter: closeAfter))
    }

    func rejectLocked(_ reason: String, on endpoint: MatchRoomMultilinkAdapterEndpoint) -> MatchRoomMultilinkEffect {
        .rejected(reason)
    }

    private func takeRetirements(for endpoint: MatchRoomMultilinkAdapterEndpoint,
                                 link: MatchRoomMultilinkPath.LinkID?)
        -> [(identity: ObjectIdentifier, endpoint: MatchRoomMultilinkAdapterEndpoint,
             link: MatchRoomMultilinkPath.LinkID)] {
        var replacements = link.flatMap { pendingRetirements.removeValue(forKey: $0) } ?? []
        let orphanedKeys = pendingRetirements.keys.filter { key in
            pendingRetirements[key]?.contains(where: { $0.endpoint === endpoint }) == true
        }
        for key in orphanedKeys {
            let replaced = pendingRetirements.removeValue(forKey: key) ?? []
            replacements += replaced.filter { $0.endpoint !== endpoint }
        }
        return replacements
    }

    func closeLocked(_ endpoint: MatchRoomMultilinkAdapterEndpoint) {
        endpoint.closing = true
        guard endpoints.removeValue(forKey: ObjectIdentifier(endpoint.connection)) != nil else { return }
        let replacements = takeRetirements(for: endpoint, link: endpoint.link)
        if let link = endpoint.link { links.removeValue(forKey: link) }
        endpoint.link = nil
        endpoint.pending = []
        endpoint.active = nil
        endpoint.connection.onFrame = nil
        endpoint.connection.onClose = nil
        actions.append(.retire(endpoint))
        for old in replacements { closeLocked(old.endpoint) }
    }

    func removeLocked(_ endpoint: MatchRoomMultilinkAdapterEndpoint, reason: String,
                      core: inout MatchRoomMultilinkAggregator?) -> [MatchRoomMultilinkEffect] {
        endpoint.closing = true
        guard endpoints.removeValue(forKey: ObjectIdentifier(endpoint.connection)) != nil else { return [] }
        let replacements = takeRetirements(for: endpoint, link: endpoint.link)
        let link = endpoint.link
        if let link { links.removeValue(forKey: link) }
        endpoint.link = nil
        endpoint.pending = []
        endpoint.active = nil
        endpoint.connection.onFrame = nil
        endpoint.connection.onClose = nil
        actions.append(.retire(endpoint))
        for old in replacements { closeLocked(old.endpoint) }
        var effects: [MatchRoomMultilinkEffect] = []
        if var aggregator = core {
            if let link {
                aggregator.removeLink(link, at: now())
                effects += aggregator.poll(at: now())
            }
            core = aggregator
        }
        if let onDetach { effects += onDetach(&core) }
        return effects
    }

    var isStoppedLocked: Bool { stopped }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    var activeConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return endpoints.count
    }

    var connectionCount: Int { endpoints.count }

    func bluetoothConnections() -> [MatchRoomBluetoothMultilinkConnection] {
        lock.lock()
        defer { lock.unlock() }
        return endpoints.values.compactMap { $0.connection as? MatchRoomBluetoothMultilinkConnection }
    }

    func removePeerConnections(_ memberID: MatchRoomMemberID) {
        for endpoint in Array(endpoints.values) where endpoint.link?.memberID == memberID {
            closeLocked(endpoint)
        }
    }

    func forEachEndpoint(_ body: (MatchRoomMultilinkAdapterEndpoint) -> Void) {
        for endpoint in endpoints.values.sorted(by: {
            if $0.kind != $1.kind { return $0.kind.priority < $1.kind.priority }
            return $0.instanceID < $1.instanceID
        }) { body(endpoint) }
    }

    private func applyLocked(_ effects: [MatchRoomMultilinkEffect]) {
        var index = 0
        var pending = effects
        var polls = 0
        while index < pending.count {
            let effect = pending[index]
            index += 1
            delivered.append(effect)
            switch effect {
            case .enqueue(let outbound):
                guard let identity = links[outbound.link], let endpoint = endpoints[identity] else {
                    if var aggregator = self.aggregator {
                        pending += aggregator.failOutbound(outbound.id, at: now(), reason: "transportLink")
                        self.aggregator = aggregator
                    }
                    continue
                }
                endpoint.pending.append(MatchRoomMultilinkAdapterWrite(data: outbound.encoded,
                    outboundID: outbound.id, memberID: outbound.link.memberID, closeAfter: false))
            case .linkDown(let id, _):
                if let identity = links[id], let endpoint = endpoints[identity] {
                    closeLocked(endpoint)
                }
            default:
                break
            }
            if index == pending.count, polls < MatchRoomProtocol.maxMembers * MatchRoomMultilinkPath.Kind.allCases.count {
                polls += 1
                if var aggregator = self.aggregator {
                    let more = aggregator.poll(at: now())
                    self.aggregator = aggregator
                    pending += more
                }
            }
        }
    }

    private func pumpLocked(_ endpoint: MatchRoomMultilinkAdapterEndpoint) {
        guard endpoint.active == nil, !endpoint.pending.isEmpty else { return }
        let write = endpoint.pending.removeFirst()
        endpoint.active = write
        let token = endpoint.nextWriteToken
        endpoint.nextWriteToken &+= 1
        actions.append(.write(endpoint, write, token))
    }

    private func complete(_ endpoint: MatchRoomMultilinkAdapterEndpoint, token: UInt64,
                          outcome: MatchRoomMultilinkWriteOutcome) {
        perform { [weak self] core in
            guard let self, self.endpoints[ObjectIdentifier(endpoint.connection)] === endpoint,
                  endpoint.nextWriteToken == token &+ 1, let active = endpoint.active else { return ((), []) }
            endpoint.active = nil
            switch outcome {
            case .completed:
                if active.closeAfter {
                    self.closeLocked(endpoint)
                    return ((), [])
                }
                var effects: [MatchRoomMultilinkEffect] = []
                if let id = active.outboundID, var aggregator = core {
                    aggregator.completeOutbound(id, at: self.now())
                    if let memberID = active.memberID {
                        var optionalCore: MatchRoomMultilinkAggregator? = aggregator
                        effects += self.onOutboundSettled?(memberID, &optionalCore) ?? []
                        core = optionalCore
                    } else {
                        core = aggregator
                    }
                }
                return ((), effects)
            case .failed(let reason):
                var effects: [MatchRoomMultilinkEffect] = []
                if let id = active.outboundID, var aggregator = core {
                    effects += aggregator.failOutbound(id, at: self.now(), reason: reason)
                    core = aggregator
                }
                effects += self.removeLocked(endpoint, reason: reason, core: &core)
                if let memberID = active.memberID {
                    effects += self.onOutboundSettled?(memberID, &core) ?? []
                }
                return ((), effects)
            }
        }
    }

    func closeAll() {
        perform { [weak self] core in
            guard let self else { return ((), []) }
            self.stopped = true
            let endpoints = self.endpoints
            var effects: [MatchRoomMultilinkEffect] = []
            for endpoint in endpoints.values { effects += self.removeLocked(endpoint, reason: "stopped", core: &core) }
            return ((), effects)
        }
    }
}

public final class MatchRoomMultilinkHostAdapter: @unchecked Sendable {
    private struct HandshakeReceipt {
        let request: Data
        let response: MatchRoomMultilinkProtocol.Message
        let memberID: MatchRoomMemberID
        let attachmentID: UInt64
    }

    public let roomID: MatchRoomID
    public let roomCode: MatchRoomCode
    public let timings: MatchRoomMultilinkAggregator.Timings
    public let localDisplayName: String?
    private let engine: MatchRoomMultilinkAdapterEngine

    private var handshakeReceipts: [MatchRoomMultilinkProtocol.MessageKey: HandshakeReceipt] = [:]
    private var memberDisplayNames: [MatchRoomMemberID: String] = [:]
    private struct IncidentReplayState {
        var cursor: MatchRoomMultilinkProtocol.Incident?
        var remaining = 0
        var active = true
        var requiresRestart = false
    }
    private var replayStates: [MatchRoomMemberID: IncidentReplayState] = [:]

    public var onEffects: (([MatchRoomMultilinkEffect]) -> Void)? {
        get { engine.onEffects }
        set { engine.onEffects = newValue }
    }

    public init(roomID: MatchRoomID, roomCode: MatchRoomCode,
                localMembershipID: MatchRoomMultilinkProtocol.MembershipID,
                timings: MatchRoomMultilinkAggregator.Timings,
                queueLimits: MatchRoomMultilinkPath.Limits, dedupWindow: Int,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                localDisplayName: String? = nil) {
        self.roomID = roomID
        self.roomCode = roomCode
        self.timings = timings
        let trimmedName = localDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localDisplayName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        let state = MatchRoomMultilinkProtocol.State.initial(memberIDs: [.host])!
        var aggregator = MatchRoomMultilinkAggregator(roomID: roomID, localMemberID: .host,
            localMembershipID: localMembershipID, localAttachmentID: 1, timings: timings,
            queueLimits: queueLimits, dedupWindow: dedupWindow)
        precondition(aggregator.updateAuthoritativeState(state, at: 0), "valid initial room state")
        engine = MatchRoomMultilinkAdapterEngine(aggregator: aggregator, rawLimits: queueLimits, now: { clock.now() })
        engine.receiveFrame = { [weak self] data, endpoint, core in
            self?.receive(data, from: endpoint, core: &core) ?? []
        }
        engine.onOutboundSettled = { [weak self] memberID, core in
            guard let self, !self.engine.isStoppedLocked, var aggregator = core else { return [] }
            let effects = self.continueIncidentReplay(for: memberID, core: &aggregator)
            core = aggregator
            return effects
        }
    }

    public var confirmedState: MatchRoomMultilinkProtocol.State? {
        engine.read { $0?.confirmedState }
    }

    public var localSnapshot: MatchRoomMultilinkPeerSnapshot? {
        engine.read { $0?.localSnapshot }
    }

    public var localMemberID: MatchRoomMemberID { .host }
    public var isStopped: Bool { engine.isStopped }

    public var activeConnectionCount: Int { engine.activeConnectionCount }

    public func peerSnapshot(for memberID: MatchRoomMemberID) -> MatchRoomMultilinkPeerSnapshot? {
        engine.read { $0?.peerSnapshot(for: memberID) }
    }

    public func pathSnapshots(for memberID: MatchRoomMemberID) -> [MatchRoomMultilinkPath.Snapshot] {
        engine.read { $0?.pathSnapshots(for: memberID) ?? [] }
    }

    /// 在单把内部状态锁内原子读取投影快照（严格只读、不触发 `poll`、不修改任何成员或链路状态）。
    public func projectionSnapshot() -> MatchRoomMultilinkProjectionSnapshot {
        engine.read { aggregator in
            let now = engine.now()
            let stopped = engine.isStoppedLocked
            var names = memberDisplayNames
            if let localDisplayName { names[.host] = localDisplayName }
            guard let aggregator else {
                return MatchRoomMultilinkProjectionSnapshot(
                    role: .host,
                    roomID: roomID,
                    roomCode: roomCode,
                    localMemberID: .host,
                    now: now,
                    timings: timings,
                    confirmedState: nil,
                    localSnapshot: nil,
                    peerSnapshots: [:],
                    pathSnapshots: [:],
                    terminationReason: nil,
                    isStopped: stopped,
                    localDisplayName: localDisplayName,
                    memberDisplayNames: names
                )
            }
            var candidatePeerIDs = Set<MatchRoomMemberID>()
            if let state = aggregator.confirmedState {
                for assignment in state.assignments where assignment.memberID != .host {
                    candidatePeerIDs.insert(assignment.memberID)
                }
            }
            for memberID in memberDisplayNames.keys where memberID != .host {
                candidatePeerIDs.insert(memberID)
            }
            for memberID in replayStates.keys where memberID != .host {
                candidatePeerIDs.insert(memberID)
            }
            for raw in 2...UInt32(MatchRoomProtocol.maxMembers) {
                candidatePeerIDs.insert(MatchRoomMemberID(rawValue: raw))
            }
            var peers: [MatchRoomMemberID: MatchRoomMultilinkPeerSnapshot] = [:]
            var paths: [MatchRoomMemberID: [MatchRoomMultilinkPath.Snapshot]] = [:]
            for memberID in candidatePeerIDs {
                if let peer = aggregator.peerSnapshot(for: memberID) {
                    peers[memberID] = peer
                }
                let memberPaths = aggregator.pathSnapshots(for: memberID)
                if !memberPaths.isEmpty {
                    paths[memberID] = memberPaths
                }
            }
            return MatchRoomMultilinkProjectionSnapshot(
                role: .host,
                roomID: aggregator.roomID,
                roomCode: roomCode,
                localMemberID: aggregator.localMemberID,
                now: now,
                timings: aggregator.timings,
                confirmedState: aggregator.confirmedState,
                localSnapshot: aggregator.localSnapshot,
                peerSnapshots: peers,
                pathSnapshots: paths,
                terminationReason: aggregator.terminatedReason,
                isStopped: stopped,
                localDisplayName: localDisplayName,
                memberDisplayNames: names
            )
        }
    }

    public func attach(_ connection: any MatchRoomMultilinkLinkConnection,
                       kind: MatchRoomMultilinkPath.Kind, instanceID: UInt64, at now: TimeInterval) {
        engine.attach(connection, kind: kind, instanceID: instanceID, at: now) { _, _ in [] }
    }

    private func sendAuthority(_ message: MatchRoomMultilinkProtocol.Message,
                               to memberID: MatchRoomMemberID, at now: TimeInterval,
                               core: inout MatchRoomMultilinkAggregator) -> [MatchRoomMultilinkEffect] {
        guard replayStates[memberID]?.active != true else { return [] }
        return core.send(.ordinary(message), to: memberID, at: now)
    }

    @discardableResult
    public func update(_ state: MatchRoomMultilinkProtocol.State,
                       kind: MatchRoomMultilinkProtocol.MessageKind, at now: TimeInterval) -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core, Self.supportsAuthorityMessage(kind, state: state),
                  aggregator.nextOutgoingMessageID < .max,
                  aggregator.updateAuthoritativeState(state, at: now) else {
                return (false, [])
            }
            var effects: [MatchRoomMultilinkEffect] = []
            if let message = aggregator.makeStateMessage(kind) {
                for memberID in state.assignments.map(\.memberID) where memberID != .host {
                    effects += sendAuthority(message, to: memberID, at: now, core: &aggregator)
                }
            }
            core = aggregator
            return (true, effects)
        }
    }

    private static func supportsAuthorityMessage(_ kind: MatchRoomMultilinkProtocol.MessageKind,
                                                 state: MatchRoomMultilinkProtocol.State) -> Bool {
        switch kind {
        case .safetyState, .snapshot:
            return true
        case .ready, .station:
            return state.phase == nil
        case .countdown:
            return state.phase == .countdown
        case .matchStart:
            return state.phase == .auto
        case .phase:
            return state.phase == .auto || state.phase == .transition || state.phase == .teleop
        case .abort:
            return state.phase == .finished
        case .join, .rejoin, .joinAccept, .rejected, .heartbeat, .log, .diagnostic:
            return false
        }
    }

    @discardableResult
    public func sendLog(_ text: String, to memberID: MatchRoomMemberID, at now: TimeInterval) -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core, replayStates[memberID]?.active != true,
                  let message = aggregator.makeMessage(.log, body: .data(Data(text.utf8))) else {
                return (false, replayStates[memberID]?.active == true ? [.rejected("incidentReplayPending")] : [])
            }
            let effects = aggregator.send(.ordinary(message), to: memberID, at: now)
            core = aggregator
            return (effects.contains(where: {
                if case .enqueue = $0 { return true }; return false
            }), effects)
        }
    }

    @discardableResult
    public func sendEmergency(_ incident: MatchRoomMultilinkProtocol.Incident,
                              to memberID: MatchRoomMemberID? = nil, at now: TimeInterval? = nil) -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core else { return (false, []) }
            let timestamp = now ?? engine.now()
            let targets = memberID.map { [$0] }
                ?? aggregator.confirmedState?.assignments.map(\.memberID).filter { $0 != .host } ?? []
            var effects: [MatchRoomMultilinkEffect] = []
            var sent = false
            for target in targets where aggregator.peerSnapshot(for: target) != nil {
                let next = aggregator.send(.emergency(incident), to: target, at: timestamp)
                sent = sent || next.contains(where: {
                    if case .enqueue = $0 { return true }; return false
                })
                effects += next
                if replayStates[target]?.active == true {
                    effects += continueIncidentReplay(for: target, core: &aggregator, at: timestamp)
                }
            }
            core = aggregator
            return (sent, effects)
        }
    }

    @discardableResult
    public func acknowledgeLocalReady() -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core else { return (false, []) }
            let result = aggregator.acknowledgeLocalReady()
            core = aggregator
            return (result, [])
        }
    }

    public func poll(at now: TimeInterval) {
        guard !engine.isStopped else { return }
        for connection in engine.bluetoothConnections() { connection.step(at: now) }
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core else { return ((), []) }
            var effects = aggregator.poll(at: now)
            for memberID in replayStates.keys.sorted() {
                effects += continueIncidentReplay(for: memberID, core: &aggregator, at: now)
            }
            if let state = aggregator.confirmedState {
                for assignment in state.assignments where assignment.memberID != .host {
                    if let heartbeat = aggregator.makeHeartbeat(to: assignment.memberID, at: now) {
                        effects += aggregator.send(.ordinary(heartbeat), to: assignment.memberID, at: now)
                    }
                }
            }
            core = aggregator
            return ((), effects)
        }
    }

    public func removePeer(_ memberID: MatchRoomMemberID) {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core, aggregator.peerSnapshot(for: memberID) != nil else {
                return ((), [])
            }
            guard var state = aggregator.confirmedState, state.revision < .max else {
                core = aggregator
                return ((), [.rejected("revisionExhausted")])
            }
            state.assignments.removeAll { $0.memberID == memberID }
            state.readyMembers.removeAll { $0 == memberID }
            state.participants.removeAll { $0 == memberID }
            state.revision += 1
            guard let next = state.sealed() else {
                core = aggregator
                return ((), [.rejected("removalSeal")])
            }
            let before = aggregator
            _ = aggregator.removePeer(memberID: memberID)
            guard aggregator.updateAuthoritativeState(next, at: engine.now()) else {
                aggregator = before
                core = aggregator
                return ((), [.rejected("removalState")])
            }
            handshakeReceipts = handshakeReceipts.filter { $0.value.memberID != memberID }
            engine.removePeerConnections(memberID)
            replayStates.removeValue(forKey: memberID)
            memberDisplayNames.removeValue(forKey: memberID)
            var effects: [MatchRoomMultilinkEffect] = []
            if let snapshot = aggregator.makeStateMessage(.snapshot) {
                for assignment in next.assignments where assignment.memberID != .host {
                    effects += sendAuthority(snapshot, to: assignment.memberID, at: engine.now(), core: &aggregator)
                }
            }
            core = aggregator
            return ((), effects)
        }
    }

    public func containsIncident(_ incident: MatchRoomMultilinkProtocol.Incident) -> Bool {
        engine.read { $0?.containsIncident(incident) ?? false }
    }

    public func replayIncidents(to memberID: MatchRoomMemberID,
                                after cursor: MatchRoomMultilinkProtocol.Incident? = nil,
                                at now: TimeInterval? = nil) -> MatchRoomMultilinkIncidentReplay {
        let initial = engine.perform { core in
            guard var aggregator = core else {
                let effects: [MatchRoomMultilinkEffect] = [.rejected("roomTerminated")]
                return (replayStatus(for: memberID, effects: effects, core: nil), effects)
            }
            guard !engine.isStoppedLocked else {
                let effects: [MatchRoomMultilinkEffect] = [.rejected("stopped")]
                return (replayStatus(for: memberID, effects: effects, core: aggregator), effects)
            }
            if replayStates[memberID] == nil
                || (replayStates[memberID]?.active != true
                    && aggregator.incidentReplayRequiresRestart(for: memberID)) {
                replayStates[memberID] = IncidentReplayState(cursor: cursor)
            } else if replayStates[memberID]?.active != true, let cursor,
                      cursor != (replayStates[memberID]?.cursor ?? nil) {
                replayStates[memberID] = IncidentReplayState(cursor: cursor)
            }
            let effects = continueIncidentReplay(for: memberID, core: &aggregator, at: now)
            core = aggregator
            return (replayStatus(for: memberID, effects: effects, core: core), effects)
        }
        return engine.read { core in replayStatus(for: memberID, effects: initial.effects, core: core) }
    }

    private func continueIncidentReplay(for memberID: MatchRoomMemberID,
                                        core: inout MatchRoomMultilinkAggregator,
                                        at now: TimeInterval? = nil) -> [MatchRoomMultilinkEffect] {
        guard replayStates[memberID]?.active == true else { return [] }
        if core.terminatedReason != nil {
            replayStates[memberID]?.active = false
            replayStates[memberID]?.requiresRestart = true
            return []
        }
        var aggregator = core
        let timestamp = now ?? engine.now()
        if aggregator.incidentReplayRequiresRestart(for: memberID) {
            guard aggregator.incidentReplayPendingCount(for: memberID) == 0 else {
                core = aggregator
                return []
            }
            replayStates[memberID]?.cursor = nil
        }
        let replay = aggregator.incidentReplayBatch(to: memberID,
                                                    after: replayStates[memberID]?.cursor ?? nil, at: timestamp)
        replayStates[memberID]?.requiresRestart = false
        replayStates[memberID]?.cursor = replay.cursor
        replayStates[memberID]?.remaining = replay.remaining
        var effects = replay.effects
        let rejected = replay.requiresRestart || effects.contains(where: {
            if case .rejected = $0 { return true }
            return false
        })
        if rejected {
            replayStates[memberID]?.active = false
            replayStates[memberID]?.requiresRestart = true
        } else if replay.remaining == 0 && aggregator.incidentReplayPendingCount(for: memberID) == 0 {
            replayStates[memberID]?.active = false
            if let message = aggregator.makeStateMessage(.snapshot) {
                effects += sendAuthority(message, to: memberID, at: timestamp, core: &aggregator)
            }
        }
        core = aggregator
        return effects
    }

    private func replayStatus(for memberID: MatchRoomMemberID, effects: [MatchRoomMultilinkEffect],
                              core: MatchRoomMultilinkAggregator?) -> MatchRoomMultilinkIncidentReplay {
        var effects = effects
        if core?.terminatedReason != nil, !effects.contains(where: {
            if case .rejected("roomTerminated") = $0 { return true }
            return false
        }) {
            effects.append(.rejected("roomTerminated"))
        }
        let rejected = effects.contains(where: {
            if case .rejected = $0 { return true }
            return false
        })
        return MatchRoomMultilinkIncidentReplay(effects: effects,
            cursor: replayStates[memberID]?.cursor ?? nil,
            remaining: replayStates[memberID]?.remaining ?? 0,
            pendingOutboundCount: core?.incidentReplayPendingCount(for: memberID) ?? 0,
            requiresRestart: core == nil || core?.terminatedReason != nil || rejected
                || replayStates[memberID]?.requiresRestart == true
                || core?.incidentReplayRequiresRestart(for: memberID) == true)
    }

    public func stop() { engine.closeAll() }

    private func receive(_ data: Data, from endpoint: MatchRoomMultilinkAdapterEndpoint,
                         core: inout MatchRoomMultilinkAggregator?) -> [MatchRoomMultilinkEffect] {
        guard !engine.isStoppedLocked, var aggregator = core else { return [] }
        switch MatchRoomMultilinkCodec.decode(data) {
        case .failure:
            return engine.removeLocked(endpoint, reason: "malformedFrame", core: &core) + [.rejected("malformedFrame")]
        case .success(.emergency):
            guard endpoint.link != nil else {
                engine.closeLocked(endpoint)
                return [engine.rejectLocked("handshakeRequired", on: endpoint)]
            }
            var effects = aggregator.receive(data, on: endpoint.link!, at: engine.now())
            for memberID in replayStates.keys.sorted() {
                effects += continueIncidentReplay(for: memberID, core: &aggregator)
            }
            core = aggregator
            return effects
        case .success(.ordinary(let message)):
            if message.kind == .join || message.kind == .rejoin {
                let effects = handshake(message, data: data, from: endpoint, aggregator: &aggregator)
                core = aggregator
                return effects
            }
            guard let link = endpoint.link else {
                engine.closeLocked(endpoint)
                return [engine.rejectLocked("handshakeRequired", on: endpoint)]
            }
            if message.kind == .ready, message.key.senderID == link.memberID,
               replayStates[link.memberID]?.active == true {
                return [.rejected("incidentReplayPending")]
            }
            var effects = aggregator.receive(data, on: link, at: engine.now())
            core = aggregator
            for effect in effects {
                guard case .accepted(let accepted) = effect, accepted.kind == .ready,
                      case .readyRequest(let ready) = accepted.body else { continue }
                let memberID = accepted.key.senderID
                guard var state = aggregator.confirmedState,
                      let next = state.settingReady(ready, for: memberID),
                      aggregator.updateAuthoritativeState(next, at: engine.now()) else { continue }
                state = next
                if let response = aggregator.makeStateMessage(.ready),
                   let result = aggregator.recordResult(response, for: accepted.key) {
                    effects += sendAuthority(result, to: memberID, at: engine.now(), core: &aggregator)
                }
                if let broadcast = aggregator.makeStateMessage(.ready) {
                    for assignment in state.assignments where assignment.memberID != .host && assignment.memberID != memberID {
                        effects += sendAuthority(broadcast, to: assignment.memberID, at: engine.now(), core: &aggregator)
                    }
                }
            }
            core = aggregator
            return effects
        }
    }

    private func handshake(_ message: MatchRoomMultilinkProtocol.Message, data: Data,
                           from endpoint: MatchRoomMultilinkAdapterEndpoint,
                           aggregator: inout MatchRoomMultilinkAggregator) -> [MatchRoomMultilinkEffect] {
        guard case .join(let join) = message.body, join.roomCode == roomCode,
              join.capabilities == .all, join.membershipID == message.key.membershipID,
              join.attachmentID == message.key.attachmentID else {
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        if message.kind == .join {
            guard message.key.roomID.rawValue == 0, message.key.senderID.rawValue == 0 else {
                return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
            }
        } else {
            guard message.key.roomID == roomID, message.key.senderID.rawValue > MatchRoomMemberID.host.rawValue else {
                return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
            }
        }
        let now = engine.now()
        if let bound = endpoint.link {
            guard let cached = handshakeReceipts[message.key], cached.memberID == bound.memberID,
                  cached.request == data else {
                engine.closeLocked(endpoint)
                return [.rejected("connectionIdentity")]
            }
        }
        if let cached = handshakeReceipts[message.key] {
            guard cached.request == data, let peer = aggregator.peerSnapshot(for: cached.memberID),
                  peer.membershipID == message.key.membershipID, peer.attachmentID == cached.attachmentID,
                  peer.presence != .offline && peer.presence != .protocolConflict,
                  let association = engine.associateLocked(endpoint, memberID: cached.memberID, at: now, core: &aggregator) else {
                engine.closeLocked(endpoint)
                return [engine.rejectLocked("handshakeConflict", on: endpoint)]
            }
            engine.commit(association)
            var effects = aggregator.send(.ordinary(cached.response), to: cached.memberID,
                                          only: [endpoint.link!], at: now)
            if replayStates[cached.memberID]?.active == true
                || aggregator.incidentReplayRequiresRestart(for: cached.memberID) {
                replayStates[cached.memberID] = IncidentReplayState(cursor: nil)
                effects += continueIncidentReplay(for: cached.memberID, core: &aggregator, at: now)
            }
            return effects
        }
        if message.kind == .join {
            return initialJoin(message, data: data, from: endpoint, aggregator: &aggregator)
        }
        return rejoin(message, data: data, from: endpoint, aggregator: &aggregator)
    }

    private func initialJoin(_ message: MatchRoomMultilinkProtocol.Message, data: Data,
                             from endpoint: MatchRoomMultilinkAdapterEndpoint,
                             aggregator: inout MatchRoomMultilinkAggregator) -> [MatchRoomMultilinkEffect] {
        guard let state = aggregator.confirmedState else {
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        if state.assignments.count >= MatchRoomProtocol.maxMembers {
            return rejectHandshake(message, reason: .roomFull, endpoint: endpoint, aggregator: &aggregator)
        }
        if state.revision == .max {
            return rejectHandshake(message, reason: .inconsistentState, endpoint: endpoint, aggregator: &aggregator)
        }
        let memberID = (2...UInt32(MatchRoomProtocol.maxMembers)).map(MatchRoomMemberID.init(rawValue:)).first { candidate in
            !state.assignments.contains { $0.memberID == candidate }
        }
        let membershipInUse = state.assignments.contains {
            aggregator.peerSnapshot(for: $0.memberID)?.membershipID == message.key.membershipID
        }
        guard let memberID, !membershipInUse, aggregator.localMembershipID != message.key.membershipID else {
            return rejectHandshake(message, reason: .forbidden, endpoint: endpoint, aggregator: &aggregator)
        }
        let highestInstance = aggregator.pathSnapshots(for: memberID)
            .filter { $0.link.kind == endpoint.kind }.map(\.link.instanceID).max() ?? 0
        guard endpoint.instanceID > highestInstance else {
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        let before = aggregator
        var next = state
        next.assignments.append(.init(memberID: memberID, station: nil))
        next.assignments.sort { $0.memberID < $1.memberID }
        next.revision += 1
        guard let sealed = next.sealed(), aggregator.updateAuthoritativeState(sealed, at: engine.now()),
              aggregator.addPeer(memberID: memberID, membershipID: message.key.membershipID,
                                 attachmentID: message.key.attachmentID, at: engine.now()) else {
            aggregator = before
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        guard let association = engine.associateLocked(endpoint, memberID: memberID, at: engine.now(), core: &aggregator) else {
            aggregator = before
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        guard let accepted = aggregator.acceptInitialJoin(memberID: memberID,
                  membershipID: message.key.membershipID, attachmentID: message.key.attachmentID,
                  only: [endpoint.link!], at: engine.now()) else {
            aggregator = before
            engine.rollback(association)
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        engine.commit(association)
        if case .join(let join) = message.body {
            memberDisplayNames[memberID] = join.displayName
        }
        remember(message.key, request: data, response: accepted.0, memberID: memberID,
                 attachmentID: message.key.attachmentID, aggregator: aggregator)
        var effects = accepted.1
        replayStates[memberID] = IncidentReplayState(cursor: nil)
        effects += continueIncidentReplay(for: memberID, core: &aggregator)
        if let snapshot = aggregator.makeStateMessage(.snapshot) {
            for assignment in sealed.assignments where assignment.memberID != .host && assignment.memberID != memberID {
                effects += sendAuthority(snapshot, to: assignment.memberID, at: engine.now(), core: &aggregator)
            }
        }
        return effects
    }

    private func rejoin(_ message: MatchRoomMultilinkProtocol.Message, data: Data,
                        from endpoint: MatchRoomMultilinkAdapterEndpoint,
                        aggregator: inout MatchRoomMultilinkAggregator) -> [MatchRoomMultilinkEffect] {
        let memberID = message.key.senderID
        guard let peer = aggregator.peerSnapshot(for: memberID),
              peer.membershipID == message.key.membershipID,
              message.key.attachmentID > peer.attachmentID else {
            return rejectHandshake(message, reason: .unknownMembership, endpoint: endpoint, aggregator: &aggregator)
        }
        let before = aggregator
        let link = MatchRoomMultilinkPath.LinkID(memberID: memberID, kind: endpoint.kind, instanceID: endpoint.instanceID)
        var next = aggregator.confirmedState
        if let current = next, current.readyMembers.contains(memberID) {
            next = current.settingReady(false, for: memberID)
        }
        if var current = next, current.participants.contains(memberID), current.revision < .max {
            current.participants.removeAll { $0 == memberID }
            current.revision += 1
            next = current.sealed()
        }
        guard let next, aggregator.updateAuthoritativeState(next, at: engine.now()),
              aggregator.preparePeerRejoin(memberID: memberID, membershipID: message.key.membershipID,
                                           attachmentID: message.key.attachmentID, links: [link], at: engine.now()) else {
            aggregator = before
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        guard let association = engine.associateLocked(endpoint, memberID: memberID, at: engine.now(), core: &aggregator) else {
            aggregator = before
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        let accepted = aggregator.acceptRejoin(memberID: memberID, membershipID: message.key.membershipID,
                                               attachmentID: message.key.attachmentID, only: [link], at: engine.now())
        var response: MatchRoomMultilinkProtocol.Message?
        for effect in accepted {
            guard case .enqueue(let outbound) = effect,
                  case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(outbound.encoded),
                  message.kind == .joinAccept else { continue }
            response = message
            break
        }
        guard let response else {
            aggregator = before
            engine.rollback(association)
            return rejectHandshake(message, reason: .invalidRequest, endpoint: endpoint, aggregator: &aggregator)
        }
        engine.commit(association)
        if case .join(let join) = message.body {
            memberDisplayNames[memberID] = join.displayName
        }
        remember(message.key, request: data, response: response, memberID: memberID,
                 attachmentID: message.key.attachmentID, aggregator: aggregator)
        var effects = accepted
        replayStates[memberID] = IncidentReplayState(cursor: nil)
        effects += continueIncidentReplay(for: memberID, core: &aggregator)
        if before.confirmedState?.canonicalEncoding() != next.canonicalEncoding(),
           let snapshot = aggregator.makeStateMessage(.snapshot) {
            for assignment in next.assignments where assignment.memberID != .host && assignment.memberID != memberID {
                effects += sendAuthority(snapshot, to: assignment.memberID, at: engine.now(), core: &aggregator)
            }
        }
        return effects
    }

    private func rejectHandshake(_ message: MatchRoomMultilinkProtocol.Message,
                                 reason: MatchRoomMultilinkProtocol.RejectReason,
                                 endpoint: MatchRoomMultilinkAdapterEndpoint,
                                 aggregator: inout MatchRoomMultilinkAggregator) -> [MatchRoomMultilinkEffect] {
        guard case .join(let join) = message.body else {
            engine.closeLocked(endpoint)
            return [.rejected("handshakeBoundary")]
        }
        let rejection = MatchRoomMultilinkProtocol.Rejection(targetMemberID: message.key.senderID,
            targetMembershipID: join.membershipID, targetAttachmentID: join.attachmentID,
            requestMessageID: message.key.messageID, requestKind: message.kind, reason: reason)
        guard let response = aggregator.makeMessage(.rejected, body: .rejection(rejection)),
              let data = try? MatchRoomMultilinkCodec.encode(.ordinary(response)) else {
            engine.closeLocked(endpoint)
            return [.rejected("handshakeBoundary")]
        }
        engine.enqueueRawLocked(data, on: endpoint, closeAfter: true)
        return [.rejected(reason == .roomFull ? "roomFull" : "handshakeRejected")]
    }

    private func remember(_ key: MatchRoomMultilinkProtocol.MessageKey, request: Data,
                          response: MatchRoomMultilinkProtocol.Message, memberID: MatchRoomMemberID,
                          attachmentID: UInt64, aggregator: MatchRoomMultilinkAggregator) {
        handshakeReceipts[key] = HandshakeReceipt(request: request, response: response,
                                                  memberID: memberID, attachmentID: attachmentID)
        handshakeReceipts = handshakeReceipts.filter {
            $0.key == key
                || aggregator.peerSnapshot(for: $0.value.memberID)?.attachmentID == $0.value.attachmentID
        }
    }
}

public final class MatchRoomMultilinkMemberAdapter: @unchecked Sendable {
    public let roomCode: MatchRoomCode
    private let displayName: String
    public var localDisplayName: String { displayName }
    private let membershipID: MatchRoomMultilinkProtocol.MembershipID
    public let timings: MatchRoomMultilinkAggregator.Timings
    private let queueLimits: MatchRoomMultilinkPath.Limits
    private let dedupWindow: Int
    private let engine: MatchRoomMultilinkAdapterEngine
    private var associationRequest: MatchRoomMultilinkProtocol.Message?
    private var pendingRejoin: MatchRoomMultilinkProtocol.Message?
    private var incidentReplayPending = false
    private var lastAcceptedJoin: MatchRoomMultilinkProtocol.MessageKey?
    private var nextAttachment: UInt64 = 2

    public var onEffects: (([MatchRoomMultilinkEffect]) -> Void)? {
        get { engine.onEffects }
        set { engine.onEffects = newValue }
    }

    public init(roomCode: MatchRoomCode, displayName: String,
                localMembershipID: MatchRoomMultilinkProtocol.MembershipID,
                timings: MatchRoomMultilinkAggregator.Timings,
                queueLimits: MatchRoomMultilinkPath.Limits, dedupWindow: Int,
                clock: any MatchRoomClock = MatchRoomSystemClock()) {
        self.roomCode = roomCode
        self.displayName = displayName
        self.membershipID = localMembershipID
        self.timings = timings
        self.queueLimits = queueLimits
        self.dedupWindow = dedupWindow
        engine = MatchRoomMultilinkAdapterEngine(aggregator: nil, rawLimits: queueLimits, now: { clock.now() })
        engine.receiveFrame = { [weak self] data, endpoint, core in
            self?.receive(data, from: endpoint, core: &core) ?? []
        }
        engine.onDetach = { [weak self] core in
            guard let self, self.engine.connectionCount == 0, self.pendingRejoin != nil else { return [] }
            core?.cancelRejoin()
            self.pendingRejoin = nil
            self.nextAttachment = nextAttachment == .max ? .max : nextAttachment + 1
            return []
        }
    }

    public var localMemberID: MatchRoomMemberID? { engine.read { $0?.localMemberID } }
    public var isStopped: Bool { engine.isStopped }
    public var activeConnectionCount: Int { engine.activeConnectionCount }
    public var confirmedState: MatchRoomMultilinkProtocol.State? { engine.read { $0?.confirmedState } }
    public var localSnapshot: MatchRoomMultilinkPeerSnapshot? { engine.read { $0?.localSnapshot } }
    public func pathSnapshots() -> [MatchRoomMultilinkPath.Snapshot] {
        engine.read { $0?.pathSnapshots(for: .host) ?? [] }
    }

    /// 在单把内部状态锁内原子读取投影快照（严格只读、不触发 `poll`、不修改任何成员或链路状态）。
    /// 成员端捕获 `.host` 对端快照与路径快照，以及本机显示名；尚未收到初次 JoinAccept 前权威状态为空。
    public func projectionSnapshot() -> MatchRoomMultilinkProjectionSnapshot {
        engine.read { aggregator in
            let now = engine.now()
            let stopped = engine.isStoppedLocked
            let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLocalName: String? = trimmedName.isEmpty ? nil : trimmedName
            guard let aggregator else {
                return MatchRoomMultilinkProjectionSnapshot(
                    role: .member,
                    roomID: nil,
                    roomCode: roomCode,
                    localMemberID: nil,
                    now: now,
                    timings: timings,
                    confirmedState: nil,
                    localSnapshot: nil,
                    peerSnapshots: [:],
                    pathSnapshots: [:],
                    terminationReason: nil,
                    isStopped: stopped,
                    localDisplayName: resolvedLocalName,
                    memberDisplayNames: [:]
                )
            }
            var peers: [MatchRoomMemberID: MatchRoomMultilinkPeerSnapshot] = [:]
            if let host = aggregator.peerSnapshot(for: .host) {
                peers[.host] = host
            }
            var paths: [MatchRoomMemberID: [MatchRoomMultilinkPath.Snapshot]] = [:]
            let hostPaths = aggregator.pathSnapshots(for: .host)
            if !hostPaths.isEmpty {
                paths[.host] = hostPaths
            }
            var names: [MatchRoomMemberID: String] = [:]
            if let resolvedLocalName {
                names[aggregator.localMemberID] = resolvedLocalName
            }
            return MatchRoomMultilinkProjectionSnapshot(
                role: .member,
                roomID: aggregator.roomID,
                roomCode: roomCode,
                localMemberID: aggregator.localMemberID,
                now: now,
                timings: aggregator.timings,
                confirmedState: aggregator.confirmedState,
                localSnapshot: aggregator.localSnapshot,
                peerSnapshots: peers,
                pathSnapshots: paths,
                terminationReason: aggregator.terminatedReason,
                isStopped: stopped,
                localDisplayName: resolvedLocalName,
                memberDisplayNames: names
            )
        }
    }

    public func attach(_ connection: any MatchRoomMultilinkLinkConnection,
                       kind: MatchRoomMultilinkPath.Kind, instanceID: UInt64, at now: TimeInterval) {
        engine.attach(connection, kind: kind, instanceID: instanceID, at: now) { [weak self] core, endpoint in
            self?.prepareAttachment(endpoint, core: &core, at: now) ?? []
        }
    }

    private func noteAcceptedJoin(_ key: MatchRoomMultilinkProtocol.MessageKey) {
        guard let last = lastAcceptedJoin else {
            lastAcceptedJoin = key
            return
        }
        if key.attachmentID > last.attachmentID
            || (key.attachmentID == last.attachmentID && key.messageID > last.messageID) {
            lastAcceptedJoin = key
        }
    }

    private func isReplayCompletionSnapshot(_ message: MatchRoomMultilinkProtocol.Message) -> Bool {
        guard message.kind == .snapshot, case .state = message.body, let last = lastAcceptedJoin else { return false }
        return message.key.attachmentID > last.attachmentID
            || (message.key.attachmentID == last.attachmentID && message.key.messageID > last.messageID)
    }

    private func observeEffects(_ effects: [MatchRoomMultilinkEffect],
                                aggregator: inout MatchRoomMultilinkAggregator) {
        for effect in effects {
            guard case .accepted(let message) = effect else { continue }
            if message.kind == .joinAccept {
                noteAcceptedJoin(message.key)
                if pendingRejoin != nil {
                    associationRequest = pendingRejoin
                    pendingRejoin = nil
                }
                nextAttachment = max(nextAttachment,
                                     aggregator.localAttachmentID == .max ? .max : aggregator.localAttachmentID + 1)
            }
            if isReplayCompletionSnapshot(message) { incidentReplayPending = false }
            if message.kind == .rejected, case .rejection(let rejection) = message.body,
               rejection.requestKind == .rejoin,
               rejection.targetMemberID == aggregator.localMemberID,
               rejection.targetMembershipID == aggregator.localMembershipID,
               let pending = pendingRejoin,
               pending.key.attachmentID == rejection.targetAttachmentID,
               pending.key.messageID == rejection.requestMessageID {
                pendingRejoin = nil
            }
        }
    }

    private func prepareAttachment(_ endpoint: MatchRoomMultilinkAdapterEndpoint,
                                   core: inout MatchRoomMultilinkAggregator?, at now: TimeInterval) -> [MatchRoomMultilinkEffect] {
        guard !engine.isStoppedLocked, var aggregator = core else {
            let membership = membershipID
            let join = MatchRoomMultilinkProtocol.Join(roomCode: roomCode, displayName: displayName,
                                                       capabilities: .all, membershipID: membership, attachmentID: 1)
            let key = MatchRoomMultilinkProtocol.MessageKey(roomID: MatchRoomID(rawValue: 0),
                senderID: MatchRoomMemberID(rawValue: 0), membershipID: membership, attachmentID: 1, messageID: 1)
            let request = MatchRoomMultilinkProtocol.Message(direction: .memberToHost, key: key,
                kind: .join, revision: 0, stateFingerprint: 0, body: .join(join))
            associationRequest = request
            if let data = try? MatchRoomMultilinkCodec.encode(.ordinary(request)) {
                engine.enqueueRawLocked(data, on: endpoint)
            }
            return []
        }
        if aggregator.terminatedReason != nil {
            engine.closeLocked(endpoint)
            return [.rejected("roomTerminated")]
        }
        var effects: [MatchRoomMultilinkEffect] = []
        if pendingRejoin == nil, aggregator.peerSnapshot(for: .host)?.presence == .offline {
            incidentReplayPending = true
            effects += aggregator.prepareRejoin(attachmentID: nextAttachment)
            nextAttachment = nextAttachment == .max ? .max : nextAttachment + 1
            pendingRejoin = aggregator.makeRejoin(roomCode: roomCode, displayName: displayName)
            if pendingRejoin == nil {
                engine.closeLocked(endpoint)
                return effects + [.rejected("rejoinAttachment")]
            }
        }
        if let pendingRejoin {
            guard let data = try? MatchRoomMultilinkCodec.encode(.ordinary(pendingRejoin)) else {
                engine.closeLocked(endpoint)
                return effects + [.rejected("rejoinLink")]
            }
            engine.enqueueRawLocked(data, on: endpoint)
        } else if let associationRequest,
                  let data = try? MatchRoomMultilinkCodec.encode(.ordinary(associationRequest)) {
            engine.enqueueRawLocked(data, on: endpoint)
        } else {
            engine.closeLocked(endpoint)
            return effects + [.rejected("associationRequired")]
        }
        core = aggregator
        return effects
    }

    private func receive(_ data: Data, from endpoint: MatchRoomMultilinkAdapterEndpoint,
                         core: inout MatchRoomMultilinkAggregator?) -> [MatchRoomMultilinkEffect] {
        if case .failure = MatchRoomMultilinkCodec.decode(data) {
            return engine.removeLocked(endpoint, reason: "malformedFrame", core: &core) + [.rejected("malformedFrame")]
        }
        if case .success(.emergency) = MatchRoomMultilinkCodec.decode(data) {
            guard !engine.isStoppedLocked, var aggregator = core, let link = endpoint.link else {
                engine.closeLocked(endpoint)
                return [.rejected("handshakeRequired")]
            }
            let effects = aggregator.receive(data, on: link, at: engine.now())
            core = aggregator
            return effects
        }
        if var aggregator = core {
            guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(data) else {
                engine.closeLocked(endpoint)
                return [.rejected("handshakeRequired")]
            }
            if endpoint.link == nil, message.kind == .rejected, pendingRejoin != nil {
                let candidate = MatchRoomMultilinkPath.LinkID(memberID: .host, kind: endpoint.kind,
                                                              instanceID: endpoint.instanceID)
                let effects = aggregator.receiveRejoinRejection(data, on: candidate, at: engine.now())
                for effect in effects {
                    if case .accepted(let message) = effect, message.kind == .rejected,
                       case .rejection(let rejection) = message.body, rejection.requestKind == .rejoin,
                       rejection.targetMemberID == aggregator.localMemberID,
                       rejection.targetMembershipID == aggregator.localMembershipID,
                       let pending = pendingRejoin,
                       pending.key.attachmentID == rejection.targetAttachmentID,
                       pending.key.messageID == rejection.requestMessageID {
                        pendingRejoin = nil
                    }
                }
                core = aggregator
                return effects
            }
            if endpoint.link == nil {
                guard message.kind == .joinAccept, case .joinAccept(let accept) = message.body,
                      accept.attachmentID == (pendingRejoin?.key.attachmentID ?? aggregator.localAttachmentID),
                      let association = engine.associateLocked(endpoint, memberID: .host, at: engine.now(), core: &aggregator) else {
                    engine.closeLocked(endpoint)
                    return [.rejected("handshakeRequired")]
                }
                let before = aggregator
                let effects = aggregator.receive(data, on: association.link, at: engine.now())
                let confirmed = effects.contains {
                    switch $0 {
                    case .accepted(let accepted): return accepted.kind == .joinAccept
                    case .duplicate(let key): return key == message.key
                    default: return false
                    }
                }
                if confirmed || aggregator.terminatedReason != nil {
                    engine.commit(association)
                } else {
                    engine.rollback(association)
                    aggregator = before
                    engine.closeLocked(endpoint)
                }
                observeEffects(effects, aggregator: &aggregator)
                core = aggregator
                return effects
            }
            let effects = aggregator.receive(data, on: endpoint.link!, at: engine.now())
            observeEffects(effects, aggregator: &aggregator)
            core = aggregator
            return effects
        }
        guard case .success(.ordinary(let message)) = MatchRoomMultilinkCodec.decode(data),
              message.kind == .joinAccept, case .joinAccept(let accept) = message.body,
              accept.memberID.rawValue > MatchRoomMemberID.host.rawValue,
              accept.membershipID == membershipID, accept.attachmentID == 1,
              message.key.senderID == .host, message.key.roomID.rawValue != 0 else {
            engine.closeLocked(endpoint)
            return [.rejected("joinAccept")]
        }
        var aggregator = MatchRoomMultilinkAggregator(roomID: message.key.roomID, localMemberID: accept.memberID,
            localMembershipID: membershipID, localAttachmentID: accept.attachmentID,
            timings: timings, queueLimits: queueLimits, dedupWindow: dedupWindow)
        guard aggregator.addPeer(memberID: .host, membershipID: message.key.membershipID,
                                 attachmentID: message.key.attachmentID, at: engine.now()) else {
            engine.closeLocked(endpoint)
            return [.rejected("joinAccept")]
        }
        core = aggregator
        var associations: [MatchRoomMultilinkAdapterAssociation] = []
        var associated = aggregator
        engine.forEachEndpoint { pending in
            if let association = engine.associateLocked(pending, memberID: .host, at: engine.now(), core: &associated) {
                associations.append(association)
            } else {
                associations.forEach(engine.rollback)
                engine.closeLocked(pending)
            }
        }
        core = associated
        aggregator = associated
        guard associations.count == engine.connectionCount, let link = endpoint.link else {
            core = aggregator
            return [.rejected("joinAccept")]
        }
        associations.forEach(engine.commit)
        let effects = aggregator.receive(data, on: link, at: engine.now())
        core = aggregator
        return effects
    }

    @discardableResult
    public func send(_ kind: MatchRoomMultilinkProtocol.MessageKind,
                     body: MatchRoomMultilinkProtocol.Body, at now: TimeInterval) -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core, !incidentReplayPending,
                  let message = aggregator.makeMessage(kind, body: body) else {
                return (false, incidentReplayPending ? [.rejected("incidentReplayPending")] : [])
            }
            let effects = aggregator.send(.ordinary(message), to: .host, at: now)
            core = aggregator
            return (effects.contains(where: {
                if case .enqueue = $0 { return true }; return false
            }), effects)
        }
    }

    @discardableResult
    public func sendEmergency(_ incident: MatchRoomMultilinkProtocol.Incident,
                              at now: TimeInterval? = nil) -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core else { return (false, []) }
            let effects = aggregator.send(.emergency(incident), to: .host, at: now ?? engine.now())
            core = aggregator
            return (effects.contains(where: {
                if case .enqueue = $0 { return true }; return false
            }), effects)
        }
    }

    @discardableResult
    public func acknowledgeLocalReady() -> Bool {
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core, !incidentReplayPending else { return (false, []) }
            let result = aggregator.acknowledgeLocalReady()
            core = aggregator
            return (result, [])
        }
    }

    public func poll(at now: TimeInterval) {
        guard !engine.isStopped else { return }
        for connection in engine.bluetoothConnections() { connection.step(at: now) }
        engine.perform { core in
            guard !engine.isStoppedLocked, var aggregator = core else { return ((), []) }
            var effects = aggregator.poll(at: now)
            if let heartbeat = aggregator.makeHeartbeat(at: now) {
                effects += aggregator.send(.ordinary(heartbeat), to: .host, at: now)
            }
            core = aggregator
            return ((), effects)
        }
    }

    public func stop() { engine.closeAll() }
}
