import Foundation
import DSCore

// MARK: - #268：仿真机器人起停的生命周期回归
//
// AISimRobot 的 start() 与 stop() 可以从任意线程调。这里钉住三件事：
//   ① 顺序起停：重复启动、重复停止、启动失败、重启，每一步之后实例的状态和端口都对得上；
//   ② 并发起停：两个线程同时调，先到的先生效，两个调用都回来之后不留端口、不留线程；
//   ③ 停在启动途中（仅调试构建，靠钩子）：start() 停在「NT4 端点起来了、UDP 套接字还没绑」那一拍时，另一个线程调 stop()。
//   ④ stop() 等收包线程退出才返回（仅调试构建，靠 #263 的钩子）。
// 只用系统分配的回环端口，不碰 1110 / 1150 / 1740 这些固定端口；每一段等待都有上限。

func runAIIssue268Tests() {
    runTest("aiIssue268SimLifecycleSequential", aiIssue268SequentialTests)
    runTest("aiIssue268SimLifecycleConcurrent", aiIssue268ConcurrentTests)
    #if DEBUG
    runTest("aiIssue268SimLifecycleParkedLeak", aiIssue268ParkedLeakTests)
    runTest("aiIssue268SimLifecycleParkedTimer", aiIssue268ParkedTimerTests)
    runTest("aiIssue268SimLifecycleStopWaitsReceiver", aiIssue268StopWaitsForReceiverTests)
    #endif
}

// MARK: 夹具

private func ai268Now() -> TimeInterval {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
}

private func ai268Wait(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = ai268Now() + timeout
    while !condition(), ai268Now() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    return condition()
}

/// 从别的线程带回一个值。
private final class AI268Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
    var value: Value? { lock.lock(); defer { lock.unlock() }; return stored }
}

/// 几个线程各自往里追加。
private final class AI268List: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

/// 测试自己占着一个回环端口的套接字：判定器自检用它，堵住仿真机器人的控制端口也用它。
private final class AI268PortHolder {
    private let fd: Int32
    private var closed = false
    let port: UInt16

    init?(tcp: Bool) {
        let opened = tcp ? SocketCompat.tcpSocket() : SocketCompat.udpSocket()
        guard opened >= 0 else { return nil }
        var local = SocketCompat.loopbackAddress(port: 0)
        var bound = SocketCompat.bindSocket(opened, &local) == 0
        if bound, tcp { bound = SocketCompat.listenSocket(opened, backlog: 4) == 0 }
        guard bound, let actual = SocketCompat.localAddress(opened) else {
            SocketCompat.closeSocket(opened)
            return nil
        }
        fd = opened
        port = SocketCompat.port(of: actual)
    }

    /// 这个套接字还好好绑在原来的端口上：别人（比如一次启动失败的仿真机器人）没有把它关掉
    var stillHoldsPort: Bool {
        guard !closed, let actual = SocketCompat.localAddress(fd) else { return false }
        return SocketCompat.port(of: actual) == port
    }

    func close() {
        guard !closed else { return }
        closed = true
        SocketCompat.closeSocket(fd)
    }
}

/// 回环上这个端口此刻能不能再绑上。探测用的套接字不设地址复用，仿真机器人的 UDP 套接字也不设，
/// 所以只要它还占着端口，这里就绑不上；NT4 的监听口上别的套接字同样绑不上。
/// 不往 NT4 端口发连接：连一下会在系统里留下一条要过一阵才清掉的连接记录，端口会暂时绑不上。
private func ai268PortIsFree(tcp: Bool, _ port: UInt16) -> Bool {
    guard port > 0 else { return false }
    let fd = tcp ? SocketCompat.tcpSocket() : SocketCompat.udpSocket()
    guard fd >= 0 else { return false }
    defer { SocketCompat.closeSocket(fd) }
    var address = SocketCompat.loopbackAddress(port: port)
    return SocketCompat.bindSocket(fd, &address) == 0
}

/// 判定器自检：有人占着时必须报「占着」，放掉之后必须报「空闲」。
private func ai268DetectorSelfChecks() {
    for tcp in [false, true] {
        let name = tcp ? "TCP" : "UDP"
        guard let holder = AI268PortHolder(tcp: tcp) else {
            check(false, "#268 setup: the \(name) port detector opens a loopback socket")
            continue
        }
        let held = !ai268PortIsFree(tcp: tcp, holder.port)
        holder.close()
        let freed = ai268Wait(timeout: 1) { ai268PortIsFree(tcp: tcp, holder.port) }
        check(held && freed, "#268 setup: the \(name) port detector reports a held port as taken and a released one as free")
    }
}

/// 停机之后两个端口都要放掉。NT4 的监听套接字是在另一条线程上关的，stop() 回来的那一刻偶尔还差一个调度拍，所以留一点余量。
private func ai268PortsReleased(_ ports: AISimRobot.Endpoint) -> Bool {
    ai268Wait(timeout: 1) { ai268PortIsFree(tcp: false, ports.controlPort) && ai268PortIsFree(tcp: true, ports.ntPort) }
}

private func ai268Describe(_ ports: AISimRobot.Endpoint?) -> String {
    ports.map { "\($0.controlPort)/\($0.ntPort)" } ?? "nil"
}

/// 收包线程还在跑吗。只有调试构建看得到，发布构建里是 nil：那一侧的断言只看端口。
private func ai268ReceiverIsUp(_ robot: AISimRobot) -> Bool? {
    #if DEBUG
    return robot.isReceivingForTest
    #else
    return nil
    #endif
}

private func ai268ReceiverNote(_ robot: AISimRobot) -> String {
    #if DEBUG
    return ", receive thread still up \(robot.isReceivingForTest)"
    #else
    return ""
    #endif
}

/// 从另一个回环端口给仿真机器人发控制包。
private final class AI268Sender {
    private let fd: Int32

    init?() {
        let opened = SocketCompat.udpSocket()
        guard opened >= 0 else { return nil }
        var local = SocketCompat.loopbackAddress(port: 0)
        guard SocketCompat.bindSocket(opened, &local) == 0 else {
            SocketCompat.closeSocket(opened)
            return nil
        }
        fd = opened
    }

    deinit { SocketCompat.closeSocket(fd) }

    func send(_ datagram: Data, port: UInt16) {
        var target = SocketCompat.loopbackAddress(port: port)
        _ = SocketCompat.sendDatagram(fd, datagram, &target)
    }
}

/// 一包使能的控制包，带一根顶满的轴。
private let ai268EnablePacket: Data = {
    var control = ControlWord()
    control.enabled = true
    control.mode = .teleoperated
    return NICodec.controlPacket(seq: 7, control: control, request: RequestWord(), alliance: .red1,
                                 joysticks: [JoystickData(axes: [1], buttonCount: 12, buttons: 0x801, povs: [-1])])
}()

/// 跑着的实例应当成立的一切：在跑、两个端口都在它手里、收包线程活着（灌一包使能，它会入账）。返回这一轮的端口。
private func ai268CheckRunning(_ label: String, _ robot: AISimRobot, packet: Bool = true) -> AISimRobot.Endpoint? {
    guard let ports = robot.endpoint, ports.controlPort > 0, ports.ntPort > 0 else {
        check(false, "#268 \(label): a running simulator reports both ports (endpoint \(ai268Describe(robot.endpoint)))")
        return nil
    }
    let udpHeld = !ai268PortIsFree(tcp: false, ports.controlPort)
    let nt4Held = !ai268PortIsFree(tcp: true, ports.ntPort)
    check(robot.isRunning && udpHeld && nt4Held && ai268ReceiverIsUp(robot) != false,
          "#268 \(label): a running simulator holds both ports and keeps its receive thread"
          + " (running \(robot.isRunning), UDP held \(udpHeld), NT4 held \(nt4Held)\(ai268ReceiverNote(robot)))")
    if packet {
        guard let sender = AI268Sender() else {
            check(false, "#268 \(label): the test opens a loopback socket to send a control packet")
            return ports
        }
        sender.send(ai268EnablePacket, port: ports.controlPort)
        let admitted = ai268Wait(timeout: 2) { robot.isEnabledNow && robot.joysticks.count == 1 }
        check(admitted, "#268 \(label): the receive thread admits an enabled control packet"
              + " (enabled \(robot.isEnabledNow), joysticks \(robot.joysticks.count))")
    }
    return ports
}

/// 停机之后应当成立的一切：没在跑、输入归零、收包线程走了、这一轮的两个端口都放掉了。
@discardableResult
private func ai268CheckStopped(_ label: String, _ robot: AISimRobot, ports: AISimRobot.Endpoint?) -> Bool {
    let zeroed = !robot.isRunning && !robot.isEnabledNow && robot.joysticks.isEmpty
    let released = ports.map { ai268PortsReleased($0) } ?? true
    let receiverGone = ai268ReceiverIsUp(robot) != true
    check(zeroed && released && receiverGone,
          "#268 \(label): stopped means not running, input zeroed, ports released and no receive thread left"
          + " (running \(robot.isRunning), enabled \(robot.isEnabledNow), joysticks \(robot.joysticks.count),"
          + " ports \(ai268Describe(ports)) released \(released)\(ai268ReceiverNote(robot)))")
    return zeroed && released && receiverGone
}

/// 视觉被控对象的目标角：每走一步都变，拿它看节拍走没走。
private func ai268Yaw(_ robot: AISimRobot) -> Double {
    switch robot.value(of: AISimTopics.targetYaw) {
    case .double(let number)?: return number
    case .int(let number)?: return Double(number)
    default: return .nan
    }
}

// MARK: ① 顺序起停

private func aiIssue268SequentialTests() {
    ai268DetectorSelfChecks()

    // 没起过的实例：stop() 什么都不做
    let robot = AISimRobot()
    defer { robot.stop() }
    robot.stop()
    check(!robot.isRunning && robot.endpoint == nil, "#268: stop() on a simulator that never started is a no-op")

    // 重复启动：第二个 start() 被拒，在跑的那个原样不动
    do {
        try robot.start()
    } catch {
        check(false, "#268: the simulator starts (\(error))")
        return
    }
    guard let first = ai268CheckRunning("first start", robot) else { return }
    let edgesBefore = robot.enableEdges.count
    do {
        try robot.start()
        check(false, "#268: a second start() on a running simulator is refused")
    } catch AISimRobot.Failure.alreadyRunning {
        check(robot.isRunning && robot.endpoint == first && robot.enableEdges.count == edgesBefore && robot.isEnabledNow,
              "#268: the refused second start() leaves the running simulator untouched")
    } catch {
        check(false, "#268: a second start() fails with alreadyRunning, not \(error)")
    }

    // 重复停止：第二次什么都不改
    robot.stop()
    let edgesAtStop = robot.enableEdges.count
    ai268CheckStopped("first stop", robot, ports: first)
    robot.stop()
    ai268CheckStopped("second stop", robot, ports: first)
    check(robot.enableEdges.count == edgesAtStop, "#268: a repeated stop() adds no enable edge")

    // 刚放掉的两个端口立刻能再绑上。节拍开着：跑的时候被控对象在动，停了就不动
    var reuseOptions = AISimRobot.Options()
    reuseOptions.plant = .vision
    reuseOptions.controlPort = first.controlPort
    reuseOptions.ntPort = first.ntPort
    let reused = AISimRobot(options: reuseOptions)
    defer { reused.stop() }
    do {
        try reused.start()
    } catch {
        check(false, "#268: the ports a stopped simulator held can be bound again at once (\(error))")
        return
    }
    guard reused.endpoint == first, ai268CheckRunning("restart on the same ports", reused, packet: false) != nil else { return }
    let yawAtStart = ai268Yaw(reused)
    let yawMoving = ai268Wait(timeout: 1) { ai268Yaw(reused) != yawAtStart }
    check(yawMoving, "#268: the clock advances the plant while the simulator runs")
    reused.stop()
    let yawStopped = ai268Yaw(reused)
    Thread.sleep(forTimeInterval: 0.08)
    check(ai268Yaw(reused) == yawStopped, "#268: after stop() the clock no longer advances the plant")
    ai268CheckStopped("stop after the restart", reused, ports: first)

    // 启动失败：控制端口先被别人占着，NT4 起来了、UDP 绑不上
    guard let blocker = AI268PortHolder(tcp: false) else {
        check(false, "#268 setup: the test holds a loopback UDP port to block a start()")
        return
    }
    defer { blocker.close() }
    var blockedOptions = AISimRobot.Options()
    blockedOptions.controlPort = blocker.port
    let failing = AISimRobot(options: blockedOptions)
    defer { failing.stop() }
    for attempt in 1...2 {
        do {
            try failing.start()
            check(false, "#268 attempt \(attempt): start() fails while another socket holds the control port")
        } catch AISimRobot.Failure.bindFailure(let code) {
            check(code == SocketCompat.eaddrinuse,
                  "#268 attempt \(attempt): the failure names the port in use (errno \(code))")
        } catch {
            check(false, "#268 attempt \(attempt): the failure is bindFailure, not \(error)")
        }
        if let used = failing.endpoint?.ntPort {
            check(ai268Wait(timeout: 1) { ai268PortIsFree(tcp: true, used) },
                  "#268 attempt \(attempt): the NT4 port a failed start() opened is released (port \(used))")
        }
        check(!failing.isRunning && blocker.stillHoldsPort && ai268ReceiverIsUp(failing) != true,
              "#268 attempt \(attempt): a failed start() leaves the simulator stopped, the foreign socket alone and no receive thread"
              + "\(ai268ReceiverNote(failing))")
    }

    // 端口一放开，同一个实例就能起来
    blocker.close()
    do {
        try failing.start()
    } catch {
        check(false, "#268: after the failed starts the same simulator starts once the port is free (\(error))")
        return
    }
    guard let recovered = ai268CheckRunning("start after the failed ones", failing, packet: false) else { return }
    failing.stop()
    ai268CheckStopped("stop after the recovery", failing, ports: recovered)
}

// MARK: ② 并发起停

private func aiIssue268ConcurrentTests() {
    ai268DetectorSelfChecks()

    // 几个线程同时 start()：恰好一个成功，其余被拒；实例完好
    let robot = AISimRobot()
    defer { robot.stop() }
    let startErrors = AI268List()
    let starts = DispatchGroup()
    for _ in 0..<6 {
        starts.enter()
        Thread.detachNewThread {
            do {
                try robot.start()
                startErrors.append("none")
            } catch {
                startErrors.append("\(error)")
            }
            starts.leave()
        }
    }
    check(starts.wait(timeout: .now() + .seconds(10)) == .success, "#268: six concurrent start() calls all return")
    let outcomes = startErrors.all
    let succeeded = outcomes.filter { $0 == "none" }.count
    let refused = outcomes.filter { $0 == "\(AISimRobot.Failure.alreadyRunning)" }.count
    check(outcomes.count == 6 && succeeded == 1 && refused == 5,
          "#268: concurrent start() calls yield exactly one start and five alreadyRunning refusals (\(outcomes))")
    guard let ports = ai268CheckRunning("after six concurrent starts", robot) else { return }

    // 几个线程同时 stop()：都回来，收到干净
    let stops = DispatchGroup()
    for _ in 0..<6 {
        stops.enter()
        Thread.detachNewThread {
            robot.stop()
            stops.leave()
        }
    }
    check(stops.wait(timeout: .now() + .seconds(10)) == .success, "#268: six concurrent stop() calls all return")
    ai268CheckStopped("after six concurrent stops", robot, ports: ports)

    // 一个线程 start()，主线程隔一会儿 stop()。延迟从零铺到一次 start() 的时长之外（NT4 端点第一次查就在时不到 1ms，
    // 要等一轮时 10ms 上下）；节拍开与关各占一半
    let plan: [(delayUs: Int, clock: Bool)] = [(0, true), (200, false), (600, true), (1_200, false), (3_000, true), (7_000, false),
                                               (9_500, true), (11_000, false), (13_000, true), (30_000, false)]
    var rounds = plan.count
    var failedRounds = 0
    var stopFirst = 0
    var startFirst = 0
    for (index, item) in plan.enumerated() {
        let outcome = aiIssue268OneRace(delayUs: item.delayUs, clock: item.clock,
                                        label: "round \(index), stop after \(item.delayUs)us, clock \(item.clock ? "on" : "off")")
        switch outcome {
        case .failed: failedRounds += 1
        case .stopFirst: stopFirst += 1
        case .startFirst: startFirst += 1
        }
    }
    // 再来四轮，延迟在 0 到 16ms 之间按固定种子取：每一次运行铺的位置都一样
    var seed: UInt64 = 268
    for index in 0..<4 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        let delayUs = Int(aiIssue268Mix(seed) % 16_000)
        seed &+= 0x9E37_79B9_7F4A_7C15
        let clock = aiIssue268Mix(seed) & 1 == 1
        rounds += 1
        let outcome = aiIssue268OneRace(delayUs: delayUs, clock: clock,
                                        label: "seeded round \(index), stop after \(delayUs)us, clock \(clock ? "on" : "off")")
        switch outcome {
        case .failed: failedRounds += 1
        case .stopFirst: stopFirst += 1
        case .startFirst: startFirst += 1
        }
    }
    print("  #268: \(rounds) 轮并发起停里 stop() 排在前面的 \(stopFirst) 轮，start() 排在前面的 \(startFirst) 轮")
    check(failedRounds == 0,
          "#268: every concurrent start()/stop() round leaves a consistent simulator"
          + " (\(failedRounds) of \(rounds) rounds failed; stop() ordered first in \(stopFirst), start() first in \(startFirst))")
}

private func aiIssue268Mix(_ seed: UInt64) -> UInt64 {
    var z = seed
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
}

private enum AI268RaceOutcome { case failed, stopFirst, startFirst }

/// 一轮：线程 A 调 start()，主线程等 delayUs 微秒之后调 stop()，两边都回来之后查实例。
private func aiIssue268OneRace(delayUs: Int, clock: Bool, label: String) -> AI268RaceOutcome {
    var options = AISimRobot.Options()
    options.startClock = clock
    let raced = AISimRobot(options: options)
    defer { raced.stop() }
    let startError = AI268Box<String>()
    let starter = DispatchGroup()
    starter.enter()
    Thread.detachNewThread {
        do {
            try raced.start()
        } catch {
            startError.set("\(error)")
        }
        starter.leave()
    }
    Thread.sleep(forTimeInterval: Double(delayUs) / 1_000_000)
    let stopBegan = ai268Now()
    raced.stop()
    let stopSeconds = ai268Now() - stopBegan
    let startReturned = starter.wait(timeout: .now() + .seconds(10)) == .success
    guard startReturned, startError.value == nil else {
        check(false, "#268 \(label): start() still succeeds whatever stop() does meanwhile"
              + " (returned \(startReturned), error \(startError.value ?? "none"))")
        return .failed
    }
    check(stopSeconds < 10, "#268 \(label): stop() returns within ten seconds (took \(stopSeconds)s)")
    var ports = raced.endpoint
    let outcome: AI268RaceOutcome
    if raced.isRunning {
        // stop() 排在前面：什么都没停，start() 起的那个还在跑。查完由这里停掉
        outcome = .startFirst
        ports = ai268CheckRunning(label, raced, packet: false) ?? ports
        raced.stop()
    } else {
        outcome = .stopFirst
    }
    ai268CheckStopped(label, raced, ports: ports)
    return outcome
}

// MARK: ③ 停在启动途中（仅调试构建）
#if DEBUG

private func aiIssue268ParkedLeakTests() {
    aiIssue268ParkedStartTests(startClock: false)
}

private func aiIssue268ParkedTimerTests() {
    aiIssue268ParkedStartTests(startClock: true)
}

/// 把 start() 停在「NT4 端点起来了、UDP 套接字还没绑」那一拍，再从另一个线程调 stop()。
/// 修前 stop() 不等 start()：手头没有套接字也没有收包线程，它把 NT4 一停就返回。start() 回来之后照常把 UDP 套接字
/// 绑上、收包线程起出来，实例却已经是「没在跑」——端口从此占着、线程退不出来，再调 stop() 也收不掉；
/// 节拍开着的话，起出来的还是一个随即被 cancel、从没 resume 过的定时器，之后释放它时进程崩溃。
private func aiIssue268ParkedStartTests(startClock: Bool) {
    let label = startClock ? "parked start, clock on" : "parked start, clock off"
    var options = AISimRobot.Options()
    options.startClock = startClock
    let parked = AISimRobot(options: options)
    defer { parked.stop() }
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    // 不管从哪条路退出，都先放行停在钩子里的 start()
    defer { release.signal() }
    parked.hookInsideStartForTest = {
        reached.signal()
        _ = release.wait(timeout: .now() + .seconds(10))
    }
    let startError = AI268Box<String>()
    let starter = DispatchGroup()
    starter.enter()
    Thread.detachNewThread {
        do {
            try parked.start()
        } catch {
            startError.set("\(error)")
        }
        starter.leave()
    }
    guard reached.wait(timeout: .now() + .seconds(5)) == .success else {
        check(false, "#268 setup: start() reaches the point where its NT4 endpoint is up")
        return
    }
    let parkedPorts = parked.endpoint
    check(parked.isRunning && (parkedPorts?.ntPort ?? 0) > 0, "#268 setup: with start() parked the simulator counts as running and its NT4 endpoint is up"
          + " (running \(parked.isRunning), ports \(ai268Describe(parkedPorts)))")

    // 另一个线程调 stop()。start() 没回来之前，它不许把实例停掉，也不许自己先返回
    let stopper = DispatchGroup()
    stopper.enter()
    Thread.detachNewThread {
        parked.stop()
        stopper.leave()
    }
    let watchBegan = ai268Now()
    var stoppedEarly = false
    while ai268Now() - watchBegan < 0.15, !stoppedEarly {
        stoppedEarly = !parked.isRunning
        if !stoppedEarly { Thread.sleep(forTimeInterval: 0.002) }
    }
    let returnedEarly = stopper.wait(timeout: .now()) == .success
    check(!stoppedEarly && !returnedEarly && parked.isRunning,
          "#268 \(label): while start() is still inside, a concurrent stop() neither stops the simulator nor returns"
          + " (stopped early \(stoppedEarly), returned early \(returnedEarly))")

    release.signal()
    let startReturned = starter.wait(timeout: .now() + .seconds(10)) == .success
    let stopReturned = stopper.wait(timeout: .now() + .seconds(10)) == .success
    check(startReturned && startError.value == nil,
          "#268 \(label): the parked start() completes successfully once released (returned \(startReturned), error \(startError.value ?? "none"))")
    check(stopReturned, "#268 \(label): the stop() that waited returns once start() is done")
    // start() 是走完的：它绑上的那一对端口都要已经放掉
    ai268CheckStopped(label, parked, ports: parked.endpoint)

    // 之后同一个实例照常能起能停
    parked.hookInsideStartForTest = nil
    do {
        try parked.start()
    } catch {
        check(false, "#268 \(label): the simulator starts again afterwards (\(error))")
        return
    }
    guard let again = ai268CheckRunning("\(label), restart", parked, packet: false) else { return }
    parked.stop()
    ai268CheckStopped("\(label), stop after the restart", parked, ports: again)
}

// MARK: ④ stop() 等收包线程退出（仅调试构建）

/// stop() 一进门就把状态归零，但要等收包线程退出才返回。把收包线程停在「解码完、还没入账」那一拍（#263 留下的钩子），
/// 再从另一个线程调 stop()：状态立刻归零、读状态不卡，收包线程没放行之前 stop() 不许返回。
/// 光看端口测不出这一条：NT4 的收尾本身就要两百多毫秒，收包线程早在这期间自己退了。
private func aiIssue268StopWaitsForReceiverTests() {
    var options = AISimRobot.Options()
    options.startClock = false
    let parked = AISimRobot(options: options)
    defer { parked.stop() }
    let atAdmit = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    // 不管从哪条路退出，都先放行停在钩子里的收包线程
    defer { resume.signal() }
    parked.hookBeforeAdmitForTest = {
        atAdmit.signal()
        _ = resume.wait(timeout: .now() + .seconds(10))
    }
    do {
        try parked.start()
    } catch {
        check(false, "#268 setup: the simulator starts for the parked-receiver check (\(error))")
        return
    }
    guard let ports = parked.endpoint, let sender = AI268Sender() else {
        check(false, "#268 setup: the simulator reports its ports and the test opens a socket")
        return
    }
    sender.send(ai268EnablePacket, port: ports.controlPort)
    guard atAdmit.wait(timeout: .now() + .seconds(5)) == .success else {
        check(false, "#268 setup: the receive thread reaches the gap between decode and admit")
        return
    }
    let stopper = DispatchGroup()
    stopper.enter()
    Thread.detachNewThread {
        parked.stop()
        stopper.leave()
    }
    // 状态先归零，读得出来也不卡
    let zeroed = ai268Wait(timeout: 1) { !parked.isRunning && parked.joysticks.isEmpty }
    // 收包线程还停着，stop() 不许返回。看满 0.8 秒：比 NT4 收尾那两百多毫秒长得多
    let returnedEarly = stopper.wait(timeout: .now() + .milliseconds(800)) == .success
    check(zeroed && !returnedEarly && parked.isReceivingForTest,
          "#268: stop() zeroes the state at once but does not return while the receive thread is still inside"
          + " (zeroed \(zeroed), returned early \(returnedEarly), receive thread still up \(parked.isReceivingForTest))")
    resume.signal()
    check(stopper.wait(timeout: .now() + .seconds(10)) == .success, "#268: stop() returns once the receive thread leaves")
    ai268CheckStopped("stop after the parked receiver", parked, ports: ports)
}
#endif
