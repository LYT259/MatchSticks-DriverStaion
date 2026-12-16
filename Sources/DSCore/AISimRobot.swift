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

/// 收包线程的停机开关。线程要能反复起停，所以能复位；只用一把锁，三个平台行为一致。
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

    func reset() {
        lock.lock()
        raised = false
        lock.unlock()
    }
}

/// 回环仿真机器人的运行时：UDP 应答、机器人侧 NT4 端点与定步长节拍。
///
/// 线程约定：观测属性随时可读。start() 与 stop() 可以从任意线程调，两者串行：同时调用时先到的做完，后到的才开始。
/// 所以 start() 回来时要么整个起来了，要么抛了错且什么都没留；stop() 回来时节拍已停、UDP 套接字已关、收包线程已退出，
/// NT4 也已经停下。只有 NT4 的监听描述符例外：它由 NT4Server 在另一条线程上关，stop() 刚返回的一瞬间可能还没关完（不到 1 毫秒，#288）。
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
    private let nt4: NT4Server
    private let stateLock = NSLock()
    /// 让 start() 与 stop() 串行，整段起停期间都持有。它只管「起停有没有人在做」，实例里的各个状态仍归 stateLock
    private let lifecycleLock = NSLock()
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

    private let stopped = AISimStopFlag()
    private var socketHolder: AICloseOnce<Int32>?
    private var receiveFinished = NSCondition()
    private var receiving = false
    private var clock: DispatchSourceTimer?
    private let clockQueue = DispatchQueue(label: "matchsticks.driverstaion.ai-sim-clock", qos: .userInitiated)
    private var running = false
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
        nt4 = NT4Server(port: options.ntPort)
        nt4.onValue = { [weak self] name, value in self?.parameterWritten(name, value) }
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

    /// 此刻有没有收包线程还没退出（测试用：stop() 回来之后应是 false）。
    public var isReceivingForTest: Bool {
        receiveFinished.lock()
        defer { receiveFinished.unlock() }
        return receiving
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
        stateLock.lock()
        if running {
            stateLock.unlock()
            throw Failure.alreadyRunning
        }
        running = true
        stateLock.unlock()
        do {
            try startNT4()
            #if DEBUG
            if let hook = hookInsideStartForTest { hook() }
            #endif
            try startUDP()
            if options.startClock { startClockTimer() }
        } catch {
            stopLocked()
            throw error
        }
    }

    private func startNT4() throws {
        nt4.start(loopbackOnly: true)
        let deadline = DispatchTime.now() + .seconds(3)
        var bound: (host: String, port: UInt16)?
        while DispatchTime.now() < deadline {
            if let listing = nt4.listeningEndpoint { bound = listing; break }
            if !nt4.isRunning { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard let bound, bound.host == "127.0.0.1" else {
            nt4.stop()
            throw Failure.nt4
        }
        // 先把主题都登记上：晚来的订阅者靠「订阅时补发公告」看到它们
        for (topic, type) in AISimTuningModel.topicTypes(kind: options.plant) {
            nt4.publish(name: topic, type: type)
        }
        stateLock.lock()
        endpoint = Endpoint(host: "127.0.0.1", controlPort: 0, ntPort: bound.port)
        stateLock.unlock()
    }

    private func startUDP() throws {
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
        socketHolder = holder
        if let existing = endpoint {
            endpoint = Endpoint(host: existing.host, controlPort: port, ntPort: existing.ntPort)
        }
        receiving = true
        #if DEBUG
        liveReceiveThreads += 1
        #endif
        stateLock.unlock()
        stopped.reset()
        Thread.detachNewThread { [weak self] in self?.receiveLoop(holder) }
    }

    /// 停节拍、停 NT4、收套接字。之后可以重新 start()。没在跑时什么都不做。
    /// 有一个 start() 正在进行时，先等它做完，再把它起好的东西收掉。
    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    /// stop() 的本体。调用方持着 lifecycleLock，start() 失败后的收尾也从这里走。
    private func stopLocked() {
        stateLock.lock()
        let wasRunning = running
        running = false
        reportedEnabled = false
        dsControl = ControlWord()
        lastJoysticks = []
        let holder = socketHolder
        let timer = clock
        clock = nil
        socketHolder = nil
        stateLock.unlock()
        guard wasRunning else { return }
        stopped.raise()
        timer?.cancel()
        receiveFinished.lock()
        var waitedMs = 0
        while receiving && waitedMs < 2_000 {
            _ = receiveFinished.wait(until: Date(timeIntervalSinceNow: 0.05))
            waitedMs += 50
        }
        receiveFinished.unlock()
        // 收包线程是在上面归零之后才退出的，手里那包不该留下痕迹；admit 已经拦了一道，这里收尾时再确认一遍
        stateLock.lock()
        reportedEnabled = false
        dsControl = ControlWord()
        lastJoysticks = []
        stateLock.unlock()
        holder?.retireInterrupting()
        nt4.stop()
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    // MARK: 节拍

    private func startClockTimer() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: clockQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.stepOnce() }
        // 先激活，再公布。dispatch source 建出来是挂起的，从没 resume 过就被释放时 libdispatch 会让进程当场终止。
        // 这里调用方持着 lifecycleLock，stop() 进不来：公布出去的定时器一定已经激活，stop() 拿到它时只管 cancel
        timer.resume()
        stateLock.lock()
        clock = timer
        stateLock.unlock()
    }

    /// 走一步：被控对象按当前的控制状态前进一步，算电池，把全部主题值发出去。
    /// 没在跑的时候不走：定时器排在队列里的那一拍会在 stop() 之后才到，被控对象不接着停机那一刻的状态往下动。
    public func stepOnce() {
        #if DEBUG
        if let hook = hookBeforeStepForTest { hook() }
        #endif
        stateLock.lock()
        guard running else { stateLock.unlock(); return }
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
        stateLock.unlock()
        for (topic, value) in values { nt4.set(name: topic, value) }
    }

    // MARK: 收包

    private func parameterWritten(_ topic: String, _ value: NT4Server.NT4Value) {
        #if DEBUG
        if let hook = hookBeforeParameterWriteForTest { hook() }
        #endif
        stateLock.lock()
        _ = model.write(topic: topic, value)
        stateLock.unlock()
    }

    private func receiveLoop(_ holder: AICloseOnce<Int32>) {
        defer {
            receiveFinished.lock()
            receiving = false
            receiveFinished.broadcast()
            receiveFinished.unlock()
            #if DEBUG
            stateLock.lock()
            liveReceiveThreads -= 1
            stateLock.unlock()
            #endif
        }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !stopped.isSet {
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
            let reply = admit(packet, from: source)
            guard !reply.isEmpty else { continue }
            _ = holder.withHandle { SocketCompat.sendDatagram($0, reply, &source) }
        }
    }

    /// 收下一个控制包，更新状态，构造应答。重启静默窗口之类的时间线这里没有：仿真机器人不重启。
    private func admit(_ packet: NICodec.ControlPacket, from source: sockaddr_in) -> Data {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        stateLock.lock()
        // 已经停了：这是收包线程停机前攥在手里的那一包。不入账也不应答，否则会把归零后的使能态和摇杆写回去
        guard running else { stateLock.unlock(); return Data() }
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
