import Foundation

public enum MatchRoomMultilinkBluetoothGate: Sendable, Hashable {
    case productionDisabled
    case simulationOnly
    case experimentalBridgeOptIn

    public static let defaultGate: MatchRoomMultilinkBluetoothGate = .productionDisabled

    public var permitsMultilinkConnection: Bool {
        self == .simulationOnly || self == .experimentalBridgeOptIn
    }

    public var permitsExperimentalBridge: Bool {
        self == .experimentalBridgeOptIn
    }
}

public enum MatchRoomMultilinkBluetoothError: Error, Sendable, Hashable {
    case productionGateClosed
    case adapterUnavailable
    case invalidLimits
    case linkOpenFailed
}

private struct MatchRoomMultilinkBLEOutbox {
    private struct Frame {
        let data: Data
        let enqueuedAt: TimeInterval
    }

    enum Next {
        case fragment(Data, UInt64)
        case drained
        case paused
        case stalled
        case unavailable
        case sarFailure(MatchRoomBluetoothSARError)
    }

    private let maxFrames: Int
    private let maxBytes: Int
    private let stallTimeout: TimeInterval
    private var fragmenter = MatchRoomBluetoothFragmenter()
    private var pending: [Frame] = []
    private var pendingBytes = 0
    private var fragments: [Data] = []
    private var fragmentIndex = 0
    private var inFlightBytes = 0
    private var inFlightEnqueuedAt: TimeInterval?
    private var waitingWriteReady = false
    private var readyToken: UInt64 = 0
    private var driverCallInFlight = false
    private var token: UInt64 = 0

    init(limits: MatchRoomBluetoothLimits) {
        maxFrames = limits.sendQueueFrames
        maxBytes = limits.sendQueueBytes
        stallTimeout = limits.sendStallTimeout
    }

    var isStalled: (TimeInterval) -> Bool {
        { now in
            guard let oldest = inFlightEnqueuedAt ?? pending.first?.enqueuedAt, now.isFinite else { return false }
            return now - oldest >= stallTimeout
        }
    }

    mutating func enqueue(_ data: Data, at now: TimeInterval) -> Bool {
        let frameCount = pending.count + (inFlightBytes > 0 ? 1 : 0)
        guard frameCount < maxFrames, pendingBytes + inFlightBytes + data.count <= maxBytes else { return false }
        pending.append(Frame(data: data, enqueuedAt: now))
        pendingBytes += data.count
        return true
    }

    mutating func clear() {
        pending.removeAll()
        pendingBytes = 0
        fragments.removeAll()
        fragmentIndex = 0
        inFlightBytes = 0
        inFlightEnqueuedAt = nil
        waitingWriteReady = false
        driverCallInFlight = false
    }

    mutating func markWriteReady() {
        readyToken = token
        waitingWriteReady = false
    }

    mutating func next(at now: TimeInterval, mtu: MatchRoomBluetoothMTU) -> Next {
        if waitingWriteReady || driverCallInFlight { return .paused }
        if isStalled(now) { return .stalled }
        while true {
            if fragments.isEmpty {
                guard let next = pending.first else { return .drained }
                pending.removeFirst()
                pendingBytes -= next.data.count
                switch fragmenter.fragment(next.data, mtu: mtu) {
                case .success(let encoded):
                    fragments = encoded
                    fragmentIndex = 0
                    inFlightBytes = next.data.count
                    inFlightEnqueuedAt = next.enqueuedAt
                case .failure(let error):
                    return .sarFailure(error)
                }
            }
            if fragmentIndex >= fragments.count {
                fragments.removeAll()
                fragmentIndex = 0
                inFlightBytes = 0
                inFlightEnqueuedAt = nil
                continue
            }
            driverCallInFlight = true
            token &+= 1
            return .fragment(fragments[fragmentIndex], token)
        }
    }

    mutating func finish(_ token: UInt64, result: MatchRoomBluetoothWriteResult) -> Next {
        guard driverCallInFlight, self.token == token else { return .paused }
        driverCallInFlight = false
        switch result {
        case .accepted:
            fragmentIndex += 1
            return .paused
        case .backpressured:
            waitingWriteReady = readyToken != token
            return .paused
        case .unavailable:
            return .unavailable
        }
    }
}

public final class MatchRoomBluetoothMultilinkConnection: MatchRoomMultilinkLinkConnection, @unchecked Sendable {
    public var onFrame: ((Data) -> Void)?
    public var onClose: ((String) -> Void)?

    private let driver: any MatchRoomBluetoothDriver
    private let peer: MatchRoomBluetoothPeerID
    private let clock: any MatchRoomClock
    private let handshakeTimeout: TimeInterval
    public let simulationChannel = UUID()
    private var outbox: MatchRoomMultilinkBLEOutbox
    private var reassembler: MatchRoomBluetoothReassembler
    private let lock = NSLock()
    private var connected = false
    private var closed = false
    private var completion: ((MatchRoomMultilinkWriteOutcome) -> Void)?
    private var beforeOpen: (data: Data, enqueuedAt: TimeInterval,
                             completion: (MatchRoomMultilinkWriteOutcome) -> Void)?

    var canAcceptSimulatedLink: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !connected && !closed
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected && !closed
    }

    /// 默认队列与超时沿用 ADR-0030 原型护栏，不是实测核定的生产期限。
    public init(driver: any MatchRoomBluetoothDriver, peer: MatchRoomBluetoothPeerID,
                limits: MatchRoomBluetoothLimits = MatchRoomBluetoothLimits(),
                gate: MatchRoomMultilinkBluetoothGate = .productionDisabled,
                clock: any MatchRoomClock = MatchRoomSystemClock()) throws {
        guard gate.permitsMultilinkConnection else { throw MatchRoomMultilinkBluetoothError.productionGateClosed }
        guard driver.adapterState == .poweredOn else { throw MatchRoomMultilinkBluetoothError.adapterUnavailable }
        guard limits.isValid else { throw MatchRoomMultilinkBluetoothError.invalidLimits }
        self.driver = driver
        self.peer = peer
        self.clock = clock
        handshakeTimeout = limits.handshakeTimeout
        outbox = MatchRoomMultilinkBLEOutbox(limits: limits)
        reassembler = MatchRoomBluetoothReassembler(timeout: limits.reassemblyTimeout,
                                                   expectedVersion: MatchRoomMultilinkProtocol.version)
        (driver as? MatchRoomBluetoothSimulatedDriver)?.attach(multilink: self, peer: peer)
    }

    @discardableResult
    public func open() -> Bool {
        lock.lock()
        if connected && !closed {
            lock.unlock()
            return true
        }
        let allowed = !closed
        lock.unlock()
        guard allowed else {
            terminate("linkOpenFailed")
            return false
        }
        let opened = (driver as? MatchRoomBluetoothSimulatedDriver)?.openLink(multilink: self, to: peer)
            ?? driver.openLink(to: peer)
        guard opened else {
            terminate("linkOpenFailed")
            return false
        }
        return true
    }

    public func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        lock.lock()
        guard !closed, self.completion == nil, beforeOpen == nil else {
            lock.unlock()
            completion(.failed("linkUnavailable"))
            return
        }
        if !connected {
            beforeOpen = (data, resolve(nil), completion)
            lock.unlock()
            return
        }
        guard outbox.enqueue(data, at: resolve(nil)) else {
            lock.unlock()
            terminate("sendQueueOverflow")
            completion(.failed("sendQueueOverflow"))
            return
        }
        self.completion = completion
        lock.unlock()
        flush()
    }

    public func close() { terminate("stopped") }

    public func driverDidConnectLink(at now: TimeInterval? = nil) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            driver.closeLink(peer)
            return
        }
        connected = true
        if let pending = beforeOpen {
            if outbox.enqueue(pending.data, at: pending.enqueuedAt) {
                beforeOpen = nil
                completion = pending.completion
            } else {
                lock.unlock()
                terminate("sendQueueOverflow")
                return
            }
        }
        lock.unlock()
        flush()
    }

    public func driverDidDisconnectLink(reason: MatchRoomBluetoothClientDropReason = .peerDisconnected,
                                        at now: TimeInterval? = nil) {
        terminate("peerDisconnected")
    }

    public func driverDidChangeAdapterState(_ newState: MatchRoomBluetoothAdapterState,
                                            at now: TimeInterval? = nil) {
        if newState != .poweredOn { terminate("adapterUnavailable") }
    }

    public func driverDidReceiveFragment(_ fragment: Data, at now: TimeInterval? = nil) {
        let timestamp = resolve(now)
        lock.lock()
        guard !closed else { lock.unlock(); return }
        let result = reassembler.receive(fragment, at: timestamp)
        lock.unlock()
        switch result {
        case .success(.incomplete):
            return
        case .success(.frame(let data)):
            lock.lock()
            let callback = closed ? nil : onFrame
            lock.unlock()
            callback?(data)
        case .failure(let error):
            terminate("sarError(\(error))")
        }
    }

    public func driverDidBecomeReadyToWrite(at now: TimeInterval? = nil) {
        lock.lock()
        outbox.markWriteReady()
        lock.unlock()
        flush()
    }

    public func step(at now: TimeInterval? = nil) {
        let timestamp = resolve(now)
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        let failure = reassembler.checkTimeout(at: timestamp)
        let stalled = outbox.isStalled(timestamp)
        let handshakeExpired = beforeOpen.map { timestamp >= $0.enqueuedAt + handshakeTimeout } ?? false
        lock.unlock()
        if handshakeExpired {
            terminate("handshakeTimedOut")
        } else if failure != nil {
            terminate("reassemblyTimedOut")
        } else if stalled {
            terminate("sendStalled")
        } else {
            flush()
        }
    }

    private func flush() {
        while true {
            lock.lock()
            guard !closed, connected, completion != nil else {
                lock.unlock()
                return
            }
            lock.unlock()
            let mtu = driver.negotiatedMTU(for: peer)
            lock.lock()
            guard !closed, connected else {
                lock.unlock()
                return
            }
            let next = outbox.next(at: resolve(nil), mtu: mtu)
            lock.unlock()
            switch next {
            case .drained:
                lock.lock()
                let finished = completion
                completion = nil
                lock.unlock()
                finished?(.completed)
                return
            case .paused:
                return
            case .stalled:
                terminate("sendStalled")
                return
            case .unavailable:
                terminate("linkUnavailable")
                return
            case .sarFailure(let error):
                terminate("sarError(\(error))")
                return
            case .fragment(let fragment, let token):
                let result = (driver as? MatchRoomBluetoothSimulatedDriver)?
                    .writeFragment(multilink: self, fragment, to: peer)
                    ?? driver.writeFragment(fragment, to: peer)
                lock.lock()
                if closed {
                    lock.unlock()
                    return
                }
                let next = outbox.finish(token, result: result)
                lock.unlock()
                if case .unavailable = next {
                    terminate("linkUnavailable")
                    return
                }
            }
        }
    }

    private func terminate(_ reason: String) {
        lock.lock()
        let first = !closed
        guard first else {
            lock.unlock()
            return
        }
        closed = true
        connected = false
        let closeCallback = first ? onClose : nil
        let writeCallback = first ? completion : nil
        let beforeOpenCallback = first ? beforeOpen?.completion : nil
        onClose = nil
        onFrame = nil
        completion = nil
        beforeOpen = nil
        outbox.clear()
        lock.unlock()
        closeCallback?(reason)
        writeCallback?(.failed(reason))
        beforeOpenCallback?(.failed(reason))
        if let simulated = driver as? MatchRoomBluetoothSimulatedDriver {
            simulated.detach(multilink: self, peer: peer)
            simulated.closeLink(multilink: self, to: peer)
        } else {
            driver.closeLink(peer)
        }
    }

    private func resolve(_ now: TimeInterval?) -> TimeInterval {
        guard let now, now.isFinite else { return clock.now() }
        return now
    }
}
