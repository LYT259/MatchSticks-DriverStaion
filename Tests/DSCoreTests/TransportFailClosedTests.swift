import Foundation
import DSCore

// MARK: 传输层 fail-closed 兜底（红线 3「不单靠上层自觉」）
//
// 场景全部走真实 UDP 控制环 + 可编程 NI 应答器。上层快照故意保持「使能」，证明控制环自己在
// 未建链 / 急停位 / 候选重建 / 看门狗触发这四种情形下不会把 enabled=1 发上线，并且只有观察到
// 上层真正落下 enabled=false 之后，新的明确使能才生效。

/// 可编程 NI 应答器：记录每个控制包的到达时刻与控制字；`silentUntil` 之前不应答（DS 保持未建链）。
private final class FailClosedResponder: @unchecked Sendable {
    struct Sample: Equatable {
        var at: Double   // 秒，相对 boot
        var enabled: Bool
        var estop: Bool
    }

    private let boot = Date()
    let controlPort: UInt16
    private let lock = NSLock()
    private var samplesValue: [Sample] = []
    private var stopFlag = false
    private var seq: UInt16 = 0
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    /// 不应答的截止时刻（秒，相对 boot）；默认立即应答
    var silentUntil = -1.0

    init(controlPort: UInt16) {
        self.controlPort = controlPort
    }

    var sinceBoot: Double { Date().timeIntervalSince(boot) }

    /// 只保留 [from, to) 窗口内的样本
    func samples(_ from: Double, _ to: Double) -> [Sample] {
        lock.lock(); defer { lock.unlock() }
        return samplesValue.filter { $0.at >= from && $0.at < to }
    }

    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        _ = SocketCompat.setNonBlocking(rxSock)
        guard bindChecked(rxSock, port: controlPort, what: "fail-closed 应答器 控制口") else { return false }
        _ = bindChecked(txSock, port: NICodec.udpResponsePort, soft: true, what: "fail-closed 应答器 应答口")
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.01); continue }
            guard let packet = NICodec.decodeControl(Data(buf[0..<n])) else { continue }
            let now = sinceBoot
            lock.lock()
            samplesValue.append(Sample(at: now, enabled: packet.control.enabled, estop: packet.control.estop))
            let silent = now < silentUntil
            lock.unlock()
            if silent { continue }

            seq &+= 1
            var w = ByteWriter()
            w.u16be(seq); w.u8(NICodec.commVersion)
            var status = RobotStatus()
            status.enabled = packet.control.enabled && !packet.control.estop
            status.mode = packet.control.mode
            w.u8(status.raw)
            var trace = RobotTrace(); trace.isRoboRIO = true; trace.disabled = !status.enabled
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

/// 场景时钟与应答器时钟共用同一个 boot：意图函数、心跳注入与样本窗口都在这条时间轴上比较。
private func failClosedScenario(responder: FailClosedResponder, tcpPort: UInt16,
                                heartbeatStale: @escaping (Double) -> Bool,
                                intent: @escaping (Double) -> (enabled: Bool, estop: Bool),
                                actions: [(at: Double, run: (DSClient) -> Void)] = [],
                                duration: Double) -> ClientSink {
    let sink = ClientSink()
    let client = DSClient()
    client.eventHandler = { sink.observe($0) }
    client.heartbeatAge = { heartbeatStale(responder.sinceBoot) ? 1.0 : 0.0 }
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        let i = intent(responder.sinceBoot)
        snap.control.enabled = i.enabled
        snap.control.estop = i.estop
        return snap
    }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = responder.controlPort
        $0.responsePort = UInt16(responder.controlPort + 1)
        $0.tcpPort = tcpPort
    }
    client.start()
    for action in actions {
        let wait = action.at - responder.sinceBoot
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        action.run(client)
    }
    let rest = duration - responder.sinceBoot
    if rest > 0 { Thread.sleep(forTimeInterval: rest) }
    client.stop()
    return sink
}

/// 传输层兜底裁剪的纯函数矩阵：未建链或急停位时，无论上层怎么写，最终控制字都不带使能；
/// 只动使能位，E-Stop / 模式 / FMS 位原样透传。
func transportFailClosedMatrixTests() {
    for connected in [false, true] {
        for enabled in [false, true] {
            for estop in [false, true] {
                var raw = ControlWord()
                raw.enabled = enabled
                raw.estop = estop
                raw.mode = .autonomous
                raw.fmsAttached = true
                let final = DSClient.failClosedControl(raw, connected: connected)
                check(final.enabled == (enabled && connected && !estop),
                      "fail-closed：connected=\(connected) enabled=\(enabled) estop=\(estop) → enabled=\(final.enabled)")
                check(final.estop == estop && final.mode == .autonomous && final.fmsAttached,
                      "fail-closed：只裁剪使能位，其余位原样（connected=\(connected) estop=\(estop)）")
            }
        }
    }
}

func transportFailClosedScenarioTests() {
    // ===== 场景 1：未建链期间，上层快照已是「使能」也不得发出 enabled=1 =====
    let silent = FailClosedResponder(controlPort: 12_460)
    guard silent.start() else {
        check(false, "fail-closed：隔离控制口 12460 启动失败")
        return
    }
    silent.silentUntil = 0.7
    let silentSink = failClosedScenario(responder: silent, tcpPort: 12_461,
                                        heartbeatStale: { _ in false },
                                        intent: { _ in (enabled: true, estop: false) },
                                        duration: 1.8)
    silent.stop()
    let searching = silent.samples(0, 0.6)
    check(!searching.isEmpty && searching.allSatisfy { !$0.enabled },
          "fail-closed：未建链的 \(searching.count) 个控制包全部失能（上层快照为使能）")
    check(silent.samples(0.9, 1.8).contains { $0.enabled },
          "fail-closed：建链后上层使能照常发出")
    check(silentSink.connectedCount >= 1, "fail-closed：场景内真实建链")

    // ===== 场景 2：急停位与使能位绝不共存 =====
    let estop = FailClosedResponder(controlPort: 12_462)
    guard estop.start() else {
        check(false, "fail-closed：隔离控制口 12462 启动失败")
        return
    }
    _ = failClosedScenario(responder: estop, tcpPort: 12_463,
                           heartbeatStale: { _ in false },
                           intent: { t in (enabled: t > 0.3, estop: t > 0.8 && t < 1.6) },
                           duration: 2.4)
    estop.stop()
    let estopAll = estop.samples(0, 3)
    check(!estopAll.contains { $0.enabled && $0.estop },
          "fail-closed：没有任何控制包同时带使能与急停（共 \(estopAll.count) 包）")
    check(estopAll.contains { $0.estop }, "fail-closed：急停位真实上过线")
    check(estopAll.contains { $0.at < 0.8 && $0.enabled } && estopAll.contains { $0.at > 1.7 && $0.enabled },
          "fail-closed：急停窗口前后使能照常")

    // ===== 场景 3：看门狗触发后闩锁，心跳恢复不会自动重新使能 =====
    // 竞态建模：主线程 2.5s 解冻（心跳恢复）后，上层的事件处理稍晚才在 3.0s 落下失能，
    // 3.3s 再明确重新使能。2.5s 恢复到 3.0s 之间原始快照仍是「使能」，线上必须保持失能。
    let watchdog = FailClosedResponder(controlPort: 12_464)
    guard watchdog.start() else {
        check(false, "fail-closed：隔离控制口 12464 启动失败")
        return
    }
    let watchdogSink = failClosedScenario(responder: watchdog, tcpPort: 12_465,
                                          heartbeatStale: { t in t > 1.0 && t < 2.5 },
                                          intent: { t in (enabled: (t > 0.5 && t < 3.0) || t > 3.3, estop: false) },
                                          duration: 4.2)
    watchdog.stop()
    let latched = watchdog.samples(2.7, 2.9)
    check(!latched.isEmpty && latched.allSatisfy { !$0.enabled },
          "fail-closed：看门狗恢复后、上层落失能前，\(latched.count) 个控制包全部失能")
    check(watchdog.samples(3.5, 4.2).contains { $0.enabled },
          "fail-closed：上层明确重新使能后照常发出")
    check(watchdogSink.watchdogTripped >= 1 && watchdogSink.watchdogRecovered >= 1,
          "fail-closed：场景真实触发并恢复看门狗")

    // ===== 场景 3b：上层始终不落失能 → 心跳恢复后也绝不自动重新使能 =====
    let stuck = FailClosedResponder(controlPort: 12_466)
    guard stuck.start() else {
        check(false, "fail-closed：隔离控制口 12466 启动失败")
        return
    }
    _ = failClosedScenario(responder: stuck, tcpPort: 12_467,
                           heartbeatStale: { t in t > 1.0 && t < 2.5 },
                           intent: { t in (enabled: t > 0.5, estop: false) },
                           duration: 3.6)
    stuck.stop()
    let afterRecovery = stuck.samples(2.7, 3.6)
    check(!afterRecovery.isEmpty && afterRecovery.allSatisfy { !$0.enabled },
          "fail-closed：上层快照仍为使能时，心跳恢复后的 \(afterRecovery.count) 个控制包全部失能")

    // ===== 场景 4：候选重建断链后闩锁，重连不会自动重新使能 =====
    let rebuilt = FailClosedResponder(controlPort: 12_468)
    guard rebuilt.start() else {
        check(false, "fail-closed：隔离控制口 12468 启动失败")
        return
    }
    let rebuiltSink = failClosedScenario(responder: rebuilt, tcpPort: 12_469,
                                         heartbeatStale: { _ in false },
                                         intent: { t in (enabled: (t > 0.5 && t < 2.0) || t > 2.3, estop: false) },
                                         actions: [(1.0, { $0.updateConfig { $0.teamNumber = 77 } })],
                                         duration: 3.2)
    rebuilt.stop()
    let relinked = rebuilt.samples(1.2, 1.9)
    check(!relinked.isEmpty && relinked.allSatisfy { !$0.enabled },
          "fail-closed：候选重建重连后、上层落失能前，\(relinked.count) 个控制包全部失能")
    check(rebuiltSink.autoDisabled >= 1 && rebuiltSink.connectedCount >= 2,
          "fail-closed：候选重建真实断链、上报自动失能并重连")
    check(rebuilt.samples(2.5, 3.2).contains { $0.enabled },
          "fail-closed：上层观察失能后明确重新使能照常发出")
}
