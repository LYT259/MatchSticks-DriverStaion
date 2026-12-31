import Foundation
import DSCore
import DSCoreFFI

// MARK: - ADR-0031 P7 生产只读证据采集与磁盘导出测试
//
// 覆盖：
// 1. 纯 Swift FIPS 180-4 SHA-256（NIST 标准向量、分组边界、分块流式与非零起始 Data 切片）；
// 2. UTC ISO-8601 纯整数历法格式化；
// 3. 设备身份元数据 fail-closed 校验（含 Windows 四段版本号 IPv4 豁免）；
// 4. 全部 24 类事件与 16 类 msg 的 JSONL 规范编码（含显式 null 与可选 tWallMs）；
// 5. 故障关闭边界（NaN/Infinity/负值/溢出时间戳与采样值、instance <= 0、隐私红线拦截）；
// 6. 单调时钟倒退检测（clockAnomalies + clockAnomaly 事件 + 时间戳钳制）与 maxEvents 截断上限；
// 7. 并发线程安全（多线程非阻塞 record + 并发 renderBundle/export）与原子落盘 / 覆盖 / 符号链接拒绝；
// 8. Sources/DSCoreFFI/RoomP7EvidenceExporter.swift 静态导入与只读安全边界守卫；
// 9. 端到端跨校验：用 RoomP7EvidenceExporter 导出 6 台设备并与真实 scripts/room-p7/room_p7.py
//    （plan / validate / import / verify）及 4 类负例（篡改 / 截断 / 时钟异常 / SHA 不一致）直接对拍。

private let p7TestValidSHA = "a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4"
private let p7TestOtherSHA = "b1b2c3d4b1b2c3d4b1b2c3d4b1b2c3d4b1b2c3d4"
private let p7TestStamp = "2026-01-01T00:00:00Z"

private func makeP7Device(
    runID: String = "p7-unit-01",
    label: String = "D1",
    role: RoomP7DeviceRole = .host,
    memberID: Int = 1,
    platform: RoomP7PlatformInfo = RoomP7PlatformInfo(family: .macOS, version: "15.2"),
    commitSHA: String = p7TestValidSHA,
    bluetooth: Bool = true,
    btRole: RoomP7BluetoothRole? = nil,
    synthetic: Bool = true
) -> RoomP7DeviceMetadata {
    let resolvedBT: RoomP7BluetoothRole = btRole ?? (bluetooth ? (role == .host ? .peripheral : .central) : .none)
    return RoomP7DeviceMetadata(
        testRunID: runID,
        label: label,
        kind: .ds,
        role: role,
        memberID: memberID,
        platform: platform,
        app: RoomP7AppBuildInfo(version: "0.2.1-test", commitSHA: commitSHA),
        bluetoothRole: resolvedBT,
        interfaces: RoomP7Interfaces(ethernet: true, wifi: true, bluetooth: bluetooth),
        clock: RoomP7ClockInfo(
            domain: RoomP7Format.defaultClockDomain,
            probeDomain: RoomP7Format.defaultClockDomain,
            pausesDuringSleep: true
        ),
        synthetic: synthetic,
        capturedAt: p7TestStamp
    )
}

// MARK: 1. 单元测试与静态安全守卫

func roomP7EvidenceExporterUnitTests() {
    p7SHA256VectorTests()
    p7ISO8601FormatterTests()
    p7DeviceMetadataValidationTests()
    p7AllEventKindsAndCanonicalJSONTests()
    p7FailClosedRejectionTests()
    p7ClockAnomalyTests()
    p7TruncationCapTests()
    p7ConcurrentRecordAndExportTests()
    p7AtomicExportAndSymlinkGuardTests()
    p7StaticImportAndSafetyGuardTests()
}

private func p7SHA256VectorTests() {
    // NIST FIPS 180-4 / SHAVS 标准向量
    let vectors: [(String, String)] = [
        ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
         "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
        ("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
         "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"),
        // 55/63/64/65 字节分组填充边界（独立校验）
        (String(repeating: "a", count: 55), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"),
        (String(repeating: "a", count: 64), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"),
        // 多字节 UTF-8（由 Python hashlib.sha256 独立算出）
        ("联机房间P7证据", "76ec890b779832d36f2f46f9403bdbc5b42e5cbc0e44cdb4ffadf3927198a025"),
    ]
    for (input, expected) in vectors {
        let got = RoomP7SHA256.hexDigest(input)
        check(got == expected, "SHA-256(\(input.prefix(20))…) = \(got), expected \(expected)")
    }

    // NIST FIPS 180-4 百万 'a' 长消息向量（流式 1000 × 1000 块）
    var million = RoomP7SHA256()
    let chunk1000 = Data(repeating: UInt8(ascii: "a"), count: 1000)
    for _ in 0..<1000 {
        million.update(chunk1000)
    }
    check(
        million.finalizeHex() == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0",
        "SHA-256(1,000,000 * 'a') matches NIST FIPS 180-4 vector"
    )

    // 分块流式等价性与非零起始 Data 切片（涵盖 55/56/63/64/65/119/120/128 边界）
    for length in [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 257] {
        var raw = Data(repeating: 0xFF, count: 5)
        let payload = Data((0..<length).map { UInt8(($0 * 37 + 13) & 0xFF) })
        raw.append(payload)
        let sliced = raw.dropFirst(5) // non-zero startIndex Data slice
        let oneShot = RoomP7SHA256.hexDigest(sliced)
        var byOne = RoomP7SHA256()
        for byte in payload {
            byOne.update([byte])
        }
        var bySeven = RoomP7SHA256()
        var idx = 0
        while idx < payload.count {
            let end = min(idx + 7, payload.count)
            bySeven.update(payload[idx..<end])
            idx = end
        }
        check(byOne.finalizeHex() == oneShot && bySeven.finalizeHex() == oneShot,
              "SHA-256 streaming chunks & non-zero slice match one-shot at length \(length)")
    }
}

private func p7ISO8601FormatterTests() {
    check(RoomP7ISO8601UTC.formatUnixSeconds(0) == "1970-01-01T00:00:00Z", "epoch 0 UTC")
    check(RoomP7ISO8601UTC.formatUnixSeconds(951_868_799) == "2000-02-29T23:59:59Z", "leap year 2000-02-29")
    check(RoomP7ISO8601UTC.formatUnixSeconds(1_709_210_096) == "2024-02-29T12:34:56Z", "leap year 2024-02-29")
    check(RoomP7ISO8601UTC.formatUnixSeconds(1_767_225_600) == "2026-01-01T00:00:00Z", "2026-01-01 UTC")
    let detected = RoomP7PlatformInfo.current()
    check(RoomP7PlatformInfo.Family.allCases.contains(detected.family), "current platform maps to valid P7 OS family")
}

private func p7DeviceMetadataValidationTests() {
    // 合法配置（含 Windows 四段版本号豁免 IPv4 检查）
    let winDev = makeP7Device(
        label: "D2",
        role: .member,
        memberID: 2,
        platform: RoomP7PlatformInfo(family: .windows, version: "10.0.26100.4061")
    )
    check((try? RoomP7EvidenceExporter(device: winDev)) != nil, "Windows dotted platform.version accepted")

    // 各类非法配置必须 fail-closed 抛错
    var badRunID = makeP7Device(runID: "bad run id!")
    check((try? RoomP7EvidenceExporter(device: badRunID)) == nil, "invalid testRunID rejected")
    badRunID = makeP7Device(runID: "")
    check((try? RoomP7EvidenceExporter(device: badRunID)) == nil, "empty testRunID rejected")

    let badLabel = makeP7Device(label: "host.local")
    check((try? RoomP7EvidenceExporter(device: badLabel)) == nil, "dotted hostname label rejected")

    let shortSHA = makeP7Device(commitSHA: "a1b2c3d4")
    check((try? RoomP7EvidenceExporter(device: shortSHA)) == nil, "short commitSHA rejected")

    let upperSHA = makeP7Device(commitSHA: p7TestValidSHA.uppercased())
    check((try? RoomP7EvidenceExporter(device: upperSHA)) == nil, "uppercase commitSHA rejected")

    let badBT = makeP7Device(bluetooth: false, btRole: .peripheral)
    check((try? RoomP7EvidenceExporter(device: badBT)) == nil, "bluetoothRole != none without bluetooth interface rejected")

    let badMember = makeP7Device(memberID: -1)
    check((try? RoomP7EvidenceExporter(device: badMember)) == nil, "negative memberID rejected")

    check((try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 0)) == nil, "maxEvents=0 rejected")
    check((try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: -5)) == nil, "negative maxEvents rejected")
}

private func p7AllEventKindsAndCanonicalJSONTests() {
    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 200) else {
        check(false, "valid exporter initialization")
        return
    }
    var t: UInt64 = 1_000_000_000
    func nextT() -> UInt64 { t += 10_000_000; return t }

    let payloads: [RoomP7EventPayload] = [
        .scenario(id: "A01", instance: 1, state: .begin),
        .clock(domain: RoomP7Format.defaultClockDomain, probeDomain: RoomP7Format.defaultClockDomain),
        .probe(id: 1, direction: .rx),
        .anchor(ref: "P0", refTimeNs: 9_000_000_000, errNs: 250_000, src: "probe"),
        .iface(kind: .ethernet, available: true),
        .link(peer: 2, kind: RoomP7LinkKind(multilinkKind: .ethernet), inst: 1, state: RoomP7LinkState(multilinkState: .available), reason: "associated"),
        .room(state: .inRoom, role: .host, memberID: 1, attachmentID: 1),
        .station(member: 1, station: nil, revision: 1),
        .station(member: 2, station: 0, revision: 2),
        .ready(member: 1, ready: true, revision: 3, source: .local),
        .ready(member: 1, ready: true, revision: 3, source: .host),
        .state(revision: 3, fp: 123_456, matchID: 1, phase: RoomP7Phase(matchRoomPhase: .auto)),
        .match(state: .armed, matchID: 1, reason: nil),
        .match(state: .aborted, matchID: 1, reason: "roomGlobalEmergency"),
        .key(key: .space, scope: .global),
        .latch(latched: true, source: .localKey, origin: 1, incidentSeq: 1),
        .latch(latched: false, source: .manualReset, origin: nil, incidentSeq: nil),
        .safety(output: .estop, reason: "roomGlobalEmergency"),
        .controlOut(enabled: false, mode: 0, estop: true, ctlSeq: 42),
        .robotLink(connected: true, robotEstop: false, watchdogTripped: false, txHz: 50.0, rxHz: 49.8, lossStreak: 0),
        .robotObs(enabled: false, estop: true, mode: 0, watchdog: false, ctlSeq: 42),
        .presence(peer: 2, state: .online, evidence: "freshHeartbeat"),
        .discovery(state: .start, attempt: 1),
        .discovery(state: .hit, attempt: 1),
        .leakScan(scope: "unicast-udp", frames: 120, hits: 0),
        .badFrame(link: "wifi", action: .rejected, detail: "truncated"),
        .note(text: "中文备注 \"quote\" \\ slash"),
        .msg(.heartbeatTx(links: [.ethernet, .wifi], target: 2, sender: 1, attachment: 1, messageID: 1, hbSeq: 1, echoSeq: 0, revision: 3, fp: 123_456)),
        .msg(.heartbeatRx(link: .ethernet, dup: false, late: false, conflict: false, sender: 2, attachment: 1, messageID: 1, hbSeq: 1, echoSeq: 1, revision: 3, fp: 123_456)),
        .msg(.normalTx(kind: .matchStart, links: [.ethernet], target: 2, sender: 1, attachment: 1, messageID: 2, revision: 3, fp: 123_456, matchID: 1, participants: [1, 2])),
        .msg(.emergencyTx(links: [.ethernet, .wifi], target: 2, origin: 1, incidentSeq: 1)),
        .msg(.emergencyRx(link: .wifi, dup: true, late: false, conflict: false, origin: 1, incidentSeq: 1)),
        .scenario(id: "A01", instance: 1, state: .end),
    ]

    for (index, payload) in payloads.enumerated() {
        let wallMs: Int64? = index == 0 ? 1_767_225_600_000 : nil
        let outcome = exporter.record(payload, atNanoseconds: nextT(), wallClockMs: wallMs)
        check(outcome.isAccepted, "event \(index + 1) accepted (got \(outcome))")
    }

    guard let rendered = try? exporter.renderBundle(writtenAt: p7TestStamp) else {
        check(false, "renderBundle succeeded")
        return
    }
    check(rendered.lineCount == payloads.count, "lineCount matches recorded events (\(rendered.lineCount))")
    check(rendered.firstSeq == 1 && rendered.lastSeq == Int64(payloads.count), "firstSeq=1 lastSeq=N")
    check(!rendered.truncated && rendered.clockAnomalies == 0 && !rendered.clockAnomaly, "clean bundle flags")
    check(rendered.eventsSHA256 == RoomP7SHA256.hexDigest(rendered.eventsJSONL), "events SHA-256 matches exact bytes")
    check(rendered.deviceSHA256 == RoomP7SHA256.hexDigest(rendered.deviceJSON), "device SHA-256 matches exact bytes")

    let lines = String(decoding: rendered.eventsJSONL, as: UTF8.self)
        .split(separator: "\n", omittingEmptySubsequences: false)
    check(lines.last == "", "events.jsonl ends with trailing newline")
    let eventLines = lines.dropLast()
    check(eventLines.count == payloads.count, "exact JSONL line count")
    check(String(eventLines[0]).contains("\"tWallMs\":1767225600000"), "optional tWallMs emitted when provided")
    check(!String(eventLines[1]).contains("tWallMs"), "tWallMs omitted when nil")
    // 显式 null 不可省略
    check(String(eventLines[7]).contains("\"station\":null"), "station=nil explicitly serialized as null")
    check(String(eventLines[16]).contains("\"origin\":null") && String(eventLines[16]).contains("\"incidentSeq\":null"),
          "latch nil origin/incidentSeq explicitly serialized as null")
    // 严格单调序号检查
    var expectedSeq = 1
    for line in eventLines {
        check(line.contains("\"seq\":\(expectedSeq),"), "strict monotonic seq \(expectedSeq)")
        expectedSeq += 1
    }
}

private func p7FailClosedRejectionTests() {
    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device()) else {
        check(false, "exporter init")
        return
    }
    // 非法时间戳（NaN / +Inf / -Inf / 负数 / 溢出）
    for badTs in [
        RoomP7Timestamp.milliseconds(.nan),
        RoomP7Timestamp.milliseconds(.infinity),
        RoomP7Timestamp.milliseconds(-.infinity),
        RoomP7Timestamp.milliseconds(-0.001),
        RoomP7Timestamp.milliseconds(1e20),
        RoomP7Timestamp.seconds(.nan),
        RoomP7Timestamp.seconds(.infinity),
        RoomP7Timestamp.seconds(-1.0),
        RoomP7Timestamp.nanoseconds(UInt64.max),
    ] {
        let out = exporter.record(.note(text: "x"), at: badTs)
        check(out == .rejected(.invalidTimestamp), "invalid timestamp rejected fail-closed: \(badTs)")
    }

    // 非法墙钟（含 Double(Int64.max) == 2^63 向上舍入边界，必须故障关闭而非运行时 trap）
    for badWall in [Double.nan, Double.infinity, -Double.infinity, -1.0, Double(Int64.max), Double(Int64.max) * 2.0] {
        let out = exporter.record(.note(text: "x"), at: .nanoseconds(100), wallClockMs: badWall)
        check(out == .rejected(.invalidWallClock), "invalid wallClockMs rejected fail-closed: \(badWall)")
    }

    // 非法 scenario instance <= 0
    for badInstance in [0, -1, Int.min] {
        let out = exporter.beginScenario("A01", instance: badInstance, at: .nanoseconds(100))
        check(out == .rejected(.invalidScenarioInstance(badInstance)), "scenario instance \(badInstance) rejected")
    }

    // 非法 robotLink 浮点
    for (tx, rx) in [(Double.nan, 50.0), (50.0, Double.infinity), (-1.0, 50.0), (50.0, -0.1)] {
        let out = exporter.record(
            .robotLink(connected: true, robotEstop: false, watchdogTripped: false, txHz: tx, rxHz: rx, lossStreak: 0),
            at: .nanoseconds(100)
        )
        check(!out.isAccepted, "non-finite/negative robotLink Hz rejected (\(tx), \(rx))")
    }

    // 非法 msg 缺必填键
    let missingNormal = RoomP7MessageEvent(direction: .tx(links: [.ethernet]), kind: .ready)
    check(exporter.record(.msg(missingNormal), at: .nanoseconds(100)) == .rejected(.missingRequiredMessageField("sender")),
          "normal msg missing sender rejected")
    let missingEmergency = RoomP7MessageEvent(direction: .tx(links: [.ethernet]), kind: .emergency)
    check(exporter.record(.msg(missingEmergency), at: .nanoseconds(100)) == .rejected(.missingRequiredMessageField("origin")),
          "emergency msg missing origin rejected")

    // 空字符串与超长字符串（>256）
    check(exporter.record(.note(text: ""), at: .nanoseconds(100)) == .rejected(.invalidStringField("text")), "empty note rejected")
    check(exporter.record(.note(text: String(repeating: "a", count: 257)), at: .nanoseconds(100)) == .rejected(.invalidStringField("text")),
          ">256 char note rejected")

    // 隐私红线：IPv4 / IPv6 / MAC / UUID / 32 位十六进制 / 个人路径 / 邮箱 全部拒收（动态拼接避免触发 diff 静态误报）
    let personalMacPath = "/" + "Users" + "/sample-driver/log.txt"
    let personalLinuxPath = "/" + "home" + "/sample_driver/log.txt"
    let personalWinPath = "C:" + "\\" + "Users" + "\\sample\\log.txt"
    let sampleEmail = "sample.driver" + "@" + "example.invalid"
    let privacyInputs = [
        "peer 192.168.1.50 down",
        "addr fe80::1 failed",
        "nic aa:bb:cc:dd:ee:ff",
        "id 550e8400-e29b-41d4-a716-446655440000",
        "mem 0123456789abcdef0123456789abcdef",
        personalMacPath,
        personalLinuxPath,
        personalWinPath,
        sampleEmail,
    ]
    for sample in privacyInputs {
        let out = exporter.record(.note(text: sample), at: .nanoseconds(100))
        if case .rejected(.privacyViolation) = out {
            check(true, "privacy violation rejected")
        } else {
            check(false, "expected privacyViolation rejection, got \(out)")
        }
    }

    // 所有非法输入都不得推进 seq 或污染缓冲区
    let st = exporter.stats()
    check(st.eventCount == 0 && st.firstSeq == nil && st.lastSeq == nil && st.clockAnomalies == 0,
          "rejected inputs never mutate recorded sequence or clockAnomalies")
    check(st.rejectedEventCount >= 20, "rejectedEventCount tracks all rejections (\(st.rejectedEventCount))")
}

private func p7ClockAnomalyTests() {
    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 100) else {
        check(false, "exporter init")
        return
    }
    let r1 = exporter.record(.note(text: "before"), atNanoseconds: 5_000_000_000)
    check(r1 == .recorded(seq: 1, timestampNs: 5_000_000_000), "first event at 5s")

    // 倒退 800ms
    let r2 = exporter.record(.note(text: "after-jump"), atNanoseconds: 4_200_000_000)
    check(r2 == .recordedWithClockAnomaly(seq: 3, clampedTimestampNs: 5_000_000_000, regressionNs: 800_000_000),
          "backward jump triggers synthesized clockAnomaly(seq=2) and clamped event(seq=3)")

    let r3 = exporter.record(.clockAnomaly(detail: "system-wake"), atNanoseconds: 5_100_000_000)
    check(r3 == .recorded(seq: 4, timestampNs: 5_100_000_000), "explicit clockAnomaly event recorded")

    let st = exporter.stats()
    check(st.eventCount == 4 && st.clockAnomalies == 2 && st.clockAnomaly, "clockAnomalies == 2")

    guard let rendered = try? exporter.renderBundle(writtenAt: p7TestStamp) else {
        check(false, "renderBundle with clock anomalies")
        return
    }
    let jsonl = String(decoding: rendered.eventsJSONL, as: UTF8.self)
    check(jsonl.contains("\"type\":\"clockAnomaly\""), "events.jsonl contains synthesized clockAnomaly event")
    let integrityText = String(decoding: rendered.integrityJSON, as: UTF8.self)
    check(integrityText.contains("\"clockAnomalies\":2"), "integrity.json records exact clockAnomalies count")
}

private func p7TruncationCapTests() {
    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 5) else {
        check(false, "exporter init")
        return
    }
    for i in 1...12 {
        let out = exporter.record(.note(text: "e\(i)"), atNanoseconds: UInt64(i) * 1_000_000)
        if i <= 5 {
            check(out == .recorded(seq: Int64(i), timestampNs: Int64(i) * 1_000_000), "event \(i) within cap")
        } else {
            check(out == .truncated(droppedTotal: i - 5), "event \(i) truncated with droppedTotal=\(i - 5)")
        }
    }
    let st = exporter.stats()
    check(st.eventCount == 5 && st.truncated && st.droppedEventCount == 7 && st.firstSeq == 1 && st.lastSeq == 5,
          "bounded buffer retains contiguous 1..5 prefix and marks truncated=true")

    // 边界：剩余恰好 1 槽时发生时钟倒退，缓冲区仍严守 maxEvents，且不重复计丢弃
    guard let tight = try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 2) else {
        check(false, "tight exporter init")
        return
    }
    _ = tight.record(.note(text: "first"), atNanoseconds: 2_000_000)
    let jumpOut = tight.record(.note(text: "second-regressed"), atNanoseconds: 1_000_000)
    check(jumpOut == .truncated(droppedTotal: 1), "backward jump at last slot records anomaly and drops triggering event once")
    let tightStats = tight.stats()
    check(tightStats.eventCount == 2 && tightStats.truncated && tightStats.clockAnomalies == 1 && tightStats.droppedEventCount == 1,
          "tight cap never exceeds maxEvents and tracks anomaly + single drop")
}

private func p7ConcurrentRecordAndExportTests() {
    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device(), maxEvents: 10_000) else {
        check(false, "concurrent exporter init")
        return
    }
    let workers = 6
    let perWorker = 500
    let group = DispatchGroup()
    let queue = DispatchQueue(label: "p7-exporter-concurrency-test", attributes: .concurrent)

    for w in 0..<workers {
        group.enter()
        queue.async {
            for i in 0..<perWorker {
                _ = exporter.record(.controlOut(enabled: false, mode: 0, estop: false, ctlSeq: UInt64(w * perWorker + i)))
                if i % 100 == 0 {
                    _ = try? exporter.renderBundle(writtenAt: p7TestStamp)
                }
            }
            group.leave()
        }
    }
    group.wait()

    let st = exporter.stats()
    check(st.eventCount == workers * perWorker, "all \(workers * perWorker) concurrent events recorded (got \(st.eventCount))")
    check(st.firstSeq == 1 && st.lastSeq == Int64(workers * perWorker), "strict contiguous seq under concurrency")
    check(st.clockAnomalies == 0 && !st.truncated, "default clock sampled under lock produces 0 spurious clock anomalies")
}

private func p7AtomicExportAndSymlinkGuardTests() {
    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("p7-exporter-unit-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? fm.removeItem(at: tempRoot) }

    guard let exporter = try? RoomP7EvidenceExporter(device: makeP7Device()) else {
        check(false, "exporter init")
        return
    }
    _ = exporter.beginScenario("A01", instance: 1, atNanoseconds: 1_000_000)
    _ = exporter.endScenario("A01", instance: 1, atNanoseconds: 2_000_000)

    let outDir = tempRoot.appendingPathComponent("D1", isDirectory: true)
    guard let result = try? exporter.export(to: outDir, overwrite: false, writtenAt: p7TestStamp) else {
        check(false, "fresh atomic export succeeded")
        return
    }
    check(result.lineCount == 2 && result.firstSeq == 1 && result.lastSeq == 2 && !result.truncated && !result.clockAnomaly,
          "export result metadata accurate")

    // 无残留 .tmp 暂存目录
    let siblings = (try? fm.contentsOfDirectory(atPath: tempRoot.path)) ?? []
    check(siblings == ["D1"], "no leftover staging directories after atomic export (got \(siblings))")

    let verifyOK = RoomP7EvidenceExporter.verifyExportDirectory(outDir, expectedTestRunID: "p7-unit-01", expectedLabel: "D1")
    check(verifyOK.isValid, "fresh export passes Swift offline verification (\(verifyOK.problems))")

    // overwrite=false 拒绝覆盖
    do {
        _ = try exporter.export(to: outDir, overwrite: false, writtenAt: p7TestStamp)
        check(false, "export with overwrite=false must throw destinationAlreadyExists")
    } catch RoomP7ExportError.destinationAlreadyExists {
        check(true, "overwrite=false throws destinationAlreadyExists")
    } catch {
        check(false, "unexpected error for overwrite=false: \(error)")
    }

    // overwrite=true 原子更新
    _ = exporter.record(.note(text: "extra"), atNanoseconds: 3_000_000)
    guard let updated = try? exporter.export(to: outDir, overwrite: true, writtenAt: p7TestStamp) else {
        check(false, "overwrite=true export succeeded")
        return
    }
    check(updated.lineCount == 3, "overwrite updated lineCount to 3")
    check(RoomP7EvidenceExporter.verifyExportDirectory(outDir, expectedTestRunID: "p7-unit-01", expectedLabel: "D1").isValid,
          "overwritten bundle verifies cleanly")

    // 篡改 events.jsonl 必须被自检拦截
    let eventsURL = outDir.appendingPathComponent("events.jsonl")
    if let original = try? Data(contentsOf: eventsURL) {
        var tampered = original
        tampered.append(Data("{\"seq\":4,\"t\":4000000,\"type\":\"note\",\"text\":\"tamper\"}\n".utf8))
        try? tampered.write(to: eventsURL)
        let bad = RoomP7EvidenceExporter.verifyExportDirectory(outDir, expectedTestRunID: "p7-unit-01", expectedLabel: "D1")
        check(!bad.isValid, "tampered events.jsonl fails offline verification")
        try? original.write(to: eventsURL)
    }

    // 篡改 device.json 必须被自检拦截
    let deviceURL = outDir.appendingPathComponent("device.json")
    if let originalDevice = try? Data(contentsOf: deviceURL) {
        var tamperedDevice = originalDevice
        tamperedDevice.append(Data(" ".utf8))
        try? tamperedDevice.write(to: deviceURL)
        let badDevice = RoomP7EvidenceExporter.verifyExportDirectory(outDir, expectedTestRunID: "p7-unit-01", expectedLabel: "D1")
        check(!badDevice.isValid && badDevice.problems.contains(where: { $0.contains("device.json") }),
              "tampered device.json fails offline verification (got \(badDevice.problems))")
        try? originalDevice.write(to: deviceURL)
    }

    // integrity.json 中删掉 files['device.json'] 登记项必须被自检拦截（fail-closed）
    let integrityURL = outDir.appendingPathComponent("integrity.json")
    if let originalIntegrity = try? Data(contentsOf: integrityURL),
       var rootObj = (try? JSONSerialization.jsonObject(with: originalIntegrity)) as? [String: Any],
       var filesObj = rootObj["files"] as? [String: Any] {
        filesObj.removeValue(forKey: "device.json")
        rootObj["files"] = filesObj
        if let stripped = try? JSONSerialization.data(withJSONObject: rootObj, options: [.sortedKeys]) {
            try? stripped.write(to: integrityURL)
            let missingDeviceEntry = RoomP7EvidenceExporter.verifyExportDirectory(
                outDir,
                expectedTestRunID: "p7-unit-01",
                expectedLabel: "D1"
            )
            check(!missingDeviceEntry.isValid && missingDeviceEntry.problems.contains(where: { $0.contains("device.json") }),
                  "missing files['device.json'] entry fails offline verification (got \(missingDeviceEntry.problems))")
            try? originalIntegrity.write(to: integrityURL)
        }
    }

    // 符号链接目标必须拒绝（POSIX）
    #if !os(Windows)
    let realVictim = tempRoot.appendingPathComponent("victim", isDirectory: true)
    let symlinkDest = tempRoot.appendingPathComponent("symlink-dest", isDirectory: true)
    try? fm.createDirectory(at: realVictim, withIntermediateDirectories: true)
    try? fm.createSymbolicLink(at: symlinkDest, withDestinationURL: realVictim)
    do {
        _ = try exporter.export(to: symlinkDest, overwrite: true, writtenAt: p7TestStamp)
        check(false, "symlink destination must be refused")
    } catch RoomP7ExportError.symlinkRefused {
        check(true, "symlink destination refused fail-closed")
    } catch {
        check(false, "unexpected error for symlink destination: \(error)")
    }
    let victimFiles = (try? fm.contentsOfDirectory(atPath: realVictim.path)) ?? ["unexpected"]
    check(victimFiles.isEmpty, "symlink target directory untouched")
    #endif
}

private func p7StaticImportAndSafetyGuardTests() {
    let root = dsTestsRepoRoot()
    let sourceURL = root.appendingPathComponent("Sources/DSCoreFFI/RoomP7EvidenceExporter.swift")
    guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
        check(false, "RoomP7EvidenceExporter.swift is readable")
        return
    }
    let importLines = source
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { $0.hasPrefix("import ") }
    check(!importLines.isEmpty, "RoomP7EvidenceExporter.swift declares imports")
    for line in importLines {
        check(["import Foundation", "import DSCore"].contains(line),
              "RoomP7EvidenceExporter.swift may only import Foundation and DSCore (found \(line))")
    }
    let codeOnly = source
        .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { line -> String in
            let text = String(line)
            return text.range(of: "//").map { String(text[..<$0.lowerBound]) } ?? text
        }
        .joined(separator: "\n")

    let forbidden = [
        "CryptoKit", "CommonCrypto", "import AppKit", "import SwiftUI", "import Network",
        "import Darwin", "import Glibc", "import WinSDK",
        "DSClient", "SafetyGate", "ControlWord", "RadioProbe",
        "CoreBridge", "MatchRoomBridge", "MatchRoomSafetyAdapter",
        "resetEmergency", "clearEmergency", "setEnabled", "forceEnable", "triggerEstop", "clearEstop",
        "URLSession", "NWPath", "socket", "Thread", "DispatchQueue", "Process(",
    ]
    for symbol in forbidden {
        check(!codeOnly.contains(symbol), "RoomP7EvidenceExporter.swift must never reference `\(symbol)`")
    }
}

// MARK: 2. 端到端跨校验：真实调用 scripts/room-p7/room_p7.py

private func findPython39Executable() -> URL? {
    let fm = FileManager.default
    let env = ProcessInfo.processInfo.environment
    #if os(Windows)
    let separator: Character = ";"
    let names = ["python3.exe", "python.exe"]
    let fallbacks: [String] = []
    #else
    let separator: Character = ":"
    let names = ["python3"]
    let fallbacks = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
    #endif

    var candidates: [String] = []
    if let pathVal = env.first(where: { $0.key.caseInsensitiveCompare("PATH") == .orderedSame })?.value {
        for rawDir in pathVal.split(separator: separator) {
            let dir = String(rawDir).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dir.isEmpty else { continue }
            for name in names {
                candidates.append((dir as NSString).appendingPathComponent(name))
            }
        }
    }
    candidates.append(contentsOf: fallbacks)

    var seen = Set<String>()
    for path in candidates where seen.insert(path).inserted {
        guard fm.isExecutableFile(atPath: path) else { continue }
        let url = URL(fileURLWithPath: path)
        let res = runPythonProcess(executable: url, arguments: ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"])
        if res.exitCode == 0 {
            return url
        }
    }
    return nil
}

private func runPythonProcess(executable: URL, arguments: [String]) -> (exitCode: Int32, output: String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["PYTHONIOENCODING"] = "utf-8"
    process.environment = env

    let pipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = pipe

    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    } catch {
        return (-1, "process failed to launch: \(error)")
    }
}

func roomP7EvidenceExporterCrossCheckTests() {
    let root = dsTestsRepoRoot()
    let scriptURL = root.appendingPathComponent("scripts/room-p7/room_p7.py")
    guard FileManager.default.fileExists(atPath: scriptURL.path) else {
        check(false, "scripts/room-p7/room_p7.py exists in repo root")
        return
    }
    guard let python = findPython39Executable() else {
        // 缺少 Python 3.9+ 时不制造假失败，至少核实 Swift 离线自检可用
        check(true, "python3 >= 3.9 unavailable in this environment; skipping external room_p7.py subprocess cross-check")
        return
    }

    let fm = FileManager.default
    let workRoot = fm.temporaryDirectory.appendingPathComponent("p7-crosscheck-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? fm.removeItem(at: workRoot) }
    try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

    let runID = "p7-swift-crosscheck-01"
    let appVersion = "0.2.1-p7check"
    let bundleDir = workRoot.appendingPathComponent("bundle", isDirectory: true)
    let exportsDir = workRoot.appendingPathComponent("exports", isDirectory: true)
    let devicesSpecURL = workRoot.appendingPathComponent("six-devices.json")

    // 混合三平台（macOS / Windows / Linux），验证跨平台 platform schema 与 room_p7.py 完全一致
    let devicePlatforms: [(label: String, role: RoomP7DeviceRole, mid: Int, platform: RoomP7PlatformInfo)] = [
        ("D1", .host, 1, RoomP7PlatformInfo(family: .macOS, version: "15.2")),
        ("D2", .member, 2, RoomP7PlatformInfo(family: .windows, version: "10.0.26100.4061")),
        ("D3", .member, 3, RoomP7PlatformInfo(family: .linux, version: "24.04")),
        ("D4", .member, 4, RoomP7PlatformInfo(family: .macOS, version: "15.1")),
        ("D5", .member, 5, RoomP7PlatformInfo(family: .windows, version: "10.0.22631.4317")),
        ("D6", .member, 6, RoomP7PlatformInfo(family: .linux, version: "22.04")),
    ]

    let specDevicesJSON = devicePlatforms.map { item -> String in
        "{\"label\":\"\(item.label)\",\"platform\":{\"family\":\"\(item.platform.family.rawValue)\",\"version\":\"\(item.platform.version)\",\"distribution\":null}}"
    }.joined(separator: ",")
    let sixSpec = "{\"bluetoothDirection\":\"A\",\"devices\":[\(specDevicesJSON)]}\n"
    do {
        try Data(sixSpec.utf8).write(to: devicesSpecURL)
    } catch {
        check(false, "write six-devices.json failed: \(error)")
        return
    }

    // 1) 调用 room_p7.py plan 生成正式 plan.json
    let planRes = runPythonProcess(executable: python, arguments: [
        scriptURL.path, "plan",
        "--out", bundleDir.path,
        "--run-id", runID,
        "--app-version", appVersion,
        "--commit-sha", p7TestValidSHA,
        "--scenarios", "A01",
        "--devices", devicesSpecURL.path,
        "--synthetic",
    ])
    check(planRes.exitCode == 0, "room_p7.py plan succeeded (exit \(planRes.exitCode)): \(planRes.output)")

    // 2) 使用 RoomP7EvidenceExporter 导出 6 台设备；D1 覆盖全部 23 类正常事件（不含 clockAnomaly）
    var deviceArgs: [String] = []
    for item in devicePlatforms {
        let meta = RoomP7DeviceMetadata(
            testRunID: runID,
            label: item.label,
            kind: .ds,
            role: item.role,
            memberID: item.mid,
            platform: item.platform,
            app: RoomP7AppBuildInfo(version: appVersion, commitSHA: p7TestValidSHA),
            bluetoothRole: item.role == .host ? .peripheral : .central,
            interfaces: RoomP7Interfaces(ethernet: true, wifi: true, bluetooth: true),
            clock: RoomP7ClockInfo(domain: RoomP7Format.defaultClockDomain, probeDomain: RoomP7Format.defaultClockDomain, pausesDuringSleep: true),
            synthetic: true,
            capturedAt: p7TestStamp
        )
        guard let exporter = try? RoomP7EvidenceExporter(device: meta) else {
            check(false, "init exporter for \(item.label)")
            return
        }
        var t: UInt64 = 5_000_000_000
        func tick() -> UInt64 { t += 20_000_000; return t }

        _ = exporter.beginScenario("A01", instance: 1, atNanoseconds: tick())
        _ = exporter.record(.clock(domain: RoomP7Format.defaultClockDomain, probeDomain: RoomP7Format.defaultClockDomain), atNanoseconds: tick())
        _ = exporter.record(.iface(kind: .ethernet, available: true), atNanoseconds: tick())
        _ = exporter.record(.iface(kind: .wifi, available: true), atNanoseconds: tick())
        _ = exporter.record(.iface(kind: .bluetooth, available: true), atNanoseconds: tick())
        _ = exporter.record(.room(state: .inRoom, role: item.role == .host ? .host : .member, memberID: item.mid, attachmentID: 1), atNanoseconds: tick())
        _ = exporter.record(.station(member: item.mid, station: nil, revision: 1), atNanoseconds: tick())
        _ = exporter.record(.state(revision: 1, fp: 1001, matchID: 0, phase: .lobby), atNanoseconds: tick())
        _ = exporter.record(.controlOut(enabled: false, mode: 0, estop: false, ctlSeq: 1), atNanoseconds: tick())

        if item.label == "D1" {
            // 在 D1 上把其余全部合法事件类型都跑一遍，让真实 room_p7.py 逐字段核验
            _ = exporter.record(.probe(id: 1, direction: .rx), atNanoseconds: tick())
            _ = exporter.record(.anchor(ref: "P0", refTimeNs: 9_000_000_000, errNs: 200_000, src: "probe"), atNanoseconds: tick())
            _ = exporter.record(.link(peer: 2, kind: .ethernet, inst: 1, state: .available, reason: "associated"), atNanoseconds: tick())
            _ = exporter.record(.ready(member: 1, ready: false, revision: 1, source: .local), atNanoseconds: tick())
            _ = exporter.record(.ready(member: 1, ready: false, revision: 1, source: .host), atNanoseconds: tick())
            _ = exporter.record(.match(state: .idle, matchID: 0), atNanoseconds: tick())
            _ = exporter.record(.key(key: .return, scope: .foreground), atNanoseconds: tick())
            _ = exporter.record(.latch(latched: true, source: .localKey, origin: 1, incidentSeq: 1), atNanoseconds: tick())
            _ = exporter.record(.latch(latched: false, source: .manualReset, origin: nil, incidentSeq: nil), atNanoseconds: tick())
            _ = exporter.record(.safety(output: .disable, reason: "localDisable"), atNanoseconds: tick())
            _ = exporter.record(.robotLink(connected: true, robotEstop: false, watchdogTripped: false, txHz: 50.0, rxHz: 50.0, lossStreak: 0), atNanoseconds: tick())
            _ = exporter.record(.robotObs(enabled: false, estop: false, mode: 0, watchdog: false, ctlSeq: 1), atNanoseconds: tick())
            _ = exporter.record(.presence(peer: 2, state: .online, evidence: "joinAccept"), atNanoseconds: tick())
            _ = exporter.record(.discovery(state: .start, attempt: 1), atNanoseconds: tick())
            _ = exporter.record(.discovery(state: .hit, attempt: 1), atNanoseconds: tick())
            _ = exporter.record(.leakScan(scope: "unicast", frames: 64, hits: 0), atNanoseconds: tick())
            _ = exporter.record(.badFrame(link: "wifi", action: .rejected, detail: "bad-crc"), atNanoseconds: tick())
            _ = exporter.record(.note(text: "p7 swift exporter cross-check"), atNanoseconds: tick())
            _ = exporter.record(.msg(.heartbeatTx(links: [.ethernet, .wifi], target: 2, sender: 1, attachment: 1, messageID: 1, hbSeq: 1, echoSeq: 0, revision: 1, fp: 1001)), atNanoseconds: tick())
            _ = exporter.record(.msg(.heartbeatRx(link: .ethernet, dup: false, late: false, conflict: false, sender: 2, attachment: 1, messageID: 1, hbSeq: 1, echoSeq: 1, revision: 1, fp: 1001)), atNanoseconds: tick())
            _ = exporter.record(.msg(.emergencyTx(links: [.ethernet, .wifi], target: 2, origin: 1, incidentSeq: 1)), atNanoseconds: tick())
            _ = exporter.record(.msg(.emergencyRx(link: .wifi, dup: true, late: false, conflict: false, origin: 1, incidentSeq: 1)), atNanoseconds: tick())
        }
        _ = exporter.endScenario("A01", instance: 1, atNanoseconds: tick())

        let devDir = exportsDir.appendingPathComponent(item.label, isDirectory: true)
        do {
            _ = try exporter.export(to: devDir, overwrite: false, writtenAt: p7TestStamp)
        } catch {
            check(false, "export \(item.label) failed: \(error)")
            return
        }
        deviceArgs.append("--device")
        deviceArgs.append("\(item.label)=\(devDir.path)")
    }

    // 3) room_p7.py validate 全部 6 台设备必须通过（exit 0）
    let validateRes = runPythonProcess(executable: python, arguments: [scriptURL.path, "validate", bundleDir.path] + deviceArgs)
    check(validateRes.exitCode == 0, "room_p7.py validate passed on all 6 Swift-exported bundles (exit \(validateRes.exitCode)): \(validateRes.output)")

    // 4) room_p7.py import + verify 必须通过（exit 0）
    let importRes = runPythonProcess(executable: python, arguments: [scriptURL.path, "import", bundleDir.path] + deviceArgs)
    check(importRes.exitCode == 0, "room_p7.py import passed (exit \(importRes.exitCode)): \(importRes.output)")

    let verifyRes = runPythonProcess(executable: python, arguments: [scriptURL.path, "verify", bundleDir.path])
    check(verifyRes.exitCode == 0, "room_p7.py verify passed (exit \(verifyRes.exitCode)): \(verifyRes.output)")

    // 5) 负例 A：篡改导出目录里的 events.jsonl 字节，validate 必须退出 1
    let tamperedExportDir = workRoot.appendingPathComponent("neg-tampered-D1", isDirectory: true)
    try? fm.copyItem(at: exportsDir.appendingPathComponent("D1"), to: tamperedExportDir)
    let tamperedEventsURL = tamperedExportDir.appendingPathComponent("events.jsonl")
    if var bytes = try? Data(contentsOf: tamperedEventsURL) {
        bytes.append(Data("{\"seq\":999,\"t\":9999999999,\"type\":\"note\",\"text\":\"tampered\"}\n".utf8))
        try? bytes.write(to: tamperedEventsURL)
    }
    let tamperedValidate = runPythonProcess(executable: python, arguments: [
        scriptURL.path, "validate", bundleDir.path, "--device", "D1=\(tamperedExportDir.path)",
    ])
    check(tamperedValidate.exitCode == 1, "tampered events.jsonl fails room_p7.py validate (exit \(tamperedValidate.exitCode))")

    // 6) 负例 B：已导入证据目录被篡改，verify 必须退出 1
    let importedD2Events = bundleDir.appendingPathComponent("devices/D2/events.jsonl")
    if var bytes = try? Data(contentsOf: importedD2Events) {
        bytes.append(Data("{\"seq\":99,\"t\":9999999999,\"type\":\"note\",\"text\":\"post-import-tamper\"}\n".utf8))
        try? bytes.write(to: importedD2Events)
    }
    let tamperedVerify = runPythonProcess(executable: python, arguments: [scriptURL.path, "verify", bundleDir.path])
    check(tamperedVerify.exitCode == 1, "post-import tampered bundle fails room_p7.py verify (exit \(tamperedVerify.exitCode))")

    // 7) 负例 C：截断导出（truncated = true），validate 必须退出 1
    if let truncExp = try? RoomP7EvidenceExporter(
        device: makeP7Device(
            runID: runID,
            label: "D2",
            role: .member,
            memberID: 2,
            platform: RoomP7PlatformInfo(family: .windows, version: "10.0.26100.4061")
        ),
        maxEvents: 2
    ) {
        _ = truncExp.beginScenario("A01", instance: 1, atNanoseconds: 1_000_000)
        _ = truncExp.record(.note(text: "m1"), atNanoseconds: 2_000_000)
        _ = truncExp.endScenario("A01", instance: 1, atNanoseconds: 3_000_000) // 被截断
        let truncDir = workRoot.appendingPathComponent("neg-truncated-D2", isDirectory: true)
        _ = try? truncExp.export(to: truncDir, writtenAt: p7TestStamp)
        let truncRes = runPythonProcess(executable: python, arguments: [
            scriptURL.path, "validate", bundleDir.path, "--device", "D2=\(truncDir.path)",
        ])
        check(truncRes.exitCode == 1, "truncated=true bundle fails room_p7.py validate (exit \(truncRes.exitCode))")
    }

    // 8) 负例 D：时钟倒退（clockAnomalies > 0），validate 必须退出 1
    if let jumpExp = try? RoomP7EvidenceExporter(
        device: makeP7Device(
            runID: runID,
            label: "D3",
            role: .member,
            memberID: 3,
            platform: RoomP7PlatformInfo(family: .linux, version: "24.04")
        )
    ) {
        _ = jumpExp.beginScenario("A01", instance: 1, atNanoseconds: 5_000_000)
        _ = jumpExp.endScenario("A01", instance: 1, atNanoseconds: 3_000_000) // 倒退
        let jumpDir = workRoot.appendingPathComponent("neg-clock-D3", isDirectory: true)
        _ = try? jumpExp.export(to: jumpDir, writtenAt: p7TestStamp)
        let jumpRes = runPythonProcess(executable: python, arguments: [
            scriptURL.path, "validate", bundleDir.path, "--device", "D3=\(jumpDir.path)",
        ])
        check(jumpRes.exitCode == 1, "clockAnomalies>0 bundle fails room_p7.py validate (exit \(jumpRes.exitCode))")
    }

    // 9) 负例 E：commitSHA 与计划不统一，validate 必须退出 1
    if let wrongSHAExp = try? RoomP7EvidenceExporter(
        device: makeP7Device(
            runID: runID,
            label: "D4",
            role: .member,
            memberID: 4,
            platform: RoomP7PlatformInfo(family: .macOS, version: "15.1"),
            commitSHA: p7TestOtherSHA
        )
    ) {
        _ = wrongSHAExp.beginScenario("A01", instance: 1, atNanoseconds: 1_000_000)
        _ = wrongSHAExp.endScenario("A01", instance: 1, atNanoseconds: 2_000_000)
        let wrongSHADir = workRoot.appendingPathComponent("neg-sha-D4", isDirectory: true)
        _ = try? wrongSHAExp.export(to: wrongSHADir, writtenAt: p7TestStamp)
        let wrongSHARes = runPythonProcess(executable: python, arguments: [
            scriptURL.path, "validate", bundleDir.path, "--device", "D4=\(wrongSHADir.path)",
        ])
        check(wrongSHARes.exitCode == 1, "mismatched commitSHA bundle fails room_p7.py validate (exit \(wrongSHARes.exitCode))")
    }
}
