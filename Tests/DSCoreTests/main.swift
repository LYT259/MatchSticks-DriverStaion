
// MARK: 回环集成测试：真 DSClient ↔ 极简 roboRIO 应答器（UDP 1110 → 1150）

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#endif
import DSCore

if CommandLine.arguments.dropFirst().first == "--ai-audit-ownership-helper" {
    aiAuditOwnershipHelperMain()
}

if CommandLine.arguments.dropFirst().first == "--supports-lanes" {
    print("lanes:pure,isolated,fixed-port")
    exit(0)
}

// 自定义 runner 不解析 SwiftPM 的 --filter。静默忽略会让局部检查意外占用固定端口。
if CommandLine.arguments.dropFirst().contains(where: { $0 == "--filter" || $0.hasPrefix("--filter=") }) {
    let hint = "DSCoreTests 不支持 --filter。请用 MATCHSTICKS_DRIVER_STAION_TEST_ONLY=用例名子串 bash scripts/test-core.sh，经端口锁运行。\n"
    FileHandle.standardError.write(Data(hint.utf8))
    exit(64)
}

final class LoopbackResponder {
    var rxSock: Int32 = -1
    var txSock: Int32 = -1
    var sawEnabled = false
    var sawEstop = false
    var packetsSeen = 0
    var requestDateSent = false
    private var stopFlag = false

    func start() {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        _ = SocketCompat.setNonBlocking(rxSock)
        guard bindChecked(rxSock, port: NICodec.udpControlPort, what: "回环应答器 控制口") else { return }
        _ = bindChecked(txSock, port: NICodec.udpResponsePort, soft: true,
                        what: "回环应答器 应答口（soft 恒不绑 1150，避免占用 DS 监听端口）")
        Thread.detachNewThread { [weak self] in self?.loop() }
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        var seq: UInt16 = 0
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.02); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            packetsSeen += 1
            if packet.control.enabled { sawEnabled = true }
            if packet.control.estop { sawEstop = true }

            seq &+= 1
            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var status = RobotStatus()
            status.enabled = packet.control.enabled && !packet.control.estop
            status.mode = packet.control.mode
            w.u8(status.raw)
            var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = !status.enabled
            w.u8(trace.raw)
            w.u16be(0x0C40) // 12.25V
            w.u8(requestDateSent ? 0x00 : 0x01)
            requestDateSent = true
            var ram = ByteWriter(); ram.u32be(0); ram.u32be(2)
            NICodec.appendTag(0x06, ram.data, to: &w)
            var disk = ByteWriter(); disk.u32be(3)
            NICodec.appendTag(0x04, disk.data, to: &w)

            _ = SocketCompat.sendDatagram(txSock, w.data, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

func loopbackIntegrationTest() {
    let responder = LoopbackResponder()
    responder.start()
    Thread.sleep(forTimeInterval: 0.05)

    final class Sink: @unchecked Sendable {
        var responses = 0
        var connected = false
        var battery: Float = 0
        var statsLoss: Double = -1
        var lock = NSLock()
    }
    let sink = Sink()
    let boot = Date()

    let client = DSClient()
    client.eventHandler = { event in
        sink.lock.lock(); defer { sink.lock.unlock() }
        switch event {
        case .commState(.connected): sink.connected = true
        case .response(let p):
            sink.responses += 1
            sink.battery = p.batteryVoltage
        case .stats(let loss, _, _, _, _): sink.statsLoss = loss
        default: break
        }
    }
    client.updateConfig { cfg in
        cfg.manualIP = "127.0.0.1"
    }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        // 0.5s 后使能（测试时间基点：client 启动后由 responder 状态间接驱动）
        if Date().timeIntervalSince(boot) > 0.5 { snap.control.enabled = true }
        return snap
    }
    client.start()
    Thread.sleep(forTimeInterval: 2.6)
    client.stop()
    responder.stop()

    sink.lock.lock(); defer { sink.lock.unlock() }
    check(sink.connected, "commState reached connected")
    check(sink.responses >= 30, "got ≥30 responses @50Hz over ~1.5s (got \(sink.responses))")
    check(abs(sink.battery - 12.25) < 0.01, "battery decoded end-to-end (\(sink.battery))")
    check(responder.packetsSeen >= 30, "responder got ≥30 control packets (got \(responder.packetsSeen))")
    check(responder.sawEnabled, "responder observed enable command")
    check(sink.statsLoss >= 0 && sink.statsLoss < 5, "packet loss low (\(sink.statsLoss)%)")
}

// MARK: - NI 协议回归测试（金样本 + 往返 + 容错）
// CLT 工具链无 XCTest / TestingMacros，自带 runner：swift run DSCoreTests

nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ label: String, file: StaticString = #file, line: UInt = #line) {
    checks += 1
    if !cond { failures.append("\(file):\(line) — \(label)") }
}

/// 定位当前待测源码树根目录（仅供源码静态守卫与本地化表检查使用；严禁用于 IndRunIdentity / #585 提交身份判定）。
/// Linux 增量缓存构建下二进制在共享缓存目录编译（#filePath 指向共享缓存），由 scripts/test-core.sh 显式传入
/// MATCHSTICKS_DS_SOURCE_ROOT 绑定本次独立归档目录，避免并发会话改写缓存目录造成串读（#658）。
func dsTestsRepoRoot(
    sourceFilePath: String = #filePath,
    env: [String: String] = ProcessInfo.processInfo.environment
) -> URL {
    if let override = env["MATCHSTICKS_DS_SOURCE_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !override.isEmpty {
        return URL(fileURLWithPath: override, isDirectory: true)
    }
    return URL(fileURLWithPath: sourceFilePath)
        .deletingLastPathComponent()   // Tests/DSCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 包根
}

// 本地定位用：MATCHSTICKS_DRIVER_STAION_TEST_ONLY=<子串> 只跑名字包含该子串的测试；
// 不设或只含空白字符 = 全量（空串绝不等于「一个都不跑」）。非空过滤 0 套件匹配在末尾判失败。
let testOnlyFilter: String? = {
    guard let raw = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_ONLY"] else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}()

enum TestLane: String {
    case pure = "pure"
    case isolated = "isolated"
    case fixedPort = "fixed-port"
}

// 车道与分片（ADR-0035）：默认固定端口车道（fail-closed，新增套件未显式标记一律按 fixed-port 串行持锁执行）。
// 三车道分离：pure（纯内存 CPU 计算，零真实 socket/线程）→ isolated（127.0.0.1:0 临时端口/UUID 隔离回环，
// 不与 pure 的高 CPU 负载重叠，避免小核机器线程调度饥饿）→ fixed-port（固定端口/DSClient/CoreBridge/高敏竞态，持锁串行）。
// 仅当未设置 TEST_ONLY 时生效；非法值 fail-closed 退出 64。
let testLaneFilter: TestLane? = {
    guard let raw = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_LANE"] else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "all" { return nil }
    if let lane = TestLane(rawValue: trimmed) { return lane }
    let hint = "DSCoreTests: 非法 MATCHSTICKS_DRIVER_STAION_TEST_LANE=\(trimmed)（允许：all / pure / isolated / fixed-port）\n"
    FileHandle.standardError.write(Data(hint.utf8))
    exit(64)
}()

let testShardConfig: (index: Int, total: Int)? = {
    guard let raw = ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_SHARD"] else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let idx = Int(parts[0]), let total = Int(parts[1]),
          total >= 1, idx >= 1, idx <= total else {
        let hint = "DSCoreTests: 非法 MATCHSTICKS_DRIVER_STAION_TEST_SHARD=\(trimmed)（格式为 <i>/<N>，1 <= i <= N）\n"
        FileHandle.standardError.write(Data(hint.utf8))
        exit(64)
    }
    return (idx, total)
}()

let testTimingEnabled: Bool = {
    ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_TEST_TIMING"] == "1"
}()

// 按实测耗时分别对 pure 车道与 isolated 车道做 LPT 均衡分配（ADR-0035）：
// 槽位 0..3 同时满足 4 路分片（0/1/2/3）与 2 路分片（偶 0+2 vs 奇 1+3）均衡；
// 每个套件仍确定性映射到唯一槽位（bucket % total + 1），数学上保证全部分片互不重叠且并集等于全量。
private let heavyPureSuiteSlots: [String: Int] = [
    // pure 车道：ind* 纯计算离线复核
    "indP4ProdMatrixNegativeControls": 0,            // ~47s
    "indP0ModelFullMatrixOfflineVerified": 1,        // ~33s
    "indBehavioralFaultDetection": 2,                // ~22s
    "indEvidenceVerifierNegativeControls": 3,        // ~19s
    "indP4ProdAsyncMatrix": 3,                       // ~17s
    "indP4ProdSyncMatrix": 2,                        // ~12s
    "indEvidenceRunIdentitySHA": 1,                  // ~6s
    "indP2ProdFaultMatrix": 2,                       // ~7s
    "indP1EvidenceAndOracleNegativeControls": 3,     // ~3s
    "indP2ProdPathDifferential": 3,                  // ~3s
    "indP1CodecDifferentialAndFaultBytes": 2,        // ~3s
    "indP2ProdHostileAndNegative": 1,                // ~1.6s
    "indCatalogDeterminismAndClock": 3,              // ~1s
    "indP1HeartbeatFaultAndOfflineReplay": 1,        // ~0.4s
    "indP1DiscoveryMetaAndNegotiateDifferential": 3, // ~0.2s

    // isolated 车道：127.0.0.1:0 临时端口与 UUID 隔离目录/管道（4 路 ~59s/片，2 路 ~119s/片）
    "aiPhase2HeadlessRunStepPID": 0,                 // ~24s
    "nt4StartStopStageStress": 0,                    // ~15s
    "aiIssue206PracticeSafety": 0,                   // ~7.5s
    "matchRoomTransportStopReportsLingeringThread": 0, // ~5s
    "matchRoomTransportInboundFlood": 0,             // ~4.5s
    "aiIPCHostPolicyCut": 0,                         // ~2.4s
    "aiPhase2HeadlessSimulator": 1,                  // ~17s
    "nt4DescriptorOwnership": 1,                     // ~11s
    "aiPhase2ProcessDaemon": 1,                      // ~8s
    "aiIssue287RunStepTailStall": 1,                 // ~7.2s
    "matchRoomTransportEndToEnd": 1,                 // ~7.1s
    "aiCLIWithHost": 1,                              // ~4.9s
    "matchRoomTransportDrainDeadlineFollowsClock": 1, // ~3.7s
    "aiIPCHostNT4AndLogs": 1,                        // ~2.1s
    "aiPhase2HeadlessRunStepVision": 2,              // ~11.8s
    "aiPhase2HeadlessRunStepLifecycle": 2,           // ~9.5s
    "nt4WriterLeakDetection": 2,                     // ~7.7s
    "aiCLIDirectNT4": 2,                             // ~7.2s
    "nt4LargeFrameAccepted": 2,                      // ~6.4s
    "matchRoomTransportHostileHost": 2,              // ~5.4s
    "aiPhase2HeadlessCLI": 2,                        // ~4.7s
    "aiIPCHostAbuse": 2,                             // ~3.6s
    "matchRoomTransportHostileStream": 2,            // ~3s
    "matchRoomDiscoveryLoopback": 3,                 // ~9.1s
    "aiPhase2HeadlessAbort": 3,                      // ~8.6s
    "aiPhase2ProcessKill": 3,                        // ~6s
    "aiPhase2ProcessRunStepSignal": 3,               // ~6s
    "aiPhase2ProcessTwoSessionStop": 3,              // ~6s
    "nt4WriterStress": 3,                            // ~6.2s
    "aiIssue402StopOwnership": 3,                    // ~5.9s
    "aiPhase2HeadlessDaemon": 3,                     // ~5.4s
    "aiPhase2HeadlessControl": 3,                    // ~5.1s
    "nt4SlowClientNeverBlocksCaller": 3,             // ~2.7s
    "nt4SendTimeoutDrop": 3,                         // ~2.6s
    "matchRoomTransportLinkLost": 3,                 // ~2.6s
]

nonisolated(unsafe) var currentTestLane: TestLane = .fixedPort
nonisolated(unsafe) var normalLaneSuiteCounter = 0
nonisolated(unsafe) var matchedTestSuites = 0
nonisolated(unsafe) var suiteTimings: [(name: String, ms: Int)] = []

func inPureLane(_ body: () -> Void) {
    let prev = currentTestLane
    currentTestLane = .pure
    defer { currentTestLane = prev }
    body()
}

func inIsolatedLane(_ body: () -> Void) {
    let prev = currentTestLane
    currentTestLane = .isolated
    defer { currentTestLane = prev }
    body()
}

func runTest(_ name: String, _ body: () -> Void) {
    if let testOnlyFilter {
        if !name.localizedCaseInsensitiveContains(testOnlyFilter) { return }
    } else {
        if let testLaneFilter, currentTestLane != testLaneFilter { return }
        if let shard = testShardConfig {
            let bucket: Int
            if let heavy = heavyPureSuiteSlots[name] {
                bucket = heavy
            } else {
                bucket = normalLaneSuiteCounter
                normalLaneSuiteCounter += 1
            }
            if (bucket % shard.total) + 1 != shard.index { return }
        }
    }
    matchedTestSuites += 1
    let before = failures.count
    let startNs = testTimingEnabled ? DispatchTime.now().uptimeNanoseconds : 0
    body()
    if testTimingEnabled {
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000)
        suiteTimings.append((name: name, ms: elapsedMs))
    }
    print(failures.count == before ? "  PASS  \(name)" : "  FAIL  \(name)")
}

// MARK: 控制包（DS → robot）

func controlPacketGoldenMin() {
    var control = ControlWord()
    control.enabled = true
    control.mode = .teleoperated
    let d = NICodec.controlPacket(seq: 1, control: control, request: RequestWord(),
                                  alliance: .red1, joysticks: [])
    check(Array(d) == [0x00, 0x01, 0x01, 0x04, 0x00, 0x00], "golden min control packet, got \(Array(d).map { String(format: "0x%02X", $0) })")
}

func controlPacketGoldenJoystick() {
    var control = ControlWord()
    control.enabled = true
    var js = JoystickData(axes: [1.0, -0.5], buttonCount: 12, buttons: 0, povs: [90, -1])
    js.buttons = (1 << 0) | (1 << 11)
    let d = NICodec.controlPacket(seq: 1, control: control, request: RequestWord(),
                                  alliance: .red1, joysticks: [js])
    check(Array(d) == [
        0x00, 0x01, 0x01, 0x04, 0x00, 0x00,
        0x0C, 0x0C,
        0x02, 0x7F, 0xC0,
        0x0C, 0x01, 0x08,
        0x02, 0x00, 0x5A, 0xFF, 0xFF,
    ], "golden joystick control packet, got \(Array(d).map { String(format: "0x%02X", $0) })")
}

func controlPacketDateAndTimezoneTags() {
    let d = NICodec.controlPacket(seq: 0, control: ControlWord(), request: RequestWord(),
                                  alliance: .blue3, joysticks: [],
                                  date: Date(timeIntervalSince1970: 0), timeZone: "UTC")
    var r = ByteReader(d)
    check(r.u16be() == 0, "seq")
    check(r.u8() == NICodec.commVersion, "comm version")
    _ = r.u8(); _ = r.u8()
    check(r.u8() == 5, "blue3 alliance")
    check(r.u8() == 11, "date tag size")
    check(r.u8() == 0x0F, "date tag id")
    check(r.u32be() == 0, "micros")
    check(r.u8() == 0 && r.u8() == 0 && r.u8() == 0, "sec/min/hour UTC")
    check(r.u8() == 1, "day")
    check(r.u8() == 0, "month-1")
    check(r.u8() == 70, "year-1900")
    check(r.u8() == 4, "tz tag size")
    check(r.u8() == 0x10, "tz tag id")
    check(r.bytes(3).map { String(decoding: $0, as: UTF8.self) } == "UTC", "tz string")
    check(r.isExhausted, "no trailing bytes")
}

func controlDecodeRoundTrip() {
    var control = ControlWord()
    control.estop = true
    control.fmsAttached = true
    control.enabled = true
    control.mode = .autonomous
    var js = JoystickData(axes: [0.5, -1.0, 0.0], buttonCount: 10, buttons: 0b111, povs: [180])
    js.buttonCount = 10
    let packet = NICodec.controlPacket(seq: 4242, control: control, request: RequestWord(),
                                       alliance: .blue2, joysticks: [js], matchTime: 31.5)
    let decoded = NICodec.decodeControl(packet)
    check(decoded != nil, "decodes")
    check(decoded?.seq == 4242, "seq round trip")
    check(decoded?.control == control, "control word round trip")
    check(decoded?.alliance == .blue2, "alliance round trip")
    check(decoded?.joysticks.count == 1, "joystick count")
    check(decoded?.joysticks.first?.buttons == 0b111, "buttons round trip")
    check(decoded?.joysticks.first?.povs == [180], "povs round trip")
    check((decoded?.matchTime.map { abs($0 - 31.5) < 0.01 }) == true, "match time round trip")
}

// MARK: 应答包（robot → DS）

func responseGoldenHeader() {
    let d = Data([0x00, 0xFF, 0x01, 0x06, 0x22, 0x0C, 0x40, 0x01])
    let p = NICodec.decodeResponse(d)
    check(p != nil, "header decodes")
    check(p?.seq == 255, "seq")
    check(p?.status.enabled == true, "status.enabled")
    check(p?.status.mode == .autonomous, "status.mode")
    check(p?.trace.hasRobotCode == true, "trace.hasRobotCode")
    check(p?.trace.teleopMode == true, "trace.teleopMode")
    check(abs((p?.batteryVoltage ?? 0) - 12.25) < 0.001, "battery 12.25, got \(p?.batteryVoltage ?? -1)")
    check(p?.requestDate == true, "requestDate")
}

func responseDecodeTags() {
    var w = ByteWriter()
    w.u16be(7); w.u8(0x01)
    var status = RobotStatus(); status.estop = true; status.brownout = true; status.enabled = true
    w.u8(status.raw)
    var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = true
    w.u8(trace.raw)
    w.u16be(0x0C80)
    w.u8(0x00) // requestDate
    var ram = ByteWriter(); ram.u32be(0); ram.u32be(200)
    NICodec.appendTag(0x06, ram.data, to: &w)
    var disk = ByteWriter(); disk.u32be(300)
    NICodec.appendTag(0x04, disk.data, to: &w)
    var can = ByteWriter(); can.f32be(0.25); can.u32be(1); can.u32be(2); can.u8(3); can.u8(4)
    NICodec.appendTag(0x0E, can.data, to: &w)
    var joy = ByteWriter(); joy.u32be(0b101); joy.u16be(11); joy.u16be(22)
    NICodec.appendTag(0x01, joy.data, to: &w)

    let p = NICodec.decodeResponse(w.data)
    check(p != nil, "tags decode")
    check(p?.status.estop == true, "estop bit")
    check(p?.status.brownout == true, "brownout bit")
    check(p?.trace.isRoboRIO == true, "isRoboRIO bit")
    check(p?.ramBlock == 0 && p?.ramFreeBytes == 200, "ram block / free")
    check(p?.ramUsedBytes == 0 && p?.ramTotalBytes == 200, "ram legacy aliases")
    check(p?.diskFreeBytes == 300, "disk free")
    check(p?.diskFreeBytesValid == true, "合法 4 字节 Disk 布局保留有效值")
    check(abs((p?.can.utilizationPercent ?? 0) - 0.25) < 0.001, "can util")
    check(p?.can.busOffCount == 1, "can busOff")
    check(p?.can.txFullCount == 2, "can txFull")
    check(p?.can.rxErrorCount == 3, "can rxErr")
    check(p?.can.txErrorCount == 4, "can txErr")
    check(p?.joystickOutputs.count == 1, "joy output count")
    check(p?.joystickOutputs.first?.leftRumble == 11, "left rumble")
    check(p?.joystickOutputs.first?.rightRumble == 22, "right rumble")
}

func rio1UnknownDiskLayoutIsNotInvented() {
    var w = ByteWriter()
    w.u16be(41); w.u8(0x01); w.u8(0x00); w.u8(0x31); w.u16be(0x0C8D); w.u8(0x01)
    NICodec.appendTag(0x04, Data([0x00, 0x00, 0x00, 0x06, 0xC4, 0x2C, 0x70, 0x00]), to: &w)
    let p = NICodec.decodeResponse(w.data)
    check(p != nil, "roboRIO 1.0 实物 8 字节 Disk 标签不使整个应答失效")
    check(p?.presentTags.contains(0x04) == true, "未知 Disk 布局仍保留实物标签事实")
    check(p?.diskFreeBytes == 0, "未知 Disk 布局不把前四字节 6 伪造成可用空间")
    check(p?.diskFreeBytesValid == false, "未知 Disk 布局明确无有效值")
}

func rio1CPUCountAndCoreGolden() {
    let golden = Data([
        0x00, 0x29, 0x01, 0x00, 0x31, 0x0C, 0x8D, 0x01,
        0x22, 0x05,
        0x02,
        0x41, 0x86, 0x43, 0x8F, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x98, 0xCE, 0x75,
        0x41, 0x81, 0x3B, 0xBE, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x40, 0x65, 0xA0, 0x9E,
    ])
    let p = NICodec.decodeResponse(golden)
    let expected: [[Float]] = [
        [Float(bitPattern: 0x4186438F), 0, 0, Float(bitPattern: 0x4098CE75)],
        [Float(bitPattern: 0x41813BBE), 0, 0, Float(bitPattern: 0x4065A09E)],
    ]
    check(p != nil, "roboRIO 1.0 实物 CPU 包解码")
    check(p?.seq == 41, "roboRIO 1.0 CPU 包 seq 保持")
    check(p?.cpu.cores == expected, "0x05 = u8 核数 + 每核四个 big-endian float；实物两核逐位一致（got \(p?.cpu.cores ?? [])）")
    check(abs((p?.batteryVoltage ?? 0) - 12.55078125) < 0.000001, "实物 CPU 标签不影响电池字段")
}

func responseRejectsWrongVersionAndShortData() {
    check(NICodec.decodeResponse(Data([0x00])) == nil, "short packet rejected")
    let bad = Data([0x00, 0x01, 0x02, 0x00, 0x00, 0x0C, 0x40, 0x00])
    check(NICodec.decodeResponse(bad) == nil, "wrong comm version rejected")
}

func malformedTagBounds() {
    var w = ByteWriter()
    w.u16be(1); w.u8(0x01); w.u8(0); w.u8(0); w.u16be(0x0C40); w.u8(0)
    w.u8(0xFF); w.u8(0x06)
    check(NICodec.decodeResponse(w.data) == nil, "oversized tag rejected")
}

// MARK: TCP 1740

func tcpFrameSplitAcrossChunks() {
    let data = Data([0x00, 0x02, 0x0C, 0xAB,
                     0x00, 0x00,
                     0x00, 0x05, 0x0E])
    let (frames, remainder) = NICodec.extractTCPFrames(from: data)
    check(frames.count == 2, "two complete frames, got \(frames.count)")
    check(frames[0].id == 0x0C && Array(frames[0].payload) == [0xAB], "frame1 content")
    check(frames[1].id == 0, "keepalive frame")
    check(Array(remainder) == [0x00, 0x05, 0x0E], "incomplete frame held back")
}

func tcpVersionTagParse() {
    var payload = ByteWriter()
    payload.u8(2); payload.u16be(0); payload.u8(0)
    payload.string8("CAN Talon FX"); payload.string8("26.1.0")
    payload.bytes([0, 0, 0, 0, 0, 0])
    let frame = NICodec.tcpFrame(id: 0x0A, payload: payload.data)
    let (frames, _) = NICodec.extractTCPFrames(from: frame)
    check(frames.count == 1, "one frame")
    guard case .versions(let entries)? = NICodec.decodeTCPEvent(id: 0x0A, payload: frames[0].payload) else {
        check(false, "expected versions event")
        return
    }
    check(entries.count == 1, "one entry")
    check(entries[0].deviceType == 2, "device type")
    check(entries[0].name == "CAN Talon FX", "name")
    check(entries[0].version == "26.1.0", "version")
}

func tcpErrorAndStdoutParse() {
    var errPayload = ByteWriter()
    errPayload.f32be(1.5); errPayload.u16be(9); errPayload.u16be(1)
    errPayload.u32be(0xFFFFFBEC) // -1044
    errPayload.u8(0x03) // flags
    errPayload.string16("details"); errPayload.string16("loc"); errPayload.string16("stack")
    guard case .error(let e)? = NICodec.decodeTCPEvent(id: 0x0B, payload: errPayload.data) else {
        check(false, "expected error event")
        return
    }
    check(e.seq == 9, "error seq")
    check(e.errorCode == -1044, "error code, got \(e.errorCode)")
    check(e.details == "details", "details")
    check(e.callStack == "stack", "call stack")

    var outPayload = ByteWriter()
    outPayload.f32be(2.0); outPayload.u16be(1)
    outPayload.bytes(Array("hello robot\n".utf8))
    guard case .stdout(let m)? = NICodec.decodeTCPEvent(id: 0x0C, payload: outPayload.data) else {
        check(false, "expected stdout event")
        return
    }
    check(m.message == "hello robot\n", "stdout message")

    var f4 = ByteWriter(); f4.u16be(3); f4.u16be(4)
    guard case .disableFaults(let comms, let twelve)? = NICodec.decodeTCPEvent(id: 0x04, payload: f4.data) else {
        check(false, "expected faults")
        return
    }
    check(comms == 3 && twelve == 4, "fault counts")
}

// MARK: 语义辅助

func allianceStationSemantics() {
    check(AllianceStation.red1.isRed == true && AllianceStation.red1.number == 1, "red1")
    check(AllianceStation.blue3.isRed == false && AllianceStation.blue3.number == 3, "blue3")
    check(AllianceStation(rawValue: 2) == .red3, "raw 2 = red3")
}

func axisEncodingSaturation() {
    check(JoystickData.encodeAxis(1.5) == 127, "saturate high")
    check(JoystickData.encodeAxis(-1.5) == -127, "saturate low")
    check(JoystickData.encodeAxis(0) == 0, "zero")
    check(JoystickData.encodeAxis(-0.5) == -64, "half negative")
}

// MARK: runner

if aiIssue207MsgPackChildRequested() { exit(0) }
if packetRecorderWriteFailureChildRequested() { exit(0) }
if dsLogWriterWriteFailureChildRequested() { exit(0) }
#if DEBUG
if aiIssue208MetricsChildRequested() { exit(0) }
#endif

#if !os(Windows)
setvbuf(stdout, nil, _IOLBF, 0) // 行缓冲：崩溃前也能看到进度（Windows UCRT 无等价行缓冲语义）
#endif
print("DSCore 协议回归测试")
inPureLane {
    runTest("controlPacketGoldenMin", controlPacketGoldenMin)
    runTest("controlPacketGoldenJoystick", controlPacketGoldenJoystick)
    runTest("controlPacketDateAndTimezoneTags", controlPacketDateAndTimezoneTags)
    runTest("controlDecodeRoundTrip", controlDecodeRoundTrip)
    runTest("responseGoldenHeader", responseGoldenHeader)
    runTest("responseDecodeTags", responseDecodeTags)
    runTest("rio1UnknownDiskLayoutIsNotInvented", rio1UnknownDiskLayoutIsNotInvented)
    runTest("rio1CPUCountAndCoreGolden", rio1CPUCountAndCoreGolden)
    runTest("responseRejectsWrongVersionAndShortData", responseRejectsWrongVersionAndShortData)
    runTest("malformedTagBounds", malformedTagBounds)
    runTest("tcpFrameSplitAcrossChunks", tcpFrameSplitAcrossChunks)
    runTest("tcpVersionTagParse", tcpVersionTagParse)
    runTest("tcpErrorAndStdoutParse", tcpErrorAndStdoutParse)
    runTest("allianceStationSemantics", allianceStationSemantics)
    runTest("axisEncodingSaturation", axisEncodingSaturation)
    runTest("xinputAxisOrderDirewolfLayout", xinputAxisOrderDirewolfLayout)
    runTest("xinputAxisOrderNonXboxPassthrough", xinputAxisOrderNonXboxPassthrough)
    runTest("xinputAxisOrderRejectsNonSignatures", xinputAxisOrderRejectsNonSignatures)
    runTest("xinputAxisOrderApplyBoundsSafety", xinputAxisOrderApplyBoundsSafety)
    // #709 纯计算回归：WPILog 截断头 / 3-bit tsLen、NI 控制包直编码一致性
    runTest("wpiLogHeaderAndTimestampMask", wpiLogHeaderAndTimestampMaskTests)
    runTest("niControlPacketDirectEncode", niControlPacketDirectEncodeTests)
}
inIsolatedLane {
    // #709 隔离回归：WebUI Content-Length 截断与 stop 无双重 close、NT4 4 元组转发、DSLogWriter 异常写入、PacketRecorder 异步零截断
    runTest("webuiLifecycleAndBodyClip", webuiLifecycleAndBodyClipTests)
    runTest("nt4ForwardFourElement", nt4ForwardFourElementTests)
    runTest("nt4OnValueConcurrentMutation", nt4OnValueConcurrentMutationTests)
    runTest("dsLogWriterWriteFailure", dsLogWriterWriteFailureTests)
    runTest("packetRecorderAsyncAndZeroTruncation", packetRecorderAsyncAndZeroTruncationTests)
    runTest("installScriptHygiene", installScriptHygieneTests)
}
// #709 固定/隔离端口 DSClient mDNS 队列防饿死与陈旧结果守卫
runTest("dsClientMDNSNonStarvationAndStaleGuard", dsClientMDNSNonStarvationAndStaleGuardTests)
runTest("directInterfaceSelection", directInterfaceSelectionTests)
runTest("directInterfaceLoopbackBinding", directInterfaceLoopbackBindingTests)
runTest("directInterfaceBindFailureSafety", directInterfaceBindFailureSafetyTests)
runTest("directInterfaceBindFailureRetry", directInterfaceBindFailureRetryTests)
runTest("directInterfaceSilenceDisableLatch", directInterfaceSilenceDisableLatchTests)
runTest("mrcWatchdogEffectiveControl", mrcWatchdogEffectiveControlTests)
runTest("sendDisableNowSynchronous", sendDisableNowSynchronousTests)
runTest("sendDisableNowLatch", sendDisableNowLatchTests)
// #400：逐包发送时序只读探针、TCP 描述符 Equatable 去重、Darwin AF_LINK 索引、ByteWriter/WPILog 时间戳
runTest("dsClientPacketTimingObserver", dsClientPacketTimingObserverTests)
runTest("dsClientTCPDescriptorDedup", dsClientTCPDescriptorDedupTests)
runTest("directInterfaceLinkIndexConsistency", directInterfaceLinkIndexConsistencyTests)
runTest("byteWriterAndWPILogTimestamp", byteWriterAndWPILogTimestampTests)
// 传输层 fail-closed 兜底 / 报文防崩 / 本地服务边界（2026-12-06 安全审计 P1/P2 清零）
runTest("transportFailClosedMatrix", transportFailClosedMatrixTests)
runTest("transportFailClosedScenarios", transportFailClosedScenarioTests)
runTest("mrcButtonBytesClampTo64", mrcButtonBytesClampTo64Tests)
runTest("udpJoystickTagFitsOneByteLength", udpJoystickTagFitsOneByteLengthTests)
runTest("joystickTagBudget", joystickTagBudgetTests)
runTest("appendTagNeverOverflows", appendTagNeverOverflowsTests)
runTest("tcpFrameNeverOverflows", tcpFrameNeverOverflowsTests)
runTest("brokenPipeDoesNotKillProcess", brokenPipeDoesNotKillProcessTests)
runTest("webuiBoundarySocket", webuiBoundarySocketTests)
runTest("webuiAdmission", webuiAdmissionTests)
inIsolatedLane {
    runTest("nt4LargeFrameAccepted", nt4LargeFrameAcceptedTests)
}
runTest("loopbackIntegration", loopbackIntegrationTest)
runTest("dateTagLifecycle", dateTagLifecycleTests)
// #544：UDP 接收路径诊断计数、同端口具体地址占用（macOS 可稳定复现 DS 侧特征）、目标往返切换、对端不应答
runTest("udpSilenceDiagnosticsMode", udpSilenceDiagnosticsModeTests)
runTest("udpReceiveDiagnosticsFilterStages", udpReceiveDiagnosticsFilterStagesTests)
runTest("udpSpecificAddressHijack", udpSpecificAddressHijackTests)
runTest("udpTargetRoundTrip", udpTargetRoundTripTests)
runTest("udpResponderSilent", udpResponderSilentTests)
runTest("niTelemetryRotation", niTelemetryRotationTests)
runTest("niTelemetryResponderLifecycle", niTelemetryResponderLifecycleTests)
runTest("refreshConnectionDecision", refreshConnectionDecisionTests)
runTest("refreshConnectionRebindsImmediately", refreshConnectionRebindsImmediately)
runTest("refreshConnectionSafety", refreshConnectionSafetyScenario)
runTest("refreshConnectionRescue", refreshConnectionRescueScenario)
runAllPhase2Tests()
runTest("timeoutSequencerTests", timeoutSequencerTests)
runTest("practiceCountdown", practiceCountdownTests)
runAllPhase4Tests()
runAllOM5PReadinessTests()
// Radio 探测离线判定（#545）：虚拟时间驱动状态机 + 重放 2026-12-25 台架时间序列 + 隔离回环
runAllRadioProbeStabilityTests()
// Tauri 壳安全对等（ADR-0021）：CoreBridge 后端门禁 / 运行态锁 / 停机键 / 生命周期失能 / 看门狗与机器人急停回环
runAllCoreBridgeSafetyTests()
// 联机练习房间接入控制宿主（ADR-0024）：Ready 与同步开赛的本地安全门、房间时间线、最坏工况同步失能
runAllMatchRoomBridgeTests()
// 三平台移植（Darwin / Linux / Windows 同一套断言：握手 SHA-1、IPv4 纯解析、.strings 解析、设置类型、套接字薄层往返）
runTest("websocketAcceptKeyVectors", websocketAcceptKeyVectorTests)
runTest("socketCompatIPv4", socketCompatIPv4Tests)
runTest("socketCompatAddress", socketCompatAddressTests)
runTest("socketCompatResolveHost", socketCompatResolveHostTests)
runTest("openStepStringsTable", openStepStringsTableTests)
runTest("settingsStoreTypeKind", settingsStoreTypeKindTests)
runTest("socketCompatLoopbackRoundTrip", socketCompatLoopbackRoundTripTests)
runTest("socketCompatExclusiveBind", socketCompatExclusiveBindTests)
runTest("socketCompatUDPPortUnreachable", socketCompatUDPPortUnreachableTests)
runTest("socketCompatTransportOptions", socketCompatTransportOptionTests)
runTest("socketCompatSendTimeoutCarry", socketCompatSendTimeoutCarryTests)
runTest("socketCompatBoundary", socketCompatBoundaryTests)
// 联机练习房间协议与房主权威核心（ADR-0017；纯内存回环，不绑 socket、不启动 App、不接触机器人）
inPureLane {
    runTest("matchRoomCodecRoundTrip", matchRoomCodecRoundTripTests)
    runTest("matchRoomCodecMalformedInput", matchRoomCodecMalformedInputTests)
    runTest("matchRoomSnapshotValidation", matchRoomSnapshotValidationTests)
    runTest("matchRoomEventSemantics", matchRoomEventSemanticsTests)
    runTest("matchRoomRequestID", matchRoomRequestIDTests)
    runTest("matchRoomNumericLimits", matchRoomNumericLimitsTests)
    runTest("matchRoomRandomSourceConcurrency", matchRoomRandomSourceConcurrencyTests)
    runTest("matchRoomCodeReproducibility", matchRoomCodeTests)
    runTest("matchRoomSafetyBoundary", matchRoomSafetyBoundaryTests)
    runTest("matchRoomLoopbackLobby", matchRoomLoopbackLobbyTests)
    runTest("matchRoomLoopbackAuthorization", matchRoomLoopbackAuthorizationTests)
    runTest("matchRoomLoopbackStartSnapshot", matchRoomLoopbackStartSnapshotTests)
    runTest("matchRoomLoopbackTimeline", matchRoomLoopbackTimelineTests)
    runTest("matchRoomLoopbackReconnect", matchRoomLoopbackReconnectTests)
    runTest("matchRoomLoopbackOneWayLink", matchRoomLoopbackOneWayLinkTests)
    runTest("matchRoomLoopbackStaleFrames", matchRoomLoopbackStaleFrameTests)
    runTest("matchRoomLoopbackLeakedReplies", matchRoomLoopbackLeakedReplyTests)
    runTest("matchRoomLoopbackHostLost", matchRoomLoopbackHostLostTests)
    runTest("matchRoomLoopbackJoinFailures", matchRoomLoopbackJoinFailureTests)
    runTest("matchRoomLoopbackReservation", matchRoomLoopbackReservationTests)
    runTest("matchRoomLoopbackMissedStart", matchRoomLoopbackMissedStartTests)
    runTest("matchRoomLoopbackLostStartFrame", matchRoomLoopbackLostStartFrameTests)
    runTest("matchRoomLoopbackLostEndFrame", matchRoomLoopbackLostEndFrameTests)
    runTest("matchRoomLoopbackFinishedSnapshot", matchRoomLoopbackFinishedSnapshotTests)
    runTest("matchRoomLoopbackRevision", matchRoomLoopbackRevisionTests)
    runTest("matchRoomLoopbackSkippedMatch", matchRoomLoopbackSkippedMatchTests)
    runTest("matchRoomLoopbackHostToken", matchRoomLoopbackHostTokenTests)
    runTest("matchRoomLoopbackForeignRoomCode", matchRoomLoopbackForeignRoomCodeTests)
    runTest("matchRoomLoopbackClockFilter", matchRoomLoopbackClockFilterTests)
    // 第 1 步评审留下的三处纯核心修正，加上传输层重连要用的 linkRestored（纯内存回环）
    runTest("matchRoomLoopbackRejoinRoomIdentity", matchRoomLoopbackRejoinRoomIdentityTests)
    runTest("matchRoomLoopbackNewerMatchSnapshot", matchRoomLoopbackNewerMatchSnapshotTests)
    runTest("matchRoomLoopbackForgedLead", matchRoomLoopbackForgedLeadTests)
    runTest("matchRoomLoopbackOverflowingLead", matchRoomLoopbackOverflowingLeadTests)
    runTest("matchRoomLoopbackLinkRestored", matchRoomLoopbackLinkRestoredTests)
    runTest("matchRoomLoopbackRoomLostDeadline", matchRoomLoopbackRoomLostDeadlineTests)
}
// 联机练习房间传输层与局域网发现（ADR-0020；真实 socket、真实线程，全部绑 127.0.0.1 + 临时端口 0，零固定端口与全局状态）
inIsolatedLane {
    runTest("matchRoomFrameStream", matchRoomFrameStreamTests)
    runTest("matchRoomTransportBinding", matchRoomTransportBindingTests)
    runTest("matchRoomTransportUnicastIsolation", matchRoomTransportUnicastIsolationTests)
    runTest("matchRoomTransportSourceMapping", matchRoomTransportSourceMappingTests)
    runTest("matchRoomTransportLinkLost", matchRoomTransportLinkLostTests)
    runTest("matchRoomTransportHostileStream", matchRoomTransportHostileStreamTests)
    runTest("matchRoomTransportHostileHost", matchRoomTransportHostileHostTests)
    runTest("matchRoomTransportStartStop", matchRoomTransportStartStopTests)
    runTest("matchRoomTransportEndToEnd", matchRoomTransportEndToEndTests)
    // 局域网发现：报文与网卡筛选是纯函数，应答端与查询端在 127.0.0.1 的临时端口上经真实 UDP 往返
    runTest("matchRoomDiscoveryPacket", matchRoomDiscoveryPacketTests)
    runTest("matchRoomDiscoveryEncodingSafety", matchRoomDiscoveryEncodingSafetyTests)
    runTest("matchRoomDiscoveryUnencodableRoom", matchRoomDiscoveryUnencodableRoomTests)
    runTest("matchRoomDiscoveryOversizedName", matchRoomDiscoveryOversizedNameTests)
    runTest("matchRoomDiscoveryBroadcastPin", matchRoomDiscoveryBroadcastPinTests)
    runTest("matchRoomDiscoveryInterfaces", matchRoomDiscoveryInterfacesTests)
    runTest("matchRoomDiscoveryLoopback", matchRoomDiscoveryLoopbackTests)
}
// 联机练习房间蓝牙 Stage P0 内存协议仿真（ADR-0030；纯软件可控时钟，零平台依赖、不占端口）
inPureLane {
    runTest("matchRoomBluetoothSARRoundTrip", matchRoomBluetoothSARRoundTripTests)
    runTest("matchRoomBluetoothSARMalformedFailClosed", matchRoomBluetoothSARMalformedFailClosedTests)
    runTest("matchRoomBluetoothDiscoveryUUIDAndMeta", matchRoomBluetoothDiscoveryUUIDAndMetaTests)
    runTest("matchRoomBluetoothSimSixNodeFullCycle", matchRoomBluetoothSimSixNodeFullCycleTests)
    runTest("matchRoomBluetoothSimUnicastIsolation", matchRoomBluetoothSimUnicastIsolationTests)
    runTest("matchRoomBluetoothSimSlowPeerIsolation", matchRoomBluetoothSimSlowPeerIsolationTests)
    runTest("matchRoomBluetoothSimFailClosedSafety", matchRoomBluetoothSimFailClosedSafetyTests)
    runTest("matchRoomBluetoothProtoFFI", matchRoomBluetoothProtoFFITests)
    // 联机练习房间多路通信与全场急停 Stage P0（ADR-0031；纯测试目录原型，零生产接线）
    runTest("matchRoomMultilinkRouting", matchRoomMultilinkRoutingTests)
    runTest("matchRoomMultilinkReplication", matchRoomMultilinkReplicationTests)
    runTest("matchRoomMultilinkFreshness", matchRoomMultilinkFreshnessTests)
    runTest("matchRoomMultilinkEmergency", matchRoomMultilinkEmergencyTests)
    runTest("matchRoomMultilinkFailure", matchRoomMultilinkFailureTests)
    runTest("matchRoomMultilinkSession", matchRoomMultilinkSessionTests)
    runMultilinkIndependentRegressionTests()
    // MSRM v2 Stage P1：生产协议与严格编解码，不启动网络或本机控制（ADR-0031）
    runTest("matchRoomMultilinkV2RoundTrip", matchRoomMultilinkV2RoundTripTests)
    runTest("matchRoomMultilinkV2Golden", matchRoomMultilinkV2GoldenTests)
    runTest("matchRoomMultilinkV2Lifecycle", matchRoomMultilinkV2LifecycleTests)
    runTest("matchRoomMultilinkV2Heartbeat", matchRoomMultilinkV2HeartbeatTests)
    runTest("matchRoomMultilinkV2Negotiation", matchRoomMultilinkV2NegotiationTests)
    runTest("matchRoomMultilinkV2MalformedInput", matchRoomMultilinkV2MalformedInputTests)
    runTest("matchRoomMultilinkV2ReviewRegression", matchRoomMultilinkV2ReviewRegressionTests)
    runMultilinkP1ProductionRegressionTests()
}
// P4 内部自行划分 pure（3 组纯内存矩阵）与 fixed-port（3 组直接/CoreBridge）
runMultilinkP4ProductionRegressionTests()
inPureLane {
    runMultilinkP2ProductionRegressionTests()
}
// 联机练习房间全场急停、本机安全状态机与 P4 安全适配层（ADR-0031 Stage P4；可控时钟、独立模拟器与回环验证，未接生产控制路径）
runTest("matchRoomSafetyIncidentPure", matchRoomSafetyIncidentPureTests)
runTest("matchRoomSafetyLocalPriorityOrdering", matchRoomSafetyLocalPriorityOrderingTests)
runTest("matchRoomSafetySixNodeScenarios", matchRoomSafetySixNodeScenariosTests)
runTest("matchRoomSafetyManualResetBoundary", matchRoomSafetyManualResetBoundaryTests)
runTest("matchRoomSafetyStopSemanticsAndCoreLoop", matchRoomSafetyStopSemanticsAndCoreLoopTests)
runTest("matchRoomSafetyReadOnlyContract", matchRoomSafetyReadOnlyContractTests)
runTest("matchRoomSafetyMSRMv2WireIntegration", matchRoomSafetyMSRMv2WireIntegrationTests)
runTest("matchRoomSafetyP2AggregatorBridge", matchRoomSafetyP2AggregatorBridgeTests)
runTest("matchRoomSafetyWallClockDomain", matchRoomSafetyWallClockDomainTests)
// MSRM v2 Stage P2：纯链路注册表、路由与流控（ADR-0031）
inPureLane {
    runTest("matchRoomMultilinkPathRegistry", matchRoomMultilinkPathRegistryTests)
    runTest("matchRoomMultilinkRouter", matchRoomMultilinkRouterTests)
    runTest("matchRoomMultilinkFlowControl", matchRoomMultilinkFlowControlTests)
    runTest("matchRoomMultilinkByteBudget", matchRoomMultilinkByteBudgetTests)
    runTest("matchRoomMultilinkAggregatorReplication", matchRoomMultilinkAggregatorReplicationTests)
    runTest("matchRoomMultilinkAggregatorHeartbeat", matchRoomMultilinkAggregatorHeartbeatTests)
    runTest("matchRoomMultilinkAggregatorEmergency", matchRoomMultilinkAggregatorEmergencyTests)
    runTest("matchRoomMultilinkAggregatorReconnect", matchRoomMultilinkAggregatorReconnectTests)
    runTest("matchRoomMultilinkAggregatorTimeout", matchRoomMultilinkAggregatorTimeoutTests)
    runTest("matchRoomMultilinkConflictReview", matchRoomMultilinkConflictReviewTests)
    runTest("matchRoomMultilinkHeartbeatReview", matchRoomMultilinkHeartbeatReviewTests)
    runTest("matchRoomMultilinkDedupReview", matchRoomMultilinkDedupReviewTests)
    runTest("matchRoomMultilinkTimeoutReview", matchRoomMultilinkTimeoutReviewTests)
    runTest("matchRoomMultilinkTimingReview", matchRoomMultilinkTimingReviewTests)
    runTest("matchRoomMultilinkReconnectReview", matchRoomMultilinkReconnectReviewTests)
    runTest("matchRoomMultilinkEmergencyRelayReview", matchRoomMultilinkEmergencyRelayReviewTests)
    runTest("matchRoomMultilinkPathGenerationReview", matchRoomMultilinkPathGenerationReviewTests)
    runTest("matchRoomMultilinkPathStateReview", matchRoomMultilinkPathStateReviewTests)
    runTest("matchRoomMultilinkHostStateReview", matchRoomMultilinkHostStateReviewTests)
    runTest("matchRoomMultilinkHostLossReview", matchRoomMultilinkHostLossReviewTests)
    runTest("matchRoomMultilinkLifecycleReview", matchRoomMultilinkLifecycleReviewTests)
    runTest("matchRoomMultilinkCommandResultReview", matchRoomMultilinkCommandResultReviewTests)
    runTest("matchRoomMultilinkPathContractReview", matchRoomMultilinkPathContractReviewTests)
    runTest("matchRoomMultilinkLocalIncidentReview", matchRoomMultilinkLocalIncidentReviewTests)
    runTest("matchRoomMultilinkConflictRecoveryReview", matchRoomMultilinkConflictRecoveryReviewTests)
    runTest("matchRoomMultilinkLobbyHeartbeatReview", matchRoomMultilinkLobbyHeartbeatReviewTests)
    runTest("matchRoomMultilinkStateEndReview", matchRoomMultilinkStateEndReviewTests)
    runTest("matchRoomMultilinkMatchSequenceReview", matchRoomMultilinkMatchSequenceReviewTests)
    runTest("matchRoomMultilinkAttachmentWindowReview", matchRoomMultilinkAttachmentWindowReviewTests)
    runTest("matchRoomMultilinkIncidentReplayReview", matchRoomMultilinkIncidentReplayReviewTests)
    runTest("matchRoomMultilinkOutboundIdentityReview", matchRoomMultilinkOutboundIdentityReviewTests)
    runTest("matchRoomMultilinkRejoinRequestReview", matchRoomMultilinkRejoinRequestReviewTests)
    runTest("matchRoomMultilinkHostConfirmReview", matchRoomMultilinkHostConfirmReviewTests)
    runTest("matchRoomMultilinkConflictIsolationReview", matchRoomMultilinkConflictIsolationReviewTests)
    runTest("matchRoomMultilinkPeerEvidenceReview", matchRoomMultilinkPeerEvidenceReviewTests)
    runTest("matchRoomMultilinkLinkLifecycleReview", matchRoomMultilinkLinkLifecycleReviewTests)
    runTest("matchRoomMultilinkHandshakeBoundaryReview", matchRoomMultilinkHandshakeBoundaryReviewTests)
    runTest("matchRoomMultilinkFailedRejoinReview", matchRoomMultilinkFailedRejoinReviewTests)
    runTest("matchRoomMultilinkNextMatchReadyReview", matchRoomMultilinkNextMatchReadyReviewTests)
    runTest("matchRoomMultilinkOutboundScopeReview", matchRoomMultilinkOutboundScopeReviewTests)
    runTest("matchRoomMultilinkEmergencyDedupReview", matchRoomMultilinkEmergencyDedupReviewTests)
    runTest("matchRoomMultilinkReadyEvidenceReview", matchRoomMultilinkReadyEvidenceReviewTests)
    runTest("matchRoomMultilinkTimingAdmissionReview", matchRoomMultilinkTimingAdmissionReviewTests)
    runTest("matchRoomMultilinkPollOrderReview", matchRoomMultilinkPollOrderReviewTests)
    runTest("matchRoomMultilinkConfirmAdmissionReview", matchRoomMultilinkConfirmAdmissionReviewTests)
    runTest("matchRoomMultilinkRejoinSnapshotReview", matchRoomMultilinkRejoinSnapshotReviewTests)
    runTest("matchRoomMultilinkHostPendingReview", matchRoomMultilinkHostPendingReviewTests)
    runTest("matchRoomMultilinkIncidentCompletionReview", matchRoomMultilinkIncidentCompletionReviewTests)
    runTest("matchRoomMultilinkReplayNewHistoryReview", matchRoomMultilinkReplayNewHistoryReviewTests)
    runTest("matchRoomMultilinkFullRejoinReview", matchRoomMultilinkFullRejoinReviewTests)
    runTest("matchRoomMultilinkPendingAvailabilityReview", matchRoomMultilinkPendingAvailabilityReviewTests)
    runTest("matchRoomMultilinkReplayOverflowReview", matchRoomMultilinkReplayOverflowReviewTests)
    runTest("matchRoomMultilinkTerminalMarkerReview", matchRoomMultilinkTerminalMarkerReviewTests)
    runTest("matchRoomMultilinkConflictDrainReview", matchRoomMultilinkConflictDrainReviewTests)
    runTest("matchRoomMultilinkDirectLobbyReadyReview", matchRoomMultilinkDirectLobbyReadyReviewTests)
    runTest("matchRoomMultilinkJoinAcceptReplayReview", matchRoomMultilinkJoinAcceptReplayReviewTests)
    runTest("matchRoomMultilinkJoinAcceptAttachmentReview", matchRoomMultilinkJoinAcceptAttachmentReviewTests)
    runTest("matchRoomMultilinkReviewStateAuthority", matchRoomMultilinkReviewStateAuthorityTests)
    runTest("matchRoomMultilinkReviewUpdateAndRemoval", matchRoomMultilinkReviewUpdateAndRemovalTests)
    runTest("matchRoomMultilinkReviewConnectionIdentity", matchRoomMultilinkReviewConnectionIdentityTests)
    runTest("matchRoomMultilinkReviewRoomFull", matchRoomMultilinkReviewRoomFullTests)
    runTest("matchRoomMultilinkReviewBoundedRejection", matchRoomMultilinkReviewBoundedRejectionTests)
    runTest("matchRoomMultilinkReviewDeliveryOrder", matchRoomMultilinkReviewDeliveryOrderTests)
    runTest("matchRoomMultilinkReviewIncident", matchRoomMultilinkReviewIncidentTests)
    runTest("matchRoomMultilinkReviewSafetyPort", matchRoomMultilinkReviewSafetyPortTests)
    runTest("matchRoomMultilinkReviewIncidentBatching", matchRoomMultilinkReviewIncidentBatchingTests)
    runTest("matchRoomMultilinkReviewTerminalReplay", matchRoomMultilinkReviewTerminalReplayTests)
    runTest("matchRoomMultilinkReviewThirdPartyReplayGate", matchRoomMultilinkReviewThirdPartyReplayGateTests)
    runTest("matchRoomMultilinkReviewRetirementChain", matchRoomMultilinkReviewRetirementChainTests)
    runTest("matchRoomMultilinkReviewStaleSnapshotGate", matchRoomMultilinkReviewStaleSnapshotGateTests)
    runTest("matchRoomMultilinkEntryDispatch", matchRoomMultilinkEntryDispatchTests)
    runTest("matchRoomMultilinkAdapterJoinRouting", matchRoomMultilinkAdapterJoinRoutingTests)
    runTest("matchRoomMultilinkAdapterLossRejoin", matchRoomMultilinkAdapterLossRejoinTests)
    runTest("matchRoomMultilinkAdapterRejectedRejoin", matchRoomMultilinkAdapterRejectedRejoinTests)
    runTest("matchRoomMultilinkAdapterFaultIsolation", matchRoomMultilinkAdapterFaultIsolationTests)
    runTest("matchRoomMultilinkAdapterSixNode", matchRoomMultilinkAdapterSixNodeTests)
    runTest("matchRoomMultilinkAdapterLifecycle", matchRoomMultilinkAdapterLifecycleTests)
    runTest("matchRoomMultilinkReviewRejoinRollback", matchRoomMultilinkReviewRejoinRollbackTests)
    runTest("matchRoomMultilinkReviewCandidateConfirmation", matchRoomMultilinkReviewCandidateConfirmationTests)
    runTest("matchRoomMultilinkReviewHandshakeHistory", matchRoomMultilinkReviewHandshakeHistoryTests)
    runTest("matchRoomMultilinkReviewStop", matchRoomMultilinkReviewStopTests)
    runTest("matchRoomMultilinkAdapterRevisionLimit", matchRoomMultilinkAdapterRevisionLimitTests)
}
inIsolatedLane {
    runTest("matchRoomMultilinkTCPVersionIsolation", matchRoomMultilinkTCPVersionIsolationTests)
    runTest("matchRoomMultilinkTCPLinkLossRejoin", matchRoomMultilinkTCPLinkLossRejoinTests)
    runTest("matchRoomMultilinkTCPFailedStartReleasesListener", matchRoomMultilinkTCPFailedStartReleasesListenerTests)
    runTest("matchRoomMultilinkTCPConnectionTable", matchRoomMultilinkTCPConnectionTableTests)
    runTest("matchRoomMultilinkTCPSharedLegacyStop", matchRoomMultilinkTCPSharedLegacyStopTests)
    runTest("matchRoomMultilinkTCPLegacyAlreadyRunning", matchRoomMultilinkTCPLegacyAlreadyRunningTests)
    runTest("matchRoomMultilinkTCPResourceAccounting", matchRoomMultilinkTCPResourceAccountingTests)
    runTest("matchRoomMultilinkTCPRetiredConnectionRelease", matchRoomMultilinkTCPRetiredConnectionReleaseTests)
    runTest("matchRoomMultilinkTCPStartStopSerialization", matchRoomMultilinkTCPStartStopSerializationTests)
    runTest("matchRoomMultilinkTCPClassifierValidation", matchRoomMultilinkTCPClassifierValidationTests)
}
// 线程停机竞态压测（对同机多进程 CPU 调度敏感）：保留在 fixed-port 锁内串行执行。
runTest("matchRoomMultilinkTCPStopRace", matchRoomMultilinkTCPStopRaceTests)
inPureLane {
    runTest("matchRoomMultilinkBLEGateAndVersion", matchRoomMultilinkBLEGateAndVersionTests)
    runTest("matchRoomMultilinkBLEWithTCPLifecycle", matchRoomMultilinkBLEWithTCPLifecycleTests)
    runTest("matchRoomMultilinkBLEAttachBeforeOpen", matchRoomMultilinkBLEAttachBeforeOpenTests)
    runTest("matchRoomMultilinkBLETimeout", matchRoomMultilinkBLETimeoutTests)
    runTest("matchRoomMultilinkBLEStandaloneCleanup", matchRoomMultilinkBLEStandaloneCleanupTests)
    runTest("matchRoomMultilinkBLEReentrancy", matchRoomMultilinkBLEReentrancyTests)
    runTest("matchRoomMultilinkBLEInstanceReplacement", matchRoomMultilinkBLEInstanceReplacementTests)
    runTest("matchRoomMultilinkBLEWriteState", matchRoomMultilinkBLEWriteStateTests)
    runTest("matchRoomMultilinkBLEHandshakeTimeout", matchRoomMultilinkBLEHandshakeTimeoutTests)
    runTest("matchRoomMultilinkBLEChannelInjection", matchRoomMultilinkBLEChannelInjectionTests)
    runAllMatchRoomMultilinkBLEBridgeTests()
    // 联机练习房间 5A 联测驱动的证据分析（Tests/DSCoreRoomBenchEvidence）：切点、同步偏差与迟到量都拿已知时间戳核对，不占端口
    runRoomBenchEvidenceTests()
}
inIsolatedLane {
    // AI 专用 CLI Phase 1 & Phase 2（ADR-0022 / ADR-0023）：全部使用 127.0.0.1:0 临时端口与 UUID 隔离目录/管道，
    // 不触碰固定端口 1110/1150/1740 或 DSClient/CoreBridge（Phase 3 宿主桥接与 #268 并发停机竞态仍留在 fixed-port 车道）。
    runAllAICoreTests()
    runAllNT4ClientTests()
    aiRunLocalTransportTests()
    aiRunIPCHostTests()
    runAILogExportTests()
    runAICLITests()
    // AI 专用 CLI Phase 2（ADR-0023）：只用 Phase 1 公开接口的协议契约（方法表 / 命令行语法 / schema 文字），先红后绿
    runAIPhase2ContractTests()
    // Phase 2 的内核（ADR-0023）：无头天花板与策略文件、两个被控对象、run-step 的指标与请求校验、回环硬锁的判定
    runAIPhase2KernelTests()
    runAIPhase2HeadlessTests()
    // #402：停机请求按归属分别记账——租约持有者主动收尾时，另一会话准备中的试验是被停机请求中止的
    runAIIssue402Tests()
    // #427：run.step 已使能且租约是它自己的，持有者不带原因自停无错误码；准备期取消与跨会话归因不退
    runAIIssue427Tests()
    runAllAIAdversarialSecurityTests()
}
// Phase 3 宿主桥接（真实 DSClient + CoreBridge）与 #268（微秒级并发起停线程收尾检查）保留在 fixed-port 车道串行持锁运行。
runAIPhase3HostBridgeTests()
runAIIssue268Tests()
inIsolatedLane {
    #if DEBUG
    runAIIssue208Tests()
    runAIIssue209Tests()
    runAIIssue271Tests()
    // #282：上一轮控制环的迟到事件不改写停止之后或新一轮的状态（冒充回调，只有调试构建里有这道测试缝）
    runAIIssue282Tests()
    // #287：run-step 收尾前被抢占的拍要补做（注入时钟，只在调试构建里能注入）
    runAIIssue287Tests()
    #endif
    // #279：按行分帧只找没找过的字节（扫描量、慢机器下的短超时、分段 / 多行 / 超限 / 关闭的边界）
    runAIIssue279Tests()
    // #397：空闲撤权倒计时只在计时器真的在走时下发（守卫状态矩阵、撤权落点、租约与保护不变、桌面快照形态；只用公开接口）
    runAIIssue397Tests()
    // PR #141 评审修复：入站流饿不死成员端的周期推进、发现套接字的网卡绑定、描述符归属、房主写路径、边界
    runTest("matchRoomTransportInboundFlood", matchRoomTransportInboundFloodTests)
    runTest("matchRoomSocketOwnerRetire", matchRoomSocketOwnerRetireTests)
    #if DEBUG
    runTest("matchRoomSocketOwnerRelease", matchRoomSocketOwnerReleaseTests)
    runTest("aiCloseOnceRelease", aiCloseOnceReleaseTests)
    #endif
    runTest("closeResourceImmediateRebind", closeResourceImmediateRebindTests)
    runTest("matchRoomTransportStopReleasesLateLink", matchRoomTransportStopReleasesLateLinkTests)
    runTest("matchRoomTransportHandshakingLimitAtAdmission", matchRoomTransportHandshakingLimitAtAdmissionTests)
    runTest("matchRoomTransportSlowPeerIsolation", matchRoomTransportSlowPeerIsolationTests)
    runTest("matchRoomTransportStalledQueueTimesOut", matchRoomTransportStalledQueueTimesOutTests)
    runTest("matchRoomTransportCloseRoomBoundedDrain", matchRoomTransportCloseRoomBoundedDrainTests)
    runTest("matchRoomTransportSendTimeoutCarries", matchRoomTransportSendTimeoutCarriesTests)
    runTest("matchRoomTransportRoomLostDeadline", matchRoomTransportRoomLostDeadlineTests)
    // 联机练习房间传输层：四个公开 Issue 的回归（#153 / #155 / #156 / #151）
    runTest("matchRoomTransportSafetyBeforeSendLeave", matchRoomTransportSafetyBeforeSendLeaveTests)
    runTest("matchRoomTransportSafetyBeforeSendRoomClosed", matchRoomTransportSafetyBeforeSendRoomClosedTests)
    runTest("matchRoomTransportSafetyBeforeSendLinkLost", matchRoomTransportSafetyBeforeSendLinkLostTests)
    runTest("matchRoomTransportStopCutsStuckWriter", matchRoomTransportStopCutsStuckWriterTests)
    runTest("matchRoomTransportStopReportsLingeringThread", matchRoomTransportStopReportsLingeringThreadTests)
    runTest("matchRoomTransportDrainBoundWithEmptyQueue", matchRoomTransportDrainBoundWithEmptyQueueTests)
    runTest("matchRoomTransportStallTimeoutFollowsClock", matchRoomTransportStallTimeoutFollowsClockTests)
    runTest("matchRoomTransportDrainDeadlineFollowsClock", matchRoomTransportDrainDeadlineFollowsClockTests)
    runTest("matchRoomTransportReadBudgetFollowsClock", matchRoomTransportReadBudgetFollowsClockTests)
    runTest("matchRoomClientClockWindowMatchesReference", matchRoomClientClockWindowMatchesReferenceTests)
    runTest("matchRoomClientClockWindowHighRate", matchRoomClientClockWindowHighRateTests)
    runTest("matchRoomClientRejoinPendingAtRoomLost", matchRoomClientRejoinPendingAtRoomLostTests)
    // #455：重连请求挂着的时候房主关房，成员收到本房间的关房帧就按关房结束
    runTest("matchRoomClientRejoinHearsRoomClosed", matchRoomClientRejoinHearsRoomClosedTests)
    runTest("matchRoomClientRoomLostDeadline", matchRoomClientRoomLostDeadlineTests)
}
// 手柄造型（GamepadProfile：识别/映射/容错；轴序样本锚定 2026-11-18 真机实测）
inPureLane {
    runTest("gamepadProfileDetection", gamepadProfileDetectionTests)
    runTest("gamepadFamilySupport", gamepadFamilySupportTests)
    runTest("gamepadProfileDirewolfState", gamepadProfileDirewolfStateTests)
    runTest("gamepadProfileDirewolfPhysicalInput", gamepadProfileDirewolfPhysicalInputTests)
    runTest("gamepadProfileDirewolfCalibration", gamepadProfileDirewolfCalibrationTests)
    runTest("gamepadProfileF310State", gamepadProfileF310StateTests)
    runTest("gamepadProfileF310XInputState", gamepadProfileF310XInputStateTests)
    runTest("gamepadProfileExtreme3DProState", gamepadProfileExtreme3DProStateTests)
    runTest("gamepadProfileDualsenseState", gamepadProfileDualsenseStateTests)
    runTest("gamepadProfileDualshock4State", gamepadProfileDualshock4StateTests)
    runTest("gamepadDirectionAndPolarity", gamepadDirectionAndPolarityTests)
    runTest("gamepadProfileGenericState", gamepadProfileGenericStateTests)
    runTest("gamepadProfileRobustness", gamepadProfileRobustnessTests)
    runTest("gamepadDisplayName", gamepadDisplayNameTests)
}
// 品牌改名迁移（env 四级兼容 / 设置前缀 / 数据目录三旧源链 / 旧录制魔数）
runTest("environmentCompatibility", environmentCompatibilityTests)
runTest("settingsLegacyMigration", settingsMigrationTests)
runTest("appSupportThreeSourceMigration", appSupportDirectoryTests)
runTest("appSupportChainedFallback", appSupportChainedFallbackTests)
runTest("appSupportMigrationBackground", appSupportMigrationBackgroundTests)
runTest("appSupportSymlinks", appSupportSymlinkTests)
runTest("appSupportConcurrentMigration", appSupportConcurrentMigrationTests)
runTest("appSupportConcurrentOverwrite", appSupportConcurrentOverwriteTests)
runTest("appSupportFailureCleanup", appSupportFailureCleanupTests)
runTest("appSupportOverride", appSupportOverrideTests)
runTest("legacyReplayMagic", legacyReplayCompatibilityTests)
// 使能诊断记录（格式 / 记录器状态机 / 目录维护 / 真实控制环只读探针端到端）
runAllControlLoopThroughputTests()
runAllSessionLogTests()
// 诊断记录上传队列（退避 / 超限 / 拒绝不重试 / 落盘恢复 / 请求体封帧 / 清单拼装）
inPureLane {
    runAllDiagnosticsQueueTests()
}
// ADR-0031 P5：联机房间版本化状态契约、JS 整数安全与 C ABI 兼容测试
runAllRoomStatusContractTests()
// ADR-0031 P7：生产只读证据采集与磁盘导出（纯 Swift SHA-256、边界拒收与 room-p7 跨校验）
inIsolatedLane {
    runTest("roomP7EvidenceExporterUnit", roomP7EvidenceExporterUnitTests)
    runTest("roomP7EvidenceExporterCrossCheck", roomP7EvidenceExporterCrossCheckTests)
    // MSRM v2 显式门控运行时会话（P3 多路 + P4 安全适配 + P5 只读投影 + P7 可选证据导出；127.0.0.1:0 回环）
    runTest("roomV2RuntimeSessionGateAndSafetyBoundary", roomV2RuntimeSessionGateAndSafetyBoundaryTests)
    runTest("roomV2RuntimeSessionLoopbackJoinStationReadyP5", roomV2RuntimeSessionLoopbackJoinStationReadyP5Tests)
    runTest("roomV2RuntimeSessionMultipathSingleLinkDrop", roomV2RuntimeSessionMultipathSingleLinkDropTests)
    runTest("roomV2RuntimeSessionSpaceEstopLocalFirstAndNoRemoteReset", roomV2RuntimeSessionSpaceEstopLocalFirstAndNoRemoteResetTests)
    runTest("roomV2RuntimeSessionReturnAndHostAbortNoEstop", roomV2RuntimeSessionReturnAndHostAbortNoEstopTests)
    runTest("roomV2RuntimeSessionHostLossClearsDisplayedReadyAndClocks", roomV2RuntimeSessionHostLossClearsDisplayedReadyAndClocksTests)
    runTest("roomV2RuntimeSessionLiveP7ExportAndValidate", roomV2RuntimeSessionLiveP7ExportAndValidateTests)
    runAllRoomV2RuntimeSessionBLETests()
    // MSRM v2 显式门控接入 MatchRoomBridge（127.0.0.1:0 临时端口回环，零固定端口）
    runAllMatchRoomBridgeV2Tests()
}
// 双语（放最后：enTableTests 会临时切 shared 语言并在 defer 恢复 system）
runTest("languageResolve", languageResolveTests)
runTest("languageManager", languageManagerTests)
runTest("enTable", enTableTests)
#if DEBUG
runTest("localizationRuntimeTable", localizationRuntimeTableTests)
#endif
runTest("localizationSourceCoverage", localizationSourceCoverageTests)
runTest("localizationNoDuplicateKeys", localizationNoDuplicateKeysTests)
runTest("webuiLanguage", webuiLanguageTests)
runTest("testSettingsSuite", testSettingsSuiteTests)

// 整轮运行的最后：所有登记过的测试 suite 必须连同 plist 一起消失（任何一个仍在都算失败）
let leftoverSuites = TestSettingsSuite.deleteAll()
check(leftoverSuites.isEmpty,
      "the test run leaves no settings suite plist behind (left: \(leftoverSuites.prefix(3).joined(separator: ", ")))")
// 一个套件都没匹配到时明确失败：绝不用末尾这条清理检查凑出「1 checks, 0 failures」退出 0（#428）
check(matchedTestSuites > 0,
      "no test suite matched MATCHSTICKS_DRIVER_STAION_TEST_ONLY (filter=\(testOnlyFilter ?? "nil")); refusing an empty green run")

print("\n\(checks) checks, \(failures.count) failures")
print("matched suites: \(matchedTestSuites)")
if testTimingEnabled {
    let top = suiteTimings.sorted { $0.ms > $1.ms }.prefix(25)
    print("[timing] top slow suites:")
    for item in top {
        print("  \(item.ms)ms  \(item.name)")
    }
}
for f in failures { print("  ✗ \(f)") }
exit(failures.isEmpty ? 0 : 1)
