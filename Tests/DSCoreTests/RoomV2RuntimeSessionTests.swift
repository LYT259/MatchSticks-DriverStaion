import Foundation
import DSCore
import DSCoreFFI

// MARK: - MSRM v2 显式门控运行时会话端到端测试（127.0.0.1:0 回环 + P3/P4/P5/P7 统一验证）
//
// 全部套件运行在 `inIsolatedLane`（仅绑 `127.0.0.1:0` 临时端口与 UUID 隔离临时目录，零固定端口、零全局状态）。

private final class RuntimeTestClock: MatchRoomClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 100.0) {
        self.current = start
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by delta: TimeInterval) {
        lock.lock()
        current += delta
        lock.unlock()
    }
}

private final class RuntimeTestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval

    init(start: TimeInterval = 1_767_225_600.0) {
        self.current = start
    }

    func now() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ value: TimeInterval) {
        lock.lock()
        current = value
        lock.unlock()
    }
}

private final class RuntimeTestSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var control: MatchRoomLocalControlSnapshot
    private var emergencies = 0
    private var disables = 0
    private var disableSemantics: [MatchRoomStopSemantic] = []
    private var clears = 0

    init(commConnected: Bool = true, watchdogHealthy: Bool = true, globalEstopReady: Bool = true) {
        self.control = MatchRoomLocalControlSnapshot(
            commConnected: commConnected,
            watchdogHealthy: watchdogHealthy,
            estopLatched: false,
            currentlyEnabled: false,
            globalEstopReady: globalEstopReady,
            remoteEstopReported: false
        )
    }

    func readControlSnapshot() -> MatchRoomLocalControlSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return control
    }

    func applyLocalEmergencyLatchAndStop(detail: String) {
        _ = detail
        lock.lock()
        control.estopLatched = true
        control.currentlyEnabled = false
        control.practiceActive = false
        emergencies += 1
        lock.unlock()
    }

    func applyLocalDisableAndAbort(semantic: MatchRoomStopSemantic, detail: String) {
        _ = detail
        lock.lock()
        control.currentlyEnabled = false
        control.practiceActive = false
        disables += 1
        disableSemantics.append(semantic)
        lock.unlock()
    }

    func applyLocalAutonomousStop() {
        lock.lock()
        control.currentlyEnabled = false
        lock.unlock()
    }

    func clearLocalEmergencyLatch() {
        lock.lock()
        control.estopLatched = false
        clears += 1
        lock.unlock()
    }

    var estopLatched: Bool {
        lock.lock()
        defer { lock.unlock() }
        return control.estopLatched
    }

    var emergencyCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return emergencies
    }

    var disableCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return disables
    }

    var recordedDisableSemantics: [MatchRoomStopSemantic] {
        lock.lock()
        defer { lock.unlock() }
        return disableSemantics
    }

    var clearCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return clears
    }
}

private final class RuntimeSequentialPathClassifier: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [MatchRoomMultilinkPath.Kind]

    init(_ kinds: [MatchRoomMultilinkPath.Kind]) {
        self.kinds = kinds
    }

    func classify(_ interface: MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind? {
        _ = interface
        lock.lock()
        defer { lock.unlock() }
        return kinds.isEmpty ? .ethernet : kinds.removeFirst()
    }
}

private final class RuntimeTraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MatchRoomSafetyTraceEvent] = []

    func append(_ event: MatchRoomSafetyTraceEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var snapshot: [MatchRoomSafetyTraceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class RuntimeMemoryLinkConnection: MatchRoomMultilinkLinkConnection, @unchecked Sendable {
    private let lock = NSLock()
    weak var peer: RuntimeMemoryLinkConnection?
    var onFrame: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    private var closed = false
    /// 可选过滤回调：返回 `false` 时扣留该帧（模拟在途网络延迟而不关闭连接），返回 `true` 时立即投递对端。
    var shouldDeliverFrame: (@Sendable (Data) -> Bool)?
    private var heldFrames: [Data] = []

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var heldFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return heldFrames.count
    }

    func write(_ data: Data, completion: @escaping (MatchRoomMultilinkWriteOutcome) -> Void) {
        let target: RuntimeMemoryLinkConnection?
        let deliverNow: Bool
        lock.lock()
        if closed {
            lock.unlock()
            completion(.failed("closed"))
            return
        }
        target = peer
        let filter = shouldDeliverFrame
        deliverNow = filter?(data) ?? true
        if !deliverNow {
            heldFrames.append(data)
        }
        lock.unlock()

        guard let target, !target.isClosed else {
            completion(.failed("closed"))
            return
        }
        if deliverNow {
            target.deliver(data)
        }
        completion(.completed)
    }

    func flushHeldFrames() {
        let frames: [Data]
        let target: RuntimeMemoryLinkConnection?
        lock.lock()
        frames = heldFrames
        heldFrames.removeAll()
        target = closed ? nil : peer
        lock.unlock()
        guard let target, !target.isClosed else { return }
        for frame in frames {
            target.deliver(frame)
        }
    }

    private func deliver(_ data: Data) {
        let handler: ((Data) -> Void)?
        lock.lock()
        handler = closed ? nil : onFrame
        lock.unlock()
        handler?(data)
    }

    func close() {
        let cb: ((String) -> Void)?
        let peerToClose: RuntimeMemoryLinkConnection?
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        closed = true
        cb = onClose
        onClose = nil
        onFrame = nil
        heldFrames.removeAll()
        peerToClose = peer
        lock.unlock()

        cb?("closed")
        if let peerToClose, !peerToClose.isClosed {
            peerToClose.close()
        }
    }
}

private func runtimeWait(
    _ timeout: TimeInterval = 4.0,
    step: TimeInterval = 0.01,
    poll: (() -> Void)? = nil,
    until condition: () -> Bool
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        poll?()
        if condition() { return true }
        Thread.sleep(forTimeInterval: step)
    }
    poll?()
    return condition()
}

private func runtimeLoopbackConfig(
    seed: UInt64,
    clock: any MatchRoomClock = MatchRoomSystemClock(),
    wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
    dispatchMode: MatchRoomSafetyDispatchMode = .asyncBackground,
    synchronousTrace: Bool = false,
    robotLinkKind: RoomV2RobotInput.LinkKind? = .ethernet
) -> RoomV2RuntimeSession.Configuration {
    // 仿真回环参数，非真实多机网络核定值。
    RoomV2RuntimeSession.Configuration(
        gate: .experimentalLoopbackOrLAN,
        timings: MatchRoomMultilinkAggregator.Timings(
            heartbeatInterval: 0.12,
            proofLifetime: 0.6,
            peerTimeout: 2.5,
            stateConfirmationTimeout: 2.0
        ),
        queueLimits: MatchRoomMultilinkPath.Limits(maxFrames: 64, maxBytes: 65_536, maxAge: 2.0),
        dedupWindow: 32,
        handshakeTimeout: 6.0,
        connectTimeout: 2.0,
        sendTimeoutMs: 250,
        clock: clock,
        wallClockNow: wallClockNow,
        random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
        localDeviceID: String(format: "8a1c2b3d-0000-4000-8000-%012x", seed),
        localOS: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
        localRobotLinkKind: robotLinkKind,
        reportLifetime: nil,
        emergencyDispatchMode: dispatchMode,
        synchronousSafetyTrace: synchronousTrace
    )
}

private func runtimeFindPython39() -> URL? {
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
        let res = runtimeRunPython(executable: url, arguments: ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"])
        if res.exitCode == 0 { return url }
    }
    return nil
}

private func runtimeRunPython(executable: URL, arguments: [String]) -> (exitCode: Int32, output: String) {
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
        return (-1, "launch failed: \(error)")
    }
}

// MARK: - 1. 门控 fail-closed 与静态导入/安全边界守卫

func roomV2RuntimeSessionGateAndSafetyBoundaryTests() {
    let defaultConfig = RoomV2RuntimeSession.Configuration()
    check(defaultConfig.gate == .disabled, "RoomV2RuntimeSession default gate must be .disabled (fail-closed)")

    let sink = RuntimeTestSafetySink()
    let gated = RoomV2RuntimeSession(safetySink: sink)
    check(gated.gate == .disabled && gated.role == .idle && !gated.isActive,
          "default session starts idle and disabled")
    check(gated.snapshotView() == .idle, "disabled session snapshotView returns .idle")

    do {
        _ = try gated.createHost(displayName: "Blocked Host")
        check(false, "createHost must fail closed when gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "createHost throws .gateDisabled when gate is .disabled")
    } catch {
        check(false, "createHost threw unexpected error when disabled: \(error)")
    }

    do {
        _ = try gated.joinMember(
            roomCode: MatchRoomCode("000123")!,
            displayName: "Blocked Member",
            endpoint: MatchRoomTransportEndpoint(host: "127.0.0.1", port: 19795)
        )
        check(false, "joinMember must fail closed when gate is .disabled")
    } catch RoomV2RuntimeError.gateDisabled {
        check(true, "joinMember throws .gateDisabled when gate is .disabled")
    } catch {
        check(false, "joinMember threw unexpected error when disabled: \(error)")
    }

    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("v2-runtime-no-p7-\(UUID().uuidString.lowercased())", isDirectory: true)
    do {
        _ = try gated.exportP7Bundle(to: tmpDir)
        check(false, "exportP7Bundle without attached exporter must fail")
    } catch RoomV2RuntimeError.p7ExporterNotAttached {
        check(true, "exportP7Bundle fails closed with .p7ExporterNotAttached when no exporter attached")
    } catch {
        check(false, "exportP7Bundle threw unexpected error: \(error)")
    }
    check(!gated.isActive && gated.transportResourcesIdle && sink.emergencyCallCount == 0,
          "failed gated operations leave zero sockets, threads, or safety side effects")

    // 静态导入与安全边界守卫：只允许 import Foundation 与 import DSCore，绝不越界引用控制面或远程复位/强制使能符号。
    let sourceURL = dsTestsRepoRoot().appendingPathComponent("Sources/DSCoreFFI/RoomV2RuntimeSession.swift")
    guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
        check(false, "Sources/DSCoreFFI/RoomV2RuntimeSession.swift is readable")
        return
    }
    let lines = source
        .split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
        .map(String.init)
    check(lines.count > 200, "RoomV2RuntimeSession.swift actually scanned (\(lines.count) lines)")

    let allowedImports: Set<String> = ["import Foundation", "import DSCore"]
    var importCount = 0
    let forbiddenSymbols = [
        "DSClient", "ControlWord", "MRCControlWord", "RadioProbe", "PracticeSequencer",
        "MatchRoomBridge", "CoreBridge", "UpdateSafetyGate",
        "remoteReset", "remoteUnlock", "remoteEnable", "forceEnable", "setEnabled", "clearEmergency",
        "resetEmergency", "unlockEmergency",
        "import AppKit", "import SwiftUI", "import Network", "import Darwin", "import Glibc",
        "import Musl", "import WinSDK", "import CryptoKit", "import CommonCrypto",
        "URLSession", "NWPath", "sockaddr",
    ]
    var violations: [String] = []
    for (idx, line) in lines.enumerated() {
        let code = line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("import ") {
            importCount += 1
            if !allowedImports.contains(trimmed) {
                violations.append("line \(idx + 1): disallowed import \(trimmed)")
            }
        }
        for symbol in forbiddenSymbols where code.contains(symbol) {
            violations.append("line \(idx + 1): forbidden symbol \(symbol)")
        }
    }
    check(importCount == 2, "RoomV2RuntimeSession.swift declares exactly 2 imports (found \(importCount))")
    check(violations.isEmpty,
          violations.isEmpty ? "RoomV2RuntimeSession.swift passes static import & safety boundary guard"
                             : "RoomV2RuntimeSession.swift boundary violations: \(violations.prefix(6))")
}

// MARK: - 2. 3 节点回环 TCP：入房、站位、Ready、安全报告与 P5 只读投影

func roomV2RuntimeSessionLoopbackJoinStationReadyP5Tests() {
    let hostSink = RuntimeTestSafetySink()
    let memberASink = RuntimeTestSafetySink()
    let memberBSink = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 101), safetySink: hostSink)
    let memberA = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 102), safetySink: memberASink)
    let memberB = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 103), safetySink: memberBSink)
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    guard let hostInfo = try? host.createHost(displayName: "Host DS", binding: .loopback, port: 0),
          let endpoint = hostInfo.endpoint else {
        check(false, "host created over 127.0.0.1:0")
        return
    }
    check(endpoint.host == "127.0.0.1" && endpoint.port != 0, "host bound ephemeral loopback port (\(endpoint.port))")

    check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "Member A", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil,
          "member A initiated loopback TCP join")
    check(runtimeWait(4) { memberA.localMemberID != nil }, "member A received JoinAccept")

    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Member B", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil,
          "member B initiated loopback TCP join")
    check(runtimeWait(4) { memberB.localMemberID != nil }, "member B received JoinAccept")

    guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
        check(false, "both members obtained member IDs")
        return
    }
    check(idA == MatchRoomMemberID(rawValue: 2) && idB == MatchRoomMemberID(rawValue: 3),
          "members assigned sequential IDs 2 and 3 (got \(idA.rawValue), \(idB.rawValue))")

    // v2 初始常态：未分配站位、未 Ready，未分配站位时不能置 Ready
    check(memberA.localSnapshot?.station == nil && memberB.localSnapshot?.station == nil,
          "new v2 members start unassigned")
    check(!host.setReady(true) && !memberA.setReady(true),
          "setReady(true) fails closed before station assignment")

    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "host assigns stations to all 3 nodes")
    check(runtimeWait(3) {
        memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1
    }, "both members receive authoritative station assignments")

    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true),
          "all 3 nodes pass SafetyGate and request Ready")
    let allReady = runtimeWait(3) {
        let hReady = Set(host.confirmedState?.readyMembers ?? [])
        let aReady = Set(memberA.confirmedState?.readyMembers ?? [])
        let bReady = Set(memberB.confirmedState?.readyMembers ?? [])
        let expected: Set<MatchRoomMemberID> = [.host, idA, idB]
        return hReady == expected && aReady == expected && bReady == expected
    }
    check(allReady, "all 3 nodes converge on authoritative Ready state")

    // 等全员修订号一致后推进两轮心跳，完成回显证明
    for _ in 0..<3 {
        host.poll(force: true)
        memberA.poll(force: true)
        memberB.poll(force: true)
        Thread.sleep(forTimeInterval: 0.05)
    }

    // 成员 A 上报本机只读机器人安全报告，房主 P5 视图如实呈现
    check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
          "member A publishes read-only safety report")
    let reportObserved = runtimeWait(3) {
        let hostView = host.snapshotView()
        let entryA = hostView.members.first(where: { $0.memberID == idA.rawValue })
        return entryA?.robot.connection == "connected" && entryA?.robot.linkKind == "ethernet"
    }
    check(reportObserved, "host P5 projection surfaces member A safety report")

    // 验证房主与成员双视角 P5 投影契约
    let hostProj = host.snapshotProjection()
    let hostView = hostProj.view
    check(hostProj.hostFresh && !hostView.stale && hostView.schemaVersion == 2
          && hostView.protocolVersion == "msrm-v2" && hostView.source == "v2Authority"
          && hostView.roomCode == hostInfo.roomCode.rawValue && hostView.members.count == 3,
          "host P5 view satisfies schema v2 contract")
    check(hostView.members.allSatisfy { $0.ready && $0.presence.state == "online" },
          "host P5 view shows all 3 members online and Ready")
    check(hostView.members.first(where: { $0.memberID == 1 })?.device.displayName == "Host DS"
          && hostView.members.first(where: { $0.memberID == idA.rawValue })?.device.displayName == "Member A"
          && hostView.members.first(where: { $0.memberID == idB.rawValue })?.device.displayName == "Member B",
          "host P5 view propagates all display names from handshake")
    check(hostView.members.first(where: { $0.memberID == idA.rawValue })?.roomLinks.contains(where: { $0.kind == "ethernet" && $0.state == "available" }) == true,
          "host P5 view includes live ethernet link to member A")

    let memberAProj = memberA.snapshotProjection()
    let memberAView = memberAProj.view
    check(memberAProj.hostFresh && !memberAView.stale && memberAView.localMemberID == idA.rawValue
          && memberAView.members.count == 3 && memberAView.members.allSatisfy(\.ready),
          "member A P5 view sees all 3 Ready with fresh host evidence")
    let memberBFromA = memberAView.members.first(where: { $0.memberID == idB.rawValue })
    check(memberBFromA?.presence.state == "unknown" && memberBFromA?.roomLinks.isEmpty == true,
          "star topology: member A does not fabricate presence or direct links for member B")

    // 变更站位必然清零该成员 Ready
    check(host.assignStation(.red3, for: idA), "host reassigns member A station")
    check(runtimeWait(3) {
        memberA.localSnapshot?.station == .red3 && memberA.localSnapshot?.isReady == false
    }, "station reassignment clears member A Ready")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
          "join/station/ready/P5 test releases all sockets and threads")
}

// MARK: - 3. 多路单路掉线不中止比赛与房间

func roomV2RuntimeSessionMultipathSingleLinkDropTests() {
    let hostSink = RuntimeTestSafetySink()
    let memberASink = RuntimeTestSafetySink()
    let memberBSink = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 201), safetySink: hostSink)
    let memberA = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 202), safetySink: memberASink)
    let memberB = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 203), safetySink: memberBSink)
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    // 按连接顺序依次分类：成员 A 的 Ethernet、成员 A 的 Wi-Fi、成员 B 的 Ethernet（#638 因果屏障避免回环竞态）
    let classifier = RuntimeSequentialPathClassifier([.ethernet, .wifi, .ethernet])
    guard let hostInfo = try? host.createHost(
        displayName: "Host Multi",
        binding: .loopback,
        port: 0,
        pathClassifier: classifier.classify
    ), let endpoint = hostInfo.endpoint else {
        check(false, "multipath host created")
        return
    }

    guard let joinA = try? memberA.joinMember(
        roomCode: hostInfo.roomCode,
        displayName: "Member Multi",
        endpoint: endpoint,
        binding: .loopback,
        pathKind: .ethernet
    ), joinA.initialPath != nil else {
        check(false, "member A first path attached")
        return
    }
    check(runtimeWait(4) {
        guard let idA = memberA.localMemberID else { return false }
        return host.pathSnapshots(for: idA).contains { $0.link.kind == .ethernet && $0.state == .available }
    }, "member A ethernet path classified and associated before Wi-Fi dials")

    guard let wifiHandle = try? memberA.connectMemberPath(endpoint: endpoint, binding: .loopback, kind: .wifi) else {
        check(false, "member A second TCP path (wifi) attached")
        return
    }
    guard let idA = memberA.localMemberID else {
        check(false, "member A has ID")
        return
    }
    check(runtimeWait(4) {
        let paths = host.pathSnapshots(for: idA)
        return paths.contains { $0.link.kind == .ethernet && $0.state == .available }
            && paths.contains { $0.link.kind == .wifi && $0.state == .available }
    }, "member A has both ethernet and wifi paths simultaneously available")

    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Member Single", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil,
          "member B joins on ethernet")
    check(runtimeWait(4) { memberB.localMemberID != nil }, "member B joined")
    guard let idB = memberB.localMemberID else {
        check(false, "member B has ID")
        return
    }

    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "stations assigned for multipath match")
    check(runtimeWait(3) { memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1 },
          "station sync before match")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready before match")
    check(runtimeWait(3) { Set(host.confirmedState?.readyMembers ?? []) == Set([.host, idA, idB]) },
          "host confirmed all 3 Ready")

    check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "host starts match 1")
    check(runtimeWait(3) {
        memberA.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
            && memberB.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
            && memberA.readOnlySafetySnapshot().localMatchState == "running"
            && memberB.readOnlySafetySnapshot().localMatchState == "running"
    }, "all 3 nodes entered running match 1")

    // 仅断开成员 A 的 Wi-Fi 路径，保留 Ethernet
    check(memberA.dropMemberPath(wifiHandle), "dropped member A wifi path")
    check(runtimeWait(3) {
        let paths = host.pathSnapshots(for: idA)
        return paths.contains { $0.link.kind == .wifi && $0.state == .down }
            && paths.contains { $0.link.kind == .ethernet && $0.state == .available }
    }, "host observes wifi .down while ethernet remains .available")

    // 连续多个心跳周期确认房间与进行中的比赛未中断、无失能、无急停
    for _ in 0..<4 {
        Thread.sleep(forTimeInterval: 0.13)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    check(memberA.localSnapshot?.participatingMatchID == MatchRoomMatchID(rawValue: 1)
          && memberA.readOnlySafetySnapshot().localMatchState == "running"
          && host.readOnlySafetySnapshot().localMatchState == "running"
          && memberB.readOnlySafetySnapshot().localMatchState == "running",
          "dropping one of two paths keeps the match and room alive (mA.match=\(String(describing: memberA.localSnapshot?.participatingMatchID)), mA.safety=\(memberA.readOnlySafetySnapshot().localMatchState), host.safety=\(host.readOnlySafetySnapshot().localMatchState), mB.safety=\(memberB.readOnlySafetySnapshot().localMatchState), host.pathsA=\(host.pathSnapshots(for: idA)), mA.paths=\(memberA.pathSnapshots(for: .host)), mB.paths=\(memberB.pathSnapshots(for: .host)))")
    check(memberASink.disableCallCount == 0 && memberASink.emergencyCallCount == 0
          && hostSink.emergencyCallCount == 0 && memberBSink.emergencyCallCount == 0,
          "single-link drop triggers neither local disable nor E-stop")
    let hostView = host.snapshotView()
    let linksA = hostView.members.first(where: { $0.memberID == idA.rawValue })?.roomLinks ?? []
    check(!hostView.stale && !memberA.snapshotView().stale
          && linksA.contains(where: { $0.kind == "ethernet" && $0.state == "available" })
          && linksA.contains(where: { $0.kind == "wifi" && $0.state == "down" }),
          "P5 view accurately reflects remaining ethernet available and dropped wifi down")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
          "multipath test releases all sockets and threads")
}

// MARK: - 4. 成员 Space 全场急停：本机优先顺序 + 全员 3 节点锁存 + 远端无法复位或强制使能

func roomV2RuntimeSessionSpaceEstopLocalFirstAndNoRemoteResetTests() {
    let hostSink = RuntimeTestSafetySink()
    let memberASink = RuntimeTestSafetySink()
    let memberBSink = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(seed: 301, synchronousTrace: true),
        safetySink: hostSink
    )
    let memberA = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(seed: 302, synchronousTrace: true),
        safetySink: memberASink
    )
    let memberB = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(seed: 303, synchronousTrace: true),
        safetySink: memberBSink
    )
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    let memberATrace = RuntimeTraceRecorder()
    let hostTrace = RuntimeTraceRecorder()
    memberA.onSafetyTrace = { memberATrace.append($0) }
    host.onSafetyTrace = { hostTrace.append($0) }

    guard let hostInfo = try? host.createHost(displayName: "Host EStop", binding: .loopback, port: 0),
          let endpoint = hostInfo.endpoint else {
        check(false, "estop host created")
        return
    }
    check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "Member Origin", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil,
          "member A joined")
    check(runtimeWait(4) { memberA.localMemberID != nil }, "member A received JoinAccept")
    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Member Peer", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil,
          "member B joined")
    check(runtimeWait(4) { memberB.localMemberID != nil }, "member B received JoinAccept")
    guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
        check(false, "both members joined")
        return
    }

    // 即使在未开赛、未分配站位的大厅期，按下 Space 也必须立即全场急停（ADR-0031 全生命周期武装）
    let localResult = memberA.triggerLocalSpaceEstop(scope: .global)
    check(localResult.localLatched && memberASink.estopLatched && memberASink.emergencyCallCount == 1,
          "originating member latches and invokes local safety sink synchronously before returning")
    memberA.flushSafetyQueuesForTest()

    // 验证本机优先顺序：localLatchRecorded -> localSafetySinkStarted -> localSafetySinkCompleted -> transportEnqueueStarted
    let traceA = memberATrace.snapshot
    let idxLatch = traceA.firstIndex { if case .localLatchRecorded = $0 { return true }; return false }
    let idxSinkStart = traceA.firstIndex { if case .localSafetySinkStarted(.roomGlobalEmergency, _) = $0 { return true }; return false }
    let idxSinkDone = traceA.firstIndex { if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }; return false }
    let idxTxStart = traceA.firstIndex { if case .transportEnqueueStarted = $0 { return true }; return false }
    check(idxLatch != nil && idxSinkStart != nil && idxSinkDone != nil && idxTxStart != nil
          && idxLatch! < idxSinkStart! && idxSinkStart! < idxSinkDone! && idxSinkDone! < idxTxStart!,
          "originating member completes local safety latch & disable strictly BEFORE P3 transport enqueue (trace=\(traceA))")

    // 等待真实 TCP 转发令房主与成员 B 全部锁存
    let allThreeLatched = runtimeWait(4) {
        hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched
            && host.readOnlySafetySnapshot().localEmergencyState == "latched"
            && memberB.readOnlySafetySnapshot().localEmergencyState == "latched"
    }
    check(allThreeLatched, "Space E-stop from member A latches ALL 3 nodes over real loopback TCP")
    check(hostSink.emergencyCallCount == 1 && memberASink.emergencyCallCount == 1 && memberBSink.emergencyCallCount == 1,
          "each of the 3 nodes executes local emergency stop exactly once without duplicate fanout")

    // 验证三节点 P5 视图都带有真实事件键
    for (label, session) in [("host", host), ("memberA", memberA), ("memberB", memberB)] {
        let view = session.snapshotView()
        let localEntry = view.members.first(where: { $0.memberID == view.localMemberID })
        check(localEntry?.emergency.state == "latched"
              && localEntry?.emergency.evidence == "localDirect"
              && localEntry?.emergency.originMemberID == idA.rawValue
              && localEntry?.emergency.incidentSequence == "1",
              "\(label) P5 view records local latched state with origin=\(idA.rawValue), seq=1")
    }

    // 远端绝不能复位或强制使能：
    // 1) 发起者成员 A 本机手动复位并上报 notLatched 安全报告，房主与成员 B 仍必须保持锁存！
    check(memberA.resetLocalEstop(), "member A manually resets its own local E-stop")
    check(!memberASink.estopLatched && memberA.readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "member A own latch cleared locally")
    check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
          "member A publishes notLatched safety report")
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 0.06)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    check(hostSink.estopLatched && memberBSink.estopLatched
          && host.readOnlySafetySnapshot().localEmergencyState == "latched"
          && memberB.readOnlySafetySnapshot().localEmergencyState == "latched",
          "remote manual reset and notLatched safety report NEVER clear host or peer E-stop latch")

    // 2) 房主本机手动复位并下发站位更新，成员 B 仍必须保持锁存、不能 Ready、不能通过使能门禁！
    check(host.resetLocalEstop(), "host manually resets its own local E-stop")
    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "host assigns stations after host local reset")
    check(runtimeWait(3) { memberB.localSnapshot?.station == .blue1 },
          "member B receives station while latched (mB.station=\(String(describing: memberB.localSnapshot?.station)), mB.presence=\(String(describing: memberB.localSnapshot?.presence)), host.pathsB=\(host.pathSnapshots(for: idB)), host.rev=\(String(describing: host.confirmedState?.revision)), mB.rev=\(String(describing: memberB.confirmedState?.revision)))")
    check(memberBSink.estopLatched && memberB.readOnlySafetySnapshot().localEmergencyState == "latched",
          "host local reset and station updates NEVER unlock member B")
    check(!memberB.setReady(true) && !memberB.readOnlySafetySnapshot().canEnableLocalRobot
          && memberB.safetyAdapter.evaluateLocalEnableGate() != .allow,
          "latched member B refuses Ready and local enable gate (no remote force-enable)")

    // 3) 成员 B 本机显式人工复位后恢复，且房主发起新的急停事件能再次锁存全部 3 节点
    check(memberB.resetLocalEstop(), "member B manually resets its own local E-stop")
    check(!memberBSink.estopLatched && memberB.readOnlySafetySnapshot().localEmergencyState == "notLatched",
          "member B cleared after explicit local manual reset")

    _ = host.triggerLocalSpaceEstop(scope: .foreground)
    host.flushSafetyQueuesForTest()
    check(runtimeWait(4) {
        hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched
    }, "new host Space E-stop re-latches all 3 nodes after manual resets (h=\(hostSink.estopLatched), a=\(memberASink.estopLatched), b=\(memberBSink.estopLatched), hSafety=\(host.readOnlySafetySnapshot().sessionStage), bSafety=\(memberB.readOnlySafetySnapshot().sessionStage))")

    // 核实房主轨迹里也记录了本机先落点后传输
    let hTrace = hostTrace.snapshot
    check(hTrace.contains { if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }; return false },
          "host trace confirms local emergency actuation completed")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
          "Space E-stop test releases all sockets and threads")

    // Issue #688 确定性回归：连通成员处于 .unknown presence 时房主 Space 急停仍必须扇出 + 离线/移除负向守卫
    roomV2RuntimeSessionUnknownPresenceEstopRelayAndOfflineNegativeTests()
}

private func roomV2RuntimeSessionUnknownPresenceEstopRelayAndOfflineNegativeTests() {
    let monoClock = RuntimeTestClock(start: 200.0)
    let wallClock = RuntimeTestWallClock(start: 1_767_230_000.0)
    let hostSink = RuntimeTestSafetySink()
    let memberASink = RuntimeTestSafetySink()
    let memberBSink = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(
            seed: 351,
            clock: monoClock,
            wallClockNow: { wallClock.now() },
            dispatchMode: .asyncBackground,
            synchronousTrace: true
        ),
        safetySink: hostSink
    )
    let memberA = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(
            seed: 352,
            clock: monoClock,
            wallClockNow: { wallClock.now() },
            dispatchMode: .asyncBackground,
            synchronousTrace: true
        ),
        safetySink: memberASink
    )
    let memberB = RoomV2RuntimeSession(
        configuration: runtimeLoopbackConfig(
            seed: 353,
            clock: monoClock,
            wallClockNow: { wallClock.now() },
            dispatchMode: .asyncBackground,
            synchronousTrace: true
        ),
        safetySink: memberBSink
    )
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    let hostTrace = RuntimeTraceRecorder()
    host.onSafetyTrace = { hostTrace.append($0) }

    guard let hostInfo = try? host.createHost(displayName: "Det Host", startTransport: false) else {
        check(false, "deterministic unknown-presence host created")
        return
    }
    check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "Det Member A", endpoint: nil)) != nil,
          "deterministic member A created")
    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Det Member B", endpoint: nil)) != nil,
          "deterministic member B created")

    let hostConnA = RuntimeMemoryLinkConnection()
    let memberConnA = RuntimeMemoryLinkConnection()
    hostConnA.peer = memberConnA
    memberConnA.peer = hostConnA

    let hostConnB = RuntimeMemoryLinkConnection()
    let memberConnB = RuntimeMemoryLinkConnection()
    hostConnB.peer = memberConnB
    memberConnB.peer = hostConnB

    check((try? host.attachHostLink(hostConnA, kind: .ethernet, instanceID: 1, at: monoClock.now())) != nil
          && (try? memberA.attachMemberLink(memberConnA, kind: .ethernet, instanceID: 1, at: monoClock.now())) != nil,
          "deterministic member A attached")
    check((try? host.attachHostLink(hostConnB, kind: .ethernet, instanceID: 2, at: monoClock.now())) != nil
          && (try? memberB.attachMemberLink(memberConnB, kind: .ethernet, instanceID: 1, at: monoClock.now())) != nil,
          "deterministic member B attached")

    guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
        check(false, "deterministic members obtained IDs")
        return
    }

    // 1) 建立稳定 .online 基线：分配站位、全员 Ready、上报安全报告、推进两轮心跳确认修订号一致
    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "deterministic stations assigned")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true),
          "deterministic all 3 Ready")
    check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet)
          && memberB.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
          "deterministic members publish safety reports")
    for _ in 0..<2 {
        monoClock.advance(by: 0.15)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    let baselineProj = host.snapshotProjection()
    check(baselineProj.hostFresh && !baselineProj.view.stale
          && baselineProj.view.members.allSatisfy { $0.presence.state == "online" && $0.ready },
          "deterministic baseline has all 3 nodes .online and Ready")

    // 2) 确定性复现 Issue #688：
    //    扣留房主下发的 station 更新帧（保持 TCP 链路完全存活且不关闭），
    //    随后让成员 A 与成员 B 发送携带旧修订号的新鲜心跳，使房主将两者 presence 精确置为 .unknown。
    hostConnA.shouldDeliverFrame = { _ in false }
    hostConnB.shouldDeliverFrame = { _ in false }
    check(host.assignStation(.red3, for: idA), "host bumps revision via station reassignment while updates are in flight")
    check(hostConnA.heldFrameCount >= 1 && hostConnB.heldFrameCount >= 1,
          "station update frames deterministically held in flight (a=\(hostConnA.heldFrameCount), b=\(hostConnB.heldFrameCount))")

    // 放开后续帧投递（暂不冲刷旧 station 帧，确保急停帧走真实存活链路，同时成员仍未确认新修订号）
    hostConnA.shouldDeliverFrame = nil
    hostConnB.shouldDeliverFrame = nil

    monoClock.advance(by: 0.15)
    memberA.poll()
    memberB.poll()

    // 3) 断言 .unknown 前置态与 P5 诚实降级不变量（#611 / #583）：
    //    - 两个成员在房主侧均为 .unknown，且底层 .ethernet 路径仍为 .available；
    //    - P5 投影绝不把 .unknown 成员伪报为 online/fresh/ready，并如实将旧安全报告标记为 stale；
    //    - updatedAtMs 仍严格取自墙钟而非单调时钟。
    let unknownProj = host.snapshotProjection()
    let unknownA = unknownProj.view.members.first(where: { $0.memberID == idA.rawValue })
    let unknownB = unknownProj.view.members.first(where: { $0.memberID == idB.rawValue })
    check(unknownA?.presence.state == "unknown" && unknownB?.presence.state == "unknown"
          && unknownProj.diagnostics.contains(.presenceUnconfirmed(idA))
          && unknownProj.diagnostics.contains(.presenceUnconfirmed(idB)),
          "host deterministically observes BOTH connected peers in .unknown presence (a=\(unknownA?.presence.state ?? "nil"), b=\(unknownB?.presence.state ?? "nil"))")
    check(unknownA?.ready == false && unknownB?.ready == false,
          "P5 projection clears displayed Ready for .unknown-presence peers (#611)")
    check(unknownA?.robot.stale == true && unknownA?.emergency.stale == true
          && unknownProj.diagnostics.contains(.peerReportExpired(idA))
          && unknownProj.diagnostics.contains(.peerReportExpired(idB)),
          "P5 projection marks peer safety reports stale while presence is .unknown")
    check(unknownProj.view.updatedAtMs == "1767230000000",
          "P5 updatedAtMs remains strictly bound to wall clock (#583)")
    check(host.pathSnapshots(for: idA).contains(where: { $0.state == .available })
          && host.pathSnapshots(for: idB).contains(where: { $0.state == .available }),
          "both .unknown peers still hold live .available transport paths")

    // 4) 核心安全回归断言：在全部连通成员都处于 .unknown presence 的瞬间，房主按下 Space 全场急停！
    //    必须先本机锁存，再向 [idA, idB] 扇出 .relayToMembers，令所有连通成员立刻锁存，且无远程复位。
    let hostEstopRes = host.triggerLocalSpaceEstop(scope: .global)
    host.flushSafetyQueuesForTest()
    if case .relayToMembers(let incident, let targets) = hostEstopRes.outbound {
        check(incident.originMemberID == .host && targets == [idA, idB],
              "host Space E-stop emits .relayToMembers for ALL live .unknown-presence peers (targets=\(targets.map(\.rawValue)))")
    } else {
        check(false,
              "host Space E-stop MUST NOT skip .relayToMembers when connected peers are in .unknown presence (outbound=\(String(describing: hostEstopRes.outbound)))")
    }
    check(hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched
          && memberA.readOnlySafetySnapshot().localEmergencyState == "latched"
          && memberB.readOnlySafetySnapshot().localEmergencyState == "latched"
          && memberA.readOnlySafetySnapshot().activeLatchOriginMemberID == MatchRoomMemberID.host.rawValue
          && memberB.readOnlySafetySnapshot().activeLatchOriginMemberID == MatchRoomMemberID.host.rawValue,
          "ALL connected .unknown-presence members receive Space E-stop and latch locally (h=\(hostSink.estopLatched), a=\(memberASink.estopLatched), b=\(memberBSink.estopLatched))")

    let trace = hostTrace.snapshot
    let idxLatch = trace.firstIndex { if case .localLatchRecorded = $0 { return true }; return false }
    let idxSinkStart = trace.firstIndex { if case .localSafetySinkStarted(.roomGlobalEmergency, _) = $0 { return true }; return false }
    let idxSinkDone = trace.firstIndex { if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }; return false }
    let idxTxStart = trace.firstIndex { if case .transportEnqueueStarted = $0 { return true }; return false }
    check(idxLatch != nil && idxSinkStart != nil && idxSinkDone != nil && idxTxStart != nil
          && idxLatch! < idxSinkStart! && idxSinkStart! < idxSinkDone! && idxSinkDone! < idxTxStart!,
          "host Space E-stop preserves strict local-first ordering before relay fan-out")

    // 房主本机复位绝不能解锁成员 A/B
    check(host.resetLocalEstop(), "host manually resets local E-stop")
    check(!hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched,
          "host local reset NEVER unlocks members latched during .unknown presence")

    // 5) 成员侧房主 presence == .unknown（#611 展示清 Ready + 仍能接收房主 Space 急停）
    hostConnA.flushHeldFrames()
    hostConnB.flushHeldFrames()
    check(memberA.resetLocalEstop() && memberB.resetLocalEstop(), "members manually reset local E-stop")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready again after reset")
    for _ in 0..<2 {
        monoClock.advance(by: 0.15)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    check(memberA.snapshotProjection().hostFresh && memberA.snapshotView().members.allSatisfy(\.ready),
          "member A sees fresh host and all Ready before member-side .unknown check")

    // 仅扣留发给成员 A 的 .station 帧，放行后续房主新修订号心跳，使成员 A 将房主标记为 .unknown
    hostConnA.shouldDeliverFrame = { data in
        if case .success(.ordinary(let msg)) = MatchRoomMultilinkCodec.decode(data), msg.kind == .station {
            return false
        }
        return true
    }
    check(host.assignStation(.blue2, for: idB), "host bumps revision for member B while member A .station frame is held")
    monoClock.advance(by: 0.15)
    host.poll()

    let memberAUnknownProj = memberA.snapshotProjection()
    check(!memberAUnknownProj.hostFresh && memberAUnknownProj.view.stale
          && memberAUnknownProj.diagnostics.contains(.hostPresenceUnconfirmed)
          && memberAUnknownProj.view.members.allSatisfy { !$0.ready },
          "member-side .unknown host marks P5 stale and clears displayed Ready for ALL members (#611)")

    hostConnA.shouldDeliverFrame = nil
    _ = host.triggerLocalSpaceEstop(scope: .global)
    host.flushSafetyQueuesForTest()
    check(hostSink.estopLatched && memberASink.estopLatched && memberBSink.estopLatched,
          "member A still latches Host Space E-stop while viewing host presence as .unknown")

    // 6) 负向回归：真正 .offline 的成员与被移除的成员绝不能被伪装在线，也不应进入急停转发目标或被误报为 fresh
    hostConnA.flushHeldFrames()
    check(host.resetLocalEstop() && memberA.resetLocalEstop() && memberB.resetLocalEstop(),
          "all 3 reset before offline/removed negative checks")
    for _ in 0..<2 {
        monoClock.advance(by: 0.15)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    check(memberB.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
          "member B publishes fresh notLatched safety report before disconnecting")
    check(host.safetyAdapter.peerV2EmergencyInput(for: idB).state == .notLatched,
          "host safetyAdapter observes member B notLatched while online")

    // 6a) 成员 B 全部链路断开 -> .offline
    memberB.dropAllMemberPaths()
    monoClock.advance(by: 0.15)
    host.poll(force: true)
    memberA.poll(force: true)

    let offlineBProj = host.snapshotProjection()
    let offlineBView = offlineBProj.view.members.first(where: { $0.memberID == idB.rawValue })
    check(offlineBView?.presence.state == "offline" && offlineBView?.ready == false
          && offlineBView?.robot.stale == true && offlineBView?.emergency.stale == true
          && offlineBProj.diagnostics.contains(where: {
              if case .peerOffline(idB, _) = $0 { return true }
              return false
          }),
          "genuinely disconnected member B is honestly reported .offline / not-ready / stale in P5")
    let offlineBEmergencyInput = host.safetyAdapter.peerV2EmergencyInput(for: idB)
    check(offlineBEmergencyInput.state == .unknown
          && offlineBEmergencyInput.updatedAtMs == nil
          && offlineBEmergencyInput.lastKnownState == nil,
          "offline notLatched peer degrades to unknown/unavailable in safetyAdapter.peerV2EmergencyInput")

    let relayExcludingOffline = host.triggerLocalSpaceEstop(scope: .foreground)
    host.flushSafetyQueuesForTest()
    if case .relayToMembers(_, let targets) = relayExcludingOffline.outbound {
        check(targets == [idA], "host Space E-stop relays ONLY to live connected [idA], excluding offline idB (targets=\(targets.map(\.rawValue)))")
    } else {
        check(false, "host Space E-stop should still relay to live idA while idB is offline")
    }
    check(memberASink.estopLatched && !memberBSink.estopLatched,
          "live idA latches while disconnected idB does not receive frames")

    // 6b) 已锁存成员 A 上报 latched 后断链 -> peerV2EmergencyInput 退化为 unknown + lastKnownState=.latched（stale），绝不伪报新鲜态
    check(memberA.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
          "latched member A publishes safety report before disconnecting")
    check(host.safetyAdapter.peerV2EmergencyInput(for: idA).state == .latched,
          "host observes member A latched before disconnect")
    check(host.resetLocalEstop() && memberA.resetLocalEstop(), "host and member A reset before member A disconnects")
    // 保留 memberA 在 host.safetyAdapter 里的 latched 报告（未重发 notLatched），再断开成员 A 全部链路
    memberA.dropAllMemberPaths()
    monoClock.advance(by: 0.15)
    host.poll(force: true)

    let offlineAEmergencyInput = host.safetyAdapter.peerV2EmergencyInput(for: idA)
    check(offlineAEmergencyInput.state == .unknown && offlineAEmergencyInput.lastKnownState == .latched,
          "disconnected previously-latched peer degrades honestly to unknown + lastKnownState=.latched")
    let bothOfflineProj = host.snapshotProjection()
    check(bothOfflineProj.view.members.first(where: { $0.memberID == idA.rawValue })?.presence.state == "offline"
          && bothOfflineProj.view.members.first(where: { $0.memberID == idA.rawValue })?.ready == false,
          "P5 reports disconnected member A as .offline and not Ready")

    // 全员离线时房主按下 Space：本机仍同步锁存，且不伪造任何在线转发目标
    let allOfflineRes = host.triggerLocalSpaceEstop(scope: .global)
    host.flushSafetyQueuesForTest()
    check(allOfflineRes.localLatched && hostSink.estopLatched && allOfflineRes.outbound == nil,
          "host Space E-stop with all peers offline latches locally and emits no fake relay targets")

    // 6c) 离线期间房主触发过的新急停事件，在成员 A 重连（rejoin）后必须补送令成员 A 锁存
    let hostConnA2 = RuntimeMemoryLinkConnection()
    let memberConnA2 = RuntimeMemoryLinkConnection()
    hostConnA2.peer = memberConnA2
    memberConnA2.peer = hostConnA2
    check((try? host.attachHostLink(hostConnA2, kind: .ethernet, instanceID: 3, at: monoClock.now())) != nil
          && (try? memberA.attachMemberLink(memberConnA2, kind: .ethernet, instanceID: 2, at: monoClock.now())) != nil,
          "member A reconnects over new link instance")
    host.flushSafetyQueuesForTest()
    check(memberASink.estopLatched && memberA.readOnlySafetySnapshot().localEmergencyState == "latched",
          "rejoining member A receives retained Host Space E-stop triggered while all peers were offline")

    // 6d) 房主移除成员 B：不再出现在 P5 与安全适配层，也不进入后续急停转发目标
    host.removePeer(idB)
    let afterRemoveProj = host.snapshotProjection()
    check(!afterRemoveProj.view.members.contains(where: { $0.memberID == idB.rawValue }),
          "removed member B no longer appears in host P5 projection")
    let removedBEmergency = host.safetyAdapter.peerV2EmergencyInput(for: idB)
    check(removedBEmergency.state == .unknown && removedBEmergency.updatedAtMs == nil && removedBEmergency.lastKnownState == nil,
          "removed member B has no stale/faked safetyAdapter peer emergency entry")

    check(host.resetLocalEstop() && memberA.resetLocalEstop(), "reset host and member A after rejoin")
    let afterRemoveEstop = host.triggerLocalSpaceEstop(scope: .foreground)
    host.flushSafetyQueuesForTest()
    if case .relayToMembers(_, let targets) = afterRemoveEstop.outbound {
        check(targets == [idA], "after removePeer(idB), host Space E-stop targets only live [idA] (targets=\(targets.map(\.rawValue)))")
    } else {
        check(false, "host Space E-stop should relay to reconnected live idA after removing idB")
    }
    check(memberASink.estopLatched, "reconnected member A latches on subsequent host Space E-stop")
}

// MARK: - 5. Return（本机失能）与房主中止本局（host-abort）绝不升级为全场急停

func roomV2RuntimeSessionReturnAndHostAbortNoEstopTests() {
    let hostSink = RuntimeTestSafetySink()
    let memberASink = RuntimeTestSafetySink()
    let memberBSink = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 401), safetySink: hostSink)
    let memberA = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 402), safetySink: memberASink)
    let memberB = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 403), safetySink: memberBSink)
    defer {
        memberB.stop()
        memberA.stop()
        host.stop()
    }

    guard let hostInfo = try? host.createHost(displayName: "Host Disable", binding: .loopback, port: 0),
          let endpoint = hostInfo.endpoint else {
        check(false, "host created")
        return
    }
    check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "Member A", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
          && runtimeWait(4) { memberA.localMemberID != nil },
          "member A joined")
    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Member B", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
          && runtimeWait(4) { memberB.localMemberID != nil },
          "member B joined")
    guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
        check(false, "member IDs ready")
        return
    }

    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "stations assigned")
    check(runtimeWait(3) { memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1 },
          "stations synced")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready")
    check(runtimeWait(3) { Set(host.confirmedState?.readyMembers ?? []) == Set([.host, idA, idB]) },
          "host confirmed Ready")
    check(host.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "match started")
    check(runtimeWait(3) {
        memberA.readOnlySafetySnapshot().localMatchState == "running"
            && memberB.readOnlySafetySnapshot().localMatchState == "running"
    }, "all 3 running match 1")

    // A) 成员 A 按下 Return：仅本机失能并中止本机局次，绝不锁存急停，绝不发全场急停
    memberA.triggerLocalReturnDisable(scope: .foreground)
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 0.06)
        host.poll()
        memberA.poll()
        memberB.poll()
    }
    let snapA = memberA.readOnlySafetySnapshot()
    check(memberASink.disableCallCount == 1 && memberASink.emergencyCallCount == 0 && !memberASink.estopLatched
          && snapA.localEmergencyState == "notLatched"
          && snapA.stopSemantics.localDisableActive
          && !snapA.stopSemantics.roomGlobalEmergencyLatched
          && snapA.localMatchState == "aborted",
          "Return disable stops member A locally without latching E-stop")
    check(hostSink.emergencyCallCount == 0 && !hostSink.estopLatched
          && memberBSink.emergencyCallCount == 0 && !memberBSink.estopLatched
          && host.readOnlySafetySnapshot().localMatchState == "running"
          && memberB.readOnlySafetySnapshot().localMatchState == "running",
          "member A Return disable NEVER triggers room-wide E-stop or aborts other nodes (hMatch=\(host.readOnlySafetySnapshot().localMatchState), bMatch=\(memberB.readOnlySafetySnapshot().localMatchState), bStop=\(String(describing: memberB.readOnlySafetySnapshot().stopSemantics.lastStopSemantic)), bDetail=\(String(describing: memberB.readOnlySafetySnapshot().stopSemantics.lastStopDetail)))")

    // B) 房主中止本局（host-abort）：通知全员中止本局并失能，绝不升级为全场急停
    check(host.abortMatch(), "host aborts active match")
    check(runtimeWait(3) {
        memberB.confirmedState?.phase == .finished
            && memberB.readOnlySafetySnapshot().localMatchState == "aborted"
    }, "member B receives host-abort and enters aborted match state")

    let hostSnap = host.readOnlySafetySnapshot()
    let snapB = memberB.readOnlySafetySnapshot()
    check(hostSink.emergencyCallCount == 0 && !hostSink.estopLatched
          && memberASink.emergencyCallCount == 0 && !memberASink.estopLatched
          && memberBSink.emergencyCallCount == 0 && !memberBSink.estopLatched,
          "host-abort NEVER latches E-stop on any node")
    check(hostSnap.stopSemantics.hostAbortedMatchActive && !hostSnap.stopSemantics.roomGlobalEmergencyLatched
          && snapB.stopSemantics.hostAbortedMatchActive && !snapB.stopSemantics.roomGlobalEmergencyLatched
          && hostSink.recordedDisableSemantics.contains(.hostAbortedMatch)
          && memberBSink.recordedDisableSemantics.contains(.hostAbortedMatch),
          "host-abort keeps distinct hostAbortedMatch stop semantic without roomGlobalEmergency")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
          "Return & host-abort test releases all sockets and threads")
}

// MARK: - 6. 房主断联/过期只读清零展示 Ready（#611）与单调钟/墙钟严格分离（#583）

func roomV2RuntimeSessionHostLossClearsDisplayedReadyAndClocksTests() {
    // Part A：真实回环 TCP 下房主断开，成员视图 stale=true 且全部展示 Ready=false，不伪造急停
    do {
        let hostSink = RuntimeTestSafetySink()
        let memberASink = RuntimeTestSafetySink()
        let memberBSink = RuntimeTestSafetySink()

        let host = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 501), safetySink: hostSink)
        let memberA = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 502), safetySink: memberASink)
        let memberB = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 503), safetySink: memberBSink)
        defer {
            memberB.stop()
            memberA.stop()
            host.stop()
        }

        guard let hostInfo = try? host.createHost(displayName: "Host Drop", binding: .loopback, port: 0),
              let endpoint = hostInfo.endpoint else {
            check(false, "host created for disconnect test")
            return
        }
        check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "Member A", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
              && runtimeWait(4) { memberA.localMemberID != nil },
              "member A joined for host-loss test")
        check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "Member B", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
              && runtimeWait(4) { memberB.localMemberID != nil },
              "member B joined for host-loss test")
        guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else { return }

        check(host.assignStation(.red1, for: .host)
              && host.assignStation(.red2, for: idA)
              && host.assignStation(.blue1, for: idB),
              "stations assigned before host disconnect")
        check(runtimeWait(3) { memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1 },
              "stations synced before host disconnect")
        check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "all 3 Ready before host disconnect")
        check(runtimeWait(3) {
            memberA.snapshotView().members.allSatisfy(\.ready)
                && memberB.snapshotView().members.allSatisfy(\.ready)
                && !memberA.snapshotView().stale
                && !memberB.snapshotView().stale
        }, "both members display all 3 Ready while host is alive")

        // 房主断开
        host.stop()

        check(runtimeWait(4, poll: {
            memberA.poll()
            memberB.poll()
        }) {
            !memberA.snapshotProjection().hostFresh && !memberB.snapshotProjection().hostFresh
        }, "both members observe host unreachable after host.stop()")

        for (label, member, sink) in [("memberA", memberA, memberASink), ("memberB", memberB, memberBSink)] {
            let proj = member.snapshotProjection()
            check(!proj.hostFresh && proj.view.stale, "\(label) view marked stale on host disconnect")
            check(proj.view.members.count == 3 && proj.view.members.allSatisfy { !$0.ready },
                  "\(label) clears displayed Ready for ALL members on host disconnect (#611)")
            check(Set(member.confirmedState?.readyMembers ?? []) == Set([.host, idA, idB]),
                  "\(label) read-only projection preserves underlying confirmedState.readyMembers unmutated")
            check(member.readOnlySafetySnapshot().localEmergencyState == "notLatched" && sink.emergencyCallCount == 0,
                  "\(label) host disconnect is roomLinkLoss and NEVER fabricates E-stop")
        }

        memberB.stop()
        memberA.stop()
        check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
              "host-loss TCP test releases all resources")
    }

    // Part B：可控单调钟与可控墙钟分离验证（#583）+ 未调用 poll 的只读过期清 Ready（#611）
    do {
        let monoClock = RuntimeTestClock(start: 100.0)
        let wallClock = RuntimeTestWallClock(start: 1_767_225_600.0)
        let hostSink = RuntimeTestSafetySink()
        let memberSink = RuntimeTestSafetySink()

        let host = RoomV2RuntimeSession(
            configuration: runtimeLoopbackConfig(seed: 511, clock: monoClock, wallClockNow: { wallClock.now() }),
            safetySink: hostSink
        )
        let member = RoomV2RuntimeSession(
            configuration: runtimeLoopbackConfig(seed: 512, clock: monoClock, wallClockNow: { wallClock.now() }),
            safetySink: memberSink
        )
        defer {
            member.stop()
            host.stop()
        }

        guard let info = try? host.createHost(displayName: "Clock Host", startTransport: false) else {
            check(false, "in-memory host created")
            return
        }
        check((try? member.joinMember(roomCode: info.roomCode, displayName: "Clock Member", endpoint: nil)) != nil,
              "in-memory member created")

        let hostConn = RuntimeMemoryLinkConnection()
        let memberConn = RuntimeMemoryLinkConnection()
        hostConn.peer = memberConn
        memberConn.peer = hostConn
        check((try? host.attachHostLink(hostConn, kind: .ethernet, instanceID: 1, at: monoClock.now())) != nil,
              "host in-memory link attached")
        check((try? member.attachMemberLink(memberConn, kind: .ethernet, instanceID: 1, at: monoClock.now())) != nil,
              "member in-memory link attached")
        check(member.localMemberID == MatchRoomMemberID(rawValue: 2), "member joined over injected link")

        check(host.assignStation(.red1, for: .host) && host.assignStation(.red2, for: MatchRoomMemberID(rawValue: 2)),
              "stations assigned over injected link")
        check(host.setReady(true) && member.setReady(true), "both Ready over injected link")
        monoClock.advance(by: 0.15)
        host.poll()
        member.poll()
        monoClock.advance(by: 0.15)
        host.poll()
        member.poll()

        let freshProj = member.snapshotProjection()
        check(freshProj.hostFresh && !freshProj.view.stale
              && freshProj.view.updatedAtMs == "1767225600000"
              && freshProj.view.members.allSatisfy(\.ready),
              "fresh projection emits wallClock updatedAtMs and Ready=true")

        // 1) 墙钟大幅倒退或变为 NaN，绝不影响单调在线性，也绝不把单调时钟 100.24 冒充为 updatedAtMs（#583）
        wallClock.set(1_767_200_000.0)
        let jumpedBackProj = member.snapshotProjection()
        check(jumpedBackProj.hostFresh && !jumpedBackProj.view.stale
              && jumpedBackProj.view.updatedAtMs == "1767200000000",
              "wall-clock backward jump does not affect monotonic liveness (#583)")

        wallClock.set(.nan)
        let nanWallProj = member.snapshotProjection()
        check(nanWallProj.hostFresh && !nanWallProj.view.stale
              && nanWallProj.view.updatedAtMs == nil
              && nanWallProj.diagnostics.contains(.wallClockUnavailable),
              "invalid wall clock produces nil updatedAtMs instead of leaking monotonic clock (#583)")

        // 2) 仅推进单调钟越过 peerTimeout 且【不调用 poll】：只读投影立即清除展示 Ready，且底层状态零修改（#611）
        wallClock.set(1_767_225_650.0)
        monoClock.advance(by: 5.0)
        check(member.localSnapshot?.isReady == true && member.confirmedState?.readyMembers.count == 2,
              "before read-only projection without poll, underlying localSnapshot.isReady is still true")

        let stalePrePollProj = member.snapshotProjection()
        check(!stalePrePollProj.hostFresh && stalePrePollProj.view.stale
              && stalePrePollProj.view.updatedAtMs == "1767225650000"
              && stalePrePollProj.view.members.allSatisfy { !$0.ready },
              "pre-poll stale projection clears displayed Ready for all members (#611)")
        check(member.localSnapshot?.isReady == true && member.confirmedState?.readyMembers.count == 2,
              "read-only snapshotProjection() does NOT mutate underlying localSnapshot or confirmedState (#611)")
    }
}

// MARK: - 7. 真实回环会话自动采集并导出 P7 证据包 + room_p7.py validate 校验

func roomV2RuntimeSessionLiveP7ExportAndValidateTests() {
    let runID = "v2-runtime-live-p7-01"
    let appVersion = "0.2.1-v2runtime"
    let commitSHA = "c0ffee1234c0ffee1234c0ffee1234c0ffee1234"
    let stamp = "2026-01-01T00:00:00Z"
    let platform = RoomP7PlatformInfo.current()

    func makeMeta(label: String, role: RoomP7DeviceRole, memberID: Int) -> RoomP7DeviceMetadata {
        RoomP7DeviceMetadata(
            testRunID: runID,
            label: label,
            kind: .ds,
            role: role,
            memberID: memberID,
            platform: platform,
            app: RoomP7AppBuildInfo(version: appVersion, commitSHA: commitSHA),
            bluetoothRole: role == .host ? .peripheral : .central,
            interfaces: RoomP7Interfaces(ethernet: true, wifi: true, bluetooth: true),
            clock: RoomP7ClockInfo(
                domain: RoomP7Format.defaultClockDomain,
                probeDomain: RoomP7Format.defaultClockDomain,
                pausesDuringSleep: true
            ),
            synthetic: true,
            capturedAt: stamp
        )
    }

    guard let expHost = try? RoomP7EvidenceExporter(device: makeMeta(label: "D1", role: .host, memberID: 1)),
          let expA = try? RoomP7EvidenceExporter(device: makeMeta(label: "D2", role: .member, memberID: 2)),
          let expB = try? RoomP7EvidenceExporter(device: makeMeta(label: "D3", role: .member, memberID: 3)) else {
        check(false, "P7 exporters initialized for live 3-node session")
        return
    }

    _ = expHost.beginScenario("A01", instance: 1)
    _ = expA.beginScenario("A01", instance: 1)
    _ = expB.beginScenario("A01", instance: 1)

    let hostSink = RuntimeTestSafetySink()
    let sinkA = RuntimeTestSafetySink()
    let sinkB = RuntimeTestSafetySink()

    let host = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 601), safetySink: hostSink, p7Exporter: expHost)
    let memberA = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 602), safetySink: sinkA, p7Exporter: expA)
    let memberB = RoomV2RuntimeSession(configuration: runtimeLoopbackConfig(seed: 603), safetySink: sinkB, p7Exporter: expB)

    let classifier = RuntimeSequentialPathClassifier([.ethernet, .wifi, .ethernet])
    guard let hostInfo = try? host.createHost(
        displayName: "P7 Host",
        binding: .loopback,
        port: 0,
        pathClassifier: classifier.classify
    ), let endpoint = hostInfo.endpoint else {
        check(false, "P7 live host created")
        host.stop()
        return
    }

    check((try? memberA.joinMember(roomCode: hostInfo.roomCode, displayName: "P7 Member A", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
          && runtimeWait(4) {
              guard let idA = memberA.localMemberID else { return false }
              return host.pathSnapshots(for: idA).contains { $0.link.kind == .ethernet && $0.state == .available }
          },
          "P7 live member A ethernet joined")
    let wifiHandle = try? memberA.connectMemberPath(endpoint: endpoint, binding: .loopback, kind: .wifi)
    check(wifiHandle != nil && runtimeWait(4) {
        guard let idA = memberA.localMemberID else { return false }
        return host.pathSnapshots(for: idA).contains { $0.link.kind == .wifi && $0.state == .available }
    }, "P7 live member A wifi path joined")

    check((try? memberB.joinMember(roomCode: hostInfo.roomCode, displayName: "P7 Member B", endpoint: endpoint, binding: .loopback, pathKind: .ethernet)) != nil
          && runtimeWait(4) { memberB.localMemberID != nil },
          "P7 live member B joined")

    guard let idA = memberA.localMemberID, let idB = memberB.localMemberID else {
        memberB.stop(); memberA.stop(); host.stop()
        check(false, "P7 live member IDs assigned")
        return
    }

    // 站位、Ready、心跳往返、单路断开、Return 失能、Space 全场急停、本机手动复位
    check(host.assignStation(.red1, for: .host)
          && host.assignStation(.red2, for: idA)
          && host.assignStation(.blue1, for: idB),
          "P7 live stations assigned")
    check(runtimeWait(3) { memberA.localSnapshot?.station == .red2 && memberB.localSnapshot?.station == .blue1 },
          "P7 live stations received")
    check(host.setReady(true) && memberA.setReady(true) && memberB.setReady(true), "P7 live Ready set")
    check(runtimeWait(3) {
        let expected: Set<MatchRoomMemberID> = [.host, idA, idB]
        return Set(host.confirmedState?.readyMembers ?? []) == expected
            && Set(memberA.confirmedState?.readyMembers ?? []) == expected
            && Set(memberB.confirmedState?.readyMembers ?? []) == expected
    }, "P7 live Ready confirmed")

    // 推进多个心跳周期，确保真实 heartbeat tx/rx 入账
    for _ in 0..<3 {
        host.poll(force: true)
        memberA.poll(force: true)
        memberB.poll(force: true)
        Thread.sleep(forTimeInterval: 0.08)
    }

    if let wifiHandle {
        check(memberA.dropMemberPath(wifiHandle), "P7 live wifi link dropped")
        _ = runtimeWait(2) { host.pathSnapshots(for: idA).contains { $0.link.kind == .wifi && $0.state == .down } }
    }

    memberB.triggerLocalReturnDisable(scope: .foreground)
    _ = memberA.triggerLocalSpaceEstop(scope: .global)
    memberA.flushSafetyQueuesForTest()
    check(runtimeWait(4) { hostSink.estopLatched && sinkA.estopLatched && sinkB.estopLatched },
          "P7 live Space E-stop latched all 3 nodes (h=\(hostSink.estopLatched), a=\(sinkA.estopLatched), b=\(sinkB.estopLatched), hStage=\(host.readOnlySafetySnapshot().sessionStage), aStage=\(memberA.readOnlySafetySnapshot().sessionStage), bStage=\(memberB.readOnlySafetySnapshot().sessionStage), hostPathsA=\(host.pathSnapshots(for: idA)), hostPathsB=\(host.pathSnapshots(for: idB)))")
    check(memberA.resetLocalEstop(), "P7 live manual local reset recorded")

    memberB.stop()
    memberA.stop()
    host.stop()
    check(runtimeWait(4) { host.transportResourcesIdle && memberA.transportResourcesIdle && memberB.transportResourcesIdle },
          "P7 live session released all sockets and threads")

    _ = expHost.endScenario("A01", instance: 1)
    _ = expA.endScenario("A01", instance: 1)
    _ = expB.endScenario("A01", instance: 1)

    let fm = FileManager.default
    let workRoot = fm.temporaryDirectory.appendingPathComponent("v2-runtime-p7-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? fm.removeItem(at: workRoot) }
    try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

    let exportsDir = workRoot.appendingPathComponent("exports", isDirectory: true)
    let dirD1 = exportsDir.appendingPathComponent("D1", isDirectory: true)
    let dirD2 = exportsDir.appendingPathComponent("D2", isDirectory: true)
    let dirD3 = exportsDir.appendingPathComponent("D3", isDirectory: true)

    guard let res1 = try? host.exportP7Bundle(to: dirD1, overwrite: false, writtenAt: stamp),
          let res2 = try? memberA.exportP7Bundle(to: dirD2, overwrite: false, writtenAt: stamp),
          let res3 = try? memberB.exportP7Bundle(to: dirD3, overwrite: false, writtenAt: stamp) else {
        check(false, "exportP7Bundle succeeded for all 3 live sessions")
        return
    }
    check(res1.lineCount > 0 && res2.lineCount > 0 && res3.lineCount > 0
          && !res1.truncated && !res2.truncated && !res3.truncated
          && res1.clockAnomalies == 0 && res2.clockAnomalies == 0 && res3.clockAnomalies == 0,
          "live exported P7 bundles are non-empty, untruncated, and have 0 clock anomalies")

    for (label, dir) in [("D1", dirD1), ("D2", dirD2), ("D3", dirD3)] {
        let verify = RoomP7EvidenceExporter.verifyExportDirectory(dir, expectedTestRunID: runID, expectedLabel: label)
        check(verify.isValid, "offline verifyExportDirectory passed for \(label) (problems=\(verify.problems))")
    }

    // 核查自动采集到的结构化事件覆盖全部要求类别，并核查 D2 事件因果顺序
    if let d2Text = try? String(contentsOf: dirD2.appendingPathComponent("events.jsonl"), encoding: .utf8),
       let d1Text = try? String(contentsOf: dirD1.appendingPathComponent("events.jsonl"), encoding: .utf8) {
        let d2Lines = d2Text.split(whereSeparator: \.isNewline).map(String.init)
        let d1Lines = d1Text.split(whereSeparator: \.isNewline).map(String.init)
        let combined = d1Lines + d2Lines
        for requiredType in ["\"type\":\"room\"", "\"type\":\"station\"", "\"type\":\"ready\"",
                             "\"type\":\"state\"", "\"type\":\"link\"", "\"type\":\"key\"",
                             "\"type\":\"latch\"", "\"type\":\"safety\"", "\"kind\":\"heartbeat\"",
                             "\"kind\":\"emergency\""] {
            check(combined.contains(where: { $0.contains(requiredType) }),
                  "live P7 events automatically contain \(requiredType)")
        }

        let spaceKeyIdx = d2Lines.firstIndex { $0.contains("\"type\":\"key\"") && $0.contains("\"key\":\"space\"") }
        let localLatchIdx = d2Lines.firstIndex { $0.contains("\"type\":\"latch\"") && $0.contains("\"latched\":true") && $0.contains("\"source\":\"localKey\"") }
        let estopSafetyIdx = d2Lines.firstIndex { $0.contains("\"type\":\"safety\"") && $0.contains("\"output\":\"estop\"") }
        let emergencyTxIdx = d2Lines.firstIndex { $0.contains("\"kind\":\"emergency\"") && $0.contains("\"dir\":\"tx\"") }
        check(spaceKeyIdx != nil && localLatchIdx != nil && estopSafetyIdx != nil && emergencyTxIdx != nil
              && spaceKeyIdx! < localLatchIdx! && localLatchIdx! < estopSafetyIdx! && estopSafetyIdx! < emergencyTxIdx!,
              "D2 P7 events preserve causal local-first ordering: key(space) < latch(true) < safety(estop) < msg(tx,emergency)")
    } else {
        check(false, "exported events.jsonl files are readable")
    }

    // 当本机存在 python3 >= 3.9 时，直接用真实 scripts/room-p7/room_p7.py validate 校验实时导出包
    let scriptURL = dsTestsRepoRoot().appendingPathComponent("scripts/room-p7/room_p7.py")
    guard FileManager.default.fileExists(atPath: scriptURL.path) else {
        check(false, "scripts/room-p7/room_p7.py exists")
        return
    }
    guard let python = runtimeFindPython39() else {
        check(true, "python3 >= 3.9 unavailable; offline Swift P7 verification passed")
        return
    }

    let bundleDir = workRoot.appendingPathComponent("bundle", isDirectory: true)
    let devicesSpecURL = workRoot.appendingPathComponent("six-devices.json")
    let distJSON = platform.distribution.map { "\"\($0)\"" } ?? "null"
    let specDevices = (1...6).map { idx in
        "{\"label\":\"D\(idx)\",\"platform\":{\"family\":\"\(platform.family.rawValue)\",\"version\":\"\(platform.version)\",\"distribution\":\(distJSON)}}"
    }.joined(separator: ",")
    let specJSON = "{\"bluetoothDirection\":\"A\",\"devices\":[\(specDevices)]}\n"
    do {
        try Data(specJSON.utf8).write(to: devicesSpecURL)
    } catch {
        check(false, "write six-devices.json failed: \(error)")
        return
    }

    let planRes = runtimeRunPython(executable: python, arguments: [
        scriptURL.path, "plan",
        "--out", bundleDir.path,
        "--run-id", runID,
        "--app-version", appVersion,
        "--commit-sha", commitSHA,
        "--scenarios", "A01",
        "--devices", devicesSpecURL.path,
        "--synthetic",
    ])
    check(planRes.exitCode == 0, "room_p7.py plan succeeded (exit \(planRes.exitCode)): \(planRes.output)")

    let validateRes = runtimeRunPython(executable: python, arguments: [
        scriptURL.path, "validate", bundleDir.path,
        "--device", "D1=\(dirD1.path)",
        "--device", "D2=\(dirD2.path)",
        "--device", "D3=\(dirD3.path)",
    ])
    check(validateRes.exitCode == 0,
          "room_p7.py validate passed on live RoomV2RuntimeSession exports (exit \(validateRes.exitCode)): \(validateRes.output)")
}
