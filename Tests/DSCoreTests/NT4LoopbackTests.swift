import Foundation
import DSCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

func nt4ListeningEndpoint(_ server: NT4Server) -> (host: String, port: UInt16)? {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return endpoint }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return nil
}

func nt4TestConnect(_ host: String, port: UInt16) -> Int32 {
    let sock = SocketCompat.tcpSocket()
    guard sock >= 0, var address = SocketCompat.address(host, port: port) else { return -1 }
    guard SocketCompat.connectSocket(sock, &address) == 0 else {
        SocketCompat.closeSocket(sock)
        return -1
    }
    SocketCompat.setReceiveTimeout(sock, seconds: 1)
    return sock
}

func nt4TestSendFrame(_ sock: Int32, payload: Data) {
    var frame = Data([0x81])
    let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
    if payload.count < 126 {
        frame.append(UInt8(0x80 | payload.count))
    } else {
        frame.append(0x80 | 126)
        frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
    }
    frame.append(contentsOf: mask)
    var masked = [UInt8](payload)
    for index in masked.indices { masked[index] ^= mask[index % 4] }
    frame.append(contentsOf: masked)
    _ = SocketCompat.sendData(sock, frame)
}

private func nt4TestHandshake(_ sock: Int32, host: String, port: UInt16) -> Bool {
    let handshake = "GET /nt HTTP/1.1\r\nHost: \(host):\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    let data = Data(handshake.utf8)
    guard SocketCompat.sendData(sock, data) == data.count else { return false }
    var header = Data()
    var byte: UInt8 = 0
    while header.count < 4096 {
        guard SocketCompat.receive(sock, &byte, 1) == 1 else { return false }
        header.append(byte)
        if header.suffix(4) == Data([0x0D, 0x0A, 0x0D, 0x0A]) {
            // 必须以状态行开头：握手完成前插入的任何 WebSocket 帧都算失败
            return String(decoding: header, as: UTF8.self).hasPrefix("HTTP/1.1 101")
        }
    }
    return false
}

private func nt4TestSubscribeAndRead(_ server: NT4Server, host: String, port: UInt16) -> Data? {
    let sock = nt4TestConnect(host, port: port)
    guard sock >= 0 else { return nil }
    defer { SocketCompat.closeSocket(sock) }
    guard nt4TestHandshake(sock, host: host, port: port) else { return nil }
    nt4TestSendFrame(sock, payload: Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8))
    Thread.sleep(forTimeInterval: 0.05)
    server.set(name: "/Dscomm/Control/ControlData", .raw(Data([1, 2, 3])))
    for _ in 0..<4 {
        guard let frame = NT4Server.readTestFrame(sock) else { return nil }
        if frame.opcode == 0x2 { return frame.payload }
    }
    return nil
}

private func nt4TestNonLoopbackHost() -> String? {
    #if os(Windows)
    let sock = SocketCompat.udpSocket()
    guard sock >= 0, var target = SocketCompat.address("192.0.2.1", port: 9) else { return nil }
    // UDP connect only selects a route; it sends no packet to this documentation-only address.
    guard SocketCompat.connectSocket(sock, &target) == 0, var local = SocketCompat.localAddress(sock) else {
        SocketCompat.closeSocket(sock)
        return nil
    }
    let host = SocketCompat.ipString(of: &local)
    SocketCompat.closeSocket(sock)
    return host == "0.0.0.0" || host.hasPrefix("127.") ? nil : host
    #else
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return nil }
    defer { freeifaddrs(head) }
    let virtualPrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "awdl", "llw", "nan", "tun", "tap"]
    var cursor = first
    while true {
        let entry = cursor.pointee
        if let address = entry.ifa_addr, Int(address.pointee.sa_family) == SocketCompat.afINET {
            let name = String(cString: entry.ifa_name)
            let flags = entry.ifa_flags
            let isUp = flags & UInt32(IFF_UP) != 0
            let isLoopback = flags & UInt32(IFF_LOOPBACK) != 0
            if isUp && !isLoopback && !virtualPrefixes.contains(where: { name.hasPrefix($0) }) {
                return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sockaddr -> String in
                    var value = sockaddr.pointee
                    return SocketCompat.ipString(of: &value)
                }
            }
        }
        guard let next = entry.ifa_next else { return nil }
        cursor = next
    }
    #endif
}

func nt4LoopbackIsolationTests() {
    let server = NT4Server(port: 0)
    var logs: [String] = []
    let logLock = NSLock()
    server.onLog = { line in logLock.lock(); logs.append(line); logLock.unlock() }
    server.start(loopbackOnly: true)
    guard let endpoint = nt4ListeningEndpoint(server) else {
        check(false, "AUTO_SIM NT4: loopback listener actually starts")
        server.stop()
        return
    }
    check(server.isRunning && endpoint.host == "127.0.0.1" && endpoint.port != 0,
          "AUTO_SIM NT4: getsockname reports a live loopback listener")
    server.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
    server.set(name: "/Dscomm/Control/ControlData", .raw(Data([1, 2, 3])))
    guard let loopbackFrame = nt4TestSubscribeAndRead(server, host: "127.0.0.1", port: endpoint.port) else {
        check(false, "AUTO_SIM NT4: loopback client receives published data")
        server.stop()
        return
    }
    let records = (try? MsgPack.unpackAll(loopbackFrame)) as? [[Any]]
    check(records?.first?.count == 4 && records?.first?[3] as? Data == Data([1, 2, 3]),
          "AUTO_SIM NT4: loopback client receives the expected raw value")
    if let nonLoopback = nt4TestNonLoopbackHost() {
        let outside = nt4TestConnect(nonLoopback, port: endpoint.port)
        check(outside < 0, "AUTO_SIM NT4: non-loopback \(nonLoopback):\(endpoint.port) refuses the connection")
        if outside >= 0 { SocketCompat.closeSocket(outside) }
    } else {
        check(false, "AUTO_SIM NT4: a local non-loopback IPv4 is available for the negative socket test")
    }
    server.stop()
    server.stop()
    check(!server.isRunning && server.listeningEndpoint == nil, "AUTO_SIM NT4: stopped service has no listening endpoint; repeated stop is safe")

    let blocker = SocketCompat.tcpSocket()
    var loopback = SocketCompat.loopbackAddress(port: 0)
    check(SocketCompat.bindSocket(blocker, &loopback) == 0 && SocketCompat.listenSocket(blocker, backlog: 1) == 0,
          "NT4 bind failure fixture occupies loopback")
    let blockerAddress = SocketCompat.localAddress(blocker)
    let blockerPort = blockerAddress.map { SocketCompat.port(of: $0) } ?? 0
    let rejected = NT4Server(port: blockerPort)
    var failureLogs: [String] = []
    let failureLogLock = NSLock()
    rejected.onLog = { line in failureLogLock.lock(); failureLogs.append(line); failureLogLock.unlock() }
    rejected.start(loopbackOnly: true)
    let failureDeadline = Date().addingTimeInterval(3)
    while Date() < failureDeadline {
        failureLogLock.lock()
        let hasLog = !failureLogs.isEmpty
        failureLogLock.unlock()
        if hasLog { break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    check(!rejected.isRunning && rejected.listeningEndpoint == nil,
          "NT4 loopback bind failure leaves the service stopped with no wildcard listener")
    check(failureLogs.contains { $0.contains("NT4") && ($0.contains("回环") || $0.contains("loopback")) && $0.contains("errno") },
          "NT4 loopback bind failure is reported explicitly")
    let failedOutside = nt4TestNonLoopbackHost().map { nt4TestConnect($0, port: blockerPort) } ?? -1
    check(failedOutside < 0, "NT4 bind failure has no non-loopback listener (blocker=\(blockerPort))")
    if failedOutside >= 0 { SocketCompat.closeSocket(failedOutside) }
    SocketCompat.closeSocket(blocker)
    rejected.stop()
    rejected.stop()

    let manual = NT4Server(port: 0)
    manual.start()
    if let manualEndpoint = nt4ListeningEndpoint(manual) {
        check(manualEndpoint.host == "0.0.0.0", "ordinary NT4 retains its wildcard LAN listener")
        let local = nt4TestConnect("127.0.0.1", port: manualEndpoint.port)
        check(local >= 0, "ordinary NT4 still accepts the local client")
        if local >= 0 { SocketCompat.closeSocket(local) }
        if let nonLoopback = nt4TestNonLoopbackHost() {
            let lan = nt4TestConnect(nonLoopback, port: manualEndpoint.port)
            check(lan >= 0, "ordinary NT4 still accepts a client through the Mac's LAN address")
            if lan >= 0 { SocketCompat.closeSocket(lan) }
        }
    } else {
        check(false, "ordinary NT4 listener actually starts")
    }
    manual.stop()
    manual.stop()

    for iteration in 0..<20 {
        let racing = NT4Server(port: 0)
        racing.start(loopbackOnly: true)
        guard let endpoint = nt4ListeningEndpoint(racing) else {
            check(false, "repeated stop fixture \(iteration) actually starts")
            return
        }
        let client = nt4TestConnect("127.0.0.1", port: endpoint.port)
        check(client >= 0, "repeated stop fixture \(iteration) accepts a real client")
        racing.stop()
        racing.stop()
        if client >= 0 { SocketCompat.closeSocket(client) }
    }
}

/// 连上真实服务器、完成 HTTP Upgrade，再返回套接字；返回 -1 表示夹具失败
func nt4TestUpgradedClient(_ server: NT4Server, label: String) -> (sock: Int32, port: UInt16)? {
    guard let endpoint = nt4ListeningEndpoint(server) else {
        check(false, "\(label): listener actually starts")
        return nil
    }
    let sock = nt4TestConnect("127.0.0.1", port: endpoint.port)
    guard sock >= 0 else {
        check(false, "\(label): accepts a client")
        return nil
    }
    SocketCompat.setReceiveTimeout(sock, seconds: 4)
    guard nt4TestHandshake(sock, host: "127.0.0.1", port: endpoint.port) else {
        check(false, "\(label): completes the HTTP upgrade")
        SocketCompat.closeSocket(sock)
        return nil
    }
    return (sock, endpoint.port)
}

/// 等服务器主动断开，返回 recv 结果（0 = 对端关闭）与耗时；调用方负责关闭套接字
private func nt4TestAwaitServerClose(_ sock: Int32) -> (received: Int, elapsed: TimeInterval) {
    var byte: UInt8 = 0
    let started = Date()
    let received = SocketCompat.receive(sock, &byte, 1)
    return (received, Date().timeIntervalSince(started))
}

private func nt4TestAwaitNoClients(_ server: NT4Server) -> Bool {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline && server.connectionCount > 0 { Thread.sleep(forTimeInterval: 0.02) }
    return server.connectionCount == 0
}

func nt4LifecycleHardeningTests() {
    for (declaredLength, label) in [(UInt64(NT4Server.maximumFramePayloadBytes) + 1, "above the 1MiB cap"),
                                    (UInt64(1) << 63, "beyond Int.max")] {
        let oversizedServer = NT4Server(port: 0)
        oversizedServer.start(loopbackOnly: true)
        if let client = nt4TestUpgradedClient(oversizedServer, label: "NT4 \(label) fixture") {
            // 0x82 = FIN+binary，0x7F = 64 位长度；只发帧头，不带掩码也不带载荷
            var extendedLength = declaredLength.bigEndian
            var oversizedFrame = Data([0x82, 0x7F])
            withUnsafeBytes(of: &extendedLength) { oversizedFrame.append(contentsOf: $0) }
            _ = SocketCompat.sendData(client.sock, oversizedFrame)
            let closed = nt4TestAwaitServerClose(client.sock)
            check(closed.received == 0 && closed.elapsed < 0.9,
                  "64-bit frame length \(label) is rejected from its header alone (got \(closed.received) after \(closed.elapsed)s)")
            SocketCompat.closeSocket(client.sock)
        }
        oversizedServer.stop()
    }

    let timeoutServer = NT4Server(port: 0)
    timeoutServer.start(loopbackOnly: true)
    guard let timeoutEndpoint = nt4ListeningEndpoint(timeoutServer) else {
        check(false, "NT4 handshake timeout fixture actually starts")
        return
    }
    let silentClient = nt4TestConnect("127.0.0.1", port: timeoutEndpoint.port)
    check(silentClient >= 0, "NT4 handshake timeout fixture accepts a silent client")
    if silentClient >= 0 {
        SocketCompat.setReceiveTimeout(silentClient, seconds: 4)
        let closed = nt4TestAwaitServerClose(silentClient)
        check(closed.received == 0 && closed.elapsed >= 0.5 && closed.elapsed < 3.5,
              "silent HTTP upgrade is closed within the bounded handshake window (got \(closed.received) after \(closed.elapsed)s)")
        SocketCompat.closeSocket(silentClient)
        check(nt4TestAwaitNoClients(timeoutServer), "NT4 client closed during its handshake leaves the client table")
    }
    timeoutServer.stop()

    let partialServer = NT4Server(port: 0)
    partialServer.start(loopbackOnly: true)
    if let client = nt4TestUpgradedClient(partialServer, label: "NT4 partial-frame timeout fixture") {
        _ = SocketCompat.sendData(client.sock, Data([0x82, 0x7E, 0x00, 0x10]))
        let closed = nt4TestAwaitServerClose(client.sock)
        check(closed.received == 0 && closed.elapsed >= 0.5 && closed.elapsed < 3.5,
              "partial WebSocket frame is closed after its read timeout (got \(closed.received) after \(closed.elapsed)s)")
        SocketCompat.closeSocket(client.sock)
        check(nt4TestAwaitNoClients(partialServer), "NT4 client stuck mid-frame leaves the client table")
    }
    partialServer.stop()

    let idleServer = NT4Server(port: 0)
    idleServer.start(loopbackOnly: true)
    if let client = nt4TestUpgradedClient(idleServer, label: "NT4 idle client fixture") {
        Thread.sleep(forTimeInterval: 1.6)
        check(idleServer.connectionCount == 1, "idle NT4 client survives repeated receive timeouts")
        SocketCompat.closeSocket(client.sock)
        check(nt4TestAwaitNoClients(idleServer),
              "NT4 client that closes after an idle timeout is reaped instead of spinning on EOF")
    }
    idleServer.stop()

    let publishServer = NT4Server(port: 0)
    publishServer.start(loopbackOnly: true)
    guard let publishEndpoint = nt4ListeningEndpoint(publishServer) else {
        check(false, "NT4 mid-handshake publish fixture actually starts")
        return
    }
    let pendingClient = nt4TestConnect("127.0.0.1", port: publishEndpoint.port)
    check(pendingClient >= 0, "NT4 mid-handshake publish fixture accepts a client")
    if pendingClient >= 0 {
        let registered = {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && publishServer.connectionCount == 0 { Thread.sleep(forTimeInterval: 0.02) }
            return publishServer.connectionCount == 1
        }()
        check(registered, "NT4 mid-handshake publish fixture is registered before its upgrade")
        publishServer.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
        SocketCompat.setReceiveTimeout(pendingClient, seconds: 4)
        let upgraded = nt4TestHandshake(pendingClient, host: "127.0.0.1", port: publishEndpoint.port)
        check(upgraded, "DS-side publish during a handshake leaves the HTTP upgrade intact")
        if upgraded {
            nt4TestSendFrame(pendingClient, payload: Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8))
            var announced = false
            for _ in 0..<4 {
                guard let frame = NT4Server.readTestFrame(pendingClient), frame.opcode == 0x1 else { break }
                // JSONSerialization 默认把 / 转义成 \/，比较前先还原
                if let text = String(data: frame.payload, encoding: .utf8)?
                    .replacingOccurrences(of: "\\/", with: "/"),
                   text.contains("\"announce\"") && text.contains("/Dscomm/Control/ControlData") {
                    announced = true
                    break
                }
            }
            check(announced, "a client that upgrades after the publish still receives the announcement once it subscribes")
        }
        SocketCompat.closeSocket(pendingClient)
    }
    publishServer.stop()

    let restarted = NT4Server(port: 0)
    for iteration in 0..<5 {
        restarted.start(loopbackOnly: true)
        guard let endpoint = nt4ListeningEndpoint(restarted) else {
            check(false, "restarted NT4 listener \(iteration) actually starts")
            return
        }
        let client = nt4TestConnect("127.0.0.1", port: endpoint.port)
        check(client >= 0, "restarted NT4 listener \(iteration) accepts a client")
        restarted.stop()
        restarted.stop()
        if client >= 0 { SocketCompat.closeSocket(client) }
    }
}

#if !os(Windows)
// glibc 把 RLIMIT_NOFILE 导入成枚举、把参数类型导入成 Int32，两边要显式转一次；Darwin 直接用常量
private func nt4DescriptorLimit(_ limit: inout rlimit) -> Bool {
    #if canImport(Glibc)
    return getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0
    #else
    return getrlimit(RLIMIT_NOFILE, &limit) == 0
    #endif
}

private func nt4SetDescriptorLimit(_ limit: inout rlimit) -> Bool {
    #if canImport(Glibc)
    return setrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limit) == 0
    #else
    return setrlimit(RLIMIT_NOFILE, &limit) == 0
    #endif
}

/// 本进程当前打开的套接字描述符集合。只认 SO_TYPE 可读的描述符：进程里别的子系统会短暂打开
/// 非套接字描述符（诊断时见到过），数「全部描述符」会偶发对不上。
func nt4OpenSocketDescriptors() -> Set<Int> {
    var limit = rlimit()
    _ = nt4DescriptorLimit(&limit)
    let cap = max(Int(min(limit.rlim_cur, rlim_t(8192))), 256)
    var sockets = Set<Int>()
    for fd in 0..<cap {
        var type: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        if fcntl(Int32(fd), F_GETFD) >= 0 && getsockopt(Int32(fd), SOL_SOCKET, SO_TYPE, &type, &length) == 0 {
            sockets.insert(fd)
        }
    }
    return sockets
}

private func nt4ServerSocketDescriptors(listenerPorts: Set<UInt16>) -> Set<Int> {
    var descriptors = Set<Int>()
    for fd in nt4OpenSocketDescriptors() {
        guard let address = SocketCompat.localAddress(Int32(fd)),
              listenerPorts.contains(SocketCompat.port(of: address)) else { continue }
        descriptors.insert(fd)
    }
    return descriptors
}

private func nt4SocketDescription(_ fd: Int, listenerPorts: Set<UInt16>) -> String {
    let localAddress = SocketCompat.localAddress(Int32(fd))
    let peerAddress = SocketCompat.peerAddress(Int32(fd))
    let local = localAddress.map { address -> String in
        var address = address
        return "\(SocketCompat.ipString(of: &address)):\(SocketCompat.port(of: address))"
    } ?? "none"
    let peer = peerAddress.map { address -> String in
        var address = address
        return "\(SocketCompat.ipString(of: &address)):\(SocketCompat.port(of: address))"
    } ?? "none"
    var kind = "unrelated"
    if let address = localAddress, listenerPorts.contains(SocketCompat.port(of: address)) {
        kind = peerAddress == nil ? "stress-listener" : "stress-accepted"
    } else if let address = peerAddress, listenerPorts.contains(SocketCompat.port(of: address)) {
        kind = "stress-test-client"
    }
    return "fd \(fd) \(kind) local=\(local) peer=\(peer)"
}

/// 本进程当前打开的描述符集合（fd 从小号分配，扫到软上限或 8192 为止）
private func nt4OpenDescriptorSet() -> Set<Int> {
    var limit = rlimit()
    let known = nt4DescriptorLimit(&limit)
    let cap = known ? max(Int(min(limit.rlim_cur, rlim_t(8192))), 256) : 1024
    var descriptors = Set<Int>()
    for fd in 0..<cap where fcntl(Int32(fd), F_GETFD) >= 0 { descriptors.insert(fd) }
    return descriptors
}


/// 当前打开着的描述符里最大的编号；一个也没有时返回 nil
private func nt4HighestOpenDescriptor() -> Int? {
    var limit = rlimit()
    let known = nt4DescriptorLimit(&limit)
    let cap = known ? max(Int(min(limit.rlim_cur, rlim_t(8192))), 256) : 1024
    return (0..<cap).reversed().first { fcntl(Int32($0), F_GETFD) >= 0 }
}

/// 等到条件成立；超时返回 false。
private func nt4Wait(_ timeout: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// 把描述符软上限压到「最大的已用编号 + 1」（若已经相等则保持），再用轻量 `/dev/null` 占住低位空号直到 EMFILE。
/// 上限限的是新分配出去的编号，不是个数：进程继承了不连续的低位描述符时（比如开着 0、1、2、7），只按已用个数压，
/// 中间的空号还分得出去，accept 照常成功（#188）。恢复只关闭这里登记的填充 fd，再恢复本函数改过的上限，且可重复调用。
/// 这个环境不允许降上限，或者占号时出了别的错时返回 nil；setrlimit 后的所有早退都由 defer 清理。
private func nt4SqueezeDescriptors() -> (() -> Void)? {
    var limit = rlimit()
    guard nt4DescriptorLimit(&limit), let highest = nt4HighestOpenDescriptor() else { return nil }
    let original = limit
    var fillers: [Int32] = []
    var limitChanged = false
    var restored = false
    let restore = {
        if restored { return }
        restored = true
        for fd in fillers.reversed() { close(fd) }
        fillers.removeAll()
        if limitChanged {
            var originalLimit = original
            _ = nt4SetDescriptorLimit(&originalLimit)
        }
    }
    var handedOff = false
    defer { if !handedOff { restore() } }
    if limit.rlim_cur > rlim_t(highest + 1) {
        limit.rlim_cur = rlim_t(highest + 1)
        guard nt4SetDescriptorLimit(&limit) else { return nil }
        limitChanged = true
    }
    // 0 到 highest 之间最多也就空着 highest + 1 个号，再多一次拿不到的：那一次必须是因为 EMFILE。
    for _ in 0...highest + 1 {
        let fd = open("/dev/null", O_RDONLY)
        if fd >= 0 {
            fillers.append(fd)
            continue
        }
        guard errno == EMFILE else { return nil }
        handedOff = true
        return restore
    }
    return nil
}

private let nt4DescriptorFixtureEnvironment = "MATCHSTICKS_DRIVER_STAION_NT4_DESCRIPTOR_FIXTURE"

private func nt4DescriptorLimitFixture(_ scenario: String) {
    let requested: (limit: Int, inherited: Int)?
    switch scenario {
    case "boundary-256": requested = (256, 255)
    case "high-512": requested = (1024, 511)
    default: requested = nil
    }
    guard let requested else {
        check(false, "NT4 descriptor fixture has a known scenario")
        return
    }
    var original = rlimit()
    guard nt4DescriptorLimit(&original) else {
        check(false, "NT4 descriptor fixture reads its original limit")
        return
    }
    defer {
        var restored = original
        _ = nt4SetDescriptorLimit(&restored)
    }
    var lowered = original
    lowered.rlim_cur = rlim_t(requested.limit)
    guard nt4SetDescriptorLimit(&lowered) else {
        check(false, "NT4 descriptor fixture sets its isolated soft limit")
        return
    }
    let source = open("/dev/null", O_RDONLY)
    guard source >= 0 else {
        check(false, "NT4 descriptor fixture opens /dev/null")
        return
    }
    if source == Int32(requested.inherited) {
        // 已经落在目标号上，保留这一份即可。
    } else {
        guard dup2(source, Int32(requested.inherited)) == Int32(requested.inherited) else {
            close(source)
            check(false, "NT4 descriptor fixture installs its inherited descriptor")
            return
        }
        close(source)
    }
    let inherited = Int32(requested.inherited)
    check(fcntl(inherited, F_GETFD) >= 0,
          "NT4 descriptor fixture occupies rlim_cur - 1 at fd \(requested.inherited)")
    let socketsBefore = nt4OpenSocketDescriptors()
    let descriptorsBefore = nt4OpenDescriptorSet()
    guard let restore = nt4SqueezeDescriptors() else {
        check(false, "NT4 descriptor fixture squeezes with fd \(requested.inherited) already occupied")
        return
    }
    var restored = false
    defer { if !restored { restore() } }
    let probe = open("/dev/null", O_RDONLY)
    let probeErrno = probe < 0 ? errno : 0
    if probe >= 0 { close(probe) }
    check(probe < 0 && probeErrno == EMFILE,
          "NT4 descriptor fixture fills every free descriptor below its limit")
    check(fcntl(inherited, F_GETFD) >= 0, "NT4 descriptor squeeze preserves the inherited descriptor")
    let fillerSockets = nt4OpenSocketDescriptors().subtracting(socketsBefore)
    check(fillerSockets.isEmpty,
          "NT4 descriptor squeeze uses lightweight non-socket fillers (socket filler count \(fillerSockets.count))")
    restore()
    restored = true
    let after = open("/dev/null", O_RDONLY)
    check(after >= 0, "NT4 descriptor fixture can allocate again after restore")
    if after >= 0 { close(after) }
    restore()
    let descriptorsAfter = nt4OpenDescriptorSet()
    check(descriptorsAfter == descriptorsBefore,
          "NT4 descriptor squeeze restores exactly its isolated fixture descriptors (before \(descriptorsBefore.sorted()), after \(descriptorsAfter.sorted()))")
}

private func nt4RunDescriptorLimitFixtures() {
    var limit = rlimit()
    guard nt4DescriptorLimit(&limit) else {
        check(false, "NT4 descriptor fixtures read the hard descriptor limit")
        return
    }
    let scenarios = [("boundary-256", 256), ("high-512", 1024)].filter { rlim_t($0.1) <= limit.rlim_max }
    for (scenario, _) in scenarios {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        var environment = ProcessInfo.processInfo.environment
        environment["MATCHSTICKS_DRIVER_STAION_TEST_ONLY"] = "nt4DescriptorOwnership"
        environment[nt4DescriptorFixtureEnvironment] = scenario
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            check(false, "NT4 descriptor fixture \(scenario) launches: \(error)")
            continue
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        check(process.terminationStatus == 0, "NT4 descriptor fixture \(scenario) passes\n\(text)")
    }
}
#endif

func nt4DescriptorOwnershipTests() {
    #if !os(Windows)
    if let scenario = ProcessInfo.processInfo.environment[nt4DescriptorFixtureEnvironment] {
        nt4DescriptorLimitFixture(scenario)
        return
    }
    nt4RunDescriptorLimitFixtures()
    #endif
    // 让 accept 因描述符耗尽而失败：监听要活下来、记一条日志，描述符恢复后照常服务
    #if !os(Windows)
    let starvedServer = NT4Server(port: 0)
    var starvedLogs: [String] = []
    let starvedLogLock = NSLock()
    starvedServer.onLog = { line in starvedLogLock.lock(); starvedLogs.append(line); starvedLogLock.unlock() }
    starvedServer.start(loopbackOnly: true)
    guard let starvedEndpoint = nt4ListeningEndpoint(starvedServer),
          var starvedTarget = SocketCompat.address("127.0.0.1", port: starvedEndpoint.port) else {
        check(false, "NT4 accept-failure fixture actually starts")
        return
    }
    let starvedClient = SocketCompat.tcpSocket()
    check(starvedClient >= 0, "NT4 accept-failure fixture creates its client socket")
    func starvedLogLines() -> [String] {
        starvedLogLock.lock(); defer { starvedLogLock.unlock() }
        return starvedLogs
    }
    if let restore = nt4SqueezeDescriptors() {
        var restored = false
        defer { if !restored { restore() } }
        // 挤压之后确实一个描述符也拿不到了，后面才谈得上让 accept 报 EMFILE。
        // 上限限的是新分配出去的编号，不是个数：进程继承了不连续的低位描述符时（比如开着 0、1、2、7），
        // 只按已用个数压上限，中间的空号还分得出去，accept 就不会失败（#188）
        let probe = SocketCompat.tcpSocket()
        let probeErrno = probe < 0 ? errno : 0
        if probe >= 0 { SocketCompat.closeSocket(probe) }
        check(probe < 0 && probeErrno == EMFILE,
              "NT4 accept-failure fixture leaves no descriptor free (a fresh socket returned \(probe), errno \(probeErrno))")
        check(SocketCompat.connectSocket(starvedClient, &starvedTarget) == 0,
              "NT4 accept-failure fixture reaches the listener while no descriptor is free")
        // 监听线程记这条日志与这里的读取是并发的：读也上锁，并且有界地等它出现，不靠固定的睡眠
        let failureReported = nt4Wait(3) {
            starvedLogLines().contains { $0.contains("NT4") && $0.contains("errno") }
        }
        check(failureReported, "NT4 listener reports the accept failure instead of tearing itself down (logs: \(starvedLogLines()))")
        check(starvedServer.isRunning && starvedServer.listeningEndpoint != nil,
              "NT4 listener keeps running while accept fails for lack of descriptors")
        restore()
        restored = true
        check(fcntl(starvedClient, F_GETFD) >= 0,
              "NT4 accept-failure fixture preserves its pre-existing client descriptor across restore")
        // macOS 在描述符耗尽时会丢弃排队中的那条连接，所以用一条新连接验证恢复
        SocketCompat.closeSocket(starvedClient)
        if let client = nt4TestUpgradedClient(starvedServer, label: "NT4 recovered listener fixture") {
            SocketCompat.closeSocket(client.sock)
        }
    } else {
        check(false, "NT4 accept-failure fixture can prepare the descriptor limit")
        SocketCompat.closeSocket(starvedClient)
    }
    starvedServer.stop()

    #endif
    let blockedServer = NT4Server(port: 0)
    #if !os(Windows)
    // CloseOnce 在 stop 的 0.5s 排空上限后由最后一个进行中的调用 close；只跟踪本夹具端口，并用有界等待区分延迟关闭与真泄漏。
    var blockedListenerPorts = Set<UInt16>()
    #endif
    blockedServer.start(loopbackOnly: true)
    if let client = nt4TestUpgradedClient(blockedServer, label: "NT4 in-flight stop fixture") {
        Thread.sleep(forTimeInterval: 0.3)      // 服务器读线程此刻阻塞在 recv 上
        let started = Date()
        blockedServer.stop()
        let elapsed = Date().timeIntervalSince(started)
        check(elapsed < 0.8, "NT4 stop() returns promptly while a read is in flight (took \(elapsed)s)")
        #if !os(Windows)
        blockedListenerPorts.insert(client.port)
        let immediateLeftover = nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts)
        let immediate = immediateLeftover.sorted().map { nt4SocketDescription($0, listenerPorts: blockedListenerPorts) }
        let drained = nt4Wait(3) { nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts).isEmpty }
        let remaining = nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts).sorted()
            .map { nt4SocketDescription($0, listenerPorts: blockedListenerPorts) }
        check(drained,
              "NT4 stop() releases its listener and client sockets after the bounded asynchronous drain (immediate \(immediate); remaining \(remaining))")
        #endif
        SocketCompat.closeSocket(client.sock)
    }
    blockedServer.stop()
    #if !os(Windows)
    let stoppedImmediate = nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts).sorted()
        .map { nt4SocketDescription($0, listenerPorts: blockedListenerPorts) }
    let stoppedDrained = nt4Wait(3) { nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts).isEmpty }
    let stoppedRemaining = nt4ServerSocketDescriptors(listenerPorts: blockedListenerPorts).sorted()
        .map { nt4SocketDescription($0, listenerPorts: blockedListenerPorts) }
    check(stoppedDrained,
          "NT4 stop() leaves no socket behind after the bounded asynchronous drain (immediate \(stoppedImmediate); remaining \(stoppedRemaining))")
    #endif

    // 发布与关闭并发：发送只经句柄，关闭之后的写入不会落到被复用的描述符上，也不漏描述符
    let stressServer = NT4Server(port: 0)
    stressServer.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
    let stressSubscribed = Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8)
    var stressFailures = 0
    var stressListenerPorts = Set<UInt16>()
    for _ in 0..<30 {
        stressServer.start(loopbackOnly: true)
        guard let endpoint = nt4ListeningEndpoint(stressServer) else { stressFailures += 1; break }
        stressListenerPorts.insert(endpoint.port)
        guard let client = nt4TestUpgradedClient(stressServer, label: "NT4 stop-race fixture") else { stressFailures += 1; break }
        nt4TestSendFrame(client.sock, payload: stressSubscribed)
        Thread.sleep(forTimeInterval: 0.02)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<3000 {
                stressServer.set(name: "/Dscomm/Control/ControlData", .raw(Data(repeating: 0x5A, count: 512)))
                stressServer.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
            }
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.02)
        stressServer.stop()
        group.wait()
        SocketCompat.closeSocket(client.sock)
    }
    check(stressFailures == 0, "NT4 stop-race fixture completed every round (\(stressFailures) failed)")
    check(!stressServer.isRunning && stressServer.connectionCount == 0,
          "NT4 server is fully stopped after publishes raced with stop")
    #if !os(Windows)
    let immediateLeftover = nt4ServerSocketDescriptors(listenerPorts: stressListenerPorts)
    let immediate = immediateLeftover.sorted().map { nt4SocketDescription($0, listenerPorts: stressListenerPorts) }
    let drained = nt4Wait(3) { nt4ServerSocketDescriptors(listenerPorts: stressListenerPorts).isEmpty }
    let remaining = nt4ServerSocketDescriptors(listenerPorts: stressListenerPorts).sorted()
        .map { nt4SocketDescription($0, listenerPorts: stressListenerPorts) }
    check(drained,
          "NT4 publishes racing with stop leave no socket behind after the bounded asynchronous drain (immediate \(immediate); remaining \(remaining))")
    #endif
    stressServer.start(loopbackOnly: true)
    if let endpoint = nt4ListeningEndpoint(stressServer) {
        let client = nt4TestConnect("127.0.0.1", port: endpoint.port)
        let upgraded = client >= 0 ? nt4TestHandshake(client, host: "127.0.0.1", port: endpoint.port) : false
        check(upgraded, "NT4 server still serves a client after the stop race")
        if client >= 0 { SocketCompat.closeSocket(client) }
    } else {
        check(false, "NT4 server restarts after the stop race")
    }
    stressServer.stop()
}
