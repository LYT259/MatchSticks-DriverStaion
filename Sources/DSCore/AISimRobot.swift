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

// MARK: - 回环仿真机器人（AI CLI Phase 2，ADR-0023）
//
// 一个只在本机回环上应答的「机器人」：UDP 上按 NI 协议应答 DS 的控制包，机器人侧 NT4 端点上发布被控对象的
// 信号、接收调参参数。被控对象的数学在 AISimPlant，这里只管把它们接到线上。
//
// 安全边界：
// - UDP 与 NT4 都只绑 127.0.0.1；端口默认由系统分配，几次仿真同时跑也不冲突，不碰 1110 / 1150 / 1740 / 5810；
// - 远端急停只能经内核接口置位与清除（宿主的故障注入与测试），AI 在 NT4 上写不到它；
// - 仿真里没有任何执行机构，应答的内容只来自被控对象的数学。
//
// 节拍是定步长的：每 20ms 走一步，与控制环同频。测试可以关掉节拍线程自己推进，得到逐位可复现的曲线。
//
// 运行分轮：每次 start() 是新的一轮，自己带着停机开关、UDP 套接字、节拍定时器、NT4 端点和收包线程的退出标记（AISimRun）。
// 上一轮的线程和回调只认自己那一轮，轮次核对不过就什么都不做。所以 stop() 没等到收包线程退出就返回、同一个实例
// 随后又重启了，上一轮攥着的控制包、排在队列里的节拍、晚到的 NT4 回调都进不了新一轮（#312）。

/// 收包线程的停机开关。一轮运行一个，只升不降：下一轮用的是另一个对象，上一轮残留的线程不会被它放行。
/// 只用一把锁，三个平台行为一致。
private final class AISimStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return raised
    }

    func raise() {
        lock.lock()
        raised = true
        lock.unlock()
    }
}

/// 一轮运行自己持有的全部东西。每次 start() 新建一个，stop() 之后不再复用。
///
/// 轮次隔离全靠对象身份：收包线程、节拍、NT4 回调都攥着自己那一轮的对象，改实例状态之前先核对它还是「当前这一轮」
/// （AISimRobot.currentRun === 自己），核对和写入在同一个 stateLock 临界区里。一轮停掉之后它的对象再也不会成为当前这一轮，
/// 所以晚到的线程和回调什么都改不了，哪怕 stop() 没等到收包线程退出就返回了、同一个实例随后又重启了（#312）。
/// 退出标记也归各自那一轮：旧线程退出时只标记自己那一轮，碰不到新一轮的标记。
private final class AISimRun: @unchecked Sendable {
    /// 这一轮的 NT4 端点。每轮一个新的服务器：旧连接上晚到的回调落回旧服务器，也就落回它自己这一轮的回调
    let server: NT4Server
    let stopped = AISimStopFlag()
    /// 收包线程退没退出。归 receiveFinished 管
    let receiveFinished = NSCondition()
    var receiving = false
    /// 以下两个归 AISimRobot.stateLock 管，只在起停里读写
    var holder: AICloseOnce<Int32>?
    var timer: DispatchSourceTimer?

    init(server: NT4Server) {
        self.server = server
    }
}

/// 回环仿真机器人的运行时：UDP 应答、机器人侧 NT4 端点与定步长节拍。
///
/// 线程约定：观测属性随时可读。start() 与 stop() 可以从任意线程调，两者串行：同时调用时先到的做完，后到的才开始。
/// 所以 start() 回来时要么整个起来了，要么抛了错且什么都没留；stop() 回来时节拍已停、UDP 套接字已关、NT4 已经停下。
/// 收包线程正常情况下也已经退出；它卡住时 stop() 最多等 2 秒，等不到照样返回，那条线程从此改不了任何东西（见 AISimRun）。
/// 只有 NT4 的监听描述符例外：它由 NT4Server 在另一条线程上关，stop() 刚返回的一瞬间可能还没关完（不到 1 毫秒，#288）。
public final class AISimRobot: @unchecked Sendable {
    public struct Options: Sendable {
        public var plant: AISimPlantKind = .pid
        public var seed: UInt64 = 1
        /// 控制通道端口；0 = 系统分配（默认）
        public var controlPort: UInt16 = 0
        /// 机器人侧 NT4 端口；0 = 系统分配（默认）
        public var ntPort: UInt16 = 0
        /// false = 不起节拍线程，由调用方逐步调 stepOnce()（只在 start() 之后、stop() 之前推进）
        public var startClock = true
        public init() {}
    }

    public struct Endpoint: Sendable, Equatable {
        public let host: String
        public let controlPort: UInt16
        public let ntPort: UInt16
    }

    /// 控制包里使能位的每一次跳变：断言「失能帧什么时候到」靠它。
    public struct Edge: Sendable, Equatable {
        /// 宿主开机以来的单调秒数
        public let at: TimeInterval
        public let enabled: Bool
        public let estop: Bool
        public let packetSequence: UInt16
    }

    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case socket
        /// 绑不上回环端口，带 errno。名字不叫 bind：源码守卫按文本找 C 的 bind( 调用，会把它当成绕过了 SocketCompat
        case bindFailure(Int32)
        case address
        case nt4
        case alreadyRunning

        public var description: String {
            switch self {
            case .socket: return "仿真机器人的 UDP 套接字建不出来"
            case .bindFailure(let code): return "仿真机器人绑不上回环端口（errno \(code)）"
            case .address: return "仿真机器人读不回实际监听地址"
            case .nt4: return "仿真机器人的 NT4 端点起不来"
            case .alreadyRunning: return "仿真机器人已经在运行"
            }
        }
    }

    public private(set) var endpoint: Endpoint?
    public let options: Options
    private let stateLock = NSLock()
    /// 让 start() 与 stop() 串行，整段起停期间都持有。它只管「起停有没有人在做」，实例里的各个状态仍归 stateLock
    private let lifecycleLock = NSLock()
    /// 当前这一轮。start() 开头换上新的，stop() 开头摘掉，只在两者里改。实例在跑当且仅当它不是 nil；
    /// 摘掉的那一轮不会再挂回来，所以各处只要核对「还是不是当前这一轮」就能挡住上一轮晚到的线程和回调
    private var currentRun: AISimRun?
    private var model: AISimTuningModel
    private var batteryVolts: Double = 12.6
    private var dsControl = ControlWord()
    private var dsEstopLatched = false
    private var remoteEstopLatched = false
    private var robotCodeRunning = true
    private var responseSequence: UInt16 = 0
    private var requestDateSent = false
    private var packetsReceived: Int64 = 0
    private var enabledPackets: Int64 = 0
    private var lastJoysticks: [JoystickData] = []
    private var edges: [Edge] = []
    private var reportedEnabled = false
    private var lastPacketAt: TimeInterval = 0
    private var firstEnableAt: TimeInterval?
    /// 故障注入：使能满这么多秒之后机器人报告急停；nil 表示不注入
    private var remoteEstopAfter: TimeInterval?

    private let clockQueue = DispatchQueue(label: "matchsticks.driverstaion.ai-sim-clock", qos: .userInitiated)
    #if DEBUG
    private var beforeAdmitHook: (@Sendable () -> Void)?
    private var insideStartHook: (@Sendable () -> Void)?
    private var beforeStepHook: (@Sendable () -> Void)?
    private var beforeParameterWriteHook: (@Sendable () -> Void)?
    private var liveReceiveThreads = 0
    #endif

    private static let maximumEdges = 256

    public init(options: Options = Options()) {
        self.options = options
        model = AISimTuningModel(kind: options.plant, seed: options.seed)
    }

    deinit {
        stop()
    }

    // MARK: 观测（断言用）

    public var packetsSeen: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return packetsReceived
    }

    public var enabledPacketCount: Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return enabledPackets
    }

    /// 截至此刻的使能位跳变。
    public var enableEdges: [Edge] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return edges
    }

    /// 仿真机器人此刻是否处在使能中（按最近收到的控制包与它自己的锁存算）。
    public var isEnabledNow: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return reportedEnabled
    }

    public var isRemoteEstopLatched: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return remoteEstopLatched
    }

    /// 机器人代码最近看到的摇杆（按槽位，未发的槽位是空的）。
    public var joysticks: [JoystickData] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lastJoysticks
    }

    public var currentBatteryVolts: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return batteryVolts
    }

    /// 取一个主题的当前值（走被控对象的参数表，不经网络）。
    public func value(of topic: String) -> NT4Server.NT4Value? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return model.values().first { $0.topic == topic }?.value
    }

    #if DEBUG
    /// 测试钩子：收包线程解码完一个控制包、进 admit 之前被调用，调用时不持 stateLock。
    /// #263 的停机竞态就卡在这一拍上，窗口只有几微秒，黑盒抓不住；测试用它把收包线程停在这里再调 stop()。
    /// 只在调试构建里有。
    public var hookBeforeAdmitForTest: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return beforeAdmitHook
        }
        set {
            stateLock.lock()
            beforeAdmitHook = newValue
            stateLock.unlock()
        }
    }

    /// 测试钩子：start() 走到一半，NT4 端点已经就绪、UDP 套接字还没绑的时候被调用，调用时不持 stateLock。
    /// #268 的起停竞态就落在这一带，黑盒抓不住；测试用它把 start() 停在这里，再从另一个线程调 stop()。
    /// 调用时持着 lifecycleLock：别的线程调 stop() 会等到钩子返回，所以别在钩子自己的线程上调 start() 或 stop()。
    /// 只在调试构建里有。
    public var hookInsideStartForTest: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return insideStartHook
        }
        set {
            stateLock.lock()
            insideStartHook = newValue
            stateLock.unlock()
        }
    }

    /// 测试钩子：每一步节拍的开头、还没拿 stateLock 的时候被调用。定时器排在队列里的那一拍停在 stop() 之后才到时，
    /// 黑盒抓不住；测试用它把某一拍停在这里，再 stop()、start()，最后放行。
    /// 只在调试构建里有。
    public var hookBeforeStepForTest: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return beforeStepHook
        }
        set {
            stateLock.lock()
            beforeStepHook = newValue
            stateLock.unlock()
        }
    }

    /// 测试钩子：NT4 回调带着一个写进来的参数、还没写进模型的时候被调用，调用时不持 stateLock。
    /// 只在调试构建里有。
    public var hookBeforeParameterWriteForTest: (@Sendable () -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return beforeParameterWriteHook
        }
        set {
            stateLock.lock()
            beforeParameterWriteHook = newValue
            stateLock.unlock()
        }
    }

    /// 此刻有没有收包线程还没退出，各轮都算（测试用：stop() 回来之后应是 false。
    /// 上一轮有线程卡住没退出来时 stop() 照样返回，那时是真；那条线程只标记自己那一轮，碰不到新一轮的线程）。
    public var isReceivingForTest: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return liveReceiveThreads > 0
    }

    /// 已经起出来、还没退出的收包线程数，各轮都算（测试用：全部停完之后应是 0）。
    public var liveReceiveThreadCountForTest: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return liveReceiveThreads
    }

    /// 最近入账的那个控制字（测试用：没入过账时是默认值）。
    public var admittedControlForTest: ControlWord {
        stateLock.lock()
        defer { stateLock.unlock() }
        return dsControl
    }
    #endif

    // MARK: 故障注入

    /// 机器人侧急停锁存：之后每个应答包都带着急停位，使能位随之失效。
    public func latchRemoteEstop() {
        stateLock.lock()
        remoteEstopLatched = true
        stateLock.unlock()
    }

    /// 机器人侧解除急停（相当于人在机器人那边复位）。
    public func clearRemoteEstop() {
        stateLock.lock()
        remoteEstopLatched = false
        stateLock.unlock()
    }

    /// 安排一次故障：从第一次使能起满 seconds 秒后机器人报告急停。
    public func injectRemoteEstop(afterEnableSeconds seconds: TimeInterval) {
        stateLock.lock()
        remoteEstopAfter = seconds
        firstEnableAt = nil
        stateLock.unlock()
    }

    // MARK: 生命周期

    /// 绑回环端口、起 NT4 端点与节拍。之后 endpoint 可读。
    /// 已经在跑时抛 alreadyRunning；起不来时先收干净再抛，不留端口和线程。
    public func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let run = try beginRun()
        do {
            try startNT4(run)
            #if DEBUG
            if let hook = hookInsideStartForTest { hook() }
            #endif
            try startUDP(run)
            if options.startClock { startClockTimer(run) }
        } catch {
            stopLocked()
            throw error
        }
    }

    /// 换上新的一轮，它从此是当前这一轮。已经在跑时抛 alreadyRunning，什么都不改。
    private func beginRun() throws -> AISimRun {
        stateLock.lock()
        if currentRun != nil {
            stateLock.unlock()
            throw Failure.alreadyRunning
        }
        let run = AISimRun(server: NT4Server(port: options.ntPort))
        // 回调攥着它自己那一轮：核对不过（上一轮的连接上晚到的）就不收
        run.server.onValue = { [weak self, weak run] name, value in self?.parameterWritten(name, value, from: run) }
        currentRun = run
        stateLock.unlock()
        return run
    }

    private func startNT4(_ run: AISimRun) throws {
        run.server.start(loopbackOnly: true)
        let deadline = DispatchTime.now() + .seconds(3)
        var bound: (host: String, port: UInt16)?
        while DispatchTime.now() < deadline {
            if let listing = run.server.listeningEndpoint { bound = listing; break }
            if !run.server.isRunning { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard let bound, bound.host == "127.0.0.1" else { throw Failure.nt4 }
        // 先把主题都登记上：晚来的订阅者靠「订阅时补发公告」看到它们
        for (topic, type) in AISimTuningModel.topicTypes(kind: options.plant) {
            run.server.publish(name: topic, type: type)
        }
        stateLock.lock()
        endpoint = Endpoint(host: "127.0.0.1", controlPort: 0, ntPort: bound.port)
        stateLock.unlock()
    }

    private func startUDP(_ run: AISimRun) throws {
        let fd = SocketCompat.udpSocket()
        guard fd >= 0 else { throw Failure.socket }
        var closeOnError = true
        defer { if closeOnError { SocketCompat.closeSocket(fd) } }
        guard SocketCompat.setNonBlocking(fd) else { throw Failure.socket }
        var address = SocketCompat.loopbackAddress(port: options.controlPort)
        let bound = SocketCompat.bindSocket(fd, &address)
        guard bound == 0 else { throw Failure.bindFailure(SocketCompat.lastError) }
        guard let actual = SocketCompat.localAddress(fd) else { throw Failure.address }
        let port = SocketCompat.port(of: actual)
        closeOnError = false
        let holder = AICloseOnce<Int32>(fd, interrupt: { SocketCompat.shutdownReadWrite($0) },
                                         release: { SocketCompat.closeSocket($0) })
        stateLock.lock()
        run.holder = holder
        if let existing = endpoint {
            endpoint = Endpoint(host: existing.host, controlPort: port, ntPort: existing.ntPort)
        }
        #if DEBUG
        liveReceiveThreads += 1
        #endif
        stateLock.unlock()
        // 先记下「这一轮的收包线程还没退出」，再起线程：线程还没跑起来的时候 stop() 也要等得到它
        run.receiveFinished.lock()
        run.receiving = true
        run.receiveFinished.unlock()
        Thread.detachNewThread { [weak self] in
            defer {
                // 线程体怎么退出都走到这里，实例已经没了也一样。只标记自己这一轮
                run.receiveFinished.lock()
                run.receiving = false
                run.receiveFinished.broadcast()
                run.receiveFinished.unlock()
                #if DEBUG
                self?.receiverExited()
                #endif
            }
            self?.receiveLoop(run, holder: holder)
        }
    }

    #if DEBUG
    private func receiverExited() {
        stateLock.lock()
        liveReceiveThreads -= 1
        stateLock.unlock()
    }
    #endif

    /// 停节拍、停 NT4、收套接字。之后可以重新 start()。没在跑时什么都不做。
    /// 有一个 start() 正在进行时，先等它做完，再把它起好的东西收掉。
    /// 收包线程卡着不出来时等满 2 秒照样返回：这一轮在函数一开头就摘掉了，那条线程晚点退出来也改不了什么（见 AISimRun）。
    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    /// stop() 的本体。调用方持着 lifecycleLock，start() 失败后的收尾也从这里走。
    private func stopLocked() {
        stateLock.lock()
        // 摘掉当前这一轮。从这一刻起，它那些线程和回调的轮次核对都过不了，实例里的东西它们一样都改不了
        guard let run = currentRun else { stateLock.unlock(); return }
        currentRun = nil
        reportedEnabled = false
        dsControl = ControlWord()
        lastJoysticks = []
        let holder = run.holder
        let timer = run.timer
        stateLock.unlock()
        run.stopped.raise()
        timer?.cancel()
        run.receiveFinished.lock()
        var waitedMs = 0
        while run.receiving && waitedMs < 2_000 {
            _ = run.receiveFinished.wait(until: Date(timeIntervalSinceNow: 0.05))
            waitedMs += 50
        }
        run.receiveFinished.unlock()
        // 收尾时再确认一遍输入是归零的。调用方持着 lifecycleLock，这里不可能已经有新的一轮；真有的话也不去碰它的输入
        stateLock.lock()
        if currentRun == nil {
            reportedEnabled = false
            dsControl = ControlWord()
            lastJoysticks = []
        }
        stateLock.unlock()
        holder?.retireInterrupting()
        run.server.stop()
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentRun != nil
    }

    // MARK: 节拍

    private func startClockTimer(_ run: AISimRun) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: clockQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        // 每一拍都带着自己那一轮：排到 stop() 之后、甚至下一次 start() 之后才执行的那一拍，核对不过就不推进
        timer.setEventHandler { [weak self, weak run] in
            guard let run else { return }
            self?.stepOnce(as: run)
        }
        // 先激活，再公布。dispatch source 建出来是挂起的，从没 resume 过就被释放时 libdispatch 会让进程当场终止。
        // 这里调用方持着 lifecycleLock，stop() 进不来：公布出去的定时器一定已经激活，stop() 拿到它时只管 cancel
        timer.resume()
        stateLock.lock()
        run.timer = timer
        stateLock.unlock()
    }

    /// 走一步：被控对象按当前的控制状态前进一步，算电池，把全部主题值发出去。
    /// 没在跑的时候不走：定时器排在队列里的那一拍会在 stop() 之后才到，被控对象不接着停机那一刻的状态往下动，
    /// 更不动重启之后的那一轮。
    public func stepOnce() {
        stepOnce(as: nil)
    }

    /// run 为 nil 是调用方在当前这一轮上手动推的一步；定时器的那一拍带着自己那一轮，别的轮次在跑时它不走。
    private func stepOnce(as run: AISimRun?) {
        #if DEBUG
        if let hook = hookBeforeStepForTest { hook() }
        #endif
        stateLock.lock()
        guard let current = currentRun, run == nil || run === current else { stateLock.unlock(); return }
        let enabled = reportedEnabled
        let teleop = dsControl.mode == .teleoperated
        let axis0 = Double(lastJoysticks.first?.axes.first ?? 0)
        model.step(enabled: enabled, teleop: teleop, axis0: axis0)
        // 电池：带载压降，仿真里「最小电压」这个指标才有东西可看
        switch model.kind {
        case .pid:
            batteryVolts = 12.6 - 1.8 * abs(model.pid.output) - 0.4 * abs(model.pid.axis)
        case .vision:
            batteryVolts = 12.6 - 0.5 * model.vision.parameters.cpuLoad
        }
        let values = model.values()
        let server = current.server
        stateLock.unlock()
        for (topic, value) in values { server.set(name: topic, value) }
    }

    // MARK: 收包

    private func parameterWritten(_ topic: String, _ value: NT4Server.NT4Value, from run: AISimRun?) {
        #if DEBUG
        if let hook = hookBeforeParameterWriteForTest { hook() }
        #endif
        stateLock.lock()
        // 不是当前这一轮送来的（上一轮的连接上晚到的）：不收
        guard let run, run === currentRun else { stateLock.unlock(); return }
        _ = model.write(topic: topic, value)
        stateLock.unlock()
    }

    private func receiveLoop(_ run: AISimRun, holder: AICloseOnce<Int32>) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !run.stopped.isSet {
            var source = SocketCompat.emptyAddress()
            let capacity = buffer.count
            let count = holder.withHandle { SocketCompat.receiveFrom($0, &buffer, capacity, &source) } ?? -2
            if count == -2 { return }
            if count <= 0 {
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            let datagram = Data(buffer[0..<count])
            guard let packet = NICodec.decodeControl(datagram) else { continue }
            #if DEBUG
            if let hook = hookBeforeAdmitForTest { hook() }
            #endif
            let reply = admit(packet, from: source, run: run)
            guard !reply.isEmpty else { continue }
            _ = holder.withHandle { SocketCompat.sendDatagram($0, reply, &source) }
        }
    }

    /// 收下一个控制包，更新状态，构造应答。重启静默窗口之类的时间线这里没有：仿真机器人不重启。
    private func admit(_ packet: NICodec.ControlPacket, from source: sockaddr_in, run: AISimRun) -> Data {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        stateLock.lock()
        // 不是当前这一轮的收包线程送来的：要么是停机之后才从钩子里回来的那一包，要么是 stop() 没等到它退出、
        // 实例随后又重启了（#312）。不入账也不应答，否则会把上一轮的控制状态写进新一轮
        guard run === currentRun else { stateLock.unlock(); return Data() }
        packetsReceived += 1
        lastPacketAt = now
        dsControl = packet.control
        lastJoysticks = packet.joysticks
        if packet.control.estop, !dsEstopLatched { dsEstopLatched = true }
        let estop = remoteEstopLatched || dsEstopLatched
        let enabled = packet.control.enabled && !estop && robotCodeRunning
        if enabled {
            enabledPackets += 1
            if firstEnableAt == nil { firstEnableAt = now }
            if let after = remoteEstopAfter, let since = firstEnableAt, now - since >= after, !remoteEstopLatched {
                remoteEstopLatched = true
            }
        }
        var trace = RobotTrace()
        trace.hasRobotCode = robotCodeRunning
        trace.isRoboRIO = true
        trace.testMode = packet.control.mode == .test
        trace.autonomousMode = packet.control.mode == .autonomous
        trace.teleopMode = packet.control.mode == .teleoperated
        // 急停是这一包里才置位的：应答里先按急停报，使能位不成立
        let effectiveEstop = remoteEstopLatched || dsEstopLatched
        let effectiveEnabled = enabled && !effectiveEstop
        trace.disabled = !effectiveEnabled
        if effectiveEnabled != reportedEnabled || edges.isEmpty {
            reportedEnabled = effectiveEnabled
            edges.append(Edge(at: now, enabled: effectiveEnabled, estop: effectiveEstop, packetSequence: packet.seq))
            if edges.count > AISimRobot.maximumEdges { edges.removeFirst(edges.count - AISimRobot.maximumEdges) }
        }
        var status = RobotStatus()
        status.estop = effectiveEstop
        status.enabled = effectiveEnabled
        status.mode = packet.control.mode
        responseSequence &+= 1
        let sequence = responseSequence
        let requestDate = !requestDateSent
        requestDateSent = true
        let battery = batteryVolts
        stateLock.unlock()

        let whole = UInt8(clamping: Int(battery))
        let fraction = UInt8(clamping: Int((battery - Double(whole)) * 256))
        var writer = ByteWriter()
        writer.u16be(sequence)
        writer.u8(NICodec.commVersion)
        writer.u8(status.raw)
        writer.u8(trace.raw)
        writer.u16be(UInt16(whole) << 8 | UInt16(fraction))
        writer.u8(requestDate ? 0x01 : 0x00)
        var ram = ByteWriter()
        ram.u32be(190_000_000)
        ram.u32be(2_048_000_000)
        NICodec.appendTag(0x06, ram.data, to: &writer)
        var disk = ByteWriter()
        disk.u32be(1_240_000_000)
        NICodec.appendTag(0x04, disk.data, to: &writer)
        return writer.data
    }
}
