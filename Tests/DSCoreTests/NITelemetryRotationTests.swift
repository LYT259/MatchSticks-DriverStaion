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

private func niTelemetryPacket(seq: UInt16 = 1, tags: [(UInt8, Data)] = []) -> NICodec.ResponsePacket {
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
    guard let packet = NICodec.decodeResponse(writer.data) else {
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

func niTelemetryRotationTests() {
    niRealTelemetrySampleTests()
    niCoreBridgeRotationTests()
}
