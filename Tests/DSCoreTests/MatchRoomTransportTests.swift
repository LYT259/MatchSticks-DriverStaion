import Foundation
import DSCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

// MARK: 联机练习房间传输层与局域网发现（ADR-0020）
//
// 真实 socket、真实线程、真实时钟。全部绑 127.0.0.1 加临时端口 0，不占任何固定端口，
// 所以可以与本机其他测试、其他并行会话同时跑。等待一律用「等到条件成立或超时」，
// 超时给得很宽：Windows 的定时器粒度约 15 毫秒，CI 虚拟机也慢，不能卡着毫秒断言。
// 成员端先发布状态，随后才把输出交给 onOutput / onHostEvent：等到某个状态，不代表对应的输出已经送到。
// 读输出之前要另外等到它，不能跟在等状态的检查后面直接读（#152；Linux 上会偶发红）。
//
// 安全断言的主线：只回给当事人的帧绝不外泄；来源映射只在房主确认之后建立、断开即清；
// 明确断链立刻输出 disableAndAbort(.hostLost)，不等心跳超时；畸形网络流不崩溃、不误判房主存活、不泄漏资源。

// MARK: - 夹具

/// 真实 socket 场景用的时间参数：周期短、超时短，场景几秒内走完。
let roomWireTimings = MatchRoomTimings(heartbeatInterval: 0.25, armingInterval: 0.1, memberTimeout: 1.5, hostTimeout: 1.5,
                                       roomLostTimeout: 6, reservationRetention: 3, startLead: 1, joinTimeout: 1.5)

func roomWireRandom(_ seed: UInt64) -> MatchRoomRandomSource {
    MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
}

func roomWireHost(seed: UInt64 = 0xC0DE, limits: MatchRoomTransportLimits = MatchRoomTransportLimits(),
                  timings: MatchRoomTimings = roomWireTimings, port: UInt16 = 0) -> MatchRoomHostTransport {
    let configuration = MatchRoomHostTransport.Configuration(binding: .loopback, port: port, tickInterval: 0.05, limits: limits)
    return MatchRoomHostTransport(random: roomWireRandom(seed), timings: timings, configuration: configuration)
}

func roomWireClient(endpoint: MatchRoomTransportEndpoint, seed: UInt64,
                    timings: MatchRoomTimings = roomWireTimings) -> MatchRoomClientTransport {
    var configuration = MatchRoomClientTransport.Configuration.default(endpoint: endpoint, timings: timings, binding: .loopback)
    configuration.tickInterval = 0.05
    configuration.reconnectInterval = 0.2
    return MatchRoomClientTransport(random: roomWireRandom(seed), timings: timings, configuration: configuration)
}

/// 等到条件成立；超时返回 false。
func roomWireWait(_ timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// 本机进程当前打开的描述符个数（独立于传输层自己的记账）。Windows 没有可移植的数法，返回 nil。
func roomWireOpenDescriptors() -> Int? {
    #if os(Windows)
    return nil
    #elseif os(Linux)
    return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd"))?.count
    #else
    return (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd"))?.count
    #endif
}

/// 等到资源真的放干净：套接字交还系统、后台线程全部退出。
func roomWireWaitIdle(_ resources: @autoclosure () -> MatchRoomTransportResources, timeout: TimeInterval = 4) -> Bool {
    roomWireWait(timeout) { resources().isIdle }
}

/// 线程安全的输出收集箱。传输层的回调在后台线程上发出来。
final class RoomMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MatchRoomOutput] = []

    func append(_ outputs: [MatchRoomOutput]) {
        lock.lock()
        stored += outputs
        lock.unlock()
    }

    var all: [MatchRoomOutput] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func clear() {
        lock.lock()
        stored.removeAll()
        lock.unlock()
    }

    var safety: [(reason: MatchRoomSafetyReason, matchID: MatchRoomMatchID?)] {
        all.compactMap { output in
            if case .disableAndAbort(let reason, let matchID) = output { return (reason, matchID) }
            return nil
        }
    }

    var local: [MatchRoomLocalEvent] {
        all.compactMap { output in
            if case .local(let event) = output { return event }
            return nil
        }
    }
}

/// 线程安全的观测日志。
final class RoomLog<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var all: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func clear() {
        lock.lock()
        stored.removeAll()
        lock.unlock()
    }
}

/// 一个经真实传输层入房的成员，带着它的全部观测。
final class RoomWireMember {
    let name: String
    let transport: MatchRoomClientTransport
    let outputs = RoomMailbox()
    /// 这台成员收到的每一条房主事件（在成员端裁决之前）。
    let hostEvents = RoomLog<MatchRoomEvent>()
    let linkEvents = RoomLog<MatchRoomTransportEvent>()

    init(_ name: String, endpoint: MatchRoomTransportEndpoint, seed: UInt64,
         timings: MatchRoomTimings = roomWireTimings) {
        self.name = name
        transport = roomWireClient(endpoint: endpoint, seed: seed, timings: timings)
        transport.onOutput = { [outputs] in outputs.append($0) }
        transport.onHostEvent = { [hostEvents] in hostEvents.append($0) }
        transport.onEvent = { [linkEvents] in linkEvents.append($0) }
    }

    @discardableResult
    func start() -> Bool { (try? transport.start()) != nil }

    /// 入房并等到房主确认。
    func join(_ code: MatchRoomCode, timeout: TimeInterval = 6) -> Bool {
        transport.join(code: code, name: name)
        return roomWireWait(timeout) { [transport] in transport.memberID != nil }
    }

    @discardableResult
    func stop() -> [MatchRoomOutput] { transport.stop() }

    var memberID: MatchRoomMemberID? { transport.memberID }

    var resources: MatchRoomTransportResources { transport.resources }

    var localEvents: [MatchRoomLocalEvent] { outputs.local }

    var safetyEvents: [(reason: MatchRoomSafetyReason, matchID: MatchRoomMatchID?)] { outputs.safety }

    var hostEventKinds: [String] {
        hostEvents.all.map { event in
            switch event {
            case .joined: return "joined"
            case .snapshot: return "snapshot"
            case .rejected: return "rejected"
            case .matchStarted: return "matchStarted"
            case .matchEnded: return "matchEnded"
            case .roomClosed: return "roomClosed"
            }
        }
    }
}

enum RoomRawPeerError: Error {
    /// 对端关闭了这条连接。
    case closed
    /// 等到超时还没有。
    case timeout
}

/// 测试用的原始对端：绕过传输层，自己经真实 TCP 收发房间帧，用来冒充、旁听与灌恶意字节。
final class RoomRawPeer {
    private let fd: Int32
    private var closed = false
    private var stream = MatchRoomFrameStream()
    private var inbox: [MatchRoomEvent] = []
    let endpoint: MatchRoomTransportEndpoint

    init?(endpoint: MatchRoomTransportEndpoint) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0, var address = SocketCompat.address(endpoint.host, port: endpoint.port) else {
            if fd >= 0 { SocketCompat.closeSocket(fd) }
            return nil
        }
        guard SocketCompat.connectSocket(fd, &address) == 0 else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        _ = SocketCompat.setReceiveTimeout(fd, seconds: 0, microseconds: 20_000)
        self.fd = fd
        self.endpoint = endpoint
    }

    deinit {
        if !closed { SocketCompat.closeSocket(fd) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        SocketCompat.shutdownReadWrite(fd)
        SocketCompat.closeSocket(fd)
    }

    /// 发一段原始字节。
    @discardableResult
    func send(_ data: Data) -> Bool { SocketCompat.sendAll(fd, data) }

    @discardableResult
    func send(_ command: MatchRoomCommand) -> Bool {
        guard let data = try? MatchRoomFrame.encode(.command(command)) else { return false }
        return send(data)
    }

    /// 丢掉还没取走的事件与缓冲的字节，从干净的状态开始观测。
    func discardBuffered() {
        inbox.removeAll()
        stream = MatchRoomFrameStream()
    }

    /// 读到下一条事件帧。对端关闭抛 closed；等到超时还没有抛 timeout。
    func nextEvent(timeout: TimeInterval) throws -> MatchRoomEvent {
        let deadline = Date().addingTimeInterval(timeout)
        if let first = inbox.first {
            inbox.removeFirst()
            return first
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let count = SocketCompat.receive(fd, &buffer, buffer.count)
            if count == 0 { throw RoomRawPeerError.closed }
            if count < 0 {
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { throw RoomRawPeerError.closed }
                continue
            }
            for step in stream.feed(Array(buffer[0 ..< count])) {
                if case .frame(let data) = step, case .success(.event(let event)) = MatchRoomFrame.decode(data) {
                    inbox.append(event)
                }
            }
            if let first = inbox.first {
                inbox.removeFirst()
                return first
            }
        }
        throw RoomRawPeerError.timeout
    }

    /// 在限时内把到达的字节全部读走，返回字节数；对端关闭返回 nil。
    func drain(timeout: TimeInterval) -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let count = SocketCompat.receive(fd, &buffer, buffer.count)
            if count == 0 { return nil }
            if count < 0 {
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { return nil }
                continue
            }
            total += count
        }
        return total
    }

    /// 等对端关闭这条连接（先到的字节照常读走）。
    func waitClosed(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let count = SocketCompat.receive(fd, &buffer, buffer.count)
            if count == 0 { return true }
            if count < 0 {
                let code = SocketCompat.lastError
                if !(SocketCompat.wouldBlock(code) || code == SocketCompat.eintr) { return true }
            }
        }
        return false
    }
}

/// 找一个种子：房主按它建出来的房间码带前导零。
/// 房主建房时先抽房间标识、再抽房间码，这里照同样的顺序问同一个随机源。
func roomWireSeedWithLeadingZeroCode() -> (seed: UInt64, code: MatchRoomCode) {
    for seed: UInt64 in 1...5000 {
        let source = roomWireRandom(seed)
        _ = source.roomID()
        let code = source.roomCode()
        if code.rawValue.first == "0" { return (seed, code) }
    }
    return (1, MatchRoomCode("000000")!)
}

// MARK: - 多节点端到端：发现 → 入房 → 站位 → 授权 → Ready → 开赛 → 阶段 → 中止 → 回大厅 → 关房

func matchRoomTransportEndToEndTests() {
    let timings = roomWireTimings
    let seeded = roomWireSeedWithLeadingZeroCode()
    let host = roomWireHost(seed: seeded.seed)
    var started: MatchRoomTransportEndpoint?
    do {
        started = try host.start()
    } catch {
        check(false, "the host starts on the loopback with an ephemeral port: \(error)")
        return
    }
    guard let endpoint = started else { return }
    defer { host.stop() }
    check(endpoint.host == "127.0.0.1" && endpoint.port != 0, "the host listens on 127.0.0.1 and an ephemeral port (\(endpoint))")

    // 开一间房：时间表压到最短合法值，比赛几秒内走完
    host.createRoom(name: "DS H")
    for (phase, seconds) in [(MatchRoomPhase.transition, 1), (.teleop, 2)] {
        host.setDuration(seconds, for: phase)
    }
    guard let code = host.roomCode, host.isHosting else {
        check(false, "the host opens a room")
        return
    }
    check(code.rawValue == seeded.code.rawValue && code.rawValue.first == "0",
          "the scenario's room code keeps its leading zero (\(code))")

    // 离线发现：成员不知道房主地址，只凭房间码问出来（这里经回环单播）
    let responder = MatchRoomDiscoveryResponder(configuration: .init(binding: .loopback, port: 0),
                                                 room: { host.advertisedRoom })
    var responderPort: UInt16 = 0
    do {
        responderPort = try responder.start().port
    } catch {
        check(false, "the discovery responder starts: \(error)")
        return
    }
    defer { responder.stop() }
    let request = MatchRoomDiscoveryRequest(roomCode: code, port: responderPort, binding: .loopback,
                                            unicastHosts: ["127.0.0.1"], broadcast: false, timeout: 0.8)
    let discovery = MatchRoomDiscoverySearch(request, random: roomWireRandom(0xD15C))
    discovery.onHit = { hit in check(hit.port == endpoint.port, "a hit is reported as soon as it arrives") }
    do {
        try discovery.start()
    } catch {
        check(false, "the discovery search starts: \(error)")
        return
    }
    let hits = discovery.wait()
    check(hits == [MatchRoomDiscoveryHit(roomCode: code, hostName: "DS H", address: "127.0.0.1", port: endpoint.port)],
          "discovery locates the host's room entry by code, leading zero and all (got \(hits))")

    // 三个真实成员入房
    let a = RoomWireMember("DS A", endpoint: hits.first?.endpoint ?? endpoint, seed: 11, timings: timings)
    let b = RoomWireMember("DS B", endpoint: hits.first?.endpoint ?? endpoint, seed: 12, timings: timings)
    let c = RoomWireMember("DS C", endpoint: hits.first?.endpoint ?? endpoint, seed: 13, timings: timings)
    let members = [a, b, c]
    for member in members { member.start() }
    defer { for member in members { member.stop() } }
    for member in members { member.transport.join(code: code, name: member.name) }
    check(roomWireWait(8) { members.allSatisfy { $0.transport.memberID != nil } },
          "three members join the room through real sockets")
    guard let aID = a.memberID, let bID = b.memberID, let cID = c.memberID else { return }
    check(Set([aID, bID, cID]).count == 3 && aID != .host && bID != .host && cID != .host,
          "each member gets its own member ID (\(aID) \(bID) \(cID))")
    // 成员端先发布状态，随后才把输出交出来：读到 memberID 不等于 .joined 已经送到，名册在后面的一帧里。两样都等。
    for member in members {
        check(roomWireWait(4) { member.localEvents.contains(.joined(member.memberID!)) },
              "\(member.name) is told it joined (\(member.localEvents))")
        check(roomWireWait(4) { member.transport.snapshot?.roomCode == code && member.transport.snapshot?.members.count == 4 },
              "\(member.name) adopts the authoritative roster with all four stations taken (\(String(describing: member.transport.snapshot)))")
    }
    check(host.peers.count == 3 && host.peers.allSatisfy { $0.memberID != nil },
          "the host has associated all three connections (\(host.peers))")

    // 站位分配：只有房主能改。挑两个当前没人用的站位，不猜入房时房主分到了哪里。
    guard let roster = host.snapshot?.members, roster.count == 4 else {
        check(false, "the roster lists the host and three members")
        return
    }
    let taken = Set(roster.map(\.station))
    let spare = AllianceStation.allCases.filter { !taken.contains($0) }
    guard spare.count >= 2 else {
        check(false, "the scenario leaves two stations free (taken: \(taken))")
        return
    }
    let stationA = spare[0], stationB = spare[1]
    host.assign(aID, to: stationA)
    host.assign(bID, to: stationB)
    check(roomWireWait(4) {
        members.allSatisfy { member in
            member.transport.snapshot?.members.first { $0.id == aID }?.station == stationA
                && member.transport.snapshot?.members.first { $0.id == bID }?.station == stationB
        }
    }, "station assignments reach every member")

    // 授权修改时长：只有拿到授权的成员改得了，全房间看到同一份时间表
    host.setEditGrant(true, for: aID, phase: .auto)
    check(roomWireWait(4) { a.transport.canEdit(.auto) && !a.transport.canEdit(.teleop) },
          "the edit grant reaches the member, scoped to the granted phase")
    a.transport.setDuration(1, for: .auto)
    check(roomWireWait(4) {
        host.snapshot?.schedule.autoSeconds == 1
            && members.allSatisfy { $0.transport.snapshot?.schedule.autoSeconds == 1 }
    }, "an authorized duration change updates the shared schedule everywhere")
    b.transport.setDuration(9, for: .teleop)
    check(roomWireWait(4) { b.localEvents.contains(.rejected(.notEditable)) } && host.snapshot?.schedule.teleopSeconds == 2,
          "a member without the grant cannot change the schedule")

    // Ready：C 不 Ready
    host.setReady(true)
    a.transport.setReady(true)
    b.transport.setReady(true)
    check(roomWireWait(4) {
        (host.snapshot?.members.allSatisfy { member in
            member.isReady == (member.id == .host || member.id == aID || member.id == bID)
        } ?? false) && host.canStart
    }, "Ready flags settle on the host and the start gate opens")

    // 同步开赛：Ready 的成员被武装，没 Ready 的不被拉进比赛
    for member in members { member.outputs.clear() }
    host.startMatch()
    check(roomWireWait(4) { a.transport.match?.id.rawValue == 1 && b.transport.match?.id.rawValue == 1 },
          "the Ready members are armed for the match")
    // .matchArmed 在状态之后才送到：等它，不在上一条等状态的检查后面直接读
    check(roomWireWait(4) {
        a.localEvents.contains { if case .matchArmed(_, let startIn) = $0 { return startIn > 0.3 && startIn <= 1.0 }; return false }
            && b.localEvents.contains { if case .matchArmed = $0 { return true }; return false }
    }, "both are armed for match 1 with the common start instant (a: \(a.localEvents), b: \(b.localEvents))")
    check(c.transport.match == nil && !c.localEvents.contains { if case .matchArmed = $0 { return true }; return false },
          "the member that was not Ready is not pulled into the match")

    // 阶段推进与自然结束：Auto 1 秒 → Transition 1 秒 → Teleop 2 秒
    check(roomWireWait(10) {
        b.localEvents.contains(.phaseChanged(roomMatch(1), .transition))
            && b.localEvents.contains(.phaseChanged(roomMatch(1), .teleop))
    }, "phases advance on the member's own clock: Auto, Transition, Teleop")
    check(roomWireWait(6) {
        a.localEvents.contains(.matchEnded(roomMatch(1), .completed))
            && b.localEvents.contains(.matchEnded(roomMatch(1), .completed))
            && a.transport.match == nil && b.transport.match == nil
    }, "the match ends naturally on schedule for the members")
    // 成员按自己的时钟收尾，房主按自己的周期推进收尾：两边差着不到一个周期，这里等房主自己收完。
    var hostEnded = false
    check(roomWireWait(4) {
        if case .finished(_, let reason)? = host.snapshot?.state {
            hostEnded = reason == .completed
            return hostEnded
        }
        return false
    }, "the host reports the first match as finished on its own schedule: \(String(describing: host.snapshot?.state))")

    // 回大厅、重新 Ready、再开一局，房主中止
    host.returnToLobby()
    check(roomWireWait(4) { members.allSatisfy { $0.transport.snapshot?.state.isLobby == true } },
          "returning to the lobby reaches everyone")
    host.setReady(true)
    a.transport.setReady(true)
    b.transport.setReady(true)
    // 等三份 Ready 都到了房主再开赛：开赛那一刻冻结 Ready 名单，早开一步就会漏人
    check(roomWireWait(4) {
        (host.snapshot?.members.allSatisfy { member in
            member.isReady == (member.id == .host || member.id == aID || member.id == bID)
        } ?? false) && host.canStart
    }, "Ready flags settle again before the second match")
    for member in members { member.outputs.clear() }
    host.startMatch()
    check(roomWireWait(4) { a.transport.match?.id.rawValue == 2 && b.transport.match?.id.rawValue == 2 },
          "the second match arms")
    _ = roomWireWait(4) { a.localEvents.contains(.matchStarted(roomMatch(2))) }
    let abortAt = Date()
    host.abortMatch()
    check(roomWireWait(4) {
        a.localEvents.contains(.matchEnded(roomMatch(2), .abortedByHost))
            && b.localEvents.contains(.matchEnded(roomMatch(2), .abortedByHost))
            && a.transport.match == nil
    }, "the host's abort ends the match for every participant")
    check(Date().timeIntervalSince(abortAt) < 4, "the abort reaches the members promptly, not on a timeout")
    check(c.localEvents.isEmpty, "the spectator hears nothing about the aborted match")

    // 回大厅，然后关房：成员立即失能并离开房间。
    // 关房这条路径的前提是三台成员都回到了房间里的 lobby：每台都采纳了回大厅的快照、人还在线，才清输出、再关房。
    // 原先只等 A：B / C 若还在处理上一帧、或者正在重连（整进程卡顿之后会这样，#356），关房帧就到不了它，
    // 之后读到的不是关房，而是失联。这里等的是前提，关房之后的三条断言一条不放松。
    host.returnToLobby()
    check(roomWireWait(4) {
        members.allSatisfy { $0.transport.stage == .inRoom && $0.transport.snapshot?.state.isLobby == true }
    }, "everyone is back in the lobby and still in the room before it closes (\(members.map { "\($0.name): \($0.transport.stage) \($0.transport.linkState) \(String(describing: $0.transport.snapshot?.state))" }))")
    for member in members { member.outputs.clear() }
    host.closeRoom()
    check(roomWireWait(4) { members.allSatisfy { $0.transport.stage == .entry } }, "closing the room empties it")
    // 回到入口的是状态；失能与关房两条输出随后才到，先等它们。
    // 失败时带上链路事件与收到的房主事件：分得清「房主真的静默了」还是「成员自己误判」（#356）。
    for member in members {
        check(roomWireWait(4) { member.localEvents.contains(.roomEnded(.closedByHost)) && !member.safetyEvents.isEmpty },
              "\(member.name) hears the close (safety: \(member.safetyEvents.map(\.reason)), local: \(member.localEvents), stage: \(member.transport.stage), link: \(member.transport.linkState), link events: \(member.linkEvents.all.suffix(8)), host events: \(member.hostEventKinds.suffix(12)))")
        check(member.safetyEvents.map(\.reason) == [.roomClosed],
              "\(member.name) is told to disable exactly once, when the room closes (got \(member.safetyEvents.map(\.reason)))")
        check(member.localEvents.contains(.roomEnded(.closedByHost)), "\(member.name) is told the room ended")
    }
    check(host.peers.isEmpty && !host.isHosting, "the host keeps no connection after closing the room")

    // 整场跑下来没有一次误报的房主失联
    // 关房帧由各条连接的写线程发完才收尾。成员听到关房的那一刻，写线程可能还没把句柄摘牌：等一等再数，上限不变
    check(roomWireWait(4) { host.resources.openSockets <= 1 }, "after the room closes only the listener is left open")

    // 收尾：全部停掉，套接字与线程放干净
    for member in members { member.stop() }
    responder.stop()
    host.stop()
    check(roomWireWaitIdle(host.resources) && roomWireWaitIdle(responder.resources),
          "the host and the responder release every socket and thread on stop")
    check(members.allSatisfy { roomWireWaitIdle($0.transport.resources) }, "every member releases its socket and thread on stop")
}

extension RoomRawPeer {
    /// 等到下一条满足条件的事件帧；周期性的快照会插在前面，读的时候跳过它们。
    func nextEvent(timeout: TimeInterval, where predicate: (MatchRoomEvent) -> Bool) throws -> MatchRoomEvent {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let event = try nextEvent(timeout: deadline.timeIntervalSinceNow)
            if predicate(event) { return event }
        }
        throw RoomRawPeerError.timeout
    }

    /// 等到下一条拒绝帧。
    func nextRejection(timeout: TimeInterval) throws -> MatchRoomEvent {
        try nextEvent(timeout: timeout) { if case .rejected = $0 { return true }; return false }
    }

    /// 在限时内把到达的事件全部读走（读到超时或对端关闭为止）。
    func collectEvents(timeout: TimeInterval) -> [MatchRoomEvent] {
        var events: [MatchRoomEvent] = []
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let event = try? nextEvent(timeout: deadline.timeIntervalSinceNow) else { break }
            events.append(event)
        }
        return events
    }
}

/// 断言一条读到的帧是回给某个成员、对应某个请求号、某种原因的拒绝。
func roomWireExpectRejection(_ result: MatchRoomEvent?, memberID: UInt32, requestID: UInt32,
                             _ reason: MatchRoomRejectReason, _ label: String) {
    guard case .rejected(_, let written, let request, let actual)? = result else {
        check(false, "\(label): expected a rejection, got \(String(describing: result))")
        return
    }
    check(written.rawValue == memberID && request == requestID && actual == reason,
          "\(label): the rejection names member \(memberID), request \(requestID) and \(reason) (got \(written) \(request) \(actual))")
}

// MARK: - 只回给当事人的帧：严格单播

func matchRoomTransportUnicastIsolationTests() {
    let host = roomWireHost()
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode else { return }
    let a = RoomWireMember("DS A", endpoint: endpoint, seed: 21)
    let b = RoomWireMember("DS B", endpoint: endpoint, seed: 22)
    defer { a.stop(); b.stop() }
    a.start()
    b.start()
    _ = a.join(code)
    _ = b.join(code)
    guard let aID = a.memberID, let bID = b.memberID else {
        check(false, "both members join")
        return
    }

    // 每个成员收到的入房确认只可能是回给它自己的：别人的确认带着别人的重连凭证，绝不能出现在这里。
    for (member, own) in [(a, aID), (b, bID)] {
        // onHostEvent 在状态之后才调用：先等这份确认送到
        check(roomWireWait(4) { member.hostEvents.all.contains { if case .joined = $0 { return true }; return false } },
              "\(member.name) receives its confirmation (host events so far: \(member.hostEventKinds))")
        let confirmations = member.hostEvents.all.filter { if case .joined = $0 { return true }; return false }
        check(confirmations.count == 1, "\(member.name) saw exactly one confirmation (got \(confirmations.count))")
        if case .joined(_, let written, let token, _, _)? = confirmations.first {
            check(written == own && token.rawValue != 0,
                  "\(member.name)'s confirmation is addressed to itself and carries its own token")
        }
    }

    // 旁听端：连上来但从不入房。给它好几个心跳周期：什么也收不到，连广播都没有。
    guard let bystander = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the bystander connects")
        return
    }
    defer { bystander.close() }
    let noise = bystander.drain(timeout: 1.0)
    check(noise == 0, "a connection that never joined receives nothing at all, not even broadcasts (\(noise ?? -1) bytes)")

    // 两个原始对端先后入房：后入房的那个的确认只能它自己收到，先入房的只看到一份快照。
    let pToken = MatchRoomResumeToken(rawValue: 0x1111_2222_3333_4444)
    let qToken = MatchRoomResumeToken(rawValue: 0x5555_6666_7777_8888)
    guard let p = RoomRawPeer(endpoint: endpoint), let q = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the raw peers connect")
        return
    }
    defer { p.close(); q.close() }
    p.send(.joinRoom(requestID: 1, roomCode: code, name: "DS P", resumeToken: pToken))
    let reply1 = try? p.nextEvent(timeout: 3)
    guard case .joined(_, let pID, let pEcho, 1, _)? = reply1 else {
        check(false, "the first raw peer is confirmed")
        return
    }
    check(pEcho == pToken, "the first raw peer's confirmation echoes its own token")
    p.discardBuffered()
    q.send(.joinRoom(requestID: 1, roomCode: code, name: "DS Q", resumeToken: qToken))
    let reply2 = try? q.nextEvent(timeout: 3)
    guard case .joined(_, let qID, let qEcho, 1, _)? = reply2 else {
        check(false, "the second raw peer is confirmed")
        return
    }
    check(qEcho == qToken && qID != pID, "the second raw peer's confirmation echoes its own token and names a new member")
    let seenByP = p.collectEvents(timeout: 1.0)
    check(!seenByP.isEmpty, "the first raw peer does keep receiving broadcasts")
    check(seenByP.allSatisfy { if case .snapshot = $0 { return true }; return false },
          "while another member joins, an already-joined member sees only snapshots — never that member's confirmation (\(seenByP.map { roomEventKind($0) }))")
    check(seenByP.allSatisfy { event in
        roomEventFrame(event).range(of: Data(roomU64Bytes(qToken.rawValue))) == nil
    }, "the other member's resume token never appears on anyone else's connection")
    for (member, own) in [(a, aID), (b, bID)] {
        check(member.hostEvents.all.allSatisfy { event in
            switch event {
            case .joined(_, let written, _, _, _): return written == own
            default: return true
            }
        }, "\(member.name) never receives the raw peers' confirmations")
    }

    // 回给在册成员的拒绝只走它自己的连接。
    a.transport.setDuration(5, for: .auto)
    check(roomWireWait(4) { a.localEvents.contains(.rejected(.notEditable)) }, "the unauthorized change is rejected")
    check(a.hostEvents.all.contains { if case .rejected(_, let written, _, .notEditable) = $0 { return written == aID }; return false },
          "the rejection reaches a addressed to a's member ID")
    check(!b.hostEvents.all.contains { if case .rejected = $0 { return true }; return false },
          "b never hears about a's rejection")
    check(bystander.drain(timeout: 0.5) == 0, "the bystander still receives nothing, rejections included")

    // 入房被拒：码不对的陌生对端只在自己那条连接上收到拒绝。
    let strangerCode = MatchRoomCode(code.rawValue == "000000" ? "000001" : "000000")!
    guard let stranger = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the stranger connects")
        return
    }
    defer { stranger.close() }
    stranger.send(.joinRoom(requestID: 9, roomCode: strangerCode, name: "DS X", resumeToken: MatchRoomResumeToken(rawValue: 9)))
    let rejection = try? stranger.nextRejection(timeout: 3)
    roomWireExpectRejection(rejection, memberID: 0, requestID: 9, .roomNotFound, "a join with the wrong code")
    check(!b.hostEvents.all.contains { if case .rejected(_, _, 9, _) = $0 { return true }; return false },
          "the stranger's rejection stays on the stranger's connection")
    check(bystander.drain(timeout: 0.5) == 0, "the bystander receives nothing through all of it")
    check(host.snapshot?.members.count == 5 && host.snapshot?.members.contains { $0.name == "DS X" } == false,
          "the rejected stranger never shows up in the room (roster: \(host.snapshot?.members.map(\.name) ?? []))")
}

func roomEventKind(_ event: MatchRoomEvent) -> String {
    switch event {
    case .joined: return "joined"
    case .snapshot: return "snapshot"
    case .rejected: return "rejected"
    case .matchStarted: return "matchStarted"
    case .matchEnded: return "matchEnded"
    case .roomClosed: return "roomClosed"
    }
}

func roomU64Bytes(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) }
}

// MARK: - 来源 → 成员映射：只在房主确认之后建立，离房 / 关房 / 到期即清

func matchRoomTransportSourceMappingTests() {
    let host = roomWireHost()
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode, let room = host.roomID else { return }
    let a = RoomWireMember("DS A", endpoint: endpoint, seed: 41)
    let b = RoomWireMember("DS B", endpoint: endpoint, seed: 42)
    defer { a.stop(); b.stop() }
    a.start()
    b.start()
    _ = a.join(code)
    _ = b.join(code)
    guard let aID = a.memberID, let bID = b.memberID else {
        check(false, "both members join")
        return
    }
    let lobby = host.snapshot

    // 1. 没关联到成员的连接伪造成员号：房主一律按「不是成员」拒绝，房间状态不变。
    guard let u = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the unassociated peer connects")
        return
    }
    defer { u.close() }
    u.send(.setReady(roomID: room, memberID: aID, requestID: 71, ready: true))
    roomWireExpectRejection(try? u.nextRejection(timeout: 3), memberID: 0, requestID: 71, .notAMember,
                            "an unassociated connection claiming a member's ID")
    u.send(.startMatch(roomID: room, memberID: .host, requestID: 72))
    roomWireExpectRejection(try? u.nextRejection(timeout: 3), memberID: 0, requestID: 72, .notAMember,
                            "an unassociated connection claiming to be the host")
    u.send(.heartbeat(roomID: room, memberID: aID))
    if let reply = try? u.nextEvent(timeout: 0.6) {
        check(false, "a forged heartbeat from an unassociated connection gets no reply (got \(reply))")
    } else {
        check(true, "a forged heartbeat from an unassociated connection gets no reply")
    }
    check(host.snapshot == lobby, "none of the forged commands moved the room")
    check(host.peers.first { $0.memberID == aID } != nil && host.peers.contains { $0.memberID == nil },
          "a's association is intact and the forger stays unassociated (\(host.peers))")

    // 2. 在册成员 P 用自己的连接冒充 B 或房主：一律按「不是成员」拒绝。
    let pToken = MatchRoomResumeToken(rawValue: 0x2222_2222_2222_2222)
    guard let p = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the impersonator connects")
        return
    }
    defer { p.close() }
    p.send(.joinRoom(requestID: 1, roomCode: code, name: "DS P", resumeToken: pToken))
    let reply3 = try? p.nextEvent(timeout: 3)
    guard case .joined(_, let pID, _, 1, _)? = reply3 else {
        check(false, "the impersonator joins first")
        return
    }
    p.discardBuffered()
    let forgeries: [(MatchRoomCommand, MatchRoomMemberID, MatchRoomRejectReason, String)] = [
        (.setReady(roomID: room, memberID: bID, requestID: 81, ready: true), pID, .notAMember, "setting b's Ready for b"),
        (.startMatch(roomID: room, memberID: .host, requestID: 82), pID, .notAMember, "starting the match as the host"),
        (.assignStation(roomID: room, memberID: .host, requestID: 83, target: pID, station: .red1), pID, .notAMember,
         "assigning a station as the host"),
        (.setEditGrant(roomID: room, memberID: bID, requestID: 84, target: pID, phase: .auto, allowed: true), pID, .notAMember,
         "granting itself edit rights in b's name"),
        (.closeRoom(roomID: room, memberID: .host, requestID: 85), pID, .notAMember, "closing the room as the host"),
        (.setDuration(roomID: room, memberID: pID, requestID: 86, phase: .auto, seconds: 5), pID, .notEditable,
         "changing a duration without a grant"),
        (.startMatch(roomID: room, memberID: pID, requestID: 87), pID, .forbidden, "starting the match as itself"),
    ]
    for (command, written, reason, label) in forgeries {
        p.send(command)
        let answer = try? p.nextRejection(timeout: 3)
        roomWireExpectRejection(answer, memberID: written.rawValue, requestID: command.requestID ?? 0, reason, label)
    }
    check(host.isHosting && host.snapshot?.state.isLobby == true && !host.canStart
          && host.snapshot?.schedule == lobby?.schedule,
          "the room is exactly as it was before the impersonation attempts")
    check(a.transport.isReady == false && b.transport.isReady == false, "nobody's Ready was changed behind their back")
    check(a.safetyEvents.isEmpty && b.safetyEvents.isEmpty, "the impersonation attempts raise no safety event on the members")

    // 3. 同一个身份从新连接接回：旧连接让位并关闭，同一身份同一时刻只认一条连接。
    guard let p2 = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the returning peer connects")
        return
    }
    defer { p2.close() }
    p2.send(.joinRoom(requestID: 2, roomCode: code, name: "DS P", resumeToken: pToken))
    let reply5 = try? p2.nextEvent(timeout: 3)
    guard case .joined(_, let again, _, 2, _)? = reply5, again == pID else {
        check(false, "the same token on a new connection is confirmed with the same identity")
        return
    }
    check(p.waitClosed(timeout: 3), "the old connection of that identity is closed")
    check(host.peers.filter { $0.memberID == pID }.count == 1, "exactly one connection stands for that member (\(host.peers))")

    // 4. 离房：映射清除。旧身份从新连接再来，既冒充不了，也接不回来。
    p2.send(.leaveRoom(roomID: room, memberID: pID, requestID: 3))
    check(p2.waitClosed(timeout: 3), "the host closes the connection of a member that left")
    check(!host.peers.contains { $0.memberID == pID } && host.snapshot?.members.contains { $0.id == pID } == false,
          "the departed member is gone from the association table and the roster")
    guard let ghost = RoomRawPeer(endpoint: endpoint) else {
        check(false, "the ghost connects")
        return
    }
    defer { ghost.close() }
    ghost.send(.setReady(roomID: room, memberID: pID, requestID: 91, ready: true))
    roomWireExpectRejection(try? ghost.nextRejection(timeout: 3), memberID: 0, requestID: 91, .notAMember,
                            "a departed member's ID on a new connection")
    ghost.send(.rejoinRoom(requestID: 4, roomCode: code, resumeToken: pToken))
    roomWireExpectRejection(try? ghost.nextRejection(timeout: 3), memberID: 0, requestID: 4, .unknownResumeToken,
                            "rejoining after leaving")

    // 5. 关房：全部关联作废，成员立即失能并离开房间。
    for member in [a, b] { member.outputs.clear() }
    host.closeRoom()
    check(roomWireWait(4) { a.transport.stage == .entry && b.transport.stage == .entry }, "closing the room empties it")
    check(roomWireWait(4) { host.peers.allSatisfy { $0.memberID == nil } },
          "the host drops every association when the room closes (left: \(host.peers))")
    for member in [a, b] {
        // 回到入口的是状态；失能那条输出随后才到，先等它
        check(roomWireWait(4) { !member.safetyEvents.isEmpty },
              "\(member.name) hears the close (got \(member.safetyEvents.map(\.reason)))")
        check(member.safetyEvents.map(\.reason) == [.roomClosed],
              "\(member.name) is told to disable once, for the room closing (got \(member.safetyEvents.map(\.reason)))")
    }
    ghost.send(.joinRoom(requestID: 5, roomCode: code, name: "DS G", resumeToken: MatchRoomResumeToken(rawValue: 5)))
    roomWireExpectRejection(try? ghost.nextRejection(timeout: 3), memberID: 0, requestID: 5, .notHosting,
                            "joining after the room closed")

    // 6. 身份保留到期：一直不心跳的连接先被判失联（它的命令不再算数），到期后连接被关掉。
    var quick = roomWireTimings
    quick.heartbeatInterval = 0.2
    quick.memberTimeout = 0.6
    quick.hostTimeout = 0.6
    quick.reservationRetention = 1.0
    let quickHost = roomWireHost(seed: 0x5171, timings: quick)
    guard let quickEndpoint = try? quickHost.start() else {
        check(false, "the second host starts")
        return
    }
    defer { quickHost.stop() }
    quickHost.createRoom(name: "DS Q")
    guard let quickCode = quickHost.roomCode, let quickRoom = quickHost.roomID,
          let s = RoomRawPeer(endpoint: quickEndpoint) else {
        check(false, "the silent peer connects")
        return
    }
    defer { s.close() }
    let sToken = MatchRoomResumeToken(rawValue: 0x3333_3333_3333_3333)
    s.send(.joinRoom(requestID: 1, roomCode: quickCode, name: "DS S", resumeToken: sToken))
    let reply4 = try? s.nextEvent(timeout: 3)
    guard case .joined(_, let sID, _, 1, _)? = reply4 else {
        check(false, "the silent peer joins")
        return
    }
    check(roomWireWait(3) { quickHost.snapshot?.members.first { $0.id == sID }?.isConnected == false },
          "a member that stops heartbeating is marked disconnected")
    s.send(.setReady(roomID: quickRoom, memberID: sID, requestID: 2, ready: true))
    roomWireExpectRejection(try? s.nextRejection(timeout: 3), memberID: sID.rawValue, requestID: 2, .notAMember,
                            "a disconnected member acting on its old association")
    check(s.waitClosed(timeout: 5), "when the reservation expires the host closes the stale connection")
    check(roomWireWait(2) { !quickHost.peers.contains { $0.memberID == sID } },
          "the expired identity is gone from the association table")
}

// MARK: - 明确断链：不等心跳超时，立刻失能；恢复后以原身份重连

func matchRoomTransportLinkLostTests() {
    // 把心跳超时拉长到 5 秒：这样「一秒内就失能」只可能来自传输层的明确断链，不可能是超时。
    var timings = roomWireTimings
    timings.hostTimeout = 5
    timings.roomLostTimeout = 12
    let host = roomWireHost(timings: timings)
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    host.setDuration(10, for: .teleop)
    guard let code = host.roomCode else { return }
    let a = RoomWireMember("DS A", endpoint: endpoint, seed: 51, timings: timings)
    let b = RoomWireMember("DS B", endpoint: endpoint, seed: 52, timings: timings)
    defer { a.stop(); b.stop() }
    a.start()
    b.start()
    _ = a.join(code)
    _ = b.join(code)
    guard let aID = a.memberID else { return }
    host.setReady(true)
    a.transport.setReady(true)
    check(roomWireWait(4) { host.snapshot?.members.allSatisfy { $0.isReady == ($0.id == .host || $0.id == aID) } ?? false },
          "the host and a are Ready")
    host.startMatch()
    check(roomWireWait(5) { a.localEvents.contains(.matchStarted(roomMatch(1))) && a.transport.match != nil },
          "a is running the match")

    // 显式断链（接口掉线、睡眠唤醒后换网）：本机此刻正在比赛。
    a.outputs.clear()
    b.outputs.clear()
    let dropped = Date()
    a.transport.dropLink()
    // 界取心跳超时的一半：超时路径至少 5 秒才可能走到这里，半个超时之内到了，就只可能是传输层的明确断链。
    // 慢的 CI 机器上线程调度会拖慢几十到几百毫秒，不影响这个区分。
    let lost = roomWireWait(timings.hostTimeout / 2) {
        a.safetyEvents.map(\.reason) == [.hostLost] && a.localEvents.contains(.hostLost)
    }
    let lostAt = Date()
    check(lost, "an explicit link drop immediately disables and aborts")
    check(lost && lostAt.timeIntervalSince(dropped) < timings.hostTimeout / 2,
          "that took \(Int((lostAt.timeIntervalSince(dropped)) * 1000)) ms end to end — under half of the \(Int(timings.hostTimeout * 1000)) ms heartbeat timeout")
    check(a.safetyEvents.first?.matchID == roomMatch(1), "the disable names the match that was running")
    check(b.safetyEvents.isEmpty, "the other member's link is untouched")

    // 自动重连：以原身份接回，保持未 Ready，不补入进行中的局次。
    check(roomWireWait(8) { a.transport.stage == .inRoom && a.memberID == aID },
          "the member reconnects on its own and comes back with its original identity")
    check(roomWireWait(4) { a.localEvents.contains(.reattached) }, "it is told it reattached (\(a.localEvents))")
    check(a.safetyEvents.map(\.reason) == [.hostLost], "coming back raises no further safety event")
    check(!a.transport.isReady && a.transport.match == nil && a.transport.currentPhase == nil,
          "after reconnecting it is not Ready and is not folded back into the running match")
    check(a.transport.snapshot?.members.first { $0.id == aID }?.isConnected == true,
          "the host lists it as connected again")
    check(roomWireWait(4) { host.snapshot?.state.match?.participants.contains { $0.id == aID } == false },
          "the host takes it out of the running match's participant list")
    check(host.peers.contains { $0.memberID == aID }, "the new connection is associated with the same member")

    // 房主停机：先关房再停。成员收到的是「房间关闭」而不是「房主失联」，同样当场失能，不等超时。
    a.outputs.clear()
    b.outputs.clear()
    let stopped = Date()
    host.stop()
    // 两个成员并行计时：各自必须在心跳超时之前听到关房，谁也不用等谁
    var roomClosedHeardAt: [String: Date] = [:]
    let limit = timings.hostTimeout - 1
    _ = roomWireWait(limit) {
        for member in [a, b] where roomClosedHeardAt[member.name] == nil {
            if member.safetyEvents.map(\.reason) == [.roomClosed] && member.transport.stage == .entry {
                roomClosedHeardAt[member.name] = Date()
            }
        }
        return roomClosedHeardAt.count == 2
    }
    for member in [a, b] {
        let taken = roomClosedHeardAt[member.name].map { Int($0.timeIntervalSince(stopped) * 1000) }
        check(taken.map { Double($0) / 1000 < limit } ?? false,
              "\(member.name) is disabled and leaves the room when the host shuts down, well before the heartbeat timeout (took \(taken.map(String.init) ?? "nothing") ms)")
    }
    a.stop()
    b.stop()
    check(roomWireWaitIdle(a.transport.resources) && roomWireWaitIdle(b.transport.resources) && roomWireWaitIdle(host.resources),
          "everything is released once both sides stop")

    // 房主「崩溃」：对端直接断掉连接，既不关房也不发任何帧。这正是心跳超时想兜底的那种断链——
    // 传输层从内核得知连接已断，当场就报，成员用不着等那 5 秒。
    guard let crashHost = RoomCrashHost(holdOpen: 1.0, seed: 0xC7A5, timings: timings),
          let crashEndpoint = crashHost.endpoint, let crashCode = crashHost.roomCode else {
        check(false, "the crashing host starts")
        return
    }
    defer { crashHost.stop() }
    let c = RoomWireMember("DS C", endpoint: crashEndpoint, seed: 53, timings: timings)
    defer { c.stop() }
    c.start()
    let joinedAt = Date()
    check(c.join(crashCode), "the member joins the host that is about to crash")
    check(roomWireWait(5) { crashHost.crashes >= 1 }, "the host closes the connection without closing the room")
    let heard = roomWireWait(3) { c.safetyEvents.map(\.reason) == [.hostLost] && c.localEvents.contains(.hostLost) }
    let heardAt = Date()
    check(heard, "the peer closing the connection disables the member at once")
    // 房主接通后保持 1 秒才断；断开到失能必须远小于 5 秒的心跳超时
    check(heard && heardAt.timeIntervalSince(joinedAt) < 1.0 + timings.hostTimeout / 2,
          "the disable followed the crash within moments (\(Int((heardAt.timeIntervalSince(joinedAt)) * 1000)) ms after joining, crash included)")
    check(c.safetyEvents.first?.matchID == nil, "the member was not in a match, so the disable carries no match ID")

    // 房主回来（同一个监听）：成员以原身份重新接回，保持未 Ready。
    check(roomWireWait(8) { c.localEvents.contains(.reattached) && c.transport.stage == .inRoom },
          "the member reconnects on its own after the crash and reattaches")
    check(!c.transport.isReady && c.transport.match == nil && c.transport.snapshot?.members.count == 2,
          "it comes back as its old self, not Ready, not in a match")
    c.stop()
    crashHost.stop()
    check(roomWireWaitIdle(c.transport.resources), "the member releases its socket and thread")
}

/// 会「崩溃」的房主：拿纯核心状态机当房主，把一条连接保持一阵之后突然断掉——不关房，也不发任何帧。
final class RoomCrashHost: @unchecked Sendable {
    private let fd: Int32
    private let holdOpen: TimeInterval
    private let condition = NSCondition()
    private var running = true
    private var finished = false
    private var crashCount = 0
    private var room: MatchRoomHost
    private(set) var endpoint: MatchRoomTransportEndpoint?

    init?(holdOpen: TimeInterval, seed: UInt64, timings: MatchRoomTimings) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        SocketCompat.setReuseAddress(fd)
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, SocketCompat.listenSocket(fd, backlog: 4) == 0 else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        guard var named = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &named), port: SocketCompat.port(of: named))
        self.fd = fd
        self.holdOpen = holdOpen
        var opened = MatchRoomHost(random: roomWireRandom(seed), clock: MatchRoomSystemClock(), timings: timings)
        opened.createRoom(name: "DS C")
        room = opened
        let thread = Thread { [self] in loop() }
        thread.name = "MatchSticksTests.RoomCrashHost"
        thread.start()
    }

    var roomCode: MatchRoomCode? {
        condition.lock()
        defer { condition.unlock() }
        return room.roomCode
    }

    /// 断过几条连接。
    var crashes: Int {
        condition.lock()
        defer { condition.unlock() }
        return crashCount
    }

    private func loop() {
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { break }
            guard SocketCompat.waitReadable(fd, timeoutMs: 50) else { continue }
            let client = SocketCompat.acceptSocket(fd)
            guard client >= 0 else { continue }
            _ = SocketCompat.setReceiveTimeout(client, seconds: 0, microseconds: 20_000)
            serve(client)
            // 「崩溃」：直接断掉这条连接
            SocketCompat.shutdownReadWrite(client)
            SocketCompat.closeSocket(client)
            condition.lock()
            crashCount += 1
            condition.unlock()
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// 收命令，把状态机要发的帧原样写回去。来源一律按未关联交给房主。
    private func serve(_ client: Int32) {
        let deadline = Date().addingTimeInterval(holdOpen)
        var stream = MatchRoomFrameStream()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            guard SocketCompat.waitReadable(client, timeoutMs: 50) else { continue }
            let count = SocketCompat.receive(client, &buffer, buffer.count)
            if count <= 0 { return }
            for step in stream.feed(Array(buffer[0 ..< count])) {
                guard case .frame(let data) = step, case .success(.command(let command)) = MatchRoomFrame.decode(data) else { continue }
                condition.lock()
                let outputs = room.receive(command, from: .unassociated, at: nil)
                condition.unlock()
                for output in outputs {
                    if case .transmit(.event(let event)) = output, let frame = try? MatchRoomFrame.encode(.event(event)) {
                        _ = SocketCompat.sendAll(client, frame)
                    }
                }
            }
        }
    }

    func stop() {
        condition.lock()
        running = false
        condition.unlock()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            condition.lock()
            let done = finished
            condition.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // 等循环线程退出之后才关监听套接字
        SocketCompat.closeSocket(fd)
    }
}

// MARK: - 恶意与畸形网络流：灌向房主

func matchRoomTransportHostileStreamTests() {
    let before = roomWireOpenDescriptors()
    var limits = MatchRoomTransportLimits()
    limits.frameCompletionTimeout = 0.6
    let host = roomWireHost(limits: limits)
    let hostEvents = RoomLog<MatchRoomTransportEvent>()
    host.onEvent = { [hostEvents] in hostEvents.append($0) }
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode, let room = host.roomID else { return }
    let a = RoomWireMember("DS A", endpoint: endpoint, seed: 61)
    defer { a.stop() }
    a.start()
    check(a.join(code), "a legitimate member joins")

    let heartbeat = Data((try? MatchRoomFrame.encode(.command(.heartbeat(roomID: room, memberID: .host)))) ?? Data())
    check(heartbeat.count == 26, "the probe frame encodes")

    /// 灌一段字节：房主必须关掉这条连接。
    func attack(_ label: String, _ body: (RoomRawPeer) -> Void) {
        guard let peer = RoomRawPeer(endpoint: endpoint) else {
            check(false, "\(label): connects")
            return
        }
        body(peer)
        let closed = peer.waitClosed(timeout: 5)
        check(closed, "\(label): the host closes the connection")
        peer.close()
    }

    // 超长帧：帧头声明 64 KiB 负载。读到帧头就断开，负载一个字节都不读。
    attack("an oversized frame") { peer in
        peer.send(Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x05, 0x00, 0xFF, 0xFF]))
    }
    // 刚好比上限多一个字节
    attack("a frame one byte over the limit") { peer in
        peer.send(Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x05, 0x00, 0x03, 0xF3]))
    }
    // 错版本
    attack("a frame with an unknown version") { peer in
        var frame = heartbeat
        frame[4] = 9
        peer.send(frame)
    }
    // 损坏 CRC
    attack("a frame with a corrupted checksum") { peer in
        var frame = heartbeat
        frame[frame.count - 1] ^= 0x80
        peer.send(frame)
    }
    // 垃圾字节
    attack("4 KiB of junk") { peer in peer.send(Data(repeating: 0xFF, count: 4096)) }
    // 半帧之后不动了
    attack("half a frame, then silence") { peer in peer.send(heartbeat.prefix(5)) }
    // 慢速滴灌：一个字节一个字节地拖，拖不过半帧时限
    attack("a byte at a time, slower than the frame timeout") { peer in
        for byte in heartbeat.prefix(9) {
            peer.send(Data([byte]))
            Thread.sleep(forTimeInterval: 0.12)
        }
    }
    // 成员 → 房主的方向上出现了事件帧
    attack("an event frame toward the host") { peer in
        let header = MatchRoomEventHeader(roomID: room, revision: 1, hostNowMs: 1, audience: .broadcast)
        if let snapshot = host.snapshot, let frame = try? MatchRoomFrame.encode(.event(.snapshot(header: header, value: snapshot))) {
            peer.send(frame)
        }
    }
    // 好帧后面跟垃圾：好帧照常处理，然后断开
    attack("a valid frame followed by junk") { peer in
        peer.send(.joinRoom(requestID: 1, roomCode: code, name: "DS X", resumeToken: MatchRoomResumeToken(rawValue: 0x4444)))
        peer.send(Data(repeating: 0xFF, count: 100))
    }
    check(roomWireWait(4) { host.snapshot?.members.contains { $0.name == "DS X" } == true },
          "the valid frame ahead of the junk was still processed")

    // 房主没有被打垮：合法成员照常收帧，房间还在，事件都记下了。
    let seen = a.hostEvents.all.count
    check(roomWireWait(4) { a.hostEvents.all.count > seen }, "the legitimate member keeps receiving frames throughout")
    check(host.isRunning && host.isHosting && a.transport.stage == .inRoom && a.safetyEvents.isEmpty,
          "the host stays up and the legitimate member never loses the room")
    let kinds = hostEvents.all
    let sawViolation = kinds.contains { if case .frameStreamViolation = $0 { return true }; return false }
    let sawBadFrame = kinds.contains { if case .frameRejected = $0 { return true }; return false }
    let sawEvent = kinds.contains { if case .eventFromPeer = $0 { return true }; return false }
    let sawOversized = kinds.contains(where: { event in
        if case .frameStreamViolation(_, .oversized(let declared)) = event { return declared == 65_535 }
        return false
    })
    let sawEncodeFailure = kinds.contains { if case .encodeFailed = $0 { return true }; return false }
    check(sawViolation && sawBadFrame && sawEvent,
          "the host records stream violations, bad frames and the event frame for diagnosis")
    check(sawOversized, "the oversized frame is reported with the declared length")
    check(!sawEncodeFailure, "the room core never refused to encode its own message")
    check(roomWireWait(6) { host.peers.count == 1 && host.peers.first?.memberID == a.memberID },
          "once the attack connections are gone only the legitimate one is left (\(host.peers))")

    // 连接上限与入房时限：护栏压小的另一台房主。
    var tight = MatchRoomTransportLimits()
    tight.maxConnections = 6
    tight.maxHandshaking = 2
    tight.handshakeTimeout = 0.6
    let tightHost = roomWireHost(seed: 0x7167, limits: tight)
    guard let tightEndpoint = try? tightHost.start() else {
        check(false, "the tight host starts")
        return
    }
    defer { tightHost.stop() }
    tightHost.createRoom(name: "DS T")
    guard let tightCode = tightHost.roomCode else { return }
    var mob: [RoomRawPeer] = []
    for _ in 0..<5 {
        if let peer = RoomRawPeer(endpoint: tightEndpoint) { mob.append(peer) }
    }
    check(mob.count == 5, "five raw connections reach the tight host")
    // 未关联的连接最多留两条：多出来的关掉
    check(roomWireWait(4) { tightHost.peers.count <= 2 && tightHost.peers.allSatisfy { $0.memberID == nil } },
          "no more than two unassociated connections are kept (\(tightHost.peers))")
    // 一直不入房的，到时限就关
    for peer in mob {
        check(peer.waitClosed(timeout: 5), "a connection that never joins is closed")
    }
    mob.removeAll()
    check(roomWireWait(4) { tightHost.peers.isEmpty }, "the tight host is left with no connections")
    // 被这样挤过之后，合法成员照常入房
    let late = RoomWireMember("DS L", endpoint: tightEndpoint, seed: 62)
    defer { late.stop() }
    late.start()
    check(late.join(tightCode), "a legitimate member still joins after the flood")

    a.stop()
    late.stop()
    tightHost.stop()
    host.stop()
    check(roomWireWaitIdle(host.resources) && roomWireWaitIdle(tightHost.resources)
          && roomWireWaitIdle(a.transport.resources) && roomWireWaitIdle(late.transport.resources),
          "the hosts and members release every socket and thread")
    // 独立复核：进程打开的描述符数回到起点附近。Windows 没有可移植的数法，只看传输层自己的记账。
    if let before, let after = roomWireOpenDescriptors() {
        check(after <= before + 3, "no descriptor leaked through the hostile streams (before \(before), after \(after))")
    }
}

// MARK: - 恶意与畸形网络流：假冒房主灌向成员

/// 假房主：在回环上监听，每接到一条连接就按脚本发点什么，然后关掉。
final class RoomFakeHost: @unchecked Sendable {
    private let fd: Int32
    private let script: (Int32, Int) -> Void
    private let condition = NSCondition()
    private var running = true
    private var finished = false
    private var count = 0
    private(set) var endpoint: MatchRoomTransportEndpoint?

    init?(script: @escaping (Int32, Int) -> Void) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        SocketCompat.setReuseAddress(fd)
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, SocketCompat.listenSocket(fd, backlog: 4) == 0 else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        guard var named = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &named), port: SocketCompat.port(of: named))
        self.fd = fd
        self.script = script
        let thread = Thread { [self] in loop() }
        thread.name = "MatchSticksTests.RoomFakeHost"
        thread.start()
    }

    /// 接到过几条连接。
    var accepted: Int {
        condition.lock()
        defer { condition.unlock() }
        return count
    }

    private func loop() {
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { break }
            guard SocketCompat.waitReadable(fd, timeoutMs: 50) else { continue }
            let client = SocketCompat.acceptSocket(fd)
            guard client >= 0 else { continue }
            _ = SocketCompat.setReceiveTimeout(client, seconds: 0, microseconds: 20_000)
            condition.lock()
            count += 1
            let ordinal = count
            condition.unlock()
            script(client, ordinal)
            // 脚本跑完先把连接攥一小会儿，顺手读走对方发来的字节：带着没读的数据关连接，内核发的是 RST 而不是 FIN。
            // Windows 上 RST 可能抢在成员读到脚本发出的字节之前，成员看到的就是「连接被重置」，不再是字节本身的问题。
            // 对端先关了就立刻结束，不会白等。
            let hold = Date().addingTimeInterval(1.0)
            var drain = [UInt8](repeating: 0, count: 4096)
            while Date() < hold {
                if !SocketCompat.waitReadable(client, timeoutMs: 50) { continue }
                if SocketCompat.receive(client, &drain, drain.count) <= 0 { break }
            }
            SocketCompat.shutdownReadWrite(client)
            SocketCompat.closeSocket(client)
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    func stop() {
        condition.lock()
        running = false
        condition.unlock()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            condition.lock()
            let done = finished
            condition.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // 等循环线程自己退出之后才关监听套接字：它不会再碰这个描述符
        SocketCompat.closeSocket(fd)
    }
}

func matchRoomTransportHostileHostTests() {
    // 拿一间真的房间状态去拼帧，但从不发入房确认：成员不该被「看起来很像」的房主骗进去。
    let realHost = MatchRoomHost(random: roomWireRandom(0xFA2E), clock: MatchRoomLoopbackClock(), timings: roomWireTimings)
    var hostState = realHost
    hostState.createRoom(name: "DS H", at: 0)
    guard let code = hostState.roomCode else { return }
    var snapshotFrame = Data()
    for output in hostState.poll(at: 0.5) {
        if case .transmit(.event(let event)) = output, let data = try? MatchRoomFrame.encode(.event(event)) {
            snapshotFrame = data
        }
    }
    check(snapshotFrame.count > 14, "the fake host has a real snapshot frame to send")
    var corrupted = snapshotFrame
    corrupted[corrupted.count - 5] ^= 0x01
    var generator = MatchRoomSeededGenerator(seed: 0xBAD5_1DEA)
    let junk = Data((0..<300).map { _ in UInt8(truncatingIfNeeded: generator.next()) })
    let commandFrame = Data((try? MatchRoomFrame.encode(.command(.startMatch(roomID: hostState.roomID ?? MatchRoomID(rawValue: 1),
                                                                             memberID: .host, requestID: 1)))) ?? Data())

    var timings = roomWireTimings
    timings.joinTimeout = 1
    /// 一个场景：假房主按脚本行动，成员最终放弃入房。
    func scenario(_ label: String, script: @escaping (Int32, Int) -> Void, verify: (RoomWireMember) -> Void = { _ in }) {
        guard let fake = RoomFakeHost(script: script), let endpoint = fake.endpoint else {
            check(false, "\(label): the fake host starts")
            return
        }
        defer { fake.stop() }
        let member = RoomWireMember("DS A", endpoint: endpoint, seed: 71, timings: timings)
        member.start()
        member.transport.join(code: code, name: "DS A")
        check(roomWireWait(10) {
            member.transport.stage == .entry && member.localEvents.contains(.joinFailed(.noResponse))
        }, "\(label): the member gives up with no response and returns to the entry")
        check(member.transport.memberID == nil && member.transport.snapshot == nil && member.transport.roomID == nil,
              "\(label): the member never adopted an identity or a room")
        check(member.safetyEvents.isEmpty, "\(label): nothing was adopted, so nothing is disabled")
        verify(member)
        member.stop()
        check(roomWireWaitIdle(member.resources), "\(label): the member releases its socket and thread")
    }

    scenario("garbage from a fake host", script: { fd, _ in _ = SocketCompat.sendAll(fd, junk) }) { member in
        check(member.linkEvents.all.contains { if case .linkDown(.frameStreamViolation) = $0 { return true }; return false },
              "the link is dropped as a frame stream violation")
    }
    scenario("a valid snapshot with a corrupted checksum", script: { fd, _ in _ = SocketCompat.sendAll(fd, corrupted) }) { member in
        check(member.localEvents.contains(.frameRejected(.checksumMismatch)),
              "the bad frame is reported and does not count as the host being alive")
    }
    scenario("a command frame from the host side", script: { fd, _ in _ = SocketCompat.sendAll(fd, commandFrame) }) { member in
        check(member.linkEvents.all.contains { if case .linkDown(.commandFromHost) = $0 { return true }; return false },
              "a host that sends commands is not a v1 host; the link is dropped")
        check(member.localEvents.filter { if case .rejected = $0 { return true }; return false }.isEmpty,
              "a command from the network is never acted on")
    }
    scenario("an oversized frame", script: { fd, _ in
        _ = SocketCompat.sendAll(fd, Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x01, 0x02, 0x00, 0x7F, 0xFF]))
    }) { member in
        check(member.linkEvents.all.contains { if case .linkDown(.frameStreamViolation(.oversized(32767))) = $0 { return true }; return false },
              "the oversized frame is rejected from the header alone")
    }
    scenario("snapshots but never a confirmation", script: { fd, ordinal in
        // 快照分几段发（半包），再原样重发一份（粘包）：都解得出来，但没有入房确认就什么都不算
        let half = snapshotFrame.prefix(snapshotFrame.count / 2)
        _ = SocketCompat.sendAll(fd, half)
        Thread.sleep(forTimeInterval: 0.05)
        _ = SocketCompat.sendAll(fd, snapshotFrame.dropFirst(half.count) + snapshotFrame)
        _ = ordinal
    }) { member in
        check(!member.hostEvents.all.isEmpty, "the member did decode the snapshots the fake host sent")
        check(member.transport.revision == nil, "without a confirmation the snapshots are not adopted")
    }
}

// MARK: - 启停清理：重复启停后套接字与后台线程全部释放

func matchRoomTransportStartStopTests() {
    let baseline = roomWireOpenDescriptors()
    let host = roomWireHost()
    // 没启动就停：什么都不发生，也不出错
    host.stop()
    check(host.resources.isIdle && host.boundEndpoint == nil && !host.isRunning, "stopping a host that never started is harmless")

    guard let first = try? host.start() else {
        check(false, "the host starts")
        return
    }
    // 重复启动：同一个入口，不多开监听，不多起线程
    let again = try? host.start()
    check(again == first && host.resources.openSockets == 1 && host.resources.liveThreads == 2,
          "starting twice keeps one listener and two threads (\(host.resources))")
    host.stop()
    host.stop()
    check(roomWireWaitIdle(host.resources), "stopping twice is harmless and leaves nothing behind")

    for round in 1...4 {
        guard let endpoint = try? host.start() else {
            check(false, "round \(round): the host restarts")
            return
        }
        host.createRoom(name: "DS H")
        guard let code = host.roomCode else { return }
        let members = (0..<2).map { RoomWireMember("DS \($0)", endpoint: endpoint, seed: UInt64(100 + $0 + 4 * round)) }
        for member in members { member.start() }
        for member in members { member.transport.join(code: code, name: member.name) }
        check(roomWireWait(8) { members.allSatisfy { $0.transport.memberID != nil } },
              "round \(round): two members join the restarted host")
        for member in members { member.stop() }
        host.stop()
        check(roomWireWaitIdle(host.resources), "round \(round): the host releases its socket and threads")
        check(members.allSatisfy { roomWireWaitIdle($0.transport.resources) },
              "round \(round): the members release their sockets and threads")
    }
    // 关房之后再启动、再开房：旧的关联与状态不残留
    guard let endpoint = try? host.start() else { return }
    host.createRoom(name: "DS H")
    if let code = host.roomCode {
        let member = RoomWireMember("DS Z", endpoint: endpoint, seed: 77)
        member.start()
        check(member.join(code), "a member joins the room opened after the restarts")
        member.stop()
        check(roomWireWaitIdle(member.resources), "that member releases its socket and thread")
    } else {
        check(false, "the host opens a room after the restarts")
    }
    host.stop()
    check(roomWireWaitIdle(host.resources), "the host is clean at the end")

    // 独立复核：进程打开的描述符数回到起点附近（Windows 没有可移植的数法，只看上面的记账）
    if let baseline, let after = roomWireOpenDescriptors() {
        check(after <= baseline + 2, "repeated start/stop leaks no descriptor (before \(baseline), after \(after))")
    }
}

// MARK: - 分帧器（纯函数）

func matchRoomFrameStreamTests() {
    let room = MatchRoomID(rawValue: 0x0123_4567_89AB_CDEF)
    let me = MatchRoomMemberID(rawValue: 2)
    let header = MatchRoomEventHeader(roomID: room, revision: 1, hostNowMs: 1, audience: .broadcast)
    let lobby = MatchRoomSnapshot(roomCode: MatchRoomCode("000000")!, state: .lobby, schedule: MatchRoomSchedule(),
                                  members: [MatchRoomMemberInfo(id: .host, name: "DS H", station: .red1, isHost: true, isReady: false)])
    let heartbeat = Data((try? MatchRoomFrame.encode(.command(.heartbeat(roomID: room, memberID: me)))) ?? Data())
    let snapshot = Data((try? MatchRoomFrame.encode(.event(.snapshot(header: header, value: lobby)))) ?? Data())
    check(heartbeat.count == 26 && snapshot.count > heartbeat.count, "the sample frames encode")

    func frames(_ stream: inout MatchRoomFrameStream, _ bytes: [UInt8]) -> [Data] {
        stream.feed(bytes).compactMap { if case .frame(let data) = $0 { return data }; return nil }
    }
    func violation(_ bytes: [UInt8]) -> MatchRoomFrameStream.Violation? {
        var stream = MatchRoomFrameStream()
        for step in stream.feed(bytes) {
            if case .violated(let found) = step { return found }
        }
        return nil
    }

    // 整帧一次到
    var stream = MatchRoomFrameStream()
    check(frames(&stream, Array(heartbeat)) == [heartbeat] && !stream.isMidFrame && stream.bytesBuffered == 0,
          "a whole frame in one piece")
    // 半包：一个字节一个字节地到
    var collected: [Data] = []
    var peak = 0
    for byte in heartbeat {
        collected += frames(&stream, [byte])
        peak = max(peak, stream.bytesBuffered)
    }
    check(collected == [heartbeat] && peak == heartbeat.count - 1, "a frame arriving one byte at a time is reassembled exactly")
    // 粘包：两帧连着到，外加第三帧的前一半
    stream = MatchRoomFrameStream()
    var steps = stream.feed(Array(heartbeat) + Array(snapshot) + Array(heartbeat.prefix(7)))
    check(steps == [.frame(heartbeat), .frame(snapshot)] && stream.isMidFrame && stream.bytesBuffered == 7,
          "two glued frames come out whole and the half of the third is kept")
    steps = stream.feed(Array(heartbeat.dropFirst(7)))
    check(steps == [.frame(heartbeat)] && stream.bytesBuffered == 0, "the rest of the third frame completes it")
    // 任意切分点：怎么切都只交出完整的帧
    let triple = heartbeat + snapshot + heartbeat
    for cut in 0...triple.count {
        stream = MatchRoomFrameStream()
        var got: [Data] = []
        for chunk in [triple.prefix(cut), triple.dropFirst(cut)] where !chunk.isEmpty {
            got += frames(&stream, Array(chunk))
        }
        check(got == [heartbeat, snapshot, heartbeat], "a split at byte \(cut) yields the three whole frames")
    }
    // 最大的合法帧：1024 字节
    let biggest = Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x02, 0x00, 0x03, 0xF2]) + Data(repeating: 0, count: 1014)
    stream = MatchRoomFrameStream()
    check(biggest.count == MatchRoomProtocol.maxFrameSize && frames(&stream, Array(biggest)) == [biggest],
          "a frame of exactly the maximum size passes as one frame")

    // 违规：错一个字节就报，报出来就不再解读
    check(violation([0x00]) == .notARoomFrame(byte: 0), "a stream that does not start with the magic is rejected at once")
    check(violation([0x4D, 0x53, 0x00]) == .notARoomFrame(byte: 2), "the wrong magic byte is reported by position")
    check(violation(Array(heartbeat.prefix(5))) == nil, "a valid partial header is still waiting")
    var otherVersion = heartbeat
    otherVersion[4] = 7
    check(violation(Array(otherVersion.prefix(5))) == .unsupportedVersion(7),
          "the version byte is judged the moment it arrives, before any checksum")
    check(violation(Array(Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x05, 0x00, 0xFF, 0xFF]))) == .oversized(declaredPayload: 65_535),
          "an oversized frame is rejected from its header alone")
    check(violation(Array(Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x05, 0x00, 0x03, 0xF3]))) == .oversized(declaredPayload: 1_011),
          "one byte over the payload limit is already too much")
    check(violation(Array(Data([0x4D, 0x53, 0x52, 0x4D, 0x01, 0x00, 0x05, 0x00, 0x03]))) == nil,
          "nine header bytes are not enough to judge the length yet")
    stream = MatchRoomFrameStream()
    _ = stream.feed([0x00])
    check(stream.feed(Array(heartbeat)).isEmpty, "after a violation nothing more is decoded")
    // 缓冲有界：灌 1 MiB 也只报一次违规，不留任何字节
    stream = MatchRoomFrameStream()
    check(stream.feed([UInt8](repeating: 0x4D, count: 1 << 20)) == [.violated(.notARoomFrame(byte: 1))] && stream.bytesBuffered == 0,
          "a megabyte of junk leaves nothing buffered")
    // 一个合法帧里塞不下第二份帧头：解码器对「多余字节」的判断仍然有效
    check(MatchRoomFrame.decode(heartbeat + Data([0])) == .failure(.trailingBytes), "a frame with one extra byte is still trailing bytes")
}

// MARK: - 绑定、入口与默认端口

func matchRoomTransportBindingTests() {
    // 默认端口：避开 FRC 与本软件既有端口，也低于三平台的临时端口范围
    let port = Int(MatchRoomTransportDefaults.port)
    let reserved = Set([1110, 1150, 1740, 6767, 6768]).union(5800 ... 5810)
    check(port == 19_795, "the default room port is 19795 (got \(port))")
    check(!reserved.contains(port) && port < 32_768, "the default port stays clear of every reserved and ephemeral range")
    check(MatchRoomDiscovery.defaultPort == MatchRoomTransportDefaults.port, "discovery shares the room port number on UDP")
    check(MatchRoomTransportEndpoint(host: "127.0.0.1", port: 1).isValid && !MatchRoomTransportEndpoint(host: "localhost", port: 1).isValid
          && !MatchRoomTransportEndpoint(host: "256.1.1.1", port: 1).isValid && !MatchRoomTransportEndpoint(host: "", port: 1).isValid,
          "an endpoint is only a numeric IPv4 literal")

    func starts(_ binding: MatchRoomTransportBinding, port: UInt16 = 0) -> Result<MatchRoomTransportEndpoint, Error> {
        let configuration = MatchRoomHostTransport.Configuration(binding: binding, port: port, tickInterval: 0.05)
        let host = MatchRoomHostTransport(random: roomWireRandom(0xB1D), timings: roomWireTimings, configuration: configuration)
        do {
            let endpoint = try host.start()
            host.stop()
            return .success(endpoint)
        } catch {
            return .failure(error)
        }
    }
    func error(_ binding: MatchRoomTransportBinding) -> MatchRoomTransportError? {
        if case .failure(let failure) = starts(binding), let transport = failure as? MatchRoomTransportError { return transport }
        return nil
    }

    // 回环的两种写法都成立
    for binding in [MatchRoomTransportBinding.loopback, .address("127.0.0.1")] {
        if case .success(let endpoint) = starts(binding) {
            check(endpoint.host == "127.0.0.1" && endpoint.port != 0, "\(binding): the host listens on the loopback")
        } else {
            check(false, "\(binding): the host starts")
        }
    }
    // 指定端口就绑那个端口
    if case .success(let endpoint) = starts(.loopback, port: 0) {
        var onPort = MatchRoomTransportEndpoint(host: "127.0.0.1", port: 0)
        let configuration = MatchRoomHostTransport.Configuration(binding: .loopback, port: endpoint.port, tickInterval: 0.05)
        let host = MatchRoomHostTransport(random: roomWireRandom(0xB1D), timings: roomWireTimings, configuration: configuration)
        if let bound = try? host.start() {
            onPort = bound
            host.stop()
        }
        check(onPort.port == endpoint.port, "an explicit port is honoured")
    }
    // 地址不合法：不做域名解析，也不猜
    for text in ["localhost", "999.1.1.1", "127.0.0.1:19795", "", "0.0.0.0.0"] {
        check(error(.address(text)) == .invalidAddress(text), "\"\(text)\" is rejected as a local address")
    }
    // 不存在的网卡
    let missing = error(.interface(name: "no-such-interface-0"))
    check(missing == .unknownInterface("no-such-interface-0") || missing == .interfaceBindingUnsupported,
          "an unknown interface is refused (\(String(describing: missing)))")
    if SocketCompat.supportsInterfaceBinding {
        // 指定网卡：取它的 IPv4 地址并钉住出接口（本机回环网卡上验证）
        if case .success(let endpoint) = starts(.interface(name: SocketCompat.loopbackInterfaceName)) {
            check(endpoint.host == "127.0.0.1", "binding to an interface uses that interface's address")
        } else {
            check(false, "binding to the loopback interface starts")
        }
    } else {
        check(missing == .interfaceBindingUnsupported, "without interface enumeration the interface binding is refused outright")
    }

    // 驱动周期不得长于心跳周期
    let slow = MatchRoomHostTransport(random: roomWireRandom(1), timings: roomWireTimings,
                                      configuration: .init(binding: .loopback, port: 0, tickInterval: roomWireTimings.heartbeatInterval + 0.1))
    var slowError: MatchRoomTransportError?
    do {
        _ = try slow.start()
        slow.stop()
    } catch let failure as MatchRoomTransportError {
        slowError = failure
    } catch {
    }
    check(slowError == .invalidTickInterval(roomWireTimings.heartbeatInterval + 0.1),
          "a tick interval longer than the heartbeat is refused before any socket is opened")
    check(slow.resources.isIdle, "a refused start leaves nothing behind")
    let defaults = MatchRoomHostTransport.Configuration.default(timings: roomWireTimings)
    check(defaults.tickInterval <= roomWireTimings.heartbeatInterval && defaults.tickInterval > 0,
          "the default tick interval follows the timings and never exceeds the heartbeat")
    check(MatchRoomHostTransport.Configuration.default(timings: MatchRoomTimings()).tickInterval == 0.05,
          "with the default timings the room is driven every 50 ms")

    // 成员端：入口与重连间隔的校验，以及不经发现、直接输入房主地址 + 端口 + 房间码的直连。
    let badHost = MatchRoomClientTransport(timings: roomWireTimings,
                                            endpoint: MatchRoomTransportEndpoint(host: "robot", port: 1), binding: .loopback)
    var badHostError: MatchRoomTransportError?
    do {
        try badHost.start()
        badHost.stop()
    } catch let failure as MatchRoomTransportError {
        badHostError = failure
    } catch {
    }
    check(badHostError == .invalidAddress("robot") && badHost.resources.isIdle, "a member refuses a non-literal host")
    var zeroRetry = MatchRoomClientTransport.Configuration.default(endpoint: MatchRoomTransportEndpoint(host: "127.0.0.1", port: 1),
                                                                   timings: roomWireTimings, binding: .loopback)
    zeroRetry.reconnectInterval = 0
    let badRetry = MatchRoomClientTransport(timings: roomWireTimings, configuration: zeroRetry)
    var retryError: MatchRoomTransportError?
    do {
        try badRetry.start()
        badRetry.stop()
    } catch let failure as MatchRoomTransportError {
        retryError = failure
    } catch {
    }
    check(retryError == .invalidReconnectInterval(0) && badRetry.resources.isIdle, "a zero reconnect interval is refused")

    let host = roomWireHost()
    guard let endpoint = try? host.start() else {
        check(false, "the host starts for the direct-join check")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode else { return }
    let bindings: [MatchRoomTransportBinding] = SocketCompat.supportsInterfaceBinding
        ? [.loopback, .address("127.0.0.1"), .interface(name: SocketCompat.loopbackInterfaceName)]
        : [.loopback, .address("127.0.0.1")]
    for binding in bindings {
        var configuration = MatchRoomClientTransport.Configuration.default(endpoint: endpoint, timings: roomWireTimings, binding: binding)
        configuration.tickInterval = 0.05
        let direct = MatchRoomClientTransport(random: roomWireRandom(UInt64(binding.description.count)), timings: roomWireTimings,
                                              configuration: configuration)
        defer { direct.stop() }
        do {
            try direct.start()
        } catch {
            check(false, "\(binding): the member starts")
            continue
        }
        direct.join(code: code, name: "DS D")
        let joined = roomWireWait(6) { direct.memberID != nil }
        check(joined, "\(binding): a member joins by typing the host address, port and code — no discovery involved")
        direct.stop()
        check(roomWireWaitIdle(direct.resources), "\(binding): the member releases its socket and thread")
    }
}

// MARK: - 入站流再密，也饿不死成员端自己的周期推进

/// 会灌帧的房主：拿纯核心状态机当房主，正常应答成员的命令；成员入房之后不停地重发合法快照。
/// 帧与帧之间只留零点几毫秒，远密于成员端链路线程一次等待可读的上限（20 毫秒）。
final class RoomFloodHost: @unchecked Sendable {
    private let fd: Int32
    private let condition = NSCondition()
    private let writeLock = NSLock()
    private var running = true
    private var finished = false
    private var closed = false
    private var room: MatchRoomHost
    /// 已确认入房的那个成员；从它入房起开始灌帧。
    private var member: MatchRoomMemberID?
    private var snapshotFrame = Data()
    private var heartbeatCount = 0
    private var client: Int32?
    private(set) var endpoint: MatchRoomTransportEndpoint?

    init?(seed: UInt64, timings: MatchRoomTimings) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        SocketCompat.setReuseAddress(fd)
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, SocketCompat.listenSocket(fd, backlog: 4) == 0 else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        guard var named = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &named), port: SocketCompat.port(of: named))
        self.fd = fd
        var opened = MatchRoomHost(random: roomWireRandom(seed), clock: MatchRoomSystemClock(), timings: timings)
        opened.createRoom(name: "DS F")
        // 自动、过渡、手动各 1 秒：整局 = 1 秒提前量 + 3 秒
        opened.setDuration(1, for: .auto, at: 0)
        opened.setDuration(1, for: .transition, at: 0)
        opened.setDuration(1, for: .teleop, at: 0)
        room = opened
        let thread = Thread { [self] in loop() }
        thread.name = "MatchSticksTests.RoomFloodHost"
        thread.start()
    }

    var roomCode: MatchRoomCode? {
        condition.lock()
        defer { condition.unlock() }
        return room.roomCode
    }

    /// 收到过成员的多少条心跳。
    var heartbeats: Int {
        condition.lock()
        defer { condition.unlock() }
        return heartbeatCount
    }

    /// 在房主状态机上做一次本地操作，把它要发的帧写出去。
    func hostCall(_ body: (inout MatchRoomHost, TimeInterval) -> [MatchRoomOutput]) {
        condition.lock()
        let frames = absorb(body(&room, MatchRoomSystemClock().now()))
        condition.unlock()
        write(frames)
    }

    func stop() {
        condition.lock()
        running = false
        condition.unlock()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            condition.lock()
            let done = finished
            condition.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        // 等循环线程退出之后才关监听套接字；只关一次（测试体与 defer 都会调 stop，第二次不能再关同一个号）
        condition.lock()
        let closeNow = !closed
        closed = true
        condition.unlock()
        if closeNow { SocketCompat.closeSocket(fd) }
    }

    /// 调用方持 condition。把状态机要发的帧编出来，记住最近一份快照，并在成员入房时记下它的身份。
    private func absorb(_ outputs: [MatchRoomOutput]) -> [Data] {
        var frames: [Data] = []
        for output in outputs {
            guard case .transmit(.event(let event)) = output, let frame = try? MatchRoomFrame.encode(.event(event)) else { continue }
            if case .joined(_, let memberID, _, _, _) = event { member = memberID }
            if case .snapshot = event { snapshotFrame = frame }
            frames.append(frame)
        }
        return frames
    }

    private func write(_ frames: [Data]) {
        guard !frames.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        condition.lock()
        let peer = client
        condition.unlock()
        guard let peer else { return }
        for frame in frames { _ = SocketCompat.sendAll(peer, frame) }
    }

    private func loop() {
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { break }
            guard SocketCompat.waitReadable(fd, timeoutMs: 50) else { continue }
            let accepted = SocketCompat.acceptSocket(fd)
            guard accepted >= 0 else { continue }
            serve(accepted)
            SocketCompat.shutdownReadWrite(accepted)
            SocketCompat.closeSocket(accepted)
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// 一条连接：读超时压到零点二毫秒，读不到命令就往上面灌两份快照。
    /// 写是阻塞的（带发送超时）：回环上灌得比成员读得快时内核会顶住，帧不会丢；非阻塞写会在缓冲满时整帧丢掉。
    private func serve(_ peer: Int32) {
        _ = SocketCompat.setBlocking(peer)
        _ = SocketCompat.setReceiveTimeout(peer, seconds: 0, microseconds: 200)
        _ = SocketCompat.setSendTimeout(peer, seconds: 0, microseconds: 250_000)
        condition.lock()
        client = peer
        condition.unlock()
        var stream = MatchRoomFrameStream()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { return }
            let count = SocketCompat.receive(peer, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 {
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { return }
            } else {
                for step in stream.feed(Array(buffer[0 ..< count])) {
                    guard case .frame(let data) = step, case .success(.command(let command)) = MatchRoomFrame.decode(data) else { continue }
                    condition.lock()
                    if case .heartbeat = command { heartbeatCount += 1 }
                    let sender = member.map { MatchRoomSender.member($0) } ?? .unassociated
                    let frames = absorb(room.receive(command, from: sender, at: nil))
                    condition.unlock()
                    write(frames)
                }
                continue
            }
            // 没有命令可读：让状态机自己跑一次周期（它按自己的节奏重发快照，帧头带着新鲜的房主时钟），
            // 然后往这条连接灌两份最新的快照。
            condition.lock()
            let frames = absorb(room.poll(at: MatchRoomSystemClock().now()))
            let frame = member != nil ? snapshotFrame : Data()
            condition.unlock()
            write(frames)
            if frame.isEmpty {
                Thread.sleep(forTimeInterval: 0.002)
            } else {
                write([frame, frame])
                Thread.sleep(forTimeInterval: 0.0002)
            }
        }
    }
}

func matchRoomTransportInboundFloodTests() {
    // 房主端不停地发来合法快照，帧间隔远短于链路线程一次等待可读的上限（20 毫秒）。
    // 读到可读事件就回头去等下一次可读的话，成员端的 poll(at:) 永远排不上：心跳发不出去，
    // 开赛之后的时间表也不走，比赛到点不会自己停。
    let timings = roomWireTimings
    guard let host = RoomFloodHost(seed: 0xF100D, timings: timings), let endpoint = host.endpoint,
          let code = host.roomCode else {
        check(false, "the flooding host starts")
        return
    }
    defer { host.stop() }
    let member = RoomWireMember("DS A", endpoint: endpoint, seed: 81, timings: timings)
    defer { member.stop() }
    member.start()
    let joinedAt = Date()
    check(member.join(code), "the member joins the host that floods it")
    let beat = roomWireWait(3) { host.heartbeats >= 3 }
    check(beat, "while frames pour in the member still sends heartbeats every \(Int(timings.heartbeatInterval * 1000)) ms "
                + "(sent \(host.heartbeats) in \(Int(Date().timeIntervalSince(joinedAt) * 1000)) ms of flooding)")

    host.hostCall { room, now in room.setReady(true, at: now) }
    member.transport.setReady(true)
    check(roomWireWait(3) { member.transport.snapshot?.members.allSatisfy(\.isReady) == true },
          "precondition: the host and the member are both Ready")
    host.hostCall { room, now in room.startMatch(at: now) }
    check(roomWireWait(3) { member.localEvents.contains { if case .matchArmed = $0 { return true }; return false } },
          "the start frame arms the member")
    check(roomWireWait(2 + timings.startLead) { member.localEvents.contains(.matchStarted(roomMatch(1))) },
          "the member starts at the unified instant although frames keep pouring in")
    check(roomWireWait(5) { member.localEvents.contains(.phaseChanged(roomMatch(1), .teleop)) },
          "its timeline advances through the phases on its own clock (\(member.localEvents))")
    check(roomWireWait(6) { member.localEvents.contains(.matchEnded(roomMatch(1), .completed)) },
          "and it ends on schedule, without waiting for the host's end frame (\(member.localEvents))")
    check(host.heartbeats >= 6, "the heartbeats kept coming throughout the match (sent \(host.heartbeats))")
    check(member.safetyEvents.isEmpty && member.transport.stage == .inRoom,
          "a dense but valid inbound stream is not a link problem: nothing is disabled")

    member.stop()
    host.stop()
    check(roomWireWaitIdle(member.resources), "the member releases its socket and thread after the flood")

    // 结构守卫（评审第 7 项）：成员端的写路径在 withSocket 里直接取 sendAllReportingError 的 errno。
    // 出了 withSocket 再读 lastError，收尾时关描述符的系统调用可能已经把它改写掉。
    guard let flush = roomTransportSourceSlice(from: "private func flushOutbox(on link: MatchRoomLink, waiting: Bool = true)",
                                                to: "\n    }\n") else {
        check(false, "the member's flushOutbox is found exactly once")
        return
    }
    check(flush.contains("withSocket({ SocketCompat.sendAllReportingError($0, data) })") && !flush.contains("SocketCompat.lastError"),
          "the member's write path takes the errno from sendAllReportingError inside withSocket")
}

// MARK: - 描述符退役：shutdown 在锁内，重复 retire 照常等排空

/// 从源码里切出 `start` 到它之后第一个 `end` 之间的那一段；`start` 必须恰好出现一次，切出来不能是空的。
/// 纯函数，行为测试直接压它。Windows 检出的源码是 CRLF，Windows 的 Foundation 又把 `\r\n` 当成一个字符：
/// 先统一成 LF，标记里的换行三平台才认得出来。
func roomSourceSlice(_ raw: String, from start: String, to end: String) -> String? {
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    guard text.components(separatedBy: start).count == 2,
          let from = text.range(of: start),
          let toRange = text.range(of: end, range: from.upperBound ..< text.endIndex) else {
        return nil
    }
    return String(text[from.lowerBound ..< toRange.lowerBound])
}

private func roomTransportSourceSlice(from start: String, to end: String) -> String? {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Tests/DSCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 包根
        .appendingPathComponent("Sources/DSCore/MatchRoomTransport.swift")
    guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return roomSourceSlice(raw, from: start, to: end)
}

/// 回环上的一对已连接的 TCP 套接字；调用方负责关闭。
private func roomWireConnectedPair() -> (client: Int32, server: Int32)? {
    let listener = SocketCompat.tcpSocket()
    guard listener >= 0 else { return nil }
    var local = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(listener, &local) == 0, let bound = SocketCompat.localAddress(listener),
          SocketCompat.listenSocket(listener, backlog: 1) == 0 else {
        SocketCompat.closeSocket(listener)
        return nil
    }
    defer { SocketCompat.closeSocket(listener) }
    let client = SocketCompat.tcpSocket()
    guard client >= 0 else { return nil }
    var target = SocketCompat.loopbackAddress(port: SocketCompat.port(of: bound))
    guard SocketCompat.connectSocket(client, &target) == 0 else {
        SocketCompat.closeSocket(client)
        return nil
    }
    let server = SocketCompat.acceptSocket(listener)
    guard server >= 0 else {
        SocketCompat.closeSocket(client)
        return nil
    }
    return (client, server)
}

/// 一个线程跑完没有。自己置位，不依赖 Thread.isFinished——这套测试的 Windows 运行里还没用过它。
private final class RoomThreadFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set() {
        lock.lock(); stored = true; lock.unlock()
    }
}

func matchRoomSocketOwnerRetireTests() {
    // 重复 retire：第一次排空等满上限返回时，进行中的调用还没回来，描述符也还没释放。
    // 第二次 retire 不能一看「已经标记关闭」就走人——它同样要等那个调用返回。
    let owner = MatchRoomSocketOwner(SocketCompat.udpSocket())
    let entered = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let worker = Thread {
        _ = owner.withSocket { _ in
            entered.signal()
            gate.wait()
        }
        finished.signal()
    }
    worker.start()
    guard entered.wait(timeout: .now() + 3) == .success else {
        check(false, "precondition: a call is in flight on the descriptor")
        gate.signal()
        return
    }
    let started = Date()
    owner.retire()
    let waited = Date().timeIntervalSince(started)
    check(owner.isRetired && !owner.isReleased && waited >= 0.3,
          "the first retire marks the descriptor closed and stops waiting after its drain timeout, with the call still in flight (\(waited)s)")
    check(owner.withSocket { $0 } == nil, "no further call starts on a retired descriptor")

    // 第二次 retire，在另一个线程上：要等那个调用返回才回来
    let secondDone = RoomThreadFlag()
    let second = Thread {
        owner.retireAfterShutdown()
        secondDone.set()
    }
    second.start()
    Thread.sleep(forTimeInterval: 0.2)
    check(!secondDone.isSet, "a repeated retire waits for the call still in flight instead of returning at once")
    gate.signal()
    check(finished.wait(timeout: .now() + 3) == .success && roomWireWait(3, until: { secondDone.isSet })
          && owner.isReleased,
          "and it releases the descriptor once the call has returned")
    owner.retireAfterShutdown()
    check(owner.isReleased, "retiring an already released descriptor does nothing")

    // 等着数据的调用（已连接的 TCP，没有数据可读）。传输层的套接字都设了收发超时，进行中的调用因此是有界的，
    // 在排空上限之内回来，描述符就由 retire 自己关掉，不留到以后。macOS / Linux 上 shutdown 直接把它叫醒；
    // Windows 上 shutdown 不打断它，它到自己的超时才返回（2026-12-06 三平台实测）——所以给它设上超时，这才是传输层里的样子。
    guard let pair = roomWireConnectedPair() else {
        check(false, "a connected TCP pair binds on the loopback")
        return
    }
    guard SocketCompat.setReceiveTimeout(pair.server, seconds: 0, microseconds: 100_000) else {
        check(false, "the reading side gets the transport's receive timeout")
        SocketCompat.closeSocket(pair.client)
        SocketCompat.closeSocket(pair.server)
        return
    }
    let blocked = MatchRoomSocketOwner(pair.server)
    let reader = Thread {
        _ = blocked.withSocket { fd in
            var buffer = [UInt8](repeating: 0, count: 16)
            return SocketCompat.receive(fd, &buffer, buffer.count)
        }
    }
    reader.start()
    Thread.sleep(forTimeInterval: 0.1)
    let wakeStarted = Date()
    blocked.retireAfterShutdown()
    SocketCompat.closeSocket(pair.client)
    check(blocked.isReleased && Date().timeIntervalSince(wakeStarted) < 0.4,
          "a call waiting on the socket returns within the drain bound, so retire releases the descriptor itself (\(Date().timeIntervalSince(wakeStarted))s)")

    // 调用线程不能等的场合：断开一条慢连接的可能正是周期线程、别人的读线程或本地操作。
    // retireWithoutWaiting 标记关闭、shutdown 之后立刻返回，不等那个调用；描述符由调用返回时自己收尾，重复调用不会关两次。
    let hurried = MatchRoomSocketOwner(SocketCompat.udpSocket())
    let enteredAgain = DispatchSemaphore(value: 0)
    let gateAgain = DispatchSemaphore(value: 0)
    let finishedAgain = DispatchSemaphore(value: 0)
    let held = Thread {
        _ = hurried.withSocket { _ in
            enteredAgain.signal()
            gateAgain.wait()
        }
        finishedAgain.signal()
    }
    held.start()
    guard enteredAgain.wait(timeout: .now() + 3) == .success else {
        check(false, "precondition: a call is in flight on the second descriptor")
        gateAgain.signal()
        return
    }
    let began = Date()
    hurried.retireWithoutWaiting()
    let spent = Date().timeIntervalSince(began)
    check(hurried.isRetired && !hurried.isReleased && spent < 0.3,
          "retireWithoutWaiting returns at once with the call still in flight (\(spent)s)")
    hurried.retireWithoutWaiting()
    check(hurried.isRetired && !hurried.isReleased, "a repeated call still does not close the descriptor under the call")
    gateAgain.signal()
    check(finishedAgain.wait(timeout: .now() + 3) == .success && roomWireWait(3, until: { hurried.isReleased })
          && hurried.withSocket { $0 } == nil,
          "the returning call releases the descriptor, and nothing starts on it afterwards")

    // shutdown 在锁内做：close 也要拿锁（withSocket 的收尾与排空都在锁内），所以 shutdown 一定先于 close，
    // 碰不到已经被系统分给别的套接字的号。这是一个竞态，行为上没法稳定复现，用源码守卫把顺序钉住。
    // 「已释放」的提前返回在标记关闭之前，不在检查范围内：那条路上不做 shutdown。
    guard let body = roomTransportSourceSlice(from: "private func retireLocked(", to: "\n    }\n"),
          let marked = body.range(of: "closed = true"),
          let shutdownAt = body.range(of: "SocketCompat.shutdownReadWrite(fd)", range: marked.upperBound ..< body.endIndex) else {
        check(false, "retireLocked marks the descriptor closed and then shuts it down, each exactly once")
        return
    }
    check(!body[marked.upperBound ..< shutdownAt.lowerBound].contains("condition.unlock()"),
          "retireLocked shuts the socket down before it lets go of the lock")
    // 切片自检：LF 与 CRLF 切出来一样，起点出现两次或切出来是空的都判失败
    let lf = "a\nprivate func x() {\n    one()\n    }\nnext\n"
    let sliced = "private func x() {\n    one()"
    check(roomSourceSlice(lf, from: "private func x(", to: "\n    }\n") == sliced
          && roomSourceSlice(lf.replacingOccurrences(of: "\n", with: "\r\n"), from: "private func x(", to: "\n    }\n") == sliced
          && roomSourceSlice(lf + lf, from: "private func x(", to: "\n    }\n") == nil,
          "the source slicing reads LF and CRLF source the same way and refuses an ambiguous start")
}

// MARK: - stop() 自己看到的链路也要收尾

func matchRoomTransportStopReleasesLateLinkTests() {
    let host = roomWireHost()
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode else {
        check(false, "the room has a code")
        return
    }
    let member = roomWireClient(endpoint: endpoint, seed: 71)
    // 正常顺序下 stop() 里的 leave() 已经把链路放掉了。但「已离房」的输出是在调用 stop() 的线程上发出来的，不持锁：
    // 应用完全可能在那个回调里又入一次房。就在回调里重新入房，等新链路接通再放 stop() 往下走，
    // 这样 stop() 再上锁时链路一定在。stop() 自己看到的链路得自己收尾，不能只是置空。
    final class Relink: @unchecked Sendable {
        private let lock = NSLock()
        private var handled = false
        var connectedBeforeStop = false
        func outputsArrived(_ outputs: [MatchRoomOutput], member: MatchRoomClientTransport, code: MatchRoomCode) {
            let left = outputs.contains { if case .local(.roomEnded(.left)) = $0 { return true }; return false }
            lock.lock()
            let first = left && !handled
            handled = handled || left
            lock.unlock()
            guard first else { return }
            member.join(code: code, name: "DS A")
            connectedBeforeStop = roomWireWait(5) { member.linkState == .connected }
        }
    }
    let relink = Relink()
    member.onOutput = { outputs in relink.outputsArrived(outputs, member: member, code: code) }
    guard (try? member.start()) != nil else {
        check(false, "the member transport starts")
        return
    }
    member.join(code: code, name: "DS A")
    guard roomWireWait(5, until: { member.memberID != nil }) else {
        check(false, "precondition: the member is in the room")
        member.stop()
        return
    }
    let before = roomWireOpenDescriptors()
    member.stop()
    check(relink.connectedBeforeStop, "precondition: by the time stop() took the lock a fresh link was up")
    check(!member.isRunning && member.linkState == .idle && member.stage == .entry,
          "stop() leaves the transport idle and out of the room")
    check(roomWireWaitIdle(member.resources), "the member's threads are gone")
    if let before {
        check(roomWireWait(5, until: { (roomWireOpenDescriptors() ?? .max) <= before - 2 }),
              "the link stop() found is shut down and released: the descriptor count drops back (\(before) → \(roomWireOpenDescriptors() ?? -1))")
    } else {
        check(true, "descriptor counting is not portable here")
    }
}

// MARK: - 未关联连接的上限，在收下的那一刻就把关

func matchRoomTransportHandshakingLimitAtAdmissionTests() {
    // 连上来还没入房（或重连）的连接有上限。只在周期护栏里关的话，多出来的连接已经登记、已经起了读线程，
    // 而且至少还能活到下一个周期——连得足够密的话它们一直占着名额。收下的那一刻就拦：超限的当场关，不登记、不起读线程。
    var limits = MatchRoomTransportLimits()
    limits.maxConnections = 12
    limits.maxHandshaking = 3
    limits.handshakeTimeout = 0.6
    let host = roomWireHost(seed: 0x4D17, limits: limits)
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return
    }
    defer { host.stop() }
    host.createRoom(name: "DS H")
    guard let code = host.roomCode else {
        check(false, "the room has a code")
        return
    }
    let events = RoomLog<MatchRoomTransportEvent>()
    host.onEvent = { [events] in events.append($0) }
    let before = roomWireOpenDescriptors()
    var mob: [RoomRawPeer] = []
    for _ in 0..<(limits.maxHandshaking + 3) {
        if let peer = RoomRawPeer(endpoint: endpoint) { mob.append(peer) }
    }
    guard mob.count == limits.maxHandshaking + 3 else {
        check(false, "six raw connections reach the host")
        return
    }
    check(host.peers.count <= limits.maxHandshaking, "no more than three unassociated connections are ever on the books (\(host.peers))")
    for peer in mob {
        check(peer.waitClosed(timeout: 5), "every connection that never joins is closed")
    }
    mob.removeAll()
    let connected = events.all.filter { if case .peerConnected = $0 { return true }; return false }.count
    let limited = events.all.compactMap { event -> MatchRoomPeerInfo? in
        if case .peerClosed(let peer, .handshakingLimit) = event { return peer }
        return nil
    }
    check(connected == limits.maxHandshaking,
          "only \(limits.maxHandshaking) of the six are ever registered (\(connected) peer-connected events)")
    check(limited.count == 3 && limited.allSatisfy { $0.id == 0 },
          "the other three are closed at admission: never registered, so no reader thread was started for them (\(limited))")
    check(roomWireWait(4) { host.peers.isEmpty }, "the three that were registered time out and are closed too (\(host.peers))")
    // 被这样挤过之后，合法成员照常入房
    let late = RoomWireMember("DS L", endpoint: endpoint, seed: 63)
    late.start()
    check(late.join(code), "a legitimate member still joins after the flood")
    late.stop()
    host.stop()
    check(roomWireWaitIdle(host.resources), "the host releases every socket and thread")
    if let before, let after = roomWireOpenDescriptors() {
        check(after <= before, "no descriptor is left behind by the connections refused at admission (before \(before), after \(after))")
    }
}

// MARK: - 慢客户端拖不住房主：每条连接一个有界出站队列与写线程

/// 把套接字的接收缓冲区压到最小：停读的对端不用多少帧就能把两头的内核缓冲填满。
func roomWireShrinkReceiveBuffer(_ fd: Int32) -> Int32 {
    var size: Int32 = 1024
    #if os(Windows)
    return setsockopt(SOCKET(UInt(UInt32(bitPattern: fd))), SOL_SOCKET, SO_RCVBUF, &size, Int32(MemoryLayout<Int32>.size))
    #else
    return setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    #endif
}

/// 停读的成员：接收缓冲区压到最小，入房拿到确认之后一个字节也不再读。房主发给它的帧很快就把两头的内核缓冲填满。
/// 心跳照发（只停读，不停写）：它始终是在册成员，不会被「成员超时」先一步移出房间，各条测试才只取决于要验的那条规则。
final class RoomStalledPeer {
    private let fd: Int32
    private let condition = NSCondition()
    private var closed = false
    private var roomID: MatchRoomID?
    private var memberID: MatchRoomMemberID?
    /// 帧流解码器：入房时读到哪一帧，破例再读就从哪一帧接着解。
    private var stream = MatchRoomFrameStream()
    let name: String
    /// 本机端口：房主那头用它认出这条连接。
    private(set) var localPort: UInt16 = 0

    init?(name: String, endpoint: MatchRoomTransportEndpoint) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        guard var address = SocketCompat.address(endpoint.host, port: endpoint.port) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        _ = roomWireShrinkReceiveBuffer(fd)
        guard SocketCompat.connectSocket(fd, &address) == 0, let local = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        // 入房前读、入房后心跳：都带超时。哪怕房主那头出了意外，这个夹具也不会永远卡在一个调用里
        _ = SocketCompat.setReceiveTimeout(fd, seconds: 1, microseconds: 0)
        _ = SocketCompat.setSendTimeout(fd, seconds: 0, microseconds: 500_000)
        self.fd = fd
        self.name = name
        localPort = SocketCompat.port(of: local)
    }

    deinit { close() }

    /// 关连接。与心跳线程互斥：关掉之后心跳线程不会再碰这个描述符号。
    func close() {
        condition.lock()
        defer { condition.unlock() }
        guard !closed else { return }
        closed = true
        SocketCompat.shutdownReadWrite(fd)
        SocketCompat.closeSocket(fd)
    }

    /// 入房，读到确认为止；此后不再读，只按周期发心跳。失败返回 false。
    func join(code: MatchRoomCode) -> Bool {
        let token = MatchRoomResumeToken(rawValue: 0x5A11_5A11_5A11_5A11)
        guard let data = try? MatchRoomFrame.encode(.command(.joinRoom(requestID: 1, roomCode: code, name: name,
                                                                        resumeToken: token))) else { return false }
        guard SocketCompat.sendAll(fd, data) else { return false }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            let count = SocketCompat.receive(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                // 读超时：还没等到，接着等到期限
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { break }
                continue
            }
            // 这一整块都喂给解码器再回头：同一块里确认帧后面还跟着的帧不会丢，解码器和套接字始终对得上
            var joined = false
            for step in stream.feed(Array(buffer[0 ..< count])) {
                if case .frame(let frame) = step, case .success(.event(.joined(let header, let member, _, _, _))) = MatchRoomFrame.decode(frame) {
                    roomID = header.roomID
                    memberID = member
                    joined = true
                }
            }
            if joined {
                Thread.detachNewThread { [weak self] in self?.keepAlive() }
                return true
            }
        }
        return false
    }

    /// 破例再读，直到又读到 `frames` 整帧（至多等 `timeout` 秒），返回读到了几帧。
    /// 按帧数而不是按字节数读：要的是「房主那头只剩最后多少帧没发」，帧数才说得准。
    func readFrames(_ frames: Int, timeout: TimeInterval = 8) -> Int {
        condition.lock()
        defer { condition.unlock() }
        guard !closed else { return 0 }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var seen = 0
        let deadline = Date().addingTimeInterval(timeout)
        while seen < frames, Date() < deadline {
            let count = SocketCompat.receive(fd, &buffer, buffer.count)
            if count <= 0 {
                // 读超时：还没读够，接着等到期限
                let code = SocketCompat.lastError
                guard count < 0, SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { break }
                continue
            }
            for step in stream.feed(Array(buffer[0 ..< count])) {
                if case .frame = step { seen += 1 }
            }
        }
        return seen
    }

    /// 每 0.5 秒发一条心跳，直到连接被关。只写不读。
    private func keepAlive() {
        Thread.current.name = "MatchSticksTests.RoomStalledPeerHeartbeat"
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            guard let roomID, let memberID,
                  let beat = try? MatchRoomFrame.encode(.command(.heartbeat(roomID: roomID, memberID: memberID))) else { return }
            condition.lock()
            let alive = closed ? false : SocketCompat.sendAll(fd, beat)
            condition.unlock()
            if !alive { return }
        }
    }
}

/// 「一个房主 + 一个停读的成员（+ 一个健康的成员）」的共同布景。返回 nil 表示布景没搭起来（已经记了失败）。
/// 发送超时默认给到五秒：这几条测试要看的都是比它先到的规则；只看发送超时的那条自己给别的值。
/// 健康的成员是真实的成员端：出帧一大它自己也会读不过来，只在本意就是看「健康成员不被拖累」的场景里带上。
/// `clock` 与 `timings` 给了就原样注入房主端：要让它按一个手动时钟走的场景用（两个要配套，时钟一跳不能把成员超时也带过去）。
func roomWireSlowPeerScene(seed: UInt64, limits limitsIn: MatchRoomTransportLimits, healthyMember: Bool = false,
                           sendTimeoutMs: Int = 5000, clock: (any MatchRoomClock)? = nil,
                           timings: MatchRoomTimings = roomWireTimings)
    -> (host: MatchRoomHostTransport, healthy: RoomWireMember?, stalled: RoomStalledPeer,
        events: RoomLog<MatchRoomTransportEvent>)? {
    var limits = limitsIn
    limits.sendTimeoutMs = sendTimeoutMs
    let host: MatchRoomHostTransport
    if let clock {
        let configuration = MatchRoomHostTransport.Configuration(binding: .loopback, port: 0, tickInterval: 0.05, limits: limits)
        host = MatchRoomHostTransport(random: roomWireRandom(seed), clock: clock, timings: timings, configuration: configuration)
    } else {
        host = roomWireHost(seed: seed, limits: limits)
    }
    guard let endpoint = try? host.start() else {
        check(false, "the host starts")
        return nil
    }
    host.createRoom(name: String(repeating: "H", count: 32))
    guard let code = host.roomCode else {
        check(false, "the room has a code")
        host.stop()
        return nil
    }
    let events = RoomLog<MatchRoomTransportEvent>()
    host.onEvent = { [events] in events.append($0) }
    var healthy: RoomWireMember?
    if healthyMember {
        let member = RoomWireMember(String(repeating: "A", count: 32), endpoint: endpoint, seed: 91)
        member.start()
        guard member.join(code) else {
            check(false, "the healthy member joins")
            member.stop()
            host.stop()
            return nil
        }
        healthy = member
    }
    guard let stalled = RoomStalledPeer(name: String(repeating: "S", count: 32), endpoint: endpoint),
          stalled.join(code: code), stalled.localPort != 0 else {
        check(false, "the stalled member joins and then stops reading")
        healthy?.stop()
        host.stop()
        return nil
    }
    return (host, healthy, stalled, events)
}

/// 房主因为什么关掉了这条停读的连接，按先后顺序。
func roomWireCloses(_ events: RoomLog<MatchRoomTransportEvent>, of peer: RoomStalledPeer) -> [MatchRoomPeerCloseReason] {
    events.all.compactMap { event in
        if case .peerClosed(let info, let reason) = event, info.port == peer.localPort { return reason }
        return nil
    }
}

/// 来回拨房主的 Ready 出帧。带着健康的成员时传 `pace`：每拨一次先等它把这一帧消化掉再拨下一次——
/// 出得太猛它自己也读不过来，而真实房主最快也是每 100 毫秒一份快照。`pace` 返回 false 或 `until` 成立就提前停。
/// 返回拨了几次、最慢一次花了多久。
func roomWireToggleReady(_ host: MatchRoomHostTransport, count: Int, pace: (() -> Bool)? = nil,
                                 until stop: () -> Bool = { false }) -> (toggles: Int, slowest: TimeInterval) {
    var ready = false
    var slowest: TimeInterval = 0
    var toggles = 0
    for _ in 0..<count {
        ready.toggle()
        let started = Date()
        host.setReady(ready)
        slowest = max(slowest, Date().timeIntervalSince(started))
        toggles += 1
        if stop() { break }
        // 调用线程已经被卡住：同步写堵在了停读的连接上，再等下去没有意义
        if slowest > 0.6 { break }
        if let pace, !pace() { break }
    }
    return (toggles, slowest)
}

func matchRoomTransportSlowPeerIsolationTests() {
    // 一个房主、一个停读的成员、一个健康的成员。房主不停出帧，停读那头的内核缓冲很快填满。
    // 写路径若是在调用线程上同步阻塞，卡住的就是驱动周期、别人的读线程和本地操作，健康成员要排在它后面才收得到帧。
    // 改成每条连接自己排队、自己的写线程去发：本地操作只入队，永不等待；排不满的那条连接当场断开；
    // 健康成员照常按时收到每一帧，顺序不变。全部在 127.0.0.1 的临时端口上。
    // 排队时限给得很长：这里只看出站队列排满这一条规则。发送超时也给长（写线程卡住之后还要再排 256 帧，每帧都等健康成员消化），
    // 慢机器上发送超时也没有机会抢在排满的前面。
    var limits = MatchRoomTransportLimits()
    limits.sendStallTimeout = 30
    guard let scene = roomWireSlowPeerScene(seed: 0x510_510, limits: limits, healthyMember: true, sendTimeoutMs: 15_000),
          let healthy = scene.healthy else { return }
    let host = scene.host
    let stalled = scene.stalled
    defer { stalled.close(); healthy.stop(); host.stop() }
    guard roomWireWait(4, until: { host.peers.count == 2 }) else {
        check(false, "both members are connected (\(host.peers))")
        return
    }

    // 不停出帧，直到停读的那条连接被断开。记下每一次本地操作花的时间。
    let before = roomWireOpenDescriptors()
    var seen = healthy.transport.revision ?? 0
    let run = roomWireToggleReady(host, count: 200_000, pace: { [healthy] in
        // 健康的成员永远只落后一帧：等它采纳了刚才那一下变更再拨下一次（紧等，不靠睡眠粒度）
        let deadline = Date().addingTimeInterval(4)
        var adopted = healthy.transport.revision ?? 0
        while adopted <= seen, Date() < deadline { adopted = healthy.transport.revision ?? 0 }
        let caughtUp = adopted > seen
        seen = adopted
        return caughtUp
    }, until: { roomWireCloses(scene.events, of: stalled).first != nil })
    check(roomWireCloses(scene.events, of: stalled).first != nil, "the stalled connection is dropped after \(run.toggles) frames")
    check(run.slowest < 0.5,
          "a local operation only enqueues: it never waits behind a stalled client (the slowest of \(run.toggles) toggles took \(run.slowest)s)")
    check(roomWireCloses(scene.events, of: stalled) == [.sendQueueOverflow],
          "and it is dropped the moment its outbound queue overflows (got \(roomWireCloses(scene.events, of: stalled)))")
    // 排满断开已经看到：关掉停读的对端，卡在发送上的写线程随即返回（Windows 上要等对端关或发送超时才回来），
    // 后面检查收尾时三端都不必等发送超时
    stalled.close()
    // 健康成员：停读的那条被断开之后照常按时收到每一次变化，全程顺序不变
    var roundTrips: [TimeInterval] = []
    var ready = false
    for _ in 0..<5 {
        ready.toggle()
        let started = Date()
        host.setReady(ready)
        let arrived = roomWireWait(4) { [healthy] in
            healthy.transport.snapshot?.members.first(where: \.isHost)?.isReady == ready
        }
        roundTrips.append(arrived ? Date().timeIntervalSince(started) : .infinity)
    }
    check(roundTrips.allSatisfy { $0 < 0.5 },
          "the healthy member keeps receiving every change at once (worst \(roundTrips.max() ?? 0)s)")
    let revisions = healthy.hostEvents.all.compactMap { event -> UInt64? in
        if case .snapshot(let header, _) = event { return header.revision }
        return nil
    }
    check(revisions.count > 100 && zip(revisions, revisions.dropFirst()).allSatisfy { $0 < $1 },
          "the healthy member sees snapshots in exactly the order the host produced them (\(revisions.count) snapshots)")
    check(healthy.transport.stage == .inRoom && healthy.safetyEvents.isEmpty && host.peers.count == 1,
          "nothing is disabled on the healthy side, and only its connection is left (\(host.peers))")
    host.stop()
    healthy.stop()
    check(roomWireWaitIdle(host.resources) && roomWireWaitIdle(healthy.transport.resources),
          "every reader and writer thread and every socket is gone after stop()")
    check(roomWireCloses(scene.events, of: stalled) == [.sendQueueOverflow],
          "the stalled connection is closed once: the writer's failed send afterwards is not news (got \(roomWireCloses(scene.events, of: stalled)))")
    if let before, let after = roomWireOpenDescriptors() {
        check(after <= before - 4, "no descriptor is left behind by the dropped connection (before \(before), after \(after))")
    }

    // 结构守卫：房主方向上只许写线程碰套接字，而且 errno 在 send 返回之后立刻取。别的线程只入队。
    // 成员端也有一个 routeLocked：用房主签名里独有的参数认出房主的那个。
    guard let loop = roomTransportSourceSlice(from: "private func writerLoop(", to: "private func finishWriting("),
          let write = roomTransportSourceSlice(from: "private func write(_ data: Data, on connection:", to: "\n    }\n"),
          let route = roomTransportSourceSlice(from: "origin: MatchRoomPeerConnection?, at now: TimeInterval,", to: "\n    }\n") else {
        check(false, "the writer loop, its write function and the host's routeLocked are each found exactly once")
        return
    }
    check(loop.contains("write(data, on: connection)")
          && write.contains("withSocket({ SocketCompat.sendAllReportingError($0, data) })")
          && route.contains("enqueueLocked(") && !route.contains("sendAll"),
          "only the per-connection writer loop writes, through sendAllReportingError inside withSocket; routeLocked only enqueues")
    // 断开慢连接的线程不等写线程。Windows 上 shutdown 叫不醒卡在发送上的调用，等它等于白等；macOS / Linux 上叫得醒，
    // 行为上看不出分别，所以钉源码：作废路径与周期线程切断排空的那里，用的都是不等的那种 retire。
    guard let retire = roomTransportSourceSlice(from: "private func retireConnection(_ connection:", to: "\n    }\n"),
          let abandon = roomTransportSourceSlice(from: "private func abandon(_ connections:", to: "\n    }\n") else {
        check(false, "retireConnection and abandon are each found exactly once")
        return
    }
    check(retire.contains("connection.outbox.drop()\n            connection.owner.retireWithoutWaiting()")
          && !retire.contains("retireAfterShutdown")
          && abandon.contains("connection.owner.retireWithoutWaiting()") && !abandon.contains("retireAfterShutdown"),
          "dropping a connection and cutting off a drain never wait for the writer thread")
}

func matchRoomTransportStalledQueueTimesOutTests() {
    // 对端读得慢而不至于完全停读时，队列可能一直排不满；但最早的一帧等得太久，它已经跟不上房主的状态。
    // 这里用停读的对端加一个很大的队列把「排不满」做实：帧出完一阵之后队列里还压着东西，过一个排队时限就该断开。
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 0.5
    guard let scene = roomWireSlowPeerScene(seed: 0x57A1_1000, limits: limits) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    // 一直出到这条连接被断开为止：最早的一帧排上半个排队时限，周期护栏就该关掉它。这比发送超时早得多，
    // 慢机器上发送超时也抢不到前面；写入队列很快（只入队），所以上限给得再高也用不到
    _ = roomWireToggleReady(scene.host, count: 200_000, until: { roomWireCloses(scene.events, of: scene.stalled).first != nil })
    check(roomWireWait(6, until: { roomWireCloses(scene.events, of: scene.stalled).first != nil }),
          "a connection whose queue keeps a frame waiting is dropped")
    check(roomWireCloses(scene.events, of: scene.stalled) == [.sendStalled],
          "its oldest queued frame outlived the stall timeout (got \(roomWireCloses(scene.events, of: scene.stalled)))")
    // 规则已经看到：关掉停读的对端，卡着的写线程随即返回，收尾检查不必等发送超时
    scene.stalled.close()
    scene.host.stop()
    check(roomWireWaitIdle(scene.host.resources), "the host releases every socket and thread afterwards")
}

func matchRoomTransportCloseRoomBoundedDrainTests() {
    // 关房时排着的 roomClosed 要尽量送到；但停读的成员不能把房主拖住：排空有上限，发不完就断，本地操作不等待。
    // 健康的成员照常收到「房间已关」由 matchRoomTransportStartStop 等场景覆盖。
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 60        // 这里只看关房时的排空上限
    // 发送超时给到十秒：出帧那一阵里写线程已经卡住了，发送超时不能抢在关房的前面（慢机器上出四万帧也要一两秒）。
    // Windows 上写线程要等这个超时才返回，下面给足它
    let sendTimeout = 10.0
    guard let scene = roomWireSlowPeerScene(seed: 0xC105_E000, limits: limits, sendTimeoutMs: Int(sendTimeout * 1000)) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    _ = roomWireToggleReady(scene.host, count: 40_000)
    let started = Date()
    scene.host.closeRoom()
    let taken = Date().timeIntervalSince(started)
    check(taken < 0.5, "closing the room only enqueues roomClosed and returns at once (took \(taken)s)")
    check(roomWireCloses(scene.events, of: scene.stalled) == [.roomClosed],
          "a stalled member is closed as part of the room closure (got \(roomWireCloses(scene.events, of: scene.stalled)))")
    // 写线程不等对端：排空一到期就关，对端从始至终一个字节也没读。
    // 卡在一次发送上的写线程，macOS / Linux 上被 shutdown 叫醒，排空时限一到就退出；
    // Windows 上 shutdown 不打断阻塞的 send（2026-12-06 三平台实测），写线程要到发送超时才返回——那一端的上限因此多一个发送超时。
    // 两端都有界：这里给足两种情况，再在 shutdown 叫得醒的那两端把上限钉在排空时限上。
    let gaveUp = roomWireWait(1 + sendTimeout, until: { [host = scene.host] in host.resources.liveThreads <= 2 })
    let took = Date().timeIntervalSince(started)
    check(gaveUp, "the stalled member's writer thread gives up although the peer never reads (\(scene.host.resources))")
    #if !os(Windows)
    check(took < 2, "it gives up at the drain bound, long before the \(Int(sendTimeout * 1000)) ms send timeout (took \(took)s)")
    #endif
}

// MARK: - 发送超时到一秒以上也是真的

func matchRoomTransportSendTimeoutCarriesTests() {
    // sendTimeoutMs 给到 1000：旧写法把 1000000 微秒原样塞进 timeval，SO_SNDTIMEO 设不上，
    // 写线程在一次发送上会永远等下去，停读的成员永远不会被断开。现在一秒的超时是真的。
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 60        // 这里只看发送超时
    guard let scene = roomWireSlowPeerScene(seed: 0x51E7_1000, limits: limits, sendTimeoutMs: 1000) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    // 出帧开始后写线程几千帧以内就卡住（只入队，出帧本身很快）；一秒的超时到点就该断开。
    // 出到断开为止，时间从出帧算起、给到四秒：与出帧快慢无关，五秒的发送超时也满足不了它。
    let started = Date()
    _ = roomWireToggleReady(scene.host, count: 200_000, until: { roomWireCloses(scene.events, of: scene.stalled).first != nil })
    let firstClose = roomWireWait(4, until: { roomWireCloses(scene.events, of: scene.stalled).first != nil })
    let elapsed = Date().timeIntervalSince(started)
    check(firstClose && elapsed < 4,
          "a stalled member is dropped once a send times out, about a second after the stream began (took \(elapsed)s)")
    var timedOut = false
    if case .writeFailed? = roomWireCloses(scene.events, of: scene.stalled).first { timedOut = true }
    check(timedOut, "and it is the send that gives up (got \(roomWireCloses(scene.events, of: scene.stalled)))")
}

// MARK: - #377 重连握手与房间丢失总期限交错

struct RoomDeadlineCommand: Equatable {
    let connection: Int
    let at: TimeInterval
    let command: MatchRoomCommand
}

/// 真实回环 TCP 房主。首次入房正常确认；第一次重连按场景扣住回复或断线，之后的重连正常确认。
/// 每条命令在交给房主状态机的位置记下连接序号与注入时钟，不靠成员端输出推断线上帧数。
final class RoomDeadlineHost: @unchecked Sendable {
    private let fd: Int32
    private let condition = NSCondition()
    private let writeLock = NSLock()
    private let clock: any MatchRoomClock
    private let closeFirstRejoin: Bool
    private let holdFirstRejoin: Bool
    private let duplicateReplies: Bool
    private var running = true
    private var finished = false
    private var closed = false
    private var room: MatchRoomHost
    private var member: MatchRoomMemberID?
    private var currentPeer: Int32?
    private var heldReply: [Data] = []
    private var rejoinCount = 0
    private var acceptedCount = 0
    private var observed: [RoomDeadlineCommand] = []
    private(set) var endpoint: MatchRoomTransportEndpoint?

    init?(seed: UInt64, timings: MatchRoomTimings, clock: any MatchRoomClock,
          closeFirstRejoin: Bool, holdFirstRejoin: Bool, duplicateReplies: Bool) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        SocketCompat.setReuseAddress(fd)
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, SocketCompat.listenSocket(fd, backlog: 4) == 0 else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        guard var named = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &named), port: SocketCompat.port(of: named))
        self.fd = fd
        self.clock = clock
        self.closeFirstRejoin = closeFirstRejoin
        self.holdFirstRejoin = holdFirstRejoin
        self.duplicateReplies = duplicateReplies
        var opened = MatchRoomHost(random: roomWireRandom(seed), clock: clock, timings: timings)
        opened.createRoom(name: "DS D", at: 0)
        room = opened
        let thread = Thread { [self] in loop() }
        thread.name = "MatchSticksTests.RoomDeadlineHost"
        thread.start()
    }

    var roomCode: MatchRoomCode? {
        condition.lock(); defer { condition.unlock() }
        return room.roomCode
    }

    var commands: [RoomDeadlineCommand] {
        condition.lock(); defer { condition.unlock() }
        return observed
    }

    var joins: [RoomDeadlineCommand] {
        commands.filter { if case .joinRoom = $0.command { return true }; return false }
    }

    var rejoins: [RoomDeadlineCommand] {
        commands.filter { if case .rejoinRoom = $0.command { return true }; return false }
    }

    var hasHeldReply: Bool {
        condition.lock(); defer { condition.unlock() }
        return !heldReply.isEmpty
    }

    @discardableResult
    func releaseHeldReply() -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        condition.lock()
        let peer = currentPeer
        let frames = heldReply
        heldReply = []
        condition.unlock()
        guard let peer, !frames.isEmpty else { return false }
        return writeFrames(frames, to: peer)
    }

    @discardableResult
    func stop() -> Bool {
        condition.lock()
        running = false
        condition.unlock()
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            condition.lock()
            let done = finished
            condition.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        condition.lock()
        let done = finished
        let closeNow = done && !closed
        closed = true
        condition.unlock()
        if closeNow { SocketCompat.closeSocket(fd) }
        return done
    }

    private func loop() {
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { break }
            guard SocketCompat.waitReadable(fd, timeoutMs: 50) else { continue }
            let peer = SocketCompat.acceptSocket(fd)
            guard peer >= 0 else { continue }
            condition.lock()
            acceptedCount += 1
            let ordinal = acceptedCount
            condition.unlock()
            serve(peer, connection: ordinal)
            writeLock.lock()
            condition.lock()
            if currentPeer == peer { currentPeer = nil }
            condition.unlock()
            SocketCompat.shutdownReadWrite(peer)
            SocketCompat.closeSocket(peer)
            writeLock.unlock()
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    private func serve(_ peer: Int32, connection: Int) {
        _ = SocketCompat.setBlocking(peer)
        _ = SocketCompat.setReceiveTimeout(peer, seconds: 0, microseconds: 20_000)
        _ = SocketCompat.setSendTimeout(peer, seconds: 1, microseconds: 0)
        condition.lock()
        currentPeer = peer
        condition.unlock()
        var stream = MatchRoomFrameStream()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            condition.lock()
            let active = running
            condition.unlock()
            guard active else { return }
            let count = SocketCompat.receive(peer, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 {
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { return }
                continue
            }
            for step in stream.feed(Array(buffer[0 ..< count])) {
                guard case .frame(let data) = step,
                      case .success(.command(let command)) = MatchRoomFrame.decode(data) else { continue }
                condition.lock()
                let now = clock.now()
                observed.append(RoomDeadlineCommand(connection: connection, at: now, command: command))
                let sender: MatchRoomSender
                switch command {
                case .joinRoom, .rejoinRoom:
                    sender = .unassociated
                case .heartbeat(_, let memberID):
                    sender = .member(memberID)
                default:
                    sender = command.envelope.map { MatchRoomSender.member($0.memberID) } ?? .unassociated
                }
                let frames = absorb(room.receive(command, from: sender, at: now))
                var close = false
                var hold = false
                if case .rejoinRoom = command {
                    rejoinCount += 1
                    if rejoinCount == 1 {
                        close = closeFirstRejoin
                        hold = holdFirstRejoin
                        if hold { heldReply = frames }
                    }
                }
                condition.unlock()
                if close { return }
                if !hold {
                    writeLock.lock()
                    _ = writeFrames(frames, to: peer)
                    if duplicateReplies { _ = writeFrames(frames, to: peer) }
                    writeLock.unlock()
                }
            }
        }
    }

    /// 调用方持 condition。
    private func absorb(_ outputs: [MatchRoomOutput]) -> [Data] {
        var frames: [Data] = []
        for output in outputs {
            guard case .transmit(.event(let event)) = output,
                  let frame = try? MatchRoomFrame.encode(.event(event)) else { continue }
            if case .joined(_, let memberID, _, _, _) = event { member = memberID }
            frames.append(frame)
        }
        return frames
    }

    /// 调用方持 writeLock；当前连接已经换掉时不写旧描述符。
    private func writeFrames(_ frames: [Data], to peer: Int32) -> Bool {
        condition.lock()
        let current = currentPeer == peer
        condition.unlock()
        guard current else { return false }
        var data = Data()
        for frame in frames { data.append(frame) }
        return data.isEmpty || SocketCompat.sendAll(peer, data)
    }
}

func matchRoomTransportRoomLostDeadlineTests() {
    let timings = MatchRoomTimings()
    let lostAt: TimeInterval = 1
    let firstRejoinAt: TimeInterval = 2
    let deadline = lostAt + timings.roomLostTimeout

    func scene(_ seed: UInt64, closeFirstRejoin: Bool = true, holdFirstRejoin: Bool = false,
               duplicateReplies: Bool = false)
        -> (clock: RoomSteppingClock, host: RoomDeadlineHost, member: MatchRoomClientTransport,
            outputs: RoomMailbox, originalMember: MatchRoomMemberID)? {
        let clock = RoomSteppingClock(0)
        guard let host = RoomDeadlineHost(seed: seed, timings: timings, clock: clock,
                                          closeFirstRejoin: closeFirstRejoin, holdFirstRejoin: holdFirstRejoin,
                                          duplicateReplies: duplicateReplies),
              let endpoint = host.endpoint, let code = host.roomCode else {
            check(false, "deadline host starts on an ephemeral loopback port")
            return nil
        }
        var configuration = MatchRoomClientTransport.Configuration.default(endpoint: endpoint, timings: timings,
                                                                           binding: .loopback)
        configuration.tickInterval = 0.05
        configuration.reconnectInterval = 1
        let member = MatchRoomClientTransport(random: roomWireRandom(seed ^ 0x377), clock: clock,
                                              timings: timings, configuration: configuration)
        let outputs = RoomMailbox()
        member.onOutput = { [outputs] in outputs.append($0) }
        guard (try? member.start()) != nil else {
            check(false, "deadline member starts")
            host.stop()
            return nil
        }
        member.join(code: code, name: "DS A")
        guard roomWireWait(5, until: { member.memberID != nil && host.joins.count == 1 }),
              let original = member.memberID else {
            check(false, "first normal join succeeds over real TCP")
            member.stop()
            host.stop()
            return nil
        }
        check(host.joins.first?.at == 0 && member.stage == .inRoom,
              "first normal join is received once at time zero")
        return (clock, host, member, outputs, original)
    }

    func interruptAfterHandshake(_ scene: (clock: RoomSteppingClock, host: RoomDeadlineHost,
                                           member: MatchRoomClientTransport, outputs: RoomMailbox,
                                           originalMember: MatchRoomMemberID),
                                 firstRejoinClock: TimeInterval? = nil) -> Bool {
        scene.clock.set(lostAt)
        scene.member.dropLink()
        guard roomWireWait(3, until: { scene.member.stage == .hostLost && scene.member.linkState == .waiting }) else {
            check(false, "the first disconnect enters hostLost")
            return false
        }
        scene.clock.set(firstRejoinClock ?? firstRejoinAt)
        guard roomWireWait(5, until: { scene.host.rejoins.count == 1 }) else {
            check(false, "the host actually receives the first rejoin before the deadline")
            return false
        }
        guard roomWireWait(3, until: {
            scene.member.stage == .rejoining
                && (scene.member.linkState == .waiting || scene.host.hasHeldReply)
        }) else {
            check(false, "the handshake connection is interrupted or its reply is held")
            return false
        }
        return true
    }

    func checkStopped(_ member: MatchRoomClientTransport, _ host: RoomDeadlineHost, _ label: String) {
        member.stop()
        check(roomWireWaitIdle(member.resources), "\(label): the member releases its link and thread")
        check(host.stop(), "\(label): the host thread exits and its listener is released")
    }

    func expired(_ offset: TimeInterval, queued: Bool, seed: UInt64, label: String) {
        guard let scene = scene(seed) else { return }
        defer { scene.member.stop(); scene.host.stop() }
        guard interruptAfterHandshake(scene) else { return }
        let firstRequest = scene.host.rejoins.first?.command
        if queued {
            let jumped = RoomLog<Bool>()
            scene.member.onEvent = { event in
                if case .linkUp = event, jumped.all.isEmpty {
                    jumped.append(true)
                    scene.clock.set(deadline)
                }
            }
            // establishLink 在期限内排队；linkUp 输出之后、flushOutbox 之前恰好到点。
            scene.clock.set(deadline - 0.1)
        } else {
            scene.clock.set(deadline + offset)
        }
        check(roomWireWait(5, until: {
            scene.outputs.local.contains(.roomEnded(.hostLost)) && scene.member.stage == .entry
        }), "\(label): the deadline ends the room without waiting for a periodic poll")
        check(roomWireWait(3, until: { scene.member.linkState == .idle }),
              "\(label): the completed connection is closed when the room ends")
        check(scene.member.memberID == nil && scene.member.roomID == nil && scene.member.roomCode == nil
              && scene.member.snapshot == nil && scene.member.match == nil && !scene.member.isReady,
              "\(label): identity, room state and match state are cleared")
        scene.clock.set(deadline + 4)
        _ = scene.member.poll()
        check(scene.outputs.local.filter { $0 == .roomEnded(.hostLost) }.count == 1,
              "\(label): roomEnded(.hostLost) is emitted exactly once")

        // 到期退出后重新正常入房。房主顺序处理连接，因此这时也已经收完旧链路上可能存在的全部字节。
        scene.member.onEvent = nil
        scene.clock.set(deadline + 5)
        if let code = scene.host.roomCode {
            scene.member.join(code: code, name: "DS N")
        }
        check(roomWireWait(5, until: {
            scene.member.stage == .inRoom && scene.member.memberID != nil
                && scene.member.memberID != scene.originalMember && scene.host.joins.count == 2
        }), "\(label): a fresh normal join after expiry is clean and gets a new identity")
        let overdue = scene.host.rejoins.filter { $0.at >= deadline }
        check(overdue.isEmpty,
              "\(label): the host receives zero old rejoin frames at or after \(deadline) (all rejoins: \(scene.host.rejoins))")
        check(scene.host.rejoins.count == 1 && scene.host.rejoins.first?.command == firstRequest,
              "\(label): only the pre-deadline handshake was received; no cached copy survives the exit")
        check(scene.outputs.local.filter { $0 == .roomEnded(.hostLost) }.count == 1
              && scene.outputs.safety.map(\.reason) == [.hostLost],
              "\(label): no duplicate room end, repeated disable or automatic enable follows")
        checkStopped(scene.member, scene.host, label)
    }

    func rejoinDigest(_ entries: [RoomDeadlineCommand]) -> String {
        entries.map { "conn=\($0.connection)@\($0.at):\($0.command)" }.joined(separator: ", ")
    }

    // 总期限之前：同一请求号跨连接重发，房主幂等确认，身份恢复；再次断线仍能正常接回。
    // 首次重连在 deadline - 2 发出、deadline - 0.1 重试：既贴近总期限（仍早于 deadline），又保证重试距首次发出
    // 仅 1.9s < joinTimeout(5s)、nextConnectAt（首次发出 + reconnectInterval = deadline - 1）早于重试时刻，
    // 不会在重连发出前被 poll 按单次请求超时退回 hostLost 换新请求号（#449）。
    guard let early = scene(0x3770_0001, duplicateReplies: true) else { return }
    defer { early.member.stop(); early.host.stop() }
    guard interruptAfterHandshake(early, firstRejoinClock: deadline - 2) else { return }
    early.clock.set(deadline - 0.1)
    let earlyAccepted = roomWireWait(5, until: {
        early.member.stage == .inRoom && early.host.rejoins.count == 2
            && early.outputs.local.filter { $0 == .reattached }.count == 1
    })
    let earlyRejoins = early.host.rejoins
    check(earlyAccepted,
          "before the deadline: the cached rejoin is sent and accepted (stage=\(early.member.stage), link=\(early.member.linkState), rejoins=[\(rejoinDigest(earlyRejoins))], reattached=\(early.outputs.local.filter { $0 == .reattached }.count))")
    check(earlyRejoins.count == 2 && earlyRejoins[0].command == earlyRejoins[1].command,
          "before the deadline: the retried handshake keeps its request ID and resume token (count=\(earlyRejoins.count), stage=\(early.member.stage), link=\(early.member.linkState), rejoins=[\(rejoinDigest(earlyRejoins))])")
    check(early.member.memberID == early.originalMember && !early.member.isReady && early.member.match == nil
          && early.outputs.local.filter { $0 == .reattached }.count == 1,
          "before the deadline: duplicate requests and replies restore the same identity exactly once, not Ready (memberID=\(String(describing: early.member.memberID)), original=\(early.originalMember), ready=\(early.member.isReady), match=\(String(describing: early.member.match)), reattached=\(early.outputs.local.filter { $0 == .reattached }.count))")
    early.clock.set(deadline + 1)
    early.member.dropLink()
    check(roomWireWait(3, until: { early.member.stage == .hostLost }), "a second real disconnect is observed")
    early.clock.set(deadline + 2)
    let earlySecondAccepted = roomWireWait(5, until: {
        early.member.stage == .inRoom && early.host.rejoins.count == 3
            && early.outputs.local.filter { $0 == .reattached }.count == 2
    })
    let earlyAllRejoins = early.host.rejoins
    check(earlySecondAccepted,
          "repeated disconnects reconnect normally with a fresh request for the new loss period (stage=\(early.member.stage), rejoins=[\(rejoinDigest(earlyAllRejoins))])")
    check(early.member.memberID == early.originalMember
          && early.outputs.safety.map(\.reason) == [.hostLost, .hostLost]
          && !early.outputs.local.contains { if case .roomEnded = $0 { return true }; return false },
          "repeated recovery preserves identity and never emits a room end or automatic enable")
    checkStopped(early.member, early.host, "before deadline")

    expired(0, queued: false, seed: 0x3770_0002, label: "exactly at deadline during establish")
    expired(0.2, queued: false, seed: 0x3770_0003, label: "after deadline during establish")
    expired(0, queued: true, seed: 0x3770_0004, label: "handshake queued before deadline but flushed at deadline")

    // 已接通的重连在期限内发出，确认被扣到恰好到点：经真实 TCP 送达也不接受，且不再发握手。
    guard let late = scene(0x3770_0005, closeFirstRejoin: false, holdFirstRejoin: true) else { return }
    defer { late.member.stop(); late.host.stop() }
    guard interruptAfterHandshake(late) else { return }
    check(late.member.linkState == .connected && late.host.hasHeldReply,
          "late reply: the rejoin link is connected and its confirmation is held")
    late.clock.set(deadline)
    check(late.host.releaseHeldReply(), "late reply: the held confirmation is really written to the TCP link")
    check(roomWireWait(5, until: {
        late.member.stage == .entry && late.outputs.local.contains(.roomEnded(.hostLost))
    }), "late reply: a confirmation delivered exactly at the deadline is rejected")
    check(roomWireWait(3, until: { late.member.linkState == .idle })
          && late.host.rejoins.count == 1 && late.host.rejoins.first?.at == firstRejoinAt,
          "late reply: the link is cleaned up and no further handshake is sent")
    check(late.outputs.local.filter { $0 == .roomEnded(.hostLost) }.count == 1
          && late.outputs.safety.map(\.reason) == [.hostLost] && !late.outputs.local.contains(.reattached),
          "late reply: one hostLost ending, one initial disable, no reattachment or automatic enable")
    checkStopped(late.member, late.host, "late reply")

    // #406：期限内排好旧握手，linkUp 回调里恰好到点并主动离房。离房已经清掉成员状态，
    // 但队列里的旧握手也必须失效；随后重新入房要拿到干净的新身份。
    guard let leaving = scene(0x4060_0001) else { return }
    defer { leaving.member.stop(); leaving.host.stop() }
    guard interruptAfterHandshake(leaving) else { return }
    let left = RoomLog<Bool>()
    leaving.member.onEvent = { event in
        if case .linkUp = event, left.all.isEmpty {
            left.append(true)
            leaving.clock.set(deadline)
            leaving.member.leave()
        }
    }
    leaving.clock.set(deadline - 0.1)
    check(roomWireWait(5, until: {
        !left.all.isEmpty && leaving.member.stage == .entry && leaving.member.linkState == .idle
            && leaving.outputs.local.contains(.roomEnded(.left))
    }), "leave at deadline: the active leave finishes and releases the rejoin link")
    check(leaving.member.memberID == nil && leaving.member.roomID == nil && leaving.member.roomCode == nil
          && leaving.member.snapshot == nil && leaving.member.match == nil && !leaving.member.isReady,
          "leave at deadline: identity, room, match and Ready state are cleared")
    leaving.member.onEvent = nil
    leaving.clock.set(deadline + 1)
    if let code = leaving.host.roomCode {
        leaving.member.join(code: code, name: "DS N")
    }
    check(roomWireWait(5, until: {
        leaving.member.stage == .inRoom && leaving.member.memberID != nil
            && leaving.member.memberID != leaving.originalMember && leaving.host.joins.count == 2
    }), "leave at deadline: a fresh join succeeds and gets a new identity")
    check(leaving.host.rejoins.map(\.at) == [firstRejoinAt],
          "leave at deadline: the host receives only the first rejoin at \(firstRejoinAt), never the queued stale copy (got \(leaving.host.rejoins))")
    check(leaving.outputs.local.filter { $0 == .roomEnded(.left) }.count == 1
          && !leaving.outputs.local.contains(.roomEnded(.hostLost))
          && !leaving.outputs.local.contains(.reattached)
          && leaving.outputs.safety.map(\.reason) == [.hostLost],
          "leave at deadline: one active-left ending, no hostLost ending, reattachment, repeated disable or automatic enable")
    checkStopped(leaving.member, leaving.host, "leave at deadline")

    // 对照：正常在房主动离房仍把 leaveRoom 发给房主，不能跟失效握手一起被清掉。
    guard let normal = scene(0x4060_0002) else { return }
    defer { normal.member.stop(); normal.host.stop() }
    normal.clock.set(0.5)
    normal.member.leave()
    check(roomWireWait(5, until: {
        normal.host.commands.contains { command in
            if case .leaveRoom = command.command { return command.at == 0.5 }
            return false
        }
    }), "normal leave: the legal leaveRoom command still reaches the host")
    check(normal.member.stage == .entry && normal.member.linkState == .idle
          && normal.outputs.local.filter { $0 == .roomEnded(.left) }.count == 1
          && normal.outputs.safety.isEmpty && !normal.member.isReady,
          "normal leave: the member exits once without extra disable or stale Ready state")
    checkStopped(normal.member, normal.host, "normal leave")
}
