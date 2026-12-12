import Foundation
import DSCore

// MARK: - 机器人侧 NT4Client 回归（ADR-0022）
//
// 三类对端：
// - 现有的 DS 侧 NT4Server（隔离端口、只听回环）：验证真实的握手与线协议往返；
// - 假服务端：只做 WebSocket 握手，然后按脚本回帧，验证客户端对坏握手、坏帧的处理，并直接看客户端发出的字节；
// - 没有对端：验证连接失败，以及非回环目标在拨号之前就被策略拒绝。

func runAllNT4ClientTests() {
    runTest("nt4ClientLoopback", nt4ClientLoopbackTests)
    runTest("nt4ClientSetPolicy", nt4ClientSetPolicyTests)
    runTest("nt4ClientTypedWrites", nt4ClientTypedWriteTests)
    runTest("nt4ClientHandshakeValidation", nt4ClientHandshakeTests)
    runTest("nt4ClientFrameValidation", nt4ClientFrameTests)
    runTest("nt4ClientWireFormat", nt4ClientWireTests)
    runTest("nt4ClientFloatArray", nt4ClientFloatArrayTests)
    runTest("nt4ClientRequestLine", nt4ClientRequestLineTests)
    runTest("nt4ClientBinaryBoundary", nt4ClientBinaryBoundaryTests)
    runTest("nt4ClientTargets", nt4ClientTargetTests)
    runTest("nt4ClientNoDescriptorLeak", nt4ClientDescriptorLeakTests)
}

private func ntWait(timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

private func ntStartServer() -> (server: NT4Server, host: String, port: UInt16)? {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline {
        if let endpoint = server.listeningEndpoint { return (server, endpoint.host, endpoint.port) }
        Thread.sleep(forTimeInterval: 0.01)
    }
    server.stop()
    return nil
}

/// 跑一段会抛错的调用，把 NT4Client.Failure 取出来；没抛错返回 nil。
private func ntError(_ body: () throws -> Void) -> NT4Client.Failure? {
    do {
        try body()
        return nil
    } catch let failure as NT4Client.Failure {
        return failure
    } catch {
        return .systemRandomUnavailable
    }
}

private final class NTValueProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(String, NT4Server.NT4Value)] = []
    func record(_ name: String, _ value: NT4Server.NT4Value) {
        lock.lock()
        values.append((name, value))
        lock.unlock()
    }
    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values.map { $0.0 }
    }
}

// MARK: 真实回环

func nt4ClientLoopbackTests() {
    guard let (server, host, port) = ntStartServer() else {
        check(false, "NT4Server starts on an isolated loopback port")
        return
    }
    defer { server.stop() }
    var options = NT4Client.Options()
    options.subscribeOnConnect = [""]
    let client = NT4Client(options: options)
    do {
        try client.connect(host: host, port: port, policy: .headlessReadOnly)
    } catch {
        check(false, "NT4Client connects to the DS-side NT4Server (\(error))")
        return
    }
    defer { client.disconnect() }
    check(client.isConnected && client.currentTarget?.verifiedLoopback == true, "connected with a verified loopback target")
    if case .connected(let peer) = client.state {
        check(peer == "127.0.0.1", "the state names the peer (\(peer))")
    } else {
        check(false, "the state is connected")
    }

    server.publish(name: "/SmartDashboard/Double", type: "double")
    server.publish(name: "/SmartDashboard/Flag", type: "boolean")
    server.publish(name: "/SmartDashboard/Text", type: "string")
    server.publish(name: "/SmartDashboard/Count", type: "int")
    server.publish(name: "/SmartDashboard/Blob", type: "raw")
    // 服务端不保留取值：订阅帧比 set 晚到一步的话，客户端就永远看不到这些值。所以反复 set，直到五个值都到了。
    func allArrived() -> Bool {
        client.listTopics().count == 5
            && client.get(topic: "/SmartDashboard/Double") != nil && client.get(topic: "/SmartDashboard/Flag") != nil
            && client.get(topic: "/SmartDashboard/Text") != nil && client.get(topic: "/SmartDashboard/Count") != nil
            && client.get(topic: "/SmartDashboard/Blob") != nil
    }
    for _ in 0..<40 where !allArrived() {
        server.set(name: "/SmartDashboard/Double", .double(1.5))
        server.set(name: "/SmartDashboard/Flag", .boolean(true))
        server.set(name: "/SmartDashboard/Text", .string("hello\r\n\u{1B}[31m"))
        server.set(name: "/SmartDashboard/Count", .int(-7))
        server.set(name: "/SmartDashboard/Blob", .raw(Data([1, 2, 255])))
        _ = ntWait(timeout: 0.15) { allArrived() }
    }
    check(allArrived(), "all five topics and their values arrive (\(client.listTopics().count) topics)")

    check(client.get(topic: "/SmartDashboard/Double")?.value == .double(1.5), "double value")
    check(client.get(topic: "/SmartDashboard/Flag")?.value == .boolean(true), "boolean value")
    check(client.get(topic: "/SmartDashboard/Count")?.value == .int(-7), "int value")
    check(client.get(topic: "/SmartDashboard/Blob")?.value == .raw(Data([1, 2, 255])), "raw value")
    let text = client.get(topic: "/SmartDashboard/Text")?.value
    check(text == .string("hello\r\n\u{1B}[31m"), "string value survives control characters")
    let wrapped = text?.json ?? .null
    check(wrapped["type"].stringValue == "string" && wrapped["value"]["untrusted"].boolValue == true
          && wrapped["value"]["text"].stringValue == "hello\n\\u001B[31m",
          "strings are handed out as untrusted data with escapes made visible (\(wrapped))")
    check(client.get(topic: "/Nope") == nil, "an unknown topic has no value")
    check(client.listTopics().map(\.name) == ["/SmartDashboard/Blob", "/SmartDashboard/Count", "/SmartDashboard/Double",
                                               "/SmartDashboard/Flag", "/SmartDashboard/Text"],
          "topics are listed in name order (\(client.listTopics().map(\.name)))")
    let topicJSON = client.listTopics()[2].json
    check(topicJSON["name"]["untrusted"].boolValue == true && topicJSON["name"]["text"].stringValue == "/SmartDashboard/Double"
          && topicJSON["id"].intValue != nil && topicJSON["type"]["text"].stringValue == "double",
          "topic names and types are untrusted data (\(topicJSON))")
    let sampleJSON = client.get(topic: "/SmartDashboard/Count")?.json ?? .null
    check(sampleJSON["topicId"].intValue != nil && sampleJSON["knownTopic"].boolValue == true
          && sampleJSON["timestampMicros"].intValue != nil && sampleJSON["value"]["type"].stringValue == "int",
          "samples serialise with topic, timestamp and typed value")

    // 观察者：登记后每来一个值回调一次，注销后不再回调
    let seen = NTSeenSamples()
    let observer = client.addObserver { seen.append($0) }
    server.set(name: "/SmartDashboard/Count", .int(-8))
    check(ntWait { seen.count >= 1 }, "an observer receives new samples")
    client.removeObserver(observer)
    Thread.sleep(forTimeInterval: 0.1)
    let settled = seen.count
    server.set(name: "/SmartDashboard/Count", .int(-9))
    Thread.sleep(forTimeInterval: 0.2)
    check(settled >= 1 && seen.count == settled, "a removed observer receives nothing more")
    check(client.waitForSamples(timeout: 0.2), "sample buffer keeps values for drainSamples")
    let drained = client.drainSamples()
    check(drained.count >= 3 && client.drainSamples().isEmpty, "drainSamples hands over the buffer once (\(drained.count))")

    // localhost 也能连，对端核验成 127.0.0.1
    let byName = NT4Client()
    do {
        try byName.connect(host: "localhost", port: port, policy: .headlessReadOnly)
        check(byName.isConnected && byName.currentTarget?.host == "localhost", "localhost resolves to the loopback peer")
    } catch {
        check(false, "NT4Client connects via localhost (\(error))")
    }
    byName.disconnect()
    client.disconnect()
    check(ntWait { server.connectionCount == 0 }, "the server sees the clients leave")
    check(client.state == .disconnected && !client.isConnected && client.currentTarget == nil, "disconnect leaves a clean state")
    do {
        try client.connect(host: host, port: port, policy: .headlessReadOnly)
        check(client.isConnected, "the client can reconnect after a disconnect")
        client.disconnect()
    } catch {
        check(false, "NT4Client reconnects (\(error))")
    }
}

private final class NTSeenSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [NT4Client.Sample] = []
    func append(_ sample: NT4Client.Sample) {
        lock.lock()
        items.append(sample)
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }
    func all() -> [NT4Client.Sample] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

func nt4ClientSetPolicyTests() {
    guard let (server, host, port) = ntStartServer() else {
        check(false, "NT4Server starts for the write tests")
        return
    }
    defer { server.stop() }
    let probe = NTValueProbe()
    server.onValue = { probe.record($0, $1) }

    // 没连接的客户端：写不了
    let detached = NT4Client()
    let coldFailure = ntError { try detached.set(topic: "/X", value: .double(1), policy: .preset(.simOnly)) }
    check(coldFailure == .notConnected, "a client that is not connected cannot write (got \(String(describing: coldFailure)))")
    let coldSubscribe = ntError { try detached.subscribe(prefixes: [""], policy: .headlessReadOnly) }
    check(coldSubscribe == .notConnected, "a client that is not connected cannot subscribe")

    let client = NT4Client()
    do {
        try client.connect(host: host, port: port, policy: .headlessReadOnly)
    } catch {
        check(false, "NT4Client connects (\(error))")
        return
    }
    defer { client.disconnect() }

    // Read-Only：写入被拒，服务器什么也收不到
    let readOnly = ntError { try client.set(topic: "/Tuning/X", value: .double(1), policy: .headlessReadOnly) }
    check(readOnly == .denied(AIDenial(code: .deniedByPolicy, reason: "level_is_read_only", missing: "level")),
          "the headless read-only policy refuses NetworkTables writes (got \(String(describing: readOnly)))")
    check(probe.names.isEmpty, "a refused write never reaches the server")

    // Sim-Only：回环上可以写，服务器收到值
    let simFailure = ntError { try client.set(topic: "/Tuning/X", value: .double(2), policy: .preset(.simOnly)) }
    check(simFailure == nil, "Sim-Only allows a write on loopback (got \(String(describing: simFailure)))")
    check(ntWait { probe.names.contains("/Tuning/X") }, "the server receives the written value (\(probe.names))")
    if let index = probe.names.firstIndex(of: "/Tuning/X") {
        if case .double(let written)? = probe.value(at: index) {
            check(written == 2, "the written value is intact (\(written))")
        } else {
            check(false, "the written value is a double")
        }
    }

    // Bench-Tuning：只许白名单前缀
    let outside = ntError { try client.set(topic: "/LiveWindow/Swerve/x", value: .double(3), policy: .preset(.benchTuning)) }
    check(outside == .denied(AIDenial(code: .deniedByPolicy, reason: "nt4_topic_prefix_not_allowed", missing: "nt4WritePrefixAllowlist")),
          "a topic outside the prefix allowlist is refused (got \(String(describing: outside)))")
    let inside = ntError { try client.set(topic: "/SmartDashboard/kP", value: .double(4), policy: .preset(.benchTuning)) }
    check(inside == nil, "a topic inside the prefix allowlist is written")
    let invalid = ntError { try client.set(topic: "no-slash", value: .double(1), policy: .preset(.simOnly)) }
    check(invalid == .invalidArgument("invalid_topic"), "an invalid topic name is INVALID_ARGUMENT")
    let mismatch = ntError { try client.set(topic: "/Tuning/X", value: .boolean(true), policy: .preset(.simOnly)) }
    check(mismatch == .invalidArgument("type_mismatch"), "a topic cannot change type within a connection")
    check(!probe.names.contains("/LiveWindow/Swerve/x"), "the refused topic never reached the server")

    // 订阅：前缀会被规整，空前缀表示全部
    check(ntError { try client.subscribe(prefixes: ["/SmartDashboard/"], policy: .headlessReadOnly) } == nil, "subscribe is accepted")
    check(ntError { try client.subscribe(prefixes: [], policy: .headlessReadOnly) } == .invalidArgument("invalid_prefixes"),
          "an empty prefix list is INVALID_ARGUMENT")
    check(ntError { try client.subscribe(prefixes: ["/A/"], policy: .default) }
          == .denied(AIDenial(code: .deniedByPolicy, reason: "ai_interface_off", missing: "level")),
          "subscribing is refused when the policy is Off")
    check(ntError { try client.unsubscribe(prefixes: ["/SmartDashboard/"]) } == nil, "unsubscribe is accepted")
}

// MARK: 带类型的标量与数组写入（AI CLI Phase 2，ADR-0023）

/// nt.set 与 run-step 的预置写入都走「类型必须明写、取值必须严格对得上」这一条路。
func nt4ClientTypedWriteTests() {
    let policy = AIPolicy.preset(.simOnly)

    // 解析：每种类型一个合格样例
    let accepted: [(AIJSON, String)] = [
        (["type": "boolean", "value": true], "boolean"),
        (["type": "double", "value": .double(1.5)], "double"),
        (["type": "int", "value": .int(7)], "int"),
        (["type": "float", "value": .double(0.25)], "float"),
        (["type": "string", "value": "kP"], "string"),
        (["type": "raw", "value": ["base64": "AQID"]], "raw"),
        (["type": "boolean[]", "value": [true, false, true]], "boolean[]"),
        (["type": "double[]", "value": [.double(1), .double(2.5), .double(-3)]], "double[]"),
        (["type": "int[]", "value": [.int(1), .int(-2), .int(3)]], "int[]"),
        (["type": "float[]", "value": [.double(0.5), .double(1)]], "float[]"),
        (["type": "string[]", "value": ["a", "b"]], "string[]"),
        (["type": "double[]", "value": []], "double[]"),
    ]
    for (json, name) in accepted {
        guard let value = NT4Client.Value(typed: json) else {
            check(false, "a well-formed \(name) value parses (\(json))")
            continue
        }
        check(value.typeName == name, "the parsed value carries its announced type (\(name))")
    }
    if case .doubleArray(let items)? = NT4Client.Value(typed: ["type": "double[]", "value": [.int(1), .double(2.5)]]) {
        check(items == [1, 2.5], "a double[] takes whole numbers written without a decimal point (\(items))")
    } else {
        check(false, "a double[] with an integer-looking element parses")
    }
    // 换行与控制字符原样保留：它们是数据，封装成不可信数据时再转义
    if case .string(let text)? = NT4Client.Value(typed: ["type": "string", "value": "line\nbreak\t\"quoted\""]) {
        check(text == "line\nbreak\t\"quoted\"", "a string keeps its newline, tab and quotes")
    } else {
        check(false, "a string with a newline is still a string")
    }

    // 解析：类型对不上的一律不收，不猜也不转换
    let tooLong = Array(repeating: AIJSON.double(1), count: Int(NT4Client.Value.maximumArrayElements) + 1)
    let rejected: [(AIJSON, String)] = [
        (["type": "int", "value": .double(1.5)], "int does not take 1.5"),
        (["type": "int", "value": "1"], "int does not take a string"),
        (["type": "boolean", "value": .int(1)], "boolean does not take a number"),
        (["type": "double", "value": "x"], "double does not take a string"),
        (["type": "float", "value": .double(1e300)], "float does not take what it cannot hold"),
        (["type": "string", "value": .int(1)], "string does not take a number"),
        (["type": "raw", "value": "AQID"], "raw wants {base64}"),
        (["type": "raw", "value": ["base64": "not*base64"]], "raw wants real base64"),
        (["type": "int[]", "value": [.int(1), .double(2.5)]], "int[] does not take 2.5"),
        (["type": "int[]", "value": ["1"]], "int[] does not take strings"),
        (["type": "double[]", "value": [.double(1), "x"]], "double[] does not take a string"),
        (["type": "boolean[]", "value": [.int(1)]], "boolean[] does not take numbers"),
        (["type": "double[]", "value": .double(1)], "an array type does not take a scalar"),
        (["type": "double[]", "value": [.double(1), .null]], "an array has no null elements"),
        (["type": "double[]", "value": .array(tooLong)], "an array has an element limit"),
        (["type": "string", "value": .string(String(repeating: "a", count: Int(NT4Client.Value.maximumWriteStringBytes) + 1))],
         "a string has a byte limit"),
        (["type": "number", "value": .double(1)], "an unknown type name is refused"),
        (["value": .double(1)], "the type must be written out"),
        (["type": "string[]", "value": [AIJSON.string("a"), .int(1)]], "string[] does not take numbers"),
        (["type": "string[]", "value": .array(Array(repeating: "x", count: 1025).map(AIJSON.string))],
         "string[] has its own element limit"),
    ]
    for (json, label) in rejected {
        check(NT4Client.Value(typed: json) == nil, "\(label) (\(json))")
    }

    // 线上字节：先 publish（类型串写全），再 [pubuid, ts, typeId, 数组]
    guard let fake = try? NTFakeServer() else {
        check(false, "the array-write fake server starts")
        return
    }
    let frames = NTFrameList()
    fake.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        frames.append(ntReadClientFrame(fd))
        frames.append(ntReadClientFrame(fd))
    }
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1
    let writer = NT4Client(options: quick)
    guard let array = NT4Client.Value(typed: ["type": "int[]", "value": [.int(1), .int(-2), .int(3)]]) else {
        check(false, "the int[] sample parses")
        fake.stop()
        return
    }
    do {
        try writer.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
        try writer.set(topic: "/Tuning/Gains", value: array, policy: policy)
    } catch {
        check(false, "an array write over a real connection (\(error))")
    }
    check(ntWait { frames.count >= 2 }, "an array write sends a publish frame and a value frame (\(frames.count))")
    let sent = frames.all()
    check(sent.count == 2 && sent[0]?.opcode == 0x1 && sent[1]?.opcode == 0x2,
          "publish is a text frame, the array is a binary frame")
    if sent.count == 2, let text = sent[0]?.payload, let json = try? AIJSON.decode(text) {
        check(json[0]["method"].stringValue == "publish" && json[0]["params"]["type"].stringValue == "int[]"
              && json[0]["params"]["name"].stringValue == "/Tuning/Gains",
              "the publish frame announces int[] (\(json))")
        if let binary = sent[1]?.payload, let record = try? MsgPack.unpackFirst(binary) as? [Any] {
            check(record.count == 4 && (record[2] as? Int64) == 18 && (record[3] as? [Any]).map { $0.count } == 3,
                  "the value frame is [pubuid, timestamp, typeId 18, [1, -2, 3]] (\(record))")
        } else {
            check(false, "the array value frame decodes as a msgpack array")
        }
    } else {
        check(false, "the publish frame is readable")
    }
    writer.disconnect()
    fake.stop()

    // 真实回环：每种数组都写得到服务器；同一主题换类型在客户端就被拦下
    guard let (server, host, port) = ntStartServer() else {
        check(false, "NT4Server starts for the array writes")
        return
    }
    defer { server.stop() }
    let probe = NTValueProbe()
    server.onValue = { probe.record($0, $1) }
    let client = NT4Client()
    do {
        try client.connect(host: host, port: port, policy: .headlessReadOnly)
    } catch {
        check(false, "NT4Client connects for the array writes (\(error))")
        return
    }
    defer { client.disconnect() }
    let arrayTypes = accepted.filter { $0.1.hasSuffix("[]") }
    for (json, name) in arrayTypes {
        guard let value = NT4Client.Value(typed: json) else { continue }
        let topic = "/Tuning/Array/\(name)"
        let failure = ntError { try client.set(topic: topic, value: value, policy: policy) }
        check(failure == nil, "Sim-Only writes a \(name) on loopback (got \(String(describing: failure)))")
        let mismatch: NT4Client.Value = name == "boolean[]" ? .doubleArray([1]) : .booleanArray([true])
        check(ntError { try client.set(topic: topic, value: mismatch, policy: policy) } == .invalidArgument("type_mismatch"),
              "a \(name) topic cannot change type within a connection")
    }
    check(ntWait { probe.names.count == arrayTypes.count } && probe.names.count == arrayTypes.count,
          "the server receives each array write once; the type mismatches never reach it (\(probe.names))")
}

private extension NTValueProbe {
    func value(at index: Int) -> NT4Server.NT4Value? {
        lock.lock()
        defer { lock.unlock() }
        return values.indices.contains(index) ? values[index].1 : nil
    }
}

// MARK: 假服务端

/// 只做 WebSocket 握手、按脚本回帧的假 NT4 服务端。测试用，直接走 SocketCompat 的阻塞读写。
private final class NTFakeServer: @unchecked Sendable {
    enum SetupError: Error { case failed }

    let port: UInt16
    private let fd: Int32
    private var running = true

    init() throws {
        let listener = SocketCompat.tcpSocket()
        guard listener >= 0, SocketCompat.setNonBlocking(listener), SocketCompat.setReuseAddress(listener) else {
            if listener >= 0 { SocketCompat.closeSocket(listener) }
            throw SetupError.failed
        }
        var address = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(listener, &address) == 0, SocketCompat.listenSocket(listener, backlog: 4) == 0,
              let bound = SocketCompat.localAddress(listener) else {
            SocketCompat.closeSocket(listener)
            throw SetupError.failed
        }
        fd = listener
        port = SocketCompat.port(of: bound)
    }

    /// 只接一条连接，在同一线程里跑 body。body 返回或 stop() 被调用后，连接与监听描述符都会关掉。
    func acceptOnce(_ body: @escaping (Int32) -> Void) {
        Thread.detachNewThread { [self] in
            defer { SocketCompat.closeSocket(fd) }
            while running {
                guard SocketCompat.waitReadable(fd, timeoutMs: 50) else { continue }
                let accepted = SocketCompat.acceptSocket(fd)
                guard accepted >= 0 else { continue }
                defer { SocketCompat.closeSocket(accepted) }
                SocketCompat.setBlocking(accepted)
                SocketCompat.setReceiveTimeout(accepted, seconds: 3)
                body(accepted)
                return
            }
        }
    }

    func stop() {
        running = false
    }
}

private func ntReadExact(_ fd: Int32, _ count: Int) -> Data? {
    var data = Data()
    var byte: UInt8 = 0
    while data.count < count {
        guard SocketCompat.receive(fd, &byte, 1) == 1 else { return nil }
        data.append(byte)
    }
    return data
}

private func ntHeaderValue(_ request: String, _ name: String) -> String? {
    for line in request.components(separatedBy: "\r\n").dropFirst() {
        let parts = line.split(separator: ":", maxSplits: 1)
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame {
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
    }
    return nil
}

private func ntReadHandshake(_ fd: Int32) -> (key: String, request: String)? {
    var data = Data()
    let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    while data.count < 16_384 {
        guard let next = ntReadExact(fd, 1) else { return nil }
        data.append(next)
        if data.suffix(4) == terminator {
            let text = String(decoding: data, as: UTF8.self)
            guard let key = ntHeaderValue(text, "Sec-WebSocket-Key") else { return nil }
            return (key, text)
        }
    }
    return nil
}

/// 读完握手并回应。accept 传 nil 表示按客户端的 key 算正确的值。
private func ntAcceptHandshake(_ fd: Int32, status: String = "101 Switching Protocols", accept: String? = nil,
                               includeAccept: Bool = true,
                               subprotocol: String? = NT4Server.defaultSubprotocol,
                               inspect: ((String) -> Void)? = nil) -> String? {
    guard let handshake = ntReadHandshake(fd) else { return nil }
    inspect?(handshake.request)
    var text = "HTTP/1.1 \(status)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
    if includeAccept {
        text += "Sec-WebSocket-Accept: \(accept ?? NT4Server.websocketAcceptKey(for: handshake.key))\r\n"
    }
    if let subprotocol { text += "Sec-WebSocket-Protocol: \(subprotocol)\r\n" }
    text += "\r\n"
    let data = Data(text.utf8)
    guard SocketCompat.sendData(fd, data) == data.count else { return nil }
    return handshake.key
}

/// 读客户端发来的一帧并解掩码。客户端帧不带掩码、或长度字段不完整，返回 nil。
private func ntReadClientFrame(_ fd: Int32) -> (fin: Bool, opcode: UInt8, payload: Data)? {
    guard let header = ntReadExact(fd, 2) else { return nil }
    let bytes = [UInt8](header)
    guard bytes[1] & 0x80 != 0 else { return nil }
    var length = Int(bytes[1] & 0x7F)
    if length == 126 {
        guard let extra = ntReadExact(fd, 2) else { return nil }
        length = Int(extra[extra.startIndex]) << 8 | Int(extra[extra.index(after: extra.startIndex)])
    } else if length == 127 {
        guard let extra = ntReadExact(fd, 8) else { return nil }
        var wide: UInt64 = 0
        for byte in extra { wide = wide << 8 | UInt64(byte) }
        length = Int(wide)
    }
    guard let maskData = ntReadExact(fd, 4), let payloadData = ntReadExact(fd, length) else { return nil }
    let mask = [UInt8](maskData)
    let payload = [UInt8](payloadData).enumerated().map { $0.element ^ mask[$0.offset & 3] }
    return (bytes[0] & 0x80 != 0, bytes[0] & 0x0F, Data(payload))
}

/// 服务端 → 客户端的一帧（不掩码）。
private func ntServerFrame(_ opcode: UInt8, _ payload: [UInt8] = [], fin: Bool = true) -> Data {
    var out: [UInt8] = [(fin ? 0x80 : 0) | opcode]
    if payload.count < 126 {
        out.append(UInt8(payload.count))
    } else if payload.count <= 0xFFFF {
        out.append(126)
        out.append(UInt8(payload.count >> 8))
        out.append(UInt8(payload.count & 0xFF))
    } else {
        out.append(127)
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((UInt64(payload.count) >> UInt64(shift)) & 0xFF))
        }
    }
    out.append(contentsOf: payload)
    return Data(out)
}

private func ntTextFrame(_ json: String) -> Data {
    ntServerFrame(0x1, Array(json.utf8))
}

func nt4ClientHandshakeTests() {
    var quick = NT4Client.Options()
    quick.handshakeTimeout = 0.6
    quick.connectTimeout = 1

    // 握手完成之后的坏帧由下一组测试管；这里只看握手本身
    func handshakeScenario(_ label: String, reply: @escaping (Int32) -> Void,
                           expect expected: NT4Client.Failure) {
        guard let fake = try? NTFakeServer() else {
            check(false, "\(label): fake server starts")
            return
        }
        defer { fake.stop() }
        fake.acceptOnce { fd in
            reply(fd)
            Thread.sleep(forTimeInterval: 0.3)
        }
        let client = NT4Client(options: quick)
        let failure = ntError { try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly) }
        check(failure == expected, "\(label): \(expected) (got \(String(describing: failure)))")
        check(!client.isConnected && client.lastFailure == expected, "\(label): the failure is recorded")
        if case .failed = client.state {
        } else {
            check(false, "\(label): the state is failed")
        }
    }

    handshakeScenario("wrong accept key", reply: { _ = ntAcceptHandshake($0, accept: "bm90IHRoZSByaWdodCBrZXk=") },
                      expect: .protocolError("bad_accept_key"))
    handshakeScenario("missing accept header", reply: { _ = ntAcceptHandshake($0, includeAccept: false) },
                      expect: .protocolError("bad_accept_key"))
    handshakeScenario("non-101 status", reply: { fd in
        _ = ntReadHandshake(fd)
        SocketCompat.sendData(fd, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8))
    }, expect: .protocolError("handshake_rejected"))
    handshakeScenario("subprotocol mismatch", reply: { _ = ntAcceptHandshake($0, subprotocol: "v4.0.networktables.first.wpi.edu") },
                      expect: .protocolError("subprotocol_mismatch"))
    handshakeScenario("an answer that never ends its header", reply: { fd in
        _ = ntReadHandshake(fd)
        SocketCompat.sendData(fd, Data("<html>not a websocket</html>".utf8))
    }, expect: .transport("closed_during_handshake"))
    handshakeScenario("closed after the request", reply: { fd in
        _ = ntReadHandshake(fd)
        SocketCompat.shutdownReadWrite(fd)
    }, expect: .transport("closed_during_handshake"))
    handshakeScenario("silent server", reply: { _ in Thread.sleep(forTimeInterval: 2) }, expect: .timeout("handshake"))
}

func nt4ClientFrameTests() {
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1

    func badFrame(_ label: String, _ frame: Data, _ failure: NT4Client.Failure, reason: String) {
        guard let fake = try? NTFakeServer() else {
            check(false, "\(label): fake server starts")
            return
        }
        defer { fake.stop() }
        fake.acceptOnce { fd in
            _ = ntAcceptHandshake(fd)
            SocketCompat.sendData(fd, frame)
            Thread.sleep(forTimeInterval: 0.4)
        }
        let client = NT4Client(options: quick)
        do {
            try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
        } catch {
            check(false, "\(label): the handshake succeeds first (\(error))")
            return
        }
        let ended = ntWait { if case .failed = client.state { return true }; return false }
        check(ended && client.lastFailure == failure, "\(label): reports \(failure) (got \(String(describing: client.lastFailure)))")
        if case .failed(let why) = client.state {
            check(why == reason, "\(label): reason is \(reason) (got \(why))")
        } else {
            check(false, "\(label): the state is failed")
        }
        check(!client.isConnected, "\(label): the connection is closed")
    }

    // 坏帧一律断开：RFC 6455 的硬性规定与单帧上限
    badFrame("masked server frame", Data([0x81, 0x81, 0, 0, 0, 0, 0x7B]), .protocolError("server_frame_masked"), reason: "server_frame_masked")
    badFrame("reserved bits set", Data([0xC1, 0x00]), .protocolError("reserved_bits_set"), reason: "reserved_bits_set")
    badFrame("64-bit length far beyond the limit", Data([0x82, 0x7F, 0x00, 0x10, 0, 0, 0, 0, 0, 0]),
             .frameTooLarge(1 << 52), reason: "frame_too_large")
    badFrame("64-bit length just beyond 1 MiB", Data([0x82, 0x7F, 0, 0, 0, 0, 0, 0x10, 0x00, 0x01]),
             .frameTooLarge((1 << 20) + 1), reason: "frame_too_large")
    badFrame("length that overflows Int64", Data([0x82, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]),
             .frameTooLarge(UInt64.max), reason: "frame_too_large")
    badFrame("control frame longer than 125 bytes", Data([0x89, 0x7E, 0x00, 0x7E]), .protocolError("bad_control_frame"), reason: "bad_control_frame")
    badFrame("fragmented control frame", Data([0x08, 0x00]), .protocolError("bad_control_frame"), reason: "bad_control_frame")
    badFrame("reserved opcode", Data([0x83, 0x00]), .protocolError("unknown_opcode"), reason: "unknown_opcode")
    badFrame("continuation without a fragment", Data([0x80, 0x01, 0x7B]), .protocolError("continuation_without_fragment"),
             reason: "continuation_without_fragment")
    badFrame("new data frame inside a fragment", Data([0x01, 0x01, 0x7B, 0x81, 0x00]), .protocolError("data_frame_inside_fragment"),
             reason: "data_frame_inside_fragment")

    // 好帧：分片重组、ping/pong、两种二进制写法、各类型取值、拼接的多段、对端关闭
    guard let fake = try? NTFakeServer() else {
        check(false, "good-frame fake server starts")
        return
    }
    let pongBox = NTFrameBox()
    let closeBox = NTFrameBox()
    fake.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        // 公告拆成两片：文本帧不带 FIN，续帧带 FIN
        let announceText = "[{\"method\":\"announce\",\"params\":{\"name\":\"/Std\",\"id\":1,\"type\":\"double\"}},"
            + "{\"method\":\"announce\",\"params\":{\"name\":\"/Frag\",\"id\":3,\"type\":\"double\"}}]"
        let announce = Array(announceText.utf8)
        SocketCompat.sendData(fd, ntServerFrame(0x1, Array(announce[0..<40]), fin: false))
        SocketCompat.sendData(fd, ntServerFrame(0x0, Array(announce[40...]), fin: true))
        // ping → 客户端必须回 pong
        SocketCompat.sendData(fd, ntServerFrame(0x9, Array("hi".utf8)))
        pongBox.store(ntReadClientFrame(fd))
        // 一次发三种写法、多种类型，并且两段拼在同一帧里
        var binary = MsgPack.pack([[Int64(1000)], [Int(1), 2.5]] as [Any])
        binary.append(MsgPack.pack([Int(1), Int(2000), 3.5] as [Any]))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](binary)))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](MsgPack.pack([Int(1), Int(3000), Int(1), 4.5] as [Any]))))
        // float32（0xCA）、int64、bool、string、raw
        SocketCompat.sendData(fd, ntServerFrame(0x2, [0x93, 0x01, 0x00, 0xCA, 0x40, 0x30, 0x00, 0x00]))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](MsgPack.pack([Int(1), Int(4), Int(2), Int64(-9)] as [Any]))))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](MsgPack.pack([Int(1), Int(5), Int(0), true] as [Any]))))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](MsgPack.pack([Int(1), Int(6), Int(4), "tag"] as [Any]))))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [0x94, 0x01, 0x07, 0x05, 0xC4, 0x02, 0x09, 0x08]))
        // 垃圾帧（不是数组）要被跳过而不是断开
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](MsgPack.pack("just a string"))))
        // 对端关闭：客户端回一个 close 帧再断开
        Thread.sleep(forTimeInterval: 0.4)
        SocketCompat.sendData(fd, ntServerFrame(0x8))
        closeBox.store(ntReadClientFrame(fd))
    }
    defer { fake.stop() }
    let client = NT4Client(options: quick)
    let seen = NTSeenSamples()
    do {
        try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
    } catch {
        check(false, "connects to the good-frame fake server (\(error))")
        return
    }
    let observer = client.addObserver { seen.append($0) }
    defer { client.removeObserver(observer) }
    check(ntWait { seen.count >= 7 }, "the good frames produce samples while the connection is open (\(seen.count))")
    let liveTopics = client.listTopics().map(\.name)
    let latest = client.get(topic: "/Std")?.value
    check(liveTopics == ["/Frag", "/Std"], "fragmented announcements are reassembled (\(liveTopics))")
    // 同一个主题连发多帧，留下的是最后一帧（这里最后发的是 raw）
    check(latest == .raw(Data([9, 8])) && seen.all().last(where: { $0.topicName == "/Std" })?.value == latest,
          "the latest value per topic is kept while connected (\(String(describing: latest)))")
    check(ntWait { if case .disconnected = client.state { return true }; return false }, "the client disconnects when the server closes")
    check(ntWait { pongBox.load() != nil }, "the fake server receives the pong")
    let pong = pongBox.load()
    check(pong?.opcode == 0xA && pong?.payload == Data("hi".utf8), "a ping is answered with a masked pong carrying the same payload (\(String(describing: pong?.opcode)))")
    check(ntWait { closeBox.load() != nil }, "the fake server receives the close reply")
    let closeReply = closeBox.load()
    check(closeReply?.opcode == 0x8, "the client answers a close frame with a close frame (\(String(describing: closeReply?.opcode)))")

    let samples = seen.all()
    let values = samples.map(\.value)
    check(values.contains(.double(2.5)) && values.contains(.double(3.5)) && values.contains(.double(4.5)),
          "standard and DS-style binary records both decode (\(values.count) samples)")
    check(values.contains(.float(2.75)) && values.contains(.int(-9)) && values.contains(.boolean(true))
          && values.contains(.string("tag")) && values.contains(.raw(Data([9, 8]))),
          "float32, int64, bool, string and raw values decode")
    if let standard = samples.first(where: { $0.value == .double(2.5) }) {
        check(standard.topicName == "/Std" && standard.timestampMicros == 1000, "a [ts] record sets the timestamp for the values after it (\(standard.json))")
    }
    if let forwarded = samples.first(where: { $0.value == .double(3.5) }) {
        check(forwarded.timestampMicros == 2000, "a DS-style record carries its own timestamp (\(forwarded.timestampMicros))")
    }
    check(client.listTopics().isEmpty && client.get(topic: "/Std") == nil && client.drainSamples().isEmpty,
          "a disconnect drops cached topics and values, so nothing stale is mistaken for live")
    check(values.allSatisfy { if case .string(let text) = $0 { return text == "tag" }; return true }, "a non-array msgpack value is skipped, not decoded")
}

/// 跨线程交接一帧。
private final class NTFrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: (fin: Bool, opcode: UInt8, payload: Data)?
    func store(_ value: (fin: Bool, opcode: UInt8, payload: Data)?) {
        lock.lock()
        frame = value
        lock.unlock()
    }
    func load() -> (fin: Bool, opcode: UInt8, payload: Data)? {
        lock.lock()
        defer { lock.unlock() }
        return frame
    }
}

// MARK: 握手请求行

/// 跨线程交接一段文本。
private final class NTTextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func store(_ value: String) {
        lock.lock()
        text = value
        lock.unlock()
    }
    func load() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

func nt4ClientRequestLineTests() {
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1

    /// 用给定的客户端名连一次（nil 取默认），带回握手请求原文与服务端端口。
    func requestFrom(name: String?) -> (request: String, port: UInt16)? {
        var options = quick
        if let name { options.clientName = name }
        guard let fake = try? NTFakeServer() else {
            check(false, "a fake server starts for the request line")
            return nil
        }
        let box = NTTextBox()
        fake.acceptOnce { fd in
            _ = ntAcceptHandshake(fd, inspect: { box.store($0) })
            Thread.sleep(forTimeInterval: 0.3)
        }
        defer { fake.stop() }
        let client = NT4Client(options: options)
        do {
            try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
        } catch {
            check(false, "the handshake with client name \(name.debugDescription) succeeds (\(error))")
            return nil
        }
        guard let request = box.load() else {
            check(false, "the handshake request is captured")
            return nil
        }
        client.disconnect()
        return (request, fake.port)
    }
    func firstLine(_ request: String) -> String { request.components(separatedBy: "\r\n").first ?? "" }

    // 默认名：工具名加进程号。NT4 的握手路径是 /nt/<客户端名>，只有 /nt 的话 ntcore 会拒绝
    if let defaults = requestFrom(name: nil) {
        let line = firstLine(defaults.request)
        check(line.range(of: #"^GET /nt/MatchSticks-AI-CLI-[0-9]+ HTTP/1\.1$"#, options: .regularExpression) != nil,
              "the default request line is GET /nt/MatchSticks-AI-CLI-<pid> HTTP/1.1 (\(line))")
        check(ntHeaderValue(defaults.request, "Host") == "127.0.0.1:\(defaults.port)",
              "the Host header still names the address that was dialed (\(ntHeaderValue(defaults.request, "Host") ?? ""))")
    }
    if let custom = requestFrom(name: "Pit-AI.tool_1") {
        check(firstLine(custom.request) == "GET /nt/Pit-AI.tool_1 HTTP/1.1",
              "a configured client name goes into the request line (\(firstLine(custom.request)))")
    }
    let longest = String(repeating: "a", count: 128)
    if let edge = requestFrom(name: longest) {
        check(firstLine(edge.request) == "GET /nt/\(longest) HTTP/1.1", "a 128-byte client name is accepted")
    }

    // 不安全的名字在拨号之前就被拒：@、空白、控制字符（换行能往请求里塞头）、路径里要转义的字符、
    // 只有点与横线的路径片段、非 ASCII，以及超长的名字
    let rejected = ["", " ", "a b", "a\tb", "a@host", "Client#12@box", "a/b", "a?b", "a#b", "a%20b", "a+b", "a\\b",
                    "a\r\nX-Injected: 1", "a\u{0}b", "a\u{7F}", "a\u{1B}[31m", ".", "..", "...", "-", "_", "-._",
                    "名字", "caf\u{E9}", String(repeating: "a", count: 129)]
    for name in rejected {
        var options = quick
        options.clientName = name
        let client = NT4Client(options: options)
        let failure = ntError { try client.connect(host: "127.0.0.1", port: 1, policy: .headlessReadOnly) }
        check(failure == .invalidArgument("invalid_client_name") && client.state == .disconnected,
              "\(name.debugDescription) is refused before dialing (got \(String(describing: failure)))")
    }
}

// MARK: 二进制帧的边界

func nt4ClientBinaryBoundaryTests() {
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1

    // 对端可能发来的坏负载（#158）。每一条单独成一帧，后面跟一条合法记录：坏的那条被跳过，合法的照常处理
    let hostile: [(label: String, payload: [UInt8])] = [
        ("the issue's [0x82, 0x01, 0x90]", [0x82, 0x01, 0x90]),
        ("an empty fixarray", [0x90]),
        ("an empty array16", [0xDC, 0x00, 0x00]),
        ("an empty array32", [0xDD, 0x00, 0x00, 0x00, 0x00]),
        ("an array holding one empty array", [0x91, 0x90]),
        ("two empty arrays", [0x92, 0x90, 0x90]),
        ("an array whose first element is an array and whose inner array has three elements", [0x92, 0x93, 0x01, 0x02, 0x03, 0x01]),
        ("an array16 header cut short", [0xDC, 0x00]),
        ("an array16 that declares more elements than it carries", [0xDC, 0x00, 0x05, 0x01]),
        ("an array32 that declares four billion elements and carries one", [0xDD, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]),
        ("a str8 that declares 255 bytes and carries one", [0xD9, 0xFF, 0x41]),
        ("a str32 that declares two gigabytes and carries one", [0xDB, 0x7F, 0xFF, 0xFF, 0xFF, 0x41]),
        ("a str32 with the largest length", [0xDB, 0xFF, 0xFF, 0xFF, 0xFF]),
        ("the undefined mark 0xC1", [0xC1]),
        ("a double cut short", [0xCB, 0x00]),
        ("twenty levels of nesting", Array(repeating: 0x91, count: 20) + [0x00]),
        ("a [ts] whose timestamp is a string", [0x91, 0xA1, 0x78]),
        ("a negative topic id", [0x92, 0x91, 0x05, 0x92, 0xE0, 0x01]),
        ("a topic id above Int64.max", [0x92, 0x91, 0x06, 0x92, 0xCF] + Array(repeating: 0xFF, count: 8) + [0x01]),
        ("a topic id that is a string", [0x92, 0x91, 0x06, 0x92, 0xA1, 0x78, 0x01]),
        ("a value that is an array", [0x92, 0x91, 0x07, 0x92, 0x01, 0x90]),
        ("a DS-style record whose topic id is a string", [0x93, 0xA1, 0x78, 0x01, 0x02]),
        ("a DS-style record whose value is an array", [0x94, 0x01, 0x02, 0x01, 0x90]),
    ]
    // 合法记录：[ts] 之后跟 [topicId, value]，取值与时间戳都用序号，方便逐条对照
    func legal(_ index: Int) -> [UInt8] {
        [UInt8](MsgPack.pack([[Int64(index)], [Int(1), Double(index)]] as [Any]))
    }
    guard let fake = try? NTFakeServer() else {
        check(false, "a fake server starts for the binary boundary cases")
        return
    }
    // 发完之后由用例决定何时关闭：用例先确认连接还开着，再放服务端去关
    let release = AITestFlag()
    fake.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        SocketCompat.sendData(fd, ntTextFrame("[{\"method\":\"announce\",\"params\":{\"name\":\"/Std\",\"id\":1,\"type\":\"double\"}}]"))
        for (index, item) in hostile.enumerated() {
            SocketCompat.sendData(fd, ntServerFrame(0x2, item.payload))
            SocketCompat.sendData(fd, ntServerFrame(0x2, legal(index + 1)))
        }
        SocketCompat.sendData(fd, ntServerFrame(0x2, []))
        // 同一帧里空数组夹在合法记录之间：它只占掉自己那一个字节，同一帧里前后的记录照常处理
        var withEmpty: [UInt8] = [0x90]
        withEmpty += legal(hostile.count + 1)
        withEmpty += [0xDC, 0x00, 0x00]
        withEmpty += legal(hostile.count + 2)
        SocketCompat.sendData(fd, ntServerFrame(0x2, withEmpty))
        // 顶层数组里夹着一个空数组：它后面的记录不受影响
        SocketCompat.sendData(fd, ntServerFrame(0x2, [0x93, 0x91, 0x01, 0x90, 0x92, 0x01, 0xCB,
                                                      0x3F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        // 0x82 是两个键值对的 map（不是数组）：它被截断了，长度定不下来，这一帧剩下的部分全部忽略。
        // 这是有意的安全忽略：后面的帧不受影响，见下一条
        var withTruncated: [UInt8] = legal(hostile.count + 3)
        withTruncated += [0x82, 0x01, 0x90]
        withTruncated += legal(hostile.count + 4)
        SocketCompat.sendData(fd, ntServerFrame(0x2, withTruncated))
        // 用例最多给 5 秒；之后无论如何都关，不让用例挂死
        let deadline = Date().addingTimeInterval(5)
        while !release.isSet, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        SocketCompat.sendData(fd, ntServerFrame(0x8))
    }
    defer { fake.stop() }
    let client = NT4Client(options: quick)
    let seen = NTSeenSamples()
    do {
        try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
    } catch {
        check(false, "connects to the boundary fake server (\(error))")
        return
    }
    let observer = client.addObserver { seen.append($0) }
    defer { client.removeObserver(observer) }
    // 按发送顺序：逐帧的 1…23，同一帧里夹着空数组的 24 与 25，时间戳为 1 的 1.5，截断的 map 之前的 26
    let expected = (1...(hostile.count + 2)).map { NT4Client.Value.double(Double($0)) } + [.double(1.5)]
        + [.double(Double(hostile.count + 3))]
    let arrived = ntWait { seen.count >= expected.count }
    check(arrived, "every legal record is processed (\(seen.count) of \(expected.count))")
    check(seen.all().map(\.value) == expected,
          "the hostile payloads produce no samples, the truncated map only costs its own frame, and the legal ones keep their order (\(seen.all().map(\.value)))")
    check(seen.all().map(\.timestampMicros) == Array(Int64(1)...Int64(hostile.count + 2)) + [1]
          + [Int64(hostile.count + 3)],
          "each legal record carries the timestamp announced before it (\(seen.all().map(\.timestampMicros)))")
    check(seen.all().allSatisfy { $0.topicName == "/Std" }, "the samples are attributed to the announced topic")
    check(client.isConnected, "the connection stays open through every hostile payload")
    release.raise()
    check(ntWait { if case .disconnected = client.state { return true }; return false },
          "the client ends with the server's close, not with a failure")
    check(client.lastFailure == nil, "no hostile payload is recorded as a failure (\(String(describing: client.lastFailure)))")
}

// MARK: #207：0xCA 是纯 float[]，不能先被 double[] 分支接走

func nt4ClientFloatArrayTests() {
    let extended16 = [UInt8](ntTextFrame(String(repeating: "x", count: 200)))
    let extended64 = [UInt8](ntServerFrame(0x2, Array(repeating: 0, count: 70_000)))
    check(extended16[1] == 126 && extended64[1] == 127,
          "#231: extended server frames carry their length without setting the MASK bit")
    guard let fake = try? NTFakeServer() else {
        check(false, "the float-array fake server starts")
        return
    }
    let release = AITestFlag()
    fake.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        let announcements = "[{\"method\":\"announce\",\"params\":{\"name\":\"/Floats\",\"id\":7,\"type\":\"float[]\"}},"
            + "{\"method\":\"announce\",\"params\":{\"name\":\"/Doubles\",\"id\":8,\"type\":\"double[]\"}}]"
        SocketCompat.sendData(fd, ntTextFrame(announcements))
        let floats = MsgPack.pack([Int(7), Int(1), Int(19), [Float(1.25), Float(-2.5)]] as [Any])
        let doubles = MsgPack.pack([Int(8), Int(2), Int(17), [Double(3.5), Double(-4)]] as [Any])
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](floats)))
        SocketCompat.sendData(fd, ntServerFrame(0x2, [UInt8](doubles)))
        while !release.isSet { Thread.sleep(forTimeInterval: 0.01) }
    }
    var options = NT4Client.Options()
    options.subscribeOnConnect = [""]
    let client = NT4Client(options: options)
    do {
        try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
    } catch {
        check(false, "the float-array client connects (\(error))")
        fake.stop()
        release.raise()
        return
    }
    check(ntWait { client.get(topic: "/Floats") != nil && client.get(topic: "/Doubles") != nil },
          "the float32 and float64 arrays arrive")
    check(client.get(topic: "/Floats")?.value == .floatArray([1.25, -2.5]),
          "pure 0xCA elements decode as float[] (\(String(describing: client.get(topic: "/Floats")?.value)))")
    check(client.get(topic: "/Doubles")?.value == .doubleArray([3.5, -4]),
          "0xCB elements remain a distinct double[]")
    client.disconnect()
    release.raise()
    fake.stop()
}

// MARK: 客户端发出的字节

func nt4ClientWireTests() {
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1

    // 订阅帧：掩码位、掩码密钥、解出来是合法的 subscribe
    var subscribing = quick
    subscribing.subscribeOnConnect = ["/SmartDashboard/"]
    guard let fake = try? NTFakeServer() else {
        check(false, "wire fake server starts")
        return
    }
    let frames = NTFrameList()
    fake.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        for _ in 0..<3 { frames.append(ntReadClientFrame(fd)) }
    }
    let client = NT4Client(options: subscribing)
    do {
        try client.connect(host: "127.0.0.1", port: fake.port, policy: .headlessReadOnly)
        try client.subscribe(prefixes: ["/Tuning/"], policy: .headlessReadOnly)
        try client.unsubscribe(prefixes: ["/SmartDashboard/"])
    } catch {
        check(false, "subscribe and unsubscribe over a real connection (\(error))")
    }
    check(ntWait { frames.count >= 3 }, "three client frames reach the server (\(frames.count))")
    let sent = frames.all()
    check(sent.allSatisfy { $0?.fin == true && $0?.opcode == 0x1 }, "client frames are complete text frames")
    let methods = sent.compactMap { frame -> String? in
        guard let payload = frame?.payload else { return nil }
        let json = try? AIJSON.decode(payload)
        return json?[0]["method"].stringValue
    }
    check(methods == ["subscribe", "subscribe", "unsubscribe"], "the frames are subscribe, subscribe, unsubscribe in order (\(methods))")
    if sent.count == 3, let first = sent[0]?.payload, let decoded = try? AIJSON.decode(first) {
        let params = decoded[0]["params"]
        check(params["topics"].arrayValue?.count == 1 && params["topics"][0].stringValue == "/SmartDashboard/"
              && (params["subuid"].intValue ?? 0) >= 1,
              "the automatic subscription names the prefix and a subuid (\(decoded))")
    } else {
        check(false, "the automatic subscription frame is readable")
    }
    client.disconnect()
    fake.stop()

    // 写入帧：先 publish（文本），再 [pubuid, ts, typeId, value]（二进制），都带掩码
    guard let writer = try? NTFakeServer() else {
        check(false, "write fake server starts")
        return
    }
    let written = NTFrameList()
    writer.acceptOnce { fd in
        _ = ntAcceptHandshake(fd)
        written.append(ntReadClientFrame(fd))
        written.append(ntReadClientFrame(fd))
    }
    let setter = NT4Client(options: quick)
    do {
        try setter.connect(host: "127.0.0.1", port: writer.port, policy: .headlessReadOnly)
        try setter.set(topic: "/Tuning/X", value: .double(42.5), policy: .preset(.simOnly))
    } catch {
        check(false, "a write under Sim-Only (\(error))")
    }
    check(ntWait { written.count >= 2 }, "a write sends a publish frame and a value frame (\(written.count))")
    let publishFrames = written.all()
    check(publishFrames.count == 2 && publishFrames[0]?.opcode == 0x1 && publishFrames[1]?.opcode == 0x2,
          "publish is a text frame, the value is a binary frame")
    if publishFrames.count == 2, let text = publishFrames[0]?.payload, let json = try? AIJSON.decode(text) {
        let params = json[0]["params"]
        check(json[0]["method"].stringValue == "publish" && params["name"].stringValue == "/Tuning/X"
              && params["type"].stringValue == "double" && (params["pubuid"].intValue ?? 0) >= 1,
              "the publish frame names the topic, the type and the pubuid (\(json))")
        if let binary = publishFrames[1]?.payload, let record = try? MsgPack.unpackFirst(binary) as? [Any] {
            check(record.count == 4 && (record[0] as? Int64) == params["pubuid"].intValue
                  && (record[2] as? Int64) == 1 && (record[3] as? Double) == 42.5,
                  "the value frame is [pubuid, timestamp, typeId, value] (\(record))")
        } else {
            check(false, "the value frame decodes as a msgpack array")
        }
    } else {
        check(false, "the publish frame is readable")
    }
    setter.disconnect()
    writer.stop()

    // 客户端帧的构造：字节级对照 RFC 6455（掩码位、扩展长度、负载按掩码异或）
    let masked = NT4Client.maskedClientFrame(opcode: 0x1, payload: Data("Hello".utf8), mask: [0x37, 0xFA, 0x21, 0x3D])
    check([UInt8](masked) == [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58],
          "a masked frame matches the RFC 6455 sample (\(Array(masked).map { String($0, radix: 16) }))")
    let extended = [UInt8](NT4Client.maskedClientFrame(opcode: 0x2, payload: Data(repeating: 0x41, count: 300), mask: [0, 0, 0, 0]))
    check(extended[0] == 0x82 && extended[1] == 0xFE && extended[2] == 0x01 && extended[3] == 0x2C && extended.count == 300 + 8,
          "payloads of 126 bytes or more use the 16-bit length")
    let huge = [UInt8](NT4Client.maskedClientFrame(opcode: 0x2, payload: Data(repeating: 0, count: 70_000), mask: [0, 0, 0, 0]))
    check(huge[0] == 0x82 && huge[1] == 0xFF && Array(huge[2..<10]) == [0, 0, 0, 0, 0, 0x01, 0x11, 0x70],
          "payloads above 65535 bytes use the 64-bit length (\(Array(huge[1..<10]).map { String($0, radix: 16) }))")
}

private final class NTFrameList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(fin: Bool, opcode: UInt8, payload: Data)?] = []
    func append(_ frame: (fin: Bool, opcode: UInt8, payload: Data)?) {
        lock.lock()
        items.append(frame)
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }
    func all() -> [(fin: Bool, opcode: UInt8, payload: Data)?] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

// MARK: 目标与连接失败

func nt4ClientTargetTests() {
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1

    func fails(_ label: String, host: String, port: UInt16 = 5810, policy: AIPolicy = .headlessReadOnly,
               _ expected: NT4Client.Failure) {
        let client = NT4Client(options: quick)
        let failure = ntError { try client.connect(host: host, port: port, policy: policy) }
        check(failure == expected, "\(label): \(expected) (got \(String(describing: failure)))")
        check(!client.isConnected, "\(label): leaves the client disconnected")
    }

    fails("IPv6 loopback", host: "::1", .invalidArgument("ipv6_not_supported"))
    // 策略层认 ::1 是回环，拨号这一层暂时只拨 IPv4：带方括号的写法也是同一个原因（#160）
    fails("a bracketed IPv6 loopback", host: "[::1]", .invalidArgument("ipv6_not_supported"))
    // 带前导零的字面量不算回环：按没核实的目标对待，只读策略下拒掉，不拨
    fails("a zero-padded loopback literal", host: "127.0.0.01",
          .denied(AIDenial(code: .deniedByPolicy, reason: "real_robot_not_allowed", missing: "allowRealRobot")))
    fails("a DNS name", host: "example.com", .invalidArgument("hostname_not_supported"))
    fails("a loopback-looking name", host: "localhost.evil.example", .invalidArgument("hostname_not_supported"))
    fails("an empty host", host: "", .invalidArgument("hostname_not_supported"))
    fails("port zero", host: "127.0.0.1", port: 0, .invalidArgument("invalid_port"))
    fails("a real address under the read-only policy", host: "10.11.12.13",
          .denied(AIDenial(code: .deniedByPolicy, reason: "real_robot_not_allowed", missing: "allowRealRobot")))
    fails("a real address under Sim-Only", host: "10.11.12.13", policy: .preset(.simOnly),
          .denied(AIDenial(code: .deniedByPolicy, reason: "sim_only_forces_loopback", missing: "simOnly")))
    fails("anything while Off", host: "127.0.0.1", policy: .default,
          .denied(AIDenial(code: .deniedByPolicy, reason: "ai_interface_off", missing: "level")))

    // 没人监听的回环端口：连接被拒，不是超时
    let probe = SocketCompat.tcpSocket()
    var address = SocketCompat.loopbackAddress(port: 0)
    var closedPort: UInt16 = 0
    if probe >= 0, SocketCompat.bindSocket(probe, &address) == 0, let bound = SocketCompat.localAddress(probe) {
        closedPort = SocketCompat.port(of: bound)
    }
    if probe >= 0 { SocketCompat.closeSocket(probe) }
    check(closedPort != 0, "finds a free loopback port")
    if closedPort != 0 {
        // 这里验的是「连接被拒」这一类分类，不是操作系统的时延。Windows 的 TCP 收到 RST 后会先重发 SYN，
        // 约 2 秒才报拒绝，截止时间得给得比它长，否则 1 秒的截止只能等到超时
        var patient = quick
        #if os(Windows)
        patient.connectTimeout = 5
        #endif
        let client = NT4Client(options: patient)
        let failure = ntError { try client.connect(host: "127.0.0.1", port: closedPort, policy: .headlessReadOnly) }
        check(failure == .transport("connection_refused"),
              "a closed loopback port: transport(\"connection_refused\") (got \(String(describing: failure)))")
        check(!client.isConnected, "a closed loopback port: leaves the client disconnected")
    }

    // 连上之后重复 connect 被拒，状态不被破坏
    guard let (server, host, port) = ntStartServer() else {
        check(false, "NT4Server starts for the reconnect test")
        return
    }
    defer { server.stop() }
    let client = NT4Client(options: quick)
    do {
        try client.connect(host: host, port: port, policy: .headlessReadOnly)
        let again = ntError { try client.connect(host: host, port: port, policy: .headlessReadOnly) }
        check(again == .alreadyConnected && client.isConnected, "a second connect on a live client is refused (\(String(describing: again)))")
        client.disconnect()
    } catch {
        check(false, "NT4Client connects (\(error))")
    }

    // 状态回调：connecting → connected → disconnected
    let states = NTStateLog()
    let watched = NT4Client(options: quick)
    watched.onStateChange = { states.append($0) }
    do {
        try watched.connect(host: host, port: port, policy: .headlessReadOnly)
        watched.disconnect()
    } catch {
        check(false, "NT4Client connects for the state callback test (\(error))")
    }
    check(ntWait { states.all().count >= 3 } && states.all().first == .connecting
          && states.all().dropFirst().first?.isConnectedState == true && states.all().last == .disconnected,
          "state changes are reported in order (\(states.all().map { $0.summary }))")
}

private extension NT4Client.State {
    var isConnectedState: Bool {
        if case .connected = self { return true }
        return false
    }
}

private final class NTStateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [NT4Client.State] = []
    func append(_ state: NT4Client.State) {
        lock.lock()
        items.append(state)
        lock.unlock()
    }
    func all() -> [NT4Client.State] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

// MARK: 描述符不泄漏

func nt4ClientDescriptorLeakTests() {
    #if !os(Windows)
    guard let (server, host, port) = ntStartServer() else {
        check(false, "NT4Server starts for the descriptor test")
        return
    }
    defer { server.stop() }
    let before = ntOpenDescriptorCount()
    check(before >= 0, "reads the open descriptor count")
    var quick = NT4Client.Options()
    quick.connectTimeout = 1
    quick.handshakeTimeout = 1
    for round in 0..<25 {
        let client = NT4Client(options: quick)
        do {
            try client.connect(host: host, port: port, policy: .headlessReadOnly)
            client.disconnect()
        } catch {
            check(false, "connect/disconnect round \(round) (\(error))")
            return
        }
    }
    check(ntWait { server.connectionCount == 0 }, "the server sees every client leave")
    Thread.sleep(forTimeInterval: 0.3)
    let after = ntOpenDescriptorCount()
    check(after <= before + 2, "25 connect/disconnect rounds do not leak descriptors (before \(before), after \(after))")
    // 连接失败与坏握手走的是另一条清理路径
    let probe = SocketCompat.tcpSocket()
    var address = SocketCompat.loopbackAddress(port: 0)
    var closedPort: UInt16 = 0
    if probe >= 0, SocketCompat.bindSocket(probe, &address) == 0, let bound = SocketCompat.localAddress(probe) {
        closedPort = SocketCompat.port(of: bound)
    }
    if probe >= 0 { SocketCompat.closeSocket(probe) }
    let baseline = after
    for _ in 0..<25 {
        let client = NT4Client(options: quick)
        _ = ntError { try client.connect(host: "127.0.0.1", port: closedPort, policy: .headlessReadOnly) }
    }
    Thread.sleep(forTimeInterval: 0.2)
    check(ntOpenDescriptorCount() <= baseline + 2, "25 refused connections do not leak descriptors")
    #endif
}

private func ntOpenDescriptorCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd"))?.count ?? -1
}

