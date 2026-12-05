import Foundation
import DSCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private func nt4ListeningEndpoint(_ server: NT4Server) -> (host: String, port: UInt16)? {
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return endpoint }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return nil
}

private func nt4TestConnect(_ host: String, port: UInt16) -> Int32 {
    let sock = SocketCompat.tcpSocket()
    guard sock >= 0, var address = SocketCompat.address(host, port: port) else { return -1 }
    guard SocketCompat.connectSocket(sock, &address) == 0 else {
        SocketCompat.closeSocket(sock)
        return -1
    }
    SocketCompat.setReceiveTimeout(sock, seconds: 1)
    return sock
}

private func nt4TestSendFrame(_ sock: Int32, payload: Data) {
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

private func nt4TestSubscribeAndRead(_ server: NT4Server, host: String, port: UInt16) -> Data? {
    let sock = nt4TestConnect(host, port: port)
    guard sock >= 0 else { return nil }
    defer { SocketCompat.closeSocket(sock) }
    let handshake = "GET /nt HTTP/1.1\r\nHost: \(host):\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    _ = SocketCompat.sendData(sock, Data(handshake.utf8))
    var header = Data()
    var byte: UInt8 = 0
    while header.count < 4096 {
        guard SocketCompat.receive(sock, &byte, 1) == 1 else { return nil }
        header.append(byte)
        if header.suffix(4) == Data([0x0D, 0x0A, 0x0D, 0x0A]) { break }
    }
    guard String(decoding: header, as: UTF8.self).contains("101") else { return nil }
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
    check(!server.isRunning && server.listeningEndpoint == nil, "AUTO_SIM NT4: stopped service has no listening endpoint")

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
}
