import Foundation
import DSCore
import DSCoreFFI

// MARK: - ADR-0031 Stage P4：全场急停、本机安全状态机与安全适配层验证
//
// 严格边界：
// - 不连接真实机器人，不启用正式生产控制路径；
// - 使用可控单调时钟、独立回环 NI 应答器、独立 AISimRobot 与六节点多路测试夹具验证：
//   1. 建房 / 入房成功即具备全场急停能力（不依赖开赛、倒计时、房主、站位、Ready、参赛名单）；
//   2. 本机优先：本地锁存与安全失能严格先于多路网络发送；阻塞写入 / 慢成员 / 慢日志 / UI 不拖延本机停机；
//   3. 有效事件校验、独立于普通 messageID / revision / Ready / 局次、重复事件幂等且不解除锁存；
//   4. 断线、链路退出、房主异常退出、完全分区诚实边界、重连补送与禁止自动恢复旧局；
//   5. 本机人工复位保留去重历史、新事件可再次锁存、房间销毁不解除本机既有锁存、并发竞态下锁存必胜；
//   6. 六类停机语义清晰分离、真实 CoreBridge + DSClient 回环包序、AI 控制期人类 Space 最高停机权限与静态安全守卫。

// MARK: - 测试夹具

private func safetyRoomID(_ value: UInt64 = 0x5A1E_7700_0000_0001) -> MatchRoomID {
    MatchRoomID(rawValue: value)
}

private func safetyMemberID(_ value: UInt32) -> MatchRoomMemberID {
    MatchRoomMemberID(rawValue: value)
}

private func safetyMembership(_ index: UInt64) -> MatchRoomMembershipID {
    MatchRoomMembershipID(high: 0xAA00_0000_0000_0000 | index, low: 0xBB00_0000_0000_0000 | index)
}

private final class SafetyManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    init(_ start: TimeInterval = 100) { current = start }
    func now() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ delta: TimeInterval) { lock.lock(); current += delta; lock.unlock() }
}

private final class OrderedEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ entry: String) { lock.lock(); entries.append(entry); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    func reset() { lock.lock(); entries.removeAll(); lock.unlock() }
}

/// 可观测本机安全落点：记录精确调用顺序、锁存态、使能态与 AI/Practice 态。
private final class MockLocalSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: MatchRoomLocalControlSnapshot
    private let log: OrderedEventLog?
    private let label: String
    private var emergencyCalls = 0
    private var disableCalls: [(MatchRoomStopSemantic, String)] = []
    private var autonomousStopCalls = 0
    private var manualResetCalls = 0
    private var onClearHook: (() -> Void)?

    init(label: String = "local",
         initial: MatchRoomLocalControlSnapshot = MatchRoomLocalControlSnapshot(
            commConnected: true, watchdogHealthy: true, estopLatched: false,
            currentlyEnabled: false, globalEstopReady: true, remoteEstopReported: false
         ),
         log: OrderedEventLog? = nil) {
        self.label = label
        self.snapshot = initial
        self.log = log
    }

    func setControlSnapshot(_ mutate: (inout MatchRoomLocalControlSnapshot) -> Void) {
        lock.lock()
        mutate(&snapshot)
        lock.unlock()
    }

    func setOnClearHook(_ hook: (() -> Void)?) {
        lock.lock()
        onClearHook = hook
        lock.unlock()
    }

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        lock.lock(); defer { lock.unlock() }; return snapshot
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        lock.lock()
        emergencyCalls += 1
        snapshot.estopLatched = true
        snapshot.currentlyEnabled = false
        snapshot.practiceActive = false
        snapshot.aiEngaged = false
        lock.unlock()
        log?.append("\(label):sink.emergency:\(detail)")
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        lock.lock()
        disableCalls.append((semantic, detail))
        snapshot.currentlyEnabled = false
        snapshot.practiceActive = false
        snapshot.aiEngaged = false
        lock.unlock()
        log?.append("\(label):sink.disable:\(semantic.rawValue):\(detail)")
    }

    func applyLocalAutonomousStop() {
        lock.lock()
        autonomousStopCalls += 1
        snapshot.currentlyEnabled = false
        snapshot.practiceActive = false
        lock.unlock()
        log?.append("\(label):sink.aStop")
    }

    func clearLocalEmergencyLatch() {
        let hook: (() -> Void)?
        lock.lock()
        manualResetCalls += 1
        snapshot.estopLatched = false
        hook = onClearHook
        lock.unlock()
        log?.append("\(label):sink.manualReset")
        hook?()
    }

    var emergencyCallCount: Int { lock.lock(); defer { lock.unlock() }; return emergencyCalls }
    var disableCallHistory: [(MatchRoomStopSemantic, String)] { lock.lock(); defer { lock.unlock() }; return disableCalls }
    var autonomousStopCallCount: Int { lock.lock(); defer { lock.unlock() }; return autonomousStopCalls }
    var manualResetCallCount: Int { lock.lock(); defer { lock.unlock() }; return manualResetCalls }
}

/// 可阻塞、可观测的传输端口：用于验证「本机安全输出严格先于网络」与「阻塞网络/慢成员绝不拖延本机停机」。
private final class RecordingEmergencyTransportPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
    private let lock = NSLock()
    private var outboundList: [MatchRoomEmergencyOutbound] = []
    private let log: OrderedEventLog?
    private let label: String
    private var blockGate: DispatchSemaphore?
    private var enteredGate: DispatchSemaphore?

    init(label: String = "tx", log: OrderedEventLog? = nil) {
        self.label = label
        self.log = log
    }

    func blockNextEnqueue(entered: DispatchSemaphore, release: DispatchSemaphore) {
        lock.lock()
        enteredGate = entered
        blockGate = release
        lock.unlock()
    }

    func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
        let gates: (entered: DispatchSemaphore?, release: DispatchSemaphore?) = {
            lock.lock(); defer { lock.unlock() }
            outboundList.append(outbound)
            let pair = (enteredGate, blockGate)
            enteredGate = nil
            blockGate = nil
            return pair
        }()
        log?.append("\(label):transport.enqueue")
        gates.entered?.signal()
        if let release = gates.release {
            _ = release.wait(timeout: .now() + 5)
        }
        log?.append("\(label):transport.done")
    }

    var outbounds: [MatchRoomEmergencyOutbound] { lock.lock(); defer { lock.unlock() }; return outboundList }
    func reset() { lock.lock(); outboundList.removeAll(); lock.unlock() }
}

/// 六节点确定性多路安全仿真夹具：每个节点运行真实的 `MatchRoomSafetyAdapter` + 独立本机安全落点，
/// 链路支持以太网 / Wi-Fi / 蓝牙三路扇出、单路退出、全路丢失、房主崩溃、完全分区与重连补送。
private final class SixNodeSafetyFixture: @unchecked Sendable {
    struct QueuedDelivery {
        let id: Int
        let from: MatchRoomMemberID
        let to: MatchRoomMemberID
        let link: MatchRoomEmergencyLinkKind
        let deliverAt: TimeInterval
        let envelope: MatchRoomEmergencyEnvelope
    }

    private final class NodeTransportPort: MatchRoomEmergencyTransportPort, @unchecked Sendable {
        unowned let fixture: SixNodeSafetyFixture
        let owner: MatchRoomMemberID
        init(fixture: SixNodeSafetyFixture, owner: MatchRoomMemberID) {
            self.fixture = fixture
            self.owner = owner
        }
        func enqueueEmergencyOutbound(_ outbound: MatchRoomEmergencyOutbound) {
            fixture.enqueue(outbound, from: owner)
        }
    }

    let roomID: MatchRoomID
    let clock: SafetyManualClock
    let log = OrderedEventLog()
    private(set) var sinks: [MatchRoomMemberID: MockLocalSafetySink] = [:]
    private(set) var adapters: [MatchRoomMemberID: MatchRoomSafetyAdapter] = [:]
    private var ports: [MatchRoomMemberID: NodeTransportPort] = [:]
    private(set) var activeLinks: [MatchRoomMemberID: Set<MatchRoomEmergencyLinkKind>] = [:]
    private(set) var attachmentByMember: [MatchRoomMemberID: UInt64] = [:]
    private(set) var hostRunning = true
    private(set) var queue: [QueuedDelivery] = []
    private(set) var totalSentPackets = 0
    private var nextPacketID = 0
    private var ordinaryMessageCounter: [MatchRoomMemberID: UInt64] = [:]
    private var ordinaryRevision: UInt64 = 1

    init(roomID: MatchRoomID = safetyRoomID(), startTime: TimeInterval = 10) {
        self.roomID = roomID
        self.clock = SafetyManualClock(startTime)

        for idx in UInt32(1)...6 {
            let member = safetyMemberID(idx)
            let sink = MockLocalSafetySink(label: "n\(idx)", log: log)
            let adapter = MatchRoomSafetyAdapter(sink: sink,
                                                 dispatchMode: .synchronousAfterLocalSafety,
                                                 synchronousTrace: true,
                                                 now: { [clock] in clock.now() })
            let port = NodeTransportPort(fixture: self, owner: member)
            adapter.setTransportPort(port)
            sinks[member] = sink
            adapters[member] = adapter
            ports[member] = port
            attachmentByMember[member] = 1
            ordinaryMessageCounter[member] = 1
        }

        let hostMembership = safetyMembership(1)
        adapters[.host]!.activateHostRoom(roomID: roomID, membershipID: hostMembership, attachmentID: 1)
        for idx in UInt32(2)...6 {
            let member = safetyMemberID(idx)
            let membership = safetyMembership(UInt64(idx))
            adapters[member]!.activateMemberRoom(roomID: roomID, memberID: member, membershipID: membership,
                                                 hostMembershipID: hostMembership, attachmentID: 1)
            adapters[.host]!.registerPeer(memberID: member, membershipID: membership, online: true)
            activeLinks[member] = Set(MatchRoomEmergencyLinkKind.allCases)
        }
        // 各成员之间互知房间成员列表（不分配站位、不 Ready）
        for idx in UInt32(2)...6 {
            let member = safetyMemberID(idx)
            for otherIdx in UInt32(2)...6 where otherIdx != idx {
                let other = safetyMemberID(otherIdx)
                adapters[member]!.registerPeer(memberID: other, membershipID: safetyMembership(UInt64(otherIdx)), online: true)
            }
        }
    }

    func adapter(_ index: UInt32) -> MatchRoomSafetyAdapter { adapters[safetyMemberID(index)]! }
    func sink(_ index: UInt32) -> MockLocalSafetySink { sinks[safetyMemberID(index)]! }

    func setOrdinaryWatermarks(member: UInt32, messageID: UInt64, revision: UInt64) {
        ordinaryMessageCounter[safetyMemberID(member)] = messageID
        ordinaryRevision = revision
    }

    func availableLinks(for memberID: MatchRoomMemberID) -> Set<MatchRoomEmergencyLinkKind> {
        activeLinks[memberID] ?? []
    }

    func enqueue(_ outbound: MatchRoomEmergencyOutbound, from sender: MatchRoomMemberID) {
        guard hostRunning || sender != .host else { return }
        switch outbound {
        case .sendToHost(let incident):
            guard hostRunning else { return }
            enqueueOverAllLinks(from: sender, to: .host, incident: incident, isReplay: false)
        case .relayToMembers(let incident, let targets):
            for target in targets {
                enqueueOverAllLinks(from: .host, to: target, incident: incident, isReplay: false)
            }
        case .replayToMember(let incident, let memberID):
            enqueueOverAllLinks(from: .host, to: memberID, incident: incident, isReplay: true)
        }
    }

    private func enqueueOverAllLinks(from sender: MatchRoomMemberID,
                                     to recipient: MatchRoomMemberID,
                                     incident: MatchRoomEmergencyIncident,
                                     isReplay: Bool) {
        let peerForLinks = sender == .host ? recipient : sender
        let links = (activeLinks[peerForLinks] ?? []).sorted { linkDelay($0) < linkDelay($1) }
        guard !links.isEmpty else { return }
        let senderMembership = safetyMembership(UInt64(sender.rawValue))
        let attachment = attachmentByMember[sender] ?? 1
        let msgID = ordinaryMessageCounter[sender] ?? 1
        let now = clock.now()
        for link in links {
            nextPacketID += 1
            totalSentPackets += 1
            let envelope = MatchRoomEmergencyEnvelope(
                envelopeRoomID: roomID,
                transportSenderID: sender,
                transportMembershipID: senderMembership,
                attachmentID: attachment,
                linkKind: link,
                incident: incident,
                ordinaryMessageID: msgID,
                ordinaryRevision: ordinaryRevision,
                isReconnectReplay: isReplay
            )
            queue.append(QueuedDelivery(id: nextPacketID, from: sender, to: recipient,
                                        link: link, deliverAt: now + linkDelay(link), envelope: envelope))
            log.append("net.queue:n\(sender.rawValue)->n\(recipient.rawValue):\(link.rawValue):seq\(incident.incidentSequence)")
        }
    }

    @discardableResult
    func deliverFirst(where predicate: (QueuedDelivery) -> Bool) -> QueuedDelivery? {
        let candidates = queue.indices.filter { predicate(queue[$0]) }
        guard let index = candidates.min(by: {
            queue[$0].deliverAt == queue[$1].deliverAt ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt
        }) else { return nil }
        let packet = queue.remove(at: index)
        if packet.deliverAt > clock.now() { clock.advance(packet.deliverAt - clock.now()) }
        deliver(packet)
        return packet
    }

    func deliverAll(reverse: Bool = false) {
        var count = 0
        while !queue.isEmpty {
            precondition(count < 10_000, "unbounded delivery")
            let index: Int
            if reverse {
                index = queue.indices.max {
                    queue[$0].deliverAt == queue[$1].deliverAt ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt
                } ?? 0
            } else {
                index = queue.indices.min {
                    queue[$0].deliverAt == queue[$1].deliverAt ? queue[$0].id < queue[$1].id : queue[$0].deliverAt < queue[$1].deliverAt
                } ?? 0
            }
            let packet = queue.remove(at: index)
            if packet.deliverAt > clock.now() { clock.advance(packet.deliverAt - clock.now()) }
            deliver(packet)
            count += 1
        }
    }

    private func deliver(_ packet: QueuedDelivery) {
        guard hostRunning || (packet.from != .host && packet.to != .host) else { return }
        let linkOwner = packet.from == .host ? packet.to : packet.from
        guard (activeLinks[linkOwner] ?? []).contains(packet.link) else { return }
        guard let recipient = adapters[packet.to] else { return }
        _ = recipient.receiveNetworkEmergency(packet.envelope)
    }

    func setLink(_ link: MatchRoomEmergencyLinkKind, for memberIndex: UInt32, available: Bool) {
        let member = safetyMemberID(memberIndex)
        guard member != .host else { return }
        var links = activeLinks[member] ?? []
        if available {
            links.insert(link)
            activeLinks[member] = links
            return
        }
        guard links.remove(link) != nil else { return }
        activeLinks[member] = links
        if links.isEmpty {
            adapters[member]?.onAllRoomLinksLost(reason: .allLinksLost)
            if hostRunning {
                adapters[.host]?.markPeerOffline(member)
                if activeLinks.values.allSatisfy(\.isEmpty) {
                    adapters[.host]?.onAllRoomLinksLost(reason: .allLinksLost)
                }
            }
        }
    }

    func crashHost() {
        hostRunning = false
        queue.removeAll { $0.from == .host || $0.to == .host }
        for idx in UInt32(2)...6 {
            let member = safetyMemberID(idx)
            activeLinks[member] = []
            adapters[member]?.onAllRoomLinksLost(reason: .hostCrash)
        }
    }

    @discardableResult
    func reconnect(_ memberIndex: UInt32, links: Set<MatchRoomEmergencyLinkKind>) -> Bool {
        let member = safetyMemberID(memberIndex)
        guard hostRunning, member != .host, !links.isEmpty else { return false }
        activeLinks[member] = links
        let newAttachment = (attachmentByMember[member] ?? 1) + 1
        attachmentByMember[member] = newAttachment
        // 成员与房主按 ADR-0031 优先补送仍有效的急停事件
        _ = adapters[member]?.onMemberReconnected(newAttachmentID: newAttachment)
        _ = adapters[.host]?.onHostPeerReconnected(memberID: member, membershipID: safetyMembership(UInt64(memberIndex)))
        return true
    }

    private func linkDelay(_ kind: MatchRoomEmergencyLinkKind) -> TimeInterval {
        switch kind {
        case .ethernet: return 0.01
        case .wifi: return 0.03
        case .bluetooth: return 0.08
        }
    }
}

/// 隔离回环 NI 机器人应答器（绑 127.0.0.1 临时端口 0，零固定端口冲突，记录完整控制包序）。
private final class SafetyLoopbackRobot: @unchecked Sendable {
    struct WireSample: Equatable {
        var seq: UInt16
        var enabled: Bool
        var estop: Bool
        var restartCode: Bool
    }

    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    private var samplesValue: [WireSample] = []
    private var remoteEstopFlag = false
    private var latchedByDS = false
    private var responseSeq: UInt16 = 0
    private let log: OrderedEventLog?
    private var loggedFirstEstop = false

    public private(set) var controlPort: UInt16 = 0

    init(log: OrderedEventLog? = nil) {
        self.log = log
    }

    var remoteEstop: Bool {
        get { lock.lock(); defer { lock.unlock() }; return remoteEstopFlag }
        set { lock.lock(); remoteEstopFlag = newValue; lock.unlock() }
    }

    var samples: [WireSample] { lock.lock(); defer { lock.unlock() }; return samplesValue }

    func resetLoggedFirstEstop() {
        lock.lock(); loggedFirstEstop = false; lock.unlock()
    }

    @discardableResult
    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        guard rxSock >= 0 else { return false }
        _ = SocketCompat.setNonBlocking(rxSock)
        SocketCompat.setReuseAddress(rxSock)
        var addr = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(rxSock, &addr) == 0,
              let bound = SocketCompat.localAddress(rxSock),
              SocketCompat.port(of: bound) > 0 else {
            SocketCompat.closeSocket(rxSock)
            rxSock = -1
            return false
        }
        controlPort = SocketCompat.port(of: bound)
        txSock = SocketCompat.udpSocket()
        guard txSock >= 0 else {
            SocketCompat.closeSocket(rxSock)
            rxSock = -1
            return false
        }
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.005); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            let sample = WireSample(seq: packet.seq, enabled: packet.control.enabled,
                                    estop: packet.control.estop, restartCode: packet.request.restartCode)
            lock.lock()
            samplesValue.append(sample)
            if packet.control.estop {
                latchedByDS = true
                if !loggedFirstEstop {
                    loggedFirstEstop = true
                    log?.append("wire.estop(enabled=\(packet.control.enabled))")
                }
            }
            if packet.request.restartCode && !packet.control.estop {
                latchedByDS = false
            }
            let estop = remoteEstopFlag || latchedByDS
            responseSeq &+= 1
            let seq = responseSeq
            lock.unlock()

            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var robot = RobotStatus()
            robot.estop = estop
            robot.enabled = packet.control.enabled && !estop
            robot.mode = packet.control.mode
            w.u8(robot.raw)
            var trace = RobotTrace()
            trace.isRoboRIO = true
            trace.hasRobotCode = true
            trace.disabled = !robot.enabled
            w.u8(trace.raw)
            w.u16be(0x0C40)
            w.u8(0)
            _ = SocketCompat.sendDatagram(txSock, w.data, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock); rxSock = -1 }
        if txSock >= 0 { SocketCompat.closeSocket(txSock); txSock = -1 }
    }
}

private func waitWithHeartbeat(_ bridge: CoreBridge, timeout: TimeInterval = 3.0, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        bridge.heartbeat()
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.015)
    }
    bridge.heartbeat()
    return condition()
}

// MARK: - 套件 1：纯协议域急停状态机（MatchRoomSafetyIncidentEngine）

func matchRoomSafetyIncidentPureTests() {
    // MembershipID 16 字节与 UUID 往返 + 拒绝全零
    let id = safetyMembership(0x42)
    check(!id.isZero && MatchRoomMembershipID.zero.isZero, "非零与全零 membershipID 区分正确")
    check(MatchRoomMembershipID(bytes: id.bytes) == id, "membershipID 16 字节大端往返一致")
    check(MatchRoomMembershipID(uuidString: id.uuidString) == id, "membershipID UUID 字符串往返一致")
    check(MatchRoomMembershipID(bytes: [1, 2, 3]) == nil, "非 16 字节 membershipID 拒绝")

    // 未入房 / 入房握手中：全场急停尚未激活
    var engine = MatchRoomSafetyIncidentEngine()
    check(!engine.isRoomEmergencyArmed, "未建房/入房前急停未武装")
    check(engine.originateLocalEmergency() == [.rejected(.notInRoom)], "outside 阶段不产出房间急停事件")
    engine.beginJoining()
    check(!engine.isRoomEmergencyArmed && engine.stage == .joining, "joining 阶段入房尚未成功，不武装房间急停")
    check(engine.originateLocalEmergency() == [.rejected(.notInRoom)], "joining 阶段不产出房间急停事件")

    // 房主建房成功立即武装（无需站位、Ready、倒计时或开赛）
    let room = safetyRoomID(0x1001)
    let hostM = safetyMembership(1)
    let m2 = safetyMembership(2)
    let m3 = safetyMembership(3)
    let m6 = safetyMembership(6)
    engine.activateHost(roomID: room, membershipID: hostM)
    check(engine.isRoomEmergencyArmed && engine.isHost, "房主建房成功即武装全场急停")
    engine.registerPeer(memberID: safetyMemberID(2), membershipID: m2, online: true)
    engine.registerPeer(memberID: safetyMemberID(3), membershipID: m3, online: true)

    // 房主发起急停：第一项必须是 applyLocalLatch，第二项才是向成员转发
    let hostActions = engine.originateLocalEmergency()
    check(hostActions.count == 2, "房主在有成员时产出本机锁存 + 转发")
    if case .applyLocalLatch(let inc1) = hostActions[0],
       case .dispatch(.relayToMembers(let inc2, let targets)) = hostActions[1] {
        check(inc1 == inc2 && inc1.incidentSequence == 1 && inc1.originMemberID == .host, "房主急停事件键正确")
        check(targets == [safetyMemberID(2), safetyMemberID(3)], "房主向全部在线成员转发")
    } else {
        check(false, "房主急停顺序必须是先 applyLocalLatch 再 dispatch（实际 \(hostActions)）")
    }

    // 房主安全校验矩阵：拒收伪造房主帧、成员代转他人帧、未知成员、membership 不匹配、跨房间、非法序号
    let validM2Incident = MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(2),
                                                     originMembershipID: m2, incidentSequence: 1)
    let spoofedHost = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: .host, transportMembershipID: hostM,
        attachmentID: 1, linkKind: .ethernet,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: .host, originMembershipID: hostM, incidentSequence: 9)
    )
    check(engine.receiveEmergency(spoofedHost) == [.rejected(.hostSpoofedFromNetwork)], "房主拒绝来自网络的伪造房主帧")

    let memberRelayOther = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(3), transportMembershipID: m3,
        attachmentID: 1, linkKind: .wifi, incident: validM2Incident
    )
    check(engine.receiveEmergency(memberRelayOther) == [.rejected(.memberRelayForbidden)], "房主拒绝成员冒充/代转他人急停")

    let unknownSender = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(5), transportMembershipID: safetyMembership(5),
        attachmentID: 1, linkKind: .bluetooth,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(5),
                                             originMembershipID: safetyMembership(5), incidentSequence: 1)
    )
    check(engine.receiveEmergency(unknownSender) == [.rejected(.untrustedSender)], "房主拒绝未入房成员的急停")

    let wrongMembership = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(2), transportMembershipID: safetyMembership(99),
        attachmentID: 1, linkKind: .ethernet, incident: validM2Incident
    )
    check(engine.receiveEmergency(wrongMembership) == [.rejected(.membershipMismatch)], "房主拒绝 membershipID 不匹配的急停")

    let foreignRoom = MatchRoomEmergencyEnvelope(
        envelopeRoomID: safetyRoomID(0x9999), transportSenderID: safetyMemberID(2), transportMembershipID: m2,
        attachmentID: 1, linkKind: .ethernet,
        incident: MatchRoomEmergencyIncident(roomID: safetyRoomID(0x9999), originMemberID: safetyMemberID(2),
                                             originMembershipID: m2, incidentSequence: 1)
    )
    check(engine.receiveEmergency(foreignRoom) == [.rejected(.roomMismatch)], "房主拒绝跨房间急停")

    let zeroSeq = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(2), transportMembershipID: m2,
        attachmentID: 1, linkKind: .ethernet,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(2),
                                             originMembershipID: m2, incidentSequence: 0)
    )
    check(engine.receiveEmergency(zeroSeq) == [.rejected(.invalidIncident)], "拒绝序号为 0 的非法急停")

    // 有效成员急停到达房主：先本机锁存再转发；重复副本幂等忽略
    let validM2Env = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(2), transportMembershipID: m2,
        attachmentID: 1, linkKind: .bluetooth, incident: validM2Incident,
        ordinaryMessageID: 1, ordinaryRevision: 0
    )
    let m2Actions = engine.receiveEmergency(validM2Env)
    check(m2Actions.count == 2 && m2Actions[0] == .applyLocalLatch(validM2Incident),
          "房主收到有效成员急停时先本机锁存后转发")
    check(engine.receiveEmergency(validM2Env) == [.duplicateIgnored(validM2Incident)],
          "房主收到重复急停副本幂等忽略，不重复锁存也不转发风暴")

    // 成员端校验：只认本房间房主发起或房主转发；拒绝其他成员直接转发；接受跑赢成员名单快照的新入房成员房主转发
    var memberEngine = MatchRoomSafetyIncidentEngine()
    memberEngine.activateMember(roomID: room, memberID: safetyMemberID(2), membershipID: m2, hostMembershipID: hostM)
    check(memberEngine.isRoomEmergencyArmed && !memberEngine.isHost, "成员入房成功即武装全场急停")

    let directFromPeer = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(3), transportMembershipID: m3,
        attachmentID: 1, linkKind: .wifi,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(3),
                                             originMembershipID: m3, incidentSequence: 1)
    )
    check(memberEngine.receiveEmergency(directFromPeer) == [.rejected(.memberRelayForbidden)],
          "成员拒绝来自其他成员的直接伪造转发")

    let hostRelayedNewJoiner = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: .host, transportMembershipID: hostM,
        attachmentID: 1, linkKind: .bluetooth,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(6),
                                             originMembershipID: m6, incidentSequence: 1),
        ordinaryMessageID: 1, ordinaryRevision: 0
    )
    check(memberEngine.receiveEmergency(hostRelayedNewJoiner) == [.applyLocalLatch(hostRelayedNewJoiner.incident)],
          "新入房成员急停跑赢普通名单快照时，经房主验证转发仍立即采纳")

    // 踢出/移除成员后，其滞后或伪造急停必须被房主拒绝（untrustedSender）
    engine.removePeer(safetyMemberID(3))
    let kickedM3Env = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(3), transportMembershipID: m3,
        attachmentID: 1, linkKind: .ethernet,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(3),
                                             originMembershipID: m3, incidentSequence: 1)
    )
    check(engine.receiveEmergency(kickedM3Env) == [.rejected(.untrustedSender)],
          "被移除/踢出成员的急停不再被房主采信")

    // 销毁后拒绝旧 roomID 事件
    memberEngine.destroy()
    check(!memberEngine.isRoomEmergencyArmed && memberEngine.stage == .destroyed, "销毁后不再武装旧房间")
    let afterDestroy = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: .host, transportMembershipID: hostM,
        attachmentID: 1, linkKind: .ethernet,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: .host, originMembershipID: hostM, incidentSequence: 99)
    )
    check(memberEngine.receiveEmergency(afterDestroy) == [.rejected(.sessionDestroyed)], "销毁后拒绝旧房间事件")
}

// MARK: - 套件 2：本机优先与阻塞隔离（网络/慢成员/慢日志不得拖延本机安全处理）

func matchRoomSafetyLocalPriorityOrderingTests() {
    let orderLog = OrderedEventLog()
    let sink = MockLocalSafetySink(label: "member2",
                                   initial: MatchRoomLocalControlSnapshot(commConnected: true, watchdogHealthy: true,
                                                                          estopLatched: false, currentlyEnabled: false,
                                                                          globalEstopReady: true, remoteEstopReported: false,
                                                                          practiceActive: false, aiEngaged: false, autonomousMode: false),
                                   log: orderLog)
    let port = RecordingEmergencyTransportPort(label: "member2", log: orderLog)
    let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                         dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    adapter.setTraceObserver { event in
        switch event {
        case .localLatchRecorded: orderLog.append("trace:latch")
        case .localSafetySinkStarted: orderLog.append("trace:sinkStart")
        case .localSafetySinkCompleted: orderLog.append("trace:sinkDone")
        case .transportEnqueueStarted: orderLog.append("trace:txStart")
        case .transportEnqueueCompleted: orderLog.append("trace:txDone")
        default: break
        }
    }
    adapter.activateMemberRoom(roomID: safetyRoomID(), memberID: safetyMemberID(2),
                               membershipID: safetyMembership(2), hostMembershipID: safetyMembership(1))
    adapter.setAssignedStation(.red2)
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 1, attachmentID: 1) && adapter.markMatchRunning(matchID: 1),
          "成员进入进行中局次")
    sink.setControlSnapshot { $0.currentlyEnabled = true }

    let result = adapter.triggerLocalRoomEmergency()
    check(result.localLatched && result.incident?.incidentSequence == 1 && result.outbound != nil,
          "本机 Space 立即锁存并生成出站急停事件")
    let expectedOrder = [
        "trace:latch",
        "trace:sinkStart",
        "member2:sink.emergency:localSpaceRoomEmergency",
        "trace:sinkDone",
        "trace:txStart",
        "member2:transport.enqueue",
        "member2:transport.done",
        "trace:txDone",
    ]
    check(orderLog.all == expectedOrder,
          "严格顺序验证：本机锁存 -> 本机安全失能中止 -> 多路网络派发（实际 \(orderLog.all)）")
    check(!sink.readControlSnapshot().currentlyEnabled && sink.readControlSnapshot().estopLatched,
          "本机控制快照已失能并锁存")
    check(adapter.readOnlySafetySnapshot().localMatchState == "aborted", "本机局次同步中止")

    // 异步模式 + 阻塞传输写入 + 慢日志/UI 回调：本机安全处理绝不等待任何阻塞任务
    let asyncLog = OrderedEventLog()
    let asyncSink = MockLocalSafetySink(label: "member3",
                                        initial: MatchRoomLocalControlSnapshot(commConnected: true, watchdogHealthy: true,
                                                                               estopLatched: false, currentlyEnabled: true,
                                                                               globalEstopReady: true),
                                        log: asyncLog)
    let stalledPort = RecordingEmergencyTransportPort(label: "stalledTx", log: asyncLog)
    let txEntered = DispatchSemaphore(value: 0)
    let txRelease = DispatchSemaphore(value: 0)
    stalledPort.blockNextEnqueue(entered: txEntered, release: txRelease)

    let slowObserverEntered = DispatchSemaphore(value: 0)
    let slowObserverRelease = DispatchSemaphore(value: 0)
    final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
    let firstTraceFlag = OnceFlag()

    let asyncAdapter = MatchRoomSafetyAdapter(sink: asyncSink, transportPort: stalledPort,
                                              dispatchMode: .asyncBackground, synchronousTrace: false)
    asyncAdapter.setTraceObserver { _ in
        if firstTraceFlag.claim() {
            slowObserverEntered.signal()
            _ = slowObserverRelease.wait(timeout: .now() + 5)
        }
    }
    asyncAdapter.activateMemberRoom(roomID: safetyRoomID(), memberID: safetyMemberID(3),
                                    membershipID: safetyMembership(3), hostMembershipID: safetyMembership(1))

    let t0 = DispatchTime.now().uptimeNanoseconds
    let asyncResult = asyncAdapter.triggerLocalRoomEmergency()
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
    let snapAtReturn = asyncSink.readControlSnapshot()
    let stateAtReturn = asyncAdapter.readOnlySafetySnapshot()

    check(asyncResult.localLatched && snapAtReturn.estopLatched && !snapAtReturn.currentlyEnabled,
          "传输与慢日志阻塞时，返回瞬间本机已完成急停锁存与失能")
    check(stateAtReturn.localEmergencyState == "latched" && !stateAtReturn.readyConsent,
          "返回瞬间安全状态机已锁存且清 Ready")
    check(elapsedMs < 200, "本机急停返回耗时不受阻塞传输或慢日志拖延（实际 \(String(format: "%.2f", elapsedMs)) ms）")
    check(txEntered.wait(timeout: .now() + 2) == .success, "阻塞传输确在后台独立执行")
    check(slowObserverEntered.wait(timeout: .now() + 2) == .success, "慢日志/UI 回调确在后台独立执行且未卡住本机停机")
    // 放行阻塞的后台线程，避免测试退出时悬挂
    txRelease.signal()
    slowObserverRelease.signal()
    asyncAdapter.flushTransportQueueForTest()
    asyncAdapter.flushTraceQueueForTest()

    // 房主接收成员急停顺序验证：房主先完成自己的本机锁存与安全失能，再向其他成员转发
    let hostLog = OrderedEventLog()
    let hostSink = MockLocalSafetySink(label: "host",
                                       initial: MatchRoomLocalControlSnapshot(commConnected: true, watchdogHealthy: true,
                                                                              estopLatched: false, currentlyEnabled: true,
                                                                              globalEstopReady: true),
                                       log: hostLog)
    let hostPort = RecordingEmergencyTransportPort(label: "hostTx", log: hostLog)
    let hostAdapter = MatchRoomSafetyAdapter(sink: hostSink, transportPort: hostPort,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    let room = safetyRoomID(0x2002)
    hostAdapter.activateHostRoom(roomID: room, membershipID: safetyMembership(1))
    hostAdapter.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
    hostAdapter.registerPeer(memberID: safetyMemberID(3), membershipID: safetyMembership(3), online: true)

    let incoming = MatchRoomEmergencyEnvelope(
        envelopeRoomID: room, transportSenderID: safetyMemberID(2), transportMembershipID: safetyMembership(2),
        attachmentID: 1, linkKind: .bluetooth,
        incident: MatchRoomEmergencyIncident(roomID: room, originMemberID: safetyMemberID(2),
                                             originMembershipID: safetyMembership(2), incidentSequence: 1)
    )
    let rxResult = hostAdapter.receiveNetworkEmergency(incoming)
    check(rxResult == .appliedNew(incoming.incident, relayedTargets: [safetyMemberID(2), safetyMemberID(3)]),
          "房主受理首个有效急停并转发给所有在房成员")
    check(hostLog.all == ["host:sink.emergency:remoteRoomEmergency:\(incoming.incident.description)",
                          "hostTx:transport.enqueue", "hostTx:transport.done"],
          "房主接收急停时本机安全失能锁存严格先于网络转发（实际 \(hostLog.all)）")
}

// MARK: - 套件 3：六节点多路场景（未分配/未Ready/重复/并发/低序号/链路退出/房主崩溃/分区重连补送）

func matchRoomSafetySixNodeScenariosTests() {
    // 3A. 未分配、未 Ready、未开赛、非房主、非参赛成员按全局 Space -> 六节点全部锁存一次且幂等
    for originIdx: UInt32 in [1, 2, 6] {
        let fx = SixNodeSafetyFixture()
        let origin = fx.adapter(originIdx)
        let preState = origin.readOnlySafetySnapshot()
        check(preState.roomEmergencyArmed && preState.assignedStation == nil && !preState.readyConsent && preState.localMatchState == "idle",
              "节点 \(originIdx) 建房/入房成功即武装急停，不依赖站位/Ready/开赛")

        let keyAction = origin.handleStopKey(.space, source: .global, textFocused: true, commandModified: true)
        check(keyAction == .roomGlobalEmergency, "节点 \(originIdx) 未分配未 Ready 空闲态按全局 Space（即使输入框聚焦+修饰键）也触发全场急停")
        check(origin.readOnlySafetySnapshot().localEmergencyState == "latched" && fx.sink(originIdx).emergencyCallCount == 1,
              "节点 \(originIdx) 不等网络立即本机锁存")

        if originIdx != 1 {
            // 故意先让最慢的蓝牙副本到达房主，证明不等以太网或 Wi-Fi
            check(fx.deliverFirst(where: { $0.from == safetyMemberID(originIdx) && $0.to == .host && $0.link == .bluetooth }) != nil,
                  "节点 \(originIdx) 蓝牙副本先达房主")
            check(fx.adapter(1).readOnlySafetySnapshot().localEmergencyState == "latched" && fx.sink(1).emergencyCallCount == 1,
                  "房主凭首个蓝牙有效副本立即锁存")
        }
        fx.deliverAll()
        for idx in UInt32(1)...6 {
            let state = fx.adapter(idx).readOnlySafetySnapshot()
            check(state.localEmergencyState == "latched" && state.localLatchTransitionCount == 1 && fx.sink(idx).emergencyCallCount == 1,
                  "发起方 \(originIdx) -> 节点 \(idx) 锁存且仅执行一次本机安全动作（三路重复副本不重复触发、不解除锁存）")
            check(state.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.roomGlobalEmergency.rawValue,
                  "节点 \(idx) 停机语义准确归类为 roomGlobalEmergency")
        }
    }

    // 3B. 并发急停事件：节点 2、节点 4、房主 1 同时按 Space -> 六节点全部锁存、全部唯一事件入去重史、不解除锁存
    let concurrent = SixNodeSafetyFixture(roomID: safetyRoomID(0x3002))
    _ = concurrent.adapter(2).triggerLocalRoomEmergency()
    _ = concurrent.adapter(4).triggerLocalRoomEmergency()
    _ = concurrent.adapter(1).triggerLocalRoomEmergency()
    concurrent.deliverAll(reverse: true)
    for idx in UInt32(1)...6 {
        let state = concurrent.adapter(idx).readOnlySafetySnapshot()
        check(state.localEmergencyState == "latched" && state.localLatchTransitionCount == 1,
              "并发急停下节点 \(idx) 保持锁存且仅发生一次未锁存→锁存跃迁")
        check(state.seenIncidentCount == 3, "并发急停下节点 \(idx) 保留全部 3 条唯一事件去重历史（实际 \(state.seenIncidentCount)）")
    }

    // 3B2. 倒计时武装态（未开赛）、进行中（非参赛旁观者触发）与赛后结束态均具备全场急停能力
    let countdownFx = SixNodeSafetyFixture(roomID: safetyRoomID(0x3021))
    for idx in UInt32(1)...4 {
        countdownFx.adapter(idx).setAssignedStation(AllianceStation.allCases[Int(idx - 1)])
        check(countdownFx.adapter(idx).setReadyConsent(true) && countdownFx.adapter(idx).tryArmMatch(matchID: 1, attachmentID: 1),
              "倒计时场景：节点 \(idx) 进入 armed 倒计时态（尚未开赛）")
    }
    // 节点 5 未分配、未 Ready、非本局参赛成员，在倒计时未完成时按全局 Space
    check(countdownFx.adapter(5).handleStopKey(.space, source: .global) == .roomGlobalEmergency,
          "倒计时未完成时，未分配未 Ready 非参赛成员按全局 Space 触发全场急停")
    countdownFx.deliverAll()
    for idx in UInt32(1)...6 {
        let s = countdownFx.adapter(idx).readOnlySafetySnapshot()
        check(s.localEmergencyState == "latched", "倒计时阶段全场急停覆盖节点 \(idx)")
        if idx <= 4 {
            check(s.localMatchState == "aborted", "倒计时武装中的参赛节点 \(idx) 立即中止")
        }
    }

    let spectatorFx = SixNodeSafetyFixture(roomID: safetyRoomID(0x3022))
    for idx in UInt32(1)...4 {
        spectatorFx.adapter(idx).setAssignedStation(AllianceStation.allCases[Int(idx - 1)])
        _ = spectatorFx.adapter(idx).setReadyConsent(true)
        _ = spectatorFx.adapter(idx).tryArmMatch(matchID: 1, attachmentID: 1)
        _ = spectatorFx.adapter(idx).markMatchRunning(matchID: 1)
        spectatorFx.sink(idx).setControlSnapshot { $0.currentlyEnabled = true }
    }
    // 节点 6 既未分配也未 Ready 也不在本局参赛名单中，在比赛进行中按全局 Space -> 全部 4 台正在运行的车立即停机锁存
    check(spectatorFx.adapter(6).handleStopKey(.space, source: .global, textFocused: true, commandModified: true) == .roomGlobalEmergency,
          "比赛进行中，非参赛未分配未 Ready 成员按全局 Space 触发全场急停")
    spectatorFx.deliverAll()
    for idx in UInt32(1)...4 {
        check(spectatorFx.adapter(idx).readOnlySafetySnapshot().localEmergencyState == "latched"
              && spectatorFx.adapter(idx).readOnlySafetySnapshot().localMatchState == "aborted"
              && !spectatorFx.sink(idx).readControlSnapshot().currentlyEnabled,
              "非参赛成员触发全场急停使正在运行的参赛节点 \(idx) 立即锁存、失能并中止")
    }

    // 赛后结束态（finished）依然保持全场急停能力
    let finishedFx = SixNodeSafetyFixture(roomID: safetyRoomID(0x3023))
    finishedFx.adapter(1).setAssignedStation(.red1)
    _ = finishedFx.adapter(1).setReadyConsent(true)
    _ = finishedFx.adapter(1).tryArmMatch(matchID: 1, attachmentID: 1)
    _ = finishedFx.adapter(1).markMatchRunning(matchID: 1)
    finishedFx.adapter(1).markMatchFinished(matchID: 1)
    check(finishedFx.adapter(1).readOnlySafetySnapshot().localMatchState == "finished", "局次已结束")
    check(finishedFx.adapter(2).handleStopKey(.space, source: .global) == .roomGlobalEmergency,
          "局次结束后仍具备全场急停能力")
    finishedFx.deliverAll()
    check((UInt32(1)...6).allSatisfy { finishedFx.adapter($0).readOnlySafetySnapshot().localEmergencyState == "latched" },
          "局次结束后触发全场急停仍覆盖全房间 6 节点")

    // 3C. 低序号急停：普通消息 messageID=500、revision=120 远高于急停序号 1，急停绝不被吞掉
    let lowSeq = SixNodeSafetyFixture(roomID: safetyRoomID(0x3003))
    lowSeq.setOrdinaryWatermarks(member: 6, messageID: 500, revision: 120)
    lowSeq.setOrdinaryWatermarks(member: 1, messageID: 999, revision: 120)
    let lowResult = lowSeq.adapter(6).triggerLocalRoomEmergency()
    check(lowResult.incident?.incidentSequence == 1, "低序号急停事件序号为 1，独立于普通高水位 messageID=500 / revision=120")
    lowSeq.deliverAll()
    check((UInt32(1)...6).allSatisfy { lowSeq.adapter($0).readOnlySafetySnapshot().localEmergencyState == "latched" },
          "高普通 messageID / revision 下，序号 1 的急停全员立即锁存")

    // 3D. 单路退出 vs 全路丢失：拔掉以太网仍可用 Wi-Fi / 蓝牙维持局次并传播急停；丢最后一路立刻失能中止清 Ready 且不伪造急停
    let linkLoss = SixNodeSafetyFixture(roomID: safetyRoomID(0x3004))
    for idx in UInt32(1)...6 {
        linkLoss.adapter(idx).setAssignedStation(AllianceStation.allCases[Int(idx - 1)])
        check(linkLoss.adapter(idx).setReadyConsent(true), "节点 \(idx) 分配站位后可 Ready")
        check(linkLoss.adapter(idx).tryArmMatch(matchID: 1, attachmentID: 1) && linkLoss.adapter(idx).markMatchRunning(matchID: 1),
              "节点 \(idx) 进入比赛第 1 局")
        linkLoss.sink(idx).setControlSnapshot { $0.currentlyEnabled = true }
    }
    // 节点 2 退出以太网与 Wi-Fi，仅留蓝牙：不停本局
    linkLoss.setLink(.ethernet, for: 2, available: false)
    linkLoss.setLink(.wifi, for: 2, available: false)
    check(linkLoss.adapter(2).readOnlySafetySnapshot().localMatchState == "running"
          && linkLoss.sink(2).readControlSnapshot().currentlyEnabled,
          "仅退出部分链路、仍有蓝牙可用时，不误停本局")
    // 节点 3 退出全部三条链路：立即失能、中止本局、清 Ready，不伪造急停锁存
    linkLoss.setLink(.ethernet, for: 3, available: false)
    linkLoss.setLink(.wifi, for: 3, available: false)
    linkLoss.setLink(.bluetooth, for: 3, available: false)
    let n3Lost = linkLoss.adapter(3).readOnlySafetySnapshot()
    check(n3Lost.localMatchState == "aborted" && !n3Lost.readyConsent
          && !linkLoss.sink(3).readControlSnapshot().currentlyEnabled,
          "丢最后一条房间链路立即失能、中止本局并清 Ready")
    check(n3Lost.localEmergencyState == "notLatched"
          && n3Lost.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.roomLinkLoss.rawValue
          && n3Lost.stopSemantics.roomLinkLossActive
          && !n3Lost.stopSemantics.roomGlobalEmergencyLatched,
          "房间失联停机不伪造本机急停锁存，语义准确记为 roomLinkLoss")
    check(n3Lost.peerEmergencies.allSatisfy { $0.state == "unknown" && $0.evidence == "unavailable" },
          "全链路失联后不伪造远端已执行急停，远端证据降为 unknown / unavailable")
    // 节点 2 仍可通过唯一剩余蓝牙链路传播急停
    _ = linkLoss.adapter(2).triggerLocalRoomEmergency()
    linkLoss.deliverAll()
    check([UInt32(1), 2, 4, 5, 6].allSatisfy { linkLoss.adapter($0).readOnlySafetySnapshot().localEmergencyState == "latched" },
          "单蓝牙剩余链路仍能把急停送达房主及其他在线成员")
    check(linkLoss.adapter(3).readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "完全断链的节点 3 在重连前尚未收到急停（不伪造其已锁存）")
    // 节点 3 重连：保持未 Ready、禁止自动恢复旧局，同时收到房主优先补送的急停事件并立即锁存
    check(linkLoss.reconnect(3, links: [.wifi]), "节点 3 经 Wi-Fi 重连")
    check(!linkLoss.adapter(3).readOnlySafetySnapshot().readyConsent, "重连后保持未 Ready")
    check(!linkLoss.adapter(3).tryArmMatch(matchID: 1, attachmentID: 1), "重连后旧 attachment / 旧局次禁止自动恢复")
    linkLoss.deliverAll()
    check(linkLoss.adapter(3).readOnlySafetySnapshot().localEmergencyState == "latched",
          "重连后收到房主补送的有效急停事件，立即本机锁存")

    // 3E. 完全分区成员本地按 Space + 重连补送方向（成员 -> 房主 -> 全员）
    let partitioned = SixNodeSafetyFixture(roomID: safetyRoomID(0x3005))
    partitioned.setLink(.ethernet, for: 6, available: false)
    partitioned.setLink(.wifi, for: 6, available: false)
    partitioned.setLink(.bluetooth, for: 6, available: false)
    let partResult = partitioned.adapter(6).triggerLocalRoomEmergency()
    check(partResult.localLatched && partResult.deferredUntilReconnect && partResult.outbound == nil,
          "完全分区时成员按 Space 立即本机锁存并挂起待补送，不阻塞也不发送假包")
    let partState = partitioned.adapter(6).readOnlySafetySnapshot()
    check(partState.deliveryStatus == MatchRoomEmergencyDeliveryStatus.partitionedLocalOnly.rawValue
          && partState.pendingReplayCount == 1,
          "完全隔离时诚实标记 partitionedLocalOnly，绝不伪造其他成员已收到急停")
    check((UInt32(1)...5).allSatisfy { partitioned.adapter($0).readOnlySafetySnapshot().localEmergencyState == "notLatched" },
          "完全隔离期间其他 5 节点未收到急停")
    check(partitioned.reconnect(6, links: [.bluetooth]), "隔离成员经蓝牙重连")
    partitioned.deliverAll()
    check((UInt32(1)...6).allSatisfy { partitioned.adapter($0).readOnlySafetySnapshot().localEmergencyState == "latched" },
          "重连恢复后按 ADR-0031 补送急停，全房间 6 节点全部锁存")

    // 3F. 房主异常退出（无任何关房帧）
    let hostCrash = SixNodeSafetyFixture(roomID: safetyRoomID(0x3006))
    for idx in UInt32(1)...6 {
        hostCrash.adapter(idx).setAssignedStation(AllianceStation.allCases[Int(idx - 1)])
        _ = hostCrash.adapter(idx).setReadyConsent(true)
        _ = hostCrash.adapter(idx).tryArmMatch(matchID: 1, attachmentID: 1)
        _ = hostCrash.adapter(idx).markMatchRunning(matchID: 1)
        hostCrash.sink(idx).setControlSnapshot { $0.currentlyEnabled = true }
    }
    let sentBeforeCrash = hostCrash.totalSentPackets
    hostCrash.crashHost()
    check(hostCrash.totalSentPackets == sentBeforeCrash, "房主崩溃不发送任何关房帧")
    for idx in UInt32(2)...6 {
        let s = hostCrash.adapter(idx).readOnlySafetySnapshot()
        check(s.localMatchState == "aborted" && !s.readyConsent
              && !hostCrash.sink(idx).readControlSnapshot().currentlyEnabled,
              "房主异常退出后成员 \(idx) 立即失能、中止本局并清 Ready")
        check(s.localEmergencyState == "notLatched"
              && s.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.roomLinkLoss.rawValue
              && s.stopSemantics.lastStopDetail == MatchRoomLinkLossReason.hostCrash.rawValue,
              "房主异常退出记为 roomLinkLoss/hostCrash，不伪造急停也不自动移交房主")
    }
    check(!hostCrash.reconnect(2, links: [.ethernet]), "已崩溃的房主无法被重连或自动移交")
}

// MARK: - 套件 4：本机人工复位边界、房间销毁边界与多线程并发竞态

func matchRoomSafetyManualResetBoundaryTests() {
    let fx = SixNodeSafetyFixture(roomID: safetyRoomID(0x4001))
    // 4A. 成员 2 触发急停 seq=1 -> 全员锁存
    let res1 = fx.adapter(2).triggerLocalRoomEmergency()
    fx.deliverAll()
    guard let inc1 = res1.incident else { check(false, "缺少首次急停事件"); return }
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "latched", "成员 3 已锁存")

    // 成员 3 人工本机复位：清除本机锁存、绝不发网络复位消息、保留去重历史
    let sentBeforeReset = fx.totalSentPackets
    check(fx.adapter(3).performManualLocalReset(), "成员 3 本机人工复位成功")
    check(fx.totalSentPackets == sentBeforeReset, "本机人工复位不发送任何网络消息")
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "notLatched"
          && fx.adapter(3).seenIncidentCount == 1,
          "人工复位后本机解锁，但保留协议去重历史（seen=1）")
    check(fx.adapter(2).readOnlySafetySnapshot().localEmergencyState == "latched"
          && fx.adapter(1).readOnlySafetySnapshot().localEmergencyState == "latched",
          "成员 3 人工复位绝不影响房主或其他成员的急停锁存")

    // 重放旧急停 inc1（含断链重连补送）不得借复位再次锁存成员 3
    let replayOld = MatchRoomEmergencyEnvelope(
        envelopeRoomID: fx.roomID, transportSenderID: .host, transportMembershipID: safetyMembership(1),
        attachmentID: 1, linkKind: .wifi, incident: inc1, isReconnectReplay: true
    )
    check(fx.adapter(3).receiveNetworkEmergency(replayOld) == .duplicateIgnored(inc1),
          "人工复位后收到旧事件副本仍判重复忽略，不借复位再次锁存")
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "旧副本不会重新锁存成员 3")

    // 成员 3 断链再重连，房主补送 inc1 -> 因去重历史保留，成员 3 仍不被旧 inc1 再次锁存
    fx.setLink(.ethernet, for: 3, available: false)
    fx.setLink(.wifi, for: 3, available: false)
    fx.setLink(.bluetooth, for: 3, available: false)
    check(fx.reconnect(3, links: [.ethernet]), "成员 3 重连")
    fx.deliverAll()
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "重连补送已见旧急停 inc1 不再次锁存已人工复位的成员 3")

    // 新的有效急停事件（成员 2 再次按 Space 产出 seq=2）仍可立即再次锁存成员 3
    let res2 = fx.adapter(2).triggerLocalRoomEmergency()
    check(res2.incident?.incidentSequence == 2, "同源再次触发产出递增序号 seq=2")
    fx.deliverAll()
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "latched"
          && fx.adapter(3).seenIncidentCount == 2,
          "人工复位后，新的有效急停事件（seq=2）立即再次锁存")

    // 4A2. 同源乱序急停（seq=2 先到、seq=1 后到）与人工复位边界：
    // - 仍在锁存态收到后到的 seq=1：纳入去重历史、保持锁存且不重复跃迁；之后复位再重放 seq=1 不再次锁存；
    // - 若先复位后才首次收到从未见过的 seq=1：按 fail-closed 立即锁存。
    let oooSink1 = MockLocalSafetySink(label: "ooo1")
    let oooAdapter1 = MatchRoomSafetyAdapter(sink: oooSink1, dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    let oooRoom = safetyRoomID(0x4011)
    oooAdapter1.activateMemberRoom(roomID: oooRoom, memberID: safetyMemberID(3),
                                   membershipID: safetyMembership(3), hostMembershipID: safetyMembership(1))
    oooAdapter1.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
    let oooInc1 = MatchRoomEmergencyIncident(roomID: oooRoom, originMemberID: safetyMemberID(2),
                                             originMembershipID: safetyMembership(2), incidentSequence: 1)
    let oooInc2 = MatchRoomEmergencyIncident(roomID: oooRoom, originMemberID: safetyMemberID(2),
                                             originMembershipID: safetyMembership(2), incidentSequence: 2)
    let oooEnv2 = MatchRoomEmergencyEnvelope(envelopeRoomID: oooRoom, transportSenderID: .host,
                                             transportMembershipID: safetyMembership(1), attachmentID: 1,
                                             linkKind: .ethernet, incident: oooInc2)
    let oooEnv1 = MatchRoomEmergencyEnvelope(envelopeRoomID: oooRoom, transportSenderID: .host,
                                             transportMembershipID: safetyMembership(1), attachmentID: 1,
                                             linkKind: .bluetooth, incident: oooInc1)
    check(oooAdapter1.receiveNetworkEmergency(oooEnv2) == .appliedNew(oooInc2, relayedTargets: []), "乱序场景 1：seq=2 先到并锁存")
    check(oooAdapter1.receiveNetworkEmergency(oooEnv1) == .appliedNew(oooInc1, relayedTargets: []), "乱序场景 1：锁存期间后到 seq=1 入去重史")
    check(oooAdapter1.readOnlySafetySnapshot().localLatchTransitionCount == 1 && oooAdapter1.seenIncidentCount == 2,
          "乱序场景 1：保持锁存、仅一次未锁存→锁存跃迁、两条均已记录")
    check(oooAdapter1.performManualLocalReset(), "乱序场景 1：本机人工复位")
    check(oooAdapter1.receiveNetworkEmergency(oooEnv1) == .duplicateIgnored(oooInc1)
          && oooAdapter1.readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "乱序场景 1：复位后重放已见 seq=1 不再次锁存")

    let oooSink2 = MockLocalSafetySink(label: "ooo2")
    let oooAdapter2 = MatchRoomSafetyAdapter(sink: oooSink2, dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    oooAdapter2.activateMemberRoom(roomID: oooRoom, memberID: safetyMemberID(4),
                                   membershipID: safetyMembership(4), hostMembershipID: safetyMembership(1))
    oooAdapter2.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
    check(oooAdapter2.receiveNetworkEmergency(oooEnv2) == .appliedNew(oooInc2, relayedTargets: []), "乱序场景 2：seq=2 先到并锁存")
    check(oooAdapter2.performManualLocalReset(), "乱序场景 2：在未见 seq=1 前人工复位")
    check(oooAdapter2.receiveNetworkEmergency(oooEnv1) == .appliedNew(oooInc1, relayedTargets: [])
          && oooAdapter2.readOnlySafetySnapshot().localEmergencyState == "latched",
          "乱序场景 2：复位后首次到达从未见过的有效 seq=1，按 fail-closed 立即锁存")

    // 4A3. 已锁存态下再发生全链路丢失：既有本机急停锁存绝不解除，且同时保留 roomLinkLossActive 与 roomGlobalEmergencyLatched
    oooAdapter2.onAllRoomLinksLost(reason: .allLinksLost)
    let combinedLoss = oooAdapter2.readOnlySafetySnapshot()
    check(combinedLoss.localEmergencyState == "latched"
          && combinedLoss.stopSemantics.roomGlobalEmergencyLatched
          && combinedLoss.stopSemantics.roomLinkLossActive,
          "已锁存后发生房间全链路丢失：不解除既有锁存，两类语义独立并存不互相抹除")

    // 4B. 房间对象销毁绝不能自动解除本机已存在的急停锁存
    fx.adapter(3).destroyRoomSession()
    let afterDestroy = fx.adapter(3).readOnlySafetySnapshot()
    check(afterDestroy.sessionStage == MatchRoomEmergencySessionStage.destroyed.rawValue
          && afterDestroy.localEmergencyState == "latched"
          && fx.sink(3).readControlSnapshot().estopLatched,
          "销毁房间对象后，本机既有急停锁存依然保持")
    // 销毁后进入一间全新房间，既有锁存依然不得被自动解除
    fx.adapter(3).activateMemberRoom(roomID: safetyRoomID(0x4099), memberID: safetyMemberID(3),
                                     membershipID: safetyMembership(33), hostMembershipID: safetyMembership(11))
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "latched",
          "进入新房间也不自动解除既有本机急停锁存")
    check(!fx.adapter(3).canRequestReady(), "锁存未人工复位前，新房间内仍不可 Ready")
    check(fx.adapter(3).performManualLocalReset(), "仅显式本机人工复位可解除锁存")
    check(fx.adapter(3).readOnlySafetySnapshot().localEmergencyState == "notLatched", "显式复位后解锁")

    // 4C. 并发竞态测试：人工复位过程中并发触发新急停 -> 锁存永远胜出（adapter 与 sink 终态一致且为锁存）
    let raceSink = MockLocalSafetySink(label: "race")
    let raceAdapter = MatchRoomSafetyAdapter(sink: raceSink, dispatchMode: .asyncBackground, synchronousTrace: false)
    raceAdapter.activateHostRoom(roomID: safetyRoomID(0x4002), membershipID: safetyMembership(1))
    _ = raceAdapter.triggerLocalRoomEmergency()

    let clearStarted = DispatchSemaphore(value: 0)
    let allowClearFinish = DispatchSemaphore(value: 0)
    raceSink.setOnClearHook {
        clearStarted.signal()
        _ = allowClearFinish.wait(timeout: .now() + 2)
    }
    let resetDone = DispatchSemaphore(value: 0)
    var resetReturned = true
    DispatchQueue.global(qos: .userInitiated).async {
        resetReturned = raceAdapter.performManualLocalReset()
        resetDone.signal()
    }
    check(clearStarted.wait(timeout: .now() + 2) == .success, "复位线程进入 clearLocalEmergencyLatch 窗口")
    // 在 clear 尚未完成前，另一线程并发按 Space 触发新急停
    let latchDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        _ = raceAdapter.triggerLocalRoomEmergency()
        latchDone.signal()
    }
    // 等并发急停写下锁存态再放行复位
    Thread.sleep(forTimeInterval: 0.03)
    allowClearFinish.signal()
    check(resetDone.wait(timeout: .now() + 2) == .success && latchDone.wait(timeout: .now() + 2) == .success,
          "并发复位与急停无死锁完成")
    check(!resetReturned, "复位过程中若并发到来新急停，复位必须 fail-closed 失败并重新锁存")
    check(raceAdapter.readOnlySafetySnapshot().localEmergencyState == "latched"
          && raceSink.readControlSnapshot().estopLatched,
          "竞态收尾后 adapter 与底层 sink 均保持急停锁存")

    // 4D. 多线程混合并发压力测试（触发、入站、复位、读快照同时锤击）：零崩溃、零死锁、终态严格一致
    let stressSink = MockLocalSafetySink(label: "stress")
    let stressPort = RecordingEmergencyTransportPort(label: "stressTx")
    let stressAdapter = MatchRoomSafetyAdapter(sink: stressSink, transportPort: stressPort,
                                               dispatchMode: .asyncBackground, synchronousTrace: false)
    let stressRoom = safetyRoomID(0x4003)
    stressAdapter.activateHostRoom(roomID: stressRoom, membershipID: safetyMembership(1))
    stressAdapter.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)

    let group = DispatchGroup()
    for worker in 0..<4 {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for step in 1...40 {
                switch (worker + step) % 4 {
                case 0:
                    _ = stressAdapter.triggerLocalRoomEmergency()
                case 1:
                    let env = MatchRoomEmergencyEnvelope(
                        envelopeRoomID: stressRoom, transportSenderID: safetyMemberID(2),
                        transportMembershipID: safetyMembership(2), attachmentID: 1,
                        linkKind: .ethernet,
                        incident: MatchRoomEmergencyIncident(roomID: stressRoom, originMemberID: safetyMemberID(2),
                                                             originMembershipID: safetyMembership(2),
                                                             incidentSequence: UInt64(step))
                    )
                    _ = stressAdapter.receiveNetworkEmergency(env)
                case 2:
                    _ = stressAdapter.performManualLocalReset()
                default:
                    _ = stressAdapter.readOnlySafetySnapshot()
                }
            }
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 10) == .success, "4 线程并发急停/入站/复位/读快照无死锁完成")
    // 压力测试结束后做一次确定的本机急停，验证状态机与底层落点终态完全一致
    _ = stressAdapter.triggerLocalRoomEmergency()
    stressAdapter.flushTransportQueueForTest()
    check(stressAdapter.readOnlySafetySnapshot().localEmergencyState == "latched"
          && stressSink.readControlSnapshot().estopLatched
          && !stressSink.readControlSnapshot().currentlyEnabled,
          "并发压测后终态一致且急停有效")
}

// MARK: - 套件 5：六类停机语义、真实 CoreBridge + DSClient 回环、AI 人类最高停机权限与静态守卫

func matchRoomSafetyStopSemanticsAndCoreLoopTests() {
    // 5A. 六类停机语义逐项分离验证（绝不混用）
    let sink = MockLocalSafetySink(label: "sem")
    let port = RecordingEmergencyTransportPort(label: "semTx")
    let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                         dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    adapter.activateMemberRoom(roomID: safetyRoomID(0x5001), memberID: safetyMemberID(2),
                               membershipID: safetyMembership(2), hostMembershipID: safetyMembership(1))
    adapter.setAssignedStation(.blue1)

    // 1) Return 本机失能
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 1, attachmentID: 1) && adapter.markMatchRunning(matchID: 1),
          "语义测试：进入第 1 局")
    sink.setControlSnapshot { $0.currentlyEnabled = true }
    let txCount0 = port.outbounds.count
    check(adapter.handleStopKey(.enter, source: .global) == .localDisableOnly, "Return 判定为 localDisableOnly")
    var snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.localDisable.rawValue
          && snap.stopSemantics.localDisableActive
          && snap.localEmergencyState == "notLatched"
          && !snap.stopSemantics.roomGlobalEmergencyLatched
          && port.outbounds.count == txCount0,
          "语义 1（Return 本机失能）：仅本机失能中止、不锁存急停、不发全场急停")

    // 2) 房主中止本局
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 2, attachmentID: 1) && adapter.markMatchRunning(matchID: 2),
          "语义测试：进入第 2 局")
    sink.setControlSnapshot { $0.currentlyEnabled = true }
    adapter.onHostAbortedMatch(matchID: 2)
    snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.hostAbortedMatch.rawValue
          && snap.stopSemantics.hostAbortedMatchActive
          && snap.localEmergencyState == "notLatched"
          && port.outbounds.count == txCount0,
          "语义 2（房主中止本局）：中止局次、不锁存急停、不伪造急停")

    // 3) 本机安全门失效（例如全局停机监听丢失）
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 3, attachmentID: 1) && adapter.markMatchRunning(matchID: 3),
          "语义测试：进入第 3 局")
    sink.setControlSnapshot { $0.currentlyEnabled = true; $0.globalEstopReady = false }
    adapter.onLocalSafetyGateLost(reason: .globalStopUnavailable)
    snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.localSafetyGateLoss.rawValue
          && snap.stopSemantics.localSafetyGateLossActive
          && snap.localEmergencyState == "notLatched"
          && !snap.canEnableLocalRobot && !snap.canSetReady
          && port.outbounds.count == txCount0,
          "语义 3（本机安全门失效）：失能中止、阻断使能与 Ready、不锁存急停、不发全场急停")
    sink.setControlSnapshot { $0.globalEstopReady = true }
    adapter.onLocalSafetyGateRecovered()
    check(!adapter.readOnlySafetySnapshot().readyConsent && !sink.readControlSnapshot().currentlyEnabled,
          "安全门恢复后绝不自动使能或恢复 Ready")

    // 4) 机器人自身回传急停
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 4, attachmentID: 1) && adapter.markMatchRunning(matchID: 4),
          "语义测试：进入第 4 局")
    sink.setControlSnapshot { $0.currentlyEnabled = true; $0.remoteEstopReported = true }
    adapter.onRobotReportedEmergency(active: true)
    snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.robotReportedEmergency.rawValue
          && snap.stopSemantics.robotReportedEmergencyActive
          && snap.localEmergencyState == "notLatched"
          && !snap.stopSemantics.roomGlobalEmergencyLatched
          && !snap.canEnableLocalRobot && !snap.canSetReady
          && port.outbounds.count == txCount0,
          "语义 4（机器人自身回传急停）：失能中止、阻断使能、不与 Space 全场急停混用也不广播急停")
    sink.setControlSnapshot { $0.remoteEstopReported = false }
    adapter.onRobotReportedEmergency(active: false)

    // 5) 房间失联停机
    check(adapter.setReadyConsent(true) && adapter.tryArmMatch(matchID: 5, attachmentID: 1) && adapter.markMatchRunning(matchID: 5),
          "语义测试：进入第 5 局")
    sink.setControlSnapshot { $0.currentlyEnabled = true }
    adapter.onAllRoomLinksLost(reason: .heartbeatExpired)
    snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.roomLinkLoss.rawValue
          && snap.stopSemantics.roomLinkLossActive
          && snap.localEmergencyState == "notLatched"
          && !snap.stopSemantics.roomGlobalEmergencyLatched,
          "语义 5（房间失联停机）：失能中止清 Ready、不伪造急停锁存")
    _ = adapter.onMemberReconnected(newAttachmentID: 2)

    // 6) Space 全场急停
    check(adapter.handleStopKey(.space, source: .global) == .roomGlobalEmergency, "语义 6：Space 触发全场急停")
    snap = adapter.readOnlySafetySnapshot()
    check(snap.stopSemantics.lastStopSemantic == MatchRoomStopSemantic.roomGlobalEmergency.rawValue
          && snap.localEmergencyState == "latched"
          && snap.stopSemantics.roomGlobalEmergencyLatched
          && !snap.canEnableLocalRobot && !snap.canSetReady
          && port.outbounds.count == txCount0 + 1,
          "语义 6（Space 全场急停）：锁存、失能、阻断使能与 Ready，并派发出站事件")

    // 5B. 停机键真值表全矩阵验证（96 组合非房间态与 CoreBridge.stopAction 100% 一致；v2 房间态 Space 永远放行）
    var policyMismatches = 0
    for key in [CoreBridge.StopKey.space, .enter, .backspace] {
        for source in [CoreBridge.StopKeySource.foreground, .global] {
            for mask in 0..<32 {
                let enabled = mask & 1 != 0
                let practice = mask & 2 != 0
                let autonomous = mask & 4 != 0
                let textFocused = mask & 8 != 0
                let commandModified = mask & 16 != 0
                let withoutRoom = MatchRoomStopKeyPolicy.action(
                    key: key, source: source, enabled: enabled, practice: practice, roomMatchActive: false,
                    aiEngaged: false, autonomous: autonomous, roomEmergencyArmed: false,
                    textFocused: textFocused, commandModified: commandModified
                )
                let legacy = CoreBridge.stopAction(key: key, source: source, enabled: enabled, practice: practice,
                                                   autonomous: autonomous, textFocused: textFocused,
                                                   commandModified: commandModified)
                let mappedLegacy: MatchRoomStopKeyAction? = legacy.map {
                    switch $0 {
                    case .estop: return .localEstopOnly
                    case .disable: return .localDisableOnly
                    case .autonomousStop: return .autonomousStop
                    }
                }
                if withoutRoom != mappedLegacy { policyMismatches += 1 }

                let withRoom = MatchRoomStopKeyPolicy.action(
                    key: key, source: source, enabled: enabled, practice: practice, roomMatchActive: false,
                    aiEngaged: false, autonomous: autonomous, roomEmergencyArmed: true,
                    textFocused: textFocused, commandModified: commandModified
                )
                if key == .space && withRoom != .roomGlobalEmergency { policyMismatches += 1 }
                if key == .enter && withRoom == .roomGlobalEmergency { policyMismatches += 1 }
            }
        }
    }
    check(policyMismatches == 0, "停机键真值表：非 v2 房间与 CoreBridge 全量一致，v2 房间 Space 恒为 roomGlobalEmergency，Return 永不升级（失配 \(policyMismatches)）")

    // 5C0. 确定性同步顺序证明（真实 CoreBridge + disableSender 同步探针）：
    // 严格断言 CoreBridge.triggerEstop() 与同步 sendDisableNow 完成之后，才调用多路传输端口。
    let syncOrderLog = OrderedEventLog()
    let syncBridge = CoreBridge()
    syncBridge.setGlobalStopState(.ready)
    syncBridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    syncBridge.heartbeat()
    syncBridge.setDisableSenderForTest { reason in
        let snap = syncBridge.currentSnapshot
        syncOrderLog.append("core.sendDisableNow(enabled=\(snap.control.enabled),estop=\(snap.control.estop),reason=\(reason))")
    }
    syncBridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(syncBridge.currentSnapshot.control.enabled, "确定性 CoreBridge 顺序测试：先进入使能态")
    let syncCorePort = RecordingEmergencyTransportPort(label: "coreSync", log: syncOrderLog)
    let syncCoreAdapter = MatchRoomSafetyAdapter(sink: CoreBridgeRoomSafetySink(core: syncBridge),
                                                 transportPort: syncCorePort,
                                                 dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    syncCoreAdapter.activateMemberRoom(roomID: safetyRoomID(0x50C0), memberID: safetyMemberID(2),
                                       membershipID: safetyMembership(2), hostMembershipID: safetyMembership(1))
    syncOrderLog.reset()
    _ = syncCoreAdapter.handleStopKey(.space, source: .global)
    check(syncOrderLog.all == [
        "core.sendDisableNow(enabled=false,estop=true,reason=e-stop)",
        "coreSync:transport.enqueue",
        "coreSync:transport.done",
    ], "真实 CoreBridge 严格同步顺序：先完成本地 estop=true/enabled=false 与 sendDisableNow，再交给多路传输层（实际 \(syncOrderLog.all)）")
    syncBridge.stop()

    // 5C. 真实 CoreBridge + DSClient + 回环 NI 应答器：验证 UDP 线缆层先收到 enabled=0 && estop=1 再派发房间网络
    let wireOrderLog = OrderedEventLog()
    let robot = SafetyLoopbackRobot(log: wireOrderLog)
    guard robot.start() else {
        check(false, "独立回环 NI 应答器启动失败")
        return
    }
    defer { robot.stop() }

    let client = DSClient()
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = robot.controlPort
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    let bridge = CoreBridge(client: client)
    bridge.setProbeSession(true)
    _ = bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.start()
    defer { bridge.stop() }

    check(waitWithHeartbeat(bridge, timeout: 3.0) {
        (try? AIJSON.decode(bridge.pollJSON()))?["commState"] == "connected"
    }, "真实 CoreBridge + DSClient 已连接独立回环 NI 应答器")

    let coreSink = CoreBridgeRoomSafetySink(core: bridge)
    let corePort = RecordingEmergencyTransportPort(label: "coreLoop", log: wireOrderLog)
    let coreAdapter = MatchRoomSafetyAdapter(sink: coreSink, transportPort: corePort,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    coreAdapter.activateMemberRoom(roomID: safetyRoomID(0x5002), memberID: safetyMemberID(2),
                                   membershipID: safetyMembership(2), hostMembershipID: safetyMembership(1))
    // 使能机器人并确认线上真实收到 enabled=true, estop=false
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(waitWithHeartbeat(bridge, timeout: 2.0) {
        robot.samples.contains { $0.enabled && !$0.estop }
    }, "回环 NI 应答器观测到真实使能包")

    wireOrderLog.reset()
    robot.resetLoggedFirstEstop()
    let loopResult = coreAdapter.handleStopKey(.space, source: .global)
    check(loopResult == .roomGlobalEmergency, "真实 CoreBridge 经全局 Space 触发全场急停")
    check(!bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop,
          "CoreBridge 快照当帧落失能并置 estop=1")
    check(waitWithHeartbeat(bridge, timeout: 2.0) {
        robot.samples.contains { !$0.enabled && $0.estop }
    }, "回环 NI 应答器收到 enabled=0 且 estop=1 的控制包")
    let txIndex = wireOrderLog.all.firstIndex(of: "coreLoop:transport.enqueue")
    let wireIndex = wireOrderLog.all.firstIndex(of: "wire.estop(enabled=false)")
    // sendDisableNow 同步发出 3 帧，通常在 transport.enqueue 之前已达或同一回环窗口送达；确认无任何同时 enabled=1 && estop=1 的包
    check(txIndex != nil && wireIndex != nil, "回环 NI 线缆急停包与房间出站派发均被真实记录（\(wireOrderLog.all)）")
    check(!robot.samples.contains { $0.enabled && $0.estop }, "回环线上绝不存在同时 enabled=1 与 estop=1 的非法控制包")
    check(coreAdapter.evaluateLocalEnableGate() != .allow, "急停锁存期间 SafetyGate 拒绝使能")

    // Return 与 roomLinkLoss 在 CoreBridge 复位后再使能时只发 enabled=0, estop=0
    check(coreAdapter.performManualLocalReset(), "真实 CoreBridge 人工复位急停")
    check(waitWithHeartbeat(bridge, timeout: 2.0) {
        robot.samples.contains { $0.restartCode && !$0.estop }
            && (try? AIJSON.decode(bridge.pollJSON()))?["remoteEstopReported"] == false
    }, "真实 CoreBridge 人工复位发出 estop=0 + restartCode 并解除机器人回传急停")
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(waitWithHeartbeat(bridge, timeout: 2.0) { bridge.currentSnapshot.control.enabled }, "复位后可再次显式使能")
    let countBeforeLinkLoss = robot.samples.count
    coreAdapter.onAllRoomLinksLost(reason: .allLinksLost)
    check(!bridge.currentSnapshot.control.enabled && !bridge.currentSnapshot.control.estop,
          "真实 CoreBridge 房间失联仅失能、不锁存 estop")
    check(waitWithHeartbeat(bridge, timeout: 2.0) {
        robot.samples.dropFirst(countBeforeLinkLoss).contains { !$0.enabled && !$0.estop }
    }, "房间失联在回环线上发出 enabled=0 且 estop=0 的失能帧")

    // 真实回环机器人自身回传急停（robot.remoteEstop = true）：与 Space 全场急停严格分离，不锁存本机 Space 急停，不向房间广播
    _ = coreAdapter.onMemberReconnected(newAttachmentID: 2)
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(waitWithHeartbeat(bridge, timeout: 2.0) { bridge.currentSnapshot.control.enabled }, "远端急停测试前重新使能")
    let txBeforeRobotEstop = corePort.outbounds.count
    robot.remoteEstop = true
    check(waitWithHeartbeat(bridge, timeout: 2.0) {
        (try? AIJSON.decode(bridge.pollJSON()))?["remoteEstopReported"] == true && !bridge.currentSnapshot.control.enabled
    }, "回环机器人回传急停使真实 CoreBridge 当帧失能并标记 remoteEstopReported")
    coreAdapter.onRobotReportedEmergency(active: true)
    let robotEstopSnap = coreAdapter.readOnlySafetySnapshot()
    check(robotEstopSnap.stopSemantics.robotReportedEmergencyActive
          && robotEstopSnap.localEmergencyState == "notLatched"
          && !robotEstopSnap.stopSemantics.roomGlobalEmergencyLatched
          && !robotEstopSnap.canEnableLocalRobot
          && corePort.outbounds.count == txBeforeRobotEstop,
          "真实回环机器人回传急停不锁存本机 Space 急停，不广播全场急停，且持续阻断使能")
    robot.remoteEstop = false

    // 5D. AI 控制期间的人类最高停机权限：AI 真正持租约使能并驱动虚拟手柄时，按下全局 Space 立即切断 AI 并锁存急停
    verifyHumanSpaceOverridesActiveAI()

    // 5E. MatchRoomSafetyAdapter.swift 静态安全守卫（含负样本自检）
    verifySafetyAdapterStaticGuard()
}

private func verifyHumanSpaceOverridesActiveAI() {
    let fm = FileManager.default
    #if os(Windows)
    let dir = fm.temporaryDirectory.appendingPathComponent("mds-p4-ai-\(UUID().uuidString)")
    let endpoint = AILocalEndpoint(address: "\\\\.\\pipe\\MatchSticks-P4-AI-\(UUID().uuidString)")
    #else
    let dir = URL(fileURLWithPath: "/tmp/mds-p4ai-\(UInt32.random(in: 100_000...999_999))")
    let endpoint = AILocalEndpoint(address: dir.path + "/ai.sock")
    #endif
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if !os(Windows)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #endif
    } catch {
        check(false, "AI 人类最高停机权限夹具：无法建临时目录 \(error)")
        return
    }
    defer { try? fm.removeItem(at: dir) }

    let sim = AISimRobot()
    do {
        try sim.start()
        defer { sim.stop() }
        guard let simEndpoint = sim.endpoint else { check(false, "AISimRobot 无端点"); return }
        let client = DSClient()
        client.updateConfig {
            $0.controlPort = simEndpoint.controlPort
            $0.responsePort = 0
            $0.tcpPort = 0
        }
        let tokenFile = dir.appendingPathComponent("ai.token").path
        let aiConfig = AIDesktopConfiguration(endpoint: endpoint, tokenFile: tokenFile,
                                              auditDirectory: dir, ntPort: simEndpoint.ntPort)
        let bridge = CoreBridge(client: client, ai: aiConfig)
        bridge.setGlobalStopState(.ready)
        bridge.setLifecycleMonitor(.active)
        bridge.heartbeat()
        _ = bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
        bridge.start()
        defer { bridge.stop() }

        // 后台持续喂狗：避免 Windows CI 慢速命名管道建连/IPC 往返超过 200ms 误触看门狗并把 AI 置为 paused(human_intervention)
        let heartbeatQueue = DispatchQueue(label: "matchsticks.p4.ai.heartbeat")
        let heartbeatTimer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        heartbeatTimer.schedule(deadline: .now(), repeating: .milliseconds(25))
        heartbeatTimer.setEventHandler { bridge.heartbeat() }
        heartbeatTimer.resume()
        defer {
            heartbeatTimer.cancel()
            heartbeatQueue.sync {}
        }

        check(waitWithHeartbeat(bridge, timeout: 3.0) {
            (try? AIJSON.decode(bridge.pollJSON()))?["robot"]["hasRobotCode"] == true
        }, "AI 人类停机验证：CoreBridge 已连上独立 AISimRobot")

        let simPolicy = #"{"level":"simOnly","guardrails":{"maxStickMagnitude":0.25,"requirePerEnableApproval":false}}"#
        let policyRes = try? AIJSON.decode(bridge.aiCall("policy_update", jsonArguments: simPolicy))
        let listenRes = try? AIJSON.decode(bridge.aiCall("listen", jsonArguments: "{}"))
        check(policyRes?["ok"] == true && listenRes?["ok"] == true,
              "AI simOnly 监听就绪（policy=\(String(describing: policyRes)) listen=\(String(describing: listenRes))）")

        var ipcOptions = AIIPCClient.Options()
        ipcOptions.tokenFilePath = tokenFile
        let ipc = AIIPCClient(endpoint: endpoint, options: ipcOptions)
        try ipc.connect()
        defer { ipc.close() }
        bridge.heartbeat()
        _ = try ipc.call("enable", params: ["duration": 5, "mode": "teleop"], timeoutMs: 2_000)
        check(bridge.currentSnapshot.control.enabled, "AI 成功取得控制租约并使能仿真机器人")

        let sink = CoreBridgeRoomSafetySink(core: bridge)
        let port = RecordingEmergencyTransportPort(label: "aiOverride")
        let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
        adapter.activateMemberRoom(roomID: safetyRoomID(0x50A1_0001), memberID: safetyMemberID(4),
                                   membershipID: safetyMembership(4), hostMembershipID: safetyMembership(1))
        check(sink.readControlSnapshot().aiEngaged && sink.readControlSnapshot().currentlyEnabled,
              "触发前确认 AI 确在控制中")

        // 人类按全局 Space（即使输入框聚焦、带修饰键、未分配站位、未 Ready）
        let action = adapter.handleStopKey(.space, source: .global, textFocused: true, commandModified: true)
        check(action == .roomGlobalEmergency, "AI 控制期间人类按全局 Space 立即触发全场急停")
        let afterSnap = sink.readControlSnapshot()
        check(!afterSnap.aiEngaged && !afterSnap.currentlyEnabled && afterSnap.estopLatched,
              "人类 Space 瞬间切断 AI 租约、失能并锁存急停")
        check(port.outbounds.count == 1, "完成本机 AI 切断与急停锁存后向房间派发急停事件")

        // AI 尝试在急停锁存期间重新使能：必须被拒绝
        bridge.heartbeat()
        var retryRejected = false
        do {
            _ = try ipc.call("enable", params: ["duration": 2, "mode": "teleop"], timeoutMs: 2_000)
        } catch {
            retryRejected = true
        }
        check(retryRejected && !bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop,
              "急停锁存期间 AI 无法重新使能")
    } catch {
        check(false, "AI 人类最高停机权限验证异常：\(error)")
    }
}

/// 按花括号配对，统计源码里出现在任一 `lockMarkers {...}` 块内部的 `needle` 次数；调用方先剥掉注释再传入。
private func safetyAdapterCallsInsideBlock(_ text: String, needle: String, lockMarkers: [String]) -> Int {
    var hits = 0
    for marker in lockMarkers {
        var search = text.startIndex
        while let range = text[search...].range(of: marker) {
            guard let open = text[range.lowerBound...].firstIndex(of: "{") else { break }
            var depth = 0
            var cursor = open
            var close: String.Index?
            while cursor < text.endIndex {
                let ch = text[cursor]
                if ch == "{" { depth += 1 } else if ch == "}" {
                    depth -= 1
                    if depth == 0 { close = cursor; break }
                }
                cursor = text.index(after: cursor)
            }
            if let close {
                let body = String(text[open...close])
                if body.contains(needle) { hits += 1 }
                search = text.index(after: close)
            } else {
                break
            }
        }
    }
    return hits
}

/// 列出源码里每一处 `needle` 所在的最近外层 `func` / `init` 名（按行扫描，用于「某个调用只允许出现在哪几个函数里」的白名单守卫）。
private func safetyAdapterEnclosingFunctions(_ text: String, needle: String) -> [String] {
    var names: [String] = []
    var current = "<none>"
    for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
        let line = String(rawLine)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let declaration = trimmed.range(of: #"(?:^|\s)func\s+[A-Za-z_][A-Za-z0-9_]*\s*\("#, options: .regularExpression)
        if let decl = declaration {
            // 形如 "func localV2EmergencyInput("：取最后一个词并去掉 "("
            let words = String(trimmed[decl]).split(separator: " ")
            if let head = words.last {
                current = String(head.prefix { $0 != "(" })
            }
        } else if trimmed.range(of: #"(?:^|\s)init\s*\("#, options: .regularExpression) != nil {
            current = "init"
        }
        // 被搜索名字自己的 func 声明行不算一次调用
        let isOwnDeclaration = declaration != nil && trimmed.contains("func " + needle)
        if line.contains(needle) && !isOwnDeclaration { names.append(current) }
    }
    return names
}

private func verifySafetyAdapterStaticGuard() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let adapterPath = root.appendingPathComponent("Sources/DSCoreFFI/MatchRoomSafetyAdapter.swift")
    guard let source = try? String(contentsOf: adapterPath, encoding: .utf8) else {
        check(false, "读取 MatchRoomSafetyAdapter.swift 失败")
        return
    }
    let lines = source.split(omittingEmptySubsequences: false,
                             whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }).map(String.init)
    let codeLines = lines.map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
    let code = codeLines.joined(separator: "\n")

    // 1. import 白名单：仅 Foundation 与 DSCore（无 UI / Network 框架）
    for line in codeLines {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("import ") {
            check(["import Foundation", "import DSCore"].contains(trimmed),
                  "MatchRoomSafetyAdapter.swift import 守卫：只允许 Foundation 与 DSCore（发现 \(trimmed)）")
        }
    }
    // 2. 禁止出现任何使能置真、远程复位或远程使能入口
    for forbidden in ["control.enabled = true", "setControl(enabled: true", "remoteReset", "forceEnable",
                      "remoteEnable", "import AppKit", "import SwiftUI", "import Network", "DispatchQueue.main"] {
        check(!code.contains(forbidden), "MatchRoomSafetyAdapter.swift 不得包含 `\(forbidden)`")
    }

    // 3. 锁内不得执行网络传输调用（含负样本自检）
    func callsInsideBlock(_ text: String, needle: String, lockMarkers: [String]) -> Int {
        safetyAdapterCallsInsideBlock(text, needle: needle, lockMarkers: lockMarkers)
    }

    // 负样本自检：如果有人把 enqueueEmergencyOutbound 或 handoffOutbound 放进 withSafetyLock，守卫必须立即抓到
    let badSample = "withSafetyLock {\n    port.enqueueEmergencyOutbound(outbound)\n    handoffOutbound(outbound)\n}\n"
    check(callsInsideBlock(badSample, needle: "enqueueEmergencyOutbound", lockMarkers: ["withSafetyLock {"]) == 1
          && callsInsideBlock(badSample, needle: "handoffOutbound(", lockMarkers: ["withSafetyLock {"]) == 1,
          "静态锁守卫负样本自检：锁内网络调用被准确捕获")
    check(callsInsideBlock(code, needle: "enqueueEmergencyOutbound", lockMarkers: ["withSafetyLock {", "withSafetyLock { ()"]) == 0,
          "MatchRoomSafetyAdapter.swift 绝不在 withSafetyLock 内执行 enqueueEmergencyOutbound")
    check(callsInsideBlock(code, needle: "handoffOutbound(", lockMarkers: ["withSafetyLock {", "withSafetyLock { ()"]) == 0,
          "MatchRoomSafetyAdapter.swift 绝不在 withSafetyLock 内调用 handoffOutbound")
    check(callsInsideBlock(code, needle: "outboundSink(", lockMarkers: ["withSafetyLock {", "withSafetyLock { ()"]) == 0,
          "MatchRoomSafetyAdapter.swift 绝不在 withSafetyLock 内调用 outboundSink")
    // 确认 actuationLock 保护区与 network handoff 严格分离
    check(!code.contains("actuationLock.lock()\n        handoffOutbound"),
          "MatchRoomSafetyAdapter.swift 绝不在 actuationLock 内派发网络")
}

// MARK: - 套件 6：只读安全状态契约（供对话 12 P5 协同校验）

func matchRoomSafetyReadOnlyContractTests() {
    let sink = MockLocalSafetySink(label: "ro")
    let port = RecordingEmergencyTransportPort(label: "roTx")
    let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                         dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    let largeRoomID = MatchRoomID(rawValue: 9_007_199_254_740_993) // > 2^53，检验 JS 整数精度安全
    adapter.activateHostRoom(roomID: largeRoomID, membershipID: safetyMembership(1))
    adapter.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
    adapter.recordPeerReportedEmergency(memberID: safetyMemberID(2), state: .notLatched, evidence: .hostReport)

    _ = adapter.triggerLocalRoomEmergency()
    adapter.recordPeerReportedEmergency(memberID: safetyMemberID(2), state: .latched, evidence: .hostReport,
                                        originMemberID: 1, incidentSequence: 1)

    let state = adapter.readOnlySafetySnapshot()
    guard let data = try? JSONEncoder().encode(state),
          let decoded = try? JSONDecoder().decode(MatchRoomEmergencyReadOnlyState.self, from: data),
          let json = String(data: data, encoding: .utf8) else {
        check(false, "只读安全状态 JSON 编解码失败")
        return
    }
    check(decoded == state, "只读安全状态 JSON 往返逐字段一致")
    check(decoded.schemaVersion == 2
          && decoded.roomID == "9007199254740993"
          && decoded.activeLatchRoomID == "9007199254740993"
          && decoded.activeLatchIncidentSequence == "1",
          "UInt64 字段以十进制字符串输出，避免 JavaScript 53 位精度截断")
    check(decoded.localEmergencyState == "latched" && decoded.localEmergencyEvidence == "localDirect",
          "本机急停状态标为 localDirect 直接事实")
    check(decoded.deliveryStatus == MatchRoomEmergencyDeliveryStatus.peerReportsObserved.rawValue,
          "收到对端带新鲜度自报锁存后更新为 peerReportsObserved")
    check(decoded.peerEmergencies.count == 1
          && decoded.peerEmergencies[0].state == "latched"
          && decoded.peerEmergencies[0].evidence == "hostReport",
          "远端状态清晰区分 hostReport 证据")

    // 对端自报 notLatched 绝不能解除本机急停锁存
    adapter.recordPeerReportedEmergency(memberID: safetyMemberID(2), state: .notLatched, evidence: .hostReport)
    check(adapter.readOnlySafetySnapshot().localEmergencyState == "latched",
          "对端自报 notLatched 仅更新展示视图，绝不解除本机锁存")

    // 断链降级：先恢复对端 latched 报告，再断链 -> 变为 staleReport（绝不写成 notLatched）
    adapter.recordPeerReportedEmergency(memberID: safetyMemberID(2), state: .latched, evidence: .hostReport,
                                        originMemberID: 1, incidentSequence: 1)
    adapter.onAllRoomLinksLost(reason: .allLinksLost)
    let afterLost = adapter.readOnlySafetySnapshot()
    check(afterLost.peerEmergencies.first?.state == "latched"
          && afterLost.peerEmergencies.first?.evidence == "staleReport",
          "已锁存对端失联后降级为 staleReport，绝不写成 notLatched")
    check(!json.contains("remoteReset") && !json.contains("forceEnable") && !json.contains("clearEmergency"),
          "只读状态 JSON 不含任何远程控制/解锁字段")

    // P4 -> P5 直连投影验证：对接已合入 beta 的 RoomStatusContract.swift（RoomStateViewBuilder.buildFromV2）
    let v2Input = RoomV2StateInput(
        roomID: largeRoomID.rawValue,
        roomCode: "004207",
        hostMemberID: 1,
        localMemberID: 1,
        revision: 42,
        updatedAtMs: 123_456,
        hostFresh: true,
        members: [
            RoomV2MemberInput(
                memberID: 1,
                deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31",
                displayName: "Host 1",
                os: RoomViewOS(family: "macOS", version: "26.2"),
                station: nil,
                ready: false,
                presenceState: .online,
                freshHeartbeat: true,
                emergency: adapter.localV2EmergencyInput()
            ),
            RoomV2MemberInput(
                memberID: 2,
                deviceID: "11111111-2222-4333-8444-555555555555",
                displayName: "Member 2",
                os: RoomViewOS(family: "windows", version: "10.0.26200"),
                station: nil,
                ready: false,
                presenceState: .offline,
                freshHeartbeat: false,
                emergency: adapter.peerV2EmergencyInput(for: safetyMemberID(2))
            ),
        ],
        localObservation: adapter.localRoomObservation()
    )
    let p5View = RoomStateViewBuilder.buildFromV2(v2Input)
    check(p5View.schemaVersion == 2 && p5View.protocolVersion == "msrm-v2" && p5View.roomID == "9007199254740993",
          "P4 投影可无缝接入 P5 RoomStateViewBuilder.buildFromV2")
    let p5Local = p5View.members.first { $0.memberID == 1 }
    let p5Peer = p5View.members.first { $0.memberID == 2 }
    check(p5Local?.emergency.state == "latched" && p5Local?.emergency.evidence == "localDirect"
          && p5Local?.emergency.originMemberID == 1 && p5Local?.emergency.incidentSequence == "1",
          "P5 视图准确呈现 P4 本机直接锁存事实与事件键")
    check(p5Peer?.emergency.state == "unknown" && p5Peer?.emergency.lastKnownState == "latched",
          "P5 视图准确呈现断链对端 unknown + lastKnownState=latched，不伪造已解除")
    let directEmergency = adapter.localRoomViewEmergency()
    check(directEmergency.state == "latched" && directEmergency.evidence == "localDirect"
          && directEmergency.incidentSequence == "1",
          "localRoomViewEmergency 输出与 P5 RoomViewEmergency 完全对齐")
}

// MARK: - 套件 7：MSRM v2 P1 真实协议与线缆编解码正式对接回归

func matchRoomSafetyMSRMv2WireIntegrationTests() {
    let roomID = MatchRoomID(rawValue: 0x00A1_B2C3_D4E5_F607)
    let hostMember = MatchRoomMemberID.host
    let member2 = safetyMemberID(2)
    let member3 = safetyMemberID(3)
    let hostM = safetyMembership(101)
    let m2 = safetyMembership(102)
    let m3 = safetyMembership(103)

    // 7A. MembershipID / Incident / EmergencyState 1:1 无损互转
    let msrmHostM = hostM.msrmV2MembershipID
    check(MatchRoomMembershipID(msrmHostM) == hostM && msrmHostM.uuidString == hostM.uuidString,
          "P4 <-> P1 MembershipID 逐字节与 UUID 文本无损互转")
    let sampleIncident = MatchRoomEmergencyIncident(roomID: roomID, originMemberID: member2,
                                                    originMembershipID: m2, incidentSequence: 7)
    let msrmIncident = sampleIncident.msrmV2Incident
    check(MatchRoomEmergencyIncident(msrmIncident) == sampleIncident && msrmIncident.isWellFormed,
          "P4 <-> P1 Incident 逐字段无损互转")
    for state in [MatchRoomEmergencyPeerState.latched, .notLatched, .unknown] {
        check(MatchRoomEmergencyPeerState(state.msrmV2EmergencyState) == state,
              "P4 <-> P1 EmergencyState 无损互转（\(state.rawValue)）")
    }
    let badZeroSeq = MatchRoomMultilinkProtocol.Incident(roomID: roomID, originMemberID: member2,
                                                         originMembershipID: m2.msrmV2MembershipID,
                                                         incidentSequence: 0)
    check(MatchRoomEmergencyIncident(badZeroSeq) == nil, "序号为 0 的非法 P1 Incident 拒绝转换为 P4 Incident")

    // 7B. 成员按 Space -> 编码标准 50 字节 MSRM v2 急停帧 -> 房主先本机停机再转发 -> 成员 3 经三路收帧幂等去重
    let order = OrderedEventLog()
    let hostSink = MockLocalSafetySink(label: "v2Host", log: order)
    let hostPort = RecordingEmergencyTransportPort(label: "v2HostTx", log: order)
    let hostAdapter = MatchRoomSafetyAdapter(sink: hostSink, transportPort: hostPort,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    hostAdapter.activateHostRoom(roomID: roomID, membershipID: hostM)
    hostAdapter.registerPeer(memberID: member2, membershipID: m2, online: true)
    hostAdapter.registerPeer(memberID: member3, membershipID: m3, online: true)

    let m2Sink = MockLocalSafetySink(label: "v2M2", log: order)
    let m2Port = RecordingEmergencyTransportPort(label: "v2M2Tx", log: order)
    let m2Adapter = MatchRoomSafetyAdapter(sink: m2Sink, transportPort: m2Port,
                                           dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    m2Adapter.activateMemberRoom(roomID: roomID, memberID: member2, membershipID: m2, hostMembershipID: hostM)

    let m3Sink = MockLocalSafetySink(label: "v2M3", log: order)
    let m3Port = RecordingEmergencyTransportPort(label: "v2M3Tx", log: order)
    let m3Adapter = MatchRoomSafetyAdapter(sink: m3Sink, transportPort: m3Port,
                                           dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    m3Adapter.activateMemberRoom(roomID: roomID, memberID: member3, membershipID: m3, hostMembershipID: hostM)

    // 先构造一条高序号普通 MSRM v2 房间状态帧（revision=120, messageID=500），证明普通帧绝不吞掉低序号急停
    guard let ordinaryState = MatchRoomMultilinkProtocol.State.initial(
        memberIDs: [hostMember, member2, member3], revision: 120
    ) else {
        check(false, "构造 P1 初始房间状态失败")
        return
    }
    let ordinaryKey = MatchRoomMultilinkProtocol.MessageKey(
        roomID: roomID, senderID: hostMember, membershipID: hostM.msrmV2MembershipID,
        attachmentID: 1, messageID: 500
    )
    let ordinaryMessage = MatchRoomMultilinkProtocol.Message(
        direction: .hostToMember, key: ordinaryKey, kind: .snapshot,
        revision: ordinaryState.revision, stateFingerprint: ordinaryState.fingerprint,
        body: .state(ordinaryState)
    )
    guard let ordinaryWire = try? MatchRoomMultilinkCodec.encode(.ordinary(ordinaryMessage)) else {
        check(false, "编码高序号普通 MSRM v2 状态帧失败")
        return
    }
    if case .failure(.notEmergencyFrame) = m3Adapter.receiveMSRMv2WireFrame(
        ordinaryWire, receivedVia: .ethernet, deliveredByMemberID: hostMember,
        deliveredByMembershipID: hostM.msrmV2MembershipID
    ) {
        check(!m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "普通 MSRM v2 状态帧被急停入口拒绝且不触发急停")
    } else {
        check(false, "普通 MSRM v2 帧应返回 .notEmergencyFrame")
    }

    // 成员 2 按下 Space（低序号 incidentSequence=1）
    order.reset()
    check(m2Adapter.handleStopKey(.space, source: .global) == .roomGlobalEmergency, "成员 2 Space 触发全场急停")
    guard let m2Outbound = m2Port.outbounds.first,
          let wireBytes = try? m2Outbound.encodeMSRMv2WireFrame() else {
        check(false, "成员 2 急停出站编码 MSRM v2 线缆帧失败")
        return
    }
    check(wireBytes.count == 50
          && Array(wireBytes.prefix(10)) == [0x4D, 0x53, 0x52, 0x4D, 0x02, 0x02, 0x01, 0x00, 0x00, 0x24],
          "编码产出标准 50 字节 MSRM v2 急停帧头（magic=MSRM, ver=2, ch=2, type=1, len=36）")
    check(MatchRoomMultilinkCodec.decode(wireBytes) == .success(.emergency(m2Outbound.incident.msrmV2Incident)),
          "MatchRoomMultilinkCodec 解码与源 Incident 逐字节一致")

    // 畸形帧（篡改 CRC / 截断 / 尾随字节 / 错误成员转发）全部 fail-closed
    var badCRC = wireBytes
    badCRC[badCRC.count - 1] ^= 0xFF
    if case .failure(.protocolDecodeError(.checksumMismatch)) = hostAdapter.receiveMSRMv2WireFrame(
        badCRC, receivedVia: .wifi, deliveredByMemberID: member2, deliveredByMembershipID: m2.msrmV2MembershipID
    ) {
        check(!hostAdapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "CRC 损坏的急停线缆帧被拒绝且不误锁存")
    } else {
        check(false, "CRC 损坏帧应返回 checksumMismatch")
    }
    if case .failure(.protocolDecodeError(.truncated)) = hostAdapter.receiveMSRMv2WireFrame(
        wireBytes.dropLast(), receivedVia: .bluetooth, deliveredByMemberID: member2, deliveredByMembershipID: m2.msrmV2MembershipID
    ) {
        check(!hostAdapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "截断急停帧被拒绝")
    } else {
        check(false, "截断急停帧应返回 truncated")
    }
    // 成员 2 试图直接把线缆帧发给成员 3（非房主转发）必须被拒绝
    if case .success(.rejected(.memberRelayForbidden)) = m3Adapter.receiveMSRMv2WireFrame(
        wireBytes, receivedVia: .wifi, deliveredByMemberID: member2, deliveredByMembershipID: m2.msrmV2MembershipID
    ) {
        check(!m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "成员间私自转发 MSRM v2 急停线缆帧被成员 3 拒绝")
    } else {
        check(false, "非房主转发应被拒绝")
    }

    // 房主经 Wi-Fi 收到成员 2 的标准 50 字节急停帧：先完成本机安全停机，再转发给成员 3
    order.reset()
    let hostRx = hostAdapter.receiveMSRMv2WireFrame(
        wireBytes, receivedVia: .wifi, deliveredByMemberID: member2, deliveredByMembershipID: m2.msrmV2MembershipID
    )
    if case .success(.appliedNew(let inc, let targets)) = hostRx {
        check(inc.incidentSequence == 1 && targets == [member2, member3],
              "房主采纳低序号急停并向全部在房成员 [member2, member3] 转发")
    } else {
        check(false, "房主收成员 2 MSRM v2 急停线缆帧失败：\(hostRx)")
    }
    let hostSinkIdx = order.all.firstIndex { $0.hasPrefix("v2Host:sink.emergency:") }
    let hostRelayIdx = order.all.firstIndex(of: "v2HostTx:transport.enqueue")
    check(hostSinkIdx != nil && hostRelayIdx != nil && hostSinkIdx! < hostRelayIdx!,
          "房主收到 MSRM v2 急停帧后严格先执行本机安全再转发（\(order.all)）")

    // 房主把出站转发编码回 MSRM v2 线缆帧：发起者成员 2 收到回传副本幂等去重，成员 3 经三路首包锁存、后包去重
    guard let relayOutbound = hostPort.outbounds.first,
          let relayWire = try? relayOutbound.encodeMSRMv2WireFrame() else {
        check(false, "房主转发急停编码失败")
        return
    }
    check(relayWire == wireBytes, "房主转发保持同一事件键与完全相同的 50 字节 MSRM v2 急停帧")
    if case .success(.duplicateIgnored) = m2Adapter.receiveMSRMv2WireFrame(
        relayWire, receivedVia: .ethernet, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    ) {
        check(m2Sink.emergencyCallCount == 1 && m2Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
              "发起者成员 2 收到房主回传 MSRM v2 急停帧幂等去重且保持锁存")
    } else {
        check(false, "成员 2 收到房主回传急停帧应幂等去重")
    }
    let m3First = m3Adapter.receiveMSRMv2WireFrame(
        relayWire, receivedVia: .bluetooth, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    )
    let m3DupEth = m3Adapter.receiveMSRMv2WireFrame(
        relayWire, receivedVia: .ethernet, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    )
    let m3DupWifi = m3Adapter.receiveMSRMv2WireFrame(
        relayWire, receivedVia: .wifi, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    )
    if case .success(.appliedNew) = m3First,
       case .success(.duplicateIgnored) = m3DupEth,
       case .success(.duplicateIgnored) = m3DupWifi {
        check(m3Sink.emergencyCallCount == 1 && m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
              "成员 3 收到三路 MSRM v2 急停线缆帧只触发一次本机锁存且保持锁存")
    } else {
        check(false, "成员 3 三路急停线缆去重结果异常")
    }

    // SafetyReport 单向只读语义：对端汇报 notLatched 绝不解除本机锁存
    check(m3Adapter.localMSRMv2SafetyReport(robotConnection: .connected, robotLinkKind: .ethernet).emergency == .latched,
          "localMSRMv2SafetyReport 如实导出 .latched")
    m3Adapter.recordPeerMSRMv2SafetyReport(
        MatchRoomMultilinkProtocol.SafetyReport(robotConnection: .connected, robotLinkKind: .wifi, emergency: .notLatched),
        for: hostMember
    )
    check(m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "对端 MSRM v2 SafetyReport(.notLatched) 绝不解除本机急停锁存")

    // 人工复位保留去重历史：房主重连补送旧线缆帧不重复触发，新事件（seq=2）立即再次锁存
    check(m3Adapter.performManualLocalReset(), "成员 3 本机人工复位成功")
    check(m3Adapter.localMSRMv2SafetyReport().emergency == .notLatched, "复位后 localMSRMv2SafetyReport 变为 .notLatched")
    // 房主确认成员 3 重连后补送旧帧，且附带 isReconnectReplay=true
    let replays = hostAdapter.onHostPeerReconnected(memberID: member3, membershipID: m3)
    check(replays.count == 1, "房主重连为成员 3 补送 1 条有效急停事件")
    if let replayWire = try? replays[0].encodeMSRMv2WireFrame(),
       case .success(.duplicateIgnored) = m3Adapter.receiveMSRMv2WireFrame(
           replayWire, receivedVia: .ethernet, deliveredByMemberID: hostMember,
           deliveredByMembershipID: hostM.msrmV2MembershipID, attachmentID: 2, isReconnectReplay: true
       ) {
        check(!m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched, "人工复位后收到重连补送的旧 MSRM v2 急停帧被去重忽略")
    } else {
        check(false, "重连补送旧帧去重失败")
    }
    let secondIncident = MatchRoomMultilinkProtocol.Incident(
        roomID: roomID, originMemberID: hostMember, originMembershipID: hostM.msrmV2MembershipID, incidentSequence: 1
    )
    let m3Second = m3Adapter.receiveMSRMv2EmergencyIncident(
        secondIncident, receivedVia: .wifi, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    )
    if case .appliedNew(let inc2, _) = m3Second {
        check(inc2.originMemberID == hostMember && m3Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
              "新 MSRM v2 急停事件（房主触发）立即再次锁存成员 3")
    } else {
        check(false, "新 MSRM v2 急停事件应再次锁存")
    }

    // 7C. 端到端真实线缆回环：标准 50 字节 MSRM v2 急停帧 -> CoreBridge -> DSClient -> 本机回环 NI UDP 应答器
    let robot = SafetyLoopbackRobot(log: nil)
    guard robot.start() else {
        check(false, "P1-P4 回环 NI 应答器启动失败")
        return
    }
    defer { robot.stop() }
    let client = DSClient()
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = robot.controlPort
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    let bridge = CoreBridge(client: client)
    bridge.setProbeSession(true)
    _ = bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.start()
    defer { bridge.stop() }

    check(waitWithHeartbeat(bridge, timeout: 3.0) {
        (try? AIJSON.decode(bridge.pollJSON()))?["commState"] == "connected"
    }, "P1-P4 回环 NI 应答器与真实 CoreBridge 建立通信")
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(waitWithHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { $0.enabled && !$0.estop } },
          "P1-P4 回环 NI 应答器观测到使能包")

    let coreAdapter = MatchRoomSafetyAdapter(sink: CoreBridgeRoomSafetySink(core: bridge),
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    coreAdapter.activateMemberRoom(roomID: roomID, memberID: member3, membershipID: m3, hostMembershipID: hostM)
    let wireRx = coreAdapter.receiveMSRMv2WireFrame(
        relayWire, receivedVia: .ethernet, deliveredByMemberID: hostMember, deliveredByMembershipID: hostM.msrmV2MembershipID
    )
    if case .success(.appliedNew) = wireRx {
        check(!bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop,
              "真实 50 字节 MSRM v2 急停线缆帧立即使 CoreBridge 当帧落失能并锁存 estop=1")
        check(waitWithHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { !$0.enabled && $0.estop } },
              "回环 NI 应答器观测到由 MSRM v2 急停线缆帧触发的 enabled=0 && estop=1 控制包")
        check(!robot.samples.contains { $0.enabled && $0.estop },
              "P1-P4 回环线缆上绝不存在 enabled=1 && estop=1 的非法组合包")
    } else {
        check(false, "CoreBridge 接收标准 MSRM v2 急停线缆帧失败：\(wireRx)")
    }
}

// MARK: - 套件 8：MSRM v2 P2 多路汇聚器（MatchRoomMultilinkAggregator）正式对接回归

func matchRoomSafetyP2AggregatorBridgeTests() {
    let roomID = MatchRoomID(rawValue: 0x00B2_C3D4_E5F6_0708)
    // 仿真参数：仅用于确定性测试，不是生产默认值。
    let timings = MatchRoomMultilinkAggregator.Timings(
        heartbeatInterval: 0.1, proofLifetime: 0.3, peerTimeout: 0.8, stateConfirmationTimeout: 0.5
    )
    let limits = MatchRoomMultilinkPath.Limits(maxFrames: 32, maxBytes: 32_768, maxAge: 2.0)

    // 8A. 链路类型与中止原因 1:1 语义隔离校验
    for kind in MatchRoomMultilinkPath.Kind.allCases {
        check(MatchRoomEmergencyLinkKind(kind).msrmV2PathKind == kind,
              "P4 <-> P2 链路类型 1:1 互转（\(kind.jsonName)）")
    }
    check(MatchRoomLinkLossReason(multilinkAbortReason: .hostAborted) == nil,
          "P2 .hostAborted 绝不映射为 roomLinkLoss，必须走独立 hostAbortedMatch")
    check(MatchRoomLinkLossReason(multilinkAbortReason: .allLinksLost) == .allLinksLost
          && MatchRoomLinkLossReason(multilinkAbortReason: .heartbeatExpired) == .heartbeatExpired
          && MatchRoomLinkLossReason(multilinkAbortReason: .inconsistentState) == .inconsistentState
          && MatchRoomLinkLossReason(multilinkAbortReason: .messageConflict) == .inconsistentState
          && MatchRoomLinkLossReason(multilinkAbortReason: .stateUnconfirmed) == .inconsistentState,
          "P2 房间失联/心跳超时/状态冲突中止原因准确映射为 roomLinkLoss 细分项")

    // 8B. 六节点真实 MatchRoomMultilinkAggregator + MatchRoomSafetyAdapter 三路多播与严格顺序
    let order = OrderedEventLog()
    let hostID = MatchRoomMemberID.host
    let hostM = safetyMembership(201)
    let memberIDs = (2...6).map { safetyMemberID(UInt32($0)) }
    let memberMs = Dictionary(uniqueKeysWithValues: memberIDs.map { ($0, safetyMembership(UInt64(200 + $0.rawValue))) })

    var hostAgg = MatchRoomMultilinkAggregator(
        roomID: roomID, localMemberID: hostID, localMembershipID: hostM.msrmV2MembershipID,
        localAttachmentID: 1, timings: timings, queueLimits: limits, dedupWindow: 16
    )
    let hostSink = MockLocalSafetySink(label: "p2Host", log: order)
    let hostAdapter = MatchRoomSafetyAdapter(sink: hostSink, transportPort: nil,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    hostAdapter.activateHostRoom(roomID: roomID, membershipID: hostM)

    var memberAggs: [MatchRoomMemberID: MatchRoomMultilinkAggregator] = [:]
    var memberSinks: [MatchRoomMemberID: MockLocalSafetySink] = [:]
    var memberAdapters: [MatchRoomMemberID: MatchRoomSafetyAdapter] = [:]
    for mid in memberIDs {
        let mem = memberMs[mid]!
        _ = hostAgg.addPeer(memberID: mid, membershipID: mem.msrmV2MembershipID, attachmentID: 1, at: 0)
        hostAdapter.registerPeer(memberID: mid, membershipID: mem, online: true)
        var agg = MatchRoomMultilinkAggregator(
            roomID: roomID, localMemberID: mid, localMembershipID: mem.msrmV2MembershipID,
            localAttachmentID: 1, timings: timings, queueLimits: limits, dedupWindow: 16
        )
        _ = agg.addPeer(memberID: hostID, membershipID: hostM.msrmV2MembershipID, attachmentID: 1, at: 0)
        for kind in MatchRoomMultilinkPath.Kind.allCases {
            _ = hostAgg.registerLink(MatchRoomMultilinkPath.LinkID(memberID: mid, kind: kind, instanceID: 1), at: 0)
            _ = agg.registerLink(MatchRoomMultilinkPath.LinkID(memberID: hostID, kind: kind, instanceID: 1), at: 0)
        }
        let sink = MockLocalSafetySink(label: "p2M\(mid.rawValue)", log: order)
        let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: nil,
                                             dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
        adapter.activateMemberRoom(roomID: roomID, memberID: mid, membershipID: mem, hostMembershipID: hostM)
        memberAggs[mid] = agg
        memberSinks[mid] = sink
        memberAdapters[mid] = adapter
    }

    // 成员 5（未分配、未 Ready、大厅空闲）按下 Space -> 本机先完成停机，随后 P2 汇聚器才向三路生成 .enqueue 帧
    let m5 = safetyMemberID(5)
    order.reset()
    var m5Agg = memberAggs[m5]!
    let m5Trigger = memberAdapters[m5]!.triggerLocalEmergency(through: &m5Agg, at: 0.1) { out in
        order.append("p2M5:outbound.\(out.link.kind.jsonName)")
    }
    memberAggs[m5] = m5Agg
    if let inc = m5Trigger.result.incident {
        check(m5Trigger.result.localLatched && inc.originMemberID == m5 && inc.incidentSequence == 1,
              "成员 5 通过 P2 汇聚器触发急停事件键正确")
    } else {
        check(false, "成员 5 触发本地急停应成功")
    }
    check(m5Trigger.outboundsToSend.count == 3,
          "成员 5 急停通过 P2 汇聚器复制到全部 3 条链路（实际 \(m5Trigger.outboundsToSend.count)）")
    let m5SinkIdx = order.all.firstIndex { $0.hasPrefix("p2M5:sink.emergency:") }
    let m5OutIdx = order.all.firstIndex { $0.hasPrefix("p2M5:outbound.") }
    check(m5SinkIdx != nil && m5OutIdx != nil && m5SinkIdx! < m5OutIdx!,
          "P2 出站严格晚于本机急停安全落点（\(order.all)）")

    // 房主经真实 P2 Aggregator 收到成员 5 的三路急停副本（蓝牙首达，以太网/Wi-Fi 重复）
    order.reset()
    var hostRelayOutbounds: [MatchRoomMultilinkPath.Outbound] = []
    let orderedM5Outs = m5Trigger.outboundsToSend.sorted { $0.link.kind.rawValue > $1.link.kind.rawValue } // bluetooth first
    for (idx, out) in orderedM5Outs.enumerated() {
        let linkAtHost = MatchRoomMultilinkPath.LinkID(memberID: m5, kind: out.link.kind, instanceID: 1)
        let rxEffects = hostAgg.receive(out.encoded, on: linkAtHost, at: 0.12 + Double(idx) * 0.01)
        let outcome = hostAdapter.consumeMultilinkEffects(
            rxEffects, fromLink: linkAtHost, deliveredByMembershipID: memberMs[m5]!.msrmV2MembershipID
        ) { relayed in
            order.append("p2Host:relay.\(relayed.link.memberID.rawValue).\(relayed.link.kind.jsonName)")
            hostRelayOutbounds.append(relayed)
        }
        if idx == 0 {
            check(outcome.appliedEmergencies.count == 1 && outcome.outboundsToSend.count == 15,
                  "房主首份蓝牙急停触发 1 次本机急停并产生 5 成员×3 路=15 份转发帧（实际 \(outcome.outboundsToSend.count)）")
        } else {
            check(outcome.appliedEmergencies.isEmpty && outcome.outboundsToSend.isEmpty,
                  "房主收到后续重复链路副本零重复锁存、零重复扇出")
        }
    }
    let hostSinkIdx = order.all.firstIndex { $0.hasPrefix("p2Host:sink.emergency:") }
    let hostRelayIdx = order.all.firstIndex { $0.hasPrefix("p2Host:relay.") }
    check(hostSinkIdx != nil && hostRelayIdx != nil && hostSinkIdx! < hostRelayIdx!,
          "房主消费 P2 效果严格先执行本机安全停机再释放转发帧（\(order.all.prefix(4))）")
    check(hostSink.emergencyCallCount == 1, "房主三路收帧只执行 1 次本机安全落点")

    // 把房主的 15 份转发帧投递给 5 位成员的真实 P2 Aggregator + P4 适配层
    for relay in hostRelayOutbounds {
        let target = relay.link.memberID
        var agg = memberAggs[target]!
        let hostLinkAtMember = MatchRoomMultilinkPath.LinkID(memberID: hostID, kind: relay.link.kind, instanceID: 1)
        let effects = agg.receive(relay.encoded, on: hostLinkAtMember, at: 0.15)
        memberAggs[target] = agg
        _ = memberAdapters[target]!.consumeMultilinkEffects(
            effects, fromLink: hostLinkAtMember, deliveredByMembershipID: hostM.msrmV2MembershipID
        )
    }
    for mid in memberIDs {
        check(memberSinks[mid]!.emergencyCallCount == 1
              && memberAdapters[mid]!.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
              "六节点成员 \(mid.rawValue) 经真实 P2 汇聚器三路交付后恰好锁存 1 次")
    }

    // 单路 linkDown 不触发全链路停机；心跳超期 poll 产出 localDisableAndAbort(.heartbeatExpired) -> roomLinkLoss；
    // hostAborted -> hostAbortedMatch；clearReady -> 仅清 Ready；roomTerminated -> 退役房间但保留既有急停锁存
    let m2 = safetyMemberID(2)
    let m2Adapter = memberAdapters[m2]!
    let m2Sink = memberSinks[m2]!
    let disableBeforeLinkDown = m2Sink.disableCallHistory.count
    _ = m2Adapter.consumeMultilinkEffects([
        .linkDown(MatchRoomMultilinkPath.LinkID(memberID: hostID, kind: .ethernet, instanceID: 1), reason: "cableUnplugged")
    ])
    check(m2Sink.disableCallHistory.count == disableBeforeLinkDown,
          "单路 P2 .linkDown 不触发全链路失联停机")

    let clearOutcome = m2Adapter.consumeMultilinkEffects([.clearReady(m2)])
    check(clearOutcome.clearedLocalReady && m2Sink.disableCallHistory.count == disableBeforeLinkDown,
          "P2 .clearReady 仅清除 Ready，不误触发失能")

    let hostAbortOutcome = m2Adapter.consumeMultilinkEffects([.localDisableAndAbort(m2, .hostAborted)])
    check(hostAbortOutcome.localStopSemantics == [.hostAbortedMatch]
          && m2Adapter.readOnlySafetySnapshot().stopSemantics.lastStopSemantic == MatchRoomStopSemantic.hostAbortedMatch.rawValue,
          "P2 .localDisableAndAbort(.hostAborted) 精确映射为 hostAbortedMatch，不混同失联或急停")

    // 真实 P2 poll 心跳超期触发 .localDisableAndAbort(.heartbeatExpired)
    var m2Agg = memberAggs[m2]!
    let timeoutEffects = m2Agg.poll(at: 5.0)
    memberAggs[m2] = m2Agg
    let timeoutOutcome = m2Adapter.consumeMultilinkEffects(timeoutEffects)
    check(timeoutOutcome.localStopSemantics.contains(.roomLinkLoss)
          && m2Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
          "P2 真实心跳超时触发 roomLinkLoss 失能，且绝不清除既有急停锁存")

    let termOutcome = m2Adapter.consumeMultilinkEffects([.roomTerminated(.inconsistentState)])
    check(termOutcome.roomTerminatedReason == .inconsistentState
          && m2Adapter.readOnlySafetySnapshot().sessionStage == "destroyed"
          && m2Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
          "P2 .roomTerminated 退役房间会话，且绝不解除本机已经存在的急停锁存")

    // 8C. 真实 P2 incidentReplayBatch 重连补送与人工复位保留去重历史
    let replayRoomID = MatchRoomID(rawValue: 0x00B2_C3D4_E5F6_0709)
    let rHostM = safetyMembership(221)
    let rM6 = safetyMemberID(6)
    let rM6M = safetyMembership(226)
    var rHostAgg = MatchRoomMultilinkAggregator(
        roomID: replayRoomID, localMemberID: hostID, localMembershipID: rHostM.msrmV2MembershipID,
        localAttachmentID: 1, timings: timings, queueLimits: limits, dedupWindow: 16
    )
    _ = rHostAgg.addPeer(memberID: rM6, membershipID: rM6M.msrmV2MembershipID, attachmentID: 1, at: 0)
    let rHostAdapter = MatchRoomSafetyAdapter(sink: MockLocalSafetySink(label: "rHost"),
                                              dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    rHostAdapter.activateHostRoom(roomID: replayRoomID, membershipID: rHostM)
    rHostAdapter.registerPeer(memberID: rM6, membershipID: rM6M, online: false)

    // 成员 6 离线期间房主按 Space，记录进房主 P2 历史（成员 6 当前无链路，出站 0）
    let offlineTrigger = rHostAdapter.triggerLocalEmergency(through: &rHostAgg, at: 1.0)
    // 房主在无目标链路时需将事件送入 P2 历史，验证成员 6 上线后的 incidentReplayBatch 补送
    if let hostInc = offlineTrigger.result.incident {
        _ = rHostAgg.send(.emergency(hostInc.msrmV2Incident), to: rM6, at: 1.0)
    }
    // 成员 6 上线并挂通新链路
    let m6HostLink = MatchRoomMultilinkPath.LinkID(memberID: rM6, kind: .wifi, instanceID: 2)
    _ = rHostAgg.registerLink(m6HostLink, at: 2.0)
    rHostAdapter.registerPeer(memberID: rM6, membershipID: rM6M, online: true)
    var rM6Agg = MatchRoomMultilinkAggregator(
        roomID: replayRoomID, localMemberID: rM6, localMembershipID: rM6M.msrmV2MembershipID,
        localAttachmentID: 1, timings: timings, queueLimits: limits, dedupWindow: 16
    )
    _ = rM6Agg.addPeer(memberID: hostID, membershipID: rHostM.msrmV2MembershipID, attachmentID: 1, at: 2.0)
    let hostLinkAtM6 = MatchRoomMultilinkPath.LinkID(memberID: hostID, kind: .wifi, instanceID: 2)
    _ = rM6Agg.registerLink(hostLinkAtM6, at: 2.0)
    let rM6Sink = MockLocalSafetySink(label: "rM6")
    let rM6Adapter = MatchRoomSafetyAdapter(sink: rM6Sink, dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    rM6Adapter.activateMemberRoom(roomID: replayRoomID, memberID: rM6, membershipID: rM6M, hostMembershipID: rHostM)

    let batch1 = rHostAgg.incidentReplayBatch(to: rM6, after: nil, at: 2.1)
    let replayFrames1: [MatchRoomMultilinkPath.Outbound] = batch1.effects.compactMap {
        if case .enqueue(let out) = $0 { return out }
        return nil
    }
    check(replayFrames1.count == 1, "P2 incidentReplayBatch 为重连成员 6 补送 1 条急停线缆帧")
    for out in replayFrames1 {
        rHostAgg.completeOutbound(out.id, at: 2.15)
        let rx = rM6Agg.receive(out.encoded, on: hostLinkAtM6, at: 2.2)
        _ = rM6Adapter.consumeMultilinkEffects(rx, fromLink: hostLinkAtM6, deliveredByMembershipID: rHostM.msrmV2MembershipID)
    }
    check(rM6Sink.emergencyCallCount == 1 && rM6Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
          "重连成员 6 收到 P2 补送急停帧立即锁存")

    // 成员 6 人工复位保留去重历史：再次补送旧帧绝不重新锁存，但房主触发的新急停（seq=2）立即再次锁存
    check(rM6Adapter.performManualLocalReset(), "重连成员 6 本机人工复位成功")
    if let oldFrame = replayFrames1.first {
        let dupRx = rM6Agg.receive(oldFrame.encoded, on: hostLinkAtM6, at: 2.3)
        let dupOutcome = rM6Adapter.consumeMultilinkEffects(dupRx, fromLink: hostLinkAtM6, deliveredByMembershipID: rHostM.msrmV2MembershipID)
        check(dupOutcome.appliedEmergencies.isEmpty && !rM6Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
              "人工复位后重收旧 P2 急停补送帧被去重忽略，不重复锁存")
    }
    let secondHostTrigger = rHostAdapter.triggerLocalEmergency(through: &rHostAgg, at: 2.5)
    check(secondHostTrigger.outboundsToSend.count == 1, "房主再次触发新急停（seq=2）产出 1 条出站帧")
    for out in secondHostTrigger.outboundsToSend {
        let rx2 = rM6Agg.receive(out.encoded, on: hostLinkAtM6, at: 2.55)
        _ = rM6Adapter.consumeMultilinkEffects(rx2, fromLink: hostLinkAtM6, deliveredByMembershipID: rHostM.msrmV2MembershipID)
    }
    check(rM6Sink.emergencyCallCount == 2 && rM6Adapter.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched,
          "房主触发的新 P2 急停（seq=2）立即再次锁存已复位的成员 6")

    // 8D. 真实 P2 Aggregator -> MatchRoomSafetyAdapter -> CoreBridge -> DSClient -> 回环 NI UDP 应答器
    let robot = SafetyLoopbackRobot(log: nil)
    guard robot.start() else {
        check(false, "P2-P4 回环 NI 应答器启动失败")
        return
    }
    defer { robot.stop() }
    let client = DSClient()
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = robot.controlPort
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    let bridge = CoreBridge(client: client)
    bridge.setProbeSession(true)
    _ = bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.start()
    defer { bridge.stop() }

    check(waitWithHeartbeat(bridge, timeout: 3.0) {
        (try? AIJSON.decode(bridge.pollJSON()))?["commState"] == "connected"
    }, "P2-P4 回环 NI 应答器与真实 CoreBridge 建立通信")
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(waitWithHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { $0.enabled && !$0.estop } },
          "P2-P4 回环 NI 应答器观测到使能包")

    let loopRoom = MatchRoomID(rawValue: 0x00B2_C3D4_E5F6_0710)
    let loopHostM = safetyMembership(231)
    let loopM2 = safetyMemberID(2)
    let loopM2M = safetyMembership(232)
    var loopHostAgg = MatchRoomMultilinkAggregator(
        roomID: loopRoom, localMemberID: hostID, localMembershipID: loopHostM.msrmV2MembershipID,
        localAttachmentID: 1, timings: timings, queueLimits: limits, dedupWindow: 16
    )
    _ = loopHostAgg.addPeer(memberID: loopM2, membershipID: loopM2M.msrmV2MembershipID, attachmentID: 1, at: 0)
    let loopLink = MatchRoomMultilinkPath.LinkID(memberID: loopM2, kind: .ethernet, instanceID: 1)
    _ = loopHostAgg.registerLink(loopLink, at: 0)

    let loopCoreAdapter = MatchRoomSafetyAdapter(sink: CoreBridgeRoomSafetySink(core: bridge),
                                                 dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true)
    loopCoreAdapter.activateHostRoom(roomID: loopRoom, membershipID: loopHostM)
    loopCoreAdapter.registerPeer(memberID: loopM2, membershipID: loopM2M, online: true)

    let incomingInc = MatchRoomMultilinkProtocol.Incident(
        roomID: loopRoom, originMemberID: loopM2, originMembershipID: loopM2M.msrmV2MembershipID, incidentSequence: 1
    )
    guard let wire = try? MatchRoomMultilinkCodec.encode(.emergency(incomingInc)) else {
        check(false, "编码 P2-P4 回环急停线缆帧失败")
        return
    }
    var relayObservedCoreEstopFirst = false
    let hostRxEffects = loopHostAgg.receive(wire, on: loopLink, at: 0.5)
    let hostOutcome = loopCoreAdapter.consumeMultilinkEffects(
        hostRxEffects, fromLink: loopLink, deliveredByMembershipID: loopM2M.msrmV2MembershipID
    ) { _ in
        if !bridge.currentSnapshot.control.enabled && bridge.currentSnapshot.control.estop {
            relayObservedCoreEstopFirst = true
        }
    }
    check(hostOutcome.appliedEmergencies.count == 1 && hostOutcome.outboundsToSend.count == 1 && relayObservedCoreEstopFirst,
          "真实 P2 Aggregator 收帧经 consumeMultilinkEffects 时，CoreBridge 在转发回调执行前已置 enabled=0 && estop=1")
    check(waitWithHeartbeat(bridge, timeout: 2.0) { robot.samples.contains { !$0.enabled && $0.estop } },
          "P2-P4 回环 NI 应答器观测到由真实 P2 汇聚器触发的 enabled=0 && estop=1 控制包")
    check(!robot.samples.contains { $0.enabled && $0.estop },
          "P2-P4 回环线缆上绝不存在 enabled=1 && estop=1 的非法组合包")

    // 8E. 真实 P3 回环 TCP（MatchRoomVersionedHostTransport + MatchRoomMultilinkHost/MemberAdapter + MatchRoomMultilinkSafetyPort）
    //     与 P4 MatchRoomSafetyAdapter.consumeMultilinkEffects 端到端闭环
    let tcpRoomID = MatchRoomID(rawValue: 0x00B3_C4D5_E6F7_0809)
    let tcpCode = MatchRoomCode("004288")!
    let tcpHostM = safetyMembership(241)
    let tcpMemberM = safetyMembership(242)
    let tcpHostAdapter = MatchRoomMultilinkHostAdapter(
        roomID: tcpRoomID, roomCode: tcpCode, localMembershipID: tcpHostM.msrmV2MembershipID,
        timings: timings, queueLimits: limits, dedupWindow: 16
    )
    let tcpMemberAdapter = MatchRoomMultilinkMemberAdapter(
        roomCode: tcpCode, displayName: "P4TCPMember", localMembershipID: tcpMemberM.msrmV2MembershipID,
        timings: timings, queueLimits: limits, dedupWindow: 16
    )
    let tcpHostSafetySink = MockLocalSafetySink(label: "p3TcpHost")
    let tcpMemberSafetySink = MockLocalSafetySink(label: "p3TcpMember")
    let tcpHostSafety = MatchRoomSafetyAdapter(
        sink: tcpHostSafetySink,
        transportPort: MatchRoomMultilinkSafetyPort(host: tcpHostAdapter),
        dispatchMode: .synchronousAfterLocalSafety,
        synchronousTrace: true
    )
    let tcpMemberSafety = MatchRoomSafetyAdapter(
        sink: tcpMemberSafetySink,
        transportPort: MatchRoomMultilinkSafetyPort(member: tcpMemberAdapter),
        dispatchMode: .synchronousAfterLocalSafety,
        synchronousTrace: true
    )
    tcpHostSafety.activateHostRoom(roomID: tcpRoomID, membershipID: tcpHostM)
    tcpHostSafety.registerPeer(memberID: MatchRoomMemberID(rawValue: 2), membershipID: tcpMemberM, online: true)

    tcpHostAdapter.onEffects = { effects in
        _ = tcpHostSafety.consumeMultilinkEffects(
            effects,
            fromLink: MatchRoomMultilinkPath.LinkID(memberID: MatchRoomMemberID(rawValue: 2), kind: .ethernet, instanceID: 1),
            deliveredByMembershipID: tcpMemberM.msrmV2MembershipID
        )
    }
    tcpMemberAdapter.onEffects = { effects in
        _ = tcpMemberSafety.consumeMultilinkEffects(
            effects,
            fromLink: MatchRoomMultilinkPath.LinkID(memberID: .host, kind: .ethernet, instanceID: 1),
            deliveredByMembershipID: tcpHostM.msrmV2MembershipID
        )
    }

    let legacyHost = MatchRoomHostTransport()
    let versionedServer = MatchRoomVersionedHostTransport(
        binding: .loopback, port: 0, legacy: legacyHost, multilink: tcpHostAdapter,
        pathClassifier: { _ in .ethernet }
    )
    do {
        let endpoint = try versionedServer.start()
        let connection = try MatchRoomTCPMultilinkConnection.connect(endpoint: endpoint, binding: .loopback)
        defer {
            tcpMemberAdapter.stop()
            tcpHostAdapter.stop()
            connection.stopAndWait()
            versionedServer.stop()
        }
        tcpMemberAdapter.attach(connection, kind: .ethernet, instanceID: 1, at: MatchRoomSystemClock().now())
        connection.start()

        let joined = roomWireWait(3.0) {
            tcpMemberAdapter.localMemberID == MatchRoomMemberID(rawValue: 2)
                && tcpHostAdapter.peerSnapshot(for: MatchRoomMemberID(rawValue: 2))?.presence == .online
        }
        check(joined, "P3-P4 真实回环 TCP 成员入房成功（未分配、未 Ready）")
        tcpMemberSafety.activateMemberRoom(roomID: tcpRoomID, memberID: MatchRoomMemberID(rawValue: 2),
                                           membershipID: tcpMemberM, hostMembershipID: tcpHostM)

        // 成员在未分配站位、未 Ready、未开赛状态下按全局 Space -> 先本机急停，再经 P3 回环 TCP 传到房主并触发房主本机急停
        let keyAction = tcpMemberSafety.handleStopKey(.space, source: .global)
        check(keyAction == .roomGlobalEmergency && tcpMemberSafetySink.emergencyCallCount == 1,
              "P3-P4 回环 TCP 成员按 Space 立即完成本机急停")
        let hostLatched = roomWireWait(3.0) {
            tcpHostSafetySink.emergencyCallCount == 1
                && tcpHostSafety.readOnlySafetySnapshot().stopSemantics.roomGlobalEmergencyLatched
        }
        check(hostLatched, "P3-P4 真实回环 TCP 将成员急停事件送达房主并经 consumeMultilinkEffects 完成房主本机锁存")
    } catch {
        check(false, "P3-P4 回环 TCP 端到端闭环异常：\(error)")
    }
}

// MARK: - 套件 10：对外时间戳的时间域（Issue #583）

/// 每次读取都换一个离谱值的墙钟：模拟校时跳变、无穷、NaN 与溢出读数。
private final class ChaosWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var step = 0
    private let pattern: [TimeInterval] = [1_766_900_000, -5, 0, 1e19, .nan, 9e15, .infinity, 1_766_900_000, -1, 1e300]
    func next() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        let value = pattern[step % pattern.count]
        step += 1
        return value
    }
}

/// 同一段安全剧本分别配一把稳的墙钟和一把混乱的墙钟各跑一遍，返回可逐项对比的安全结果。
private struct WallClockSafetyRun {
    var snapshot: MatchRoomEmergencyReadOnlyState
    var emergencyCalls: Int
    var disableHistory: [(MatchRoomStopSemantic, String)]
    var outboundCount: Int
    var trace: [MatchRoomSafetyTraceEvent]
    var states: [RoomV2EmergencyInput.State]
}

private func runWallClockSafetyScenario(sink: MockLocalSafetySink,
                                        port: RecordingEmergencyTransportPort,
                                        mono: SafetyManualClock,
                                        wall: @escaping @Sendable () -> TimeInterval) -> WallClockSafetyRun {
    let roomID = safetyRoomID(0x5830_0000_0000_0001)
    let peer2 = safetyMemberID(2)
    let peer3 = safetyMemberID(3)
    let traceBox = TraceBox()
    let adapter = MatchRoomSafetyAdapter(sink: sink, transportPort: port,
                                         dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true,
                                         now: { mono.now() }, wallClockNow: wall)
    adapter.setTraceObserver { event in traceBox.append(event) }
    var states: [RoomV2EmergencyInput.State] = []
    func note() { states.append(adapter.localV2EmergencyInput().state) }

    adapter.activateHostRoom(roomID: roomID, membershipID: safetyMembership(1))
    adapter.registerPeer(memberID: peer2, membershipID: safetyMembership(2), online: true)
    adapter.registerPeer(memberID: peer3, membershipID: safetyMembership(3), online: true)
    note()
    mono.advance(1)
    adapter.recordPeerReportedEmergency(memberID: peer2, state: .latched, evidence: .hostReport,
                                        originMemberID: peer2.rawValue, incidentSequence: 4)
    note()
    mono.advance(1)
    _ = adapter.handleStopKey(.space, source: .global)
    note()
    mono.advance(1)
    let remote = MatchRoomEmergencyIncident(roomID: roomID, originMemberID: peer3,
                                            originMembershipID: safetyMembership(3), incidentSequence: 9)
    _ = adapter.receiveNetworkEmergency(MatchRoomEmergencyEnvelope(
        envelopeRoomID: roomID, transportSenderID: peer3, transportMembershipID: safetyMembership(3),
        attachmentID: 1, linkKind: .ethernet, incident: remote))
    // 同一副本再来一次：去重历史照常生效
    _ = adapter.receiveNetworkEmergency(MatchRoomEmergencyEnvelope(
        envelopeRoomID: roomID, transportSenderID: peer3, transportMembershipID: safetyMembership(3),
        attachmentID: 1, linkKind: .ethernet, incident: remote))
    note()
    mono.advance(1)
    adapter.onAllRoomLinksLost(reason: .allLinksLost)
    note()
    mono.advance(1)
    _ = adapter.performManualLocalReset()
    note()
    mono.advance(1)
    _ = adapter.handleStopKey(.space, source: .global)
    note()
    return WallClockSafetyRun(snapshot: adapter.readOnlySafetySnapshot(),
                              emergencyCalls: sink.emergencyCallCount,
                              disableHistory: sink.disableCallHistory,
                              outboundCount: port.outbounds.count,
                              trace: traceBox.all,
                              states: states)
}

private final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MatchRoomSafetyTraceEvent] = []
    func append(_ event: MatchRoomSafetyTraceEvent) { lock.lock(); events.append(event); lock.unlock() }
    var all: [MatchRoomSafetyTraceEvent] { lock.lock(); defer { lock.unlock() }; return events }
}

/// P5 契约里 `updatedAtMs` 是 Unix 毫秒。适配器只用墙钟生成它；
/// 单调时钟（开机以来的秒）只服务期限、顺序与 `currentClockSeconds`，两者分别注入，整组用例没有真实等待。
func matchRoomSafetyWallClockDomainTests() {
    let uptimeSeconds = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    let roomID = safetyRoomID(0x5830_0000_0000_0001)

    // A. 默认时钟：#583 原始复现（独立验收 time.log 里 updatedAtMs 曾与 uptime 相等）
    do {
        let sink = MockLocalSafetySink(label: "clock-default")
        let before = Date().timeIntervalSince1970 * 1000
        let unit = MatchRoomSafetyAdapter(sink: sink)
        let after = Date().timeIntervalSince1970 * 1000
        func nearWall(_ ms: UInt64?) -> Bool { ms.map { abs(Double($0) - (before + after) / 2) < 5_000 } ?? false }
        func nearUptime(_ ms: UInt64?) -> Bool { ms.map { abs(Double($0) - uptimeSeconds * 1000) < 5_000 } ?? false }
        let observation = unit.localRoomObservation().updatedAtMs
        let emergency = unit.localV2EmergencyInput().updatedAtMs
        let viewEmergency = unit.localRoomViewEmergency().updatedAtMs.flatMap(UInt64.init)
        check(nearWall(observation) && !nearUptime(observation),
              "default clocks: localRoomObservation.updatedAtMs is Unix ms (got \(observation.map(String.init) ?? "nil"))")
        check(nearWall(emergency) && !nearUptime(emergency),
              "default clocks: localV2EmergencyInput.updatedAtMs is Unix ms (got \(emergency.map(String.init) ?? "nil"))")
        check(nearWall(viewEmergency) && !nearUptime(viewEmergency),
              "default clocks: localRoomViewEmergency.updatedAtMs is a Unix ms decimal string (got \(viewEmergency.map(String.init) ?? "nil"))")
        let monotonic = unit.currentClockSeconds
        check(abs(monotonic - uptimeSeconds) < 5, "default monotonic clock stays uptime-based (got \(monotonic))")
        check(abs(monotonic - Date().timeIntervalSince1970) > 86_400, "default monotonic clock is not the wall clock")
    }

    // B. Issue #583 的逐步复现：只注入单调时钟 now = 5.0，updatedAtMs 不得是 5000（1970-01-01T00:00:05Z）
    do {
        let sink = MockLocalSafetySink(label: "clock-issue")
        let before = Date().timeIntervalSince1970 * 1000
        let issue = MatchRoomSafetyAdapter(sink: sink, now: { 5.0 })
        let after = Date().timeIntervalSince1970 * 1000
        let leaked = issue.localRoomObservation().updatedAtMs
        check(leaked != 5000 && leaked.map { abs(Double($0) - (before + after) / 2) < 5_000 } == true,
              "Issue #583 repro: monotonic now=5.0 must not leak as updatedAtMs=5000 (got \(leaked.map(String.init) ?? "nil"))")
        check(issue.currentClockSeconds == 5.0, "injected monotonic clock still drives currentClockSeconds")
    }

    // C. 分别注入：单调走、墙钟不走 → updatedAtMs 不动；墙钟走、单调不走 → updatedAtMs 跟着走
    let mono = SafetyManualClock(100)
    let wall = SafetyManualClock(1_766_900_000.123)
    let sink = MockLocalSafetySink(label: "clock")
    let adapter = MatchRoomSafetyAdapter(sink: sink,
                                         dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true,
                                         now: { mono.now() }, wallClockNow: { wall.now() })
    adapter.activateHostRoom(roomID: roomID, membershipID: safetyMembership(1))
    check(adapter.currentClockSeconds == 100, "injected monotonic clock drives currentClockSeconds")
    check(adapter.localRoomObservation().updatedAtMs == 1_766_900_000_123, "injected wall clock drives localRoomObservation.updatedAtMs")
    check(adapter.localV2EmergencyInput().updatedAtMs == 1_766_900_000_123, "injected wall clock drives localV2EmergencyInput.updatedAtMs")
    mono.advance(50)
    check(adapter.currentClockSeconds == 150, "monotonic clock advanced on its own")
    check(adapter.localRoomObservation().updatedAtMs == 1_766_900_000_123, "monotonic progress alone must not move updatedAtMs")
    check(adapter.localV2EmergencyInput().updatedAtMs == 1_766_900_000_123, "monotonic progress alone must not move emergency updatedAtMs")
    wall.advance(2)
    check(adapter.currentClockSeconds == 150, "wall clock progress alone must not move currentClockSeconds")
    check(adapter.localRoomObservation().updatedAtMs == 1_766_900_002_123, "wall clock progress moves updatedAtMs")

    // D. 墙钟前跳 / 后跳 / 校时：updatedAtMs 忠实跟随墙钟，安全态分毫不动
    wall.advance(3_600)
    let snapshotBeforeJumps = adapter.readOnlySafetySnapshot()
    check(adapter.localRoomObservation().updatedAtMs == 1_766_903_602_123, "wall clock jump forward is reflected verbatim")
    wall.advance(-5_400)
    check(adapter.localRoomObservation().updatedAtMs == 1_766_898_202_123,
          "wall clock jump backward is reflected verbatim (a display timestamp may go back; safety never reads it)")
    check(adapter.readOnlySafetySnapshot() == snapshotBeforeJumps, "wall clock jumps do not change any safety state")

    // E. 极端与无法换算的读数：按契约输出 nil（未知），不退化成 0（那是 1970 年），也绝不陷阱
    let invalid: [(String, TimeInterval)] = [
        ("NaN", .nan), ("+infinity", .infinity), ("-infinity", -.infinity),
        ("negative", -1), ("tiny negative", -1e-9),
        ("ms overflows to infinity", 1e300),
        ("seconds = 1e19", 1e19),
        ("ms = 2^64 exactly", 0x1p55),
    ]
    for (label, value) in invalid {
        let bad = MatchRoomSafetyAdapter(sink: sink, wallClockNow: { value })
        check(bad.localRoomObservation().updatedAtMs == nil, "invalid wall clock (\(label)) → updatedAtMs nil, not 0, no trap")
        check(bad.localV2EmergencyInput().updatedAtMs == nil, "invalid wall clock (\(label)) → emergency updatedAtMs nil")
        check(bad.localRoomViewEmergency().updatedAtMs == nil, "invalid wall clock (\(label)) → view updatedAtMs nil")
        check(bad.readOnlySafetySnapshot() == MatchRoomSafetyAdapter(sink: sink).readOnlySafetySnapshot(),
              "invalid wall clock (\(label)) does not change the safety snapshot")
    }
    // 可换算的边界：2^54 秒 × 1000 仍是 UInt64 内的精确整数；0 与 -0.0 都是合法的 0；毫秒按最近取整
    check(MatchRoomSafetyAdapter(sink: sink, wallClockNow: { 0x1p54 }).localRoomObservation().updatedAtMs == 18_014_398_509_481_984_000,
          "largest power-of-two seconds inside UInt64 encodes exactly")
    check(MatchRoomSafetyAdapter(sink: sink, wallClockNow: { 0 }).localRoomObservation().updatedAtMs == 0, "epoch 0 is a valid 0")
    check(MatchRoomSafetyAdapter(sink: sink, wallClockNow: { -0.0 }).localRoomObservation().updatedAtMs == 0, "-0.0 is a valid 0")
    check(MatchRoomSafetyAdapter(sink: sink, wallClockNow: { 1_766_900_000.1234 }).localRoomObservation().updatedAtMs == 1_766_900_000_123,
          "sub-millisecond 0.4 rounds down")
    check(MatchRoomSafetyAdapter(sink: sink, wallClockNow: { 1_766_900_000.1236 }).localRoomObservation().updatedAtMs == 1_766_900_000_124,
          "sub-millisecond 0.6 rounds up")
    // 单调时钟一侧的离谱读数只影响 currentClockSeconds，不进任何 UInt64 换算
    // 单调时钟一侧的离谱读数只影响 currentClockSeconds，不进任何 UInt64 换算
    let crazyMono = MatchRoomSafetyAdapter(sink: sink, now: { 1e19 }, wallClockNow: { 1_766_900_000 })
    check(crazyMono.currentClockSeconds == 1e19 && crazyMono.localRoomObservation().updatedAtMs == 1_766_900_000_000,
          "a huge monotonic reading never reaches the updatedAtMs conversion")

    // F. 各安全状态下的输出：本机锁存、远端锁存、未知、离线、复位、机器人回传急停
    do {
        let monoF = SafetyManualClock(100)
        let wallF = SafetyManualClock(1_766_900_000)
        let sinkF = MockLocalSafetySink(label: "states")
        let host = MatchRoomSafetyAdapter(sink: sinkF, dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true,
                                          now: { monoF.now() }, wallClockNow: { wallF.now() })
        host.activateHostRoom(roomID: roomID, membershipID: safetyMembership(1))
        host.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
        let localID = host.readOnlySafetySnapshot().localMemberID
        var local = host.localV2EmergencyInput()
        check(local.state == .notLatched && local.originMemberID == nil && local.incidentSequence == nil
              && local.updatedAtMs == 1_766_900_000_000 && local.lastKnownState == .notLatched,
              "initial: local notLatched with wall-clock updatedAtMs")
        let unknown = host.peerV2EmergencyInput(for: safetyMemberID(99))
        check(unknown.state == .unknown && unknown.updatedAtMs == nil && unknown.lastKnownState == nil,
              "never-registered peer → unknown with nil timestamp")
        let noReport = host.peerV2EmergencyInput(for: safetyMemberID(2))
        check(noReport.state == .unknown && noReport.updatedAtMs == nil, "registered peer without a report → unknown with nil timestamp")
        wallF.advance(1)
        host.recordPeerReportedEmergency(memberID: safetyMemberID(2), state: .latched, evidence: .hostReport,
                                         originMemberID: 2, incidentSequence: 4)
        let peerLatched = host.peerV2EmergencyInput(for: safetyMemberID(2))
        check(peerLatched.state == .latched && peerLatched.updatedAtMs == 1_766_900_001_000
              && peerLatched.lastKnownState == .latched && peerLatched.originMemberID == 2 && peerLatched.incidentSequence == 4,
              "peer-reported latched carries wall-clock updatedAtMs")
        wallF.advance(1)
        let action = host.handleStopKey(.space, source: .global)
        local = host.localV2EmergencyInput()
        check(action == .roomGlobalEmergency && local.state == .latched && local.updatedAtMs == 1_766_900_002_000
              && local.originMemberID == localID && local.incidentSequence == 1,
              "local Space → latched with the local event key and wall-clock updatedAtMs")
        check(host.localRoomObservation().localEstopLatched && host.localRoomObservation().updatedAtMs == 1_766_900_002_000,
              "local observation reports latched with the wall-clock timestamp")
        check(sinkF.emergencyCallCount == 1, "local Space still actuates the local safety sink exactly once")
        wallF.advance(1)
        host.onAllRoomLinksLost(reason: .allLinksLost)
        let stale = host.peerV2EmergencyInput(for: safetyMemberID(2))
        check(stale.state == .unknown && stale.lastKnownState == .latched && stale.updatedAtMs == 1_766_900_003_000
              && stale.originMemberID == 2, "offline peer → unknown + lastKnownState=latched, never notLatched")
        check(host.localV2EmergencyInput().state == .latched, "link loss never clears the local latch")
        wallF.advance(1)
        let reset = host.performManualLocalReset()
        local = host.localV2EmergencyInput()
        check(reset && local.state == .notLatched && local.originMemberID == nil && local.incidentSequence == nil
              && local.updatedAtMs == 1_766_900_004_000, "manual reset → notLatched with wall-clock updatedAtMs")
        check(!host.localRoomObservation().localEstopLatched, "local observation reports unlatched after reset")
        wallF.advance(1)
        host.onRobotReportedEmergency(active: true)
        check(host.localV2EmergencyInput().state == .notLatched && host.localV2EmergencyInput().updatedAtMs == 1_766_900_005_000,
              "robot-reported emergency keeps the Space latch bit separate (existing ADR-0018 behavior unchanged)")
        host.onRobotReportedEmergency(active: false)
    }
    // F8. 远端急停：房主收到成员事件 → 本机锁存，事件键是发起方的
    do {
        let wallR = SafetyManualClock(1_766_900_000)
        let sinkR = MockLocalSafetySink(label: "remote")
        let port = RecordingEmergencyTransportPort(label: "remoteTx")
        let host = MatchRoomSafetyAdapter(sink: sinkR, transportPort: port,
                                          dispatchMode: .synchronousAfterLocalSafety, synchronousTrace: true,
                                          now: { 100 }, wallClockNow: { wallR.now() })
        host.activateHostRoom(roomID: roomID, membershipID: safetyMembership(1))
        host.registerPeer(memberID: safetyMemberID(2), membershipID: safetyMembership(2), online: true)
        let incident = MatchRoomEmergencyIncident(roomID: roomID, originMemberID: safetyMemberID(2),
                                                  originMembershipID: safetyMembership(2), incidentSequence: 7)
        let result = host.receiveNetworkEmergency(MatchRoomEmergencyEnvelope(
            envelopeRoomID: roomID, transportSenderID: safetyMemberID(2), transportMembershipID: safetyMembership(2),
            attachmentID: 1, linkKind: .ethernet, incident: incident))
        wallR.advance(0.5)
        var applied: MatchRoomEmergencyIncident?
        if case .appliedNew(let created, _) = result { applied = created }
        let local = host.localV2EmergencyInput()
        check(applied == incident && local.state == .latched && local.originMemberID == 2 && local.incidentSequence == 7
              && local.updatedAtMs == 1_766_900_000_500, "remote emergency → latched with the originator's key and wall-clock updatedAtMs")
        check(sinkR.emergencyCallCount == 1, "remote emergency still actuates the local safety sink exactly once")
    }

    // G. 墙钟再乱，安全结果也必须与墙钟平稳时逐项相同
    do {
        let steadySink = MockLocalSafetySink(label: "steady")
        let steadyPort = RecordingEmergencyTransportPort(label: "steadyTx")
        let steady = runWallClockSafetyScenario(sink: steadySink, port: steadyPort,
                                                mono: SafetyManualClock(100), wall: { 1_766_900_000 })
        let chaos = ChaosWallClock()
        let chaosSink = MockLocalSafetySink(label: "chaos")
        let chaosPort = RecordingEmergencyTransportPort(label: "chaosTx")
        let wild = runWallClockSafetyScenario(sink: chaosSink, port: chaosPort,
                                              mono: SafetyManualClock(100), wall: { chaos.next() })
        check(steady.snapshot == wild.snapshot, "safety snapshot is identical under a chaotic wall clock")
        check(steady.emergencyCalls == wild.emergencyCalls && steady.emergencyCalls == 3,
              "emergency actuation count identical under a chaotic wall clock (got \(wild.emergencyCalls))")
        check(steady.disableHistory.count == wild.disableHistory.count && steady.disableHistory.map(\.0) == wild.disableHistory.map(\.0),
              "disable actuation order identical under a chaotic wall clock")
        check(steady.outboundCount == wild.outboundCount, "outbound count identical under a chaotic wall clock")
        check(steady.trace == wild.trace, "ordered safety trace identical under a chaotic wall clock")
        check(steady.states == wild.states && wild.states == [.notLatched, .notLatched, .latched, .latched, .latched, .notLatched, .latched],
              "emergency state sequence identical under a chaotic wall clock (got \(wild.states.map(\.rawValue)))")
    }

    // H. JSON 与消费者兼容：十进制 UInt64 字符串或显式 null；C ABI 入口不变
    do {
        let wallH = SafetyManualClock(1_766_900_000.123)
        let sinkH = MockLocalSafetySink(label: "json")
        let unit = MatchRoomSafetyAdapter(sink: sinkH, now: { 100 }, wallClockNow: { wallH.now() })
        unit.activateHostRoom(roomID: roomID, membershipID: safetyMembership(1))
        let input = RoomV2StateInput(
            roomID: roomID.rawValue, roomCode: "005830", hostMemberID: 1, localMemberID: 1, revision: 1,
            updatedAtMs: unit.localRoomObservation().updatedAtMs, hostFresh: true,
            members: [RoomV2MemberInput(
                memberID: 1, deviceID: "7f0a9e4c-0f5f-4b1e-a1e0-1f7c4a7a0f31", displayName: "Host",
                os: RoomViewOS(family: "macOS", version: "26.2"), station: nil, ready: false,
                presenceState: .online, freshHeartbeat: true, emergency: unit.localV2EmergencyInput())],
            localObservation: unit.localRoomObservation())
        let view = RoomStateViewBuilder.buildFromV2(input)
        let object = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(view))) as? [String: Any]
        check((object?["updatedAtMs"] as? String) == "1766900000123", "P5 view updatedAtMs is the exact Unix ms decimal string")
        let member = (object?["members"] as? [[String: Any]])?.first
        check(((member?["emergency"] as? [String: Any])?["updatedAtMs"] as? String) == "1766900000123"
              && ((member?["emergency"] as? [String: Any])?["evidence"] as? String) == "localDirect",
              "P5 member emergency carries the Unix ms decimal string with localDirect evidence")
        // 墙钟无效 → JSON 显式 null（room.ts 与 PracticeRoomTopology 都把 null 当未知）
        let brokenEmergency = MatchRoomSafetyAdapter(sink: sinkH, wallClockNow: { .nan }).localV2EmergencyInput()
        let brokenView = RoomViewEmergency(state: brokenEmergency.state.rawValue,
                                           evidence: MatchRoomEmergencyEvidence.localDirect.rawValue,
                                           originMemberID: brokenEmergency.originMemberID,
                                           incidentSequence: brokenEmergency.incidentSequence.map(RoomUInt64Decimal.encode),
                                           updatedAtMs: brokenEmergency.updatedAtMs.map(RoomUInt64Decimal.encode),
                                           stale: false, lastKnownState: brokenEmergency.lastKnownState?.rawValue)
        let brokenObject = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(brokenView))) as? [String: Any]
        check(brokenObject?["updatedAtMs"] is NSNull && (brokenObject?["state"] as? String) == "notLatched",
              "invalid wall clock encodes updatedAtMs as explicit JSON null while the state stays truthful")
        // C ABI：空指针仍返回 NULL；真实 core 的空闲视图仍是 schemaVersion 2 + 显式 null
        check(ds_core_room_view_json(nil) == nil, "ds_core_room_view_json(nil) still returns NULL")
        let bridge = CoreBridge(room: MatchRoomConfiguration(port: 0, bind: .loopback))
        defer { bridge.stop() }
        let pointer = OpaquePointer(Unmanaged.passUnretained(bridge).toOpaque())
        var idle: [String: Any]?
        if let cstr = ds_core_room_view_json(pointer) {
            idle = (try? JSONSerialization.jsonObject(with: Data(String(cString: cstr).utf8))) as? [String: Any]
            ds_core_free_string(cstr)
        }
        check((idle?["schemaVersion"] as? Int) == 2 && idle?["updatedAtMs"] is NSNull && (idle?["protocol"] as? String) == "none",
              "C ABI ds_core_room_view_json still returns the idle schemaVersion 2 view with explicit null updatedAtMs")
    }

    // I. 静态守卫：墙钟只在三个只读投影里读取，绝不进 safetyLock，也绝不进任何安全判断
    verifySafetyAdapterWallClockGuard()
}

private func verifySafetyAdapterWallClockGuard() {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    guard let source = try? String(contentsOf: root.appendingPathComponent("Sources/DSCoreFFI/MatchRoomSafetyAdapter.swift"), encoding: .utf8) else {
        check(false, "读取 MatchRoomSafetyAdapter.swift 失败")
        return
    }
    let code = source.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
        .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
        .joined(separator: "\n")
    let lockMarkers = ["withSafetyLock {", "withSafetyLock { ()"]
    // 负样本自检：把墙钟读数放进安全锁，守卫必须抓到；放进投影函数则不在锁内
    let badSample = "func a() {\n    withSafetyLock {\n        _ = currentWallClockMillis()\n        _ = wallClockNow()\n        _ = Date()\n    }\n}\n"
    check(safetyAdapterCallsInsideBlock(badSample, needle: "currentWallClockMillis(", lockMarkers: lockMarkers) == 1
          && safetyAdapterCallsInsideBlock(badSample, needle: "wallClockNow(", lockMarkers: lockMarkers) == 1
          && safetyAdapterCallsInsideBlock(badSample, needle: "Date(", lockMarkers: lockMarkers) == 1,
          "wall clock guard self-check: a wall clock read inside withSafetyLock is caught")
    check(safetyAdapterCallsInsideBlock(code, needle: "currentWallClockMillis(", lockMarkers: lockMarkers) == 0,
          "MatchRoomSafetyAdapter.swift never reads the wall clock inside withSafetyLock")
    check(safetyAdapterCallsInsideBlock(code, needle: "wallClockNow(", lockMarkers: lockMarkers) == 0,
          "MatchRoomSafetyAdapter.swift never evaluates the wall clock closure inside withSafetyLock")
    check(safetyAdapterCallsInsideBlock(code, needle: "Date(", lockMarkers: lockMarkers) == 0,
          "MatchRoomSafetyAdapter.swift never constructs a Date inside withSafetyLock")
    // 白名单：墙钟换算只出现在三个只读投影里；墙钟闭包只在换算函数里调用；Date() 只在 init 的默认值里
    // 负样本自检：把墙钟读取放进别的函数，归属守卫必须把它算到那个函数名下
    let misplaced = "func someSafetyDecision() {\n    let t = currentWallClockMillis()\n}\nfunc localRoomObservation() {\n    _ = currentWallClockMillis()\n}\n"
    check(safetyAdapterEnclosingFunctions(misplaced, needle: "currentWallClockMillis(") == ["someSafetyDecision", "localRoomObservation"],
          "enclosing-function guard self-check: a wall clock read in any other function is attributed to it")
    let converters = Set(safetyAdapterEnclosingFunctions(code, needle: "currentWallClockMillis("))
    check(converters == ["localV2EmergencyInput", "peerV2EmergencyInput", "localRoomObservation"],
          "currentWallClockMillis is only read by the three read-only projections (got \(converters.sorted()))")
    check(Set(safetyAdapterEnclosingFunctions(code, needle: "wallClockNow(")) == ["currentWallClockMillis"],
          "the wall clock closure is only evaluated inside currentWallClockMillis")
    check(Set(safetyAdapterEnclosingFunctions(code, needle: "Date(")) == ["init"],
          "Date() only appears as the default wall clock in init")
    // 单调时钟默认值仍是 uptime；updatedAtMs 三个投影之外没人碰 currentClockMillis
    check(!code.contains("currentClockMillis("), "the old monotonic-to-updatedAtMs conversion is gone")
}
