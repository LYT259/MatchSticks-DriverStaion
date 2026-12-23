import Foundation
// #187 的用例要直接调传输层的计数函数（internal）：那一拍的窗口很短，黑盒抓不住。其余用例照旧只用公开接口。
// 只在调试构建里用 @testable：release 构建里 DSCore 不带 -enable-testing，@testable 会让 scripts/build-app.sh 的
// universal release 构建（连 DSCoreTests 一起编）编不过。所有测试入口都是调试构建。
#if DEBUG
@testable import DSCore
#else
import DSCore
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif

// MARK: - 联机练习房间传输层：四个公开 Issue 的回归（#153 / #155 / #156 / #151）
//
// 真实回环套接字加真实线程，端口 0，可以与本机其他测试同时跑。要「卡住」的场景一律用停读的对端把两头的内核缓冲顶满，
// 这一点在断言里单独核对。四条都是先在没修的代码上红过、再修到绿的；红日志留在 verification-artifacts 里。
//
// #153 成员端先 send 再交付安全输出：send 可能堵到发送超时，失能之类的输出不能排在它后面。
// #155 房主 stop() 漏掉排空中的连接；排空到期只看队列里还剩不剩帧。
// #156 出站队列的时限与成员端的读取时长按墙上时间算，换成注入的单调时钟。
// #151 时钟滤波每收一帧都要把整个窗口扫一遍找最小值，换成单调双端队列。
// #169 resources.openSockets 漏数「已摘牌、描述符还没关」的套接字：收尾一律先摘牌、后关描述符，交还之前都要算着。
// #170 排空到期那条时钟用例拿 openSockets 下降当「周期线程已接管」的判据，在 shutdown 叫不醒阻塞发送的平台上不成立；
//      改看周期线程自己报的 peerAbandoned 事件。

// MARK: 夹具

/// 带时间戳的输出记录：量「调用到送达」用了多久。传输层的回调在后台线程上发出来。
final class RoomTimedOutputs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(at: Date, outputs: [MatchRoomOutput])] = []

    func append(_ outputs: [MatchRoomOutput]) {
        lock.lock()
        stored.append((Date(), outputs))
        lock.unlock()
    }

    var all: [(at: Date, outputs: [MatchRoomOutput])] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// 第一次交付这类安全输出的时刻；还没送到为 nil。
    func firstDelivery(of reason: MatchRoomSafetyReason) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        for entry in stored {
            for output in entry.outputs {
                if case .disableAndAbort(let found, _) = output, found == reason { return entry.at }
            }
        }
        return nil
    }
}

/// 带时间戳的观测日志：事件之间的先后要看得出间隔的时候用。
final class RoomTimedLog<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let origin = Date()
    private var stored: [(at: TimeInterval, value: Value)] = []

    func append(_ value: Value) {
        lock.lock()
        stored.append((Date().timeIntervalSince(origin), value))
        lock.unlock()
    }

    func clear() {
        lock.lock()
        stored.removeAll()
        lock.unlock()
    }

    /// 每条 events 依次离日志建立多久（毫秒）。
    var all: [(ms: Int, value: Value)] {
        lock.lock()
        defer { lock.unlock() }
        return stored.map { (Int($0.at * 1000), $0.value) }
    }
}

/// 一次后台调用的起止时刻。
final class RoomCallTimes: @unchecked Sendable {
    private let lock = NSLock()
    private var startedAt: Date?
    private var finishedAt: Date?

    var started: Date? {
        lock.lock()
        defer { lock.unlock() }
        return startedAt
    }

    var finished: Date? {
        lock.lock()
        defer { lock.unlock() }
        return finishedAt
    }

    func begin() {
        lock.lock()
        startedAt = Date()
        lock.unlock()
    }

    func end() {
        lock.lock()
        finishedAt = Date()
        lock.unlock()
    }

    /// 等这次调用结束，返回它一共花了多久；超时为 nil。
    func duration(timeout: TimeInterval) -> TimeInterval? {
        let done = roomWireWait(timeout) { [self] in finished != nil }
        guard done, let from = startedAt, let to = finishedAt else { return nil }
        return to.timeIntervalSince(from)
    }
}

private func roomIssueSeconds(_ value: TimeInterval?) -> String {
    value.map { String(format: "%.3fs", $0) } ?? "never"
}

private func roomIssueMilliseconds(_ value: TimeInterval) -> String {
    String(format: "%.2f", value * 1000)
}

private func roomIssueIsLingering(_ event: MatchRoomTransportEvent) -> Bool {
    if case .threadsLingered = event { return true }
    return false
}

/// 手动时钟：平时停在一个值上；开了跳步之后每读一次走 `step` 秒。线程安全，可以交给带后台线程的传输层。
final class RoomSteppingClock: MatchRoomClock, @unchecked Sendable {
    private let lock = NSLock()
    private var base: TimeInterval
    private var step: TimeInterval = 0

    init(_ base: TimeInterval) {
        self.base = base
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        base += step
        return base
    }

    func set(_ time: TimeInterval, step: TimeInterval = 0) {
        lock.lock()
        base = time
        self.step = step
        lock.unlock()
    }
}

/// 脚本房主：拿纯核心状态机当房主，正常应答成员的命令，此外不出帧。时钟由调用方给。
/// 可以叫停读取：之后成员发来的字节全堵在两头的内核缓冲里（收下的连接接收缓冲压到了最小）。
/// 也可以往这条连接上不停地灌最近的一份快照。
final class RoomScriptHost: @unchecked Sendable {
    private let fd: Int32
    private let condition = NSCondition()
    private let writeLock = NSLock()
    private let clock: any MatchRoomClock
    private var running = true
    private var finished = false
    private var closed = false
    private var reading = true
    private var flooding = false
    private var room: MatchRoomHost
    private var member: MatchRoomMemberID?
    private var snapshotFrame = Data()
    private var client: Int32?
    private(set) var endpoint: MatchRoomTransportEndpoint?

    init?(seed: UInt64, timings: MatchRoomTimings, clock: any MatchRoomClock) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return nil }
        SocketCompat.setReuseAddress(fd)
        // 接收缓冲在监听套接字上就压到最小：连接收下之后再改不起作用（接收窗口在建连时已经定下），
        // 而这里要的正是「叫停读取之后，成员发来的帧很快把两头的内核缓冲顶满」。
        _ = roomWireShrinkReceiveBuffer(fd)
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
        var opened = MatchRoomHost(random: roomWireRandom(seed), clock: clock, timings: timings)
        opened.createRoom(name: "DS S")
        // 自动、过渡、手动各 1 秒：整局 = 1 秒提前量 + 3 秒
        opened.setDuration(1, for: .auto, at: 0)
        opened.setDuration(1, for: .transition, at: 0)
        opened.setDuration(1, for: .teleop, at: 0)
        room = opened
        let thread = Thread { [self] in loop() }
        thread.name = "MatchSticksTests.RoomScriptHost"
        thread.start()
    }

    var roomCode: MatchRoomCode? {
        condition.lock()
        defer { condition.unlock() }
        return room.roomCode
    }

    /// 在房主状态机上做一次本地操作，把它要发的帧写出去。
    func hostCall(_ body: (inout MatchRoomHost, TimeInterval) -> [MatchRoomOutput]) {
        condition.lock()
        let frames = absorb(body(&room, clock.now()))
        condition.unlock()
        write(frames)
    }

    /// 从现在起不再读成员发来的字节。
    func pauseReading() {
        condition.lock()
        reading = false
        condition.unlock()
    }

    /// 房主这头把成员的连接掐掉（只 shutdown；描述符照旧由循环线程收尾）。
    func closeClient() {
        condition.lock()
        reading = false
        let peer = client
        condition.unlock()
        guard let peer else { return }
        writeLock.lock()
        SocketCompat.shutdownReadWrite(peer)
        writeLock.unlock()
    }

    /// 不停地往这条连接上灌最近的一份快照，一块 64 KiB 地写，直到 stopFlooding()。
    /// 写得比成员读得快，成员那头的接收缓冲始终是满的。
    func startFlooding() {
        condition.lock()
        let frame = snapshotFrame
        let joined = member != nil
        flooding = true
        condition.unlock()
        guard joined, !frame.isEmpty else { return }
        let thread = Thread { [self, frame] in flood(frame) }
        thread.name = "MatchSticksTests.RoomScriptHostFlood"
        thread.start()
    }

    func stopFlooding() {
        condition.lock()
        flooding = false
        condition.unlock()
    }

    func stop() {
        condition.lock()
        running = false
        flooding = false
        condition.unlock()
        // 灌帧的那次写最多卡满发送超时（五秒），循环线程要等它回来才关连接
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            condition.lock()
            let done = finished
            condition.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        condition.lock()
        let closeNow = !closed && finished
        closed = true
        condition.unlock()
        if closeNow { SocketCompat.closeSocket(fd) }
    }

    private func flood(_ frame: Data) {
        var block = Data(capacity: 65_536)
        while block.count + frame.count <= 65_536 { block.append(frame) }
        while true {
            condition.lock()
            let live = running && flooding
            condition.unlock()
            guard live else { return }
            writeData(block)
        }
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
        var data = Data()
        for frame in frames { data.append(frame) }
        writeData(data)
    }

    /// 写是阻塞的（带发送超时）：回环上写得比成员读得快时内核会顶住，帧不会丢。
    private func writeData(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        condition.lock()
        let peer = client
        condition.unlock()
        guard let peer else { return }
        _ = SocketCompat.sendAll(peer, data)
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
            // 可能还有人在这条连接上写着（灌帧的线程）：等它回来了再关，这个描述符号不会被别人接手
            writeLock.lock()
            SocketCompat.shutdownReadWrite(accepted)
            SocketCompat.closeSocket(accepted)
            writeLock.unlock()
        }
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// 一条连接：读到命令就交给状态机应答；叫停读取之后一个字节也不读。
    private func serve(_ peer: Int32) {
        _ = SocketCompat.setBlocking(peer)
        _ = SocketCompat.setReceiveTimeout(peer, seconds: 0, microseconds: 20_000)
        _ = SocketCompat.setSendTimeout(peer, seconds: 5, microseconds: 0)
        _ = roomWireShrinkReceiveBuffer(peer)
        condition.lock()
        client = peer
        condition.unlock()
        var stream = MatchRoomFrameStream()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            condition.lock()
            let active = running
            let reading = self.reading
            condition.unlock()
            guard active else { return }
            guard reading else {
                Thread.sleep(forTimeInterval: 0.002)
                continue
            }
            let count = SocketCompat.receive(peer, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 {
                let code = SocketCompat.lastError
                guard SocketCompat.wouldBlock(code) || code == SocketCompat.eintr else { return }
                continue
            }
            for step in stream.feed(Array(buffer[0 ..< count])) {
                guard case .frame(let data) = step, case .success(.command(let command)) = MatchRoomFrame.decode(data) else { continue }
                condition.lock()
                let sender = member.map { MatchRoomSender.member($0) } ?? .unassociated
                let frames = absorb(room.receive(command, from: sender, at: nil))
                condition.unlock()
                write(frames)
            }
        }
    }
}

/// 在后台线程上不停拨成员端的 Ready，直到叫停。成员端每一次都真的往房主写一帧；
/// 发送一旦堵住，这个线程就卡在那一次调用里，这条链路的写锁也在它手里。
final class RoomReadyPump: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var count = 0
    private var callStarted: Date?
    private var finished = false

    func start(on transport: MatchRoomClientTransport) {
        let thread = Thread { [self, transport] in
            Thread.current.name = "MatchSticksTests.RoomReadyPump"
            var ready = true
            while step(on: transport, ready: ready) { ready.toggle() }
            lock.lock()
            finished = true
            lock.unlock()
        }
        thread.name = "MatchSticksTests.RoomReadyPumpThread"
        thread.start()
    }

    /// 拨一次。返回 false 表示该停了。
    private func step(on transport: MatchRoomClientTransport, ready: Bool) -> Bool {
        lock.lock()
        let live = running
        lock.unlock()
        guard live else { return false }
        let began = Date()
        lock.lock()
        callStarted = began
        lock.unlock()
        transport.setReady(ready)
        lock.lock()
        count += 1
        callStarted = nil
        lock.unlock()
        return true
    }

    /// 当前这一次调用已经进行了多久；不在调用中为 0。
    var currentCall: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return callStarted.map { Date().timeIntervalSince($0) } ?? 0
    }

    /// 线程已经退出。自己记一个标志，不用 Thread.isFinished：Windows 上的运行器没跑过它。
    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    var toggles: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    /// 等线程退出。要先调 stop()。
    func waitFinished(timeout: TimeInterval) -> Bool {
        roomWireWait(timeout) { [self] in isFinished }
    }

    /// 等到计数在原地停满 `quiet` 秒：发送已经堵住了。超时返回 false。
    func waitStalled(quiet: TimeInterval, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var last = toggles
        var stillSince = Date()
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
            let seen = toggles
            if seen != last {
                last = seen
                stillSince = Date()
                continue
            }
            if Date().timeIntervalSince(stillSince) >= quiet { return true }
        }
        return false
    }
}

/// 成员端链路线程上先后发生的事：收到的快照帧、测试打的标记、一次周期推进交出的输出。
enum RoomTraceEntry: Equatable {
    case snapshotFrame
    case marker
    case tickOutput
}

// MARK: - #153 安全输出先于发送

/// #153 的布景：成员端在一局运行中的比赛里，房主已经停止读取，成员端这条链路的发送缓冲已经被顶满——
/// 拨 Ready 的后台线程卡在一次 send 里（要等发送超时才回来），握着这条链路的写锁。
/// 发送超时给到 1500 毫秒：下面几条断言要看的都是远早于它的事。
/// `onLinkEvent`：链路事件到了，外加这份成员端传输——要在回调里读它的 resources 时用（#169）。回调在链路线程上发出来。
private func roomIssueBlockedSendScene(seed: UInt64, output: RoomTimedOutputs,
                                       onLinkEvent: ((MatchRoomClientTransport, MatchRoomTransportEvent) -> Void)? = nil)
    -> (host: RoomScriptHost, member: MatchRoomClientTransport, pump: RoomReadyPump)? {
    let timings = MatchRoomTimings(heartbeatInterval: 5, armingInterval: 0.5, memberTimeout: 8, hostTimeout: 9,
                                   roomLostTimeout: 20, reservationRetention: 15, startLead: 1, joinTimeout: 6)
    guard let host = RoomScriptHost(seed: seed, timings: timings, clock: MatchRoomSystemClock()),
          let endpoint = host.endpoint, let code = host.roomCode else {
        check(false, "the scripted host starts")
        return nil
    }
    var configuration = MatchRoomClientTransport.Configuration.default(endpoint: endpoint, timings: timings, binding: .loopback)
    configuration.tickInterval = 0.05
    configuration.reconnectInterval = 0.2
    configuration.limits.sendTimeoutMs = 1500
    let member = MatchRoomClientTransport(random: roomWireRandom(seed ^ 0x0B10C_5EED), timings: timings, configuration: configuration)
    let linkEvents = RoomTimedLog<MatchRoomTransportEvent>()
    member.onOutput = { [output] in output.append($0) }
    member.onEvent = { [linkEvents, onLinkEvent, weak member] event in
        linkEvents.append(event)
        if let onLinkEvent, let member { onLinkEvent(member, event) }
    }
    func dismantle() {
        host.stop()
        member.stop()
    }
    _ = try? member.start()
    member.join(code: code, name: "DS B")
    let joined = roomWireWait(4) { member.memberID != nil }
    member.setReady(true)
    host.hostCall { room, now in room.setReady(true, at: now) }
    let ready = joined && roomWireWait(4) { member.snapshot?.members.allSatisfy(\.isReady) == true }
    host.hostCall { room, now in room.startMatch(at: now) }
    let running = ready && roomWireWait(2 + timings.startLead) { member.currentPhase != nil }
    guard running else {
        check(false, "precondition: the member joins, gets both sides Ready and enters the running match")
        dismantle()
        return nil
    }
    host.pauseReading()
    let pump = RoomReadyPump()
    pump.start(on: member)
    let stuck = pump.waitStalled(quiet: 0.2, timeout: 20)
    let inside = pump.currentCall
    guard stuck, inside >= 0.2, !pump.isFinished else {
        check(false, "precondition: with its host no longer reading, a member that keeps sending ends up blocked inside one send "
              + "(\(pump.toggles) toggles, inside one call for \(roomIssueSeconds(inside)); stage \(member.stage), link \(member.linkState), "
              + "events \(linkEvents.all.map { "\($0.ms)ms: \($0.value)" }))")
        pump.stop()
        dismantle()
        return nil
    }
    return (host, member, pump)
}

func matchRoomTransportSafetyBeforeSendLeaveTests() {
    // 比赛进行中主动离房：失能并中止这一局要先交出去，离房命令才写套接字。
    // 旧写法先 flush 再交付：这一写要等别人那一次堵着的 send 超时才拿得到写锁，失能输出跟着晚一个发送超时。
    let delivered = RoomTimedOutputs()
    guard let scene = roomIssueBlockedSendScene(seed: 0x1E7A_0001, output: delivered) else { return }
    let host = scene.host
    let member = scene.member
    let pump = scene.pump
    defer { pump.stop(); host.stop(); member.stop() }
    let call = RoomCallTimes()
    let thread = Thread {
        call.begin()
        member.leave()
        call.end()
    }
    thread.start()
    var latency: TimeInterval?
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline, latency == nil {
        if let at = delivered.firstDelivery(of: .leftRoom), let began = call.started {
            latency = at.timeIntervalSince(began)
        } else {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }
    // 调用本身可以慢：离房命令那一写要等写锁。输出先送到才是这里要验的。
    pump.stop()
    let waited = call.duration(timeout: 6)
    check(waited != nil, "leave() does return (after \(roomIssueSeconds(waited)))")
    check(latency.map { $0 < 0.2 } == true,
          "leave() hands disableAndAbort(.leftRoom) to the upper layer at once, long before the 1500 ms send timeout "
          + "(delivered after \(roomIssueSeconds(latency)); leave() itself returned after \(roomIssueSeconds(waited)))")
    // 那一局是以失能收的尾，房间里不再有本机
    check(roomWireWait(4) { member.stage == .entry }, "the member ends up back at the entry (stage \(member.stage))")
}

func matchRoomTransportSafetyBeforeSendRoomClosedTests() {
    // 房主关房。链路线程读到 roomClosed 就该把失能交出去；它自己的 flush 同样排在后面，而且拿不到写锁就不等。
    // 布景再垫一个线程：它在拨 Ready 的线程之后又排上一帧，随即也卡在那把写锁上——此后成员端的出站队列不空，
    // 链路线程只要去等那把锁就再也读不到关房帧。未修的代码上关房的失能输出因此整段送不出去，成员端最后等来的是「房主失联」。
    let delivered = RoomTimedOutputs()
    guard let scene = roomIssueBlockedSendScene(seed: 0x1E7A_0002, output: delivered) else { return }
    let host = scene.host
    let member = scene.member
    let pump = scene.pump
    defer { pump.stop(); host.stop(); member.stop() }
    let queued = RoomCallTimes()
    let third = Thread {
        queued.begin()
        member.setReady(false)
        queued.end()
    }
    third.start()
    let began = roomWireWait(4) { queued.started != nil }
    Thread.sleep(forTimeInterval: 0.05)
    let closedAt = Date()
    host.hostCall { room, now in room.closeRoom(at: now) }
    var latency: TimeInterval?
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline, latency == nil {
        if let at = delivered.firstDelivery(of: .roomClosed) {
            latency = at.timeIntervalSince(closedAt)
        } else {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }
    pump.stop()
    let thirdWaited = queued.duration(timeout: 6)
    let pumpDone = pump.waitFinished(timeout: 6)
    check(began && thirdWaited != nil && pumpDone, "the third caller's setReady and the stuck toggle both do return")
    check(latency.map { $0 < 0.2 } == true,
          "a roomClosed frame hands disableAndAbort(.roomClosed) to the upper layer at once, long before the 1500 ms send timeout "
          + "(delivered after \(roomIssueSeconds(latency)))")
}

func matchRoomTransportSafetyBeforeSendLinkLostTests() {
    // 房主把连接掐了。链路线程读到 EOF，按房主失联处理：失能要先交出去，再去给这条链路的描述符收尾。
    // 收尾要等还卡在它上面的那一次 send 回来，最多等半秒。macOS / Linux 和 CI 的 Windows Server 2025 上 shutdown
    // 叫得醒卡着的 send，两种次序在这些平台上看不出快慢：这一条修前修后都绿。
    // 只有 shutdown 叫不醒的版本（Windows 11 build 26300）上修前才会晚到半个上限，那一端没有自动化在跑。
    let delivered = RoomTimedOutputs()
    // #169：上层被告知「链路断了」的那一刻，这条链路的套接字还算不算在本传输手里。
    let readings = RoomLog<MatchRoomTransportResources>()
    guard let scene = roomIssueBlockedSendScene(seed: 0x1E7A_0003, output: delivered, onLinkEvent: { member, event in
        if case .linkDown = event { readings.append(member.resources) }
    }) else { return }
    let host = scene.host
    let member = scene.member
    let pump = scene.pump
    defer { pump.stop(); host.stop(); member.stop() }
    let closedAt = Date()
    host.closeClient()
    var latency: TimeInterval?
    let deadline = Date().addingTimeInterval(4)
    while Date() < deadline, latency == nil {
        if let at = delivered.firstDelivery(of: .hostLost) {
            latency = at.timeIntervalSince(closedAt)
        } else {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }
    pump.stop()
    check(pump.waitFinished(timeout: 6), "the stuck toggle does return once the host has hung up")
    check(latency.map { $0 < 0.2 } == true,
          "the peer hanging up hands disableAndAbort(.hostLost) to the upper layer at once, before the link's socket is drained "
          + "(delivered after \(roomIssueSeconds(latency)))")
    // #169：链路是在锁内先摘掉的，解锁之后才交付输出与事件，最后才给描述符收尾。所以上层在 linkDown 回调里读 resources 时，
    // 这条链路的套接字还开着，连 shutdown 都没做，openSockets 必须还算着它。三端都成立，与 shutdown 叫不叫得醒卡着的发送无关。
    check(!readings.all.isEmpty && readings.all.first?.openSockets == 1,
          "#169: when the upper layer is told the link is down, the link's socket is still counted (read "
          + "\(readings.all.map { "\($0.openSockets)" }.joined(separator: ", ")) after the link went down)")
    host.stop()
    member.stop()
    check(member.resources.isIdle,
          "#169: once the transport is stopped and the link's socket has been handed back, nothing is counted (\(member.resources))")
    roomIssueDroppedLinkStaysCountedTests()
}

/// 成员端的链路观测：一个脚本房主加一个成员端，记下每次 linkDown 回调里读到的 resources。
/// 回调在链路线程上发出来，不持锁。`onOutput` 在 start() 之前装好。返回 nil 表示布景没搭起来（已经记了失败）。
private func roomIssueLinkDownReadings(seed: UInt64,
                                       onOutput: ((MatchRoomClientTransport, MatchRoomCode, [MatchRoomOutput]) -> Void)? = nil)
    -> (host: RoomScriptHost, member: MatchRoomClientTransport, readings: RoomLog<MatchRoomTransportResources>)? {
    let timings = MatchRoomTimings(heartbeatInterval: 5, armingInterval: 0.5, memberTimeout: 8, hostTimeout: 9,
                                   roomLostTimeout: 20, reservationRetention: 15, startLead: 1, joinTimeout: 6)
    guard let host = RoomScriptHost(seed: seed, timings: timings, clock: MatchRoomSystemClock()),
          let endpoint = host.endpoint, let code = host.roomCode else {
        check(false, "the scripted host starts")
        return nil
    }
    let member = MatchRoomClientTransport(random: roomWireRandom(seed ^ 0x11ED_D205), timings: timings,
                                          endpoint: endpoint, binding: .loopback)
    let readings = RoomLog<MatchRoomTransportResources>()
    member.onEvent = { [readings, weak member] event in
        guard case .linkDown = event, let member else { return }
        readings.append(member.resources)
    }
    member.onOutput = { [weak member, onOutput] outputs in
        guard let onOutput, let member else { return }
        onOutput(member, code, outputs)
    }
    _ = try? member.start()
    member.join(code: code, name: "DS D")
    guard roomWireWait(4, until: { member.memberID != nil }) else {
        check(false, "precondition: the member joins the scripted host (stage \(member.stage), link \(member.linkState))")
        member.stop()
        host.stop()
        return nil
    }
    return (host, member, readings)
}

/// #169 成员端：另外两条摘链路的路径。链路一律在锁内先摘掉，解锁之后才交付输出与事件，最后才给描述符收尾（#153）。
/// 所以上层在 linkDown 回调里读 resources 时，这条链路的套接字还开着，连 shutdown 都没做，openSockets 必须是 1。
/// 两条都三端成立，与 shutdown 叫不叫得醒卡着的调用无关。
private func roomIssueDroppedLinkStaysCountedTests() {
    let readingsText = { (readings: RoomLog<MatchRoomTransportResources>) in
        readings.all.map { "\($0.openSockets)" }.joined(separator: ", ")
    }
    // ① 房主关房：成员端读到 roomClosed 回到入口，下一次周期推进发现链路不再需要。
    if let scene = roomIssueLinkDownReadings(seed: 0x1E7A_0011) {
        let host = scene.host
        let member = scene.member
        let readings = scene.readings
        defer { member.stop(); host.stop() }
        host.hostCall { room, now in room.closeRoom(at: now) }
        let dropped = roomWireWait(4, until: { readings.all.first != nil })
        check(dropped, "precondition: closing the room makes the member drop its link (stage \(member.stage), link \(member.linkState))")
        check(readings.all.count == 1 && readings.all.first?.openSockets == 1,
              "#169: when the room closes, the link the member drops is still counted at the moment the upper layer is told "
              + "(read \(readingsText(readings)))")
        member.stop()
        check(member.resources.isIdle,
              "#169: once the transport is stopped and the socket has been handed back, nothing is counted (\(member.resources))")
    }
    // ② stop() 自己看到的链路。正常顺序下 stop() 里的 leave() 已经把链路放掉了——那是 releaseLinkIfCurrent，
    // 先收尾、后交付。但「已离房」的输出是在调用 stop() 的线程上发出来的，应用可能在那个回调里又入一次房，
    // stop() 再上锁时链路就还在，得由 stop() 自己摘。做法同 matchRoomTransportStopReleasesLateLinkTests。
    let rejoined = RoomLog<Int>()
    let late = roomIssueLinkDownReadings(seed: 0x1E7A_0012, onOutput: { member, code, outputs in
        let left = outputs.contains { output -> Bool in
            if case .local(.roomEnded(.left)) = output { return true }
            return false
        }
        guard left, rejoined.all.isEmpty else { return }
        rejoined.append(1)
        member.join(code: code, name: "DS A")
    })
    if let scene = late {
        let host = scene.host
        let member = scene.member
        let readings = scene.readings
        defer { host.stop() }
        member.stop()
        check(rejoined.all.count == 1,
              "precondition: the member goes back into the room while stop() is handing over its outputs (stage \(member.stage))")
        check(readings.all.count == 1 && readings.all.first?.openSockets == 1,
              "#169: when stop() itself takes the link down, the link's socket is still counted at the moment the upper layer is told "
              + "(read \(readingsText(readings)))")
        check(!member.isRunning && member.resources.isIdle,
              "#169: once stop() has taken the link down and the socket has been handed back, nothing is counted (\(member.resources))")
    }

    // ③ #187 同一个句柄同时挂在名单与待释放名单上，只数一次。
    // 出站队列溢出时写线程先进 finishWriting，把句柄记进待释放名单；调用方解锁之后才走 retireConnection，把连接从名单里
    // 摘掉。这一拍里 resources 把它数了两遍。真实的窗口在 macOS / Linux 上只有几十微秒，测试又拿不到连接的句柄对象，
    // 黑盒抓不住，所以直接对着计数函数摆出这个状态。
    #if DEBUG
    func freshSocket() -> MatchRoomSocketOwner {
        let owner = MatchRoomSocketOwner(SocketCompat.tcpSocket())
        check(owner.isReleased == false && owner.isRetired == false, "precondition: a fresh socket is open")
        return owner
    }
    let shared = freshSocket()
    check(MatchRoomSocketOwner.openSocketCount(listed: [shared], retiring: [shared], listening: nil) == 1,
          "#187: a handle that is both a listed connection and retiring is counted once")
    check(MatchRoomSocketOwner.openSocketCount(listed: [shared], retiring: [shared], listening: shared) == 1,
          "#187: the same when it is also the listener")
    let other = freshSocket()
    check(MatchRoomSocketOwner.openSocketCount(listed: [shared], retiring: [other], listening: nil) == 2,
          "two different handles are counted twice")
    let handedBack = freshSocket()
    handedBack.retire()
    check(MatchRoomSocketOwner.openSocketCount(listed: [handedBack], retiring: [handedBack, shared], listening: nil) == 1,
          "#187: a handle already handed back is not counted")
    shared.retire()
    other.retire()
    #else
    // release 构建里拿不到 internal 接口（文件头的说明）；这一节只在调试构建里编
    check(true, "#187: the white-box counting checks are compiled in debug builds only")
    #endif
}

// MARK: - #155 房主 stop() 接管排空中的连接；排空到期不看队列

func matchRoomTransportStopCutsStuckWriterTests() {
    // 一条连接的写线程正卡在一次发送里（成员停读、缓冲已满），不关对端，直接 stop()。
    // stop() 一开始就把运行标志放倒了，周期线程随即退出，再没有人去切断这条排空中的连接。
    // 旧写法只看 connections：这条连接刚被 closeRoom() 挪进了 draining，谁也没接管。stop() 白等满三秒才返回，
    // 写线程与描述符都还留着，要到发送超时才自己收尾。
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 60        // 这里只看 stop()
    guard let scene = roomWireSlowPeerScene(seed: 0x5700_5700, limits: limits, sendTimeoutMs: 60_000) else { return }
    let host = scene.host
    let events = scene.events
    let before = roomWireOpenDescriptors()
    defer { scene.stalled.close(); host.stop() }
    // 出到 20 万帧：每帧 137 字节，一共约 27 MB。写线程卡不卡在发送上，取决于内核缓冲能吞多少，而 Windows 的回环缓冲
    // 会变：CI 的 runner 上同一个布景连做四轮，写线程分别累计发出 4.0、4.9、4.3、5.6 MB 才卡住（2026-12-07 实测）。
    // 原先出的 4 万帧是 5.5 MB，正好卡在边上，有过一次全被吞下、写线程没卡住的事。发送超时给到 60 秒，这里只看 stop()。
    _ = roomWireToggleReady(host, count: 200_000)
    check(host.resources.liveThreads > 2, "precondition: the stalled member still has its own writer thread (\(host.resources))")
    let held = host.resources
    check(held.openSockets == 2, "precondition: the listener and the stalled member's connection are both held (\(held))")
    // #169：stop() 是先摘牌、再排空（上限半秒，按真实时间等）、最后才关描述符的。摘牌到描述符交还之间，这条连接的套接字
    // 还开着、写线程还卡在它上面，resources.openSockets 必须照样算着它。没修的代码一摘牌就不数了。所以 stop() 放在
    // 别的线程上跑，等它把运行标志放倒（那是在同一把锁里跟摘牌一起做的）就读一次。这一步三端都成立：卡着的写线程
    // 要等排空上限过完才会被 shutdown，叫不叫得醒是之后的事。
    let stopCall = RoomCallTimes()
    let stopping = Thread {
        stopCall.begin()
        host.stop()
        stopCall.end()
    }
    stopping.start()
    let takenDown = roomWireWait(4, until: { !host.isRunning })
    var atHandover: MatchRoomTransportResources?
    var kernelBefore: Int?
    var kernelAfter: Int?
    if takenDown {
        // 描述符数前后各取一次：读 resources 的那一瞬之间可能正好有一个交还了
        kernelBefore = roomWireOpenDescriptors()
        atHandover = host.resources
        kernelAfter = roomWireOpenDescriptors()
    }
    let stillStopping = stopCall.finished == nil
    let taken = stopCall.duration(timeout: 8) ?? 999
    let lingered = events.all.contains(where: roomIssueIsLingering)
    // 读数要在窗口里面取的才算数：stop() 当时还没返回，而且它确实为卡住的写线程等满了排空上限（半秒）
    check(takenDown && stillStopping && taken >= 0.4,
          "precondition: the reading was taken while stop() was still waiting out its drain bound for the stalled writer "
          + "(stop() took \(taken)s, read \(atHandover.map { "\($0)" } ?? "nothing"))")
    check(atHandover.map { $0.openSockets >= 1 } == true,
          "#169: right after stop() has taken the room down, the stalled member's socket is still counted while its writer "
          + "is stuck in send (read \(atHandover.map { "\($0)" } ?? "nothing"); before stop() \(held))")
    let kernelIdle = host.resources.isIdle ? roomWireOpenDescriptors() : nil
    #if os(Windows)
    // Windows 上 shutdown 叫不叫得醒卡在发送上的写线程，看版本。CI 用的 Windows Server 2025 上，卡着的 send 在 shutdown
    // 的同一毫秒以 10053 返回（2026-12-07 在 runner 上实测）；Windows 11 build 26300 上叫不醒，写线程要到发送超时才回
    //（2026-12-06 在虚拟机里实测）。两种结果都对，下面都认：叫醒了，stop() 在排空上限附近返回、资源放净；
    // 没叫醒，等满线程上限后如实上报，写线程随后自己收尾。
    check(taken < 4.5, "either way stop() returns well before the 60000 ms send timeout (took \(taken)s)")
    check(lingered || host.resources.isIdle,
          "when it reports no lingering thread, the writer and its socket are gone by the time stop() returns "
          + "(lingered \(lingered), \(host.resources))")
    check(lingered || taken < 1.5,
          "and then stop() returned at the drain bound, not after its three-second thread timeout (took \(taken)s)")
    // 对端一关，卡着的写线程在哪个 Windows 版本上都立刻返回
    scene.stalled.close()
    check(roomWireWaitIdle(host.resources, timeout: 6), "the stuck writer is gone in the end (\(host.resources))")
    #else
    check(taken < 1.5,
          "stop() cuts the stuck writer at the drain bound and returns long before its three-second wait is over (took \(taken)s)")
    check(host.resources.isIdle, "by the time stop() returns the writer is gone and its socket is retired (\(host.resources))")
    check(!lingered, "nothing lingers on this platform, so stop() reports none (got \(events.all))")
    #endif
    // 再与进程自己的描述符数对一遍：数出来的既不能少（还开着的没数进去），也不能多（交还了还记着）
    if let seen = atHandover, let low = kernelAfter, let high = kernelBefore, let idle = kernelIdle {
        check(low - idle <= seen.openSockets && seen.openSockets <= high - idle,
              "#169: that reading matches the descriptors the process still had open "
              + "(\(seen.openSockets) counted, \(low) to \(high) still open besides \(idle))")
    }
    // 卡着的写线程回来、套接字交还之后，这条连接才不再计入
    scene.stalled.close()
    check(roomWireWaitIdle(host.resources, timeout: 6),
          "once the stuck send returns and the socket is handed back, nothing is counted (\(host.resources))")
    if let before, let after = roomWireOpenDescriptors() {
        check(after <= before, "no descriptor is left behind (before \(before), after \(after))")
    }
}

func matchRoomTransportStopReportsLingeringThreadTests() {
    // 周期线程一次睡五秒。stop() 把运行标志放倒之后叫不醒它，等三秒等不到：这时要如实上报，
    // 而不是把 waitAll 的返回值扔掉。三端都稳定：它睡多久与平台无关。
    let timings = MatchRoomTimings(heartbeatInterval: 6, armingInterval: 0.5, memberTimeout: 10, hostTimeout: 9,
                                   roomLostTimeout: 20, reservationRetention: 15, startLead: 1, joinTimeout: 7)
    let configuration = MatchRoomHostTransport.Configuration(binding: .loopback, port: 0, tickInterval: 5,
                                                             limits: MatchRoomTransportLimits())
    let host = MatchRoomHostTransport(random: roomWireRandom(0x11E6_EDED), clock: MatchRoomSystemClock(), timings: timings,
                                      configuration: configuration)
    let events = RoomLog<MatchRoomTransportEvent>()
    host.onEvent = { [events] in events.append($0) }
    guard (try? host.start()) != nil else {
        check(false, "the slow host starts")
        return
    }
    // 等周期线程真的睡进它那五秒里再停：紧跟着 start() 就停的话，它第一眼看到的运行标志已经倒了，直接退出，什么也验不到
    check(roomWireWait(4) { host.resources.liveThreads == 2 }, "both background threads are up (\(host.resources))")
    Thread.sleep(forTimeInterval: 0.3)
    let started = Date()
    host.stop()
    let taken = Date().timeIntervalSince(started)
    check(taken >= 2.5, "stop() waits the full thread timeout before it gives up on the sleeper (took \(taken)s)")
    check(events.all.contains(where: roomIssueIsLingering), "and it reports that the thread is still there (got \(events.all))")
    check(roomWireWaitIdle(host.resources, timeout: 8), "the sleeper wakes up and leaves on its own (\(host.resources))")
}

func matchRoomTransportDrainBoundWithEmptyQueueTests() {
    // 排空到点时，写线程可能已经把队列抽空：它手里那一批（含 roomClosed）正卡在发送上。
    // 旧写法只看「队列里还有没有帧」：队列空着就永远不判到期，这条连接要等到十秒的发送超时才断。
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 60        // 这里只看关房时的排空上限
    guard let scene = roomWireSlowPeerScene(seed: 0xD2A1_B00C, limits: limits, sendTimeoutMs: 10_000) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    // 怎么把「队列已空、写线程卡在最后一批」做实：出帧分两轮各两万帧（快照帧 137 字节，一轮约 2.7 MB），
    // 关房，然后让对端按帧数读到「只剩最后一万五千帧」。
    // 第一轮远多于两头内核缓冲能吞下的量（这台 Mac 上实测约 0.65 MB，合五千帧上下），出完写线程一定卡住了，
    // 它手里那一批至多到第一轮的末尾。关房之后所有帧都在队列里排定了；对端读到两万五千帧时，那一批早已发完，
    // 写线程随后抽走的一定是全部剩余。此后队列是空的，而它手里还有一万五千帧（约 2 MB，是缓冲上限的三倍多），必然还卡着。
    let firstRound = 20_000
    let secondRound = 20_000
    let leftBehind = 15_000
    _ = roomWireToggleReady(scene.host, count: firstRound)
    _ = roomWireToggleReady(scene.host, count: secondRound)
    let started = Date()
    scene.host.closeRoom()
    check(roomWireCloses(scene.events, of: scene.stalled) == [.roomClosed],
          "a stalled member is closed as part of the room closure (got \(roomWireCloses(scene.events, of: scene.stalled)))")
    let consumed = scene.stalled.readFrames(firstRound + secondRound - leftBehind)
    let readTook = Date().timeIntervalSince(started)
    let alive = scene.host.resources.liveThreads > 2
    // 读得够快（排空到点之前读完了）才谈得上下面那条规则；慢机器上读不完，写线程已经被周期线程按「队列不空」切断，这条就只验有界。
    // 读到的帧数比目标只多不少：出帧之前流里本来就排着一些快照，解码器也是整块整块地数
    if alive {
        check(consumed >= firstRound + secondRound - leftBehind && consumed <= firstRound + secondRound - leftBehind + 2000,
              "precondition: the peer reads up to about the last \(leftBehind) frames before the drain bound (\(consumed) frames in \(readTook)s)")
        check(roomWireCloses(scene.events, of: scene.stalled) == [.roomClosed],
              "precondition: the connection is still draining, not cut yet")
    }
    // 队列已经空了，但连接还在排空名单里、写线程还没收尾：排空到点一样要断。
    // Windows 上 shutdown 叫不叫得醒阻塞的 send 看版本（见 matchRoomTransportStopCutsStuckWriter）；那一端只断言有界。
    let gaveUp = roomWireWait(1 + 10, until: { [host = scene.host] in host.resources.liveThreads <= 2 })
    let took = Date().timeIntervalSince(started)
    check(gaveUp, "the stalled member's writer thread gives up although its queue is empty (\(scene.host.resources))")
    #if !os(Windows)
    check(took < 2, "it gives up at the drain bound, long before the 10000 ms send timeout (took \(took)s)")
    #endif
}

// MARK: - #156 出站队列与读取时长按单调时钟

/// 时钟一会儿要往前跳三十多秒：成员超时得长于它，不然「成员超时」抢在要验的那条规则前面。
private let roomIssueJumpTimings = MatchRoomTimings(heartbeatInterval: 30, armingInterval: 0.5, memberTimeout: 400, hostTimeout: 500,
                                                    roomLostTimeout: 1000, reservationRetention: 10_000, startLead: 1, joinTimeout: 40)

/// #169：一条已经关掉的连接，它的写线程还卡在最后的一次发送上时，这条连接的套接字照样计入 openSockets；
/// 写线程一回来，套接字随即交还、不再计入。`held` 是连接关掉之前 openSockets 的读数（监听加上这条连接）。
///
/// shutdown 叫不叫得醒卡着的写线程看平台（见 matchRoomTransportStopCutsStuckWriter）。叫醒了它随即退场，没什么可看的；
/// 没叫醒它一直卡到对端关闭或发送超时，这期间套接字还开着，openSockets 必须原封不动。
private func roomIssueClosedSocketAccounting(host: MatchRoomHostTransport, stalled: RoomStalledPeer, held: Int, what: String) {
    let writerLeft = roomWireWait(1, until: { host.resources.liveThreads <= 2 })
    if !writerLeft {
        let stuck = host.resources
        check(stuck.openSockets == held,
              "\(what): while the closed connection's writer is still stuck in its send, its socket stays counted (\(stuck))")
    }
    // 对端一关，卡着的写线程在哪个平台都立刻回来
    stalled.close()
    let gone = roomWireWait(6, until: { host.resources.liveThreads <= 2 })
    let after = host.resources
    check(gone && after.openSockets == held - 1,
          "\(what): once the stuck send returns the connection's socket is handed back and no longer counted (\(after))")
}

/// 周期线程接管（放弃）这条停读的连接几次了：数 peerAbandoned 事件。
/// 接管在周期线程上当场做实，与写线程卡着的那次发送什么时候回来无关（#170）。
private func roomIssueAbandons(_ events: RoomLog<MatchRoomTransportEvent>, of peer: RoomStalledPeer) -> Int {
    events.all.filter { event in
        if case .peerAbandoned(let info) = event { return info.port == peer.localPort }
        return false
    }.count
}

func matchRoomTransportStallTimeoutFollowsClockTests() {
    // 房主端注入一个停着不走的手动时钟。排队时限必须跟着它走，不看墙上时间。
    let clock = RoomSteppingClock(1000)
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 30
    guard let scene = roomWireSlowPeerScene(seed: 0xC10C_5A11, limits: limits, sendTimeoutMs: 60_000, clock: clock,
                                            timings: roomIssueJumpTimings) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    // 出到 20 万帧（约 27 MB），写线程才一定卡在发送上、队列里才留得下帧：原先的 4 万帧卡在 Windows 回环缓冲的边上
    //（见 matchRoomTransportStopCutsStuckWriter）。发送超时给到 60 秒，这里只看排队时限。
    _ = roomWireToggleReady(scene.host, count: 200_000)
    let held = scene.host.resources.openSockets
    check(held == 2, "precondition: the listener and the stalled member's connection are both held (\(scene.host.resources))")
    // 时钟没走：最早的那帧在队列里才等了 0 秒。墙上时间过去半秒也不该断。
    Thread.sleep(forTimeInterval: 0.5)
    check(roomWireCloses(scene.events, of: scene.stalled).isEmpty,
          "while the injected clock stands still nothing counts as stale, however much wall time passes")
    // 时钟一跳过排队时限：下一拍就按「排队超时」断开，不用再等三十秒的真实时间。
    clock.set(1031)
    let stalled = roomWireWait(1, until: { roomWireCloses(scene.events, of: scene.stalled).first != nil })
    check(stalled, "once the injected clock passes the stall timeout the connection is dropped at the next tick")
    check(roomWireCloses(scene.events, of: scene.stalled).first == .sendStalled,
          "and it is closed for the stall timeout (got \(roomWireCloses(scene.events, of: scene.stalled)))")
    // #169：这条连接已经从名单里摘掉了，写线程还卡在它最后的一次发送上
    roomIssueClosedSocketAccounting(host: scene.host, stalled: scene.stalled, held: held, what: "the stall timeout")
}

func matchRoomTransportDrainDeadlineFollowsClockTests() {
    // 同一个停着的手动时钟，关房之后的排空时限。
    let clock = RoomSteppingClock(1000)
    var limits = MatchRoomTransportLimits()
    limits.sendQueueFrames = 400_000
    limits.sendQueueBytes = 268_435_456
    limits.sendStallTimeout = 60
    guard let scene = roomWireSlowPeerScene(seed: 0xD2A1_C10C, limits: limits, sendTimeoutMs: 60_000, clock: clock,
                                            timings: roomIssueJumpTimings) else { return }
    defer { scene.stalled.close(); scene.host.stop() }
    // 出到 20 万帧，写线程才一定卡在发送上（原因见 matchRoomTransportStopCutsStuckWriter）；发送超时给到 60 秒。
    _ = roomWireToggleReady(scene.host, count: 200_000)
    scene.host.closeRoom()
    check(roomWireCloses(scene.events, of: scene.stalled) == [.roomClosed],
          "a stalled member is closed as part of the room closure (got \(roomWireCloses(scene.events, of: scene.stalled)))")
    // 时钟不走，排空时限就没到：墙上时间过了 0.9 秒（远超 0.5 秒的排空上限），这条连接也不该被切断。
    Thread.sleep(forTimeInterval: 0.9)
    check(scene.host.resources.liveThreads > 2,
          "while the injected clock stands still the drain bound never arrives, however much wall time passes (\(scene.host.resources))")
    // 走到离期限还差 0.1 秒：还不该断，也还不该被接管。
    clock.set(1000.4)
    Thread.sleep(forTimeInterval: 0.3)
    check(scene.host.resources.liveThreads > 2,
          "nor does it arrive while the clock is still short of the bound (\(scene.host.resources))")
    check(roomIssueAbandons(scene.events, of: scene.stalled) == 0,
          "and while the clock is still short of the bound the ticker has not taken the connection over")
    // 过了期限：下一拍周期线程就接管这条连接——作废剩下的帧、shutdown 并标记关闭。
    // 「接管了没有」看周期线程自己报的 peerAbandoned，不看 resources.openSockets（#170）。接管只是标记关闭，描述符要等
    // 写线程卡着的那次发送回来才交还：shutdown 叫得醒的平台（macOS / Linux、CI 的 Windows Server 2025）上 openSockets
    // 紧跟着就降；叫不醒的平台（Windows 11 build 26300）上写线程一直卡到发送超时，openSockets 一直是原数。
    // 旧断言拿「openSockets 降了」当判据，在后一种平台上必然超时。事件紧跟在接管的那一拍之后，与叫不叫得醒无关。
    let held = scene.host.resources.openSockets
    check(held == 2, "precondition: before the takeover the listener and the connection are both held (\(scene.host.resources))")
    let pushed = Date()
    clock.set(1000.6)
    let takenOver = roomWireWait(1, until: { roomIssueAbandons(scene.events, of: scene.stalled) == 1 })
    check(takenOver, "once the injected clock passes the drain bound the ticker takes the connection over at the next tick "
          + "(after \(roomIssueMilliseconds(Date().timeIntervalSince(pushed))) ms, \(scene.host.resources))")
    #if !os(Windows)
    check(roomWireWait(1, until: { [host = scene.host] in host.resources.liveThreads <= 2 }),
          "and on this platform the stuck writer leaves at once (\(scene.host.resources))")
    #endif
    // #169：接管只是 shutdown 并标记关闭；描述符要等写线程卡着的那次发送回来才交还
    roomIssueClosedSocketAccounting(host: scene.host, stalled: scene.stalled, held: held, what: "the drain bound")
    check(roomIssueAbandons(scene.events, of: scene.stalled) == 1,
          "and the ticker reports the takeover exactly once (\(roomIssueAbandons(scene.events, of: scene.stalled)))")
}

func matchRoomTransportReadBudgetFollowsClockTests() {
    // 成员端一次读取占用的时长有上限（10 毫秒与半个周期里小的那个）。旧写法按墙上时间算：
    // 注入的时钟不走，读多久都算「没超」，周期推进就一直排不上。现在按注入的单调时钟算。
    // 布景：房主与成员端共用一个手动时钟。时间参数给得很宽（房主超时 9 秒）：时钟一下跳过几秒，不会被当成房主失联。
    // 开赛之后把时钟停在离结束还差 0.06 秒的地方，然后让时钟每读一次走 2 毫秒（一块读 4096 字节约 43 帧，一读就走 80 多毫秒）。
    // 修好之后，读满一块就该回头做周期推进，「比赛到点」那一拍紧跟着头几十帧；按墙上时间算的话，
    // 它要把灌进来的上千帧读完才轮得到。
    let timings = MatchRoomTimings(heartbeatInterval: 5, armingInterval: 0.5, memberTimeout: 8, hostTimeout: 9,
                                   roomLostTimeout: 20, reservationRetention: 15, startLead: 1, joinTimeout: 6)
    let clock = RoomSteppingClock(1000)
    guard let host = RoomScriptHost(seed: 0x4EA5_B00B, timings: timings, clock: clock),
          let endpoint = host.endpoint, let code = host.roomCode else {
        check(false, "the scripted host starts")
        return
    }
    var configuration = MatchRoomClientTransport.Configuration.default(endpoint: endpoint, timings: timings, binding: .loopback)
    configuration.tickInterval = 0.05
    configuration.reconnectInterval = 0.2
    let member = MatchRoomClientTransport(random: roomWireRandom(0xB00B_4EA5), clock: clock, timings: timings, configuration: configuration)
    let trace = RoomLog<RoomTraceEntry>()
    member.onHostEvent = { [trace] event in
        if case .snapshot = event { trace.append(.snapshotFrame) }
    }
    member.onOutput = { [trace] outputs in
        let local = outputs.contains { output -> Bool in
            if case .local = output { return true }
            return false
        }
        if local { trace.append(.tickOutput) }
    }
    defer { host.stopFlooding(); member.stop(); host.stop() }
    _ = try? member.start()
    member.join(code: code, name: "DS C")
    let joined = roomWireWait(4) { member.memberID != nil }
    member.setReady(true)
    host.hostCall { room, now in room.setReady(true, at: now) }
    let ready = joined && roomWireWait(4) { member.snapshot?.members.allSatisfy(\.isReady) == true }
    host.hostCall { room, now in room.startMatch(at: now) }
    let armed = ready && roomWireWait(4) { member.match?.id == roomMatch(1) }
    guard armed else {
        check(false, "precondition: the member joins, gets both sides Ready and is armed for the match")
        return
    }
    clock.set(1001.2)
    let started = roomWireWait(4, until: { member.currentPhase == .auto })
    guard started, let endAt = member.match?.endAt else {
        check(false, "precondition: the member starts once the clock reaches the start (phase "
              + "\(member.currentPhase.map { "\($0)" } ?? "none"))")
        return
    }
    // 时钟走到离结束还差 0.06 秒：这一拍把阶段推到手动（输出已经交出）。时钟再停住，就不会再有周期推进。
    let nearEnd = endAt - 0.06
    clock.set(nearEnd)
    let teleop = roomWireWait(4, until: { member.currentPhase == .teleop })
    guard teleop else {
        check(false, "precondition: the timeline reaches Teleop before the end (phase "
              + "\(member.currentPhase.map { "\($0)" } ?? "none"))")
        return
    }
    Thread.sleep(forTimeInterval: 0.05)
    trace.clear()
    // 房主开始灌帧。时钟还停着，成员端照单全收，接收缓冲始终是满的。
    host.startFlooding()
    Thread.sleep(forTimeInterval: 0.1)
    trace.append(.marker)
    clock.set(nearEnd, step: 0.002)
    let ended = roomWireWait(4) { trace.all.contains(.tickOutput) }
    let all = trace.all
    let marker = all.firstIndex(of: .marker) ?? 0
    let firstTick = all.indices.first { $0 > marker && all[$0] == .tickOutput }
    let frames = firstTick.map { all[(marker + 1) ..< $0].filter { $0 == .snapshotFrame }.count }
    check(ended, "the timeline tick does run while frames keep pouring in")
    check(frames.map { $0 <= 120 } == true,
          "one read gives up after its budget on the injected clock, so the tick that ends the match follows the first chunk "
          + "(it came after \(frames.map { "\($0)" } ?? "no") frames)")
}

// MARK: - #151 时钟滤波的滑动窗口

/// 参考实现，按定义直接算：先清掉 5 秒窗口之外的样本，再过跳变门限与「同一样本不记两次」，最后在剩下的里面取最小值。
private struct RoomClockReference {
    var samples: [(at: TimeInterval, offset: TimeInterval)] = []
    private var last: (at: TimeInterval, offset: TimeInterval)?

    mutating func note(_ hostNowMs: UInt64, at now: TimeInterval) {
        samples.removeAll { now - $0.at > 5 }
        let offset = now - TimeInterval(hostNowMs) / 1000
        if let best = samples.map(\.offset).min(), abs(offset - best) > 2 { return }
        if let last, last.at == now, last.offset == offset { return }
        samples.append((now, offset))
        last = (now, offset)
    }

    var best: TimeInterval? { samples.map(\.offset).min() }
}

/// 成员端与参考实现吃同一条报文流，隔一阵用一条开赛通知把成员端当时的估计反推出来比一次
/// （startIn = 换算到本机的开赛时刻 − now，估计 = startIn + now − 帧里的开赛时刻）。
/// 流里有：正常的快照、过期版本号的（整帧丢弃，不许喂滤波）、同一时刻的重复帧、带着离谱时钟的帧、
/// 跨过窗口边缘的时间跳步，中途离房再入一次房（窗口清空）。
/// 返回 nil 表示每一步都一致；否则是第一处不一致的说明。
private func roomIssueClockWindowWalk(seed: UInt64, steps: Int, probeEvery: Int) -> String? {
    let clock = RoomSteppingClock(5000)
    var client = MatchRoomClient(random: roomWireRandom(seed), clock: clock, timings: roomWireTimings)
    var host = MatchRoomHost(random: roomWireRandom(seed ^ 0xF00D), clock: clock, timings: roomWireTimings)
    var reference = RoomClockReference()
    var rng = MatchRoomSeededGenerator(seed: seed ^ 0x51DE_5EED)
    host.createRoom(name: "DS H")
    guard let code = host.roomCode, let room = host.roomID else { return "the host opens a room" }
    var now: TimeInterval = 5000
    var revision: UInt64 = 0
    var matchNumber: UInt32 = 0
    var probes = 0
    var mismatch: String?
    // 真实的时钟偏移：房主时钟落后本机一百秒上下，另带一点慢漂移
    var baseline = 100.25
    var drift = 0.0
    var previous: (now: TimeInterval, hostNow: UInt64)?
    var lobby = MatchRoomSnapshot(roomCode: code, state: .lobby, schedule: MatchRoomSchedule(), members: [])

    /// 入房：只有房主的确认那一帧被采纳、进滤波。
    func enter() -> Bool {
        for output in client.join(code: code, name: "DS A", at: now) {
            guard case .transmit(.command(let command)) = output else { continue }
            for reply in host.receive(command, from: .unassociated, at: now) {
                guard case .transmit(.event(let event)) = reply, case .joined = event else { continue }
                _ = client.receive(.event(event), at: now)
                reference.note(event.header.hostNowMs, at: now)
            }
        }
        revision = client.revision ?? 0
        guard client.stage == .inRoom, let snapshot = host.snapshot else { return false }
        lobby = snapshot
        return true
    }

    /// 一条开赛通知：成员端照它武装，startIn 里就带着它此刻的估计。随后一帧结束，把这一局收掉。
    func probe() {
        guard mismatch == nil else { return }
        probes += 1
        guard client.stage == .inRoom, client.match == nil, let memberID = client.memberID,
              lobby.members.contains(where: { $0.id == memberID }) else {
            mismatch = "probe \(probes) at t=\(now): the member is not idle in the lobby (stage \(client.stage))"
            return
        }
        let participants = lobby.members.filter { !$0.isHost }.map {
            MatchRoomParticipant(id: $0.id, name: $0.name, station: $0.station)
        }
        matchNumber += 1
        revision += 1
        let known = reference.best ?? baseline
        let hostNow = UInt64(max(0, (now - known) * 1000))
        let header = MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: hostNow, audience: .broadcast)
        let started = MatchRoomMatch(id: MatchRoomMatchID(rawValue: matchNumber), startAtMs: hostNow + 1000, participants: participants)
        // 走到 arm 里的这一帧已被采纳。先记它的样本再看估计，与成员端的顺序一致
        reference.note(hostNow, at: now)
        let outputs = client.receive(.event(.matchStarted(header: header, match: started, schedule: lobby.schedule)), at: now)
        var estimate: TimeInterval?
        for output in outputs {
            if case .local(.matchArmed(_, let startIn)) = output { estimate = startIn + now - TimeInterval(started.startAtMs) / 1000 }
        }
        guard let estimate, let expected = reference.best else {
            mismatch = "probe \(probes) at t=\(now): the start frame did not arm the member (outputs \(outputs))"
            return
        }
        if abs(estimate - expected) > 1e-6 {
            mismatch = "probe \(probes) at t=\(now): the member's estimate is \(estimate), the reference says \(expected)"
            return
        }
        revision += 1
        let end = MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: hostNow, audience: .broadcast)
        _ = client.receive(.event(.matchEnded(header: end, matchID: started.id, reason: .completed)), at: now)
        reference.note(hostNow, at: now)
    }

    if !enter() { return "the member could not join (stage \(client.stage))" }
    let gaps: [TimeInterval] = [0, 0.001, 0.03, 0.25, 0.9, 4.95, 5.05, 8]
    for step in 0..<steps {
        if step == steps / 2 {
            // 离房再入：窗口随之清空。离房命令按本机原来的身份交给房主
            let leaving = client.memberID
            for output in client.leave() {
                if case .transmit(.command(let command)) = output, let leaving {
                    _ = host.receive(command, from: .member(leaving), at: now)
                }
            }
            reference = RoomClockReference()
            previous = nil
            if !enter() { return "the member could not get back in (stage \(client.stage))" }
        }
        let roll = Int(rng.next() % 100)
        if roll < 6, revision >= 1 {
            // 过期版本号的帧：整帧丢弃，不喂滤波
            let stale = MatchRoomEventHeader(roomID: room, revision: revision - 1,
                                             hostNowMs: UInt64(max(0, (now - 900) * 1000)), audience: .broadcast)
            _ = client.receive(.event(.snapshot(header: stale, value: lobby)), at: now)
            continue
        }
        let hostNow: UInt64
        if roll < 16, let last = previous {
            // 同一时刻、同一份帧头的重复：只记一次
            now = last.now
            hostNow = last.hostNow
        } else {
            now += gaps[Int(rng.next() % UInt64(gaps.count))]
            if rng.next() % 100 < 30 {
                let cents = Int64(rng.next() % 401) - 200
                drift += TimeInterval(cents) / 1000
            }
            // 一成的帧带着离谱的时钟：离真实偏移 2.5 到 6.5 秒
            var jump: TimeInterval = 0
            if roll >= 88 && roll < 96 {
                let direction: UInt64 = rng.next() & 1
                let away: TimeInterval = direction == 0 ? 2.5 : -2.5
                let extra = TimeInterval(rng.next() % 400) / 100
                jump = away + extra
            }
            hostNow = UInt64(max(0, (now - baseline - drift - jump) * 1000))
        }
        revision += 1
        let header = MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: hostNow, audience: .broadcast)
        _ = client.receive(.event(.snapshot(header: header, value: lobby)), at: now)
        reference.note(hostNow, at: now)
        previous = (now, hostNow)
        if step % probeEvery == probeEvery - 1 { probe() }
        if mismatch != nil { return mismatch }
    }
    if probes == 0 { return "the walk never probed the estimate" }
    return nil
}

func matchRoomClientClockWindowMatchesReferenceTests() {
    // 滑动窗口的最小值换成单调双端队列之后，估计必须与按定义直接算的参考实现逐步一致。
    // 这条在旧实现上本来就是绿的（旧实现结果对，只是慢）：它守住的是换了算法之后协议语义一字不变。
    for seed: UInt64 in [0x1C10C_0001, 0x1C10C_0002, 0x1C10C_0003, 0x1C10C_0004, 0x1C10C_0005] {
        let mismatch = roomIssueClockWindowWalk(seed: seed, steps: 900, probeEvery: 29)
        check(mismatch == nil, "seed \(seed): the member's clock estimate equals the reference's at every probe (\(mismatch ?? "900 steps agree"))")
    }
    // 每一帧后面都探一次估计
    for seed: UInt64 in [0x1C10C_0011, 0x1C10C_0012] {
        let mismatch = roomIssueClockWindowWalk(seed: seed, steps: 400, probeEvery: 1)
        check(mismatch == nil, "seed \(seed): probed after every single frame, the estimate still matches (\(mismatch ?? "400 steps agree"))")
    }
}

func matchRoomClientClockWindowHighRateTests() {
    // 每秒 2000 帧，连灌 15 秒：5 秒窗口里稳住一万个样本。旧写法每收一帧都要把整个窗口扫一遍找最小值（跳变门限要用它），
    // 再把数组头上过期的样本一个个挪掉，单帧耗时随窗口线性涨。
    // 窗口刚起步时取最快的一批，满员之后（最后一万帧）取最快的一批：取最快是为了把调度器的抖动筛掉。
    let clock = RoomSteppingClock(9000)
    var client = MatchRoomClient(random: roomWireRandom(11), clock: clock, timings: roomWireTimings)
    var host = MatchRoomHost(random: roomWireRandom(12), clock: clock, timings: roomWireTimings)
    host.createRoom(name: "DS H")
    guard let code = host.roomCode, let room = host.roomID else {
        check(false, "the host opens a room")
        return
    }
    var now = clock.now()
    // 参照：样本原样存着（只追加），最后按定义算一次最小值。这里不做逐样本的过滤，免得测试自己也是二次方的
    var adopted: [(at: TimeInterval, offset: TimeInterval)] = []
    func note(_ hostNowMs: UInt64, at time: TimeInterval) {
        adopted.append((time, time - TimeInterval(hostNowMs) / 1000))
    }
    for output in client.join(code: code, name: "DS A", at: now) {
        guard case .transmit(.command(let command)) = output else { continue }
        for reply in host.receive(command, from: .unassociated, at: now) {
            guard case .transmit(.event(let event)) = reply, case .joined = event else { continue }
            client.receive(.event(event), at: now)
            note(event.header.hostNowMs, at: now)
        }
    }
    // 入房之后的快照：名单里有本机，这一帧才会被采纳
    guard client.stage == .inRoom, let lobby = host.snapshot else {
        check(false, "the member joins (stage \(client.stage))")
        return
    }
    var revision = client.revision ?? 0
    let total = 30_000
    let batch = 1000
    var batches: [TimeInterval] = []
    var current: TimeInterval = 0
    var slowest: TimeInterval = 0
    var slowestAt = 0
    let began = ProcessInfo.processInfo.systemUptime
    for index in 0..<total {
        clock.set(9000 + Double(index) / 2000)
        now = clock.now()
        revision += 1
        let hostNow = UInt64(now * 1000)
        let header = MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: hostNow, audience: .broadcast)
        let frameBegan = ProcessInfo.processInfo.systemUptime
        client.receive(.event(.snapshot(header: header, value: lobby)), at: now)
        let spent = ProcessInfo.processInfo.systemUptime - frameBegan
        current += spent
        if spent > slowest {
            slowest = spent
            slowestAt = index
        }
        if (index + 1) % batch == 0 {
            batches.append(current)
            current = 0
        }
        note(hostNow, at: now)
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - began
    let early = batches.prefix(3).min() ?? 0
    let late = batches.suffix(10).min() ?? 0
    check(client.stage == .inRoom && client.revision == revision,
          "precondition: all \(total) frames were adopted, so the window really filled up (stage \(client.stage), revision \(client.revision ?? 0) of \(revision))")
    check(late < early * 5 + 0.01,
          "a frame costs about the same with a full window as when the window is just starting "
          + "(fastest batch of \(batch) frames: \(roomIssueMilliseconds(early)) ms early, \(roomIssueMilliseconds(late)) ms late; "
          + "slowest single frame \(roomIssueMilliseconds(slowest)) ms at #\(slowestAt))")
    check(late < 0.2, "a batch of \(batch) frames with a full window stays far below a fifth of a second (took \(roomIssueMilliseconds(late)) ms)")
    // 灌完之后估计仍然对得上按定义算出来的值
    let expected = adopted.filter { now - $0.at <= 5 }.map(\.offset).min()
    revision += 1
    let known = expected ?? 0
    let hostNow = UInt64(max(0, (now - known) * 1000))
    let header = MatchRoomEventHeader(roomID: room, revision: revision, hostNowMs: hostNow, audience: .broadcast)
    let participants = lobby.members.filter { !$0.isHost }.map { MatchRoomParticipant(id: $0.id, name: $0.name, station: $0.station) }
    let started = MatchRoomMatch(id: roomMatch(1), startAtMs: hostNow + 1000, participants: participants)
    note(hostNow, at: now)
    let outputs = client.receive(.event(.matchStarted(header: header, match: started, schedule: lobby.schedule)), at: now)
    var estimate: TimeInterval?
    for output in outputs {
        if case .local(.matchArmed(_, let startIn)) = output { estimate = startIn + now - TimeInterval(started.startAtMs) / 1000 }
    }
    let wanted = adopted.filter { now - $0.at <= 5 }.map(\.offset).min()
    check(estimate.map { abs($0 - (wanted ?? 1)) < 1e-6 } == true,
          "after \(total) frames in \(roomIssueMilliseconds(elapsed)) ms the estimate still matches the definition "
          + "(member \(estimate.map { "\($0)" } ?? "not armed"), reference \(wanted.map { "\($0)" } ?? "none"))")
}

// MARK: - #285 重连请求挂着的时候撞上房间丢失上限

/// 成员失联后一直接不回来。重连请求等着回音时房间丢失上限（roomLostTimeout）到了，joinTimeout 一到，
/// 旧的 poll 先把 pending 置空再交给 abandonPending，后者读不到 isRejoin，把重连当成首次入房，
/// 记成 joinFailed / noResponse。应当与另一条路（失联等待里直接到点）一样记 roomEnded / hostLost。
/// 全程注入时钟，每一步的时刻写死。
func matchRoomClientRejoinPendingAtRoomLostTests() {
    /// 在回环里入一间房：房主确认那一帧被成员采纳。
    func joinedClient() -> MatchRoomClient? {
        let clock = RoomSteppingClock(5000)
        var client = MatchRoomClient(random: roomWireRandom(0x2850_0001), clock: clock, timings: roomWireTimings)
        var host = MatchRoomHost(random: roomWireRandom(0x2850_0002), clock: clock, timings: roomWireTimings)
        _ = host.createRoom(name: "DS H")
        guard let code = host.roomCode else { return nil }
        for output in client.join(code: code, name: "DS A", at: 5000) {
            guard case .transmit(.command(let command)) = output else { continue }
            for reply in host.receive(command, from: .unassociated, at: 5000) {
                guard case .transmit(.event(let event)) = reply, case .joined = event else { continue }
                _ = client.receive(.event(event), at: 5000)
            }
        }
        return client.stage == .inRoom ? client : nil
    }
    /// 输出里的第一条房间结束或入房失败事件，写成「事件 / 原因」。
    func outcome(_ outputs: [MatchRoomOutput]) -> String {
        for output in outputs {
            switch output {
            case .local(.roomEnded(let reason)): return "roomEnded/\(reason)"
            case .local(.joinFailed(let failure)): return "joinFailed/\(failure)"
            default: break
            }
        }
        return "没有"
    }
    check(roomWireTimings.roomLostTimeout > roomWireTimings.joinTimeout, "前置：房间丢失上限长于入房超时")

    // 对照：上限还没到，重连请求超时只是回到失联等待
    guard var client = joinedClient() else { check(false, "成员入房（前置）"); return }
    let lost = client.linkLost(at: 5001)
    var sawHostLost = false
    for output in lost { if case .local(.hostLost) = output { sawHostLost = true } }
    check(client.stage == .hostLost && sawHostLost, "连接断开：成员进入 hostLost（实际 \(client.stage)，事件 hostLost \(sawHostLost)）")
    _ = client.linkRestored(at: 5001.5)
    check(client.stage == .rejoining, "重连请求已发出（实际 \(client.stage)）")
    let early = client.poll(at: 5003)
    check(client.stage == .hostLost && outcome(early) == "没有",
          "上限未到：重连超时只是回到失联等待（实际 \(client.stage)，\(outcome(early))）")

    // 要测的：重连请求等着回音时上限到点
    // 失联后 5.5 秒发出重连（上限 6 秒还没到），请求的入房超时 1.5 秒在上限之后才到期
    _ = client.linkRestored(at: 5006.5)
    check(client.stage == .rejoining, "上限将到时再次发出重连请求（前置，实际 \(client.stage)）")
    let late = client.poll(at: 5008)
    check(outcome(late) == "roomEnded/hostLost", "重连请求挂着时房间丢失上限到点：记 roomEnded / hostLost（实际 \(outcome(late))）")
    check(client.stage == .entry && client.roomCode == nil && client.memberID == nil,
          "成员退回入口，不留房间状态（实际 \(client.stage)，房间码 \(client.roomCode.map { "\($0)" } ?? "nil")）")

    // 对照：失联等待里直接到点
    guard var other = joinedClient() else { check(false, "第二名成员入房（前置）"); return }
    _ = other.linkLost(at: 5001)
    let direct = other.poll(at: 5100 + roomWireTimings.roomLostTimeout)
    check(outcome(direct) == "roomEnded/hostLost", "失联等待里上限到点：roomEnded / hostLost（实际 \(outcome(direct))）")
}

// MARK: - #455 重连途中收到房主的关房帧

/// #455 的夹具：一间开着的房、一名已入房的成员，房主确认那一帧已被成员采纳。
private func roomClosedOnRejoinFixture() -> (client: MatchRoomClient, host: MatchRoomHost)? {
    let clock = RoomSteppingClock(5000)
    var client = MatchRoomClient(random: roomWireRandom(0x4550_0001), clock: clock, timings: roomWireTimings)
    var host = MatchRoomHost(random: roomWireRandom(0x4550_0002), clock: clock, timings: roomWireTimings)
    _ = host.createRoom(name: "DS H", at: 5000)
    guard let code = host.roomCode else { return nil }
    for command in roomDeadlineCommands(client.join(code: code, name: "DS A", at: 5000)) {
        for event in roomDeadlineEvents(host.receive(command, from: .unassociated, at: 5000)) {
            _ = client.receive(.event(event), at: 5000)
        }
    }
    return client.stage == .inRoom ? (client, host) : nil
}

/// 房主关房时广播出去的那一帧；没开着房就关不成，返回 nil。房主状态机随之真的关了房。
private func roomClosedBroadcast(from host: inout MatchRoomHost, at now: TimeInterval) -> MatchRoomEvent? {
    roomDeadlineEvents(host.closeRoom(at: now)).first { if case .roomClosed = $0 { return true }; return false }
}

/// 重连请求挂着的时候房主关房，成员收到本房间的关房帧。
/// 以前这一帧在 rejoining 被丢弃：成员要等重连被拒才离开，回绝帧丢了的话先等入房超时、再等房间丢失上限，
/// 记成 reservationLost，也没有关房的停机事件。房间里与失联等待中收到同一帧都是「交一次关房停机、
/// 按 closedByHost 结束」，重连途中应当一样。全程注入时钟，每一步的时刻写死。
func matchRoomClientRejoinHearsRoomClosedTests() {
    check(roomWireTimings.roomLostTimeout > roomWireTimings.joinTimeout, "前置：房间丢失上限长于入房超时")
    let droppedAt = 5000 + roomWireTimings.memberTimeout + 0.1

    // 路一：房主因成员心跳超时把它标成失联，成员凭权威快照发起重连；重连请求挂着时房主关房
    guard let first = roomClosedOnRejoinFixture() else { check(false, "成员入房（前置）"); return }
    var client = first.client, host = first.host
    guard let dropped = roomDeadlineEvents(host.poll(at: droppedAt)).first(where: { if case .snapshot = $0 { return true }; return false }) else {
        check(false, "房主把成员标成失联后广播快照（前置）"); return
    }
    let rejoin = client.receive(.event(dropped), at: droppedAt)
    guard client.stage == .rejoining, roomDeadlineRejoinRequestID(rejoin) != nil else {
        check(false, "成员采纳「本机已失联」的快照后发出重连（实际 \(client.stage)，\(roomDeadlineText(rejoin))）"); return
    }
    check(roomDeadlineSafety(rejoin).isEmpty, "大厅里进入重连：没有进行中的局次，不产生停机事件")
    guard let closed = roomClosedBroadcast(from: &host, at: droppedAt + 0.05) else {
        check(false, "房主关房并广播关房帧（前置）"); return
    }
    let heard = client.receive(.event(closed), at: droppedAt + 0.1)
    check(roomDeadlineSafety(heard) == [.roomClosed] && roomDeadlineLocal(heard) == [.roomEnded(.closedByHost)],
          "重连途中收到本房间的关房帧：交一次关房停机，按 closedByHost 结束（实际 \(roomDeadlineText(heard))）")
    checkRoomDeadlineCleared(client, "重连途中收到关房帧之后")
    // 重连请求的回音这时才到：房间已经结束，迟到的回音不得让它复活
    for command in roomDeadlineCommands(rejoin) {
        for event in roomDeadlineEvents(host.receive(command, from: .unassociated, at: droppedAt + 0.2)) {
            let late = client.receive(.event(event), at: droppedAt + 0.3)
            check(late.isEmpty && client.stage == .entry,
                  "关房之后迟到的重连回音被忽略（实际 \(roomDeadlineText(late))，\(client.stage)）")
        }
    }
    let after = client.poll(at: droppedAt + roomWireTimings.roomLostTimeout + 1)
    check(after.isEmpty && client.stage == .entry,
          "关房之后再到房间丢失的期限，不报第二次结束（实际 \(roomDeadlineText(after))，\(client.stage)）")

    // 路二：链路断开，成员判房主失联；链路恢复后凭原身份重连，重连请求挂着时房主关房
    guard let second = roomClosedOnRejoinFixture() else { check(false, "成员入房（前置，路二）"); return }
    var again = second.client, hostAgain = second.host
    _ = again.linkLost(at: droppedAt)
    _ = again.linkRestored(at: droppedAt + 0.5)
    guard again.stage == .rejoining, let closedAgain = roomClosedBroadcast(from: &hostAgain, at: droppedAt + 0.6) else {
        check(false, "链路恢复后成员发出重连、房主关房（前置，实际 \(again.stage)）"); return
    }
    let heardAgain = again.receive(.event(closedAgain), at: droppedAt + 0.7)
    check(roomDeadlineSafety(heardAgain) == [.roomClosed] && roomDeadlineLocal(heardAgain) == [.roomEnded(.closedByHost)],
          "凭原身份重连途中收到关房帧：同样按 closedByHost 结束（实际 \(roomDeadlineText(heardAgain))）")
    checkRoomDeadlineCleared(again, "凭原身份重连途中收到关房帧之后")

    // 对照：在房间里直接收到关房帧，结果一样
    guard let third = roomClosedOnRejoinFixture() else { check(false, "成员入房（前置，对照）"); return }
    var inRoom = third.client, hostInRoom = third.host
    let inRoomClosed = roomClosedBroadcast(from: &hostInRoom, at: droppedAt).map { inRoom.receive(.event($0), at: droppedAt) } ?? []
    check(roomDeadlineSafety(inRoomClosed) == [.roomClosed] && roomDeadlineLocal(inRoomClosed) == [.roomEnded(.closedByHost)],
          "在房间里收到关房帧：交一次关房停机，按 closedByHost 结束（实际 \(roomDeadlineText(inRoomClosed))）")

    // 对照：重连途中收到别的房间的关房帧，不理
    guard let fourth = roomClosedOnRejoinFixture(), let roomID = fourth.client.roomID else {
        check(false, "成员入房（前置，对照）"); return
    }
    var elsewhere = fourth.client
    _ = elsewhere.linkLost(at: droppedAt)
    _ = elsewhere.linkRestored(at: droppedAt + 0.5)
    let foreign = MatchRoomEvent.roomClosed(header: MatchRoomEventHeader(roomID: MatchRoomID(rawValue: roomID.rawValue + 1),
                                                                         revision: 1, hostNowMs: 0, audience: .broadcast),
                                            reason: .closedByHost)
    let ignored = elsewhere.receive(.event(foreign), at: droppedAt + 0.6)
    check(ignored.isEmpty && elsewhere.stage == .rejoining,
          "别的房间的关房帧不结束本房间（实际 \(roomDeadlineText(ignored))，\(elsewhere.stage)）")

    // 对照：本房间、版本号却低于已采纳值的关房帧（过期或重放的），与房间里一样不理
    let adopted = fourth.client.revision
    var stale = fourth.client
    _ = stale.linkLost(at: droppedAt)
    _ = stale.linkRestored(at: droppedAt + 0.5)
    let replayed = MatchRoomEvent.roomClosed(header: MatchRoomEventHeader(roomID: roomID,
                                                                         revision: 0, hostNowMs: 0, audience: .broadcast),
                                             reason: .closedByHost)
    let ignoredStale = stale.receive(.event(replayed), at: droppedAt + 0.6)
    check((adopted ?? 0) >= 1 && ignoredStale.isEmpty && stale.stage == .rejoining,
          "版本号过低的关房帧不结束本房间（已采纳 \(adopted.map { "\($0)" } ?? "nil")，实际 \(roomDeadlineText(ignoredStale))，\(stale.stage)）")

    // 对照：房间丢失的总期限已经过了，关房帧不改写结束的原因（#317）
    guard let fifth = roomClosedOnRejoinFixture() else { check(false, "成员入房（前置，对照）"); return }
    var expired = fifth.client, hostExpired = fifth.host
    _ = expired.linkLost(at: 5001)
    _ = expired.linkRestored(at: 5002)
    let overdue = roomClosedBroadcast(from: &hostExpired, at: 5001 + roomWireTimings.roomLostTimeout + 0.1).map {
        expired.receive(.event($0), at: 5001 + roomWireTimings.roomLostTimeout + 0.2)
    } ?? []
    check(roomDeadlineSafety(overdue).isEmpty && roomDeadlineLocal(overdue) == [.roomEnded(.hostLost)] && expired.stage == .entry,
          "总期限已过：按房间丢失结束，关房帧不另交停机（实际 \(roomDeadlineText(overdue))，\(expired.stage)）")

    // 对照：首次入房途中收到关房帧，照旧记 roomNotFound，不产生停机事件
    let clock = RoomSteppingClock(5000)
    var newcomer = MatchRoomClient(random: roomWireRandom(0x4550_0003), clock: clock, timings: roomWireTimings)
    var closingHost = MatchRoomHost(random: roomWireRandom(0x4550_0004), clock: clock, timings: roomWireTimings)
    _ = closingHost.createRoom(name: "DS H", at: 5000)
    guard let code = closingHost.roomCode else { check(false, "建房（前置，对照）"); return }
    _ = newcomer.join(code: code, name: "DS N", at: 5000)
    let joining = newcomer.stage
    let firstJoin = roomClosedBroadcast(from: &closingHost, at: 5001).map { newcomer.receive(.event($0), at: 5001.1) } ?? []
    check(joining == .joining && roomDeadlineLocal(firstJoin) == [.joinFailed(.rejected(.roomNotFound))]
          && roomDeadlineSafety(firstJoin).isEmpty && newcomer.stage == .entry,
          "首次入房途中关房：照旧记入房失败 roomNotFound（实际 \(roomDeadlineText(firstJoin))，\(newcomer.stage)）")
}

// MARK: - #317 房间丢失总期限优先于单次重连请求的超时

private func roomDeadlineEvents(_ outputs: [MatchRoomOutput]) -> [MatchRoomEvent] {
    outputs.compactMap { output in
        if case .transmit(.event(let event)) = output { return event }
        return nil
    }
}

private func roomDeadlineCommands(_ outputs: [MatchRoomOutput]) -> [MatchRoomCommand] {
    outputs.compactMap { output in
        if case .transmit(.command(let command)) = output { return command }
        return nil
    }
}

private func roomDeadlineLocal(_ outputs: [MatchRoomOutput]) -> [MatchRoomLocalEvent] {
    outputs.compactMap { output in
        if case .local(let event) = output { return event }
        return nil
    }
}

private func roomDeadlineSafety(_ outputs: [MatchRoomOutput]) -> [MatchRoomSafetyReason] {
    outputs.compactMap { output in
        if case .disableAndAbort(let reason, _) = output { return reason }
        return nil
    }
}

/// 一批输出里重连命令的请求号；没有重连命令为 nil。
private func roomDeadlineRejoinRequestID(_ outputs: [MatchRoomOutput]) -> UInt32? {
    for command in roomDeadlineCommands(outputs) {
        if case .rejoinRoom(let requestID, _, _) = command { return requestID }
    }
    return nil
}

/// 输出写成「事件 / 原因」的简短文字，断言失败时好读。
private func roomDeadlineText(_ outputs: [MatchRoomOutput]) -> String {
    guard !outputs.isEmpty else { return "没有" }
    return outputs.map { output in
        switch output {
        case .local(.roomEnded(let reason)): return "roomEnded/\(reason)"
        case .local(.reattached): return "reattached"
        case .local(.joinFailed(let failure)): return "joinFailed/\(failure)"
        case .local(let event): return "\(event)"
        case .disableAndAbort(let reason, _): return "disableAndAbort/\(reason)"
        case .transmit(.command(let command)): return "\(command)"
        case .transmit(.event): return "event"
        }
    }.joined(separator: ", ")
}

/// 总期限到点之后成员端必须回到的样子：入口，不留任何房间状态。
private func checkRoomDeadlineCleared(_ client: MatchRoomClient, _ label: String) {
    check(client.stage == .entry && !client.isInRoom, "\(label)：退回入口（实际 \(client.stage)）")
    check(client.roomID == nil && client.roomCode == nil && client.memberID == nil,
          "\(label)：不留房间标识、房间码与成员身份")
    check(client.revision == nil && client.snapshot == nil && client.roomState == nil && client.localMember == nil,
          "\(label)：不留版本号与权威快照")
    check(client.match == nil && !client.isParticipating && client.currentPhase == nil, "\(label)：不留局次")
    check(!client.isReady, "\(label)：就绪状态清零")
}

/// #317 的夹具：一间房、一个在 5000 入房并 Ready 的成员，以及会应答它的房主状态机。
/// 成员端每一步的时刻都由用例给；房主只在被问到时出手，不会顺带给成员端任何一帧。
private final class RoomDeadlineFixture {
    let timings: MatchRoomTimings
    var client: MatchRoomClient
    private var host: MatchRoomHost
    /// 失联前成员置 Ready 的那条请求号。
    private(set) var readyRequestID: UInt32 = 0

    init(_ timings: MatchRoomTimings) {
        let clock = RoomSteppingClock(5000)
        self.timings = timings
        client = MatchRoomClient(random: roomWireRandom(0x3170_0001), clock: clock, timings: timings)
        host = MatchRoomHost(random: roomWireRandom(0x3170_0002), clock: clock, timings: timings)
    }

    var roomCode: MatchRoomCode? { host.roomCode }

    /// 成员在 5000 入房，与房主先后置 Ready。`inMatch` 时再开一局，并让成员走进 Auto。
    @discardableResult
    func enterRoom(inMatch: Bool = false) -> Bool {
        _ = host.createRoom(name: "DS H", at: 5000)
        guard let code = host.roomCode else { return false }
        exchange(client.join(code: code, name: "DS A", at: 5000), at: 5000)
        guard client.stage == .inRoom else { return false }
        adopt(host.setReady(true, at: 5000), at: 5000)
        let ready = client.setReady(true)
        for output in ready {
            if case .transmit(.command(.setReady(_, _, let requestID, _))) = output { readyRequestID = requestID }
        }
        exchange(ready, at: 5000)
        guard client.isReady, readyRequestID != 0 else { return false }
        guard inMatch else { return true }
        adopt(host.startMatch(at: 5000), at: 5000)
        guard client.isParticipating else { return false }
        pump(until: 5000 + timings.startLead + 0.5)
        return client.currentPhase == .auto
    }

    /// 从 5000 起每四分之一秒一步推进到 `until`：房主与成员各轮询一次，两边的帧照常互相送达。
    func pump(until end: TimeInterval, step: TimeInterval = 0.25) {
        var now: TimeInterval = 5000
        while now < end {
            now += step
            adopt(host.poll(at: now), at: now)
            exchange(client.poll(at: now), at: now)
        }
    }

    /// 把成员要发的命令交给房主，返回房主因此发出的事件。
    func hostAnswers(_ outputs: [MatchRoomOutput], at now: TimeInterval) -> [MatchRoomEvent] {
        var events: [MatchRoomEvent] = []
        for command in roomDeadlineCommands(outputs) {
            // 传输层视角的发送者：在册成员的命令（含心跳）带着成员号；入房与重连还没有关联成员
            let sender: MatchRoomSender
            switch command {
            case .heartbeat(_, let memberID): sender = .member(memberID)
            default: sender = command.envelope.map { MatchRoomSender.member($0.memberID) } ?? .unassociated
            }
            for output in host.receive(command, from: sender, at: now) {
                if case .transmit(.event(let event)) = output { events.append(event) }
            }
        }
        return events
    }

    /// 成员发出重连之后，房主回给它的确认。只生成、不送达，由用例决定何时交给成员。
    func heldReply(to outputs: [MatchRoomOutput], at now: TimeInterval) -> MatchRoomEvent? {
        hostAnswers(outputs, at: now).first { $0.header.audience == .sender }
    }

    /// 房主此刻的权威快照，做成一帧广播事件。
    func hostSnapshot(at now: TimeInterval) -> MatchRoomEvent? {
        guard let roomID = host.roomID, let value = host.snapshot else { return nil }
        let header = MatchRoomEventHeader(roomID: roomID, revision: host.revision, hostNowMs: UInt64(now * 1000), audience: .broadcast)
        return .snapshot(header: header, value: value)
    }

    /// 房间结束之后，成员重新凭房间码入房。
    @discardableResult
    func joinAgain(at now: TimeInterval) -> Bool {
        guard let code = host.roomCode else { return false }
        exchange(client.join(code: code, name: "DS A", at: now), at: now)
        return client.stage == .inRoom
    }

    /// 成员发出一批命令：交给房主，再把房主的回帧按顺序交给成员。
    func exchange(_ outputs: [MatchRoomOutput], at now: TimeInterval) {
        for event in hostAnswers(outputs, at: now) { _ = client.receive(.event(event), at: now) }
    }

    /// 把房主的一批输出（快照广播、开赛帧）交给成员。
    private func adopt(_ outputs: [MatchRoomOutput], at now: TimeInterval) {
        for event in roomDeadlineEvents(outputs) { _ = client.receive(.event(event), at: now) }
    }
}

/// 成员失联后留在房间里的等待有总期限：从失联那一刻起满 roomLostTimeout 就认定房间结束（ADR-0017 §4）。
/// 旧的 poll 在重连请求挂着时只看本次请求的超时：临近上限才发出的重连会把成员留到「发出时刻 + joinTimeout」，
/// 逾期到达的确认还照常把成员接回房间。总期限要在四个入口上都优先——周期推进、链路恢复、失联中收到房主快照的自动重连、
/// 重连的回复。全程注入时钟，每一步的时刻写死；默认参数（30 秒 / 5 秒）与 #285 用例的参数（6 秒 / 1.5 秒）各走一遍。
func matchRoomClientRoomLostDeadlineTests() {
    let defaults = MatchRoomTimings()
    /// 失联时刻，各场景都从它起算。
    let lostAt: TimeInterval = 5001

    /// 成员入房（可在比赛中）后与房主失联，还没有发出任何重连。
    func lostHost(_ timings: MatchRoomTimings, at loss: TimeInterval = lostAt, inMatch: Bool = false)
        -> (fixture: RoomDeadlineFixture, lost: [MatchRoomOutput])? {
        let fixture = RoomDeadlineFixture(timings)
        guard fixture.enterRoom(inMatch: inMatch) else { return nil }
        let lost = fixture.client.linkLost(at: loss)
        guard fixture.client.stage == .hostLost else { return nil }
        return (fixture, lost)
    }

    /// 链路在离到点半秒时恢复：成员发出重连，房主的确认已经生成、扣住不交。
    func rejoiningNearDeadline(_ timings: MatchRoomTimings, at loss: TimeInterval = lostAt, inMatch: Bool = false)
        -> (fixture: RoomDeadlineFixture, reply: MatchRoomEvent?, lost: [MatchRoomOutput],
            roomID: MatchRoomID?, rejoinRequestID: UInt32?)? {
        guard let state = lostHost(timings, at: loss, inMatch: inMatch) else { return nil }
        let sent = loss + timings.roomLostTimeout - 0.5
        let outputs = state.fixture.client.linkRestored(at: sent)
        guard state.fixture.client.stage == .rejoining else { return nil }
        let fixture = state.fixture
        return (fixture, fixture.heldReply(to: outputs, at: sent), state.lost,
                fixture.client.roomID, roomDeadlineRejoinRequestID(outputs))
    }

    /// 一组参数下把四个入口各走一遍。
    func entryPoints(_ timings: MatchRoomTimings, _ label: String) {
        let deadline = lostAt + timings.roomLostTimeout
        /// 临近上限才发出重连：离到点只剩半秒。
        let sent = deadline - 0.5
        check(timings.joinTimeout > 0.7, "\(label)：前置——到点之后，请求超时还没到")

        // 周期推进：到期之前照常等着，恰好到点当场结束
        guard let polling = rejoiningNearDeadline(timings), polling.reply != nil else {
            check(false, "\(label)：成员入房、失联并在临近上限时发出重连，房主给出确认（前置）"); return
        }
        check(roomDeadlineSafety(polling.lost) == [.hostLost] && roomDeadlineLocal(polling.lost) == [.hostLost],
              "\(label)：失联那一刻要求本机失能并中止（实际 \(roomDeadlineText(polling.lost))）")
        let waiting = polling.fixture.client.poll(at: deadline - 0.1)
        check(polling.fixture.client.stage == .rejoining && waiting.isEmpty,
              "\(label)：到期之前：重连请求照常等着，不提前结束（实际 \(polling.fixture.client.stage)，\(roomDeadlineText(waiting))）")
        let ended = polling.fixture.client.poll(at: deadline)
        check(roomDeadlineLocal(ended) == [.roomEnded(.hostLost)] && roomDeadlineSafety(ended).isEmpty,
              "\(label)：恰好到点：周期推进当场结束房间，只报一次 roomEnded / hostLost，不再要求失能（实际 \(roomDeadlineText(ended))）")
        checkRoomDeadlineCleared(polling.fixture.client, "\(label)：恰好到点")
        let settled = polling.fixture.client.poll(at: sent + timings.joinTimeout)
        check(settled.isEmpty && polling.fixture.client.stage == .entry,
              "\(label)：结束之后的周期推进不再产生任何输出（实际 \(roomDeadlineText(settled))）")

        // 重连的回复：恰好到点才送达，中间没有轮询
        guard let late = rejoiningNearDeadline(timings), let reply = late.reply, let roomID = late.roomID,
              let rejoinRequestID = late.rejoinRequestID else {
            check(false, "\(label)：第二名成员入房、失联并发出重连（前置）"); return
        }
        let delivered = late.fixture.client.receive(.event(reply), at: deadline)
        check(roomDeadlineLocal(delivered) == [.roomEnded(.hostLost)] && roomDeadlineSafety(delivered).isEmpty,
              "\(label)：恰好到点才送达的确认：不接受，按 hostLost 结束，不再要求失能（实际 \(roomDeadlineText(delivered))）")
        checkRoomDeadlineCleared(late.fixture.client, "\(label)：到点送达的确认")
        // 同一帧确认再来一次，房主对这条重连的拒绝也到了：房间已经结束，什么都不再发生
        let again = late.fixture.client.receive(.event(reply), at: deadline + 0.3)
        let rejection = MatchRoomEvent.rejected(
            header: MatchRoomEventHeader(roomID: roomID, revision: 0, hostNowMs: 0, audience: .sender),
            memberID: MatchRoomMemberID(rawValue: 0), requestID: rejoinRequestID, reason: .unknownResumeToken)
        let refused = late.fixture.client.receive(.event(rejection), at: deadline + 0.4)
        check(again.isEmpty && refused.isEmpty && late.fixture.client.stage == .entry,
              "\(label)：重复的逾期确认与迟到的拒绝：不再产生任何输出（实际 \(roomDeadlineText(again)) / \(roomDeadlineText(refused))）")

        // 重连没有得到回应：到点就结束，不留到「发出时刻 + 请求超时」
        guard let silent = rejoiningNearDeadline(timings) else {
            check(false, "\(label)：第三名成员入房、失联并发出重连（前置）"); return
        }
        let overdue = silent.fixture.client.poll(at: deadline + 0.2)
        check(roomDeadlineLocal(overdue) == [.roomEnded(.hostLost)],
              "\(label)：重连挂着没有回应：到点就结束（实际 \(roomDeadlineText(overdue))）")
        checkRoomDeadlineCleared(silent.fixture.client, "\(label)：没有回应的重连")

        // 对照：到期之前确认送达——照常以原身份接回，未 Ready，不补入局次，也没有新的安全事件
        guard let inTime = rejoiningNearDeadline(timings), let inTimeReply = inTime.reply,
              let memberID = inTime.fixture.client.memberID else {
            check(false, "\(label)：第四名成员入房、失联并发出重连（前置）"); return
        }
        let back = inTime.fixture.client.receive(.event(inTimeReply), at: deadline - 0.1)
        check(roomDeadlineLocal(back) == [.reattached] && roomDeadlineSafety(back).isEmpty,
              "\(label)：到期之前的确认：报一次 reattached，没有安全事件（实际 \(roomDeadlineText(back))）")
        let reattached = inTime.fixture.client
        check(reattached.stage == .inRoom && reattached.memberID == memberID && !reattached.isReady
              && reattached.match == nil && !reattached.isParticipating,
              "\(label)：接回后还是原来的成员号，未 Ready，不补入局次（实际 \(reattached.stage)）")
        // 同一帧确认在到期之后又到一次：成员已经在房间里，它只是房主还活着的证据
        let duplicate = inTime.fixture.client.receive(.event(inTimeReply), at: deadline + 0.2)
        check(duplicate.isEmpty && inTime.fixture.client.stage == .inRoom && !inTime.fixture.client.isReady,
              "\(label)：接回之后重复到达的确认：不产生任何输出（实际 \(roomDeadlineText(duplicate))）")

        // 链路恢复：周期推进还没轮到它，恰好到点——不发重连，当场结束
        guard let lateLink = lostHost(timings) else { check(false, "\(label)：第五名成员入房并失联（前置）"); return }
        let restored = lateLink.fixture.client.linkRestored(at: deadline)
        check(roomDeadlineLocal(restored) == [.roomEnded(.hostLost)] && roomDeadlineCommands(restored).isEmpty,
              "\(label)：恰好到点的链路恢复：不重连过期的房间，当场结束（实际 \(roomDeadlineText(restored))）")
        checkRoomDeadlineCleared(lateLink.fixture.client, "\(label)：到点之后的链路恢复")

        // 失联中收到房主的快照：自动重连的入口。到期之前照常重连，到点之后不重连
        guard let heard = lostHost(timings), let frame = heard.fixture.hostSnapshot(at: deadline - 0.1) else {
            check(false, "\(label)：第六名成员入房并失联（前置）"); return
        }
        let automatic = heard.fixture.client.receive(.event(frame), at: deadline - 0.1)
        check(heard.fixture.client.stage == .rejoining && roomDeadlineRejoinRequestID(automatic) != nil
              && roomDeadlineLocal(automatic).isEmpty,
              "\(label)：到期之前的房主快照：照常自动重连（实际 \(heard.fixture.client.stage)，\(roomDeadlineText(automatic))）")
        guard let deaf = lostHost(timings), let overdueFrame = deaf.fixture.hostSnapshot(at: deadline + 0.2) else {
            check(false, "\(label)：第七名成员入房并失联（前置）"); return
        }
        let ignored = deaf.fixture.client.receive(.event(overdueFrame), at: deadline + 0.2)
        check(roomDeadlineLocal(ignored) == [.roomEnded(.hostLost)] && roomDeadlineCommands(ignored).isEmpty,
              "\(label)：到点之后的房主快照：不凭它重连过期的房间（实际 \(roomDeadlineText(ignored))）")
        checkRoomDeadlineCleared(deaf.fixture.client, "\(label)：到点之后的房主快照")
    }

    entryPoints(defaults, "默认 30 / 5 秒")
    entryPoints(roomWireTimings, "原测试 6 / 1.5 秒")

    // 比赛中失联：先要求本机失能并中止这一局；到点之后的确认同样不接，结束时不重复要求失能
    let playLostAt: TimeInterval = 5006
    let playDeadline = playLostAt + defaults.roomLostTimeout
    guard let playing = rejoiningNearDeadline(defaults, at: playLostAt, inMatch: true), let playReply = playing.reply else {
        check(false, "比赛中失联：成员入房、开赛并在临近上限时发出重连（前置）"); return
    }
    check(playing.lost.contains(.disableAndAbort(.hostLost, matchID: roomMatch(1))) && roomDeadlineLocal(playing.lost) == [.hostLost],
          "比赛中失联：要求本机失能并中止这一局（实际 \(roomDeadlineText(playing.lost))）")
    let playBack = playing.fixture.client.receive(.event(playReply), at: playDeadline - 0.1)
    check(roomDeadlineLocal(playBack) == [.reattached] && roomDeadlineSafety(playBack).isEmpty
          && playing.fixture.client.stage == .inRoom && !playing.fixture.client.isParticipating && !playing.fixture.client.isReady,
          "比赛中失联后期限内接回：不补入局次，未 Ready，没有新的安全事件（实际 \(roomDeadlineText(playBack))）")
    guard let playLate = rejoiningNearDeadline(defaults, at: playLostAt, inMatch: true), let playLateReply = playLate.reply else {
        check(false, "比赛中失联：第二名成员入房、开赛并发出重连（前置）"); return
    }
    let playEnded = playLate.fixture.client.receive(.event(playLateReply), at: playDeadline + 0.2)
    check(roomDeadlineLocal(playEnded) == [.roomEnded(.hostLost)] && roomDeadlineSafety(playEnded).isEmpty,
          "比赛中失联后逾期的确认：不接受，按 hostLost 结束，不再要求失能（实际 \(roomDeadlineText(playEnded))）")
    checkRoomDeadlineCleared(playLate.fixture.client, "比赛中失联后逾期确认")

    // 多次断线：每次失联各自起算。接回之后隔了很久再失联，上限从新的失联时刻算
    let cycling = RoomDeadlineFixture(defaults)
    guard cycling.enterRoom(), let originalMember = cycling.client.memberID else {
        check(false, "多次断线：成员入房并 Ready（前置）"); return
    }
    _ = cycling.client.linkLost(at: 5001)
    guard let first = cycling.heldReply(to: cycling.client.linkRestored(at: 5002), at: 5002) else {
        check(false, "多次断线：第一次重连得到房主确认（前置）"); return
    }
    let firstBack = cycling.client.receive(.event(first), at: 5002.2)
    check(roomDeadlineLocal(firstBack) == [.reattached] && cycling.client.memberID == originalMember,
          "第一次断线：失联 1 秒后接回，成员号不变（实际 \(roomDeadlineText(firstBack))）")
    // 第二次：5010 失联，29.5 秒后才恢复。离第一次失联已经 38 秒多，上限要从第二次失联起算
    _ = cycling.client.linkLost(at: 5010)
    guard let second = cycling.heldReply(to: cycling.client.linkRestored(at: 5039.5), at: 5039.5) else {
        check(false, "多次断线：第二次重连得到房主确认（前置）"); return
    }
    let secondBack = cycling.client.receive(.event(second), at: 5039.9)
    check(roomDeadlineLocal(secondBack) == [.reattached] && cycling.client.stage == .inRoom
          && cycling.client.memberID == originalMember,
          "第二次断线：上限从这一次失联起算，期限内照常接回（实际 \(roomDeadlineText(secondBack))）")
    // 第三次：5045 失联，29.5 秒后才恢复，确认在到点之后才到
    _ = cycling.client.linkLost(at: 5045)
    guard let third = cycling.heldReply(to: cycling.client.linkRestored(at: 5074.5), at: 5074.5) else {
        check(false, "多次断线：第三次重连得到房主确认（前置）"); return
    }
    let thirdBack = cycling.client.receive(.event(third), at: 5075.2)
    check(roomDeadlineLocal(thirdBack) == [.roomEnded(.hostLost)], "第三次断线：确认在到点之后到达，不接回（实际 \(roomDeadlineText(thirdBack))）")
    checkRoomDeadlineCleared(cycling.client, "多次断线")
    // 之后重新凭房间码入房：拿得到新的身份，未 Ready
    check(cycling.joinAgain(at: 5076) && cycling.client.memberID.map { $0 != originalMember } == true && !cycling.client.isReady,
          "房间结束后可以重新入房：新的成员号，未 Ready")

    // 同一次失联里反复重连：总期限从失联那一刻起算，不随每一次重连顺延
    guard let retrying = lostHost(defaults) else { check(false, "反复重连：成员入房并失联（前置）"); return }
    var retrySafety = roomDeadlineSafety(retrying.lost)
    _ = retrying.fixture.client.linkRestored(at: 5002)
    let unanswered = retrying.fixture.client.poll(at: 5002 + defaults.joinTimeout)
    check(retrying.fixture.client.stage == .hostLost && roomDeadlineLocal(unanswered).isEmpty,
          "第一次重连没有回应：总期限未到，回到失联等待（实际 \(retrying.fixture.client.stage)，\(roomDeadlineText(unanswered))）")
    guard let retryFrame = retrying.fixture.hostSnapshot(at: 5010) else { check(false, "反复重连：房主给出权威快照（前置）"); return }
    let automatic = retrying.fixture.client.receive(.event(retryFrame), at: 5010)
    check(retrying.fixture.client.stage == .rejoining && roomDeadlineRejoinRequestID(automatic) != nil,
          "失联中收到房主快照：自动重连（实际 \(retrying.fixture.client.stage)）")
    let stillUnanswered = retrying.fixture.client.poll(at: 5010 + defaults.joinTimeout)
    check(retrying.fixture.client.stage == .hostLost && roomDeadlineLocal(stillUnanswered).isEmpty,
          "第二次重连没有回应：仍在失联等待（实际 \(retrying.fixture.client.stage)，\(roomDeadlineText(stillUnanswered))）")
    _ = retrying.fixture.client.linkRestored(at: lostAt + defaults.roomLostTimeout - 0.5)
    check(retrying.fixture.client.stage == .rejoining, "第三次重连在临近上限时发出（前置，实际 \(retrying.fixture.client.stage)）")
    let retryEnded = retrying.fixture.client.poll(at: lostAt + defaults.roomLostTimeout)
    retrySafety += roomDeadlineSafety(retryEnded)
    check(roomDeadlineLocal(retryEnded) == [.roomEnded(.hostLost)],
          "反复重连：在失联满 30 秒的那一刻结束，不是「最后一次重连 + 5 秒」（实际 \(roomDeadlineText(retryEnded))）")
    check(retrySafety == [.hostLost], "整段失联只要求过一次失能（实际 \(retrySafety)）")
    checkRoomDeadlineCleared(retrying.fixture.client, "反复重连")

    // 首次入房没有失联起点：只受请求超时约束，等不到回应记 joinFailed / noResponse（#285 的区分不变）
    let hosting = RoomDeadlineFixture(defaults)
    guard hosting.enterRoom(), let code = hosting.roomCode else { check(false, "首次入房：房主开着房（前置）"); return }
    var newcomer = MatchRoomClient(random: roomWireRandom(0x3170_0003), clock: RoomSteppingClock(5000), timings: defaults)
    _ = newcomer.join(code: code, name: "DS B", at: 5000)
    let newcomerSilent = newcomer.poll(at: 5000 + defaults.joinTimeout)
    check(roomDeadlineLocal(newcomerSilent) == [.joinFailed(.noResponse)] && roomDeadlineSafety(newcomerSilent).isEmpty,
          "首次入房等不到回应：记 joinFailed / noResponse，不记房间结束，不要求失能（实际 \(roomDeadlineText(newcomerSilent))）")
    checkRoomDeadlineCleared(newcomer, "首次入房超时")
}
