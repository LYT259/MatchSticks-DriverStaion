import Foundation
import DSCore

// MARK: 联机练习房间局域网发现（ADR-0020）
//
// 报文编解码与畸形包是纯函数断言；应答端与查询端在 127.0.0.1 的临时端口上经真实 UDP 往返。
// 主线：只回答「码对得上的那个房间在哪」，不知道房间码的设备探不出任何东西；
// 报文里没有重连凭证；畸形包整包丢弃、不回应；应答有速率上限。

// MARK: - 夹具

/// 不经编码器，直接拼一条报文（校验和正确），用来构造字段不合法的输入。
private func discoveryRaw(kind: UInt8, payload: [UInt8], version: UInt8 = MatchRoomDiscovery.version,
                          declared: Int? = nil) -> Data {
    let length = declared ?? payload.count
    var data = Data([0x4D, 0x53, 0x52, 0x44, version, kind, UInt8(length >> 8), UInt8(length & 0xFF)])
    data.append(contentsOf: payload)
    var checksum = CRC32C.checksum(data)
    var trailer: [UInt8] = []
    for _ in 0..<4 {
        trailer.insert(UInt8(checksum & 0xFF), at: 0)
        checksum >>= 8
    }
    data.append(contentsOf: trailer)
    return data
}

private func discoveryExpect(_ data: Data, _ error: MatchRoomDiscoveryDecodeError, _ label: String) {
    switch MatchRoomDiscoveryPacket.decode(data) {
    case .failure(let actual):
        check(actual == error, "\(label) — expected \(error), got \(actual)")
    case .success(let packet):
        check(false, "\(label) — expected \(error), but decoded as \(packet)")
    }
}

private func discoveryExpectFailure(_ data: Data, _ label: String) {
    if case .success(let packet) = MatchRoomDiscoveryPacket.decode(data) {
        check(false, "\(label) — must not decode, but produced \(packet)")
    } else {
        check(true, label)
    }
}

/// 测试用的原始 UDP 探针：绑在回环的临时端口上，发一条、收一条。
private final class DiscoveryProbe {
    private let fd: Int32
    let port: UInt16

    init?() {
        let fd = SocketCompat.udpSocket()
        guard fd >= 0 else { return nil }
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, let bound = SocketCompat.localAddress(fd),
              SocketCompat.setReceiveTimeout(fd, seconds: 0, microseconds: 300_000) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        self.fd = fd
        port = SocketCompat.port(of: bound)
    }

    deinit { SocketCompat.closeSocket(fd) }

    func send(_ data: Data, to endpoint: MatchRoomTransportEndpoint) -> Bool {
        guard var target = SocketCompat.address(endpoint.host, port: endpoint.port) else { return false }
        return SocketCompat.sendDatagram(fd, data, &target) == data.count
    }

    /// 等一条数据报；0.3 秒内没有就返回 nil。
    func receive() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 128)
        var source = SocketCompat.emptyAddress()
        let count = SocketCompat.receiveFrom(fd, &buffer, buffer.count, &source)
        guard count > 0 else { return nil }
        return Data(buffer[0 ..< count])
    }

    /// 数一数一共回来几条：等到没有为止，或者数够 limit 条为止。
    func countReplies(limit: Int) -> Int {
        var total = 0
        while total < limit, receive() != nil {
            total += 1
        }
        return total
    }
}

/// 假的房主应答端：收下一条查询，把指定的应答按顺序发回去。
private final class DiscoveryFakeResponder {
    private let fd: Int32
    let port: UInt16

    init?() {
        let fd = SocketCompat.udpSocket()
        guard fd >= 0 else { return nil }
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(fd, &local) == 0, let bound = SocketCompat.localAddress(fd),
              SocketCompat.setReceiveTimeout(fd, seconds: 3) else {
            SocketCompat.closeSocket(fd)
            return nil
        }
        self.fd = fd
        port = SocketCompat.port(of: bound)
    }

    deinit { SocketCompat.closeSocket(fd) }

    func answerNextQuery(_ replies: (UInt64, MatchRoomCode) -> [MatchRoomDiscoveryPacket]) {
        var buffer = [UInt8](repeating: 0, count: 256)
        var source = SocketCompat.emptyAddress()
        let count = SocketCompat.receiveFrom(fd, &buffer, buffer.count, &source)
        guard count > 0, case .success(.query(let nonce, let code)) = MatchRoomDiscoveryPacket.decode(Data(buffer[0 ..< count])) else {
            return
        }
        for packet in replies(nonce, code) {
            _ = SocketCompat.sendDatagram(fd, try! packet.encode(), &source)
        }
    }
}

/// 绑在 127.0.0.1 临时端口上、允许广播的 UDP 套接字；调用方负责关闭。
private func discoveryBoundSocket() -> Int32? {
    let fd = SocketCompat.udpSocket()
    guard fd >= 0 else { return nil }
    var local = SocketCompat.loopbackAddress(port: 0)
    guard SocketCompat.bindSocket(fd, &local) == 0 else {
        SocketCompat.closeSocket(fd)
        return nil
    }
    _ = SocketCompat.setBroadcast(fd)
    return fd
}

/// 第二次读钟起整体往前跳：让查询端「过半还没找到」的那一轮立刻发生，不靠真实等待。
private final class DiscoveryJumpClock: MatchRoomClock, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let jump: TimeInterval

    init(jump: TimeInterval) { self.jump = jump }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return MatchRoomSystemClock().now() + (calls > 1 ? jump : 0)
    }
}

// MARK: - 报文：线上格式与畸形包

func matchRoomDiscoveryPacketTests() {
    let code = MatchRoomCode("004207")!
    let query = MatchRoomDiscoveryPacket.query(nonce: 0x0102_0304_0506_0708, roomCode: code)
    let queryData = try! query.encode()
    // 金样本：布局手写，校验和由独立的 CRC-32C 实现算出——线上格式从此钉死
    check(Array(queryData) == [0x4D, 0x53, 0x52, 0x44, 0x01, 0x01, 0x00, 0x0E,
                               0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
                               0x30, 0x30, 0x34, 0x32, 0x30, 0x37, 0x68, 0x6B, 0x69, 0x48],
          "a query on the wire is magic + version + kind + length + nonce + six ASCII digits + CRC-32C")
    check(queryData.count == 26, "a query is 8 header + 14 payload + 4 checksum bytes")
    check(MatchRoomDiscoveryPacket.decode(queryData) == .success(query), "a query round trips")

    let response = MatchRoomDiscoveryPacket.response(nonce: 0, roomCode: code, port: 19_795, hostName: "DS 零")
    let responseData = try! response.encode()
    check(Array(responseData) == [0x4D, 0x53, 0x52, 0x44, 0x01, 0x02, 0x00, 0x17,
                                  0, 0, 0, 0, 0, 0, 0, 0,
                                  0x30, 0x30, 0x34, 0x32, 0x30, 0x37,
                                  0x4D, 0x53, 0x06, 0x44, 0x53, 0x20, 0xE9, 0x9B, 0xB6,
                                  0x5D, 0x24, 0xE9, 0x5C],
          "a response on the wire is nonce + code + port + name length + name + CRC-32C, and nothing else")
    check(responseData.count == 35, "a response with a 6-byte name is 35 bytes (got \(responseData.count))")
    check(MatchRoomDiscoveryPacket.decode(responseData) == .success(response), "a response round trips")

    // 最长的合法应答正好等于上限：再长一个字节的数据报都不是合法报文
    check(MatchRoomDiscovery.maxPayloadSize == 49 && MatchRoomDiscovery.maxDatagramSize == 61,
          "the limits are exact: 8 + 8 + 6 + 2 + 1 + 32 + 4")
    let longest = MatchRoomDiscoveryPacket.response(nonce: .max, roomCode: MatchRoomCode("000000")!,
                                                    port: .max, hostName: String(repeating: "W", count: 32))
    check((try! longest.encode()).count == MatchRoomDiscovery.maxDatagramSize, "the longest legal response is exactly the datagram limit")
    check(MatchRoomDiscoveryPacket.decode((try! longest.encode())) == .success(longest),
          "an all-zero room code and the longest name survive the wire")
    let emoji = MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: code, port: 1, hostName: "🦊🦊🦊🦊🦊🦊🦊🦊")
    check(MatchRoomDiscoveryPacket.decode((try! emoji.encode())) == .success(emoji) && (try! emoji.encode()).count == 61,
          "the name limit counts bytes: eight four-byte scalars fill it exactly")

    // 太短、不是发现报文、版本
    discoveryExpect(Data(), .tooSmall, "empty datagram")
    discoveryExpect(Data([0x4D]), .tooSmall, "one byte")
    discoveryExpect(queryData.prefix(11), .tooSmall, "eleven bytes: one short of a header")
    discoveryExpect(Data(repeating: 0x00, count: 61), .notADiscoveryPacket, "61 bytes of zeros")
    var wrongMagic = queryData
    wrongMagic[0] = 0x4E
    discoveryExpect(wrongMagic, .notADiscoveryPacket, "wrong magic")
    var wrongVersion = queryData
    wrongVersion[4] = 2
    discoveryExpect(wrongVersion, .unsupportedVersion(2), "version 2")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array("004207".utf8), version: 9), .unsupportedVersion(9), "version 9")

    // 长度：整包超长只看前 62 个字节；帧头声明超长也丢弃
    discoveryExpect(queryData + Data(repeating: 0x00, count: 1), .trailingBytes, "one trailing byte")
    discoveryExpect(queryData + Data(repeating: 0x00, count: 36), .tooLarge(62), "a 62-byte datagram is over the limit")
    discoveryExpect(queryData + Data(repeating: 0x00, count: 1000), .tooLarge(62), "a kilobyte datagram is cut off at the cap")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array(repeating: 0, count: 50)), .tooLarge(62), "a 50-byte payload makes a 62-byte datagram")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array("004207".utf8), declared: 50), .tooLarge(50), "a declared 50-byte payload")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array("004207".utf8), declared: 49), .truncated,
                    "a declared 49-byte payload around 14 real bytes")

    // 截断
    discoveryExpect(queryData.prefix(12), .truncated, "header and four bytes")
    discoveryExpect(queryData.dropLast(), .truncated, "one byte short")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array(repeating: 0, count: 13)), .truncated, "a query one byte short")
    discoveryExpect(discoveryRaw(kind: 2, payload: Array(repeating: 0x30, count: 12)), .truncated, "a response cut off inside the code")
    discoveryExpect(discoveryRaw(kind: 2, payload: Array(repeating: 0x30, count: 16)), .truncated, "a response cut off inside the port")

    // 类型与校验和：类型在校验和之后判定
    discoveryExpect(discoveryRaw(kind: 3, payload: Array("004207".utf8)), .unknownKind(3), "kind 3")
    discoveryExpect(discoveryRaw(kind: 0, payload: Array("004207".utf8)), .unknownKind(0), "kind 0")
    discoveryExpect(discoveryRaw(kind: 1, payload: Array(repeating: 0, count: 15)), .trailingBytes, "a query one byte long")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(port: [0, 0], name: Array(repeating: 0x57, count: 32))), .invalidField("port"),
                    "a full-length response whose only flaw is port 0")
    var flipped = queryData
    flipped[flipped.count - 1] ^= 0x80
    discoveryExpect(flipped, .checksumMismatch, "one flipped checksum bit")
    flipped = queryData
    flipped[9] ^= 0x01
    discoveryExpect(flipped, .checksumMismatch, "one flipped nonce bit")
    flipped[5] = 3
    discoveryExpect(flipped, .checksumMismatch, "a kind byte changed without re-signing is a checksum mismatch")

    // 字段不合法：房间码
    func queryBody(_ digits: String) -> [UInt8] {
        [0, 0, 0, 0, 0, 0, 0, 1] + Array(digits.utf8)
    }
    discoveryExpect(discoveryRaw(kind: 1, payload: queryBody("12345a")), .invalidField("roomCode"), "a room code with a letter")
    discoveryExpect(discoveryRaw(kind: 1, payload: queryBody("12345 ")), .invalidField("roomCode"), "a room code with a space")
    discoveryExpect(discoveryRaw(kind: 2, payload: [0] + queryBody("00420A") + [0x4D, 0x53, 0x04] + Array("DS H".utf8)),
                    .invalidField("roomCode"), "a response whose code has a letter")

    // 字段不合法：应答的端口与名字（随机数 8 + 房间码 6 + 端口 2 + 名字长度 1 + 名字）
    func responseBody(port: [UInt8] = [0x4D, 0x53], name: [UInt8] = Array("DS H".utf8), nameLength: UInt8? = nil) -> [UInt8] {
        [0, 0, 0, 0, 0, 0, 0, 7] + Array("004207".utf8) + port + [nameLength ?? UInt8(name.count)] + name
    }
    check(MatchRoomDiscoveryPacket.decode(discoveryRaw(kind: 2, payload: responseBody()))
              == .success(.response(nonce: 7, roomCode: code, port: 0x4D53, hostName: "DS H")),
          "a rebuilt response with a correct checksum decodes")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(port: [0, 0])), .invalidField("port"), "port 0")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [], nameLength: 0)), .invalidField("hostName"), "an empty name")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: Array(repeating: 0x57, count: 33), nameLength: 33)),
                    .tooLarge(62), "a 33-byte name makes a 62-byte datagram")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: Array(repeating: 0x57, count: 32), nameLength: 33)),
                    .invalidField("hostName"), "a declared name length of 33")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: Array("DS".utf8), nameLength: 4)), .invalidField("hostName"),
                    "a name shorter than its length says")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: Array("DS H".utf8), nameLength: 2)), .invalidField("hostName"),
                    "a name longer than its length says")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x44, 0x53, 0x0A])), .invalidField("hostName"), "a newline in the name")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x44, 0x53, 0x09])), .invalidField("hostName"), "a tab in the name")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x20, 0x44, 0x53])), .invalidField("hostName"), "a leading space")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x44, 0x53, 0x20])), .invalidField("hostName"), "a trailing space")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x44, 0x53, 0xFF])), .invalidField("hostName"), "invalid UTF-8")
    discoveryExpect(discoveryRaw(kind: 2, payload: responseBody(name: [0x44, 0x53, 0xC0, 0x80])), .invalidField("hostName"), "an overlong encoding")

    // 任意前缀都解不出报文；任意单比特翻转都被拦下
    for length in 0 ..< responseData.count {
        discoveryExpectFailure(responseData.prefix(length), "prefix of length \(length)")
    }
    for byte in 0 ..< responseData.count {
        for bit in 0 ..< 8 {
            var corrupted = responseData
            corrupted[byte] ^= UInt8(1 << bit)
            discoveryExpectFailure(corrupted, "bit \(bit) of byte \(byte) flipped")
        }
    }
    var generator = MatchRoomSeededGenerator(seed: 0xD15C_0DE5)
    var decodedSomething = false
    for _ in 0..<3000 {
        let length = Int(generator.next() % 90)
        let bytes = (0..<length).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
        if case .success = MatchRoomDiscoveryPacket.decode(Data(bytes)) { decodedSomething = true }
    }
    check(!decodedSomething, "3000 seeded random datagrams never decode into a discovery packet")
}

// MARK: - 往哪些网卡发（纯函数）

func matchRoomDiscoveryInterfacesTests() {
    func candidate(_ name: String, _ index: UInt32, _ address: String, _ mask: String, up: Bool = true,
                   loopback: Bool = false) -> DirectInterface.Candidate {
        DirectInterface.Candidate(name: name, index: index, address: SocketCompat.parseIPv4(address) ?? 0,
                                  netmask: SocketCompat.parseIPv4(mask) ?? 0, isUp: up, isLoopback: loopback)
    }
    let machine = [
        candidate("lo0", 1, "127.0.0.1", "255.0.0.0", loopback: true),
        candidate("utun5", 43, "198.18.0.1", "255.255.252.0"),
        candidate("UTun9", 44, "198.19.0.1", "255.255.252.0"),
        candidate("bridge100", 33, "10.211.55.2", "255.255.255.0"),
        candidate("vboxnet0", 50, "192.168.99.1", "255.255.255.0"),
        candidate("en0", 16, "192.168.56.5", "255.255.255.0"),
        candidate("en1", 29, "10.0.0.9", "255.255.255.0", up: false),
        candidate("en7", 30, "10.9.8.7", "255.255.255.255"),
        candidate("en8", 31, "0.0.0.0", "255.255.255.0"),
        candidate("eth1", 4, "10.10.0.1", "255.255.0.0"),
        candidate("en9", 32, "10.1.2.3", "255.255.255.128"),
    ]
    let targets = MatchRoomDiscoveryInterfaces.broadcastTargets(from: machine)
    check(targets == [MatchRoomDiscoveryBroadcastTarget(interfaceName: "en0", interfaceIndex: 16, broadcastAddress: "192.168.56.255"),
                      MatchRoomDiscoveryBroadcastTarget(interfaceName: "eth1", interfaceIndex: 4, broadcastAddress: "10.10.255.255"),
                      MatchRoomDiscoveryBroadcastTarget(interfaceName: "en9", interfaceIndex: 32, broadcastAddress: "10.1.2.127")],
          "discovery broadcasts go to the directed broadcast of every up, real interface (\(targets))")
    check(MatchRoomDiscoveryInterfaces.broadcastTargets(from: []).isEmpty, "no interfaces means no broadcast targets")
    check(MatchRoomDiscoveryInterfaces.broadcastTargets(from: [machine[0]]).isEmpty, "loopback is never a broadcast target")
}

// MARK: - 报文：编码不崩溃，编不出来的内容明确拒绝

/// 编码失败的明确原因；编得出来返回 nil。
private func discoveryEncodeFailure(_ packet: MatchRoomDiscoveryPacket) -> MatchRoomDiscoveryEncodeError? {
    do {
        _ = try packet.encode()
        return nil
    } catch let error as MatchRoomDiscoveryEncodeError {
        return error
    } catch {
        check(false, "encoding \(packet) failed with an unexpected error: \(error)")
        return nil
    }
}

private func discoveryRoundTrips(_ packet: MatchRoomDiscoveryPacket) -> Bool {
    guard let data = try? packet.encode() else { return false }
    return MatchRoomDiscoveryPacket.decode(data) == .success(packet)
}

func matchRoomDiscoveryEncodingSafetyTests() {
    let code = MatchRoomCode("004207")!
    let query = MatchRoomDiscoveryPacket.query(nonce: 7, roomCode: code)
    check(query.isWellFormed && discoveryRoundTrips(query), "a query is always well-formed and still encodes as before")

    // 端口为 0：解码器拒收，编码器也不该把它编出来
    let zeroPort = MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: code, port: 0, hostName: "DS A")
    check(!zeroPort.isWellFormed && discoveryEncodeFailure(zeroPort) == .zeroPort,
          "a response with port 0 is refused with zeroPort, instead of a datagram every peer must reject")
    check(MatchRoomDiscoveryEncodeError.zeroPort.description == "the response port is 0"
          && MatchRoomDiscoveryEncodeError.invalidHostName.description == "the response host name is not a valid display name",
          "each refusal says what was wrong")
    // 名字不合法：空、33 个字节、首尾空白、控制字符与换行
    let invalidNames = [("empty", ""), ("33 bytes", String(repeating: "W", count: 33)),
                        ("prefixed with a space", " DS A"), ("suffixed with a space", "DS A "),
                        ("holding a line break", "DS\nA"), ("holding a control character", "DS\u{01}A")]
    for (label, name) in invalidNames {
        let bad = MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: code, port: 19_795, hostName: name)
        check(!bad.isWellFormed && discoveryEncodeFailure(bad) == .invalidHostName,
              "a response whose host name is \(label) is refused with invalidHostName")
    }
    // 合法边界不变：32 字节仍是最长的合法应答，端口 1 也行
    let longest = MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: code, port: 1, hostName: String(repeating: "W", count: 32))
    check(longest.isWellFormed && (try? longest.encode())?.count == MatchRoomDiscovery.maxDatagramSize && discoveryRoundTrips(longest),
          "a 32-byte name is still the longest legal response and round trips")
}

func matchRoomDiscoveryOversizedNameTests() {
    // 300 个字节的名字：长度字段（一个字节）放不下。修复前 UInt8(300) 当场崩溃。
    // 单独成一条：崩溃会让整个测试进程退出，放在别的断言后面会盖掉它们的结果。
    let oversized = MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: MatchRoomCode("004207")!, port: 19_795,
                                                      hostName: String(repeating: "W", count: 300))
    check(discoveryEncodeFailure(oversized) == .invalidHostName && !oversized.isWellFormed,
          "a name too long even for the length field is refused, not a crash")
}

func matchRoomDiscoveryUnencodableRoomTests() {
    // 应答端拿到的房间信息编不出合法应答（名字 300 个字节、端口为 0）：不崩溃、不回应、记下原因；
    // 房间信息恢复正常之后照常应答。全部在 127.0.0.1 的临时端口上。
    let code = MatchRoomCode("009901")!
    var hosting: MatchRoomDiscoveryRoomInfo? = MatchRoomDiscoveryRoomInfo(code: code, hostName: String(repeating: "W", count: 300),
                                                                          port: 43_110)
    let events = RoomLog<MatchRoomDiscoveryEvent>()
    let responder = MatchRoomDiscoveryResponder(
        configuration: .init(binding: .loopback, port: 0, perSourceInterval: 0.2, maxAnswersPerSecond: 40), room: { hosting })
    responder.onEvent = { [events] in events.append($0) }
    guard let endpoint = try? responder.start(), let probe = DiscoveryProbe() else {
        check(false, "the responder starts on the loopback and the probe binds")
        responder.stop()
        return
    }
    defer { responder.stop() }
    func query(_ nonce: UInt64) -> Data { try! MatchRoomDiscoveryPacket.query(nonce: nonce, roomCode: code).encode() }
    func recorded(_ expected: MatchRoomDiscoveryEncodeError) -> Bool {
        events.all.contains {
            if case .replyUnencodable(let actual) = $0 { return actual == expected }
            return false
        }
    }

    _ = probe.send(query(1), to: endpoint)
    check(probe.receive() == nil, "a query for a room whose name cannot be encoded gets no reply")
    check(roomWireWait(3) { recorded(.invalidHostName) } && responder.isRunning,
          "the responder stays up and records why it kept quiet (\(events.all))")
    hosting = MatchRoomDiscoveryRoomInfo(code: code, hostName: "DS 零", port: 0)
    _ = probe.send(query(2), to: endpoint)
    check(probe.receive() == nil && roomWireWait(3) { recorded(.zeroPort) },
          "a room advertising port 0 is refused the same way (\(events.all))")
    hosting = MatchRoomDiscoveryRoomInfo(code: code, hostName: "DS 零", port: 43_110)
    _ = probe.send(query(3), to: endpoint)
    let reply = probe.receive().flatMap { MatchRoomDiscoveryPacket.decode($0) }
    check(reply == .success(MatchRoomDiscoveryPacket.response(nonce: 3, roomCode: code, port: 43_110, hostName: "DS 零")),
          "once the room is encodable again, the next query is answered as usual (got \(String(describing: reply)))")
    responder.stop()
    check(roomWireWaitIdle(responder.resources) && !responder.isRunning, "the responder releases its socket and thread on stop")
}

// MARK: - 定向广播发完，查询套接字不再钉在最后一块网卡上

/// 从源码里切出 `start` 到 `end` 之间的那一段；两个标记都必须恰好出现一次，而且切出来不能是空的。
/// 切片与换行的处理见 roomSourceSlice（MatchRoomTransportTests）。
private func discoverySourceSlice(from start: String, to end: String) -> String? {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // Tests/DSCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 包根
        .appendingPathComponent("Sources/DSCore/MatchRoomDiscovery.swift")
    guard let raw = try? String(contentsOf: url, encoding: .utf8),
          raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: end).count == 2 else { return nil }
    return roomSourceSlice(raw, from: start, to: end)
}

func matchRoomDiscoveryBroadcastPinTests() {
    // 查询端只有一个套接字，收发都用它。逐块网卡发定向广播时把它钉到那块网卡上，发完必须恢复：
    // 请求没指定网卡就解除绑定，指定的就保持。留在最后一块网卡上的话，别的网卡回来的应答全被内核滤掉，
    // 发往别处的查询也从那块网卡出去——回环套接字钉在外网卡上之后，连 127.0.0.1 都发不到。
    // 钉与恢复走 setEgressInterfaceIndex（见下）。Linux 上非特权进程用 SO_BINDTOIFINDEX 钉得住、解不开（EPERM），
    // 上一版就是那样把查询套接字永远留在了最后一块网卡上：这一条先在实体 Linux 上红，macOS 上看不出来。
    // 全部在 127.0.0.1 的临时端口上。伪造的网卡清单里，回环那块给回环网段的广播地址；
    // 非回环那块不给地址：钉在它上面的时候一个数据报也不发。回环网段的广播要是被强行从别的网卡发出去，就真的上了物理网络。
    guard SocketCompat.supportsInterfaceBinding else {
        check(true, "this platform cannot pin a socket to an interface: there is no binding to restore")
        return
    }
    let loopback = SocketCompat.interfaceIndex(named: SocketCompat.loopbackInterfaceName)
    check(loopback != 0, "the loopback interface has an index")
    guard loopback != 0, let fd = discoveryBoundSocket(), let peer = DiscoveryProbe() else {
        check(false, "a broadcast-capable socket binds on 127.0.0.1 and the probe binds")
        return
    }
    let owner = MatchRoomSocketOwner(fd)
    defer { owner.retireAfterShutdown() }
    let query = try! MatchRoomDiscoveryPacket.query(nonce: 1, roomCode: MatchRoomCode("004207")!).encode()
    // 机器上的一块非回环网卡；一块都没有（容器里只有 lo）时退回回环，第二个场景就与第一个相同
    let elsewhere = DirectInterface.ipv4Candidates().first { !$0.isLoopback && $0.index != 0 }?.index ?? loopback
    let viaLoopback = MatchRoomDiscoveryBroadcastTarget(interfaceName: "fake0", interfaceIndex: loopback,
                                                        broadcastAddress: "127.0.0.255")
    let viaElsewhere = MatchRoomDiscoveryBroadcastTarget(interfaceName: "fake1", interfaceIndex: elsewhere,
                                                        broadcastAddress: "not-an-address")
    /// 发现查询临时钉的那块网卡（setEgressInterfaceIndex）。
    func egress() -> UInt32? { owner.withSocket { SocketCompat.egressInterfaceIndex($0) } ?? nil }
    /// 套接字自己的接口绑定（直连绑定用的那一种）：广播这一轮不该碰它。
    func ownBinding() -> UInt32? { owner.withSocket { SocketCompat.boundInterfaceIndex($0) } ?? nil }
    func reachesPeer() -> Bool {
        guard var target = SocketCompat.address("127.0.0.1", port: peer.port) else { return false }
        guard owner.withSocket({ SocketCompat.sendDatagram($0, query, &target) }) == query.count else { return false }
        return peer.receive() == query
    }
    check(egress() == nil && ownBinding() == nil && reachesPeer(),
          "precondition: a fresh query socket on 127.0.0.1 is unpinned and reaches the loopback")

    // 请求没指定网卡：发完必须解除绑定
    _ = MatchRoomDiscoverySearch.sendBroadcasts(query, to: [viaLoopback], port: peer.port, on: owner, requestedInterface: 0)
    check(egress() == nil,
          "after a round of directed broadcasts the query socket is no longer pinned to the last interface (index \(egress() ?? 0))")
    // 最后一块网卡不是回环（双网卡机器的常态）：留在它上面，连回环单播都发不出去，下一轮的单播查询就此落空
    _ = MatchRoomDiscoverySearch.sendBroadcasts(query, to: [viaLoopback, viaElsewhere], port: peer.port, on: owner,
                                                requestedInterface: 0)
    check(egress() == nil && ownBinding() == nil,
          "the pin is cleared even when the last interface is not the loopback (index \(egress() ?? 0)), and the socket's own binding is left alone")
    check(reachesPeer(), "the same socket still reaches 127.0.0.1 afterwards: unicast hosts keep answering in later rounds")
    // 请求指定了网卡：发完仍钉在它上面，并且从它上面发得出去
    _ = owner.withSocket { SocketCompat.setEgressInterfaceIndex($0, loopback) }
    _ = MatchRoomDiscoverySearch.sendBroadcasts(query, to: [viaLoopback, viaElsewhere], port: peer.port, on: owner,
                                                requestedInterface: loopback)
    check(egress() == loopback, "a search bound to a specific interface is back on it after the round (index \(egress() ?? 0))")
    check(reachesPeer(), "and it still reaches the loopback from there")

    // 搜索线程每一轮经 sendQueries 发广播，而钉网卡的代码只许出现在 sendBroadcasts 里：
    // 那样恢复绑定的这一步才不会被绕过。
    let queries = discoverySourceSlice(from: "private func sendQueries(", to: "public static func sendBroadcasts(")
    check(queries?.contains("Self.sendBroadcasts(") == true && queries?.contains("setBoundInterfaceIndex") == false,
          "sendQueries delegates the broadcasts to sendBroadcasts and never pins the socket itself")
    // 钉与恢复只许走解得开的那一种：这一轮里出现 setBoundInterfaceIndex 就是在 Linux 上把查询套接字钉死
    let round = discoverySourceSlice(from: "public static func sendBroadcasts(",
                                     to: "private func handle(_ bytes: [UInt8], from source: SocketCompat.Address) {")
    check(round?.contains("SocketCompat.setEgressInterfaceIndex($0, target.interfaceIndex)") == true
          && round?.contains("SocketCompat.setEgressInterfaceIndex($0, requestedInterface)") == true
          && round?.contains("setBoundInterfaceIndex") == false,
          "the broadcast round pins and restores through the egress pin, the one that can be cleared")
}
// MARK: - 应答端与查询端：回环上的真实 UDP

func matchRoomDiscoveryLoopbackTests() {
    let code = MatchRoomCode("009900")!
    let advertised = MatchRoomDiscoveryRoomInfo(code: code, hostName: "DS 零", port: 43_110)
    var hosting: MatchRoomDiscoveryRoomInfo?
    let responderEvents = RoomLog<MatchRoomDiscoveryEvent>()
    let responder = MatchRoomDiscoveryResponder(
        configuration: .init(binding: .loopback, port: 0, perSourceInterval: 0.2, maxAnswersPerSecond: 40),
        room: { hosting })
    responder.onEvent = { [responderEvents] in responderEvents.append($0) }
    guard let endpoint = try? responder.start() else {
        check(false, "the responder starts on the loopback with an ephemeral port")
        return
    }
    defer { responder.stop() }
    check(endpoint.host == "127.0.0.1" && endpoint.port != 0 && responder.isRunning,
          "the responder listens on 127.0.0.1 and an ephemeral port (\(endpoint))")
    check((try? responder.start()) == endpoint && responder.resources.openSockets == 1,
          "starting twice returns the same endpoint and opens no second socket")

    func search(_ queryCode: MatchRoomCode, timeout: TimeInterval = 0.6, port: UInt16? = nil) -> [MatchRoomDiscoveryHit] {
        let request = MatchRoomDiscoveryRequest(roomCode: queryCode, port: port ?? endpoint.port, binding: .loopback,
                                                unicastHosts: ["127.0.0.1"], timeout: timeout)
        let search = MatchRoomDiscoverySearch(request, random: roomWireRandom(0x5EAC))
        do {
            try search.start()
        } catch {
            check(false, "the search starts: \(error)")
            return []
        }
        return search.wait()
    }

    // 没开放房间：不回应
    check(search(code).isEmpty, "a host that is not hosting a room answers nothing")
    hosting = advertised
    let hits = search(code)
    check(hits == [MatchRoomDiscoveryHit(roomCode: code, hostName: "DS 零", address: "127.0.0.1", port: 43_110)],
          "a search by code finds the host's room entry, leading zeros and all (got \(hits))")
    check(hits.first?.endpoint == MatchRoomTransportEndpoint(host: "127.0.0.1", port: 43_110), "a hit turns straight into a room entry")
    // 码不对：不回应
    check(search(MatchRoomCode("009901")!).isEmpty, "a search with another code is not answered")
    check(responderEvents.all.contains { if case .queryIgnored = $0 { return true }; return false },
          "the responder records that it kept quiet")

    // 回环绑定下不发任何广播：回环上的广播没有谁收得到，只靠单播探测
    let searchEvents = RoomLog<MatchRoomDiscoveryEvent>()
    let quiet = MatchRoomDiscoverySearch(MatchRoomDiscoveryRequest(roomCode: code, port: endpoint.port, binding: .loopback, timeout: 0.4),
                                         random: roomWireRandom(3))
    quiet.onEvent = { [searchEvents] in searchEvents.append($0) }
    if (try? quiet.start()) != nil {
        _ = quiet.wait()
        // 过半还没找到会再发一轮：两轮都是 0 条
        let rounds = searchEvents.all.filter { $0 == .queriesSent(count: 0) }
        check(rounds.count == 2 && searchEvents.all.count == 2 && quiet.found.isEmpty,
              "a loopback-bound search sends no broadcast at all (\(searchEvents.all))")
        check(quiet.isRunning == false, "a finished search is no longer running")
    } else {
        check(false, "a loopback-bound search starts")
    }
    check(roomWireWaitIdle(quiet.resources), "a finished search releases its socket and thread")

    // 畸形数据报：不回应，也不影响应答端继续工作
    guard let probe = DiscoveryProbe() else {
        check(false, "the UDP probe binds")
        return
    }
    var corrupt = try! MatchRoomDiscoveryPacket.query(nonce: 0x0A0B_0C0D_0E0F_1011, roomCode: code).encode()
    corrupt[corrupt.count - 1] ^= 0x01
    // （零长度数据报发不出去：sendDatagram 对空数据直接返回，所以这里只有 7 条）
    let hostile = [Data([0x4D]), Data(repeating: 0xFF, count: 200),
                   discoveryRaw(kind: 1, payload: Array("009900".utf8), version: 9), corrupt,
                   discoveryRaw(kind: 7, payload: Array("009900".utf8)),
                   try! MatchRoomDiscoveryPacket.response(nonce: 1, roomCode: code, port: 1, hostName: "DS X").encode(),
                   discoveryRaw(kind: 1, payload: [0, 0, 0, 0, 0, 0, 0, 1, 0x30, 0x30, 0x39, 0x39, 0x30, 0x61])]
    let before = responderEvents.all.count
    for datagram in hostile {
        _ = probe.send(datagram, to: endpoint)
    }
    check(probe.countReplies(limit: hostile.count) == 0, "malformed datagrams get no reply")
    // 应答端逐个处理、逐个记事件；慢的机器上要等它记完再看，不靠固定的睡眠
    _ = roomWireWait(3) { responderEvents.all.count - before >= hostile.count }
    let dropped = responderEvents.all.dropFirst(before)
    check(dropped.count == hostile.count && dropped.allSatisfy { if case .malformedQuery = $0 { return true }; return false },
          "every malformed datagram is dropped and recorded (\(dropped))")
    check(search(code, timeout: 0.8).count == 1, "the responder still answers a good query after the malformed ones")

    // 速率上限之一：同一个来源问得太密。连发两问，只回第一问。
    let spaced = MatchRoomDiscoveryResponder(
        configuration: .init(binding: .loopback, port: 0, perSourceInterval: 1.0, maxAnswersPerSecond: 1000), room: { hosting })
    let spacedEvents = RoomLog<MatchRoomDiscoveryEvent>()
    spaced.onEvent = { [spacedEvents] in spacedEvents.append($0) }
    var spacedEndpoint: MatchRoomTransportEndpoint?
    do {
        spacedEndpoint = try spaced.start()
    } catch {
        check(false, "the spaced responder starts: \(error)")
    }
    if let spacedEndpoint {
        _ = probe.send(try! MatchRoomDiscoveryPacket.query(nonce: 0x1111_0000_0000_0001, roomCode: code).encode(), to: spacedEndpoint)
        _ = probe.send(try! MatchRoomDiscoveryPacket.query(nonce: 0x1111_0000_0000_0002, roomCode: code).encode(), to: spacedEndpoint)
        check(probe.receive() == (try! MatchRoomDiscoveryPacket.response(nonce: 0x1111_0000_0000_0001, roomCode: code, port: 43_110,
                                                                   hostName: "DS 零").encode()),
              "the first of two back-to-back queries is answered")
        check(probe.receive() == nil, "the second query from the same source is not answered inside the interval")
        check(spacedEvents.all.contains { if case .rateLimited = $0 { return true }; return false }, "the limiter is recorded")
        Thread.sleep(forTimeInterval: 1.2)
        _ = probe.send(try! MatchRoomDiscoveryPacket.query(nonce: 0x1111_0000_0000_0003, roomCode: code).encode(), to: spacedEndpoint)
        check(probe.receive() == (try! MatchRoomDiscoveryPacket.response(nonce: 0x1111_0000_0000_0003, roomCode: code, port: 43_110,
                                                                   hostName: "DS 零").encode()),
              "after the interval the source is answered again")
    }
    spaced.stop()
    check(roomWireWaitIdle(spaced.resources), "a stopped responder releases its socket and thread")

    // 速率上限之二：全局每秒上限。连发四问，只回两问。
    let capped = MatchRoomDiscoveryResponder(
        configuration: .init(binding: .loopback, port: 0, perSourceInterval: 0, maxAnswersPerSecond: 2), room: { hosting })
    var cappedEndpoint: MatchRoomTransportEndpoint?
    do {
        cappedEndpoint = try capped.start()
    } catch {
        check(false, "the capped responder starts: \(error)")
    }
    if let cappedEndpoint {
        for nonce in UInt64(0x2222_0000_0000_0001) ... UInt64(0x2222_0000_0000_0004) {
            _ = probe.send(try! MatchRoomDiscoveryPacket.query(nonce: nonce, roomCode: code).encode(), to: cappedEndpoint)
        }
        check(probe.countReplies(limit: 4) == 2, "a host answers at most its per-second cap")
        Thread.sleep(forTimeInterval: 1.2)
        _ = probe.send(try! MatchRoomDiscoveryPacket.query(nonce: 0x2222_0000_0000_0005, roomCode: code).encode(), to: cappedEndpoint)
        check(probe.receive() == (try! MatchRoomDiscoveryPacket.response(nonce: 0x2222_0000_0000_0005, roomCode: code, port: 43_110,
                                                                   hostName: "DS 零").encode()),
              "the per-second window opens again")
    }
    capped.stop()
    check(roomWireWaitIdle(capped.resources), "the capped responder releases its socket and thread")

    // 第一轮没人应：过半后再发一轮，这一轮找到了就收下。用跳钟让第二轮立刻发生。
    let seen = RoomLog<Void>()
    let late = MatchRoomDiscoveryResponder(configuration: .init(binding: .loopback, port: 0), room: {
        seen.append(())
        return seen.all.count >= 2 ? advertised : nil
    })
    var lateEndpoint: MatchRoomTransportEndpoint?
    do {
        lateEndpoint = try late.start()
    } catch {
        check(false, "the late responder starts: \(error)")
    }
    let lateEvents = RoomLog<MatchRoomDiscoveryEvent>()
    let retry = MatchRoomDiscoverySearch(MatchRoomDiscoveryRequest(roomCode: code, port: lateEndpoint?.port ?? 0, binding: .loopback,
                                                                   unicastHosts: ["127.0.0.1"], timeout: 1.2),
                                         random: roomWireRandom(6), clock: DiscoveryJumpClock(jump: 0.7))
    retry.onEvent = { [lateEvents] in lateEvents.append($0) }
    if (try? retry.start()) != nil {
        check(retry.wait() == [MatchRoomDiscoveryHit(roomCode: code, hostName: "DS 零", address: "127.0.0.1", port: 43_110)],
              "a search that found nothing in the first round asks again and finds a room opened meanwhile")
        check(lateEvents.all.filter { if case .queriesSent = $0 { return true }; return false }.count == 2 && seen.all.count == 2,
              "the search sent exactly two rounds (\(lateEvents.all))")
    } else {
        check(false, "the retrying search starts")
    }
    late.stop()

    // 查询端只认「回显了本次随机数、且房间码一致」的应答
    if let fake = DiscoveryFakeResponder() {
        let search = MatchRoomDiscoverySearch(MatchRoomDiscoveryRequest(roomCode: code, port: fake.port, binding: .loopback,
                                                                        unicastHosts: ["127.0.0.1"], timeout: 1.0),
                                              random: roomWireRandom(0xFA7E))
        let events = RoomLog<MatchRoomDiscoveryEvent>()
        search.onEvent = { [events] in events.append($0) }
        var started = true
        do {
            try search.start()
        } catch {
            started = false
        }
        check(started && search.isRunning, "a search bound to the loopback starts")
        if started {
            try? search.start()
            check(search.resources.openSockets == 1 && search.resources.liveThreads == 1, "starting twice opens nothing new")
            fake.answerNextQuery { nonce, queried in
                [MatchRoomDiscoveryPacket.response(nonce: nonce &+ 1, roomCode: queried, port: 43_110, hostName: "DS 冒"),
                 MatchRoomDiscoveryPacket.response(nonce: nonce, roomCode: MatchRoomCode("009901")!, port: 43_110, hostName: "DS 冒"),
                 MatchRoomDiscoveryPacket.response(nonce: nonce, roomCode: queried, port: 43_110, hostName: "DS 冒")]
            }
            let found = search.wait()
            check(found == [MatchRoomDiscoveryHit(roomCode: code, hostName: "DS 冒", address: "127.0.0.1", port: 43_110)],
                  "a response with another nonce or another code is not a hit (got \(found))")
            check(events.all.filter { if case .malformedResponse = $0 { return true }; return false }.count == 2
                  && events.all.contains { if case .hit = $0 { return true }; return false },
                  "the two mismatches are dropped and recorded, the matching one is a hit (\(events.all))")
        }
        check(roomWireWaitIdle(search.resources), "the finished search releases its socket and thread")
    } else {
        check(false, "the fake responder binds")
    }

    // 命中即时回调；取消立刻结束
    let long = MatchRoomDiscoverySearch(MatchRoomDiscoveryRequest(roomCode: code, port: endpoint.port, binding: .loopback,
                                                                  unicastHosts: ["127.0.0.1"], timeout: 5),
                                        random: roomWireRandom(4))
    let callbackHits = RoomLog<MatchRoomDiscoveryHit>()
    long.onHit = { [callbackHits] in callbackHits.append($0) }
    if (try? long.start()) != nil {
        check(roomWireWait(3) { callbackHits.all.count == 1 } && long.found.count == 1, "a hit is reported as soon as it arrives")
        let cancelled = Date()
        long.cancel()
        check(long.wait().count == 1 && Date().timeIntervalSince(cancelled) < 2, "cancel ends a search at once")
        check(long.isRunning == false && roomWireWaitIdle(long.resources), "a cancelled search releases its socket and thread")
    } else {
        check(false, "the long search starts")
    }

    // 非法的超时在开套接字之前就被拒绝
    let invalid = MatchRoomDiscoverySearch(MatchRoomDiscoveryRequest(roomCode: code, port: endpoint.port, binding: .loopback, timeout: 0),
                                           random: roomWireRandom(7))
    var refused: MatchRoomTransportError?
    do {
        try invalid.start()
    } catch let failure as MatchRoomTransportError {
        refused = failure
    } catch {
    }
    check(refused == .invalidLimits && invalid.resources.isIdle, "a zero timeout is refused before any socket is opened")

    // 停了再起：照常工作
    responder.stop()
    check(roomWireWaitIdle(responder.resources) && responder.isRunning == false, "the responder releases its socket and thread on stop")
    var secondRun: MatchRoomTransportEndpoint?
    do {
        secondRun = try responder.start()
    } catch {
        check(false, "the responder restarts: \(error)")
    }
    if let secondRun {
        check(search(code, timeout: 0.8, port: secondRun.port).count == 1, "the restarted responder is found again")
    }
    responder.stop()

    // 入口参数的校验
    let badRate = MatchRoomDiscoveryResponder(configuration: .init(binding: .loopback, port: 0, maxAnswersPerSecond: 0), room: { hosting })
    var refusedRate: MatchRoomTransportError?
    do {
        _ = try badRate.start()
        badRate.stop()
    } catch let failure as MatchRoomTransportError {
        refusedRate = failure
    } catch {
    }
    check(refusedRate == .invalidLimits && badRate.resources.isIdle, "a zero answer rate is refused before any socket is opened")
    let badAddress = MatchRoomDiscoveryResponder(configuration: .init(binding: .address("300.1.1.1"), port: 0), room: { hosting })
    var refusedAddress: MatchRoomTransportError?
    do {
        _ = try badAddress.start()
        badAddress.stop()
    } catch let failure as MatchRoomTransportError {
        refusedAddress = failure
    } catch {
    }
    check(refusedAddress == .invalidAddress("300.1.1.1") && badAddress.resources.isIdle, "a bad bind address is refused")
}
