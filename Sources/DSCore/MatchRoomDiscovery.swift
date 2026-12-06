import Foundation

// MARK: - 联机练习房间局域网发现（ADR-0020）
//
// 发现只回答一个问题：房间码 XXXXXX 的房主在哪个地址、哪个端口。它不需要互联网，也不碰任何机器人端口。
//
// 报文是 UDP：
//   查询  成员 → 房间的定向广播地址（或已知房主地址）：随机数 8 字节 + 房间码 6 字节
//   应答  房主 → 查询的来源（单播）：随机数原样回显 + 房间码 + 房间端口 + 房主显示名
//
// 安全边界：
//   - 应答只发给发出查询的那一个地址，不广播，不存在放大；
//   - 房间码对不上、或者本机没开放房间，一律不回应——不知道房间码的设备探不出这里有没有房间；
//   - 报文里没有重连凭证，也没有房间标识。发现到的信息只用来定位房间入口，
//     真正入房仍然走 MatchRoomHost 的权威流程（建房码、凭证、房主确认，一步不少）；
//   - 每个数据报最长 61 字节，超长、畸形、校验和不对的整包丢弃，不猜、不回应；
//   - 应答有速率上限，不被人拿来当流量放大器。
//
// 这一层不修改 Radio 配置，不接触使能、急停、模式，也不解析任何房间帧。

// MARK: - 报文

public enum MatchRoomDiscovery {
    static let magic: [UInt8] = Array("MSRD".utf8)
    public static let version: UInt8 = 1
    /// 魔数 4 + 版本 1 + 类型 1 + 负载长度 2
    static let headerSize = 8
    static let trailerSize = 4
    /// 应答负载的最大长度：随机数 8 + 房间码 6 + 端口 2 + 名字长度 1 + 名字。查询负载固定 14 字节，比它短。
    public static let maxPayloadSize = 8 + 6 + 2 + 1 + MatchRoomText.maxNameBytes
    /// 任何合法报文都不超过这个长度。超出的数据报整包丢弃，一个字节都不解析。
    public static let maxDatagramSize = headerSize + maxPayloadSize + trailerSize
    /// 发现的默认 UDP 端口，与房间数据的 TCP 端口同一个号。
    public static let defaultPort: UInt16 = MatchRoomTransportDefaults.port

    static let queryKind: UInt8 = 1
    static let responseKind: UInt8 = 2
}

public enum MatchRoomDiscoveryDecodeError: Error, Sendable, Hashable, CustomStringConvertible {
    case notADiscoveryPacket
    case tooSmall
    case tooLarge(Int)
    case truncated
    case trailingBytes
    case unsupportedVersion(UInt8)
    case unknownKind(UInt8)
    case checksumMismatch
    case invalidField(String)

    public var description: String {
        switch self {
        case .notADiscoveryPacket: return "not a discovery packet"
        case .tooSmall: return "too small"
        case .tooLarge(let size): return "too large (\(size) bytes)"
        case .truncated: return "truncated"
        case .trailingBytes: return "trailing bytes"
        case .unsupportedVersion(let version): return "unsupported discovery version \(version)"
        case .unknownKind(let kind): return "unknown packet kind \(kind)"
        case .checksumMismatch: return "checksum mismatch"
        case .invalidField(let field): return "invalid field: \(field)"
        }
    }
}

/// 发现报文编不出来（内容不合法）的原因。
public enum MatchRoomDiscoveryEncodeError: Error, Sendable, Hashable, CustomStringConvertible {
    /// 应答里的房间端口是 0：对端连不上，解码器也拒收。
    case zeroPort
    /// 应答里的显示名不合法：空、超过 32 字节、首尾空白或含控制字符。
    case invalidHostName

    public var description: String {
        switch self {
        case .zeroPort: return "the response port is 0"
        case .invalidHostName: return "the response host name is not a valid display name"
        }
    }
}

/// 一条发现报文。
public enum MatchRoomDiscoveryPacket: Sendable, Hashable {
    /// 查询：凭房间码找房主。随机数由查询方生成，应答原样回显。
    case query(nonce: UInt64, roomCode: MatchRoomCode)
    /// 应答：房主的房间端口与显示名。地址不需要写进去——应答的源地址就是它。
    case response(nonce: UInt64, roomCode: MatchRoomCode, port: UInt16, hostName: String)

    /// 这条报文的内容编得出来，对端也解得回来。查询恒为合法；应答要求端口不为 0、显示名合法——
    /// 与解码器收到应答时的判据一致，所以编得出来的报文对方一定认。
    public var isWellFormed: Bool { refusal == nil }

    /// 编码成线上字节。内容不合法时抛错：端口为 0 的应答对端解不回来；
    /// 名字超过 255 个字节时一个字节的长度字段根本放不下，以前是在那里崩溃。
    public func encode() throws -> Data {
        switch encodeChecked() {
        case .success(let data): return data
        case .failure(let error): throw error
        }
    }

    /// 不抛错的编码入口，给内部调用点用。
    fileprivate func encodeChecked() -> Result<Data, MatchRoomDiscoveryEncodeError> {
        if let error = refusal { return .failure(error) }
        return .success(encodeUnchecked())
    }

    /// 内容不合法的原因。端口优先：两样都不对时，端口为 0 是更要紧的那个。
    private var refusal: MatchRoomDiscoveryEncodeError? {
        if case .response(_, _, let port, let hostName) = self {
            guard port != 0 else { return .zeroPort }
            guard MatchRoomText.isValidName(hostName) else { return .invalidHostName }
        }
        return nil
    }

    private func encodeUnchecked() -> Data {
        var writer = ByteWriter()
        writer.bytes(MatchRoomDiscovery.magic)
        writer.u8(MatchRoomDiscovery.version)
        var body = ByteWriter()
        switch self {
        case .query(let nonce, let roomCode):
            writer.u8(MatchRoomDiscovery.queryKind)
            body.discoveryU64(nonce)
            body.bytes(Array(roomCode.rawValue.utf8))
        case .response(let nonce, let roomCode, let port, let hostName):
            writer.u8(MatchRoomDiscovery.responseKind)
            body.discoveryU64(nonce)
            body.bytes(Array(roomCode.rawValue.utf8))
            body.u16be(port)
            let name = Array(hostName.utf8)
            body.u8(UInt8(name.count))
            body.bytes(name)
        }
        writer.u16be(UInt16(body.data.count))
        writer.bytes(body.data)
        writer.u32be(CRC32C.checksum(writer.data))
        return writer.data
    }

    public static func decode(_ data: Data) -> Result<MatchRoomDiscoveryPacket, MatchRoomDiscoveryDecodeError> {
        // 只看任何合法报文都不可能超过的长度：再长的数据报直接判超长，不必整包读进来
        let bytes = [UInt8](data.prefix(MatchRoomDiscovery.maxDatagramSize + 1))
        if bytes.count > MatchRoomDiscovery.maxDatagramSize { return .failure(.tooLarge(bytes.count)) }
        let minimum = MatchRoomDiscovery.headerSize + MatchRoomDiscovery.trailerSize
        guard bytes.count >= minimum else { return .failure(.tooSmall) }
        guard Array(bytes[0 ..< 4]) == MatchRoomDiscovery.magic else { return .failure(.notADiscoveryPacket) }
        guard bytes[4] == MatchRoomDiscovery.version else { return .failure(.unsupportedVersion(bytes[4])) }
        let declared = Int(bytes[6]) << 8 | Int(bytes[7])
        guard declared <= MatchRoomDiscovery.maxPayloadSize else { return .failure(.tooLarge(declared)) }
        let body = MatchRoomDiscovery.headerSize
        let total = body + declared + MatchRoomDiscovery.trailerSize
        guard bytes.count >= total else { return .failure(.truncated) }
        guard bytes.count == total else { return .failure(.trailingBytes) }
        let expected = UInt32(bytes[total - 4]) << 24 | UInt32(bytes[total - 3]) << 16
            | UInt32(bytes[total - 2]) << 8 | UInt32(bytes[total - 1])
        guard CRC32C.checksum(Array(bytes[0 ..< total - 4])) == expected else { return .failure(.checksumMismatch) }
        let payload = Array(bytes[body ..< body + declared])
        switch bytes[5] {
        case MatchRoomDiscovery.queryKind:
            guard payload.count == 14 else { return .failure(payload.count < 14 ? .truncated : .trailingBytes) }
            guard let code = Self.roomCode(payload, at: 8) else { return .failure(.invalidField("roomCode")) }
            return .success(.query(nonce: Self.u64(payload, at: 0), roomCode: code))
        case MatchRoomDiscovery.responseKind:
            // 随机数 8 + 房间码 6 + 端口 2 + 名字长度 1
            guard payload.count >= 17 else { return .failure(.truncated) }
            guard let code = Self.roomCode(payload, at: 8) else { return .failure(.invalidField("roomCode")) }
            let port = UInt16(payload[14]) << 8 | UInt16(payload[15])
            guard port != 0 else { return .failure(.invalidField("port")) }
            let nameLength = Int(payload[16])
            guard (1...MatchRoomText.maxNameBytes).contains(nameLength), payload.count == 17 + nameLength else {
                return .failure(.invalidField("hostName"))
            }
            guard let name = MatchRoomText.decodeName(Array(payload[17...])), MatchRoomText.isValidName(name) else {
                return .failure(.invalidField("hostName"))
            }
            return .success(.response(nonce: Self.u64(payload, at: 0), roomCode: code, port: port, hostName: name))
        default:
            return .failure(.unknownKind(bytes[5]))
        }
    }

    private static func u64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        bytes[offset ..< offset + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func roomCode(_ bytes: [UInt8], at offset: Int) -> MatchRoomCode? {
        MatchRoomCode(String(decoding: bytes[offset ..< offset + 6], as: UTF8.self))
    }
}

private extension ByteWriter {
    mutating func discoveryU64(_ value: UInt64) {
        u32be(UInt32(truncatingIfNeeded: value >> 32))
        u32be(UInt32(truncatingIfNeeded: value))
    }
}

/// 收一条数据报。数据报比缓冲区长的时候，POSIX 返回截断后的长度，Windows 返回 -1 并报 EMSGSIZE。
/// 两边都按「读到了缓冲区那么长」交回去：解码器看到长度超过上限，照常整包丢弃并记事件，不悄悄漏掉。
private func discoveryReceive(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int,
                              _ source: inout SocketCompat.Address) -> Int {
    let received = SocketCompat.receiveFrom(fd, buffer, count, &source)
    guard received < 0 else { return received }
    return SocketCompat.lastError == SocketCompat.emsgsize ? count : -1
}

// MARK: - 往哪些网卡发

/// 一个可以发定向广播的网卡。
public struct MatchRoomDiscoveryBroadcastTarget: Sendable, Hashable, CustomStringConvertible {
    public let interfaceName: String
    public let interfaceIndex: UInt32
    /// 该网卡的定向广播地址（点分十进制）。
    public let broadcastAddress: String

    public init(interfaceName: String, interfaceIndex: UInt32, broadcastAddress: String) {
        self.interfaceName = interfaceName
        self.interfaceIndex = interfaceIndex
        self.broadcastAddress = broadcastAddress
    }

    public var description: String { "\(interfaceName) → \(broadcastAddress)" }
}

public enum MatchRoomDiscoveryInterfaces {
    /// 不发发现广播的网卡名前缀：VPN 与容器的虚拟网卡、系统热点与虚拟机网桥、回环。
    /// 清单是暂定的，待真实局域网实测后增删。
    static let skippedPrefixes = ["utun", "ipsec", "ppp", "gif", "stf", "awdl", "llw", "nan", "tun", "tap",
                                  "bridge", "veth", "docker", "virbr", "vboxnet", "vmnet", "lo"]

    /// 纯函数：从本机接口里挑出发定向广播的那些——启用、非回环、非虚拟、有地址有掩码。
    /// 每块网卡用「地址 | 掩码取反」算出自己的定向广播地址；发往它比发往 255.255.255.255 可靠，
    /// 后者只走系统默认路由，双网卡（Wi-Fi 连本队 Radio、网线连比赛交换机）下可能出不了以太网口。
    public static func broadcastTargets(from candidates: [DirectInterface.Candidate]) -> [MatchRoomDiscoveryBroadcastTarget] {
        candidates.compactMap { candidate in
            guard candidate.isUp, !candidate.isLoopback, !isSkipped(candidate.name),
                  candidate.address != 0, candidate.netmask != 0, candidate.netmask != .max else { return nil }
            let broadcast = candidate.address | ~candidate.netmask
            guard broadcast != candidate.address else { return nil }
            return MatchRoomDiscoveryBroadcastTarget(
                interfaceName: candidate.name, interfaceIndex: candidate.index,
                broadcastAddress: SocketCompat.ipv4AddressString(broadcast))
        }
    }

    static func isSkipped(_ name: String) -> Bool {
        let lower = name.lowercased()
        return skippedPrefixes.contains { lower.hasPrefix($0) }
    }
}

// MARK: - 共用件

/// 房主对外开放的房间，供发现应答用。只有房间码、显示名与端口，没有别的东西。
public struct MatchRoomDiscoveryRoomInfo: Sendable, Hashable {
    public let code: MatchRoomCode
    public let hostName: String
    public let port: UInt16

    public init(code: MatchRoomCode, hostName: String, port: UInt16) {
        self.code = code
        self.hostName = hostName
        self.port = port
    }
}

/// 一次发现请求。
public struct MatchRoomDiscoveryRequest: Sendable, Hashable {
    public var roomCode: MatchRoomCode
    public var port: UInt16 = MatchRoomDiscovery.defaultPort
    public var binding: MatchRoomTransportBinding = .any
    /// 额外单播探测的地址（IPv4 点分字面量）：回环测试填 127.0.0.1；禁广播的场地 AP 下填已知网段或房主地址。
    public var unicastHosts: [String] = []
    /// 是否向各网卡的定向广播地址发送。没有可用网卡时退回 255.255.255.255（Windows 没有接口枚举，只有这一条路）。
    public var broadcast: Bool = true
    public var timeout: TimeInterval = 1.5

    public init(roomCode: MatchRoomCode, port: UInt16 = MatchRoomDiscovery.defaultPort,
                binding: MatchRoomTransportBinding = .any, unicastHosts: [String] = [], broadcast: Bool = true,
                timeout: TimeInterval = 1.5) {
        self.roomCode = roomCode
        self.port = port
        self.binding = binding
        self.unicastHosts = unicastHosts
        self.broadcast = broadcast
        self.timeout = timeout
    }
}

/// 发现到的房间入口。地址取自应答的源地址。
public struct MatchRoomDiscoveryHit: Sendable, Hashable, CustomStringConvertible {
    public let roomCode: MatchRoomCode
    public let hostName: String
    public let address: String
    public let port: UInt16

    public init(roomCode: MatchRoomCode, hostName: String, address: String, port: UInt16) {
        self.roomCode = roomCode
        self.hostName = hostName
        self.address = address
        self.port = port
    }

    /// 房间入口：拿它去直连入房。
    public var endpoint: MatchRoomTransportEndpoint { MatchRoomTransportEndpoint(host: address, port: port) }

    public var description: String { "\(hostName) 的房间 \(roomCode) 在 \(address):\(port)" }
}

/// 发现层的观测事件，给日志、诊断与测试用。在后台线程上回调，不持锁。
public enum MatchRoomDiscoveryEvent: Sendable, Hashable, CustomStringConvertible {
    case listening(MatchRoomTransportEndpoint)
    /// 应答了谁。
    case answered(String)
    /// 码不对，或本机没开放房间：不回应。
    case queryIgnored(String)
    /// 畸形查询：丢弃。
    case malformedQuery(String)
    /// 应答太频繁：这次不回应。
    case rateLimited(String)
    case replyFailed(Int32)
    /// 应答编不出来（房间信息不合法）：不回应。
    case replyUnencodable(MatchRoomDiscoveryEncodeError)
    case interfacePinFailed(Int32)
    // 查询端
    case queriesSent(count: Int)
    case hit(MatchRoomDiscoveryHit)
    case malformedResponse(String)

    public var description: String {
        switch self {
        case .listening(let endpoint): return "discovery listening on \(endpoint)"
        case .answered(let source): return "answered \(source)"
        case .queryIgnored(let source): return "ignored a query from \(source)"
        case .malformedQuery(let source): return "dropped a malformed datagram from \(source)"
        case .rateLimited(let source): return "did not answer \(source): too many queries"
        case .replyFailed(let code): return "could not send a reply (errno \(code))"
        case .replyUnencodable(let error): return "did not answer: \(error)"
        case .interfacePinFailed(let code): return "could not pin the interface (errno \(code))"
        case .queriesSent(let count): return "sent \(count) quer\(count == 1 ? "y" : "ies")"
        case .hit(let hit): return "found \(hit)"
        case .malformedResponse(let source): return "dropped a malformed response from \(source)"
        }
    }
}

// MARK: - 应答端（房主）

/// 房主的发现应答端。只在开放着房间、且查询的房间码与自己的完全相同时回应。
public final class MatchRoomDiscoveryResponder: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var binding: MatchRoomTransportBinding = .any
        public var port: UInt16 = MatchRoomDiscovery.defaultPort
        /// 同一个来源两次应答之间的最小间隔。
        public var perSourceInterval: TimeInterval = 0.2
        /// 全局每秒最多应答次数。
        public var maxAnswersPerSecond: Int = 40

        public init(binding: MatchRoomTransportBinding = .any, port: UInt16 = MatchRoomDiscovery.defaultPort,
                    perSourceInterval: TimeInterval = 0.2, maxAnswersPerSecond: Int = 40) {
            self.binding = binding
            self.port = port
            self.perSourceInterval = perSourceInterval
            self.maxAnswersPerSecond = maxAnswersPerSecond
        }
    }

    public let configuration: Configuration
    public var onEvent: ((MatchRoomDiscoveryEvent) -> Void)?

    private let room: () -> MatchRoomDiscoveryRoomInfo?
    private let clock: any MatchRoomClock
    private let state = NSCondition()
    private var listener: MatchRoomSocketOwner?
    /// 监听套接字绑的是不是 0.0.0.0：是的话，回包要另开套接字指定从哪块网卡出。
    private var listenerIsWildcard = true
    private var runningFlag = false
    private var lifecycleGeneration: UInt64 = 0
    private var boundEndpointValue: MatchRoomTransportEndpoint?
    private var lastAnswerAt: [String: TimeInterval] = [:]
    private var windowStart: TimeInterval = 0
    private var answersInWindow = 0
    private let threads = MatchRoomThreadGroup()

    /// - Parameter room: 每来一个查询问一次「现在开放的是哪个房间」。返回 nil 表示没开放，不回应。
    public init(configuration: Configuration = Configuration(),
                clock: any MatchRoomClock = MatchRoomSystemClock(),
                room: @escaping () -> MatchRoomDiscoveryRoomInfo?) {
        self.configuration = configuration
        self.clock = clock
        self.room = room
    }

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

    public var resources: MatchRoomTransportResources {
        state.lock()
        let open = (listener?.isReleased == false) ? 1 : 0
        state.unlock()
        return MatchRoomTransportResources(openSockets: open, liveThreads: threads.activeCount)
    }

    @discardableResult
    public func start() throws -> MatchRoomTransportEndpoint {
        state.lock()
        if runningFlag, let endpoint = boundEndpointValue {
            state.unlock()
            return endpoint
        }
        guard configuration.perSourceInterval.isFinite, configuration.perSourceInterval >= 0,
              configuration.maxAnswersPerSecond > 0, configuration.maxAnswersPerSecond <= 1000 else {
            state.unlock()
            throw MatchRoomTransportError.invalidLimits
        }
        runningFlag = true
        boundEndpointValue = nil
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        state.unlock()

        let opened: (MatchRoomSocketOwner, MatchRoomTransportEndpoint, Bool)
        do {
            opened = try openListener()
        } catch {
            state.lock()
            runningFlag = false
            state.unlock()
            throw error
        }
        state.lock()
        guard runningFlag, generation == lifecycleGeneration else {
            state.unlock()
            opened.0.retireAfterShutdown()
            throw MatchRoomTransportError.bindFailed(host: opened.1.host, port: opened.1.port, code: SocketCompat.ebadf)
        }
        listener = opened.0
        listenerIsWildcard = opened.2
        boundEndpointValue = opened.1
        state.unlock()
        emit(.listening(opened.1))
        threads.spawn(named: "MatchSticks.RoomDiscoveryResponder") { [weak self] in self?.listenLoop(generation: generation) }
        return opened.1
    }

    public func stop() {
        state.lock()
        runningFlag = false
        lifecycleGeneration &+= 1
        let listener = self.listener
        self.listener = nil
        state.unlock()
        listener?.retireAfterShutdown()
        threads.waitAll(timeout: 3)
    }

    private func openListener() throws -> (MatchRoomSocketOwner, MatchRoomTransportEndpoint, Bool) {
        let fd = SocketCompat.udpSocket()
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
        guard var local = listener.withSocket({ SocketCompat.localAddress($0) }) ?? nil,
              listener.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
            let code = SocketCompat.lastError
            listener.retire()
            throw MatchRoomTransportError.bindFailed(host: "0.0.0.0", port: configuration.port, code: code)
        }
        let endpoint = MatchRoomTransportEndpoint(host: SocketCompat.ipString(of: &local), port: SocketCompat.port(of: local))
        let wildcard = SocketCompat.hostOrderAddress(of: &local) == 0
        return (listener, endpoint, wildcard)
    }

    private func listenLoop(generation: UInt64) {
        // 多留一个字节：读出来的长度超过上限，说明这个数据报超长，整包丢弃
        var buffer = [UInt8](repeating: 0, count: MatchRoomDiscovery.maxDatagramSize + 1)
        while true {
            state.lock()
            let active = runningFlag && generation == lifecycleGeneration
            let listener = self.listener
            state.unlock()
            guard active, let listener else { return }
            guard let readable = listener.withSocket({ SocketCompat.waitReadable($0, timeoutMs: Self.pollIntervalMs) }) else {
                return
            }
            guard readable else { continue }
            var source = SocketCompat.emptyAddress()
            // 0 是零长度数据报：同样是畸形查询，照常记下、不回应
            let count = listener.withSocket { discoveryReceive($0, &buffer, buffer.count, &source) } ?? -1
            guard count >= 0 else { continue }
            handle(Array(buffer[0 ..< count]), from: source, on: listener)
        }
    }

    private static let pollIntervalMs = 100

    private func handle(_ bytes: [UInt8], from source: SocketCompat.Address, on listener: MatchRoomSocketOwner) {
        var origin = source
        let originText = SocketCompat.ipString(of: &origin)
        guard case .success(.query(let nonce, let code)) = MatchRoomDiscoveryPacket.decode(Data(bytes)) else {
            // 畸形包丢弃，不回应：不给人试探「这里有没有东西在听」的机会
            emit(.malformedQuery(originText))
            return
        }
        // 来源地址为零的查询无从回应
        guard SocketCompat.hostOrderAddress(of: &origin) != 0 else { return }
        guard let room = room(), room.code == code else {
            // 没开放房间，或者码不对：不回应，也不透露房间里有没有这个码
            emit(.queryIgnored(originText))
            return
        }
        guard admitAnswer(to: originText) else {
            emit(.rateLimited(originText))
            return
        }
        answer(nonce: nonce, room: room, to: &origin, originText: originText, on: listener)
    }

    /// 速率闸：同一个来源有最小间隔，全局有每秒上限。放行返回 true。
    private func admitAnswer(to source: String) -> Bool {
        let now = clock.now()
        state.lock()
        defer { state.unlock() }
        if now - windowStart >= 1 {
            windowStart = now
            answersInWindow = 0
        }
        guard answersInWindow < configuration.maxAnswersPerSecond else { return false }
        // 来源表有界：条目太多（被人换着地址刷）就整表清空重来
        if lastAnswerAt.count > 256 { lastAnswerAt.removeAll() }
        for (key, at) in lastAnswerAt where now - at > 10 { lastAnswerAt[key] = nil }
        if let last = lastAnswerAt[source], now - last < configuration.perSourceInterval { return false }
        lastAnswerAt[source] = now
        answersInWindow += 1
        return true
    }

    private func answer(nonce: UInt64, room: MatchRoomDiscoveryRoomInfo, to source: inout SocketCompat.Address,
                        originText: String, on listener: MatchRoomSocketOwner) {
        let response = MatchRoomDiscoveryPacket.response(nonce: nonce, roomCode: room.code, port: room.port, hostName: room.hostName)
        let data: Data
        switch response.encodeChecked() {
        case .success(let encoded): data = encoded
        // 房间信息编不出合法应答：不回应，记下原因
        case .failure(let error):
            emit(.replyUnencodable(error))
            return
        }
        var sent = false
        var failure: Int32?
        // 监听绑在 0.0.0.0 上时，回包从哪块网卡出由系统路由决定——双网卡下可能拐进 Wi-Fi 或 VPN 的虚拟网卡。
        // 按来源地址挑同网段的物理网卡，另开一个绑在那块网卡地址上的套接字来发：应答的源地址就是它的地址。
        if listenerIsWildcard, SocketCompat.supportsInterfaceBinding,
           let pick = DirectInterface.select(target: originText, candidates: DirectInterface.ipv4Candidates()) {
            let fd = SocketCompat.udpSocket()
            if fd >= 0 {
                let reply = MatchRoomSocketOwner(fd)
                if SocketCompat.setBoundInterfaceIndex(fd, pick.index) != 0 {
                    emit(.interfacePinFailed(SocketCompat.lastError))
                }
                var local = SocketCompat.address(SocketCompat.ipv4AddressString(pick.address), port: 0) ?? SocketCompat.anyAddress(port: 0)
                if reply.withSocket({ SocketCompat.bindSocket($0, &local) }) == 0 {
                    if reply.withSocket({ SocketCompat.sendDatagram($0, data, &source) }) == data.count { sent = true }
                    else { failure = SocketCompat.lastError }
                }
                reply.retireAfterShutdown()
            }
        }
        if !sent {
            // 没有可挑的网卡（Windows、回环、跨网段），或者上面没发成：从监听套接字回，按系统路由
            let outcome = listener.withSocket { SocketCompat.sendDatagram($0, data, &source) }
            if outcome == data.count {
                sent = true
            } else if failure == nil {
                failure = outcome == nil ? SocketCompat.ebadf : SocketCompat.lastError
            }
        }
        emit(sent ? .answered(originText) : .replyFailed(failure ?? SocketCompat.eio))
    }

    private func emit(_ event: MatchRoomDiscoveryEvent) {
        onEvent?(event)
    }
}

// MARK: - 查询端（成员）

/// 找房主：向各网卡的定向广播地址（以及额外指定的单播地址）发查询，收集应答。
/// 房间码只是「给人看」的过滤条件，发现到的入口仍要经过房主的权威流程才能真正入房。
public final class MatchRoomDiscoverySearch: @unchecked Sendable {

    public let request: MatchRoomDiscoveryRequest
    public var onHit: ((MatchRoomDiscoveryHit) -> Void)?
    public var onEvent: ((MatchRoomDiscoveryEvent) -> Void)?

    private let nonce: UInt64
    private let clock: any MatchRoomClock
    private let state = NSCondition()
    private var socket: MatchRoomSocketOwner?
    private var hits: [MatchRoomDiscoveryHit] = []
    private var cancelled = false
    private let threads = MatchRoomThreadGroup()

    public init(_ request: MatchRoomDiscoveryRequest, random: MatchRoomRandomSource = .system,
                clock: any MatchRoomClock = MatchRoomSystemClock()) {
        self.request = request
        var generator = random
        nonce = generator.next()
        self.clock = clock
    }

    public var isRunning: Bool {
        state.lock()
        defer { state.unlock() }
        return socket != nil
    }

    /// 到目前为止的命中。
    public var found: [MatchRoomDiscoveryHit] {
        state.lock()
        defer { state.unlock() }
        return hits
    }

    public var resources: MatchRoomTransportResources {
        state.lock()
        let open = (socket?.isReleased == false) ? 1 : 0
        state.unlock()
        return MatchRoomTransportResources(openSockets: open, liveThreads: threads.activeCount)
    }

    /// 开始搜索。绑定失败同步抛错。
    public func start() throws {
        guard request.timeout.isFinite, request.timeout > 0 else {
            throw MatchRoomTransportError.invalidLimits
        }
        state.lock()
        if socket != nil {
            state.unlock()
            return
        }
        state.unlock()

        let fd = SocketCompat.udpSocket()
        guard fd >= 0 else { throw MatchRoomTransportError.socketCreationFailed(SocketCompat.lastError) }
        let socket = MatchRoomSocketOwner(fd)
        guard SocketCompat.setBroadcast(fd) else {
            let code = SocketCompat.lastError
            socket.retire()
            throw MatchRoomTransportError.socketCreationFailed(code)
        }
        switch MatchRoomBindingResolver.resolve(request.binding) {
        case .failure(let error):
            socket.retire()
            throw error
        case .success(let resolved):
            let bound = socket.withSocket { MatchRoomBindingResolver.bind(resolved, port: 0, to: $0) }
            guard let bound, bound.bindCode == nil else {
                let code = bound?.bindCode ?? SocketCompat.lastError
                socket.retire()
                throw MatchRoomTransportError.bindFailed(host: resolved.addressString, port: 0, code: code)
            }
        }
        guard socket.withSocket({ SocketCompat.setNonBlocking($0) }) == true else {
            let code = SocketCompat.lastError
            socket.retire()
            throw MatchRoomTransportError.socketCreationFailed(code)
        }

        state.lock()
        self.socket = socket
        state.unlock()
        threads.spawn(named: "MatchSticks.RoomDiscoverySearch") { [weak self] in self?.searchLoop() }
    }

    /// 取消搜索。已经返回的命中保留。
    public func cancel() {
        state.lock()
        cancelled = true
        let socket = self.socket
        self.socket = nil
        state.unlock()
        socket?.retireAfterShutdown()
    }

    /// 阻塞到搜索结束（超时或取消），返回全部命中。
    public func wait() -> [MatchRoomDiscoveryHit] {
        threads.waitAll(timeout: request.timeout + 5)
        return found
    }

    private static let pollIntervalMs = 100

    private func searchLoop() {
        // 结束时（超时或取消）放掉套接字：搜索对象还活着也不再占着端口
        defer {
            state.lock()
            let leftover = socket
            self.socket = nil
            state.unlock()
            leftover?.retireAfterShutdown()
        }
        // 多留一个字节：读出来的长度超过上限，说明这个数据报超长，整包丢弃
        var buffer = [UInt8](repeating: 0, count: MatchRoomDiscovery.maxDatagramSize + 1)
        let start = clock.now()
        let deadline = start + request.timeout
        var round = 0
        while true {
            state.lock()
            let stopped = cancelled
            let empty = hits.isEmpty
            let socket = self.socket
            state.unlock()
            guard !stopped, let socket else { return }
            let now = clock.now()
            // 广播会丢：过半还没找到就再发一轮
            if round == 0 || (round == 1 && empty && now - start >= request.timeout / 2) {
                round += 1
                emit(.queriesSent(count: sendQueries(on: socket)))
            }
            let remaining = deadline - now
            if remaining <= 0 { return }
            let waitMs = max(1, min(Int(remaining * 1000), Self.pollIntervalMs))
            guard let readable = socket.withSocket({ SocketCompat.waitReadable($0, timeoutMs: waitMs) }) else { return }
            guard readable else { continue }
            var source = SocketCompat.emptyAddress()
            // 0 是零长度数据报：同样是畸形应答，照常记下
            let count = socket.withSocket { discoveryReceive($0, &buffer, buffer.count, &source) } ?? -1
            guard count >= 0 else { continue }
            handle(Array(buffer[0 ..< count]), from: source)
        }
    }

    /// 发出查询，返回发出去的数据报个数。
    private func sendQueries(on socket: MatchRoomSocketOwner) -> Int {
        guard case .success(let data) = MatchRoomDiscoveryPacket.query(nonce: nonce, roomCode: request.roomCode).encodeChecked() else {
            return 0
        }
        var sent = 0
        for host in request.unicastHosts {
            guard var target = SocketCompat.address(host, port: request.port) else { continue }
            if socket.withSocket({ SocketCompat.sendDatagram($0, data, &target) }) == data.count { sent += 1 }
        }
        guard request.broadcast else { return sent }
        var targets = MatchRoomDiscoveryInterfaces.broadcastTargets(from: DirectInterface.ipv4Candidates())
        // 受限广播 255.255.255.255 只在拿不到网卡清单时兜底；指定了网卡而清单里又没有它，就不发
        var limitedFallback = true
        // 请求指定的网卡：广播发完要把套接字恢复到它上面。没指定（.any，或只给地址而它所在的网卡认不出）为 0
        var requested: UInt32 = 0
        if case .success(let resolved) = MatchRoomBindingResolver.resolve(request.binding) {
            // 回环上的广播没有谁收得到：回环测试靠 unicastHosts 里的 127.0.0.1
            if resolved.address & 0xFF00_0000 == 0x7F00_0000 { return sent }
            requested = resolved.interfaceIndex
            if resolved.interfaceIndex != 0 {
                targets = targets.filter { $0.interfaceIndex == resolved.interfaceIndex }
                limitedFallback = false
            }
        }
        if targets.isEmpty {
            guard limitedFallback, var target = SocketCompat.address("255.255.255.255", port: request.port) else {
                return sent
            }
            return sent + (socket.withSocket({ SocketCompat.sendDatagram($0, data, &target) }) == data.count ? 1 : 0)
        }
        return sent + Self.sendBroadcasts(data, to: targets, port: request.port, on: socket, requestedInterface: requested)
    }

    /// 向每块目标网卡发一条定向广播：发之前把套接字钉到那块网卡上，定向广播不会拐进别的口。
    /// 发完全部恢复成请求指定的网卡（0 = 解除绑定）。查询端只有这一个套接字，收发都用它：
    /// 留在最后一块网卡上的话，别的网卡回来的应答全被内核滤掉，下一轮发给别处的查询也从那块网卡出去。
    /// 钉与恢复都走 setEgressInterfaceIndex：Linux 上非特权进程用 SO_BINDTOIFINDEX 钉得住、解不开，
    /// 上一版就是在这里把查询套接字永远留在了最后一块网卡上。
    /// 返回发出去的数据报个数。公开仅供行为测试；搜索线程每一轮经 sendQueries 调它。
    public static func sendBroadcasts(_ data: Data, to targets: [MatchRoomDiscoveryBroadcastTarget], port: UInt16,
                                      on socket: MatchRoomSocketOwner, requestedInterface: UInt32) -> Int {
        var sent = 0
        var pinned: UInt32 = 0
        defer {
            // 没钉过，或者钉的正是请求指定的网卡：不用动
            if pinned != 0, pinned != requestedInterface {
                _ = socket.withSocket { SocketCompat.setEgressInterfaceIndex($0, requestedInterface) }
            }
        }
        for target in targets {
            if SocketCompat.supportsInterfaceBinding, pinned != target.interfaceIndex,
               socket.withSocket({ SocketCompat.setEgressInterfaceIndex($0, target.interfaceIndex) }) == 0 {
                pinned = target.interfaceIndex
            }
            guard var destination = SocketCompat.address(target.broadcastAddress, port: port) else { continue }
            if socket.withSocket({ SocketCompat.sendDatagram($0, data, &destination) }) == data.count { sent += 1 }
        }
        return sent
    }

    private func handle(_ bytes: [UInt8], from source: SocketCompat.Address) {
        var origin = source
        let originText = SocketCompat.ipString(of: &origin)
        guard case .success(.response(let echo, let code, let port, let hostName)) = MatchRoomDiscoveryPacket.decode(Data(bytes)),
              // 只认回显了本机随机数、且房间码与查询一致的应答
              echo == nonce, code == request.roomCode, SocketCompat.hostOrderAddress(of: &origin) != 0 else {
            // 畸形或对不上号的应答：丢弃。不猜，也不当成命中
            emit(.malformedResponse(originText))
            return
        }
        let hit = MatchRoomDiscoveryHit(roomCode: code, hostName: hostName, address: originText, port: port)
        state.lock()
        let fresh = !hits.contains { $0.address == hit.address && $0.port == hit.port }
        if fresh { hits.append(hit) }
        state.unlock()
        if fresh {
            onHit?(hit)
            emit(.hit(hit))
        }
    }

    private func emit(_ event: MatchRoomDiscoveryEvent) {
        onEvent?(event)
    }
}
