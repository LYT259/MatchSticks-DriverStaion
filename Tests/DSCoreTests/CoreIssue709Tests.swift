import Foundation
import DSCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// MARK: - Issue #709 核心缺陷与优化回归测试

// MARK: 1. WPILog 截断头拒绝与 3-bit tsLen 掩码

func wpiLogHeaderAndTimestampMaskTests() {
    // 6..11 字节截断头不得静默返回空文件，必须抛 .truncated
    let fullHeader = Data("WPILOG".utf8) + Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
    for length in 6...11 {
        let truncated = Data(fullHeader.prefix(length))
        do {
            _ = try WPILogFile(data: truncated)
            check(false, "WPILog：\(length) 字节截断头应抛出 .truncated")
        } catch let error as WPILogDecodeError {
            check(error == .truncated, "WPILog：\(length) 字节截断头抛出 .truncated（实际 \(error)）")
        } catch {
            check(false, "WPILog：\(length) 字节截断头抛出非预期错误 \(error)")
        }
    }

    // 声明 extraSize=8 但只提供 3 字节额外头 → 必须抛 .truncated
    let truncatedExtra = Data("WPILOG".utf8) + Data([0x00, 0x01, 0x08, 0x00, 0x00, 0x00, 0xAA, 0xBB, 0xCC])
    do {
        _ = try WPILogFile(data: truncatedExtra)
        check(false, "WPILog：截断 extraHeader 应抛出 .truncated")
    } catch let error as WPILogDecodeError {
        check(error == .truncated, "WPILog：截断 extraHeader 抛出 .truncated（实际 \(error)）")
    } catch {
        check(false, "WPILog：截断 extraHeader 抛出非预期错误 \(error)")
    }

    // 合法空文件（完整 12 字节头、extraSize=0）照常解析
    do {
        let empty = try WPILogFile(data: fullHeader)
        check(empty.records.isEmpty && empty.extraHeader.isEmpty, "WPILog：完整 12 字节空文件正常解析")
    } catch {
        check(false, "WPILog：完整 12 字节空文件解析失败：\(error)")
    }

    // headerLenByte 的 bit 7 为保留位，tsLen 只占 bits 4-6（3 bit，1–8 字节）。
    // 构造 headerLenByte = 0x80（bit7=1, tsLen=1, payloadLen=1, entryLen=1）：
    // 旧实现读 4 bit 会得到 tsLen=9 并直接截断失败，修复后应正确解出 1 字节时间戳 0x2A。
    var record = fullHeader
    record.append(0x80) // bit7=1, tsLen=1, payloadLen=1, entryLen=1
    record.append(0x01) // entry = 1
    record.append(0x01) // payloadSize = 1
    record.append(0x2A) // timestamp = 42 us
    record.append(0x01) // payload = [1]
    do {
        let parsed = try WPILogFile(data: record)
        check(parsed.records.count == 1 && parsed.records[0].entry == 1
              && parsed.records[0].timestampUs == 42 && parsed.records[0].payload == Data([0x01]),
              "WPILog：headerLenByte 置 bit7 时仍按 3-bit tsLen 解码（实得 \(parsed.records)）")
    } catch {
        check(false, "WPILog：headerLenByte 置 bit7 时解码失败：\(error)")
    }

    // 8 字节大时间戳（tsLen=8，bits 4-6 = 7 → 0x70）不溢出且逐字节保真
    var largeTS = fullHeader
    let tsValue: Int64 = 0x0102_0304_0506_0708
    largeTS.append(0x70) // tsLen=8, payloadLen=1, entryLen=1
    largeTS.append(0x02) // entry = 2
    largeTS.append(0x01) // payloadSize = 1
    var raw = UInt64(bitPattern: tsValue)
    for _ in 0..<8 {
        largeTS.append(UInt8(raw & 0xFF))
        raw >>= 8
    }
    largeTS.append(0xFF)
    do {
        let parsed = try WPILogFile(data: largeTS)
        check(parsed.records.count == 1 && parsed.records[0].timestampUs == tsValue,
              "WPILog：8 字节时间戳无溢出完整解码（实得 \(parsed.records.first?.timestampUs ?? -1)）")
    } catch {
        check(false, "WPILog：8 字节时间戳解码失败：\(error)")
    }
}

// MARK: 2. NICodec.controlPacket 预估容量直接编码一致性

func niControlPacketDirectEncodeTests() {
    var control = ControlWord()
    control.enabled = true
    control.fmsAttached = true
    control.mode = .autonomous
    let request = RequestWord(rebootRoboRIO: false, restartCode: true)
    let sticks: [JoystickData] = [
        JoystickData(axes: [1.0, -1.0, 0.0, 0.5, -0.5, 0.25], buttonCount: 16, buttons: 0xA55A, povs: [0, 180]),
        JoystickData(axes: [0.33], buttonCount: 70, buttons: UInt64.max, povs: [90, -1]),
        JoystickData(),
        JoystickData(axes: Array(repeating: 0.5, count: 300), buttonCount: 8, buttons: 0xFF, povs: Array(repeating: 270, count: 200)),
        JoystickData(axes: [-0.75, 0.75], buttonCount: 12, buttons: (1 << 0) | (1 << 11), povs: [45]),
        JoystickData(),
    ]
    let date = Date(timeIntervalSince1970: 1_700_000_000.25)
    let packet = NICodec.controlPacket(
        seq: 0x1234, control: control, request: request, alliance: .blue3,
        joysticks: sticks, matchTime: 42.5, date: date, timeZone: "Asia/Shanghai"
    )
    guard let decoded = NICodec.decodeControl(packet) else {
        check(false, "NI 直编码：6 槽复合控制包应可完整解码")
        return
    }
    check(decoded.seq == 0x1234 && decoded.control == control && decoded.request == request && decoded.alliance == .blue3,
          "NI 直编码：头字段往返逐位一致")
    check(decoded.joysticks.count == 6, "NI 直编码：保留全部 6 个手柄槽（实得 \(decoded.joysticks.count)）")
    check(decoded.joysticks[0].buttons == 0xA55A && decoded.joysticks[0].povs == [0, 180],
          "NI 直编码：槽 0 按钮与 POV 往返一致")
    check(decoded.joysticks[1].buttonCount == 64 && decoded.joysticks[1].buttons == UInt64.max && decoded.joysticks[1].povs == [90, -1],
          "NI 直编码：70 键手柄仍截断到 64 键且 POV 不错位")
    check(decoded.joysticks[3].axes.count == NICodec.joystickTagBudget(axes: 300, buttonBytes: 1, povs: 200).axes,
          "NI 直编码：超长轴预算截断一致")
    check(decoded.matchTime.map { abs($0 - 42.5) < 0.001 } == true, "NI 直编码：matchTime 往返一致")
    check(decoded.timeZone == "Asia/Shanghai", "NI 直编码：timeZone 往返一致")
}

// MARK: 3. WebUIServer Content-Length 截断与 stop() 无双重 close / 可重启

func webuiLifecycleAndBodyClipTests() {
    let (env, dir) = makeWebUITempEnv()
    defer { try? FileManager.default.removeItem(at: dir) }

    let server = WebUIServer(port: 0, environment: env)
    server.start()
    var port: UInt16 = 0
    for _ in 0..<100 where port == 0 {
        Thread.sleep(forTimeInterval: 0.02)
        port = server.boundPort
    }
    guard port > 0 else {
        check(false, "WebUI 生命周期：服务成功绑定临时端口")
        server.stop()
        return
    }

    // 同一 TCP 报文里在 Content-Length 之后携带额外字节：必须按 Content-Length 截断，不能导致 JSON 400
    let body = "{\"teamNumber\":\"4321\"}"
    let raw = "POST /api/settings HTTP/1.1\r\n"
        + "Host: 127.0.0.1:\(port)\r\n"
        + "Content-Type: application/json\r\n"
        + "Content-Length: \(body.utf8.count)\r\n"
        + "\r\n"
        + body
        + "TRAILING_GARBAGE_BEYOND_CONTENT_LENGTH"
    if let fd = socketConnect(host: "127.0.0.1", port: port) {
        defer { SocketCompat.closeSocket(fd) }
        SocketCompat.setReceiveTimeout(fd, seconds: 3)
        let sent = WebUIServer.send(fd, Data(raw.utf8))
        var respData = Data()
        var scratch = [UInt8](repeating: 0, count: 4096)
        while respData.count < 65_536 {
            let n = SocketCompat.receive(fd, &scratch, scratch.count)
            if n <= 0 { break }
            respData.append(contentsOf: scratch[0..<n])
        }
        let text = String(decoding: respData, as: UTF8.self)
        check(sent && text.hasPrefix("HTTP/1.1 200") && env.listSettings()["teamNumber"] == "4321",
              "WebUI：同包多余尾部字节按 Content-Length 截断后 JSON 写入返回 200（实得 \(text.prefix(40))）")
    } else {
        check(false, "WebUI：回环连接成功")
    }

    // 多线程并发 stop() + 交错开新套接字：不得双重 close 误伤新 fd，且重复 stop 幂等
    let dummySockets = (0..<4).map { _ in SocketCompat.tcpSocket() }
    let stopGroup = DispatchGroup()
    for _ in 0..<4 {
        stopGroup.enter()
        DispatchQueue.global().async {
            server.stop()
            stopGroup.leave()
        }
    }
    check(stopGroup.wait(timeout: .now() + 5) == .success, "WebUI：并发 stop() 有界返回无死锁")
    check(!server.isRunning && server.boundPort == 0, "WebUI：stop() 后状态归零")
    // 刚开的 dummySockets 全部保持有效（未被误关）
    var allDummyAlive = true
    for sock in dummySockets {
        if sock < 0 || SocketCompat.getSocketError(sock) == nil {
            allDummyAlive = false
        }
        if sock >= 0 { SocketCompat.closeSocket(sock) }
    }
    check(allDummyAlive, "WebUI：并发 stop() 未误关其他线程的套接字描述符")

    // stop() 后可干净重启并继续服务
    server.start()
    var restartedPort: UInt16 = 0
    for _ in 0..<100 where restartedPort == 0 {
        Thread.sleep(forTimeInterval: 0.02)
        restartedPort = server.boundPort
    }
    check(restartedPort > 0 && server.isRunning, "WebUI：stop() 后重新 start() 成功监听（port=\(restartedPort)）")
    if restartedPort > 0, let fd = socketConnect(host: "127.0.0.1", port: restartedPort) {
        defer { SocketCompat.closeSocket(fd) }
        SocketCompat.setReceiveTimeout(fd, seconds: 3)
        let ping = "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:\(restartedPort)\r\n\r\n"
        _ = WebUIServer.send(fd, Data(ping.utf8))
        var scratch = [UInt8](repeating: 0, count: 1024)
        let n = SocketCompat.receive(fd, &scratch, scratch.count)
        let line = n > 0 ? String(decoding: scratch[0..<n], as: UTF8.self) : ""
        check(line.hasPrefix("HTTP/1.1 200"), "WebUI：重启后 HTTP 服务正常应答 200")
    }
    server.stop()
    server.stop()
}

// MARK: 4. NT4Server.forward 标准 4 元组 [topicID, ts, typeID, value]

private func nt4SendMaskedBinaryFrame(_ sock: Int32, payload: Data) {
    var frame = Data([0x82]) // FIN + binary
    let mask: [UInt8] = [0x21, 0x43, 0x65, 0x87]
    if payload.count < 126 {
        frame.append(UInt8(0x80 | payload.count))
    } else {
        frame.append(0x80 | 126)
        frame.append(UInt8(payload.count >> 8))
        frame.append(UInt8(payload.count & 0xFF))
    }
    frame.append(contentsOf: mask)
    var masked = [UInt8](payload)
    for idx in masked.indices { masked[idx] ^= mask[idx % 4] }
    frame.append(contentsOf: masked)
    _ = SocketCompat.sendAll(sock, frame)
}

func nt4ForwardFourElementTests() {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    defer { server.stop() }
    guard let pub = nt4TestUpgradedClient(server, label: "NT4 forward publisher"),
          let sub = nt4TestUpgradedClient(server, label: "NT4 forward subscriber") else {
        return
    }
    defer {
        SocketCompat.closeSocket(pub.sock)
        SocketCompat.closeSocket(sub.sock)
    }

    // 订阅者先订阅 /Forward/
    nt4TestSendFrame(sub.sock, payload: Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Forward/\"],\"subuid\":1,\"options\":{\"prefix\":true}}}]".utf8))
    // 发布者发布 /Forward/Speed（double, typeID=1）
    nt4TestSendFrame(pub.sock, payload: Data("[{\"method\":\"publish\",\"params\":{\"name\":\"/Forward/Speed\",\"pubuid\":42,\"type\":\"double\",\"properties\":{}}}]".utf8))
    Thread.sleep(forTimeInterval: 0.08)

    // 发布者发送标准 4 元组二进制帧 [pubuid=42, ts=123456, typeID=1(double), value=3.5]
    let packed = MsgPack.pack([42, 123_456, 1, 3.5] as [Any])
    nt4SendMaskedBinaryFrame(pub.sock, payload: packed)

    var forwardedRecord: [Any]?
    for _ in 0..<6 {
        guard let frame = NT4Server.readTestFrame(sub.sock) else { break }
        if frame.opcode == 0x2,
           let records = (try? MsgPack.unpackAll(frame.payload)) as? [[Any]],
           let first = records.first {
            forwardedRecord = first
            break
        }
    }
    guard let rec = forwardedRecord else {
        check(false, "NT4 forward：订阅者应收到转发的二进制值帧")
        return
    }
    check(rec.count == 4, "NT4 forward：转发帧必须符合 NT4 v4.1 标准 4 元组（实得 \(rec.count) 元）")
    if rec.count == 4 {
        let tsVal = (rec[1] as? Int64) ?? (rec[1] as? Int).map(Int64.init) ?? (rec[1] as? UInt64).map(Int64.init) ?? -1
        let typeVal = (rec[2] as? Int64) ?? (rec[2] as? Int).map(Int64.init) ?? (rec[2] as? UInt64).map(Int64.init) ?? -1
        let numVal = rec[3] as? Double ?? -1
        check(tsVal == 123_456, "NT4 forward：时间戳原样转发（实得 \(tsVal)）")
        check(typeVal == 1, "NT4 forward：typeID 保留为 double=1（实得 \(typeVal)）")
        check(abs(numVal - 3.5) < 1e-9, "NT4 forward：载荷值原样转发（实得 \(numVal)）")
    }
}

// MARK: 4b. NT4Server.onValue 锁同步：回调内自清无死锁，并发读写无数据竞争

func nt4OnValueConcurrentMutationTests() {
    let server = NT4Server(port: 0)
    server.start(loopbackOnly: true)
    defer { server.stop() }

    guard let pub = nt4TestUpgradedClient(server, label: "NT4 onValue concurrency") else { return }
    defer { SocketCompat.closeSocket(pub.sock) }

    // 阶段 1：回调内立即置 server.onValue = nil（模拟 DSModel 首个写入日志自清），不得死锁且只触发一次
    let countLock = NSLock()
    var firstWriteCalls = 0
    let firstSeen = DispatchSemaphore(value: 0)
    server.onValue = { [weak server] _, _ in
        countLock.lock()
        firstWriteCalls += 1
        let count = firstWriteCalls
        countLock.unlock()
        server?.onValue = nil
        if count == 1 { firstSeen.signal() }
    }

    nt4TestSendFrame(pub.sock, payload: Data("[{\"method\":\"publish\",\"params\":{\"name\":\"/Race/Val\",\"pubuid\":7,\"type\":\"double\",\"properties\":{}}}]".utf8))
    Thread.sleep(forTimeInterval: 0.06)

    for i in 0..<20 {
        let packed = MsgPack.pack([7, 1_000 + i, 1, Double(i)] as [Any])
        nt4SendMaskedBinaryFrame(pub.sock, payload: packed)
    }
    check(firstSeen.wait(timeout: .now() + 2.0) == .success,
          "NT4 onValue：回调内同步自清 server.onValue = nil 无死锁并收到首帧")
    Thread.sleep(forTimeInterval: 0.08)
    countLock.lock()
    let observedFirstCalls = firstWriteCalls
    countLock.unlock()
    check(observedFirstCalls == 1 && server.onValue == nil,
          "NT4 onValue：高频连发 20 帧下自清后仅触发 1 次（实得 \(observedFirstCalls)）")

    // 阶段 2：后台发布线程持续写值，同时另一线程高频交替设置/清空 server.onValue，验证锁同步安全无崩溃
    let doneLock = NSLock()
    var mutatorDone = false
    let mutatorGroup = DispatchGroup()
    mutatorGroup.enter()
    DispatchQueue.global(qos: .userInitiated).async {
        for i in 0..<400 {
            if i % 2 == 0 {
                server.onValue = { _, _ in }
            } else {
                server.onValue = nil
            }
        }
        doneLock.lock(); mutatorDone = true; doneLock.unlock()
        mutatorGroup.leave()
    }
    for i in 0..<80 {
        let packed = MsgPack.pack([7, 2_000 + i, 1, Double(i)] as [Any])
        nt4SendMaskedBinaryFrame(pub.sock, payload: packed)
    }
    check(mutatorGroup.wait(timeout: .now() + 5.0) == .success,
          "NT4 onValue：并发高频读写 onValue 与二进制帧处理无死锁、无崩溃")
    server.onValue = nil
    doneLock.lock()
    let finishedCleanly = mutatorDone
    doneLock.unlock()
    check(finishedCleanly && server.onValue == nil, "NT4 onValue：并发读写收尾状态一致")
}

// MARK: 5. DSLogWriter 写入错误不触发未捕获 ObjC 异常

#if !os(Windows)
private func dsLogWriterOpenDescriptor(for url: URL) -> Int32? {
    var wanted = stat()
    guard stat(url.path, &wanted) == 0 else { return nil }
    for fd in Int32(0)..<1024 {
        var candidate = stat()
        if fstat(fd, &candidate) == 0 && candidate.st_dev == wanted.st_dev && candidate.st_ino == wanted.st_ino {
            return fd
        }
    }
    return nil
}
#endif

func dsLogWriterWriteFailureChildRequested() -> Bool {
    guard ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_DSLOG_WRITE_FAILURE"] == "1",
          let rawPath = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_DSLOG_WRITE_FAILURE_PATH"]
    else { return false }
    let url = URL(fileURLWithPath: rawPath)
    let writer = try! DSLogWriter(fileURL: url)
    writer.append(DSLogEntry(batteryVolts: 12.25))
    #if os(Windows)
    exit(3)
    #else
    guard let fd = dsLogWriterOpenDescriptor(for: url), close(fd) == 0 else { exit(3) }
    // 旧实现使用非抛出 handle.write(_:)，此处会抛未捕获 NSFileHandleOperationException 崩退
    writer.append(DSLogEntry(batteryVolts: 11.5))
    writer.close()
    writer.append(DSLogEntry(batteryVolts: 10.5))
    guard let parsed = try? DSLogFile(fileURL: url),
          parsed.entries.count == 1,
          abs(parsed.entries[0].batteryVolts - 12.25) < 0.01 else { exit(2) }
    exit(0)
    #endif
}

func dsLogWriterWriteFailureTests() {
    #if os(Windows)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-dslog-write-failure-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    check((try? DSLogWriter(fileURL: directory)) == nil, "DSLogWriter：不可写目标在初始化时明确失败")
    #else
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-dslog-write-failure-\(UUID().uuidString).dslog")
    defer { try? FileManager.default.removeItem(at: url) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var env = ProcessInfo.processInfo.environment
    env["MATCHSTICKS_DRIVER_STAION_TEST_DSLOG_WRITE_FAILURE"] = "1"
    env["MATCHSTICKS_DRIVER_STAION_TEST_DSLOG_WRITE_FAILURE_PATH"] = url.path
    process.environment = env
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        check(process.terminationReason == .exit && process.terminationStatus == 0,
              "DSLogWriter：底层写入失败优雅关闭且不抛未捕获异常，已写条目完整（exit=\(process.terminationStatus)）")
    } catch {
        check(false, "DSLogWriter 异常写入子进程启动失败：\(error)")
    }
    #endif
}

// MARK: 6. PacketRecorder 后台队列异步写 + close() 同步排空零截断（#399）

func packetRecorderAsyncAndZeroTruncationTests() {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-recorder-async-\(UUID().uuidString).dsrec")
    defer { try? FileManager.default.removeItem(at: url) }
    guard let recorder = try? PacketRecorder(fileURL: url) else {
        check(false, "PacketRecorder：创建临时录制文件失败")
        return
    }
    for i in 0..<500 {
        let dir: RecordedDirection = (i % 2 == 0) ? .controlOut : .responseIn
        recorder.record(dir, Data([UInt8((i >> 8) & 0xFF), UInt8(i & 0xFF), 0xA5]))
    }
    recorder.flush()
    for i in 500..<600 {
        recorder.record(.controlOut, Data([UInt8((i >> 8) & 0xFF), UInt8(i & 0xFF), 0x5A]))
    }
    // 紧接着直接 close()，不得丢失尾部未落盘批次
    recorder.close()
    recorder.record(.controlOut, Data([0xFF, 0xFF, 0xFF]))

    guard let replay = try? ReplaySource(fileURL: url) else {
        check(false, "PacketRecorder：异步队列 close() 后文件完整可读")
        return
    }
    check(replay.records.count == 600,
          "PacketRecorder：#399 零截断——600 条高频记录在 close() 返回时全部落盘（实得 \(replay.records.count)）")
    if replay.records.count == 600 {
        let ordered = replay.records.enumerated().allSatisfy { idx, rec in
            let bytes = [UInt8](rec.payload)
            let expectedTag: UInt8 = idx < 500 ? 0xA5 : 0x5A
            return bytes.count == 3 && bytes[0] == UInt8((idx >> 8) & 0xFF)
                && bytes[1] == UInt8(idx & 0xFF) && bytes[2] == expectedTag
        }
        check(ordered, "PacketRecorder：异步批量写盘严格保持入队顺序且无字节交错")
    }
}

// MARK: 7. DSClient mDNS 不饿死 TCP 1740 + 在途去重 + 切队号/手动 IP 拒收陈旧解析结果

private final class BlockingMDNSResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let blockedHost: String
    private let blockedResult: [String]
    private let fallbackResults: [String: [String]]
    private var signalledEntered = false

    init(blockedHost: String, blockedResult: [String], fallbackResults: [String: [String]] = [:]) {
        self.blockedHost = blockedHost
        self.blockedResult = blockedResult
        self.fallbackResults = fallbackResults
    }

    func resolve(_ host: String) -> [String] {
        var shouldSignal = false
        lock.lock()
        counts[host, default: 0] += 1
        if host == blockedHost && !signalledEntered {
            signalledEntered = true
            shouldSignal = true
        }
        lock.unlock()
        if host == blockedHost {
            if shouldSignal { entered.signal() }
            _ = release.wait(timeout: .now() + 5.0)
            return blockedResult
        }
        return fallbackResults[host] ?? []
    }

    func callCount(for host: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts[host, default: 0]
    }
}

private final class QuickTCPAcceptProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var listenSock: Int32 = -1
    private var clientSock: Int32 = -1
    private var acceptedFlag = false
    private(set) var port: UInt16 = 0

    func start() -> Bool {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { return false }
        _ = SocketCompat.setReuseAddress(fd)
        guard var addr = SocketCompat.address("127.0.0.1", port: 0),
              SocketCompat.bindSocket(fd, &addr) == 0,
              SocketCompat.listenSocket(fd, backlog: 2) == 0,
              let local = SocketCompat.localAddress(fd) else {
            SocketCompat.closeSocket(fd)
            return false
        }
        listenSock = fd
        port = SocketCompat.port(of: local)
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            let c = SocketCompat.acceptSocket(fd)
            if c >= 0 {
                self.lock.lock()
                self.clientSock = c
                self.acceptedFlag = true
                self.lock.unlock()
            }
        }
        return true
    }

    var accepted: Bool {
        lock.lock(); defer { lock.unlock() }
        return acceptedFlag
    }

    func stop() {
        lock.lock()
        let l = listenSock; listenSock = -1
        let c = clientSock; clientSock = -1
        lock.unlock()
        if c >= 0 { SocketCompat.shutdownReadWrite(c); SocketCompat.closeSocket(c) }
        if l >= 0 { SocketCompat.shutdownReadWrite(l); SocketCompat.closeSocket(l) }
    }
}

func dsClientMDNSNonStarvationAndStaleGuardTests() {
    // Part A：mDNS 长时间阻塞时，既不积压并发解析，也不阻塞 ensureTCPLocked，且切到 manualIP 后旧结果被丢弃
    let responder = ScenarioServer(controlPort: 12_490)
    guard responder.start() else {
        check(false, "DSClient mDNS：隔离应答器 12490 启动失败")
        return
    }
    defer { responder.stop() }

    let tcpProbe = QuickTCPAcceptProbe()
    guard tcpProbe.start() else {
        check(false, "DSClient mDNS：临时 TCP 探测监听启动失败")
        return
    }
    defer { tcpProbe.stop() }

    let resolverA = BlockingMDNSResolver(
        blockedHost: "roboRIO-2590-FRC.local",
        blockedResult: ["10.25.90.99"]
    )
    let clientA = DSClient()
    clientA.snapshotProvider = { DSClient.Snapshot() }
    clientA.heartbeatAge = { 0.005 }
    clientA.mdnsHostResolverForTest = { resolverA.resolve($0) }
    clientA.updateConfig {
        $0.teamNumber = 2590
        $0.manualIP = nil
        $0.controlPort = 12_490
        $0.responsePort = 12_491
        $0.tcpPort = tcpProbe.port
    }
    clientA.start()
    defer {
        resolverA.release.signal()
        clientA.stop()
    }

    // 等待阻塞中的 mDNS 解析进入 resolver
    check(resolverA.entered.wait(timeout: .now() + 2.0) == .success,
          "DSClient mDNS：自动搜索模式触发 mDNS 解析")

    // 在 mDNS 依然阻塞的情况下切到 manualIP = 127.0.0.1：UDP 建链与 TCP 1740 建链都必须在 1.5s 内完成
    clientA.updateConfig {
        $0.manualIP = "127.0.0.1"
    }
    check(bindFailureWait(1.5) { tcpProbe.accepted },
          "DSClient mDNS：mDNS 阻塞期间 TCP 1740 通道绝不被饿死，快速建链成功")
    check(resolverA.callCount(for: "roboRIO-2590-FRC.local") == 1,
          "DSClient mDNS：在途守卫阻止重复排队 mDNS 解析（实得 \(resolverA.callCount(for: "roboRIO-2590-FRC.local")) 次）")

    // 放行旧 mDNS 解析，核对切 manualIP 后的陈旧结果不会写回 resolvedMDNS
    resolverA.release.signal()
    Thread.sleep(forTimeInterval: 0.1)
    check(clientA.resolvedMDNSForTest.isEmpty,
          "DSClient mDNS：切到 manualIP 后迟到的旧队号解析结果被丢弃（实得 \(clientA.resolvedMDNSForTest)）")

    // Part B：切换队号后，旧队号迟到的 mDNS 结果被丢弃，且新队号可正常落入 resolvedMDNS
    let resolverB = BlockingMDNSResolver(
        blockedHost: "roboRIO-2590-FRC.local",
        blockedResult: ["10.25.90.77"],
        fallbackResults: ["roboRIO-1234-FRC.local": ["10.12.34.88"]]
    )
    let clientB = DSClient()
    clientB.snapshotProvider = { DSClient.Snapshot() }
    clientB.heartbeatAge = { 0.005 }
    clientB.mdnsHostResolverForTest = { resolverB.resolve($0) }
    clientB.updateConfig {
        $0.teamNumber = 2590
        $0.manualIP = nil
        $0.controlPort = 12_494
        $0.responsePort = 12_495
        $0.tcpPort = 12_496
    }
    clientB.start()
    defer {
        resolverB.release.signal()
        clientB.stop()
    }

    check(resolverB.entered.wait(timeout: .now() + 2.0) == .success,
          "DSClient mDNS（切队号）：旧队号 2590 开始解析")
    clientB.updateConfig { $0.teamNumber = 1234 }
    resolverB.release.signal()
    check(bindFailureWait(2.0) { clientB.resolvedMDNSForTest == ["10.12.34.88"] },
          "DSClient mDNS（切队号）：旧队号陈旧结果被拒，收敛到新队号结果（实得 \(clientB.resolvedMDNSForTest)）")
    check(!clientB.resolvedMDNSForTest.contains("10.25.90.77"),
          "DSClient mDNS（切队号）：resolvedMDNS 不含旧队号 IP")
}

// MARK: 8. scripts/install.sh 回归（rsync --delete + 复制失败时 EXIT trap 卸载 DMG）

func installScriptHygieneTests() {
    #if os(macOS)
    let repoRoot = dsTestsRepoRoot()
    let installScript = repoRoot.appendingPathComponent("scripts/install.sh")
    guard FileManager.default.fileExists(atPath: installScript.path) else {
        check(false, "install.sh 存在")
        return
    }
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-install-709-\(UUID().uuidString)", isDirectory: true)
    let binDir = work.appendingPathComponent("bin", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: work) }
    do {
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let dmgFile = work.appendingPathComponent("payload.dmg")
        try Data("test-dmg-709\n".utf8).write(to: dmgFile)

        // 计算真实 SHA256
        let shaProc = Process()
        let shaOut = Pipe()
        shaProc.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        shaProc.arguments = ["-a", "256", dmgFile.path]
        shaProc.standardOutput = shaOut
        try shaProc.run()
        shaProc.waitUntilExit()
        let shaLine = String(data: shaOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let sha = shaLine.split(separator: " ").first.map(String.init) ?? ""
        let sumsFile = work.appendingPathComponent("SHA256SUMS")
        try Data("\(sha)  MatchSticks-DriverStaion-9.9.9.dmg\n".utf8).write(to: sumsFile)

        func writeExecutable(_ name: String, _ content: String) throws {
            let url = binDir.appendingPathComponent(name)
            try Data(content.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        try writeExecutable("curl", """
        #!/bin/bash
        set -euo pipefail
        url="${!#}"
        out=""
        args=("$@")
        for ((i = 0; i < ${#args[@]}; i++)); do
            if [ "${args[$i]}" = "-o" ]; then out="${args[$((i + 1))]}"; fi
        done
        case "$url" in
            */SHA256SUMS) cat "$TEST_SUMS" ;;
            *.dmg) /bin/cp "$TEST_DMG" "$out" ;;
            *) exit 64 ;;
        esac
        """)
        try writeExecutable("hdiutil", """
        #!/bin/bash
        set -euo pipefail
        printf '%s\\n' "$*" >> "$TEST_HDIUTIL_LOG"
        exit 0
        """)
        try writeExecutable("rsync", """
        #!/bin/bash
        set -euo pipefail
        printf '%s\\n' "$*" >> "$TEST_RSYNC_LOG"
        if [ "${TEST_FAIL_COPY:-0}" = "1" ]; then exit 23; fi
        """)
        try writeExecutable("cp", """
        #!/bin/bash
        set -euo pipefail
        if [ "${TEST_FAIL_COPY:-0}" = "1" ]; then exit 1; fi
        """)

        func runCase(failCopy: Bool) throws -> (status: Int32, hdiutil: String, rsync: String) {
            let caseDir = work.appendingPathComponent(failCopy ? "fail" : "ok", isDirectory: true)
            try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
            let hLog = caseDir.appendingPathComponent("hdiutil.log")
            let rLog = caseDir.appendingPathComponent("rsync.log")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [installScript.path, "v9.9.9"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir.path):/usr/bin:/bin"
            env["TEST_SUMS"] = sumsFile.path
            env["TEST_DMG"] = dmgFile.path
            env["TEST_HDIUTIL_LOG"] = hLog.path
            env["TEST_RSYNC_LOG"] = rLog.path
            env["TEST_FAIL_COPY"] = failCopy ? "1" : "0"
            proc.environment = env
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            let hText = (try? String(contentsOf: hLog, encoding: .utf8)) ?? ""
            let rText = (try? String(contentsOf: rLog, encoding: .utf8)) ?? ""
            return (proc.terminationStatus, hText, rText)
        }

        let okRun = try runCase(failCopy: false)
        check(okRun.status == 0, "install.sh：正常安装退出 0（实得 \(okRun.status)）")
        check(okRun.rsync.contains("--delete"), "install.sh：rsync 携带 --delete 清理旧版残留文件保持签名有效（实得 \(okRun.rsync)）")
        let okDetaches = okRun.hdiutil.split(separator: "\n").filter { $0.hasPrefix("detach") }.count
        check(okDetaches == 1, "install.sh：正常完成只 detach 一次（实得 \(okDetaches)）")

        let failRun = try runCase(failCopy: true)
        check(failRun.status != 0, "install.sh：复制失败返回非零退出码")
        check(failRun.hdiutil.contains("attach") && failRun.hdiutil.contains("detach"),
              "install.sh：复制中途失败时 EXIT trap 仍执行 hdiutil detach 卸载挂载点（log=\(failRun.hdiutil)）")
    } catch {
        check(false, "install.sh 回归测试夹具失败：\(error)")
    }
    #else
    check(true, "install.sh 为 macOS 专用安装脚本")
    #endif
}

