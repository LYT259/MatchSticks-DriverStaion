// CoreBridgeSafetyTests — Tauri 壳安全对等（ADR-0021）：CoreBridge 后端强制的门禁、锁与停机路径。
//
// 针对的是「前端按钮 disabled」之外的那一层：前端被绕过、卡死或发来矛盾意图时，CoreBridge 仍须
// 拒绝使能、当帧失能、中止 Practice 并补发失能帧。纯逻辑用例不起控制环（直接喂 DSClient.Event）；
// 回环用例在隔离端口（UDP 12730/12731、TCP 12732）上跑真 DSClient，由用例扮演前端 UI 线程打心跳。
import Foundation
import DSCore
import DSCoreFFI

// MARK: 夹具

/// 补发失能帧（sendDisableNow）的同步观测钩子；记录每次补发的原因。
private final class DisableProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []
    func record(_ reason: String) { lock.lock(); reasons.append(reason); lock.unlock() }
    func reset() { lock.lock(); reasons.removeAll(); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return reasons }
    var count: Int { all.count }
}

/// 可平移的时钟：看门狗用例里让「UI 线程冻结」不必真等。
private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    var now: Date { lock.lock(); defer { lock.unlock() }; return Date().addingTimeInterval(offset) }
    func advance(_ seconds: TimeInterval) { lock.lock(); offset += seconds; lock.unlock() }
}

private struct BridgeStatus: Decodable {
    var enabled: Bool
    var estopLatched: Bool
    var commState: String
    var host: String?
    var enableRefused: String?
    var enableRefusal: String?
    var canEnable: Bool
    var canStartPractice: Bool
    var practiceRefusal: String?
    var configLocked: Bool
    var globalStopReady: Bool
    var globalStopState: String
    var remoteEstopReported: Bool
    var watchdogTripped: Bool
    var watchdogHealthy: Bool
    var stopGateExempt: Bool
    var probeSession: Bool
    var joystickCount: Int
    var mode: Int
    var alliance: Int
    var autoDisabledReason: String?
    var heartbeatAgeMillis: Int?
    var practice: Practice
    struct Practice: Decodable { var active: Bool; var phase: String }
}

private func status(_ bridge: CoreBridge) -> BridgeStatus {
    guard let data = bridge.pollJSON().data(using: .utf8),
          let parsed = try? JSONDecoder().decode(BridgeStatus.self, from: data) else {
        preconditionFailure("pollJSON 不是合法的状态 JSON")
    }
    return parsed
}

/// 不起控制环的桥：连接态由用例直接喂 .commState 事件，时间冻结。
private func makeIdleBridge() -> (CoreBridge, DisableProbe) {
    let bridge = CoreBridge(client: DSClient(), now: { Date(timeIntervalSince1970: 1_000) })
    let probe = DisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    return (bridge, probe)
}

/// 已连接到真实机器人（非回环）且全局停机监听就绪的空闲桥。
private func makeReadyBridge(robotHost: String = "10.12.34.2") -> (CoreBridge, DisableProbe) {
    let (bridge, probe) = makeIdleBridge()
    bridge.handleClientEvent(.commState(.connected(host: robotHost)))
    bridge.setGlobalStopState(.ready)
    return (bridge, probe)
}

private func enable(_ bridge: CoreBridge, _ on: Bool = true, mode: Int = 0, alliance: Int = 0) {
    bridge.setControl(enabled: on, estop: false, mode: mode, alliance: alliance)
}

/// 机器人应答包（可置急停位），用于不起控制环的事件注入。
private func responsePacket(estop: Bool) -> NICodec.ResponsePacket {
    var w = ByteWriter()
    w.u16be(1); w.u8(NICodec.commVersion)
    var robot = RobotStatus(); robot.estop = estop; robot.enabled = !estop
    w.u8(robot.raw)
    var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = estop
    w.u8(trace.raw)
    w.u16be(0x0C40)
    w.u8(0)
    guard let packet = NICodec.decodeResponse(w.data) else { preconditionFailure("应答样本编码失败") }
    return packet
}

private let practiceJSON = #"{"autoTime":5,"teleopTime":10,"delayTime":1}"#

// MARK: 回环用例的隔离端口（不与实机 / 模拟器 / 其他用例的 12xxx 段冲突）
private let bridgeLoopControlPort: UInt16 = 12_730
private let bridgeLoopResponsePort: UInt16 = 12_731
private let bridgeLoopTCPPort: UInt16 = 12_732

/// 回环上的可编程机器人应答器：记录收到的使能 / 急停 / 复位请求，可由用例置「机器人侧急停」。
private final class BridgeRobot: @unchecked Sendable {
    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    private var sawEnabledFlag = false
    private var enabledPacketCount = 0
    private var remoteEstopFlag = false
    private var estopLatchedByDS = false
    private var sawRestartCodeFlag = false
    private var sawEstopAndRestartSamePacketFlag = false
    private var restartSeenAfterClearFlag = false

    var remoteEstop: Bool {
        get { lock.lock(); defer { lock.unlock() }; return remoteEstopFlag }
        set { lock.lock(); remoteEstopFlag = newValue; lock.unlock() }
    }
    var sawEnabled: Bool { lock.lock(); defer { lock.unlock() }; return sawEnabledFlag }
    var enabledPackets: Int { lock.lock(); defer { lock.unlock() }; return enabledPacketCount }
    var sawRestartCode: Bool { lock.lock(); defer { lock.unlock() }; return sawRestartCodeFlag }
    /// 复位脉冲窗口内出现过 estop 位与 restartCode 同包（会把刚解除的锁存重新锁上）
    var sawEstopAndRestartSamePacket: Bool { lock.lock(); defer { lock.unlock() }; return sawEstopAndRestartSamePacketFlag }
    /// estop 已清的包带上 restartCode（复位的正确顺序）
    var restartSeenAfterClear: Bool { lock.lock(); defer { lock.unlock() }; return restartSeenAfterClearFlag }

    @discardableResult
    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        guard rxSock >= 0 else { return false }
        _ = SocketCompat.setNonBlocking(rxSock)
        SocketCompat.setReuseAddress(rxSock)
        guard bindChecked(rxSock, port: bridgeLoopControlPort, what: "桥接回环应答器 控制口") else { return false }
        txSock = SocketCompat.udpSocket()
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        var seq: UInt16 = 0
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.01); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            seq &+= 1
            lock.lock()
            if packet.control.enabled { sawEnabledFlag = true; enabledPacketCount += 1 }
            if packet.control.estop { estopLatchedByDS = true }
            if packet.request.restartCode {
                sawRestartCodeFlag = true
                if packet.control.estop { sawEstopAndRestartSamePacketFlag = true } else { restartSeenAfterClearFlag = true }
                estopLatchedByDS = false
            }
            let estop = remoteEstopFlag || estopLatchedByDS
            lock.unlock()

            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var robot = RobotStatus()
            robot.estop = estop
            robot.enabled = packet.control.enabled && !estop
            robot.mode = packet.control.mode
            w.u8(robot.raw)
            var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = !robot.enabled
            w.u8(trace.raw)
            w.u16be(0x0C40)
            w.u8(0)
            _ = SocketCompat.sendDatagram(txSock, w.data, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

/// 回环真控制环的桥：隔离端口 + 显式探针会话（两端都是 127.0.0.1，全局停机门禁按回环探针豁免）。
private func makeLoopBridge(now: @escaping () -> Date = CoreBridge.monotonicNow) -> (CoreBridge, DisableProbe) {
    let client = DSClient()
    client.updateConfig {
        $0.controlPort = bridgeLoopControlPort
        $0.responsePort = bridgeLoopResponsePort
        $0.tcpPort = bridgeLoopTCPPort
    }
    let bridge = CoreBridge(client: client, now: now)
    let probe = DisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.setProbeSession(true)
    return (bridge, probe)
}

/// 代打前端 UI 线程心跳的等待：回环用例里由用例扮演前端。
private func waitBeating(_ bridge: CoreBridge, _ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        bridge.heartbeat()
        if condition() || Date() >= deadline { return condition() }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

// MARK: ① 使能门禁：SafetyGate 全量状态

private func coreBridgeEnableGateTests() {
    let (bridge, probe) = makeIdleBridge()
    // 未连接：拒绝
    enable(bridge)
    var s = status(bridge)
    check(!s.enabled, "未连接：不使能")
    check(s.enableRefusal == "notConnected", "未连接：拒绝原因 notConnected（实际 \(s.enableRefusal ?? "nil")）")
    check(!s.canEnable, "未连接：canEnable = false")
    check(probe.count == 0, "被拒绝的使能不补发失能帧")

    // 已连接但壳层尚未上报全局停机状态：拒绝（ADR-0014：未就绪不得使能）
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    enable(bridge)
    s = status(bridge)
    check(!s.enabled, "已连接但全局停机未上报：不使能")
    check(s.enableRefusal == "globalStopUnavailable", "全局停机未上报：拒绝原因 globalStopUnavailable（实际 \(s.enableRefusal ?? "nil")）")
    check(!s.globalStopReady && s.globalStopState == "notReported", "全局停机状态如实上报 notReported")
    for state in [CoreBridge.GlobalStopState.permissionRequired, .listenerUnavailable, .secureInput, .notSupported] {
        bridge.setGlobalStopState(state)
        enable(bridge)
        s = status(bridge)
        check(!s.enabled && s.enableRefusal == "globalStopUnavailable", "全局停机 \(state.name)：拒绝使能")
        check(!s.globalStopReady && s.globalStopState == state.name, "全局停机状态如实上报 \(state.name)")
    }
    check(probe.count == 0, "被拒绝的使能不补发失能帧")

    // 就绪：放行
    bridge.setGlobalStopState(.ready)
    check(status(bridge).canEnable && status(bridge).globalStopReady, "全局停机就绪：canEnable")
    enable(bridge)
    s = status(bridge)
    check(s.enabled && s.enableRefusal == nil, "就绪：使能放行")
    check(bridge.currentSnapshot.control.enabled, "使能位落到控制环快照")

    // 机器人回传急停：处理该应答的同一刻失能 + 补发失能帧 + 之后拒绝使能
    probe.reset()
    bridge.handleClientEvent(.response(responsePacket(estop: true)))
    check(!bridge.currentSnapshot.control.enabled, "机器人回传急停：当帧失能（事件处理返回时快照已清使能）")
    check(!status(bridge).enabled && status(bridge).remoteEstopReported, "机器人回传急停：状态同步失能并如实上报")
    check(probe.all.contains { $0.contains("remote") }, "机器人回传急停：补发失能帧（\(probe.all)）")
    enable(bridge)
    s = status(bridge)
    check(!s.enabled && s.enableRefusal == "remoteEstop", "机器人仍报告急停：拒绝使能（实际 \(s.enableRefusal ?? "nil")）")
    bridge.handleClientEvent(.response(responsePacket(estop: false)))
    enable(bridge)
    check(status(bridge).enabled, "机器人清除急停后可再次使能")

    // 本机急停锁存：拒绝，且 estop = false 的控制意图不能解锁
    bridge.triggerEstop()
    enable(bridge)
    s = status(bridge)
    check(!s.enabled && s.enableRefusal == "estopLatched", "急停锁存：拒绝使能（实际 \(s.enableRefusal ?? "nil")）")
    check(s.estopLatched && bridge.currentSnapshot.control.estop, "estop = false 的控制意图不清除急停锁存")
    bridge.clearEstop()
    enable(bridge)
    check(status(bridge).enabled, "显式复位后可再次使能")

    // 看门狗：触发即失能；恢复后不自动重新使能
    probe.reset()
    bridge.handleClientEvent(.watchdogTripped(frozenSeconds: 0.25))
    check(!status(bridge).enabled && !bridge.currentSnapshot.control.enabled, "看门狗触发：失能")
    check(probe.all.contains { $0.contains("watchdog") }, "看门狗触发：补发失能帧（\(probe.all)）")
    enable(bridge)
    s = status(bridge)
    check(!s.enabled && s.enableRefusal == "watchdogUnhealthy", "看门狗触发期间：拒绝使能")
    check(!s.watchdogHealthy, "watchdogHealthy 如实上报")
    bridge.handleClientEvent(.watchdogRecovered)
    check(!status(bridge).enabled, "看门狗恢复后不自动重新使能")
    check(status(bridge).watchdogHealthy && status(bridge).canEnable, "看门狗恢复：门禁重新放行")
    enable(bridge)
    check(status(bridge).enabled, "看门狗恢复后显式使能放行")

    // 失联：失能 + 补发失能帧
    probe.reset()
    bridge.handleClientEvent(.commState(.searching))
    check(!status(bridge).enabled && status(bridge).commState == "searching", "失联：失能")
    check(probe.count > 0, "失联：补发失能帧")
    enable(bridge)
    check(!status(bridge).enabled && status(bridge).enableRefusal == "notConnected", "失联：拒绝使能")

    // DSClient 判定的自动失能：同样失能 + 补发
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    enable(bridge)
    check(status(bridge).enabled, "重连后显式使能放行")
    probe.reset()
    bridge.handleClientEvent(.autoDisabled(reason: "communication lost"))
    s = status(bridge)
    check(!s.enabled && s.autoDisabledReason == "communication lost", "自动失能：失能并带原因")
    check(probe.count > 0, "自动失能：补发失能帧")
}

/// 桥接层的拒绝判定必须与 DSCore 的 SafetyGate 同真值表、同优先级（全 64 种组合）。
private func coreBridgeGateParityTests() {
    var mismatches: [String] = []
    for bits in 0..<64 {
        var gate = SafetyGate.State()
        gate.commConnected = bits & 1 != 0
        gate.watchdogHealthy = bits & 2 != 0
        gate.estopEngaged = bits & 4 != 0
        gate.currentlyEnabled = bits & 8 != 0
        gate.globalEstopReady = bits & 16 != 0
        gate.remoteEstopReported = bits & 32 != 0
        let native = SafetyGate.canEnable(gate)
        let mine = CoreBridge.enableRefusal(for: gate) == nil
        if native != mine { mismatches.append("bits \(bits): SafetyGate=\(native) bridge=\(mine)") }
    }
    check(mismatches.isEmpty, "与 SafetyGate.canEnable 同真值表（不一致：\(mismatches.prefix(4).joined(separator: "; "))）")

    // 优先级：多条件同时不满足时，拒绝的必须是 SafetyGate.evaluateEnable 排在最前的那个条件。
    // 原生原因是本地化文案，这里用「单故障状态的文案」反查，不依赖语言。
    let faults: [(String, (inout SafetyGate.State) -> Void, CoreBridge.Refusal)] = [
        ("comm", { $0.commConnected = false }, .notConnected),
        ("watchdog", { $0.watchdogHealthy = false }, .watchdogUnhealthy),
        ("estop", { $0.estopEngaged = true }, .estopLatched),
        ("global", { $0.globalEstopReady = false }, .globalStopUnavailable),
        ("remote", { $0.remoteEstopReported = true }, .remoteEstop),
    ]
    var orderMismatches: [String] = []
    for bits in 0..<32 {
        var gate = SafetyGate.State(commConnected: true)
        for (index, fault) in faults.enumerated() where bits & (1 << index) != 0 { fault.1(&gate) }
        var expected: CoreBridge.Refusal?
        if case .deny(let reason) = SafetyGate.evaluateEnable(gate) {
            // 找 SafetyGate 首先报告的那个条件：逐个去掉故障，文案变了的就是它
            for fault in faults {
                var single = SafetyGate.State(commConnected: true)
                fault.1(&single)
                if case .deny(let singleReason) = SafetyGate.evaluateEnable(single), singleReason == reason { expected = fault.2; break }
            }
        }
        if CoreBridge.enableRefusal(for: gate) != expected {
            orderMismatches.append("bits \(bits): SafetyGate→\(expected.map { "\($0)" } ?? "nil") bridge→\(CoreBridge.enableRefusal(for: gate).map { "\($0)" } ?? "nil")")
        }
    }
    check(orderMismatches.isEmpty, "与 SafetyGate.evaluateEnable 同优先级（不一致：\(orderMismatches.prefix(4).joined(separator: "; "))）")
}

// MARK: ② 手柄：线上恒为 6 槽

private func coreBridgeSixSlotJoystickTests() {
    let (bridge, _) = makeIdleBridge()
    check(bridge.pushJoysticks(json: #"[{"axes":[0.25,-1],"buttons":5,"buttonCount":8,"povs":[0]}]"#), "一手柄 JSON 可解析")
    var snap = bridge.currentSnapshot
    check(snap.joysticks.count == 6, "线上恒为 6 槽（实际 \(snap.joysticks.count)）")
    check(snap.joystickDescriptors.count == 6, "描述符同为 6 槽（实际 \(snap.joystickDescriptors.count)）")
    check(snap.joysticks.first?.axes == [0.25, -1] && snap.joysticks.first?.buttons == 5, "槽 0 保留手柄数据")
    check(snap.joystickDescriptors.first?.type == 20, "槽 0 保留手柄描述符")
    for seat in 1..<6 where seat < snap.joysticks.count {
        check(snap.joysticks[seat] == JoystickData(), "槽 \(seat) 是中性数据")
        check(snap.joystickDescriptors[seat].type == -1 && snap.joystickDescriptors[seat].index == seat,
              "槽 \(seat) 是 type = -1 的空描述符")
    }
    check(status(bridge).joystickCount == 1, "joystickCount 仍是真实手柄数")

    // 拔掉最后一个手柄：仍显式下发 6 个空槽（机器人侧那一槽的旧值不会留着）
    check(bridge.pushJoysticks(json: "[]"), "空数组可解析")
    snap = bridge.currentSnapshot
    check(snap.joysticks.count == 6 && snap.joysticks.allSatisfy { $0 == JoystickData() }, "无手柄：6 个中性槽")
    check(snap.joystickDescriptors.count == 6 && snap.joystickDescriptors.allSatisfy { $0.type == -1 }, "无手柄：6 个空描述符")
    check(status(bridge).joystickCount == 0, "joystickCount = 0")

    // 超过 6 个：按协议上限截断
    let stickJSON = #"{"axes":[0.5],"buttons":1,"buttonCount":2,"povs":[]}"#
    let eight = (0..<8).map { _ in stickJSON }.joined(separator: ",")
    check(bridge.pushJoysticks(json: "[\(eight)]"), "8 手柄 JSON 可解析")
    snap = bridge.currentSnapshot
    check(snap.joysticks.count == 6 && snap.joystickDescriptors.count == 6, "8 个手柄截断为 6 槽")
    check(status(bridge).joystickCount == 6, "joystickCount = 6")

    // 坏 JSON：拒绝且快照不变
    check(!bridge.pushJoysticks(json: "not json"), "坏 JSON 返回 false")
    check(bridge.currentSnapshot.joysticks.count == 6, "坏 JSON 不改动手柄快照")
}

// MARK: ③ Practice：开始门禁与各停机路径的中止

private func coreBridgePracticeTests() {
    let (bridge, probe) = makeIdleBridge()
    // 开始门禁与使能门禁同源
    check(!bridge.practiceStart(json: practiceJSON), "未连接：拒绝开始 Practice")
    check(status(bridge).practiceRefusal == "notConnected" && !status(bridge).practice.active,
          "未连接：practiceRefusal = notConnected")
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    check(!bridge.practiceStart(json: practiceJSON), "全局停机未就绪：拒绝开始 Practice")
    check(status(bridge).practiceRefusal == "globalStopUnavailable", "全局停机未就绪：practiceRefusal = globalStopUnavailable")
    bridge.setGlobalStopState(.ready)
    check(status(bridge).canStartPractice, "就绪：canStartPractice")
    check(bridge.practiceStart(json: practiceJSON), "就绪：开始 Practice")
    let s = status(bridge)
    check(s.practice.active && s.practice.phase == "delayBeforeAuto", "开始后处于 Auto 前延迟")
    check(s.configLocked, "Practice 进行中：运行态配置锁")
    check(!bridge.practiceStart(json: practiceJSON), "Practice 进行中：拒绝再次开始")
    check(status(bridge).practiceRefusal == "practiceActive", "Practice 进行中：practiceRefusal = practiceActive")

    // 操作员失能（延迟阶段）= 中止 Practice
    probe.reset()
    enable(bridge, false)
    check(!status(bridge).practice.active && status(bridge).practice.phase == "finished", "操作员失能中止 Practice")
    check(probe.count > 0, "操作员中止：补发失能帧")

    // 急停
    check(bridge.practiceStart(json: practiceJSON), "再次开始 Practice")
    probe.reset()
    bridge.triggerEstop()
    check(!status(bridge).practice.active && status(bridge).estopLatched, "急停中止 Practice 并锁存")
    check(probe.count > 0, "急停中止：补发失能帧")
    bridge.clearEstop()

    // 失联
    check(bridge.practiceStart(json: practiceJSON), "再次开始 Practice")
    probe.reset()
    bridge.handleClientEvent(.commState(.searching))
    check(!status(bridge).practice.active && status(bridge).practice.phase == "finished", "失联中止 Practice")
    check(probe.count > 0, "失联中止：补发失能帧")
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))

    // 看门狗
    check(bridge.practiceStart(json: practiceJSON), "再次开始 Practice")
    bridge.handleClientEvent(.watchdogTripped(frozenSeconds: 0.3))
    check(!status(bridge).practice.active, "看门狗触发中止 Practice")
    bridge.handleClientEvent(.watchdogRecovered)

    // 机器人回传急停
    check(bridge.practiceStart(json: practiceJSON), "再次开始 Practice")
    bridge.handleClientEvent(.response(responsePacket(estop: true)))
    check(!status(bridge).practice.active && status(bridge).practice.phase == "finished", "机器人回传急停中止 Practice")
    bridge.handleClientEvent(.response(responsePacket(estop: false)))

    // A-Stop 控件：延迟阶段（未使能）也中止
    check(bridge.practiceStart(json: practiceJSON), "再次开始 Practice")
    bridge.triggerAutonomousStop()
    check(!status(bridge).practice.active && status(bridge).practice.phase == "finished", "A-Stop 控件中止延迟阶段的 Practice")

    // 已使能：拒绝开始 Practice
    enable(bridge)
    check(status(bridge).enabled, "显式使能")
    check(!bridge.practiceStart(json: practiceJSON), "已使能：拒绝开始 Practice")
    check(status(bridge).practiceRefusal == "enabled", "已使能：practiceRefusal = enabled")
    enable(bridge, false)
}

// MARK: ④ 运行态配置锁与维护操作锁（后端强制，不依赖前端按钮禁用）

private func coreBridgeRuntimeLockTests() {
    let client = DSClient()
    let bridge = CoreBridge(client: client, now: { Date(timeIntervalSince1970: 1_000) })
    let probe = DisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    bridge.setGlobalStopState(.ready)
    check(bridge.configure(team: 1234, manualIP: "10.12.34.2", protocolKind: 0), "空闲：允许改配置")
    check(client.configurationSnapshot.teamNumber == 1234 && client.configurationSnapshot.manualIP == "10.12.34.2",
          "空闲：配置落到 DSClient")
    check(!status(bridge).configLocked, "空闲：configLocked = false")
    check(bridge.request(rebootRoboRIO: true, restartCode: false), "空闲：允许维护请求")
    enable(bridge)
    check(status(bridge).enabled && status(bridge).configLocked, "已使能：configLocked = true")

    // 运行态配置锁
    check(!bridge.configure(team: 4321, manualIP: "10.0.0.1", protocolKind: 0), "已使能：拒绝改配置")
    check(client.configurationSnapshot.teamNumber == 1234 && client.configurationSnapshot.manualIP == "10.12.34.2",
          "被拒的配置不落到 DSClient")

    // 维护操作锁
    check(!bridge.request(rebootRoboRIO: true, restartCode: false), "已使能：拒绝重启 roboRIO")
    check(!bridge.request(rebootRoboRIO: false, restartCode: true), "已使能：拒绝重启代码")

    // 站位：使能中拒绝，保持使能
    bridge.setControl(enabled: true, estop: false, mode: 0, alliance: 3)
    var s = status(bridge)
    check(s.alliance == 0, "已使能：拒绝切换站位")
    check(s.enabled, "被拒的站位切换不打断使能")

    // 模式：先失能再切换；同一请求里的 enabled = true 不得把新模式直接使能
    probe.reset()
    bridge.setControl(enabled: true, estop: false, mode: 2, alliance: 0)
    s = status(bridge)
    check(!s.enabled && s.mode == 2, "切模式：先失能再切换")
    check(probe.count > 0, "切模式：补发失能帧（\(probe.all)）")
    check(s.enableRefused == "modeChanged", "切模式的同一请求不重新使能（实际 \(s.enableRefused ?? "nil")）")
    enable(bridge, true, mode: 2)
    check(status(bridge).enabled && status(bridge).mode == 2, "新模式下显式使能放行")

    // Practice 进行中（延迟阶段，未使能）同样上锁
    enable(bridge, false, mode: 2)
    check(bridge.practiceStart(json: practiceJSON), "开始 Practice（延迟阶段）")
    check(status(bridge).configLocked, "Practice 进行中：configLocked = true")
    check(!bridge.configure(team: 4321, manualIP: "10.0.0.1", protocolKind: 0), "Practice 进行中：拒绝改配置")
    check(client.configurationSnapshot.teamNumber == 1234, "被拒的配置不落到 DSClient")
    check(!bridge.request(rebootRoboRIO: true, restartCode: false), "Practice 进行中：拒绝维护请求")
    probe.reset()
    // 前端的模式 / 站位按钮会把当前 enabled 状态一起发来：被锁拒绝的请求不得顺带中止 Practice
    bridge.setControl(enabled: false, estop: false, mode: 1, alliance: 2)
    s = status(bridge)
    check(s.mode == 2 && s.alliance == 0, "Practice 进行中：拒绝切模式与站位")
    check(s.practice.active, "被锁拒绝的请求不中止 Practice")
    check(probe.count == 0, "被锁拒绝的请求不补发失能帧")
    bridge.setControl(enabled: false, estop: false, mode: 2, alliance: 5)
    check(status(bridge).alliance == 0 && status(bridge).practice.active, "Practice 进行中：拒绝切站位，且不中止 Practice")
    bridge.setControl(enabled: false, estop: false, mode: 2, alliance: 0)
    check(!status(bridge).practice.active, "延迟阶段的失能指令（模式 / 站位不变）中止 Practice")

    // 空闲后解锁
    check(bridge.configure(team: 4321, manualIP: "10.0.0.1", protocolKind: 0), "Practice 结束：恢复改配置")
    check(client.configurationSnapshot.teamNumber == 4321, "解锁后的配置落到 DSClient")
    check(!status(bridge).configLocked, "Practice 结束：configLocked = false")

    // #494 configurationSnapshot 短锁副本并发一致性：多线程并发 updateConfig 与快照读取不死锁、最终值一致
    let cfgClient = DSClient()
    let cfgGroup = DispatchGroup()
    let cfgQueue = DispatchQueue(label: "coreBridge.config-snapshot.stress", attributes: .concurrent)
    for writer in 1...8 {
        cfgGroup.enter()
        cfgQueue.async {
            for k in 1...40 {
                cfgClient.updateConfig { cfg in
                    cfg.teamNumber = writer * 1000 + k
                    cfg.manualIP = "10.0.\(writer).\(k)"
                }
            }
            cfgGroup.leave()
        }
    }
    for _ in 0..<4 {
        cfgGroup.enter()
        cfgQueue.async {
            for _ in 0..<300 {
                let snap = cfgClient.configurationSnapshot
                _ = snap.teamNumber
                _ = snap.manualIP
            }
            cfgGroup.leave()
        }
    }
    check(cfgGroup.wait(timeout: .now() + 10) == .success, "并发 updateConfig / configurationSnapshot 在 10s 内完成（无死锁）")
    cfgClient.updateConfig { cfg in
        cfg.teamNumber = 7777
        cfg.manualIP = "10.9.9.9"
    }
    check(cfgClient.configurationSnapshot.teamNumber == 7777 && cfgClient.configurationSnapshot.manualIP == "10.9.9.9",
          "并发结束后 configurationSnapshot 返回最新 updateConfig 值")
}

// MARK: ④b 失能方向永不被配置锁阻断（审计 follow-up：带过期模式 / 站位的失能请求）

/// 驱动一次控制环 tick：与 DSClient 控制环调用的是同一个 tickHook（→ practiceTick），不起真控制环。
private func tickPractice(_ bridge: CoreBridge, _ client: DSClient) {
    client.tickHook?(bridge.currentSnapshot, ControlWord())
}

/// 把 Practice 推进到「Teleop 已使能」：后端已在控制环里把模式从 autonomous(2) 切成 teleoperated(0)。
/// 前端要等下一帧状态才知道，这一帧里它缓存的模式仍是 2。
private func drivePracticeToEnabledTeleop(_ bridge: CoreBridge, _ client: DSClient, _ clock: ClockBox) -> Bool {
    guard bridge.practiceStart(json: practiceJSON) else { return false }
    clock.advance(1.5); tickPractice(bridge, client)     // Auto 前延迟 1s → Autonomous（使能）
    clock.advance(5.2); tickPractice(bridge, client)     // Autonomous 剩 4.5s → Teleop 前延迟（未使能，剩 0.3s）
    clock.advance(1.5); tickPractice(bridge, client)     // Teleop 前延迟 1s → Teleop（使能）
    let s = status(bridge)
    return s.practice.active && s.practice.phase == "teleoperated" && s.enabled && s.mode == 0
}

private func coreBridgeDisableNotBlockedTests() {
    // 前端「失能」按钮发的是 setControl(false, false, status.mode, status.alliance)。三种过期的夹带值都必须照样失能。
    let cases: [(label: String, mode: Int, alliance: Int)] = [
        ("带旧模式 autonomous", 2, 0),
        ("带旧站位", 0, 3),
        ("带旧模式与旧站位", 2, 3),
    ]
    for c in cases {
        let client = DSClient()
        let clock = ClockBox()
        let bridge = CoreBridge(client: client, now: { clock.now })
        let probe = DisableProbe()
        bridge.setDisableSenderForTest { probe.record($0) }
        bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
        bridge.setGlobalStopState(.ready)
        let reached = drivePracticeToEnabledTeleop(bridge, client, clock)
        let reachedStatus = status(bridge)
        check(reached, "\(c.label)：前置——Practice 走到 Teleop 且已使能（实际 phase=\(reachedStatus.practice.phase) enabled=\(reachedStatus.enabled) mode=\(reachedStatus.mode)）")
        probe.reset()
        bridge.setControl(enabled: false, estop: false, mode: c.mode, alliance: c.alliance)
        check(!bridge.currentSnapshot.control.enabled, "\(c.label)：控制环快照当刻失能")
        let s = status(bridge)
        check(!s.enabled, "\(c.label)：失能请求立即失能（实际 enabled=\(s.enabled)）")
        check(!s.practice.active && s.practice.phase == "finished", "\(c.label)：中止 Practice（实际 phase=\(s.practice.phase)）")
        check(probe.count > 0, "\(c.label)：补发失能帧（\(probe.all)）")
        check(s.mode == 0, "\(c.label)：模式保持后端的 teleoperated（实际 \(s.mode)）")
        check(s.alliance == 0, "\(c.label)：站位保持不变（实际 \(s.alliance)）")
    }

    // 未使能的 Practice 阶段（Teleop 前延迟）保持原逻辑：被锁拒绝的模式 / 站位点击不算失能指令，不中止 Practice
    let client = DSClient()
    let clock = ClockBox()
    let bridge = CoreBridge(client: client, now: { clock.now })
    let probe = DisableProbe()
    bridge.setDisableSenderForTest { probe.record($0) }
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    bridge.setGlobalStopState(.ready)
    check(bridge.practiceStart(json: practiceJSON), "Teleop 前延迟：开始 Practice")
    clock.advance(1.5); tickPractice(bridge, client)
    clock.advance(5.2); tickPractice(bridge, client)
    var s = status(bridge)
    // 与原生 DSModel.applyPracticeEvents 同语义：进入 Teleop 才切模式，延迟阶段模式仍是 autonomous
    check(s.practice.active && s.practice.phase == "delayBeforeTeleop" && !s.enabled && s.mode == 2,
          "Teleop 前延迟：Practice 进行中、未使能、模式仍是 autonomous（实际 phase=\(s.practice.phase) enabled=\(s.enabled) mode=\(s.mode)）")
    probe.reset()
    bridge.setControl(enabled: false, estop: false, mode: 1, alliance: 3)
    s = status(bridge)
    check(s.practice.active && s.practice.phase == "delayBeforeTeleop" && s.mode == 2 && s.alliance == 0,
          "未使能阶段：被锁拒绝的模式 / 站位请求不算失能指令，Practice 不中止（实际 phase=\(s.practice.phase) mode=\(s.mode) alliance=\(s.alliance)）")
    check(probe.count == 0, "未使能阶段：机器人本就未使能，没有失能帧可补（\(probe.all)）")
    // 独立的纯失能通道（前台 / 全局 Enter、core_trigger_disable）：不夹带模式 / 站位，任何阶段都立即中止
    bridge.triggerDisable()
    s = status(bridge)
    check(!s.practice.active && s.practice.phase == "finished", "纯失能通道：未使能阶段同样中止 Practice")
    check(probe.count > 0, "纯失能通道：补发失能帧（\(probe.all)）")

    // 不在 Practice 中、已使能：带不同模式的失能请求仍按「先失能再切模式」处理（原有行为）
    bridge.setControl(enabled: false, estop: false, mode: 0, alliance: 0)
    enable(bridge)
    s = status(bridge)
    check(s.enabled && s.mode == 0, "切到 teleoperated 后显式使能（enabled=\(s.enabled) mode=\(s.mode)）")
    probe.reset()
    bridge.setControl(enabled: false, estop: false, mode: 2, alliance: 0)
    s = status(bridge)
    check(!s.enabled && s.mode == 2 && probe.count > 0, "已使能且不在 Practice：带不同模式的失能请求先失能再切模式（enabled=\(s.enabled) mode=\(s.mode) frames=\(probe.all)）")
    enable(bridge, false)
}

// MARK: ⑤ 停机键：与原生 SafetyShortcut.action 同语义

private func coreBridgeStopKeyTests() {
    // 真值表对照：把原生 SafetyShortcut.action 的判定原样抄在这里，全组合比对
    func nativeAction(key: CoreBridge.StopKey, source: CoreBridge.StopKeySource, enabled: Bool, practice: Bool,
                      autonomous: Bool, textFocused: Bool, commandModified: Bool) -> CoreBridge.StopKeyAction? {
        if !enabled && !practice && (source == .global || textFocused || commandModified) { return nil }
        switch key {
        case .space: return .estop
        case .enter: return .disable
        case .backspace: return enabled && autonomous ? .autonomousStop : nil
        }
    }
    var mismatches: [String] = []
    for key in [CoreBridge.StopKey.space, .enter, .backspace] {
        for source in [CoreBridge.StopKeySource.foreground, .global] {
            for bits in 0..<16 {
                let enabled = bits & 1 != 0, practice = bits & 2 != 0, autonomous = bits & 4 != 0, textFocused = bits & 8 != 0
                for commandModified in [false, true] {
                    let mine = CoreBridge.stopAction(key: key, source: source, enabled: enabled, practice: practice,
                                                     autonomous: autonomous, textFocused: textFocused, commandModified: commandModified)
                    let native = nativeAction(key: key, source: source, enabled: enabled, practice: practice,
                                              autonomous: autonomous, textFocused: textFocused, commandModified: commandModified)
                    if mine != native { mismatches.append("\(key)/\(source)/bits\(bits)/cmd\(commandModified): native=\(native.map { "\($0)" } ?? "nil") bridge=\(mine.map { "\($0)" } ?? "nil")") }
                }
            }
        }
    }
    check(mismatches.isEmpty, "停机键真值表与原生一致（不一致 \(mismatches.count) 项，如 \(mismatches.prefix(2).joined(separator: "; "))）")

    func act(_ key: CoreBridge.StopKey, _ source: CoreBridge.StopKeySource, textFocused: Bool = false, commandModified: Bool = false) -> Bool {
        bridge.handleStopKey(key, source: source, textFocused: textFocused, commandModified: commandModified)
    }
    let (bridge, probe) = makeReadyBridge()
    check(!act(.space, .global), "空闲时全局 Space 属于别的应用：不处理")
    check(!status(bridge).estopLatched && probe.count == 0, "空闲时的全局停机键不锁存急停、不补发失能帧")

    enable(bridge)
    probe.reset()
    check(act(.space, .global), "驾驶中全局 Space：处理")
    check(!status(bridge).enabled && status(bridge).estopLatched, "全局 Space：锁存急停并失能")
    check(probe.count > 0, "全局 Space：补发失能帧")
    bridge.clearEstop()
    enable(bridge)
    check(act(.enter, .global), "驾驶中全局 Enter：处理")
    check(!status(bridge).enabled && !status(bridge).estopLatched, "全局 Enter：只失能，不锁存")

    // Backspace = Autonomous Stop：只在已使能的 Autonomous 模式
    enable(bridge, false, mode: 2)
    enable(bridge, true, mode: 2)
    check(act(.backspace, .global), "Autonomous 驾驶中全局 Backspace：处理")
    check(!status(bridge).enabled, "A-Stop：失能")
    enable(bridge, false, mode: 0)
    enable(bridge)
    check(!act(.backspace, .global), "Teleop 驾驶中 Backspace：不处理")
    check(status(bridge).enabled, "Teleop 的 Backspace 不失能")

    // 驾驶中前台按键：输入框焦点、⌘⌃⌥ 修饰都不屏蔽停机键
    probe.reset()
    check(act(.space, .foreground, textFocused: true), "驾驶中输入框内的前台 Space：处理")
    check(!status(bridge).enabled && status(bridge).estopLatched, "输入框焦点不屏蔽急停")
    bridge.clearEstop()
    enable(bridge)
    check(act(.enter, .foreground, textFocused: true, commandModified: true), "驾驶中带修饰键的前台 Enter：处理")
    check(!status(bridge).enabled, "修饰键不屏蔽失能")

    // 空闲时的前台按键：输入框内 / 带修饰键归应用，其余仍是本地快捷键
    check(!act(.space, .foreground, textFocused: true), "空闲 + 输入框内的前台 Space：不处理")
    check(!act(.enter, .foreground, commandModified: true), "空闲 + 带修饰键的前台 Enter：不处理")
    check(!status(bridge).estopLatched, "空闲时被忽略的前台按键不锁存急停")
    check(act(.space, .foreground), "空闲 + 无输入焦点的前台 Space：本地急停快捷键")
    check(status(bridge).estopLatched, "前台空闲 Space 锁存急停")
}

// MARK: ⑥ 急停只走显式复位

private func coreBridgeEstopResetTests() {
    let (bridge, probe) = makeReadyBridge()
    enable(bridge)
    check(status(bridge).enabled, "使能")
    bridge.triggerEstop()
    let afterFirst = probe.count
    bridge.triggerEstop()
    check(status(bridge).estopLatched && !status(bridge).enabled, "重复急停：保持锁存与失能")
    check(probe.count == afterFirst, "重复急停不重复补发失能帧")
    // 「急停按钮再点一次」= 又一次 estop = true 的控制意图：不复位
    bridge.setControl(enabled: true, estop: true, mode: 0, alliance: 0)
    check(status(bridge).estopLatched && !status(bridge).enabled, "estop = true 的控制意图不复位、不使能")
    bridge.clearEstop()
    check(!status(bridge).estopLatched && !bridge.currentSnapshot.control.estop, "显式复位清除锁存")
    check(!status(bridge).enabled, "复位不复位使能")
    bridge.clearEstop()
    check(!status(bridge).estopLatched, "未锁存时的复位是空操作")
}

private func coreBridgeEstopResetLoopTests() {
    let robot = BridgeRobot()
    guard robot.start() else {
        check(false, "桥接回环应答器启动失败（隔离端口 12730 被占用？）——不得静默跳过")
        return
    }
    let (bridge, probe) = makeLoopBridge()
    defer { bridge.stop(); robot.stop() }
    bridge.start()
    check(waitBeating(bridge, 3.0) { status(bridge).commState == "connected" }, "回环：已连接")
    check(status(bridge).stopGateExempt && status(bridge).probeSession, "回环探针会话：全局停机门禁豁免生效")
    enable(bridge)
    check(status(bridge).enabled, "回环：使能放行")
    check(waitBeating(bridge, 1.0) { robot.sawEnabled }, "机器人收到使能")

    bridge.triggerEstop()
    check(!bridge.currentSnapshot.control.enabled && status(bridge).estopLatched, "急停：当刻失能并锁存")
    check(waitBeating(bridge, 1.0) { status(bridge).remoteEstopReported }, "机器人回传急停锁存")
    probe.reset()
    bridge.setControl(enabled: true, estop: true, mode: 0, alliance: 0)
    check(status(bridge).estopLatched && !status(bridge).enabled && probe.count == 0, "重复的急停意图不复位、不补发失能帧")

    bridge.clearEstop()
    check(waitBeating(bridge, 2.0) { robot.restartSeenAfterClear }, "复位请求（restartCode）在 estop 已清后送达机器人")
    check(!robot.sawEstopAndRestartSamePacket, "复位脉冲窗口内没有 estop = 1 与 restartCode 同包")
    check(waitBeating(bridge, 3.0) { !status(bridge).remoteEstopReported }, "机器人清除急停后回传")
    enable(bridge)
    check(status(bridge).enabled, "复位后可再次使能")
}

// MARK: ⑦ 生命周期边界

private func coreBridgeLifecycleTests() {
    let (bridge, probe) = makeReadyBridge()
    check(bridge.pushJoysticks(json: #"[{"axes":[0.9,0.1],"buttons":3,"buttonCount":8,"povs":[90]}]"#), "推入手柄")
    enable(bridge)
    check(status(bridge).enabled, "使能")
    probe.reset()
    bridge.lifecycleDisable(reason: .systemSleep)
    check(!status(bridge).enabled && !bridge.currentSnapshot.control.enabled, "睡眠：失能")
    check(probe.count == 1, "睡眠：补发失能帧（\(probe.all)）")
    let snap = bridge.currentSnapshot
    check(snap.joysticks.count == 6 && snap.joysticks.allSatisfy { $0 == JoystickData() }, "生命周期边界：手柄归零（6 个中性槽）")
    check(snap.joystickDescriptors.allSatisfy { $0.type == -1 }, "生命周期边界：描述符归为空槽")
    check(status(bridge).joystickCount == 0, "生命周期边界：joystickCount 归零")

    for (reason, name) in [(CoreBridge.LifecycleReason.appQuit, "退出"), (.screenLocked, "锁屏"),
                           (.userSwitch, "切换用户"), (.displaySleep, "熄屏"), (.windowClosed, "关窗")] {
        enable(bridge)
        check(status(bridge).enabled, "重新使能（\(name) 前）")
        probe.reset()
        bridge.lifecycleDisable(reason: reason)
        check(!status(bridge).enabled, "\(name)：失能")
        check(probe.count == 1 && probe.all[0].contains("\(reason)"), "\(name)：补发失能帧（\(probe.all)）")
    }

    // Practice 进行中：任何边界都中止
    check(bridge.practiceStart(json: practiceJSON), "开始 Practice")
    bridge.lifecycleDisable(reason: .screenLocked)
    check(!status(bridge).practice.active && status(bridge).practice.phase == "finished", "锁屏：中止 Practice")

    // 未使能的边界同样补发失能帧（从紧：不等前端状态）
    probe.reset()
    bridge.lifecycleDisable(reason: .systemSleep)
    check(probe.count == 1, "空闲时的生命周期边界同样补发失能帧")
    check(!status(bridge).enabled, "边界之后不自动恢复使能")
}

// MARK: ⑧ 全局停机监听失效与回环探针豁免

private func coreBridgeGlobalStopLossTests() {
    let (bridge, probe) = makeReadyBridge()
    enable(bridge)
    check(status(bridge).enabled && status(bridge).globalStopReady, "监听就绪：使能")
    probe.reset()
    bridge.setGlobalStopState(.listenerUnavailable)
    var s = status(bridge)
    check(!s.enabled, "驾驶中全局停机监听失效：立即失能")
    check(probe.count > 0, "监听失效：补发失能帧")
    check(!s.globalStopReady && s.globalStopState == "listenerUnavailable", "监听失效如实上报")
    enable(bridge)
    check(!status(bridge).enabled && status(bridge).enableRefusal == "globalStopUnavailable", "监听失效：拒绝使能")

    // Practice 进行中监听失效：中止
    bridge.setGlobalStopState(.ready)
    check(bridge.practiceStart(json: practiceJSON), "监听恢复后开始 Practice")
    bridge.setGlobalStopState(.secureInput)
    check(!status(bridge).practice.active, "Practice 进行中监听进入安全输入：中止 Practice")

    // 回环探针豁免的三个条件缺一不可
    bridge.setGlobalStopState(.ready)
    bridge.setProbeSession(true)
    bridge.handleClientEvent(.commState(.searching))
    bridge.handleClientEvent(.commState(.connected(host: "10.12.34.2")))
    bridge.setGlobalStopState(.notReported)
    s = status(bridge)
    check(!s.stopGateExempt, "探针会话 + 非回环机器人：不豁免")
    enable(bridge)
    check(!status(bridge).enabled, "非回环机器人：全局停机未就绪仍拒绝使能")

    bridge.handleClientEvent(.commState(.searching))
    bridge.handleClientEvent(.commState(.connected(host: "127.0.0.1")))
    check(!status(bridge).stopGateExempt, "探针会话 + 回环对端 + 非回环手动 IP（自动发现）：不豁免")
    enable(bridge)
    check(!status(bridge).enabled, "自动发现连到回环：仍拒绝使能")

    bridge.setProbeSession(false)
    check(!status(bridge).probeSession && !status(bridge).stopGateExempt, "探针会话关闭：不豁免")
    enable(bridge)
    check(!status(bridge).enabled, "非探针会话：回环机器人也要求全局停机就绪")

    bridge.configure(team: 0, manualIP: "127.0.0.1", protocolKind: 0)
    bridge.setProbeSession(true)
    s = status(bridge)
    check(s.stopGateExempt && s.probeSession && !s.globalStopReady, "探针会话 + 回环手动 IP + 回环对端：豁免")
    enable(bridge)
    check(status(bridge).enabled, "回环探针豁免：使能放行")
    probe.reset()
    bridge.setGlobalStopState(.ready)
    bridge.setGlobalStopState(.permissionRequired)
    check(status(bridge).enabled && probe.count == 0, "豁免内监听状态变化不误失能")

    // 对端换成非回环（异步重配）：豁免立即失效并失能
    bridge.handleClientEvent(.commState(.searching))
    bridge.handleClientEvent(.commState(.connected(host: "10.1.1.2")))
    check(!status(bridge).stopGateExempt && !status(bridge).enabled, "对端不再是回环：豁免失效、失能")
    enable(bridge)
    check(!status(bridge).enabled && status(bridge).enableRefusal == "globalStopUnavailable", "豁免失效后拒绝使能")
}

// MARK: ⑨ 真控制环：看门狗只认前端心跳

private func coreBridgeWatchdogRealLoopTests() {
    let robot = BridgeRobot()
    guard robot.start() else {
        check(false, "桥接回环应答器启动失败（隔离端口 12730 被占用？）——不得静默跳过")
        return
    }
    let clock = ClockBox()
    let (bridge, probe) = makeLoopBridge(now: { clock.now })
    defer { bridge.stop(); robot.stop() }
    bridge.start()
    check(waitBeating(bridge, 0.2) { status(bridge).commState == "connected" }, "回环：已连接")
    // 前端尚未打点：桥接层与后台线程都不代打心跳，看门狗按配置触发
    check(waitUntil(2.0) { status(bridge).watchdogTripped }, "前端未打点：watchdogTripped")
    enable(bridge)
    check(!status(bridge).enabled && status(bridge).enableRefusal == "watchdogUnhealthy", "看门狗触发期间：拒绝使能")

    // 前端 UI 线程打点 → 恢复，但不自动使能
    check(waitBeating(bridge, 1.0) { !status(bridge).watchdogTripped }, "心跳恢复：watchdogRecovered")
    check(!status(bridge).enabled, "看门狗恢复后不自动重新使能")
    check(waitBeating(bridge, 0.5) { status(bridge).canEnable }, "心跳健康：可使能")
    enable(bridge)
    check(status(bridge).enabled, "心跳健康：使能放行")
    check(waitBeating(bridge, 1.0) { robot.sawEnabled }, "机器人收到使能")

    // UI 线程冻结：不再打点，时间越过 heartbeatLimit
    probe.reset()
    clock.advance(0.5)
    check(waitUntil(2.0) { status(bridge).watchdogTripped }, "UI 线程冻结：watchdogTripped")
    check(!status(bridge).enabled, "看门狗触发：桥接层失能")
    check(probe.count > 0, "看门狗触发：补发失能帧（\(probe.all)）")
    Thread.sleep(forTimeInterval: 0.3)
    let first = robot.enabledPackets
    Thread.sleep(forTimeInterval: 0.3)
    check(robot.enabledPackets == first, "看门狗触发后机器人不再收到使能包")

    check(waitBeating(bridge, 1.0) { !status(bridge).watchdogTripped }, "心跳恢复：watchdogRecovered")
    check(!status(bridge).enabled, "恢复后仍是失能态")
    enable(bridge)
    check(status(bridge).enabled, "恢复后显式使能放行")
}

// MARK: ⑩ 真控制环：机器人回传急停当帧失能

private func coreBridgeRemoteEstopLoopTests() {
    let robot = BridgeRobot()
    guard robot.start() else {
        check(false, "桥接回环应答器启动失败（隔离端口 12730 被占用？）——不得静默跳过")
        return
    }
    let (bridge, probe) = makeLoopBridge()
    defer { bridge.stop(); robot.stop() }
    bridge.start()
    check(waitBeating(bridge, 3.0) { status(bridge).commState == "connected" }, "回环：已连接")
    enable(bridge)
    check(status(bridge).enabled, "回环：使能放行")
    check(waitBeating(bridge, 1.0) { robot.sawEnabled }, "机器人收到使能")

    // 机器人侧急停：桥接层在处理该应答帧时即失能，不等前端轮询
    probe.reset()
    let started = Date()
    robot.remoteEstop = true
    var disabledAfter: TimeInterval?
    while Date().timeIntervalSince(started) < 1.0 {
        bridge.heartbeat()
        if !bridge.currentSnapshot.control.enabled {
            disabledAfter = Date().timeIntervalSince(started)
            break
        }
        Thread.sleep(forTimeInterval: 0.005)
    }
    check(disabledAfter != nil, "机器人回传急停：桥接层失能")
    check((disabledAfter ?? 999) < 0.25, "机器人回传急停：不等前端轮询即失能（实际 \(String(format: "%.3f", disabledAfter ?? -1)) s）")
    var s = status(bridge)
    check(s.remoteEstopReported && !s.enabled, "机器人回传急停：如实上报并失能")
    check(probe.all.contains { $0.contains("remote") }, "机器人回传急停：补发失能帧（\(probe.all)）")
    enable(bridge)
    check(!status(bridge).enabled && status(bridge).enableRefusal == "remoteEstop", "机器人仍报告急停：拒绝使能")
    robot.remoteEstop = false
    check(waitBeating(bridge, 1.0) { !status(bridge).remoteEstopReported }, "机器人清除急停后回传")
    enable(bridge)
    check(status(bridge).enabled, "机器人清除急停后可再次使能")

    // Practice 进行中机器人急停：失能并中止
    enable(bridge, false)
    check(bridge.practiceStart(json: #"{"autoTime":5,"teleopTime":5,"delayTime":0}"#), "开始 Practice（无准备延迟）")
    s = status(bridge)
    check(s.practice.active && s.practice.phase == "autonomous" && s.enabled, "Practice 进入 Autonomous 并使能")
    robot.remoteEstop = true
    check(waitBeating(bridge, 1.0) { !status(bridge).practice.active && !status(bridge).enabled }, "机器人回传急停：中止 Practice 并失能")
    check(status(bridge).practice.phase == "finished", "Practice 阶段记为已结束")
    robot.remoteEstop = false
}

// MARK: ⑪ C ABI

private func coreBridgeCABITests() {
    check(String(cString: ds_core_version()) == CoreBridge.version, "ds_core_version 与 CoreBridge.version 一致")
    guard let core = ds_core_new() else { check(false, "ds_core_new 返回空指针"); return }
    defer { ds_core_free(core) }
    check(ds_core_set_global_stop_state(core, state: 0) == 0, "ds_core_set_global_stop_state(ready)")
    check(ds_core_set_global_stop_state(core, state: 99) == -2, "未知全局停机状态返回 -2")
    check(ds_core_set_probe_session(core, enabled: 1) == 0, "ds_core_set_probe_session")
    check(ds_core_trigger_estop(core) == 0, "ds_core_trigger_estop")
    check(ds_core_trigger_disable(core) == 0, "ds_core_trigger_disable")
    check(ds_core_trigger_autonomous_stop(core) == 0, "ds_core_trigger_autonomous_stop")
    check(ds_core_lifecycle_disable(core, reason: 1) == 0, "ds_core_lifecycle_disable(systemSleep)")
    check(ds_core_lifecycle_disable(core, reason: 99) == -2, "未知生命周期原因返回 -2")
    check(ds_core_stop_key(core, key: 99, source: 0, textFocused: 0, commandModified: 0) == -2, "未知停机键返回 -2")
    check(ds_core_stop_key(core, key: 1, source: 7, textFocused: 0, commandModified: 0) == -2, "未知停机键来源返回 -2")
    // 空闲（未使能、无 Practice）时的全局 Space 属于别的应用：忽略
    check(ds_core_stop_key(core, key: 1, source: 1, textFocused: 0, commandModified: 0) == 0, "空闲时全局 Space 返回 0")
    if let json = ds_core_poll_json(core) {
        let text = String(cString: json)
        ds_core_free_string(json)
        check(text.contains("\"estopLatched\":true"), "poll JSON 带 estopLatched")
        check(text.contains("\"globalStopState\":\"ready\""), "poll JSON 带全局停机状态")
    } else {
        check(false, "ds_core_poll_json 返回空指针")
    }
    check(ds_core_set_global_stop_state(nil, state: 0) == -1, "空指针返回 -1")
    check(ds_core_stop_key(nil, key: 1, source: 0, textFocused: 0, commandModified: 0) == -1, "空指针返回 -1")
}

// MARK: ⑫ 回环判定与 Rust is_loopback_target 同真值表（冒烟目标与回环探针豁免只对本机放行）

private func coreBridgeLoopbackHostTests() {
    // 与 app/src-tauri/tests/shell_safety.rs 的 smoke_target_is_locked_to_loopback 是同一张表：改任何一侧都要同步另一侧。
    let accepted = ["127.0.0.1", "127.12.34.56", "127.0.0.127", "127.1.2.3", "::1", "[::1]", "localhost", "LOCALHOST", "Localhost",
                    "[localhost]", "127.0.0.\u{30}"]
    for host in accepted {
        check(CoreBridge.isLoopbackHost(host), "回环地址 \(host.debugDescription) 应被认出")
    }
    let rejected = [
        "", "0.0.0.0", "::", "10.0.0.5", "172.22.11.2", "192.168.1.127",
        // 取值越界与前导零
        "127.0.0.256", "127.999.0.1", "127.001.0.1", "127.000.000.001", "127.0.0.-1", "127.0.0.+1", "127.0.0.1a",
        // 段数不对、缩写、空段、端口
        "127.1", "127.0.0", "127.0.0.1.5", "127..0.1", "127.0.0.", ".127.0.0.1", "127.0.0.1:1110",
        // 主机名后缀与空白
        "127.0.0.1.evil.example", "localhost.evil.example", "localhost.", "localhost.evil", " 127.0.0.1", "127.0.0.1 ", "\t127.0.0.1",
        // IPv4 映射 IPv6 不认（与 Rust 一致），其他 IPv6 更不认
        "::ffff:127.0.0.1", "::ffff:127.evil", "::ffff:10.0.0.5", "fe80::1", "[::]",
        "roborio-254-frc.local",
        // 非 ASCII 数字：Int(...) 认得阿拉伯-印度数字，这里不能认
        "127.0.0.\u{0661}",
    ]
    for host in rejected {
        check(!CoreBridge.isLoopbackHost(host), "\(host.debugDescription) 不是回环地址（探针豁免与冒烟只能指向本机）")
    }
}

// MARK: 入口（由 main.swift 登记）

func runAllCoreBridgeSafetyTests() {
    runTest("coreBridgeEnableGate", coreBridgeEnableGateTests)
    runTest("coreBridgeGateParity", coreBridgeGateParityTests)
    runTest("coreBridgeSixSlotJoysticks", coreBridgeSixSlotJoystickTests)
    runTest("coreBridgePractice", coreBridgePracticeTests)
    runTest("coreBridgeRuntimeLocks", coreBridgeRuntimeLockTests)
    runTest("coreBridgeDisableNotBlocked", coreBridgeDisableNotBlockedTests)
    runTest("coreBridgeLoopbackHost", coreBridgeLoopbackHostTests)
    runTest("coreBridgeStopKeys", coreBridgeStopKeyTests)
    runTest("coreBridgeEstopReset", coreBridgeEstopResetTests)
    runTest("coreBridgeEstopResetLoop", coreBridgeEstopResetLoopTests)
    runTest("coreBridgeLifecycleDisable", coreBridgeLifecycleTests)
    runTest("coreBridgeGlobalStopLoss", coreBridgeGlobalStopLossTests)
    runTest("coreBridgeWatchdogRealLoop", coreBridgeWatchdogRealLoopTests)
    runTest("coreBridgeRemoteEstopLoop", coreBridgeRemoteEstopLoopTests)
    runTest("coreBridgeCABI", coreBridgeCABITests)
    runAllCoreBridgePolishTests()
}
