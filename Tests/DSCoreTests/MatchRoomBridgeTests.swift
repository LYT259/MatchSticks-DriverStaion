// MatchRoomBridgeTests — 联机练习房间接入控制宿主（ADR-0024）：安全门硬绑定与最坏工况回归。
//
// 房间引擎（ADR-0017 / ADR-0020）只同步时间表与协作状态，协议里没有使能。这里验的是把它接进 CoreBridge
// 之后多出来的那一层：房间的任何消息都只能当作「请求」，使能与否每到一个推进点都重新过本地 SafetyGate；
// 本机停机永远先于房间网络；未 Ready、安全门不过的成员全程零使能；重连不补入进行中的局次。
//
// 两类夹具：
//   • 逻辑用例：房主与成员各一座桥，房间传输走真实回环（TCP / UDP 绑 127.0.0.1 的临时端口），控制环不起，
//     机器人连接态由用例直接喂 DSClient.Event，房间的时间线输出由用例直接交给桥接层（handleRoomOutputsForTest）。
//   • 端到端：两座桥各带一条真实控制环（隔离端口 UDP 12810、12820；DS 应答口 12811、12821；TCP 12812、12822），
//     对端是可编程的机器人应答器，由用例代打前端 UI 线程心跳，整局按真实时间跑完。
import Foundation
import DSCore
import DSCoreFFI

// MARK: - 夹具

/// 房间的时间参数：周期短、超时短，整局几秒内走完。
private let roomBridgeTimings = MatchRoomTimings(
    heartbeatInterval: 0.25, armingInterval: 0.1, memberTimeout: 1.5, hostTimeout: 1.5,
    roomLostTimeout: 6, reservationRetention: 3, startLead: 1, joinTimeout: 1.5)

/// 端到端用例里回环机器人的隔离端口（不与实机 / 模拟器 / 其他用例的 12xxx 段冲突）。
private let roomBridgeHostPorts: (control: UInt16, response: UInt16, tcp: UInt16) = (12_810, 12_811, 12_812)
private let roomBridgeMemberPorts: (control: UInt16, response: UInt16, tcp: UInt16) = (12_820, 12_821, 12_822)

private func roomBridgeRandom(_ seed: UInt64) -> MatchRoomRandomSource {
    MatchRoomRandomSource(seeded: MatchRoomSeededGenerator(seed: seed))
}

/// 补发失能帧（sendDisableNow）的同步观测钩子。
private final class RoomDisableProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []
    func record(_ reason: String) { lock.lock(); reasons.append(reason); lock.unlock() }
    func reset() { lock.lock(); reasons.removeAll(); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return reasons }
    var count: Int { all.count }
}

private struct RoomNode {
    let bridge: CoreBridge
    let probe: RoomDisableProbe
}

/// 一座桥加一个观测补发失能帧的探针。`ports` 给了就带真实控制环（隔离端口）并走真实时钟，否则控制环不起、时间冻结。
private func makeRoomNode(seed: UInt64, ports: (control: UInt16, response: UInt16, tcp: UInt16)? = nil,
                          now: (() -> Date)? = nil,
                          roomClock: (any MatchRoomClock)? = nil,
                          wallClockNow: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) -> RoomNode {
    let client = DSClient()
    if let ports {
        client.updateConfig { configuration in
            configuration.controlPort = ports.control
            configuration.responsePort = ports.response
            configuration.tcpPort = ports.tcp
        }
    }
    let frozen = Date(timeIntervalSince1970: 5_000)
    let bridge = CoreBridge(client: client, now: now ?? { frozen },
                            room: MatchRoomConfiguration(port: 0, bind: .loopback, timings: roomBridgeTimings,
                                                         tickInterval: 0.05, reconnectInterval: 0.2,
                                                         discoveryTimeout: 1.0, clock: roomClock ?? MatchRoomSystemClock(),
                                                         random: roomBridgeRandom(seed), wallClockNow: wallClockNow))
    let probe = RoomDisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    return RoomNode(bridge: bridge, probe: probe)
}

/// 成员端「错过统一开赛」的注入时钟：入房时与房主对齐，之后可以整体前跳 1.2 秒（大于 1 秒开赛提前量、
/// 小于 1.5 秒 hostTimeout：模拟本机卡顿后醒来、时钟估计还停留在跳变前的窗口里）。开赛帧换算到本机
/// 单调时钟后落在「已过统一时刻」——真实回环上触发出 startMissed，不伪造 .local 事件。
private final class RoomJumpClock: MatchRoomClock, @unchecked Sendable {
    private let lock = NSLock()
    private let base = MatchRoomSystemClock().now()
    private var jump: TimeInterval = 0
    func jumpAhead(_ seconds: TimeInterval) {
        lock.lock(); jump = seconds; lock.unlock()
    }
    func now() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return base + jump
    }
}

/// 成员端「掉队被房主移出本局」的注入时钟：绝对时间停住，心跳与时间线都不推进，
/// 房主按成员超时把它移出当前局次——真实回环上触发出 droppedByHost，不伪造 .local 事件。
private struct RoomFrozenClock: MatchRoomClock {
    let at: TimeInterval
    func now() -> TimeInterval { at }
}

private struct RoomReplyResult {
    let ok: Bool
    let code: String?
    let json: [String: Any]
}

private func roomCall(_ bridge: CoreBridge, _ operation: String, _ arguments: [String: Any] = [:]) -> RoomReplyResult {
    let data = try? JSONSerialization.data(withJSONObject: arguments)
    let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    let answer = bridge.roomCall(operation, jsonArguments: text)
    guard let payload = answer.data(using: .utf8),
          let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
        preconditionFailure("房间命令 \(operation) 的返回不是 JSON 对象：\(answer)")
    }
    return RoomReplyResult(ok: json["ok"] as? Bool ?? false, code: json["code"] as? String, json: json)
}

private func path(_ object: Any?, _ key: String) -> Any? {
    var current: Any? = object
    for part in key.split(separator: ".") {
        guard let dictionary = current as? [String: Any], let next = dictionary[String(part)] else { return nil }
        current = next
    }
    return current
}

private func flag(_ object: Any?, _ key: String) -> Bool { (path(object, key) as? Bool) ?? false }
private func number(_ object: Any?, _ key: String) -> Int? { path(object, key) as? Int }
private func text(_ object: Any?, _ key: String) -> String? { path(object, key) as? String }

/// 房间的完整状态（room_status 命令返回的 room）。
private func roomView(_ bridge: CoreBridge) -> [String: Any] {
    (roomCall(bridge, "status").json["room"] as? [String: Any]) ?? [:]
}

/// 50 Hz 状态里的 room 字段。
private func polledRoom(_ bridge: CoreBridge) -> [String: Any]? {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return json["room"] as? [String: Any]
}

private func stage(_ bridge: CoreBridge) -> String { text(roomView(bridge), "stage") ?? "?" }
private func role(_ bridge: CoreBridge) -> String { text(roomView(bridge), "role") ?? "?" }
private func runState(_ bridge: CoreBridge) -> String { text(roomView(bridge), "run.state") ?? "?" }
private func runReason(_ bridge: CoreBridge) -> String? { text(roomView(bridge), "run.reason") }
private func runPhase(_ bridge: CoreBridge) -> String? { text(roomView(bridge), "run.phase") }
private func roomConsent(_ bridge: CoreBridge) -> Bool { flag(roomView(bridge), "ready.consent") }
private func controlsLocked(_ bridge: CoreBridge) -> Bool { flag(roomView(bridge), "controlsLocked") }

/// 房主权威快照里某个成员的一条记录。
private func memberRecord(_ bridge: CoreBridge, _ memberID: Int) -> [String: Any]? {
    (path(roomView(bridge), "snapshot.members") as? [[String: Any]])?.first { ($0["id"] as? Int) == memberID }
}

/// 房间事件环里某种事件的 value，按先后。
private func roomEventValues(_ bridge: CoreBridge, _ kind: String) -> [String] {
    ((roomView(bridge)["events"] as? [[String: Any]]) ?? []).filter { ($0["kind"] as? String) == kind }
        .compactMap { $0["value"] as? String }
}

private struct RoomBridgeStatus: Decodable {
    var enabled: Bool
    var estopLatched: Bool
    var mode: Int
    var alliance: Int
    var commState: String
    var canEnable: Bool
    var enableRefusal: String?
    var canStartPractice: Bool
    var practiceRefusal: String?
    var configLocked: Bool
    var stopGateExempt: Bool
    var remoteEstopReported: Bool
    var practice: Practice
    var events: [Event]
    struct Practice: Decodable { var active: Bool; var phase: String }
    struct Event: Decodable { var seq: UInt64; var kind: String; var value: String }
}

private func bridgeStatus(_ bridge: CoreBridge) -> RoomBridgeStatus {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let parsed = try? JSONDecoder().decode(RoomBridgeStatus.self, from: data) else {
        preconditionFailure("pollJSON 不是合法的状态 JSON")
    }
    return parsed
}

/// poll JSON 的事件环里出现过的音效（kind = sound）。
private func sounds(_ bridge: CoreBridge) -> [String] {
    bridgeStatus(bridge).events.filter { $0.kind == "sound" }.map(\.value)
}

/// 等到条件成立；超时返回 false。
private func roomBridgeWait(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        Thread.sleep(forTimeInterval: 0.01)
    }
}

/// 把一段房间输出直接交给桥接层（等价于传输层 onOutput 交来的那一段）。
private func feed(_ bridge: CoreBridge, _ outputs: [MatchRoomOutput]) {
    bridge.handleRoomOutputsForTest(outputs)
}

/// 已连接到机器人（非回环）且全局停机监听就绪。
private func makeRobotReady(_ bridge: CoreBridge) {
    bridge.handleClientEvent(.commState(.connected(host: "10.9.8.7")))
    bridge.setGlobalStopState(.ready)
}

/// 机器人应答包（可置急停位）。
private func roomResponsePacket(estop: Bool) -> NICodec.ResponsePacket {
    var writer = ByteWriter()
    writer.u16be(1); writer.u8(NICodec.commVersion)
    var robot = RobotStatus(); robot.estop = estop; robot.enabled = !estop
    writer.u8(robot.raw)
    var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = estop
    writer.u8(trace.raw)
    writer.u16be(0x0C40)
    writer.u8(0)
    guard let packet = NICodec.decodeResponse(writer.data) else { preconditionFailure("应答样本编码失败") }
    return packet
}

private func bridgeMatch(_ id: UInt32) -> MatchRoomMatchID { MatchRoomMatchID(rawValue: id) }

private let roomPracticeJSON = #"{"autoTime":5,"teleopTime":10,"delayTime":1}"#

private struct RoomPair {
    let host: RoomNode
    /// 成员，按入房顺序。
    let members: [RoomNode]
    let code: String
    let port: Int
    func stopAll() {
        host.bridge.stop()
        for member in members { member.bridge.stop() }
    }
}

private let roomMemberNames = ["Blue 1", "Blue 2", "Blue 3", "Red 2", "Red 3", "Red 4"]

/// 为回环房主选一个 TCP 与 UDP 同号都可绑定的端口（#215）：
/// Windows Server 2025 的 WinNAT/Hyper-V 会保留独立的 UDP 排除端口段，直接以 port=0 先绑 TCP 可能落进
/// UDP 保留段，导致同号 UDP 发现应答端绑定失败。先经 UDP port=0 向内核申请端口（自动绕开 UDP 保留段），
/// 再验证同号 TCP 在 127.0.0.1 也可绑定后一并释放；极窄窗口撞端口由调用方重试。
private func pickLoopbackTCPUDPPort() -> Int? {
    for _ in 0..<32 {
        let udp = SocketCompat.udpSocket()
        guard udp >= 0 else { return nil }
        // #217：与房间发现应答端（setReuseAddress）对齐——探针关闭后的短窗口内应答端还能绑回同一端口，
        // 探针若不设复用会错杀本来可用的端口
        _ = SocketCompat.setReuseAddress(udp)
        var udpAddr = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(udp, &udpAddr) == 0,
              let bound = SocketCompat.localAddress(udp) else {
            SocketCompat.closeSocket(udp)
            continue
        }
        let port = SocketCompat.port(of: bound)
        let tcp = SocketCompat.tcpSocket()
        if tcp >= 0 {
            _ = SocketCompat.setReuseAddress(tcp)
            var tcpAddr = SocketCompat.loopbackAddress(port: port)
            let tcpOK = SocketCompat.bindSocket(tcp, &tcpAddr) == 0
            SocketCompat.closeSocket(tcp)
            SocketCompat.closeSocket(udp)
            if tcpOK && port > 0 { return Int(port) }
        } else {
            SocketCompat.closeSocket(udp)
        }
    }
    return nil
}

private func polledLogs(_ bridge: CoreBridge) -> [String] {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let logs = json["logs"] as? [String] else { return [] }
    return logs
}

/// 在回环上以同号 TCP+UDP 均可用端口建房（#215）；极窄窗口端口抢占或发现应答端绑定失败时换端口重试。
private func hostCreateWithDiscovery(_ bridge: CoreBridge, hostName: String = "Red 1") -> RoomReplyResult {
    var last = RoomReplyResult(ok: false, code: "bindFailed", json: [:])
    for _ in 0..<8 {
        var args: [String: Any] = ["hostName": hostName]
        if let port = pickLoopbackTCPUDPPort() { args["port"] = port }
        let beforeFailures = polledLogs(bridge).filter { $0.contains("Room discovery responder failed:") }.count
        let reply = roomCall(bridge, "host_create", args)
        if reply.ok {
            let afterFailures = polledLogs(bridge).filter { $0.contains("Room discovery responder failed:") }.count
            if afterFailures == beforeFailures { return reply }
            _ = roomCall(bridge, "close_room")
            // #217：这一轮 ok 但发现应答端坏了，作废——不得把上一轮的 ok:true 带回给调用方
            last = RoomReplyResult(ok: false, code: "bindFailed", json: [:])
            continue
        }
        last = reply
        if reply.code != "bindFailed" { return reply }
    }
    return last
}

/// 建一间回环上的房：房主一座桥，再让若干座成员桥各经真实 UDP 发现、TCP 入房。建不起来当场判失败并返回 nil。
private func makeRoomPair(memberCount: Int = 1, host: RoomNode? = nil,
                          member: (Int) -> RoomNode = { makeRoomNode(seed: UInt64(0xB0D2 + $0)) }) -> RoomPair? {
    let hostNode = host ?? makeRoomNode(seed: 0xB0D1)
    let created = hostCreateWithDiscovery(hostNode.bridge, hostName: "Red 1")
    guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
        check(false, "建房失败：\(created.code ?? "没有原因码")")
        hostNode.bridge.stop()
        return nil
    }
    var members: [RoomNode] = []
    func abandon() -> RoomPair? {
        hostNode.bridge.stop()
        members.forEach { $0.bridge.stop() }
        return nil
    }
    for index in 0..<memberCount {
        let node = member(index)
        // 房主绑的是内核分配的临时端口，发现端口要跟着传；生产里两边都是默认端口，不用传。
        let started = roomCall(node.bridge, "discovery_start", ["roomCode": code, "port": port])
        guard started.ok else {
            check(false, "发现启动失败：\(started.code ?? "没有原因码")")
            return abandon()
        }
        members.append(node)
    }
    // 凭 6 位房间码发现：前导零原样带着走，不传房主地址
    let discovered = roomBridgeWait(4) {
        members.allSatisfy { node in
            let hits = path(roomView(node.bridge), "discovery.hits") as? [[String: Any]] ?? []
            return hits.contains { ($0["roomCode"] as? String) == code && ($0["port"] as? Int) == port }
        }
    }
    let discoveryDiagnostics = discovered ? "" : ([hostNode] + members).map { node in
        let view = roomView(node.bridge)
        let hits = path(view, "discovery.hits") as? [[String: Any]] ?? []
        let logs = polledLogs(node.bridge).filter { $0.contains("Room discovery") }
        return "stage=\(stage(node.bridge))，hits=\(hits)，发现日志=\(logs)"
    }.joined(separator: "；")
    check(discovered, "成员经 UDP 发现房主（房间码 \(code)，端口 \(port)）\(discoveryDiagnostics)")
    guard discovered else { return abandon() }
    // #215：逐名等待入房确认，避免多成员并发 TCP accept 竞态打乱 memberID 与 members[index] 的对应关系。
    for (index, node) in members.enumerated() {
        let joined = roomCall(node.bridge, "join", ["roomCode": code, "name": roomMemberNames[index]])
        check(joined.ok, "成员 \(index + 1) 发出入房：\(joined.code ?? "已发出")")
        let admittedOne = roomBridgeWait(4) { stage(node.bridge) == "inRoom" }
        check(admittedOne, "成员 \(index + 1) 入房")
        guard admittedOne else { return abandon() }
    }
    return RoomPair(host: hostNode, members: members, code: code, port: port)
}

/// 把成员带到「已 Ready、已武装、已在 Auto 起跑」：时间线输出由用例直接交给桥接层。
private func roomMemberRunning(_ node: RoomNode, matchID: UInt32 = 1) {
    check(roomCall(node.bridge, "set_ready", ["ready": true]).ok, "Ready 被接受")
    feed(node.bridge, [.local(.matchArmed(bridgeMatch(matchID), startIn: 2))])
    feed(node.bridge, [.local(.matchStarted(bridgeMatch(matchID)))])
    check(node.bridge.currentSnapshot.control.enabled, "统一开赛时刻起跑（前置）")
}

private func control(_ bridge: CoreBridge) -> (enabled: Bool, mode: UInt8, alliance: UInt8) {
    let snapshot = bridge.currentSnapshot
    return (snapshot.control.enabled, snapshot.control.mode.rawValue, snapshot.alliance.rawValue)
}

// MARK: ① Ready 与同步开赛的本地安全门（从严 fail-closed）

private func roomBridgeReadyGateTests() {
    // 不在房间里：没有 Ready 可言，也就没有同意
    let lone = makeRoomNode(seed: 0xA1)
    var reply = roomCall(lone.bridge, "set_ready", ["ready": true])
    check(!reply.ok && reply.code == "notInRoom", "不在房间里：Ready 被拒 notInRoom（实际 \(reply.code ?? "nil")）")
    check(!roomConsent(lone.bridge), "不在房间里：没有同意")
    lone.bridge.stop()

    // 每一种门禁不过的原因，原样成为 Ready 的拒绝码；修好之后 Ready 才被接受。
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let member = pair.members[0].bridge
    let host = pair.host.bridge

    let cases: [(label: String, code: String, staysEnabled: Bool, breakGate: (CoreBridge) -> Void,
                 repair: (CoreBridge) -> Void)] = [
        ("未连接", "notConnected", false,
         { _ in }, { bridge in bridge.handleClientEvent(.commState(.connected(host: "10.9.8.7"))) }),
        ("全局停机监听未上报", "globalStopUnavailable", false,
         { _ in }, { bridge in bridge.setGlobalStopState(.ready) }),
        ("看门狗触发", "watchdogUnhealthy", false,
         { bridge in bridge.handleClientEvent(.watchdogTripped(frozenSeconds: 0.3)) },
         { bridge in bridge.handleClientEvent(.watchdogRecovered) }),
        ("本地急停锁存", "estopLatched", false,
         { bridge in bridge.triggerEstop() }, { bridge in bridge.clearEstop() }),
        ("机器人回传急停", "remoteEstop", false,
         { bridge in bridge.handleClientEvent(.response(roomResponsePacket(estop: true))) },
         { bridge in bridge.handleClientEvent(.response(roomResponsePacket(estop: false))) }),
        // 这一例是破坏门禁的动作本身让机器人使能的：Ready 不得把这份手动使能变成联机同意
        ("机器人已被手动使能", "enabled", true,
         { bridge in bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 0) },
         { bridge in bridge.setControl(enabled: false, estop: false, mode: 0, alliance: 0) }),
        ("单机 Practice 进行中", "practiceActive", false,
         { bridge in _ = bridge.practiceStart(json: roomPracticeJSON) }, { bridge in bridge.practiceStop() }),
    ]
    for testCase in cases {
        testCase.breakGate(member)
        reply = roomCall(member, "set_ready", ["ready": true])
        let view = roomView(member)
        check(!reply.ok && reply.code == testCase.code,
              "\(testCase.label)：Ready 被拒并给出原因码 \(testCase.code)（实际 \(reply.code ?? "nil")）")
        check(!flag(view, "ready.canReady") && text(view, "ready.refusal") == testCase.code,
              "\(testCase.label)：状态里 canReady = false、refusal 是同一个原因码（实际 \(view["ready"] ?? "nil")）")
        check(!flag(view, "ready.consent"), "\(testCase.label)：没有同意")
        check(control(member).enabled == testCase.staysEnabled, "\(testCase.label)：Ready 没有让机器人使能")
        testCase.repair(member)
    }

    reply = roomCall(member, "set_ready", ["ready": true])
    check(reply.ok, "门禁全过：Ready 被接受")
    check(roomConsent(member), "Ready 被接受后同意成立")
    check(roomBridgeWait(3) { memberRecord(host, 2)?["isReady"] as? Bool == true }, "房主的权威快照里本机已是 Ready")
    // Ready 之后控制权交给联机时间表：手动使能与单机 Practice 都被拒
    let readyStatus = bridgeStatus(member)
    check(!readyStatus.canEnable && readyStatus.enableRefusal == "roomReady",
          "Ready 之后手动使能被拒 roomReady（实际 \(readyStatus.enableRefusal ?? "nil")）")
    check(!readyStatus.canStartPractice && readyStatus.practiceRefusal == "roomReady", "Ready 之后单机 Practice 被拒 roomReady")
    reply = roomCall(member, "set_ready", ["ready": false])
    check(reply.ok, "取消 Ready 总是允许")
    check(!roomConsent(member) && bridgeStatus(member).canEnable, "取消 Ready 后手动使能重新可用")
    check(roomBridgeWait(3) { memberRecord(host, 2)?["isReady"] as? Bool == false }, "房主的权威快照里本机已不是 Ready")

    // 房主自己也要过同一道门
    reply = roomCall(host, "set_ready", ["ready": true])
    check(!reply.ok && reply.code == "notConnected", "房主未连接：Ready 被拒 notConnected（实际 \(reply.code ?? "nil")）")
    reply = roomCall(host, "start_match")
    check(!reply.ok && reply.code == "hostNotReady", "房主未 Ready：开赛被拒 hostNotReady（实际 \(reply.code ?? "nil")）")
    makeRobotReady(host)
    reply = roomCall(host, "set_ready", ["ready": true])
    check(reply.ok && roomConsent(host), "房主门禁全过：Ready 被接受")
    check(flag(roomView(host), "start.canStart"), "房主已 Ready 且房间在大厅：canStart")
    reply = roomCall(member, "start_match")
    check(!reply.ok && reply.code == "notHosting", "成员不能开赛：notHosting（实际 \(reply.code ?? "nil")）")
}

// MARK: ② 时间线：Auto → Transition → Teleop → 结束自动失能（成员侧，输出由用例注入）

private func roomBridgeWallClockTests() {
    let monotonic = RoomSteppingClock(5)
    let wall = RoomSteppingClock(1_766_900_000.125)
    var config = MatchRoomConfiguration(port: 0, bind: .loopback, clock: monotonic, random: roomBridgeRandom(628))
    config.wallClockNow = { wall.now() }
    let bridge = CoreBridge(now: { Date(timeIntervalSince1970: monotonic.now()) }, room: config)
    defer {
        _ = roomCall(bridge, "close_room")
        bridge.stop()
    }
    guard roomCall(bridge, "host_create", ["hostName": "Host", "loopback": true, "port": 0]).ok else {
        check(false, "#628 回环建房")
        return
    }
    func expectStamps(room: String?, local: String?, _ label: String) {
        let view = path(polledRoom(bridge), "view")
        let me = (path(view, "members") as? [[String: Any]])?.first
        for (key, value, expected) in [("room", path(view, "updatedAtMs"), room),
                                      ("presence", path(me, "presence.updatedAtMs"), room),
                                      ("robot", path(me, "robot.updatedAtMs"), local),
                                      ("emergency", path(me, "emergency.updatedAtMs"), local)] {
            check(expected.map { value as? String == $0 } ?? (value is NSNull),
                  "#628 \(label) \(key) 实际 \(String(describing: value))，预期 \(expected ?? "null")")
        }
    }
    let created = "1766900000125"
    expectStamps(room: created, local: created, "建房")
    wall.set(1_766_900_010.1256)
    bridge.handleClientEvent(.commState(.searching))
    expectStamps(room: created, local: "1766900010126", "墙钟前跳，只更新本机观测")
    wall.set(1_766_899_000)
    expectStamps(room: created, local: "1766900010126", "读视图不刷新时间戳")
    feed(bridge, [.local(.joined(.host))])
    expectStamps(room: "1766899000000", local: "1766900010126", "墙钟倒退，只更新房间")
    wall.set(.nan)
    bridge.handleClientEvent(.commState(.idle))
    expectStamps(room: "1766899000000", local: nil, "无效本机时钟不能借用房间时间")
    let readings: [Double] = [.nan, .infinity, -.infinity, -0.0001, 0x1p64 / 1000, 1e19, .greatestFiniteMagnitude, 0]
    for (index, seconds) in readings.enumerated() {
        wall.set(seconds)
        feed(bridge, [.local(.joined(.host))])
        bridge.handleClientEvent(.commState(index.isMultiple(of: 2) ? .searching : .idle))
        let expected = seconds == 0 ? "0" : nil
        expectStamps(room: expected, local: expected, "墙钟 \(seconds)")
        check(!control(bridge).enabled && !roomConsent(bridge), "#628 墙钟异常不使能、不授予 Ready")
    }
    func heartbeatAge() -> Int? {
        let status = try? JSONSerialization.jsonObject(with: Data(bridge.pollJSON().utf8))
        return number(status, "heartbeatAgeMillis")
    }
    check(heartbeatAge() == 0, "#628 墙钟跳变不影响心跳")
    monotonic.set(5.25)
    check(heartbeatAge() == 250, "#628 心跳只跟随单调时钟")
    expectStamps(room: "0", local: "0", "单调时钟推进不改观测")
}

private func roomBridgeTimelineTests() {
    roomBridgeWallClockTests()
    let wall = RoomSteppingClock(1_766_900_000)
    let clock = RoomSteppingClock(MatchRoomSystemClock().now())
    guard let pair = makeRoomPair(member: { _ in
        makeRoomNode(seed: 0xB0D2, roomClock: clock, wallClockNow: { wall.now() })
    }) else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    node.probe.reset()

    // 房主给成员分 blue2（4）。开赛之前本机站位不动。
    check(roomCall(pair.host.bridge, "assign_station", ["memberID": 2, "station": 4]).ok, "房主分配站位 blue2")
    check(roomBridgeWait(3) { number(roomView(member), "local.station") == 4 }, "成员的房间站位是 blue2")
    check(control(member).alliance == 0, "开赛之前本机控制快照的站位不变（仍是 red1）")
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")
    check(!control(member).enabled, "Ready 本身不使能")

    // 同步开赛：只武装，不使能；运行态配置锁立即生效
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed" && !control(member).enabled, "采纳同步开赛：armed，未到时刻不使能")
    check(number(roomView(member), "run.matchID") == 1, "局次号记下")
    check(controlsLocked(member) && bridgeStatus(member).configLocked, "武装即上运行态配置锁")

    for seconds in [1_900_000_000.0, 1_600_000_000.0] {
        wall.set(seconds)
        check(number(roomView(member), "run.startIn") == 2 && !control(member).enabled,
              "#628 墙钟前跳或倒退不改变武装倒计时和使能状态")
    }
    clock.set(clock.now() + 0.25)
    check(path(roomView(member), "run.startIn") as? Double == 1.75, "#628 倒计时只随单调时钟推进")

    // 统一开赛时刻：过门禁后以房间站位、Autonomous 起跑
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    var state = control(member)
    check(state.enabled && state.mode == 2, "起跑：使能、Autonomous（实际 enabled=\(state.enabled) mode=\(state.mode)）")
    check(state.alliance == 4, "起跑：站位同步成房间分配的 blue2（实际 \(state.alliance)）")
    check(runState(member) == "running" && runPhase(member) == "auto", "run = running / auto")
    check(!roomConsent(member), "同意在起跑那一刻用掉")
    check(sounds(member).contains("matchStart"), "起跑事件进音效环（matchStart）")

    // 过渡：失能，不中止
    node.probe.reset()
    feed(member, [.local(.phaseChanged(bridgeMatch(1), .transition))])
    check(!control(member).enabled && runState(member) == "running" && runPhase(member) == "transition",
          "Transition：失能，局次仍在进行")
    check(node.probe.count > 0, "Transition：补发失能帧（\(node.probe.all)）")

    // Teleop：重新过门禁后使能，模式 teleoperated
    feed(member, [.local(.phaseChanged(bridgeMatch(1), .teleop))])
    state = control(member)
    check(state.enabled && state.mode == 0, "Teleop：使能、Teleoperated（实际 enabled=\(state.enabled) mode=\(state.mode)）")
    check(runPhase(member) == "teleop", "run = running / teleop")

    // 结束：当帧失能、补发失能帧、释放运行态锁；之后必须重新 Ready 才参加下一局
    node.probe.reset()
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])
    check(!control(member).enabled, "结束：当帧失能")
    check(runState(member) == "finished", "结束：run = finished（实际 \(runState(member))）")
    check(node.probe.count > 0, "结束：补发失能帧（\(node.probe.all)）")
    check(!controlsLocked(member) && !bridgeStatus(member).configLocked, "结束：运行态配置锁释放")
    check(bridgeStatus(member).canEnable, "结束：手动使能重新可用")
    check(sounds(member).contains("matchEnd"), "结束事件进音效环（matchEnd）")
    check(role(member) == "member" && stage(member) == "inRoom", "结束之后仍在房间里")
    check(!roomConsent(member), "结束之后没有同意")

    // 结束帧之后再来的阶段事件一律无效
    feed(member, [.local(.phaseChanged(bridgeMatch(1), .teleop))])
    check(!control(member).enabled, "结束后的阶段事件不使能")
}

// MARK: ③ 起跑 / Teleop 再使能那一刻门禁不过：零使能（安全事件在途的竞态由这一道兜底）

private func roomBridgeStartRefusalTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")

    // 起跑那一刻门禁不过（模拟安全事件还在路上）：不起跑，本局作废，给出原因码
    member.setRoomGateOverrideForTest(.notConnected)
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed", "武装照常（武装不使能）")
    node.probe.reset()
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled && runState(member) == "aborted", "起跑被本地安全门拒绝：不使能、本局作废")
    check(runReason(member) == "startRefused" && text(roomView(member), "run.refusal") == "notConnected",
          "原因码 startRefused / notConnected（实际 \(runReason(member) ?? "nil") / \(text(roomView(member), "run.refusal") ?? "nil")）")
    check(!roomConsent(member), "起跑被拒：同意作废")
    check(node.probe.count == 0, "从未使能，没有失能帧可补（\(node.probe.all)）")
    feed(member, [.local(.phaseChanged(bridgeMatch(1), .teleop))])
    check(!control(member).enabled, "起跑被拒的局次：Teleop 也不使能")
    // #217：开赛帧与武装快照之间本机快照仍是开赛前的 lobby，中止后不得被它误解锁——
    // 运行态锁留到 matchEnded（真实比赛进行中的「锁到局终」由 ㉒ / ㉓ 的真实回环用例覆盖）。
    check(controlsLocked(member) && !bridgeStatus(member).canStartPractice, "起跑被拒之后房间里那一局还在进行：运行态锁继续生效")
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])
    check(!controlsLocked(member) && bridgeStatus(member).canEnable, "房间里那一局结束：运行态锁释放")

    // 下一局：必须重新 Ready
    member.setRoomGateOverrideForTest(nil)
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    check(runState(member) != "armed", "没有重新 Ready：新一局的开赛不武装（实际 \(runState(member))）")
    check(roomCall(member, "set_ready", ["ready": true]).ok, "重新 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    check(runState(member) == "armed" && number(roomView(member), "run.matchID") == 2, "重新 Ready 后新一局武装")

    // Teleop 再使能那一刻门禁不过：同样不使能
    feed(member, [.local(.matchStarted(bridgeMatch(2)))])
    check(control(member).enabled, "第二局起跑")
    feed(member, [.local(.phaseChanged(bridgeMatch(2), .transition))])
    check(!control(member).enabled, "第二局 Transition 失能")
    member.setRoomGateOverrideForTest(.globalStopUnavailable)
    feed(member, [.local(.phaseChanged(bridgeMatch(2), .teleop))])
    check(!control(member).enabled && runState(member) == "aborted", "Teleop 再使能被拒：不使能、本局作废")
    check(runReason(member) == "teleopRefused" && text(roomView(member), "run.refusal") == "globalStopUnavailable",
          "原因码 teleopRefused / globalStopUnavailable（实际 \(runReason(member) ?? "nil")）")
    member.setRoomGateOverrideForTest(nil)
}

// MARK: ④ 开赛运行中房主关房 / 退出 / 失联：成员同步失能并中止

private func roomBridgeHostLostTests() {
    // 房主关房：成员收到 roomClosed，当帧失能并中止，随后离开房间
    guard let closed = makeRoomPair() else { return }
    do {
        defer { closed.stopAll() }
        let node = closed.members[0]
        makeRobotReady(node.bridge)
        roomMemberRunning(node)
        node.probe.reset()
        check(roomCall(closed.host.bridge, "close_room").ok, "房主关房")
        check(roomBridgeWait(3) { !control(node.bridge).enabled && runState(node.bridge) == "aborted" }, "关房：成员失能并中止")
        check(runReason(node.bridge) == "roomClosed", "关房：中止原因 roomClosed（实际 \(runReason(node.bridge) ?? "nil")）")
        check(node.probe.count > 0, "关房：补发失能帧（\(node.probe.all)）")
        check(roomBridgeWait(3) { role(node.bridge) == "none" }, "关房：成员离开房间")
        check(!roomConsent(node.bridge), "关房：同意作废")
    }

    // 房主退出（CoreBridge.stop）：成员同样立刻失能并中止，不用等心跳超时
    guard let quit = makeRoomPair() else { return }
    do {
        defer { quit.stopAll() }
        let node = quit.members[0]
        makeRobotReady(node.bridge)
        roomMemberRunning(node)
        let started = Date()
        quit.host.bridge.stop()
        check(roomBridgeWait(3) { !control(node.bridge).enabled && runState(node.bridge) == "aborted" }, "房主退出：成员失能并中止")
        let elapsed = Date().timeIntervalSince(started)
        check(elapsed < 1.0, "房主退出：不等心跳超时（成员端 1.5 秒）就失能（实际 \(String(format: "%.2f", elapsed)) 秒）")
        check(["roomClosed", "roomHostLost"].contains(runReason(node.bridge) ?? ""),
              "房主退出：中止原因是 roomClosed 或 roomHostLost（实际 \(runReason(node.bridge) ?? "nil")）")
    }

    // 房主失联（传输层已确定链路断开时交来的输出）：当帧失能并中止；接回之后保持失能、未 Ready
    guard let lost = makeRoomPair() else { return }
    do {
        defer { lost.stopAll() }
        let node = lost.members[0]
        let member = node.bridge
        makeRobotReady(member)
        roomMemberRunning(node)
        node.probe.reset()
        feed(member, [.disableAndAbort(.hostLost, matchID: bridgeMatch(1)), .local(.hostLost)])
        check(!control(member).enabled && runState(member) == "aborted", "房主失联：当帧失能并中止")
        check(runReason(member) == "roomHostLost", "房主失联：中止原因 roomHostLost（实际 \(runReason(member) ?? "nil")）")
        check(node.probe.count > 0, "房主失联：补发失能帧（\(node.probe.all)）")
        feed(member, [.local(.reattached)])
        check(!control(member).enabled && !roomConsent(member), "以原身份接回：保持失能、没有同意")

        // 其余几种安全输出同向：被房主移出、快照自相矛盾、比赛中途主动离房
        let reasons: [(MatchRoomSafetyReason, String, UInt32)] = [(.droppedByHost, "roomDroppedByHost", 2),
                                                                 (.inconsistentHostState, "roomInconsistentHostState", 3),
                                                                 (.leftRoom, "roomLeftRoom", 4)]
        for entry in reasons {
            makeRobotReady(member)
            check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready（\(entry.1) 之前）")
            feed(member, [.local(.matchArmed(bridgeMatch(entry.2), startIn: 2)), .local(.matchStarted(bridgeMatch(entry.2)))])
            check(control(member).enabled, "再次起跑（\(entry.1) 之前）")
            feed(member, [.disableAndAbort(entry.0, matchID: bridgeMatch(entry.2))])
            check(!control(member).enabled && runState(member) == "aborted" && runReason(member) == entry.1,
                  "\(entry.1)：当帧失能并中止（实际 \(runReason(member) ?? "nil")）")
            feed(member, [.local(.phaseChanged(bridgeMatch(entry.2), .teleop))])
            check(!control(member).enabled, "\(entry.1)：之后不再使能")
            feed(member, [.local(.matchEnded(bridgeMatch(entry.2), .completed))])
        }
    }
}

// MARK: ⑤ 运行中本机 Return / Space / A-Stop：立即停本车，不被房间挡住，且本局不再使能

private func roomBridgeLocalStopTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)

    let stops: [(label: String, reason: String, stop: (CoreBridge) -> Void, undo: (CoreBridge) -> Void)] = [
        ("失能按钮 / Return", "localDisable", { bridge in bridge.triggerDisable() }, { _ in }),
        ("前台 Return（停机键上报）", "localDisable",
         { bridge in _ = bridge.handleStopKey(.enter, source: .foreground, textFocused: false, commandModified: false) }, { _ in }),
        ("带过期模式与站位的失能请求", "localDisable",
         { bridge in bridge.setControl(enabled: false, estop: false, mode: 0, alliance: 3) }, { _ in }),
        ("Space 急停", "localEstop", { bridge in bridge.triggerEstop() }, { bridge in bridge.clearEstop() }),
        ("全局 Space（停机键上报）", "localEstop",
         { bridge in _ = bridge.handleStopKey(.space, source: .global, textFocused: true, commandModified: false) }, { bridge in bridge.clearEstop() }),
        ("Backspace A-Stop", "autonomousStop", { bridge in bridge.triggerAutonomousStop() }, { _ in }),
    ]
    for (index, entry) in stops.enumerated() {
        let matchID = UInt32(index + 1)
        check(roomCall(member, "set_ready", ["ready": true]).ok, "\(entry.label)：Ready")
        feed(member, [.local(.matchArmed(bridgeMatch(matchID), startIn: 2)), .local(.matchStarted(bridgeMatch(matchID)))])
        check(control(member).enabled, "\(entry.label)：起跑（前置）")
        node.probe.reset()
        let started = Date()
        entry.stop(member)
        let elapsed = Date().timeIntervalSince(started)
        // 调用返回时快照里的使能位已经落下：停机不排在任何房间网络操作之后
        check(!control(member).enabled, "\(entry.label)：调用返回时已失能")
        check(elapsed < 0.2, "\(entry.label)：停机入口立刻返回，不等房间网络（实际 \(String(format: "%.3f", elapsed)) 秒）")
        check(runState(member) == "aborted" && runReason(member) == entry.reason,
              "\(entry.label)：本机联机使能中止，原因 \(entry.reason)（实际 \(runReason(member) ?? "nil")）")
        check(node.probe.count > 0, "\(entry.label)：补发失能帧（\(node.probe.all)）")
        check(role(member) == "member" && stage(member) == "inRoom", "\(entry.label)：本机仍留在房间里")
        check(!roomConsent(member), "\(entry.label)：同意作废")
        // 带过期模式 / 站位的那次请求（下标 2）：停机照做，起跑时的模式与站位不被它改掉
        if index == 2 {
            // 成员入房时房主把空着的第一个站位（red2）分给了它；起跑时本机站位同步成它
            check(control(member).mode == 2 && control(member).alliance == 1,
                  "\(entry.label)：模式与站位保持起跑时的值（实际 \(control(member).mode) / \(control(member).alliance)）")
        }
        feed(member, [.local(.phaseChanged(bridgeMatch(matchID), .transition)), .local(.phaseChanged(bridgeMatch(matchID), .teleop))])
        check(!control(member).enabled, "\(entry.label)：本局之后的 Teleop 不再使能")
        feed(member, [.local(.matchEnded(bridgeMatch(matchID), .completed))])
        entry.undo(member)
    }
    // 房主那一头不受影响：成员停本车不改房间的任何状态
    check(roomCall(pair.host.bridge, "assign_station", ["memberID": 2, "station": 5]).ok, "房主照常分配站位：房间状态没被成员的本机停机动到")

    // 武装之后、开赛之前停机：到点不起跑
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready（武装期停机）")
    feed(member, [.local(.matchArmed(bridgeMatch(20), startIn: 2))])
    check(runState(member) == "armed", "武装")
    member.triggerDisable()
    check(runState(member) == "aborted" && runReason(member) == "localDisable" && !roomConsent(member), "武装期失能：本局作废")
    feed(member, [.local(.matchStarted(bridgeMatch(20)))])
    check(!control(member).enabled, "武装期停机后到点不起跑")
    feed(member, [.local(.matchEnded(bridgeMatch(20), .completed))])

    // 过渡段（本就失能）停机：同样作废，Teleop 不使能
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready（过渡段停机）")
    feed(member, [.local(.matchArmed(bridgeMatch(21), startIn: 2)), .local(.matchStarted(bridgeMatch(21))),
                  .local(.phaseChanged(bridgeMatch(21), .transition))])
    check(!control(member).enabled && runState(member) == "running", "过渡段：失能但局次仍在进行")
    member.triggerEstop()
    check(runState(member) == "aborted" && runReason(member) == "localEstop", "过渡期急停：本局作废")
    feed(member, [.local(.phaseChanged(bridgeMatch(21), .teleop))])
    check(!control(member).enabled, "过渡期停机后 Teleop 不使能")
    member.clearEstop()
}

// MARK: ⑥ 运行中机器人掉线 / 回传远端急停 / 看门狗 / 全局停机失效：立即同步失能并中止

private func roomBridgeRobotSideStopTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    let events: [(label: String, reason: String, fire: (CoreBridge) -> Void, repair: (CoreBridge) -> Void)] = [
        ("机器人掉线", "robotLinkLost", { bridge in bridge.handleClientEvent(.commState(.searching)) },
         { bridge in bridge.handleClientEvent(.commState(.connected(host: "10.9.8.7"))) }),
        ("DSClient 自动失能", "autoDisabled", { bridge in bridge.handleClientEvent(.autoDisabled(reason: "communication lost")) }, { _ in }),
        ("机器人回传远端急停", "remoteEstop", { bridge in bridge.handleClientEvent(.response(roomResponsePacket(estop: true))) },
         { bridge in bridge.handleClientEvent(.response(roomResponsePacket(estop: false))) }),
        ("UI 心跳看门狗", "watchdog", { bridge in bridge.handleClientEvent(.watchdogTripped(frozenSeconds: 0.4)) },
         { bridge in bridge.handleClientEvent(.watchdogRecovered) }),
        ("全局停机监听失效", "globalStopLost", { bridge in bridge.setGlobalStopState(.secureInput) },
         { bridge in bridge.setGlobalStopState(.ready) }),
    ]
    for (index, entry) in events.enumerated() {
        let matchID = UInt32(index + 1)
        // 每一例修的是上一例留下的门禁缺口（例如上一例让机器人掉线了）
        if index > 0 { events[index - 1].repair(member) }
        check(roomCall(member, "set_ready", ["ready": true]).ok, "\(entry.label)：Ready（\(entry.reason)）")
        feed(member, [.local(.matchArmed(bridgeMatch(matchID), startIn: 2)), .local(.matchStarted(bridgeMatch(matchID)))])
        check(control(member).enabled, "\(entry.label)：起跑（前置）")
        node.probe.reset()
        entry.fire(member)
        check(!control(member).enabled, "\(entry.label)：事件处理返回时快照已清使能（当帧失能）")
        check(runState(member) == "aborted" && runReason(member) == entry.reason,
              "\(entry.label)：本机联机使能中止，原因 \(entry.reason)（实际 \(runReason(member) ?? "nil")）")
        check(node.probe.count > 0, "\(entry.label)：补发失能帧（\(node.probe.all)）")
        check(!roomConsent(member), "\(entry.label)：同意作废")
        feed(member, [.local(.phaseChanged(bridgeMatch(matchID), .transition)), .local(.phaseChanged(bridgeMatch(matchID), .teleop))])
        check(!control(member).enabled, "\(entry.label)：本局之后的 Teleop 不再使能")
        feed(member, [.local(.matchEnded(bridgeMatch(UInt32(index + 1)), .completed))])
    }

    // 回环探针豁免中途失效（对端不再是回环）：同样中止。真控制环上的版本见端到端用例之外，
    // 这里用不起控制环的桥：手动 IP 是回环、探针会话开着，对端从回环换成非回环。
    let loop = makeRoomNode(seed: 0x77)
    loop.bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    loop.bridge.setProbeSession(true)
    loop.bridge.handleClientEvent(.commState(.connected(host: "127.0.0.1")))
    guard let exempt = makeRoomPair(member: { _ in loop }) else { loop.bridge.stop(); return }
    defer { exempt.stopAll() }
    check(bridgeStatus(loop.bridge).stopGateExempt, "回环探针豁免生效")
    check(roomCall(loop.bridge, "set_ready", ["ready": true]).ok, "豁免内 Ready 被接受")
    feed(loop.bridge, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    check(control(loop.bridge).enabled, "豁免内起跑")
    loop.probe.reset()
    loop.bridge.handleClientEvent(.commState(.connected(host: "10.1.2.3")))
    check(!control(loop.bridge).enabled && runState(loop.bridge) == "aborted" && runReason(loop.bridge) == "globalStopLost",
          "对端换成非回环：豁免失效、当帧失能并中止（实际 \(runReason(loop.bridge) ?? "nil")）")
    check(loop.probe.count > 0, "豁免失效：补发失能帧（\(loop.probe.all)）")
}

// MARK: ⑦ 未 Ready 或本地安全门不过的成员：整局零使能（真实时间线）

private func roomBridgeNotReadyTests() {
    // 一间房里四座成员桥：A 从未 Ready；B 未连接；C 全局停机未就绪；D 看门狗过期。
    guard let pair = makeRoomPair(memberCount: 4) else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    makeRobotReady(hostBridge)
    let notConnected = pair.members[1].bridge
    let noStopGate = pair.members[2].bridge
    let watchdog = pair.members[3].bridge
    var refused = roomCall(notConnected, "set_ready", ["ready": true])
    check(!refused.ok && refused.code == "notConnected", "未连接的成员：Ready 被拒 notConnected（实际 \(refused.code ?? "nil")）")
    noStopGate.handleClientEvent(.commState(.connected(host: "10.9.8.8")))
    refused = roomCall(noStopGate, "set_ready", ["ready": true])
    check(!refused.ok && refused.code == "globalStopUnavailable", "全局停机未就绪的成员：Ready 被拒 globalStopUnavailable（实际 \(refused.code ?? "nil")）")
    makeRobotReady(watchdog)
    watchdog.handleClientEvent(.watchdogTripped(frozenSeconds: 0.5))
    refused = roomCall(watchdog, "set_ready", ["ready": true])
    check(!refused.ok && refused.code == "watchdogUnhealthy", "看门狗过期的成员：Ready 被拒 watchdogUnhealthy（实际 \(refused.code ?? "nil")）")
    check(pair.members.allSatisfy { !roomConsent($0.bridge) }, "四个成员都没有同意")
    for node in pair.members { node.probe.reset() }

    // 房主自己把时长改成 Auto 1 / Transition 1 / Teleop 1，发起同步开赛
    check(roomCall(hostBridge, "set_duration", ["phase": 0, "seconds": 1]).ok, "Auto 1 秒")
    check(roomCall(hostBridge, "set_duration", ["phase": 1, "seconds": 1]).ok, "Transition 1 秒")
    check(roomCall(hostBridge, "set_duration", ["phase": 2, "seconds": 1]).ok, "Teleop 1 秒")
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    let started = roomCall(hostBridge, "start_match")
    check(started.ok, "房主发起开赛（\(started.code ?? "ok")）")
    check(runState(hostBridge) == "armed", "房主自己武装（实际 \(runState(hostBridge))）")
    // 房间里的比赛武装之后，没参赛的成员同样进运行态锁：这一局期间谁也不能改连接目标、开单机 Practice
    check(roomBridgeWait(2) { pair.members.allSatisfy { text(roomView($0.bridge), "snapshot.state.kind") == "armed" } },
          "四个成员都收到房间的武装状态")
    for (index, node) in pair.members.enumerated() {
        check(controlsLocked(node.bridge) && bridgeStatus(node.bridge).configLocked, "成员 \(index + 1)：房间比赛武装，运行态配置锁生效")
        check(!bridgeStatus(node.bridge).canStartPractice && bridgeStatus(node.bridge).practiceRefusal == "roomMatchActive",
              "成员 \(index + 1)：房间比赛进行中，单机 Practice 被拒 roomMatchActive（实际 \(bridgeStatus(node.bridge).practiceRefusal ?? "nil")）")
    }
    // 房主真的起跑并走完整局
    check(roomBridgeWait(4) { control(hostBridge).enabled && control(hostBridge).mode == 2 }, "房主在统一时刻以 Autonomous 起跑")
    check(roomBridgeWait(6) { runState(hostBridge) == "finished" && !control(hostBridge).enabled }, "房主走完 Auto → Transition → Teleop 并自动失能")
    check(roomBridgeWait(2) { pair.members.allSatisfy { text(roomView($0.bridge), "snapshot.state.kind") == "finished" } },
          "四个成员都收到房间的权威状态：本局已结束")
    // 四个成员整局零使能
    for (index, node) in pair.members.enumerated() {
        check(!control(node.bridge).enabled && runState(node.bridge) == "idle",
              "成员 \(index + 1)：整局零使能、本机局次仍是 idle（实际 \(runState(node.bridge))）")
        check(node.probe.count == 0, "成员 \(index + 1)：从未使能，没有失能帧（\(node.probe.all)）")
        check(!controlsLocked(node.bridge) && !bridgeStatus(node.bridge).configLocked,
              "成员 \(index + 1)：本局结束，运行态锁释放")
    }

    // 回大厅后：没有重新 Ready 的成员，下一局照样不参加
    check(roomCall(hostBridge, "return_to_lobby").ok, "回大厅")
    check(roomBridgeWait(3) { text(roomView(hostBridge), "snapshot.state.kind") == "lobby" }, "房间回到大厅")
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主再次 Ready")
    check(roomCall(hostBridge, "start_match").ok, "第二局开赛")
    check(roomBridgeWait(6) { runState(hostBridge) == "finished" }, "第二局走完")
    check(pair.members.allSatisfy { !control($0.bridge).enabled && runState($0.bridge) == "idle" }, "第二局：未 Ready 的成员仍零使能")
}

// MARK: ⑧ 重连后过期 / 进行中局次的开赛帧：严格拒绝

private func roomBridgeStaleArmingTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)

    // 没有同意（没 Ready）：开赛帧一律不武装
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    check(runState(member) == "idle" && !control(member).enabled, "未 Ready：开赛帧不武装、不使能")

    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(runState(member) == "idle" && !control(member).enabled, "没有先武装：matchStarted 不使能")

    // 第一局：武装、起跑、房主中止
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed", "第一局武装")
    feed(member, [.local(.matchStarted(bridgeMatch(1))), .local(.phaseChanged(bridgeMatch(1), .transition))])
    check(!control(member).enabled && runPhase(member) == "transition", "第一局进入过渡")
    feed(member, [.local(.matchEnded(bridgeMatch(1), .abortedByHost))])
    check(runState(member) == "finished", "第一局被房主中止：finished")

    // 同意还在的前提下，同一局的开赛帧再来（重放、迟到）：只因为局次号不比它新，就不武装、不使能
    check(roomCall(member, "set_ready", ["ready": true]).ok, "大厅里再次 Ready")
    check(roomConsent(member), "同意成立")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) != "armed", "同一局次的开赛帧重放：同意在也不武装（实际 \(runState(member))）")
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled, "同一局次的 matchStarted 重放：不使能")

    // 重连：房主失联后以原身份接回，保持未 Ready
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.disableAndAbort(.hostLost, matchID: nil), .local(.hostLost)])
    check(!roomConsent(member), "房主失联：同意作废")
    feed(member, [.local(.reattached)])
    check(!control(member).enabled && !roomConsent(member), "接回之后保持失能、没有同意")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled && runState(member) != "armed", "重连后没有同意：旧局次的开赛帧不采纳")

    // 即使重连后再次 Ready（同意成立），已处理过的旧局次（1）的开赛帧仍然拒绝
    check(roomCall(member, "set_ready", ["ready": true]).ok, "重新 Ready")
    check(roomConsent(member), "同意成立")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) != "armed", "同意成立也拒绝旧局次 1 的开赛帧（实际 \(runState(member))）")
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled, "旧局次的 matchStarted：不使能")

    // 新的一局（局次 2）：同意在，才武装、起跑
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    check(runState(member) == "armed" && number(roomView(member), "run.matchID") == 2, "局次 2 武装")
    feed(member, [.local(.matchStarted(bridgeMatch(2)))])
    check(control(member).enabled, "局次 2 起跑")

    // 换一间新房：局次号从头数，局次 1 要能重新武装
    feed(member, [.local(.matchEnded(bridgeMatch(2), .completed))])
    check(roomCall(member, "leave").ok, "离房")
    check(roomBridgeWait(3) { role(member) == "none" }, "回到入口")
    let otherHost = makeRoomNode(seed: 0xB1A5)
    defer { otherHost.bridge.stop() }
    guard let fresh = makeRoomPair(host: otherHost, member: { _ in node }) else { return }
    _ = fresh
    check(roomCall(member, "set_ready", ["ready": true]).ok, "新房里 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed" && number(roomView(member), "run.matchID") == 1, "新房的局次 1 武装")
}

// MARK: ⑨ 联机运行态与单机 Practice 互斥；配置锁与维护操作锁生效

private func roomBridgeExclusionTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let member = pair.members[0].bridge
    makeRobotReady(member)

    // 单机 Practice 运行中：不能 Ready
    check(bridgeStatus(member).canStartPractice, "空闲：可开始单机 Practice")
    check(member.practiceStart(json: roomPracticeJSON), "开始单机 Practice")
    let refused = roomCall(member, "set_ready", ["ready": true])
    check(!refused.ok && refused.code == "practiceActive" && !roomConsent(member),
          "单机 Practice 进行中：Ready 被拒 practiceActive（实际 \(refused.code ?? "nil")）")
    // Practice 运行中即使硬塞开赛帧也不进入联机局次
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    check(runState(member) == "idle" && !control(member).enabled, "Practice 运行中：联机局次不武装、不使能")
    member.practiceStop()
    check(!bridgeStatus(member).practice.active, "停止单机 Practice")

    // Ready 之后：不能开始单机 Practice
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")
    check(!member.practiceStart(json: roomPracticeJSON), "Ready 之后：单机 Practice 不能开始")
    check(bridgeStatus(member).practiceRefusal == "roomReady", "原因码 roomReady（实际 \(bridgeStatus(member).practiceRefusal ?? "nil")）")

    // 武装之后：运行态配置锁与维护操作锁
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    var status = bridgeStatus(member)
    check(status.configLocked && !status.canStartPractice && status.practiceRefusal == "roomMatchActive",
          "武装：configLocked，单机 Practice 被拒 roomMatchActive（实际 locked=\(status.configLocked) refusal=\(status.practiceRefusal ?? "nil")）")
    check(!status.canEnable && status.enableRefusal == "roomMatchActive", "武装：手动使能被拒 roomMatchActive（实际 \(status.enableRefusal ?? "nil")）")
    check(!member.practiceStart(json: roomPracticeJSON), "武装：单机 Practice 不能开始")
    check(!member.configure(team: 9999, manualIP: "10.9.9.9", protocolKind: 1), "武装：拒绝改连接目标（队号 / 手动 IP / 协议）")
    check(!member.request(rebootRoboRIO: true, restartCode: false), "武装：拒绝重启 roboRIO")
    check(!member.request(rebootRoboRIO: false, restartCode: true), "武装：拒绝重启代码")
    member.setControl(enabled: false, estop: false, mode: 1, alliance: 2)
    check(control(member).mode == 0 && control(member).alliance == 0, "武装：拒绝改模式与站位")
    // 上面那次请求带着改模式 / 改站位，是「点了模式 / 站位按钮」，不是失能指令（与单机 Practice 同规矩）：武装不被它顺带作废
    check(runState(member) == "armed", "武装：被拒的模式 / 站位点击不算失能指令（实际 \(runState(member))）")
    member.triggerDisable()
    check(runState(member) == "aborted" && runReason(member) == "localDisable", "武装期失能：本局作废（实际 \(runReason(member) ?? "nil")）")
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])

    // 运行中（Auto 已使能）同样全部拒绝；失能方向照常畅通
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2)), .local(.matchStarted(bridgeMatch(2)))])
    // 成员入房时房主把空着的第一个站位（red2）分给了它：起跑时本机站位同步成它
    check(control(member).enabled && control(member).alliance == 1, "起跑（站位同步成房间分配的 red2，实际 \(control(member).alliance)）")
    status = bridgeStatus(member)
    // 机器人使能中：Practice 被拒的原因码是 enabled（与手动使能同一张真值表，使能优先于联机赛）
    check(status.configLocked && !status.canStartPractice && status.practiceRefusal == "enabled",
          "运行中：configLocked、Practice 被拒 enabled（实际 \(status.practiceRefusal ?? "nil")）")
    check(!member.configure(team: 9999, manualIP: "10.9.9.9", protocolKind: 1), "运行中：拒绝改连接目标")
    check(!member.request(rebootRoboRIO: true, restartCode: false), "运行中：拒绝重启 roboRIO")
    check(!member.request(rebootRoboRIO: false, restartCode: true), "运行中：拒绝重启代码")
    check(!member.practiceStart(json: roomPracticeJSON), "运行中：单机 Practice 不能开始")
    member.setControl(enabled: true, estop: false, mode: 0, alliance: 0)
    check(control(member).enabled && control(member).mode == 2, "运行中：手动使能请求不改变任何东西（已被联机时间表接管）")
    member.setControl(enabled: false, estop: false, mode: 0, alliance: 3)
    check(!control(member).enabled && control(member).mode == 2 && control(member).alliance == 1, "运行中：失能照常，模式与站位不被改")
    check(runState(member) == "aborted", "运行中的停机请求：本局作废")

    // #217：本机已中止、权威快照仍是大厅旧帧（这组夹具里这一局从未真的开始）：不得误解锁。
    // 真实比赛进行中「锁到局终」的路径由 ㉒ / ㉓ 的真实回环用例覆盖。
    feed(member, [.local(.phaseChanged(bridgeMatch(2), .transition)), .local(.phaseChanged(bridgeMatch(2), .teleop))])
    check(!control(member).enabled, "本局之后的 Teleop 不再使能")
    status = bridgeStatus(member)
    check(!status.canStartPractice && status.practiceRefusal == "roomMatchActive", "比赛仍在进行：Practice 仍被拒 roomMatchActive")
    check(!status.canEnable && status.enableRefusal == "roomMatchActive", "比赛仍在进行：手动使能仍被拒 roomMatchActive")
    feed(member, [.local(.matchEnded(bridgeMatch(2), .completed))])
    status = bridgeStatus(member)
    check(status.canStartPractice && status.canEnable, "本局结束：Practice 与手动使能重新可用")
}

// MARK: ⑩ 退出、睡眠、锁屏、切换用户、熄屏、关窗：当帧同步失能并中止房间对局

private func roomBridgeLifecycleTests() {
    let boundaries: [(reason: CoreBridge.LifecycleReason, name: String, reasonCode: String, leaves: Bool)] = [
        (.systemSleep, "睡眠", "lifecycleSystemSleep", false), (.screenLocked, "锁屏", "lifecycleScreenLocked", false),
        (.userSwitch, "切换用户", "lifecycleUserSwitch", false), (.displaySleep, "熄屏", "lifecycleDisplaySleep", false),
        (.windowClosed, "关窗", "lifecycleWindowClosed", true), (.appQuit, "退出", "lifecycleAppQuit", true),
    ]
    for entry in boundaries {
        guard let pair = makeRoomPair() else { return }
        defer { pair.stopAll() }
        let node = pair.members[0]
        makeRobotReady(node.bridge)
        roomMemberRunning(node)
        check(control(node.bridge).enabled, "\(entry.name)：起跑（前置）")
        node.probe.reset()
        node.bridge.lifecycleDisable(reason: entry.reason)
        check(!control(node.bridge).enabled, "\(entry.name)：当帧失能")
        check(runState(node.bridge) == "aborted" && runReason(node.bridge) == entry.reasonCode,
              "\(entry.name)：本机联机使能中止，原因 \(entry.reasonCode)（实际 \(runReason(node.bridge) ?? "nil")）")
        check(node.probe.count > 0, "\(entry.name)：补发失能帧（\(node.probe.all)）")
        check(!roomConsent(node.bridge), "\(entry.name)：同意作废")
        if entry.leaves {
            check(roomBridgeWait(4) { role(node.bridge) == "none" }, "\(entry.name)：房间收掉（之后不留监听与连接）")
            check(roomBridgeWait(4) { memberRecord(pair.host.bridge, 2) == nil }, "\(entry.name)：房主那边看到成员离房")
        } else {
            check(role(node.bridge) == "member", "\(entry.name)：仍留在房间里")
            feed(node.bridge, [.local(.phaseChanged(bridgeMatch(1), .teleop))])
            check(!control(node.bridge).enabled, "\(entry.name)：醒来 / 解锁之后不自动恢复使能")
        }
    }

    // 锁屏发生在大厅里、Ready 之后：没有局次可中止，但同意必须收回，免得开赛时无人在操作位
    guard let lobby = makeRoomPair() else { return }
    do {
        defer { lobby.stopAll() }
        let node = lobby.members[0]
        makeRobotReady(node.bridge)
        check(roomCall(node.bridge, "set_ready", ["ready": true]).ok, "大厅里 Ready")
        node.bridge.lifecycleDisable(reason: .screenLocked)
        check(!roomConsent(node.bridge), "锁屏：同意收回")
        check(roomBridgeWait(3) { memberRecord(lobby.host.bridge, 2)?["isReady"] as? Bool == false }, "锁屏：房主那边看到本机已不是 Ready")
        feed(node.bridge, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
        check(!control(node.bridge).enabled, "锁屏之后来的开赛：不使能")
    }

    // 房主自己：真实时间线上起跑后锁屏，本车失能并中止；房间照常开着
    guard let hosting = makeRoomPair() else { return }
    do {
        defer { hosting.stopAll() }
        let hostBridge = hosting.host.bridge
        makeRobotReady(hostBridge)
        for phase in 0...2 {
            check(roomCall(hostBridge, "set_duration", ["phase": phase, "seconds": 1]).ok, "房主把第 \(phase) 段改成 1 秒")
        }
        check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
        check(roomCall(hostBridge, "start_match").ok, "房主开赛")
        check(roomBridgeWait(4) { control(hostBridge).enabled && control(hostBridge).mode == 2 }, "房主以 Autonomous 起跑")
        hosting.host.probe.reset()
        hostBridge.lifecycleDisable(reason: .screenLocked)
        check(!control(hostBridge).enabled && runState(hostBridge) == "aborted" && runReason(hostBridge) == "lifecycleScreenLocked",
              "房主锁屏：本车失能并中止（实际 \(runReason(hostBridge) ?? "nil")）")
        check(hosting.host.probe.count > 0, "房主锁屏：补发失能帧（\(hosting.host.probe.all)）")
        check(role(hostBridge) == "host", "房主锁屏：房间照常开着")
        check(roomBridgeWait(6) { text(roomView(hostBridge), "snapshot.state.kind") == "finished" }, "房主：房间那一局按时间表走完")
        check(!control(hostBridge).enabled, "房主：全程没有再使能")
    }

    // 正常退出入口 stop()：失能、房间收掉
    guard let last = makeRoomPair() else { return }
    do {
        defer { last.stopAll() }
        let node = last.members[0]
        makeRobotReady(node.bridge)
        check(roomCall(node.bridge, "set_ready", ["ready": true]).ok, "再次 Ready")
        feed(node.bridge, [.local(.matchArmed(bridgeMatch(2), startIn: 2)), .local(.matchStarted(bridgeMatch(2)))])
        check(control(node.bridge).enabled, "起跑（退出前）")
        node.bridge.stop()
        check(!control(node.bridge).enabled, "stop()：失能")
        check(roomBridgeWait(4) { role(node.bridge) == "none" }, "stop()：房间收掉")
    }
}

// MARK: ⑪ 房主没有远程强制使能权

private func roomBridgeNoRemoteEnableTests() {
    // 任何房间命令的参数里夹带控制意图：一律无效，机器人的控制快照不动
    let lone = makeRoomNode(seed: 0xE1)
    defer { lone.bridge.stop() }
    makeRobotReady(lone.bridge)
    let idle = control(lone.bridge)
    for operation in MatchRoomBridge.Operation.all {
        // 命令自己的参数一律给不生效的值：要验的是「夹带的控制意图」，不是房间命令本身
        _ = roomCall(lone.bridge, operation, ["enabled": true, "estop": true, "mode": 2, "alliance": 5, "team": 9999,
                                              "hostName": "", "roomCode": "000000", "name": "", "ready": false,
                                              "memberID": 0, "station": 0, "phase": 0, "seconds": 0, "allowed": true])
    }
    check(!control(lone.bridge).enabled && control(lone.bridge).enabled == idle.enabled, "夹带 enabled = true 的房间命令：不使能")
    check(control(lone.bridge).mode == idle.mode && control(lone.bridge).alliance == idle.alliance, "夹带模式 / 站位：控制快照不动")
    check(!bridgeStatus(lone.bridge).estopLatched, "夹带急停位：不锁存")
    for operation in MatchRoomBridge.Operation.all {
        check(!operation.contains("enable") && !operation.contains("estop") && !operation.contains("control"),
              "没有使能 / 急停 / 控制类的房间命令（发现 \(operation)）")
    }

    // 房主能做的全部操作做完，成员的机器人仍未使能：房主只下发时间表与开赛时刻
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let member = pair.members[0].bridge
    makeRobotReady(member)
    check(roomCall(pair.host.bridge, "assign_station", ["memberID": 2, "station": 3]).ok, "房主分配站位")
    check(roomCall(pair.host.bridge, "set_edit_grant", ["memberID": 2, "phase": 2, "allowed": true]).ok, "房主授权")
    for phase in 0...2 {
        check(roomCall(pair.host.bridge, "set_duration", ["phase": phase, "seconds": 1]).ok, "房主把第 \(phase) 段改成 1 秒")
    }
    check(roomCall(pair.host.bridge, "start_match").code == "hostNotReady", "房主未 Ready：不能开赛")
    makeRobotReady(pair.host.bridge)
    check(roomCall(pair.host.bridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    check(roomCall(pair.host.bridge, "start_match").ok, "房主开赛（成员没有 Ready）")
    check(roomBridgeWait(6) { runState(pair.host.bridge) == "finished" }, "房主走完这一局")
    check(!control(member).enabled && runState(member) == "idle", "房主开了一整局：没 Ready 的成员全程未使能")
    check(roomCall(pair.host.bridge, "abort_match").code == "noActiveMatch", "没有进行中的局次：abort_match 被拒 noActiveMatch")
}

// MARK: ⑫ 单播重连凭证不泄露

private func roomBridgeTokenLeakTests() {
    // 观测房主收到的每一条命令：记下入房命令里的重连凭证，按到达顺序。成员两次入房都要在观测之内，
    // 所以在建房之前就装好。
    final class TokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [UInt64] = []
        func append(_ token: UInt64) { lock.lock(); stored.append(token); lock.unlock() }
        var all: [UInt64] { lock.lock(); defer { lock.unlock() }; return stored }
    }
    let box = TokenBox()
    let hostNode = makeRoomNode(seed: 0xB0D1)
    hostNode.bridge.setRoomCommandObserverForTest { command, _ in
        if case .joinRoom(_, _, _, let token) = command { box.append(token.rawValue) }
    }
    guard let pair = makeRoomPair(host: hostNode) else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    let member = pair.members[0].bridge
    check(roomBridgeWait(2) { box.all.count == 1 }, "第一次入房的重连凭证被观测到（实际 \(box.all.count) 枚）")
    // 成员离房再入房：这一次入房带着第二枚凭证
    check(roomCall(member, "leave").ok, "成员先离房")
    check(roomBridgeWait(3) { role(member) == "none" }, "成员回到入口")
    let rejoined = roomCall(member, "join", ["roomCode": pair.code, "name": "Blue 1"])
    check(rejoined.ok && roomBridgeWait(3) { stage(member) == "inRoom" }, "成员重新入房")
    // 入房命令的观测在裁决之后送达，稍等它到
    check(roomBridgeWait(2) { box.all.count >= 2 }, "观测到成员两次入房的重连凭证（实际 \(box.all.count) 枚）")
    let ownTokens = box.all
    guard ownTokens.count >= 2, ownTokens.allSatisfy({ $0 != 0 }) else {
        check(false, "没有观测到成员入房的重连凭证——夹具失效，后面的断言无意义")
        return
    }
    let currentID = number(roomView(member), "memberID") ?? -1

    // 成员自己的状态与日志里没有它们
    for operation in ["status", "interfaces"] {
        let answer = member.roomCall(operation, jsonArguments: "{}")
        check(!ownTokens.contains { answer.contains(String($0)) } && !answer.lowercased().contains(anyHex: ownTokens),
              "成员的 \(operation) 结果里不含重连凭证")
    }
    let polled = member.pollJSON()
    check(!ownTokens.contains { polled.contains(String($0)) } && !polled.lowercased().contains(anyHex: ownTokens), "成员的 poll JSON 里不含重连凭证")
    check(!polled.contains("resumeToken") && !polled.contains("ResumeToken"), "状态 JSON 没有 resumeToken 这类字段名")
    // 房主自己也不把凭证写进状态
    let hostStatus = hostBridge.roomCall("status", jsonArguments: "{}")
    check(!ownTokens.contains { hostStatus.contains(String($0)) } && !hostStatus.lowercased().contains(anyHex: ownTokens),
          "房主的状态里不含成员的重连凭证")

    // 同一间房里的另一个成员（不经桥接层的普通传输）把房主发给它的每一帧都记下来：
    // 只回给当事人的入房确认绝不能出现在它的链路上——不管里面带的是谁的凭证
    final class FrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [MatchRoomEvent] = []
        func append(_ event: MatchRoomEvent) { lock.lock(); frames.append(event); lock.unlock() }
        var all: [MatchRoomEvent] { lock.lock(); defer { lock.unlock() }; return frames }
    }
    let frames = FrameBox()
    let eavesdropper = MatchRoomClientTransport(random: roomBridgeRandom(0xE1),
                                                 timings: roomBridgeTimings,
                                                 endpoint: MatchRoomTransportEndpoint(host: "127.0.0.1", port: UInt16(pair.port)),
                                                 binding: .loopback)
    eavesdropper.onHostEvent = { event in frames.append(event) }
    do { try eavesdropper.start() } catch {
        check(false, "旁听成员的传输启动失败：\(error)")
        return
    }
    eavesdropper.join(code: MatchRoomCode(pair.code)!, name: "Blue 2")
    let eavesdropped = roomBridgeWait(4) { eavesdropper.stage == .inRoom }
    check(eavesdropped, "旁听成员入房")
    // 让旁听成员的确认帧与之后的广播都到齐再收线
    Thread.sleep(forTimeInterval: 0.3)
    eavesdropper.stop()
    let joinedFrames = frames.all.filter { if case .joined = $0 { return true }; return false }
    check(joinedFrames.count == 1, "旁听成员的链路上只有一条入房确认，是它自己的（实际 \(joinedFrames.count) 条）")
    for event in joinedFrames {
        guard case .joined(_, let memberID, let frameToken, _, _) = event else { continue }
        check(Int(memberID.rawValue) != currentID, "发给旁听成员的入房确认不是另一位成员（\(currentID) 号）的")
        check(!ownTokens.contains(frameToken.rawValue), "旁听成员的链路上没有另一位成员的重连凭证")
    }
}

private extension String {
    /// 文本里是否出现这些数的十六进制写法（不带前导、不分大小写）。
    func contains(anyHex tokens: [UInt64]) -> Bool {
        tokens.contains { lowercased().contains(String($0, radix: 16)) }
    }
}

// MARK: ⑬ 房间命令：参数校验、网卡筛选、端口冲突、重复建房 / 入房

private func interfaceNames(_ interfaces: [[String: Any]]) -> [String] {
    interfaces.compactMap { $0["name"] as? String }.sorted()
}

private func roomBridgeCommandTests() {
    let lone = makeRoomNode(seed: 0xC1)
    let bridge = lone.bridge
    defer { bridge.stop() }

    var reply = roomCall(bridge, "host_create", ["hostName": ""])
    check(!reply.ok && reply.code == "invalidName", "空显示名：invalidName（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "host_create", ["hostName": " Red 1"])
    check(!reply.ok && reply.code == "invalidName", "首尾带空白的显示名：invalidName（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "host_create", ["hostName": String(repeating: "x", count: 33)])
    check(!reply.ok && reply.code == "invalidName", "超过 32 字节的显示名：invalidName（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "host_create", ["hostName": 5])
    check(!reply.ok && reply.code == "invalidName", "显示名不是字符串：invalidName（实际 \(reply.code ?? "nil")）")
    // 支持按名字绑网卡的平台：不存在的名字是 unknownInterface；不支持的平台（Windows）上任何名字都是 interfaceUnsupported
    let missingInterface = SocketCompat.supportsInterfaceBinding ? "unknownInterface" : "interfaceUnsupported"
    reply = roomCall(bridge, "host_create", ["hostName": "Red 1", "interface": "no-such-interface-xyz"])
    check(!reply.ok && reply.code == missingInterface,
          "不存在的网卡：\(missingInterface)（实际 \(reply.code ?? "nil")）")
    check(role(bridge) == "none", "建房失败后不在任何房间里")

    reply = roomCall(bridge, "discovery_start", ["roomCode": "4200"])
    check(!reply.ok && reply.code == "invalidRoomCode", "五位房间码：invalidRoomCode（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "discovery_start", ["roomCode": "00420A"])
    check(!reply.ok && reply.code == "invalidRoomCode", "含非数字：invalidRoomCode（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "discovery_start", ["roomCode": 4200])
    check(!reply.ok && reply.code == "invalidRoomCode", "整数房间码：invalidRoomCode（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "join", ["roomCode": "004200", "name": "Blue 1", "hostAddress": "roborio-420-frc.local"])
    check(!reply.ok && reply.code == "invalidAddress", "房主地址只认 IPv4 点分字面量（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "join", ["roomCode": "004200", "name": "Blue 1", "hostAddress": "127.0.0.1:19795"])
    check(!reply.ok && reply.code == "invalidAddress", "房主地址不带端口（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "join", ["roomCode": "004200", "name": "Blue 1"])
    check(!reply.ok && reply.code == "hostNotFound", "既没给房主地址、也没有发现结果：hostNotFound（实际 \(reply.code ?? "nil")）")
    reply = roomCall(bridge, "join", ["roomCode": "004200", "name": ""])
    check(!reply.ok && reply.code == "invalidName", "空显示名入房：invalidName（实际 \(reply.code ?? "nil")）")

    // 没有房间时这些命令的状态码
    check(roomCall(bridge, "leave").ok, "不在房间里时离房是空操作")
    check(roomCall(bridge, "set_ready", ["ready": true]).code == "notInRoom", "未入房 Ready：notInRoom")
    check(roomCall(bridge, "set_ready", ["ready": false]).code == "notInRoom", "未入房取消 Ready：notInRoom")
    check(roomCall(bridge, "start_match").code == "notHosting", "未建房开赛：notHosting")
    check(roomCall(bridge, "close_room").code == "notHosting", "未建房关房：notHosting")
    check(roomCall(bridge, "assign_station", ["memberID": 2, "station": 3]).code == "notHosting", "未建房分站位：notHosting")
    check(roomCall(bridge, "set_duration", ["phase": 0, "seconds": 5]).code == "notInRoom", "未入房改时长：notInRoom")
    check(roomCall(bridge, "no_such_operation").code == "unknownOperation", "未知命令：unknownOperation")
    check(roomCall(bridge, "set_duration", ["phase": 3, "seconds": 5]).code == "invalidPhase", "阶段越界：invalidPhase")
    check(roomCall(bridge, "set_duration", ["phase": -1, "seconds": 5]).code == "invalidPhase", "阶段为负：invalidPhase")
    check(roomCall(bridge, "set_duration", ["phase": 0, "seconds": 0]).code == "invalidDuration", "时长 0：invalidDuration")
    check(roomCall(bridge, "set_duration", ["phase": 0, "seconds": 1000]).code == "invalidDuration", "时长 1000：invalidDuration")

    // 网卡清单：只有启用、非回环、非虚拟、带 IPv4 的物理网卡，与传输层挑广播目标的判定同源
    let listed = roomCall(bridge, "interfaces")
    check(listed.ok, "取网卡清单")
    let interfaces = listed.json["interfaces"] as? [[String: Any]] ?? []
    let virtualPrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "awdl", "llw", "nan", "tun", "tap", "bridge", "veth",
                           "docker", "virbr", "vboxnet", "vmnet", "lo"]
    for interface in interfaces {
        let name = interface["name"] as? String ?? ""
        let address = interface["address"] as? String ?? ""
        let broadcast = interface["broadcast"] as? String ?? ""
        check(!virtualPrefixes.contains { name.lowercased().hasPrefix($0) }, "网卡清单不含虚拟 / 回环网卡（\(name)）")
        check(SocketCompat.parseIPv4(address) != nil && address != "0.0.0.0" && SocketCompat.parseIPv4(broadcast) != nil,
              "网卡清单里每块网卡都有 IPv4 地址与定向广播地址（\(name)）")
        check((interface["index"] as? Int ?? 0) > 0, "网卡清单里每块网卡都有接口索引（\(name)）")
    }
    let expected = MatchRoomDiscoveryInterfaces.broadcastTargets(from: DirectInterface.ipv4Candidates()).map(\.interfaceName).sorted()
    check(interfaceNames(interfaces) == expected,
          "网卡清单与 MatchRoomDiscoveryInterfaces.broadcastTargets 同源（实际 \(interfaceNames(interfaces))，应为 \(expected)）")

    // 端口冲突：第二个房主绑同一个端口时明确失败，不悄悄换端口
    guard let first = makeRoomPair() else { return }
    defer { first.stopAll() }
    let second = makeRoomNode(seed: 0xC2)
    defer { second.bridge.stop() }
    reply = roomCall(second.bridge, "host_create", ["hostName": "Red 2", "port": first.port])
    check(!reply.ok && reply.code == "bindFailed", "端口被占：bindFailed（实际 \(reply.code ?? "nil")）")
    check(role(second.bridge) == "none", "绑定失败后不在任何房间里")
    // 已在房间里：不能重复建房 / 入房
    reply = roomCall(first.members[0].bridge, "host_create", ["hostName": "Red 3"])
    check(!reply.ok && reply.code == "alreadyInRoom", "已在房间里不能再建房：alreadyInRoom（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "host_create", ["hostName": "Red 3"])
    check(!reply.ok && reply.code == "alreadyHosting", "重复建房：alreadyHosting（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.members[0].bridge, "join", ["roomCode": first.code, "name": "Blue 1"])
    check(!reply.ok && reply.code == "alreadyInRoom", "已在房间里不能再入房：alreadyInRoom（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "join", ["roomCode": first.code, "name": "Blue 1"])
check(!reply.ok && reply.code == "alreadyHosting", "建房中不能再入房：alreadyHosting（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.members[0].bridge, "assign_station", ["memberID": 2, "station": 9])
    check(!reply.ok && reply.code == "notHosting", "成员不能分站位：notHosting（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "assign_station", ["memberID": 2, "station": 9])
    check(!reply.ok && reply.code == "invalidStation", "站位越界：invalidStation（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "assign_station", ["memberID": 0, "station": 3])
    check(!reply.ok && reply.code == "invalidMember", "成员号 0：invalidMember（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "assign_station", ["memberID": 99, "station": 3])
    check(!reply.ok && reply.code == "unknownMember", "不存在的成员：unknownMember（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.host.bridge, "assign_station", ["memberID": 1, "station": 5])
    check(reply.ok, "房主把自己分到空着的站位")
    reply = roomCall(first.host.bridge, "assign_station", ["memberID": 2, "station": 5])
    check(!reply.ok && reply.code == "stationOccupied", "站位被占：stationOccupied（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.members[0].bridge, "set_edit_grant", ["memberID": 2, "phase": 0, "allowed": true])
    check(!reply.ok && reply.code == "notHosting", "成员不能授权：notHosting（实际 \(reply.code ?? "nil")）")
    reply = roomCall(first.members[0].bridge, "set_duration", ["phase": 0, "seconds": 5])
    check(!reply.ok && reply.code == "notEditable", "没有授权的成员改时长：notEditable（实际 \(reply.code ?? "nil")）")
}

// MARK: ⑭ 端到端：真实回环两节点，Auto → Transition → Teleop → 自动失能

private func roomBridgeUptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

private struct RobotChange {
    var at: TimeInterval
    var enabled: Bool
    var mode: UInt8
    var alliance: UInt8
}

/// 回环上的可编程机器人应答器：记录控制流里每一次「使能 / 模式 / 站位」的变化，可由用例置「机器人侧急停」。
private final class RoomBridgeRobot: @unchecked Sendable {
    private let lock = NSLock()
    private let controlPort: UInt16
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    private var remoteEstopFlag = false
    private var enabledPacketCount = 0
    private var lastEnabledAt: TimeInterval = 0
    private var lastPacketAt: TimeInterval = 0
    private var log: [RobotChange] = []

    init(controlPort: UInt16) { self.controlPort = controlPort }

    var remoteEstop: Bool {
        get { lock.lock(); defer { lock.unlock() }; return remoteEstopFlag }
        set { lock.lock(); remoteEstopFlag = newValue; lock.unlock() }
    }
    var enabledPackets: Int { lock.lock(); defer { lock.unlock() }; return enabledPacketCount }
    var lastEnabledPacketAt: TimeInterval { lock.lock(); defer { lock.unlock() }; return lastEnabledAt }
    var lastPacketTime: TimeInterval { lock.lock(); defer { lock.unlock() }; return lastPacketAt }
    /// 控制流里每一次「使能 / 模式 / 站位」的变化，按时间顺序。
    var changes: [RobotChange] { lock.lock(); defer { lock.unlock() }; return log }

    @discardableResult
    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        guard rxSock >= 0 else { return false }
        _ = SocketCompat.setNonBlocking(rxSock)
        SocketCompat.setReuseAddress(rxSock)
        guard bindChecked(rxSock, port: controlPort, what: "联机桥接回环应答器 控制口") else { return false }
        txSock = SocketCompat.udpSocket()
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var seq: UInt16 = 0
        var previous: (enabled: Bool, mode: UInt8, alliance: UInt8)?
        while !stopFlag {
            var source = SocketCompat.emptyAddress()
            let count = SocketCompat.receiveFrom(rxSock, &buffer, buffer.count, &source)
            if count <= 0 { Thread.sleep(forTimeInterval: 0.005); continue }
            guard let packet = NICodec.decodeControl(Data(buffer[0..<count])) else { continue }
            let now = roomBridgeUptime()
            let state = (packet.control.enabled, packet.control.mode.rawValue, packet.alliance.rawValue)
            lock.lock()
            lastPacketAt = now
            if state.0 { enabledPacketCount += 1; lastEnabledAt = now }
            if previous.map({ $0 != state }) ?? true {
                log.append(RobotChange(at: now, enabled: state.0, mode: state.1, alliance: state.2))
                previous = state
            }
            let estop = remoteEstopFlag || packet.control.estop
            lock.unlock()
            seq &+= 1
            var writer = ByteWriter()
            writer.u16be(seq); writer.u8(NICodec.commVersion)
            var robot = RobotStatus()
            robot.estop = estop
            robot.enabled = packet.control.enabled && !estop
            robot.mode = packet.control.mode
            writer.u8(robot.raw)
            var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = !robot.enabled
            writer.u8(trace.raw)
            writer.u16be(0x0C40)
            writer.u8(0)
            _ = SocketCompat.sendDatagram(txSock, writer.data, &source)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

/// 代打前端 UI 线程心跳：端到端里由它替前端打点，它一停看门狗就会触发。
private final class RoomHeartbeatActor: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private let bridges: [CoreBridge]
    init(_ bridges: [CoreBridge]) { self.bridges = bridges }
    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    func start() { Thread.detachNewThread { [weak self] in self?.loop() } }
    private func loop() {
        while isRunning {
            for bridge in bridges { bridge.heartbeat() }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
    func stop() { lock.lock(); running = false; lock.unlock() }
}

/// 从机器人控制流的第 `mark` 次变化起，等第一次满足条件的变化，返回它；超时返回 nil。
private func robotChange(_ robot: RoomBridgeRobot, since mark: Int, timeout: TimeInterval,
                         where condition: (RobotChange) -> Bool) -> RobotChange? {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if let change = robot.changes.dropFirst(mark).first(where: condition) { return change }
        if Date() >= deadline { return nil }
        Thread.sleep(forTimeInterval: 0.01)
    }
}

private func roomBridgeEndToEndTests() {
    // 房主的随机源挑一个房间码带前导零的种子：前导零必须原样走完发现、入房与状态
    var seed: UInt64 = 1
    var leadingZero = false
    while seed < 20_000 {
        let preview = roomBridgeRandom(seed)
        _ = preview.roomID()
        if preview.roomCode().rawValue.hasPrefix("0") { leadingZero = true; break }
        seed += 1
    }
    check(leadingZero, "找到一个房间码带前导零的随机种子")
    let host = makeRoomNode(seed: seed, ports: roomBridgeHostPorts, now: CoreBridge.monotonicNow)
    let member = makeRoomNode(seed: 0xB0D2, ports: roomBridgeMemberPorts, now: CoreBridge.monotonicNow)
    let hostRobot = RoomBridgeRobot(controlPort: roomBridgeHostPorts.control)
    let memberRobot = RoomBridgeRobot(controlPort: roomBridgeMemberPorts.control)
    guard hostRobot.start(), memberRobot.start() else {
        check(false, "回环应答器启动失败（隔离端口 12810 / 12820 被占用？）——不得静默跳过")
        host.bridge.stop(); member.bridge.stop()
        return
    }
    for node in [host, member] {
        node.bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
        node.bridge.setProbeSession(true)
        node.bridge.start()
    }
    let actor = RoomHeartbeatActor([host.bridge, member.bridge])
    actor.start()
    defer {
        actor.stop()
        host.bridge.stop(); member.bridge.stop()
        hostRobot.stop(); memberRobot.stop()
    }
    let hostBridge = host.bridge
    let memberBridge = member.bridge
    check(roomBridgeWait(5) { bridgeStatus(hostBridge).commState == "connected" && bridgeStatus(memberBridge).commState == "connected" },
          "两座桥各自连上自己的机器人")
    check(roomBridgeWait(3) { bridgeStatus(hostBridge).canEnable && bridgeStatus(memberBridge).canEnable },
          "心跳健康、回环探针豁免生效：两座桥此刻都可使能")

    guard let pair = makeRoomPair(host: host, member: { _ in member }) else { return }
    check(pair.code.hasPrefix("0"), "房间码保留前导零：\(pair.code)")
    check(text(roomView(memberBridge), "roomCode") == pair.code && (polledRoom(memberBridge)?["roomCode"] as? String) == pair.code,
          "成员的状态里房间码原样带着前导零")
    check((polledRoom(hostBridge)?["roomCode"] as? String) == pair.code, "房主的 50 Hz 状态里带着房间码")

    // 站位、授权、时长：获授权的成员改 Auto，房主改另外两段
    check(roomCall(hostBridge, "assign_station", ["memberID": 2, "station": 4]).ok, "房主把成员分到 blue2")
    check(roomCall(hostBridge, "set_edit_grant", ["memberID": 2, "phase": 0, "allowed": true]).ok, "房主把 Auto 时长授权给成员")
    check(roomBridgeWait(3) { flag(roomView(memberBridge), "edit.auto") && number(roomView(memberBridge), "local.station") == 4 },
          "成员看到自己的授权与站位")
    check(roomCall(memberBridge, "set_duration", ["phase": 0, "seconds": 2]).ok, "获授权的成员把 Auto 改成 2 秒")
    check(roomCall(memberBridge, "set_duration", ["phase": 1, "seconds": 2]).code == "notEditable", "没授权的阶段成员改不了")
    check(roomCall(hostBridge, "set_duration", ["phase": 1, "seconds": 1]).ok && roomCall(hostBridge, "set_duration", ["phase": 2, "seconds": 3]).ok,
          "房主把 Transition 改成 1 秒、Teleop 改成 3 秒")
    check(roomBridgeWait(3) {
        number(roomView(memberBridge), "snapshot.schedule.autoSeconds") == 2 && number(roomView(memberBridge), "snapshot.schedule.teleopSeconds") == 3
    }, "成员拿到协商后的时间表")

    /// 两台都 Ready、房主开赛，返回两台机器人在统一时刻起跑的变化记录。
    func startMatch(label: String) -> (host: RobotChange, member: RobotChange)? {
        for bridge in [hostBridge, memberBridge] {
            let ready = roomCall(bridge, "set_ready", ["ready": true])
            check(ready.ok, "\(label)：Ready（\(ready.code ?? "ok")；stage=\(stage(bridge))；state=\(text(roomView(bridge), "snapshot.state.kind") ?? "nil")）")
            guard ready.ok else { return nil }
        }
        let readyPair = roomBridgeWait(3) {
            [1, 2].allSatisfy { id in
                memberRecord(hostBridge, id)?["isReady"] as? Bool == true &&
                memberRecord(hostBridge, id)?["isConnected"] as? Bool == true
            }
        }
        check(readyPair, "\(label)：房主快照确认两台均 Ready 且已连接（\(memberRecord(hostBridge, 1) ?? [:])；\(memberRecord(hostBridge, 2) ?? [:])）")
        guard readyPair else { return nil }
        check(flag(roomView(hostBridge), "start.canStart"), "\(label)：房主可以开赛")
        guard flag(roomView(hostBridge), "start.canStart") else { return nil }
        let hostMark = hostRobot.changes.count
        let memberMark = memberRobot.changes.count
        let sent = roomCall(hostBridge, "start_match")
        check(sent.ok, "\(label)：房主发起同步开赛（\(sent.code ?? "ok")）")
        guard sent.ok else { return nil }
        let armed = roomBridgeWait(2) { runState(hostBridge) == "armed" && runState(memberBridge) == "armed" }
        check(armed, "\(label)：两台都武装（host=\(runState(hostBridge))；member=\(runState(memberBridge))）")
        guard armed else { return nil }
        check(!control(hostBridge).enabled && !control(memberBridge).enabled, "\(label)：武装期间不使能")
        guard let hostStart = robotChange(hostRobot, since: hostMark, timeout: 3, where: { $0.enabled && $0.mode == 2 }),
              let memberStart = robotChange(memberRobot, since: memberMark, timeout: 3, where: { $0.enabled && $0.mode == 2 }) else {
            check(false, "\(label)：两台没有都在统一时刻以 Autonomous 起跑")
            return nil
        }
        return (hostStart, memberStart)
    }
    func backToLobby(label: String) -> Bool {
        let returned = roomCall(hostBridge, "return_to_lobby")
        check(returned.ok, "\(label)：回大厅（\(returned.code ?? "ok")）")
        guard returned.ok else { return false }
        let synchronized = roomBridgeWait(3) {
            stage(hostBridge) == "hosting" && stage(memberBridge) == "inRoom" &&
            [hostBridge, memberBridge].allSatisfy { bridge in
                text(roomView(bridge), "snapshot.state.kind") == "lobby" &&
                ["finished", "aborted"].contains(runState(bridge))
            } && [1, 2].allSatisfy { memberRecord(hostBridge, $0)?["isConnected"] as? Bool == true }
        }
        let actual = [hostBridge, memberBridge].map {
            "stage=\(stage($0))，state=\(text(roomView($0), "snapshot.state.kind") ?? "nil")，run=\(runState($0))"
        }.joined(separator: "；")
        check(synchronized, "\(label)：两端均已回到大厅、上一局已结束且仍连接（\(actual)；房主成员=\(memberRecord(hostBridge, 1) ?? [:]) / \(memberRecord(hostBridge, 2) ?? [:])）")
        return synchronized
    }

    // 第一局：整局走完；成员在 Auto 中途按 Return
    guard let first = startMatch(label: "第一局") else { return }
    check(abs(first.member.at - first.host.at) < 0.35, "两台在同一时刻起跑，彼此相差不到 0.35 秒（实际 \(String(format: "%.3f", abs(first.member.at - first.host.at))) 秒）")
    check(first.host.alliance == 0 && first.member.alliance == 4, "起跑时站位同步：房主 red1、成员 blue2（实际 \(first.host.alliance) / \(first.member.alliance)）")
    check(control(memberBridge).enabled && control(memberBridge).alliance == 4 && control(memberBridge).mode == 2, "成员：起跑后 Autonomous 使能、站位 blue2")
    check(bridgeStatus(memberBridge).configLocked && !bridgeStatus(memberBridge).canStartPractice, "成员：运行态配置锁生效")
    Thread.sleep(forTimeInterval: 0.4)
    check(control(memberBridge).enabled && control(hostBridge).enabled, "Auto 进行中两台都使能")
    let hostMark = hostRobot.changes.count
    let memberMark = memberRobot.changes.count
    let returnAt = roomBridgeUptime()
    memberBridge.triggerDisable()
    check(!control(memberBridge).enabled && runState(memberBridge) == "aborted" && runReason(memberBridge) == "localDisable",
          "成员按 Return：本车当刻失能、本局中止（实际 \(runReason(memberBridge) ?? "nil")）")
    Thread.sleep(forTimeInterval: 0.2)
    check(memberRobot.lastEnabledPacketAt - returnAt < 0.12, "成员的机器人在 0.12 秒内不再收到使能包（实际 \(String(format: "%.3f", memberRobot.lastEnabledPacketAt - returnAt)) 秒）")
    check(hostRobot.lastEnabledPacketAt > returnAt + 0.15, "房主的机器人不受影响，仍在使能")
    // 房主走完 Auto（2 秒）→ Transition（1 秒，失能）→ Teleop（3 秒）→ 自动失能
    let autoEnd = first.host.at + 2
    guard let transition = robotChange(hostRobot, since: hostMark, timeout: 4, where: { !$0.enabled }),
          let teleop = robotChange(hostRobot, since: hostMark, timeout: 4, where: { $0.enabled && $0.mode == 0 }),
          let ended = robotChange(hostRobot, since: hostMark, timeout: 5, where: { change in !change.enabled && change.at > teleop.at }) else {
        check(false, "房主没有按时间表走完 Transition → Teleop → 结束")
        return
    }
    check(abs(transition.at - autoEnd) < 0.35, "房主：Auto 结束即失能（偏差 \(String(format: "%.3f", transition.at - autoEnd)) 秒）")
    check(abs(teleop.at - (autoEnd + 1)) < 0.35, "房主：Transition 结束以 Teleoperated 再使能（偏差 \(String(format: "%.3f", teleop.at - autoEnd - 1)) 秒）")
    check(abs(ended.at - (autoEnd + 4)) < 0.35, "房主：Teleop 结束自动失能（偏差 \(String(format: "%.3f", ended.at - autoEnd - 4)) 秒）")
    check(roomBridgeWait(2) { runState(hostBridge) == "finished" && !control(hostBridge).enabled }, "房主：本局结束")
    let memberEnabled = memberRobot.changes.dropFirst(memberMark).filter(\.enabled)
    check(memberEnabled.isEmpty, "成员：Return 之后整局再没有使能过（\(memberEnabled.count) 次）")
    check(runState(memberBridge) == "aborted", "成员：本局仍是「已中止」")
    guard backToLobby(label: "第一局") else { return }

    // 第二局：成员的机器人回传远端急停 → 立即同步失能并中止；房主中止本局 → 房主本车立即失能
    memberRobot.remoteEstop = false
    guard let second = startMatch(label: "第二局") else { return }
    _ = second
    Thread.sleep(forTimeInterval: 0.3)
    let hostMark2 = hostRobot.changes.count
    let estopAt = roomBridgeUptime()
    memberRobot.remoteEstop = true
    check(roomBridgeWait(1.5) { !control(memberBridge).enabled && runState(memberBridge) == "aborted" && runReason(memberBridge) == "remoteEstop" },
          "成员的机器人回传远端急停：同步失能并中止（实际 \(runReason(memberBridge) ?? "nil")）")
    check(roomBridgeWait(1) { memberRobot.lastEnabledPacketAt - estopAt < 0.12 }, "成员的机器人在 0.12 秒内不再收到使能包")
    check(control(hostBridge).enabled, "房主不受影响")
    let abortAt = roomBridgeUptime()
    check(roomCall(hostBridge, "abort_match").ok, "房主中止本局")
    check(!control(hostBridge).enabled, "房主中止：本车当刻失能")
    let hostDisabled = robotChange(hostRobot, since: hostMark2, timeout: 1, where: { !$0.enabled })
    check(hostDisabled.map { $0.at - abortAt < 0.12 } ?? false, "房主的机器人在 0.12 秒内不再收到使能包")
    check(roomBridgeWait(2) { runState(hostBridge) == "finished" }, "房主：本局结束")
    check(roomBridgeWait(2) { text(roomView(memberBridge), "snapshot.state.kind") == "finished" }, "成员：看到房间那一局已结束")
    memberRobot.remoteEstop = false
    guard backToLobby(label: "第二局") else { return }

    // 第三局：两台都完整走完 Auto（2 秒）→ Transition（1 秒）→ Teleop（3 秒）→ 自动失能
    memberRobot.remoteEstop = false
    check(roomBridgeWait(3) { !bridgeStatus(memberBridge).remoteEstopReported && bridgeStatus(memberBridge).canEnable },
          "成员：机器人清除急停后回传，手动使能重新可用")
    guard let third = startMatch(label: "第三局") else { return }
    let memberMark3 = memberRobot.changes.count
    let hostMark3 = hostRobot.changes.count
    let thirdAutoEnd = third.member.at + 2
    guard let memberTransition = robotChange(memberRobot, since: memberMark3, timeout: 4, where: { !$0.enabled }),
          let memberTeleop = robotChange(memberRobot, since: memberMark3, timeout: 4, where: { $0.enabled && $0.mode == 0 }),
          let memberEnd = robotChange(memberRobot, since: memberMark3, timeout: 5, where: { $0.at > memberTeleop.at && !$0.enabled }),
          let hostEnd = robotChange(hostRobot, since: hostMark3, timeout: 6, where: { !$0.enabled && $0.mode == 0 }) else {
        check(false, "第三局：两台没有都按时间表走完 Transition → Teleop → 结束")
        return
    }
    check(abs(memberTransition.at - thirdAutoEnd) < 0.35, "成员：Auto 结束即失能（偏差 \(String(format: "%.3f", memberTransition.at - thirdAutoEnd)) 秒）")
    check(abs(memberTeleop.at - (thirdAutoEnd + 1)) < 0.35, "成员：Transition 结束以 Teleoperated 再使能（偏差 \(String(format: "%.3f", memberTeleop.at - thirdAutoEnd - 1)) 秒）")
    check(abs(memberEnd.at - (thirdAutoEnd + 4)) < 0.35, "成员：Teleop 结束自动失能（偏差 \(String(format: "%.3f", memberEnd.at - thirdAutoEnd - 4)) 秒）")
    check(abs(hostEnd.at - memberEnd.at) < 0.35, "两台在同一时刻结束（相差 \(String(format: "%.3f", abs(hostEnd.at - memberEnd.at))) 秒）")
    check(roomBridgeWait(2) { runState(memberBridge) == "finished" && runState(hostBridge) == "finished" }, "第三局：两台都走完")
    check(!control(memberBridge).enabled && !control(hostBridge).enabled, "第三局结束：两台都自动失能")
    check(memberRobot.changes.last?.enabled == false && hostRobot.changes.last?.enabled == false, "两台机器人最后收到的都是失能")
    check(bridgeStatus(memberBridge).canEnable && bridgeStatus(hostBridge).canStartPractice, "第三局结束：两台的手动使能与单机 Practice 重新可用")
    guard backToLobby(label: "第三局") else { return }

    // 关房：成员当刻失能并不再留在房间里
    check(roomCall(hostBridge, "close_room").ok, "关房")
    check(roomBridgeWait(3) { role(memberBridge) == "none" && role(hostBridge) == "none" }, "关房后两台都不在房间里")
}

// MARK: ⑯ 晚到的 Ready：房主没接受时同意自己收回

/// 开赛之后才到房主的那条 Ready：本机对照着还是大厅的快照把它发了出去（本地检查通过、同意成立），房主回的是拒绝。
/// 同意必须自己收回——否则回到大厅后本机一直以为控制权交出去了（手动使能、单机 Practice 都被拒 roomReady），
/// 而房主并不把本机算作 Ready。零使能本来就有保证（没被列进参赛名单就不会武装），这里验的是状态不自相矛盾。
/// 同意立起来那一步用测试钩子模拟：真实传输层一入房就跟着房主的快照走，复现不了「本机还看着大厅、房主已开赛」的那几十毫秒。
private func roomBridgeLateReadyTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let member = pair.members[0]
    let hostBridge = pair.host.bridge
    makeRobotReady(member.bridge)
    member.probe.reset()

    // A. 房主拒绝（房间已不在大厅）：同意当场收回，手动使能与单机 Practice 重新可用
    member.bridge.raiseRoomConsentForTest()
    check(roomConsent(member.bridge), "晚到的 Ready：同意成立（房主还没确认）")
    check(memberRecord(hostBridge, 2)?["isReady"] as? Bool == false, "前置：房主并没有把本机算作 Ready")
    let held = bridgeStatus(member.bridge)
    check(!held.canEnable && held.enableRefusal == "roomReady" && !held.canStartPractice,
          "同意成立期间控制权交给联机时间表（实际 \(held.enableRefusal ?? "nil")）")
    feed(member.bridge, [.local(.rejected(.notInLobby))])
    check(!roomConsent(member.bridge), "房主拒绝：同意收回")
    check(roomEventValues(member.bridge, "readyWithdrawn") == ["rejected"], "事件 readyWithdrawn / rejected")
    let released = bridgeStatus(member.bridge)
    check(released.canEnable && released.canStartPractice,
          "收回之后手动使能与单机 Practice 重新可用（实际 \(released.enableRefusal ?? "nil") / \(released.practiceRefusal ?? "nil")）")
    check(!control(member.bridge).enabled && member.probe.count == 0, "整个过程零使能")

    // B. 与 Ready 无关的拒绝（改时长没有编辑权）不动尚未确认的同意
    member.bridge.raiseRoomConsentForTest()
    feed(member.bridge, [.local(.rejected(.notEditable))])
    check(roomConsent(member.bridge), "别的请求被拒：同意不受影响")
    check(roomEventValues(member.bridge, "readyWithdrawn") == ["rejected"], "没有多出 readyWithdrawn 事件")
    let hostSawCancelReady = RoomDisableProbe()
    hostBridge.setRoomCommandObserverForTest { command, sender in
        if case .member(_) = sender, case .setReady(_, _, _, false) = command { hostSawCancelReady.record("cancelReady") }
    }
    check(roomCall(member.bridge, "set_ready", ["ready": false]).ok && !roomConsent(member.bridge), "取消 Ready：同意收回")
    // 同步屏障（#487）：成员取消 Ready 经真实 TCP 发出，房主在已 isReady=false 时不回帧；须等房主网络读线程
    // 实际裁决完这条命令再进 C 段开赛。传输层 onCommand 在 room.receive 与 deliver 之后调用，此刻房主仍在大厅、
    // 该命令已裁定且不产生迟到拒绝，C 段的同意收回只可能来自本段开赛对账的 notListed。
    let hostProcessedCancel = roomBridgeWait(2) { hostSawCancelReady.count == 1 }
    hostBridge.setRoomCommandObserverForTest(nil)
    check(hostProcessedCancel, "房主已收到并裁决完 B 段取消 Ready（同步屏障）")

    // C. 房间开赛而本机不在参赛名单里：晚到的那条 Ready 房主不会接受，同意作废，整局零使能
    member.bridge.raiseRoomConsentForTest()
    makeRobotReady(hostBridge)
    check(roomCall(hostBridge, "set_duration", ["phase": 0, "seconds": 1]).ok, "Auto 1 秒")
    check(roomCall(hostBridge, "set_duration", ["phase": 1, "seconds": 1]).ok, "Transition 1 秒")
    check(roomCall(hostBridge, "set_duration", ["phase": 2, "seconds": 1]).ok, "Teleop 1 秒")
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    let started = roomCall(hostBridge, "start_match")
    check(started.ok, "房主独自开赛（\(started.code ?? "ok")）")
    check(roomBridgeWait(2) { text(roomView(member.bridge), "snapshot.state.kind") == "armed" }, "成员收到房间的武装状态")
    check(!roomConsent(member.bridge), "房间已开赛、本机不在参赛名单里：同意作废")
    let withdrawnReasons = roomEventValues(member.bridge, "readyWithdrawn")
    check(withdrawnReasons.last == "notListed", "事件 readyWithdrawn / notListed（实际序列 \(withdrawnReasons)）")
    check(roomBridgeWait(8) { runState(hostBridge) == "finished" && !control(hostBridge).enabled }, "房主走完整局")
    check(!control(member.bridge).enabled && runState(member.bridge) == "idle" && member.probe.count == 0,
          "成员整局零使能、本机局次仍是 idle")
    check(roomCall(hostBridge, "return_to_lobby").ok, "房主回大厅")
    check(roomBridgeWait(2) { text(roomView(member.bridge), "snapshot.state.kind") == "lobby" }, "成员看到房间回到大厅")
    check(!roomConsent(member.bridge), "回到大厅后没有残留的同意")
    let after = bridgeStatus(member.bridge)
    check(after.canEnable && after.canStartPractice,
          "回大厅后手动使能与单机 Practice 可用（实际 \(after.enableRefusal ?? "nil") / \(after.practiceRefusal ?? "nil")）")

    // D. 已经被房主确认过的 Ready 不因别的请求被拒而收回（例如紧挨着开赛发出的改时长被拒 notInLobby）
    check(roomCall(member.bridge, "set_ready", ["ready": true]).ok, "成员 Ready")
    check(roomBridgeWait(3) { memberRecord(member.bridge, 2)?["isReady"] as? Bool == true }, "本机采纳的快照里自己已是 Ready")
    check(roomConsent(member.bridge), "确认过的同意成立")
    feed(member.bridge, [.local(.rejected(.notInLobby))])
    check(roomConsent(member.bridge), "已确认的 Ready 不因别的请求被拒而收回")
    check(roomCall(member.bridge, "set_ready", ["ready": false]).ok, "取消 Ready")
}

// MARK: ⑮ C ABI 与源码守卫

private func roomBridgeCABITests() {
    check(ds_core_room_call(nil, operation: "status", argumentsJSON: "{}") == nil, "core 为空：返回 NULL")
    guard let core = ds_core_new() else { check(false, "ds_core_new 返回空指针"); return }
    defer { ds_core_free(core) }
    func call(_ operation: String?, _ arguments: String?) -> String {
        guard let pointer = ds_core_room_call(core, operation: operation, argumentsJSON: arguments) else { return "" }
        defer { ds_core_free_string(pointer) }
        return String(cString: pointer)
    }
    // 只看回复顶层的 ok / code。room 里带着 lastError 与事件环，上一次被拒的原因码会留在里面，
    // 拿整份回复做子串匹配会被它糊弄过去。
    func reply(_ operation: String?, _ arguments: String?) -> (ok: Bool, code: String?) {
        guard let data = call(operation, arguments).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (false, "<不是 JSON 对象>") }
        return (object["ok"] as? Bool ?? false, object["code"] as? String)
    }
    check(reply(nil, nil).code == "unknownOperation", "operation 为空：unknownOperation")
    check(reply("", "{}").code == "unknownOperation", "未知命令：unknownOperation")
    check(reply("status", nil).code == "invalidArgument", "arguments 为空：invalidArgument")
    check(reply("status", "{bad").code == "invalidArgument", "arguments 不是 JSON：invalidArgument")
    // 参数体不是 JSON 对象：无参命令也不许收下（空结构体解任何值都不报错，必须挡在解码之前）
    for bad in ["[]", "null", "123", "\"x\"", "true"] {
        let result = reply("status", bad)
        check(!result.ok && result.code == "invalidArgument",
              "参数不是 JSON 对象（\(bad)）：invalidArgument（实际 ok=\(result.ok) code=\(result.code ?? "nil")）")
    }
    let result = reply("status", "{}")
    check(result.ok && result.code == nil, "status 成功：ok 且没有 code（实际 ok=\(result.ok) code=\(result.code ?? "nil")）")
    let status = call("status", "{}")
    check(status.contains("\"role\":\"none\"") && status.contains("\"room\":"), "status 返回完整房间状态（\(status.prefix(120))）")
    check(reply("nope", "{}").code == "unknownOperation", "不存在的命令：unknownOperation")
    check(String(cString: ds_core_version()) == "0.2.0-ffi.0", "版本串不变：新增入口是追加，不是 ABI 的破坏性变更")
}

/// 从 `signature` 起截出函数体（第一个左花括号到与之配对的右花括号）。
private func roomBridgeFunctionBody(_ source: String, _ signature: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
    guard let start = source.range(of: signature) else {
        check(false, "源码里找不到 `\(signature)`", file: file, line: line)
        return nil
    }
    guard let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
    var depth = 0
    var index = open
    while index < source.endIndex {
        let character = source[index]
        if character == "{" { depth += 1 }
        if character == "}" {
            depth -= 1
            if depth == 0 { return String(source[open...index]) }
        }
        index = source.index(after: index)
    }
    return nil
}

/// 只留代码，去掉 `//` 之后的注释。
private func roomBridgeCodeLines(_ text: String) -> String {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
        guard let marker = line.range(of: "//") else { return String(line) }
        return String(line[..<marker.lowerBound])
    }.joined(separator: "\n")
}

/// 源码静态守卫（#201）：`needle` 的每次出现都必须位于某个 `markers` 之一的闭包内，或位于白名单函数体内
/// （白名单只放「调用栈由持锁入口进入」的函数，例如 consume 由 handle 的 core.withRoomControl 持锁调用）。
/// 全文件扫花括号并给每个 marker 的 `{` 找配对的 `}`（栈），调用点必须落在某个 [开, 闭) 区间里。
/// 返回违规的调用点偏移（空 = 全部合规）。本文件字符串字面量里的花括号成对出现，不破坏配平。
private func roomBridgeCallsOutsideLock(_ source: String, _ needle: String, markers: [String],
                                        exemptSignatures: [String] = []) -> [Int] {
    let characters = Array(source)
    var stack: [Int] = []
    var pairs: [Int: Int] = [:]
    for (index, character) in characters.enumerated() {
        if character == "{" { stack.append(index) }
        if character == "}", let open = stack.popLast() { pairs[open] = index }
    }
    var closureRanges: [Range<Int>] = []
    for marker in markers {
        var markerStart = source.startIndex
        while let range = source[markerStart...].range(of: marker) {
            let open = source.distance(from: source.startIndex, to: range.upperBound) - 1
            if let close = pairs[open] { closureRanges.append(open..<close) }
            markerStart = source.index(after: range.lowerBound)
        }
    }
    var exemptRanges: [Range<Int>] = []
    for signature in exemptSignatures {
        guard let signatureRange = source.range(of: signature),
              let open = source[signatureRange.upperBound...].firstIndex(of: "{") else { continue }
        let openOffset = source.distance(from: source.startIndex, to: open)
        if let close = pairs[openOffset] { exemptRanges.append(openOffset..<close) }
    }
    var violations: [Int] = []
    var searchStart = source.startIndex
    while let range = source[searchStart...].range(of: needle) {
        let offset = source.distance(from: source.startIndex, to: range.lowerBound)
        let inside = closureRanges.contains { $0.contains(offset) } || exemptRanges.contains { $0.contains(offset) }
        if !inside { violations.append(offset) }
        searchStart = source.index(after: range.upperBound)
    }
    return violations
}

private func roomBridgeGuardTests() {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func read(_ name: String) -> String {
        guard let text = try? String(contentsOf: root.appendingPathComponent("Sources/DSCoreFFI").appendingPathComponent(name), encoding: .utf8) else {
            preconditionFailure("读不到 Sources/DSCoreFFI/\(name)")
        }
        return text
    }
    // 房间模块会阻塞的调用：往房主连接上写、开关监听、等后台线程。它们只能出现在不持桥接锁的地方。
    let blocking = [".setReady(", ".join(", ".leave(", ".createRoom(", ".startMatch(", ".abortMatch(", ".returnToLobby(",
                    ".closeRoom(", ".setDuration(", ".assign(", ".setEditGrant(", ".removeMember(", ".stop(", ".start()", "opLock.lock"]

    // ① CoreBridge 的停机入口与锁内的安全停机函数：不碰房间传输，不同步做任何房间网络操作
    let core = read("CoreBridge.swift")
    for signature in ["func triggerEstop()", "func triggerDisable()", "func triggerAutonomousStop()", "func lifecycleDisable(reason:",
                      "func stop()", "func setGlobalStopState(", "func setProbeSession(", "func handleClientEvent(",
                      "func stopForSafetyLocked(reason:", "func requestOperatorDisableLocked()", "func practiceStop()"] {
        guard let body = roomBridgeFunctionBody(core, signature) else { continue }
        let code = roomBridgeCodeLines(body)
        for needle in blocking {
            // stop() 里那一处是停控制环（client.stop），不是房间网络
            if needle == ".stop(", signature == "func stop()" { continue }
            check(!code.contains(needle), "CoreBridge.swift 的 `\(signature)` 里不得出现 `\(needle)`：本机停机不同步做房间网络操作")
        }
        check(!code.contains("Transport"), "`\(signature)` 不得直接碰房间传输对象")
    }
    // stop() 停的是控制环，不是房间：房间收尾只登记，排到后台
    if let body = roomBridgeFunctionBody(core, "func stop()") {
        let code = roomBridgeCodeLines(body)
        check(code.components(separatedBy: ".stop(").count - 1 == 1 && code.contains("client.stop()"),
              "CoreBridge.swift 的 `func stop()` 里唯一的 .stop( 是 client.stop()（停控制环）")
        check(code.contains("room.noteCloseLocked()") || code.contains("lifecycleDisable(reason: .appQuit)"),
              "CoreBridge.swift 的 `func stop()` 经生命周期边界登记房间收尾")
    }
    // 带桥接锁执行的房间函数：同样不碰上面的调用
    let bridge = read("MatchRoomBridge.swift")
    var lockedBodies = 0
    for signature in ["func noteStopLocked(", "func clearConsentLocked(", "func renderLocked("] {
        guard let body = roomBridgeFunctionBody(bridge, signature) else { continue }
        lockedBodies += 1
        let code = roomBridgeCodeLines(body)
        for needle in blocking {
            check(!code.contains(needle), "MatchRoomBridge.swift 的 `\(signature)` 在桥接锁内执行，不得出现 `\(needle)`")
        }
    }
    check(lockedBodies == 3, "三段在桥接锁内执行的房间代码都查到（实际 \(lockedBodies)）")

    // ② 房间模块不写控制快照、不碰机器人配置、不依赖界面框架
    let roomCode = roomBridgeCodeLines(bridge)
    for needle in ["control.enabled", "control.estop", "control.mode", "snapshot.alliance", "RadioProbe", "teamNumber", "manualIP",
                   "controlPort", "responsePort", "updateConfig", "setControl(", "triggerEstop", "triggerDisable", "practiceStart",
                   "import AppKit", "import Network", "DispatchQueue.main"] {
        check(!roomCode.contains(needle), "MatchRoomBridge.swift 不得出现 `\(needle)`：房间模块只做网络与会话，不碰控制、机器人配置与界面")
    }
    check(bridge.contains("import Foundation") && bridge.contains("import DSCore"), "房间模块只依赖 Foundation 与 DSCore")
    for line in bridge.split(whereSeparator: \.isNewline) where line.hasPrefix("import ") {
        check(["import Foundation", "import DSCore"].contains(String(line)), "房间模块的 import 只许 Foundation 与 DSCore（\(line)）")
    }

    // ③ 控制快照里「使能」只在这几处被置真：手动使能、单机 Practice、联机起跑、联机 Teleop。后两处前面必须紧挨着门禁。
    let enables = core.components(separatedBy: "snapshot.control.enabled = true").count - 1
    check(enables == 4, "CoreBridge.swift 里置使能的位置恰好 4 处（实际 \(enables)）")
    for signature in ["func roomStartLocked(", "func roomEnterTeleopLocked("] {
        guard let body = roomBridgeFunctionBody(core, signature) else { continue }
        let gate = body.range(of: "roomGateLocked()")
        let enable = body.range(of: "snapshot.control.enabled = true")
        check(gate != nil && enable != nil && gate!.lowerBound < enable!.lowerBound,
              "`\(signature)`：置使能之前必须先过 roomGateLocked()")
    }

    // ④ #201：MatchRoomBridge 对 core.*Locked( 的调用必须位于 core.withRoomLock { ... } 内（持锁调用）。
    // 桥接层在锁外只许读传输视图与发出传输调用；锁内才许碰 CoreBridge 的共享状态（logRing / roomRun / roomLastMatchID）。
    // 唯一白名单：consume(_ event: 由 handle 的 core.withRoomControl 持 core.lock 调用，锁在调用栈上。
    // 先自检静态守卫本身：闭包外的调用报违规、闭包内的不报、嵌套闭包也算在内。
    let inside = "let a = 1\ncore.withRoomLock {\n    if ok { core.roomNoteMatchArmedLocked(id: id) }\n}\n"
    check(roomBridgeCallsOutsideLock(inside, "core.roomNoteMatchArmedLocked(", markers: ["core.withRoomLock {"]).isEmpty,
          "静态守卫自检：闭包内的调用不报违规")
    let outside = "core.roomNoteMatchArmedLocked(id: id)\ncore.withRoomLock { let b = 2 }\ncore.roomNoteMatchArmedLocked(id: id)\n"
    check(roomBridgeCallsOutsideLock(outside, "core.roomNoteMatchArmedLocked(", markers: ["core.withRoomLock {"]).count == 2,
          "静态守卫自检：闭包外的调用各报一次违规")
    let exempted = "func consume(_ event: MatchRoomLocalEvent, core: CoreBridge) {\ncore.roomNoteMatchArmedLocked(id: id)\n}\n"
    check(roomBridgeCallsOutsideLock(exempted, "core.roomNoteMatchArmedLocked(", markers: ["core.withRoomLock {"],
                                     exemptSignatures: ["func consume(_ event: MatchRoomLocalEvent, core: CoreBridge)"]).isEmpty,
          "静态守卫自检：白名单函数体内的调用不报违规")
    for needle in ["core.roomNoteMatchArmedLocked("] {
        let violations = roomBridgeCallsOutsideLock(bridge, needle, markers: ["core.withRoomLock {"],
                                                    exemptSignatures: ["func consume(_ event: MatchRoomLocalEvent, core: CoreBridge)"])
        check(violations.isEmpty, "\(needle) 不得在 core.withRoomLock 之外调用（#201 锁纪律，违规偏移 \(violations)）")
    }

    // ⑤ #212：consume(_ event:) 内对 stateLock 管辖字段（readyAcknowledged / lastError / retirePending）的
    // 每次读写都必须位于 withStateLock { ... } 内（锁序 core.lock → stateLock）。先自检，再查真实源码。
    let consumeBody = roomBridgeFunctionBody(bridge, "func consume(_ event: MatchRoomLocalEvent, core: CoreBridge)") ?? ""
    check(consumeBody.contains("readyAcknowledged") && consumeBody.contains("lastError") && consumeBody.contains("retirePending"),
          "consume(_ event:) 函数体查到（含三个 stateLock 字段）")
    let consumeCode = roomBridgeCodeLines(consumeBody)  // 注释里的字段名不算访问
    // 自检：剥注释后，withStateLock 内的字段不报违规、闭包外的裸访问报违规、注释里的同名文本不算
    let selfCheck = """
    let a = 1
    withStateLock {
        lastError = RoomStatus.Failure(operation: "x", code: "y", detail: nil)
    }
    readyAcknowledged = true
    // retirePending 出现在注释里不算访问
    """
    check(roomBridgeCallsOutsideLock(roomBridgeCodeLines(selfCheck), "lastError", markers: ["withStateLock {"]).isEmpty,
          "守卫自检：withStateLock 内的 lastError 不报违规")
    check(roomBridgeCallsOutsideLock(roomBridgeCodeLines(selfCheck), "readyAcknowledged", markers: ["withStateLock {"]).count == 1,
          "守卫自检：withStateLock 外的 readyAcknowledged 报一次违规")
    check(roomBridgeCallsOutsideLock(roomBridgeCodeLines(selfCheck), "retirePending", markers: ["withStateLock {"]).isEmpty,
          "守卫自检：注释里的 retirePending 不算访问")
    for needle in ["readyAcknowledged", "lastError", "retirePending"] {
        let violations = roomBridgeCallsOutsideLock(consumeCode, needle, markers: ["withStateLock {"])
        check(violations.isEmpty, "consume(_ event:) 内 `\(needle)` 必须位于 withStateLock { ... } 内（#212 锁纪律，违规偏移 \(violations)）")
    }
}

// MARK: ⑰ 房主踢人：大厅与运行中即时失能、凭证作废、站位释放与越权拒绝（Issue #197）

private func roomBridgeKickMemberTests() {
    // A. 未建房与越权 / 参数校验
    let lone = makeRoomNode(seed: 0xF101)
    check(roomCall(lone.bridge, "kick_member", ["memberID": 2]).code == "notHosting", "未建房踢人：notHosting")
    lone.bridge.stop()

    guard let pair = makeRoomPair(memberCount: 2) else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    let kicked = pair.members[0]
    let bystander = pair.members[1]
    makeRobotReady(hostBridge)
    makeRobotReady(kicked.bridge)
    makeRobotReady(bystander.bridge)

    check(roomCall(kicked.bridge, "kick_member", ["memberID": 3]).code == "notHosting", "成员不能踢人：notHosting")
    check(roomCall(hostBridge, "kick_member", ["memberID": 0]).code == "invalidMember", "成员号 0：invalidMember")
    check(roomCall(hostBridge, "kick_member", ["memberID": -1]).code == "invalidMember", "负成员号：invalidMember")
    check(roomCall(hostBridge, "kick_member", ["memberID": "2"]).code == "invalidMember", "成员号不是整数：invalidMember")
    check(roomCall(hostBridge, "kick_member", ["memberID": 1]).code == "forbidden", "房主不能踢自己：forbidden")
    check(roomCall(hostBridge, "kick_member", ["memberID": 99]).code == "unknownMember", "踢不存在的成员：unknownMember")

    // B. 大厅踢掉已 Ready 的成员：站位立刻释放，凭证作废退回入口，旁观成员不受影响
    check(roomCall(kicked.bridge, "set_ready", ["ready": true]).ok, "大厅里被踢成员先 Ready")
    check(roomBridgeWait(3) { memberRecord(hostBridge, 2)?["isReady"] as? Bool == true }, "房主看到 2 号成员已 Ready")
    kicked.probe.reset()
    let kickLobby = roomCall(hostBridge, "kick_member", ["memberID": 2])
    check(kickLobby.ok, "大厅里房主踢出 2 号成员（\(kickLobby.code ?? "ok")）")
    check(memberRecord(hostBridge, 2) == nil, "房主权威快照立即移除 2 号成员")
    check(memberRecord(hostBridge, 3) != nil, "旁观 3 号成员仍在房间里")
    check(roomCall(hostBridge, "assign_station", ["memberID": 3, "station": 1]).ok, "被踢成员的站位（red2）立即释放并可分给他人")
    check(roomBridgeWait(4) { role(kicked.bridge) == "none" && stage(kicked.bridge) == "idle" },
          "被踢成员凭旧凭证重连被拒后退回入口（实际 role=\(role(kicked.bridge)) stage=\(stage(kicked.bridge))）")
    check(!roomConsent(kicked.bridge), "被踢成员的 Ready 同意已清零")
    check(!control(kicked.bridge).enabled && kicked.probe.count == 0, "大厅被踢全程零使能")
    check(roomEventValues(kicked.bridge, "roomEnded").contains("reservationLost"),
          "被踢成员收到 roomEnded / reservationLost（实际 \(roomEventValues(kicked.bridge, "roomEnded"))）")
    check(role(bystander.bridge) == "member" && stage(bystander.bridge) == "inRoom", "旁观成员保持在线")

    // C. 比赛运行中踢人：被踢成员当帧失能并中止、退回入口，房主与其他成员照常跑完
    guard let matchPair = makeRoomPair(memberCount: 2) else { return }
    defer { matchPair.stopAll() }
    let matchHost = matchPair.host.bridge
    let activeKicked = matchPair.members[0]
    let activeKeeper = matchPair.members[1]
    makeRobotReady(matchHost)
    makeRobotReady(activeKicked.bridge)
    makeRobotReady(activeKeeper.bridge)
    check(roomCall(matchHost, "set_duration", ["phase": 0, "seconds": 2]).ok, "Auto 2 秒")
    check(roomCall(matchHost, "set_duration", ["phase": 1, "seconds": 1]).ok, "Transition 1 秒")
    check(roomCall(matchHost, "set_duration", ["phase": 2, "seconds": 2]).ok, "Teleop 2 秒")
    check(roomCall(matchHost, "set_ready", ["ready": true]).ok, "房主 Ready")
    check(roomCall(activeKicked.bridge, "set_ready", ["ready": true]).ok, "2 号成员 Ready")
    check(roomCall(activeKeeper.bridge, "set_ready", ["ready": true]).ok, "3 号成员 Ready")
    check(roomBridgeWait(3) {
        memberRecord(matchHost, 2)?["isReady"] as? Bool == true && memberRecord(matchHost, 3)?["isReady"] as? Bool == true
    }, "房主收到两名成员 Ready")
    check(roomCall(matchHost, "start_match").ok, "房主发起同步开赛")
    check(roomBridgeWait(4) {
        control(matchHost).enabled && control(activeKicked.bridge).enabled && control(activeKeeper.bridge).enabled
    }, "三台都在统一时刻起跑使能")
    activeKicked.probe.reset()
    let kickRunning = roomCall(matchHost, "kick_member", ["memberID": 2])
    check(kickRunning.ok, "运行中房主踢出 2 号成员（\(kickRunning.code ?? "ok")）")
    check(memberRecord(matchHost, 2) == nil, "运行中踢人后房主快照移除 2 号成员")
    check(roomBridgeWait(3) { !control(activeKicked.bridge).enabled && runState(activeKicked.bridge) == "aborted" },
          "运行中被踢成员立即失能并中止本局（实际 enabled=\(control(activeKicked.bridge).enabled) run=\(runState(activeKicked.bridge))）")
    check(["roomDroppedByHost", "roomHostLost"].contains(runReason(activeKicked.bridge) ?? ""),
          "运行中被踢原因码为 roomDroppedByHost 或 roomHostLost（实际 \(runReason(activeKicked.bridge) ?? "nil")）")
    check(activeKicked.probe.count > 0, "运行中被踢补发失能帧（\(activeKicked.probe.all)）")
    check(roomBridgeWait(4) { role(activeKicked.bridge) == "none" }, "运行中被踢成员凭证作废后离开房间")
    check(!control(activeKicked.bridge).enabled && !roomConsent(activeKicked.bridge), "被踢成员退房后保持失能、无同意")
    check(roomBridgeWait(8) {
        runState(matchHost) == "finished" && runState(activeKeeper.bridge) == "finished"
            && !control(matchHost).enabled && !control(activeKeeper.bridge).enabled
    }, "房主与未踢的 3 号成员照常跑完整局并自动失能")
    check(!control(activeKicked.bridge).enabled, "整局结束期间被踢成员零再次使能")
}

// MARK: ⑱ Auto 跳过过渡段直接进 Teleop 被拒：当帧失能、补发失能帧、直到局终保持失能（Issue #199）

private func roomBridgeSkippedTransitionTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")

    // Auto 起跑，跳过 Transition 直接收到 Teleop（线程卡顿跨过 1 秒过渡段时的真实事件序列）
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    check(control(member).enabled && runState(member) == "running" && runPhase(member) == "auto", "Auto 起跑（前置）")
    node.probe.reset()
    // 过渡段里安全状态变差（模拟安全事件在途），然后直接来 Teleop：被拒的同时必须当帧失能
    member.setRoomGateOverrideForTest(.notConnected)
    feed(member, [.local(.phaseChanged(bridgeMatch(1), .teleop))])
    check(!control(member).enabled, "跳过过渡段的 Teleop 被拒：当帧失能（实际 enabled=\(control(member).enabled)）")
    check(runState(member) == "aborted" && runReason(member) == "teleopRefused",
          "本局作废：teleopRefused（实际 \(runReason(member) ?? "nil")）")
    check(node.probe.count > 0, "被拒当帧补发失能帧（\(node.probe.all)）")
    // 直到局终始终保持失能，局终再兜底一次
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])
    check(!control(member).enabled, "直到 matchEnded 始终保持失能")
    member.setRoomGateOverrideForTest(nil)

    // 同源路径：起跑那一刻被拒时机器人仍保持使能（同意与使能并存的竞态：手动使能之后用测试钩子立起同意），
    // 被拒的同时必须一并落下使能位
    member.setControl(enabled: true, estop: false, mode: 2, alliance: 0)
    check(control(member).enabled, "手动使能（前置）")
    member.raiseRoomConsentForTest()
    check(roomConsent(member), "同意成立（测试钩子）")
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    check(runState(member) == "armed" && control(member).enabled, "武装期间机器人仍使能（竞态前置）")
    node.probe.reset()
    feed(member, [.local(.matchStarted(bridgeMatch(2)))])
    check(!control(member).enabled && runState(member) == "aborted" && runReason(member) == "startRefused",
          "起跑被拒时机器人仍使能：当帧失能并作废（实际 enabled=\(control(member).enabled) reason=\(runReason(member) ?? "nil")）")
    check(node.probe.count > 0, "起跑被拒：补发失能帧（\(node.probe.all)）")
    feed(member, [.local(.matchEnded(bridgeMatch(2), .completed))])
    check(!control(member).enabled, "直到局终保持失能")

    // practiceStop() 中止活跃联机局次：fail-closed
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(3), startIn: 2)), .local(.matchStarted(bridgeMatch(3)))])
    check(control(member).enabled, "第三局起跑（前置）")
    node.probe.reset()
    member.practiceStop()
    check(!control(member).enabled && runState(member) == "aborted" && runReason(member) == "localDisable",
          "practiceStop：活跃联机局次一并 fail-closed 中止（实际 \(runReason(member) ?? "nil")）")
    check(node.probe.count > 0, "practiceStop：补发失能帧（\(node.probe.all)）")
    feed(member, [.local(.phaseChanged(bridgeMatch(3), .teleop))])
    check(!control(member).enabled, "practiceStop 之后 Teleop 不再使能")
    feed(member, [.local(.matchEnded(bridgeMatch(3), .completed))])
}

// MARK: ⑲ 联机武装倒数与过渡段：全局停机键与停机监听 / 探针失活覆盖联机态（Issue #200）

private func roomBridgeGlobalStopDuringRoomTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")

    // A. 武装倒数期（未使能、单机空闲）：全局 Space / Return 必须被处理，立即中止局次，到点零使能
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed" && !control(member).enabled, "武装倒数（前置）")
    check(member.handleStopKey(.space, source: .global, textFocused: true, commandModified: false),
          "武装期全局 Space：处理（返回 true，不能当空闲按键丢掉）")
    check(runState(member) == "aborted" && runReason(member) == "localEstop" && member.currentSnapshot.control.estop,
          "武装期全局 Space：急停锁存、本局中止（实际 \(runReason(member) ?? "nil")）")
    check(!roomConsent(member), "武装期停机：同意作废")
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled, "武装期停机后到开赛时刻零使能")
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])
    member.clearEstop()

    // 对照组：空闲且无局次时，同样的全局按键按空闲处理（不误伤其他应用的按键）
    check(!member.handleStopKey(.enter, source: .global, textFocused: false, commandModified: true),
          "空闲且无局次：全局 Enter 按空闲处理（对照组，返回 false）")

    // 武装期前台输入框内 / 带修饰键的 Return 同样被处理
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    check(member.handleStopKey(.enter, source: .foreground, textFocused: true, commandModified: false),
          "武装期输入框内前台 Enter：处理（返回 true）")
    check(runState(member) == "aborted" && runReason(member) == "localDisable", "武装期前台 Return：本局中止")
    feed(member, [.local(.matchStarted(bridgeMatch(2))), .local(.matchEnded(bridgeMatch(2), .completed))])
    check(!control(member).enabled, "武装期前台停机后零使能")

    // B. 过渡段（已失能、局次进行中）：全局 Space 与带修饰键前台 Return 同样立即生效
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(3), startIn: 2)), .local(.matchStarted(bridgeMatch(3))),
                  .local(.phaseChanged(bridgeMatch(3), .transition))])
    check(!control(member).enabled && runState(member) == "running" && runPhase(member) == "transition", "过渡段（前置）")
    check(member.handleStopKey(.space, source: .global, textFocused: false, commandModified: true),
          "过渡段全局 Space：处理（返回 true）")
    check(runState(member) == "aborted" && runReason(member) == "localEstop", "过渡段全局 Space：本局中止")
    feed(member, [.local(.phaseChanged(bridgeMatch(3), .teleop))])
    check(!control(member).enabled, "过渡段停机后 Teleop 零使能")
    feed(member, [.local(.matchEnded(bridgeMatch(3), .completed))])
    member.clearEstop()
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(4), startIn: 2)), .local(.matchStarted(bridgeMatch(4))),
                  .local(.phaseChanged(bridgeMatch(4), .transition))])
    check(member.handleStopKey(.enter, source: .foreground, textFocused: false, commandModified: true),
          "过渡段带修饰键前台 Enter：处理（返回 true）")
    check(runState(member) == "aborted" && runReason(member) == "localDisable", "过渡段前台 Return：本局中止")
    feed(member, [.local(.phaseChanged(bridgeMatch(4), .teleop)), .local(.matchEnded(bridgeMatch(4), .completed))])
    check(!control(member).enabled, "过渡段前台停机后零使能")

    // C. 全局停机监听失活：武装 / 过渡 / 大厅 Ready 三种状态都立即收口
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(5), startIn: 2))])
    member.setGlobalStopState(.secureInput)
    check(runState(member) == "aborted" && runReason(member) == "globalStopLost",
          "武装期监听失活：本局中止 globalStopLost（实际 \(runReason(member) ?? "nil")）")
    feed(member, [.local(.matchStarted(bridgeMatch(5))), .local(.matchEnded(bridgeMatch(5), .completed))])
    check(!control(member).enabled, "武装期监听失活后零使能")

    member.setGlobalStopState(.ready)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(6), startIn: 2)), .local(.matchStarted(bridgeMatch(6))),
                  .local(.phaseChanged(bridgeMatch(6), .transition))])
    member.setGlobalStopState(.permissionRequired)
    check(runState(member) == "aborted" && runReason(member) == "globalStopLost", "过渡期监听失活：本局中止")
    feed(member, [.local(.phaseChanged(bridgeMatch(6), .teleop)), .local(.matchEnded(bridgeMatch(6), .completed))])
    check(!control(member).enabled, "过渡期监听失活后零使能")

    member.setGlobalStopState(.ready)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    check(roomBridgeWait(3) { memberRecord(pair.host.bridge, 2)?["isReady"] as? Bool == true }, "房主看到本机 Ready")
    member.setGlobalStopState(.listenerUnavailable)
    check(!roomConsent(member) && runState(member) != "armed" && runState(member) != "running",
          "大厅 Ready 期间监听失活：同意收回、没有进行中的局次（实际 consent=\(roomConsent(member)) run=\(runState(member))）")
    check(roomBridgeWait(3) { memberRecord(pair.host.bridge, 2)?["isReady"] as? Bool == false }, "房主侧 Ready 已撤回")
    feed(member, [.local(.matchArmed(bridgeMatch(7), startIn: 2)), .local(.matchStarted(bridgeMatch(7)))])
    check(!control(member).enabled, "同意收回后开赛：零使能")
    member.setGlobalStopState(.ready)

    // D. 探针豁免失效：武装期关闭探针会话同样中止（回环豁免桥）
    let loop = makeRoomNode(seed: 0x77)
    loop.bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    loop.bridge.setProbeSession(true)
    loop.bridge.handleClientEvent(.commState(.connected(host: "127.0.0.1")))
    guard let exempt = makeRoomPair(member: { _ in loop }) else { loop.bridge.stop(); return }
    defer { exempt.stopAll() }
    check(bridgeStatus(loop.bridge).stopGateExempt, "回环探针豁免生效")
    check(roomCall(loop.bridge, "set_ready", ["ready": true]).ok, "豁免内 Ready")
    feed(loop.bridge, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(loop.bridge) == "armed", "豁免内武装")
    loop.bridge.setProbeSession(false)
    check(runState(loop.bridge) == "aborted" && runReason(loop.bridge) == "globalStopLost",
          "武装期探针豁免失效：本局中止 globalStopLost（实际 \(runReason(loop.bridge) ?? "nil")）")
    feed(loop.bridge, [.local(.matchStarted(bridgeMatch(1))), .local(.matchEnded(bridgeMatch(1), .completed))])
    check(!control(loop.bridge).enabled, "探针豁免失效后零使能")
}

// MARK: ⑳ 开赛命令：持锁调用武装 + 冲刷挂起的 Ready 撤回 + 停机瞬间回归与并发压测（Issue #201）

private func roomBridgeStartMatchLockingTests() {
    // A. 房主大厅 Ready 后安全停机，立即调用 start_match：必须被拒且不广播开赛
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    let member = pair.members[0]
    makeRobotReady(hostBridge)
    makeRobotReady(member.bridge)
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    check(roomBridgeWait(3) { flag(roomView(hostBridge), "start.canStart") }, "房主可以开赛（前置）")
    hostBridge.triggerEstop()
    check(!roomConsent(hostBridge), "停机瞬间同意已收回")
    let reply = roomCall(hostBridge, "start_match")
    check(!reply.ok && reply.code == "hostNotReady", "安全停机瞬间开赛：被拒 hostNotReady（实际 \(reply.code ?? "nil")）")
    check(text(roomView(hostBridge), "snapshot.state.kind") == "lobby", "没有广播开赛：房间仍在大厅")
    check(runState(hostBridge) != "armed", "房主自己没有武装")
    check(roomBridgeWait(1) { text(roomView(member.bridge), "snapshot.state.kind") == "lobby" }, "成员也没收到开赛状态")
    check(runState(member.bridge) == "idle", "成员未武装")
    hostBridge.clearEstop()

    // B. 并发压测：start_match + pollJSON + triggerEstop 多线程轰击：进程存活、状态 JSON 始终可解析、
    //    绝不出现「同意已收回仍武装 / 使能」的窗口
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主再次 Ready")
    let group = DispatchGroup()
    let iterations = 300
    for _ in 0..<iterations {
        group.enter()
        DispatchQueue.global().async {
            _ = hostBridge.roomCall("start_match", jsonArguments: "{}")
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            if let data = hostBridge.pollJSON().data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] == nil {
                check(false, "并发压测：pollJSON 返回的不是 JSON 对象")
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            hostBridge.triggerEstop()
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 60) == .success, "并发压测按时完成（未死锁 / 未崩溃）")
    check(!control(hostBridge).enabled, "压测后房主零使能")
    check(bridgeStatus(hostBridge).estopLatched, "压测后急停已锁存（至少一次 estop 生效）")
    check(runState(hostBridge) == "idle" || runState(hostBridge) == "aborted",
          "压测后房主没有进行中的联机局次（实际 \(runState(hostBridge))）")
    check(text(roomView(hostBridge), "snapshot.state.kind") == "lobby" || text(roomView(hostBridge), "snapshot.state.kind") == "armed",
          "房间状态是 lobby 或（恰好抢在停机前开出的）armed")
    hostBridge.clearEstop()
}

// MARK: ㉑ 武装倒数期取消 Ready：到点零使能；hostLost 契约与踢出对账（Issue #202）

private func roomBridgeCancelReadyDuringArmedTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    let hostBridge = pair.host.bridge
    makeRobotReady(member)
    makeRobotReady(hostBridge)

    // A. 成员：武装倒数期取消 Ready → 本局同步中止，到开赛时刻零使能
    check(roomCall(member, "set_ready", ["ready": true]).ok, "成员 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2))])
    check(runState(member) == "armed" && roomConsent(member), "武装倒数（同意仍在，前置）")
    let cancelled = roomCall(member, "set_ready", ["ready": false])
    check(cancelled.ok, "武装期取消 Ready 被接受（实际 \(cancelled.code ?? "ok")）")
    check(!roomConsent(member) && runState(member) == "aborted" && runReason(member) == "localDisable",
          "取消 Ready：同意收回、本局同步中止（实际 consent=\(roomConsent(member)) run=\(runState(member)) \(runReason(member) ?? "")）")
    feed(member, [.local(.matchStarted(bridgeMatch(1)))])
    check(!control(member).enabled, "到开赛时刻零使能")
    feed(member, [.local(.matchEnded(bridgeMatch(1), .completed))])

    // B. 房主：武装倒数期取消 Ready 同样中止自己的局次，到开赛时刻零使能
    for phase in 0...2 {
        check(roomCall(hostBridge, "set_duration", ["phase": phase, "seconds": 1]).ok, "第 \(phase) 段 1 秒")
    }
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    check(roomCall(hostBridge, "start_match").ok, "房主开赛")
    check(runState(hostBridge) == "armed", "房主武装（前置）")
    let hostCancelled = roomCall(hostBridge, "set_ready", ["ready": false])
    check(!hostCancelled.ok && hostCancelled.code == "notInLobby", "房主武装期取消 Ready：房间已不在大厅，报 notInLobby（实际 \(hostCancelled.code ?? "nil")）")
    check(!roomConsent(hostBridge) && runState(hostBridge) == "aborted" && runReason(hostBridge) == "localDisable",
          "房主取消 Ready：同意收回、本局同步中止（实际 \(runReason(hostBridge) ?? "nil")）")
    check(roomBridgeWait(8) { text(roomView(hostBridge), "snapshot.state.kind") == "finished" }, "房主房间那一局按时间表走完")
    check(!control(hostBridge).enabled, "房主到开赛时刻零使能（整局保持失能）")
    check(roomCall(hostBridge, "return_to_lobby").ok, "回大厅")

    // C. setDuration 在 hostLost 下返回 hostLost（不是 notInRoom，与 setReady / ADR-0024 §9 一致）。
    // 真实回环上让房主静默（房主房间时钟冻结，周期广播停发）→ 成员按 hostTimeout 进入 hostLost。
    let silentHost = makeRoomNode(seed: 0xC3, roomClock: RoomFrozenClock(at: MatchRoomSystemClock().now()))
    guard let silent = makeRoomPair(host: silentHost) else { return }
    defer { silent.stopAll() }
    let silentMember = silent.members[0]
    makeRobotReady(silentMember.bridge)
    check(roomBridgeWait(5) { stage(silentMember.bridge) == "hostLost" }, "静默房主：成员进入 hostLost")
    // #212（P3）：拆开独立断言——set_duration 本身在 hostLost 下必须回 hostLost，不靠 set_ready 替它过关
    var sawDurationHostLost = false
    var sawReadyHostLost = false
    let lostDeadline = Date().addingTimeInterval(8)
    while !(sawDurationHostLost && sawReadyHostLost) && Date() < lostDeadline {
        // 成员会在 hostLost 与短暂重连之间振荡：反复调用，hostLost 阶段的应答必须是 hostLost
        let reply = roomCall(silentMember.bridge, "set_duration", ["phase": 0, "seconds": 5])
        if !reply.ok && reply.code == "hostLost" { sawDurationHostLost = true }
        let readyReply = roomCall(silentMember.bridge, "set_ready", ["ready": true])
        if !readyReply.ok && readyReply.code == "hostLost" { sawReadyHostLost = true }
    }
    check(sawDurationHostLost, "hostLost 下 set_duration 本身返回 hostLost（不是 notInRoom）")
    check(sawReadyHostLost, "hostLost 下 set_ready 同样返回 hostLost")

    // D. 大厅踢出已 Ready 的成员：rejoining 的瞬态窗口里 consent 立即对账清零
    guard let kickPair = makeRoomPair(memberCount: 2) else { return }
    defer { kickPair.stopAll() }
    let kicked = kickPair.members[0]
    makeRobotReady(kicked.bridge)
    check(roomCall(kicked.bridge, "set_ready", ["ready": true]).ok, "被踢成员 Ready")
    check(roomBridgeWait(3) { memberRecord(kickPair.host.bridge, 2)?["isReady"] as? Bool == true }, "房主看到 2 号成员 Ready")
    check(roomCall(kickPair.host.bridge, "kick_member", ["memberID": 2]).ok, "房主踢出 2 号成员")
    check(roomBridgeWait(2) { !roomConsent(kicked.bridge) }, "被踢成员（rejoining 窗口）consent 立即对账清零")
    check(roomBridgeWait(4) { role(kicked.bridge) == "none" }, "被踢成员退回入口")
    check(!roomConsent(kicked.bridge), "退回入口后没有残留同意")
}

// MARK: ㉒ 错过开赛 / 被移出后解锁与宿主释放收尾（Issue #203）

private func roomBridgeMissedStartAndShutdownTests() {
    // A. 成员错过统一开赛（真实回环：成员时钟在开赛前整体前跳 10 秒）→ 房主局终回大厅 → 运行态锁经权威快照放开
    let hostNode = makeRoomNode(seed: 0xB0D1)
    let jumpClock = RoomJumpClock()
    let memberNode = makeRoomNode(seed: 0xB0D2, roomClock: jumpClock)
    guard let pair = makeRoomPair(host: hostNode, member: { _ in memberNode }) else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    let member = memberNode.bridge
    makeRobotReady(hostBridge)
    makeRobotReady(member)
    for phase in 0...2 {
        check(roomCall(hostBridge, "set_duration", ["phase": phase, "seconds": 1]).ok, "第 \(phase) 段 1 秒")
    }
    check(roomCall(member, "set_ready", ["ready": true]).ok, "成员 Ready")
    let readyBeforeStart = roomBridgeWait(3) {
        memberRecord(hostBridge, 2)?["isReady"] as? Bool == true &&
        memberRecord(hostBridge, 2)?["isConnected"] as? Bool == true
    }
    check(readyBeforeStart, "开赛前房主确认成员 Ready 且在线（成员=\(memberRecord(hostBridge, 2) ?? [:])；stage=\(stage(member))；state=\(text(roomView(member), "snapshot.state.kind") ?? "nil")；run=\(runState(member))；consent=\(roomConsent(member))）")
    guard readyBeforeStart else { return }
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    // 开赛前成员时钟前跳：时钟估计还停在跳变前（跳变被 2 秒跳变门限挡在窗口外），开赛时刻落到本机「过去」
    jumpClock.jumpAhead(1.2)
    check(roomCall(hostBridge, "start_match").ok, "房主开赛")
    check(roomBridgeWait(4) { runState(member) == "aborted" && runReason(member) == "startMissed" },
          "成员错过统一开赛：本局作废 startMissed（实际 \(runReason(member) ?? "nil")）")
    check(!control(member).enabled, "错过的局次：零使能")
    check(controlsLocked(member) && bridgeStatus(member).configLocked, "房主那一局进行中：成员运行态锁继续生效")
    check(roomBridgeWait(8) { runState(hostBridge) == "finished" && !control(hostBridge).enabled }, "房主走完这一局")
    check(roomBridgeWait(4) { !controlsLocked(member) && !bridgeStatus(member).configLocked && bridgeStatus(member).canEnable },
          "房主局终：成员运行态锁经权威快照对账放开（不再等 matchEnded）")
    check(runState(member) == "aborted" && runReason(member) == "startMissed", "成员本局记录仍是已中止 / startMissed")
    check(roomCall(hostBridge, "return_to_lobby").ok, "回大厅")
    check(roomBridgeWait(3) { text(roomView(member), "snapshot.state.kind") == "lobby" }, "成员看到房间回到大厅")
    check(roomCall(member, "set_ready", ["ready": true]).ok, "成员可以重新 Ready")
    check(roomCall(member, "set_ready", ["ready": false]).ok, "收尾：取消 Ready")
    check(bridgeStatus(member).canEnable, "手动使能重新可用")

    // B. 成员比赛中途掉队（心跳停发被房主移出本局，真实回环：成员时钟冻结）→ 接回后局终同样解锁
    let host2 = makeRoomNode(seed: 0xB0D3)
    let member2 = makeRoomNode(seed: 0xB0D4, roomClock: RoomFrozenClock(at: MatchRoomSystemClock().now()))
    guard let frozen = makeRoomPair(host: host2, member: { _ in member2 }) else { return }
    defer { frozen.stopAll() }
    let hostBridge2 = frozen.host.bridge
    let memberB = member2.bridge
    makeRobotReady(hostBridge2)
    makeRobotReady(memberB)
    for phase in 0...2 {
        check(roomCall(hostBridge2, "set_duration", ["phase": phase, "seconds": 1]).ok, "第 \(phase) 段 1 秒")
    }
    check(roomCall(memberB, "set_ready", ["ready": true]).ok, "成员 Ready")
    let readyBeforeDrop = roomBridgeWait(3) {
        memberRecord(hostBridge2, 2)?["isReady"] as? Bool == true &&
        memberRecord(hostBridge2, 2)?["isConnected"] as? Bool == true
    }
    check(readyBeforeDrop, "被移出前房主确认成员 Ready 且在线（成员=\(memberRecord(hostBridge2, 2) ?? [:])；stage=\(stage(memberB))；state=\(text(roomView(memberB), "snapshot.state.kind") ?? "nil")；run=\(runState(memberB))；consent=\(roomConsent(memberB))）")
    guard readyBeforeDrop else { return }
    check(roomCall(hostBridge2, "set_ready", ["ready": true]).ok, "房主 Ready")
    check(roomCall(hostBridge2, "start_match").ok, "房主开赛")
    check(roomBridgeWait(4) { control(hostBridge2).enabled }, "房主起跑")
    check(roomBridgeWait(5) { runState(memberB) == "aborted" && runReason(memberB) == "roomDroppedByHost" },
          "成员心跳停发被房主移出本局：droppedByHost（实际 \(runReason(memberB) ?? "nil")）")
    check(!control(memberB).enabled, "被移出当帧失能")
    check(controlsLocked(memberB), "房主那一局进行中：成员运行态锁继续生效")
    check(roomBridgeWait(8) { runState(hostBridge2) == "finished" && !control(hostBridge2).enabled }, "房主走完这一局")
    check(roomBridgeWait(4) { !controlsLocked(memberB) && bridgeStatus(memberB).canEnable },
          "局终：成员运行态锁经权威快照对账放开")
    check(roomCall(hostBridge2, "return_to_lobby").ok, "回大厅")
    check(roomBridgeWait(3) { roomCall(memberB, "set_ready", ["ready": true]).ok }, "成员可以重新 Ready")
    check(roomCall(memberB, "set_ready", ["ready": false]).ok, "收尾：取消 Ready")

    // C. 房主 CoreBridge 直接释放（不调 stop）：成员收到 roomClosed / 房间收掉，端口与线程释放、同一端口可立即重绑
    let memberC = makeRoomNode(seed: 0xB0D6)
    var freedPort = 0
    var freedCode = ""
    do {
        let node = makeRoomNode(seed: 0xB0D5)
        let created = hostCreateWithDiscovery(node.bridge, hostName: "Red 1")
        guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
            check(false, "建房失败：\(created.code ?? "没有原因码")")
            node.bridge.stop()
            memberC.bridge.stop()
            return
        }
        freedPort = port
        freedCode = code
        check(roomCall(memberC.bridge, "discovery_start", ["roomCode": code, "port": port]).ok, "成员开始发现")
        check(roomBridgeWait(4) {
            let hits = path(roomView(memberC.bridge), "discovery.hits") as? [[String: Any]] ?? []
            return hits.contains { ($0["roomCode"] as? String) == code && ($0["port"] as? Int) == port }
        }, "成员发现房主")
        check(roomCall(memberC.bridge, "join", ["roomCode": code, "name": "Blue 1"]).ok, "成员入房")
        check(roomBridgeWait(4) { stage(memberC.bridge) == "inRoom" }, "成员入房成功（前置）")
        // 不调 stop()：node 作用域结束时直接释放房主桥（deinit → requestShutdown → shutdown）
    }
    // #489：MatchRoomClient 在传输层 state 锁内 reset 回 .entry（renderLocked 此时已读到 role=none / stage=idle），
    // 而 roomEnded 事件在解锁后经 onOutput → handle 才写入桥接事件环。只等 role/stage 会在事件落盘前读到空数组；
    // 改为先等明确的 roomEnded 终态事件落盘（8s 上限覆盖 roomLostTimeout=6s 的 hostLost 兜底），再严格断言原值域。
    check(roomBridgeWait(8) { !roomEventValues(memberC.bridge, "roomEnded").isEmpty },
          "房主释放（不调 stop）：成员收到 roomEnded 终态事件（8s 内仍为空：roomEnded=\(roomEventValues(memberC.bridge, "roomEnded"))，joinFailed=\(roomEventValues(memberC.bridge, "joinFailed"))，lastError=\(String(describing: roomView(memberC.bridge)["lastError"]))，role=\(role(memberC.bridge))，stage=\(stage(memberC.bridge))）")
    check(role(memberC.bridge) == "none" || stage(memberC.bridge) == "idle",
          "房主释放（不调 stop）：成员离开房间回到入口（实际 role=\(role(memberC.bridge)) stage=\(stage(memberC.bridge))）")
    let endedValuesC = roomEventValues(memberC.bridge, "roomEnded")
    let joinFailedValuesC = roomEventValues(memberC.bridge, "joinFailed")
    let viewC = roomView(memberC.bridge)
    check(!endedValuesC.isEmpty && endedValuesC.allSatisfy { $0 == "closedByHost" || $0 == "hostLost" },
          "成员侧房间结束事件（closedByHost / hostLost） roomEnded=\(endedValuesC) joinFailed=\(joinFailedValuesC) hostLost事件=\(roomEventValues(memberC.bridge, "hostLost")) lastError=\(String(describing: viewC["lastError"])) role=\(role(memberC.bridge)) stage=\(stage(memberC.bridge)) events=\(viewC["events"] ?? []) roomLogs=\(polledLogs(memberC.bridge).filter { $0.contains("Room") }.suffix(12))")
    let rebind = makeRoomNode(seed: 0xB0D7)
    var rebound = false
    let deadline = Date().addingTimeInterval(5)
    while !rebound && Date() < deadline {
        let attempt = roomCall(rebind.bridge, "host_create", ["hostName": "Red 2", "port": freedPort])
        rebound = attempt.ok
        if !rebound { Thread.sleep(forTimeInterval: 0.1) }
    }
    check(rebound, "房主释放后同一端口 \(freedPort) 可立即重绑（线程与监听彻底归还）")
    rebind.bridge.stop()
    _ = freedCode
    memberC.bridge.stop()

    // D. C ABI 语义（Unmanaged.passRetained / release 与 ds_core_stop / ds_core_free 同路径）：先 stop 后释放
    let memberD = makeRoomNode(seed: 0xB0D8)
    var stopPathPort = 0
    do {
        let node = makeRoomNode(seed: 0xB0D9)
        let unmanaged = Unmanaged.passRetained(node.bridge)
        let created = hostCreateWithDiscovery(node.bridge, hostName: "Red 1")
        guard created.ok, let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else {
            check(false, "建房失败：\(created.code ?? "没有原因码")")
            unmanaged.release()
            memberD.bridge.stop()
            return
        }
        stopPathPort = port
        check(roomCall(memberD.bridge, "discovery_start", ["roomCode": code, "port": port]).ok, "成员开始发现")
        check(roomBridgeWait(4) {
            let hits = path(roomView(memberD.bridge), "discovery.hits") as? [[String: Any]] ?? []
            return hits.contains { ($0["roomCode"] as? String) == code && ($0["port"] as? Int) == port }
        }, "成员发现房主")
        check(roomCall(memberD.bridge, "join", ["roomCode": code, "name": "Blue 1"]).ok, "成员入房")
        check(roomBridgeWait(4) { stage(memberD.bridge) == "inRoom" }, "成员入房成功（前置）")
        unmanaged.takeUnretainedValue().stop()  // ds_core_stop 语义
        unmanaged.release()                     // ds_core_free 语义（node 作用域结束时 deinit）
    }
    check(roomBridgeWait(5) { role(memberD.bridge) == "none" || stage(memberD.bridge) == "idle" },
          "stop + 释放：成员收到 roomClosed 并离开房间")
    let rebindD = makeRoomNode(seed: 0xB0DA)
    var reboundD = false
    let deadlineD = Date().addingTimeInterval(5)
    while !reboundD && Date() < deadlineD {
        let attempt = roomCall(rebindD.bridge, "host_create", ["hostName": "Red 2", "port": stopPathPort])
        reboundD = attempt.ok
        if !reboundD { Thread.sleep(forTimeInterval: 0.1) }
    }
    check(reboundD, "stop + 释放后同一端口 \(stopPathPort) 可立即重绑")
    rebindD.bridge.stop()
    memberD.bridge.stop()
}

// MARK: ㉓ PR #211 复审后续（#212）与提前放锁回归（#217）：consume 锁纪律、sawRoomMatch 边界、取消 Ready 当帧冲刷与撤回去冗余

private func roomBridge212FollowUpTests() {
    // A. sawRoomMatch 边界：成员武装并进入比赛后掉队被房主移出，期间从未出过状态（未渲染）；
    //    房主局终回大厅后成员经 .reattached 直接收到 lobby 快照——第一次渲染就必须解锁（#217：证据在接回时补记）
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let node = pair.members[0]
    let member = node.bridge
    makeRobotReady(member)
    check(roomCall(member, "set_ready", ["ready": true]).ok, "Ready")
    // 比赛开始、掉队与接回全部经事件注入（零渲染）：期间不得调用 roomView / pollJSON / status
    feed(member, [.local(.matchArmed(bridgeMatch(1), startIn: 2)), .local(.matchStarted(bridgeMatch(1)))])
    feed(member, [.disableAndAbort(.droppedByHost, matchID: bridgeMatch(1))])
    feed(member, [.local(.reattached)])
    check(runState(member) == "aborted" && runReason(member) == "roomDroppedByHost", "掉队被房主移出本局")
    check(!controlsLocked(member) && !bridgeStatus(member).configLocked,
          "接回即收到 lobby 快照：第一次渲染即解锁（sawRoomMatch 在 .reattached 补记，#217）")
    check(bridgeStatus(member).canEnable, "手动使能重新可用")

    // A2. 开赛帧与武装快照之间的中止（本机快照仍是开赛前的 lobby）：必须继续锁定，不得被误解锁（#217 P1）
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(2), startIn: 2))])
    member.triggerDisable()  // 帧 1（matchStarted 事件）已到、帧 2（armed 快照）未到：本地中止
    check(runState(member) == "aborted" && runReason(member) == "localDisable", "两帧间隙中止：本局作废")
    check(controlsLocked(member) && !bridgeStatus(member).canEnable,
          "两帧间隙中止：lobby 旧帧不得误解锁，运行态锁继续生效（实际 canEnable=\(bridgeStatus(member).canEnable)）")
    feed(member, [.local(.matchEnded(bridgeMatch(2), .completed))])
    check(!controlsLocked(member) && bridgeStatus(member).canEnable, "本局结束：运行态锁释放")

    // A3. 错过开赛（从未武装）→ 重连直返大厅：.reattached 补记证据后立即解锁（#217 P2）
    feed(member, [.local(.startMissed(bridgeMatch(3)))])
    check(runState(member) == "aborted" && runReason(member) == "startMissed", "错过开赛：本局作废 startMissed")
    check(controlsLocked(member), "错过开赛、快照仍是旧 lobby：运行态锁生效（前置）")
    feed(member, [.local(.reattached)])
    check(!controlsLocked(member) && bridgeStatus(member).canEnable,
          "重连直返大厅（.reattached 携带新快照）：运行态锁立即解锁（#217）")

    // B. 使能运行中取消 Ready：调用返回瞬间已失能且失能帧已同步补发（#212 当帧冲刷）
    check(roomCall(member, "set_ready", ["ready": true]).ok, "再次 Ready")
    feed(member, [.local(.matchArmed(bridgeMatch(4), startIn: 2)), .local(.matchStarted(bridgeMatch(4)))])
    check(control(member).enabled, "第二局起跑（前置）")
    node.probe.reset()
    let cancelled = roomCall(member, "set_ready", ["ready": false])
    check(cancelled.ok, "取消 Ready 被接受")
    check(!control(member).enabled && node.probe.count > 0,
          "取消 Ready 返回瞬间：已失能且失能帧已同步补发（\(node.probe.all)）")
    check(runState(member) == "aborted" && runReason(member) == "localDisable", "取消 Ready：本局同步中止")
    feed(member, [.local(.matchEnded(bridgeMatch(4), .completed))])

    // C. 大厅取消 Ready：撤回只发一次（不再排冗余的第二次 setReady(false)，#212）
    final class UnreadyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
    let unready = UnreadyBox()
    pair.host.bridge.setRoomCommandObserverForTest { command, _ in
        if case .setReady(_, _, _, let ready) = command, !ready { unready.bump() }
    }
    check(roomCall(member, "set_ready", ["ready": true]).ok, "大厅里再次 Ready")
    check(roomBridgeWait(3) { memberRecord(pair.host.bridge, 2)?["isReady"] as? Bool == true }, "房主看到本机 Ready")
    check(roomCall(member, "set_ready", ["ready": false]).ok, "大厅里取消 Ready")
    check(roomBridgeWait(3) { memberRecord(pair.host.bridge, 2)?["isReady"] as? Bool == false }, "房主侧已不是 Ready")
    member.triggerDisable()  // 触发一次挂起冲刷：修复后这里没有冗余撤回可排
    check(roomBridgeWait(2) { unready.value >= 1 }, "观测到取消 Ready 的撤回")
    Thread.sleep(forTimeInterval: 0.5)
    check(unready.value == 1, "撤回只发一次（实际 \(unready.value) 次）")
    pair.host.bridge.setRoomCommandObserverForTest(nil)

    // D. consume（joinFailed / roomEnded）与 rejected / drainPending / pollJSON 并发压测：零漏锁、零竞争
    let group = DispatchGroup()
    for _ in 0..<150 {
        group.enter()
        DispatchQueue.global().async {
            member.handleRoomOutputsForTest([.local(.joinFailed(.noResponse)), .local(.roomEnded(.hostLost))])
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            _ = roomCall(member, "set_ready", ["ready": true])
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            if let data = member.pollJSON().data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] == nil {
                check(false, "并发压测：pollJSON 返回的不是 JSON 对象")
            }
            group.leave()
        }
    }
    check(group.wait(timeout: .now() + 60) == .success, "并发压测按时完成（未死锁 / 未崩溃）")
    _ = roomCall(member, "status")
}

// MARK: ㉔ 房主在武装期提交的命令被引擎拒绝：不动自己的 Ready 同意，到点照常起跑（Issue #284）

/// 房主的 assign / setEditGrant 在大厅之外被房间引擎拒绝，引擎输出一条 `.local(.rejected(.notInLobby))`。
/// 这条拒绝回答的是房主自己刚提交的那条命令，不是在回谁的 Ready。此前 consume(.rejected) 对它照样收回房主的
/// Ready 同意（房主端的 readyAcknowledged 从未置真），到点「Ready consent withdrawn」，房主自己的车整局不起跑，
/// 成员照常起跑。界面在 hosting 阶段一直可以改站位、改授权，开完赛再动一下就会踩到。
private func roomBridgeHostOwnRejectionTests() {
    guard let pair = makeRoomPair() else { return }
    defer { pair.stopAll() }
    let hostBridge = pair.host.bridge
    let member = pair.members[0].bridge
    makeRobotReady(hostBridge)
    makeRobotReady(member)
    pair.host.probe.reset()
    pair.members[0].probe.reset()
    for phase in 0...2 {
        check(roomCall(hostBridge, "set_duration", ["phase": phase, "seconds": 1]).ok, "第 \(phase) 段 1 秒")
    }
    check(roomCall(member, "set_ready", ["ready": true]).ok, "成员 Ready")
    check(roomBridgeWait(3) { memberRecord(hostBridge, 2)?["isReady"] as? Bool == true }, "房主看到成员 Ready")
    check(roomCall(hostBridge, "set_ready", ["ready": true]).ok, "房主 Ready")
    let started = roomCall(hostBridge, "start_match")
    check(started.ok, "房主开赛（\(started.code ?? "ok")）")
    check(runState(hostBridge) == "armed" && roomConsent(hostBridge), "房主武装、同意成立（前置）")

    // 武装期改站位、改授权：大厅之外，引擎拒绝的就是这两条命令本身
    let moved = roomCall(hostBridge, "assign_station", ["memberID": 2, "station": 5])
    check(!moved.ok && moved.code == "notInLobby", "武装期改站位被拒 notInLobby（实际 \(moved.code ?? "nil")）")
    check(roomConsent(hostBridge) && runState(hostBridge) == "armed",
          "改站位被拒之后房主的 Ready 同意仍在、局次仍是武装（实际 consent=\(roomConsent(hostBridge)) run=\(runState(hostBridge))）")
    check(roomEventValues(hostBridge, "readyWithdrawn").isEmpty,
          "没有 readyWithdrawn 事件（实际 \(roomEventValues(hostBridge, "readyWithdrawn"))）")
    let granted = roomCall(hostBridge, "set_edit_grant", ["memberID": 2, "phase": 0, "allowed": true])
    check(!granted.ok && granted.code == "notInLobby", "武装期改授权被拒 notInLobby（实际 \(granted.code ?? "nil")）")
    check(roomConsent(hostBridge) && runState(hostBridge) == "armed",
          "改授权被拒之后同意仍在、局次仍是武装（实际 consent=\(roomConsent(hostBridge)) run=\(runState(hostBridge))）")

    // 到点：房主与成员都照常以 Auto 起跑
    func bothInAuto() -> Bool {
        let host = control(hostBridge)
        let guest = control(member)
        return host.enabled && host.mode == 2 && guest.enabled && guest.mode == 2
    }
    check(roomBridgeWait(6, bothInAuto), "到点房主与成员都以 Auto 起跑（实际房主 enabled=\(control(hostBridge).enabled) run=\(runState(hostBridge)) \(runReason(hostBridge) ?? "")，成员 enabled=\(control(member).enabled)）")
    check(roomEventValues(hostBridge, "readyWithdrawn").isEmpty, "起跑之后房主也没有 readyWithdrawn 事件")
    check(!polledLogs(hostBridge).contains { $0.contains("Ready consent withdrawn") }, "房主日志里没有「Ready consent withdrawn」")
    check(roomBridgeWait(8) { text(roomView(hostBridge), "snapshot.state.kind") == "finished" }, "整局按时间表走完")
    check(!control(hostBridge).enabled && !control(member).enabled, "结束当帧两台都失能")
    check(runState(hostBridge) == "finished", "房主本机局次 finished、没有中止原因（实际 \(runState(hostBridge)) \(runReason(hostBridge) ?? "")）")
}

// MARK: - 入口

func runAllMatchRoomBridgeTests() {
    runTest("MatchRoomBridge.① Ready 与同步开赛的本地安全门") { roomBridgeReadyGateTests() }
    runTest("MatchRoomBridge.② 时间线 Auto → Transition → Teleop → 自动失能") { roomBridgeTimelineTests() }
    runTest("MatchRoomBridge.③ 起跑 / Teleop 再使能那一刻门禁不过：零使能") { roomBridgeStartRefusalTests() }
    runTest("MatchRoomBridge.④ 房主关房 / 退出 / 失联：成员同步失能并中止") { roomBridgeHostLostTests() }
    runTest("MatchRoomBridge.⑤ 本机 Return / Space / A-Stop：立即停本车") { roomBridgeLocalStopTests() }
    runTest("MatchRoomBridge.⑥ 机器人掉线 / 远端急停 / 看门狗 / 全局停机失效：同步失能并中止") { roomBridgeRobotSideStopTests() }
    runTest("MatchRoomBridge.⑦ 未 Ready 或安全门不过的成员：整局零使能") { roomBridgeNotReadyTests() }
    runTest("MatchRoomBridge.⑧ 重连后过期 / 进行中局次的开赛帧：严格拒绝") { roomBridgeStaleArmingTests() }
    runTest("MatchRoomBridge.⑨ 联机运行态与单机 Practice 互斥、配置锁与维护操作锁") { roomBridgeExclusionTests() }
    runTest("MatchRoomBridge.⑩ 退出 / 睡眠 / 锁屏 / 切换用户：当帧同步失能并中止") { roomBridgeLifecycleTests() }
    runTest("MatchRoomBridge.⑪ 房主没有远程强制使能权") { roomBridgeNoRemoteEnableTests() }
    runTest("MatchRoomBridge.⑫ 单播重连凭证不泄露") { roomBridgeTokenLeakTests() }
    runTest("MatchRoomBridge.⑬ 房间命令：参数校验、网卡清单、端口冲突、重复建房 / 入房") { roomBridgeCommandTests() }
    runTest("MatchRoomBridge.⑭ 真实回环两节点端到端：Auto → Transition → Teleop → 自动失能") { roomBridgeEndToEndTests() }
    runTest("MatchRoomBridge.⑮ C ABI 与源码守卫") {
        roomBridgeCABITests()
        roomBridgeGuardTests()
    }
    runTest("MatchRoomBridge.⑯ 晚到的 Ready：房主没接受时同意自己收回") { roomBridgeLateReadyTests() }
    runTest("MatchRoomBridge.⑰ 房主踢人：大厅与运行中即时失能、凭证作废、站位释放与越权拒绝") { roomBridgeKickMemberTests() }
    runTest("MatchRoomBridge.⑱ 跳过过渡段进 Teleop 被拒：当帧失能并补发失能帧（#199）") { roomBridgeSkippedTransitionTests() }
    runTest("MatchRoomBridge.⑲ 联机武装 / 过渡段：全局停机键与停机监听 / 探针失活（#200）") { roomBridgeGlobalStopDuringRoomTests() }
    runTest("MatchRoomBridge.⑳ 开赛命令持锁与停机瞬间回归、并发压测（#201）") { roomBridgeStartMatchLockingTests() }
    runTest("MatchRoomBridge.㉑ 武装期取消 Ready 到点零使能与 hostLost / 踢出对账（#202）") { roomBridgeCancelReadyDuringArmedTests() }
    runTest("MatchRoomBridge.㉒ 错过开赛 / 被移出后解锁与宿主释放收尾（#203）") { roomBridgeMissedStartAndShutdownTests() }
    runTest("MatchRoomBridge.㉓ 复审后续与提前放锁回归：consume 锁纪律、sawRoomMatch 边界、取消 Ready 冲刷（#212 / #217）") { roomBridge212FollowUpTests() }
    runTest("MatchRoomBridge.㉔ 房主武装期自己的命令被引擎拒绝：不动 Ready 同意，到点照常起跑（#284）") { roomBridgeHostOwnRejectionTests() }
    runTest("MatchRoomBridge.㉕ 发现命中不被启动后清空抹掉（#435）") { roomBridgeDiscoveryStartOrderTests() }
    runTest("MatchRoomBridge.㉖ 发现启动失败回滚保持原绑定且无 started 事件（#496）") { roomBridgeDiscoveryStartRollbackTests() }
}

// MARK: ㉕ 发现启动与命中入账顺序（#435）

private func roomBridgeDiscoveryStartOrderTests() {
    // 生产 #435 现场：发现日志已写 found、discovery.hits 却为空并一直空到超时。
    // 代码实际顺序是 handle 先 onHit（noteHit 只拿 stateLock 入账）再 emit(.hit)（noteDiscovery 拿 core.lock 写 found 日志），
    // 而旧 discoveryStart 在 started.start() 之后才清 discoveryHits = []。这里用钩子把这一交错固定下来：
    // 在底层搜索 start() 返回后、discovery_start 提交状态前，等到 found 日志落盘（此刻 noteHit 已经入账完毕）再返回。
    let hostNode = makeRoomNode(seed: 0x4350_0001)
    let created = hostCreateWithDiscovery(hostNode.bridge, hostName: "Red 1")
    check(created.ok, "#435 房主建房成功（\(created.code ?? "ok")）")
    defer { hostNode.bridge.stop() }
    guard let code = created.json["roomCode"] as? String, let port = created.json["roomPort"] as? Int else { return }

    let memberNode = makeRoomNode(seed: 0x4350_0002)
    defer { memberNode.bridge.stop() }
    let hookObserved = RoomDisableProbe()
    memberNode.bridge.setDiscoverySearchStartHookForTest {
        // pollJSON 只拿 core.lock（内部按 core.lock → stateLock 顺序读状态），不碰本命令线程持有的 operationLock。
        let sawFound = roomBridgeWait(3) {
            polledLogs(memberNode.bridge).contains { $0.contains("Room discovery: found ") }
        }
        if sawFound { hookObserved.record("found") }
    }
    let started = roomCall(memberNode.bridge, "discovery_start", ["roomCode": code, "port": port])
    memberNode.bridge.setDiscoverySearchStartHookForTest(nil)
    check(started.ok, "#435 discovery_start 启动成功（\(started.code ?? "ok")）")
    check(hookObserved.count == 1, "#435 搜索在钩子窗口内已完成命中入账并写出 found 日志（实际记录 \(hookObserved.count) 条）")

    // 给可能的后续回调留一个短窗口，同时确认不是「晚一点才来」，而是被抹掉后永远不再来。
    Thread.sleep(forTimeInterval: 0.2)
    let view = roomView(memberNode.bridge)
    let hits = path(view, "discovery.hits") as? [[String: Any]] ?? []
    let logs = polledLogs(memberNode.bridge).filter { $0.contains("Room discovery") }
    let hasTargetHit = hits.contains { ($0["roomCode"] as? String) == code && ($0["port"] as? Int) == port }
    check(logs.contains { $0.contains("Room discovery: found ") },
          "#435 前置成立：发现日志里确实有 found（实际 \(logs)）")
    check(hasTargetHit && hits.count == 1,
          "#435 found 日志在案时已入账的命中不得被 discovery_start 后续清空抹掉（期望恰好 1 条目标命中，实际 hits=\(hits)，日志=\(logs)）")

    // 同一成员重新开始一次发现（旧搜索取消后的迟到回调不得串入新搜索的命中表），随后经真实流程入房成功。
    let restarted = roomCall(memberNode.bridge, "discovery_start", ["roomCode": code, "port": port])
    check(restarted.ok, "#435 重复 discovery_start 重启搜索成功（\(restarted.code ?? "ok")）")
    let rediscovered = roomBridgeWait(4) {
        let current = path(roomView(memberNode.bridge), "discovery.hits") as? [[String: Any]] ?? []
        return current.contains { ($0["roomCode"] as? String) == code && ($0["port"] as? Int) == port }
    }
    check(rediscovered, "#435 重启搜索后仍能发现房主")
    let joined = roomCall(memberNode.bridge, "join", ["roomCode": code, "name": "Blue 1"])
    check(joined.ok && roomBridgeWait(4) { stage(memberNode.bridge) == "inRoom" },
          "#435 凭发现结果真实入房成功（code=\(joined.code ?? "nil")，stage=\(stage(memberNode.bridge))）")
}

// MARK: ㉖ 发现启动失败回滚（#496）

private func roomBridgeDiscoveryStartRollbackTests() {
    // RFC 5737 TEST-NET-1 保留地址 192.0.2.49 不属于本机任何网卡，MatchRoomDiscoverySearch.start() 绑 UDP 时同步
    // 抛 bindFailed（EADDRNOTAVAIL），确定性进入 rollbackDiscoveryStart，不依赖线程调度时序。
    func makeFailingNode(seed: UInt64) -> CoreBridge {
        CoreBridge(client: DSClient(), now: { Date(timeIntervalSince1970: 5_000) },
                   room: MatchRoomConfiguration(port: 0, bind: .address("192.0.2.49"), timings: roomBridgeTimings,
                                                tickInterval: 0.05, reconnectInterval: 0.2,
                                                discoveryTimeout: 0.5, clock: MatchRoomSystemClock(),
                                                random: roomBridgeRandom(seed)))
    }
    func discoveryStartedSeqs(_ bridge: CoreBridge) -> [Int] {
        ((roomView(bridge)["events"] as? [[String: Any]]) ?? []).compactMap { event in
            guard (event["kind"] as? String) == "discovery", (event["value"] as? String) == "started" else { return nil }
            return number(event, "seq")
        }
    }
    func bindingKind(_ view: [String: Any]) -> String? { path(view, "binding.kind") as? String }
    func returnedBindingKind(_ reply: RoomReplyResult) -> String? {
        path(reply.json, "room.binding.kind") as? String
    }

    // 1. 已有非默认绑定（先以 loopback: true 成功启动过一次）：启动失败后 binding 保持 loopback，且不新增 started 事件。
    let reused = makeFailingNode(seed: 0x4960_0001)
    defer { reused.stop() }
    let firstOK = roomCall(reused, "discovery_start", ["roomCode": "496049", "port": 19795, "loopback": true])
    check(firstOK.ok, "#496 前置：先以回环成功启动发现（code=\(firstOK.code ?? "ok")）")
    check(bindingKind(roomView(reused)) == "loopback",
          "#496 前置：成功启动后 binding 更新为 loopback（实际 \(bindingKind(roomView(reused)) ?? "nil")）")
    check(discoveryStartedSeqs(reused).count == 1, "#496 前置：成功启动产生 1 条 discovery: started 事件")
    _ = roomCall(reused, "discovery_cancel")
    let beforeSeqs = discoveryStartedSeqs(reused)
    let failed = roomCall(reused, "discovery_start", ["roomCode": "496049", "port": 19795])
    let afterSeqs = discoveryStartedSeqs(reused)
    let afterView = roomView(reused)
    check(!failed.ok && failed.code == "discoveryFailed",
          "#496 非本地地址绑定失败返回 discoveryFailed（实际 ok=\(failed.ok) code=\(failed.code ?? "nil") detail=\(text(failed.json, "detail") ?? "nil")）")
    check(bindingKind(afterView) == "loopback" && returnedBindingKind(failed) == "loopback",
          "#496 start() 失败后 binding 恢复并保持 previousBinding=loopback（实际 status=\(bindingKind(afterView) ?? "nil")，返回 room=\(returnedBindingKind(failed) ?? "nil")）")
    check(afterSeqs == beforeSeqs,
          "#496 start() 失败后事件环不新增 discovery: started（前 \(beforeSeqs) → 后 \(afterSeqs)，discovery 值=\(roomEventValues(reused, "discovery"))）")
    check(afterView["discovery"] == nil && text(afterView, "lastError.code") == "discoveryFailed",
          "#496 回滚清理 discoveryStarted 并记录 lastError（discovery=\(String(describing: afterView["discovery"]))，lastError.code=\(text(afterView, "lastError.code") ?? "nil")）")

    // 2. 初始默认绑定 any 直接失败：binding 保持 any，事件环完全没有 discovery: started。
    let fresh = makeFailingNode(seed: 0x4960_0002)
    defer { fresh.stop() }
    let freshFailed = roomCall(fresh, "discovery_start", ["roomCode": "496049", "port": 19795])
    let freshView = roomView(fresh)
    check(!freshFailed.ok && freshFailed.code == "discoveryFailed",
          "#496 初始状态 start() 失败返回 discoveryFailed（实际 \(freshFailed.code ?? "ok")）")
    check(bindingKind(freshView) == "any" && returnedBindingKind(freshFailed) == "any",
          "#496 初始失败恢复 previousBinding=any（实际 status=\(bindingKind(freshView) ?? "nil")，返回 room=\(returnedBindingKind(freshFailed) ?? "nil")）")
    check(discoveryStartedSeqs(fresh).isEmpty,
          "#496 初始失败事件环不含 discovery: started（实际 seq=\(discoveryStartedSeqs(fresh))）")
}
