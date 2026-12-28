import Foundation

// MARK: - 联机练习房间传输层（ADR-0020）
//
// 房间数据走 TCP：房主监听一个端口，每个成员一条连接，ADR-0017 的帧在这条字节流上首尾相接。
// 选 TCP 是因为「连接断了」是内核明确给出的一个事件——对端关闭、连接被重置、写失败。成员端用不着
// 等心跳超时，传输层当场调用 MatchRoomClient.linkLost(at:)，失能只提前、不延后。
//
// 这一层只做搬运，不做裁决。谁能做什么仍然只由 MatchRoomHost.receive(_:from:at:) 按发送者身份判定；
// 传输层负责的是三件事：
//   - 分帧：字节流切成完整的单帧再交给 MatchRoomFrame.decode，缓冲有界，超长帧在读到帧头时就断开；
//   - 投递：只回给当事人的帧走发出那条命令的连接，绝不改走广播；广播只发给已关联到在册成员的连接；
//   - 来源：连接 ↔ 成员的映射只在房主发出 joined 确认之后建立，连接关闭、成员离房或身份被移除时立即清除。
//
// 安全边界：这里没有任何使能、急停、模式或 Radio 配置。房间传输永远不能让一台 DS 使能机器人。
// 套接字调用一律经 SocketCompat；描述符由 MatchRoomSocketOwner 独占，关闭只执行一次。

// MARK: - 端点、绑定与默认值

/// 房间入口：IPv4 点分字面量 + 端口。只认数字字面量，不做域名解析。
public struct MatchRoomTransportEndpoint: Sendable, Hashable, CustomStringConvertible {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String { "\(host):\(port)" }

    /// 地址是数字 IPv4 字面量才算成立。
    public var isValid: Bool { SocketCompat.parseIPv4(host) != nil }
}

/// 房间套接字绑在本机的哪里。
public enum MatchRoomTransportBinding: Sendable, Hashable, CustomStringConvertible {
    /// 0.0.0.0：所有接口。
    case any
    /// 127.0.0.1：只在本机回环。
    case loopback
    /// 指定本机 IPv4 地址。
    case address(String)
    /// 指定网卡：取它的 IPv4 地址，并把出站钉在这块网卡上。
    /// Windows 没有可移植的接口枚举，这一项在那里不成立（改用 .address 绑定地址）。
    case interface(name: String)

    public var description: String {
        switch self {
        case .any: return "0.0.0.0"
        case .loopback: return "127.0.0.1"
        case .address(let address): return address
        case .interface(let name): return "interface \(name)"
        }
    }
}

public enum MatchRoomTransportDefaults {
    /// 房间数据（TCP）与局域网发现（UDP）的默认端口。
    ///
    /// 19795 = 0x4D53 = ASCII "MS"。选它的依据：避开 FRC 与本软件既有端口（1110 / 1150 / 1740 / 5800–5810 /
    /// 6767 / 6768）；低于三平台的临时端口范围
    /// （Linux 32768 起，macOS 与 Windows 49152 起），不会与外出连接的源端口撞车；
    /// 2026-12-06 核对 IANA 注册表，19791–19997 整段未分配。
    public static let port: UInt16 = 19_795
}

public enum MatchRoomTransportError: Error, Sendable, Hashable, CustomStringConvertible {
    case invalidAddress(String)
    case unknownInterface(String)
    case interfaceBindingUnsupported
    /// 驱动周期必须为正，且不长于心跳周期。
    case invalidTickInterval(TimeInterval)
    case invalidReconnectInterval(TimeInterval)
    case invalidLimits
    case socketCreationFailed(Int32)
    case bindFailed(host: String, port: UInt16, code: Int32)
    case listenFailed(code: Int32)

    public var description: String {
        switch self {
        case .invalidAddress(let text): return "not an IPv4 address: \(text)"
        case .unknownInterface(let name): return "unknown interface: \(name)"
        case .interfaceBindingUnsupported: return "binding to an interface is not supported on this platform"
        case .invalidTickInterval(let value): return "invalid tick interval \(value)"
        case .invalidReconnectInterval(let value): return "invalid reconnect interval \(value)"
        case .invalidLimits: return "invalid transport limits"
        case .socketCreationFailed(let code): return "socket creation failed (errno \(code))"
        case .bindFailed(let host, let port, let code): return "cannot bind \(host):\(port) (errno \(code))"
        case .listenFailed(let code): return "could not start listening (errno \(code))"
        }
    }
}

/// 资源护栏。全部可注入；默认值对应 ADR-0017 的默认时间参数，属于待真实局域网实测的暂定值。
public struct MatchRoomTransportLimits: Sendable, Hashable {
    /// 同时保持的连接上限。在册成员最多 6 个，其余名额留给入房途中的连接与旁听端。
    public var maxConnections: Int = 16
    /// 还没关联到成员的连接上限：多出来的立刻关闭，不占读写线程。
    public var maxHandshaking: Int = 8
    /// 未关联的连接多久没完成入房就关闭——连上来却一直不入房的连接不能长期占着资源。
    public var handshakeTimeout: TimeInterval = 6
    /// 一帧读了一半，多久没读完就关闭——慢速连接不能靠一个字节一个字节地拖住一条连接。
    public var frameCompletionTimeout: TimeInterval = 5
    /// 单次阻塞发送的上限（毫秒）。写不完视为链路损坏，断开这条连接。
    public var sendTimeoutMs: Int = 250
    /// 每条连接的出站队列最多排多少帧、多少字节。排满还来帧，说明对端读得太慢：立刻断开这条连接。
    public var sendQueueFrames: Int = 256
    public var sendQueueBytes: Int = 262_144
    /// 出站队列里最早的一帧最多等多久（秒）。等太久说明对端跟不上房主的状态——不能让它按过期状态行事，断开这条连接。
    public var sendStallTimeout: TimeInterval = 2
    /// 成员端发起连接的等待上限。
    public var connectTimeout: TimeInterval = 1
    /// 监听队列长度。
    public var acceptBacklog: Int = 8

    public init() {}

    public var isValid: Bool {
        maxConnections >= MatchRoomProtocol.maxMembers && maxHandshaking > 0 && maxHandshaking <= maxConnections
            && handshakeTimeout.isFinite && handshakeTimeout > 0
            && frameCompletionTimeout.isFinite && frameCompletionTimeout > 0
            && sendTimeoutMs > 0 && connectTimeout.isFinite && connectTimeout > 0 && acceptBacklog > 0
            && sendQueueFrames > 0 && sendQueueBytes > 0 && sendStallTimeout.isFinite && sendStallTimeout > 0
    }
}

/// 传输层当前占着的资源。测试用它确认停掉之后套接字与线程都真的放掉了。
public struct MatchRoomTransportResources: Sendable, Hashable {
    /// 仍由本传输持有、还没交还给系统的套接字数。连接收尾一律先摘牌、后关描述符：已经从名单里摘掉、
    /// 描述符还在等最后一次调用返回的那些也算在内，等它们真的交还了才不计（#169）。
    public let openSockets: Int
    /// 还在运行的后台线程数。
    public let liveThreads: Int

    public init(openSockets: Int, liveThreads: Int) {
        self.openSockets = openSockets
        self.liveThreads = liveThreads
    }

    public var isIdle: Bool { openSockets == 0 && liveThreads == 0 }
}

// MARK: - 绑定解析

/// 绑定解析结果：要绑的本地地址（主机字节序，0 = 0.0.0.0）与要钉住的接口索引（0 = 不钉）。
struct MatchRoomResolvedBinding: Equatable, Sendable {
    var address: UInt32 = 0
    var interfaceIndex: UInt32 = 0

    var isUnspecified: Bool { address == 0 }
    var addressString: String { SocketCompat.ipv4AddressString(address) }
}

enum MatchRoomBindingResolver {
    static func resolve(_ binding: MatchRoomTransportBinding) -> Result<MatchRoomResolvedBinding, MatchRoomTransportError> {
        switch binding {
        case .any:
            return .success(MatchRoomResolvedBinding())
        case .loopback:
            return .success(MatchRoomResolvedBinding(address: 0x7F00_0001))
        case .address(let text):
            guard let address = SocketCompat.parseIPv4(text) else { return .failure(.invalidAddress(text)) }
            // 绑了具体地址就顺带钉住它所在的接口：出站包不会绕进系统默认路由（例如 VPN 的虚拟网卡）。
            let index = DirectInterface.select(localAddress: address, candidates: DirectInterface.ipv4Candidates())?.index ?? 0
            return .success(MatchRoomResolvedBinding(address: address, interfaceIndex: index))
        case .interface(let name):
            guard SocketCompat.supportsInterfaceBinding else { return .failure(.interfaceBindingUnsupported) }
            let index = SocketCompat.interfaceIndex(named: name)
            let candidate = DirectInterface.ipv4Candidates().first { $0.index == index && index != 0 && $0.address != 0 }
            guard let candidate else { return .failure(.unknownInterface(name)) }
            return .success(MatchRoomResolvedBinding(address: candidate.address, interfaceIndex: index))
        }
    }

    /// 把解析结果套到一个新建的套接字上：钉接口，再绑端口。
    /// 钉不住不算失败——地址已经绑对，出站按系统路由（旧内核没有 SO_BINDTOIFINDEX），错误码留给调用方上报。
    /// 绑定失败返回套接字错误码。
    static func bind(_ resolved: MatchRoomResolvedBinding, port: UInt16, to fd: Int32) -> (bindCode: Int32?, pinCode: Int32?) {
        var pinCode: Int32?
        if resolved.interfaceIndex != 0 {
            let code = SocketCompat.setBoundInterfaceIndex(fd, resolved.interfaceIndex)
            pinCode = code == 0 ? nil : code
        }
        var local = SocketCompat.address(resolved.addressString, port: port) ?? SocketCompat.anyAddress(port: port)
        return (SocketCompat.bindSocket(fd, &local) == 0 ? nil : SocketCompat.lastError, pinCode)
    }
}

// MARK: - 分帧

/// 把一条字节流切成完整的单帧。每一次 feed 返回这一批里切出来的帧，外加至多一个「违规」。
///
/// 违规一出现，这条流就不可信了：不是房间帧、版本不对，或者帧头声明的长度超过上限。
/// 前两种在读到相应字节的那一刻就报出来；超长帧在读到帧头的长度字段时就报出来，负载一个字节都不读。
/// 缓冲永远不超过一帧（1024 字节），对端发多少都占不到更多内存。
public struct MatchRoomFrameStream: Sendable {
    public enum Violation: Sendable, Hashable, CustomStringConvertible {
        /// 第几个字节就不是房间帧的开头（0 起）。
        case notARoomFrame(byte: Int)
        case unsupportedVersion(UInt8)
        /// 帧头声明的负载长度超过上限。解码不会按它分配内存。
        case oversized(declaredPayload: Int)

        public var description: String {
            switch self {
            case .notARoomFrame(let byte): return "byte \(byte) is not the start of a room frame"
            case .unsupportedVersion(let version): return "unsupported protocol version \(version)"
            case .oversized(let declared): return "declared payload of \(declared) bytes is over the limit"
            }
        }
    }

    public enum Step: Sendable, Hashable {
        /// 一整帧，最长 MatchRoomProtocol.maxFrameSize 字节，交给 MatchRoomFrame.decode。
        case frame(Data)
        /// 这条流不再是房间帧流。调用方应当断开这条连接。
        case violated(Violation)
    }

    private var buffer: [UInt8] = []
    /// 违规之后为 true：之后 feed 进来的字节一律不再解读。
    private var poisoned = false

    /// 已经缓冲、还没凑成一帧的字节数，恒不超过一帧。
    public var bytesBuffered: Int { buffer.count }

    /// 有一帧读到一半。
    public var isMidFrame: Bool { !buffer.isEmpty }

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [Step] {
        var steps: [Step] = []
        guard !poisoned, !bytes.isEmpty else { return steps }
        var index = 0
        while index < bytes.count {
            let headerNeeded = MatchRoomProtocol.headerSize - buffer.count
            if headerNeeded > 0 {
                let take = min(headerNeeded, bytes.count - index)
                buffer.append(contentsOf: bytes[index ..< index + take])
                index += take
                if let violation = Self.headerViolation(buffer) {
                    poisoned = true
                    buffer.removeAll()
                    steps.append(.violated(violation))
                    break
                }
                if buffer.count < MatchRoomProtocol.headerSize { break }
            }
            let declared = Int(buffer[8]) << 8 | Int(buffer[9])
            let total = MatchRoomProtocol.headerSize + declared + MatchRoomProtocol.trailerSize
            let bodyNeeded = total - buffer.count
            if bodyNeeded > 0 {
                let take = min(bodyNeeded, bytes.count - index)
                buffer.append(contentsOf: bytes[index ..< index + take])
                index += take
                if buffer.count < total { break }
            }
            steps.append(.frame(Data(buffer)))
            buffer.removeAll()
        }
        return steps
    }

    /// 只看帧头的前缀：错一个魔数字节就立刻报，不等帧头读满。
    private static func headerViolation(_ prefix: [UInt8]) -> Violation? {
        let magic = MatchRoomProtocol.magic
        for offset in 0 ..< min(prefix.count, magic.count) where prefix[offset] != magic[offset] {
            return .notARoomFrame(byte: offset)
        }
        if prefix.count > magic.count, prefix[magic.count] != MatchRoomProtocol.version {
            return .unsupportedVersion(prefix[magic.count])
        }
        if prefix.count >= MatchRoomProtocol.headerSize {
            let declared = Int(prefix[8]) << 8 | Int(prefix[9])
            if declared > MatchRoomProtocol.maxPayloadSize { return .oversized(declaredPayload: declared) }
        }
        return nil
    }
}

// MARK: - 描述符与线程

/// 套接字描述符的唯一持有者。对这个描述符的系统调用一律经 withSocket：标记关闭之后不再开始新的调用，
/// close 只等该描述符上进行中的调用返回才执行，而且只执行一次。号被系统分给别的套接字后，旧代码碰不到它。
/// 与 NT4Server 的 CloseOnce 是同一套做法（PR #135）。
/// 公开仅供行为测试：传输层与发现内部使用，应用层不需要直接持有它。
public final class MatchRoomSocketOwner: @unchecked Sendable {
    let fd: Int32
    private let condition = NSCondition()
    private let release: (Int32) -> Void
    private var closed = false
    private var didShutdown = false
    private var inFlight = 0
    /// 已有线程认领 close；系统调用可能正在执行，描述符编号随时可能被系统复用。
    private var closeClaimed = false
    /// close 已经返回，描述符确实交还系统。
    private var released = false
    /// 描述符交还系统之后要告诉的人：只登记一个、只通知一次，通知在锁外发出。
    private var releaseNotifier: (@Sendable () -> Void)?
    /// retire 等进行中调用返回的上限；超过就交给最后一个返回的调用去关闭。
    private static let drainTimeout: TimeInterval = 0.5

    public init(_ fd: Int32) {
        self.fd = fd
        self.release = SocketCompat.closeSocket
    }

    init(_ fd: Int32, release: @escaping (Int32) -> Void) {
        self.fd = fd
        self.release = release
    }

    public func withSocket<T>(_ body: (Int32) -> T) -> T? {
        condition.lock()
        if closed || released { condition.unlock(); return nil }
        inFlight += 1
        condition.unlock()
        let result = body(fd)
        condition.lock()
        inFlight -= 1
        // 最后一个返回的调用先在锁内认领 close，再到锁外执行；等待方只等实际交还。
        let claim = closed && inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
        return result
    }

    /// 标记关闭：之后不再开始新的调用；close 等进行中的调用返回后由最后一个返回者执行。
    public func retire() { retireLocked(shutdown: false) }

    /// 先 shutdown 再关闭，等排空。阻塞在 recv / send 上的调用在 macOS / Linux 上被 shutdown 叫醒，随即返回。
    /// Windows 上看版本：Windows Server 2025 上同样立刻返回（2026-12-07 实测，连接被中止，10053 / 10054）；
    /// Windows 11 build 26300 上 shutdown 不打断它们（2026-12-06 实测），调用要到自己的超时才返回。
    /// 传输层的套接字都设了收发超时，所以这里的等待在任何一端都有界。
    public func retireAfterShutdown() { retireLocked(shutdown: true) }

    /// 调用线程不能等的时候用（周期线程、读线程、本地操作要断开一条慢连接）：标记关闭并 shutdown，
    /// 有进行中的调用就把 close 交给最后返回的那一个，没有就当场关。任何情况下都立刻返回。
    /// 与 NT4Server 的 CloseOnce.shutdownWithoutWaiting 是同一做法。
    public func retireWithoutWaiting() { retireLocked(shutdown: true, drain: false) }

    /// 已被标记关闭（描述符可能还在等最后一次调用返回）。
    public var isRetired: Bool {
        condition.lock(); defer { condition.unlock() }
        return closed
    }

    /// 描述符已经交还给系统。
    public var isReleased: Bool {
        condition.lock(); defer { condition.unlock() }
        return released
    }

    /// 登记描述符交还之后的通知，返回登记上了没有。描述符已经交还的返回 false：没什么可等的了。
    /// 传输层把摘了牌的句柄记进待释放名单之前先来登记；交还之后的通知把句柄从名单里摘掉（#169）。
    func notifyOnRelease(_ notifier: @escaping @Sendable () -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if released { return false }
        releaseNotifier = notifier
        return true
    }

    /// 关闭分三步：closed 表示不再开始新调用；closeClaimed 表示某线程已认领 close；released 表示 close 已返回。
    /// - shutdown 持锁执行，而且只在还没人认领 close 时执行。认领之后描述符随时可能交还并复用，旧调用不得再碰这个编号。
    /// - 重复 retire 不重复 shutdown；带等待的关闭会继续等进行中调用和已认领的 close，不能一看 closed 就走人。
    /// - `drain` 为 false 时不等待；进行中的调用返回后会自己认领并关闭，描述符不会泄漏，也不会被关两次。
    private func retireLocked(shutdown: Bool, drain: Bool = true) {
        condition.lock()
        if released { condition.unlock(); return }
        closed = true
        if shutdown && !didShutdown && !closeClaimed {
            didShutdown = true
            SocketCompat.shutdownReadWrite(fd)
        }
        if drain {
            var deadline = Date().addingTimeInterval(Self.drainTimeout)
            while inFlight > 0 && !released && Date() < deadline { _ = condition.wait(until: deadline) }
            deadline = Date().addingTimeInterval(Self.drainTimeout)
            while closeClaimed && !released && Date() < deadline { _ = condition.wait(until: deadline) }
        }
        let claim = inFlight == 0 && !closeClaimed
        if claim { closeClaimed = true }
        condition.unlock()
        if claim { handBack() }
    }

    /// close 在锁外执行，返回后才置 released 并叫醒等待方。通知也在锁外发出：被通知的人要拿传输层状态锁，
    /// 而读句柄状态是先拿状态锁、再拿这里的锁；攥着这里的锁发通知会形成相反的锁顺序。
    private func handBack() {
        release(fd)
        condition.lock()
        released = true
        condition.broadcast()
        let notifier = releaseNotifier
        releaseNotifier = nil
        condition.unlock()
        notifier?()
    }
}

extension MatchRoomSocketOwner {
    /// 传输层还占着的套接字个数：名单里的（在册与排空中的连接，成员端是当前链路）、待释放名单里的、监听的一起数。
    /// 交还与「把它从待释放名单里摘掉」不是同一步，名单里的也要再看一眼（#169）。
    /// 同一个句柄可能同时挂在两处：出站队列溢出时写线程先收尾，把它记进待释放名单，调用方这时还没把连接从名单里
    /// 摘掉（#187）。按对象身份去重，只数一次。调用方持传输层的状态锁。
    static func openSocketCount(listed: [MatchRoomSocketOwner], retiring: [MatchRoomSocketOwner],
                                listening: MatchRoomSocketOwner?) -> Int {
        var seen = Set<ObjectIdentifier>()
        var open = 0
        for owner in listed + retiring + [listening].compactMap({ $0 }) where !owner.isReleased {
            if seen.insert(ObjectIdentifier(owner)).inserted { open += 1 }
        }
        return open
    }
}

/// 一个传输的全部后台线程。停掉之后可以等它们全部退出，也可以数还剩几个。
final class MatchRoomThreadGroup: @unchecked Sendable {
    private let condition = NSCondition()
    private var running = 0

    var activeCount: Int {
        condition.lock(); defer { condition.unlock() }
        return running
    }

    func spawn(named name: String, _ body: @escaping () -> Void) {
        condition.lock()
        running += 1
        condition.unlock()
        let thread = Thread { [self] in
            body()
            condition.lock()
            running -= 1
            condition.broadcast()
            condition.unlock()
        }
        thread.name = name
        thread.start()
    }

    /// 等全部线程结束。超时返回 false：还有线程没退出来。
    @discardableResult
    func waitAll(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while running > 0 && Date() < deadline { _ = condition.wait(until: deadline) }
        return running == 0
    }
}

// MARK: - 事件

/// 房主端看到的一条连接：地址、端口，以及它关联到的成员（nil = 还没入房）。
/// id 是连接序号：同一个地址断开再连，是另一个来源，不带任何旧身份。
public struct MatchRoomPeerInfo: Sendable, Hashable, CustomStringConvertible {
    public let id: UInt64
    public let address: String
    public let port: UInt16
    public let memberID: MatchRoomMemberID?

    public init(id: UInt64, address: String, port: UInt16, memberID: MatchRoomMemberID?) {
        self.id = id
        self.address = address
        self.port = port
        self.memberID = memberID
    }

    public var description: String {
        "#\(id) \(address):\(port)" + (memberID.map { " as \($0)" } ?? " (unassociated)")
    }
}

/// 房主端为什么关掉一条连接。
public enum MatchRoomPeerCloseReason: Sendable, Hashable, CustomStringConvertible {
    /// 对端正常关闭。
    case peerClosed
    /// 读失败，含连接被重置。
    case readFailed(Int32)
    /// 写失败，含发送超时。
    case writeFailed(Int32)
    /// 不是房间帧流：坏帧、超长，或者成员方向上不该出现的帧。附一句说明。
    case protocolViolation(String)
    /// 连上来太久没入房。
    case handshakeTimedOut
    /// 一帧读到一半，迟迟没读完。
    case frameStalled
    /// 未关联的连接超出上限。
    case handshakingLimit
    /// 这条连接的出站队列排满了：对端读得太慢。
    case sendQueueOverflow
    /// 这条连接出站队列里最早的一帧等得太久：对端跟不上房主的状态。
    case sendStalled
    /// 连接总数超出上限。
    case connectionLimit
    /// 同一个成员从新连接接回，旧连接让位。
    case superseded
    /// 成员离房，或身份保留到期被移除。
    case memberRemoved
    /// 房间关闭。
    case roomClosed
    /// 接口钉绑失败。
    case interfaceFailed(Int32)
    /// 房主停止传输。
    case stopped

    public var description: String {
        switch self {
        case .peerClosed: return "peer closed"
        case .readFailed(let code): return "read failed (errno \(code))"
        case .writeFailed(let code): return "write failed (errno \(code))"
        case .protocolViolation(let detail): return "protocol violation: \(detail)"
        case .handshakeTimedOut: return "joined nothing in time"
        case .frameStalled: return "a half-read frame never completed"
        case .handshakingLimit: return "too many handshaking connections"
        case .sendQueueOverflow: return "the outbound queue overflowed"
        case .sendStalled: return "the outbound queue fell too far behind"
        case .connectionLimit: return "too many connections"
        case .superseded: return "the same member came back on a new connection"
        case .memberRemoved: return "the member left or its reservation expired"
        case .roomClosed: return "room closed"
        case .interfaceFailed(let code): return "interface binding failed (errno \(code))"
        case .stopped: return "transport stopped"
        }
    }
}

/// 成员端为什么断开链路。每一条都是「明确断链」：不等心跳超时，当场按房主失联处理。
public enum MatchRoomLinkDropReason: Sendable, Hashable, CustomStringConvertible {
    /// 调用方明确告知链路已断（接口掉线、睡眠唤醒后换网）。
    case explicit
    /// 对端正常关闭。
    case peerClosed
    /// 读失败，含连接被重置。
    case readFailed(Int32)
    /// 写失败，含发送超时。
    case writeFailed(Int32)
    /// 不是房间帧流。
    case frameStreamViolation(MatchRoomFrameStream.Violation)
    /// 完整的一帧解不出来（校验和、保留位、字段取值）。
    case frameRejected(MatchRoomDecodeError)
    /// 房主方向上出现了命令帧。
    case commandFromHost
    /// 链路还在，却超时收不到房主任何一帧。
    case hostSilent
    /// 本机已不在房间里，链路不再需要。
    case notNeeded
    /// 停止传输。
    case stopped

    public var description: String {
        switch self {
        case .explicit: return "link dropped by the caller"
        case .peerClosed: return "host closed the connection"
        case .readFailed(let code): return "read failed (errno \(code))"
        case .writeFailed(let code): return "write failed (errno \(code))"
        case .frameStreamViolation(let violation): return "\(violation)"
        case .frameRejected(let error): return "frame rejected: \(error)"
        case .commandFromHost: return "the host sent a command"
        case .hostSilent: return "link up but the host stays silent"
        case .notNeeded: return "no longer in a room"
        case .stopped: return "transport stopped"
        }
    }
}

/// 传输层的观测事件，给日志、诊断与测试用。在后台线程上回调，不持锁。
public enum MatchRoomTransportEvent: Sendable, Hashable, CustomStringConvertible {
    case listening(MatchRoomTransportEndpoint)
    case peerConnected(MatchRoomPeerInfo)
    case peerClosed(MatchRoomPeerInfo, MatchRoomPeerCloseReason)
    /// 只回给当事人的帧发不出去：发出那条命令的连接已经断了。帧被丢弃，不改走广播。
    case unicastUndeliverable
    /// 一整帧解不出来，连接因此被关闭。
    case frameRejected(MatchRoomPeerInfo, MatchRoomDecodeError)
    /// 字节流不是房间帧流，连接因此被关闭。
    case frameStreamViolation(MatchRoomPeerInfo, MatchRoomFrameStream.Violation)
    /// 房主在成员方向上收到了一帧事件，连接因此被关闭。
    case eventFromPeer(MatchRoomPeerInfo)
    /// 关连接之后给写线程留的排空时限到了，周期线程不再等这条连接：剩下的帧作废，套接字 shutdown 并标记关闭。
    /// 描述符由还卡在它上面的那次发送返回时收尾，那之前它照样计入 resources.openSockets。
    /// 接管本身与那次发送什么时候回来无关，所以「接管了没有」看这个事件，不看 openSockets 降没降（#170）。
    case peerAbandoned(MatchRoomPeerInfo)
    /// accept 出错，监听保留并重试。
    case acceptFailed(Int32)
    /// 新接入的连接钉不住网卡，已关闭。
    case acceptedInterfaceFailed(Int32)
    /// 房间的状态机发出了命令帧——房主不发命令。只可能是程序错误。
    case commandFromRoomCore
    /// 成员端的状态机发出了事件帧——成员不发事件。只可能是程序错误。
    case eventFromMember
    /// 状态机自己发出的消息编不出来。只可能是程序错误。
    case encodeFailed
    /// 接口钉不住，出站按系统路由。
    case interfacePinFailed(Int32)
    // 成员端
    case linkUp(MatchRoomTransportEndpoint)
    case linkDown(MatchRoomLinkDropReason)
    case connectFailed(Int32)
    case bindingFailed(MatchRoomTransportError)
    /// stop() 等了之后仍有后台线程没退出。
    case threadsLingered

    public var description: String {
        switch self {
        case .listening(let endpoint): return "listening on \(endpoint)"
        case .peerConnected(let peer): return "peer connected: \(peer)"
        case .peerClosed(let peer, let reason): return "peer closed: \(peer) — \(reason)"
        case .unicastUndeliverable: return "a reply addressed to one sender could not be delivered and was dropped"
        case .frameRejected(let peer, let error): return "\(peer) sent a frame that does not decode: \(error)"
        case .frameStreamViolation(let peer, let violation): return "\(peer) broke the frame stream: \(violation)"
        case .eventFromPeer(let peer): return "\(peer) sent an event; only commands travel toward the host"
        case .peerAbandoned(let peer): return "gave up waiting for \(peer) to drain; its socket is marked closed"
        case .acceptFailed(let code): return "accept failed (errno \(code)); keeping the listener and retrying"
        case .acceptedInterfaceFailed(let code): return "an accepted connection could not be pinned to its interface (errno \(code)) and was closed"
        case .commandFromRoomCore: return "the room core emitted a command; the host never sends commands"
        case .eventFromMember: return "the room core emitted an event; a member never sends events"
        case .encodeFailed: return "the room core refused to encode its own message"
        case .interfacePinFailed(let code): return "could not pin the interface (errno \(code)); using system routing"
        case .linkUp(let endpoint): return "link up: \(endpoint)"
        case .linkDown(let reason): return "link down: \(reason)"
        case .connectFailed(let code): return "connect failed (errno \(code))"
        case .bindingFailed(let error): return "\(error)"
        case .threadsLingered: return "background threads were still running when stop() gave up waiting"
        }
    }
}

// MARK: - 房主端

/// 一条连接的出站队列：有界（帧数与字节数）。写往这条连接的帧一律经它排队，由这条连接专用的写线程
/// 按入队顺序发出——同一条连接上帧的顺序就是房主状态变更的顺序；调用线程（驱动周期、读线程、本地操作）只入队，
/// 不被慢客户端拖住。与 NT4Server 的 OutboundQueue（PR #135）是同一套做法，另有两样房间用得上的：排队时限与关连接时的有界排空。
final class MatchRoomOutbox: @unchecked Sendable {
    enum Enqueue {
        case enqueued
        /// 队列满了：没发的帧作废，这条连接不再收任何东西，由调用方断开它
        case overflowed
        /// 队列已经在收了：先前溢出过，或者连接正在关
        case closed
    }

    enum Next {
        /// 当前排着的全部帧，合并成一次写。
        case frames(Data)
        /// 这一阵没有帧，队列还开着。
        case idle
        /// 队列关了，没有东西可发，或者排空的时限到了。
        case done
    }

    private let condition = NSCondition()
    /// 时限都按它算：传输层注入的单调时钟。不看墙上时间——校时、睡眠唤醒都不该让排队时限或排空时限凭空到期或凭空作废。
    private let clock: any MatchRoomClock
    private var frames: [Data] = []
    private var pendingBytes = 0
    /// 最早一帧排进来的时刻；队列空着时为 nil。
    private var oldestQueuedAt: TimeInterval?
    private var closed = false
    /// 关连接之后还允许把排着的帧发到什么时候；nil = 不等。
    private var drainDeadline: TimeInterval?

    init(clock: any MatchRoomClock) {
        self.clock = clock
    }

    /// 永不阻塞：要么排上，要么当场报溢出。
    func enqueue(_ frame: Data, frameLimit: Int, byteLimit: Int) -> Enqueue {
        condition.lock(); defer { condition.unlock() }
        if closed { return .closed }
        if frames.count >= frameLimit || pendingBytes + frame.count > byteLimit {
            // 溢出即终止：这条连接的状态已经对不上了，发一半不如不发
            abandonLocked()
            return .overflowed
        }
        if frames.isEmpty { oldestQueuedAt = clock.now() }
        frames.append(frame)
        pendingBytes += frame.count
        condition.broadcast()
        return .enqueued
    }

    /// 不再收帧。`drain` 大于 0 时，已经排着的帧还给发这么久——关连接前排上的 roomClosed 要送到；
    /// 到时限还发不完就作废。不大于 0 时立刻全部作废。
    func close(drain: TimeInterval) {
        condition.lock(); defer { condition.unlock() }
        closed = true
        if drain > 0 {
            drainDeadline = clock.now() + drain
        } else {
            abandonLocked()
        }
        condition.broadcast()
    }

    /// 不再收帧，排着的帧全部作废，叫醒写线程。
    func drop() {
        condition.lock(); defer { condition.unlock() }
        abandonLocked()
    }

    private func abandonLocked() {
        frames.removeAll(keepingCapacity: true)
        pendingBytes = 0
        oldestQueuedAt = nil
        drainDeadline = nil
        closed = true
        condition.broadcast()
    }

    /// 取当前排着的全部帧；没有就等着，最多等 `waiting` 秒。
    func next(waiting: TimeInterval) -> Next {
        condition.lock(); defer { condition.unlock() }
        // 等帧来的这段时间按真实时间等：只是给写线程定一个醒来的时刻，不是协议上的时限
        let wakeAt = Date().addingTimeInterval(waiting)
        while frames.isEmpty {
            guard !closed else { return .done }
            if Date() >= wakeAt { return .idle }
            _ = condition.wait(until: wakeAt)
        }
        // 关连接之后的排空时限到了：剩下的帧作废
        if closed, let deadline = drainDeadline, clock.now() >= deadline {
            abandonLocked()
            return .done
        }
        var data = Data()
        for frame in frames { data.append(frame) }
        frames.removeAll(keepingCapacity: true)
        pendingBytes = 0
        oldestQueuedAt = nil
        return .frames(data)
    }

    /// 最早一帧已经等了多久；队列空着时为 nil。
    func oldestWait() -> TimeInterval? {
        condition.lock(); defer { condition.unlock() }
        guard let since = oldestQueuedAt else { return nil }
        return clock.now() - since
    }

    /// 关连接之后的排空时限到了。不看队列里还剩不剩帧：写线程可能已经把最后一批整个抽走、正卡在它的发送上。
    func drainExpired() -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard let deadline = drainDeadline else { return false }
        return clock.now() >= deadline
    }
}

/// 一条已接入的连接。
final class MatchRoomPeerConnection: @unchecked Sendable {
    let id: UInt64
    let address: String
    let port: UInt16
    let owner: MatchRoomSocketOwner
    /// 要发给对端的帧都在这里排队，由这条连接的写线程发出。
    let outbox: MatchRoomOutbox
    /// 接入时刻。
    let openedAt: TimeInterval
    /// 已关联到的成员。nil = 未关联。由传输的状态锁保护。
    var memberID: MatchRoomMemberID?
    /// 一帧读到一半的起始时刻；没有半帧时为 nil。由状态锁保护。
    var frameStartedAt: TimeInterval?
    /// 共享入口已经读下的字节，必须由本连接的读取线程按原顺序继续分帧。
    var initialBytes: [UInt8] = []

    init(id: UInt64, address: String, port: UInt16, owner: MatchRoomSocketOwner, openedAt: TimeInterval, clock: any MatchRoomClock) {
        self.id = id
        self.address = address
        self.port = port
        self.owner = owner
        self.openedAt = openedAt
        self.outbox = MatchRoomOutbox(clock: clock)
    }

    var info: MatchRoomPeerInfo { MatchRoomPeerInfo(id: id, address: address, port: port, memberID: memberID) }
}

/// 房主端的传输：持有 MatchRoomHost，监听 TCP，为每条连接跑一个读线程，按固定周期驱动 poll(at:)。
///
/// 所有回调（onOutput / onEvent / onCommand）都在后台线程上发出、不持锁，必须在 start() 之前设置好。
public final class MatchRoomHostTransport: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var binding: MatchRoomTransportBinding = .any
        public var port: UInt16 = MatchRoomTransportDefaults.port
        /// 驱动 poll(at:) 的周期。必须为正，且不长于心跳周期。
        public var tickInterval: TimeInterval
        public var limits = MatchRoomTransportLimits()

        public init(binding: MatchRoomTransportBinding = .any, port: UInt16 = MatchRoomTransportDefaults.port,
                    tickInterval: TimeInterval, limits: MatchRoomTransportLimits = MatchRoomTransportLimits()) {
            self.binding = binding
            self.port = port
            self.tickInterval = tickInterval
            self.limits = limits
        }

        /// 默认配置。驱动周期取「等待开赛重发周期」与心跳周期的小者再除以四，夹在 20 毫秒与心跳周期之间；
        /// 护栏跟着时间参数走：未关联连接的入房时限 = 入房超时 + 1 秒，半帧时限 = 入房超时。
        public static func `default`(timings: MatchRoomTimings,
                                     binding: MatchRoomTransportBinding = .any,
                                     port: UInt16 = MatchRoomTransportDefaults.port) -> Configuration {
            var limits = MatchRoomTransportLimits()
            limits.handshakeTimeout = timings.joinTimeout + 1
            limits.frameCompletionTimeout = timings.joinTimeout
            return Configuration(binding: binding, port: port,
                                 tickInterval: MatchRoomHostTransport.defaultTickInterval(for: timings), limits: limits)
        }
    }

    /// 跟随时间参数的默认驱动周期。
    static func defaultTickInterval(for timings: MatchRoomTimings) -> TimeInterval {
        min(max(0.02, min(timings.armingInterval, timings.heartbeatInterval) / 4), timings.heartbeatInterval)
    }

    public let timings: MatchRoomTimings
    public let configuration: Configuration

    /// 读线程、ticker 与网络命令产生的本机输出（状态机的 local / disableAndAbort）。后台线程，不持锁。
    public var onOutput: (([MatchRoomOutput]) -> Void)?
    public var onEvent: ((MatchRoomTransportEvent) -> Void)?
    /// 观测：每收到一条命令，在裁决之前。后台线程，不持锁。
    public var onCommand: ((MatchRoomCommand, MatchRoomSender, MatchRoomPeerInfo) -> Void)?

    private let clock: any MatchRoomClock
    private let state = NSCondition()
    private var host: MatchRoomHost
    private var listener: MatchRoomSocketOwner?
    private var listenerBorrowed = false
    private var connections: [MatchRoomPeerConnection] = []
    /// 已经关了、但写线程还在把排着的帧发完的连接。
    private var draining: [MatchRoomPeerConnection] = []
    /// 已经从名单里摘掉、描述符还没交还的句柄。连接收尾一律先摘牌、后关描述符：写线程（或接入门线程）还卡在
    /// 它最后的一次调用上时，描述符要等那次调用返回才关，这期间它照样算在本传输手里（#169）。
    /// 句柄一交还，MatchRoomSocketOwner 的通知把它从这儿摘掉。由状态锁保护。
    private var retiring: [MatchRoomSocketOwner] = []
    private var nextConnectionID: UInt64 = 1
    private var runningFlag = false
    private var lifecycleGeneration: UInt64 = 0
    private var boundEndpointValue: MatchRoomTransportEndpoint?
    private let threads = MatchRoomThreadGroup()

    /// 一次状态机调用产生的全部待办：交给上层的输出、要关的连接、观测事件。要发的帧在状态锁内直接排进各连接的队列。
    private struct Batch {
        var outputs: [MatchRoomOutput] = []
        var closing: [(connection: MatchRoomPeerConnection, reason: MatchRoomPeerCloseReason)] = []
        /// 排空的时限过了、还没发完的连接：现在就关。
        var abandoning: [MatchRoomPeerConnection] = []
        var events: [MatchRoomTransportEvent] = []
    }

    private static let acceptPollIntervalMs = 100
    private static let readerPollIntervalMs = 100
    private static let writerPollInterval: TimeInterval = 0.1
    /// 关连接之后，写线程最多还用这么久把排着的帧发完。
    private static let gracefulDrain: TimeInterval = 0.5
    /// 关掉之后要让写线程把排着的帧发完的原因：刚排上的帧对端必须收到。
    private static let flushesBeforeClose: Set<MatchRoomPeerCloseReason> = [.roomClosed, .memberRemoved, .superseded]
    private static let receiveTimeoutMicros = 100_000
    private static let readChunkSize = 4096

    public init(random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings(),
                configuration: Configuration? = nil) {
        let resolved = configuration ?? .default(timings: timings)
        self.timings = timings
        self.configuration = resolved
        self.clock = clock
        self.host = MatchRoomHost(random: random, clock: clock, timings: timings)
    }

    // MARK: 生命周期

    /// 开始监听。返回实际的入口（端口填 0 时是内核分配的那个）。
    @discardableResult
    public func start() throws -> MatchRoomTransportEndpoint {
        try validate()
        state.lock()
        if runningFlag, let endpoint = boundEndpointValue {
            state.unlock()
            return endpoint
        }
        // 先占位：并发的第二次 start() 不会同时再开一个监听
        runningFlag = true
        boundEndpointValue = nil
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        state.unlock()

        let opened: (MatchRoomSocketOwner, MatchRoomTransportEndpoint)
        do {
            opened = try openListener()
        } catch {
            state.lock()
            runningFlag = false
            state.unlock()
            throw error
        }
        state.lock()
        // 占位之后被 stop() 叫停：监听刚开好也得关掉
        guard runningFlag, generation == lifecycleGeneration else {
            state.unlock()
            opened.0.retireAfterShutdown()
            throw MatchRoomTransportError.listenFailed(code: SocketCompat.ebadf)
        }
        listener = opened.0
        listenerBorrowed = false
        boundEndpointValue = opened.1
        state.unlock()
        emit(.listening(opened.1))
        threads.spawn(named: "MatchSticks.RoomHostTicker") { [weak self] in self?.tickLoop(generation: generation) }
        threads.spawn(named: "MatchSticks.RoomHostAcceptor") { [weak self] in self?.acceptLoop(generation: generation) }
        return opened.1
    }

    /// 开监听：建套接字、按绑定钉接口并绑端口、listen。任何一步失败都先把套接字关掉再抛错。
    private func openListener() throws -> (MatchRoomSocketOwner, MatchRoomTransportEndpoint) {
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else { throw MatchRoomTransportError.socketCreationFailed(SocketCompat.lastError) }
        let listener = MatchRoomSocketOwner(fd)
        switch MatchRoomBindingResolver.resolve(configuration.binding) {
        case .failure(let error):
            listener.retire()
            throw error
        case .success(let resolved):
            SocketCompat.setReuseAddress(fd)
            let bound = listener.withSocket { MatchRoomBindingResolver.bind(resolved, port: configuration.port, to: $0) }
            guard let bound, bound.bindCode == nil else {
                let code = bound?.bindCode ?? SocketCompat.lastError
                listener.retire()
                throw MatchRoomTransportError.bindFailed(host: resolved.addressString, port: configuration.port, code: code)
            }
            if let pinCode = bound.pinCode { emit(.interfacePinFailed(pinCode)) }
        }
        let listening = listener.withSocket { SocketCompat.listenSocket($0, backlog: Int32(configuration.limits.acceptBacklog)) } ?? -1
        guard listening == 0 else {
            let code = SocketCompat.lastError
            listener.retire()
            throw MatchRoomTransportError.listenFailed(code: code)
        }
        guard var local = listener.withSocket({ SocketCompat.localAddress($0) }) ?? nil,
              listener.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
            let code = SocketCompat.lastError
            listener.retire()
            throw MatchRoomTransportError.listenFailed(code: code)
        }
        let endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &local), port: SocketCompat.port(of: local))
        return (listener, endpoint)
    }

    /// 由共享版本入口接管监听时使用。这里只启动房间状态周期，不再绑定第二个入口。
    func start(using listener: MatchRoomSocketOwner, endpoint: MatchRoomTransportEndpoint) throws {
        try validate()
        state.lock()
        if runningFlag {
            state.unlock()
            throw MatchRoomTransportError.invalidLimits
        }
        runningFlag = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        self.listener = listener
        listenerBorrowed = true
        boundEndpointValue = endpoint
        state.unlock()
        emit(.listening(endpoint))
        threads.spawn(named: "MatchSticks.RoomHostTicker") { [weak self] in self?.tickLoop(generation: generation) }
    }

    /// 关房（开着房时成员先收到 roomClosed），然后停监听、关掉全部连接、等后台线程退出。
    @discardableResult
    public func stop() -> [MatchRoomOutput] {
        let outputs = isHosting ? closeRoom() : []
        state.lock()
        runningFlag = false
        lifecycleGeneration &+= 1
        let listener = self.listener
        let releaseListener = !listenerBorrowed
        listenerBorrowed = false
        self.listener = nil
        // 开着的与排空中的都接过来：上面的 closeRoom() 刚把它们挪进了 draining，只看 connections 一条也看不到。
        // 运行标志已经放倒，周期线程随即退出，再没有人去切断排空中的连接——这里不管，就没人管了。
        var remaining = connections
        remaining += draining
        connections.removeAll()
        draining.removeAll()
        for connection in remaining { connection.memberID = nil }
        // 摘牌不等于放掉：下面最多再等一个排空上限，写线程或接入门线程还卡在这些句柄上的，交还之前继续计入 openSockets
        if releaseListener, let listener { holdUntilReleasedLocked(listener) }
        for connection in remaining { holdUntilReleasedLocked(connection.owner) }
        state.unlock()
        if releaseListener { listener?.retireAfterShutdown() }
        // 各连接的写线程把排着的帧（比如刚排上的 roomClosed）按有界排空发完，自己关描述符、退出。
        // 最多等一个排空上限（按真实时间等：这是等线程，不是协议上的时限）。还没收尾的多半正卡在一次发送上：
        // 现在就 shutdown，不等。macOS / Linux 上它随即被叫醒；Windows 上看版本，有的随即被叫醒，有的要到发送超时才返回。
        // 两条路它都自己收尾。
        for connection in remaining { connection.outbox.close(drain: Self.gracefulDrain) }
        var stuck = remaining
        let drainUntil = Date().addingTimeInterval(Self.gracefulDrain)
        while Date() < drainUntil {
            stuck = stuck.filter { !$0.owner.isReleased }
            if stuck.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        stuck = stuck.filter { !$0.owner.isReleased }
        for connection in stuck {
            connection.outbox.drop()
            connection.owner.retireWithoutWaiting()
        }
        // 等线程也要有界：等不到就如实上报，与成员端的 stop() 一样。
        var tail = Batch()
        if !threads.waitAll(timeout: 3) { tail.events.append(.threadsLingered) }
        deliver(tail)
        return outputs
    }

    private func validate() throws {
        let tick = configuration.tickInterval
        guard tick.isFinite, tick > 0, tick <= timings.heartbeatInterval else {
            throw MatchRoomTransportError.invalidTickInterval(tick)
        }
        guard configuration.limits.isValid else { throw MatchRoomTransportError.invalidLimits }
    }

    // MARK: 只读视图

    public var isRunning: Bool {
        state.lock()
        defer { state.unlock() }
        return runningFlag
    }

    public var boundEndpoint: MatchRoomTransportEndpoint? {
        state.lock()
        defer { state.unlock() }
        return boundEndpointValue
    }

    public var isHosting: Bool {
        state.lock()
        defer { state.unlock() }
        return host.isHosting
    }

    public var roomCode: MatchRoomCode? {
        state.lock()
        defer { state.unlock() }
        return host.roomCode
    }

    public var roomID: MatchRoomID? {
        state.lock()
        defer { state.unlock() }
        return host.roomID
    }

    public var snapshot: MatchRoomSnapshot? {
        state.lock()
        defer { state.unlock() }
        return host.snapshot
    }

    public var canStart: Bool {
        state.lock()
        defer { state.unlock() }
        return host.canStart
    }

    /// 当前保持的全部连接及其关联到的成员。
    public var peers: [MatchRoomPeerInfo] {
        state.lock()
        defer { state.unlock() }
        return connections.map(\.info)
    }

    /// 局域网发现要对外说的三样东西：房间码、房主显示名、房间端口。没开放房间时为 nil。
    public var advertisedRoom: MatchRoomDiscoveryRoomInfo? {
        state.lock()
        defer { state.unlock() }
        guard host.isHosting, let code = host.roomCode, let port = boundEndpointValue?.port,
              let name = host.members.first(where: \.isHost)?.name else { return nil }
        return MatchRoomDiscoveryRoomInfo(code: code, hostName: name, port: port)
    }

    public var resources: MatchRoomTransportResources {
        state.lock()
        let open = MatchRoomSocketOwner.openSocketCount(listed: (connections + draining).map(\.owner), retiring: retiring,
                                                        listening: listener)
        state.unlock()
        return MatchRoomTransportResources(openSockets: open, liveThreads: threads.activeCount)
    }

    public var connectionResources: MatchRoomTransportResources {
        state.lock()
        let open = MatchRoomSocketOwner.openSocketCount(listed: (connections + draining).map(\.owner),
                                                        retiring: retiring, listening: nil)
        state.unlock()
        return MatchRoomTransportResources(openSockets: open, liveThreads: threads.activeCount)
    }

    // MARK: 房主本地操作
    // 与 MatchRoomHost 的同名方法一一对应：立即产生的本机输出返回给调用方，要发的帧直接发出。

    @discardableResult
    public func createRoom(name: String) -> [MatchRoomOutput] {
        perform { host, now in host.createRoom(name: name, at: now) }
    }

    @discardableResult
    public func setReady(_ ready: Bool) -> [MatchRoomOutput] {
        perform { host, now in host.setReady(ready, at: now) }
    }

    /// 给成员换站位。目标站位已被占用时拒绝；只有大厅里可以改。
    @discardableResult
    public func assign(_ target: MatchRoomMemberID, to station: AllianceStation) -> [MatchRoomOutput] {
        perform { host, now in host.assign(target, to: station, at: now) }
    }

    @discardableResult
    public func setEditGrant(_ allowed: Bool, for target: MatchRoomMemberID, phase: MatchRoomPhase) -> [MatchRoomOutput] {
        perform { host, now in host.setEditGrant(allowed, for: target, phase: phase, at: now) }
    }

    @discardableResult
    public func setDuration(_ seconds: Int, for phase: MatchRoomPhase) -> [MatchRoomOutput] {
        perform { host, now in host.setDuration(seconds, for: phase, at: now) }
    }

    @discardableResult
    public func startMatch() -> [MatchRoomOutput] {
        perform { host, now in host.startMatch(at: now) }
    }

    @discardableResult
    public func abortMatch() -> [MatchRoomOutput] {
        perform { host, now in host.abortMatch(at: now) }
    }

    @discardableResult
    public func returnToLobby() -> [MatchRoomOutput] {
        perform { host, now in host.returnToLobby(at: now) }
    }

    @discardableResult
    public func closeRoom() -> [MatchRoomOutput] {
        perform { host, now in host.closeRoom(at: now) }
    }

    /// 房主把指定成员移出房间：移出名单与当前局次、作废重连凭证、广播新快照，并排空后关闭该成员连接。
    @discardableResult
    public func removeMember(_ target: MatchRoomMemberID) -> [MatchRoomOutput] {
        perform { host, now in host.removeMember(target, at: now) }
    }

    /// 跑一次房主的周期推进。正常由内部 ticker 调用；测试与同步驱动可以自己调。
    @discardableResult
    public func poll() -> [MatchRoomOutput] {
        var batch = Batch()
        state.lock()
        let now = clock.now()
        routeLocked(host.poll(at: now), origin: nil, at: now, batch: &batch)
        retireStaleLocked(at: now, batch: &batch)
        state.unlock()
        retire(batch.closing)
        abandon(batch.abandoning)
        deliver(batch)
        return batch.outputs
    }

    @discardableResult
    private func perform(_ body: (inout MatchRoomHost, TimeInterval) -> [MatchRoomOutput]) -> [MatchRoomOutput] {
        var batch = Batch()
        state.lock()
        let now = clock.now()
        routeLocked(body(&host, now), origin: nil, at: now, batch: &batch)
        state.unlock()
        retire(batch.closing)
        deliver(batch)
        return batch.outputs
    }

    // MARK: 内部：状态机之后的分拣

    /// 把状态机的输出分拣：要发的帧、交给上层的输出、要关的连接。裁决本身已经由 MatchRoomHost 做完，
    /// 这里只决定每一帧往哪条连接写。
    private func routeLocked(_ outputs: [MatchRoomOutput], origin: MatchRoomPeerConnection?, at now: TimeInterval,
                             batch: inout Batch) {
        for output in outputs {
            switch output {
            case .transmit(.event(let event)):
                guard let data = try? MatchRoomFrame.encode(.event(event)) else {
                    batch.events.append(.encodeFailed)
                    continue
                }
                switch event.header.audience {
                case .sender:
                    // 只回给当事人的帧只走发出那条命令的连接。那条连接已经不在了就丢弃——
                    // 入房确认带着重连凭证，绝不能改走广播。
                    guard let origin, connections.contains(where: { $0 === origin }) else {
                        batch.events.append(.unicastUndeliverable)
                        continue
                    }
                    if case .joined(_, let memberID, _, _, _) = event {
                        associateLocked(origin, with: memberID, batch: &batch)
                    }
                    enqueueLocked(data, on: origin, batch: &batch)
                case .broadcast:
                    // 广播只发给已经关联到在册成员的连接：没入房的连接什么也收不到。
                    for connection in connections where connection.memberID != nil {
                        enqueueLocked(data, on: connection, batch: &batch)
                    }
                }
            case .transmit(.command):
                // 房主不发命令；成员方向上才有命令
                batch.events.append(.commandFromRoomCore)
            default:
                batch.outputs.append(output)
            }
        }
        reconcileLocked(batch: &batch)
    }

    /// 把一帧排进这条连接的出站队列。调用方持状态锁：同一条连接上的帧因此按房主状态的变更顺序入队。
    /// 排不下说明对端读得太慢：当场断开这条连接，不让它拖住别人。
    private func enqueueLocked(_ data: Data, on connection: MatchRoomPeerConnection, batch: inout Batch) {
        switch connection.outbox.enqueue(data, frameLimit: configuration.limits.sendQueueFrames,
                                         byteLimit: configuration.limits.sendQueueBytes) {
        case .enqueued:
            break
        case .overflowed:
            batch.closing.append((connection, .sendQueueOverflow))
        case .closed:
            // 这条连接已经在收了：先前溢出过，或者排队的关闭还没执行到
            break
        }
    }

    /// 房主为这条连接确认了入房 / 重连：从现在起，这条连接就是该成员。
    /// 同一个身份同一时刻只认一条连接——凭同一凭证从新连接接回时，旧连接让位并关闭，
    /// 否则两条连接都能以这个成员的身份发命令。
    private func associateLocked(_ connection: MatchRoomPeerConnection, with memberID: MatchRoomMemberID,
                                 batch: inout Batch) {
        for other in connections where other !== connection && other.memberID == memberID {
            other.memberID = nil
            batch.closing.append((other, .superseded))
        }
        connection.memberID = memberID
    }

    /// 每一次状态机调用之后核对关联表：身份已经不在房主名单里的连接，立刻解除关联。
    /// 这一条覆盖成员离房、身份保留到期被移除与关房——旧连接不能继续顶着已经离场的身份发命令，
    /// 也不再收到任何广播。
    private func reconcileLocked(batch: inout Batch) {
        guard host.isHosting else {
            for connection in connections where connection.memberID != nil {
                connection.memberID = nil
                batch.closing.append((connection, .roomClosed))
            }
            return
        }
        let roster = Set(host.members.map(\.id))
        for connection in connections {
            if let memberID = connection.memberID, !roster.contains(memberID) {
                connection.memberID = nil
                batch.closing.append((connection, .memberRemoved))
            }
        }
    }

    /// 周期性护栏：连上来太久没入房的、一帧读了一半迟迟读不完的、未关联数量超限的连接，关掉。
    private func retireStaleLocked(at now: TimeInterval, batch: inout Batch) {
        var handshaking: [MatchRoomPeerConnection] = []
        for connection in connections {
            if connection.memberID == nil { handshaking.append(connection) }
            if let since = connection.frameStartedAt, now - since >= configuration.limits.frameCompletionTimeout {
                batch.closing.append((connection, .frameStalled))
            }
        }
        for connection in handshaking {
            if now - connection.openedAt >= configuration.limits.handshakeTimeout {
                batch.closing.append((connection, .handshakeTimedOut))
            }
        }
        // 未关联的连接只留最早的那几个，多出来的（最新的）关闭
        if handshaking.count > configuration.limits.maxHandshaking {
            for connection in handshaking.dropFirst(configuration.limits.maxHandshaking) {
                batch.closing.append((connection, .handshakingLimit))
            }
        }
        // 排队时限：这条连接最早的一帧等得太久，对端已经跟不上房主的状态——不能让它按过期状态行事，断开
        for connection in connections {
            if let waited = connection.outbox.oldestWait(), waited >= configuration.limits.sendStallTimeout {
                batch.closing.append((connection, .sendStalled))
            }
        }
        // 关连接之后的排空到点了：不再等，现在就关。不看队列里还剩不剩帧——写线程可能已经把最后一批（含 roomClosed）
        // 整个抽走、正卡在它上面；连接还在排空名单里，就说明它还没收尾。
        // 写线程若正卡在一次发送上，macOS / Linux 与 Windows Server 2025 上被 shutdown 叫醒；Windows 11 build 26300 上
        // shutdown 不打断它，它到发送超时才返回。两条路随后都自己收尾。
        batch.abandoning += draining.filter { $0.outbox.drainExpired() }
    }

    // MARK: 内部：线程

    private func tickLoop(generation: UInt64) {
        let interval = configuration.tickInterval
        while true {
            state.lock()
            let active = runningFlag && generation == lifecycleGeneration
            state.unlock()
            guard active else { return }
            Thread.sleep(forTimeInterval: interval)
            var batch = Batch()
            state.lock()
            guard runningFlag, generation == lifecycleGeneration else { state.unlock(); return }
            let now = clock.now()
            routeLocked(host.poll(at: now), origin: nil, at: now, batch: &batch)
            retireStaleLocked(at: now, batch: &batch)
            state.unlock()
            retire(batch.closing)
            abandon(batch.abandoning)
            deliver(batch)
        }
    }

    private func acceptLoop(generation: UInt64) {
        var failures = 0
        while true {
            state.lock()
            let active = runningFlag && generation == lifecycleGeneration
            let listener = self.listener
            state.unlock()
            guard active, let listener else { return }
            // 监听套接字是非阻塞的，等待用有界 poll：stop() 之后这个循环最多再等一个周期就退出。
            guard let readable = listener.withSocket({ SocketCompat.waitReadable($0, timeoutMs: Self.acceptPollIntervalMs) }) else {
                return
            }
            guard readable else { continue }
            let accepted = listener.withSocket { SocketCompat.acceptSocket($0) } ?? -1
            guard accepted >= 0 else {
                let code = SocketCompat.lastError
                if SocketCompat.wouldBlock(code) { continue }
                // accept 出错（描述符耗尽、被信号打断、连接被重置…）不拆监听：退避后继续等。
                failures += 1
                if failures == 1 { emit(.acceptFailed(code)) }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            failures = 0
            admit(accepted)
        }
    }

    /// 一条新连接：套好发送/接收超时，钉在它进来的那块网卡上，然后登记。
    func admit(_ fd: Int32, initialBytes: [UInt8] = [], owner existingOwner: MatchRoomSocketOwner? = nil) {
        let owner = existingOwner ?? MatchRoomSocketOwner(fd)
        _ = owner.withSocket { SocketCompat.setBlocking($0) }
        _ = owner.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 0, microseconds: Self.receiveTimeoutMicros) }
        // 秒与微秒拆开给：毫秒数到 1000 以上时，全塞进微秒就不是 timeval 认的值
        _ = owner.withSocket {
            SocketCompat.setSendTimeout($0, seconds: configuration.limits.sendTimeoutMs / 1000,
                                         microseconds: (configuration.limits.sendTimeoutMs % 1000) * 1000)
        }
        _ = owner.withSocket { SocketCompat.setNoDelay($0) }
        // 把这条连接钉在它进来的那块网卡上：回包不走系统默认路由
        if case .failed(let code)? = owner.withSocket({ DirectInterface.bindAccepted(fd: $0) }) {
            owner.retireAfterShutdown()
            emit(.acceptedInterfaceFailed(code))
            return
        }
        var peerText = "?"
        var peerPort: UInt16 = 0
        if var peer = owner.withSocket({ SocketCompat.peerAddress($0) }) ?? nil {
            peerText = SocketCompat.ipString(of: &peer)
            peerPort = SocketCompat.port(of: peer)
        }

        state.lock()
        let generation = lifecycleGeneration
        if !runningFlag {
            state.unlock()
            owner.retireAfterShutdown()
            return
        }
        guard connections.count < configuration.limits.maxConnections else {
            state.unlock()
            owner.retireAfterShutdown()
            emit(.peerClosed(MatchRoomPeerInfo(id: 0, address: peerText, port: peerPort, memberID: nil), .connectionLimit))
            return
        }
        // 未关联的连接（连上了还没入房或重连）在收下的这一刻就设限。只靠周期护栏的话，多出来的连接已经登记、
        // 已经起了读线程，至少还能活到下一个周期——连得足够密，它们就一直占着名额。超限的当场关：不登记、不起读线程。
        // 留的是最早的那几条，与周期护栏保留的对象一致。
        let handshaking = connections.reduce(0) { $0 + ($1.memberID == nil ? 1 : 0) }
        guard handshaking < configuration.limits.maxHandshaking else {
            state.unlock()
            owner.retireAfterShutdown()
            emit(.peerClosed(MatchRoomPeerInfo(id: 0, address: peerText, port: peerPort, memberID: nil), .handshakingLimit))
            return
        }
        let connection = MatchRoomPeerConnection(id: nextConnectionID, address: peerText, port: peerPort, owner: owner,
                                                 openedAt: clock.now(), clock: clock)
        connection.initialBytes = initialBytes
        nextConnectionID &+= 1
        connections.append(connection)
        let info = connection.info
        // 读线程与写线程在解锁前起：登记进去的连接一定带着自己的写线程，之后关闭时才找得到人收尾
        threads.spawn(named: "MatchSticks.RoomPeerReader") { [weak self] in
            self?.readerLoop(connection, generation: generation)
        }
        threads.spawn(named: "MatchSticks.RoomPeerWriter") { [weak self] in
            self?.writerLoop(connection)
        }
        state.unlock()
        emit(.peerConnected(info))
    }

    private func readerLoop(_ connection: MatchRoomPeerConnection, generation: UInt64) {
        var stream = MatchRoomFrameStream()
        var buffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        let initial = connection.initialBytes
        connection.initialBytes = []
        if !initial.isEmpty && !consume(initial, from: connection, stream: &stream) { return }
        while true {
            state.lock()
            let active = runningFlag && generation == lifecycleGeneration && connections.contains { $0 === connection }
            state.unlock()
            guard active else { return }
            // 每一步都经句柄：连接被别处关掉之后，本线程不会再碰同号的别的套接字
            guard let readable = connection.owner.withSocket({
                SocketCompat.waitReadable($0, timeoutMs: Self.readerPollIntervalMs)
            }) else { return }
            guard readable else { continue }
            let count = connection.owner.withSocket { SocketCompat.receive($0, &buffer, buffer.count) } ?? -1
            if count == 0 {
                retireConnection(connection, reason: .peerClosed)
                return
            }
            if count < 0 {
                let code = SocketCompat.lastError
                // 只认本次 recv 的错误码：对端正常关闭返回 0，errno 是旧值，不能拿来判断
                if SocketCompat.wouldBlock(code) || code == SocketCompat.eintr { continue }
                retireConnection(connection, reason: .readFailed(code))
                return
            }
            if !consume(Array(buffer[0 ..< count]), from: connection, stream: &stream) { return }
        }
    }

    private func consume(_ bytes: [UInt8], from connection: MatchRoomPeerConnection,
                         stream: inout MatchRoomFrameStream) -> Bool {
        let steps = stream.feed(bytes)
        state.lock()
        connection.frameStartedAt = stream.isMidFrame ? (connection.frameStartedAt ?? clock.now()) : nil
        state.unlock()
        for step in steps {
            switch step {
            case .frame(let data):
                guard handleCommand(data, from: connection) else { return false }
            case .violated(let violation):
                emit(.frameStreamViolation(connection.info, violation))
                retireConnection(connection, reason: .protocolViolation(violation.description))
                return false
            }
        }
        return true
    }

    /// 一整帧交给解码与房主权威。返回 false 表示这条连接已被关闭。
    private func handleCommand(_ data: Data, from connection: MatchRoomPeerConnection) -> Bool {
        var batch = Batch()
        var observed: (command: MatchRoomCommand, sender: MatchRoomSender, peer: MatchRoomPeerInfo)?
        state.lock()
        guard runningFlag, connections.contains(where: { $0 === connection }) else {
            state.unlock()
            return false
        }
        switch MatchRoomFrame.decode(data) {
        case .success(.command(let command)):
            // 未关联的连接一律以 .unassociated 交给房主；关联了的才带上成员身份
            let sender = connection.memberID.map { MatchRoomSender.member($0) } ?? .unassociated
            observed = (command, sender, connection.info)
            let now = clock.now()
            routeLocked(host.receive(command, from: sender, at: now), origin: connection, at: now, batch: &batch)
            state.unlock()
        case .success(.event):
            // 成员 → 房主的方向上只有命令。发事件来的不是 v1 成员
            let info = connection.info
            state.unlock()
            emit(.eventFromPeer(info))
            retireConnection(connection, reason: .protocolViolation("event frame toward the host"))
            return false
        case .failure(let error):
            let info = connection.info
            state.unlock()
            emit(.frameRejected(info, error))
            retireConnection(connection, reason: .protocolViolation(error.description))
            return false
        }
        retire(batch.closing)
        deliver(batch)
        if let observed { onCommand?(observed.command, observed.sender, observed.peer) }
        return true
    }

    // MARK: 内部：写出与关闭

    private enum WriteOutcome {
        case sent
        /// 连接已经被别处关掉，这一帧作废。
        case gone
        case failed(Int32)
    }

    /// 每条连接一个写线程：按入队顺序把帧发出。写失败、发送超时都当场断开这条连接。
    /// 队列关了、排空的帧发完（或者作废）之后，描述符由这里收尾。
    private func writerLoop(_ connection: MatchRoomPeerConnection) {
        while true {
            let taken = connection.outbox.next(waiting: Self.writerPollInterval)
            if case .done = taken { break }
            guard case .frames(let data) = taken else { continue }
            switch write(data, on: connection) {
            case .sent:
                continue
            case .gone:
                // 连接已经被别处关掉，描述符有人收尾
                break
            case .failed(let code):
                retireConnection(connection, reason: .writeFailed(code))
            }
            finishWriting(connection)
            return
        }
        finishWriting(connection)
    }

    private func finishWriting(_ connection: MatchRoomPeerConnection) {
        state.lock()
        draining.removeAll { $0 === connection }
        holdUntilReleasedLocked(connection.owner)
        state.unlock()
        connection.owner.retireAfterShutdown()
    }

    private func write(_ data: Data, on connection: MatchRoomPeerConnection) -> WriteOutcome {
        // errno 在 send 返回之后立刻取：withSocket 收尾时还可能有别的系统调用改写它
        switch connection.owner.withSocket({ SocketCompat.sendAllReportingError($0, data) }) {
        case .some(.none): return .sent
        case .some(.some(let code)): return .failed(code)
        case .none: return .gone
        }
    }

    private func retire(_ closing: [(connection: MatchRoomPeerConnection, reason: MatchRoomPeerCloseReason)]) {
        for (connection, reason) in closing {
            retireConnection(connection, reason: reason, flush: Self.flushesBeforeClose.contains(reason))
        }
    }

    private func abandon(_ connections: [MatchRoomPeerConnection]) {
        for connection in connections {
            connection.outbox.drop()
            // 不等：这是周期线程，它自己不能被卡在一次发送上的写线程拖住
            connection.owner.retireWithoutWaiting()
            // 接管是在这一步做实的：帧已作废，描述符已标记关闭并 shutdown。写线程什么时候回来是另一回事
            emit(.peerAbandoned(connection.info))
        }
    }

    /// 调用方持状态锁。句柄随连接一起摘牌：还没交还的先记进待释放名单，交还之后由通知摘掉。
    /// 同一个句柄可能被收尾两次（写线程退出时，这条连接早被别处摘过牌了），已经在名单里的不重复记。
    private func holdUntilReleasedLocked(_ owner: MatchRoomSocketOwner) {
        guard !retiring.contains(where: { $0 === owner }),
              owner.notifyOnRelease({ [weak self] in self?.forgetReleased() }) else { return }
        retiring.append(owner)
    }

    /// 有句柄交还了：把它从待释放名单里摘掉。在交还它的那个线程上调用（写线程、读线程或调用方），不持任何锁。
    private func forgetReleased() {
        state.lock()
        retiring.removeAll { $0.isReleased }
        state.unlock()
    }

    /// 关掉一条连接：先从名单里摘掉（关联随之消失）。排着的帧默认作废、描述符立刻标记关闭；
    /// `flush` 时排着的帧交给写线程按有界排空发完再关——关房、移出成员时刚排上的 roomClosed 之类，对端必须收到。
    /// 不在名单里的连接别人已经在收尾（比如同一批里先溢出了，或者正在排空）：这里什么都不做，不重复关，也不打断排空。
    /// 这里不等写线程：断开一条慢连接的可能正是周期线程、别人的读线程或本地操作，等到发送超时等于白等
    ///（有的 Windows 版本上 shutdown 叫不醒卡在发送上的调用）。写线程的发送一返回，描述符由它自己收尾。
    private func retireConnection(_ connection: MatchRoomPeerConnection, reason: MatchRoomPeerCloseReason,
                                  flush: Bool = false) {
        state.lock()
        let known = connections.contains { $0 === connection }
        guard known else {
            state.unlock()
            return
        }
        let info = connection.info
        connections.removeAll { $0 === connection }
        connection.memberID = nil
        if flush {
            draining.append(connection)
        } else {
            // 摘牌了，描述符要等写线程卡着的那次发送回来才关：交还之前继续计入 openSockets
            holdUntilReleasedLocked(connection.owner)
        }
        state.unlock()
        if flush {
            connection.outbox.close(drain: Self.gracefulDrain)
        } else {
            connection.outbox.drop()
            connection.owner.retireWithoutWaiting()
        }
        emit(.peerClosed(info, reason))
    }

    private func deliver(_ batch: Batch) {
        if !batch.outputs.isEmpty { onOutput?(batch.outputs) }
        for event in batch.events { onEvent?(event) }
    }

    private func emit(_ event: MatchRoomTransportEvent) {
        onEvent?(event)
    }
}

// MARK: - 成员端

/// 成员端的一条链路：到房主的一条 TCP 连接。
final class MatchRoomLink: @unchecked Sendable {
    let endpoint: MatchRoomTransportEndpoint
    let owner: MatchRoomSocketOwner
    let writeLock = NSLock()
    /// 只由链路线程读写。
    var stream = MatchRoomFrameStream()
    /// 接通时刻与最近一次收到房主一帧的时刻。由传输的状态锁保护。
    var establishedAt: TimeInterval = 0
    var lastFrameAt: TimeInterval = 0

    init(endpoint: MatchRoomTransportEndpoint, owner: MatchRoomSocketOwner) {
        self.endpoint = endpoint
        self.owner = owner
    }
}

/// 成员端的传输：持有 MatchRoomClient，维持一条到房主的 TCP 连接，按固定周期驱动 poll(at:)。
///
/// 链路断开——对端关闭、连接被重置、写失败、收到的字节不是房间帧流、调用方明确告知——都在当场调用
/// MatchRoomClient.linkLost(at:)，不等心跳超时。之后只要本机还在房间里，就按固定间隔重连；
/// 接通后立刻凭原身份重新接回（保持未 Ready，不补入进行中的局次）。
///
/// 所有回调（onOutput / onEvent / onHostEvent）都在后台线程上发出、不持锁，必须在 start() 之前设置好。
public final class MatchRoomClientTransport: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var endpoint: MatchRoomTransportEndpoint
        public var binding: MatchRoomTransportBinding = .any
        /// 驱动 poll(at:) 的周期。必须为正，且不长于心跳周期。
        public var tickInterval: TimeInterval
        /// 链路断开后重连的间隔。
        public var reconnectInterval: TimeInterval
        public var limits = MatchRoomTransportLimits()

        public init(endpoint: MatchRoomTransportEndpoint,
                    binding: MatchRoomTransportBinding = .any,
                    tickInterval: TimeInterval,
                    reconnectInterval: TimeInterval,
                    limits: MatchRoomTransportLimits = MatchRoomTransportLimits()) {
            self.endpoint = endpoint
            self.binding = binding
            self.tickInterval = tickInterval
            self.reconnectInterval = reconnectInterval
            self.limits = limits
        }

        /// 默认配置：驱动周期同房主端；重连间隔取心跳周期与 1 秒的小者。
        public static func `default`(endpoint: MatchRoomTransportEndpoint,
                                     timings: MatchRoomTimings,
                                     binding: MatchRoomTransportBinding = .any) -> Configuration {
            Configuration(endpoint: endpoint, binding: binding,
                          tickInterval: MatchRoomHostTransport.defaultTickInterval(for: timings),
                          reconnectInterval: min(timings.heartbeatInterval, 1))
        }
    }

    /// 链路状态。
    public enum LinkState: Sendable, Hashable {
        /// 不在任何房间里，不需要链路。
        case idle
        /// 在房间里但链路断了，等下一次重连。
        case waiting
        case connecting
        case connected
    }

    public let timings: MatchRoomTimings
    public let configuration: Configuration

    /// 链路线程产生的本机输出（状态机的 local / disableAndAbort）。后台线程，不持锁。
    public var onOutput: (([MatchRoomOutput]) -> Void)?
    public var onEvent: ((MatchRoomTransportEvent) -> Void)?
    /// 观测：每收到房主一帧完整事件，在交给成员端之前。后台线程，不持锁。
    public var onHostEvent: ((MatchRoomEvent) -> Void)?

    private let clock: any MatchRoomClock
    private let state = NSCondition()
    private var client: MatchRoomClient
    private var link: MatchRoomLink?
    /// 已经摘掉、描述符还没交还的链路句柄。断链一律先摘链路、把输出与事件交给上层，之后才给描述符收尾（#153），
    /// 这期间它照样算在本传输手里（#169）。句柄一交还，MatchRoomSocketOwner 的通知把它从这儿摘掉。由状态锁保护。
    private var retiring: [MatchRoomSocketOwner] = []
    private var linkStateValue: LinkState = .idle
    private var nextConnectAt: TimeInterval = 0
    private var nextTickAt: TimeInterval = 0
    /// 等着发出去的帧，下一条链路线程循环或调用方线程会把它写出去。
    private var outbox: [Data] = []
    private static let outboxLimit = 64
    /// 入房 / 重连的握手帧。链路通了而本机还在等确认时，原样再发一次。
    private var handshake: Data?
    private var runningFlag = false
    private var lifecycleGeneration: UInt64 = 0
    private let threads = MatchRoomThreadGroup()

    private struct Batch {
        var outputs: [MatchRoomOutput] = []
        var events: [MatchRoomTransportEvent] = []
    }

    private static let queuePollIntervalMs = 20
    private static let receiveTimeoutMicros = 100_000
    private static let readChunkSize = 4096
    private static let maxReadTimeBudget: TimeInterval = 0.01

    public init(random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings(),
                configuration: Configuration) {
        self.timings = timings
        self.configuration = configuration
        self.clock = clock
        self.client = MatchRoomClient(random: random, clock: clock, timings: timings)
    }

    /// 便捷入口：只给房主入口（可选本地绑定），其余按默认时间参数配置。
    public init(random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                timings: MatchRoomTimings = MatchRoomTimings(),
                endpoint: MatchRoomTransportEndpoint,
                binding: MatchRoomTransportBinding = .any) {
        self.timings = timings
        self.configuration = .default(endpoint: endpoint, timings: timings, binding: binding)
        self.clock = clock
        self.client = MatchRoomClient(random: random, clock: clock, timings: timings)
    }

    // MARK: 生命周期

    /// 启动链路线程。入房之前链路是闲置的，join(_:name:) 之后才开始连接房主。
    public func start() throws {
        state.lock()
        if runningFlag {
            state.unlock()
            return
        }
        guard configuration.endpoint.isValid else {
            state.unlock()
            throw MatchRoomTransportError.invalidAddress(configuration.endpoint.host)
        }
        let tick = configuration.tickInterval
        guard tick.isFinite, tick > 0, tick <= timings.heartbeatInterval else {
            state.unlock()
            throw MatchRoomTransportError.invalidTickInterval(tick)
        }
        guard configuration.reconnectInterval.isFinite, configuration.reconnectInterval > 0 else {
            state.unlock()
            throw MatchRoomTransportError.invalidReconnectInterval(configuration.reconnectInterval)
        }
        guard configuration.limits.isValid else {
            state.unlock()
            throw MatchRoomTransportError.invalidLimits
        }
        runningFlag = true
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        state.unlock()
        threads.spawn(named: "MatchSticks.RoomClientLink") { [weak self] in self?.linkLoop(generation: generation) }
    }

    /// 主动离房（在房间里时先发离房命令），然后断链、停线程。
    @discardableResult
    public func stop() -> [MatchRoomOutput] {
        let outputs = leave()
        var batch = Batch()
        state.lock()
        runningFlag = false
        lifecycleGeneration &+= 1
        // 上面的 leave() 是分几步走的，解锁之后才放链路。这中间应用可能又入了一次房
        //（比如在「已离房」的回调里），这里上锁时就多出一条新链路、成员端也不在入口了：停机后一样都不留。
        let now = clock.now()
        if client.stage != .entry { routeLocked(client.leave(), at: now, batch: &batch) }
        let oldLink = link
        if let current = oldLink {
            self.link = nil
            linkStateValue = .idle
            batch.events.append(.linkDown(.stopped))
            // 摘掉了；下面交完输出与事件才给描述符收尾，交还之前继续计入 openSockets
            holdUntilReleasedLocked(current.owner)
        }
        outbox.removeAll()
        state.broadcast()
        state.unlock()
        // 输出先交出去：下面等描述符收尾、等线程退出，都可能要等一次堵着的 send 回来，安全输出不能排在它们后面
        finish(batch, [])
        // 先 shutdown 再等线程：链路线程若正阻塞在这条链路的读写上，立刻被叫醒
        oldLink?.owner.retireAfterShutdown()
        var tail = Batch()
        if !threads.waitAll(timeout: 3) { tail.events.append(.threadsLingered) }
        finish(tail, [])
        return outputs
    }

    /// 明确告知链路已经断了（接口掉线、睡眠唤醒后换了网络）。立刻按房主失联处理，随后自动重连。
    public func dropLink() {
        dropLink(.explicit)
    }

    // MARK: 本地操作

    /// 凭六位房间码入房。房间码原样发送，前导零不会被改写。
    @discardableResult
    public func join(code: MatchRoomCode, name: String) -> [MatchRoomOutput] {
        submit { client, now in client.join(code: code, name: name, at: now) }
    }

    @discardableResult
    public func setReady(_ ready: Bool) -> [MatchRoomOutput] {
        submit { client, _ in client.setReady(ready) }
    }

    @discardableResult
    public func setDuration(_ seconds: Int, for phase: MatchRoomPhase) -> [MatchRoomOutput] {
        submit { client, _ in client.setDuration(seconds, for: phase) }
    }

    /// 主动离房。在任何阶段都可以离；正在参赛时先要求本机失能。
    @discardableResult
    public func leave() -> [MatchRoomOutput] {
        submit { client, _ in client.leave() }
    }

    /// 跑一次成员端的周期推进。正常由链路线程调用；测试与同步驱动可以自己调。
    @discardableResult
    public func poll() -> [MatchRoomOutput] {
        var batch = Batch()
        var retired: [MatchRoomLink] = []
        state.lock()
        runTickLocked(at: clock.now(), batch: &batch, retired: &retired)
        state.unlock()
        finish(batch, retired)
        return batch.outputs
    }

    @discardableResult
    private func submit(_ body: (inout MatchRoomClient, TimeInterval) -> [MatchRoomOutput]) -> [MatchRoomOutput] {
        var batch = Batch()
        state.lock()
        let now = clock.now()
        routeLocked(body(&client, now), at: now, batch: &batch)
        let link = self.link
        let backToEntry = client.stage == .entry
        state.broadcast()
        state.unlock()
        // 先把输出交出去，再写套接字（#153）。send 可能一直堵到发送超时（对端不读、两头的缓冲都满），
        // 失能之类的安全输出不能排在它后面。onOutput 照旧在锁外调用。
        finish(batch, [])
        // 调用方线程直接把这条命令写出去：接口调用不等链路线程的下一次循环。
        // 写锁先于出队：另一个线程正在写的前一批一定先于这一批上线。
        if let link { flushOutbox(on: link) }
        if backToEntry, let link { releaseLinkIfCurrent(link, reason: .notNeeded) }
        return batch.outputs
    }

    // MARK: 只读视图

    public var isRunning: Bool {
        state.lock()
        defer { state.unlock() }
        return runningFlag
    }

    public var linkState: LinkState {
        state.lock()
        defer { state.unlock() }
        return linkStateValue
    }

    public var stage: MatchRoomClientStage {
        state.lock()
        defer { state.unlock() }
        return client.stage
    }

    public var roomID: MatchRoomID? {
        state.lock()
        defer { state.unlock() }
        return client.roomID
    }

    public var roomCode: MatchRoomCode? {
        state.lock()
        defer { state.unlock() }
        return client.roomCode
    }

    public var memberID: MatchRoomMemberID? {
        state.lock()
        defer { state.unlock() }
        return client.memberID
    }

    public var snapshot: MatchRoomSnapshot? {
        state.lock()
        defer { state.unlock() }
        return client.snapshot
    }

    /// 已采纳的最高权威状态版本号。
    public var revision: UInt64? {
        state.lock()
        defer { state.unlock() }
        return client.revision
    }

    /// 本机正在参与的局次（房主权威快照与本机时间线）。
    public var match: MatchRoomLocalMatch? {
        state.lock()
        defer { state.unlock() }
        return client.match
    }

    public var isReady: Bool {
        state.lock()
        defer { state.unlock() }
        return client.isReady
    }

    /// 本机当前所处的阶段；不在局次里为 nil。
    public var currentPhase: MatchRoomPhase? {
        state.lock()
        defer { state.unlock() }
        return client.currentPhase
    }

    /// 成员端只能改房主授权过的阶段，而且只在大厅里。
    public func canEdit(_ phase: MatchRoomPhase) -> Bool {
        state.lock()
        defer { state.unlock() }
        return client.canEdit(phase)
    }

    public var resources: MatchRoomTransportResources {
        state.lock()
        let open = MatchRoomSocketOwner.openSocketCount(listed: link.map { [$0.owner] } ?? [], retiring: retiring, listening: nil)
        state.unlock()
        return MatchRoomTransportResources(openSockets: open, liveThreads: threads.activeCount)
    }

    // MARK: 内部：链路线程

    private func linkLoop(generation: UInt64) {
        while true {
            state.lock()
            guard runningFlag, generation == lifecycleGeneration else { state.unlock(); return }
            let now = clock.now()
            // 已经回到入口：链路不再需要，不用再等下一次重连
            if linkStateValue == .waiting, link == nil, client.stage == .entry { linkStateValue = .idle }
            switch linkStateValue {
            case .idle:
                // 不在任何房间里：不需要链路，睡到有人入房或停止传输
                guard client.stage != .entry else { state.wait(); state.unlock(); continue }
                linkStateValue = .waiting
                nextConnectAt = now
                state.broadcast()
                state.unlock()
                continue
            case .waiting:
                if now >= nextConnectAt {
                    linkStateValue = .connecting
                    state.broadcast()
                    state.unlock()
                    establishLink(generation: generation)
                    continue
                }
                var batch = Batch()
                var retired: [MatchRoomLink] = []
                runTickLocked(at: now, batch: &batch, retired: &retired)
                state.unlock()
                finish(batch, retired)
                state.lock()
                if runningFlag, generation == lifecycleGeneration, linkStateValue == .waiting {
                    let remaining = min(nextConnectAt, nextTickAt) - clock.now()
                    if remaining > 0 { state.wait(until: Date().addingTimeInterval(remaining)) }
                }
                state.unlock()
                continue
            case .connecting:
                // 只有本线程发起连接，走到这里说明状态刚被改过；回到循环头重新判断
                state.unlock()
                continue
            case .connected:
                break
            }
            guard let link, linkStateValue == .connected else { state.unlock(); continue }
            let tickAt = nextTickAt
            state.unlock()

            flushOutbox(on: link, waiting: false)
            let waitMs = max(1, min(Int((tickAt - clock.now()) * 1000), Self.queuePollIntervalMs))
            let readable = link.owner.withSocket { SocketCompat.waitReadable($0, timeoutMs: waitMs) } ?? false
            if readable {
                // 读到可读事件不能跳过下面的周期推进。入站流足够密时，每一次等待都会立刻以可读返回；
                // 读完就回头的话 poll(at:) 永远排不上——心跳发不出去，开赛之后时间表也不走，比赛到点不会自己停。
                // 读完照常走到周期推进，到没到期由它自己判断。
                _ = readFromLink(link)
            }
            var batch = Batch()
            var retired: [MatchRoomLink] = []
            state.lock()
            if runningFlag, generation == lifecycleGeneration { runTickLocked(at: clock.now(), batch: &batch, retired: &retired) }
            state.unlock()
            finish(batch, retired)
        }
    }

    /// 周期推进。链路上读写的任何东西都要等状态锁，所以安全输出在解锁之后立刻交出。
    private func runTickLocked(at now: TimeInterval, batch: inout Batch, retired: inout [MatchRoomLink]) {
        guard now >= nextTickAt else { return }
        nextTickAt = now + configuration.tickInterval
        // 链路在，却迟迟收不到房主任何一帧：新连接还没关联到成员，房主不会主动发来任何东西。
        // 等到心跳超时就重建连接——重连成功时才会再发一次入房 / 重连的握手。
        if let link, client.stage == .hostLost, now - max(link.establishedAt, link.lastFrameAt) >= timings.hostTimeout {
            dropLinkLocked(link, reason: .hostSilent, at: now, batch: &batch, retired: &retired)
        }
        routeLocked(client.poll(at: now), at: now, batch: &batch)
        // 已经不在房间里了：链路不再需要
        if client.stage == .entry {
            if let link {
                self.link = nil
                outbox.removeAll()
                batch.events.append(.linkDown(.notNeeded))
                retired.append(link)
                holdUntilReleasedLocked(link.owner)
            }
            linkStateValue = .idle
        }
        state.broadcast()
    }

    /// 在建连与发送之间主动落实总期限。只有已经到点时才调用 poll，因此这里不会产生心跳等额外输出。
    /// 调用方持状态锁；返回 true 时 client 已回入口，routeLocked 清掉握手，这里再清掉整个待发队列。
    private func expireRoomAtDeadlineLocked(at now: TimeInterval, batch: inout Batch) -> Bool {
        guard client.roomLostDeadlinePassed(at: now) else { return false }
        routeLocked(client.poll(at: now), at: now, batch: &batch)
        outbox.removeAll()
        return true
    }

    private func establishLink(generation: UInt64) {
        let endpoint = configuration.endpoint
        let resolved: MatchRoomResolvedBinding
        switch MatchRoomBindingResolver.resolve(configuration.binding) {
        case .failure(let error):
            var batch = Batch()
            batch.events.append(.bindingFailed(error))
            connectAttemptFailed(batch: batch)
            return
        case .success(let value):
            resolved = value
        }
        let fd = SocketCompat.tcpSocket()
        guard fd >= 0 else {
            connectAttemptFailed(code: SocketCompat.lastError)
            return
        }
        let candidate = MatchRoomLink(endpoint: endpoint, owner: MatchRoomSocketOwner(fd))
        if let code = Self.connect(candidate, resolved: resolved, limits: configuration.limits) {
            candidate.owner.retireAfterShutdown()
            connectAttemptFailed(code: code)
            return
        }

        state.lock()
        let now = clock.now()
        guard runningFlag, generation == lifecycleGeneration, client.stage != .entry else {
            state.unlock()
            candidate.owner.retireAfterShutdown()
            return
        }
        var batch = Batch()
        // TCP 建连期间时钟可能已经跨过总期限。候选链路尚未接管，直接结束房间并关闭它，
        // 不把缓存握手重新排队，也不等下一次周期 poll。
        if expireRoomAtDeadlineLocked(at: now, batch: &batch) {
            linkStateValue = .idle
            state.broadcast()
            state.unlock()
            finish(batch, [candidate])
            return
        }
        candidate.establishedAt = now
        candidate.lastFrameAt = now
        link = candidate
        linkStateValue = .connected
        nextTickAt = now
        batch.events.append(.linkUp(endpoint))
        switch client.stage {
        case .hostLost:
            // 房主失联期间链路重新接通：立刻凭原身份重连，不等房主的下一帧——
            // 新连接还没关联到成员，房主不会主动发来任何东西。
            routeLocked(client.linkRestored(at: now), at: now, batch: &batch)
        case .joining, .rejoining:
            // 入房 / 重连途中断过线：同一条握手命令原样再发一次（请求号与凭证都没变）。
            // 首次接通时它可能还排在队列里没发出去：那就不用再排一遍，否则房主会收到两条入房命令。
            if let handshake, !outbox.contains(handshake) { outbox.append(handshake) }
        default:
            break
        }
        state.broadcast()
        state.unlock()
        finish(batch, [])
        flushOutbox(on: candidate)
    }

    /// 非阻塞 connect 的有界等待。返回 nil 表示连上了；否则是失败原因的套接字错误码。
    private static func connect(_ link: MatchRoomLink, resolved: MatchRoomResolvedBinding,
                                limits: MatchRoomTransportLimits) -> Int32? {
        let owner = link.owner
        _ = owner.withSocket { SocketCompat.setNonBlocking($0) }
        if resolved.isUnspecified {
            // 没指定本地地址：按房主地址选同网段的物理网卡并钉住（排除 VPN 的虚拟网卡；回环目标落到 lo）
            let pinned = owner.withSocket { DirectInterface.bind(fd: $0, target: link.endpoint.host) }
            if case .failed(let code)? = pinned { return code }
            if pinned == nil { return SocketCompat.ebadf }
        } else {
            if resolved.interfaceIndex != 0 {
                _ = owner.withSocket { SocketCompat.setBoundInterfaceIndex($0, resolved.interfaceIndex) }
            }
            var local = SocketCompat.address(resolved.addressString, port: 0) ?? SocketCompat.anyAddress(port: 0)
            if (owner.withSocket { SocketCompat.bindSocket($0, &local) } ?? -1) != 0 { return SocketCompat.lastError }
        }
        guard var remote = SocketCompat.address(link.endpoint.host, port: link.endpoint.port) else {
            return SocketCompat.eafnosupport
        }
        let rc = owner.withSocket { SocketCompat.connectSocket($0, &remote) } ?? -1
        if rc != 0 {
            guard SocketCompat.connectPending(SocketCompat.lastError) else { return SocketCompat.lastError }
            switch owner.withSocket({ SocketCompat.waitForConnect($0, timeoutMs: max(1, Int(limits.connectTimeout * 1000))) }) {
            case .ready:
                if let code = owner.withSocket({ SocketCompat.getSocketError($0) }), code != 0 { return code }
            case .failed(let code):
                return code
            default:
                return SocketCompat.etimedout
            }
        }
        _ = owner.withSocket { SocketCompat.setBlocking($0) }
        _ = owner.withSocket { SocketCompat.setReceiveTimeout($0, seconds: 0, microseconds: Self.receiveTimeoutMicros) }
        // 秒与微秒拆开给：毫秒数到 1000 以上时，全塞进微秒就不是 timeval 认的值
        _ = owner.withSocket {
            SocketCompat.setSendTimeout($0, seconds: limits.sendTimeoutMs / 1000, microseconds: (limits.sendTimeoutMs % 1000) * 1000)
        }
        _ = owner.withSocket { SocketCompat.setNoDelay($0) }
        return nil
    }

    private func connectAttemptFailed(code: Int32? = nil, batch pending: Batch? = nil) {
        var batch = pending ?? Batch()
        if let code { batch.events.append(.connectFailed(code)) }
        state.lock()
        linkStateValue = client.stage == .entry ? .idle : .waiting
        nextConnectAt = clock.now() + configuration.reconnectInterval
        state.broadcast()
        state.unlock()
        finish(batch, [])
    }

    /// 读出这条链路上已经到达的字节并分帧。返回 false 表示链路已断。
    /// 一次读取占用的时长有上限：入站流足够密、或本机处理得比对端发得慢时，每一次 recv 都读得满一整块，
    /// 不设上限这一次读取就回不到链路循环，周期推进照样排不上——和读到可读事件就回头是同一类饿死，只是藏得深一层。
    private func readFromLink(_ link: MatchRoomLink) -> Bool {
        var buffer = [UInt8](repeating: 0, count: Self.readChunkSize)
        // 按注入的单调时钟算时长：墙上时间在校时、睡眠唤醒时会跳，不该决定这一次读取读多久
        let deadline = clock.now() + min(Self.maxReadTimeBudget, configuration.tickInterval / 2)
        while true {
            let count = link.owner.withSocket { SocketCompat.receive($0, &buffer, buffer.count) } ?? -1
            if count == 0 {
                dropLink(.peerClosed)
                return false
            }
            if count < 0 {
                let code = SocketCompat.lastError
                // 只认本次 recv 的错误码：对端正常关闭返回 0，errno 是旧值，不能拿来判断
                if SocketCompat.wouldBlock(code) || code == SocketCompat.eintr { return true }
                dropLink(.readFailed(code))
                return false
            }
            let steps = link.stream.feed(Array(buffer[0 ..< count]))
            for step in steps {
                switch step {
                case .frame(let data):
                    if !handleHostFrame(data, on: link) { return false }
                case .violated(let violation):
                    dropLink(.frameStreamViolation(violation))
                    return false
                }
            }
            // 没读满一整块：套接字里大概率已经没有待读的字节，剩下的留给下一次可读事件
            if count < buffer.count { return isCurrent(link) }
            // 读满了，但这一次读取的时间用完了：剩下的字节还在套接字里，下一次等待立刻以可读返回
            if clock.now() >= deadline { return isCurrent(link) }
        }
    }

    /// 一整帧交给解码与成员端。返回 false 表示链路已断。
    private func handleHostFrame(_ data: Data, on link: MatchRoomLink) -> Bool {
        var batch = Batch()
        var observed: MatchRoomEvent?
        state.lock()
        guard runningFlag, self.link === link else { state.unlock(); return false }
        let now = clock.now()
        switch MatchRoomFrame.decode(data) {
        case .success(.event(let event)):
            // 任何本房间的合法报文都证明房主还活着；版本号与房间是否相符由成员端裁决
            link.lastFrameAt = now
            observed = event
            routeLocked(client.receive(.event(event), at: now), at: now, batch: &batch)
            state.unlock()
        case .success(.command):
            state.unlock()
            dropLink(.commandFromHost)
            return false
        case .failure(let error):
            // 坏帧上报后丢弃。它不算房主存活的证据——链路随即断开，按房主失联处理
            batch.outputs.append(.local(.frameRejected(error)))
            state.unlock()
            finish(batch, [])
            dropLink(.frameRejected(error))
            return false
        }
        // 先把输出交出去，再写套接字（#153）：send 可能一直堵到发送超时，房主关房之类的安全输出不能排在它后面。
        // 与 runTickLocked 一样，输出在上锁结束之后立刻交出。
        // 写也不等：这里是链路线程，别人正卡在发送上时排着的帧留给下一轮。
        finish(batch, [])
        flushOutbox(on: link, waiting: false)
        if let observed { onHostEvent?(observed) }
        return true
    }

    // MARK: 内部：断链与写出

    private func dropLink(_ reason: MatchRoomLinkDropReason) {
        var batch = Batch()
        var retired: [MatchRoomLink] = []
        state.lock()
        if let link { dropLinkLocked(link, reason: reason, at: clock.now(), batch: &batch, retired: &retired) }
        state.unlock()
        finish(batch, retired)
    }

    private func dropLinkLocked(_ link: MatchRoomLink, reason: MatchRoomLinkDropReason, at now: TimeInterval,
                                batch: inout Batch, retired: inout [MatchRoomLink]) {
        guard self.link === link else { return }
        self.link = nil
        linkStateValue = client.stage == .entry ? .idle : .waiting
        nextConnectAt = now + configuration.reconnectInterval
        // 这条链路上没发出去的帧作废；握手帧留着，下一条链路重发
        outbox.removeAll()
        batch.events.append(.linkDown(reason))
        // 明确断链：不等心跳超时，当场按房主失联处理。它只会多一次失能，不会多一次使能
        routeLocked(client.linkLost(at: now), at: now, batch: &batch)
        retired.append(link)
        holdUntilReleasedLocked(link.owner)
        state.broadcast()
    }

    /// 本机已经回到入口：链路不再需要，关掉它。
    /// 到这一步时再核一次阶段：上面的输出是先交出去的，上层的回调里可能已经又入了一次房，那条链路就还用得上。
    private func releaseLinkIfCurrent(_ link: MatchRoomLink, reason: MatchRoomLinkDropReason) {
        var batch = Batch()
        state.lock()
        guard self.link === link, client.stage == .entry else { state.unlock(); return }
        self.link = nil
        linkStateValue = .idle
        outbox.removeAll()
        batch.events.append(.linkDown(reason))
        holdUntilReleasedLocked(link.owner)
        state.broadcast()
        state.unlock()
        link.owner.retireAfterShutdown()
        finish(batch, [])
    }

    /// 调用方持状态锁。句柄随链路一起摘掉：还没交还的先记进待释放名单，交还之后由通知摘掉。
    private func holdUntilReleasedLocked(_ owner: MatchRoomSocketOwner) {
        guard !retiring.contains(where: { $0 === owner }),
              owner.notifyOnRelease({ [weak self] in self?.forgetReleased() }) else { return }
        retiring.append(owner)
    }

    /// 有句柄交还了：把它从待释放名单里摘掉。在交还它的那个线程上调用（链路线程或调用方），不持任何锁。
    private func forgetReleased() {
        state.lock()
        retiring.removeAll { $0.isReleased }
        state.unlock()
    }

    private func isCurrent(_ link: MatchRoomLink) -> Bool {
        state.lock()
        defer { state.unlock() }
        return self.link === link
    }

    private enum WriteOutcome {
        case sent
        case gone
        case failed(Int32)
    }

    /// 把排队待发的帧写到链路上。写锁先于出队：并发写出的两批一定按入队顺序上线。
    /// `waiting` 为 false 时拿不到写锁就不等：链路线程用这一种。它还负责收房主的帧、跑周期推进，
    /// 不能被另一个线程堵着的发送拖住——否则房主的关房帧它读不到，失能输出整段送不出去。
    /// 排着的帧留给下一轮再发；先拿到锁的那一批先上线，顺序不变。
    private func flushOutbox(on link: MatchRoomLink, waiting: Bool = true) {
        // 没东西可发就别去抢写锁：别的线程可能正卡在一次发送上（对端不读、缓冲已满）。
        state.lock()
        let nothingToSend = self.link !== link || outbox.isEmpty
        state.unlock()
        if nothingToSend { return }
        if waiting {
            link.writeLock.lock()
        } else if !link.writeLock.try() {
            return
        }
        state.lock()
        guard self.link === link else { state.unlock(); link.writeLock.unlock(); return }
        var batch = Batch()
        // 握手可能在期限内排好，等写锁或 onEvent 回调期间到点。出队之前再判一次：
        // 清掉握手与整个队列、结束房间并摘除链路，旧帧不能越过期限写出。
        if expireRoomAtDeadlineLocked(at: clock.now(), batch: &batch) {
            self.link = nil
            linkStateValue = .idle
            batch.events.append(.linkDown(.notNeeded))
            holdUntilReleasedLocked(link.owner)
            state.broadcast()
            state.unlock()
            link.writeLock.unlock()
            finish(batch, [link])
            return
        }
        let queued = outbox
        outbox.removeAll()
        state.unlock()
        guard !queued.isEmpty else { link.writeLock.unlock(); return }
        var data = Data()
        for frame in queued { data.append(frame) }
        // errno 在 send 返回之后立刻取：withSocket 收尾时还可能有别的系统调用改写它
        let outcome: WriteOutcome
        switch link.owner.withSocket({ SocketCompat.sendAllReportingError($0, data) }) {
        case .some(.none): outcome = .sent
        case .some(.some(let code)): outcome = .failed(code)
        case .none: outcome = .gone
        }
        link.writeLock.unlock()
        if case .failed(let code) = outcome { dropLink(.writeFailed(code)) }
    }

    private func routeLocked(_ outputs: [MatchRoomOutput], at now: TimeInterval, batch: inout Batch) {
        for output in outputs {
            switch output {
            case .transmit(.command(let command)):
                guard let data = try? MatchRoomFrame.encode(.command(command)) else {
                    batch.events.append(.encodeFailed)
                    continue
                }
                switch command {
                case .joinRoom, .rejoinRoom:
                    // 握手帧单独留一份：链路通了而本机还在等确认时原样重发
                    handshake = data
                    outbox = outbox.filter { $0 != data }
                default:
                    break
                }
                // 链路断着的时候只留握手帧；心跳与别的命令没有链路可走，丢了就是丢了
                guard link != nil || handshake == data else { continue }
                if outbox.count >= Self.outboxLimit { outbox.removeFirst() }
                outbox.append(data)
            case .transmit(.event):
                // 成员端不发事件
                batch.events.append(.eventFromMember)
            default:
                batch.outputs.append(output)
            }
        }
        switch client.stage {
        case .joining, .rejoining:
            break
        default:
            // 握手只在其请求仍有效时可以重发。离房、确认入房或房间结束会使旧请求失效；
            // 只清缓存不够，队列里尚未写出的同一份帧也要撤下。leaveRoom 等其他合法帧保留。
            if let handshake {
                outbox.removeAll { $0 == handshake }
            }
            handshake = nil
        }
    }

    private func finish(_ batch: Batch, _ retired: [MatchRoomLink]) {
        // 先交付、再收尾描述符：收尾要等还卡在这条链路上的读写回来，在 shutdown 叫不醒阻塞 send 的那些 Windows 版本上
        // 会一直等到半秒的上限；失能之类的安全输出不能排在它后面。链路在上锁时就已摘掉，这之后不会再有帧从它发出去。
        if !batch.outputs.isEmpty { onOutput?(batch.outputs) }
        for event in batch.events { onEvent?(event) }
        for link in retired { link.owner.retireAfterShutdown() }
    }
}
