import Foundation
import DSCore
import DSCoreFFI

// MARK: - 显式门控的 MSRM v2 跨主机实验运行器（仅连接 DSCore / DSCoreFFI；零机器人使能、零 v1/单机影响）
//
// 安全与隔离底线：
// 1. 仅 import Foundation / DSCore / DSCoreFFI；绝不引用 DSClient、ControlWord、CoreBridge 或 MatchRoomBridge；
// 2. 默认门控为 RoomV2RuntimeGate.disabled（fail-closed）；必须显式传 --experimental-opt-in 才开启
//    RoomV2RuntimeGate.experimentalLoopbackOrLAN；未传时在建房/入房前即被 RoomV2RuntimeError.gateDisabled 拦截；
// 3. LabSafetySink 永不将 currentlyEnabled 置 true，绝不控制或使能任何机器人；
// 4. 绝不向 P7 证据包（device.json / events.jsonl / integrity.json）或汇总 JSON 写入原始 IP、主机名或个人路径。

private final class LabSafetySink: MatchRoomLocalSafetySink, @unchecked Sendable {
    private let lock = NSLock()
    private var control: MatchRoomLocalControlSnapshot
    private var emergencies = 0
    private var disables = 0
    private var disableSemantics: [MatchRoomStopSemantic] = []
    private var clears = 0

    init() {
        self.control = MatchRoomLocalControlSnapshot(
            commConnected: true,
            watchdogHealthy: true,
            estopLatched: false,
            currentlyEnabled: false,
            globalEstopReady: true,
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

    var currentlyEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return control.currentlyEnabled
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

private final class LabPathClassifier: @unchecked Sendable {
    private let lock = NSLock()
    private let ipMap: [String: MatchRoomMultilinkPath.Kind]
    private var orderQueue: [MatchRoomMultilinkPath.Kind]
    private var classifiedKinds: [String] = []

    init(ipMap: [String: MatchRoomMultilinkPath.Kind], order: [MatchRoomMultilinkPath.Kind]) {
        self.ipMap = ipMap
        self.orderQueue = order.isEmpty ? [.ethernet, .wifi] : order
    }

    func classify(_ interface: MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind? {
        lock.lock()
        defer { lock.unlock() }
        let kind: MatchRoomMultilinkPath.Kind
        if let mapped = ipMap[interface.address] {
            kind = mapped
        } else if !orderQueue.isEmpty {
            kind = orderQueue.removeFirst()
        } else {
            kind = .ethernet
        }
        classifiedKinds.append(pathKindName(kind))
        return kind
    }

    var history: [String] {
        lock.lock()
        defer { lock.unlock() }
        return classifiedKinds
    }
}

private final class LabTraceRecorder: @unchecked Sendable {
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

    func localFirstOrderVerified(startingFrom offset: Int = 0) -> Bool {
        let slice = Array(snapshot.dropFirst(min(offset, snapshot.count)))
        let idxLatch = slice.firstIndex {
            if case .localLatchRecorded = $0 { return true }
            return false
        }
        let idxSinkStart = slice.firstIndex {
            if case .localSafetySinkStarted(.roomGlobalEmergency, _) = $0 { return true }
            return false
        }
        let idxSinkDone = slice.firstIndex {
            if case .localSafetySinkCompleted(.roomGlobalEmergency, _) = $0 { return true }
            return false
        }
        let idxTxStart = slice.firstIndex {
            if case .transportEnqueueStarted = $0 { return true }
            return false
        }
        guard let a = idxLatch, let b = idxSinkStart, let c = idxSinkDone, let d = idxTxStart else {
            return false
        }
        return a < b && b < c && c < d
    }
}

private struct LabFailure: Error, CustomStringConvertible {
    let exitCode: Int32
    let message: String
    var description: String { message }
}

private func fail(_ message: String, code: Int32 = 1) throws -> Never {
    throw LabFailure(exitCode: code, message: message)
}

private func assertLab(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw LabFailure(exitCode: 1, message: "assertion failed: \(message)")
    }
}

private func waitUntil(
    timeout: TimeInterval,
    step: TimeInterval = 0.015,
    poll: (() -> Void)? = nil,
    condition: () -> Bool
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

private func pathKindName(_ kind: MatchRoomMultilinkPath.Kind) -> String {
    switch kind {
    case .ethernet: return "ethernet"
    case .wifi: return "wifi"
    case .bluetooth: return "bluetooth"
    }
}

private func parsePathKind(_ raw: String) throws -> MatchRoomMultilinkPath.Kind {
    switch raw.lowercased() {
    case "ethernet": return .ethernet
    case "wifi": return .wifi
    default:
        throw LabFailure(exitCode: 2, message: "invalid TCP path kind: \(raw) (expected ethernet or wifi)")
    }
}

private func parseBinding(_ raw: String) throws -> MatchRoomTransportBinding {
    switch raw.lowercased() {
    case "any": return .any
    case "loopback": return .loopback
    default:
        if raw.hasPrefix("iface:") {
            let name = String(raw.dropFirst("iface:".count))
            guard !name.isEmpty else {
                throw LabFailure(exitCode: 2, message: "empty interface binding")
            }
            return .interface(name: name)
        }
        guard !raw.isEmpty else {
            throw LabFailure(exitCode: 2, message: "empty binding")
        }
        return .address(raw)
    }
}

private func parseInterfaces(_ raw: String) throws -> RoomP7Interfaces {
    let parts = raw.split(separator: ",").map(String.init)
    guard parts.count == 3 else {
        throw LabFailure(exitCode: 2, message: "invalid --interfaces '\(raw)' (expected eth,wifi,bt as 0/1)")
    }
    func bit(_ s: String) throws -> Bool {
        switch s {
        case "1", "true": return true
        case "0", "false": return false
        default:
            throw LabFailure(exitCode: 2, message: "invalid boolean '\(s)' in --interfaces")
        }
    }
    return RoomP7Interfaces(ethernet: try bit(parts[0]), wifi: try bit(parts[1]), bluetooth: try bit(parts[2]))
}

private func parsePathMap(_ raw: String) throws -> [String: MatchRoomMultilinkPath.Kind] {
    var result: [String: MatchRoomMultilinkPath.Kind] = [:]
    guard !raw.isEmpty else { return result }
    for item in raw.split(separator: ",") {
        let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
        guard pair.count == 2, !pair[0].isEmpty else {
            throw LabFailure(exitCode: 2, message: "invalid --path-map entry '\(item)' (expected ip=ethernet|wifi)")
        }
        result[pair[0]] = try parsePathKind(pair[1])
    }
    return result
}

private func parsePathOrder(_ raw: String) throws -> [MatchRoomMultilinkPath.Kind] {
    guard !raw.isEmpty else { return [.ethernet, .wifi] }
    return try raw.split(separator: ",").map { try parsePathKind(String($0)) }
}

private func parseArgs(_ args: [String]) throws -> (subcommand: String, flags: Set<String>, values: [String: String]) {
    guard let sub = args.first else {
        throw LabFailure(exitCode: 2, message: "missing subcommand (expected: gate-check | host | member)")
    }
    var flags: Set<String> = []
    var values: [String: String] = [:]
    let boolFlags: Set<String> = ["--experimental-opt-in", "--synthetic", "--help", "-h"]
    var i = 1
    while i < args.count {
        let arg = args[i]
        if boolFlags.contains(arg) {
            flags.insert(arg)
            i += 1
        } else if arg.hasPrefix("--") {
            guard i + 1 < args.count else {
                throw LabFailure(exitCode: 2, message: "missing value for option \(arg)")
            }
            values[arg] = args[i + 1]
            i += 2
        } else {
            throw LabFailure(exitCode: 2, message: "unexpected positional argument: \(arg)")
        }
    }
    return (sub, flags, values)
}

private func parseInt(_ values: [String: String], _ key: String, default def: Int, min minVal: Int = 0, max maxVal: Int = Int.max) throws -> Int {
    guard let raw = values[key] else { return def }
    guard let parsed = Int(raw), parsed >= minVal, parsed <= maxVal else {
        throw LabFailure(exitCode: 2, message: "invalid integer for \(key): \(raw) (expected \(minVal)...\(maxVal))")
    }
    return parsed
}

private func parseUInt64(_ values: [String: String], _ key: String, default def: UInt64, min minVal: UInt64 = 0) throws -> UInt64 {
    guard let raw = values[key] else { return def }
    guard let parsed = UInt64(raw), parsed >= minVal else {
        throw LabFailure(exitCode: 2, message: "invalid uint64 for \(key): \(raw)")
    }
    return parsed
}

private func writeJSONAtomically(_ object: [String: Any], to path: String) throws {
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
    var withNewline = data
    withNewline.append(0x0A)
    let tmp = parent.appendingPathComponent(".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier)")
    try withNewline.write(to: tmp, options: .atomic)
    _ = try? FileManager.default.removeItem(at: url)
    try FileManager.default.moveItem(at: tmp, to: url)
}

private func printJSON(_ object: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    if let text = String(data: data, encoding: .utf8) {
        print(text)
        fflush(stdout)
    }
}

private func makeSessionConfiguration(
    optIn: Bool,
    values: [String: String],
    seed: UInt64
) throws -> RoomV2RuntimeSession.Configuration {
    let hbMs = try parseInt(values, "--heartbeat-ms", default: 120, min: 40, max: 5000)
    let proofMs = try parseInt(values, "--proof-ms", default: 600, min: hbMs + 20, max: 15000)
    let peerTimeoutMs = try parseInt(values, "--peer-timeout-ms", default: 2500, min: proofMs + 100, max: 30000)
    let confirmMs = try parseInt(values, "--confirm-timeout-ms", default: 2000, min: hbMs + 50, max: 30000)

    return RoomV2RuntimeSession.Configuration(
        gate: optIn ? .experimentalLoopbackOrLAN : .disabled,
        timings: MatchRoomMultilinkAggregator.Timings(
            heartbeatInterval: Double(hbMs) / 1000.0,
            proofLifetime: Double(proofMs) / 1000.0,
            peerTimeout: Double(peerTimeoutMs) / 1000.0,
            stateConfirmationTimeout: Double(confirmMs) / 1000.0
        ),
        queueLimits: MatchRoomMultilinkPath.Limits(maxFrames: 64, maxBytes: 65_536, maxAge: 2.0),
        dedupWindow: 64,
        handshakeTimeout: 6.0,
        connectTimeout: 3.0,
        sendTimeoutMs: 500,
        clock: MatchRoomSystemClock(),
        wallClockNow: { Date().timeIntervalSince1970 },
        random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
        localDeviceID: String(format: "9b2d4e6f-0000-4000-8000-%012x", seed),
        localOS: RoomLocalOSDetector.current(),
        localRobotLinkKind: .ethernet,
        reportLifetime: nil,
        emergencyDispatchMode: .asyncBackground,
        synchronousSafetyTrace: true
    )
}

private func makeP7Exporter(
    role: RoomP7DeviceRole,
    memberID: Int,
    flags: Set<String>,
    values: [String: String]
) throws -> RoomP7EvidenceExporter? {
    guard values["--p7-out"] != nil else { return nil }
    let runID = values["--run-id"] ?? "v2-cross-host-lab"
    let label = values["--device-label"] ?? (role == .host ? "D1" : "D2")
    let appVersion = values["--app-version"] ?? "0.2.1-v2lab"
    guard let commitSHA = values["--commit-sha"], !commitSHA.isEmpty else {
        throw LabFailure(exitCode: 2, message: "--commit-sha (40-char lowercase hex) is required when --p7-out is set")
    }
    let interfaces = try parseInterfaces(values["--interfaces"] ?? "1,1,0")
    let btRole: RoomP7BluetoothRole = interfaces.bluetooth ? (role == .host ? .peripheral : .central) : .none
    let synthetic = flags.contains("--synthetic")
    let metadata = RoomP7DeviceMetadata(
        testRunID: runID,
        label: label,
        kind: .ds,
        role: role,
        memberID: memberID,
        platform: RoomP7PlatformInfo.current(),
        app: RoomP7AppBuildInfo(version: appVersion, commitSHA: commitSHA),
        bluetoothRole: btRole,
        interfaces: interfaces,
        clock: RoomP7ClockInfo(
            domain: RoomP7Format.defaultClockDomain,
            probeDomain: RoomP7Format.defaultClockDomain,
            pausesDuringSleep: true
        ),
        synthetic: synthetic,
        capturedAt: nil
    )
    do {
        return try RoomP7EvidenceExporter(device: metadata)
    } catch {
        throw LabFailure(exitCode: 2, message: "P7 metadata rejected: \(error)")
    }
}

private func exportP7IfRequested(
    session: RoomV2RuntimeSession,
    exporter: RoomP7EvidenceExporter?,
    scenario: String,
    values: [String: String]
) throws -> [String: Any]? {
    guard let exporter, let outPath = values["--p7-out"] else { return nil }
    _ = exporter.endScenario(scenario, instance: 1)
    let outURL = URL(fileURLWithPath: outPath, isDirectory: true)
    let result = try session.exportP7Bundle(to: outURL, overwrite: false)
    let verify = RoomP7EvidenceExporter.verifyExportDirectory(
        outURL,
        expectedTestRunID: exporter.device.testRunID,
        expectedLabel: exporter.device.label
    )
    try assertLab(verify.isValid, "offline P7 verifyExportDirectory failed: \(verify.problems)")
    try assertLab(!result.truncated, "P7 export was truncated")
    try assertLab(result.clockAnomalies == 0, "P7 export recorded \(result.clockAnomalies) clock anomalies")
    return [
        "label": exporter.device.label,
        "lineCount": result.lineCount,
        "truncated": result.truncated,
        "clockAnomalies": result.clockAnomalies,
        "droppedEventCount": result.droppedEventCount,
        "deviceSHA256": result.deviceSHA256,
        "eventsSHA256": result.eventsSHA256,
        "writtenAt": result.writtenAt,
        "offlineVerifyValid": verify.isValid,
    ]
}

// MARK: - Subcommand 1: gate-check（验证默认 .disabled 严格 fail-closed）

private func runGateCheck() throws {
    let defaultCfg = RoomV2RuntimeSession.Configuration()
    try assertLab(defaultCfg.gate == .disabled, "default RoomV2RuntimeSession.Configuration.gate must be .disabled")

    let sink = LabSafetySink()
    let session = RoomV2RuntimeSession(configuration: defaultCfg, safetySink: sink)
    defer { session.stop() }

    try assertLab(session.gate == .disabled && !session.isActive && session.role == .idle, "default session must start disabled and idle")
    try assertLab(session.snapshotView() == .idle, "disabled session snapshotView must be .idle")

    var hostBlocked = false
    do {
        _ = try session.createHost(displayName: "Blocked Host")
    } catch RoomV2RuntimeError.gateDisabled {
        hostBlocked = true
    }
    try assertLab(hostBlocked, "createHost must throw .gateDisabled when gate is .disabled")

    var memberBlocked = false
    do {
        _ = try session.joinMember(
            roomCode: MatchRoomCode("000248")!,
            displayName: "Blocked Member",
            endpoint: MatchRoomTransportEndpoint(host: "127.0.0.1", port: 19895)
        )
    } catch RoomV2RuntimeError.gateDisabled {
        memberBlocked = true
    }
    try assertLab(memberBlocked, "joinMember must throw .gateDisabled when gate is .disabled")

    var p7Blocked = false
    let unusedDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("v2-lab-gate-check-\(UUID().uuidString.lowercased())", isDirectory: true)
    do {
        _ = try session.exportP7Bundle(to: unusedDir)
    } catch RoomV2RuntimeError.p7ExporterNotAttached {
        p7Blocked = true
    }
    try assertLab(p7Blocked, "exportP7Bundle without exporter must throw .p7ExporterNotAttached")
    try assertLab(session.transportResourcesIdle && sink.emergencyCallCount == 0 && !sink.currentlyEnabled,
                  "failed gated calls must leave zero sockets, threads, or safety/enable side effects")

    try printJSON([
        "ok": true,
        "mode": "gate-check",
        "defaultGate": defaultCfg.gate.rawValue,
        "hostBlocked": hostBlocked,
        "memberBlocked": memberBlocked,
        "p7WithoutExporterBlocked": p7Blocked,
        "transportResourcesIdle": session.transportResourcesIdle,
        "robotEnabled": sink.currentlyEnabled,
    ])
}

// MARK: - Subcommand 2: host（真实 TCP 房主端脚本化双机试验）

private func runHost(flags: Set<String>, values: [String: String]) throws {
    let optIn = flags.contains("--experimental-opt-in")
    let bindSpec = values["--bind"] ?? "loopback"
    let binding = try parseBinding(bindSpec)
    let portVal = try parseInt(values, "--port", default: 0, min: 0, max: 65535)
    let roomCodeStr = values["--room-code"] ?? "000248"
    guard let roomCode = MatchRoomCode(roomCodeStr) else {
        try fail("invalid --room-code '\(roomCodeStr)' (expected 6 digits)", code: 2)
    }
    let roomIDVal = try parseUInt64(values, "--room-id", default: 1001, min: 1)
    let displayName = values["--display-name"] ?? "V2-Host"
    let pathMap = try parsePathMap(values["--path-map"] ?? "")
    let pathOrder = try parsePathOrder(values["--path-order"] ?? "ethernet,wifi")
    let expectPaths = try parseInt(values, "--expect-paths", default: 2, min: 1, max: 2)
    let dropKind = try parsePathKind(values["--drop-kind"] ?? "ethernet")
    let survivingKind: MatchRoomMultilinkPath.Kind = (dropKind == .ethernet) ? .wifi : .ethernet
    let sustainMs = try parseInt(values, "--sustain-ms", default: 1100, min: 200, max: 20000)
    let timeoutS = Double(try parseInt(values, "--timeout-s", default: 30, min: 5, max: 180))
    let scenario = values["--scenario"] ?? "D01"

    let cfg = try makeSessionConfiguration(optIn: optIn, values: values, seed: 7101)
    let exporter = try makeP7Exporter(role: .host, memberID: 1, flags: flags, values: values)
    let sink = LabSafetySink()
    let trace = LabTraceRecorder()
    let classifier = LabPathClassifier(ipMap: pathMap, order: pathOrder)

    let session = RoomV2RuntimeSession(configuration: cfg, safetySink: sink, p7Exporter: exporter)
    session.onSafetyTrace = { trace.append($0) }
    defer {
        session.stop()
    }

    if let exporter {
        _ = exporter.beginScenario(scenario, instance: 1)
    }

    let hostInfo: RoomV2HostSessionInfo
    do {
        hostInfo = try session.createHost(
            displayName: displayName,
            roomID: MatchRoomID(rawValue: roomIDVal),
            roomCode: roomCode,
            binding: binding,
            port: UInt16(portVal),
            startTransport: true,
            pathClassifier: classifier.classify
        )
    } catch RoomV2RuntimeError.gateDisabled {
        try fail("gateDisabled: refusing to activate MSRM v2 host without --experimental-opt-in", code: 2)
    }

    guard let boundEndpoint = hostInfo.endpoint else {
        try fail("host did not return a bound TCP endpoint")
    }
    if let readyPath = values["--ready-file"] {
        try writeJSONAtomically([
            "role": "host",
            "roomCode": hostInfo.roomCode.rawValue,
            "roomID": String(hostInfo.roomID.rawValue),
            "port": Int(boundEndpoint.port),
            "bindMode": bindSpec == "loopback" ? "loopback" : (bindSpec == "any" ? "any" : "explicit"),
        ], to: readyPath)
    }

    let tStart = Date()
    let remainingTime: () -> TimeInterval = { max(0.5, timeoutS - Date().timeIntervalSince(tStart)) }

    // 1) 未分配站位前 Ready 必须 fail-closed
    let preStationReadyRejected = !session.setReady(true)
    try assertLab(preStationReadyRejected, "host setReady(true) must fail closed before station assignment")
    try assertLab(!sink.currentlyEnabled, "robot must never be enabled")

    // 2) 等待成员接入并建立全部预期 TCP 路径（双路 ethernet + wifi 或单路）
    let expectedMemberID = MatchRoomMemberID(rawValue: 2)
    let pathsReady = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        let paths = session.pathSnapshots(for: expectedMemberID)
        if expectPaths == 2 {
            return paths.contains { $0.link.kind == .ethernet && $0.state == .available }
                && paths.contains { $0.link.kind == .wifi && $0.state == .available }
        }
        return paths.contains { $0.state == .available }
    }
    try assertLab(pathsReady, "timed out waiting for member \(expectedMemberID.rawValue) to establish \(expectPaths) TCP path(s) (classified=\(classifier.history), paths=\(session.pathSnapshots(for: expectedMemberID)))")

    // 3) 分配站位 -> 全员 Ready -> 启动第 1 局（单路断开保活 + Return 隔离 + Host Abort）
    try assertLab(session.assignStation(.red1, for: .host), "host failed to assign own station .red1")
    try assertLab(session.assignStation(.blue1, for: expectedMemberID), "host failed to assign member station .blue1")
    try assertLab(session.setReady(true), "host setReady(true) failed after station assignment")

    let match1Ready = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        let readySet = Set(session.confirmedState?.readyMembers ?? [])
        return readySet == Set([.host, expectedMemberID])
    }
    try assertLab(match1Ready, "timed out waiting for both host and member Ready before Match 1")

    for _ in 0..<2 {
        Thread.sleep(forTimeInterval: 0.13)
        session.poll(force: true)
    }

    try assertLab(session.startMatch(matchID: MatchRoomMatchID(rawValue: 1), phase: .auto), "host failed to start Match 1")
    try assertLab(session.readOnlySafetySnapshot().localMatchState == "running", "host localMatchState expected running in Match 1")

    // 4) 观察单路断开后第二条 TCP 路径持续维持局次不掉线，且成员 Return 本机失能不波及房主
    var singlePathDropObserved = false
    if expectPaths == 2 {
        singlePathDropObserved = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
            let paths = session.pathSnapshots(for: expectedMemberID)
            return paths.contains { $0.link.kind == dropKind && $0.state == .down }
                && paths.contains { $0.link.kind == survivingKind && $0.state == .available }
        }
        try assertLab(singlePathDropObserved, "host did not observe \(pathKindName(dropKind)) .down while \(pathKindName(survivingKind)) stayed .available (paths=\(session.pathSnapshots(for: expectedMemberID)))")
    }

    // 持续心跳超过 proofLifetime，同时等待成员完成 Return 本机失能隔离上报（linkKind == "wifi"）
    let sustainStart = Date()
    var memberReturnReportSeen = false
    while Date().timeIntervalSince(sustainStart) < Double(sustainMs) / 1000.0 || !memberReturnReportSeen {
        if Date().timeIntervalSince(tStart) >= timeoutS {
            try fail("timed out waiting for single-path sustain and member Return disable report")
        }
        session.poll()
        let snap = session.readOnlySafetySnapshot()
        try assertLab(snap.localMatchState == "running", "host Match 1 aborted unexpectedly during single-path sustain / member Return disable")
        try assertLab(sink.emergencyCallCount == 0 && !sink.estopLatched && sink.disableCallCount == 0 && !sink.currentlyEnabled,
                      "single-path drop or member Return disable must NEVER trigger host E-stop or disable")
        if let memberView = session.snapshotView().members.first(where: { $0.memberID == expectedMemberID.rawValue }),
           memberView.robot.linkKind == "wifi",
           memberView.emergency.state == "notLatched" {
            memberReturnReportSeen = true
        }
        Thread.sleep(forTimeInterval: 0.03)
    }

    let hostViewAfterDrop = session.snapshotView()
    try assertLab(!hostViewAfterDrop.stale, "host P5 view must remain fresh on surviving TCP path")
    if expectPaths == 2 {
        let links2 = hostViewAfterDrop.members.first(where: { $0.memberID == expectedMemberID.rawValue })?.roomLinks ?? []
        try assertLab(links2.contains(where: { $0.kind == pathKindName(dropKind) && $0.state == "down" })
                      && links2.contains(where: { $0.kind == pathKindName(survivingKind) && $0.state == "available" }),
                      "host P5 view must show \(pathKindName(dropKind))=down and \(pathKindName(survivingKind))=available")
    }

    // 5) 房主中止第 1 局并回大厅（验证 hostAbortedMatch 不升级急停）
    try assertLab(session.abortMatch(), "host abortMatch() failed for Match 1")
    let hostSnapAfterAbort = session.readOnlySafetySnapshot()
    try assertLab(hostSnapAfterAbort.stopSemantics.hostAbortedMatchActive
                  && !hostSnapAfterAbort.stopSemantics.roomGlobalEmergencyLatched
                  && sink.emergencyCallCount == 0 && !sink.estopLatched,
                  "host abortMatch must keep hostAbortedMatch semantic without E-stop latch")
    Thread.sleep(forTimeInterval: 0.15)
    session.poll(force: true)
    try assertLab(session.returnToLobby(), "host returnToLobby() failed after Match 1")

    // 6) 仅靠存活单路进入第 2 局，执行房主 Space 急停本机优先 + .relayToMembers + 远端锁存 + 零远程复位
    try assertLab(session.setReady(true), "host setReady(true) failed before Match 2")
    let match2Ready = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        Set(session.confirmedState?.readyMembers ?? []) == Set([.host, expectedMemberID])
    }
    try assertLab(match2Ready, "timed out waiting for Ready before Match 2 on surviving TCP path")
    try assertLab(session.startMatch(matchID: MatchRoomMatchID(rawValue: 2), phase: .auto), "host failed to start Match 2")

    // 等待成员进入第 2 局并通过安全报告（linkKind == "ethernet"）确认就位
    let memberInMatch2 = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        guard let m = session.snapshotView().members.first(where: { $0.memberID == expectedMemberID.rawValue }) else { return false }
        return m.robot.linkKind == "ethernet" && m.emergency.state == "notLatched"
    }
    try assertLab(memberInMatch2, "timed out waiting for member Match 2 safety report barrier")

    let traceBeforeHostEstop = trace.snapshot.count
    let estopResult = session.triggerLocalSpaceEstop(scope: .global)
    session.flushSafetyQueuesForTest()

    try assertLab(estopResult.localLatched && sink.estopLatched && sink.emergencyCallCount == 1 && !sink.currentlyEnabled,
                  "host Space E-stop must latch locally and invoke safety sink synchronously")
    var relayTargets: [UInt32] = []
    if case .relayToMembers(let incident, let targets) = estopResult.outbound {
        try assertLab(incident.originMemberID == .host && targets == [expectedMemberID],
                      "host Space E-stop outbound expected .relayToMembers([2]), got origin=\(incident.originMemberID.rawValue) targets=\(targets.map(\.rawValue))")
        relayTargets = targets.map(\.rawValue)
    } else {
        try fail("host Space E-stop did not emit .relayToMembers (outbound=\(String(describing: estopResult.outbound)))")
    }
    let hostLocalFirstOrdered = trace.localFirstOrderVerified(startingFrom: traceBeforeHostEstop)
    try assertLab(hostLocalFirstOrdered, "host Space E-stop violated strict local-first ordering before transport enqueue")

    // 等待成员上报已锁存（证明真实跨机 TCP 收到急停并完成本机锁存）
    let memberLatchedObserved = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        guard let m = session.snapshotView().members.first(where: { $0.memberID == expectedMemberID.rawValue }) else { return false }
        return m.emergency.state == "latched"
    }
    try assertLab(memberLatchedObserved, "host did not observe member latched report after Space E-stop fan-out")

    // 7) 零远程复位验证（房主本机人工复位 + 下发正常状态更新 -> 成员不得被远端解锁）
    try assertLab(session.resetLocalEstop(), "host manual local reset failed")
    try assertLab(!sink.estopLatched && session.readOnlySafetySnapshot().localEmergencyState == "notLatched",
                  "host local latch did not clear after manual reset")
    try assertLab(session.abortMatch(), "host abortMatch() after Match 2 E-stop failed")
    Thread.sleep(forTimeInterval: 0.12)
    session.poll(force: true)
    try assertLab(session.returnToLobby(), "host returnToLobby() after Match 2 failed")
    try assertLab(session.assignStation(.blue2, for: expectedMemberID), "host post-reset station update (.blue2) failed")

    // 等待成员完成「确认仍锁存 -> 本机人工复位 -> 上报 notLatched」
    let memberManuallyResetObserved = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        guard let m = session.snapshotView().members.first(where: { $0.memberID == expectedMemberID.rawValue }) else { return false }
        return m.emergency.state == "notLatched" && m.robot.connection == "disconnected"
    }
    try assertLab(memberManuallyResetObserved, "timed out waiting for member post-verification manual reset report")

    // 8) 反向成员发起 Space 急停 -> 房主经存活 TCP 锁存 -> 验证成员复位后房主仍锁存（零远程复位）
    let hostLatchedFromMember = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        sink.estopLatched
            && session.readOnlySafetySnapshot().localEmergencyState == "latched"
            && session.readOnlySafetySnapshot().activeLatchOriginMemberID == expectedMemberID.rawValue
    }
    try assertLab(hostLatchedFromMember, "host did not latch on member-originated Space E-stop")
    try assertLab(sink.emergencyCallCount == 2 && !sink.currentlyEnabled, "host emergencyCallCount expected 2 after member Space E-stop")

    // 通知成员房主已锁存（通过大厅站位变更 .blue3）
    try assertLab(session.assignStation(.blue3, for: expectedMemberID), "host failed to signal latch ack via .blue3")

    // 等待成员本机复位并上报 notLatched，随后断言房主依然锁存且拒绝 Ready/使能门禁
    let memberResetAfterOwnEstop = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        guard let m = session.snapshotView().members.first(where: { $0.memberID == expectedMemberID.rawValue }) else { return false }
        return m.emergency.state == "notLatched" && m.robot.connection == "connected"
    }
    try assertLab(memberResetAfterOwnEstop, "timed out waiting for member notLatched safety report after member E-stop")
    for _ in 0..<2 {
        Thread.sleep(forTimeInterval: 0.08)
        session.poll(force: true)
    }
    let hostZeroRemoteReset = sink.estopLatched
        && session.readOnlySafetySnapshot().localEmergencyState == "latched"
        && !session.setReady(true)
        && session.safetyAdapter.evaluateLocalEnableGate() != .allow
    try assertLab(hostZeroRemoteReset, "member reset or safety report must NEVER unlock host E-stop latch")

    try assertLab(session.resetLocalEstop(), "host final manual local reset failed")
    try assertLab(!sink.estopLatched && sink.clearCallCount == 2, "host final manual reset did not clear latch cleanly")

    // 通知成员试验完成（站位恢复 .blue1），稍等确保帧发出再优雅停机
    try assertLab(session.assignStation(.blue1, for: expectedMemberID), "host failed to send final completion station .blue1")
    Thread.sleep(forTimeInterval: 0.25)
    session.poll(force: true)

    session.stop()
    let resourcesIdle = waitUntil(timeout: 5.0) { session.transportResourcesIdle }
    try assertLab(resourcesIdle, "host transport resources did not become idle after stop()")
    try assertLab(!sink.currentlyEnabled, "robot was unexpectedly enabled during host trial")

    let p7Info = try exportP7IfRequested(session: session, exporter: exporter, scenario: scenario, values: values)
    let platform = RoomP7PlatformInfo.current()

    var summary: [String: Any] = [
        "ok": true,
        "role": "host",
        "protocolVersion": "msrm-v2",
        "roomCode": hostInfo.roomCode.rawValue,
        "boundPort": Int(boundEndpoint.port),
        "platform": [
            "family": platform.family.rawValue,
            "version": platform.version,
            "distribution": (platform.distribution as Any?) ?? NSNull(),
        ],
        "classifiedPaths": classifier.history,
        "checks": [
            "preStationReadyRejected": preStationReadyRejected,
            "dualPathsEstablished": expectPaths == 2 ? pathsReady : false,
            "singlePathDropSustained": singlePathDropObserved,
            "memberReturnDisableIsolated": memberReturnReportSeen,
            "hostAbortNoEstop": true,
            "hostSpaceEstopLocalFirstOrdered": hostLocalFirstOrdered,
            "hostSpaceEstopRelayTargets": relayTargets,
            "memberLatchedFromHostEstop": memberLatchedObserved,
            "hostLatchedFromMemberEstop": hostLatchedFromMember,
            "hostZeroRemoteResetVerified": hostZeroRemoteReset,
            "transportResourcesIdle": resourcesIdle,
            "robotEnabled": sink.currentlyEnabled,
        ],
        "counts": [
            "emergencyCalls": sink.emergencyCallCount,
            "disableCalls": sink.disableCallCount,
            "manualResetCalls": sink.clearCallCount,
        ],
        "elapsedMs": Int((Date().timeIntervalSince(tStart) * 1000.0).rounded()),
    ]
    if let p7Info {
        summary["p7Export"] = p7Info
    }
    if let outSummary = values["--summary-out"] {
        try writeJSONAtomically(summary, to: outSummary)
    }
    try printJSON(summary)
}

// MARK: - Subcommand 3: member（真实 TCP 成员端脚本化双机试验）

private func runMember(flags: Set<String>, values: [String: String]) throws {
    let optIn = flags.contains("--experimental-opt-in")
    let roomCodeStr = values["--room-code"] ?? "000248"
    guard let roomCode = MatchRoomCode(roomCodeStr) else {
        try fail("invalid --room-code '\(roomCodeStr)' (expected 6 digits)", code: 2)
    }
    guard let primaryHost = values["--host"], !primaryHost.isEmpty else {
        try fail("member requires --host <ipv4>", code: 2)
    }
    let primaryPort = try parseInt(values, "--port", default: 0, min: 1, max: 65535)
    let primaryKind = try parsePathKind(values["--primary-kind"] ?? "ethernet")
    let defaultBind = (primaryHost == "127.0.0.1") ? "loopback" : "any"
    let bindPrimary = try parseBinding(values["--bind-primary"] ?? defaultBind)

    let secondaryKindRaw = (values["--secondary-kind"] ?? "wifi").lowercased()
    let secondaryKind: MatchRoomMultilinkPath.Kind? = (secondaryKindRaw == "none") ? nil : try parsePathKind(secondaryKindRaw)
    let secondaryHost = values["--host2"] ?? primaryHost
    let secondaryPort = try parseInt(values, "--port2", default: primaryPort, min: 1, max: 65535)
    let defaultBind2 = (secondaryHost == "127.0.0.1") ? "loopback" : "any"
    let bindSecondary = try parseBinding(values["--bind-secondary"] ?? defaultBind2)

    let dropKindRaw = (values["--drop-kind"] ?? "ethernet").lowercased()
    let dropKind: MatchRoomMultilinkPath.Kind? = (dropKindRaw == "none" || secondaryKind == nil) ? nil : try parsePathKind(dropKindRaw)
    let holdAfterDropMs = try parseInt(values, "--hold-after-drop-ms", default: 750, min: 200, max: 15000)
    let displayName = values["--display-name"] ?? "V2-Member"
    let timeoutS = Double(try parseInt(values, "--timeout-s", default: 30, min: 5, max: 180))
    let scenario = values["--scenario"] ?? "D01"

    let cfg = try makeSessionConfiguration(optIn: optIn, values: values, seed: 7202)
    let exporter = try makeP7Exporter(role: .member, memberID: 2, flags: flags, values: values)
    let sink = LabSafetySink()
    let trace = LabTraceRecorder()

    let session = RoomV2RuntimeSession(configuration: cfg, safetySink: sink, p7Exporter: exporter)
    session.onSafetyTrace = { trace.append($0) }
    defer {
        session.stop()
    }

    if let exporter {
        _ = exporter.beginScenario(scenario, instance: 1)
    }

    let primaryEndpoint = MatchRoomTransportEndpoint(host: primaryHost, port: UInt16(primaryPort))
    let joinInfo: RoomV2MemberJoinInfo
    do {
        joinInfo = try session.joinMember(
            roomCode: roomCode,
            displayName: displayName,
            endpoint: primaryEndpoint,
            binding: bindPrimary,
            pathKind: primaryKind
        )
    } catch RoomV2RuntimeError.gateDisabled {
        try fail("gateDisabled: refusing to activate MSRM v2 member without --experimental-opt-in", code: 2)
    }

    let tStart = Date()
    let remainingTime: () -> TimeInterval = { max(0.5, timeoutS - Date().timeIntervalSince(tStart)) }

    // 1) 等待 Path 1 入房完成（JoinAccept）
    let joined = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.localMemberID != nil
            && session.pathSnapshots(for: .host).contains { $0.link.kind == primaryKind && $0.state == .available }
    }
    try assertLab(joined, "member failed to receive JoinAccept over primary \(pathKindName(primaryKind)) TCP path")
    guard let myMemberID = session.localMemberID else {
        try fail("member missing localMemberID after JoinAccept")
    }

    // 未分配站位前 Ready 必须 fail-closed
    let preStationReadyRejected = !session.setReady(true)
    try assertLab(preStationReadyRejected, "member setReady(true) must fail closed before station assignment")
    try assertLab(!sink.currentlyEnabled, "robot must never be enabled")

    // 2) 并联第二条 TCP 路径
    var primaryHandle = joinInfo.initialPath
    var secondaryHandle: RoomV2MemberPathHandle?
    var dualPathsAvailable = false
    if let secKind = secondaryKind {
        let secEndpoint = MatchRoomTransportEndpoint(host: secondaryHost, port: UInt16(secondaryPort))
        secondaryHandle = try session.connectMemberPath(
            endpoint: secEndpoint,
            binding: bindSecondary,
            kind: secKind
        )
        dualPathsAvailable = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
            let paths = session.pathSnapshots(for: .host)
            return paths.contains { $0.link.kind == primaryKind && $0.state == .available }
                && paths.contains { $0.link.kind == secKind && $0.state == .available }
        }
        try assertLab(dualPathsAvailable, "member failed to establish dual TCP paths (\(pathKindName(primaryKind)) + \(pathKindName(secKind)))")
    }

    // 3) 等待房主分配站位 (.blue1) -> Ready -> 进入第 1 局
    let stationAssigned = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.localSnapshot?.station == .blue1
    }
    try assertLab(stationAssigned, "member did not receive authoritative station .blue1")
    try assertLab(session.setReady(true), "member setReady(true) failed after station assignment")

    let match1Running = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.confirmedState?.matchID == MatchRoomMatchID(rawValue: 1)
            && session.confirmedState?.phase == .auto
            && session.readOnlySafetySnapshot().localMatchState == "running"
    }
    try assertLab(match1Running, "member did not enter running Match 1")

    // 4) 主动断开单条 TCP 路径，确认第二条 TCP 路径维持局次不断线、零失能、零急停
    var singlePathDropped = false
    var survivingKind: MatchRoomMultilinkPath.Kind = primaryKind
    if let dropKind, let secKind = secondaryKind {
        let handleToDrop: RoomV2MemberPathHandle?
        if dropKind == primaryKind {
            handleToDrop = primaryHandle
            survivingKind = secKind
            primaryHandle = nil
        } else {
            handleToDrop = secondaryHandle
            survivingKind = primaryKind
            secondaryHandle = nil
        }
        guard let handle = handleToDrop else {
            try fail("no path handle available for drop kind \(pathKindName(dropKind))")
        }
        singlePathDropped = session.dropMemberPath(handle)
        try assertLab(singlePathDropped, "dropMemberPath(\(pathKindName(dropKind))) returned false")

        let dropReflected = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
            let paths = session.pathSnapshots(for: .host)
            return paths.contains { $0.link.kind == dropKind && $0.state == .down }
                && paths.contains { $0.link.kind == survivingKind && $0.state == .available }
        }
        try assertLab(dropReflected, "member paths did not reflect \(pathKindName(dropKind))=down and \(pathKindName(survivingKind))=available")
    }

    // 持续在单条存活路径上跑超过 proofLifetime，确保局次稳定不掉线
    let holdStart = Date()
    while Date().timeIntervalSince(holdStart) < Double(holdAfterDropMs) / 1000.0 {
        session.poll()
        let snap = session.readOnlySafetySnapshot()
        try assertLab(snap.localMatchState == "running", "Match 1 aborted unexpectedly after single-path drop")
        try assertLab(sink.disableCallCount == 0 && sink.emergencyCallCount == 0 && !sink.estopLatched && !sink.currentlyEnabled,
                      "single-path drop must trigger zero disable and zero E-stop")
        Thread.sleep(forTimeInterval: 0.03)
    }
    let projAfterDrop = session.snapshotProjection()
    try assertLab(projAfterDrop.hostFresh && !projAfterDrop.view.stale,
                  "member P5 view must stay hostFresh and non-stale on surviving TCP path")

    // 5) Return 本机失能隔离验证（仅中止本机，不锁存急停，不发全场急停）
    session.triggerLocalReturnDisable(scope: .foreground)
    let afterReturn = session.readOnlySafetySnapshot()
    let returnIsolated = sink.disableCallCount == 1
        && sink.emergencyCallCount == 0
        && !sink.estopLatched
        && afterReturn.localEmergencyState == "notLatched"
        && afterReturn.stopSemantics.localDisableActive
        && !afterReturn.stopSemantics.roomGlobalEmergencyLatched
        && afterReturn.localMatchState == "aborted"
    try assertLab(returnIsolated, "Return local disable must abort locally without E-stop latch")

    // 通过安全报告通知房主（linkKind == .wifi, notLatched）
    try assertLab(session.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .wifi),
                  "member failed to publish post-Return safety report")

    // 等待房主中止第 1 局并回到大厅
    let backInLobby = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.confirmedState?.phase == nil && session.confirmedState?.matchID == nil
    }
    try assertLab(backInLobby, "member did not observe returnToLobby after Match 1")
    try assertLab(sink.emergencyCallCount == 0 && !sink.estopLatched,
                  "host abortMatch must NEVER latch E-stop on member")

    // 6) 仅靠单条存活 TCP 路径进入第 2 局
    try assertLab(session.setReady(true), "member setReady(true) failed before Match 2")
    let match2Running = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.confirmedState?.matchID == MatchRoomMatchID(rawValue: 2)
            && session.confirmedState?.phase == .auto
            && session.readOnlySafetySnapshot().localMatchState == "running"
    }
    try assertLab(match2Running, "member did not enter running Match 2 on surviving TCP path")

    // 发出进入第 2 局屏障安全报告（linkKind == .ethernet, notLatched）
    try assertLab(session.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
                  "member failed to publish Match 2 ready barrier report")

    // 7) 接收房主 Space 全场急停 -> 本机锁存 -> 上报 latched
    let latchedFromHost = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        sink.estopLatched
            && session.readOnlySafetySnapshot().localEmergencyState == "latched"
            && session.readOnlySafetySnapshot().activeLatchOriginMemberID == MatchRoomMemberID.host.rawValue
    }
    try assertLab(latchedFromHost, "member did not latch on host Space E-stop over surviving TCP path")
    try assertLab(sink.emergencyCallCount == 1 && !sink.currentlyEnabled, "member emergencyCallCount expected 1")
    try assertLab(session.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .wifi),
                  "member failed to publish latched safety report")

    // 8) 等待房主本机复位并下发 .blue2 大厅更新 -> 证明房主复位与状态更新绝不解锁成员！
    let postHostResetUpdateReceived = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.confirmedState?.phase == nil && session.localSnapshot?.station == .blue2
    }
    try assertLab(postHostResetUpdateReceived, "member did not receive host post-reset station .blue2")
    let zeroRemoteResetOnMember = sink.estopLatched
        && session.readOnlySafetySnapshot().localEmergencyState == "latched"
        && !session.setReady(true)
        && session.safetyAdapter.evaluateLocalEnableGate() != .allow
        && !sink.currentlyEnabled
    try assertLab(zeroRemoteResetOnMember, "host local reset and state updates must NEVER unlock member E-stop latch")

    // 成员本机显式人工复位并通知房主（connection == .disconnected, notLatched）
    try assertLab(session.resetLocalEstop(), "member manual local reset failed")
    try assertLab(!sink.estopLatched && sink.clearCallCount == 1 && session.readOnlySafetySnapshot().localEmergencyState == "notLatched",
                  "member local latch did not clear after manual reset")
    try assertLab(session.publishLocalSafetyReport(robotConnection: .disconnected, robotLinkKind: .unknown),
                  "member failed to publish post-reset safety report")
    Thread.sleep(forTimeInterval: 0.15)
    session.poll(force: true)

    // 9) 成员发起 Space 全场急停 -> 校验本机优先顺序 -> 等待房主锁存确认 (.blue3) -> 成员复位并上报 notLatched
    let traceBeforeMemberEstop = trace.snapshot.count
    let memberEstopRes = session.triggerLocalSpaceEstop(scope: .global)
    session.flushSafetyQueuesForTest()
    try assertLab(memberEstopRes.localLatched && sink.estopLatched && sink.emergencyCallCount == 2 && !sink.currentlyEnabled,
                  "member Space E-stop must latch locally and invoke safety sink synchronously")
    let memberLocalFirstOrdered = trace.localFirstOrderVerified(startingFrom: traceBeforeMemberEstop)
    try assertLab(memberLocalFirstOrdered, "member Space E-stop violated strict local-first ordering before transport enqueue")

    let hostAckedMemberEstop = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.localSnapshot?.station == .blue3
    }
    try assertLab(hostAckedMemberEstop, "timed out waiting for host latch ack (.blue3) after member Space E-stop")

    // 成员本机复位并上报 notLatched，验证房主不会因此被解锁
    try assertLab(session.resetLocalEstop(), "member second manual local reset failed")
    try assertLab(!sink.estopLatched && sink.clearCallCount == 2, "member second manual reset did not clear latch")
    try assertLab(session.publishLocalSafetyReport(robotConnection: .connected, robotLinkKind: .ethernet),
                  "member failed to publish notLatched report after member E-stop reset")

    // 等待房主确认完成（站位恢复 .blue1）
    let completed = waitUntil(timeout: remainingTime(), poll: { session.poll() }) {
        session.localSnapshot?.station == .blue1
    }
    try assertLab(completed, "timed out waiting for host final completion signal (.blue1)")

    session.stop()
    let resourcesIdle = waitUntil(timeout: 5.0) { session.transportResourcesIdle }
    try assertLab(resourcesIdle, "member transport resources did not become idle after stop()")
    try assertLab(!sink.currentlyEnabled, "robot was unexpectedly enabled during member trial")

    let p7Info = try exportP7IfRequested(session: session, exporter: exporter, scenario: scenario, values: values)
    let platform = RoomP7PlatformInfo.current()

    var summary: [String: Any] = [
        "ok": true,
        "role": "member",
        "protocolVersion": "msrm-v2",
        "roomCode": roomCode.rawValue,
        "memberID": Int(myMemberID.rawValue),
        "platform": [
            "family": platform.family.rawValue,
            "version": platform.version,
            "distribution": (platform.distribution as Any?) ?? NSNull(),
        ],
        "paths": [
            "primaryKind": pathKindName(primaryKind),
            "secondaryKind": secondaryKind.map(pathKindName) ?? "none",
            "droppedKind": dropKind.map(pathKindName) ?? "none",
            "survivingKind": pathKindName(survivingKind),
        ],
        "checks": [
            "preStationReadyRejected": preStationReadyRejected,
            "dualPathsEstablished": dualPathsAvailable,
            "singlePathDropSustained": singlePathDropped,
            "returnLocalDisableIsolated": returnIsolated,
            "latchedFromHostEstop": latchedFromHost,
            "memberZeroRemoteResetVerified": zeroRemoteResetOnMember,
            "memberSpaceEstopLocalFirstOrdered": memberLocalFirstOrdered,
            "hostAckedMemberEstop": hostAckedMemberEstop,
            "transportResourcesIdle": resourcesIdle,
            "robotEnabled": sink.currentlyEnabled,
        ],
        "counts": [
            "emergencyCalls": sink.emergencyCallCount,
            "disableCalls": sink.disableCallCount,
            "manualResetCalls": sink.clearCallCount,
        ],
        "elapsedMs": Int((Date().timeIntervalSince(tStart) * 1000.0).rounded()),
    ]
    if let p7Info {
        summary["p7Export"] = p7Info
    }
    if let outSummary = values["--summary-out"] {
        try writeJSONAtomically(summary, to: outSummary)
    }
    try printJSON(summary)
}

// MARK: - Main Entry

do {
    let parsed = try parseArgs(Array(CommandLine.arguments.dropFirst()))
    switch parsed.subcommand {
    case "gate-check":
        try runGateCheck()
    case "host":
        try runHost(flags: parsed.flags, values: parsed.values)
    case "member":
        try runMember(flags: parsed.flags, values: parsed.values)
    default:
        throw LabFailure(exitCode: 2, message: "unknown subcommand '\(parsed.subcommand)' (expected: gate-check | host | member)")
    }
} catch let err as LabFailure {
    fputs("v2_lab_runner: \(err.message)\n", stderr)
    exit(err.exitCode)
} catch {
    fputs("v2_lab_runner: unexpected error: \(error)\n", stderr)
    exit(1)
}
