// MatchRoomBridgeV2Tests — MSRM v2 显式门控接入 MatchRoomBridge 的真实回环集成回归。
//
// 覆盖范围（全部使用 127.0.0.1:0 临时端口与 UUID 隔离临时目录，运行在 inIsolatedLane，零固定端口）：
//   ① 默认门控 fail-closed（v2Gate = .disabled）+ 全部 15 条 v2_* 命令拒返 + C ABI 兼容 + v1 零回归；
//   ② v1 与 v2 活跃会话严格互斥（v1Active / v2Active）与退出后干净切换；
//   ③ 房主 + 2 成员真实 TCP 多路（Ethernet + Wi-Fi）建房、入房、加路、删路、站位/取消站位、Ready、开赛单路掉线不断局、中止与回大厅；
//   ④ Space 全场急停经 CoreBridgeRoomSafetySink 本机优先锁存后扇出 3 节点、无远端复位、v2_stop 不清急停锁存；
//   ⑤ Return 仅本机失能，不锁存急停，不影响其他成员进行中的比赛；
//   ⑥ 房主断联与未 poll 单调钟超时只读清展示 Ready（#611）+ 墙钟倒退/NaN 弹性（#583），同时覆盖 status 与直读 pollJSON/roomViewJSON；
//   ⑦ 真实 3 节点会话并发锁压测 + v2_export_p7_bundle 导出 + 离线校验 + room_p7.py validate 跨校验。

import Foundation
import DSCore
import DSCoreFFI

// MARK: - 测试夹具

private final class BridgeV2Clock: MatchRoomClock, @unchecked Sendable {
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

private final class BridgeV2WallClock: @unchecked Sendable {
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

private final class BridgeV2DisableProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []

    func record(_ reason: String) {
        lock.lock()
        reasons.append(reason)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        reasons.removeAll()
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return reasons
    }

    var count: Int { all.count }
}

private final class BridgeV2SequentialClassifier: @unchecked Sendable {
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

private struct BridgeV2Node {
    let bridge: CoreBridge
    let probe: BridgeV2DisableProbe
}

private struct BridgeV2Reply {
    let ok: Bool
    let code: String?
    let detail: String?
    let raw: String
    let json: [String: Any]
}

private let bridgeV2DefaultTimings = MatchRoomMultilinkAggregator.Timings(
    heartbeatInterval: 0.12,
    proofLifetime: 0.6,
    peerTimeout: 2.5,
    stateConfirmationTimeout: 2.0
)

private func makeBridgeV2Node(
    seed: UInt64,
    v2Gate: RoomV2RuntimeGate = .experimentalLoopbackOrLAN,
    clock: any MatchRoomClock = MatchRoomSystemClock(),
    wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
    v2Timings: MatchRoomMultilinkAggregator.Timings = bridgeV2DefaultTimings,
    p7Exporter: RoomP7EvidenceExporter? = nil,
    pathClassifier: (@Sendable (MatchRoomTCPLocalInterface) -> MatchRoomMultilinkPath.Kind?)? = nil
) -> BridgeV2Node {
    let config = MatchRoomConfiguration(
        port: 0,
        bind: .loopback,
        timings: MatchRoomTimings(
            heartbeatInterval: 0.25, armingInterval: 0.1, memberTimeout: 1.5, hostTimeout: 1.5,
            roomLostTimeout: 6, reservationRetention: 3, startLead: 1, joinTimeout: 1.5
        ),
        tickInterval: 0.05,
        reconnectInterval: 0.2,
        discoveryTimeout: 1.0,
        clock: clock,
        random: MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed)),
        deviceID: String(format: "9b2d3e4f-0000-4000-8000-%012x", seed),
        localOS: RoomViewOS(family: "macOS", version: "15.2", distribution: nil),
        wallClockNow: wallClockNow,
        v2Gate: v2Gate,
        v2Timings: v2Timings,
        v2EmergencyDispatchMode: .asyncBackground,
        v2RobotLinkKind: .ethernet,
        v2P7Exporter: p7Exporter,
        v2PathClassifier: pathClassifier
    )
    let frozen = Date(timeIntervalSince1970: 5_000)
    let bridge = CoreBridge(client: DSClient(), now: { frozen }, room: config)
    let probe = BridgeV2DisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    return BridgeV2Node(bridge: bridge, probe: probe)
}

private func markBridgeV2RobotReady(_ bridge: CoreBridge) {
    bridge.handleClientEvent(.commState(.connected(host: "10.9.8.7")))
    bridge.setGlobalStopState(.ready)
}

private func bridgeV2Call(_ bridge: CoreBridge, _ operation: String, _ arguments: [String: Any] = [:]) -> BridgeV2Reply {
    let data = try? JSONSerialization.data(withJSONObject: arguments)
    let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    let raw = bridge.roomCall(operation, jsonArguments: text)
    guard let payload = raw.data(using: .utf8),
          let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
        preconditionFailure("房间命令 \(operation) 返回非法 JSON：\(raw)")
    }
    return BridgeV2Reply(
        ok: json["ok"] as? Bool ?? false,
        code: json["code"] as? String,
        detail: json["detail"] as? String,
        raw: raw,
        json: json
    )
}

private func bridgeV2DecodeView(_ jsonText: String) -> RoomStateView? {
    guard let data = jsonText.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(RoomStateView.self, from: data)
}

private func bridgeV2RoomViewFromStatus(_ bridge: CoreBridge) -> RoomStateView? {
    let reply = bridgeV2Call(bridge, "status")
    guard let room = reply.json["room"] as? [String: Any],
          let viewObj = room["view"],
          let data = try? JSONSerialization.data(withJSONObject: viewObj) else {
        return nil
    }
    return try? JSONDecoder().decode(RoomStateView.self, from: data)
}

private func bridgeV2DirectRoomView(_ bridge: CoreBridge) -> RoomStateView? {
    bridgeV2DecodeView(bridge.roomViewJSON())
}

private struct BridgeV2PollEnvelope: Decodable {
    var enabled: Bool
    var estopLatched: Bool
    var canEnable: Bool
    var configLocked: Bool
    var room: RoomStatus?
}

private func bridgeV2PollStatus(_ bridge: CoreBridge) -> BridgeV2PollEnvelope {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let parsed = try? JSONDecoder().decode(BridgeV2PollEnvelope.self, from: data) else {
        preconditionFailure("pollJSON 无法解码为 BridgeV2PollEnvelope")
    }
    return parsed
}

private func bridgeV2Wait(
    _ timeout: TimeInterval = 4.0,
    step: TimeInterval = 0.015,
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

private func bridgeV2FindPython39() -> URL? {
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
        let res = bridgeV2RunPython(executable: url, arguments: ["-c", "import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)"])
        if res.exitCode == 0 { return url }
    }
    return nil
}

private func bridgeV2RunPython(executable: URL, arguments: [String]) -> (exitCode: Int32, output: String) {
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

// MARK: - ① 默认门控 fail-closed、C ABI 兼容与 v1 零回归

private func matchRoomBridgeV2FailClosedDefaultAndV1CompatTests() {
    check(MatchRoomConfiguration.production.v2Gate == .disabled,
          "MatchRoomConfiguration.production 默认关闭 v2Gate（fail-closed）")
    check(MatchRoomConfiguration().v2Gate == .disabled,
          "MatchRoomConfiguration() 默认关闭 v2Gate（fail-closed）")

    let defaultDirectBridge = MatchRoomBridge(configuration: .production)
    check(defaultDirectBridge.v2Gate == .disabled && !defaultDirectBridge.isV2Active,
          "MatchRoomBridge.init 默认 v2Gate == .disabled 且非活跃")
    let optInDirectBridge = MatchRoomBridge(configuration: .production, v2Gate: .experimentalLoopbackOrLAN)
    check(optInDirectBridge.v2Gate == .experimentalLoopbackOrLAN && !optInDirectBridge.isV2Active,
          "MatchRoomBridge.init 支持显式开启 v2Gate")

    check(MatchRoomBridge.Operation.v2All.count == 15,
          "Operation.v2All 恰好包含 15 条显式门控 v2 命令（实际 \(MatchRoomBridge.Operation.v2All.count)）")
    check(MatchRoomBridge.Operation.all.allSatisfy { !$0.hasPrefix("v2_") },
          "Operation.all 保持纯 v1 命令表，不混入 v2_* 命令")

    // 默认 CoreBridge（未显式开启 v2Gate）：所有 15 条 v2_* 命令必须 fail-closed 拒返 v2GateDisabled，零副作用
    let defaultNode = makeBridgeV2Node(seed: 0x2001, v2Gate: .disabled)
    defer { defaultNode.bridge.stop() }
    markBridgeV2RobotReady(defaultNode.bridge)

    for op in MatchRoomBridge.Operation.v2All {
        let reply = bridgeV2Call(defaultNode.bridge, op, ["displayName": "Blocked", "roomCode": "123456",
                                                          "pathKind": "ethernet", "memberID": 1, "ready": true,
                                                          "directory": "/tmp/never-written"])
        check(!reply.ok && reply.code == "v2GateDisabled",
              "默认门控关闭时 \(op) 必须拒返 v2GateDisabled（实际 ok=\(reply.ok) code=\(reply.code ?? "nil")）")
        let room = reply.json["room"] as? [String: Any]
        check((room?["role"] as? String) == "none",
              "门控拒绝 \(op) 后 role 保持 none")
        check(reply.json["v2Safety"] == nil && reply.json["p7Export"] == nil,
              "门控拒绝 \(op) 不附带 v2Safety 或 p7Export")
    }
    let afterPoll = bridgeV2PollStatus(defaultNode.bridge)
    check(!afterPoll.estopLatched && !afterPoll.enabled && defaultNode.probe.count == 0
          && afterPoll.room?.view == .idle,
          "默认门控下调用全部 15 条 v2_* 命令后零急停、零失能补帧、视图仍为 idle")

    // C ABI 路径验证：ds_core_new() 默认同样 fail-closed，且版本号与现有 v1 行为零破坏
    check(String(cString: ds_core_version()) == "0.2.0-ffi.0", "C ABI 版本串保持不变")
    if let ptr = ds_core_new() {
        defer { ds_core_free(ptr) }
        func capiCall(_ op: String, _ args: String = "{}") -> [String: Any] {
            guard let cstr = ds_core_room_call(ptr, operation: op, argumentsJSON: args) else { return [:] }
            defer { ds_core_free_string(cstr) }
            let text = String(cString: cstr)
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
            return obj
        }
        for op in MatchRoomBridge.Operation.v2All {
            let res = capiCall(op)
            check((res["ok"] as? Bool) == false && (res["code"] as? String) == "v2GateDisabled",
                  "C ABI ds_core_room_call(\(op)) 默认 fail-closed 返回 v2GateDisabled")
        }
        if let viewPtr = ds_core_room_view_json(ptr) {
            defer { ds_core_free_string(viewPtr) }
            let view = bridgeV2DecodeView(String(cString: viewPtr))
            check(view == .idle, "C ABI ds_core_room_view_json 默认返回 schemaVersion 2 idle 视图")
        } else {
            check(false, "C ABI ds_core_room_view_json 不得返回 NULL")
        }
    } else {
        check(false, "ds_core_new() 必须返回有效指针")
    }

    // 现有 v1 建房/入房/关房在默认配置下完全不受影响，且响应不泄露任何 v2 专属键
    let v1Host = makeBridgeV2Node(seed: 0x2010, v2Gate: .disabled)
    let v1Member = makeBridgeV2Node(seed: 0x2011, v2Gate: .disabled)
    defer {
        v1Member.bridge.stop()
        v1Host.bridge.stop()
    }
    let created = bridgeV2Call(v1Host.bridge, "host_create", ["hostName": "V1 Host", "port": 0, "loopback": true])
    check(created.ok && created.json["roomID"] == nil && created.json["v2Safety"] == nil
          && created.json["pathKind"] == nil && created.json["p7Export"] == nil,
          "v1 host_create 正常且不泄露 v2 响应键")
    guard let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
        check(false, "v1 host_create 返回 roomCode 与 roomPort")
        return
    }
    let joined = bridgeV2Call(v1Member.bridge, "join", ["roomCode": code, "name": "V1 Member",
                                                        "hostAddress": "127.0.0.1", "port": port, "loopback": true])
    check(joined.ok, "v1 join 正常（code=\(joined.code ?? "ok")）")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(v1Member.bridge)?.protocolVersion == "msrm-v1"
            && bridgeV2DirectRoomView(v1Host.bridge)?.members.count == 2
    }, "v1 视图仍报告 protocol=msrm-v1 且成员数=2")
    check(bridgeV2Call(v1Host.bridge, "close_room").ok, "v1 close_room 正常收尾")

    // 静态锁序守卫：renderLocked / isInRoomLocked / readyBlockedLocked / roomMatchActiveLocked 绝不调用 v2Session 或 RoomV2RuntimeSession
    let bridgeURL = dsTestsRepoRoot().appendingPathComponent("Sources/DSCoreFFI/MatchRoomBridge.swift")
    if let source = try? String(contentsOf: bridgeURL, encoding: .utf8) {
        func extractBody(_ signature: String) -> String? {
            guard let start = source.range(of: signature),
                  let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
            var depth = 0
            var idx = open
            while idx < source.endIndex {
                if source[idx] == "{" { depth += 1 }
                if source[idx] == "}" {
                    depth -= 1
                    if depth == 0 { return String(source[open...idx]) }
                }
                idx = source.index(after: idx)
            }
            return nil
        }
        func stripComments(_ text: String) -> String {
            text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
                guard let marker = line.range(of: "//") else { return String(line) }
                return String(line[..<marker.lowerBound])
            }.joined(separator: "\n")
        }
        let lockedSignatures = [
            "func renderLocked(", "func isInRoomLocked(", "func readyBlockedLocked(",
            "func roomMatchActiveLocked(", "func liveV2ViewLocked(",
        ]
        for sig in lockedSignatures {
            if let body = extractBody(sig) {
                let code = stripComments(body)
                check(!code.contains("v2Session") && !code.contains("RoomV2RuntimeSession")
                      && !code.contains(".snapshotProjection(") && !code.contains(".snapshotView("),
                      "静态锁序守卫：`\(sig)` 在 core.lock/stateLock 内绝不调用 RoomV2RuntimeSession")
            } else {
                check(false, "静态锁序守卫：源码中未找到 `\(sig)`")
            }
        }
    } else {
        check(false, "静态锁序守卫：无法读取 Sources/DSCoreFFI/MatchRoomBridge.swift")
    }
}

// MARK: - ② v1 与 v2 活跃会话严格互斥

private func matchRoomBridgeV2MutualExclusionTests() {
    let node = makeBridgeV2Node(seed: 0x2101, v2Gate: .experimentalLoopbackOrLAN)
    defer { node.bridge.stop() }
    markBridgeV2RobotReady(node.bridge)

    // A) v1 活跃时，所有会启动/操控会话的 v2_* 命令一律拒返 v1Active
    let v1Created = bridgeV2Call(node.bridge, "host_create", ["hostName": "Active V1", "port": 0, "loopback": true])
    check(v1Created.ok, "互斥前置：opt-in 桥在未启动 v2 时仍可正常开 v1 房间")
    for op in [
        MatchRoomBridge.Operation.v2HostCreate,
        MatchRoomBridge.Operation.v2MemberJoin,
        MatchRoomBridge.Operation.v2Poll,
        MatchRoomBridge.Operation.v2TriggerSpaceEstop,
        MatchRoomBridge.Operation.v2TriggerReturnDisable,
        MatchRoomBridge.Operation.v2ResetLocalEstop,
        MatchRoomBridge.Operation.v2ExportP7Bundle,
        MatchRoomBridge.Operation.v2Stop,
    ] {
        let args: [String: Any]
        switch op {
        case MatchRoomBridge.Operation.v2HostCreate:
            args = ["displayName": "Conflict V2"]
        case MatchRoomBridge.Operation.v2MemberJoin:
            args = ["roomCode": "123456", "displayName": "Conflict V2", "hostAddress": "127.0.0.1", "port": 19795]
        case MatchRoomBridge.Operation.v2ExportP7Bundle:
            args = ["directory": "/tmp/never-exported-v1-active"]
        default:
            args = [:]
        }
        let res = bridgeV2Call(node.bridge, op, args)
        check(!res.ok && res.code == "v1Active",
              "v1 活跃时 \(op) 必须拒返 v1Active（实际 ok=\(res.ok) code=\(res.code ?? "nil")）")
    }
    check(bridgeV2DirectRoomView(node.bridge)?.protocolVersion == "msrm-v1",
          "v2 拒返后 v1 房间状态完全不受影响")
    check(bridgeV2Call(node.bridge, "close_room").ok, "关闭 v1 房间后回到空闲")

    // B) v2 活跃时，所有 v1 房间操作一律拒返 v2Active，但 status 与 interfaces 照常可用
    let v2Created = bridgeV2Call(node.bridge, "v2_host_create", ["displayName": "Active V2", "port": 0, "loopback": true])
    check(v2Created.ok && (v2Created.json["roomCode"] as? String)?.count == 6,
          "关闭 v1 后可立即通过 v2_host_create 启动 v2 房间（code=\(v2Created.code ?? "ok")）")
    check(bridgeV2DirectRoomView(node.bridge)?.protocolVersion == "msrm-v2",
          "v2 活跃时 roomViewJSON 报告 protocol=msrm-v2")

    // 重复建房 / 入房被拒 v2Active
    check(bridgeV2Call(node.bridge, "v2_host_create", ["displayName": "Dup V2"]).code == "v2Active",
          "v2 已活跃时重复 v2_host_create 拒返 v2Active")
    check(bridgeV2Call(node.bridge, "v2_member_join", ["roomCode": "123456", "displayName": "Dup M",
                                                       "hostAddress": "127.0.0.1", "port": 19795]).code == "v2Active",
          "v2 已活跃时 v2_member_join 拒返 v2Active")

    let v1Cases: [(String, [String: Any])] = [
        ("host_create", ["hostName": "Blocked V1", "port": 0, "loopback": true]),
        ("discovery_start", ["roomCode": "123456", "port": 19795, "loopback": true]),
        ("join", ["roomCode": "123456", "name": "Blocked V1", "hostAddress": "127.0.0.1", "port": 19795]),
        ("leave", [:]),
        ("kick_member", ["memberID": 2]),
        ("set_ready", ["ready": true]),
        ("assign_station", ["memberID": 1, "station": 0]),
        ("set_edit_grant", ["memberID": 2, "phase": 0, "allowed": true]),
        ("set_duration", ["phase": 0, "seconds": 15]),
        ("start_match", [:]),
        ("abort_match", [:]),
        ("return_to_lobby", [:]),
        ("close_room", [:]),
    ]
    for (op, args) in v1Cases {
        let res = bridgeV2Call(node.bridge, op, args)
        check(!res.ok && res.code == "v2Active",
              "v2 活跃时 v1 命令 \(op) 必须拒返 v2Active（实际 ok=\(res.ok) code=\(res.code ?? "nil")）")
    }
    check(bridgeV2Call(node.bridge, "status").ok && bridgeV2Call(node.bridge, "interfaces").ok,
          "v2 活跃时只读命令 status 与 interfaces 仍正常返回")

    // C) v2_stop 后回到空闲，v1 可再次启动
    check(bridgeV2Call(node.bridge, "v2_stop").ok, "v2_stop 成功停止 v2 会话")
    check(bridgeV2DirectRoomView(node.bridge) == .idle, "v2_stop 后视图恢复 idle")
    let v1Again = bridgeV2Call(node.bridge, "host_create", ["hostName": "V1 Restored", "port": 0, "loopback": true])
    check(v1Again.ok && bridgeV2DirectRoomView(node.bridge)?.protocolVersion == "msrm-v1",
          "v2_stop 后可干净切回 v1 建房")
    _ = bridgeV2Call(node.bridge, "close_room")
}

// MARK: - ③ 房主 + 2 成员多路（Ethernet + Wi-Fi）建房、入房、加路、删路、开赛不断局与收尾

private func matchRoomBridgeV2MultipathLifecycleTests() {
    let classifier = BridgeV2SequentialClassifier([.ethernet, .wifi, .ethernet])
    let host = makeBridgeV2Node(seed: 0x2201, pathClassifier: { classifier.classify($0) })
    let memberA = makeBridgeV2Node(seed: 0x2202)
    let memberB = makeBridgeV2Node(seed: 0x2203)
    defer {
        _ = bridgeV2Call(memberB.bridge, "v2_stop")
        _ = bridgeV2Call(memberA.bridge, "v2_stop")
        _ = bridgeV2Call(host.bridge, "v2_stop")
        memberB.bridge.stop()
        memberA.bridge.stop()
        host.bridge.stop()
    }

    markBridgeV2RobotReady(host.bridge)
    markBridgeV2RobotReady(memberA.bridge)
    markBridgeV2RobotReady(memberB.bridge)

    let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "Host Multi", "port": 0, "loopback": true])
    check(created.ok, "v2_host_create 成功（code=\(created.code ?? "ok")）")
    guard let code = created.json["roomCode"] as? String,
          let port = created.json["roomPort"] as? Int, port > 0,
          let roomIDStr = created.json["roomID"] as? String,
          RoomUInt64Decimal.parse(roomIDStr) != nil else {
        check(false, "v2_host_create 返回有效 roomCode、临时端口与十进制 roomID")
        return
    }

    // 成员 A 经 Ethernet 入房（因果屏障：先等主机侧确认成员 A 的 ethernet 链路再加 Wi-Fi）
    let joinA = bridgeV2Call(memberA.bridge, "v2_member_join", [
        "roomCode": code,
        "displayName": "Member Alpha",
        "hostAddress": "127.0.0.1",
        "port": port,
        "pathKind": "ethernet",
        "loopback": true,
    ])
    check(joinA.ok && (joinA.json["pathKind"] as? String) == "ethernet"
          && (joinA.json["pathInstanceID"] as? String) == "1",
          "成员 A 首路 Ethernet 入房成功（code=\(joinA.code ?? "ok")）")

    var idA: UInt32?
    check(bridgeV2Wait(4) {
        guard let mView = bridgeV2DirectRoomView(memberA.bridge), let localID = mView.localMemberID else { return false }
        idA = localID
        guard let hView = bridgeV2DirectRoomView(host.bridge),
              let entry = hView.members.first(where: { $0.memberID == localID }) else { return false }
        return entry.roomLinks.contains { $0.kind == "ethernet" && $0.state == "available" }
    }, "房主与成员 A 在 P5 视图中均观测到 Ethernet 路径可用")
    guard let memberAID = idA else { return }

    // 成员 A 复用已存房主端点并联第 2 条 Wi-Fi 路径
    let addWifi = bridgeV2Call(memberA.bridge, "v2_member_add_path", ["pathKind": "wifi", "loopback": true])
    check(addWifi.ok && (addWifi.json["pathKind"] as? String) == "wifi",
          "成员 A 并联第 2 条 Wi-Fi 路径成功（code=\(addWifi.code ?? "ok")）")
    guard let wifiInstanceID = addWifi.json["pathInstanceID"] as? String else {
        check(false, "v2_member_add_path 返回 pathInstanceID")
        return
    }
    check(bridgeV2Wait(4) {
        guard let hView = bridgeV2DirectRoomView(host.bridge),
              let entry = hView.members.first(where: { $0.memberID == memberAID }) else { return false }
        return entry.roomLinks.contains { $0.kind == "ethernet" && $0.state == "available" }
            && entry.roomLinks.contains { $0.kind == "wifi" && $0.state == "available" }
    }, "房主 P5 视图同时呈现成员 A 的 Ethernet 与 Wi-Fi 两条 available 路径")

    // 角色与参数边界检查
    check(bridgeV2Call(memberA.bridge, "v2_member_add_path", ["pathKind": "bluetooth"]).code == "v2InvalidPathKind",
          "TCP add_path 拒绝 bluetooth")
    check(bridgeV2Call(host.bridge, "v2_member_add_path", ["hostAddress": "127.0.0.1", "port": port, "pathKind": "wifi"]).code == "v2WrongRole",
          "房主调用 v2_member_add_path 拒返 v2WrongRole")
    check(bridgeV2Call(memberA.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 0]).code == "v2WrongRole",
          "成员调用 v2_assign_station 拒返 v2WrongRole")
    check(bridgeV2Call(memberA.bridge, "v2_member_drop_path", ["pathKind": "wifi", "instanceID": 999]).code == "v2PathNotFound",
          "删除不存在的链路句柄拒返 v2PathNotFound")

    // 成员 B 经 Ethernet 入房
    let joinB = bridgeV2Call(memberB.bridge, "v2_member_join", [
        "roomCode": code,
        "displayName": "Member Beta",
        "hostAddress": "127.0.0.1",
        "port": port,
        "pathKind": "ethernet",
        "loopback": true,
    ])
    check(joinB.ok, "成员 B 入房成功")
    var idB: UInt32?
    check(bridgeV2Wait(4) {
        guard let mView = bridgeV2DirectRoomView(memberB.bridge), let localID = mView.localMemberID else { return false }
        idB = localID
        return bridgeV2DirectRoomView(host.bridge)?.members.count == 3
    }, "3 节点均已入房（房主视图 3 名成员）")
    guard let memberBID = idB else { return }

    // 站位分配、支持取消站位（station: null）与变更站位自动清 Ready
    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 1, "station": 0]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 1]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 3]).ok,
          "房主为 3 名成员分配红1/红2/蓝1 站位")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == 1
            && bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.station == 3
    }, "成员侧同步收到站位分配")

    // 取消成员 A 站位再重新分配，验证 v2 原生支持 nil 站位
    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": NSNull()]).ok,
          "v2_assign_station 支持传 null 取消站位")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == nil
    }, "成员 A 视图反映 station == null")
    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 1]).ok,
          "重新为成员 A 分配红2")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == 1
    }, "成员 A 重新同步红2")

    // 3 节点全部 Ready，核对 status、pollJSON、roomViewJSON 三路一致
    check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberA.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).ok,
          "3 节点全部置 Ready 成功")
    check(bridgeV2Wait(3) {
        guard let hView = bridgeV2RoomViewFromStatus(host.bridge),
              let aView = bridgeV2RoomViewFromStatus(memberA.bridge),
              let bView = bridgeV2RoomViewFromStatus(memberB.bridge) else { return false }
        return hView.members.count == 3 && hView.members.allSatisfy(\.ready)
            && aView.members.count == 3 && aView.members.allSatisfy(\.ready)
            && bView.members.count == 3 && bView.members.allSatisfy(\.ready)
    }, "3 节点均在 P5 视图中确认全员 Ready")

    // 验证星形拓扑诚实性：成员 A 不伪造对成员 B 的直接链路或直接在线状态
    if let aView = bridgeV2DirectRoomView(memberA.bridge) {
        let bFromA = aView.members.first(where: { $0.memberID == memberBID })
        check(bFromA?.presence.state == "unknown" && bFromA?.roomLinks.isEmpty == true,
              "星形拓扑：成员 A 不伪造与成员 B 的直连链路")
        check(aView.protocolVersion == "msrm-v2" && aView.source == "v2Authority" && !aView.stale,
              "成员 A 视图报告 protocol=msrm-v2、source=v2Authority、stale=false")
    }

    // 开赛进入 running，运行态锁自动生效
    let started = bridgeV2Call(host.bridge, "v2_start_match", ["matchID": 1, "phase": "auto"])
    check(started.ok, "房主经 v2_start_match 开启第 1 局（code=\(started.code ?? "ok")）")
    check(bridgeV2Wait(3) {
        let hPoll = bridgeV2PollStatus(host.bridge)
        let aPoll = bridgeV2PollStatus(memberA.bridge)
        let bPoll = bridgeV2PollStatus(memberB.bridge)
        return hPoll.room?.run.state == "running" && hPoll.configLocked
            && aPoll.room?.run.state == "running" && aPoll.configLocked
            && bPoll.room?.run.state == "running" && bPoll.configLocked
    }, "3 节点均进入 running 第 1 局且 CoreBridge 运行态配置锁生效")

    // 成员 A 仅断开 Wi-Fi 路径（保留 Ethernet）：房间与进行中的局次均不中断、零失能、零急停
    let dropWifi = bridgeV2Call(memberA.bridge, "v2_member_drop_path", [
        "pathKind": "wifi",
        "instanceID": wifiInstanceID,
    ])
    check(dropWifi.ok, "成员 A 可控断开 Wi-Fi 路径（code=\(dropWifi.code ?? "ok")）")
    check(bridgeV2Wait(3) {
        guard let hView = bridgeV2DirectRoomView(host.bridge),
              let entry = hView.members.first(where: { $0.memberID == memberAID }) else { return false }
        return entry.roomLinks.contains { $0.kind == "wifi" && $0.state == "down" }
            && entry.roomLinks.contains { $0.kind == "ethernet" && $0.state == "available" }
    }, "房主视图反映成员 A Wi-Fi=down 且 Ethernet=available")

    for _ in 0..<4 {
        Thread.sleep(forTimeInterval: 0.13)
        _ = bridgeV2Call(host.bridge, "v2_poll")
        _ = bridgeV2Call(memberA.bridge, "v2_poll")
        _ = bridgeV2Call(memberB.bridge, "v2_poll")
    }
    check(bridgeV2PollStatus(host.bridge).room?.run.state == "running"
          && bridgeV2PollStatus(memberA.bridge).room?.run.state == "running"
          && bridgeV2PollStatus(memberB.bridge).room?.run.state == "running",
          "多路单路掉线后 3 节点继续保持第 1 局 running")
    check(host.probe.count == 0 && memberA.probe.count == 0 && memberB.probe.count == 0
          && !bridgeV2PollStatus(host.bridge).estopLatched
          && !bridgeV2PollStatus(memberA.bridge).estopLatched
          && !bridgeV2PollStatus(memberB.bridge).estopLatched,
          "单路掉线触发零失能、零急停")

    // 房主中止本局并回大厅（不锁存急停）
    check(bridgeV2Call(host.bridge, "v2_abort_match").ok, "房主 v2_abort_match 成功")
    check(bridgeV2Wait(3) {
        bridgeV2PollStatus(memberA.bridge).room?.run.state == "aborted"
            && bridgeV2PollStatus(memberB.bridge).room?.run.state == "aborted"
    }, "成员收到房主中止进入 aborted")
    check(!bridgeV2PollStatus(host.bridge).estopLatched
          && !bridgeV2PollStatus(memberA.bridge).estopLatched
          && !bridgeV2PollStatus(memberB.bridge).estopLatched,
          "房主中止本局绝不锁存急停")
    check(bridgeV2Call(host.bridge, "v2_return_to_lobby").ok, "房主 v2_return_to_lobby 回大厅成功")
}

// MARK: - ④ Space 全场急停：本机优先锁存 + 3 节点扇出 + 无远端复位 + v2_stop 不解锁

private func matchRoomBridgeV2SpaceEstopAndNoRemoteResetTests() {
    let host = makeBridgeV2Node(seed: 0x2301)
    let memberA = makeBridgeV2Node(seed: 0x2302)
    let memberB = makeBridgeV2Node(seed: 0x2303)
    defer {
        _ = bridgeV2Call(memberB.bridge, "v2_stop")
        _ = bridgeV2Call(memberA.bridge, "v2_stop")
        _ = bridgeV2Call(host.bridge, "v2_stop")
        memberB.bridge.stop()
        memberA.bridge.stop()
        host.bridge.stop()
    }

    // 成员 B 先不连机器人：验证安全门拒返 Ready（绝不绕过 SafetyGate）
    markBridgeV2RobotReady(host.bridge)
    markBridgeV2RobotReady(memberA.bridge)

    let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "EStop Host", "port": 0, "loopback": true])
    guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
        check(false, "E-stop 房主建房成功")
        return
    }
    check(bridgeV2Call(memberA.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "Origin A", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
    ]).ok, "成员 A 入房成功")
    check(bridgeV2Call(memberB.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "Peer B", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
    ]).ok, "成员 B 入房成功")

    var idA: UInt32?
    var idB: UInt32?
    check(bridgeV2Wait(4) {
        idA = bridgeV2DirectRoomView(memberA.bridge)?.localMemberID
        idB = bridgeV2DirectRoomView(memberB.bridge)?.localMemberID
        return idA != nil && idB != nil && bridgeV2DirectRoomView(host.bridge)?.members.count == 3
    }, "3 节点均已入房")
    guard let memberAID = idA, let memberBID = idB else { return }

    // 未连机器人的成员 B 即使分了站位也被 SafetyGate 拒返 Ready
    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 3]).ok, "先给未连机器人的成员 B 分站位")
    check(bridgeV2Wait(3) { bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.station == 3 },
          "成员 B 同步收到站位")
    check(bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).code == "v2OperationRejected",
          "机器人未连接时 v2_set_ready(true) 被本地安全门拒返")
    markBridgeV2RobotReady(memberB.bridge)

    // 大厅未开赛状态：成员 A 按下 Space 必须立即本机优先锁存（CoreBridgeRoomSafetySink）并扇出全部 3 节点
    host.probe.reset()
    memberA.probe.reset()
    memberB.probe.reset()

    let estopReply = bridgeV2Call(memberA.bridge, "v2_trigger_space_estop", ["scope": "global"])
    check(estopReply.ok, "成员 A 触发 v2_trigger_space_estop 成功")
    let aAfterImmediate = bridgeV2PollStatus(memberA.bridge)
    check(aAfterImmediate.estopLatched && !aAfterImmediate.canEnable && memberA.probe.count >= 1,
          "发起端成员 A 在命令返回前已同步完成 CoreBridge 本机急停锁存与补发失能帧（latched=\(aAfterImmediate.estopLatched), probes=\(memberA.probe.count)）")
    if let aLocal = bridgeV2RoomViewFromStatus(memberA.bridge)?.members.first(where: { $0.memberID == memberAID }) {
        check(aLocal.emergency.state == "latched" && aLocal.emergency.evidence == "localDirect"
              && aLocal.emergency.originMemberID == memberAID && aLocal.emergency.incidentSequence == "1",
              "成员 A P5 视图记录 localDirect 锁存与事件键 origin=\(memberAID), seq=1")
    } else {
        check(false, "成员 A P5 视图包含本机条目")
    }

    // 等待 TCP 转发令房主与成员 B 全部在 CoreBridge 侧锁存
    check(bridgeV2Wait(4) {
        bridgeV2PollStatus(host.bridge).estopLatched
            && bridgeV2PollStatus(memberB.bridge).estopLatched
            && bridgeV2DirectRoomView(host.bridge)?.members.first(where: { $0.memberID == 1 })?.emergency.state == "latched"
            && bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.emergency.state == "latched"
    }, "Space 全场急停经真实回环 TCP 扇出锁存全部 3 台 CoreBridge")
    check(host.probe.count >= 1 && memberB.probe.count >= 1,
          "房主与成员 B 均经 CoreBridgeRoomSafetySink 同步补发失能帧")
    for (label, bridge, expectedLocalID) in [("host", host.bridge, UInt32(1)), ("memberB", memberB.bridge, memberBID)] {
        let local = bridgeV2DirectRoomView(bridge)?.members.first(where: { $0.memberID == expectedLocalID })
        check(local?.emergency.state == "latched" && local?.emergency.evidence == "localDirect"
              && local?.emergency.originMemberID == memberAID && local?.emergency.incidentSequence == "1",
              "\(label) P5 视图记录 origin=\(memberAID), seq=1")
    }

    // 远端复位绝不生效：成员 A 与房主各自本机复位后，成员 B 仍保持锁存且不能 Ready / 不能使能
    check(bridgeV2Call(memberA.bridge, "v2_reset_local_estop").ok, "成员 A 显式本机复位成功")
    check(!bridgeV2PollStatus(memberA.bridge).estopLatched, "成员 A 本机急停已解除")
    check(bridgeV2Call(host.bridge, "v2_reset_local_estop").ok, "房主显式本机复位成功")
    check(!bridgeV2PollStatus(host.bridge).estopLatched, "房主本机急停已解除")
    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 4]).ok,
          "房主复位后下发普通站位更新")
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 0.06)
        _ = bridgeV2Call(host.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberA.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberB.bridge, "v2_poll", ["force": true])
    }
    let bStillLatched = bridgeV2PollStatus(memberB.bridge)
    check(bStillLatched.estopLatched && !bStillLatched.canEnable,
          "对端复位与房主更新绝不解除成员 B 的本机急停锁存")
    check(bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).code == "v2OperationRejected",
          "锁存期间成员 B 无法 Ready")

    // v2_stop 绝不解除本机急停锁存；停机后本机仍可显式人工复位
    check(bridgeV2Call(memberB.bridge, "v2_stop").ok, "锁存期间成员 B 执行 v2_stop")
    check(bridgeV2PollStatus(memberB.bridge).estopLatched && bridgeV2DirectRoomView(memberB.bridge) == .idle,
          "v2_stop 释放房间会话但绝不解除既有本机急停锁存")
    check(bridgeV2Call(memberB.bridge, "v2_reset_local_estop").ok, "v2_stop 后仍允许本机显式人工复位")
    check(!bridgeV2PollStatus(memberB.bridge).estopLatched, "本机显式人工复位后解除急停锁存")
}

// MARK: - ⑤ Return 仅本机失能，不锁存急停，不干扰对端

private func matchRoomBridgeV2ReturnLocalDisableTests() {
    let host = makeBridgeV2Node(seed: 0x2401)
    let memberA = makeBridgeV2Node(seed: 0x2402)
    let memberB = makeBridgeV2Node(seed: 0x2403)
    defer {
        _ = bridgeV2Call(memberB.bridge, "v2_stop")
        _ = bridgeV2Call(memberA.bridge, "v2_stop")
        _ = bridgeV2Call(host.bridge, "v2_stop")
        memberB.bridge.stop()
        memberA.bridge.stop()
        host.bridge.stop()
    }

    markBridgeV2RobotReady(host.bridge)
    markBridgeV2RobotReady(memberA.bridge)
    markBridgeV2RobotReady(memberB.bridge)

    let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "Return Host", "port": 0, "loopback": true])
    guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
        check(false, "Return 房主建房成功")
        return
    }
    check(bridgeV2Call(memberA.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "Return A", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
    ]).ok, "成员 A 入房")
    check(bridgeV2Call(memberB.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "Return B", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
    ]).ok, "成员 B 入房")

    var idA: UInt32?
    var idB: UInt32?
    check(bridgeV2Wait(4) {
        idA = bridgeV2DirectRoomView(memberA.bridge)?.localMemberID
        idB = bridgeV2DirectRoomView(memberB.bridge)?.localMemberID
        return idA != nil && idB != nil
    }, "两名成员入房完成")
    guard let memberAID = idA, let memberBID = idB else { return }

    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 1, "station": 0]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 1]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 3]).ok,
          "分配 3 人站位")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == 1
            && bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.station == 3
    }, "站位同步")
    check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberA.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).ok,
          "3 人置 Ready")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(host.bridge)?.members.allSatisfy(\.ready) == true
    }, "房主确认全员 Ready")
    check(bridgeV2Call(host.bridge, "v2_start_match", ["matchID": 1, "phase": "auto"]).ok, "开赛")
    check(bridgeV2Wait(3) {
        bridgeV2PollStatus(memberA.bridge).room?.run.state == "running"
            && bridgeV2PollStatus(memberB.bridge).room?.run.state == "running"
    }, "全员进入 running")

    host.probe.reset()
    memberA.probe.reset()
    memberB.probe.reset()

    let retReply = bridgeV2Call(memberA.bridge, "v2_trigger_return_disable", ["scope": "foreground"])
    check(retReply.ok, "成员 A 触发 v2_trigger_return_disable 成功")
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 0.06)
        _ = bridgeV2Call(host.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberA.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberB.bridge, "v2_poll", ["force": true])
    }

    let aPoll = bridgeV2PollStatus(memberA.bridge)
    let hPoll = bridgeV2PollStatus(host.bridge)
    let bPoll = bridgeV2PollStatus(memberB.bridge)
    let aSafety = retReply.json["v2Safety"] as? [String: Any]
    let aSemantics = aSafety?["stopSemantics"] as? [String: Any]
    check((aSafety?["localSafetyActuationCount"] as? Int) == 0
          && (aSemantics?["localDisableActive"] as? Bool) == true
          && (aSemantics?["lastStopSemantic"] as? String) == "localDisable"
          && (aSemantics?["roomGlobalEmergencyLatched"] as? Bool) == false
          && !aPoll.estopLatched && aPoll.room?.run.state == "aborted",
          "成员 A Return 仅触发本机失能并中止本机局次，不锁存急停（safety=\(String(describing: aSafety))）")
    check(host.probe.count == 0 && memberB.probe.count == 0
          && !hPoll.estopLatched && !bPoll.estopLatched
          && hPoll.room?.run.state == "running" && bPoll.room?.run.state == "running",
          "成员 A Return 绝不向房主或其他成员传播急停，其余节点照常保持 running")

    // 中止局次并回大厅后，在成员 A 机器人真实使能态下按 Return：验证 CoreBridge 当帧落下 enabled 并补发失能帧，仍不锁存急停
    check(bridgeV2Call(host.bridge, "v2_abort_match").ok
          && bridgeV2Call(host.bridge, "v2_return_to_lobby").ok,
          "房主中止本局并回大厅")
    check(bridgeV2Wait(3) { bridgeV2PollStatus(memberA.bridge).configLocked == false },
          "回大厅后成员 A 解除运行态锁")
    memberA.bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(bridgeV2PollStatus(memberA.bridge).enabled, "前置：成员 A 本机机器人已进入使能态")
    memberA.probe.reset()
    host.probe.reset()
    memberB.probe.reset()
    check(bridgeV2Call(memberA.bridge, "v2_trigger_return_disable", ["scope": "foreground"]).ok,
          "使能态成员 A 触发 v2_trigger_return_disable 成功")
    let aAfterDisable = bridgeV2PollStatus(memberA.bridge)
    check(!aAfterDisable.enabled && !aAfterDisable.estopLatched && memberA.probe.count >= 1,
          "使能态按 Return 经 CoreBridgeRoomSafetySink 当帧落下 enabled 并补发失能帧，绝不锁存急停")
    check(host.probe.count == 0 && memberB.probe.count == 0
          && !bridgeV2PollStatus(host.bridge).estopLatched && !bridgeV2PollStatus(memberB.bridge).estopLatched,
          "使能态按 Return 绝不影响房主或其他成员")
}

// MARK: - ⑥ 房主过期只读清 Ready（#611）与单调钟/墙钟严格分离（#583）

private func matchRoomBridgeV2StaleReadyAndWallClockTests() {
    // Part A：真实 TCP 房主主动断开后，成员视图标记 stale 并清零全部成员展示 Ready，不伪造急停
    do {
        let host = makeBridgeV2Node(seed: 0x2501)
        let memberA = makeBridgeV2Node(seed: 0x2502)
        let memberB = makeBridgeV2Node(seed: 0x2503)
        defer {
            _ = bridgeV2Call(memberB.bridge, "v2_stop")
            _ = bridgeV2Call(memberA.bridge, "v2_stop")
            _ = bridgeV2Call(host.bridge, "v2_stop")
            memberB.bridge.stop()
            memberA.bridge.stop()
            host.bridge.stop()
        }

        markBridgeV2RobotReady(host.bridge)
        markBridgeV2RobotReady(memberA.bridge)
        markBridgeV2RobotReady(memberB.bridge)

        let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "Stale Host", "port": 0, "loopback": true])
        guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
            check(false, "Part A 房主建房成功")
            return
        }
        check(bridgeV2Call(memberA.bridge, "v2_member_join", [
            "roomCode": code, "displayName": "Member A", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
        ]).ok, "Part A 成员 A 入房")
        check(bridgeV2Call(memberB.bridge, "v2_member_join", [
            "roomCode": code, "displayName": "Member B", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
        ]).ok, "Part A 成员 B 入房")

        var idA: UInt32?
        var idB: UInt32?
        check(bridgeV2Wait(4) {
            idA = bridgeV2DirectRoomView(memberA.bridge)?.localMemberID
            idB = bridgeV2DirectRoomView(memberB.bridge)?.localMemberID
            return idA != nil && idB != nil
        }, "Part A 成员入房完成")
        guard let memberAID = idA, let memberBID = idB else { return }

        check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 1, "station": 0]).ok
              && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 1]).ok
              && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 3]).ok,
              "Part A 分配站位")
        check(bridgeV2Wait(3) {
            bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == 1
                && bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.station == 3
        }, "Part A 站位同步")
        check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok
              && bridgeV2Call(memberA.bridge, "v2_set_ready", ["ready": true]).ok
              && bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).ok,
              "Part A 全员置 Ready")
        check(bridgeV2Wait(3) {
            guard let aView = bridgeV2DirectRoomView(memberA.bridge),
                  let bView = bridgeV2DirectRoomView(memberB.bridge) else { return false }
            return !aView.stale && aView.members.count == 3 && aView.members.allSatisfy(\.ready)
                && !bView.stale && bView.members.count == 3 && bView.members.allSatisfy(\.ready)
        }, "Part A 房主在线时两名成员均显示全员 Ready")

        // 房主主动断开
        check(bridgeV2Call(host.bridge, "v2_stop").ok, "Part A 房主断开")
        check(bridgeV2Wait(4, poll: {
            _ = bridgeV2Call(memberA.bridge, "v2_poll", ["force": true])
            _ = bridgeV2Call(memberB.bridge, "v2_poll", ["force": true])
        }) {
            bridgeV2DirectRoomView(memberA.bridge)?.stale == true
                && bridgeV2DirectRoomView(memberB.bridge)?.stale == true
        }, "Part A 房主断开后两名成员均进入 stale")

        for (label, node) in [("memberA", memberA), ("memberB", memberB)] {
            let directView = bridgeV2DirectRoomView(node.bridge)
            let statusView = bridgeV2RoomViewFromStatus(node.bridge)
            check(directView?.stale == true && directView?.members.count == 3
                  && directView?.members.allSatisfy { !$0.ready } == true,
                  "Part A \(label) 直读 roomViewJSON 清零全部成员展示 Ready（#611）")
            check(statusView?.stale == true && statusView?.members.allSatisfy { !$0.ready } == true,
                  "Part A \(label) status 视图清零全部成员展示 Ready（#611）")
            check(!bridgeV2PollStatus(node.bridge).estopLatched,
                  "Part A \(label) 房主失联归类为 roomLinkLoss，绝不伪造急停")
        }
    }

    // Part B：可控单调钟与可控墙钟（#583）+ 未调用 v2_poll 的只读过期清 Ready（#611）
    do {
        let hostMono = BridgeV2Clock(start: 100.0)
        let memberMono = BridgeV2Clock(start: 100.0)
        let wall = BridgeV2WallClock(start: 1_767_225_600.0)
        let timings = MatchRoomMultilinkAggregator.Timings(
            heartbeatInterval: 0.2,
            proofLifetime: 0.6,
            peerTimeout: 1.5,
            stateConfirmationTimeout: 1.0
        )
        let host = makeBridgeV2Node(seed: 0x2511, clock: hostMono, wallClockNow: { wall.now() }, v2Timings: timings)
        let member = makeBridgeV2Node(seed: 0x2512, clock: memberMono, wallClockNow: { wall.now() }, v2Timings: timings)
        defer {
            _ = bridgeV2Call(member.bridge, "v2_stop")
            _ = bridgeV2Call(host.bridge, "v2_stop")
            member.bridge.stop()
            host.bridge.stop()
        }

        markBridgeV2RobotReady(host.bridge)
        markBridgeV2RobotReady(member.bridge)

        let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "Clock Host", "port": 0, "loopback": true])
        guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
            check(false, "Part B 时钟测试房主建房成功")
            return
        }
        check(bridgeV2Call(member.bridge, "v2_member_join", [
            "roomCode": code, "displayName": "Clock Member", "hostAddress": "127.0.0.1", "port": port, "loopback": true,
        ]).ok, "Part B 成员入房")
        check(bridgeV2Wait(4) { bridgeV2DirectRoomView(member.bridge)?.localMemberID == 2 }, "Part B 成员收到 memberID=2")

        check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 1, "station": 0]).ok
              && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 2, "station": 1]).ok,
              "Part B 分配站位")
        check(bridgeV2Wait(3) {
            bridgeV2DirectRoomView(member.bridge)?.members.first(where: { $0.memberID == 2 })?.station == 1
        }, "Part B 成员同步站位")
        check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok
              && bridgeV2Call(member.bridge, "v2_set_ready", ["ready": true]).ok,
              "Part B 双方置 Ready")
        check(bridgeV2Wait(3) {
            bridgeV2DirectRoomView(member.bridge)?.members.allSatisfy(\.ready) == true
        }, "Part B 成员确认双方 Ready")

        // 推进两次心跳确认，确保单调时钟锚点新鲜
        hostMono.advance(by: 0.25)
        memberMono.advance(by: 0.25)
        _ = bridgeV2Call(host.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(member.bridge, "v2_poll", ["force": true])
        Thread.sleep(forTimeInterval: 0.08)
        hostMono.advance(by: 0.25)
        memberMono.advance(by: 0.25)
        _ = bridgeV2Call(host.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(member.bridge, "v2_poll", ["force": true])
        check(bridgeV2Wait(2) {
            guard let v = bridgeV2RoomViewFromStatus(member.bridge) else { return false }
            return !v.stale && v.updatedAtMs == "1767225600000" && v.members.allSatisfy(\.ready)
        }, "Part B 正常新鲜态：stale=false、updatedAtMs 取自墙钟、全员 Ready")

        // 1) 墙钟大幅倒退：不影响单调在线性（#583），status 与直读 roomViewJSON/pollJSON 均同步反映新墙钟
        wall.set(1_767_200_000.0)
        let backDirect = bridgeV2DirectRoomView(member.bridge)
        let backPoll = bridgeV2PollStatus(member.bridge).room?.view
        let backStatus = bridgeV2RoomViewFromStatus(member.bridge)
        check(backDirect?.stale == false && backDirect?.updatedAtMs == "1767200000000"
              && backDirect?.members.allSatisfy(\.ready) == true
              && (backDirect?.members.first(where: { $0.memberID == 1 })?.presence.updatedAtMs.flatMap(RoomUInt64Decimal.parse) ?? UInt64.max) <= 1_767_200_000_000,
              "Part B 墙钟倒退后直读 roomViewJSON 仍保持新鲜在线且远端时间戳同步对齐新墙钟（#583）")
        check(backPoll?.stale == false && backPoll?.updatedAtMs == "1767200000000"
              && backStatus?.stale == false && backStatus?.updatedAtMs == "1767200000000",
              "Part B 墙钟倒退后 pollJSON 与 status 均保持新鲜在线（#583）")

        // 2) 墙钟变为 NaN：updatedAtMs 输出 nil，绝不把单调钟 100.5 冒充为时间戳（#583）
        wall.set(.nan)
        let nanDirect = bridgeV2DirectRoomView(member.bridge)
        let nanStatus = bridgeV2RoomViewFromStatus(member.bridge)
        check(nanDirect?.stale == false && nanDirect?.updatedAtMs == nil
              && nanDirect?.members.allSatisfy(\.ready) == true,
              "Part B 墙钟 NaN 时直读 roomViewJSON 输出 updatedAtMs=nil 且保持新鲜在线（#583）")
        check(nanStatus?.stale == false && nanStatus?.updatedAtMs == nil
              && nanStatus?.members.allSatisfy(\.ready) == true,
              "Part B 墙钟 NaN 时 status 输出 updatedAtMs=nil 且绝不泄露单调钟（#583）")

        // 2b) 回归：stateConfirmationTimeout(1.0s) <= hbAge(1.1s) < peerTimeout(1.5s) 且收到新状态确认时，绝不误判为 stale
        wall.set(1_767_225_610.0)
        let revBeforeMidWindow = RoomUInt64Decimal.parse(bridgeV2RoomViewFromStatus(member.bridge)?.revision ?? "0") ?? 0
        hostMono.advance(by: 0.1)
        memberMono.advance(by: 1.1)
        check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": false]).ok
              && bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok,
              "Part B 房主在成员侧 hbAge=1.1s 时发送新状态确认（不发心跳）")
        let midOK = bridgeV2Wait(3) {
            guard let v = bridgeV2RoomViewFromStatus(member.bridge),
                  let rev = RoomUInt64Decimal.parse(v.revision) else { return false }
            return rev >= revBeforeMidWindow + 2 && !v.stale && v.members.allSatisfy(\.ready)
        }
        let midSnap = bridgeV2RoomViewFromStatus(member.bridge)
        let midHostPresenceMs = midSnap?.members.first(where: { $0.memberID == 1 })?.presence.updatedAtMs.flatMap(RoomUInt64Decimal.parse)
        let midUpdatedAtMs = midSnap?.updatedAtMs.flatMap(RoomUInt64Decimal.parse)
        let midHbAgeMs: UInt64? = (midUpdatedAtMs != nil && midHostPresenceMs != nil && midUpdatedAtMs! >= midHostPresenceMs!)
            ? (midUpdatedAtMs! - midHostPresenceMs!) : nil
        check(midOK && midHbAgeMs == 1100,
              "Part B hbAge(1.1s) 介于 stateConfirmationTimeout(1.0s) 与 peerTimeout(1.5s) 之间且状态新鲜时，status 保持非 stale 且全员 Ready（beforeRev=\(revBeforeMidWindow), rev=\(midSnap?.revision ?? "nil"), stale=\(String(describing: midSnap?.stale)), hbAgeMs=\(String(describing: midHbAgeMs))）")
        let midWindowPoll = bridgeV2PollStatus(member.bridge)
        check(midWindowPoll.room?.stage == "inRoom"
              && midWindowPoll.room?.view.stale == false
              && midWindowPoll.room?.ready.canReady == true
              && midWindowPoll.room?.ready.consent == true
              && midWindowPoll.room?.ready.refusal == nil,
              "Part B hbAge=1.1s 区间内直读 pollJSON 不误判 hostLost（stage=\(midWindowPoll.room?.stage ?? "nil"), stale=\(String(describing: midWindowPoll.room?.view.stale))）")

        // 2c) 回归：机器人断联或 CoreBridge 直接急停锁存时，直读 pollJSON().room.ready 立即反映 canReady=false 与准确 refusal
        member.bridge.handleClientEvent(.commState(.idle))
        let discPoll = bridgeV2PollStatus(member.bridge)
        check(discPoll.room?.ready.canReady == false && discPoll.room?.ready.refusal == "notConnected",
              "Part B 机器人断联后直读 pollJSON().room.ready 立即报 canReady=false / refusal=notConnected（实际 canReady=\(String(describing: discPoll.room?.ready.canReady)) refusal=\(discPoll.room?.ready.refusal ?? "nil")）")
        markBridgeV2RobotReady(member.bridge)
        member.bridge.triggerEstop()
        let estopPoll = bridgeV2PollStatus(member.bridge)
        check(estopPoll.room?.ready.canReady == false
              && estopPoll.room?.ready.refusal == "estopLatched"
              && estopPoll.room?.ready.consent == false,
              "Part B CoreBridge 直接急停后直读 pollJSON().room.ready 立即报 canReady=false / refusal=estopLatched / consent=false（实际 canReady=\(String(describing: estopPoll.room?.ready.canReady)) refusal=\(estopPoll.room?.ready.refusal ?? "nil") consent=\(String(describing: estopPoll.room?.ready.consent))）")
        member.bridge.clearEstop()
        let restoredPoll = bridgeV2PollStatus(member.bridge)
        check(restoredPoll.room?.ready.canReady == true && restoredPoll.room?.ready.refusal == nil,
              "Part B 清除急停且恢复连接后 ready.canReady 恢复为 true")

        // 3) 仅推进单调钟越过 peerTimeout 且【不调用 v2_poll】：直读与 status 均只读清零展示 Ready、ready.canReady/consent，零失能副作用（#611）
        member.probe.reset()
        wall.set(1_767_225_650.0)
        memberMono.advance(by: 5.0)
        let staleDirect = bridgeV2DirectRoomView(member.bridge)
        let stalePollEnvelope = bridgeV2PollStatus(member.bridge)
        let stalePoll = stalePollEnvelope.room?.view
        check(staleDirect?.stale == true && staleDirect?.updatedAtMs == "1767225650000"
              && staleDirect?.members.count == 2 && staleDirect?.members.allSatisfy { !$0.ready } == true,
              "Part B 未 poll 单调钟超时：直读 roomViewJSON 立即标记 stale 并清零全部展示 Ready（#611）")
        check(stalePoll?.stale == true && stalePoll?.members.allSatisfy { !$0.ready } == true
              && stalePollEnvelope.room?.stage == "hostLost"
              && stalePollEnvelope.room?.ready.canReady == false
              && stalePollEnvelope.room?.ready.refusal == "hostLost"
              && stalePollEnvelope.room?.ready.consent == false,
              "Part B 未 poll 单调钟超时：pollJSON 立即报 hostLost、stale=true、canReady=false、refusal=hostLost、consent=false（#611）")
        check(member.probe.count == 0,
              "Part B 只读 renderLocked 绝不调用 poll 或产生失能副作用")

        let staleStatusReply = bridgeV2Call(member.bridge, "status")
        let staleStatusRoom = staleStatusReply.json["room"] as? [String: Any]
        let staleStatusReady = staleStatusRoom?["ready"] as? [String: Any]
        let staleStatus = bridgeV2RoomViewFromStatus(member.bridge)
        check(staleStatus?.stale == true && staleStatus?.updatedAtMs == "1767225650000"
              && staleStatus?.members.allSatisfy { !$0.ready } == true
              && (staleStatusReady?["canReady"] as? Bool) == false
              && (staleStatusReady?["refusal"] as? String) == "hostLost"
              && (staleStatusReady?["consent"] as? Bool) == false
              && member.probe.count == 0,
              "Part B 未 poll 单调钟超时：status 立即标记 stale、清零全部展示 Ready 与 ready.canReady/consent，且零状态篡改（#611）")

        // 显式调用 v2_poll 才真正进入 roomLinkLoss 失能（且仍绝不锁存急停）
        let pollReply = bridgeV2Call(member.bridge, "v2_poll", ["force": true])
        check(pollReply.ok, "Part B 显式 v2_poll 推进超时状态机")
        let pollSafety = pollReply.json["v2Safety"] as? [String: Any]
        let pollSemantics = pollSafety?["stopSemantics"] as? [String: Any]
        check((pollSemantics?["roomLinkLossActive"] as? Bool) == true
              && (pollSemantics?["lastStopSemantic"] as? String) == "roomLinkLoss"
              && (pollSemantics?["lastStopDetail"] as? String) == "heartbeatExpired"
              && (pollSafety?["sessionStage"] as? String) == "reconnecting"
              && (pollSafety?["localSafetyActuationCount"] as? Int) == 0
              && (pollSafety?["readyConsent"] as? Bool) == false
              && !bridgeV2PollStatus(member.bridge).estopLatched,
              "Part B 显式 v2_poll 触发 roomLinkLoss 失能与清 Ready，且绝不锁存急停（safety=\(String(describing: pollSafety))）")
    }
}

// MARK: - ⑦ 实时 P7 导出（v2_export_p7_bundle + room_p7.py validate）与并发锁序压测

private func matchRoomBridgeV2LiveP7AndConcurrencyTests() {
    // 无 P7 采集器时 fail-closed 返回 v2P7NotAttached
    let noP7 = makeBridgeV2Node(seed: 0x2600)
    defer { noP7.bridge.stop() }
    let noP7Dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("bridge-v2-no-p7-\(UUID().uuidString.lowercased())", isDirectory: true)
    check(bridgeV2Call(noP7.bridge, "v2_export_p7_bundle", ["directory": noP7Dir.path]).code == "v2P7NotAttached",
          "未挂载 P7 采集器时 v2_export_p7_bundle 拒返 v2P7NotAttached")

    let runID = "bridge-v2-live-p7-01"
    let appVersion = "0.2.1-bridgev2"
    let commitSHA = "deadbeef1234deadbeef1234deadbeef1234dead"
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
        check(false, "P7 采集器初始化成功")
        return
    }
    _ = expHost.beginScenario("A01", instance: 1)
    _ = expA.beginScenario("A01", instance: 1)
    _ = expB.beginScenario("A01", instance: 1)

    let classifier = BridgeV2SequentialClassifier([.ethernet, .wifi, .ethernet])
    let host = makeBridgeV2Node(seed: 0x2601, p7Exporter: expHost, pathClassifier: { classifier.classify($0) })
    let memberA = makeBridgeV2Node(seed: 0x2602, p7Exporter: expA)
    let memberB = makeBridgeV2Node(seed: 0x2603, p7Exporter: expB)
    defer {
        memberB.bridge.stop()
        memberA.bridge.stop()
        host.bridge.stop()
    }

    markBridgeV2RobotReady(host.bridge)
    markBridgeV2RobotReady(memberA.bridge)
    markBridgeV2RobotReady(memberB.bridge)

    let created = bridgeV2Call(host.bridge, "v2_host_create", ["displayName": "P7 Host", "port": 0, "loopback": true])
    guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
        check(false, "P7 房主建房成功")
        return
    }
    check(bridgeV2Call(memberA.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "P7 Member A", "hostAddress": "127.0.0.1", "port": port,
        "pathKind": "ethernet", "loopback": true,
    ]).ok, "P7 成员 A 首路入房")
    var idA: UInt32?
    check(bridgeV2Wait(4) {
        guard let localID = bridgeV2DirectRoomView(memberA.bridge)?.localMemberID else { return false }
        idA = localID
        return bridgeV2DirectRoomView(host.bridge)?.members.first(where: { $0.memberID == localID })?
            .roomLinks.contains { $0.kind == "ethernet" && $0.state == "available" } == true
    }, "P7 成员 A Ethernet 就绪")
    guard let memberAID = idA else { return }

    let wifiReply = bridgeV2Call(memberA.bridge, "v2_member_add_path", ["pathKind": "wifi", "loopback": true])
    check(wifiReply.ok, "P7 成员 A 并联 Wi-Fi")
    let wifiInst = wifiReply.json["pathInstanceID"] as? String
    check(bridgeV2Wait(4) {
        bridgeV2DirectRoomView(host.bridge)?.members.first(where: { $0.memberID == memberAID })?
            .roomLinks.contains { $0.kind == "wifi" && $0.state == "available" } == true
    }, "P7 成员 A Wi-Fi 就绪")

    check(bridgeV2Call(memberB.bridge, "v2_member_join", [
        "roomCode": code, "displayName": "P7 Member B", "hostAddress": "127.0.0.1", "port": port,
        "pathKind": "ethernet", "loopback": true,
    ]).ok, "P7 成员 B 入房")
    var idB: UInt32?
    check(bridgeV2Wait(4) {
        idB = bridgeV2DirectRoomView(memberB.bridge)?.localMemberID
        return idB != nil
    }, "P7 成员 B 入房完成")
    guard let memberBID = idB else { return }

    check(bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": 1, "station": 0]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberAID), "station": 1]).ok
          && bridgeV2Call(host.bridge, "v2_assign_station", ["memberID": Int(memberBID), "station": 3]).ok,
          "P7 站位分配")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(memberA.bridge)?.members.first(where: { $0.memberID == memberAID })?.station == 1
            && bridgeV2DirectRoomView(memberB.bridge)?.members.first(where: { $0.memberID == memberBID })?.station == 3
    }, "P7 站位同步")
    check(bridgeV2Call(host.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberA.bridge, "v2_set_ready", ["ready": true]).ok
          && bridgeV2Call(memberB.bridge, "v2_set_ready", ["ready": true]).ok,
          "P7 全员 Ready")
    check(bridgeV2Wait(3) {
        bridgeV2DirectRoomView(host.bridge)?.members.allSatisfy(\.ready) == true
    }, "P7 确认全员 Ready")

    // 并发锁序压测：多线程同时跑 pollJSON / roomViewJSON / status / v2_poll，验证零死锁、零非法 JSON
    let group = DispatchGroup()
    for _ in 0..<40 {
        group.enter()
        DispatchQueue.global().async {
            _ = host.bridge.pollJSON()
            _ = host.bridge.roomViewJSON()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            _ = bridgeV2Call(host.bridge, "status")
            _ = bridgeV2Call(memberA.bridge, "v2_poll")
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            _ = memberA.bridge.pollJSON()
            _ = memberB.bridge.roomViewJSON()
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 20) == .success,
          "并发压测 pollJSON / roomViewJSON / status / v2_poll 按时完成，零死锁")

    for _ in 0..<3 {
        _ = bridgeV2Call(host.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberA.bridge, "v2_poll", ["force": true])
        _ = bridgeV2Call(memberB.bridge, "v2_poll", ["force": true])
        Thread.sleep(forTimeInterval: 0.08)
    }

    if let wifiInst {
        check(bridgeV2Call(memberA.bridge, "v2_member_drop_path", ["pathKind": "wifi", "instanceID": wifiInst]).ok,
              "P7 断开成员 A Wi-Fi")
        _ = bridgeV2Wait(2) {
            bridgeV2DirectRoomView(host.bridge)?.members.first(where: { $0.memberID == memberAID })?
                .roomLinks.contains { $0.kind == "wifi" && $0.state == "down" } == true
        }
    }

    check(bridgeV2Call(memberB.bridge, "v2_trigger_return_disable", ["scope": "foreground"]).ok, "P7 成员 B Return 失能")
    check(bridgeV2Call(memberA.bridge, "v2_trigger_space_estop", ["scope": "global"]).ok, "P7 成员 A Space 急停")
    check(bridgeV2Wait(4) {
        bridgeV2PollStatus(host.bridge).estopLatched
            && bridgeV2PollStatus(memberA.bridge).estopLatched
            && bridgeV2PollStatus(memberB.bridge).estopLatched
    }, "P7 全部 3 节点锁存急停")
    check(bridgeV2Call(memberA.bridge, "v2_reset_local_estop").ok, "P7 成员 A 本机手动复位")

    check(bridgeV2Call(memberB.bridge, "v2_stop").ok
          && bridgeV2Call(memberA.bridge, "v2_stop").ok
          && bridgeV2Call(host.bridge, "v2_stop").ok,
          "P7 3 节点经 v2_stop 收尾")

    _ = expHost.endScenario("A01", instance: 1)
    _ = expA.endScenario("A01", instance: 1)
    _ = expB.endScenario("A01", instance: 1)

    let fm = FileManager.default
    let workRoot = fm.temporaryDirectory.appendingPathComponent("bridge-v2-p7-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? fm.removeItem(at: workRoot) }
    try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

    let exportsDir = workRoot.appendingPathComponent("exports", isDirectory: true)
    let dirD1 = exportsDir.appendingPathComponent("D1", isDirectory: true)
    let dirD2 = exportsDir.appendingPathComponent("D2", isDirectory: true)
    let dirD3 = exportsDir.appendingPathComponent("D3", isDirectory: true)

    let expRes1 = bridgeV2Call(host.bridge, "v2_export_p7_bundle", ["directory": dirD1.path, "overwrite": false, "writtenAt": stamp])
    let expRes2 = bridgeV2Call(memberA.bridge, "v2_export_p7_bundle", ["directory": dirD2.path, "overwrite": false, "writtenAt": stamp])
    let expRes3 = bridgeV2Call(memberB.bridge, "v2_export_p7_bundle", ["directory": dirD3.path, "overwrite": false, "writtenAt": stamp])
    check(expRes1.ok && expRes2.ok && expRes3.ok,
          "3 节点经 v2_export_p7_bundle 导出成功（codes=\(expRes1.code ?? "ok")/\(expRes2.code ?? "ok")/\(expRes3.code ?? "ok")）")

    for (label, res, dir) in [("D1", expRes1, dirD1), ("D2", expRes2, dirD2), ("D3", expRes3, dirD3)] {
        let summary = res.json["p7Export"] as? [String: Any]
        let lines = summary?["lineCount"] as? Int ?? 0
        let truncated = summary?["truncated"] as? Bool ?? true
        let anomalies = summary?["clockAnomalies"] as? Int ?? -1
        check(lines > 0 && !truncated && anomalies == 0,
              "\(label) 导出摘要有效（lines=\(lines), truncated=\(truncated), anomalies=\(anomalies)）")
        let verify = RoomP7EvidenceExporter.verifyExportDirectory(dir, expectedTestRunID: runID, expectedLabel: label)
        check(verify.isValid, "\(label) 离线 verifyExportDirectory 通过（problems=\(verify.problems)）")
    }

    if let d2Text = try? String(contentsOf: dirD2.appendingPathComponent("events.jsonl"), encoding: .utf8) {
        let d2Lines = d2Text.split(whereSeparator: \.isNewline).map(String.init)
        let spaceIdx = d2Lines.firstIndex { $0.contains("\"type\":\"key\"") && $0.contains("\"key\":\"space\"") }
        let latchIdx = d2Lines.firstIndex { $0.contains("\"type\":\"latch\"") && $0.contains("\"latched\":true") && $0.contains("\"source\":\"localKey\"") }
        let safetyIdx = d2Lines.firstIndex { $0.contains("\"type\":\"safety\"") && $0.contains("\"output\":\"estop\"") }
        let txIdx = d2Lines.firstIndex { $0.contains("\"kind\":\"emergency\"") && $0.contains("\"dir\":\"tx\"") }
        check(spaceIdx != nil && latchIdx != nil && safetyIdx != nil && txIdx != nil
              && spaceIdx! < latchIdx! && latchIdx! < safetyIdx! && safetyIdx! < txIdx!,
              "D2 P7 因果顺序严格满足 key(space) < latch(true) < safety(estop) < msg(tx,emergency)")
    } else {
        check(false, "D2 events.jsonl 可读")
    }

    let scriptURL = dsTestsRepoRoot().appendingPathComponent("scripts/room-p7/room_p7.py")
    guard FileManager.default.fileExists(atPath: scriptURL.path) else {
        check(false, "scripts/room-p7/room_p7.py 存在")
        return
    }
    guard let python = bridgeV2FindPython39() else {
        check(true, "本机无 python3 >= 3.9，跳过外部脚本跨校验（离线校验已通过）")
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
        check(false, "写入 six-devices.json 失败：\(error)")
        return
    }

    let planRes = bridgeV2RunPython(executable: python, arguments: [
        scriptURL.path, "plan",
        "--out", bundleDir.path,
        "--run-id", runID,
        "--app-version", appVersion,
        "--commit-sha", commitSHA,
        "--scenarios", "A01",
        "--devices", devicesSpecURL.path,
        "--synthetic",
    ])
    check(planRes.exitCode == 0, "room_p7.py plan 成功（exit \(planRes.exitCode)）：\(planRes.output)")

    let validateRes = bridgeV2RunPython(executable: python, arguments: [
        scriptURL.path, "validate", bundleDir.path,
        "--device", "D1=\(dirD1.path)",
        "--device", "D2=\(dirD2.path)",
        "--device", "D3=\(dirD3.path)",
    ])
    check(validateRes.exitCode == 0,
          "room_p7.py validate 校验通过（exit \(validateRes.exitCode)）：\(validateRes.output)")
}

// MARK: - 入口

func runAllMatchRoomBridgeV2Tests() {
    runTest("MatchRoomBridgeV2.① 默认门控 fail-closed、C ABI 兼容与 v1 零回归") {
        matchRoomBridgeV2FailClosedDefaultAndV1CompatTests()
    }
    runTest("MatchRoomBridgeV2.② v1 与 v2 活跃会话严格互斥与切换") {
        matchRoomBridgeV2MutualExclusionTests()
    }
    runTest("MatchRoomBridgeV2.③ 房主 + 2 成员多路建房/入房/加路/删路与开赛不断局") {
        matchRoomBridgeV2MultipathLifecycleTests()
    }
    runTest("MatchRoomBridgeV2.④ Space 全场急停本机优先扇出、无远端复位与 v2_stop 不解锁") {
        matchRoomBridgeV2SpaceEstopAndNoRemoteResetTests()
    }
    runTest("MatchRoomBridgeV2.⑤ Return 仅本机失能不升级急停") {
        matchRoomBridgeV2ReturnLocalDisableTests()
    }
    runTest("MatchRoomBridgeV2.⑥ 房主过期只读清 Ready（#611）与墙钟弹性（#583）") {
        matchRoomBridgeV2StaleReadyAndWallClockTests()
    }
    runTest("MatchRoomBridgeV2.⑦ 实时 P7 导出校验与并发锁序压测") {
        matchRoomBridgeV2LiveP7AndConcurrencyTests()
    }
}
