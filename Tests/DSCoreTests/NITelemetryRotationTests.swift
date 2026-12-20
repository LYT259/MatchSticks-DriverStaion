import Foundation
import DSCore
import DSCoreFFI

private func niTelemetryHex(_ text: String) -> Data {
    var result = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let end = text.index(index, offsetBy: 2)
        guard let byte = UInt8(String(text[index..<end]), radix: 16) else {
            preconditionFailure("invalid telemetry hex")
        }
        result.append(byte)
        index = end
    }
    return result
}

private func niTelemetryData(seq: UInt16 = 1, tags: [(UInt8, Data)] = []) -> Data {
    var writer = ByteWriter()
    writer.u16be(seq)
    writer.u8(NICodec.commVersion)
    writer.u8(0)
    writer.u8(0x31)
    writer.u16be(0x0C40)
    writer.u8(0)
    for (id, payload) in tags {
        NICodec.appendTag(id, payload, to: &writer)
    }
    return writer.data
}

private func niTelemetryPacket(seq: UInt16 = 1, tags: [(UInt8, Data)] = []) -> NICodec.ResponsePacket {
    guard let packet = NICodec.decodeResponse(niTelemetryData(seq: seq, tags: tags)) else {
        preconditionFailure("telemetry fixture did not decode")
    }
    return packet
}

private func rio1TelemetryCores() -> [[Float]] {
    [
        [Float(bitPattern: 0x417E6DD4), 0, 0, Float(bitPattern: 0x40974A6E)],
        [Float(bitPattern: 0x41750020), 0, 0, Float(bitPattern: 0x407893B3)],
    ]
}

private func rio2TelemetryCores() -> [[Float]] {
    [
        [Float(bitPattern: 0x42AFD6B7), 0, 0, Float(bitPattern: 0x40F864DE)],
        [Float(bitPattern: 0x42872909), 0, 0, Float(bitPattern: 0x40E889C5)],
    ]
}

private let rio1CPUPayload = "02417e6dd4000000000000000040974a6e417500200000000000000000407893b3"
private let rio2CPUPayload = "0242afd6b7000000000000000040f864de42872909000000000000000040e889c5"

private func niRealTelemetrySampleTests() {
    let samples = [
        ("roboRIO 1.0", "000000000f972000", UInt32(0x0F97_2000)),
        ("roboRIO 2.0", "0000000002758000", UInt32(0x0275_8000)),
    ]
    for (name, payload, expectedFree) in samples {
        let packet = niTelemetryPacket(tags: [(0x06, niTelemetryHex(payload))])
        check(packet.presentTags.contains(0x06), "\(name)：0x06 存在于 presentTags")
        check(packet.ramBlock == 0, "\(name)：RAM 前四字节是 Block=0")
        check(packet.ramFreeBytes == expectedFree,
              "\(name)：RAM 后四字节是 Free Space（得到 \(packet.ramFreeBytes)）")
        check(packet.ramUsedBytes == packet.ramBlock && packet.ramTotalBytes == packet.ramFreeBytes,
              "\(name)：旧 RAM 字段保持原始双字段兼容映射")
    }

    let cpuSamples = [
        ("roboRIO 1.0", rio1CPUPayload, rio1TelemetryCores()),
        ("roboRIO 2.0", rio2CPUPayload, rio2TelemetryCores()),
    ]
    for (name, payload, expected) in cpuSamples {
        let packet = niTelemetryPacket(tags: [(0x05, niTelemetryHex(payload))])
        check(packet.presentTags.contains(0x05), "\(name)：0x05 存在于 presentTags")
        check(packet.cpu.cores == expected, "\(name)：CPU 实物浮点逐位保持")
        check(packet.cpu.cores.flatMap { $0 }.allSatisfy { (0...100).contains($0) },
              "\(name)：CPU 原始值使用 0...100 百分比刻度，不在解码层重复缩放")
    }
}

private struct NITelemetryBridgeStatus: Decodable {
    var ramBlock: UInt32?
    var ramFreeBytes: UInt32?
    var ramUsedBytes: UInt32?
    var ramTotalBytes: UInt32?
    var diskFreeBytes: UInt32?
    var cpuCores: [[Float]]
    var canUtilizationPercent: Float?
    var canBusOffCount: UInt32?
    var canTxFullCount: UInt32?
}

private func niBridgeStatus(_ bridge: CoreBridge) -> NITelemetryBridgeStatus {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let status = try? JSONDecoder().decode(NITelemetryBridgeStatus.self, from: data) else {
        preconditionFailure("CoreBridge telemetry JSON did not decode")
    }
    return status
}

private func niCheckBridgePopulated(_ status: NITelemetryBridgeStatus, _ context: String) {
    check(status.ramBlock == 0 && status.ramFreeBytes == 0x0275_8000,
          "\(context)：规范 RAM 字段保留")
    check(status.ramUsedBytes == 0 && status.ramTotalBytes == 0x0275_8000,
          "\(context)：兼容 RAM 字段保留")
    check(status.diskFreeBytes == 42, "\(context)：Disk 保留")
    check(status.cpuCores == rio2TelemetryCores(), "\(context)：CPU 保留")
    check(status.canUtilizationPercent.map { abs($0 - Float(bitPattern: 0x3E98AF70)) < 0.000001 } == true
          && status.canBusOffCount == 0 && status.canTxFullCount == 6,
          "\(context)：CAN 保留")
}

private func niCheckBridgeCleared(_ status: NITelemetryBridgeStatus, _ context: String) {
    check(status.ramBlock == nil && status.ramFreeBytes == nil
          && status.ramUsedBytes == nil && status.ramTotalBytes == nil,
          "\(context)：RAM 新旧字段清空")
    check(status.diskFreeBytes == nil, "\(context)：Disk 清空")
    check(status.cpuCores.isEmpty, "\(context)：CPU 清空")
    check(status.canUtilizationPercent == nil && status.canBusOffCount == nil && status.canTxFullCount == nil,
          "\(context)：CAN 清空")
}

private func niCoreBridgeRotationTests() {
    let bridge = CoreBridge(client: DSClient())
    let full = niTelemetryPacket(tags: [
        (0x06, niTelemetryHex("0000000002758000")),
        (0x04, niTelemetryHex("0000002a")),
        (0x05, niTelemetryHex(rio2CPUPayload)),
        (0x0E, niTelemetryHex("3e98af7000000000000000060000")),
    ])
    let bare = niTelemetryPacket(seq: 2)

    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(full))
    niCheckBridgePopulated(niBridgeStatus(bridge), "完整标签")
    bridge.handleClientEvent(.response(bare))
    niCheckBridgePopulated(niBridgeStatus(bridge), "紧随裸头")

    bridge.handleClientEvent(.commState(.searching))
    niCheckBridgeCleared(niBridgeStatus(bridge), "searching 断链")

    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(full))
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.3")))
    niCheckBridgeCleared(niBridgeStatus(bridge), "connected host 切换")

    bridge.handleClientEvent(.response(full))
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.3")))
    niCheckBridgePopulated(niBridgeStatus(bridge), "同 host 重复 connected")

    // 0x0E 利用率桥接保持 0–1 原始比例；非有限值转 nil，不破坏 pollJSON 编码，也不丢计数器。
    for ratio in [Float(0), 0.5, 1.0] {
        var payload = ByteWriter()
        payload.f32be(ratio); payload.u32be(7); payload.u32be(9); payload.u8(1); payload.u8(2)
        bridge.handleClientEvent(.response(niTelemetryPacket(seq: 10, tags: [(0x0E, payload.data)])))
        let s = niBridgeStatus(bridge)
        check(s.canUtilizationPercent.map { abs($0 - ratio) < 0.000001 } == true
              && s.canBusOffCount == 7 && s.canTxFullCount == 9,
              "CoreBridge 0x0E 原始比例透传：\(ratio)")
    }
    for invalid in [Float.nan, .infinity, -.infinity] {
        var payload = ByteWriter()
        payload.f32be(invalid); payload.u32be(4); payload.u32be(5); payload.u8(0); payload.u8(0)
        bridge.handleClientEvent(.response(niTelemetryPacket(seq: 11, tags: [(0x0E, payload.data)])))
        let s = niBridgeStatus(bridge)
        check(s.canUtilizationPercent == nil && s.canBusOffCount == 4 && s.canTxFullCount == 5,
              "CoreBridge 0x0E 非有限利用率置 nil 且 JSON 编码不崩溃：\(invalid)")
    }

    bridge.stop()
    niCheckBridgeCleared(niBridgeStatus(bridge), "stop 生命周期")
}

private func niCANPayload(
    _ ratio: Float,
    busOff: UInt32 = 7,
    txFull: UInt32 = 9,
    rxError: UInt8 = 1,
    txError: UInt8 = 2
) -> Data {
    var payload = ByteWriter()
    payload.f32be(ratio)
    payload.u32be(busOff)
    payload.u32be(txFull)
    payload.u8(rxError)
    payload.u8(txError)
    return payload.data
}

private func niCANShortAndMalformedTagTests() {
    let idOnlyData = Data([0x00, 0x01, 0x01, 0x00, 0x31, 0x0C, 0x40, 0x00, 0x01, 0x0E])
    let idOnly = NICodec.decodeResponse(idOnlyData)
    check(Array(idOnlyData) == [0x00, 0x01, 0x01, 0x00, 0x31, 0x0C, 0x40, 0x00, 0x01, 0x0E],
          "#358 原始样本保持为合法 8 字节头 + 01 0e")
    check(idOnly != nil, "只有 0x0E ID 的自洽短标签不使整个应答失效")
    check(idOnly?.presentTags.contains(0x0E) == false,
          "只有 0x0E ID 时不发布默认零 CAN 样本")

    let complete = niCANPayload(0.5)
    check(complete.count == 14, "CAN 金样本载荷为 14 字节")
    for length in 1...3 {
        let packet = niTelemetryPacket(tags: [(0x0E, Data(complete.prefix(length)))])
        check(packet.presentTags.contains(0x0E) == false,
              "利用率只有 \(length) 字节时不发布 CAN 样本")
    }
    for length in 4..<14 {
        let packet = niTelemetryPacket(tags: [(0x0E, Data(complete.prefix(length)))])
        check(packet.presentTags.contains(0x0E) == false,
              length == 4 ? "只有完整利用率、没有计数时不发布 CAN 样本" : "CAN 载荷截到 \(length) 字节时不发布部分计数")
        check(packet.can == CANMetrics(),
              "CAN 载荷截到 \(length) 字节时字段保持未发布默认值")
    }

    var oversized = complete
    oversized.append(0)
    let oversizedPacket = niTelemetryPacket(tags: [(0x0E, oversized)])
    check(oversizedPacket.presentTags.contains(0x0E) == false,
          "15 字节未知 CAN 布局不伪造成 14 字节样本")

    for ratio in [Float(0), 0.5, 1.0] {
        let packet = niTelemetryPacket(tags: [(0x0E, niCANPayload(ratio))])
        check(packet.presentTags.contains(0x0E), "完整 CAN 样本发布利用率 \(ratio)")
        check(packet.can.utilizationPercent == ratio, "合法利用率 \(ratio) 保持 0–1 原始比例")
        check(packet.can.busOffCount == 7 && packet.can.txFullCount == 9
              && packet.can.rxErrorCount == 1 && packet.can.txErrorCount == 2,
              "完整 CAN 样本的四个计数字段有效：\(ratio)")
    }
    let legalBytes = niTelemetryData(tags: [(0x0E, complete)])
    check(Array(legalBytes.suffix(16)) == [
        0x0F, 0x0E, 0x3F, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x09, 0x01, 0x02,
    ], "完整 0.5 CAN 样本逐字节匹配 0f 0e + 14 字节载荷")

    let bare = niTelemetryPacket()
    check(bare.presentTags.isEmpty && bare.can == CANMetrics(),
          "整个 CAN 标签未出现时只是无本轮样本，不伪造标签存在")

    for invalid in [Float.nan, .infinity, -.infinity] {
        let packet = niTelemetryPacket(tags: [(0x0E, niCANPayload(invalid))])
        check(packet.presentTags.contains(0x0E) && !packet.can.utilizationPercent.isFinite,
              "结构完整的非有限利用率 \(invalid) 保留缺测语义，不回退为零")
        check(packet.can.busOffCount == 7 && packet.can.txFullCount == 9,
              "非有限利用率不丢弃同标签计数：\(invalid)")
    }

    var declaredTooLong = niTelemetryData()
    declaredTooLong.append(contentsOf: [0x0F, 0x0E, 0x3F, 0x00, 0x00, 0x00])
    check(NICodec.decodeResponse(declaredTooLong) == nil,
          "CAN 标签声明长度越过报文末尾时拒绝损坏报文")
    var zeroLength = niTelemetryData()
    zeroLength.append(contentsOf: [0x00, 0x0E])
    check(NICodec.decodeResponse(zeroLength) == nil,
          "CAN 标签 size=0 属于损坏报文")
}

private func niCANDuplicateAndMixedTagTests() {
    let first = niCANPayload(0.5, busOff: 7, txFull: 9)
    let short = Data(first.prefix(3))
    let second = niCANPayload(0.75, busOff: 8, txFull: 10)

    let validThenShort = niTelemetryPacket(tags: [(0x0E, first), (0x0E, short)])
    check(validThenShort.presentTags.contains(0x0E)
          && validThenShort.can.utilizationPercent == 0.5
          && validThenShort.can.busOffCount == 7,
          "有效重复标签后的短标签不覆盖已解码样本")

    let shortThenValid = niTelemetryPacket(tags: [(0x0E, short), (0x0E, second)])
    check(shortThenValid.presentTags.contains(0x0E)
          && shortThenValid.can.utilizationPercent == 0.75
          && shortThenValid.can.busOffCount == 8,
          "短标签后的完整重复标签正常发布")

    let twoValid = niTelemetryPacket(tags: [(0x0E, first), (0x0E, second)])
    check(twoValid.can.utilizationPercent == 0.75 && twoValid.can.busOffCount == 8,
          "两个完整重复 CAN 标签保持最后完整样本语义")

    let mixed = niTelemetryPacket(tags: [
        (0x06, niTelemetryHex("0000000002758000")),
        (0x0E, short),
        (0x05, niTelemetryHex(rio2CPUPayload)),
    ])
    check(mixed.presentTags.contains(0x0E) == false, "混合报文中的短 CAN 标签不发布零值")
    check(mixed.presentTags.contains(0x06) && mixed.ramFreeBytes == 0x0275_8000,
          "短 CAN 标签前的合法 RAM 标签保留")
    check(mixed.presentTags.contains(0x05) && mixed.cpu.cores == rio2TelemetryCores(),
          "短 CAN 标签后的合法 CPU 标签保留")
}

private final class NITelemetryLoopbackResponder: @unchecked Sendable {
    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopped = false
    private var response: Data
    private(set) var port: UInt16 = 0

    init(response: Data) {
        self.response = response
    }

    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        guard rxSock >= 0, txSock >= 0 else {
            closeSockets()
            return false
        }
        _ = SocketCompat.setNonBlocking(rxSock)
        var address = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(rxSock, &address) == 0,
              let local = SocketCompat.localAddress(rxSock) else {
            closeSockets()
            return false
        }
        port = SocketCompat.port(of: local)
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    func setResponse(_ next: Data) {
        lock.lock()
        response = next
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        closeSockets()
    }

    private func closeSockets() {
        if rxSock >= 0 {
            SocketCompat.shutdownReadWrite(rxSock)
            SocketCompat.closeSocket(rxSock)
            rxSock = -1
        }
        if txSock >= 0 {
            SocketCompat.closeSocket(txSock)
            txSock = -1
        }
    }

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            lock.lock()
            let shouldStop = stopped
            let current = response
            lock.unlock()
            if shouldStop { break }

            var source = SocketCompat.emptyAddress()
            let received = SocketCompat.receiveFrom(rxSock, &buffer, buffer.count, &source)
            if received <= 0 {
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            guard NICodec.decodeControl(Data(buffer[0..<received])) != nil else { continue }
            var destination = source
            _ = SocketCompat.sendDatagram(txSock, current, &destination)
        }
    }
}

private final class NITelemetryResponseEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var sequences: Set<UInt16> = []

    func record(_ event: DSClient.Event) {
        guard case .response(let packet) = event else { return }
        lock.lock()
        sequences.insert(packet.seq)
        lock.unlock()
    }

    func contains(_ seq: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sequences.contains(seq)
    }
}

private func niTelemetryWait(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while Date() < deadline
    return condition()
}

private func niCANShortTagLoopbackTests() {
    let normal = niTelemetryData(seq: 2, tags: [(0x0E, niCANPayload(0.5, busOff: 7, txFull: 9))])
    let responder = NITelemetryLoopbackResponder(response: normal)
    guard responder.start() else {
        check(false, "#358 回环应答器绑定 127.0.0.1 临时端口")
        return
    }

    let client = DSClient()
    let bridge = CoreBridge(client: client)
    let events = NITelemetryResponseEvents()
    client.eventHandler = { event in
        bridge.handleClientEvent(event)
        events.record(event)
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = responder.port
        $0.responsePort = 0
        $0.tcpPort = 0
    }
    client.start()
    defer {
        bridge.stop()
        responder.stop()
    }

    check(niTelemetryWait(4.0) {
        events.contains(2) && niBridgeStatus(bridge).canUtilizationPercent == 0.5
    }, "隔离 UDP 回环：完整 0.5 样本经 DSClient 到 CoreBridge")

    responder.setResponse(niTelemetryData(seq: 3, tags: [(0x0E, Data())]))
    check(niTelemetryWait(2.0) { events.contains(3) }, "隔离 UDP 回环：01 0e 异常报文实际到达")
    let abnormal = niBridgeStatus(bridge)
    check(abnormal.canUtilizationPercent == 0.5 && abnormal.canBusOffCount == 7,
          "隔离 UDP 回环：异常报文不写成真实零并保留旧样本")

    responder.setResponse(niTelemetryData(seq: 4))
    check(niTelemetryWait(2.0) { events.contains(4) }, "隔离 UDP 回环：裸头报文实际到达")
    let bare = niBridgeStatus(bridge)
    check(bare.canUtilizationPercent == 0.5 && bare.canBusOffCount == 7,
          "隔离 UDP 回环：裸头保留旧样本")

    responder.setResponse(niTelemetryData(
        seq: 5,
        tags: [(0x0E, niCANPayload(0.75, busOff: 8, txFull: 10))]
    ))
    check(niTelemetryWait(2.0) {
        events.contains(5) && niBridgeStatus(bridge).canUtilizationPercent == 0.75
    }, "隔离 UDP 回环：新完整样本替换旧缓存")
    let refreshed = niBridgeStatus(bridge)
    check(refreshed.canBusOffCount == 8 && refreshed.canTxFullCount == 10,
          "隔离 UDP 回环：新样本计数同步更新")
}

private func niCANShortTagCacheTests() {
    let bridge = CoreBridge(client: DSClient())
    bridge.handleClientEvent(.commState(.connected(host: "192.0.2.2")))
    bridge.handleClientEvent(.response(niTelemetryPacket(tags: [(0x0E, Data())])))
    let initialShort = niBridgeStatus(bridge)
    check(initialShort.canUtilizationPercent == nil
          && initialShort.canBusOffCount == nil && initialShort.canTxFullCount == nil,
          "首个样本就是短标签时 CoreBridge 保持缺测而非真实零")

    let full = niCANPayload(0.5, busOff: 7, txFull: 9)
    let replacement = niCANPayload(0.75, busOff: 8, txFull: 10)
    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 2, tags: [(0x0E, full)])))
    let normal = niBridgeStatus(bridge)
    check(normal.canUtilizationPercent == 0.5 && normal.canBusOffCount == 7,
          "连续序列：正常 CAN 样本发布")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 3, tags: [(0x0E, Data(full.prefix(2)))])))
    let abnormal = niBridgeStatus(bridge)
    check(abnormal.canUtilizationPercent == 0.5 && abnormal.canBusOffCount == 7,
          "连续序列：异常短标签保留最近完整样本")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 4)))
    let bare = niBridgeStatus(bridge)
    check(bare.canUtilizationPercent == 0.5 && bare.canBusOffCount == 7,
          "连续序列：裸头保留正常轮转缓存")

    bridge.handleClientEvent(.response(niTelemetryPacket(seq: 5, tags: [(0x0E, replacement)])))
    let refreshed = niBridgeStatus(bridge)
    check(refreshed.canUtilizationPercent == 0.75 && refreshed.canBusOffCount == 8
          && refreshed.canTxFullCount == 10,
          "连续序列：新正常样本替换旧缓存")

    bridge.handleClientEvent(.response(niTelemetryPacket(
        seq: 6,
        tags: [(0x0E, niCANPayload(0, busOff: 0, txFull: 0))]
    )))
    let legitimateZero = niBridgeStatus(bridge)
    check(legitimateZero.canUtilizationPercent == 0 && legitimateZero.canBusOffCount == 0,
          "完整零利用率与零计数仍是真实样本")
    bridge.stop()
}

func niTelemetryRotationTests() {
    niRealTelemetrySampleTests()
    niCANShortAndMalformedTagTests()
    niCANDuplicateAndMixedTagTests()
    niCANShortTagCacheTests()
    niCANShortTagLoopbackTests()
    niCoreBridgeRotationTests()
}
