
// MARK: Phase 3/4：msgpack + protobuf-lite + NT4 server 往返

import Foundation

/// #207：负数编码在独立子进程里跑，修复前的 Swift 溢出不会带走整个测试进程。
func aiIssue207MsgPackChildRequested() -> Bool {
    guard ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_MSGPACK_NEGATIVE"] == "1" else { return false }
    let values: [Int64] = [-33, -128, -129, -32_768, -32_769, -2_147_483_648, Int64.min]
    var lines = values.map { value in
        [UInt8](MsgPack.pack(value)).map { String(format: "%02x", $0) }.joined()
    }
    let array: [Any] = [Int64(-33), Int64(-32_768), Int64(-2_147_483_648)]
    lines.append([UInt8](MsgPack.pack(array)).map { String(format: "%02x", $0) }.joined())
    print(lines.joined(separator: "\n"))
    return true
}

private func aiIssue207NegativeEncodingChecks() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var environment = ProcessInfo.processInfo.environment
    environment["MATCHSTICKS_DRIVER_STAION_TEST_MSGPACK_NEGATIVE"] = "1"
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
        try process.run()
    } catch {
        check(false, "the negative MsgPack child starts (\(error))")
        return
    }
    let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .replacingOccurrences(of: "\r\n", with: "\n")
    let diagnostic = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    check(process.terminationStatus == 0, "negative MsgPack values do not crash (status \(process.terminationStatus))")
    let expected = ["d0df", "d080", "d1ff7f", "d18000", "d2ffff7fff", "d280000000", "d38000000000000000",
                    "93d0dfd18000d280000000"]
    check(output.split(separator: "\n").map(String.init) == expected,
          "int8/int16/int32 and int[] use the exact MsgPack big-endian bit patterns (\(output)); \(diagnostic)")
}

func msgPackTests() {
    aiIssue207NegativeEncodingChecks()
    // 正负整数 / bool / double / string / bin / 数组 的 pack→unpack 往返
    let packed = MsgPack.pack([Int64(1), Int64(300), Int64(-5), true, 12.5, "hello", Data([0xAB, 0xCD])] as [Any])
    let unpacked: [Any]
    do { unpacked = try MsgPack.unpackAll(packed) }
    catch { check(false, "msgpack 往返不应抛错（\(error)）"); unpacked = [] }
    check(unpacked.count == 1, "顶层单数组（\(unpacked.count)）")
    guard let arr = unpacked.first as? [Any] else { check(false, "顶层数组"); return }
    check(arr.count == 7, "msgpack 元素数（\(arr.count)）")
    check((arr[0] as? Int64) == 1, "小整数（fixint）")
    check((arr[1] as? Int64) == 300, "uint16 整数")
    check((arr[2] as? Int64) == -5, "负整数")
    check((arr[3] as? Bool) == true, "布尔")
    check((arr[4] as? Double) == 12.5, "float64")
    check((arr[5] as? String) == "hello", "字符串")
    check((arr[6] as? Data) == Data([0xAB, 0xCD]), "bin")

    // NT4 值帧形态：[id, ts_us, type_id, value]（大整数时间戳）
    let frame = MsgPack.pack([Int64(3), Int64(1_700_000_000_123_456), Int(5), Data([1, 2, 3])] as [Any])
    let frames = (try? MsgPack.unpackAll(frame)) as? [[Any]]
    check(frames?.count == 1, "值帧单条")
    check((frames?.first?.count) == 4, "值帧四元组")
}

func protobufLiteTests() {
    // 手工推演金样本：MatchTime=0 / 无手柄 / CurrentOpMode=1 / ControlWord=5 / GameData=""
    let data = ProtobufLite.mrcControlData(controlWord: 5, matchTimeSec: 0,
                                           joysticks: [], currentOpMode: 1, gameData: "")
    check([UInt8](data) == [
        0x10, 0x00,                                              // field2 varint 0
        0x21, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,    // field4 fixed64 1
        0x28, 0x05,                                              // field5 varint 5
        0x32, 0x00,                                              // field6 空串
    ], "ControlData 金样本（" + [UInt8](data).map { String(format: "%02X", $0) }.joined() + "）")

    // JoystickData 子消息非空
    let js = ProtobufLite.JoystickWire(buttons: 0b101, buttonCount: 3,
                                       axes: [0.0], povsPacked: 0xFFFF)
    let jd = ProtobufLite.mrcJoystickData(js)
    check(jd.contains(0x10), "JoystickData AvailableButtons varint 字段（field2 uint64 走 varint，key 0x10）")
}

func nt4ServerTests() {
    final class Box: @unchecked Sendable {
        var announced = false
        var gotValue: (name: String, value: NT4Server.NT4Value)? = nil
        var gotBinary: Data? = nil
        var lock = NSLock()
    }
    let box = Box()

    let server = NT4Server(port: 18_767)
    server.onValue = { name, value in
        box.lock.lock(); box.gotValue = (name, value); box.lock.unlock()
    }
    server.start()
    Thread.sleep(forTimeInterval: 0.3)

    // 裸 WebSocket 客户端（RFC6455；服务器要求 Upgrade 握手）
    let sock = SocketCompat.tcpSocket()
    var addr = SocketCompat.loopbackAddress(port: 18_767)
    let connected = SocketCompat.connectSocket(sock, &addr)
    check(connected == 0, "NT4：TCP 连接")
    SocketCompat.setReceiveTimeout(sock, seconds: 3)
    let handshake = "GET /nt/test HTTP/1.1\r\nHost: 127.0.0.1:18767\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    let handshakeData = Data(handshake.utf8)
    _ = SocketCompat.sendData(sock, handshakeData)
    // 读握手响应头（至 \r\n\r\n）
    var headerData = Data()
    var byte: UInt8 = 0
    while headerData.count < 4096 {
        let n = SocketCompat.receive(sock, &byte, 1)
        guard n == 1 else { break }
        headerData.append(byte)
        if [UInt8](headerData.suffix(4)) == [0x0D, 0x0A, 0x0D, 0x0A] { break }
    }
    let headerText = String(decoding: headerData, as: UTF8.self)
    check(headerText.contains("101"), "握手 101（" + headerText.prefix(40) + "）")
    check(headerText.contains("v4.1.networktables.first.wpi.edu"), "子协议回显")

    func sendClientFrame(opcode: UInt8, payload: Data) {
        var frame = Data([0x80 | opcode])
        // 客户端帧按 RFC 必须掩码；服务器实现兼容带/不带掩码
        let mask: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        if payload.count < 126 {
            frame.append(UInt8(0x80 | payload.count))
        } else {
            frame.append(UInt8(0x80 | 126))
            frame.append(UInt8(payload.count >> 8)); frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(contentsOf: mask)
        var masked = [UInt8](payload)
        for i in 0..<masked.count { masked[i] ^= mask[i % 4] }
        frame.append(contentsOf: masked)
        _ = SocketCompat.sendData(sock, frame)
    }

    func recvServerFrame() -> (opcode: UInt8, payload: Data)? {
        // 用与服务器同款的读帧逻辑（无掩码）
        return NT4Server.readTestFrame(sock)
    }

    // ① publish → announce
    sendClientFrame(opcode: 0x1, payload: Data("[{\"method\":\"publish\",\"params\":{\"name\":\"/Netcomm/Status/HasUserCode\",\"pubuid\":1,\"type\":\"boolean\",\"properties\":{}}}]".utf8))
    if let (op, payload) = recvServerFrame() {
        check(op == 0x1, "announce 为文本帧")
        let text = String(decoding: payload, as: UTF8.self)
        check(text.contains("announce") && text.contains("HasUserCode"), "announce 内容（\(text.prefix(80))）")
    } else { check(false, "announce 帧未收到") }

    // ② 服务端发布 + 客户端订阅 + 服务端 set → 客户端收值帧
    server.publish(name: "/Dscomm/Control/ControlData", type: "proto:mrc.proto.ProtobufControlData")
    sendClientFrame(opcode: 0x1, payload: Data("[{\"method\":\"subscribe\",\"params\":{\"topics\":[\"/Dscomm/Control/\"],\"subuid\":7,\"options\":{\"prefix\":true,\"all\":true}}}]".utf8))
    Thread.sleep(forTimeInterval: 0.3) // 订阅处理
    server.set(name: "/Dscomm/Control/ControlData", .raw(Data([1, 2, 3])))
    var gotBinary: Data?
    for _ in 0..<3 {
        if let (op, payload) = recvServerFrame(), op == 0x2 {
            gotBinary = payload
            break
        }
    }
    check(gotBinary != nil, "server.set → 值帧下发")
    if let payload = gotBinary {
        let arr = (try? MsgPack.unpackAll(payload)) as? [[Any]]
        check(arr?.count == 1 && arr?[0].count == 4, "值帧四元组")
        check((arr?[0][2] as? Int64) == 5, "raw type_id=5")
        check((arr?[0][3] as? Data) == Data([1, 2, 3]), "raw payload 往返")
    }

    // ③ 客户端发值 → server.onValue
    let valueFrame = MsgPack.pack([Int64(1), Int64(123_456), Int(0), true] as [Any])
    sendClientFrame(opcode: 0x2, payload: valueFrame)
    for _ in 0..<20 {
        box.lock.lock()
        let got = box.gotValue
        box.lock.unlock()
        if let g = got {
            check(g.name == "/Netcomm/Status/HasUserCode", "客户端值 topic（\(g.name)）")
            if case .boolean(let b) = g.value { check(b == true, "布尔值") } else { check(false, "布尔值类型") }
            break
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    SocketCompat.closeSocket(sock)
    server.stop()
}


// MARK: Phase 3：CRC32C + MRC V2 协议（金样本 = Compatibility Proxy 文档 §8 实测包）

func crc32cTests() {
    check(CRC32C.checksum(Array("123456789".utf8)) == 0xE3069283, "CRC32C 标准向量")
    check(CRC32C.checksum([]) == 0x00000000, "CRC32C 空输入")
}

func mrcGoldenPacketTests() {
    // 文档 §8：robot_sim.py 对 seq=0x0123、有代码、失能状态的真实应答包
    let golden = Data([
        0x01, 0x23,                                     // seq
        0x02,                                           // comm version
        0x20,                                           // ctrl: HasCode, disabled, mode=Unknown
        0x61,                                           // status: WatchdogFed | HasUserCodeReady | HasUserCode
        0x0C, 0x00,                                     // battery 12.0V
        0x00,                                           // flags
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // reserved
        0xA7, 0x26, 0xDC, 0xC3,                         // payload CRC32C LE
        0x96, 0xCF, 0x7C, 0x5D,                         // header CRC32C LE
        0x43, 0x2E,                                     // tag: len 0x43, id 0x2E
    ] + Array(repeating: 0, count: 66))
    let decoded = MRCPackets.decodeReply(golden)
    check(decoded != nil, "金样本包 CRC 校验通过")
    check(decoded?.seq == 0x0123, "seq 回显")
    check(decoded?.mode == .unknown, "mode Unknown")
    check(decoded?.enabled == false, "失能")
    check(decoded?.hasCode == true, "HasCode")
    check(decoded?.watchdogFed == true, "WatchdogFed")
    check(decoded?.hasUserCode == true && decoded?.hasUserCodeReady == true, "用户代码就绪位")
    check(abs((decoded?.batteryVoltage ?? 0) - 12.0) < 0.001, "电池 12.0V")
    check(decoded?.slotOutputs.count == 6, "6 手柄槽位输出（" + String(decoded?.slotOutputs.count ?? 0) + "）")

    // 编码器应产出逐字节相同的包
    let slots = (0..<6).map { _ in MRCSlotOutput() }
    var payloadData = Data([0x43, 0x2E])
    for slot in slots {
        var w = ByteWriter()
        w.u8(slot.ledR); w.u8(slot.ledG); w.u8(slot.ledB)
        w.u16be(slot.leftRumble); w.u16be(slot.rightRumble)
        w.u16be(slot.leftTriggerRumble); w.u16be(slot.rightTriggerRumble)
        payloadData.append(Data(w.data))
    }
    let encoded = MRCPackets.replyPacket(seq: 0x0123, mode: .unknown, enabled: false,
                                         hasCode: true, batteryVolts: 12.0, payload: payloadData)
    check(encoded == golden, "编码器复现金样本（\(Array(encoded.prefix(24)).map { String(format: "%02X", $0) }.joined())）")

    // 单字节翻转 → CRC 拒绝
    var corrupted = golden
    corrupted[30] ^= 0xFF
    check(MRCPackets.decodeReply(corrupted) == nil, "坏 CRC 拒绝")

    // 错误包
    check(MRCPackets.decodeErrorPacket(Data([0x01, 0x23, 0xFF, 0x65, 0, 0, 0, 0])) == 101, "0xFF 错误包错误码 101")
}

func mrcControlRoundTrip() {
    var control = MRCControlWord()
    control.enabled = true
    control.autonomous = true
    var js = JoystickData(axes: [-1.0, 0.5], buttonCount: 9, buttons: 0b101, povs: [270])
    js.buttonCount = 9
    let packet = MRCPackets.controlPacket(seq: 77, control: control, alliance: .blue2,
                                          joysticks: [js], matchTime: 15.5)
    let decoded = MRCPackets.decodeControl(packet)
    check(decoded != nil, "MRC 控制包解码")
    check(decoded?.seq == 77, "seq")
    check(decoded?.control.enabled == true && decoded?.control.autonomous == true, "控制位")
    check(decoded?.control.test == false, "test 位未误置")
    check(decoded?.request.normal == true, "RequestNormal 默认置位")
    check(decoded?.alliance == .blue2, "alliance")
    check(decoded?.joysticks.count == 1, "手柄数")
    check(decoded?.joysticks.first?.buttons == 0b101, "按钮位")
    check(decoded?.joysticks.first?.povs == [270], "POV")
    check((decoded?.matchTime.map { abs($0 - 15.5) < 0.01 }) == true, "match time")
}

func mrcOpModesTests() {
    let ops = [
        MRCOpModeInfo(name: "TensorFlow Detect", group: "Auto", description: "vision auto",
                      hash: (1 << 56) | 0x1234),
        MRCOpModeInfo(name: "Teleop Main", group: "Teleop", description: "main teleop",
                      hash: (2 << 56) | (1 << 58) | 0x5678),
    ]
    let tag = MRCPackets.opModesTag(ops)
    let (frames, _) = NICodec.extractTCPFrames(from: tag)
    check(frames.count == 1 && frames[0].id == 0x13, "0x13 帧")
    let decoded = MRCPackets.decodeOpModes(frames[0].payload)
    check(decoded == ops, "OpMode 列表往返")
    // 空字符串元素应被拒（DS 语义：任一字符串为空即弃整个列表）
    let bad = MRCPackets.decodeOpModes(Data([1, 0, 5]) + Data("Group".utf8) + Data([5]) + Data("Descr".utf8) + Data(repeating: 0, count: 12))
    check(bad.isEmpty, "空 name 元素被拒")
}

func mrcLoopbackScenario() {

    let server = MRCResponder()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)

    // 简化：直接用 client 层（protocolKind .mrc）——需 DSClient 支持，此处先用 codec 对打验证
    // 起一个 NI DSClient 会拿到 MRC 应答（版本字节 0x02）→ NI 解码失败 → 不会误判连接
    let sink = ClientSink()
    let boot = Date()
    let client = DSClient()
    client.eventHandler = { sink.observe($0) }
    client.updateConfig { $0.manualIP = "127.0.0.1" }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        snap.control.enabled = Date().timeIntervalSince(boot) > 0.5
        snap.control.mode = .autonomous
        return snap
    }
    client.start()
    Thread.sleep(forTimeInterval: 2.0)
    client.stop()
    server.stop()

    sink.lock.lock(); defer { sink.lock.unlock() }
    // 下限 8Hz × 2s（CI VM GCD 定时器 ~15Hz，见长跑注）
    check(server.rawPackets >= 16, "MRC 场景：NI 模式 DS 持续发控制包（线缆 \(server.rawPackets)）")
    check(server.packets == 0, "MRC 场景：NI 格式包被 MRC 解码器全部拒绝（\(server.packets)）")
    // NI 解码器读 MRC 应答（0x02 版本）应拒绝 → 不误建链（避免误驱动 SystemCore）
    check(sink.connectedCount == 0, "MRC 场景：NI 解码器不认 MRC 应答（正确行为）")
}


// MARK: WPILog 编码/读取 单测（2027 VarInt 布局，依据 allwpilib datalog 模块核查）

func wpilogTests() {
    // 原始微秒记录头 VarInt 金样本：entry=1, payloadSize=5, ts=123456789µs(=0x075BCD15, 4B LE)
    let header = WPILogFormat.recordHeader(entry: 1, timestampUs: 123_456_789, payloadSize: 5)
    check(header == [0x30, 0x01, 0x05, 0x15, 0xCD, 0x5B, 0x07],
          "记录头金样本（" + header.map { String(format: "%02X", $0) }.joined() + "）")
    // 大数值 entry=300 → 2 字节 LE (AC 01)，公开毫秒入口仍收 1ms，线上写 1000µs。
    let header2 = WPILogFormat.recordHeader(entry: 300, timestampMs: 1, payloadSize: 1)
    check(header2 == [0x11, 0x2C, 0x01, 0x01, 0xE8, 0x03], "多字节 entry 变长（" + header2.map { String(format: "%02X", $0) }.joined() + "）")
    let millisecondHeader = WPILogFormat.recordHeader(entry: 1, timestampMs: 1, payloadSize: 1)
    check(millisecondHeader == [0x10, 0x01, 0x01, 0xE8, 0x03],
          "公开毫秒入口写成标准微秒（" + millisecondHeader.map { String(format: "%02X", $0) }.joined() + "）")

    // 全文件往返：START/double/boolean/string/FINISH
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("matchsticks-driver-staion-\(Int.random(in: 0...999_999)).wpilog")
    var ts = Int64(1_700_000_000_000)
    let writer = try! WPILogWriter(fileURL: url, timestampProvider: { ts })
    let batteryID = writer.startEntry(name: "/DS/Battery", type: "double", metadata: "{\"unit\":\"V\"}")
    let enabledID = writer.startEntry(name: "/DS/Enabled", type: "boolean")
    writer.appendDouble(batteryID, 12.42)
    writer.appendBoolean(enabledID, true)
    ts += 20
    writer.appendDouble(batteryID, 12.39)
    writer.finishEntry(enabledID)
    writer.close()

    let file = try! WPILogFile(fileURL: url)
    check(file.entries.count == 2, "wpilog START 解码 2 条（" + String(file.entries.count) + "）")
    check(file.entries[0].name == "/DS/Battery" && file.entries[0].type == "double", "entry 名称/类型")
    check(file.entries[0].metadata == "{\"unit\":\"V\"}", "metadata 往返")
    check(file.records.count == 6, "记录总数 6（" + String(file.records.count) + "）")

    // 数据记录解码：double 与 boolean
    let dataRecords = file.records.filter { $0.entry != 0 }
    let doubles = dataRecords.filter { $0.entry == batteryID }
    check(doubles.count == 2, "battery 数据记录 2 条")
    check(doubles.map(\.timestampMs) == [1_700_000_000_000, 1_700_000_000_020],
          "注入时钟保持毫秒语义 \(doubles.map(\.timestampMs))")
    check(doubles.map(\.timestampUs) == [1_700_000_000_000_000, 1_700_000_000_020_000],
          "记录头保存标准微秒 \(doubles.map(\.timestampUs))")
    let v0 = doubles[0].payload.reduce(0.0) { acc, b in
        var d = acc; d = d / 256.0 + Double(b) / 256.0; return d // 占位
    }
    _ = v0
    let battery0 = Double(bitPattern: doubles[0].payload.prefix(8).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
    check(abs(battery0 - 12.42) < 0.0001, "double 往返（" + String(battery0) + "）")
    let enabledRecords = dataRecords.filter { $0.entry == enabledID }
    check(enabledRecords.first?.payload.first == 1, "boolean 真")

    // FINISH 记录（entry=0, payload[0]=0x01）
    let finishes = file.records.filter { $0.entry == 0 && $0.payload.first == 0x01 }
    check(finishes.count == 1, "FINISH 记录 1 条")

    // 坏魔数
    check((try? WPILogFile(data: Data("NOTWPILOG!!".utf8))) == nil, "坏魔数拒绝")
    try? FileManager.default.removeItem(at: url)
}


func wpilogTimestampPrecisionTests() {
    for timestamp in [Int64(0), 1, 255, 256, 65_535, 65_536, Int64.max] {
        let length = WPILogFormat.varintLength(UInt64(timestamp))
        let header = WPILogFormat.recordHeader(entry: 1, timestampUs: timestamp, payloadSize: 0)
        check(Int(header[0] >> 4) + 1 == length, "微秒 VarInt 长度 \(timestamp)")
        check(Array(header.suffix(length)) == WPILogFormat.fixedVarInt(UInt64(timestamp), length: length),
              "微秒 VarInt 字节 \(timestamp)")
    }
    check(WPILogFormat.recordHeader(entry: 1, timestampUs: -1, payloadSize: 0)
          == WPILogFormat.recordHeader(entry: 1, timestampUs: 0, payloadSize: 0), "负微秒沿用归零")
    check(WPILogFormat.recordHeader(entry: 1, timestampMs: Int64.max, payloadSize: 0)
          == WPILogFormat.recordHeader(entry: 1, timestampUs: Int64.max, payloadSize: 0), "毫秒上溢饱和而不陷阱")
    check(WPILogFormat.recordHeader(entry: 1, timestampMs: Int64.min, payloadSize: 0)
          == WPILogFormat.recordHeader(entry: 1, timestampUs: 0, payloadSize: 0), "毫秒下溢后沿用归零")
    let maxWholeMilliseconds = Int64.max / 1_000
    check(WPILogFormat.recordHeader(entry: 1, timestampMs: maxWholeMilliseconds, payloadSize: 0)
          == WPILogFormat.recordHeader(entry: 1, timestampUs: maxWholeMilliseconds * 1_000, payloadSize: 0),
          "最大可完整表示的毫秒精确保留")

    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wpilog-us-\(UUID().uuidString).wpilog")
    defer { try? FileManager.default.removeItem(at: url) }
    let base = Int64(1_700_000_000_000_000)
    let stamps = [base + 1, base + 1, base + 20_002]
    var cursor = 0
    let writer = try! WPILogWriter(fileURL: url, timestampUsProvider: {
        defer { cursor += 1 }
        return stamps[min(cursor, stamps.count - 1)]
    })
    let entry = writer.startEntry(name: "/Precision", type: "double")
    writer.appendDouble(entry, 1)
    writer.appendDouble(entry, 2)
    writer.close()
    let records = try! WPILogFile(fileURL: url).records.filter { $0.entry == entry }
    check(records.map(\.timestampUs) == [base + 1, base + 20_002], "微秒注入精确保留 \(records.map(\.timestampUs))")
    check(records.count == 2 && records[1].timestampUs - records[0].timestampUs == 20_001, "1µs 分辨率不丢失")
    check(records.map(\.timestampMs) == [(base + 1) / 1_000, (base + 20_002) / 1_000],
          "兼容毫秒字段由标准微秒换算")
}

func wpilogLegacyTimestampMigrationTests() {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wpilog-legacy-\(UUID().uuidString).wpilog")
    defer { try? FileManager.default.removeItem(at: url) }
    let extra = Data("legacy-fixture".utf8)
    let writer = try! WPILogWriter(fileURL: url, extraHeader: extra, timestampUsProvider: { 1_000 })
    let entry = writer.startEntry(name: "/Legacy", type: "double")
    writer.appendDouble(entry, 12.5)
    writer.finishEntry(entry)
    writer.close()
    let original = try! Data(contentsOf: url)

    // 原始 1000 是旧版项目写出的毫秒；默认标准读取不得自行放大。
    let standard = try! WPILogFile(data: original)
    check(standard.timestampEncoding == .microseconds && standard.records.map(\.timestampUs) == [1_000, 1_000, 1_000],
          "默认读取不猜旧单位")
    let legacy = try! WPILogFile(data: original, timestampEncoding: .legacyMilliseconds)
    check(legacy.timestampEncoding == .legacyMilliseconds && legacy.records.map(\.timestampMs) == [1_000, 1_000, 1_000],
          "显式旧版读取保留毫秒")
    check(legacy.records.map(\.timestampUs) == [1_000_000, 1_000_000, 1_000_000], "旧版毫秒对应正确微秒")
    check(try! WPILogFile(fileURL: url, timestampEncoding: .legacyMilliseconds).records == legacy.records,
          "旧版 Data/File 两路读取一致")

    let migrated: Data
    do {
        migrated = try WPILogFile.migratingLegacyMillisecondsToMicroseconds(data: original)
    } catch {
        check(false, "旧版数据可迁移 \(error)")
        return
    }
    check(migrated != original, "迁移只改变时间戳编码")
    check(Data(migrated.prefix(12 + extra.count)) == Data(original.prefix(12 + extra.count)), "扩展头逐字节保留")
    let migratedFile = try! WPILogFile(data: migrated)
    check(migratedFile.extraHeader == extra && migratedFile.entries == legacy.entries, "迁移保留扩展头与条目")
    check(migratedFile.records.map(\.entry) == legacy.records.map(\.entry)
          && migratedFile.records.map(\.payload) == legacy.records.map(\.payload), "迁移保留顺序和载荷")
    check(migratedFile.records.map(\.timestampMs) == legacy.records.map(\.timestampMs)
          && migratedFile.records.map(\.timestampUs) == legacy.records.map(\.timestampUs), "迁移后的标准读取时间不变")
    check(try! WPILogFile(data: original).records.map(\.timestampUs) == [1_000, 1_000, 1_000], "原数据未被迁移改写")

    let header = Data("WPILOG".utf8) + Data([0x00, 0x01, 0, 0, 0, 0])
    let overflow = header + Data(WPILogFormat.recordHeader(entry: 1, timestampUs: Int64.max, payloadSize: 0))
    let negative = header + Data([0x70, 0x01, 0x00]) + Data(repeating: 0xFF, count: 8)
    func migrationError(_ data: Data) -> WPILogDecodeError? {
        do {
            _ = try WPILogFile.migratingLegacyMillisecondsToMicroseconds(data: data)
            return nil
        } catch let error as WPILogDecodeError {
            return error
        } catch {
            return nil
        }
    }
    check(migrationError(overflow) == .timestampOutOfRange, "旧版毫秒乘 1000 溢出时拒绝迁移")
    check(migrationError(negative) == .timestampOutOfRange, "负的旧版时间戳拒绝迁移")
}


// MARK: SettingsStore 单测

func settingsStoreTests() {
    let name = TestSettingsSuite.register("matchsticks-driver-staion-test")
    let defaults = UserDefaults(suiteName: name)!
    defer { TestSettingsSuite.delete(name) }
    let store = SettingsStore(defaults: defaults, prefix: "p1.")

    check(store.integer("team") == nil, "缺省键读出 nil")
    store.set("team", 254)
    check(store.integer("team") == 254, "整型往返")
    store.set("ip", "10.0.0.2")
    check(store.string("ip") == "10.0.0.2", "字符串往返")
    store.set("auto", 1.5)
    check(abs((store.double("auto") ?? 0) - 1.5) < 0.0001, "浮点往返")
    store.set("flag", false)
    check(store.bool("flag") == false, "布尔往返（含 false）")
    store.set("ip", nil as String?)
    check(store.string("ip") == nil, "删除键")

    // 前缀隔离
    let other = SettingsStore(defaults: defaults, prefix: "p2.")
    check(other.integer("team") == nil, "不同前缀互不可见")
    check(store.integer("team") == 254, "原前缀不受影响")
}

// MARK: RadioProbe 单测（本机 TCP 监听模拟 radio）

func radioProbeTests() {
    // 监听 127.0.0.1:18123（可达）
    let listener = SocketCompat.tcpSocket()
    SocketCompat.setReuseAddress(listener)
    var addr = SocketCompat.loopbackAddress(port: 18_123)
    let bound = SocketCompat.bindSocket(listener, &addr)
    guard bound == 0, SocketCompat.listenSocket(listener, backlog: 4) == 0 else {
        check(false, "radio 测试监听失败")
        return
    }

    // Windows 上「被拒」要 ~2s 才由系统报出：截止时间给足，才能验证「监听关闭（RST）→ 仍在线」
    #if os(Windows)
    let probeTimeout = 3.0
    #else
    let probeTimeout = 0.5
    #endif
    let probe = RadioProbe(configuration: RadioProbe.Configuration(interval: 0.5, timeout: probeTimeout, port: 18_123))
    probe.hostProvider = { return (host: "127.0.0.1", port: 18_123) }
    probe.start()
    check(waitUntil(8.0) { probe.isReachable }, "监听时可达（attempts " + String(probe.probeAttempts) + "）")

    // 关闭监听 → RST（Connection refused）。2026-10-31 真机实测 OM5P:80 活着但拒绝：
    // ECONNREFUSED 证明 radio 主机在线，必须仍判可达；黑洞/超时路径的不可达判定
    // 由 OM5PReadinessTests.radioProbeClassification 覆盖，超时去抖的逐拍断言在
    // RadioProbeStabilityTests。
    let attemptsBeforeClose = probe.probeAttempts
    SocketCompat.closeSocket(listener)
    check(waitUntil(8.0) { probe.probeAttempts >= attemptsBeforeClose + 2 }, "关闭后新探测已运行")
    check(probe.isReachable, "监听关闭（RST）→ radio 主机仍在线")
    probe.stop()
}

// MARK: TCP 连接退避单测（无 TCP 监听的场景服务器 → 尝试数有界）

func tcpBackoffScenario() {
    let server = ScenarioServer() // 只有 UDP，1740 不监听
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    var captured: DSClient?
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { t in (enabled: t > 0.5, estop: false) },
        duration: 4.0,
        onClient: { captured = $0 }
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(sink.connectedCount >= 1, "退避场景：UDP 链路正常建立")
    if let client = captured {
        check(client.tcpConnectAttempts <= 6,
              "TCP 连接尝试有界（4s 内 " + String(client.tcpConnectAttempts) + " 次，无风暴则 ≤6）")
    } else {
        check(false, "退避场景：未捕获 client")
    }
}


// MARK: DSLog 编码/读取 单测

func dslogTests() {
    // 头部：版本 + 时间戳（1904 纪元）
    let date = Date(timeIntervalSinceReferenceDate: 800_000_000.5)
    let header = DSLogFormat.encodeHeader(version: 2, timestamp: date)
    check(header.count == 20, "dslog 头 20B（" + String(header.count) + "）")
    var hr = ByteReader(header)
    check(hr.u32be() == 2, "dslog 版本字段")
    _ = hr.u32be()
    let secs = hr.u32be() ?? 0
    check(abs(TimeInterval(secs) - (800_000_000.5 + DSLogFormat.mac1904Offset)) < 1.0, "dslog 1904 纪元时间戳")

    // 条目：已知值金样本
    var e = DSLogEntry()
    e.tripTimeMs = 3            // x/15 → 45
    e.packetLossPercent = 20    // x*4 → 5
    e.batteryVolts = 12.25      // 0x0C40
    e.cpuPercent = 25           // x/2 → 50
    e.brownout = true
    e.dsTeleop = true
    e.robotAuton = true
    e.dsDisabled = false
    e.canPercent = 30           // x/2 → 60
    let encoded = DSLogFormat.encodeEntry(e)
    check(encoded.count == 34, "dslog 条目 34B（" + String(encoded.count) + "）")
    check(Array(encoded[0..<2]) == [45, 5], "trip/loss 金样本")
    check(Array(encoded[2..<4]) == [0x0C, 0x40], "电池 12.25 金样本")
    check(encoded[4] == 50, "cpu 25% → 50")
    check(encoded[5] == 0xA3, "trace 位表：brownout 0x80 + dsTeleop 0x20 + robotAuton 0x02 + robotDisabled 0x01（默认真）= 0xA3，实际 0x" + String(encoded[5], radix: 16))
    check(encoded[6] == 60, "can 30% → 60")

    // PDP 打包回读：0-15 端口已知电流
    var currents = [Double](repeating: 0, count: 16)
    for i in 0..<16 { currents[i] = Double(i) * 1.25 + 0.125 }
    let packed = DSLogFormat.pdpPacked(currents)
    check(packed.count == 21, "PDP 21B")
    let decoded = DSLogFile.decodePDP(packed)
    for i in 0..<16 {
        check(abs(decoded[i] - currents[i]) < 0.1251, "PDP 端口 " + String(i) + " 回读（" + String(decoded[i]) + " vs " + String(currents[i]) + "）")
    }

    // 全文件往返
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("matchsticks-driver-staion-\(Int.random(in: 0...999_999)).dslog")
    let writer = try! DSLogWriter(fileURL: url, version: 2, timestamp: date)
    writer.append(e)
    var e2 = DSLogEntry()
    e2.batteryVolts = 11.5
    e2.packetLossPercent = 4
    writer.append(e2)
    writer.close()

    let raw = try! Data(contentsOf: url)
    let file = try! DSLogFile(fileURL: url)
    let direct = try! DSLogFile(data: raw)
    check(direct.entries.count == file.entries.count, "data/file 两路读取一致")
    check(file.version == 2, "读取器版本")
    check(file.entries.count == 2, "读取器条目数")
    check(abs(file.entries[0].batteryVolts - 12.25) < 0.005, "读取器电池（" + String(file.entries[0].batteryVolts) + "）")
    check(file.entries[0].brownout && file.entries[0].dsTeleop && file.entries[0].robotAuton, "读取器 trace 位（b=" + String(file.entries[0].brownout) + " t=" + String(file.entries[0].dsTeleop) + " a=" + String(file.entries[0].robotAuton) + " d=" + String(file.entries[0].dsDisabled) + "）")
    check(abs(file.entries[1].batteryVolts - 11.5) < 0.005, "读取器第二条目（" + String(file.entries[1].batteryVolts) + "）")
    try? FileManager.default.removeItem(at: url)
}

func dslogExtremeValues() {
    let invalid = DSLogEntry(tripTimeMs: .infinity, packetLossPercent: .infinity,
                             batteryVolts: .infinity, cpuPercent: .infinity,
                             canPercent: .nan, pdpCurrents: [.infinity])
    let invalidData = DSLogFormat.encodeEntry(invalid)
    check(invalidData.count == DSLogFormat.entrySize, "非有限遥测仍编码为完整 34B 条目")
    check(invalidData[0] == 0 && invalidData[1] == 0 && invalidData[4] == 0 && invalidData[6] == 0,
          "非有限 trip/loss/CPU/CAN 不触发 Int 转换陷阱")
    check(Array(invalidData[2..<4]) == [0, 0], "非有限电池编码为 0，不影响 trace 的默认失能位")

    let saturated = DSLogEntry(tripTimeMs: 1000, packetLossPercent: 4000,
                               batteryVolts: 1000, cpuPercent: 1000,
                               canPercent: 1000, pdpCurrents: [10000])
    let data = DSLogFormat.encodeEntry(saturated)
    check(data.count == DSLogFormat.entrySize, "超范围遥测仍编码为完整条目")
    check(data[0] == 255 && data[1] == 255 && data[4] == 255 && data[6] == 255,
          "超范围 trip/loss/CPU/CAN 饱和到 u8 上限而非崩溃")
    check(Array(data[2..<4]) == [255, 255], "超范围电池饱和到 u16 上限")
}


// MARK: 场景 6：录制 → 回放 → 解析 全链路（真实抓包回归的预演）

func recordReplayScenario() {
    let server = ScenarioServer()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)

    let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let recURL = dir.appendingPathComponent("matchsticks-driver-staion-e2e-\(Int.random(in: 0...999_999)).dsrec")
    let recorder = try! PacketRecorder(fileURL: recURL)
    let boot = Date()

    let sink = ClientSink()
    let client = DSClient()
    client.eventHandler = { sink.observe($0) }
    client.recordSink = { dir, data in recorder.record(dir, data) }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        snap.control.enabled = Date().timeIntervalSince(boot) > 0.5
        return snap
    }
    client.updateConfig { $0.manualIP = "127.0.0.1" }
    client.start()
    Thread.sleep(forTimeInterval: 3.0)
    client.stop()
    recorder.close()
    server.stop()

    // 回放录制的应答：逐组解码必须与实时会话解析一致
    let source = try! ReplaySource(fileURL: recURL)
    let controlCount = source.records.filter { $0.direction == .controlOut }.count
    let responseCount = source.records.filter { $0.direction == .responseIn }.count
    // 下限 8Hz × 3s（CI VM 定时器降频容差，见长跑注）
    check(controlCount >= 24, "录制：控制包 ≥24（" + String(controlCount) + "）")
    check(responseCount >= 24, "录制：应答包 ≥24（" + String(responseCount) + "）")
    let directlyDecoded = source.records.filter { $0.direction == .responseIn }
        .filter { NICodec.decodeResponse($0.payload) != nil }.count
    check(directlyDecoded == responseCount,
          "录制应答独立解码 100% 成功（" + String(directlyDecoded) + "/" + String(responseCount) + "）")

    var batches = 0
    var decoded = 0
    var lastSeq = -1
    var seqMonotonic = true
    var cursor = 0
    while cursor < source.records.count {
        let (batch, next) = source.responseBatch(from: cursor)
        cursor = next
        guard !batch.isEmpty else { break }
        batches += 1
        for payload in batch {
            if let p = NICodec.decodeResponse(payload) {
                decoded += 1
                if Int(p.seq) <= lastSeq { seqMonotonic = false }
                lastSeq = Int(p.seq)
            }
        }
    }
    check(decoded == responseCount, "回放解码 100% 成功（" + String(decoded) + "/" + String(responseCount) + "）")
    check(seqMonotonic, "回放序列号单调递增")
    check(batches >= 2, "回放按控制包边界正确分组（" + String(batches) + " 组）")
    try? FileManager.default.removeItem(at: recURL)
}

func replayResponseBatchTCPBoundaryTest() {
    let recURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("matchsticks-replay-boundary-\(Int.random(in: 0...999_999)).dsrec")
    let recorder = try! PacketRecorder(fileURL: recURL)
    recorder.record(.controlOut, Data([0]))
    recorder.record(.responseIn, Data([1]))
    recorder.record(.tcpOut, Data([2]))
    recorder.record(.responseIn, Data([3]))
    recorder.record(.controlOut, Data([4]))
    recorder.record(.responseIn, Data([5]))
    recorder.close()
    defer { try? FileManager.default.removeItem(at: recURL) }

    let source = try! ReplaySource(fileURL: recURL)
    let first = source.responseBatch(from: 0)
    check(first.batch == [Data([1]), Data([3])],
          "TCP 记录不得截断同一控制包的应答批次（got \(first.batch.map { Array($0) })）")
    check(first.next == 4, "第一批游标停在下一个 controlOut（got \(first.next)）")
    let second = source.responseBatch(from: first.next)
    check(second.batch == [Data([5])], "下一控制包的应答仍独立成组（got \(second.batch.map { Array($0) })）")
    check(second.next == source.records.count, "末尾游标前进到记录结束（got \(second.next)/\(source.records.count)）")
}

import Foundation
import DSCore
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// MARK: - Phase 2 验证套件：安全逻辑单测 + 场景级集成测试
// 场景覆盖（红线 3 的验证证据链）：E-Stop 锁存与复位 / roboRIO 重启断联与恢复 /
// UI 冻结看门狗冻结使能 / brownout 解码 / 30s 长跑稳定性。

/// bind 并断言成功。**此前所有 bind 返回值都被丢弃**，症状是「应答数为 0」的
/// 误导性失败——真凶往往是残留的 MatchSticksDriverStaion/MatchSticksDriverStaionSim 进程占着 1110/1150（2026-09-16
/// 通宵段就因残留实例误判过一次负向测试）。失败时给出可执行的排查提示。
@discardableResult
func bindChecked(_ sock: Int32, port: UInt16, host: String = "127.0.0.1", soft: Bool = false, what: String) -> Bool {
    guard sock >= 0 else { check(false, "\(what)：套接字创建失败"); return false }
    // DS 现在按真机要求 bind 1150；测试应答器保持临时源端口，避免同机抢端口。
    if soft && port == NICodec.udpResponsePort { return true }
    guard var addr = SocketCompat.address(host, port: port) else {
        check(false, "\(what)：非数字主机 \(host)")
        return false
    }
    let rc = SocketCompat.bindSocket(sock, &addr)
    if rc != 0 {
        guard soft else {
            let held = portInUse(port)
            check(false, "\(what)：bind \(host):\(port) 失败（errno \(SocketCompat.lastError)）"
                + (held ? " —— 端口被占用，先 `pgrep -lf MatchSticksDriverStaion` 清残留进程"
                        : "（端口探测空闲，可能是权限问题）"))
            return false
        }
        return false    // soft：调用方自行降级，不计失败
    }
    return true
}

/// 端口是否已被别的进程占用（用一次性 bind 探测，失败 = 占用）
func portInUse(_ port: UInt16) -> Bool {
    let s = SocketCompat.udpSocket()
    guard s >= 0 else { return false }
    defer { SocketCompat.closeSocket(s) }
    var addr = SocketCompat.loopbackAddress(port: port)
    return SocketCompat.bindSocket(s, &addr) != 0
}

final class MRCResponder {
    private let controlPort: UInt16
    var rxSock: Int32 = -1
    var txSock: Int32 = -1
    private(set) var packets = 0        // 通过 MRC 解码的包
    private(set) var rawPackets = 0     // 线缆上收到的包（含被拒的）
    private(set) var sawEnabled = false
    private(set) var sawAuto = false
    private var stopFlag = false
    private var seq: UInt16 = 0

    init(controlPort: UInt16 = NICodec.udpControlPort) {
        self.controlPort = controlPort
    }

    func start() {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        _ = SocketCompat.setNonBlocking(rxSock)
        guard bindChecked(rxSock, port: controlPort, what: "MRC 应答器 控制口") else { return }
        // soft 恒不绑 1150（DS 按真机要求占用该口）；应答器从临时源端口回送 DS 1150，语义不变
        _ = bindChecked(txSock, port: NICodec.udpResponsePort, soft: true,
                        what: "MRC 应答器 应答口（未绑上则退回临时源端口，不影响本场景）")
        Thread.detachNewThread { [weak self] in self?.loop() }
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.02); continue }
            rawPackets += 1
            guard let packet = MRCPackets.decodeControl(Data(buf[0..<n])) else { continue }
            packets += 1
            if packet.control.enabled { sawEnabled = true }
            if packet.control.autonomous { sawAuto = true }

            seq &+= 1
                        // 0x2E 手柄输出：槽 0 联调确定值，编码走 MRCPackets.slotOutputsTag——
            // 场景断言「DS 侧解码 = 同值」，金样本断言「线上字节 = 编码器输出」
            let payload = MRCPackets.slotOutputsTag([MRCSlotOutput.loopbackPattern])
            let reply = MRCPackets.replyPacket(seq: packet.seq, mode: packet.control.autonomous ? .autonomous : .teleoperated,
                                               enabled: packet.control.enabled && !packet.control.estop,
                                               batteryVolts: 12.1,
                                               payload: payload)
            _ = SocketCompat.sendDatagram(txSock, reply, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

// MARK: ScenarioServer：可编程 roboRIO 应答器（默认 1110/1150；可换隔离端口，避免与残留进程/实机互踩）

final class ScenarioServer {
    let lock = NSLock()
    private(set) var packets = 0
    private(set) var sawEnabled = false
    private(set) var sawEstopRequested = false
    private(set) var sawRestartCode = false
    private(set) var sawReboot = false
    private(set) var lastStatusRaw: UInt8 = 0
    private(set) var enabledEchoCount = 0
    private(set) var disabledEchoCount = 0

    var brownoutForPackets = 0
    /// 每个控制包回几条应答：>1 用于复现「应答数超过发送数」的统计窗口
    var repliesPerPacket = 1
    private var estopLatched = false
    private var outageStart: Date?
    private var codeRestartAt: Date?
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    let controlPort: UInt16
    let responsePort: UInt16

    init(controlPort: UInt16 = NICodec.udpControlPort,
         responsePort: UInt16 = NICodec.udpResponsePort) {
        self.controlPort = controlPort
        self.responsePort = responsePort
    }

    @discardableResult
    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        _ = SocketCompat.setNonBlocking(rxSock)
        SocketCompat.setReuseAddress(rxSock)
        guard bindChecked(rxSock, port: controlPort, what: "场景应答器 控制口") else { return false }
        // 应答口绑不上时用内核临时源端口：DS 只按源地址/源端口收应答，语义不变
        _ = bindChecked(txSock, port: responsePort, soft: true, what: "场景应答器 应答口")
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        var seq: UInt16 = 0
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.02); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            lock.lock()
            packets += 1
            if packet.control.enabled { sawEnabled = true }
            if packet.control.estop { sawEstopRequested = true; estopLatched = true }
            if packet.request.restartCode { sawRestartCode = true; estopLatched = false; codeRestartAt = Date() }
            if packet.request.rebootRoboRIO { sawReboot = true; outageStart = Date() }

            // 重启断联 3s → 代码重启 1.5s → 恢复
            if let outage = outageStart {
                if Date().timeIntervalSince(outage) < 3.0 { lock.unlock(); continue }
                outageStart = nil
                codeRestartAt = Date()
            }
            let codeStarting = codeRestartAt.map { Date().timeIntervalSince($0) < 1.5 } ?? false
            let enabled = packet.control.enabled && !estopLatched && !codeStarting

            seq &+= 1
            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var status = RobotStatus()
            status.estop = estopLatched
            status.brownout = packets <= brownoutForPackets
            status.codeStarting = codeStarting
            status.enabled = enabled
            status.mode = packet.control.mode
            lastStatusRaw = status.raw
            if enabled { enabledEchoCount += 1 } else { disabledEchoCount += 1 }
            w.u8(status.raw)
            var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = !enabled
            w.u8(trace.raw)
            w.u16be(status.brownout ? 0x06E0 : 0x0C40) // brownout 6.875V / 12.25V
            w.u8(0)
            var ram = ByteWriter(); ram.u32be(1); ram.u32be(2)
            NICodec.appendTag(0x06, ram.data, to: &w)
            lock.unlock()

            for _ in 0 ..< max(1, repliesPerPacket) {
                _ = SocketCompat.sendDatagram(txSock, w.data, &src)
            }
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

// MARK: 测试用 DS 客户端收集器

final class ClientSink: @unchecked Sendable {
    let lock = NSLock()
    var connectedCount = 0
    var disconnectedCount = 0
    var autoDisabled = 0
    var watchdogTripped = 0
    var watchdogRecovered = 0
    var responses = 0
    var sawBrownout = false
    var sawEstopStatus = false
    var estopClearedAfterLatch = false
    var estopStatusHistory: [Bool] = []
    var batteryOK = false
    // TCP 1740 正向链路（2026-09-18 前从未被自动化覆盖）
    var versions: [NICodec.VersionEntry] = []
    var tcpStdout: [String] = []
    var tcpErrors: [NICodec.ErrorMessage] = []
    var disableFaults: (comms: UInt16, twelveV: UInt16)?
    var railFaults: (sixV: UInt16, fiveV: UInt16, threeV: UInt16)?
    var tcpEventsSeen = 0
    var statsEvents = 0
    var lastLoss: Double = -1
    var sawRxExceedTx = false
    var lastJoystickOutputs: [JoystickOutput] = []

    func observe(_ event: DSClient.Event) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .commState(.connected): connectedCount += 1
        case .commState(.searching): disconnectedCount += 1
        case .autoDisabled: autoDisabled += 1
        case .watchdogTripped: watchdogTripped += 1
        case .watchdogRecovered: watchdogRecovered += 1
        case .tcpEvent(let e):
            tcpEventsSeen += 1
            switch e {
            case .versions(let list): versions.append(contentsOf: list)
            case .error(let m): tcpErrors.append(m)
            case .stdout(let m): tcpStdout.append(m.message)
            case .disableFaults(let c, let t): disableFaults = (c, t)
            case .railFaults(let s, let f, let th): railFaults = (s, f, th)
            case .unknown: break
            }
        case .stats(let loss, _, let tx, let rx, _):
            statsEvents += 1
            lastLoss = loss
            if rx > tx { sawRxExceedTx = true }
        case .response(let p):
            responses += 1
            if !p.joystickOutputs.isEmpty { lastJoystickOutputs = p.joystickOutputs }
            if p.batteryVoltage > 3.0 { batteryOK = true }
            if p.status.brownout { sawBrownout = true }
            estopStatusHistory.append(p.status.estop)
            if p.status.estop { sawEstopStatus = true }
            if sawEstopStatus, !p.status.estop { estopClearedAfterLatch = true }
        default: break
        }
    }
}

/// 场景化客户端跑法：手动 IP 127.0.0.1，收集事件，返回 sink
func runScenarioClient(heartbeatStale: @escaping (Double) -> Bool,
                       intent: @escaping (Double) -> (enabled: Bool, estop: Bool),
                       actions: [(at: Double, run: (DSClient) -> Void)] = [],
                       duration: Double,
                       onClient: ((DSClient) -> Void)? = nil,
                       descriptors: [NICodec.JoystickDescriptor] = [],
                       protocolKind: DSClient.ProtocolKind = .ni) -> ClientSink {
    let sink = ClientSink()
    let boot = Date()
    let client = DSClient()
    onClient?(client)
    client.eventHandler = { sink.observe($0) }
    client.heartbeatAge = { heartbeatStale(Date().timeIntervalSince(boot)) ? 1.0 : 0.0 }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        let i = intent(Date().timeIntervalSince(boot))
        snap.control.enabled = i.enabled
        snap.control.estop = i.estop
        snap.joystickDescriptors = descriptors
        return snap
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.protocolKind = protocolKind
    }
    client.start()
    for action in actions {
        let wait = action.at - Date().timeIntervalSince(boot)
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        action.run(client)
    }
    let rest = duration - Date().timeIntervalSince(boot)
    if rest > 0 { Thread.sleep(forTimeInterval: rest) }
    client.stop()
    return sink
}

// MARK: 场景 1：E-Stop 锁存 → 重启代码复位（First DS 语义，端到端）

func estopLatchScenario() {
    let server = ScenarioServer()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { t in
            (enabled: t > 0.5 && t < 4.0, estop: t > 1.0 && t < 2.0) // 1.0–2.0s 发 E-Stop 位
        },
        actions: [
            (2.2, { $0.sendRequestPulse(RequestWord(rebootRoboRIO: false, restartCode: true)) }) // 复位锁存
        ],
        duration: 4.5
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(server.sawEnabled, "estop 场景：使能意图到达模拟器")
    check(server.sawEstopRequested, "estop 场景：E-Stop 位到达模拟器")
    check(server.sawRestartCode, "estop 场景：重启代码脉冲到达模拟器")
    check(sink.sawEstopStatus, "estop 场景：DS 收到 E-Stop 锁存状态")
    check(sink.estopClearedAfterLatch, "estop 场景：复位后 E-Stop 状态解除")
}

// MARK: 场景 2：重启 roboRIO → 断联 autoDisable → 恢复重连

func rebootOutageScenario() {
    let server = ScenarioServer()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { t in (enabled: t > 0.5, estop: false) },
        actions: [
            (1.5, { $0.sendRequestPulse(RequestWord(rebootRoboRIO: true, restartCode: false)) })
        ],
        duration: 8.0
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(server.sawReboot, "reboot 场景：重启请求到达模拟器")
    check(sink.autoDisabled >= 1, "reboot 场景：断联触发自动失能（\(sink.autoDisabled) 次）")
    check(sink.disconnectedCount >= 1, "reboot 场景：通信状态转为搜索")
    check(sink.connectedCount >= 2, "reboot 场景：恢复后重连（连接 \(sink.connectedCount) 次）")
}

// MARK: 场景 3：UI 冻结看门狗 → 冻结使能输出 → 恢复

func watchdogScenario() {
    let server = ScenarioServer()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { t in t > 1.0 && t < 2.5 }, // 1.0–2.5s 模拟主线程冻结
        // 上层在冻结期间落下失能（真实应用由 watchdogTripped 事件驱动），3.0s 明确重新使能：
        // 看门狗触发后使能不会随心跳恢复自动回来
        intent: { t in (enabled: (t > 0.5 && t < 1.6) || t > 3.0, estop: false) },
        duration: 4.5
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(sink.watchdogTripped >= 1, "watchdog 场景：触发冻结事件")
    check(sink.watchdogRecovered >= 1, "watchdog 场景：恢复事件")
    check(server.enabledEchoCount > 0, "watchdog 场景：冻结前 / 明确重新使能后使能正常发送（\(server.enabledEchoCount) 包）")
    check(server.disabledEchoCount > 0, "watchdog 场景：冻结窗口内使能被压制为失能（\(server.disabledEchoCount) 包）")
}

// MARK: 场景 4：brownout 解码

func brownoutScenario() {
    let server = ScenarioServer()
    server.brownoutForPackets = 60 // 前 ~1.2s 的应答全带 brownout
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { _ in (enabled: false, estop: false) },
        duration: 2.5
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(sink.sawBrownout, "brownout 场景：DS 解码到 brownout 状态")
}

// MARK: 场景 5：30s 长跑（稳定性 + 丢包）

func longRunScenario() {
    let server = ScenarioServer()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { t in (enabled: t > 1.0, estop: false) },
        duration: 30.0
    )
    server.stop()
    sink.lock.lock()
    let responses = sink.responses
    let autoDisabled = sink.autoDisabled
    sink.lock.unlock()
    // 下限 8Hz：本地 50Hz / CI 共享 VM GCD 定时器 ~15Hz 均应通过，仍能抓住本地明显退化
    check(responses >= 240, "长跑：30s 应答数 ≥240@8Hz 下限（" + String(responses) + "）")
    check(server.packets >= 240, "长跑：控制包数 ≥240@8Hz 下限（" + String(server.packets) + "）")
    check(server.enabledEchoCount >= 120, "长跑：使能回显持续（" + String(server.enabledEchoCount) + " 包）")
    check(autoDisabled == 0, "长跑：全程无意外断联")
}

// MARK: SafetyGate 单测

func safetyGateTests() {
    var s = SafetyGate.State()
    s.commConnected = true
    check(SafetyGate.canEnable(s), "连通+健康+无锁存 → 允许")
    check(SafetyGate.canEnable(s), "重复评估幂等")

    s.estopEngaged = true
    if case .deny(let reason) = SafetyGate.evaluateEnable(s) {
        check(reason.contains("E-Stop"), "E-Stop 锁存拒绝并给原因")
    } else { check(false, "E-Stop 应拒绝") }

    s.estopEngaged = false
    s.commConnected = false
    if case .deny = SafetyGate.evaluateEnable(s) { } else { check(false, "断联应拒绝") }
    s.commConnected = true
    s.watchdogHealthy = false
    if case .deny(let reason) = SafetyGate.evaluateEnable(s) {
        check(reason.contains("心跳") || reason.contains("heartbeat"), "看门狗异常拒绝并给原因")
    } else { check(false, "看门狗应拒绝") }

    s.watchdogHealthy = true
    s.currentlyEnabled = true
    check(SafetyGate.canEnable(s), "安全条件仍满足时重复使能幂等放行")
    for alreadyEnabled in [false, true] {
        for estop in [false, true] {
            for connected in [false, true] {
                for healthy in [false, true] {
                    for ready in [false, true] {
                        let state = SafetyGate.State(commConnected: connected, watchdogHealthy: healthy,
                            estopEngaged: estop, currentlyEnabled: alreadyEnabled, globalEstopReady: ready)
                        let expected: SafetyGate.Decision
                        if estop { expected = .deny(reason: tr("E-Stop 已触发，先复位（Esc+I 或重启代码）")) }
                        else if !connected { expected = .deny(reason: tr("无机器人连接")) }
                        else if !healthy { expected = .deny(reason: tr("控制环心跳异常")) }
                        else if !ready { expected = .deny(reason: SafetyGate.globalEstopUnavailableReason) }
                        else { expected = .allow }
                        check(SafetyGate.evaluateEnable(state) == expected, "使能安全门优先级 \(state)")
                        check(SafetyGate.evaluateEnable(state) == expected, "重复评估幂等 \(state)")
                        check(SafetyGate.canEnableNow(state) == (!alreadyEnabled && expected == .allow),
                              "按钮与使能门禁一致 \(state)")
                    }
                }
            }
        }
    }

    // canEnableNow = UI 可用性（按钮该不该可点）：与 evaluateEnable 的「放行」语义不同
    s.estopEngaged = false
    check(!SafetyGate.canEnableNow(s), "已使能 → Enable 按钮不可点（防计时器复位）")
    s.currentlyEnabled = false
    check(SafetyGate.canEnableNow(s), "未使能 + 连通 + 健康 → 可点")
    s.estopEngaged = true
    check(!SafetyGate.canEnableNow(s), "E-Stop 锁存 → 不可点")
    s.estopEngaged = false
    s.commConnected = false
    check(!SafetyGate.canEnableNow(s), "断联 → 不可点")

    check(!SafetyGate.State().remoteEstopReported, "远端急停默认关闭，兼容既有调用方")
    let remote = SafetyGate.State(commConnected: true, currentlyEnabled: true, remoteEstopReported: true)
    if case .deny(let reason) = SafetyGate.evaluateEnable(remote) {
        check(reason.contains("仍报告急停") || reason.contains("still reports E-Stop"),
              "远端急停即使重复使能也拒绝并说明原因")
    } else {
        check(false, "远端急停必须拒绝使能")
    }
}

// MARK: hatswitch → POV 角度（三种 macOS 描述器实现）

func povHatTests() {
    // 0…7 无中立位：直序（旧行为保持，不回归）
    check(JoystickData.povAngle(raw: 0, logicalMin: 0, logicalMax: 7) == 0, "0…7：0 → 0°")
    check(JoystickData.povAngle(raw: 7, logicalMin: 0, logicalMax: 7) == 315, "0…7：7 → 315°")
    check(JoystickData.povAngle(raw: 8, logicalMin: 0, logicalMax: 7) == -1, "0…7：越界 → 未按")
    check(JoystickData.povAngle(raw: -1, logicalMin: 0, logicalMax: 7) == -1, "0…7：负值 → 未按")

    // 0…8 含中立（HID「Not detected」= 0）：0 未按，1…8 → 0…315
    check(JoystickData.povAngle(raw: 0, logicalMin: 0, logicalMax: 8) == -1, "0…8：归位 0 → 未按（旧实现误报 0°）")
    check(JoystickData.povAngle(raw: 1, logicalMin: 0, logicalMax: 8) == 0, "0…8：1 → 0°")
    check(JoystickData.povAngle(raw: 8, logicalMin: 0, logicalMax: 8) == 315, "0…8：8 → 315°（旧实现误报未按）")
    check(JoystickData.povAngle(raw: 9, logicalMin: 0, logicalMax: 8) == -1, "0…8：越上界 → 未按")

    // 1…8（0 为越界中立）
    check(JoystickData.povAngle(raw: 0, logicalMin: 1, logicalMax: 8) == -1, "1…8：0 → 未按（旧实现误报 0°）")
    check(JoystickData.povAngle(raw: 3, logicalMin: 1, logicalMax: 8) == 90, "1…8：3 → 90°（旧实现偏移 45°）")

    // 畸形描述器（空范围）不得崩溃
    check(JoystickData.povAngle(raw: 1, logicalMin: 5, logicalMax: 2) == -1, "倒置范围 → 未按")
}

// MARK: PracticeSequencer 单测

func practiceSequencerTests() {
    var seq = PracticeSequencer(config: .init(autoTime: 1.0, teleopTime: 1.0, delayTime: 0.5))
    var events: [PracticeSequencer.Event] = []
    events += seq.start()
    check(seq.phase == .delayBeforeAuto && abs(seq.remaining - 0.5) < 0.001, "起始：延迟阶段")

    // 0.5s 延迟 → auto
    for _ in 0..<5 { events += seq.tick(0.1) }
    check(seq.phase == .autonomous, "0.5s 后进入 Auto")
    check(events.contains(.enable), "Auto 进入时发出使能")
    check(events.contains(.entered(.autonomous)), "Auto 阶段切换事件")

    // 1.0s auto → 延迟 + 失能
    events = []
    for _ in 0..<10 { events += seq.tick(0.1) }
    check(seq.phase == .delayBeforeTeleop, "Auto 结束进入 TeleOp 延迟")
    check(events.contains(.disable), "Auto 结束发出失能")
    check(events.contains(.entered(.delayBeforeTeleop)), "延迟阶段事件")

    // 0.5s → teleop + 使能
    events = []
    for _ in 0..<5 { events += seq.tick(0.1) }
    check(seq.phase == .teleoperated, "进入 TeleOp")
    check(events.contains(.enable), "TeleOp 使能")

    // 1.0s → finish + 失能
    events = []
    for _ in 0..<10 { events += seq.tick(0.1) }
    check(seq.phase == .finished, "全程结束")
    check(events.contains(.disable) && events.contains(.finished), "结束失能")

    // idle 后 tick 无事件
    check(seq.tick(0.1).isEmpty, "结束后 tick 空转")

    // A-Stop 中途
    var seq2 = PracticeSequencer(config: .init(autoTime: 10, teleopTime: 10, delayTime: 1))
    _ = seq2.start()
    for _ in 0..<5 { _ = seq2.tick(0.1) } // 仍在延迟
    let abortEvents = seq2.abort()
    check(seq2.phase == .finished, "A-Stop 后 finished")
    check(abortEvents.contains(.disable) && abortEvents.contains(.aborted), "A-Stop 发失能")
    check(seq2.abort().isEmpty, "重复 A-Stop 幂等")

    check(PracticeTimingPreset.all.map(\.year) == [2022, 2023, 2024, 2025, 2026], "年份预设覆盖 2022–2026")
    let expectedPresets: [(year: Int, auto: Double, teleop: Double, transition: Double, warning: Double?)] = [
        (2022, 15, 135, 0, 30),
        (2023, 15, 135, 3, 30),
        (2024, 15, 135, 3, 20),
        (2025, 15, 135, 3, 20),
        (2026, 20, 140, 3, nil),
    ]
    for expected in expectedPresets {
        guard let preset = PracticeTimingPreset.forYear(expected.year) else {
            check(false, "缺少 \(expected.year) 官方时序")
            continue
        }
        check(preset.autoTime == expected.auto && preset.teleopTime == expected.teleop && preset.teleopDelay == expected.transition,
              "\(expected.year) 官方 Auto/Teleop/过渡时长")
        check(preset.endgameWarningTime == expected.warning, "\(expected.year) 官方提示音剩余时间")
    }

    for expected in [(remaining: 30.0, tick: 1050), (remaining: 20.0, tick: 1150)] {
        var warningSequence = PracticeSequencer(config: .init(
            autoTime: 15, teleopTime: 135, delayTime: 0, startDelay: 0,
            teleopWarningTime: expected.remaining
        ))
        _ = warningSequence.start()
        for _ in 0..<150 { _ = warningSequence.tick(0.1) }
        var warningTicks: [Int] = []
        for tick in 1...1350 {
            if warningSequence.tick(0.1).contains(.endgameWarning) { warningTicks.append(tick) }
        }
        check(warningTicks == [expected.tick], "Teleop 剩余 \(Int(expected.remaining)) 秒时仅发一次提示事件")
    }

    // 开始前等待与 Auto→Teleop 是独立时长；0 秒不应再空耗一个 tick。
    var split = PracticeSequencer(config: .init(autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 0))
    var splitEvents = split.start()
    check(split.phase == .autonomous && split.remaining == 20 && splitEvents.contains(.enable), "0 秒开始等待直接进入 Auto")
    for _ in 0..<200 { splitEvents = split.tick(0.1) }
    check(split.phase == .delayBeforeTeleop && abs(split.remaining - 3) < 0.001, "Auto 后独立使用 3 秒过渡")

    var direct = PracticeSequencer(config: .init(autoTime: 15, teleopTime: 135, delayTime: 0, startDelay: 0))
    _ = direct.start()
    for _ in 0..<150 { splitEvents = direct.tick(0.1) }
    check(direct.phase == .teleoperated && direct.remaining == 135 && !splitEvents.contains(.disable),
          "2022 零过渡直接 Auto→Teleop 且不额外失能")

    var independentStart = PracticeSequencer(config: .init(autoTime: 1, teleopTime: 1, delayTime: 3, startDelay: 2))
    _ = independentStart.start()
    check(independentStart.phaseDuration == 2, "开始阶段进度使用独立 startDelay")

    var rebuilt = PracticeSequencer(config: .init(
        autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 0,
        teleopBreakdown: .init(transitionShift: 10, allianceShift: 25, endgame: 30)
    ))
    _ = rebuilt.start()
    for _ in 0..<200 { _ = rebuilt.tick(0.1) }
    for _ in 0..<30 { splitEvents = rebuilt.tick(0.1) }
    check(rebuilt.phase == .transitionShift && rebuilt.remaining == 10 && splitEvents.contains(.enable),
          "2026 Teleop 从 10 秒 Transition Shift 开始")
    for _ in 0..<100 { splitEvents = rebuilt.tick(0.1) }
    check(rebuilt.phase == .allianceShift1 && rebuilt.remaining == 25 && !splitEvents.contains(.disable),
          "Transition Shift 后进入 Shift 1 且不额外失能")
    for _ in 0..<250 { _ = rebuilt.tick(0.1) }
    check(rebuilt.phase == .allianceShift2, "进入 Alliance Shift 2")
    for _ in 0..<250 { _ = rebuilt.tick(0.1) }
    check(rebuilt.phase == .allianceShift3, "进入 Alliance Shift 3")
    for _ in 0..<250 { _ = rebuilt.tick(0.1) }
    check(rebuilt.phase == .allianceShift4, "进入 Alliance Shift 4")
    for _ in 0..<250 { _ = rebuilt.tick(0.1) }
    check(rebuilt.phase == .endgame && rebuilt.remaining == 30, "四次 Shift 后进入 30 秒 Endgame")
    for _ in 0..<300 { splitEvents = rebuilt.tick(0.1) }
    check(rebuilt.phase == .finished && splitEvents.contains(.disable) && splitEvents.contains(.finished),
          "Endgame 结束后失能并完成练习")
}

// MARK: PracticeSequencer 大 dt 追赶（主 runloop 停顿后按真实 elapsed 推进到正确阶段）

private func practiceControlEvents(_ events: [PracticeSequencer.Event]) -> [PracticeSequencer.Event] {
    events.filter { event in
        if case .countdown = event { return false }
        return true
    }
}

private func practiceCountdownCues(_ events: [PracticeSequencer.Event]) -> [PracticeCountdownCue] {
    events.compactMap { event in
        guard case .countdown(let cue) = event else { return nil }
        return cue
    }
}

func practiceSequencerCatchUpTests() {
    // 跨阶段余量：开始等待 2s，一次 2.5s 的 dt 应让 Auto 从 19.5 起算，而不是从满 20 重新开始
    var carried = PracticeSequencer(config: .init(autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 2))
    _ = carried.start()
    let carriedEvents = carried.tick(2.5)
    check(carried.phase == .autonomous, "大 dt 跨过开始等待后进入 Auto")
    check(abs(carried.remaining - 19.5) < 1e-9, "跨阶段余量带入 Auto：剩余 19.5，实际 \(carried.remaining)")
    check(practiceControlEvents(carriedEvents) == [.entered(.autonomous), .enable],
          "跨阶段只发一次进入与使能")
    check(practiceCountdownCues(carriedEvents) == [.go], "跨阶段进入 Auto 只发一次 go")
    check(carriedEvents.filter { $0 == .enable }.count == 1, "跨阶段不重复 Auto 使能")

    // 一次 dt 跨三个阶段：事件序列与逐 0.1s 推进完全一致，最终状态一致
    var jumped = PracticeSequencer(config: .init(autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 2))
    _ = jumped.start()
    let jumpedEvents = jumped.tick(25.5)
    check(jumped.phase == .teleoperated, "25.5s 后已在 Teleop，实际 \(jumped.phase)")
    check(abs(jumped.remaining - 139.5) < 1e-9, "余量穿过三个阶段后 Teleop 剩余 139.5，实际 \(jumped.remaining)")
    var stepped = PracticeSequencer(config: .init(autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 2))
    _ = stepped.start()
    var steppedEvents: [PracticeSequencer.Event] = []
    for _ in 0..<255 { steppedEvents += stepped.tick(0.1) }
    check(practiceControlEvents(jumpedEvents) == practiceControlEvents(steppedEvents),
          "一次大 dt 与 255 次小 tick 的控制事件序列相同")
    check(practiceCountdownCues(jumpedEvents) == [.go], "大 dt 跨过等待只报当前 go，不补数字")
    check(stepped.phase == .teleoperated && abs(stepped.remaining - jumped.remaining) < 1e-9,
          "两种推进方式的最终阶段与剩余一致")
    check(jumpedEvents.filter { $0 == .enable }.count == 2 && jumpedEvents.filter { $0 == .disable }.count == 1,
          "追赶不重复使能/失能：进入 Auto 与 Teleop 各使能一次、过渡失能一次")

    // 超过全程的 dt：按顺序失能 + 结束，之后空转
    var overrun = PracticeSequencer(config: .init(autoTime: 15, teleopTime: 135, delayTime: 3, startDelay: 2))
    _ = overrun.start()
    let overrunEvents = overrun.tick(1_000)
    check(overrun.phase == .finished && overrun.remaining == 0, "超长 dt 直接结束且剩余为 0")
    check(practiceControlEvents(overrunEvents) == [.entered(.autonomous), .enable, .entered(.delayBeforeTeleop), .disable,
                                                   .entered(.teleoperated), .enable, .disable, .finished],
          "超长 dt 控制事件顺序：进入 → 使能 → 失能 → 使能 → 失能 → 结束，实际 \(overrunEvents)")
    check(practiceCountdownCues(overrunEvents) == [.go], "超长 dt 倒数仍只发一次 go")
    check(overrun.tick(5).isEmpty, "结束后大 dt 空转")

    // Teleop 内提示与结束落在同一 tick：提示先于失能
    var warned = PracticeSequencer(config: .init(
        autoTime: 15, teleopTime: 135, delayTime: 0, startDelay: 0, teleopWarningTime: 30
    ))
    _ = warned.start()
    let warnedEvents = warned.tick(151)
    check(warned.phase == .finished, "提示与结束同 tick 时练习结束")
    check(warnedEvents == [.entered(.teleoperated), .enable, .endgameWarning, .disable, .finished],
          "提示 → 失能 → 结束的顺序不变，实际 \(warnedEvents)")

    // 2026 子阶段：余量穿过 Auto → 过渡 → Transition Shift，进入 Shift 1 时已扣 0.5s
    var rebuilt = PracticeSequencer(config: .init(
        autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 0,
        teleopBreakdown: .init(transitionShift: 10, allianceShift: 25, endgame: 30)
    ))
    _ = rebuilt.start()
    let rebuiltEvents = rebuilt.tick(33.5)
    check(rebuilt.phase == .allianceShift1 && abs(rebuilt.remaining - 24.5) < 1e-9,
          "余量穿过 Transition Shift 后 Shift 1 剩余 24.5，实际 \(rebuilt.phase) \(rebuilt.remaining)")
    check(rebuiltEvents == [.entered(.delayBeforeTeleop), .disable, .entered(.transitionShift), .enable,
                            .entered(.allianceShift1)],
          "子阶段切换事件顺序不变，实际 \(rebuiltEvents)")

    // 0 时长子阶段不得死循环，余量继续向后传递直到结束
    var zeroPhases = PracticeSequencer(config: .init(
        autoTime: 5, teleopTime: 0, delayTime: 0, startDelay: 0,
        teleopBreakdown: .init(transitionShift: 0, allianceShift: 0, endgame: 0)
    ))
    _ = zeroPhases.start()
    let zeroEvents = zeroPhases.tick(5.5)
    check(zeroPhases.phase == .finished, "全 0 时长子阶段一次 tick 内走完")
    check(zeroEvents == [.entered(.transitionShift), .enable, .entered(.allianceShift1), .entered(.allianceShift2),
                         .entered(.allianceShift3), .entered(.allianceShift4), .entered(.endgame), .disable, .finished],
          "0 时长子阶段事件顺序保持，实际 \(zeroEvents)")

    // 浮点噪声不是余量：250 次 0.1s 恰好走完 25s 开始等待，下一阶段必须仍是整长
    var noise = PracticeSequencer(config: .init(autoTime: 20, teleopTime: 140, delayTime: 3, startDelay: 25))
    _ = noise.start()
    for _ in 0..<250 { _ = noise.tick(0.1) }
    check(noise.phase == .autonomous && noise.remaining == 20,
          "累加浮点误差不当作余量带入下一阶段，实际 \(noise.remaining)")

    // A-Stop：追赶后的阶段里仍立即失能并结束
    let abortEvents = jumped.abort()
    check(jumped.phase == .finished && abortEvents == [.disable, .aborted, .finished],
          "A-Stop 在追赶后的阶段仍立即失能结束")
}

// MARK: PacketRecorder / ReplaySource 单测

func recorderTests() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let url = dir.appendingPathComponent("matchsticks-driver-staion-test-\(Int.random(in: 0...999_999)).dsrec")

    let recorder = try! PacketRecorder(fileURL: url)
    recorder.record(.controlOut, Data([1, 2, 3]))
    recorder.record(.responseIn, Data([0x0A]))
    recorder.record(.responseIn, Data([0x0B, 0x0C]))
    recorder.record(.controlOut, Data([4]))
    recorder.record(.responseIn, Data([0x0D]))
    recorder.record(.tcpOut, Data([0xDE, 0xAD]))
    recorder.close()

    let source = try! ReplaySource(fileURL: url)
    check(source.records.count == 6, "记录数 6，实际 \(source.records.count)")
    check(source.tcpOutFrames.count == 1 && source.tcpOutFrames[0] == Data([0xDE, 0xAD]), "tcpOut 帧提取")

    let batch1 = source.responseBatch(from: 0)
    check(batch1.batch.count == 2 && batch1.batch[0] == Data([0x0A]), "第一组应答 2 条，止于下一个 controlOut")
    let batch2 = source.responseBatch(from: batch1.next)
    check(batch2.batch == [Data([0x0D])], "第二组应答跨 controlOut 正确分组")

    // 容错：坏魔数拒绝；仅头部的空记录容许
    check((try? ReplaySource(data: Data("BADHEADER!!".utf8))) == nil, "坏魔数拒绝")
    check((try? ReplaySource(data: Data(PacketRecorder.magic.utf8))) != nil, "仅头部空记录容许")
    check((try? ReplaySource(data: Data(PacketRecorder.magic.utf8) + Data([1]))) == nil, "截断记录拒绝")
    try? FileManager.default.removeItem(at: url)
}

func recorderConcurrentCloseTests() {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-recorder-concurrent-\(UUID().uuidString).dsrec")
    let recorder = try! PacketRecorder(fileURL: url)
    defer {
        recorder.close()
        try? FileManager.default.removeItem(at: url)
    }
    let writers = 8
    let writesPerWriter = 200
    let queue = DispatchQueue(label: "matchsticks.recorder.concurrent-test", attributes: .concurrent)
    let group = DispatchGroup()
    for writer in 0..<writers {
        group.enter()
        queue.async {
            for index in 0..<writesPerWriter {
                recorder.record(.controlOut, Data([UInt8(writer), UInt8(index), 0x5A]))
            }
            group.leave()
        }
    }
    group.enter()
    queue.async {
        recorder.close()
        group.leave()
    }
    guard group.wait(timeout: .now() + 10) == .success else {
        check(false, "并发写入与关闭在 10 秒内完成，无死锁")
        return
    }
    recorder.close()
    recorder.record(.controlOut, Data([0xFF]))
    recorder.close()
    guard let source = try? ReplaySource(fileURL: url) else {
        check(false, "并发写入与关闭后的文件仍可完整回放")
        return
    }
    check(source.records.count <= writers * writesPerWriter,
          "并发关闭不会产生额外记录（\(source.records.count) 条）")
    check(source.records.allSatisfy {
        let bytes = [UInt8]($0.payload)
        return bytes.count == 3 && bytes[0] < UInt8(writers) && bytes[1] < UInt8(writesPerWriter) && bytes[2] == 0x5A
    }, "并发写入的每条载荷完整且字节序未被交叉污染")
    check(!source.records.contains { $0.payload == Data([0xFF]) }, "关闭返回后的写入不会重新打开录制器")
}

#if !os(Windows)
private func packetRecorderOpenDescriptor(for url: URL) -> Int32? {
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

func packetRecorderWriteFailureChildRequested() -> Bool {
    guard ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_RECORDER_WRITE_FAILURE"] == "1",
          let rawPath = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_RECORDER_WRITE_FAILURE_PATH"]
    else { return false }
    let url = URL(fileURLWithPath: rawPath)
    let recorder = try! PacketRecorder(fileURL: url)
    recorder.record(.controlOut, Data([1, 2, 3]))
    recorder.flush()
    #if os(Windows)
    exit(3)
    #else
    guard let fd = packetRecorderOpenDescriptor(for: url), close(fd) == 0 else { exit(3) }
    recorder.record(.controlOut, Data([4, 5, 6]))
    recorder.close()
    recorder.record(.controlOut, Data([7, 8, 9]))
    guard let source = try? ReplaySource(fileURL: url),
          source.records.count == 1, source.records[0].payload == Data([1, 2, 3]) else { exit(2) }
    exit(0)
    #endif
}

func recorderWriteFailureTests() {
    #if os(Windows)
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-recorder-write-failure-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    check((try? PacketRecorder(fileURL: directory)) == nil, "异常 I/O：不可写目标在初始化时明确失败")
    #else
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("matchsticks-recorder-write-failure-\(UUID().uuidString).dsrec")
    defer { try? FileManager.default.removeItem(at: url) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    var environment = ProcessInfo.processInfo.environment
    environment["MATCHSTICKS_DRIVER_STAION_TEST_RECORDER_WRITE_FAILURE"] = "1"
    environment["MATCHSTICKS_DRIVER_STAION_TEST_RECORDER_WRITE_FAILURE_PATH"] = url.path
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        check(process.terminationReason == .exit && process.terminationStatus == 0,
              "异常 I/O：写入失败不崩溃，已完成记录和 ReplaySource 读取保持完整（\(process.terminationStatus)）")
    } catch {
        check(false, "异常 I/O 子进程启动失败：\(error)")
    }
    #endif
}

// MARK: 注册

// MARK: Phase 3 场景：MRC 模式 DS ↔ SystemCore 应答器（正向全链路）

func mrcClientScenario() {
    let server = MRCResponder()
    server.start()
    Thread.sleep(forTimeInterval: 0.05)
    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { t in (enabled: t > 0.5, estop: false) },
        duration: 2.5,
        protocolKind: .mrc
    )
    server.stop()
    sink.lock.lock(); defer { sink.lock.unlock() }
    check(sink.connectedCount >= 1, "MRC 正向：连接建立")
    check(sink.responses >= 30, "MRC 正向：应答 ≥30（\(sink.responses)）")
    check(sink.batteryOK, "MRC 正向：电池解码")
    check(server.sawEnabled, "MRC 正向：使能指令到达")
    // 0x2E 手柄输出端到端：应答器回送确定值 pattern，DS 侧解码应得同值
    check(sink.lastJoystickOutputs.count >= 1, "MRC 0x2E：DS 收到手柄输出 tag（\(sink.lastJoystickOutputs.count) 槽）")
    if let out = sink.lastJoystickOutputs.first {
        check(out.leftRumble == MRCSlotOutput.loopbackPattern.leftRumble
              && out.rightRumble == MRCSlotOutput.loopbackPattern.rightRumble
              && out.leftTriggerRumble == MRCSlotOutput.loopbackPattern.leftTriggerRumble
              && out.rightTriggerRumble == MRCSlotOutput.loopbackPattern.rightTriggerRumble
              && out.ledRGB == 0x204080,
              "MRC 0x2E：rumble/LED 值端到端一致（L=\(out.leftRumble) R=\(out.rightRumble) LT=\(out.leftTriggerRumble) RT=\(out.rightTriggerRumble) LED=\(String(out.ledRGB, radix: 16))）")
    }
}

// MARK: 统计窗口下溢回归（2026-09-19 崩溃报告：DSClient.tick 算术溢出 SIGTRAP）

/// 真机可达路径：sendto 因漫游/缓冲满失败（tx 不计数）而先前发出的应答仍陆续
/// 抵达，或机器人/中继对同一请求重复应答——窗口内 rx > tx。旧实现用 UInt64 相减
/// 求丢包数，下溢即 `Swift runtime failure: arithmetic overflow`，整个 DS 进程
/// 在控制环线程上崩掉（= 停发控制包 = 机器人看门狗自动失能）。
func statsUnderflowScenario() {
    let server = ScenarioServer(controlPort: 12210, responsePort: 12250)
    server.repliesPerPacket = 3
    guard server.start() else { return }
    defer { server.stop() }

    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { _ in (enabled: false, estop: false) },
        duration: 3.5,
        onClient: { c in c.updateConfig { $0.controlPort = 12210 } }
    )

    sink.lock.lock()
    check(sink.connectedCount >= 1, "下溢场景：链路建立")
    check(sink.responses >= 40, "下溢场景：应答持续抵达（\(sink.responses)）")
    check(sink.statsEvents >= 1, "统计事件已产生（\(sink.statsEvents) 次）")
    check(sink.sawRxExceedTx, "构造出窗口内 rx > tx 的倒挂条件")
    check(sink.lastLoss >= 0, "丢包率被夹到非负而非崩溃（\(sink.lastLoss)）")
    sink.lock.unlock()
}

// MARK: TCP 1740 正向端到端（robot → DS 慢速帧全部解码 + DS → robot keepalive/描述符）
//
// 此前自动化只测过「无监听者」的退避分支（tcpBackoffScenario），TCP 读写链路
// ——版本 0x0A / stdout 0x0C / 错误 0x0B / 故障 0x04·0x05 / 描述符 0x02——从未跑过。
// 本场景用隔离端口（UDP 12110、TCP 12740）跑，不与实机/模拟器/残留进程抢 1110/1740。

final class PositiveTCPServer {
    let lock = NSLock()
    private var listenSock: Int32 = -1
    private var stopped = false
    private(set) var dsFrameIDs: [UInt8] = []      // DS → 服务器 的帧 id（0 = keepalive）
    private(set) var accepted = false

    @discardableResult
    func start(port: UInt16) -> Bool {
        listenSock = SocketCompat.tcpSocket()
        guard listenSock >= 0 else { check(false, "TCP 正向场景：socket 创建失败"); return false }
        SocketCompat.setReuseAddress(listenSock)
        guard bindChecked(listenSock, port: port, what: "TCP 正向场景 监听口") else { return false }
        guard SocketCompat.listenSocket(listenSock, backlog: 4) == 0 else { check(false, "TCP 正向场景：listen 失败"); return false }
        Thread.detachNewThread { [weak self] in self?.run() }
        return true
    }

    private func run() {
        let fd = SocketCompat.acceptSocket(listenSock)
        guard fd >= 0 else { return }
        lock.lock(); accepted = true; lock.unlock()
        SocketCompat.setReceiveTimeout(fd, seconds: 0, microseconds: 150_000)
        for frame in Self.robotFrames() {
            _ = SocketCompat.sendData(fd, frame)
        }
        var buf = [UInt8](repeating: 0, count: 4096)
        var pending = Data()
        while !stopped {
            let n = SocketCompat.receive(fd, &buf, buf.count)
            if n > 0 {
                pending.append(Data(buf[0 ..< n]))
                let (frames, remainder) = NICodec.extractTCPFrames(from: pending)
                pending = remainder
                lock.lock(); dsFrameIDs.append(contentsOf: frames.map(\.id)); lock.unlock()
            } else if n == 0 {
                break
            } else if !SocketCompat.wouldBlock(SocketCompat.lastError) {
                break
            }
        }
        SocketCompat.closeSocket(fd)
    }

    var keepAliveCount: Int { lock.lock(); defer { lock.unlock() }; return dsFrameIDs.filter { $0 == 0 }.count }
    var sawDescriptor: Bool { lock.lock(); defer { lock.unlock() }; return dsFrameIDs.contains(0x02) }

    func stop() {
        stopped = true
        if listenSock >= 0 { SocketCompat.closeSocket(listenSock) }
    }

    /// robot → DS 慢速帧（布局依 docs/protocol/ds-protocol-2026.md 已核查条目）
    static func robotFrames() -> [Data] {
        var out: [Data] = []
        var ver = ByteWriter()
        for (type, name, v) in [(UInt8(0), "RoboRIO", "25.0.0"),
                                (UInt8(2), "CAN Talon FX", "26.1.0"),
                                (UInt8(8), "PDP", "1.40")] {
            ver.u8(type); ver.u16be(0); ver.u8(0); ver.string8(name); ver.string8(v)
        }
        ver.bytes([0, 0, 0, 0, 0, 0])                       // 6 零终止符
        out.append(NICodec.tcpFrame(id: 0x0A, payload: ver.data))

        for (i, line) in ["Robot initialized", "teleop periodic"].enumerated() {
            var w = ByteWriter(); w.f32be(Float(i)); w.u16be(UInt16(i)); w.bytes(Array(line.utf8))
            out.append(NICodec.tcpFrame(id: 0x0C, payload: w.data))
        }

        var err = ByteWriter()
        err.f32be(1.5); err.u16be(7); err.u16be(0)
        err.u32be(UInt32(bitPattern: Int32(-1044))); err.u8(0x03)
        err.string16("No CAN Trellis connected"); err.string16("CAN"); err.string16("at robotInit")
        out.append(NICodec.tcpFrame(id: 0x0B, payload: err.data))

        var faults = ByteWriter(); faults.u16be(3); faults.u16be(1)
        out.append(NICodec.tcpFrame(id: 0x04, payload: faults.data))
        var rails = ByteWriter(); rails.u16be(2); rails.u16be(4); rails.u16be(6)
        out.append(NICodec.tcpFrame(id: 0x05, payload: rails.data))
        return out
    }
}

func tcpPositiveScenario() {
    let udp = ScenarioServer(controlPort: 12110, responsePort: 12150)
    guard udp.start() else { return }
    defer { udp.stop() }
    let tcp = PositiveTCPServer()
    guard tcp.start(port: 12740) else { return }
    defer { tcp.stop() }

    var descriptor = NICodec.JoystickDescriptor()
    descriptor.index = 0; descriptor.type = 20; descriptor.name = "Test Pad"
    descriptor.axisTypes = [0, 1]; descriptor.buttonCount = 3; descriptor.povCount = 1

    let sink = runScenarioClient(
        heartbeatStale: { _ in false },
        intent: { _ in (enabled: false, estop: false) },
        duration: 3.0,
        onClient: { c in c.updateConfig { $0.controlPort = 12110; $0.tcpPort = 12740 } },
        descriptors: [descriptor]
    )

    sink.lock.lock()
    check(sink.connectedCount >= 1, "TCP 正向场景：UDP 先建链（TCP 仅在已连接后发起）")
    check(sink.responses >= 20, "UDP 控制环在隔离端口正常收发（\(sink.responses) 应答）")
    check(sink.versions.count == 3, "TCP 0x0A：版本条目 3 项（\(sink.versions.count)）")
    check(sink.versions.first?.name == "RoboRIO" && sink.versions.first?.version == "25.0.0",
          "版本首条 = RoboRIO 25.0.0（type/u16/id/串串布局）")
    check(sink.versions.contains { $0.deviceType == 2 && $0.name == "CAN Talon FX" }, "版本按 deviceType 分类")
    check(sink.tcpStdout == ["Robot initialized", "teleop periodic"], "TCP 0x0C stdout 两条且有序（\(sink.tcpStdout)）")
    check(sink.tcpErrors.first?.errorCode == -1044, "TCP 0x0B 错误码按有符号解码")
    check(sink.tcpErrors.first?.details == "No CAN Trellis connected"
        && sink.tcpErrors.first?.location == "CAN"
        && sink.tcpErrors.first?.callStack == "at robotInit", "错误的详情/位置/调用栈三段 u16 前缀串")
    check(sink.tcpErrors.first?.flags == 0x03, "错误 flags（bit0 错误 / bit1 LV 码）")
    check(sink.disableFaults?.comms == 3 && sink.disableFaults?.twelveV == 1, "TCP 0x04 通信/12V 故障计数")
    check(sink.railFaults?.sixV == 2 && sink.railFaults?.fiveV == 4 && sink.railFaults?.threeV == 6, "TCP 0x05 电源轨故障计数")
    check(sink.tcpEventsSeen >= 6, "TCP 事件分类计数 ≥6（\(sink.tcpEventsSeen)）")
    sink.lock.unlock()

    check(tcp.accepted, "服务器 accept 到 DS 的 TCP 连接")
    check(tcp.keepAliveCount >= 4, "DS 按 250ms 发 keepalive（3s 内 \(tcp.keepAliveCount) 帧）")
    check(tcp.sawDescriptor, "DS 发出手柄描述符 0x02")
}

func runAllPhase2Tests() {
    runTest("safetyGateTests", safetyGateTests)
    runTest("povHatTests", povHatTests)
    runTest("practiceSequencerTests", practiceSequencerTests)
    runTest("practiceSequencerCatchUpTests", practiceSequencerCatchUpTests)
    runTest("practiceTimelineTests", practiceTimelineTests)
    runTest("recorderTests", recorderTests)
    runTest("recorderConcurrentClose", recorderConcurrentCloseTests)
    runTest("recorderWriteFailure", recorderWriteFailureTests)
    runTest("estopLatchScenario", estopLatchScenario)
    runTest("rebootOutageScenario", rebootOutageScenario)
    runTest("watchdogScenario", watchdogScenario)
    runTest("brownoutScenario", brownoutScenario)
    runTest("longRunScenario", longRunScenario)
    runTest("replayResponseBatchTCPBoundary", replayResponseBatchTCPBoundaryTest)
    runTest("recordReplayScenario", recordReplayScenario)
    runTest("dslogTests", dslogTests)
    runTest("dslogExtremeValues", dslogExtremeValues)
    runTest("settingsStoreTests", settingsStoreTests)
    runTest("radioProbeTests", radioProbeTests)
    runTest("tcpBackoffScenario", tcpBackoffScenario)
    runTest("tcpPositiveScenario", tcpPositiveScenario)
    runTest("statsUnderflowScenario", statsUnderflowScenario)
    runTest("wpilogTests", wpilogTests)
    runTest("wpilogTimestampPrecision", wpilogTimestampPrecisionTests)
    runTest("wpilogLegacyTimestampMigration", wpilogLegacyTimestampMigrationTests)
    runTest("crc32cTests", crc32cTests)
    runTest("mrcGoldenPacketTests", mrcGoldenPacketTests)
    runTest("mrcControlRoundTrip", mrcControlRoundTrip)
    runTest("mrcOpModesTests", mrcOpModesTests)
    runTest("mrcLoopbackScenario", mrcLoopbackScenario)
    runTest("mrcClientScenario", mrcClientScenario)
    runTest("msgPackTests", msgPackTests)
    runTest("protobufLiteTests", protobufLiteTests)
    // 以下 NT4 回环测试全部绑定 127.0.0.1:0 临时端口且无全局状态共享，归入锁外 isolated 并行车道（ADR-0035）
    inIsolatedLane {
        runTest("nt4ServerTests", nt4ServerTests)
        runTest("nt4LoopbackIsolation", nt4LoopbackIsolationTests)
        runTest("nt4LifecycleHardening", nt4LifecycleHardeningTests)
        runTest("nt4DescriptorOwnership", nt4DescriptorOwnershipTests)
        runTest("nt4StopReleasesListener", nt4StopReleasesListenerTests)
        runTest("nt4CloseOnceRelease", nt4CloseOnceReleaseTests)
        runTest("nt4ListenerRestartIsolation", nt4ListenerRestartIsolationTests)
        runTest("nt4StopAfterAddressBeforeRegistration", nt4StopAfterAddressBeforeRegistrationTests)
        runTest("nt4StartStopStageStress", nt4StartStopStageStressTests)
        runTest("nt4StopInsideListenerCallback", nt4StopInsideListenerCallbackTests)
        runTest("nt4StartFailureRecovery", nt4StartFailureRecoveryTests)
        runTest("nt4RestartInsideAddressFailureCallback", nt4RestartInsideAddressFailureCallbackTests)
        runTest("nt4SlowClientNeverBlocksCaller", nt4SlowClientNeverBlocksCallerTests)
        runTest("nt4DefaultClientCap", nt4DefaultClientCapTests)
        runTest("nt4ConcurrentWritersSerialize", nt4ConcurrentWritersSerializeTests)
        runTest("nt4ClientCap", nt4ClientCapTests)
        runTest("nt4SendTimeoutDrop", nt4SendTimeoutDropTests)
        runTest("nt4QueueOverflowDrop", nt4QueueOverflowDropTests)
        runTest("nt4FixtureSocketLedger", nt4FixtureSocketLedgerTests)
        runTest("nt4WriterStress", nt4WriterStressTests)
        runTest("nt4WriterLeakDetection", nt4WriterLeakDetectionTests)
        runTest("nt4CapLeakDetection", nt4ClientCapLeakDetectionTests)
        runTest("nt4SendTimeoutWrapper", nt4SendTimeoutWrapperTests)
        runTest("nt4OutboundQueueCompaction", nt4OutboundQueueCompactionTests)
        runTest("nt4WindowsTimeoutMilliseconds", nt4WindowsTimeoutMillisecondsTests)
        runTest("nt4WindowsTimeoutNegativeInput", nt4WindowsTimeoutNegativeInputTests)
        runTest("nt4WindowsTimeoutHugeInput", nt4WindowsTimeoutHugeInputTests)
        runTest("nt4WindowsTimeoutMinimumInput", nt4WindowsTimeoutMinimumInputTests)
        runTest("nt4RateLimitedLog", nt4RateLimitedLogTests)
    }
}
