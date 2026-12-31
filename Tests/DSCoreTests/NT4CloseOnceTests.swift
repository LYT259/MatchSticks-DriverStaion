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
// 这里用真服务器反复「起、停、立刻探、在同一个口上再起」，核对调用方看得到的那一面；三个阶段本身由下面的
// nt4CloseOnceReleaseTests 钉住。只用系统分配的回环端口，不碰任何固定端口。
//
// 什么算失败，按归属来。权威的一项是描述符：stop() 一返回，本服务器这轮用过的监听描述符和接入的连接都得已经关掉
// （按 TCP 回环归属 + 内核套接字实例身份追踪，不认编号表象；0.5s 排空超时例外另由确定性契约自检核对）。
// 往同一个口上重绑、在同一个口上重启也试，这是调用方
// 实际会做的事；但端口号是系统分的，同一台机器上别的进程的套接字可能恰好拿到同一个号。绑不上、起不来的时候先查
// 本进程在这个口上还挂没挂套接字：挂了才是没放干净；一个都没有就是别人的，只记一笔，不算失败。
// Windows 上没有 fcntl，也没有描述符表可查：描述符那一项不量，重绑照原样判（那边的 runner 上没有别的进程在抢号）。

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

/// 在这个口上再起一台：起不来隔 10 毫秒再试一次，最多两次。刚让出来的号可能被别的进程拿去用一下
private func nt4StartWithRetry(_ server: NT4Server) -> UInt16? {
    if let port = nt4StartAndWait(server) { return port }
    Thread.sleep(forTimeInterval: 0.01)
    return nt4StartAndWait(server)
}

#if !os(Windows)
#if os(Linux)
private let nt4OwnedStreamSocketType = Int32(SOCK_STREAM.rawValue)
#else
private let nt4OwnedStreamSocketType = SOCK_STREAM
#endif

/// 本服务器的一个监听/接入套接字实例。归属按「TCP 流式 + 127.0.0.1 本地地址 + 角色一致 + 内核套接字实例身份」认：
/// 同端口 UDP 套接字、绑在别的本地 IP 上的套接字不进快照；实例 close(2) 后即使 fd 编号被新套接字复用也不会误报仍开（#634）。
private struct NT4OwnedDescriptor {
    let fd: Int32
    let tokenA: UInt64
    let tokenB: UInt64

    /// 单次只读内核查询取当前 fd 所指套接字的实例身份；绝不 dup 套接字（dup 会多占引用计数导致真关不掉）。
    /// Linux 用 socket inode（st_ino/st_dev，关闭或复用后必不同）；macOS 上 socket 的 fstat st_ino 恒为 0，
    /// 改用 proc_pidfdinfo 的 insi_gencnt（TCP 表内单调递增代际号）与 soi_protocol。
    private static func identity(of fd: Int32) -> (UInt64, UInt64)? {
        #if os(Linux)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return (UInt64(st.st_ino), UInt64(st.st_dev))
        #elseif canImport(Darwin)
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        guard proc_pidfdinfo(getpid(), fd, Int32(PROC_PIDFDSOCKETINFO), &info, size) > 0 else { return nil }
        return (UInt64(info.psi.soi_proto.pri_in.insi_gencnt), UInt64(UInt32(info.psi.soi_protocol)))
        #else
        return nil
        #endif
    }

    private static func socketType(_ fd: Int32) -> Int32? {
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == 0 else { return nil }
        return type
    }

    private static func isListening(_ fd: Int32) -> Bool? {
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, Int32(SO_ACCEPTCONN), &value, &length) == 0 else { return nil }
        return value != 0
    }

    /// 只收本服务器回环监听（peer 为 nil 且 SO_ACCEPTCONN）和本服务器接入的连接（peer 非 nil 且非监听）
    init?(_ fd: Int32, listenerPort: UInt16) {
        guard Self.socketType(fd) == nt4OwnedStreamSocketType,
              let local = SocketCompat.localAddress(fd),
              SocketCompat.port(of: local) == listenerPort,
              local.sin_addr.s_addr == SocketCompat.loopbackAddress(port: 0).sin_addr.s_addr,
              let listening = Self.isListening(fd),
              listening == (SocketCompat.peerAddress(fd) == nil),
              let token = Self.identity(of: fd) else { return nil }
        self.fd = fd
        tokenA = token.0
        tokenB = token.1
    }

    /// 这个内核套接字实例还没执行 close(2)（编号本身是否被复用不影响判定）
    var isStillOpen: Bool {
        guard let token = Self.identity(of: fd) else { return false }
        return token.0 == tokenA && token.1 == tokenB
    }
}

/// 本进程里占着这个 TCP 口的流式套接字（同端口 UDP 不会造成 TCP bind 的 EADDRINUSE，不算挡口）
private func nt4SocketsHolding(port: UInt16) -> [Int] {
    nt4OpenSocketDescriptors().filter { descriptor in
        let fd = Int32(descriptor)
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &length) == 0, type == nt4OwnedStreamSocketType else { return false }
        return SocketCompat.localAddress(fd).map { SocketCompat.port(of: $0) == port } ?? false
    }.sorted()
}
#endif

/// 一轮里量到的数
private struct NT4StopReleaseSample {
    /// 这一轮开头在同一个口上起的监听有没有起来。从第 2 轮起，它就是「上一轮 stop() 之后立刻重启」的结果
    var started = false
    var stopSeconds: TimeInterval = 0
    /// stop() 返回那一刻，本轮的监听描述符和服务器接入的连接还开着几个。Windows 上量不到，恒为 0
    var openAtReturn = 0
    /// 没当场关掉的那些，从 stop() 返回到真正关掉等了多久
    var releaseDelay: TimeInterval = 0
    /// stop() 一返回就往同一个地址上绑的结果；nil 表示当场绑上
    var immediateBindError: Int32?
    /// 绑不上的时候，本进程自己的监听或接入套接字还挂在这个口上
    var blockedByOwnSocket = false
    /// 停了之后在同一个口上立刻再起一台：起来并收连接了吗。nil 是这一轮算不了数，见 foreignHeldOut
    var restarted: Bool?
    /// 重绑或重启撞上了别的进程恰好拿到同一个号。只记一笔
    var foreignHolder = false
    /// 口此刻在别的进程手里，这一轮起不到、判不了：不计入任何一项
    var foreignHeldOut = false
}

/// 一轮：起监听（port 为 0 时由系统分配，之后就用这个口）、停、立刻探、在同一个口上再起。
/// withClient：停之前有一条已握手的客户端连着。
private func nt4StopReleaseRound(port: UInt16, withClient: Bool) -> (sample: NT4StopReleaseSample, port: UInt16) {
    var sample = NT4StopReleaseSample()
    let server = NT4Server(port: port)
    guard let port = nt4StartWithRetry(server) else {
        server.stop()
        #if !os(Windows)
        // 起不来：本进程里有套接字占着这个口才是没放干净，否则是别的进程拿着这个号。系统分口的那一轮不存在这回事
        if port != 0 { sample.foreignHeldOut = nt4SocketsHolding(port: port).isEmpty }
        #endif
        return (sample, port)
    }
    sample.started = true
    var client: Int32 = -1
    if withClient { client = nt4TestUpgradedClient(server, label: "NT4 stop() 端口释放夹具")?.sock ?? -1 }
    defer { if client >= 0 { SocketCompat.closeSocket(client) } }

    #if !os(Windows)
    // 本服务器这轮的描述符：监听，和接入那条客户端连接的。趁服务器还在跑先认好，stop() 之后每一次探测都只是一次系统调用
    let owned = nt4OpenSocketDescriptors().compactMap { NT4OwnedDescriptor(Int32($0), listenerPort: port) }
    #endif

    let stopBegan = Date()
    server.stop()
    sample.stopSeconds = Date().timeIntervalSince(stopBegan)

    // 先看描述符（每次探测只是一次系统调用，最紧），再试绑。
    // 没连过客户端的不带地址复用；连过客户端的口上，上一条连接在系统里还留着记录，不带复用本来就绑不上，
    // 服务器自己重启是带复用的
    #if os(Windows)
    sample.immediateBindError = withClient ? nil : nt4BindProbe(port: port, reuse: false)
    #else
    var left = owned.filter(\.isStillOpen)
    sample.openAtReturn = left.count
    let ownAtReturn = !left.isEmpty
    sample.immediateBindError = nt4BindProbe(port: port, reuse: withClient)
    // 自己的描述符没当场放开的：量它到底多久才放开，窗口有多宽。最多等 2 秒
    if ownAtReturn {
        let waitBegan = Date()
        while Date() < waitBegan.addingTimeInterval(2) {
            left = owned.filter(\.isStillOpen)
            if left.isEmpty { break }
            usleep(200)
        }
        sample.releaseDelay = Date().timeIntervalSince(waitBegan)
    }
    // 绑不上是谁挡的：返回那一刻本服务器的描述符还开着，或者此刻本进程在这个口上还挂着监听或接入的连接，就是自己没放干净；
    // 两者都没有，就是别的进程的套接字恰好拿到了同一个号
    if sample.immediateBindError == SocketCompat.eaddrinuse {
        sample.blockedByOwnSocket = ownAtReturn || !nt4SocketsHolding(port: port).isEmpty
        sample.foreignHolder = !sample.blockedByOwnSocket
    }
    #endif

    // 在同一个口上立刻再起一台：新监听者要起来，也要收连接
    let restarted = NT4Server(port: port)
    var up = nt4StartWithRetry(restarted) == port
    if up {
        let newcomer = nt4TestConnect("127.0.0.1", port: port)
        up = newcomer >= 0
        if newcomer >= 0 { SocketCompat.closeSocket(newcomer) }
    }
    restarted.stop()
    sample.restarted = up
    #if !os(Windows)
    if !up {
        // 两次都没起来：本进程里有套接字占着这个口才是失败，否则是别的进程拿着这个号，这一轮不算数
        if nt4SocketsHolding(port: port).isEmpty {
            sample.restarted = nil
            sample.foreignHolder = true
            sample.foreignHeldOut = true
        }
    }
    #endif
    return (sample, port)
}

/// 一条线程：先让系统分一个口，之后每轮都停在同一个口上、立刻探、再起。口被别的进程拿走了就换一个
private func nt4StopReleaseRounds(count: Int, withClient: Bool) -> [NT4StopReleaseSample] {
    var samples: [NT4StopReleaseSample] = []
    var port: UInt16 = 0
    for _ in 0..<count {
        let round = nt4StopReleaseRound(port: port, withClient: withClient)
        samples.append(round.sample)
        port = round.sample.started ? round.port : 0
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

/// 把一组轮次的数归一下：算得了的有几轮，哪几种现象各出现在几轮，窗口最长多宽。顺带打印一行，工程日志要引用
private func nt4StopReleaseReport(_ samples: [NT4StopReleaseSample], label: String) -> NT4StopReleaseReport {
    let judged = samples.filter { !$0.foreignHeldOut }
    let report = NT4StopReleaseReport(
        judged: judged.count,
        restartFailures: judged.filter { !$0.started || $0.restarted != true }.count,
        openAtReturn: judged.filter { $0.openAtReturn > 0 }.count,
        descriptorsLeftOpen: judged.reduce(0) { $0 + $1.openAtReturn },
        longestRelease: judged.map(\.releaseDelay).max() ?? 0,
        slowestStop: samples.map(\.stopSeconds).max() ?? 0,
        bindRefused: judged.filter { $0.immediateBindError == SocketCompat.eaddrinuse }.count,
        blockedByOwnSocket: judged.filter(\.blockedByOwnSocket).count,
        bindFailed: judged.compactMap { sample -> Int32? in
            guard let error = sample.immediateBindError, error != SocketCompat.eaddrinuse else { return nil }
            return error
        },
        foreignHolder: samples.filter(\.foreignHolder).count,
        foreignHeldOut: samples.filter(\.foreignHeldOut).count)
    print("  #288 端口释放：\(label)\(samples.count) 轮（判不了 \(report.foreignHeldOut) 轮），停了之后同一个口上没再起来 \(report.restartFailures) 轮，"
        + "返回时本服务器的描述符还开着 \(report.openAtReturn) 轮（共 \(report.descriptorsLeftOpen) 个，最长又等了 \(String(format: "%.2f", report.longestRelease * 1000)) ms），"
        + "当场重绑 EADDRINUSE \(report.bindRefused) 轮（本进程的套接字挡的 \(report.blockedByOwnSocket) 轮），"
        + "撞上别的进程拿到同一个号 \(report.foreignHolder) 轮，stop() 最慢 \(String(format: "%.0f", report.slowestStop * 1000)) ms")
    return report
}

private struct NT4StopReleaseReport {
    /// 判得了的轮数：口被别的进程拿着的轮不算
    let judged: Int
    /// 每一轮开头那台（上一轮停了之后立刻再起的）没起来，或者停了之后立刻再起的那台没起来、不收连接
    let restartFailures: Int
    let openAtReturn: Int
    let descriptorsLeftOpen: Int
    let longestRelease: TimeInterval
    let slowestStop: TimeInterval
    let bindRefused: Int
    let blockedByOwnSocket: Int
    let bindFailed: [Int32]
    let foreignHolder: Int
    let foreignHeldOut: Int
}

func nt4StopReleasesListenerTests() {
    // 多条线程各守一个口，但条数有上限。服务器的监听循环和每条连接的处理各占一个阻塞在系统调用上的 GCD 块：
    // 没连过客户端的轮，每条线程同时占 3 个（两台服务器的监听循环，加重启那台收一条连接的处理）；连过客户端的轮占 4 个。
    // Linux 上 libdispatch 的全局线程池实测只有 21 条宽（4 核，2026-12-17）：8 条线程时连接处理的块排不上，握手等满 4 秒超时。
    // 5 条线程峰值 15 个，3 条线程峰值 12 个，都留有余地。
    // 每轮有两次 stop()（本轮的，和停了之后立刻再起的那台），macOS 上各要等监听线程 200 毫秒的读等待超时，
    // 顺序跑一轮约 0.4 秒；这一组并行跑不到 3 秒。这一组抓窗口是概率性的，确定性的是 nt4CloseOnceRelease
    let bareThreads = 5
    let clientThreads = 3
    let roundsPerThread = 4
    let clientRounds = 3

    // 没连过客户端的监听口
    let bare = nt4RunStopReleaseRounds(threads: bareThreads, roundsPerThread: roundsPerThread, withClient: false)
    let report = nt4StopReleaseReport(bare, label: "没连过客户端的")
    check(bare.count == bareThreads * roundsPerThread,
          "NT4 stop() 端口释放：没连过客户端的 \(bareThreads * roundsPerThread) 轮全部跑完（跑了 \(bare.count) 轮）")
    check(report.judged > 0, "NT4 stop() 端口释放：没连过客户端的口至少有一轮判得了（\(report.judged) 轮）")
    check(report.restartFailures == 0,
          "NT4 stop() 端口释放：没连过客户端的口，每停一次同一个口上立刻都能再起、新监听者都收连接（\(report.judged) 轮里 \(report.restartFailures) 轮没有）")
    #if !os(Windows)
    check(report.openAtReturn == 0,
          "NT4 stop() 端口释放：没连过客户端的每一轮，stop() 返回那一刻监听描述符都已经关掉（\(report.judged) 轮里 \(report.openAtReturn) 轮还开着，最长又等了 \(String(format: "%.2f", report.longestRelease * 1000)) ms）")
    check(report.blockedByOwnSocket == 0 && report.bindFailed.isEmpty,
          "NT4 stop() 端口释放：没连过客户端的每一轮，stop() 一返回同一个监听地址不带地址复用当场能再绑上（\(report.judged) 轮里被本进程的套接字挡住 \(report.blockedByOwnSocket) 轮\(report.bindFailed.isEmpty ? "" : "，\(report.bindFailed.count) 轮别的错误 \(report.bindFailed)")）")
    #else
    check(report.bindRefused == 0 && report.bindFailed.isEmpty,
          "NT4 stop() 端口释放：没连过客户端的每一轮，stop() 一返回同一个监听地址不带地址复用当场能再绑上（\(report.judged) 轮里 \(report.bindRefused) 轮 EADDRINUSE\(report.bindFailed.isEmpty ? "" : "，\(report.bindFailed.count) 轮别的错误 \(report.bindFailed)")）")
    #endif

    // 连过客户端的口：停了之后在同一个口上再起一台，这是固定端口的调用方真实的写法
    let connected = nt4RunStopReleaseRounds(threads: clientThreads, roundsPerThread: clientRounds, withClient: true)
    let again = nt4StopReleaseReport(connected, label: "连过客户端的")
    check(connected.count == clientThreads * clientRounds,
          "NT4 stop() 端口释放：连过客户端的 \(clientThreads * clientRounds) 轮全部跑完（跑了 \(connected.count) 轮）")
    check(again.judged > 0, "NT4 stop() 端口释放：连过客户端的口至少有一轮判得了（\(again.judged) 轮）")
    check(again.restartFailures == 0,
          "NT4 stop() 端口释放：连过客户端的口，每停一次同一个口上立刻都能再起、新监听者都收连接（\(again.judged) 轮里 \(again.restartFailures) 轮没有）")
    #if !os(Windows)
    check(again.openAtReturn == 0,
          "NT4 stop() 端口释放：连过客户端的每一轮，stop() 返回那一刻监听描述符和服务器接入的连接都已经关掉（\(again.judged) 轮里 \(again.openAtReturn) 轮还开着，共 \(again.descriptorsLeftOpen) 个）")
    check(again.blockedByOwnSocket == 0 && again.bindFailed.isEmpty,
          "NT4 stop() 端口释放：连过客户端的每一轮，stop() 一返回同一个监听地址带地址复用当场能再绑上（\(again.judged) 轮里被本进程的套接字挡住 \(again.blockedByOwnSocket) 轮\(again.bindFailed.isEmpty ? "" : "，\(again.bindFailed.count) 轮别的错误 \(again.bindFailed)")）")
    #endif

    #if !os(Windows)
    nt4OwnedDescriptorProbeSelfChecks()
    nt4StopDrainTimeoutContractChecks()
    #endif
}

#if !os(Windows)
private func nt4OwnedDescriptorProbeSelfChecks() {
    // 1. 同端口 UDP 共存：TCP 监听已关（当场不带复用 TCP bind 成功），UDP 不应被算进 owned
    let server = NT4Server(port: 0)
    guard let port = nt4StartAndWait(server) else {
        server.stop()
        check(false, "#634 探针自检：回环 NT4 监听能起来")
        return
    }
    let udp = SocketCompat.udpSocket()
    var udpAddr = SocketCompat.loopbackAddress(port: port)
    let udpBound = udp >= 0 && SocketCompat.bindSocket(udp, &udpAddr) == 0
    check(udpBound, "#634 探针自检：同端口 UDP 套接字绑定成功（与 TCP 端口空间独立）")
    let owned = nt4OpenSocketDescriptors().compactMap { NT4OwnedDescriptor(Int32($0), listenerPort: port) }
    server.stop()
    let tcpRebind = nt4BindProbe(port: port, reuse: false)
    let stillOpenCount = owned.filter(\.isStillOpen).count
    if udp >= 0 { SocketCompat.closeSocket(udp) }
    check(tcpRebind == nil, "#634 探针自检：stop() 后监听 TCP 端口当场不带复用可绑（errno=\(String(describing: tcpRebind))）")
    check(stillOpenCount == 0,
          "#634 归属探针：同端口 UDP 不得混入监听/接入 TCP 描述符，stop() 后仍开着数应为 0（实得 \(stillOpenCount)）")

    // 2. fd 编号复用：旧监听实例已 close(2)，编号被同端口同角色新监听占用时，旧描述符不得报仍开着
    let fdA = SocketCompat.tcpSocket()
    var bindA = SocketCompat.loopbackAddress(port: 0)
    guard fdA >= 0, SocketCompat.bindSocket(fdA, &bindA) == 0, SocketCompat.listenSocket(fdA, backlog: 8) == 0 else {
        if fdA >= 0 { SocketCompat.closeSocket(fdA) }
        check(false, "#634 复用自检：临时监听 A 创建成功")
        return
    }
    let portA = SocketCompat.localAddress(fdA).map { SocketCompat.port(of: $0) } ?? 0
    let descA = portA > 0 ? NT4OwnedDescriptor(fdA, listenerPort: portA) : nil
    check(descA != nil && descA?.isStillOpen == true, "#634 正对照：存活监听 A 被归属探针识别且仍开着")
    SocketCompat.closeSocket(fdA)
    let afterCloseA = descA?.isStillOpen ?? false

    let fdB = SocketCompat.tcpSocket()
    var bindB = SocketCompat.loopbackAddress(port: portA)
    if fdB >= 0 { SocketCompat.setReuseAddress(fdB) }
    let bindBOK = fdB >= 0 && SocketCompat.bindSocket(fdB, &bindB) == 0 && SocketCompat.listenSocket(fdB, backlog: 8) == 0
    if fdB >= 0 {
        if bindBOK && fdB != fdA { _ = dup2(fdB, fdA) }
        if fdB != fdA { SocketCompat.closeSocket(fdB) }
    }
    let afterReuseB = descA?.isStillOpen ?? false
    SocketCompat.closeSocket(fdA)
    check(!afterCloseA, "#634 负对照：监听 A close(2) 后探针应立即报已关")
    check(bindBOK && !afterReuseB,
          "#634 负对照：fd 编号被同端口同角色新监听复用时，旧实例仍报未关（B 就绪=\(bindBOK)，旧探针报开着=\(afterReuseB)）")

    // 3. 本地地址过滤：只绑通配地址（0.0.0.0）的套接字不算绑在 127.0.0.1 的回环监听
    let fdW = SocketCompat.tcpSocket()
    var bindW = SocketCompat.anyAddress(port: 0)
    if fdW >= 0 { SocketCompat.setReuseAddress(fdW) }
    let boundW = fdW >= 0 && SocketCompat.bindSocket(fdW, &bindW) == 0
    let portW = fdW >= 0 ? (SocketCompat.localAddress(fdW).map { SocketCompat.port(of: $0) } ?? 0) : 0
    let wildcardAccepted = boundW && portW > 0 && NT4OwnedDescriptor(fdW, listenerPort: portW) != nil
    if fdW >= 0 { SocketCompat.closeSocket(fdW) }
    check(!wildcardAccepted, "#634 归属过滤：非 127.0.0.1 本地地址（0.0.0.0）的同端口套接字不混入回环监听")
}

/// 文档允许的排空超时例外（0.5s）与「真泄漏」分开：门控停住一个监听器 withSocket，stop() 等满上限先回时，
/// 描述符确实未 close、端口确实还占着（与 #634 当场可重绑相反）；放行门控后迟回线程完成 close(2)，
/// 在明确有界窗口内最终释放、isReleased 变真、端口可重绑且重起监听成功。
private func nt4StopDrainTimeoutContractChecks() {
    final class HandleBox: @unchecked Sendable {
        let lock = NSLock()
        var handle: CloseOnce?
    }
    let box = HandleBox()
    let registered = DispatchSemaphore(value: 0)
    let parked = DispatchSemaphore(value: 0)
    let gate = DispatchSemaphore(value: 0)
    let server = NT4Server(port: 0)
    server.listenerStartHookForTest = { stage, handle in
        guard stage == .registered else { return }
        box.lock.lock()
        let first = box.handle == nil
        if first { box.handle = handle }
        box.lock.unlock()
        if first { registered.signal() }
    }
    defer {
        server.listenerStartHookForTest = nil
        gate.signal()
        server.stop()
    }
    guard let port = nt4StartAndWait(server) else {
        check(false, "#634 排空契约自检：回环监听起来")
        return
    }
    let gotHook = registered.wait(timeout: .now() + 2) == .success
    box.lock.lock()
    let handle = box.handle
    box.lock.unlock()
    guard gotHook, let handle else {
        check(false, "#634 排空契约自检：拿到监听器 CloseOnce 句柄")
        return
    }

    Thread {
        _ = handle.withSocket { _ -> Bool in
            parked.signal()
            _ = gate.wait(timeout: .now() + .seconds(10))
            return true
        }
    }.start()
    let parkedOK = parked.wait(timeout: .now() + 2) == .success
    check(parkedOK, "#634 排空契约自检：监听器上一个受控调用已停住（inFlight=1）")
    guard parkedOK else { return }

    let owned = nt4OpenSocketDescriptors().compactMap { NT4OwnedDescriptor(Int32($0), listenerPort: port) }
    let stopBegan = Date()
    server.stop()
    let stopSeconds = Date().timeIntervalSince(stopBegan)

    check(stopSeconds >= 0.45 && stopSeconds < 3.0,
          "#634 排空契约：inFlight 未归零时 stop() 等满默认 0.5s 排空上限才返回（实测 \(String(format: "%.0f", stopSeconds * 1000)) ms）")
    check(!handle.isReleased, "#634 排空契约：超时返回时 handle.isReleased 如实为假")
    // 注意 Linux 上 retire 已对监听 fd 发过 shutdown(SHUT_RDWR)，未 close(2) 时 bind 可能已能成功；
    // 因此这里只钉「isReleased 为假且 fd 内核实例确实仍开着」，真正的端口重绑核对放在放行 close(2) 之后
    let openDuringDrainTimeout = owned.filter(\.isStillOpen).count
    check(openDuringDrainTimeout > 0 && !handle.isReleased,
          "#634 排空契约：超时返回后 close(2) 尚未执行、监听 fd 实例仍开着（开着 \(openDuringDrainTimeout) 个，isReleased=\(handle.isReleased)）")

    gate.signal()
    let releasedDeadline = Date().addingTimeInterval(5)
    var eventuallyReleased = false
    while Date() < releasedDeadline {
        if handle.isReleased && owned.allSatisfy({ !$0.isStillOpen }) {
            eventuallyReleased = true
            break
        }
        usleep(10_000)
    }
    check(eventuallyReleased && handle.isReleased,
          "#634 排空契约：放行后迟回线程完成 close(2)，5s 内句柄与监听实例全部释放（isReleased=\(handle.isReleased)）")
    check(nt4BindProbe(port: port, reuse: false) == nil,
          "#634 排空契约：最终释放后同一端口不带复用可当场重绑，无泄漏")
}
#endif

// MARK: 快速重启时旧监听不得改写新一轮状态（#369）

private final class NT4RestartLogGate: @unchecked Sendable {
    private let lock = NSLock()
    private var listeningCount = 0
    private var callbackTimedOut = false
    let listening: [DispatchSemaphore]
    let resume: [DispatchSemaphore]
    let listenFailed = DispatchSemaphore(value: 0)

    init(listenerCount: Int) {
        listening = (0..<listenerCount).map { _ in DispatchSemaphore(value: 0) }
        resume = (0..<listenerCount).map { _ in DispatchSemaphore(value: 0) }
    }

    func log(_ line: String) {
        if line.hasPrefix("NT4 server ") {
            lock.lock()
            let index = listeningCount
            listeningCount += 1
            lock.unlock()
            guard index < listening.count else { return }
            listening[index].signal()
            if resume[index].wait(timeout: .now() + .seconds(5)) == .timedOut {
                lock.lock(); callbackTimedOut = true; lock.unlock()
            }
        } else if line.contains("NT4 监听失败") || line.contains("NT4 listen failed") {
            listenFailed.signal()
        }
    }

    func releaseAll() { resume.forEach { $0.signal() } }
    var didTimeOut: Bool { lock.lock(); defer { lock.unlock() }; return callbackTimedOut }
}

private final class NT4RestartValueProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var name: String?
    private var value: NT4Server.NT4Value?
    let received = DispatchSemaphore(value: 0)

    func receive(_ name: String, value: NT4Server.NT4Value) {
        lock.lock(); self.name = name; self.value = value; lock.unlock()
        received.signal()
    }

    var snapshot: (name: String?, value: NT4Server.NT4Value?) {
        lock.lock(); defer { lock.unlock() }
        return (name, value)
    }
}

private func nt4UnusedLoopbackPort() -> UInt16? {
    let sock = SocketCompat.tcpSocket()
    guard sock >= 0 else { return nil }
    defer { SocketCompat.closeSocket(sock) }
    var address = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(sock, &address) == 0,
          SocketCompat.listenSocket(sock, backlog: 1) == 0,
          let local = SocketCompat.localAddress(sock) else { return nil }
    return SocketCompat.port(of: local)
}

private func nt4RestartWait(_ timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.002)
    }
    return condition()
}

private func nt4RestartCallbackScenario(port: UInt16, label: String) {
    let server = NT4Server(port: port)
    let gate = NT4RestartLogGate(listenerCount: 2)
    let valueProbe = NT4RestartValueProbe()
    var client: Int32 = -1
    #if !os(Windows)
    var ledger = NT4FixtureSocketLedger()
    #endif
    server.onLog = gate.log
    server.onValue = valueProbe.receive
    defer {
        gate.releaseAll()
        server.stop()
        if client >= 0 { SocketCompat.closeSocket(client) }
    }

    server.start(loopbackOnly: true)
    guard gate.listening[0].wait(timeout: .now() + .seconds(3)) == .success,
          let first = server.listeningEndpoint else {
        check(false, "NT4 #369 \(label)：第一轮监听成功并进入回调")
        return
    }
    #if !os(Windows)
    ledger.track(port: first.port)
    #endif

    server.stop()
    check(!server.isRunning && server.listeningEndpoint == nil,
          "NT4 #369 \(label)：停在首次成功回调里的旧监听已经关闭")
    server.start(loopbackOnly: true)
    guard gate.listening[1].wait(timeout: .now() + .seconds(3)) == .success,
          let second = server.listeningEndpoint else {
        check(false, "NT4 #369 \(label)：旧回调未返回时第二轮监听成功")
        return
    }
    #if !os(Windows)
    ledger.track(port: second.port)
    #endif
    check(server.isRunning && second.host == "127.0.0.1" && second.port != 0,
          "NT4 #369 \(label)：放行旧回调前第二轮运行状态与端点有效")
    if port != 0 {
        check(first.port == port && second.port == port,
              "NT4 #369 \(label)：stop() 返回后同一个固定端口立即重绑")
    }

    gate.resume[0].signal()
    guard gate.listenFailed.wait(timeout: .now() + .seconds(3)) == .success else {
        check(false, "NT4 #369 \(label)：旧监听执行完非阻塞设置的失败分支")
        return
    }
    let after = server.listeningEndpoint
    check(server.isRunning, "NT4 #369 \(label)：旧监听失败分支不清除新一轮 runningFlag")
    check(after?.host == second.host && after?.port == second.port,
          "NT4 #369 \(label)：旧监听失败分支不清除新一轮 listener")
    guard server.isRunning, after != nil else { return }
    gate.resume[1].signal()

    let topic = "/Dscomm/Issue369/Server"
    let robotTopic = "/Dscomm/Issue369/Robot"
    server.publish(name: topic, type: "raw")
    guard let upgraded = nt4TestUpgradedClient(server, label: "NT4 #369 \(label)：新一轮客户端") else { return }
    client = upgraded.sock
    let subscribe = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"\(topic)\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)
    nt4TestSendFrame(client, payload: subscribe)
    let announce = NT4Server.readTestFrame(client)
    check(announce?.opcode == 0x1,
          "NT4 #369 \(label)：新一轮实际接受连接并完成订阅 announce")
    let expected = Data([3, 6, 9])
    server.set(name: topic, .raw(expected), timestampMs: 123)
    let valueFrame = NT4Server.readTestFrame(client)
    let records = valueFrame.flatMap { try? MsgPack.unpackAll($0.payload) } as? [[Any]]
    check(valueFrame?.opcode == 0x2 && records?.first?.count == 4 && records?.first?[3] as? Data == expected,
          "NT4 #369 \(label)：新一轮向已订阅客户端发送正确 NT4 值")

    let publish = Data("[{\"method\":\"publish\",\"params\":{\"name\":\"\(robotTopic)\",\"pubuid\":369,\"type\":\"double\",\"properties\":{}}}]".utf8)
    nt4TestSendFrame(client, payload: publish)
    _ = NT4Server.readTestFrame(client)
    nt4SendMaskedBinary(client, MsgPack.pack([369, 123000, 1, 42.5] as [Any]))
    check(valueProbe.received.wait(timeout: .now() + .seconds(3)) == .success,
          "NT4 #369 \(label)：新一轮处理客户端发布的 NT4 二进制值")
    let received = valueProbe.snapshot
    var receivedDouble: Double?
    if case .double(let number)? = received.value { receivedDouble = number }
    check(received.name == robotTopic && receivedDouble == 42.5,
          "NT4 #369 \(label)：新一轮回调收到正确主题与值")

    server.stop()
    SocketCompat.closeSocket(client)
    client = -1
    check(!server.isRunning && server.listeningEndpoint == nil && server.connectionCount == 0,
          "NT4 #369 \(label)：带客户端停止后状态与连接表清空")
    check(nt4RestartWait(3, until: { server.writerThreadCountForTest == 0 }),
          "NT4 #369 \(label)：写线程最终全部退出")
    #if !os(Windows)
    let verdict = ledger.settle(limit: 3)
    check(verdict.isClean, "NT4 #369 \(label)：监听、连接及测试客户端描述符全部释放（\(verdict.problem ?? "无遗留")）")
    #endif
    check(!gate.didTimeOut, "NT4 #369 \(label)：所有受控日志回调均在 gate 内正常放行")
}

private func nt4NormalRestartRounds() {
    let server = NT4Server(port: 0)
    var client: Int32 = -1
    #if !os(Windows)
    var ledger = NT4FixtureSocketLedger()
    #endif
    defer {
        server.stop()
        if client >= 0 { SocketCompat.closeSocket(client) }
    }
    var completed = 0
    for round in 0..<8 {
        guard let port = nt4StartAndWait(server) else {
            check(false, "NT4 #369 正常退出：第 \(round + 1) 轮监听启动")
            break
        }
        #if !os(Windows)
        ledger.track(port: port)
        #endif
        if round % 2 == 1 {
            client = nt4TestUpgradedClient(server, label: "NT4 #369 正常退出：第 \(round + 1) 轮客户端")?.sock ?? -1
            if client < 0 { break }
        }
        server.stop()
        if client >= 0 { SocketCompat.closeSocket(client); client = -1 }
        check(!server.isRunning && server.listeningEndpoint == nil && server.connectionCount == 0,
              "NT4 #369 正常退出：第 \(round + 1) 轮\(round % 2 == 1 ? "带客户端" : "无客户端")停止")
        completed += 1
    }
    check(completed == 8, "NT4 #369 正常退出：同一实例连续 8 轮 stop/start 全部完成")
    check(nt4RestartWait(3, until: { server.writerThreadCountForTest == 0 }),
          "NT4 #369 正常退出：多轮停止之后写线程全部退出")
    #if !os(Windows)
    let verdict = ledger.settle(limit: 3)
    check(verdict.isClean, "NT4 #369 正常退出：多轮停止之后描述符全部释放（\(verdict.problem ?? "无遗留")）")
    #endif
}

func nt4ListenerRestartIsolationTests() {
    nt4RestartCallbackScenario(port: 0, label: "随机端口")
    if let fixed = nt4UnusedLoopbackPort() {
        nt4RestartCallbackScenario(port: fixed, label: "固定端口")
    } else {
        check(false, "NT4 #369 固定端口：夹具能取得独立回环端口")
    }
    nt4NormalRestartRounds()
}

// MARK: 各启动阶段停止与同端口立即重启（#410）

private final class NT4StartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var paused = false
    private var timedOut = false
    private let target: NT4ListenerStartStage
    let entered = DispatchSemaphore(value: 0)
    private let resume = DispatchSemaphore(value: 0)

    init(target: NT4ListenerStartStage) { self.target = target }

    func pauseFirst(_ stage: NT4ListenerStartStage, _ handle: CloseOnce) {
        lock.lock()
        guard !paused && stage == target else { lock.unlock(); return }
        paused = true
        lock.unlock()
        entered.signal()
        if resume.wait(timeout: .now() + .seconds(5)) == .timedOut {
            lock.lock(); timedOut = true; lock.unlock()
        }
    }

    func release() { resume.signal() }
    var didTimeOut: Bool { lock.lock(); defer { lock.unlock() }; return timedOut }
}

/// 第一代停在指定阶段，stop 后立刻在同一对象、同一端口起第二代；旧线程必须退出且不影响新监听。
@discardableResult
private func nt4StopAtStartStage(_ stage: NT4ListenerStartStage, server: NT4Server, port: UInt16,
                                 exerciseClient: Bool, label: String) -> Bool {
    let gate = NT4StartGate(target: stage)
    var client: Int32 = -1
    server.listenerStartHookForTest = gate.pauseFirst
    defer {
        gate.release()
        server.stop()
        _ = nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 })
        server.listenerStartHookForTest = nil
        if client >= 0 { SocketCompat.closeSocket(client) }
    }

    server.start(loopbackOnly: true)
    guard gate.entered.wait(timeout: .now() + .seconds(3)) == .success else {
        check(false, "NT4 #410 \(label)：第一代停在 \(stage) 同步点")
        return false
    }
    server.stop()
    check(!server.isRunning && server.listeningEndpoint == nil,
          "NT4 #410 \(label)：\(stage) 阶段停止后状态与公开端点清空")
    #if !os(Windows)
    let heldAtReturn = nt4SocketsHolding(port: port)
    check(heldAtReturn.isEmpty,
          "NT4 #410 \(label)：\(stage) 阶段 stop() 返回时监听资源已交还（仍占用 \(heldAtReturn)）")
    #endif

    server.start(loopbackOnly: true)
    guard let second = nt4StartAndWait(server) else {
        check(false, "NT4 #410 \(label)：\(stage) 阶段 stop() 后同端口立即重启成功")
        gate.release()
        return false
    }
    check(second == port && server.isRunning,
          "NT4 #410 \(label)：第二代使用同一固定端口并保持运行")
    gate.release()
    let oldExited = nt4RestartWait(3, until: { server.listenerThreadCountForTest == 1 })
    check(oldExited, "NT4 #410 \(label)：延迟放行的第一代退出，只剩第二代监听线程")
    check(server.listeningEndpoint?.port == port && server.isRunning,
          "NT4 #410 \(label)：旧线程恢复后不清除或替换第二代监听")
    guard oldExited else { return false }

    if exerciseClient {
        let topic = "/Dscomm/Issue410/Server"
        server.publish(name: topic, type: "raw")
        guard let upgraded = nt4TestUpgradedClient(server, label: "NT4 #410 \(label)：第二代客户端") else { return false }
        client = upgraded.sock
        let subscribe = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"\(topic)\"],\"subuid\":410,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)
        nt4TestSendFrame(client, payload: subscribe)
        let announce = NT4Server.readTestFrame(client)
        check(announce?.opcode == 0x1, "NT4 #410 \(label)：第二代接受客户端并返回订阅 announce")
        let expected = Data([4, 1, 0])
        server.set(name: topic, .raw(expected), timestampMs: 410)
        let value = NT4Server.readTestFrame(client)
        let records = value.flatMap { try? MsgPack.unpackAll($0.payload) } as? [[Any]]
        check(value?.opcode == 0x2 && records?.first?.count == 4 && records?.first?[3] as? Data == expected,
              "NT4 #410 \(label)：第二代向已订阅客户端发送正确 NT4 值")
    }

    server.stop()
    if client >= 0 { SocketCompat.closeSocket(client); client = -1 }
    let drained = nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 && server.writerThreadCountForTest == 0 })
    check(drained, "NT4 #410 \(label)：最终停止后监听与写线程全部退出")
    check(!gate.didTimeOut, "NT4 #410 \(label)：同步点正常放行，stop() 不等待被暂停的旧启动线程")
    return drained && !gate.didTimeOut
}

func nt4StopAfterAddressBeforeRegistrationTests() {
    guard let port = nt4UnusedLoopbackPort() else {
        check(false, "NT4 #410：夹具取得隔离回环端口")
        return
    }
    let server = NT4Server(port: port)
    #if !os(Windows)
    var ledger = NT4FixtureSocketLedger()
    ledger.track(port: port)
    #endif
    nt4StopAtStartStage(.addressRead, server: server, port: port, exerciseClient: true, label: "登记前")
    #if !os(Windows)
    let verdict = ledger.settle(limit: 3)
    check(verdict.isClean, "NT4 #410：两代监听及客户端描述符全部释放（\(verdict.problem ?? "无遗留")）")
    #endif
}

func nt4StartStopStageStressTests() {
    guard let port = nt4UnusedLoopbackPort() else {
        check(false, "NT4 #410 压力：夹具取得隔离回环端口")
        return
    }
    let stages: [NT4ListenerStartStage] = [.socketCreated, .bound, .listened, .addressRead, .registered]
    let rounds = 50
    let server = NT4Server(port: port)
    var completed = 0
    let began = Date()
    #if !os(Windows)
    var ledger = NT4FixtureSocketLedger()
    ledger.track(port: port)
    #endif
    defer { server.stop() }
    for round in 0..<rounds {
        let stage = stages[round % stages.count]
        guard nt4StopAtStartStage(stage, server: server, port: port,
                                  exerciseClient: false, label: "压力第 \(round + 1) 轮") else { break }
        completed += 1
    }
    check(completed == rounds, "NT4 #410 压力：五阶段交错完成 \(completed)/\(rounds) 轮")
    check(server.listenerThreadCountForTest == 0 && server.writerThreadCountForTest == 0 && !server.isRunning,
          "NT4 #410 压力：最终没有监听/写线程或运行状态残留")
    #if !os(Windows)
    let verdict = ledger.settle(limit: 3)
    check(verdict.isClean, "NT4 #410 压力：端口与描述符无泄漏（\(verdict.problem ?? "无遗留")）")
    #endif
    print("  #410 启动交错压力：\(completed)/\(rounds) 轮（\(completed * 2) 次 start、\(completed * 2) 次 stop），"
        + "耗时 \(String(format: "%.2f", Date().timeIntervalSince(began)))s，最终监听线程 \(server.listenerThreadCountForTest)，写线程 \(server.writerThreadCountForTest)")
}

func nt4StopInsideListenerCallbackTests() {
    let server = NT4Server(port: 0)
    let stopped = DispatchSemaphore(value: 0)
    server.onLog = { line in
        if line.hasPrefix("NT4 server ") {
            server.stop()
            stopped.signal()
        }
    }
    server.start(loopbackOnly: true)
    guard stopped.wait(timeout: .now() + .seconds(3)) == .success else {
        check(false, "NT4 #410：监听回调内 stop() 正常返回")
        server.stop()
        return
    }
    check(!server.isRunning && server.listeningEndpoint == nil,
          "NT4 #410：监听回调内 stop() 不重入死锁并清空状态")
    check(nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 }),
          "NT4 #410：回调内停止后监听线程退出")
    server.onLog = nil
    server.start(loopbackOnly: true)
    check(nt4StartAndWait(server) != nil, "NT4 #410：回调内停止后同一对象可再次启动")
    server.stop()
}

// MARK: 启动失败后的回收与同对象恢复

private final class NT4StartFailureProbe: @unchecked Sendable {
    let failed = DispatchSemaphore(value: 0)
    func log(_ line: String) {
        if line.contains("NT4") && (line.contains("失败") || line.contains("failed")) { failed.signal() }
    }
}

private func nt4RestartAfterFailure(_ server: NT4Server, port: UInt16?, label: String) {
    check(!server.isRunning && server.listeningEndpoint == nil && server.connectionCount == 0,
          "NT4 #410 \(label)：失败后运行状态、端点与连接表清空")
    let exited = nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 })
    check(exited, "NT4 #410 \(label)：失败路径的启动线程退出")
    if let port {
        #if !os(Windows)
        check(nt4SocketsHolding(port: port).isEmpty,
              "NT4 #410 \(label)：失败路径归还固定回环端口")
        #endif
    }
    guard exited else { return }
    server.listenerStartHookForTest = nil
    server.onLog = nil
    server.start(loopbackOnly: true)
    let restarted = nt4StartAndWait(server)
    check(restarted != nil && (port == nil || restarted == port),
          "NT4 #410 \(label)：失败后同一对象立即恢复监听")
    server.stop()
    check(nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 }),
          "NT4 #410 \(label)：恢复后的监听再次停止并退出")
}

func nt4StartFailureRecoveryTests() {
    #if !os(Windows)
    // 真 EMFILE：创建 listener socket 就失败，不进入 bind；恢复描述符额度后同一对象能启动。
    do {
        let server = NT4Server(port: 0)
        let probe = NT4StartFailureProbe()
        server.onLog = probe.log
        guard let restore = nt4SqueezeDescriptors() else {
            check(false, "NT4 #410 socket 创建失败：夹具耗尽本进程描述符")
            return
        }
        var restored = false
        defer { if !restored { restore() } }
        server.start(loopbackOnly: true)
        let reported = probe.failed.wait(timeout: .now() + .seconds(3)) == .success
        restore()
        restored = true
        check(reported, "NT4 #410 socket 创建失败：报告真实 EMFILE 路径")
        if reported { nt4RestartAfterFailure(server, port: nil, label: "socket 创建失败") } else { server.stop() }
    }
    #endif

    guard let port = nt4UnusedLoopbackPort() else {
        check(false, "NT4 #410 启动失败：夹具取得隔离回环端口")
        return
    }

    // 真地址冲突：bind 失败；外部 blocker 移除后，同一对象在同一端口恢复。
    do {
        let blocker = SocketCompat.tcpSocket()
        var address = SocketCompat.loopbackAddress(port: port)
        let occupied = blocker >= 0 && SocketCompat.bindSocket(blocker, &address) == 0
            && SocketCompat.listenSocket(blocker, backlog: 1) == 0
        check(occupied, "NT4 #410 bind 失败：回环 blocker 占住固定端口")
        guard occupied else {
            if blocker >= 0 { SocketCompat.closeSocket(blocker) }
            return
        }
        let server = NT4Server(port: port)
        let probe = NT4StartFailureProbe()
        server.onLog = probe.log
        server.start(loopbackOnly: true)
        let reported = probe.failed.wait(timeout: .now() + .seconds(3)) == .success
        SocketCompat.closeSocket(blocker)
        check(reported, "NT4 #410 bind 失败：报告真实地址冲突")
        if reported { nt4RestartAfterFailure(server, port: port, label: "bind 失败") } else { server.stop() }
    }

    // 在下一步系统调用之前关闭当前 CloseOnce，稳定走 listen、地址读取、非阻塞设置的失败分支。
    // 句柄已经真正 close，失败路径只收敛本次状态；随后同一对象在同一固定端口恢复。
    for stage in [NT4ListenerStartStage.bound, .listened, .registered] {
        let server = NT4Server(port: port)
        let probe = NT4StartFailureProbe()
        server.onLog = probe.log
        server.listenerStartHookForTest = { current, handle in
            if current == stage { handle.close() }
        }
        server.start(loopbackOnly: true)
        let reported = probe.failed.wait(timeout: .now() + .seconds(3)) == .success
        check(reported, "NT4 #410 \(stage) 后失败：进入对应清理分支")
        if reported {
            nt4RestartAfterFailure(server, port: port, label: "\(stage) 后失败")
        } else {
            server.stop()
        }
    }
}

// MARK: 启动失败回调内立即重启

private final class NT4AddressFailureCallbackState: @unchecked Sendable {
    private enum Phase { case firstFailure, secondOutcome, finished }
    private let lock = NSLock()
    private var phase = Phase.firstFailure
    private var secondListening = false
    private var secondLog = ""
    private var timedOut = false
    let secondOutcome = DispatchSemaphore(value: 0)
    let firstCallbackReturned = DispatchSemaphore(value: 0)

    func log(_ line: String, server: NT4Server) {
        let failed = line.contains("NT4") && (line.contains("失败") || line.contains("failed"))
        let listening = line.hasPrefix("NT4 server ")
        lock.lock()
        if phase == .firstFailure && failed {
            phase = .secondOutcome
            lock.unlock()
            server.failListenerAddressReadForTest = false
            server.start(loopbackOnly: true)
            if secondOutcome.wait(timeout: .now() + .seconds(5)) == .timedOut {
                lock.lock(); timedOut = true; lock.unlock()
            }
            firstCallbackReturned.signal()
            return
        }
        if phase == .secondOutcome && (failed || listening) {
            phase = .finished
            secondListening = listening
            secondLog = line
            lock.unlock()
            secondOutcome.signal()
            return
        }
        lock.unlock()
    }

    var snapshot: (secondListening: Bool, secondLog: String, timedOut: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (secondListening, secondLog, timedOut)
    }
}

func nt4RestartInsideAddressFailureCallbackTests() {
    guard let port = nt4UnusedLoopbackPort() else {
        check(false, "NT4 地址读取失败回调：夹具取得隔离回环端口")
        return
    }
    let server = NT4Server(port: port)
    let state = NT4AddressFailureCallbackState()
    server.failListenerAddressReadForTest = true
    server.onLog = { state.log($0, server: server) }
    defer {
        server.failListenerAddressReadForTest = false
        server.onLog = nil
        server.stop()
    }
    server.start(loopbackOnly: true)
    guard state.firstCallbackReturned.wait(timeout: .now() + .seconds(6)) == .success else {
        check(false, "NT4 地址读取失败回调：第一代回调内启动第二代并得到明确结果")
        return
    }
    let outcome = state.snapshot
    check(outcome.secondListening,
          "NT4 地址读取失败回调：旧 listener 归还后，回调内同端口立即重启成功（第二代日志 \(outcome.secondLog)）")
    check(!outcome.timedOut, "NT4 地址读取失败回调：两次回调没有相互等待或死锁")
    check(server.listeningEndpoint?.port == port && server.isRunning,
          "NT4 地址读取失败回调：第二代监听在第一代回调返回后保持有效")
    server.stop()
    check(nt4RestartWait(3, until: { server.listenerThreadCountForTest == 0 }),
          "NT4 地址读取失败回调：最终停止后监听线程全部退出")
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
    private let closeHoldTimeout: TimeInterval

    init(closeHoldTimeout: TimeInterval = 10) {
        self.closeHoldTimeout = closeHoldTimeout
    }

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
            _ = closeMayFinish.wait(timeout: .now() + .milliseconds(Int(closeHoldTimeout * 1_000)))
        }
    }
}

/// 让一次 withSocket 停在描述符上：线程进了 body 先报到，等放行才返回
private func nt4ParkCall(on handle: CloseOnce, entered: DispatchSemaphore, gate: DispatchSemaphore,
                         timeout: TimeInterval = 10) -> Thread {
    let thread = Thread {
        _ = handle.withSocket { _ in
            entered.signal()
            _ = gate.wait(timeout: .now() + .milliseconds(Int(timeout * 1_000)))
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
        // 本步注入远大于调度抖动的排空上限与信号量等待上限（CloseOnce 产品默认仍是 0.5 秒，第 4 步继续测默认上限本身），
        // 钉住的是「调用没回 / close 没执行完时等待方不回来」，不再赌 0.5 秒内一定调度得上
        let probe = NT4CloseOnceProbe(closeHoldTimeout: 60)
        let handle = CloseOnce(fd, interrupt: probe.interrupt, release: probe.release, drainTimeout: 30)
        let callers = 6
        let entered = DispatchSemaphore(value: 0)
        let gates = (0..<callers).map { _ in DispatchSemaphore(value: 0) }
        let parked = gates.map { nt4ParkCall(on: handle, entered: entered, gate: $0, timeout: 60) }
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
        // 先等 shutdown 确实发出（至少一个带等待的关闭已进门），再看停着的调用面前一个都不回来
        _ = nt4RestartWait(5) { probe.shutdowns == 1 }
        Thread.sleep(forTimeInterval: 0.05)
        check(outcomes.allSatisfy { !$0.isRaised } && probe.closes == 0 && probe.shutdowns == 1,
              "CloseOnce：调用还停着的时候，5 个带等待的关闭一个都不回来，shutdown 只做一次（\(probe.shutdowns) 次）")
        probe.holdClose()
        for gate in gates {
            gate.signal()
            Thread.sleep(forTimeInterval: 0.005)
        }
        check(probe.closeEntered.wait(timeout: .now() + .seconds(30)) == .success, "CloseOnce：最后一个返回的调用去执行 close")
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
