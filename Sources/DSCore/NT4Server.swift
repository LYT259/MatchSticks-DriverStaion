import Foundation

// MARK: - NT4 Server（DS 侧，端口 6767；MrcComm/SystemCore 以 WebSocket 客户端反连）
//
// 传输：BSD 套接字（经 SocketCompat 薄层，macOS/Linux/Windows 同源）+ 手写 WebSocket（HTTP Upgrade 握手 + RFC6455 帧编解码）。
// 不用 NWListener——macOS 27.0 beta 上 NWListener（含纯 TCP/UDP）start 即 EINVAL
//（系统 beta 缺陷，2026-09-16 独立探针复现）；BSD 路径已被本项目 UDP/TCP 测试充分验证。
//
// 线协议（2027 FirstDriverStation alpha 3 语义，经 robot_sim.py 交叉核对）：
//   - 子协议 "v4.1.networktables.first.wpi.edu"
//   - 文本帧：JSON **数组**，元素 {method, params}：
//       publish {name, pubuid, type, properties} / subscribe {topics:[前缀], subuid, options}
//       announce（server→client）params: {name, id, type, pubuid?, properties}
//   - 二进制帧：msgpack 数组 [pubuid或topic_id, timestamp_us, type_id, value]（可拼接）
//   - type_id：0 bool / 1 double / 2 int / 3 float / 4 string / 5 raw(protobuf)

/// 套接字描述符的唯一持有者。对这个描述符的系统调用一律经 withSocket：标记关闭之后不再开始新的调用，
/// close(2) 只等该描述符上进行中的调用全部返回才执行，而且只执行一次。号被系统分给别的套接字后，旧代码碰不到它。
///
/// 关闭分三步，别混在一起（#288）：
/// 1. 开始关闭（`isClosed`）：不再开始新的调用。进行中的调用还在跑，描述符还开着；
/// 2. 认领 close（`closeClaimed`）：进行中的调用都返回了，某一个线程拿到了执行 close 的权柄。从认领到交还，
///    除了它的那一次 close，谁都不对这个编号做系统调用——close 随时可能已经执行完，编号会被系统分给别人；
/// 3. 实际交还（`isReleased`）：close 的系统调用已经返回。
/// 带等待的关闭（stop() 走的那种）等到的是第 3 步，不是「有人认领了」。它回来时描述符一定已经关了，除非还有
/// 进行中的调用等满了排空上限仍没回来——那种情况 close 由那个调用回来时负责，isReleased 如实仍是假。
/// 公开仅供行为测试（NT4CloseOnceTests 用注入的 shutdown / close 把并发钉在确定的次序上）；运行时只由 `NT4Server` 使用。
public final class CloseOnce: @unchecked Sendable {
    let fd: Int32
    private let condition = NSCondition()
    /// 让阻塞在描述符上的调用立刻返回（shutdown），不动描述符本身
    private let interrupt: (Int32) -> Void
    /// 真正的关闭（close / closesocket）
    private let release: (Int32) -> Void
    /// 第 1 步：已经开始关闭
    private var closed = false
    private var didShutdown = false
    private var inFlight = 0
    /// 第 2 步：有线程认领了 close，系统调用可能正在执行
    private var closeClaimed = false
    /// 第 3 步：close 已经执行完，编号已经回到系统手里
    private var released = false
    /// stop() 等进行中调用返回的上限；超过就交给最后一个返回的调用去 close。
    /// close 被认领之后等它执行完，另给同样的上限。默认 0.5 秒（#288）；测试可注入更大上限隔开调度抖动，默认不变
    private static let defaultDrainTimeout: TimeInterval = 0.5
    private let drainTimeout: TimeInterval

    public init(_ fd: Int32,
                interrupt: @escaping (Int32) -> Void = SocketCompat.shutdownReadWrite,
                release: @escaping (Int32) -> Void = SocketCompat.closeSocket,
                drainTimeout: TimeInterval = 0.5) {
        self.fd = fd
        self.interrupt = interrupt
        self.release = release
        self.drainTimeout = drainTimeout.isFinite && drainTimeout > 0 ? drainTimeout : Self.defaultDrainTimeout
    }

    @discardableResult
    public func withSocket<T>(_ body: (Int32) -> T) -> T? {
        condition.lock()
        if closed || released { condition.unlock(); return nil }
        inFlight += 1
        condition.unlock()
        let result = body(fd)
        condition.lock()
        inFlight -= 1
        // 关闭之后最后一个返回的调用负责 close：先在锁内认领，再到锁外执行
        let claim = closed && inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
        return result
    }

    public func close() { retire(shutdown: false) }

    public func shutdownAndClose() { retire(shutdown: true) }

    /// 调用线程不能等的时候用：标记关闭并 shutdown（阻塞中的调用立刻返回），有进行中的调用就把 close
    /// 交给最后返回的那一个，没有就当场关。任何情况下都立刻返回
    public func shutdownWithoutWaiting() { retire(shutdown: true, drain: false) }

    /// 已经开始关闭：之后不再开始新的调用。描述符可能还开着，进行中的调用可能还在跑
    public var isClosed: Bool {
        condition.lock(); defer { condition.unlock() }
        return closed
    }

    /// 描述符是否已经真正关掉：close 的系统调用已经返回。编号从这一刻起可能已经分给了别的套接字
    public var isReleased: Bool {
        condition.lock(); defer { condition.unlock() }
        return released
    }

    /// 幂等。带等待的那种回来时描述符已经交还，除非还有进行中的调用等满了排空上限仍没回来（close 由那个调用负责）；
    /// 上一次没等到头的进行中调用，这一次接着等。已经交还的句柄不再碰描述符
    private func retire(shutdown: Bool, drain: Bool = true) {
        condition.lock()
        if released { condition.unlock(); return }
        closed = true
        // 先 shutdown：阻塞在 accept / recv / send 上的调用才会立刻返回，下面的等待才有界。
        // 持锁执行，而且只在还没人认领 close 时执行：认领之后那个线程随时可能关掉描述符，编号会被系统分给别人
        if shutdown && !didShutdown && !closeClaimed {
            didShutdown = true
            interrupt(fd)
        }
        if drain {
            var deadline = Date().addingTimeInterval(drainTimeout)
            // 等进行中的调用返回；最后一个返回的会认领 close、去执行
            while inFlight > 0 && !released && Date() < deadline { _ = condition.wait(until: deadline) }
            // close 已被认领、正在别的线程上执行：等到它返回。这只是一次系统调用的时间，另给同样的上限
            deadline = Date().addingTimeInterval(drainTimeout)
            while closeClaimed && !released && Date() < deadline { _ = condition.wait(until: deadline) }
        }
        let claim = inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
    }

    /// 交还描述符：close 在锁外执行，执行完才置 released、才叫醒等的人。置位与叫醒在同一把锁内，
    /// 等的一方醒来看到的 released 一定是「close 已经返回」
    private func handBack() {
        release(fd)
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

/// 一条连接的出站队列：有界（字节数与帧数）。写往这个套接字的帧一律经它排队，由这条连接专用的写线程
/// 逐帧发出——同一连接上的 send 永不并发，调用线程（50Hz 控制环、读线程）只入队。
/// 公开仅供行为测试直接压这个队列；运行时只由 `NT4Server` 使用。
public final class OutboundQueue: @unchecked Sendable {
    public enum Enqueue {
        case enqueued
        /// 队列满了：这条连接不再收新帧，由调用方断开它
        case overflowed
        /// 连接已经在收了（stop()、对端离开或先前的溢出）
        case closed
    }

    public enum Next {
        case frame(Data)
        /// 回应客户端的关闭帧：排在已入队的帧之后，发完这条连接就收了
        case closing(Data)
        /// 队列关了，没有东西可发
        case done
    }

    private let condition = NSCondition()
    private let byteLimit: Int
    private let frameLimit: Int
    /// 还没发出的帧；下标小于 head 的槽位已经弹出，置 nil 放开那一帧的引用
    private var frames: [Data?] = []
    private var head = 0
    private var pendingBytes = 0
    private var closing: Data?
    private var closed = false

    /// 已弹出的槽位至少攒到这个数、并且占到数组一半以上，才把它们搬掉一次
    private static let compactAfterPopped = 64

    public init(byteLimit: Int, frameLimit: Int) {
        self.byteLimit = byteLimit
        self.frameLimit = frameLimit
    }

    /// 永不阻塞：要么排上，要么当场报溢出
    @discardableResult
    public func enqueue(_ frame: Data) -> Enqueue {
        condition.lock(); defer { condition.unlock() }
        if closed { return .closed }
        if frames.count - head >= frameLimit || pendingBytes + frame.count > byteLimit {
            // 溢出即终止：没发的帧作废，这条连接不再收任何东西
            frames.removeAll(); head = 0; pendingBytes = 0
            closed = true
            condition.broadcast()
            return .overflowed
        }
        frames.append(frame)
        pendingBytes += frame.count
        condition.signal()
        return .enqueued
    }

    /// 关连接之前要发出的最后一帧；队列已经在收了就不再排
    @discardableResult
    public func enqueueClosing(_ frame: Data) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard !closed else { return false }
        closing = frame
        closed = true
        condition.broadcast()
        return true
    }

    /// 没有可发帧时阻塞等新帧或关闭
    public func next() -> Next {
        condition.lock(); defer { condition.unlock() }
        while true {
            if head < frames.count {
                // head 及其之后的槽位一定还有帧；不变量破了就当场崩，别悄悄落进等待
                let frame = frames[head]!
                frames[head] = nil
                head += 1
                pendingBytes -= frame.count
                // 队列排空就整个清掉；积压长期不归零时（50Hz 持续发包、客户端慢一两帧）数组前面那截
                // 会一直往前挪，所以已弹出的槽位攒够了也搬一次，不让底层数组随着运行时间增长
                if head == frames.count {
                    frames.removeAll(keepingCapacity: true); head = 0
                } else if head >= Self.compactAfterPopped && head * 2 >= frames.count {
                    frames.removeFirst(head); head = 0
                }
                return .frame(frame)
            }
            if let frame = closing {
                closing = nil
                return .closing(frame)
            }
            if closed { return .done }
            condition.wait()
        }
    }

    /// 丢弃还没发的帧并叫醒写线程。已经排上的关闭回应照发，写线程发完自己退出
    public func close() {
        condition.lock(); defer { condition.unlock() }
        closed = true
        frames.removeAll(); head = 0; pendingBytes = 0
        condition.broadcast()
    }

    /// 测试用：底层数组当前的槽位数（含已经弹出的槽位）
    public var storageSlotCountForTest: Int {
        condition.lock(); defer { condition.unlock() }
        return frames.count
    }

    /// 测试用：底层数组里仍被引用着的帧数
    public var retainedFrameCountForTest: Int {
        condition.lock(); defer { condition.unlock() }
        return frames.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
    }
}

/// 同类日志限频（与 DSClient 的坏包日志同一做法）：窗口内第一条立刻记，其余只计数，
/// 过了窗口的下一条带上窗口里压掉了几条。计时用单调时钟：系统时间回拨不会把窗口拉长
public final class RateLimitedLog: @unchecked Sendable {
    /// 读一次当前单调时间的函数
    public typealias Clock = @Sendable () -> TimeInterval

    private let lock = NSLock()
    private let window: TimeInterval
    private let clock: Clock
    private var lastLogged: TimeInterval?
    private var suppressed = 0

    /// 公开仅供行为测试注入时钟；运行时只由 `NT4Server` 使用
    public init(window: TimeInterval, clock: @escaping Clock = RateLimitedLog.monotonicClock) {
        self.window = window
        self.clock = clock
    }

    /// 开机以来的秒数：三个平台都有，只增不减，不受改系统时间影响
    public static let monotonicClock: Clock = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    /// 该记的时候返回要写的整行，否则返回 nil
    public func line(_ message: () -> String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if let lastLogged, now - lastLogged < window {
            suppressed += 1
            return nil
        }
        var text = message()
        if suppressed > 0 { text += tr("（本窗口另抑制 %d 条同类日志）", suppressed) }
        suppressed = 0
        lastLogged = now
        return text
    }
}

/// 一条连接的出站入口：队列加上认领它用的套接字与句柄
private struct OutboundTarget {
    let sock: Int32
    let handle: CloseOnce
    let outbound: OutboundQueue
}

/// 监听器启动阶段；仅供测试在锁外固定 start/stop 交错
public enum NT4ListenerStartStage {
    case socketCreated
    case bound
    case listened
    case addressRead
    case registered
}

public final class NT4Server: @unchecked Sendable {
    public enum NT4Value {
        case boolean(Bool)
        case double(Double)
        case int(Int64)
        case string(String)
        case raw(Data)
    }

    public static let defaultSubprotocol = "v4.1.networktables.first.wpi.edu"
    /// 同时接入的客户端上限（含握手中的连接）；满了之后新连接在 accept 处就被关掉
    public static let defaultMaxClients = 16
    /// 每条连接的出站队列上限；超过就断开该客户端，不拖累控制环和其他连接
    public static let defaultOutboundByteLimit = 4 << 20
    public static let defaultOutboundFrameLimit = 1024
    /// 单次写阻塞的上限；到期即断开该客户端
    public static let defaultSendTimeoutSeconds = 1
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let acceptRetryDelay: TimeInterval = 0.02
    private static let acceptPollIntervalMs = 200
    private static let logWindow: TimeInterval = 10

    private let port: UInt16
    private let maxClients: Int
    private let outboundByteLimit: Int
    private let outboundFrameLimit: Int
    private let sendTimeoutSeconds: Int
    private let lock = NSLock()
    /// 已 bind/listen、读取地址并发布的监听器；启动中尚未发布的由 startingListener 持有
    private var listener: CloseOnce?
    /// 已创建、可能正在 bind/listen 的监听器。stop() 从登记这一刻起就能回收它
    private var startingListener: CloseOnce?
    private var runningFlag = false
    private var lifecycleGeneration = 0
    private var activeListenerThreads = 0

    private var topics: [String: (id: UInt32, type: String)] = [:]
    private var nextTopicID: UInt32 = 1
    private var clients: [(sock: Int32, subscriptions: [String], publishers: [Int64: (name: String, type: String, topicID: UInt32)], handle: CloseOnce, ready: Bool, outbound: OutboundQueue)] = []
    private var activeWriterThreads = 0
    /// 出站队列溢出后被断开的连接：close 交给了最后返回的套接字调用，stop() 兜底等它们关完
    private var droppedHandles: [CloseOnce] = []
    private let dropLog = RateLimitedLog(window: NT4Server.logWindow)
    private let refuseLog = RateLimitedLog(window: NT4Server.logWindow)

    private var onValueStorage: ((String, NT4Value) -> Void)?
    /// 机器人侧写入的值（DS 关心的状态位等）；任意线程回调，读写均经 lock 同步。
    public var onValue: ((String, NT4Value) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return onValueStorage
        }
        set {
            lock.lock()
            onValueStorage = newValue
            lock.unlock()
        }
    }
    public var onLog: ((String) -> Void)?
    /// 各启动阶段的测试同步点；总在 NT4Server.lock 与 CloseOnce.withSocket 之外调用，生产中不设置
    public var listenerStartHookForTest: ((NT4ListenerStartStage, CloseOnce) -> Void)?
    /// 测试注入端点读取失败，保持已 listen 的套接字不主动关闭；生产中保持 false
    public var failListenerAddressReadForTest = false

    /// - Parameters:
    ///   - maxClients: 同时接入的客户端上限
    ///   - outboundByteLimit / outboundFrameLimit: 每条连接的出站队列上限（字节 / 帧）
    ///   - sendTimeoutSeconds: 单帧写阻塞的上限
    public init(port: UInt16 = 6767, maxClients: Int = NT4Server.defaultMaxClients,
                outboundByteLimit: Int = NT4Server.defaultOutboundByteLimit,
                outboundFrameLimit: Int = NT4Server.defaultOutboundFrameLimit,
                sendTimeoutSeconds: Int = NT4Server.defaultSendTimeoutSeconds) {
        self.port = port
        self.maxClients = max(1, maxClients)
        self.outboundByteLimit = max(1, outboundByteLimit)
        self.outboundFrameLimit = max(1, outboundFrameLimit)
        self.sendTimeoutSeconds = max(1, sendTimeoutSeconds)   // 0 = 永不超时，等于把这次的加固让出去
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return runningFlag
    }

    public var listeningEndpoint: (host: String, port: UInt16)? {
        lock.lock(); defer { lock.unlock() }
        guard runningFlag, let listener,
              var address = listener.withSocket({ SocketCompat.localAddress($0) }) ?? nil else { return nil }
        return (SocketCompat.ipString(of: &address), SocketCompat.port(of: address))
    }

    /// 已接入的客户端数（含握手中的连接）
    public var connectionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return clients.count
    }

    /// 还在跑的写线程数（测试用：stop() 之后应回到 0）
    public var writerThreadCountForTest: Int {
        lock.lock(); defer { lock.unlock() }
        return activeWriterThreads
    }

    /// 仍在执行启动或监听循环的线程数（测试用：全部停止后应回到 0）
    public var listenerThreadCountForTest: Int {
        lock.lock(); defer { lock.unlock() }
        return activeListenerThreads
    }

    public func start(loopbackOnly: Bool = false) {
        lock.lock()
        guard !runningFlag else { lock.unlock(); return }
        listener = nil
        startingListener = nil
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        runningFlag = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.listenLoop(loopbackOnly: loopbackOnly, generation: generation)
        }
    }

    /// 停监听、断开全部客户端。回来的时候，启动中或已发布的监听口和各条连接的描述符都已经交还给系统：
    /// 紧接着在同一个端口上重启绑得上。例外是某条连接上的调用等满了排空上限（0.5 秒）还没回来，
    /// 那一条的 close 由它回来时执行。
    public func stop() {
        lock.lock()
        runningFlag = false
        let startingListener = self.startingListener
        let listener = self.listener
        let sessions = clients
        clients.removeAll()
        let dropped = droppedHandles
        droppedHandles.removeAll()
        lock.unlock()
        // 先关队列：写线程立刻醒来（没发的帧作废），之后不再碰这个套接字
        for session in sessions { session.outbound.close() }
        startingListener?.shutdownAndClose()
        listener?.shutdownAndClose()
        for handle in sessions.map(\.handle) + dropped { handle.shutdownAndClose() }
    }

    /// 只有仍拥有当前共享监听状态的线程才能把这一轮标成失败。启动中与已发布的 listener 都核对代次和对象身份；
    /// socket 创建失败时则要求两种监听器都还是空位。描述符仍由各自的 CloseOnce 在锁外关闭。
    private func markListenerFailed(generation: Int, ownedListener: CloseOnce? = nil) {
        lock.lock()
        let ownsListener = ownedListener.map { listener === $0 || startingListener === $0 }
            ?? (listener == nil && startingListener == nil)
        guard runningFlag, generation == lifecycleGeneration, ownsListener else {
            lock.unlock()
            return
        }
        runningFlag = false
        if listener === ownedListener { listener = nil }
        if startingListener === ownedListener { startingListener = nil }
        lock.unlock()
    }

    // MARK: 监听与握手

    private func listenLoop(loopbackOnly: Bool, generation: Int) {
        lock.lock(); activeListenerThreads += 1; lock.unlock()
        defer { lock.lock(); activeListenerThreads -= 1; lock.unlock() }
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else {
            markListenerFailed(generation: generation)
            onLog?(tr("NT4 socket 创建失败"))
            return
        }
        let listener = CloseOnce(fd)
        lock.lock()
        let registered = runningFlag && generation == lifecycleGeneration && self.listener == nil && startingListener == nil
        if registered { startingListener = listener }
        lock.unlock()
        guard registered else { listener.close(); return }
        listenerStartHookForTest?(.socketCreated, listener)
        // 从登记起，stop() 就能关闭这个句柄；之后每一次启动系统调用都必须经 CloseOnce，
        // 防止 close 后描述符编号已分给别的套接字，旧线程还在这个编号上 bind/listen。
        guard listener.withSocket({ SocketCompat.setReuseAddress($0) }) != nil else { listener.close(); return }

        // 失败收敛先实际交还当前 listener，再发布停止状态和回调；否则回调内同端口重启会撞上旧 fd（#415）。
        // close 可能改变 errno，日志使用进入本函数前保存的错误码。
        func listenerFailed(error: Int32, reportLoopback: Bool = false) {
            listener.close()
            markListenerFailed(generation: generation, ownedListener: listener)
            if reportLoopback {
                onLog?(tr("NT4 回环监听失败 %@:%d（errno %d）", "127.0.0.1", port, Int(error)))
            } else {
                onLog?(tr("NT4 监听失败 :%d（errno %d）", port, Int(error)))
            }
        }
        var addr = loopbackOnly ? SocketCompat.loopbackAddress(port: port) : SocketCompat.anyAddress(port: port)
        let bound = listener.withSocket({ SocketCompat.bindSocket($0, &addr) })
        guard bound == 0 else { listenerFailed(error: SocketCompat.lastError, reportLoopback: loopbackOnly); return }
        listenerStartHookForTest?(.bound, listener)
        guard listener.withSocket({ SocketCompat.listenSocket($0, backlog: 8) }) == 0 else {
            listenerFailed(error: SocketCompat.lastError, reportLoopback: loopbackOnly); return
        }
        listenerStartHookForTest?(.listened, listener)
        guard !failListenerAddressReadForTest,
              var actualAddress = listener.withSocket({ SocketCompat.localAddress($0) }) ?? nil else {
            listenerFailed(error: SocketCompat.lastError)
            return
        }
        let actualHost = SocketCompat.ipString(of: &actualAddress)
        let actualPort = SocketCompat.port(of: actualAddress)
        listenerStartHookForTest?(.addressRead, listener)
        lock.lock()
        if runningFlag && generation == lifecycleGeneration && startingListener === listener {
            self.listener = listener
            startingListener = nil
            lock.unlock()
        } else {
            lock.unlock()
            listener.close()
            return
        }
        listenerStartHookForTest?(.registered, listener)
        onLog?(tr("NT4 server 监听 %@:%d", actualHost, actualPort))

        // 监听套接字设为非阻塞，等待用 poll：stop() 之后循环最多再等一个周期就退出。
        // 不能靠 shutdown 唤醒阻塞的 accept——macOS 上唤不醒，线程和监听套接字会一起留下来。
        guard listener.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
            listenerFailed(error: SocketCompat.lastError)
            return
        }

        var acceptFailures = 0
        while true {
            lock.lock()
            let active = runningFlag && generation == lifecycleGeneration && self.listener === listener
            lock.unlock()
            if !active { listener.close(); return }
            guard listener.withSocket({ SocketCompat.waitReadable($0, timeoutMs: Self.acceptPollIntervalMs) }) == true else { continue }
            var acceptError: Int32 = 0
            let accepted = listener.withSocket { fd -> Int32 in
                let client = SocketCompat.acceptSocket(fd)
                if client < 0 { acceptError = SocketCompat.lastError }
                return client
            }
            guard let accepted else { listener.close(); return }
            guard accepted >= 0 else {
                // accept 出错（描述符耗尽、连接被重置、被信号打断…）不拆监听：退避后继续等。
                // 监听不会停在「已经关了、却还显示在运行」的状态；一段连续失败只记一条日志。
                if SocketCompat.wouldBlock(acceptError) { continue }
                acceptFailures += 1
                if acceptFailures == 1 {
                    onLog?(tr("NT4 accept 失败（errno %d），保留监听并重试", Int(acceptError)))
                }
                Thread.sleep(forTimeInterval: Self.acceptRetryDelay)
                continue
            }
            acceptFailures = 0
            let client = accepted
            let clientHandle = CloseOnce(client)
            _ = clientHandle.withSocket { SocketCompat.setBlocking($0) }
            _ = clientHandle.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 1) }
            _ = clientHandle.withSocket { SocketCompat.setSendTimeout($0, seconds: sendTimeoutSeconds) }
            lock.lock()
            let acceptsClient = runningFlag && generation == lifecycleGeneration && self.listener === listener
            let hasRoom = clients.count < maxClients
            if acceptsClient && hasRoom {
                clients.append((client, [], [:], clientHandle, ready: false,
                                outbound: OutboundQueue(byteLimit: outboundByteLimit, frameLimit: outboundFrameLimit)))
            }
            lock.unlock()
            guard acceptsClient else {
                clientHandle.close()
                listener.close()
                return
            }
            guard hasRoom else {
                // 连接数已满：这条新连接当场关掉——不进连接表、不起处理线程；已有连接照常。
                // 此时这条套接字上没有进行中的调用，shutdownAndClose 立刻返回
                clientHandle.shutdownAndClose()
                if let line = refuseLog.line({ tr("NT4 连接数已达上限 %d，拒绝新连接", maxClients) }) { onLog?(line) }
                continue
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handleConnection(client, handle: clientHandle)
            }
        }
    }

    private func handleConnection(_ fd: Int32, handle: CloseOnce) {
        // 每一步都经句柄：stop() 关闭这条连接之后，本线程不会再碰同号的别的套接字
        guard let bound = handle.withSocket({ DirectInterface.bindAccepted(fd: $0) }) else { return }
        switch bound {
        case .bound, .noMatch:
            break
        case .failed(let code):
            onLog?(tr("NT4 机器人网卡绑定失败（errno %d），已关闭该连接", Int(code)))
            removeClient(fd, handle: handle)
            return
        }
        guard let request = handle.withSocket({ Self.readHTTPHeader($0) }) ?? nil,
              let key = Self.headerValue(request, "Sec-WebSocket-Key"),
              request.lowercased().contains("upgrade: websocket") else {
            removeClient(fd, handle: handle)
            return
        }
        let accept = Self.websocketAcceptKey(for: key)
        let response = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n"
            + "Sec-WebSocket-Protocol: \(Self.defaultSubprotocol)\r\n\r\n"
        let responseData = Data(response.utf8)
        guard let sent = handle.withSocket({ SocketCompat.sendData($0, responseData) }), sent == responseData.count else {
            removeClient(fd, handle: handle)
            return
        }
        handle.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 1) }
        lock.lock()
        // 101 响应发出之前，这个套接字上只能有 HTTP 字节：DS 侧 publish 不得抢先写 WebSocket 帧
        let outbound = clients.firstIndex(where: { $0.sock == fd && $0.handle === handle }).map { index -> OutboundQueue in
            clients[index].ready = true
            return clients[index].outbound
        }
        lock.unlock()
        // 握手期间被 stop() 收掉了：句柄已经关了，没有东西可写
        guard let outbound else { return }
        // 101 响应发完之后，这个套接字只归写线程管：之后的帧（announce、值、pong、关闭回应）全部从队列走
        startWriter(fd, handle: handle, outbound: outbound)
        onLog?(tr("NT4 客户端已连接"))
        frameLoop(fd, handle: handle)
    }

    private func frameLoop(_ fd: Int32, handle: CloseOnce) {
        var pending: [UInt8] = []
        while true {
            lock.lock()
            let active = runningFlag
            let connected = clients.contains { $0.sock == fd && $0.handle === handle }
            lock.unlock()
            if !active || !connected { removeClient(fd, handle: handle); return }
            switch handle.withSocket({ NT4Server.readFrame($0, buffer: &pending) }) ?? .failed {
            case .idle:
                continue
            case .failed:
                removeClient(fd, handle: handle)
                return
            case .frame(let opcode, let payload):
                switch opcode {
                case 0x1: handleText(payload, from: fd, handle: handle)
                case 0x2: handleBinary(payload, from: fd, handle: handle)
                case 0x8:
                    // 回应关闭帧排在这条连接已入队的帧之后，由写线程发出；发完由它收掉这条连接。
                    // 读线程自己不写这个套接字
                    if let target = outboundTarget(fd, handle: handle),
                       target.outbound.enqueueClosing(Self.encodeFrame(opcode: 0x8, payload: Data())) {
                        return
                    }
                    removeClient(fd, handle: handle)
                    return
                case 0x9:
                    enqueue(Self.encodeFrame(opcode: 0xA, payload: payload), to: fd, handle: handle)
                default:
                    break
                }
            }
        }
    }

    /// 移出连接表并收掉这条连接。队列先关（写线程醒来即退出），再 shutdown 让别处阻塞在这条连接上的 send 返回。
    /// waitForDrain == false 给不能等的调用线程用（控制环发现队列溢出）：这里不等，句柄记进 droppedHandles，
    /// 由最后返回的套接字调用去 close、stop() 兜底
    private func removeClient(_ fd: Int32, handle: CloseOnce, waitForDrain: Bool = true) {
        lock.lock()
        let index = clients.firstIndex { $0.sock == fd && $0.handle === handle }
        var outbound: OutboundQueue?
        if let index {
            outbound = clients[index].outbound
            clients.remove(at: index)
            if !waitForDrain {
                droppedHandles.removeAll { $0.isReleased }
                droppedHandles.append(handle)
            }
        }
        lock.unlock()
        guard let outbound else { return }
        outbound.close()
        if waitForDrain {
            handle.shutdownAndClose()
        } else {
            handle.shutdownWithoutWaiting()
        }
    }

    // MARK: 文本（publish / subscribe）

    private func handleText(_ payload: Data, from fd: Int32, handle: CloseOnce) {
        guard let array = (try? JSONSerialization.jsonObject(with: payload)) as? [[String: Any]] else { return }
        for event in array {
            guard let method = event["method"] as? String else { continue }
            let params = event["params"] as? [String: Any] ?? [:]
            switch method {
            case "publish":
                guard let name = params["name"] as? String else { continue }
                let pubuid = NT4Server.asInt64(params["pubuid"] as Any)   // 缺省 nil → 0（显式 Any，免隐式提升警告）
                let type = params["type"] as? String ?? "raw"
                let id = assignTopic(name: name, type: type)
                registerPublisher(fd: fd, handle: handle, pubuid: pubuid, name: name, type: type, topicID: id)
                sendAnnounce(name: name, id: id, type: type, pubuid: pubuid, to: outboundTargets(fd: fd, handle: handle))
            case "subscribe":
                let prefixes = params["topics"] as? [String] ?? []
                setSubscriptions(fd: fd, handle: handle, prefixes: prefixes)
                lock.lock()
                let existing = topics
                let own = outboundTargetLocked(fd, handle: handle).map { [$0] } ?? []
                lock.unlock()
                for (name, info) in existing where prefixes.contains(where: { name.hasPrefix($0) }) {
                    sendAnnounce(name: name, id: info.id, type: info.type, pubuid: nil, to: own)
                }
            default:
                break
            }
        }
    }

    // MARK: 二进制（值集）

    private func handleBinary(_ payload: Data, from fd: Int32, handle: CloseOnce) {
        guard let array = (try? MsgPack.unpackAll(payload)) as? [[Any]] else { return }
        for record in array where record.count == 4 {
            let pubuid = NT4Server.asInt64(record[0])
            let ts = NT4Server.asInt64(record[1])
            let typeID = Int(NT4Server.asInt64(record[2]))
            let value = record[3]
            lock.lock()
            let topic = clients.first { $0.sock == fd && $0.handle === handle }?.publishers[pubuid]
            let valueCallback = onValueStorage
            lock.unlock()
            guard let (name, _, topicID) = topic else { continue }     // 发布方声明的类型串此处不使用
            let ntValue = Self.ntValue(typeID: Int(typeID), raw: value)
            valueCallback?(name, ntValue)
            forward(name: name, topicID: topicID, ts: ts, typeID: typeID, value: value, excluding: fd, handle: handle)
        }
    }

    // MARK: DS 侧发布/写值（线程安全；只入队，不在调用线程上写套接字）

    @discardableResult
    public func publish(name: String, type: String) -> UInt32 {
        lock.lock()
        let id = assignTopicLocked(name: name, type: type)
        let ready = clients.filter(\.ready).map { OutboundTarget(sock: $0.sock, handle: $0.handle, outbound: $0.outbound) }
        lock.unlock()
        sendAnnounce(name: name, id: id, type: type, pubuid: nil, to: ready)
        return id
    }

    public func set(name: String, _ value: NT4Value, timestampMs: Int64? = nil) {
        lock.lock()
        guard let (id, _) = topics[name] else { lock.unlock(); return }
        let typeID = Self.typeID(for: value)
        let tsUs = Int64(timestampMs ?? Int64(Date().timeIntervalSince1970 * 1000)) * 1000
        let frame = Self.encodeFrame(opcode: 0x2, payload: MsgPack.pack([Int(id), Int(tsUs), typeID, NT4Server.ntPackable(value)] as [Any]))
        let targets = subscribersLocked(to: name)
        lock.unlock()
        for target in targets { enqueue(frame, to: target) }
    }

    /// 订阅了这个主题的已握手连接（调用方持锁）。excluding：转发时跳过发来这个值的连接
    private func subscribersLocked(to name: String, excluding fd: Int32? = nil, handle: CloseOnce? = nil) -> [OutboundTarget] {
        clients.compactMap { client in
            guard client.ready, client.sock != fd || client.handle !== handle,
                  client.subscriptions.contains(where: { name.hasPrefix($0) }) else { return nil }
            return OutboundTarget(sock: client.sock, handle: client.handle, outbound: client.outbound)
        }
    }

    /// 某条连接的出站入口；已经不在连接表里就是 nil（调用方持锁）
    private func outboundTargetLocked(_ fd: Int32, handle: CloseOnce) -> OutboundTarget? {
        guard let index = clients.firstIndex(where: { $0.sock == fd && $0.handle === handle }) else { return nil }
        return OutboundTarget(sock: fd, handle: handle, outbound: clients[index].outbound)
    }

    private func outboundTargets(fd: Int32, handle: CloseOnce) -> [OutboundTarget] {
        lock.lock(); defer { lock.unlock() }
        return outboundTargetLocked(fd, handle: handle).map { [$0] } ?? []
    }

    // MARK: 注册表

    private func assignTopic(name: String, type: String) -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        return assignTopicLocked(name: name, type: type)
    }

    private func assignTopicLocked(name: String, type: String) -> UInt32 {
        if let existing = topics[name] { return existing.id }
        let id = nextTopicID
        nextTopicID += 1
        topics[name] = (id, type)
        return id
    }

    private func registerPublisher(fd: Int32, handle: CloseOnce, pubuid: Int64, name: String, type: String, topicID: UInt32) {
        lock.lock(); defer { lock.unlock() }
        if let index = clients.firstIndex(where: { $0.sock == fd && $0.handle === handle }) {
            clients[index].publishers[pubuid] = (name, type, topicID)
        }
    }

    private func setSubscriptions(fd: Int32, handle: CloseOnce, prefixes: [String]) {
        lock.lock(); defer { lock.unlock() }
        if let index = clients.firstIndex(where: { $0.sock == fd && $0.handle === handle }) {
            clients[index].subscriptions = prefixes
        }
    }

    // MARK: 出站（入队与写线程）
    //
    // 每条已握手的连接一个有界出站队列、一个写线程。set / publish / announce / forward / pong 只入队，
    // 调用线程上没有任何 send：50Hz 控制环不会被某个不读数据的客户端拖住。
    // 慢客户端的处置是断开（fail-closed）：队列溢出由入队的线程当场移除该连接并 shutdown，不等 close；
    // 写超时 / 写失败 / 短写由写线程自己收掉这条连接。两种都记限频日志，其他连接不受影响。

    /// 一帧排进一条连接的出站队列；只认套接字与句柄（pong 回应这类手上只有句柄的场合）
    private func enqueue(_ frame: Data, to fd: Int32, handle: CloseOnce) {
        guard let target = outboundTarget(fd, handle: handle) else { return }
        enqueue(frame, to: target)
    }

    private func outboundTarget(_ fd: Int32, handle: CloseOnce) -> OutboundTarget? {
        lock.lock(); defer { lock.unlock() }
        return outboundTargetLocked(fd, handle: handle)
    }

    /// 调用线程到这里就返回，send 只发生在写线程上。队列满了这条连接就算了：当场移出连接表并 shutdown，
    /// close 交给最后返回的套接字调用——控制环在这里一微秒都不等
    private func enqueue(_ frame: Data, to target: OutboundTarget) {
        guard target.outbound.enqueue(frame) == .overflowed else { return }
        if let line = dropLog.line({
            tr("NT4 客户端出站队列已满（上限 %d 帧 / %d 字节），已断开该慢客户端", outboundFrameLimit, outboundByteLimit)
        }) {
            onLog?(line)
        }
        removeClient(target.sock, handle: target.handle, waitForDrain: false)
    }

    /// 每条已握手的连接一个写线程：这条连接上的帧严格按入队顺序、逐帧发出
    private func startWriter(_ fd: Int32, handle: CloseOnce, outbound: OutboundQueue) {
        lock.lock(); activeWriterThreads += 1; lock.unlock()
        let thread = Thread { [self] in
            defer { lock.lock(); activeWriterThreads -= 1; lock.unlock() }
            writerLoop(fd, handle: handle, outbound: outbound)
        }
        thread.name = "matchsticks.driverstaion.nt4-writer"
        thread.start()
    }

    private func writerLoop(_ fd: Int32, handle: CloseOnce, outbound: OutboundQueue) {
        while true {
            let closing: Bool
            let frame: Data
            switch outbound.next() {
            case .frame(let next): closing = false; frame = next
            case .closing(let last): closing = true; frame = last
            case .done: return
            }
            // 写不出去（短写、写失败、写超时），或者关闭回应已经发出：这条连接到此为止
            let failure = writeFailure(of: frame, to: handle)
            if let failure { reportWriteFailure(failure, on: fd, handle: handle) }
            if failure != nil || closing {
                removeClient(fd, handle: handle)
                return
            }
        }
    }

    /// 整帧发出去了返回 nil；短写、写失败、写超时返回 errno；句柄已经关了返回 0
    private func writeFailure(of frame: Data, to handle: CloseOnce) -> Int32? {
        handle.withSocket { SocketCompat.sendAllReportingError($0, frame) } ?? 0
    }

    /// 写失败只在这条连接还登记着的时候才算新闻：已经被别的路径（溢出、stop()、读线程）收掉的，
    /// 这次的写失败只是那次关闭的结果，不再重复记
    private func reportWriteFailure(_ code: Int32, on fd: Int32, handle: CloseOnce) {
        guard isClient(fd, handle: handle),
              let line = dropLog.line({ tr("NT4 客户端写超时或写失败（errno %d），已断开", Int(code)) }) else { return }
        onLog?(line)
    }

    private func isClient(_ fd: Int32, handle: CloseOnce) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return clients.contains { $0.sock == fd && $0.handle === handle }
    }

    private func sendAnnounce(name: String, id: UInt32, type: String, pubuid: Int64?, to targets: [OutboundTarget]) {
        var params: [String: Any] = ["name": name, "id": Int(id), "type": type, "properties": [String: Any]()]
        if let pubuid { params["pubuid"] = pubuid }
        let msg: [[String: Any]] = [["method": "announce", "params": params]]
        guard let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        let frame = Self.encodeFrame(opcode: 0x1, payload: data)
        for target in targets { enqueue(frame, to: target) }
    }

    private func forward(name: String, topicID: UInt32, ts: Int64, typeID: Int, value: Any, excluding fd: Int32, handle: CloseOnce) {
        lock.lock()
        let targets = subscribersLocked(to: name, excluding: fd, handle: handle)
        lock.unlock()
        guard !targets.isEmpty else { return }
        let frame = Self.encodeFrame(opcode: 0x2, payload: MsgPack.pack([Int(topicID), Int(ts), typeID, value] as [Any]))
        for target in targets { enqueue(frame, to: target) }
    }

    // MARK: HTTP 握手 / WS 帧（静态纯函数）

    static func headerValue(_ request: String, _ name: String) -> String? {
        for line in request.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Sec-WebSocket-Accept = base64(SHA-1(key + GUID))（RFC 6455 §1.3）。公开供行为测试；
    /// 摘要走纯 Swift SHA-1，三平台结果一致。
    public static func websocketAcceptKey(for key: String) -> String {
        SHA1.digest(Data((key + Self.wsGUID).utf8)).base64EncodedString()
    }

    static func readHTTPHeader(_ fd: Int32) -> String? {
        var data = Data()
        var byte: UInt8 = 0
        let deadline = Date().addingTimeInterval(2)
        while data.count < 16384 {
            guard Date() < deadline else { return nil }
            let n = SocketCompat.receive(fd, &byte, 1)
            guard n == 1 else { return nil }
            data.append(byte)
            if data.count >= 4, [UInt8](data.suffix(4)) == [0x0D, 0x0A, 0x0D, 0x0A] {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    /// 读一帧（客户端帧带掩码；服务器→客户端帧不掩码）
    public static let maximumFramePayloadBytes = 1 << 20

    enum FrameRead {
        case frame(opcode: UInt8, payload: Data)
        /// 没有任何待处理字节且本次读取只是超时：连接保持，继续等
        case idle
        /// 对端关闭、读错误、超长帧，或一帧读到一半超时：必须断开
        case failed
    }

    static func readFrame(_ fd: Int32, buffer: inout [UInt8]) -> FrameRead {
        var timedOut = false
        func recvExact(_ n: Int) -> [UInt8]? {
            var out: [UInt8] = []
            while out.count < n {
                var chunk = [UInt8](repeating: 0, count: n - out.count)
                let got = SocketCompat.receive(fd, &chunk, chunk.count)
                guard got > 0 else {
                    // 只认本次 recv 的 errno；对端正常关闭返回 0，errno 是旧值，不能拿来判断
                    timedOut = got < 0 && SocketCompat.wouldBlock(SocketCompat.lastError)
                    return nil
                }
                out.append(contentsOf: chunk[0..<got])
            }
            return out
        }
        func incomplete() -> FrameRead { timedOut && buffer.isEmpty ? .idle : .failed }
        while buffer.count < 2 {
            guard let c = recvExact(2 - buffer.count) else { return incomplete() }
            buffer.append(contentsOf: c)
        }
        let b0 = buffer[0], b1 = buffer[1]
        let opcode = b0 & 0x0F
        let masked = b1 & 0x80 != 0
        var length = Int(b1 & 0x7F)
        var headerSize = 2
        if length == 126 {
            while buffer.count < 4 {
                guard let c = recvExact(4 - buffer.count) else { return incomplete() }
                buffer.append(contentsOf: c)
            }
            length = Int(buffer[2]) << 8 | Int(buffer[3])
            headerSize = 4
        } else if length == 127 {
            while buffer.count < 10 {
                guard let c = recvExact(10 - buffer.count) else { return incomplete() }
                buffer.append(contentsOf: c)
            }
            var extendedLength: UInt64 = 0
            for i in 0..<8 { extendedLength = extendedLength << 8 | UInt64(buffer[2 + i]) }
            guard extendedLength <= UInt64(maximumFramePayloadBytes) else { return .failed }
            length = Int(extendedLength)
            headerSize = 10
        }
        guard length <= maximumFramePayloadBytes else { return .failed }
        if masked {
            while buffer.count < headerSize + 4 {
                guard let c = recvExact(headerSize + 4 - buffer.count) else { return incomplete() }
                buffer.append(contentsOf: c)
            }
            headerSize += 4
        }
        while buffer.count < headerSize + length {
            guard let c = recvExact(headerSize + length - buffer.count) else { return incomplete() }
            buffer.append(contentsOf: c)
        }
        var payload = Array(buffer[headerSize ..< headerSize + length])
        if masked {
            let mask = Array(buffer[(headerSize - 4)..<headerSize])
            for i in 0..<payload.count { payload[i] ^= mask[i % 4] }
        }
        buffer.removeFirst(headerSize + length)
        return .frame(opcode: opcode, payload: Data(payload))
    }

    static func encodeFrame(opcode: UInt8, payload: Data) -> Data {
        var out = Data([0x80 | opcode]) // FIN + opcode；服务器帧不掩码
        let length = payload.count
        if length < 126 {
            out.append(UInt8(length))
        } else if length <= 0xFFFF {
            out.append(126)
            out.append(UInt8(length >> 8)); out.append(UInt8(length & 0xFF))
        } else {
            out.append(127)
            let v = UInt64(length)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((v >> UInt64(shift)) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    /// 测试辅助：从套接字读一帧服务器消息（服务器帧不掩码；调用方自行设 SO_RCVTIMEO）
    public static func readTestFrame(_ fd: Int32) -> (opcode: UInt8, payload: Data)? {
        func recvExact(_ n: Int) -> [UInt8]? {
            var out: [UInt8] = []
            while out.count < n {
                var chunk = [UInt8](repeating: 0, count: n - out.count)
                let got = SocketCompat.receive(fd, &chunk, chunk.count)
                guard got > 0 else { return nil }
                out.append(contentsOf: chunk[0..<got])
            }
            return out
        }
        guard let h = recvExact(2) else { return nil }
        var buffer = h
        let opcode = buffer[0] & 0x0F
        var length = Int(buffer[1] & 0x7F)
        if length == 126 {
            guard let more = recvExact(2) else { return nil }
            buffer += more
            length = Int(buffer[2]) << 8 | Int(buffer[3])
        } else if length == 127 {
            guard let more = recvExact(8) else { return nil }
            buffer += more
            var extendedLength: UInt64 = 0
            for i in 0..<8 { extendedLength = extendedLength << 8 | UInt64(buffer[2 + i]) }
            guard extendedLength <= UInt64(maximumFramePayloadBytes) else { return nil }
            length = Int(extendedLength)
        }
        guard let payload = recvExact(length) else { return nil }
        return (opcode, Data(payload))
    }

    // MARK: 工具

    static func typeID(for value: NT4Value) -> Int {
        switch value {
        case .boolean: return 0
        case .double: return 1
        case .int: return 2
        case .string: return 4
        case .raw: return 5
        }
    }

    static func ntValue(typeID: Int, raw: Any) -> NT4Value {
        switch typeID {
        case 0: return .boolean(raw as? Bool ?? false)
        case 1: return .double(raw as? Double ?? 0)
        case 2: return .int(NT4Server.asInt64(raw))
        case 4: return .string(raw as? String ?? "")
        case 5: return .raw(raw as? Data ?? Data())
        default: return .raw(Data())
        }
    }

    static func ntPackable(_ value: NT4Value) -> Any {
        switch value {
        case .boolean(let b): return b
        case .double(let d): return d
        case .int(let i): return i
        case .string(let s): return s
        case .raw(let d): return d
        }
    }

    static func asInt64(_ value: Any) -> Int64 {
        switch value {
        case let v as Int: return Int64(v)
        case let v as Int64: return v
        case let v as UInt64: return Int64(bitPattern: v)
        case let v as UInt32: return Int64(v)
        case let v as Double: return Int64(v)
        default: return 0
        }
    }
}
