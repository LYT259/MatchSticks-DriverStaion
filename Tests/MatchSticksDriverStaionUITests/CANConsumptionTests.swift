import AppKit
import DSCore

/// 只投递已解码的 NI 事件，不启动控制环。手动推进生产环境的 1 Hz 日志采样。
@MainActor
func canConsumptionTests(_ check: @MainActor (@autoclosure () -> Bool, String) -> Void) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("can-\(UUID())")
    let suite = TestSettingsSuite.make("org.ghfrc.driverstation.test.can")
    defer {
        suite.delete()
        try? FileManager.default.removeItem(at: root)
    }
    let model = DSModel(settingsDefaults: suite.defaults, persistenceEnabled: false, globalStopTap: TestStopTap())
    let page = FIRSTDSReportingPage(model: model, refresh: RobotRefreshFlow())
    let connected = DSClient.Event.commState(.connected(host: "127.0.0.1"))
    func response(_ ratio: Float?) {
        var wire = ByteWriter()
        wire.bytes(Data([0, 1, 1, 0, 0x31, 0x0c, 0x40, 0]))
        if let ratio {
            // 与 #223 的实机样本共用 CAN 计数器。CPU 已是百分数。
            var payload = ByteWriter()
            payload.f32be(ratio)
            payload.u32be(0)
            payload.u32be(6)
            payload.u8(0)
            payload.u8(0)
            NICodec.appendTag(0x0E, payload.data, to: &wire)
            var cpu = ByteWriter()
            cpu.u8(1)
            for value: Float in [0.5, 0, 0, 0] { cpu.f32be(value) }
            NICodec.appendTag(0x05, cpu.data, to: &wire)
        }
        guard let packet = NICodec.decodeResponse(wire.data) else {
            check(false, "NI 应答应能解码")
            return
        }
        model.handleClientEventForTest(.response(packet))
    }

    func sample(_ label: String, _ expected: String) {
        let lines = page.infoLines
        check(lines.prefix(2) == ["CAN: 0: \(expected)   1: -   2: -", "      3: -   4: -"],
              "\(label) Reporting 实际读数 \(lines.first ?? "")，预期 \(expected)")
        let rect = FIRSTDS.Layout.primaryPageRect
        if let image = renderedRetina(page, width: Int(rect.width), height: Int(rect.height)) {
            let pixels = PixelPage(bitmap: image)
            let firstLineY = FIRSTDS.Layout.reportingFirstLineTop - rect.minY
            // 12pt Roboto Mono 的「CAN: 0: 」之后第一格。数值和缺失横线都须可见。
            let bus0 = CGRect(x: 67, y: firstLineY, width: 8, height: 16)
            check(pixels.hasPixel(in: bus0) { min($0.0, $0.1, $0.2) > 0.55 },
                  "\(label) 位图里 CAN 0 的值必须可见")
            if label == "half" {
                let versionTitle = CGRect(x: 245, y: 5, width: 120, height: 18)
                check(pixels.hasColor(0xFFFFFF, in: versionTitle), "Versions 标题不会被卡片背景遮挡")
            }
            dumpReplicaBitmap(image, name: "can-reporting-\(label)")
        } else {
            check(false, "\(label) Reporting 渲染失败")
        }
        model.appendDSLogEntry()
    }

    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        model.updateDSLogWriter(in: root)
        model.startSessionRecording(directory: root.appendingPathComponent("sessions"),
                                    outboxDirectory: root.appendingPathComponent("outbox"), endpoints: [])
        model.handleClientEventForTest(connected)
        model.setEnabled(true)
        sample("pending", "-")
        let real = Float(bitPattern: 0x3e98af70) // roboRIO 0x0E，0.29821348
        let cases: [(String, Float, String)] = [
            ("zero", 0, "0"), ("half", 0.5, "50"), ("full", 1, "100"),
            ("negative", -0.2, "0"), ("overflow", 1.2, "100"),
            ("nan", .nan, "-"), ("plus-infinity", .infinity, "-"), ("minus-infinity", -.infinity, "-"),
            ("rio", real, "30"),
        ]
        for (label, ratio, expected) in cases {
            Thread.sleep(forTimeInterval: 0.11) // 跨过 100ms 的遥测发布窗口
            response(ratio)
            sample(label, expected)
        }
        model.setEnabled(false)
        model.handleClientEventForTest(.commState(.searching))
        sample("offline", "-")
        model.handleClientEventForTest(connected)
        sample("reconnected", "-")
        Thread.sleep(forTimeInterval: 0.11)
        response(0.5)
        sample("new", "50")
        Thread.sleep(forTimeInterval: 0.11)
        response(nil)
        sample("bare", "50")
        model.finishSessionRecordingNow()
        model.dslogEnabled = false

        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let sessions = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("sessions"),
                                                                   includingPropertiesForKeys: nil)
        guard let ds = files.first(where: { $0.pathExtension == "dslog" }),
              let wpi = files.first(where: { $0.pathExtension == "wpilog" }),
              let session = sessions.first(where: { $0.pathExtension == SessionLogFormat.fileExtension }) else {
            check(false, "缺少 DSLog、WPILog 或 SessionLog 文件")
            return
        }
        let history = model.canHistory.map(\.utilization)
        check(history == [0, 50, 100, 0, 100, Double(real) * 100, 50, 50], "历史不重复缩放或补零 \(history)")

        let bytes = try Data(contentsOf: ds)
        let canBytes = stride(from: DSLogFormat.headerSize + 6, to: bytes.count, by: DSLogFormat.entrySize).map { bytes[$0] }
        check(canBytes == [0, 0, 100, 200, 0, 200, 0, 0, 0, 60, 0, 100, 100], "DSLog 的 CAN 字节 \(canBytes)")
        let entries = try DSLogFile(fileURL: ds).entries
        let dsValues = entries.map(\.canPercent)
        check(dsValues == [0, 0, 50, 100, 0, 100, 0, 0, 0, 30, 0, 50, 50], "DSLog 回读（缺失按格式写零）\(dsValues)")
        check(entries.last?.cpuPercent == 0.5, "DSLog 低于 1% 的 CPU 不放大")

        let samples = SessionLogReader.lines(in: try Data(contentsOf: session)).filter { $0["type"] as? String == "sample" }
        let canValues = samples.map { ($0["can"] as? NSNumber)?.doubleValue }
        check(samples.allSatisfy { $0["can"] is NSNumber || $0["can"] is NSNull }
              && canValues == [nil, 0, 50, 100, 0, 100, nil, nil, nil, 29.8, nil, nil, 50, 50], "会话 can 百分数或 null \(canValues)")
        check(samples.last?["rioCPU"] as? Double == 0.5, "会话 CPU 百分数保持不变")

        let file = try WPILogFile(fileURL: wpi)
        func doubles(_ name: String) -> [Double] {
            guard let entry = file.entries.first(where: { $0.name == name }), entry.type == "double",
                  entry.metadata.isEmpty else {
                check(false, "缺少原有 WPILog 条目或字段定义变化 \(name)")
                return []
            }
            return file.records.filter { $0.entry == entry.id }.compactMap { record in
                guard record.payload.count == 8 else {
                    check(false, "\(name) double 应占 8 字节")
                    return nil
                }
                return Double(bitPattern: UInt64(littleEndian: record.payload.withUnsafeBytes {
                    $0.loadUnaligned(as: UInt64.self)
                }))
            }
        }
        let ratios = doubles("/DS/CAN Util")
        check(ratios == [0, 0.5, 1, 0, 1, Double(real), 0.5, 0.5], "WPILog 保留 0–1 比例 \(ratios)")
        let cpu = doubles("/DS/RoboRIO CPU")
        check(cpu.count == samples.count && cpu.last == 0.5, "缺少 CAN 时 WPILog 仍记录 CPU")
    } catch {
        check(false, "CAN 日志写入或回读失败 \(error)")
    }
}
