// MARK: - #544：UDP 接收路径诊断与「零接收」机制回归
//
// 背景：2026-12-25 真机台架上，DS 从内置模拟器切回队号后 43.56 秒内网卡收到 965 个合法应答、
// 应用层却一个没收到（Issue #544）。根因没有在现场定案；本文件把回环上能确定性验证的部分钉住：
//   - 诊断行开关与间隔的解析；
//   - 合法应答到达后的三个去向（接受 / 来源校验拒绝 / 解码失败）分别进计数，并能从诊断行读出来；
//   - 「同端口具体地址占用」在 macOS 上能稳定复现 #544 的 DS 侧特征（发送正常、内核却把单播投给
//     别的套接字、本套接字一个数据报都收不到），并且被诊断行点名；Linux / Windows 上这种占用绑不上；
//   - 普通网卡目标 ↔ 回环目标多轮往返切换不丢接收（macOS 上 IP_BOUND_IF 来回改，入站照常投递）；
//   - 对端活着但不应答时，失联判定、fail-closed 失能与闩锁照常工作，诊断计数能看出「套接字没数据」。
// 全部走回环与隔离端口（DS 应答口绑 0 由系统分配），不碰 1110 / 1150。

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

private enum UDPProbeReplyMode { case valid, garbage, silent }

/// 可控的机器人替身：控制口绑 0.0.0.0 的临时端口（本机任何地址发来的控制包都收），
/// 按模式回应 / 回垃圾 / 不回；可切换到「从另一个本机地址回」的出口套接字来制造来源校验拒绝。
private final class UDPProbeResponder: @unchecked Sendable {
    private let lock = NSLock()
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var txAlternateSock: Int32 = -1
    private var stopped = false
    private var mode: UDPProbeReplyMode = .valid
    private var useAlternateSource = false
    private var seq: UInt16 = 0
    private var receivedValue: UInt64 = 0
    private var repliedValue: UInt64 = 0
    private(set) var controlPort: UInt16 = 0
    private(set) var alternateSourceBound = false

    /// replySourceIP：给定则在能绑上时另开一个绑在该地址上的出口（绑不上不算失败，alternateSourceBound=false）
    func start(replySourceIP: String?) -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        guard rxSock >= 0, txSock >= 0 else {
            closeSockets()
            return false
        }
        _ = SocketCompat.setNonBlocking(rxSock)
        var any = SocketCompat.anyAddress(port: 0)
        guard SocketCompat.bindSocket(rxSock, &any) == 0, let local = SocketCompat.localAddress(rxSock) else {
            closeSockets()
            return false
        }
        controlPort = SocketCompat.port(of: local)
        if let replySourceIP {
            let fd = SocketCompat.udpSocket()
            if fd >= 0, var address = SocketCompat.address(replySourceIP, port: 0),
               SocketCompat.bindSocket(fd, &address) == 0 {
                txAlternateSock = fd
                alternateSourceBound = true
            } else if fd >= 0 {
                SocketCompat.closeSocket(fd)
            }
        }
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    func setMode(_ next: UDPProbeReplyMode) {
        lock.lock()
        mode = next
        lock.unlock()
    }

    func setAlternateSource(_ enabled: Bool) {
        lock.lock()
        useAlternateSource = enabled
        lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        closeSockets()
    }

    var received: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return receivedValue
    }

    private func closeSockets() {
        for fd in [rxSock, txSock, txAlternateSock] where fd >= 0 {
            SocketCompat.shutdownReadWrite(fd)
            SocketCompat.closeSocket(fd)
        }
        rxSock = -1
        txSock = -1
        txAlternateSock = -1
    }

    private func loop() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            lock.lock()
            let shouldStop = stopped
            let currentMode = mode
            let alternate = useAlternateSource
            lock.unlock()
            if shouldStop { break }

            var source = SocketCompat.emptyAddress()
            let received = SocketCompat.receiveFrom(rxSock, &buffer, buffer.count, &source)
            if received <= 0 {
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            lock.lock()
            receivedValue += 1
            lock.unlock()
            guard NICodec.decodeControl(Data(buffer[0 ..< received])) != nil else { continue }
            switch currentMode {
            case .silent:
                continue
            case .garbage:
                reply(Data([0xDE, 0xAD, 0xBE, 0xEF]), to: source, alternate: alternate)
            case .valid:
                lock.lock()
                seq &+= 1
                let current = seq
                lock.unlock()
                reply(Self.validReply(seq: current), to: source, alternate: alternate)
            }
        }
    }

    private func reply(_ payload: Data, to source: sockaddr_in, alternate: Bool) {
        var destination = source
        let fd = alternate && txAlternateSock >= 0 ? txAlternateSock : txSock
        guard fd >= 0, SocketCompat.sendDatagram(fd, payload, &destination) >= 0 else { return }
        lock.lock()
        repliedValue += 1
        lock.unlock()
    }

    /// 与真机 8 字节裸头应答同布局：seq(2) ver(1) status(1) trace(1) battery(2) tagCount(1)
    static func validReply(seq: UInt16) -> Data {
        var writer = ByteWriter()
        writer.u16be(seq)
        writer.u8(NICodec.commVersion)
        var status = RobotStatus()
        status.enabled = false
        writer.u8(status.raw)
        var trace = RobotTrace()
        trace.isRoboRIO = true
        trace.disabled = true
        writer.u8(trace.raw)
        writer.u16be(0x0C40)
        writer.u8(1)
        return writer.data
    }
}

private final class UDPProbeEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var logLines: [String] = []
    private var states: [DSClient.CommState] = []
    private var autoDisabledReasons: [String] = []
    private var enabledControlOut: UInt64 = 0
    private var controlOut: UInt64 = 0
    /// autoDisabled 事件送达时同步执行的钩子：在控制环线程上、`DSClient` 为这次失联置闩锁之前被调用
    /// （`emit` 是同步直调）。给需要「失联之后上层才做某事」这种确定先后的用例用（#615）。
    /// 写入在测试线程、读取在控制环线程，两边都经这把锁。
    private var autoDisabledHook: (() -> Void)?

    func setAutoDisabledHook(_ hook: @escaping () -> Void) {
        lock.lock()
        autoDisabledHook = hook
        lock.unlock()
    }

    func handle(_ event: DSClient.Event) {
        var hook: (() -> Void)?
        lock.lock()
        switch event {
        case .log(let line): logLines.append(line)
        case .commState(let state): states.append(state)
        case .autoDisabled(let reason):
            autoDisabledReasons.append(reason)
            hook = autoDisabledHook
        default: break
        }
        lock.unlock()
        hook?()
    }

    func record(direction: RecordedDirection, data: Data) {
        guard direction == .controlOut, let packet = NICodec.decodeControl(data) else { return }
        lock.lock()
        controlOut += 1
        if packet.control.enabled { enabledControlOut += 1 }
        lock.unlock()
    }

    var log: [String] {
        lock.lock()
        defer { lock.unlock() }
        return logLines
    }

    var commStates: [DSClient.CommState] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }

    var autoDisabled: [String] {
        lock.lock()
        defer { lock.unlock() }
        return autoDisabledReasons
    }

    var enabledPacketsOnWire: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return enabledControlOut
    }

    var packetsOnWire: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return controlOut
    }

    var stateCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return states.count
    }

    var lastState: DSClient.CommState? {
        lock.lock()
        defer { lock.unlock() }
        return states.last
    }

    /// 自某个下标起是否出现过连到 host 的状态（每轮切换都要看新出现的事件，不看历史）
    func connected(to host: String, since index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states.dropFirst(index).contains(.connected(host: host))
    }
}

private func udpProbeDump(_ events: UDPProbeEvents) {
    // MATCHSTICKS_DRIVER_STAION_UDP_PROBE_DUMP=1：把诊断行原文打到测试输出里，给工程日志 / Issue 留证
    guard ProcessInfo.processInfo.environment["MATCHSTICKS_DRIVER_STAION_UDP_PROBE_DUMP"] == "1" else { return }
    for line in events.log where line.contains("UDP 接收") || line.contains("无法解码应答") {
        print("    | \(line)")
    }
}

private func udpProbeIsConnected(_ state: DSClient.CommState?) -> Bool {
    if case .connected = state { return true }
    return false
}

/// 诊断行里「解码失败 N」的 N（中文行固定按中文断言，见各套件开头的语言设定）；找不到返回 nil
private func udpProbeUndecodableCount(in line: String) -> UInt64? {
    guard let range = line.range(of: "解码失败 ") else { return nil }
    return UInt64(line[range.upperBound...].prefix { $0.isNumber })
}

private final class UDPProbeSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var enabledValue = false

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabledValue }
        set { lock.lock(); enabledValue = newValue; lock.unlock() }
    }
}

private func udpProbeWait(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while Date() < deadline
    return condition()
}

/// 本机一块可用、非回环、非虚拟网卡上的 IPv4（DirectInterface.select 认可的）；没有则 nil。
private func udpProbeNonLoopbackIPv4() -> (ip: String, index: UInt32)? {
    let candidates = DirectInterface.ipv4Candidates()
    for candidate in candidates where candidate.isUp && !candidate.isLoopback && candidate.address != 0 {
        let ip = SocketCompat.ipv4AddressString(candidate.address)
        if let chosen = DirectInterface.select(target: ip, candidates: candidates), chosen.index == candidate.index {
            return (ip, candidate.index)
        }
    }
    return nil
}

/// 一份配好诊断行快间隔的客户端（诊断行 0.6 秒首发、之后每 0.6 秒一行；回环、隔离端口）。
private func udpProbeMakeClient(events: UDPProbeEvents, snapshotBox: UDPProbeSnapshotBox,
                                responder: UDPProbeResponder) -> DSClient {
    let client = DSClient()
    client.eventHandler = { events.handle($0) }
    client.recordSink = { events.record(direction: $0, data: $1) }
    client.snapshotProvider = {
        var snapshot = DSClient.Snapshot()
        snapshot.control.enabled = snapshotBox.enabled
        return snapshot
    }
    client.udpSilenceDiagnostics = .timed(first: 0.6, every: 0.6)
    client.updateConfig {
        $0.manualIP = "127.0.0.1"
        $0.controlPort = responder.controlPort
        $0.responsePort = 0
        $0.tcpPort = 0
        $0.silenceLimit = 0.3
    }
    return client
}

// MARK: 诊断行开关与间隔

func udpSilenceDiagnosticsModeTests() {
    check(DSClient.udpSilenceDiagnosticsMode(nil) == .timed(first: 10, every: 30),
          "未设环境变量：静默诊断默认 10 秒首发、30 秒重复")
    check(DSClient.udpSilenceDiagnosticsMode("0") == .off, "UDP_RX_DIAGNOSTICS=0 关闭静默诊断")
    check(DSClient.udpSilenceDiagnosticsMode(" 0 ") == .off, "UDP_RX_DIAGNOSTICS 两侧空白不影响关闭")
    check(DSClient.udpSilenceDiagnosticsMode("2") == .timed(first: 2, every: 2), "正数 = 首发与重复间隔")
    check(DSClient.udpSilenceDiagnosticsMode("abc") == .timed(first: 10, every: 30), "无法解析的值回落默认")
    check(DSClient.udpSilenceDiagnosticsMode("") == .timed(first: 10, every: 30), "空串回落默认（不等于关闭）")
    check(DSClient.udpSilenceDiagnosticsMode("-3") == .timed(first: 10, every: 30), "负数回落默认")

    // 诊断行两种语言都能按格式串展开（英文用位置参数，参数顺序与中文不同）
    let savedLanguage = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedLanguage) }
    LanguageManager.shared.setMode(.chinese)
    check(tr("UDP 接收诊断：搜索中已连续 %.0f 秒没有收到可用应答（目标 %@，期间已发 %llu 个控制包、套接字收到 %llu 个数据报）",
             5.0, "127.0.0.1", UInt64(250), UInt64(0))
          == "UDP 接收诊断：搜索中已连续 5 秒没有收到可用应答（目标 127.0.0.1，期间已发 250 个控制包、套接字收到 0 个数据报）",
          "静默诊断行中文格式展开")
    check(tr("；累计来源校验拒绝 %llu、解码失败 %llu、接收错误 %llu（最近 errno %d）、发送失败 %llu（最近 errno %d）、接收循环 %llu 拍",
             UInt64(0), UInt64(0), UInt64(0), 0, UInt64(0), 0, UInt64(37))
          == "；累计来源校验拒绝 0、解码失败 0、接收错误 0（最近 errno 0）、发送失败 0（最近 errno 0）、接收循环 37 拍",
          "静默诊断行分段计数中文展开")
    LanguageManager.shared.setMode(.english)
    check(tr("UDP 接收诊断：搜索中已连续 %.0f 秒没有收到可用应答（目标 %@，期间已发 %llu 个控制包、套接字收到 %llu 个数据报）",
             5.0, "127.0.0.1", UInt64(250), UInt64(0))
          == "UDP receive diagnostics: no usable reply for 5 s while searching (target 127.0.0.1, 250 control packets sent and 0 datagrams reached the socket in that time)",
          "静默诊断行英文格式展开")
    check(tr("；同端口具体地址占用：%@（会截走发往该地址的应答）", "127.0.0.1")
          == "; another socket holds 127.0.0.1 on this port (it receives the replies addressed to it)",
          "占用提示英文展开")
}

// MARK: 合法应答到达后的三个去向

func udpReceiveDiagnosticsFilterStagesTests() {
    // 日志行经 tr() 输出；本机默认英文模式下会输出英文，断言中文文案的用例固定中文并恢复
    let savedLanguage = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedLanguage) }
    LanguageManager.shared.setMode(.chinese)
    let external = udpProbeNonLoopbackIPv4()
    let responder = UDPProbeResponder()
    guard responder.start(replySourceIP: external?.ip) else {
        check(false, "接收诊断：替身绑定临时控制口")
        return
    }
    defer { responder.stop() }

    let events = UDPProbeEvents()
    let snapshotBox = UDPProbeSnapshotBox()
    let client = udpProbeMakeClient(events: events, snapshotBox: snapshotBox, responder: responder)
    client.start()
    defer { client.stop() }

    // a. 合法应答：接受、建链，拒绝与解码失败都是 0
    guard udpProbeWait(4.0, { client.udpReceiveDiagnosticsNowForTest.accepted >= 5 }) else {
        check(false, "接收诊断：合法应答被接受并计数（accepted=\(client.udpReceiveDiagnosticsNowForTest.accepted)）")
        return
    }
    let acceptedOnly = client.udpReceiveDiagnosticsNowForTest
    check(acceptedOnly.datagramsSeen == acceptedOnly.accepted, "合法应答：每个数据报都被接受")
    check(acceptedOnly.rejectedBySource == 0 && acceptedOnly.undecodable == 0, "合法应答：没有拒绝也没有解码失败")
    check(acceptedOnly.receiveErrors == 0 && acceptedOnly.sendFailures == 0, "合法应答：收发都没有报错")
    check(acceptedOnly.drainTicks > 0, "接收循环每拍都在推进")
    check(events.log.allSatisfy { !$0.contains("UDP 接收诊断") }, "正常收包时不写静默诊断行")

    // b. 从另一个本机地址回：来源不在允许列表 → 来源校验拒绝（进 datagramsSeen 与 rejectedBySource，不建链）
    if responder.alternateSourceBound {
        responder.setAlternateSource(true)
        let rejectedSeen = udpProbeWait(4.0) {
            client.udpReceiveDiagnosticsNowForTest.rejectedBySource >= 5
        }
        var afterReject = client.udpReceiveDiagnosticsNowForTest
        if rejectedSeen || afterReject.datagramsSeen > acceptedOnly.datagramsSeen {
            check(rejectedSeen, "来源不符的应答计入 rejectedBySource（实际 \(afterReject.rejectedBySource)）")
            check(afterReject.lastRejectedSource == external?.ip, "诊断记下最近被拒来源")
            // 切换前在途的合法应答可能还会进一两个；只看切换稳定之后 accepted 不再涨
            let acceptedWhenRejecting = afterReject.accepted
            let rejectedWhenSampling = afterReject.rejectedBySource
            Thread.sleep(forTimeInterval: 0.3)
            afterReject = client.udpReceiveDiagnosticsNowForTest
            check(afterReject.rejectedBySource >= rejectedWhenSampling + 5, "稳定后持续只收到被拒应答")
            check(afterReject.accepted == acceptedWhenRejecting, "被拒的应答不建链、不计入 accepted")
            check(udpProbeWait(4.0) { events.commStates.contains(.searching) },
                  "只收到被拒应答时按失联回到 searching")
            let line = udpProbeWait(4.0) {
                events.log.contains { $0.contains("UDP 接收诊断") && $0.contains(external?.ip ?? "\u{0}") }
            }
            check(line, "静默诊断行写出被拒条数与被拒来源（区分「收到但被拒」）")
        } else {
            print("  SKIP  本平台不投递「非回环来源 → 回环」的数据报，来源拒绝段未触发（套接字计数 \(afterReject.datagramsSeen)）")
        }
        responder.setAlternateSource(false)
    } else {
        print("  SKIP  本机没有可绑的非回环地址，来源拒绝段未触发")
    }

    // c. 允许来源发垃圾：解码失败（datagramsSeen 与 undecodable 涨，accepted 不动）
    let beforeGarbage = client.udpReceiveDiagnosticsNowForTest
    responder.setMode(.garbage)
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.undecodable >= beforeGarbage.undecodable + 5 },
          "允许来源的垃圾包计入 undecodable")
    check(udpProbeWait(5.0) { events.lastState == .searching },
          "只收到垃圾包时按失联回到 searching")
    // 切换前在途的合法应答可能还会进一两个：失联之后取基线，在稳定窗口里比较。
    // 恢复段的「重新建链」「接收恢复」也靠这一步，不依赖上面的来源拒绝段（Windows 没有接口候选，那一段会跳过）
    Thread.sleep(forTimeInterval: 0.2)
    let garbageStable = client.udpReceiveDiagnosticsNowForTest
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.undecodable >= garbageStable.undecodable + 10 },
          "失联后持续只收到垃圾包")
    let afterGarbage = client.udpReceiveDiagnosticsNowForTest
    check(afterGarbage.accepted == garbageStable.accepted, "垃圾包不建链、不计入 accepted")
    check(afterGarbage.datagramsSeen == garbageStable.datagramsSeen + (afterGarbage.accepted - garbageStable.accepted)
            + (afterGarbage.undecodable - garbageStable.undecodable)
            + (afterGarbage.rejectedBySource - garbageStable.rejectedBySource),
          "datagramsSeen = 接受 + 拒绝 + 解码失败 的增量账")
    check(events.log.contains { $0.contains("无法解码应答") },
          "解码失败仍走既有的「无法解码应答」留痕")
    check(udpProbeWait(5.0) {
        events.log.contains { $0.contains("UDP 接收诊断") && (udpProbeUndecodableCount(in: $0) ?? 0) > 0 }
    }, "静默诊断行写出解码失败条数（区分「收到但解不出」）")

    // d. 恢复合法应答：重新建链，补一行「接收恢复」
    responder.setMode(.valid)
    let statesBeforeRecovery = events.stateCount
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.accepted > garbageStable.accepted },
          "恢复合法应答后重新接受")
    check(udpProbeWait(4.0) { events.connected(to: "127.0.0.1", since: statesBeforeRecovery) },
          "恢复合法应答后重新建链")
    check(events.log.contains { $0.contains("UDP 接收恢复") }, "静默结束补一行接收恢复")
    let final = client.udpReceiveDiagnosticsNowForTest
    check(final.receiveErrors == 0 && final.sendFailures == 0, "整段过程收发都没有报错")
    udpProbeDump(events)
}

// MARK: 同端口具体地址占用（#544 的待证机制）

func udpSpecificAddressHijackTests() {
    // 日志行经 tr() 输出；本机默认英文模式下会输出英文，断言中文文案的用例固定中文并恢复
    let savedLanguage = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedLanguage) }
    LanguageManager.shared.setMode(.chinese)
    let responder = UDPProbeResponder()
    guard responder.start(replySourceIP: nil) else {
        check(false, "具体地址占用：替身绑定临时控制口")
        return
    }
    defer { responder.stop() }

    let events = UDPProbeEvents()
    let snapshotBox = UDPProbeSnapshotBox()
    let client = udpProbeMakeClient(events: events, snapshotBox: snapshotBox, responder: responder)
    client.start()
    defer { client.stop() }
    guard udpProbeWait(4.0, { client.udpReceiveDiagnosticsNowForTest.accepted >= 5 }),
          let port = client.localUDPPortForTest else {
        check(false, "具体地址占用：先连上替身并读到 DS 的实际应答口")
        return
    }

    // 另一个套接字（模拟本机别的进程）带 SO_REUSEADDR 去绑「127.0.0.1:<DS 应答口>」
    let hijack = SocketCompat.udpSocket()
    guard hijack >= 0 else {
        check(false, "具体地址占用：占用套接字创建")
        return
    }
    var hijackOpen = true
    defer { if hijackOpen { SocketCompat.closeSocket(hijack) } }
    _ = SocketCompat.setReuseAddress(hijack)
    var specific = SocketCompat.loopbackAddress(port: port)
    let bound = SocketCompat.bindSocket(hijack, &specific)
    let bindError = SocketCompat.lastError

    #if os(macOS)
    // macOS 的 BSD 语义：通配持有者与具体地址持有者都带 SO_REUSEADDR 就能并存，单播只投给更具体的那个
    check(bound == 0, "macOS：带 SO_REUSEADDR 的套接字能绑到 127.0.0.1:\(port)（通配持有者在场；errno \(bindError)）")
    guard bound == 0 else { return }

    let connectedBefore = client.udpReceiveDiagnosticsNowForTest.accepted
    // #544 的 DS 侧特征：还在发、却一个数据报都收不到 → 失联回 searching
    check(udpProbeWait(4.0) { events.lastState == .searching },
          "具体地址被占后：DS 失联回到 searching")
    // 占用生效前在途的应答可能还会进一个：等失联之后再取基线，在稳定窗口里比较
    Thread.sleep(forTimeInterval: 0.2)
    let before = client.udpReceiveDiagnosticsNowForTest
    check(udpProbeWait(2.0) { client.udpReceiveDiagnosticsNowForTest.drainTicks >= before.drainTicks + 10 },
          "具体地址被占后：接收循环照常推进")
    let silent = client.udpReceiveDiagnosticsNowForTest
    check(silent.datagramsSeen == before.datagramsSeen, "具体地址被占后：套接字一个数据报都收不到")
    check(silent.receiveErrors == 0 && silent.sendFailures == 0, "具体地址被占后：收发调用都不报错")
    check(silent.accepted == before.accepted && before.accepted - connectedBefore < 5,
          "具体地址被占后：没有新应答（失联前只进了 \(before.accepted - connectedBefore) 个在途应答）")
    check(events.packetsOnWire > 0 && events.enabledPacketsOnWire == 0, "具体地址被占后：线上只有失能控制包")

    // 应答确实落到了占用套接字里（内核按「更具体的本地地址」分发）
    var stolen = 0
    var buffer = [UInt8](repeating: 0, count: 256)
    let drainDeadline = Date().addingTimeInterval(1.5)
    while Date() < drainDeadline {
        var source = SocketCompat.emptyAddress()
        if SocketCompat.receiveFrom(hijack, &buffer, buffer.count, &source) > 0 { stolen += 1 }
        Thread.sleep(forTimeInterval: 0.02)
    }
    check(stolen >= 5, "被截走的应答确实进了占用套接字（\(stolen) 个）")

    // 诊断行点名占用者
    check(udpProbeWait(4.0) {
        events.log.contains { $0.contains("UDP 接收诊断") && $0.contains("同端口具体地址占用：127.0.0.1") }
    }, "静默诊断行点名「同端口具体地址占用：127.0.0.1」")
    check(DSClient.udpSpecificAddressHolders(port: port, loopback: true) == ["127.0.0.1"],
          "占用探测（直接调用）报出 127.0.0.1")
    check(DSClient.udpSpecificAddressHolders(port: port, loopback: false).isEmpty,
          "占用探测只看与目标同类的地址，不误报非回环地址")

    // 释放占用 → 同一个套接字、不重建，接收立刻恢复
    SocketCompat.closeSocket(hijack)
    hijackOpen = false
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.accepted > before.accepted },
          "占用释放后同一个套接字恢复接收")
    check(udpProbeWait(4.0) { udpProbeIsConnected(events.lastState) }, "占用释放后重新建链")
    check(events.log.contains { $0.contains("UDP 接收恢复") }, "占用释放后补一行接收恢复")
    check(DSClient.udpSpecificAddressHolders(port: port, loopback: true).isEmpty, "释放后探测报无占用")
    udpProbeDump(events)
    #else
    // Linux：本类的通配套接字不带 SO_REUSEADDR；Windows：独占绑定——别的套接字都绑不上同一端口
    check(bound != 0, "本平台别的套接字绑不上 DS 的应答口（errno \(bindError)），这类占用不成立")
    check(DSClient.udpSpecificAddressHolders(port: port, loopback: true).isEmpty, "本平台占用探测恒报无占用")
    let before = client.udpReceiveDiagnosticsNowForTest
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.accepted >= before.accepted + 5 },
          "占用未成立，DS 的接收不受影响")
    #endif
}

// MARK: 普通网卡目标 ↔ 回环目标：多轮往返切换

func udpTargetRoundTripTests() {
    // 日志行经 tr() 输出；本机默认英文模式下会输出英文，断言中文文案的用例固定中文并恢复
    let savedLanguage = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedLanguage) }
    LanguageManager.shared.setMode(.chinese)
    let external = udpProbeNonLoopbackIPv4()
    guard let external else {
        print("  SKIP  本机没有可用的非回环网卡地址，往返切换段未执行")
        return
    }
    let responder = UDPProbeResponder()
    guard responder.start(replySourceIP: nil) else {
        check(false, "往返切换：替身绑定临时控制口")
        return
    }
    defer { responder.stop() }

    let events = UDPProbeEvents()
    let snapshotBox = UDPProbeSnapshotBox()
    let client = udpProbeMakeClient(events: events, snapshotBox: snapshotBox, responder: responder)
    #if !os(macOS)
    // Linux 的 SO_BINDTOIFINDEX 一旦钉上就解不开，且只收该网卡上来的包——本机回环投递的应答会被挡在外面；
    // Windows 不实现钉绑。往返切换只验证目标切换与重连，钉绑走替身结果，不碰真实套接字。
    client.udpBindProviderForTest = { _, _ in .noMatch }
    #endif
    client.start()
    defer { client.stop() }

    let loopbackIndex = DirectInterface.ipv4Candidates().first { $0.isLoopback }?.index
    let rounds = 10
    var connectedStates = 0
    for round in 0..<rounds {
        let toLoopback = round % 2 == 0
        let target = toLoopback ? "127.0.0.1" : external.ip
        let statesBefore = events.stateCount
        client.updateConfig { $0.manualIP = target }
        // 切目标先发 .searching，新目标应答后才发 .connected(target)——只认切换之后新出现的事件
        guard udpProbeWait(4.0, { events.connected(to: target, since: statesBefore) }) else {
            check(false, "往返切换第 \(round + 1) 轮：切到 \(target) 后建链")
            return
        }
        connectedStates += 1
        #if os(macOS)
        if toLoopback {
            if let loopbackIndex {
                check(client.localUDPBoundInterfaceIndexForTest == loopbackIndex,
                      "往返切换第 \(round + 1) 轮：回环目标钉在 lo0（实际 \(client.localUDPBoundInterfaceIndexForTest.map(String.init) ?? "nil")）")
            }
        } else {
            check(client.localUDPBoundInterfaceIndexForTest == external.index,
                  "往返切换第 \(round + 1) 轮：网卡目标钉在该网卡（实际 \(client.localUDPBoundInterfaceIndexForTest.map(String.init) ?? "nil")）")
        }
        #endif
    }
    check(connectedStates == rounds, "往返切换 \(rounds) 轮全部建链")
    let diagnostics = client.udpReceiveDiagnosticsNowForTest
    check(diagnostics.sendFailures == 0 && diagnostics.receiveErrors == 0,
          "往返切换：收发调用全程不报错（发送失败 \(diagnostics.sendFailures)，接收错误 \(diagnostics.receiveErrors)）")
    check(diagnostics.datagramsSeen >= diagnostics.accepted, "往返切换：账面自洽")
    check(events.log.allSatisfy { !$0.contains("同端口具体地址占用：127.0.0.1（") },
          "往返切换：诊断行没有误报具体地址占用")
}

// MARK: 对端活着但不应答（模拟器进程还在、应答却停了）

func udpResponderSilentTests() {
    // 日志行经 tr() 输出；本机默认英文模式下会输出英文，断言中文文案的用例固定中文并恢复
    let savedLanguage = LanguageManager.shared.mode
    defer { LanguageManager.shared.setMode(savedLanguage) }
    LanguageManager.shared.setMode(.chinese)
    let responder = UDPProbeResponder()
    guard responder.start(replySourceIP: nil) else {
        check(false, "对端不应答：替身绑定临时控制口")
        return
    }
    defer { responder.stop() }

    let events = UDPProbeEvents()
    let snapshotBox = UDPProbeSnapshotBox()
    let client = udpProbeMakeClient(events: events, snapshotBox: snapshotBox, responder: responder)
    client.start()
    defer { client.stop() }
    guard udpProbeWait(4.0, { client.udpReceiveDiagnosticsNowForTest.accepted >= 10 }) else {
        check(false, "对端不应答：先连上替身")
        return
    }
    let acceptedBeforeStop = client.udpReceiveDiagnosticsNowForTest.accepted
    let receivedBeforeStop = responder.received
    // 失联之后上层才请求使能：此后到闩锁解除前，线上一个使能包都不能有。
    // 「失联之后」排成确定的先后——在 autoDisabled 事件送达的那一刻（控制环线程上、同一拍里，
    // 早于 DSClient 置闩锁）同步请求。不能等测试线程看到事件再翻标志：等待是 10 ms 一轮的轮询、
    // 控制环一拍 20 ms，只余几毫秒；runner 一卡就晚半拍，闩锁会先按「上层已是失能」解除，
    // 重新建链后使能包照发（#615）。
    events.setAutoDisabledHook { snapshotBox.enabled = true }
    responder.setMode(.silent)

    check(udpProbeWait(4.0) { events.autoDisabled.contains { $0.contains("communication lost") } },
          "对端不应答：按失联判定发 autoDisabled")
    check(snapshotBox.enabled, "失联事件送达时上层已请求使能（先后与线程调度无关）")
    // 停答前在途的应答可能还会进一个：失联之后再取基线
    Thread.sleep(forTimeInterval: 0.2)
    let before = client.udpReceiveDiagnosticsNowForTest
    check(before.accepted - acceptedBeforeStop < 5, "停答后只进了在途的 \(before.accepted - acceptedBeforeStop) 个应答")
    // 等接收循环确实又跑了 25 拍（约半秒），再在这个窗口里比较各项计数
    let drained = udpProbeWait(2.0) { client.udpReceiveDiagnosticsNowForTest.drainTicks >= before.drainTicks + 25 }
    let silent = client.udpReceiveDiagnosticsNowForTest
    check(drained, "对端不应答：接收循环照常推进（\(silent.drainTicks - before.drainTicks) 拍）")
    check(silent.datagramsSeen == before.datagramsSeen, "对端不应答：套接字确实没有数据报（诊断能分清）")
    check(responder.received >= receivedBeforeStop + 20, "对端不应答：控制包照常发出、对端照常收到")
    check(silent.receiveErrors == 0 && silent.sendFailures == 0, "对端不应答：收发调用不报错")
    check(udpProbeWait(4.0) { events.log.contains { $0.contains("UDP 接收诊断") } },
          "对端不应答：写出静默诊断行")
    let diagnosticLine = events.log.last { $0.contains("UDP 接收诊断") } ?? ""
    check(diagnosticLine.contains("来源校验拒绝 0") && diagnosticLine.contains("解码失败 0"),
          "对端不应答：诊断行显示既没被拒也没有解码失败（是套接字没数据）")
    check(diagnosticLine.contains("同端口具体地址占用：无"), "对端不应答：诊断行显示没有同端口占用")

    // 恢复应答：重新建链，但上层使能请求被闩锁挡住，线上始终没有使能包
    responder.setMode(.valid)
    check(udpProbeWait(4.0) { client.udpReceiveDiagnosticsNowForTest.accepted > before.accepted },
          "恢复应答后重新接收")
    check(udpProbeWait(4.0) { events.log.contains { $0.contains("UDP 接收恢复") } }, "恢复应答后补一行接收恢复")
    Thread.sleep(forTimeInterval: 0.3)
    check(events.enabledPacketsOnWire == 0, "失联后即使上层请求使能，线上也没有使能包（fail-closed + 闩锁）")
    snapshotBox.enabled = false
    Thread.sleep(forTimeInterval: 0.2)
    snapshotBox.enabled = true
    Thread.sleep(forTimeInterval: 0.2)
    check(events.enabledPacketsOnWire > 0, "上层真正落下失能后，闩锁解除，使能恢复下发")
    udpProbeDump(events)
}
