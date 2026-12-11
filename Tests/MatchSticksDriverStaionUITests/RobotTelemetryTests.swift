import AppKit
import SwiftUI
import DSCore

private let robotTelemetryFreeBytes: UInt32 = 0x0275_8000

private func robotTelemetryHex(_ text: String) -> Data {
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

private func robotTelemetryCores() -> [[Float]] {
    [
        [Float(bitPattern: 0x42AFD6B7), 0, 0, Float(bitPattern: 0x40F864DE)],
        [Float(bitPattern: 0x42872909), 0, 0, Float(bitPattern: 0x40E889C5)],
    ]
}

private func robotTelemetryCAN() -> CANMetrics {
    var can = CANMetrics()
    can.utilizationPercent = 0.5
    can.busOffCount = 2
    can.txFullCount = 3
    can.rxErrorCount = 4
    can.txErrorCount = 5
    return can
}

private func robotTelemetryPacket(seq: UInt16, includeTags: Bool) -> NICodec.ResponsePacket {
    var writer = ByteWriter()
    writer.u16be(seq)
    writer.u8(NICodec.commVersion)
    writer.u8(0)
    writer.u8(0x31)
    writer.u16be(0x0C40)
    writer.u8(0)
    if includeTags {
        var ram = ByteWriter()
        ram.u32be(0)
        ram.u32be(robotTelemetryFreeBytes)
        NICodec.appendTag(0x06, ram.data, to: &writer)

        var disk = ByteWriter()
        disk.u32be(42)
        NICodec.appendTag(0x04, disk.data, to: &writer)

        let cpu = robotTelemetryHex("0242afd6b7000000000000000040f864de42872909000000000000000040e889c5")
        NICodec.appendTag(0x05, cpu, to: &writer)

        var can = ByteWriter()
        can.f32be(0.5)
        can.u32be(2)
        can.u32be(3)
        can.u8(4)
        can.u8(5)
        NICodec.appendTag(0x0E, can.data, to: &writer)
    }
    guard let packet = NICodec.decodeResponse(writer.data) else {
        preconditionFailure("telemetry fixture did not decode")
    }
    return packet
}

@MainActor
func robotTelemetryTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    var wire = ByteWriter()
    wire.u16be(41); wire.u8(0x01); wire.u8(0x00); wire.u8(0x31); wire.u16be(0x0C8D); wire.u8(0x01)
    NICodec.appendTag(0x04, Data([0x00, 0x00, 0x00, 0x06, 0xC4, 0x2C, 0x70, 0x00]), to: &wire)
    guard let response = NICodec.decodeResponse(wire.data) else {
        check(false, "real eight-byte Disk response remains decodable")
        return
    }
    let unknownDisk = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    unknownDisk.handleClientEventForTest(.response(response))
    check(String(describing: unknownDisk.diskFree) == "nil",
          "unknown eight-byte Disk layout publishes no invented free-space value")

    func makeModel() -> DSModel {
        DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
    }
    func checkPopulated(_ model: DSModel, _ context: String) {
        check(model.ramBlock == 0 && model.ramFreeBytes == robotTelemetryFreeBytes,
              "\(context)：DSModel 规范 RAM 字段保留")
        check(model.ramUsed == 0 && model.ramTotal == robotTelemetryFreeBytes,
              "\(context)：DSModel 兼容 RAM 字段保留")
        check(model.diskFree == 42, "\(context)：DSModel Disk 保留")
        check(model.cpuCores == robotTelemetryCores(), "\(context)：DSModel CPU 保留")
        check(model.can == robotTelemetryCAN(), "\(context)：DSModel CAN 保留")
    }
    func checkCleared(_ model: DSModel, _ context: String) {
        check(model.ramBlock == 0 && model.ramFreeBytes == 0
              && model.ramUsed == 0 && model.ramTotal == 0,
              "\(context)：DSModel RAM 新旧字段清空")
        check(model.diskFree == nil, "\(context)：DSModel Disk 清空")
        check(model.cpuCores.isEmpty, "\(context)：DSModel CPU 清空")
        check(model.can == CANMetrics(), "\(context)：DSModel CAN 清空")
    }

    let model = makeModel()
    model.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
    model.handleClientEventForTest(.response(robotTelemetryPacket(seq: 1, includeTags: false)))
    model.handleClientEventForTest(.response(robotTelemetryPacket(seq: 2, includeTags: true)))
    model.handleClientEventForTest(.response(robotTelemetryPacket(seq: 3, includeTags: false)))
    Thread.sleep(forTimeInterval: 0.11)
    model.handleClientEventForTest(.response(robotTelemetryPacket(seq: 4, includeTags: false)))
    checkPopulated(model, "100ms 暂存窗内完整标签后接裸头")

    model.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
    checkPopulated(model, "同 host 重复 connected")
    model.handleClientEventForTest(.commState(.connected(host: "192.0.2.3")))
    checkCleared(model, "connected host 切换")

    let pending = makeModel()
    pending.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
    pending.handleClientEventForTest(.response(robotTelemetryPacket(seq: 1, includeTags: false)))
    pending.handleClientEventForTest(.response(robotTelemetryPacket(seq: 2, includeTags: true)))
    pending.handleClientEventForTest(.commState(.searching))
    checkCleared(pending, "带 pending 标签断链")
    Thread.sleep(forTimeInterval: 0.11)
    pending.handleClientEventForTest(.response(robotTelemetryPacket(seq: 3, includeTags: false)))
    checkCleared(pending, "断链后旧 pending 不复活")

    pending.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
    pending.handleClientEventForTest(.response(robotTelemetryPacket(seq: 4, includeTags: true)))
    pending.handleClientEventForTest(.commState(.idle))
    checkCleared(pending, "idle 生命周期")
}
