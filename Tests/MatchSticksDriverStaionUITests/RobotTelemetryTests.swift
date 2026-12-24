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
    // 本组用例自己设定语言、结束时恢复原模式：结果不随系统语言变，也不受前面用例留下的语言模式影响。
    let previousMode = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(previousMode) }
    LanguageManager.shared.setMode(.chinese)
    // 如实写出本进程验证的是哪一种：真实英文，还是「英文表未加载、English 模式回退中文键」。
    let englishTableLoaded = robotEnglishTableLoaded()
    print("机器人遥测：英文表\(englishTableLoaded ? "已加载，English 断言真实译文" : "未加载，English 按设计回退中文键")；"
          + "进入本组时的语言模式=\(previousMode.rawValue)")
    check(ProcessInfo.processInfo.environment["DSCORE_RESOURCE_BUNDLE"] == nil || englishTableLoaded,
          "指定 DSCORE_RESOURCE_BUNDLE 后英文表必须真的加载到")
    robotResourceReadoutTests(check)
    robotCANReadoutTests(check, englishTableLoaded: englishTableLoaded)
    controlLoopThroughputBacklogTests(check)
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
        check(RobotResources(model).memoryText == "41 MB", "\(context)：界面保留上一帧空闲内存")
        check(model.ramUsed == 0 && model.ramTotal == robotTelemetryFreeBytes,
              "\(context)：DSModel 兼容 RAM 字段保留")
        check(model.diskFree == 42, "\(context)：DSModel Disk 保留")
        check(model.cpuCores == robotTelemetryCores(), "\(context)：DSModel CPU 保留")
        check(model.can == robotTelemetryCAN(), "\(context)：DSModel CAN 保留")
    }
    func checkCleared(_ model: DSModel, _ context: String) {
        check(!model.hasRAMSample && RobotResources(model).memoryText == nil, "\(context)：未收到新标签时隐藏旧读数")
        check(!model.hasCANSample && RobotCANTelemetry(model).utilization == nil
              && RobotCANTelemetry(model).utilizationText == "—", "\(context)：未收到新 CAN 标签时隐藏旧读数")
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

@MainActor
private func robotResourceReadoutTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    func connectedModel() -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
        return model
    }

    let model = connectedModel()
    check(!RobotResources(model).hasData, "连接但尚无资源标签时仍在等待")
    model.handleClientEventForTest(.response(robotTelemetryPacket(seq: 1, includeTags: true)))
    let rio2 = RobotResources(model)
    check(rio2.memoryText == "41 MB", "roboRIO 2.0 只显示 41,254,912 字节的空闲内存")
    check(rio2.cpuSummary == "CPU 0  96%   ·   CPU 1  75%", "实时 CPU 标签使用两核实测百分比")
    check(abs((rio2.cores.first.flatMap { $0?.percent } ?? 0) - 95.68168) < 0.001,
          "进度条保留原始百分比精度")
    check(rio2.cores.map { $0?.high } == [true, false], "80% 以上才显示高负载")
    model.handleClientEventForTest(.stats(lossPercent: 0, rttMillis: nil, txCount: 1, rxCount: 1))
    check(model.cpuHistory.last?.loads.map { RobotCPULoad($0)?.text } == ["96%", "75%"],
          "历史采样与实时值使用同一百分比刻度")
    check(RobotCPULoad.domain == 0.0...100.0 && RobotCPULoad.ticks == [0, 25, 50, 75, 100],
          "CPU 历史纵轴和刻度均按百分比")
    check(RobotCPULoad(0.75)?.percent == 0.75 && RobotCPULoad(80)?.high == false,
          "低于 1% 的读数不放大，80% 边界不提前告警")
    check(RobotCPULoad(102)?.percent == 100 && RobotCPULoad(-1)?.percent == 0,
          "超出纵轴范围的读数限制在 0…100")
    check(RobotCPULoad(.nan) == nil && RobotCPULoad(.infinity) == nil,
          "非有限 CPU 不进入进度条及历史图")

    let rio1 = connectedModel()
    let cpu = robotTelemetryHex("02417e6dd4000000000000000040974a6e417500200000000000000000407893b3")
    var bytes = ByteWriter()
    bytes.bytes(robotTelemetryHex("00010100310c4000"))
    NICodec.appendTag(0x05, cpu, to: &bytes)
    guard let cpuOnly = NICodec.decodeResponse(bytes.data) else {
        check(false, "roboRIO 1.0 纯 CPU 样本可解码")
        return
    }
    rio1.handleClientEventForTest(.response(cpuOnly))
    check(RobotResources(rio1).cpuSummary == "CPU 0  21%   ·   CPU 1  19%" && RobotResources(rio1).memoryText == nil,
          "仅到达 CPU 时逐核求和，未收到 RAM 不显示零字节")

    for (free, expected) in [(UInt32(0), "0 MB"), (1, "<1 MB"), (0x0f97_2000, "262 MB"), (2_048_000_000, "2048 MB")] {
        let ram = connectedModel()
        var packet = robotTelemetryPacket(seq: 1, includeTags: false)
        packet.presentTags = [0x06]
        packet.ramBlock = 17
        packet.ramFreeBytes = free
        ram.handleClientEventForTest(.response(packet))
        let resources = RobotResources(ram)
        check(resources.hasData && resources.cores.isEmpty && resources.memoryText == expected,
              "RAM 可以先到，非零 Block 不参与空闲容量计算：\(expected)")
        ram.handleClientEventForTest(.commState(.searching))
        check(!RobotResources(ram).hasData, "断链清空资源读数：\(expected)")
    }
}

/// CAN 历史摘要的查找键是中文原文：chinese 模式直接返回它，english 模式查 en.lproj。
private let robotCANHistorySummaryKey = "当前 %@ · 仅在机器人连接期间记录，不用离线零值填充曲线。"
/// en.lproj 里的真实译文，与查找键成对写在这里，两边都必须被实际断言到。
private let robotCANHistorySummaryEnglish = "Current: %@ · Recorded only while the robot is connected; no offline zero-value filler."

/// 真实英文表是否已加载：english 模式下查得到键才算。英文表是进程内一次加载的静态表，查不到时
/// 产品按设计回退中文键（找不到资源包不崩溃、未命中回退），所以这里如实报告的是「本进程的资源状态」。
@MainActor
private func robotEnglishTableLoaded() -> Bool {
    let previousMode = LanguageManager.shared.mode
    LanguageManager.shared.setMode(.english)
    defer { LanguageManager.shared.setMode(previousMode) }
    return tr(robotCANHistorySummaryKey, "—") == String(format: robotCANHistorySummaryEnglish, "—")
}

@MainActor
private func robotCANReadoutTests(
    _ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
    englishTableLoaded: Bool
) {
    // 同一组 CAN 读数在显式的简体中文、English 下各验一遍：历史摘要经 tr() 输出，其余读数与语言无关，
    // 但一律两种语言都跑，保证这一组里没有任何断言依赖语言或英文表是否加载。
    for language in [AppLanguage.chinese, .english] {
        let previousMode = LanguageManager.shared.mode
        defer { LanguageManager.shared.setMode(previousMode) }
        LanguageManager.shared.setMode(language == .chinese ? .chinese : .english)
        robotCANReadoutChecks(check, language: language, englishTableLoaded: englishTableLoaded)
    }
}

@MainActor
private func robotCANReadoutChecks(
    _ check: @MainActor (@autoclosure () -> Bool, String) -> Void,
    language: AppLanguage,
    englishTableLoaded: Bool
) {
    let tag = language == .chinese ? "中文" : (englishTableLoaded ? "English" : "English（英文表未加载，回退中文键）")
    func verify(_ condition: @autoclosure () -> Bool, _ name: String) {
        let passed = condition()
        check(passed, "[\(tag)] \(name)")
    }
    /// 历史底部摘要的完整预期文案：English 只有在真实英文表已加载时才是译文，否则是产品设计的中文键回退。
    func expectedHistorySummary(_ value: String) -> String {
        let format = language == .english && englishTableLoaded ? robotCANHistorySummaryEnglish : robotCANHistorySummaryKey
        return String(format: format, value)
    }
    func connectedModel() -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.handleClientEventForTest(.commState(.connected(host: "192.0.2.2")))
        return model
    }
    func canPacket(seq: UInt16, ratio: Float, busOff: UInt32 = 2, txFull: UInt32 = 3,
                   rxErr: UInt8 = 4, txErr: UInt8 = 5, includeCPU: Bool = false) -> NICodec.ResponsePacket {
        var writer = ByteWriter()
        writer.u16be(seq); writer.u8(NICodec.commVersion); writer.u8(0); writer.u8(0x31); writer.u16be(0x0C40); writer.u8(0)
        if includeCPU {
            let cpu = robotTelemetryHex("0242afd6b7000000000000000040f864de42872909000000000000000040e889c5")
            NICodec.appendTag(0x05, cpu, to: &writer)
        }
        var payload = ByteWriter()
        payload.f32be(ratio); payload.u32be(busOff); payload.u32be(txFull); payload.u8(rxErr); payload.u8(txErr)
        NICodec.appendTag(0x0E, payload.data, to: &writer)
        guard let packet = NICodec.decodeResponse(writer.data) else {
            preconditionFailure("CAN telemetry fixture did not decode")
        }
        return packet
    }

    let model = connectedModel()
    let initial = RobotCANTelemetry(model)
    verify(!model.hasCANSample && initial.utilization == nil && initial.utilizationText == "—"
          && initial.busOffText == "—" && initial.txFullText == "—"
          && initial.rxErrorText == "—" && initial.txErrorText == "—",
          "连接但尚未收到 0x0E 时显示占位符，不用假零值")
    verify(initial.historySummary == expectedHistorySummary("—"), "缺失 CAN 样本时历史底部摘要显示 —")

    // 原始输入 0、0.5、1 与真实 roboRIO 2.0 样本（0x3E98AF70 ≈ 0.2982）分别换算为 0.0%、50.0%、100.0%、29.8%
    let baseTime = Date(timeIntervalSince1970: 20_000)
    let cases: [(Float, Double, String)] = [
        (0.0, 0.0, "0.0%"),
        (0.5, 50.0, "50.0%"),
        (1.0, 100.0, "100.0%"),
        (Float(bitPattern: 0x3E98AF70), Double(Float(bitPattern: 0x3E98AF70)) * 100.0, "29.8%"),
    ]
    for (index, (ratio, expectedPercent, expectedText)) in cases.enumerated() {
        let m = connectedModel()
        m.handleClientEventForTest(.response(canPacket(seq: UInt16(index + 1), ratio: ratio, includeCPU: index == 1)))
        let telemetry = RobotCANTelemetry(m)
        verify(m.hasCANSample && telemetry.utilizationText == expectedText
              && telemetry.utilization.map { abs($0.percent - expectedPercent) < 0.001 } == true,
              "0x0E 原始比例 \(ratio) 实时换算为 \(expectedText)")
        verify(telemetry.historySummary == expectedHistorySummary(expectedText),
              "0x0E 原始比例 \(ratio) 历史底部摘要显示 \(expectedText)")
        verify(telemetry.busOffText == "2" && telemetry.txFullText == "3"
              && telemetry.rxErrorText == "4" && telemetry.txErrorText == "5",
              "0x0E 有效样本同步发布四项 CAN 计数")
        if index == 1 {
            // 同包携带 0x05 CPU 时，CPU 保持 0–100 刻度，不得因 CAN 转换重复乘 100。
            verify(RobotResources(m).cpuSummary == "CPU 0  96%   ·   CPU 1  75%",
                  "CAN 乘 100 换算不影响同包 CPU 的 0–100 刻度")
        }
        m.recordCANSample(utilization: m.hasCANSample ? m.can.utilizationPercent : nil,
                          connected: m.commConnected, at: baseTime.addingTimeInterval(Double(index)))
        verify(m.canHistory.count == 1 && abs(m.canHistory[0].utilization - expectedPercent) < 0.001,
              "recordCANSample 将 0–1 比例 \(ratio) 写入 0–100 历史刻度")
    }

    // 完整历史曲线：0 → 0.5 → 1、缺失样本不插零、异常值受限或丢弃、断联保留曲线但当前值转 —
    let curve = connectedModel()
    curve.recordCANSample(utilization: nil, connected: true, at: baseTime)
    verify(curve.canHistory.isEmpty, "连接但缺 0x0E 时 recordCANSample 不写假零值")
    curve.recordCANSample(utilization: 0.0, connected: true, at: baseTime.addingTimeInterval(1))
    curve.recordCANSample(utilization: 0.5, connected: true, at: baseTime.addingTimeInterval(2))
    curve.recordCANSample(utilization: 1.0, connected: true, at: baseTime.addingTimeInterval(3))
    curve.recordCANSample(utilization: -0.25, connected: true, at: baseTime.addingTimeInterval(4))
    curve.recordCANSample(utilization: 1.5, connected: true, at: baseTime.addingTimeInterval(5))
    curve.recordCANSample(utilization: .nan, connected: true, at: baseTime.addingTimeInterval(6))
    curve.recordCANSample(utilization: .infinity, connected: true, at: baseTime.addingTimeInterval(7))
    curve.recordCANSample(utilization: -.infinity, connected: true, at: baseTime.addingTimeInterval(8))
    verify(curve.canHistory.map(\.utilization) == [0, 50, 100, 0, 100],
          "CAN 历史曲线按 0–100 记录并限制越界、过滤非有限样本")
    curve.handleClientEventForTest(.response(canPacket(seq: 20, ratio: 0.5)))
    curve.handleClientEventForTest(.commState(.searching))
    curve.recordCANSample(utilization: 0.5, connected: false, at: baseTime.addingTimeInterval(9))
    verify(curve.canHistory.count == 5 && !curve.hasCANSample
          && RobotCANTelemetry(curve).utilizationText == "—"
          && RobotCANTelemetry(curve).historySummary == expectedHistorySummary("—"),
          "断联后保留既有历史曲线但不再写入，且实时与历史当前值回落为 —")

    // 负零与越界/非有限原始值
    verify(RobotCANUtilization(ratio: -0.0)?.text == "0.0%"
          && RobotCANUtilization(ratio: -0.2)?.text == "0.0%"
          && RobotCANUtilization(ratio: 1.4)?.text == "100.0%",
          "CAN 比例负零和越界受限于 0.0%…100.0%")
    verify(RobotCANUtilization(ratio: .nan) == nil && RobotCANUtilization(ratio: .infinity) == nil
          && RobotCANUtilization(ratio: -.infinity) == nil,
          "非有限 CAN 比例返回 nil")
    verify(RobotCANUtilization(percent: 50)?.percent == 50
          && RobotCANUtilization(percent: 120)?.percent == 100
          && RobotCANUtilization(percent: -5)?.percent == 0
          && RobotCANUtilization(percent: .nan) == nil,
          "已换算的 0–100 历史点不重复乘 100 且过滤非有限值")
    verify(RobotCANUtilization.domain == 0.0...100.0 && RobotCANUtilization.ticks == [0, 25, 50, 75, 100],
          "CAN 历史纵轴和刻度均按 0–100%")

    // 非有限 0x0E 包：利用率为 —，但计数仍正常发布
    let invalidPacketModel = connectedModel()
    invalidPacketModel.handleClientEventForTest(.response(canPacket(seq: 30, ratio: .nan, busOff: 8, txFull: 9, rxErr: 1, txErr: 2)))
    let invalidTelemetry = RobotCANTelemetry(invalidPacketModel)
    verify(invalidTelemetry.utilization == nil && invalidTelemetry.utilizationText == "—"
          && invalidTelemetry.busOffText == "8" && invalidTelemetry.txFullText == "9"
          && invalidTelemetry.rxErrorText == "1" && invalidTelemetry.txErrorText == "2",
          "非有限 CAN 利用率显示 —，不影响同包 CAN 计数")
}

// MARK: - #433 控制环吞吐日志：主线程停顿恢复、.stats 积压排空时的吞吐计算

private func throughputLogHz(_ line: String) -> Double? {
    for marker in ["吞吐：", "throughput: "] {
        if let range = line.range(of: marker) {
            let rest = line[range.upperBound...]
            guard let hzRange = rest.range(of: " Hz") else { continue }
            return Double(rest[..<hzRange.lowerBound])
        }
    }
    return nil
}

@MainActor
private func controlLoopThroughputBacklogTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let fileManager = FileManager.default
    let dir = fileManager.temporaryDirectory
        .appendingPathComponent("matchsticks-throughput-test-\(UUID().uuidString)", isDirectory: true)
    try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: dir) }

    var currentLogURL = dir.appendingPathComponent("throughput-initial.log")
    check(Diag.setFileOutput(path: currentLogURL.path), "#433 诊断日志可重定向到隔离临时文件")
    defer { _ = Diag.setFileOutput(path: "") }

    func freshLog() {
        currentLogURL = dir.appendingPathComponent("throughput-\(UUID().uuidString).log")
        _ = Diag.setFileOutput(path: currentLogURL.path)
    }

    func readThroughputLines() -> [String] {
        let text = (try? String(contentsOf: currentLogURL, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init).filter {
            $0.contains("吞吐：") || $0.contains("throughput:")
        }
    }

    func makeModel() -> DSModel {
        let model = DSModel(persistenceEnabled: false, globalStopTap: TestStopTap())
        model.soundsEnabled = false
        model.enableDisableSoundsEnabled = false
        model.estopSoundPlayer = {}
        return model
    }

    // ① 主线程冻结后排空积压：控制环样本在单调钟上间隔 1.01s（tx 每秒 +50 ≈ 50Hz），
    // MainActor 侧在几毫秒内连续消费完——无论中间墙钟怎么睡，结果都按控制环单调区间算，并显式标 backlog。
    do {
        freshLog()
        let model = makeModel()
        var tx: UInt64 = 10_000
        for index in 0..<15 {
            if index > 0 { Thread.sleep(forTimeInterval: index == 5 ? 0.08 : 0.0005) }
            tx += 50
            let loopAt = 100.0 + Double(index) * 1.01
            model.handleClientEventForTest(.stats(lossPercent: 0.05, rttMillis: nil, txCount: tx, rxCount: tx - 10, at: loopAt))
        }
        let lines = readThroughputLines()
        let hzValues = lines.compactMap(throughputLogHz)
        check(!lines.isEmpty && hzValues.count == lines.count,
              "#433 积压排空后每条吞吐窗口都有明确速率结论：\(lines)")
        check(!hzValues.isEmpty && hzValues.allSatisfy { $0 > 40 && $0 < 60 },
              "#433 积压排空后吞吐值等于控制环真实约 49.5Hz，绝不输出 119410/65446 Hz：\(hzValues)")
        check(lines.allSatisfy { $0.contains("backlog=1") },
              "#433 主线程积压排空窗口必须带显式 backlog=1 标记：\(lines)")
    }

    // ② 异常窗口：计数回退、时间戳停滞、跨度异常小、物理不可能高值——一律 window=invalid 且无 Hz 数值片段
    do {
        freshLog()
        let model = makeModel()
        for index in 0..<10 {
            let tx: UInt64 = index < 5 ? UInt64(50_000 + index * 50) : UInt64(index * 50)
            let loopAt = 200.0 + Double(index) * 1.01
            model.handleClientEventForTest(.stats(lossPercent: 0, rttMillis: nil, txCount: tx, rxCount: tx, at: loopAt))
        }
        let lines = readThroughputLines()
        check(lines.count == 1 && lines[0].contains("window=invalid") && lines[0].contains("reason=counterReset")
              && throughputLogHz(lines[0]) == nil && !lines[0].contains(" Hz"),
              "#433 计数回退窗口显式标 invalid 且绝不输出 Hz 数值：\(lines)")
    }

    do {
        freshLog()
        let model = makeModel()
        for index in 0..<10 {
            model.handleClientEventForTest(.stats(lossPercent: 0, rttMillis: nil, txCount: UInt64(10_000 + index * 50),
                                                  rxCount: 1, at: 300.0))
        }
        let lines = readThroughputLines()
        check(lines.count == 1 && lines[0].contains("window=invalid") && lines[0].contains("reason=nonMonotonicSpan")
              && throughputLogHz(lines[0]) == nil,
              "#433 控制环时间戳停滞窗口显式标 invalid 且不输出 Hz：\(lines)")
    }

    do {
        freshLog()
        let model = makeModel()
        for index in 0..<10 {
            model.handleClientEventForTest(.stats(lossPercent: 0, rttMillis: nil, txCount: UInt64(index * 2_000),
                                                  rxCount: UInt64(index * 50), at: 400.0 + Double(index) * 1.01))
        }
        let lines = readThroughputLines()
        check(lines.count == 1 && lines[0].contains("window=invalid") && lines[0].contains("reason=implausibleRate")
              && throughputLogHz(lines[0]) == nil,
              "#433 物理不可能高值窗口显式标 invalid 且不输出超高 Hz：\(lines)")
    }
}
