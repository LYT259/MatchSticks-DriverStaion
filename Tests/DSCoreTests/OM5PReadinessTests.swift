
// MARK: OM5P 真机就绪回归（2026-10-31 真机日志确立的六个 root cause；engineering-log/2026.10.31.md）
// ① 阻塞 connect 无界且吞 ECONNREFUSED（黑洞链路挂 ~75s；OM5P:80 活着的 RST 被判离线）
// ② radio 选址误用 manualIP + 跨线程读 MainActor 状态
// ③ .local 主机名进发送轮换 → sockaddrFor 只收数字 IP → 每 3 槽一窗整窗空发
// ④ start() 不发初始 .searching → 搜索期 UI 停在 idle
// ⑤ 搜索期坏包静默丢弃 → 真实「零应答」无法区分静默与协议版本漂移
// ⑥ 0x0C 按钮声明数截到 64 但字节数用未截断 n → n>64 时包结构错位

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

// MARK: 回环测试辅具

/// 在 127.0.0.1 绑定临时端口并 listen，返回 (fd, port)
@discardableResult
func loopbackListen(backlog: Int32) -> (fd: Int32, port: UInt16) {
    let fd = SocketCompat.tcpSocket()
    precondition(fd >= 0, "loopbackListen socket 失败 errno \(SocketCompat.lastError)")
    SocketCompat.setReuseAddress(fd)
    var addr = SocketCompat.loopbackAddress(port: 0)
    let bound = SocketCompat.bindSocket(fd, &addr)
    precondition(bound == 0, "loopbackListen bind 失败 errno \(SocketCompat.lastError)")
    precondition(SocketCompat.listenSocket(fd, backlog: backlog) == 0, "loopbackListen listen 失败")
    let port = SocketCompat.localAddress(fd).map { SocketCompat.port(of: $0) } ?? 0
    return (fd, port)
}

/// 回环黑洞：listen(backlog 1) + 一条永不 accept 的连接填满积压 → 后续 SYN 被内核丢弃，
/// connect 永远等不到结果（等价真机「物理拔线/黑洞链路」；阻塞式 connect 会挂到内核
/// 超时——本机回环实测 ~7.8s，真机 en4 实测 ~75s，见 2026-10-31 日志）。
final class LoopbackBlackhole {
    private(set) var listener: Int32 = -1
    private var filler: Int32 = -1
    private(set) var port: UInt16 = 0

    func start() -> Bool {
        #if os(Linux)
        // Linux 的 backlog=1 仍可让第二条回环连接完成；backlog=0 才能在首条滞留连接后丢弃后续 SYN。
        let (lfd, p) = loopbackListen(backlog: 0)
        #else
        let (lfd, p) = loopbackListen(backlog: 1)
        #endif
        listener = lfd
        port = p
        // 首条连接立即完成并滞留在 accept 队列（回环实测：填满后后续 connect 全部悬挂）
        let c = SocketCompat.tcpSocket()
        var addr = SocketCompat.loopbackAddress(port: p)
        let rc = SocketCompat.connectSocket(c, &addr)
        guard rc == 0 else { SocketCompat.closeSocket(c); SocketCompat.closeSocket(lfd); return false }
        filler = c
        return true
    }

    func stop() {
        if filler >= 0 { SocketCompat.closeSocket(filler) }
        if listener >= 0 { SocketCompat.closeSocket(listener) }
        filler = -1
        listener = -1
    }
}

/// 对每个控制包回一条「错误 comm 版本」的 NI 应答（0x02，NI 侧解码必败）——
/// 2026-10-31 真机「43180 条 controlOut / 0 条 responseIn」的反面样本：
/// 若真机出现协议版本漂移，DS 必须留下可读证据而不是静默。
final class GarbageResponder {
    static let garbage = Data([0x00, 0x01, 0x02, 0x00, 0x00, 0x0C, 0x40, 0x00])
    private var rxSock: Int32 = -1
    private var txSock: Int32 = -1
    private var stopFlag = false
    private(set) var replies = 0

    func start() -> Bool {
        rxSock = SocketCompat.udpSocket()
        txSock = SocketCompat.udpSocket()
        _ = SocketCompat.setNonBlocking(rxSock)
        guard bindChecked(rxSock, port: NICodec.udpControlPort, what: "畸形应答器 控制口") else { return false }
        Thread.detachNewThread { [weak self] in self?.loop() }
        return true
    }

    private func loop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !stopFlag {
            var src = SocketCompat.emptyAddress()
            let n = SocketCompat.receiveFrom(rxSock, &buf, buf.count, &src)
            if n <= 0 { Thread.sleep(forTimeInterval: 0.02); continue }
            replies += 1
            _ = SocketCompat.sendDatagram(txSock, Self.garbage, &src)
        }
    }

    func stop() {
        stopFlag = true
        if rxSock >= 0 { SocketCompat.shutdownReadWrite(rxSock); SocketCompat.closeSocket(rxSock) }
        if txSock >= 0 { SocketCompat.closeSocket(txSock) }
    }
}

/// 从控制包里取出（第一个）0x0C 手柄 tag 的载荷
func joystickTagPayload(_ packet: Data) -> Data? {
    var r = ByteReader(packet)
    guard r.remaining >= 6 else { return nil }
    for _ in 0 ..< 6 { _ = r.u8() } // 头部 6 字节（seq/version/control/request/alliance + tag size 前缀）
    guard let size = r.u8(), let id = r.u8(), id == 0x0C, size >= 1,
          let payload = r.bytes(Int(size) - 1) else { return nil }
    return Data(payload)
}

// MARK: ① 有界 connect 分类（真实回环 socket：connected / refused / timedOut / error）

func outcomeTag(_ o: DSClient.TCPConnectOutcome) -> String {
    switch o {
    case .connected: return "connected"
    case .refused: return "refused"
    case .timedOut: return "timedOut"
    case .unreachable: return "unreachable"
    case .error: return "error"
    }
}

func boundedConnectClassificationTests() {
    // connected：监听中
    let live = loopbackListen(backlog: 4)
    defer { SocketCompat.closeSocket(live.fd) }
    var t0 = Date()
    var outcome = DSClient.boundedTCPConnect(to: "127.0.0.1", port: live.port, timeout: 1.0)
    check(outcomeTag(outcome) == "connected", "监听中 → connected（got \(outcomeTag(outcome))）")
    if case .connected(let fd) = outcome {
        check(fd >= 0, "connected 返回可用 fd")
        if SocketCompat.supportsInterfaceBinding {
            check(DirectInterface.boundInterfaceIndex(fd: fd) == SocketCompat.interfaceIndex(named: SocketCompat.loopbackInterfaceName),
                  "TCP 回环连接绑定 \(SocketCompat.loopbackInterfaceName)，直连接入已覆盖 boundedTCPConnect")
        } else {
            check(DirectInterface.boundInterfaceIndex(fd: fd) == nil,
                  "不支持接口钉绑的平台：TCP 回环连接按系统路由（无绑定）")
        }
        SocketCompat.closeSocket(fd)
    }
    check(-t0.timeIntervalSinceNow < 1.0, "connected 快速返回")

    // refused：端口关但主机活（真机 OM5P:80 形态 → RST）
    // Windows 的 TCP 收到 RST 后会先重发 SYN，约 2s 才报 WSAECONNREFUSED；POSIX 立即返回
    //（2026-11-24 首次真实 Windows 运行实测：1s 截止被判成 timedOut，WSAPoll 要到 ~1.8s 后才报 POLLERR）。
    // 截止时间按平台给足——这里验证的是「refused」这一分类本身，不是操作系统的 RST 时延。
    #if os(Windows)
    let refusedTimeout = 5.0
    #else
    let refusedTimeout = 1.0
    #endif
    let dead = loopbackListen(backlog: 4)
    SocketCompat.closeSocket(dead.fd)
    t0 = Date()
    outcome = DSClient.boundedTCPConnect(to: "127.0.0.1", port: dead.port, timeout: refusedTimeout)
    let refusedElapsed = -t0.timeIntervalSinceNow
    #if os(Windows)
    print("windows: refused reported after \(String(format: "%.2f", refusedElapsed))s")
    #endif
    check(outcomeTag(outcome) == "refused", "端口关闭 → refused（ECONNREFUSED 独立分类，got \(outcomeTag(outcome))）")
    check(refusedElapsed < refusedTimeout,
          "refused 在截止时间内返回，不等到超时（\(String(format: "%.2f", refusedElapsed))s）")

    // timedOut：黑洞链路（accept 积压填满 → SYN 被丢）
    #if os(Windows)
    // Winsock 的 backlog 语义与 BSD 不同：accept 队列满时对端直接被拒（RST）而非丢弃 SYN，
    // 无法用同样的手法造出「静默黑洞」。此处仍断言有界性（截止时间内必有结局、绝不悬挂）。
    let hole = LoopbackBlackhole()
    check(hole.start(), "黑洞监听就绪（Windows：退化为被拒链路）")
    defer { hole.stop() }
    t0 = Date()
    outcome = DSClient.boundedTCPConnect(to: "127.0.0.1", port: hole.port, timeout: 0.6)
    let elapsed = -t0.timeIntervalSinceNow
    check(["timedOut", "refused"].contains(outcomeTag(outcome)),
          "Windows：积压满的链路结局为 timedOut/refused 之一（got \(outcomeTag(outcome))）")
    check(elapsed <= 2.5, "截止时间有界（\(String(format: "%.2f", elapsed))s）")
    if case .connected(let fd) = outcome { SocketCompat.closeSocket(fd) }
    #else
    let hole = LoopbackBlackhole()
    check(hole.start(), "黑洞监听就绪")
    defer { hole.stop() }
    t0 = Date()
    outcome = DSClient.boundedTCPConnect(to: "127.0.0.1", port: hole.port, timeout: 0.6)
    check(outcomeTag(outcome) == "timedOut", "黑洞链路 → timedOut（got \(outcomeTag(outcome))）")
    let elapsed = -t0.timeIntervalSinceNow
    check(elapsed >= 0.5 && elapsed <= 2.5,
          "截止时间有界（\(String(format: "%.2f", elapsed))s；阻塞式回环实测 ~7.8s、真机 ~75s）")
    #endif

    // error：非数字 IP（分类而非崩溃/悬挂）
    outcome = DSClient.boundedTCPConnect(to: "roboRIO-2590-FRC.local", port: 1740, timeout: 1.0)
    check(outcomeTag(outcome) == "error", "非数字 IP → error（got \(outcomeTag(outcome))）")
}

/// 有界等待条件成立（RadioProbe 计时器带 1s leeway + utility QoS，
/// 负载下触发会滞后，固定 sleep 会产生时序伪失败）
func waitUntil(_ timeout: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return condition()
}

private func radioWildcardListener() -> (fd: Int32, port: UInt16)? {
    let fd = SocketCompat.tcpSocket()
    guard fd >= 0 else { return nil }
    SocketCompat.setReuseAddress(fd)
    var address = SocketCompat.anyAddress(port: 0)
    guard SocketCompat.bindSocket(fd, &address) == 0,
          SocketCompat.listenSocket(fd, backlog: 2) == 0,
          let local = SocketCompat.localAddress(fd) else {
        SocketCompat.closeSocket(fd)
        return nil
    }
    return (fd, SocketCompat.port(of: local))
}

func radioStrictInterfaceBindingTests() {
    for target in ["127.0.0.1", "127.255.255.254", "::1", "[::1]"] {
        check(DirectInterface.isLoopbackTarget(target), "严格绑定回环豁免：\(target)")
    }
    check(!DirectInterface.isLoopbackTarget("192.0.2.1"), "非回环地址不享受严格绑定豁免")

    let noMatch: (Int32, String) -> DirectInterface.BindResult = { _, _ in .noMatch }
    let loopback = loopbackListen(backlog: 2)
    defer { SocketCompat.closeSocket(loopback.fd) }
    let loopbackOutcome = DSClient.boundedTCPConnect(
        to: "127.0.0.1", port: loopback.port, timeout: 1.0,
        strictInterfaceBinding: true, bindProvider: noMatch)
    if case .connected(let fd) = loopbackOutcome {
        SocketCompat.closeSocket(fd)
    }
    check(outcomeTag(loopbackOutcome) == "connected",
          "严格模式不阻断回环探测（got \(outcomeTag(loopbackOutcome))）")

    #if !os(Windows)
    guard let candidate = DirectInterface.ipv4Candidates().first(where: {
        $0.isUp && !$0.isLoopback && $0.address != 0
    }), let listener = radioWildcardListener() else {
        check(false, "严格绑定回归需要本机非回环 IPv4 与临时监听口")
        return
    }
    defer { SocketCompat.closeSocket(listener.fd) }
    let target = SocketCompat.ipv4AddressString(candidate.address)

    let fallback = DSClient.boundedTCPConnect(
        to: target, port: listener.port, timeout: 1.0,
        strictInterfaceBinding: false, bindProvider: noMatch)
    if case .connected(let fd) = fallback {
        SocketCompat.closeSocket(fd)
    }
    check(outcomeTag(fallback) == "connected",
          "默认 TCP 建链保留系统路由回退（got \(outcomeTag(fallback))）")

    let strict = DSClient.boundedTCPConnect(
        to: target, port: listener.port, timeout: 1.0,
        strictInterfaceBinding: true, bindProvider: noMatch)
    if case .connected(let fd) = strict {
        SocketCompat.closeSocket(fd)
    }
    check(strict == .unreachable,
          "Radio 严格模式遇 .noMatch 直接不可达，不连接系统路由监听（got \(outcomeTag(strict))）")
    #endif
}

// MARK: ① RadioProbe 语义：connected 或 refused = radio 在线；明确不可达立即离线；
// 静默超时要连续 2 次才判离线（#545，状态机的逐拍断言在 RadioProbeStabilityTests）

func radioProbeClassificationTests() {
    // 探测截止按平台给足：Windows 上「被拒」要 ~2s 才由系统报出，截止太短只能看到超时，验证不了 refused → 可达
    #if os(Windows)
    let probeTimeout = 3.0
    let budget = 14.0   // 黑洞要连续超时 2 次，Windows 上是 2 × 3s 再加节拍
    #else
    let probeTimeout = 0.5
    let budget = 8.0
    #endif
    let probe = RadioProbe(configuration: RadioProbe.Configuration(interval: 0.4, timeout: probeTimeout))

    // 1. 黑洞（物理断线等价物）→ 不可达
    // Windows 的 accept 积压一满就对端直接被拒（RST → refused → 可达，2026-11-24 首次真实 Windows 运行实测），
    // 回环积压造不出「静默黑洞」；改用不会被应答的保留地址 192.0.2.1（RFC 5737 TEST-NET-1）：
    // SYN 得不到任何应答 → 超时 / 不可达 → 不可达。
    #if os(Windows)
    probe.hostProvider = { (host: "192.0.2.1", port: 9) }
    check(true, "黑洞就绪（Windows：保留地址 192.0.2.1 得不到应答）")
    #else
    let hole = LoopbackBlackhole()
    check(hole.start(), "黑洞就绪")
    probe.hostProvider = { (host: "127.0.0.1", port: hole.port) }
    #endif
    probe.start()
    check(waitUntil(budget) { probe.probeAttempts >= 2 }, "黑洞阶段探测已运行 ≥2 次")
    check(!probe.isReachable, "黑洞链路（连续超时）→ 不可达")

    // 2. 关闭端口 → RST（真机 OM5P:80 形态）→ 必须仍判可达（假阴性修复）
    #if os(Windows)
    let deadPort = loopbackListen(backlog: 4)
    SocketCompat.closeSocket(deadPort.fd)
    probe.hostProvider = { (host: "127.0.0.1", port: deadPort.port) }
    #else
    hole.stop()
    #endif
    check(waitUntil(budget) { probe.isReachable }, "RST 拒绝 = 主机在线 → 仍可达（OM5P:80 假阴性修复）")

    // 3. 再次黑洞 → 重新判离线（证明上一状态的 true 来自 refused 而非残留）
    #if os(Windows)
    probe.hostProvider = { (host: "192.0.2.1", port: 9) }
    check(true, "黑洞 2 就绪（保留地址）")
    #else
    let hole2 = LoopbackBlackhole()
    check(hole2.start(), "黑洞 2 就绪")
    probe.hostProvider = { (host: "127.0.0.1", port: hole2.port) }
    #endif
    // 换了探测目标会先作废上一状态的 true；这里再确认新目标上的黑洞确实走到「连续超时 → 离线」的判定
    let attemptsBefore = probe.probeAttempts
    check(waitUntil(budget) {
        probe.probeAttempts >= attemptsBefore + 2 && probe.lastVerdict == .offline
    }, "黑洞 2（连续超时）→ 重新不可达（got \(probe.lastVerdict)）")
    check(!probe.isReachable, "黑洞 2 后可达性为 false")

    // 4. 活监听 → connected → 可达
    let live = loopbackListen(backlog: 4)
    defer { SocketCompat.closeSocket(live.fd) }
    probe.hostProvider = { (host: "127.0.0.1", port: live.port) }
    check(waitUntil(budget) { probe.isReachable }, "监听中 → 可达")

    probe.stop()
    probe.waitUntilQueuedWorkCompletes()
    check(probe.probeAttempts >= 4, "探测持续推进（\(probe.probeAttempts) 次）")
    check(!probe.isReachable, "stop() 后可达性回落 false")
}

// MARK: ② radio 自动选址（纯函数）：队号 .1，与 roboRIO manualIP 无关

func radioAutoTargetTests() {
    // 2026-12-25 台架抓包：macOS 对同网段 RST 有一次 ECN SYN-RST 回退，OM5P:80 正常探测 1.001s；再丢一个包，
    // 第 3 个 SYN 的 RST 在 2.0003–2.0030s 才到。旧的 2.0s 截止正好卡在这里，改成 2.5s（#545）。
    check(RadioProbe.Configuration().timeout == 2.5, "默认探测截止 2.5s：盖住单包丢失后的 2.003s（got \(RadioProbe.Configuration().timeout)）")
    check(RadioProbe.Configuration().interval == 2.0, "探测间隔保持 2.0s")
    check(RadioProbe.Configuration().offlineTimeoutStrikes == 2, "连续 2 次静默超时才判离线（got \(RadioProbe.Configuration().offlineTimeoutStrikes)）")

    let sim = RadioProbe.autoTarget(autoSim: true, teamNumber: 11019)
    check(sim?.host == "127.0.0.1", "AUTO_SIM 固定本机模拟器 host（got \(sim?.host ?? "nil")）")
    check(sim?.port == 8080, "AUTO_SIM 用非特权模拟 radio 端口 8080（got \(sim?.port ?? 0)）")

    let normal = RadioProbe.autoTarget(autoSim: false, teamNumber: 11019)
    check(normal?.host == "10.110.19.1", "普通自动 = 队号派生 10.T.E.1（radio 网关，got \(normal?.host ?? "nil")）")
    check(normal?.port == 80, "普通自动端口 80")

    check(RadioProbe.autoTarget(autoSim: false, teamNumber: 2590)?.host == "10.25.90.1", "队号 2590 → 10.25.90.1")
    check(RadioProbe.autoTarget(autoSim: false, teamNumber: 8810)?.host == "10.88.10.1", "队号 8810 → Radio 10.88.10.1")
    check(RadioProbe.autoTarget(autoSim: false, teamNumber: 0) == nil, "队号未设置 → 不探测")
}

func thirdPartyRadioTargetTests() {
    let cudy = RadioProbe.autoTarget(autoSim: false, teamNumber: 0, manualIP: " 192.168.10.1\n")
    check(cudy?.host == "192.168.10.1", "Cudy TR1200 出厂 Radio 地址可独立指定并去除空白（got \(cudy?.host ?? "nil")）")
    check(cudy?.port == 80, "第三方 Radio 默认仍探测 TCP 80")

    let custom = RadioProbe.autoTarget(autoSim: false, teamNumber: 2590, manualIP: "192.168.10.1")
    check(custom?.host == "192.168.10.1", "手动 Radio 地址优先于队号派生地址（got \(custom?.host ?? "nil")）")
    check(RadioProbe.autoTarget(autoSim: false, teamNumber: 2590, manualIP: "192.168.10") == nil,
          "损坏的手动 Radio 地址不得回退队号地址造成误报")
    check(RadioProbe.autoTarget(autoSim: false, teamNumber: 2590, manualIP: "  ")?.host == "10.25.90.1",
          "空白手动 Radio 地址保留原队号自动选址")
    check(RadioProbe.autoTarget(autoSim: true, teamNumber: 2590, manualIP: "192.168.10.1")?.host == "127.0.0.1",
          "AUTO_SIM 始终使用本机模拟 Radio，不受持久化手动地址影响")
}

func cudyTutorialRadioTargetTests() {
    let radio = RadioProbe.autoTarget(autoSim: false, teamNumber: 1023, manualIP: nil)
    check(radio?.host == "10.10.23.1" && radio?.port == 80,
          "Cudy 教程队号 1023 自动探测 Radio 10.10.23.1:80（got \(radio?.host ?? "nil")）")
    let candidates = DSClient.sendCandidates(manualIP: nil, teamNumber: 1023)
    check(candidates.contains("10.10.23.2"),
          "Cudy 教程 IP/MAC binding 的 roboRIO 地址 10.10.23.2 在自动候选内（got \(candidates)）")
    check(candidates.contains("172.22.11.2"), "USB 候选仍保留")
}

// MARK: ③ 发送候选：只收数字 IP；.local 仅作 mDNS 解析输入

func sendCandidatesTests() {
    let auto = DSClient.sendCandidates(manualIP: nil, teamNumber: 2590)
    check(auto.contains("10.25.90.2"), "队号派生 .2 在列")
    check(auto.contains("172.22.11.2"), "USB 候选在列")
    check(!auto.contains { $0.hasSuffix(".local") },
          "自动模式发送候选不含 .local（sockaddrFor 只收数字 IP，.local 槽位 = 整窗空发，got \(auto)）")

    let manual = DSClient.sendCandidates(manualIP: "10.110.19.2", teamNumber: 11019)
    check(manual == ["10.110.19.2"], "手动模式只发 manualIP（got \(manual)）")
    check(DSClient.sendCandidates(manualIP: nil, teamNumber: 8810).contains("10.88.10.2"), "队号 8810 → roboRIO 10.88.10.2")

    let noTeam = DSClient.sendCandidates(manualIP: nil, teamNumber: 0)
    check(noTeam == ["172.22.11.2"], "无队号只保留 USB 候选（got \(noTeam)）")
    check(!noTeam.contains { $0.hasSuffix(".local") }, "无队号也不含 .local")
}

func manualResponseSourceTests() {
    check(!DSClient.shouldAcceptResponse(srcIP: "10.110.19.2", connectedHost: nil, manualIP: "127.0.0.1"),
          "手动 127.0.0.1 时忽略真实 roboRIO 的其他地址，避免仿真误连")
    check(DSClient.shouldAcceptResponse(srcIP: "127.0.0.1", connectedHost: nil, manualIP: "127.0.0.1"),
          "手动指定地址本身可接受")
    check(DSClient.shouldAcceptResponse(srcIP: "10.110.19.2", connectedHost: nil, manualIP: nil),
          "自动发现允许合法新来源")
    check(!DSClient.shouldAcceptResponse(srcIP: "10.110.19.2", connectedHost: "127.0.0.1", manualIP: nil),
          "已连接后拒绝其他主机")
    check(!DSClient.shouldAcceptResponse(srcIP: "10.110.19.2", connectedHost: nil, manualIP: nil,
                                          allowedHosts: ["10.88.10.2", "172.22.11.2"]),
          "切到 8810 后忽略旧 11019 机器人的残留应答")
    check(DSClient.shouldAcceptResponse(srcIP: "10.88.10.2", connectedHost: nil, manualIP: nil,
                                        allowedHosts: ["10.88.10.2", "172.22.11.2"]),
          "自动发现接受新候选内的主机")
}

func sendRotationTests() {
    let rotation = DSClient.sendRotation(
        staticCandidates: ["10.25.90.2", "172.22.11.2"],
        resolvedMDNS: ["10.25.90.2", "10.25.90.201", "10.25.90.201"])
    check(rotation == ["10.25.90.2", "172.22.11.2", "10.25.90.201"],
          "轮换合并去重：静态优先 + mDNS 解析结果唯一（got \(rotation)）")
    check(!rotation.contains { $0.hasSuffix(".local") }, "轮换内无 .local")
}

// MARK: ④ start() 即刻宣告搜索态

func startEmitsSearchingTest() {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var states: [DSClient.CommState] = []
        func add(_ s: DSClient.CommState) { lock.lock(); states.append(s); lock.unlock() }
    }
    let box = Box()
    let client = DSClient()
    client.eventHandler = { event in
        if case .commState(let s) = event { box.add(s) }
    }
    client.updateConfig { $0.manualIP = "127.0.0.1" }
    client.start()
    Thread.sleep(forTimeInterval: 0.4)
    check(client.localUDPPortForTest == NICodec.udpResponsePort,
          "roboRIO 2.0 真机应答固定发往 1150，UDP 本地端口不得再随机分配")
    if SocketCompat.supportsInterfaceBinding {
        check(client.localUDPBoundInterfaceIndexForTest == SocketCompat.interfaceIndex(named: SocketCompat.loopbackInterfaceName),
              "DSClient UDP 回环目标实际绑定 \(SocketCompat.loopbackInterfaceName)")
    } else {
        check(client.localUDPBoundInterfaceIndexForTest == nil,
              "不支持接口钉绑的平台：DSClient UDP 按系统路由")
    }
    client.stop()

    box.lock.lock(); defer { box.lock.unlock() }
    check(!box.states.isEmpty, "无应答场景 start() 后也应收到 commState 事件（got \(box.states.count) 条）")
    check(box.states.first == .searching, "首条 commState = .searching（UI 搜索期不闲置）")
}

// MARK: ⑤ 搜索期坏包：留痕（按源限流）、不建链、不录制

func malformedResponseLoggingTests() {
    let responder = GarbageResponder()
    check(responder.start(), "畸形应答器启动")
    defer { responder.stop() }

    final class Sink: @unchecked Sendable {
        let lock = NSLock()
        var logs: [String] = []
        var connected = 0
        var recordedResponseIn = 0
    }
    let sink = Sink()
    let client = DSClient()
    client.eventHandler = { event in
        sink.lock.lock(); defer { sink.lock.unlock() }
        switch event {
        case .commState(.connected): sink.connected += 1
        case .log(let line): sink.logs.append(line)
        default: break
        }
    }
    client.recordSink = { dir, _ in
        sink.lock.lock(); defer { sink.lock.unlock() }
        if case .responseIn = dir { sink.recordedResponseIn += 1 }
    }
    client.updateConfig { $0.manualIP = "127.0.0.1" }
    client.start()
    Thread.sleep(forTimeInterval: 1.5)
    client.stop()

    sink.lock.lock(); defer { sink.lock.unlock() }
    let malformed = sink.logs.filter { $0.contains("无法解码") || $0.contains("Undecodable reply") }
    check(sink.connected == 0, "错误版本应答绝不建链（connected \(sink.connected) 次）")
    check(sink.recordedResponseIn == 0, "坏包不写入录制流（.dsrec 方向/schema 不变）")
    check(responder.replies >= 12, "收到足量控制包并回以坏应答（\(responder.replies) 条，慢速环境按 8Hz 下限）")
    check(!malformed.isEmpty, "坏应答留下可读证据（可甄别协议版本漂移）")
    check(malformed.count <= 2,
          "按源限流：整窗突发只落 ≤2 条日志（实际 \(malformed.count)，逐包刷屏会 ≈\(responder.replies) 条）")
    if let line = malformed.first {
        check(line.contains("127.0.0.1"), "证据含来源 IP")
        check(line.contains("8 字节") || line.contains("8 bytes"), "证据含字节数")
        check(line.contains("00010200000c4000"), "证据含前缀 hex（00010200000c4000）")
    }
}

// MARK: ⑥ 0x0C 按钮：字节数按声明数（截断后）计算

func joystickButtonClampTests() {
    // n=100：声明 64，字节必须 8（旧实现按未截断 n 写 13 字节 → 对端按 64 读 8 字节后
    // 把第 9 个按钮字节误当 POV 计数）
    let js100 = JoystickData(axes: [0.5], buttonCount: 100, buttons: UInt64.max, povs: [90])
    let packet100 = NICodec.controlPacket(seq: 1, control: ControlWord(), request: RequestWord(),
                                          alliance: .red1, joysticks: [js100])
    guard let payload = joystickTagPayload(packet100) else {
        check(false, "0x0C tag 存在")
        return
    }
    check(payload.count == 1 + 1 + 1 + 8 + 1 + 2,
          "n=100 tag 载荷长度 = 轴1 + 轴值 + 声明64 + 按钮8字节 + POV数1 + POV2（got \(payload.count)）")
    var tr = ByteReader(payload)
    _ = tr.u8(); _ = tr.i8()
    check(tr.u8() == 64, "声明按钮数截断到 64")

    let decoded100 = NICodec.decodeControl(packet100)
    check(decoded100 != nil, "n=100 包可完整解码")
    check(decoded100?.joysticks.first?.buttons == .max, "64 位按钮位图全保留")
    check(decoded100?.joysticks.first?.povs == [90], "POV 不被按钮多余字节挤占（n>64 回归）")

    // n=65 边界：声明 64 → 字节 8（旧实现 9）
    let js65 = JoystickData(axes: [], buttonCount: 65, buttons: 0, povs: [])
    let packet65 = NICodec.controlPacket(seq: 1, control: ControlWord(), request: RequestWord(),
                                         alliance: .red1, joysticks: [js65])
    if let p65 = joystickTagPayload(packet65) {
        check(p65.count == 1 + 1 + 8 + 1, "n=65 字节数按截断后声明数计（got \(p65.count)，旧实现 12）")
    } else {
        check(false, "n=65 的 0x0C tag 存在")
    }

    // n=64 / n=0 边界不变
    let js64 = JoystickData(axes: [], buttonCount: 64, buttons: 0, povs: [])
    let packet64 = NICodec.controlPacket(seq: 1, control: ControlWord(), request: RequestWord(),
                                         alliance: .red1, joysticks: [js64])
    if let p64 = joystickTagPayload(packet64) {
        check(p64.count == 1 + 1 + 8 + 1, "n=64 边界 8 字节（got \(p64.count)）")
    } else {
        check(false, "n=64 的 0x0C tag 存在")
    }
    let js0 = JoystickData(axes: [], buttonCount: 0, buttons: 0, povs: [])
    let packet0 = NICodec.controlPacket(seq: 1, control: ControlWord(), request: RequestWord(),
                                        alliance: .red1, joysticks: [js0])
    if let p0 = joystickTagPayload(packet0) {
        check(p0.count == 1 + 1 + 0 + 1, "n=0 边界 0 字节（got \(p0.count)）")
    } else {
        check(false, "n=0 的 0x0C tag 存在")
    }
}

// MARK: 注册

func runAllOM5PReadinessTests() {
    runTest("boundedConnectClassification", boundedConnectClassificationTests)
    runTest("radioStrictInterfaceBinding", radioStrictInterfaceBindingTests)
    runTest("radioProbeClassification", radioProbeClassificationTests)
    runTest("radioAutoTarget", radioAutoTargetTests)
    runTest("thirdPartyRadioTarget", thirdPartyRadioTargetTests)
    runTest("cudyTutorialRadioTarget", cudyTutorialRadioTargetTests)
    runTest("sendCandidatesNoHostname", sendCandidatesTests)
    runTest("manualResponseSource", manualResponseSourceTests)
    runTest("sendRotationUnique", sendRotationTests)
    runTest("startEmitsSearching", startEmitsSearchingTest)
    runTest("malformedResponseLogging", malformedResponseLoggingTests)
    runTest("joystickButtonClamp", joystickButtonClampTests)
}
