import Foundation
import DSCore

private final class EffectiveControlRecorder: @unchecked Sendable {
    struct Sample {
        let at: Double
        let rawEnabled: Bool
        let effectiveEnabled: Bool
    }

    private let lock = NSLock()
    private let start = Date()
    private var samplesValue: [Sample] = []

    func record(snapshot: DSClient.Snapshot, control: ControlWord) {
        lock.lock()
        samplesValue.append(Sample(at: Date().timeIntervalSince(start),
                                   rawEnabled: snapshot.control.enabled,
                                   effectiveEnabled: control.enabled))
        lock.unlock()
    }

    var samples: [Sample] {
        lock.lock(); defer { lock.unlock() }; return samplesValue
    }
}

private final class FinalControlSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = DSClient.Snapshot()

    var snapshot: DSClient.Snapshot {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class ControlOutPacketBox: @unchecked Sendable {
    private let lock = NSLock()
    private var packetsValue: [Data] = []

    func record(direction: RecordedDirection, packet: Data) {
        guard direction == .controlOut else { return }
        lock.lock(); packetsValue.append(packet); lock.unlock()
    }

    var packets: [Data] {
        lock.lock(); defer { lock.unlock() }; return packetsValue
    }
}

func mrcWatchdogEffectiveControlTests() {
    let server = MRCResponder(controlPort: 12_420)
    server.start()
    defer { server.stop() }

    let recorder = EffectiveControlRecorder()
    // 看门狗触发即上闩锁：上层在冻结期间（1.6s，由 watchdogTripped 事件驱动）落下 enabled=false，
    // 心跳 2.5s 恢复之后到 2.7s 明确重新使能之前，hook 不得再看到使能。
    let sink = runScenarioClient(
        heartbeatStale: { t in t > 1.0 && t < 2.5 },
        intent: { t in (enabled: (t > 0.5 && t < 1.6) || t > 2.7, estop: false) },
        duration: 4.5,
        onClient: { client in
            client.updateConfig {
                $0.controlPort = 12_420
                $0.responsePort = 12_421
                $0.tcpPort = 12_451
            }
            client.tickHook = { snapshot, control in recorder.record(snapshot: snapshot, control: control) }
        },
        protocolKind: .mrc
    )

    let samples = recorder.samples
    let frozen = samples.filter { $0.at > 1.2 && $0.at < 1.5 }
    check(!frozen.isEmpty && frozen.allSatisfy { $0.rawEnabled && !$0.effectiveEnabled },
          "MRC 看门狗：原始快照仍使能时 tickHook 收到最终失能控制字")
    let landed = samples.filter { $0.at > 1.7 && $0.at < 2.3 }
    check(!landed.isEmpty && landed.allSatisfy { !$0.rawEnabled && !$0.effectiveEnabled },
          "MRC 看门狗：上层落下失能后保持失能")
    check(samples.contains { $0.at < 1.0 && $0.effectiveEnabled },
          "MRC 看门狗：冻结前 hook 看到正常使能")
    check(!samples.contains { $0.at > 2.5 && $0.at < 2.7 && $0.effectiveEnabled },
          "MRC 看门狗：心跳恢复本身不会让使能回来")
    check(samples.contains { $0.at > 2.7 && $0.effectiveEnabled },
          "MRC 看门狗：上层明确重新使能后 hook 才再次看到使能")
    check(sink.watchdogTripped >= 1 && sink.watchdogRecovered >= 1,
          "MRC 看门狗：场景真实触发并恢复")
}

func sendDisableNowSynchronousTests() {
    let server = ScenarioServer(controlPort: 12_422)
    guard server.start() else {
        check(false, "sendDisableNow：隔离控制口 12422 启动失败")
        return
    }
    defer { server.stop() }

    let snapshot = FinalControlSnapshotBox()
    var initial = snapshot.snapshot
    initial.control.enabled = true
    snapshot.snapshot = initial
    let events = BindFailureEventBox()
    let packets = ControlOutPacketBox()
    let hooks = EffectiveControlRecorder()
    let client = DSClient()
    client.snapshotProvider = { snapshot.snapshot }
    client.eventHandler = { events.handle($0) }
    client.tickHook = { snap, control in hooks.record(snapshot: snap, control: control) }
    client.recordSink = { packets.record(direction: $0, packet: $1) }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = 12_422
        $0.responsePort = 12_423
        $0.tcpPort = 12_452
        $0.controlPeriod = 1
    }
    client.start()
    defer { client.stop() }
    check(bindFailureWait(2.0) {
        events.states.contains(.connected(host: "127.0.0.1")) && server.sawEnabled
    }, "sendDisableNow：首个长周期 tick 已建链并发出使能；端口 \(String(describing: client.localUDPPortForTest))，事件 \(events.states)，日志 \(events.logs)，服务器包数 \(server.packets)")

    var finalIntent = snapshot.snapshot
    finalIntent.control.estop = true
    finalIntent.control.mode = .autonomous
    finalIntent.alliance = .blue2
    snapshot.snapshot = finalIntent
    let packetsBefore = packets.packets.count
    let hooksBefore = hooks.samples.count
    client.sendDisableNow()

    let finalPackets = Array(packets.packets.dropFirst(packetsBefore))
    check(finalPackets.count == 3, "sendDisableNow：调用返回前同步发出恰好 3 帧")
    let decoded = finalPackets.compactMap { NICodec.decodeControl($0) }
    check(decoded.count == 3 && decoded.allSatisfy {
        !$0.control.enabled && $0.control.estop && $0.control.mode == .autonomous && $0.alliance == .blue2
    }, "sendDisableNow：3 帧都失能并保留 E-Stop、Auto 和 Blue 2")
    let finalHooks = hooks.samples.dropFirst(hooksBefore)
    check(finalHooks.count == 1 && finalHooks.first?.rawEnabled == true
          && finalHooks.first?.effectiveEnabled == false,
          "sendDisableNow：同步向 MRC hook 发布最终失能，不依赖原始使能位")

    client.stop()
    let stoppedPacketCount = packets.packets.count
    client.sendDisableNow()
    check(packets.packets.count == stoppedPacketCount,
          "sendDisableNow：停止后安全无操作，不再发送 UDP")
}

func sendDisableNowLatchTests() {
    let responder = BindFailureResponder(port: 12_424)
    guard responder.start() else {
        check(false, "sendDisableNow latch：隔离控制口 12424 启动失败")
        return
    }
    defer { responder.stop() }

    let snapshot = BindFailureSnapshotBox(true)
    let events = BindFailureEventBox()
    let loIndex = SocketCompat.interfaceIndex(named: SocketCompat.loopbackInterfaceName)
    let script = BindFailureBindScript(.bound(name: SocketCompat.loopbackInterfaceName, index: loIndex))
    let client = DSClient()
    client.snapshotProvider = {
        var snap = DSClient.Snapshot()
        snap.control.enabled = snapshot.enabled
        return snap
    }
    client.eventHandler = { events.handle($0) }
    client.tickHook = { _, control in events.tick(control: control) }
    client.udpBindProviderForTest = { fd, target in script.provider(fd, target) }
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = 12_424
        $0.responsePort = 12_425
        $0.tcpPort = 12_453
    }
    client.start()
    defer { client.stop() }
    check(bindFailureWait(3.0) {
        events.states.contains(.connected(host: "127.0.0.1")) && responder.enabledCount > 0
    }, "sendDisableNow latch：先建立真实使能流")

    client.sendDisableNow()
    Thread.sleep(forTimeInterval: 0.15)
    let enabledAfterDisable = responder.enabledCount
    let ticksAfterDisable = events.tickCount
    // 不靠固定延时：负载高时 0.25s 里可能一个 tick 都没跑完，「持续失能」会因为没有样本而误判
    // （2026-12-06 beta 门禁在负载下挂过这一条）。等闩锁期间真有 tick 跑过，再多留一小段。
    _ = bindFailureWait(2.0) { events.tickCount > ticksAfterDisable }
    Thread.sleep(forTimeInterval: 0.1)
    let latchedTicks = Array(events.tickEnabledHistory.dropFirst(ticksAfterDisable))
    check(responder.enabledCount == enabledAfterDisable,
          "sendDisableNow latch：旧 enabled 快照不会在后续 tick 复活")
    check(!latchedTicks.isEmpty && latchedTicks.allSatisfy { !$0 },
          "sendDisableNow latch：闩锁期间 hook 仍持续发布失能")

    let ticksBeforeFalse = events.tickCount
    snapshot.enabled = false
    check(bindFailureWaitUpperDisabledObserved(ticksBeforeFalse) { events.tickCount },
          "sendDisableNow latch：控制环观察到上层失能")
    snapshot.enabled = true
    check(bindFailureWait(2.0) { responder.enabledCount > enabledAfterDisable },
          "sendDisableNow latch：上层失能后的明确新使能仍可恢复")
}
