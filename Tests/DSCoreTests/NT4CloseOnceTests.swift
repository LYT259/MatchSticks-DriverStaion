import Foundation
import DSCore
#if !os(Windows)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#endif

// MARK: stop() 返回 = 监听口已经交还（#288）
//
// CloseOnce 原先在锁内置 released 并 broadcast，close(2) 在解锁之后才由另一条线程执行。stop() 的调用方被叫醒就返回，
// 所以 stop() 返回（以及 isReleased 变真）都可能早于 close 的系统调用：固定端口上停了立刻重启，偶尔 EADDRINUSE。
// 这里用真服务器反复「起、停、立刻往同一个监听地址上绑」，核对调用方看得到的那一面；三个阶段本身由下面的
// nt4CloseOnceReleaseTests 钉住。只用系统分配的回环端口，不碰任何固定端口。

/// 往这个回环地址上绑一个新套接字，绑上就关掉。reuse 决定设不设地址复用。返回 nil 表示绑上了，否则是 errno
private func nt4BindProbe(port: UInt16, reuse: Bool) -> Int32? {
    let probe = SocketCompat.tcpSocket()
    guard probe >= 0 else { return -1 }
    if reuse { SocketCompat.setReuseAddress(probe) }
    var address = SocketCompat.loopbackAddress(port: port)
    let bound = SocketCompat.bindSocket(probe, &address)
    let failure: Int32? = bound == 0 ? nil : SocketCompat.lastError
    SocketCompat.closeSocket(probe)
    return failure
}

/// 起一台服务器，等它监听起来，返回监听口。绑不上（口还占着之类）时监听线程会把自己标成没在跑，一发现就返回 nil，不干等
private func nt4StartAndWait(_ server: NT4Server) -> UInt16? {
    server.start(loopbackOnly: true)
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return endpoint.port }
        if !server.isRunning { return nil }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return nil
}

/// 一轮里量到的数
private struct NT4StopReleaseSample {
    /// 这一轮开头在同一个口上起的监听有没有起来。从第 2 轮起，它就是「上一轮 stop() 之后立刻重启」的结果
    var started = false
    var stopSeconds: TimeInterval = 0
    /// stop() 返回那一刻监听描述符还开着。Windows 上没有 fcntl，量不到，恒为 false
    var listenerOpenAtReturn = false
    /// stop() 一返回就往同一个地址上绑的结果；nil 表示当场绑上。没连过客户端的不带地址复用，连过的带（见下）
    var immediateBindError: Int32?
    /// 监听描述符没当场关掉时，从 stop() 返回到真正关掉等了多久
    var releaseDelay: TimeInterval = 0
    /// 停了之后在同一个口上立刻再起一台，新监听者起没起来、收不收连接
    var restarted = false
}

/// 一轮：起监听（port 为 0 时由系统分配，之后就用这个口）、停、立刻探、在同一个口上再起。
/// withClient：停之前有一条已握手的客户端连着。
private func nt4StopReleaseRound(port: UInt16, withClient: Bool) -> (sample: NT4StopReleaseSample, port: UInt16) {
    var sample = NT4StopReleaseSample()
    let server = NT4Server(port: port)
    guard let port = nt4StartAndWait(server) else {
        server.stop()
        return (sample, port)
    }
    sample.started = true
    var client: Int32 = -1
    if withClient { client = nt4TestUpgradedClient(server, label: "NT4 stop() 端口释放夹具")?.sock ?? -1 }
    defer { if client >= 0 { SocketCompat.closeSocket(client) } }

    #if !os(Windows)
    // 监听描述符的编号：本地端口是监听口、没有对端的那个。趁服务器还在跑先找好，stop() 之后一次系统调用都不多花
    let listener = nt4OpenSocketDescriptors().first { descriptor in
        guard let local = SocketCompat.localAddress(Int32(descriptor)) else { return false }
        return SocketCompat.port(of: local) == port && SocketCompat.peerAddress(Int32(descriptor)) == nil
    }
    /// 这个编号上挂的还是本口的监听者。描述符关掉之后编号随时会分给别人，所以不按编号认，按样子认
    func stillListening() -> Bool {
        guard let listener, fcntl(Int32(listener), F_GETFD) >= 0,
              let local = SocketCompat.localAddress(Int32(listener)) else { return false }
        return SocketCompat.port(of: local) == port && SocketCompat.peerAddress(Int32(listener)) == nil
    }
    #endif

    let stopBegan = Date()
    server.stop()
    sample.stopSeconds = Date().timeIntervalSince(stopBegan)

    // 紧跟着 stop() 的两个探测：先看描述符（一次系统调用，最紧），再试绑。
    // 连过客户端的口上，上一条连接在系统里还留着记录，不带地址复用本来就绑不上；服务器自己重启是带复用的
    #if !os(Windows)
    sample.listenerOpenAtReturn = stillListening()
    sample.immediateBindError = nt4BindProbe(port: port, reuse: withClient)
    // 没当场放开的轮：量它到底多久才放开，窗口有多宽。最多等 2 秒
    if sample.listenerOpenAtReturn || sample.immediateBindError == SocketCompat.eaddrinuse {
        let waitBegan = Date()
        while Date() < waitBegan.addingTimeInterval(2) {
            if !stillListening() && nt4BindProbe(port: port, reuse: withClient) == nil { break }
            usleep(200)
        }
        sample.releaseDelay = Date().timeIntervalSince(waitBegan)
    }
    #else
    sample.immediateBindError = withClient ? nil : nt4BindProbe(port: port, reuse: false)
    #endif

    // 在同一个口上立刻再起一台：新监听者要起来，也要收连接
    let restarted = NT4Server(port: port)
    sample.restarted = nt4StartAndWait(restarted) == port
    if sample.restarted {
        let newcomer = nt4TestConnect("127.0.0.1", port: port)
        sample.restarted = newcomer >= 0
        if newcomer >= 0 { SocketCompat.closeSocket(newcomer) }
    }
    restarted.stop()
    return (sample, port)
}

/// 一条线程：先让系统分一个口，之后每轮都停在同一个口上、立刻探、再起
private func nt4StopReleaseRounds(count: Int, withClient: Bool) -> [NT4StopReleaseSample] {
    var samples: [NT4StopReleaseSample] = []
    var port: UInt16 = 0
    for _ in 0..<count {
        let round = nt4StopReleaseRound(port: port, withClient: withClient)
        samples.append(round.sample)
        if round.sample.started { port = round.port }
    }
    return samples
}

/// 多条线程各守一个口同时跑，把各轮量到的数收在一起
private final class NT4StopReleaseCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [NT4StopReleaseSample] = []
    func append(_ rounds: [NT4StopReleaseSample]) { lock.lock(); samples += rounds; lock.unlock() }
    var all: [NT4StopReleaseSample] { lock.lock(); defer { lock.unlock() }; return samples }
}

private func nt4RunStopReleaseRounds(threads: Int, roundsPerThread: Int, withClient: Bool) -> [NT4StopReleaseSample] {
    let collector = NT4StopReleaseCollector()
    let group = DispatchGroup()
    for _ in 0..<threads {
        group.enter()
        Thread {
            collector.append(nt4StopReleaseRounds(count: roundsPerThread, withClient: withClient))
            group.leave()
        }.start()
    }
    _ = group.wait(timeout: .now() + .seconds(60))
    return collector.all
}

func nt4StopReleasesListenerTests() {
    // 8 条线程各守一个口。每轮有两次 stop()（本轮的，和停了之后立刻再起的那台），macOS 上各要等监听线程
    // 200 毫秒的读等待超时，顺序跑一轮约 0.4 秒；并行跑这一组 3 秒出头。
    // Windows 上量不到的两项不列：描述符还在不在（没有 fcntl），带地址复用能不能绑上（Windows 的地址复用盖得过别人的监听者）
    let threads = 8
    let roundsPerThread = 4
    let clientRounds = 3

    // 没连过客户端的监听口：stop() 一返回，描述符已关，同一个地址不带地址复用当场能再绑上，同一个口上立刻能再起
    let bare = nt4RunStopReleaseRounds(threads: threads, roundsPerThread: roundsPerThread, withClient: false)
    let report = nt4StopReleaseReport(bare, label: "没连过客户端的")
    check(bare.count == threads * roundsPerThread,
          "NT4 stop() 端口释放：没连过客户端的 \(threads * roundsPerThread) 轮全部跑完（跑了 \(bare.count) 轮）")
    check(report.restartFailures.isEmpty,
          "NT4 stop() 端口释放：没连过客户端的口，每停一次同一个口上立刻都能再起（\(bare.count) 轮里 \(report.restartFailures.count) 轮没起来）")
    #if !os(Windows)
    check(report.openAtReturn.isEmpty,
          "NT4 stop() 端口释放：没连过客户端的每一轮，stop() 返回那一刻监听描述符都已经关掉（\(bare.count) 轮里 \(report.openAtReturn.count) 轮还开着，最长又等了 \(report.longestRelease) ms）")
    #endif
    check(report.bindRefused.isEmpty && report.bindFailed.isEmpty,
          "NT4 stop() 端口释放：没连过客户端的每一轮，stop() 一返回同一个监听地址不带地址复用当场能再绑上（\(bare.count) 轮里 \(report.bindRefused.count) 轮 EADDRINUSE\(report.bindFailed.isEmpty ? "" : "，\(report.bindFailed.count) 轮别的错误 \(report.bindFailed)")）")

    // 连过客户端的口：停了之后在同一个口上再起一台，这是固定端口的调用方真实的写法
    let connected = nt4RunStopReleaseRounds(threads: threads, roundsPerThread: clientRounds, withClient: true)
    let again = nt4StopReleaseReport(connected, label: "连过客户端的")
    check(connected.count == threads * clientRounds,
          "NT4 stop() 端口释放：连过客户端的 \(threads * clientRounds) 轮全部跑完（跑了 \(connected.count) 轮）")
    check(again.restartFailures.isEmpty,
          "NT4 stop() 端口释放：连过客户端的口，每停一次同一个口上立刻都能再起、新监听者都收连接（\(connected.count) 轮里 \(again.restartFailures.count) 轮没有）")
    #if !os(Windows)
    check(again.openAtReturn.isEmpty,
          "NT4 stop() 端口释放：连过客户端的每一轮，stop() 返回那一刻监听描述符也已经关掉（\(connected.count) 轮里 \(again.openAtReturn.count) 轮还开着）")
    check(again.bindRefused.isEmpty && again.bindFailed.isEmpty,
          "NT4 stop() 端口释放：连过客户端的每一轮，stop() 一返回同一个监听地址带地址复用当场能再绑上（\(connected.count) 轮里 \(again.bindRefused.count) 轮 EADDRINUSE\(again.bindFailed.isEmpty ? "" : "，\(again.bindFailed.count) 轮别的错误 \(again.bindFailed)")）")
    #endif
}

/// 把一组轮次的数归一下：哪几种现象各出现了几轮，窗口最长多宽。顺带打印一行，工程日志要引用
private func nt4StopReleaseReport(_ samples: [NT4StopReleaseSample], label: String) -> (
        restartFailures: [Int], openAtReturn: [Int], bindRefused: [Int], bindFailed: [Int32], longestRelease: String) {
    // 每一轮开头那台是「上一轮停了之后立刻再起」的那台（各线程的第 1 轮由系统分口，起不来另有原因，一样算失败）
    let restartFailures = samples.indices.filter { !samples[$0].started || !samples[$0].restarted }
    let openAtReturn = samples.indices.filter { samples[$0].listenerOpenAtReturn }
    let bindRefused = samples.indices.filter { samples[$0].immediateBindError == SocketCompat.eaddrinuse }
    let bindFailed: [Int32] = samples.compactMap { sample in
        guard let error = sample.immediateBindError, error != SocketCompat.eaddrinuse else { return nil }
        return error
    }
    let longestRelease = (openAtReturn.map { samples[$0].releaseDelay }.max() ?? 0) * 1000
    let slowestStop = (samples.map(\.stopSeconds).max() ?? 0) * 1000
    print("  #288 端口释放：\(label)\(samples.count) 轮，停了之后同一个口上没再起来 \(restartFailures.count) 轮，返回时描述符还开着 \(openAtReturn.count) 轮，当场重绑 EADDRINUSE \(bindRefused.count) 轮，最长放开等待 \(String(format: "%.2f", longestRelease)) ms，stop() 最慢 \(String(format: "%.0f", slowestStop)) ms")
    return (restartFailures, openAtReturn, bindRefused, bindFailed, String(format: "%.2f", longestRelease))
}

// MARK: CloseOnce：开始关闭、认领 close、实际交还
//
// 三个阶段分得清（#288）：
//   开始关闭（isClosed）——之后不再开始新的调用；进行中的调用还在跑，描述符还开着；
//   认领 close——进行中的调用都返回了，某一个线程拿到执行 close 的权柄；
//   实际交还（isReleased）——close 的系统调用已经返回，编号回到系统手里。
// 用注入的 shutdown / close 把并发钉在确定的次序上：一个调用停在描述符上（像监听线程停在读等待里），
// 另一个线程带等待地关；close 进了门先不放行。等待的一方什么时候回来、各阶段各成立什么，只认这几个信号。

/// 多个线程都要读的开关
private final class NT4CloseOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func raise() { lock.lock(); raised = true; lock.unlock() }
    var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return raised }
}

/// 替 CloseOnce 记下它对描述符做过的 shutdown 与 close。holdClose() 之后的 close 进了门先停在信号量上，放行才返回。
/// 用了它，真描述符就不会被关，由测试自己收
private final class NT4CloseOnceProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var shutdownCount = 0
    private var closeCount = 0
    private var holds = false
    let closeEntered = DispatchSemaphore(value: 0)
    let closeMayFinish = DispatchSemaphore(value: 0)

    var shutdowns: Int { lock.lock(); defer { lock.unlock() }; return shutdownCount }
    var closes: Int { lock.lock(); defer { lock.unlock() }; return closeCount }

    func holdClose() { lock.lock(); holds = true; lock.unlock() }

    func interrupt(_ fd: Int32) { lock.lock(); shutdownCount += 1; lock.unlock() }

    func release(_ fd: Int32) {
        lock.lock()
        closeCount += 1
        let hold = holds
        lock.unlock()
        if hold {
            closeEntered.signal()
            _ = closeMayFinish.wait(timeout: .now() + .seconds(10))
        }
    }
}

/// 让一次 withSocket 停在描述符上：线程进了 body 先报到，等放行才返回
private func nt4ParkCall(on handle: CloseOnce, entered: DispatchSemaphore, gate: DispatchSemaphore) -> Thread {
    let thread = Thread {
        _ = handle.withSocket { _ in
            entered.signal()
            _ = gate.wait(timeout: .now() + .seconds(10))
            return 0
        }
    }
    thread.name = "matchsticks.driverstaion.tests.nt4-close-once-parked"
    thread.start()
    return thread
}

private func nt4Join(_ thread: Thread, limit: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(limit)
    while Date() < deadline && !thread.isFinished { Thread.sleep(forTimeInterval: 0.002) }
    return thread.isFinished
}

/// 另一个线程去关这个句柄，记下它回来没有
private func nt4RetireAsync(_ handle: CloseOnce, returned: NT4CloseOnceFlag, by closing: @escaping (CloseOnce) -> Void) -> Thread {
    let thread = Thread {
        closing(handle)
        returned.raise()
    }
    thread.name = "matchsticks.driverstaion.tests.nt4-close-once-retirer"
    thread.start()
    return thread
}

func nt4CloseOnceReleaseTests() {
    // 1. 没有进行中的调用：close() 自己当场关，返回时已经交还。之后不管再怎么关、再怎么用，都不碰描述符
    do {
        let fd = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(fd) }
        check(fd >= 0, "CloseOnce：夹具开得出套接字")
        let probe = NT4CloseOnceProbe()
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release)
        check(!handle.isClosed && !handle.isReleased, "CloseOnce：刚建出来的句柄既没开始关闭，也没交还")
        handle.close()
        check(handle.isClosed && handle.isReleased && probe.closes == 1 && probe.shutdowns == 0,
              "CloseOnce：没有进行中的调用时 close() 当场关掉，返回时已经交还（close \(probe.closes) 次）")
        handle.close()
        handle.shutdownAndClose()
        handle.shutdownWithoutWaiting()
        check(handle.withSocket { _ in 1 } == nil, "CloseOnce：开始关闭之后 withSocket 不再执行")
        check(probe.closes == 1 && probe.shutdowns == 0,
              "CloseOnce：已经交还的句柄，重复关闭不再碰描述符，也不补 shutdown（close \(probe.closes) 次，shutdown \(probe.shutdowns) 次）")
    }

    // 2. #288 的窗口：调用停在描述符上，另一边带等待地关。调用一返回，close 被认领、正在执行——等待的一方这时还不能走
    do {
        let fd = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(fd) }
        let probe = NT4CloseOnceProbe()
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release)
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let caller = nt4ParkCall(on: handle, entered: entered, gate: gate)
        defer {
            gate.signal()
            probe.closeMayFinish.signal()
            _ = nt4Join(caller, limit: 5)
        }
        check(entered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：一个调用停在描述符上")
        probe.holdClose()                                                   // 接下来那次 close 进了门先不放行
        let stopReturned = NT4CloseOnceFlag()
        let stopper = nt4RetireAsync(handle, returned: stopReturned) { $0.shutdownAndClose() }   // stop() 走的就是这一种
        Thread.sleep(forTimeInterval: 0.05)
        check(!stopReturned.isRaised && handle.isClosed && !handle.isReleased && probe.shutdowns == 1 && probe.closes == 0,
              "CloseOnce：调用还没返回时带等待的关闭不回来；关闭已经开始，描述符还没交还")
        gate.signal()                                                       // 调用返回：它认领 close，进去之后被钉住
        check(probe.closeEntered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：最后返回的调用去执行 close")
        Thread.sleep(forTimeInterval: 0.1)
        check(!stopReturned.isRaised, "CloseOnce：close 正在执行、还没返回时，带等待的关闭不回来（#288 的窗口）")
        check(!handle.isReleased, "CloseOnce：close 正在执行时 isReleased 仍是假")
        probe.closeMayFinish.signal()
        check(nt4Join(stopper, limit: 5) && stopReturned.isRaised && handle.isReleased && probe.closes == 1,
              "CloseOnce：close 执行完，等待的一方才回来，这时 isReleased 才变真；close 只执行了一次（\(probe.closes) 次）")
    }

    // 3. 不等的那种：调用还停着就立刻回来，close 交给它；之后带等待的关闭接手，等到 close 执行完才回来
    do {
        let fd = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(fd) }
        let probe = NT4CloseOnceProbe()
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release)
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let caller = nt4ParkCall(on: handle, entered: entered, gate: gate)
        defer {
            gate.signal()
            _ = nt4Join(caller, limit: 5)
        }
        check(entered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：一个调用停在描述符上")
        let began = Date()
        handle.shutdownWithoutWaiting()                                     // 控制环发现队列溢出时走的那一种：一微秒都不等
        let elapsed = Date().timeIntervalSince(began)
        check(elapsed < 0.2 && handle.isClosed && !handle.isReleased && probe.shutdowns == 1 && probe.closes == 0,
              "CloseOnce：不等的那种立刻回来（\(String(format: "%.3f", elapsed))s），close 交给还停在描述符上的那个调用")
        let takerReturned = NT4CloseOnceFlag()
        let taker = nt4RetireAsync(handle, returned: takerReturned) { $0.shutdownAndClose() }   // stop() 兜底：接着等
        Thread.sleep(forTimeInterval: 0.05)
        check(!takerReturned.isRaised, "CloseOnce：上一次没等到头的进行中调用，后来带等待的关闭接着等")
        gate.signal()
        check(nt4Join(taker, limit: 5) && takerReturned.isRaised && handle.isReleased && probe.closes == 1 && probe.shutdowns == 1,
              "CloseOnce：调用返回、close 执行完，接手的关闭才回来；close 与 shutdown 各一次（\(probe.closes) / \(probe.shutdowns)）")
    }

    // 4. 进行中的调用等满排空上限还没回来：带等待的关闭照旧回来，描述符由那个调用回来时关。
    //    那之后 close 可能正在别的线程上执行，编号随时会分给别人：再来关闭只接着等，不再 shutdown
    do {
        let fd = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(fd) }
        let probe = NT4CloseOnceProbe()
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release)
        let entered = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let caller = nt4ParkCall(on: handle, entered: entered, gate: gate)
        defer {
            gate.signal()
            probe.closeMayFinish.signal()
            _ = nt4Join(caller, limit: 5)
        }
        check(entered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：一个调用停在描述符上")
        let began = Date()
        handle.close()                                                      // 不 shutdown 的那种
        let elapsed = Date().timeIntervalSince(began)
        check(elapsed >= 0.45 && elapsed < 5 && handle.isClosed && !handle.isReleased && probe.closes == 0 && probe.shutdowns == 0,
              "CloseOnce：进行中的调用等满排空上限还没回来，带等待的关闭照旧回来，描述符还在（等了 \(String(format: "%.2f", elapsed))s）")
        probe.holdClose()
        gate.signal()                                                       // 那个调用这才返回，认领 close，被钉在 close 里
        check(probe.closeEntered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：迟回来的调用去执行 close")
        let lateReturned = NT4CloseOnceFlag()
        let late = nt4RetireAsync(handle, returned: lateReturned) { $0.shutdownAndClose() }
        Thread.sleep(forTimeInterval: 0.05)
        check(!lateReturned.isRaised && probe.shutdowns == 0,
              "CloseOnce：close 已被认领、正在执行时，再来一次带等待的关闭接着等，也不对这个编号 shutdown（shutdown \(probe.shutdowns) 次）")
        probe.closeMayFinish.signal()
        check(nt4Join(late, limit: 5) && lateReturned.isRaised && handle.isReleased && probe.closes == 1 && probe.shutdowns == 0,
              "CloseOnce：close 执行完，迟来的那次关闭才回来；close 一次，始终没有 shutdown（\(probe.closes) / \(probe.shutdowns)）")
    }

    // 5. 并发：6 个调用都停在描述符上，5 个线程同时带等待地关；调用陆续放行
    do {
        let fd = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(fd) }
        let probe = NT4CloseOnceProbe()
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release)
        let callers = 6
        let entered = DispatchSemaphore(value: 0)
        let gates = (0..<callers).map { _ in DispatchSemaphore(value: 0) }
        let parked = gates.map { nt4ParkCall(on: handle, entered: entered, gate: $0) }
        defer {
            gates.forEach { $0.signal() }
            probe.closeMayFinish.signal()
            parked.forEach { _ = nt4Join($0, limit: 5) }
        }
        var allParked = true
        for _ in 0..<callers { allParked = entered.wait(timeout: .now() + .seconds(5)) == .success && allParked }
        check(allParked, "CloseOnce：6 个调用都停在描述符上")
        let outcomes = (0..<5).map { _ in NT4CloseOnceFlag() }
        let stoppers = outcomes.map { nt4RetireAsync(handle, returned: $0) { $0.shutdownAndClose() } }
        Thread.sleep(forTimeInterval: 0.05)
        check(outcomes.allSatisfy { !$0.isRaised } && probe.closes == 0 && probe.shutdowns == 1,
              "CloseOnce：调用还停着的时候，5 个带等待的关闭一个都不回来，shutdown 只做一次（\(probe.shutdowns) 次）")
        probe.holdClose()
        for gate in gates {
            gate.signal()
            Thread.sleep(forTimeInterval: 0.005)
        }
        check(probe.closeEntered.wait(timeout: .now() + .seconds(5)) == .success, "CloseOnce：最后一个返回的调用去执行 close")
        Thread.sleep(forTimeInterval: 0.05)
        check(outcomes.allSatisfy { !$0.isRaised }, "CloseOnce：close 正在执行时，5 个带等待的关闭都还在等")
        probe.closeMayFinish.signal()
        check(stoppers.allSatisfy { nt4Join($0, limit: 5) } && outcomes.allSatisfy { $0.isRaised }
              && handle.isReleased && probe.closes == 1 && probe.shutdowns == 1,
              "CloseOnce：close 执行完，5 个等待的一方才都回来；close 与 shutdown 各一次（\(probe.closes) / \(probe.shutdowns)）")
    }

    // 6. 默认的 shutdown / close 作用在真描述符上
    do {
        let fd = SocketCompat.tcpSocket()
        let handle = CloseOnce(fd)
        let usable = handle.withSocket { SocketCompat.localAddress($0) } != nil
        handle.shutdownAndClose()
        check(usable && handle.isReleased && handle.withSocket { _ in 1 } == nil,
              "CloseOnce：真描述符——交还之前经句柄用得了，带等待的关闭回来时已经交还，之后不再执行")
        #if !os(Windows)
        let open = fcntl(fd, F_GETFD) >= 0
        check(!open, "CloseOnce：真描述符——带等待的关闭回来那一刻，描述符已经关了")
        #endif
    }

    // 7. 编号被系统分给别的套接字之后：旧句柄上所有会碰描述符的入口再走一遍，新套接字毫发无损
    #if !os(Windows)
    do {
        let fd = SocketCompat.tcpSocket()
        let handle = CloseOnce(fd)
        handle.close()
        // 强制系统把刚让出来的编号分给另一条连接
        let fresh = SocketCompat.tcpSocket()
        let moved = dup2(fresh, fd)
        guard fresh >= 0, moved == fd else {
            check(false, "CloseOnce：能把一条新连接放到刚让出来的编号上（dup2 得到 \(moved)，要让出的是 \(fd)）")
            if fresh >= 0 { SocketCompat.closeSocket(fresh) }
            return
        }
        defer { SocketCompat.closeSocket(fd); SocketCompat.closeSocket(fresh) }
        handle.close()
        handle.shutdownAndClose()
        handle.shutdownWithoutWaiting()
        check(handle.withSocket { SocketCompat.closeSocket($0) } == nil, "CloseOnce：已经交还的句柄不再执行新的调用")
        check(fcntl(fd, F_GETFD) >= 0, "CloseOnce：旧句柄的重复关闭没有关掉顶着这个编号的新连接")
        // 新连接没被 shutdown 过：连得上，也收得到
        let listener = SocketCompat.tcpSocket()
        defer { SocketCompat.closeSocket(listener) }
        var local = SocketCompat.loopbackAddress(port: 0)
        var accepted: Int32 = -1
        defer { if accepted >= 0 { SocketCompat.closeSocket(accepted) } }
        guard SocketCompat.bindSocket(listener, &local) == 0, SocketCompat.listenSocket(listener, backlog: 1) == 0,
              let address = SocketCompat.localAddress(listener) else {
            check(false, "CloseOnce：回环监听者夹具绑得上临时端口")
            return
        }
        var target = address
        let connected = SocketCompat.connectSocket(fd, &target) == 0
        if connected {
            accepted = SocketCompat.acceptSocket(listener)
            SocketCompat.setReceiveTimeout(accepted, seconds: 2)
        }
        var byte: UInt8 = 0
        let exchanged = connected && accepted >= 0 && SocketCompat.sendData(fd, Data([0x5A])) == 1
            && SocketCompat.receive(accepted, &byte, 1) == 1 && byte == 0x5A
        check(exchanged, "CloseOnce：顶着旧编号的新连接没被旧句柄 shutdown，照常收发")
    }
    #endif
}
