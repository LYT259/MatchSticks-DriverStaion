import Foundation

private final class MatchRoomRetiringTCPConnection {
    weak var connection: MatchRoomTCPMultilinkConnection?
    init(_ connection: MatchRoomTCPMultilinkConnection) { self.connection = connection }
}

public final class MatchRoomTCPMultilinkConnection: MatchRoomMultilinkLinkConnection, @unchecked Sendable {
    private struct PendingWrite {
        let data: Data
        let completion: (MatchRoomMultilinkWriteOutcome) -> Void
    }

    private var frameCallback: ((Data) -> Void)?
    private var closeCallback: ((String) -> Void)?
    private var terminateCallback: (() -> Void)?
    public var onFrame: ((Data) -> Void)? {
        get { condition.lock(); defer { condition.unlock() }; return frameCallback }
        set { condition.lock(); frameCallback = newValue; condition.unlock() }
    }
    public var onClose: ((String) -> Void)? {
        get { condition.lock(); defer { condition.unlock() }; return closeCallback }
        set { condition.lock(); closeCallback = newValue; condition.unlock() }
    }
    public var onTerminate: (() -> Void)? {
        get { condition.lock(); defer { condition.unlock() }; return terminateCallback }
        set {
            condition.lock()
            let callback = closed ? newValue : nil
            terminateCallback = closed ? nil : newValue
            condition.unlock()
            callback?()
        }
    }

    private let owner: MatchRoomSocketOwner
    private let initialBytes: [UInt8]
    private let handshakeTimeout: TimeInterval
    private let condition = NSCondition()
    private let threads = MatchRoomThreadGroup()
    private var stream = MatchRoomEntryFrameStream(lockedTo: .v2)
    private var pending: PendingWrite?
    private var started = false
    private var closed = false
    private var firstFrameReceived = false

    private static let readChunkSize = 4096
    private static let readPollMs = 100

    private init(owner: MatchRoomSocketOwner, initialBytes: [UInt8], handshakeTimeout: TimeInterval) {
        self.owner = owner
        self.initialBytes = initialBytes
        self.handshakeTimeout = handshakeTimeout
    }

    /// 沿用 ADR-0020 暂定连接与入房护栏；三路生产期限等待实测核定。
    public static func connect(endpoint: MatchRoomTransportEndpoint,
                               binding: MatchRoomTransportBinding = .any,
                               connectTimeout: TimeInterval = 1,
                               sendTimeoutMs: Int = 250,
                               handshakeTimeout: TimeInterval = 6) throws -> MatchRoomTCPMultilinkConnection {
        guard endpoint.isValid, endpoint.port != 0 else { throw MatchRoomTransportError.invalidAddress(endpoint.host) }
        guard connectTimeout.isFinite, connectTimeout > 0, connectTimeout <= Double(Int32.max) / 1000,
              sendTimeoutMs > 0, handshakeTimeout.isFinite, handshakeTimeout > 0 else { throw MatchRoomTransportError.invalidLimits }
        let resolved: MatchRoomResolvedBinding
        switch MatchRoomBindingResolver.resolve(binding) {
        case .failure(let error): throw error
        case .success(let value): resolved = value
        }
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { throw MatchRoomTransportError.socketCreationFailed(SocketCompat.lastError) }
        let owner = MatchRoomSocketOwner(fd)
        do {
            try configureConnection(owner, resolved: resolved, endpoint: endpoint, connectTimeout: connectTimeout,
                                    sendTimeoutMs: sendTimeoutMs, accepted: false)
            return MatchRoomTCPMultilinkConnection(owner: owner, initialBytes: [], handshakeTimeout: handshakeTimeout)
        } catch {
            owner.retireAfterShutdown()
            throw error
        }
    }

    init(accepted owner: MatchRoomSocketOwner, initialBytes: [UInt8], handshakeTimeout: TimeInterval) {
        self.owner = owner
        self.initialBytes = initialBytes
        self.handshakeTimeout = handshakeTimeout
    }

    private static func configureConnection(_ owner: MatchRoomSocketOwner, resolved: MatchRoomResolvedBinding,
                                            endpoint: MatchRoomTransportEndpoint, connectTimeout: TimeInterval,
                                            sendTimeoutMs: Int, accepted: Bool) throws {
        _ = owner.withSocket { SocketCompat.setNonBlocking($0) }
        if resolved.isUnspecified {
            if !accepted {
                let pinned = owner.withSocket { DirectInterface.bind(fd: $0, target: endpoint.host) }
                if case .failed(let code)? = pinned { throw MatchRoomTransportError.socketCreationFailed(code) }
                if pinned == nil { throw MatchRoomTransportError.socketCreationFailed(SocketCompat.ebadf) }
            }
        } else {
            if resolved.interfaceIndex != 0 {
                _ = owner.withSocket { SocketCompat.setBoundInterfaceIndex($0, resolved.interfaceIndex) }
            }
            var local = SocketCompat.address(resolved.addressString, port: 0) ?? SocketCompat.anyAddress(port: 0)
            guard (owner.withSocket { SocketCompat.bindSocket($0, &local) } ?? -1) == 0 else {
                throw MatchRoomTransportError.bindFailed(host: resolved.addressString, port: 0, code: SocketCompat.lastError)
            }
        }
        if !accepted {
            guard var remote = SocketCompat.address(endpoint.host, port: endpoint.port) else {
                throw MatchRoomTransportError.invalidAddress(endpoint.host)
            }
            if (owner.withSocket { SocketCompat.connectSocket($0, &remote) } ?? -1) != 0 {
                guard SocketCompat.connectPending(SocketCompat.lastError) else {
                    throw MatchRoomTransportError.socketCreationFailed(SocketCompat.lastError)
                }
                switch owner.withSocket({ SocketCompat.waitForConnect($0, timeoutMs: max(1, Int(connectTimeout * 1000))) }) {
                case .ready:
                    if let code = owner.withSocket({ SocketCompat.getSocketError($0) }) ?? nil, code != 0 {
                        throw MatchRoomTransportError.socketCreationFailed(code)
                    }
                case .failed(let code):
                    throw MatchRoomTransportError.socketCreationFailed(code)
                default:
                    throw MatchRoomTransportError.socketCreationFailed(SocketCompat.etimedout)
                }
            }
        }
        _ = owner.withSocket { SocketCompat.setBlocking($0) }
        _ = owner.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 0, microseconds: 100_000) }
        _ = owner.withSocket {
            SocketCompat.setSendTimeout($0, seconds: sendTimeoutMs / 1000, microseconds: (sendTimeoutMs % 1000) * 1000)
        }
        _ = owner.withSocket { SocketCompat.setNoDelay($0) }
    }

    public func start() {
        condition.lock()
        guard !started, !closed else { condition.unlock(); return }
        started = true
        condition.unlock()
        threads.spawn(named: "MatchSticks.MultilinkTCPReader") { [weak self] in self?.readLoop() }
        threads.spawn(named: "MatchSticks.MultilinkTCPWriter") { [weak self] in self?.writeLoop() }
    }

    public func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        condition.lock()
        guard !closed, pending == nil else {
            condition.unlock()
            completion(.failed("connectionUnavailable"))
            return
        }
        pending = PendingWrite(data: data, completion: completion)
        condition.broadcast()
        condition.unlock()
    }

    public func close() { terminate("stopped") }

    public func stopAndWait() {
        close()
        _ = threads.waitAll(timeout: 3)
    }

    public var resources: MatchRoomTransportResources {
        MatchRoomTransportResources(openSockets: owner.isReleased ? 0 : 1, liveThreads: threads.activeCount)
    }

    private func readLoop() {
        if !initialBytes.isEmpty && !consume(initialBytes) { return }
        var bytes = [UInt8](repeating: 0, count: Self.readChunkSize)
        let handshakeDeadline = Date().addingTimeInterval(handshakeTimeout)
        while isRunning {
            if !firstFrameReceived, Date() >= handshakeDeadline {
                terminate("handshakeTimedOut")
                return
            }
            guard let readable = owner.withSocket({ SocketCompat.waitReadable($0, timeoutMs: Self.readPollMs) }) else {
                terminate("socketClosed")
                return
            }
            guard readable else { continue }
            let count = owner.withSocket { SocketCompat.receive($0, &bytes, bytes.count) } ?? -1
            if count == 0 {
                terminate("peerClosed")
                return
            }
            if count < 0 {
                let code = SocketCompat.lastError
                if SocketCompat.wouldBlock(code) || code == SocketCompat.eintr { continue }
                terminate("readFailed(\(code))")
                return
            }
            if !consume(Array(bytes[..<count])) { return }
        }
    }

    private func consume(_ bytes: [UInt8]) -> Bool {
        for step in stream.feed(bytes) {
            switch step {
            case .frame(let data, _):
                firstFrameReceived = true
                if !isRunning { return false }
                onFrame?(data)
            case .violated(let violation):
                terminate("protocolViolation(\(violation))")
                return false
            }
        }
        return isRunning
    }

    private func writeLoop() {
        while true {
            condition.lock()
            while pending == nil && !closed { condition.wait() }
            if closed, pending == nil {
                condition.unlock()
                return
            }
            let next = pending
            pending = nil
            condition.unlock()
            guard let next else { continue }
            let outcome: MatchRoomMultilinkWriteOutcome
            if closed {
                outcome = .failed("stopped")
            } else {
                switch owner.withSocket({ SocketCompat.sendAllReportingError($0, next.data) }) {
                case .some(.none): outcome = .completed
                case .some(.some(let code)): outcome = .failed("writeFailed(\(code))")
                case .none: outcome = .failed("socketClosed")
                }
            }
            if case .failed(let reason) = outcome { terminate(reason) }
            next.completion(outcome)
            if case .failed = outcome { return }
        }
    }

    private var isRunning: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !closed
    }

    private func terminate(_ reason: String) {
        condition.lock()
        let first = !closed
        closed = true
        let callback = first ? closeCallback : nil
        let termination = first ? terminateCallback : nil
        closeCallback = nil
        terminateCallback = nil
        frameCallback = nil
        let unstarted = !started
        let abandoned = unstarted ? pending : nil
        if unstarted { pending = nil }
        condition.broadcast()
        condition.unlock()
        callback?(reason)
        abandoned?.completion(.failed(reason))
        owner.retireWithoutWaiting()
        termination?()
    }
}

public struct MatchRoomTCPLocalInterface: Sendable, Hashable {
    public let name: String?
    public let index: UInt32?
    public let address: String

    public init(name: String?, index: UInt32?, address: String) {
        self.name = name
        self.index = index
        self.address = address
    }
}

public final class MatchRoomVersionedHostTransport: @unchecked Sendable {
    private let binding: MatchRoomTransportBinding
    private let port: UInt16
    private let handshakeTimeout: TimeInterval
    private let legacy: MatchRoomHostTransport?
    private let multilink: MatchRoomMultilinkHostAdapter?
    private let pathClassifier: ((MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)?
    /// 串行化 start() 与 stop() 的生命周期（外层锁，后台工作线程永不获取）；
    /// 锁序恒为 lifecycle → handoff → state，避免 stop() 持 handoff 等待线程退出导致死锁（#717）。
    private let lifecycle = NSRecursiveLock()
    private let handoff = NSRecursiveLock()
    private let state = NSLock()
    private let threads = MatchRoomThreadGroup()
    private var listener: MatchRoomSocketOwner?
    private var boundEndpointValue: MatchRoomTransportEndpoint?
    private var pending: [ObjectIdentifier: MatchRoomSocketOwner] = [:]
    private var active: [ObjectIdentifier: MatchRoomTCPMultilinkConnection] = [:]
    private var retiringOwners: [ObjectIdentifier: MatchRoomSocketOwner] = [:]
    private var retiringConnections: [ObjectIdentifier: MatchRoomRetiringTCPConnection] = [:]
    private var retiringListener: MatchRoomSocketOwner?
    private var instances: [MatchRoomMultilinkPath.Kind: UInt64] = [:]
    private var running = false
    private var generation: UInt64 = 0

    /// 沿用 ADR-0020 暂定入房护栏；多路生产期限等待实测核定。
    public init(binding: MatchRoomTransportBinding = .any, port: UInt16 = MatchRoomTransportDefaults.port,
                legacy: MatchRoomHostTransport? = nil, multilink: MatchRoomMultilinkHostAdapter? = nil,
                handshakeTimeout: TimeInterval = 6,
                pathClassifier: ((MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)? = nil) {
        self.binding = binding
        self.port = port
        self.legacy = legacy
        self.multilink = multilink
        self.handshakeTimeout = handshakeTimeout
        self.pathClassifier = pathClassifier
    }

    public var boundEndpoint: MatchRoomTransportEndpoint? {
        state.lock()
        defer { state.unlock() }
        return boundEndpointValue
    }

    public func start() throws -> MatchRoomTransportEndpoint {
        guard legacy != nil || multilink != nil else { throw MatchRoomTransportError.invalidLimits }
        guard handshakeTimeout.isFinite, handshakeTimeout > 0,
              multilink == nil || pathClassifier != nil, multilink?.isStopped != true else { throw MatchRoomTransportError.invalidLimits }
        lifecycle.lock()
        defer { lifecycle.unlock() }
        handoff.lock()
        defer { handoff.unlock() }
        state.lock()
        if running, let endpoint = boundEndpointValue {
            state.unlock()
            return endpoint
        }
        if legacy?.isRunning == true {
            state.unlock()
            throw MatchRoomTransportError.invalidLimits
        }
        running = true
        generation &+= 1
        let generation = self.generation
        state.unlock()
        var opened: (MatchRoomSocketOwner, MatchRoomTransportEndpoint)?
        do {
            opened = try openListener()
            if let legacy, let opened { try legacy.start(using: opened.0, endpoint: opened.1) }
        } catch {
            if let opened { retireListener(opened.0) }
            state.lock()
            running = false
            boundEndpointValue = nil
            state.unlock()
            throw error
        }
        guard let opened else {
            throw MatchRoomTransportError.invalidLimits
        }
        state.lock()
        guard running, generation == self.generation else {
            state.unlock()
            retireListener(opened.0)
            throw MatchRoomTransportError.listenFailed(code: SocketCompat.ebadf)
        }
        listener = opened.0
        boundEndpointValue = opened.1
        state.unlock()
        threads.spawn(named: "MatchSticks.RoomVersionedAcceptor") { [weak self] in
            self?.acceptLoop(generation: generation)
        }
        return opened.1
    }

    private func retireListener(_ owner: MatchRoomSocketOwner) {
        state.lock()
        retiringListener = owner
        state.unlock()
        owner.retireAfterShutdown()
    }

    private func openListener() throws -> (MatchRoomSocketOwner, MatchRoomTransportEndpoint) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { throw MatchRoomTransportError.socketCreationFailed(SocketCompat.lastError) }
        let listener = MatchRoomSocketOwner(fd)
        do {
            let resolved: MatchRoomResolvedBinding
            switch MatchRoomBindingResolver.resolve(binding) {
            case .failure(let error): throw error
            case .success(let value): resolved = value
            }
            SocketCompat.setReuseAddress(fd)
            let bound = listener.withSocket { MatchRoomBindingResolver.bind(resolved, port: port, to: $0) }
            guard let bound, bound.bindCode == nil else {
                throw MatchRoomTransportError.bindFailed(host: resolved.addressString, port: port,
                                                         code: bound?.bindCode ?? SocketCompat.lastError)
            }
            guard (listener.withSocket { SocketCompat.listenSocket($0, backlog: 16) } ?? -1) == 0 else {
                throw MatchRoomTransportError.listenFailed(code: SocketCompat.lastError)
            }
            guard var local = listener.withSocket({ SocketCompat.localAddress($0) }) ?? nil,
                  listener.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
                throw MatchRoomTransportError.listenFailed(code: SocketCompat.lastError)
            }
            return (listener, MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &local),
                                                         port: SocketCompat.port(of: local)))
        } catch {
            retireListener(listener)
            throw error
        }
    }

    private func acceptLoop(generation: UInt64) {
        while true {
            state.lock()
            let active = running && self.generation == generation
            let listener = self.listener
            state.unlock()
            guard active, let listener else { return }
            guard let readable = listener.withSocket({ SocketCompat.waitReadable($0, timeoutMs: 100) }) else { return }
            guard readable else { continue }
            let fd = listener.withSocket { SocketCompat.acceptSocket($0) } ?? -1
            guard fd >= 0 else { continue }
            admit(fd, generation: generation)
        }
    }

    private func admit(_ fd: Int32, generation: UInt64) {
        let owner = MatchRoomSocketOwner(fd)
        _ = owner.withSocket { SocketCompat.setBlocking($0) }
        _ = owner.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 0, microseconds: 100_000) }
        _ = owner.withSocket { SocketCompat.setSendTimeout($0, seconds: 0, microseconds: 250_000) }
        _ = owner.withSocket { SocketCompat.setNoDelay($0) }
        if case .failed = owner.withSocket({ DirectInterface.bindAccepted(fd: $0) }) {
            owner.retireAfterShutdown()
            return
        }
        let identity = ObjectIdentifier(owner)
        state.lock()
        guard running, self.generation == generation, pending.count < 8 else {
            state.unlock()
            owner.retireAfterShutdown()
            return
        }
        pending[identity] = owner
        if owner.notifyOnRelease({ [weak self] in self?.forgetReleased(identity) }) {
            retiringOwners[identity] = owner
        }
        state.unlock()
        threads.spawn(named: "MatchSticks.RoomVersionGate") { [weak self] in
            self?.dispatch(owner, identity: identity, generation: generation)
        }
    }

    private func dispatch(_ owner: MatchRoomSocketOwner, identity: ObjectIdentifier, generation: UInt64) {
        var stream = MatchRoomEntryFrameStream()
        var received: [UInt8] = []
        let deadline = Date().addingTimeInterval(handshakeTimeout)
        while stream.lockedVersion == nil {
            guard isRunning(generation: generation) else { forgetPending(identity); owner.retireWithoutWaiting(); return }
            if Date() >= deadline { forgetPending(identity); owner.retireAfterShutdown(); return }
            guard let readable = owner.withSocket({ SocketCompat.waitReadable($0, timeoutMs: 100) }) else {
                forgetPending(identity)
                return
            }
            guard readable else { continue }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = owner.withSocket { SocketCompat.receive($0, &buffer, buffer.count) } ?? -1
            guard count > 0 else {
                forgetPending(identity)
                owner.retireAfterShutdown()
                return
            }
            received += buffer[..<count]
            let steps = stream.feed(Array(buffer[..<count]))
            if steps.contains(where: {
                if case .violated = $0 { return true }; return false
            }) {
                forgetPending(identity)
                owner.retireAfterShutdown()
                return
            }
        }
        state.lock()
        pending.removeValue(forKey: identity)
        let allowed = running && self.generation == generation
        state.unlock()
        guard allowed else { owner.retireWithoutWaiting(); return }
        switch stream.lockedVersion {
        case .v1:
            handoff.lock()
            state.lock()
            let allowedV1 = running && self.generation == generation
            if allowedV1 { retiringOwners.removeValue(forKey: identity) }
            state.unlock()
            guard allowedV1, let legacy else {
                handoff.unlock()
                owner.retireAfterShutdown()
                return
            }
            legacy.admit(owner.fd, initialBytes: received, owner: owner)
            handoff.unlock()
        case .v2:
            guard let multilink, let pathClassifier,
                  let interface = localInterface(of: owner), let kind = pathClassifier(interface),
                  kind != .bluetooth else {
                owner.retireAfterShutdown()
                return
            }
            let instance = nextInstance(for: kind)
            let connection = MatchRoomTCPMultilinkConnection(accepted: owner, initialBytes: received,
                                                              handshakeTimeout: handshakeTimeout)
            let connectionIdentity = ObjectIdentifier(connection)
            handoff.lock()
            state.lock()
            guard running, self.generation == generation,
                  active.count < MatchRoomProtocol.maxMembers * MatchRoomMultilinkPath.Kind.allCases.count else {
                state.unlock()
                handoff.unlock()
                connection.stopAndWait()
                return
            }
            active[connectionIdentity] = connection
            retiringConnections[connectionIdentity] = MatchRoomRetiringTCPConnection(connection)
            state.unlock()
            multilink.attach(connection, kind: kind, instanceID: instance, at: MatchRoomSystemClock().now())
            connection.onTerminate = { [weak self, weak connection] in
                if let connection { self?.forget(connection) }
            }
            state.lock()
            let shouldStart = running && self.generation == generation
            state.unlock()
            if shouldStart { connection.start() } else { connection.stopAndWait() }
            handoff.unlock()
        case nil:
            owner.retireAfterShutdown()
        }
    }

    private func localInterface(of owner: MatchRoomSocketOwner) -> MatchRoomTCPLocalInterface? {
        guard var local = owner.withSocket({ SocketCompat.localAddress($0) }) ?? nil else { return nil }
        let address = SocketCompat.hostOrderAddress(of: &local)
        let candidate = DirectInterface.select(localAddress: address, candidates: DirectInterface.ipv4Candidates())
        let bound = owner.withSocket { DirectInterface.boundInterfaceIndex(fd: $0) } ?? nil
        return MatchRoomTCPLocalInterface(name: candidate?.name, index: bound ?? candidate?.index,
                                          address: SocketCompat.ipString(of: &local))
    }

    private func nextInstance(for kind: MatchRoomMultilinkPath.Kind) -> UInt64 {
        state.lock()
        defer { state.unlock() }
        let value = (instances[kind] ?? 0) + 1
        instances[kind] = value
        return value
    }

    private func isRunning(generation: UInt64) -> Bool {
        state.lock()
        defer { state.unlock() }
        return running && self.generation == generation
    }

    private func forgetPending(_ identity: ObjectIdentifier) {
        state.lock()
        let owner = pending.removeValue(forKey: identity)
        state.unlock()
        owner?.retireWithoutWaiting()
    }

    private func forget(_ connection: MatchRoomTCPMultilinkConnection) {
        state.lock()
        active.removeValue(forKey: ObjectIdentifier(connection))
        state.unlock()
    }

    private func forgetReleased(_ identity: ObjectIdentifier) {
        state.lock()
        retiringOwners.removeValue(forKey: identity)
        state.unlock()
    }

    public var resources: MatchRoomTransportResources {
        state.lock()
        retiringOwners = retiringOwners.filter { !$0.value.isReleased }
        retiringConnections = retiringConnections.filter { $0.value.connection != nil }
        if retiringListener?.isReleased == true { retiringListener = nil }
        let open = MatchRoomSocketOwner.openSocketCount(listed: Array(pending.values),
            retiring: Array(retiringOwners.values), listening: listener ?? retiringListener)
        let live = threads.activeCount + retiringConnections.values.reduce(0) {
            $0 + ($1.connection?.resources.liveThreads ?? 0)
        }
        let includeLegacy = running || listener != nil
        state.unlock()
        let legacyResources = includeLegacy
            ? legacy?.connectionResources ?? MatchRoomTransportResources(openSockets: 0, liveThreads: 0)
            : MatchRoomTransportResources(openSockets: 0, liveThreads: 0)
        return MatchRoomTransportResources(openSockets: open + legacyResources.openSockets,
                                          liveThreads: live + legacyResources.liveThreads)
    }

    public func stop() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        handoff.lock()
        state.lock()
        let includeLegacy = running || listener != nil
        running = false
        generation &+= 1
        let listener = self.listener
        retiringListener = listener
        self.listener = nil
        let pending = self.pending
        self.pending = [:]
        let active = self.active
        self.active = [:]
        boundEndpointValue = nil
        state.unlock()
        if includeLegacy, let legacy { _ = legacy.stop() }
        multilink?.stop()
        for connection in active.values { connection.stopAndWait() }
        for owner in pending.values { owner.retireWithoutWaiting() }
        listener?.retireAfterShutdown()
        // 先释放 handoff 再等待后台线程退出：RoomVersionGate 在 pathClassifier 等锁外步骤完成后需要获取
        // handoff 复查 running / generation，持 handoff 等待 threads.waitAll 会形成 3 秒死锁（#717）。
        handoff.unlock()
        _ = threads.waitAll(timeout: 3)
    }
}
