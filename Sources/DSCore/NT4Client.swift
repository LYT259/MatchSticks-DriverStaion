import Foundation

// MARK: - NT4Client：机器人侧 NetworkTables 客户端（AI CLI Phase 1，ADR-0022）
//
// 连的是机器人或仿真器上的 NT4 服务端（roboRIO 默认 5810），不是 DS 自己的 NT4Server。NT4Server 是
// DS 侧的服务端，等 MrcComm 反连；这里是客户端，主动去连别人。两者不共用连接。
//
// 传输：SocketCompat 的非阻塞 TCP + 手写 WebSocket 客户端（RFC 6455 握手与帧）。
// - 客户端发出的帧一律掩码，掩码密钥取自系统安全随机源；服务端发来的帧不得掩码；
// - 帧长先按 UInt64 校验再转 Int，单帧负载上限 1 MiB；握手与读取都有时间上限；
// - 句柄由 AICloseOnce 独占，只关一次，不会出现重复 close 或用到已被复用的描述符。
//
// 线协议（v4.1，子协议 v4.1.networktables.first.wpi.edu）：
// - 文本帧：JSON 数组。发 subscribe / unsubscribe / publish / unpublish，收 announce / unannounce / properties；
// - 二进制帧：msgpack，可以多段拼接。服务端 → 客户端有两种写法都认：
//     标准 [[ts], [topicId, value], [topicId, value] …]，时间戳沿用到下一个 [ts]；
//     本仓库 DS 侧 NT4Server 转发的 [topicId, ts, value] 与 [topicId, ts, typeId, value]；
// - 客户端 → 服务端：[pubuid, ts_us, typeId, value]。
//
// 权限：connect、subscribe、set 每次都过 AIPolicy。Phase 1 的 CLI 只用到只读部分，但 set 的内核
// 白名单校验在这里就是完整的，后面阶段接入时不必再补。

public final class NT4Client: @unchecked Sendable {
    public static let defaultPort: UInt16 = 5810
    public static let defaultHost = "127.0.0.1"
    public static let subprotocol = "v4.1.networktables.first.wpi.edu"
    public static let maximumFramePayloadBytes = 1 << 20
    private static let maximumHandshakeBytes = 16 * 1024
    private static let maximumTopics = 4096
    private static let maximumTopicNameBytes = 256
    private static let maximumSampleBuffer = 4096
    private static let maximumSubscriptions = 64
    private static let maximumPublishers = 64
    private static let maximumMessageEntries = 256
    private static let sendTimeoutMs = 5_000
    private static let readerIdleMs = 100
    private static let maximumPropertiesBytes = 4096

    /// NT4 值。float 与 double 分开，int 是 64 位。
    public enum Value: Sendable, Equatable {
        case boolean(Bool)
        case double(Double)
        case int(Int64)
        case float(Float)
        case string(String)
        case raw(Data)
        // 数组的类型编号 = 元素类型编号 + 16（官方协议文档的 Supported Data Types 表）
        case booleanArray([Bool])
        case doubleArray([Double])
        case intArray([Int64])
        case floatArray([Float])
        case stringArray([String])

        /// 线协议的类型编号
        public var typeID: Int {
            switch self {
            case .boolean: return 0
            case .double: return 1
            case .int: return 2
            case .float: return 3
            case .string: return 4
            case .raw: return 5
            case .booleanArray: return 16
            case .doubleArray: return 17
            case .intArray: return 18
            case .floatArray: return 19
            case .stringArray: return 20
            }
        }

        public var typeName: String {
            switch self {
            case .boolean: return "boolean"
            case .double: return "double"
            case .int: return "int"
            case .float: return "float"
            case .string: return "string"
            case .raw: return "raw"
            case .booleanArray: return "boolean[]"
            case .doubleArray: return "double[]"
            case .intArray: return "int[]"
            case .floatArray: return "float[]"
            case .stringArray: return "string[]"
            }
        }

        /// 数组里元素个数的上限。单个帧本来就有 1 MiB 上限，这里再拦一道，解码时不必担心被一个超长数组拖住。
        public static let maximumArrayElements = 4096
        public static let maximumWriteStringBytes = 4096
        public static let maximumWriteRawBytes = 4096

        /// 给 CLI 与 IPC 用的带类型对象。字符串是不可信外部文本，按 AIUntrustedData 封装。
        public var json: AIJSON {
            switch self {
            case .boolean(let value):
                return ["type": "boolean", "value": .bool(value)]
            case .double(let value):
                return NT4Client.numericJSON(type: "double", value)
            case .int(let value):
                return ["type": "int", "value": .int(value)]
            case .float(let value):
                return NT4Client.numericJSON(type: "float", Double(value))
            case .string(let value):
                return ["type": "string", "value": AIUntrustedData(value, source: .nt4String).json]
            case .raw(let data):
                let kept = data.prefix(4096)
                return [
                    "type": "raw",
                    "byteCount": .int(Int64(data.count)),
                    "truncated": .bool(data.count > kept.count),
                    "base64": .string(Data(kept).base64EncodedString()),
                ]
            case .booleanArray(let items):
                return ["type": .string(typeName), "value": .array(items.map(AIJSON.bool))]
            case .doubleArray(let items):
                return ["type": .string(typeName), "value": .array(items.map { NT4Client.numericJSON(type: "double", $0)["value"] })]
            case .intArray(let items):
                return ["type": .string(typeName), "value": .array(items.map(AIJSON.int))]
            case .floatArray(let items):
                return ["type": .string(typeName), "value": .array(items.map { NT4Client.numericJSON(type: "float", Double($0))["value"] })]
            case .stringArray(let items):
                // 每个元素都是不可信外部文本，各自封装
                return ["type": .string(typeName),
                        "value": .array(items.map { AIUntrustedData($0, source: .nt4String, maximumBytes: 1024).json })]
            }
        }

        /// 按显式类型解析一个要写出去的值：`{"type": "double", "value": 1.5}`。
        ///
        /// 类型必须明写，取值必须与类型严格对得上：int 不收 1.5，boolean 不收 0，数组元素必须同一种类型。
        /// 对不上返回 nil，不猜、不转换。字符串与 raw 有字节上限，数组有元素个数上限。
        public init?(typed json: AIJSON) {
            guard let type = json["type"].stringValue else { return nil }
            let value = json["value"]
            switch type {
            case "boolean":
                guard let flag = value.boolValue else { return nil }
                self = .boolean(flag)
            case "double":
                guard let number = Self.finiteNumber(value) else { return nil }
                self = .double(number)
            case "int":
                // 只认整数；写成 1.0 的字面量在 JSON 里是带小数点的数，不算整数
                guard case .int(let number) = value else { return nil }
                self = .int(number)
            case "float":
                guard let number = Self.finiteNumber(value), Float(number).isFinite else { return nil }
                self = .float(Float(number))
            case "string":
                guard let text = value.stringValue, text.utf8.count <= Self.maximumWriteStringBytes else { return nil }
                self = .string(text)
            case "raw":
                guard case .object(let fields) = value, fields.count == 1, let encoded = fields["base64"]?.stringValue,
                      encoded.utf8.count <= ((Self.maximumWriteRawBytes + 2) / 3) * 4,
                      let data = Data(base64Encoded: encoded), data.count <= Self.maximumWriteRawBytes else { return nil }
                self = .raw(data)
            case "boolean[]":
                guard let items = value.arrayValue, items.count <= Self.maximumArrayElements else { return nil }
                var parsed: [Bool] = []
                for item in items {
                    guard let flag = item.boolValue else { return nil }
                    parsed.append(flag)
                }
                self = .booleanArray(parsed)
            case "double[]":
                guard let items = value.arrayValue, items.count <= Self.maximumArrayElements else { return nil }
                var parsed: [Double] = []
                for item in items {
                    guard let number = Self.finiteNumber(item) else { return nil }
                    parsed.append(number)
                }
                self = .doubleArray(parsed)
            case "int[]":
                guard let items = value.arrayValue, items.count <= Self.maximumArrayElements else { return nil }
                var parsed: [Int64] = []
                for item in items {
                    guard case .int(let number) = item else { return nil }
                    parsed.append(number)
                }
                self = .intArray(parsed)
            case "float[]":
                guard let items = value.arrayValue, items.count <= Self.maximumArrayElements else { return nil }
                var parsed: [Float] = []
                for item in items {
                    guard let number = Self.finiteNumber(item), Float(number).isFinite else { return nil }
                    parsed.append(Float(number))
                }
                self = .floatArray(parsed)
            case "string[]":
                guard let items = value.arrayValue, items.count <= 1024 else { return nil }
                var parsed: [String] = []
                var bytes = 0
                for item in items {
                    guard let text = item.stringValue else { return nil }
                    bytes += text.utf8.count
                    guard bytes <= Self.maximumWriteStringBytes * 16 else { return nil }
                    parsed.append(text)
                }
                self = .stringArray(parsed)
            default:
                return nil
            }
        }

        /// 数值列（.int 与 .double 都算），非有限值不算。
        private static func finiteNumber(_ value: AIJSON) -> Double? {
            guard let number = value.doubleValue else { return nil }
            return number.isFinite ? number : nil
        }

        /// 进时间序列与指标的朴素取值：数值就是数值、布尔就是布尔；字符串按不可信数据封装，
        /// raw 只记字节数，数组只记类型与元素个数。带类型包装的 json 留给 nt.get 一类的地方用。
        public var plainJSON: AIJSON {
            switch self {
            case .boolean(let value): return .bool(value)
            case .double(let value): return .double(value.isFinite ? value : 0)
            case .int(let value): return .int(value)
            case .float(let value): return .double(Double(value.isFinite ? value : 0))
            case .string(let value): return AIUntrustedData(value, source: .nt4String).json
            case .raw(let value): return ["rawBytes": .int(Int64(value.count))]
            case .booleanArray(let items): return ["type": .string(typeName), "count": .int(Int64(items.count))]
            case .doubleArray(let items): return ["type": .string(typeName), "count": .int(Int64(items.count))]
            case .intArray(let items): return ["type": .string(typeName), "count": .int(Int64(items.count))]
            case .floatArray(let items): return ["type": .string(typeName), "count": .int(Int64(items.count))]
            case .stringArray(let items): return ["type": .string(typeName), "count": .int(Int64(items.count))]
            }
        }

        /// 能送上线的 msgpack 原值
        var packable: Any {
            switch self {
            case .boolean(let value): return value
            case .double(let value): return value
            case .int(let value): return value
            case .float(let value): return value
            case .string(let value): return value
            case .raw(let value): return value
            case .booleanArray(let value): return value
            case .doubleArray(let value): return value
            case .intArray(let value): return value
            case .floatArray(let value): return value
            case .stringArray(let value): return value
            }
        }
    }

    /// 一个已公告的主题。
    public struct Topic: Sendable, Equatable {
        public let name: String
        public let id: UInt32
        public let type: String
        public let properties: AIJSON

        /// 名字、类型与属性都来自对端，是外部文本。
        public var json: AIJSON {
            return [
                "id": .int(Int64(id)),
                "name": AIUntrustedData(name, source: .nt4Topic).json,
                "type": AIUntrustedData(type, source: .nt4Topic).json,
                "properties": NT4Client.sanitizedProperties(properties),
            ]
        }
    }

    /// 一次取值。
    public struct Sample: Sendable, Equatable {
        public let topicID: UInt32
        public let topicName: String?
        public let timestampMicros: Int64
        public let value: Value

        public var json: AIJSON {
            var object: [String: AIJSON] = [
                "topicId": .int(Int64(topicID)),
                "topic": AIUntrustedData(topicName ?? "", source: .nt4Topic).json,
                "timestampMicros": .int(timestampMicros),
                "value": value.json,
            ]
            object["knownTopic"] = .bool(topicName != nil)
            return .object(object)
        }
    }

    public enum State: Sendable, Equatable {
        case disconnected
        case connecting
        case connected(host: String)
        case failed(reason: String)

        public var summary: String {
            switch self {
            case .disconnected: return "disconnected"
            case .connecting: return "connecting"
            case .connected(let host): return "connected to \(host)"
            case .failed(let reason): return "failed: \(reason)"
            }
        }
    }

    public enum Failure: Error, Sendable, Equatable {
        case denied(AIDenial)
        case invalidArgument(String)
        case notConnected
        case alreadyConnected
        case transport(String)
        case timeout(String)
        case protocolError(String)
        /// 对端声称的帧长度超过上限，带着原始的 64 位长度
        case frameTooLarge(UInt64)
        case systemRandomUnavailable
    }

    public struct Options {
        public var connectTimeout: TimeInterval = 2
        public var handshakeTimeout: TimeInterval = 2
        /// 每帧的掩码密钥。默认取系统安全随机源；测试可以注入固定值。
        public var maskingKey: () -> [UInt8]? = { SocketCompat.secureRandomBytes(4) }
        /// 握手完成后立刻订阅的主题前缀。NT4 服务端只公告订阅范围内的主题，想列出主题就得先订阅。
        public var subscribeOnConnect: [String] = []
        /// 握手请求行里的客户端名（NT4 的连接路径是 /nt/<客户端名>）。只收 ASCII 字母、数字、`-`、`_`、`.`，
        /// 至少一个字母或数字，最多 128 字节；连接之前校验，不合法报 invalid_client_name。
        public var clientName = NT4Client.defaultClientName
        public init() {}
    }

    /// 登记一个取值回调，返回注销用的编号。回调在读取线程上调用，不要在里面阻塞。
    /// onSample 只有一个，多个使用方（宿主的各个会话）各登记各的。
    @discardableResult
    public func addObserver(_ handler: @escaping (Sample) -> Void) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID()
        observers[id] = handler
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// 取到新值时回调（读取线程上调用，不要在里面再调本对象的阻塞方法）。
    public var onSample: ((Sample) -> Void)?
    public var onAnnounce: ((Topic) -> Void)?
    public var onUnannounce: ((Topic) -> Void)?
    public var onStateChange: ((State) -> Void)?

    private let options: Options
    private let lock = NSLock()
    private let sendLock = NSLock()
    private let sampleCondition = NSCondition()
    private var storedState: State = .disconnected
    private var storedFailure: Failure?
    private var link: AICloseOnce<Int32>?
    private var target: AIPolicyTarget?
    private var topicsByID: [UInt32: Topic] = [:]
    private var latestByName: [String: Sample] = [:]
    private var subscriptions: [Int64: [String]] = [:]
    private var nextSubscriptionID: Int64 = 1
    private var publishers: [String: (pubuid: Int64, typeID: Int)] = [:]
    private var nextPublisherID: Int64 = 1
    private var published: Set<String> = []
    private var serverTimestampMicros: Int64 = 0
    private var pendingSamples: [Sample] = []
    private var observers: [UUID: (Sample) -> Void] = [:]

    public static let maximumClientNameBytes = 128
    /// 握手请求行里默认的客户端名：工具名加进程号，同机并发的几次调用也分得开。
    public static let defaultClientName = "MatchSticks-AI-CLI-\(ProcessInfo.processInfo.processIdentifier)"

    public init(options: Options = Options()) {
        self.options = options
    }

    /// 客户端名能不能放进握手请求行：1 到 128 个字节的 ASCII 字母、数字、`-`、`_`、`.`，且至少有一个字母或数字。
    /// 名字直接拼进请求行，所以 @、空白、控制字符（换行能往请求里塞头）和路径里要转义的字符一律不收；
    /// 只由点与横线组成的是路径片段，也不是名字。
    static func isValidClientName(_ name: String) -> Bool {
        guard (1...maximumClientNameBytes).contains(name.utf8.count) else { return false }
        var hasAlphanumeric = false
        for scalar in name.unicodeScalars {
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9": hasAlphanumeric = true
            case "-", "_", ".": break
            default: return false
            }
        }
        return hasAlphanumeric
    }

    deinit {
        link?.retireInterrupting()
    }

    public var state: State {
        lock.lock()
        defer { lock.unlock() }
        return storedState
    }

    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    /// 最近一次失败的原因，成功连上后清空。
    public var lastFailure: Failure? {
        lock.lock()
        defer { lock.unlock() }
        return storedFailure
    }

    /// 连接时核验过的目标。
    public var currentTarget: AIPolicyTarget? {
        lock.lock()
        defer { lock.unlock() }
        return target
    }

    // MARK: 连接

    /// 连接一个 NT4 服务端并完成 WebSocket 握手。
    ///
    /// 只收 IPv4 字面量或 `localhost`：别的名字要走 DNS，等待时间不受超时约束，也可能被解析到别处。
    /// 连接前后各判一次策略：连之前看配置目标与将要拨的地址，连上之后再加上实际连上的对端地址。
    public func connect(host: String = NT4Client.defaultHost, port: UInt16 = NT4Client.defaultPort,
                        policy: AIPolicy) throws {
        guard port != 0 else { throw Failure.invalidArgument("invalid_port") }
        guard NT4Client.isValidClientName(options.clientName) else { throw Failure.invalidArgument("invalid_client_name") }
        let resolved = try NT4Client.resolvedAddresses(for: host)
        guard let destination = resolved.first else { throw Failure.invalidArgument("target_unresolvable") }
        // 连之前按「将要拨的那个地址」判一次；连上之后按实际连上的对端再判一次（见 establish）
        let requested = AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: resolved, peerAddress: destination)
        if let denial = policy.evaluate(.nt4Read(target: requested)).denial {
            throw Failure.denied(denial)
        }

        lock.lock()
        switch storedState {
        case .connected, .connecting:
            lock.unlock()
            throw Failure.alreadyConnected
        default:
            break
        }
        storedState = .connecting
        storedFailure = nil
        lock.unlock()
        onStateChange?(.connecting)

        switch establish(host: host, port: port, resolved: resolved, destination: destination, policy: policy) {
        case .success(let session):
            lock.lock()
            link = session.holder
            target = session.target
            storedState = .connected(host: destination)
            lock.unlock()
            do {
                // 握手后的第一帧由本线程发出；读取循环起来之前不会有别的发送
                for prefix in options.subscribeOnConnect {
                    _ = try registerSubscription([prefix])
                }
            } catch {
                finish(.failed(reason: NT4Client.reason(of: (error as? Failure) ?? .transport("subscribe_failed"))))
                throw error
            }
            onStateChange?(.connected(host: destination))
            Thread.detachNewThread { [weak self] in self?.readerLoop(session.holder, initial: session.leftover) }
        case .failure(let failure):
            let failed = State.failed(reason: NT4Client.reason(of: failure))
            lock.lock()
            storedState = failed
            storedFailure = failure
            lock.unlock()
            onStateChange?(failed)
            throw failure
        }
    }

    /// 断开。之后可以重新连接。
    public func disconnect() {
        finish(.disconnected)
    }

    private struct Established {
        let holder: AICloseOnce<Int32>
        let leftover: [UInt8]
        let target: AIPolicyTarget
    }

    /// 拨号、核对对端、握手。任何一步失败都先把句柄关掉再返回原因。
    private func establish(host: String, port: UInt16, resolved: [String], destination: String,
                           policy: AIPolicy) -> Result<Established, Failure> {
        var holder: AICloseOnce<Int32>?
        do {
            let fd: Int32
            switch DSClient.boundedTCPConnect(to: destination, port: port, timeout: options.connectTimeout) {
            case .connected(let connected):
                fd = connected
            case .refused:
                throw Failure.transport("connection_refused")
            case .timedOut:
                throw Failure.timeout("connect")
            case .unreachable:
                throw Failure.transport("network_unreachable")
            case .error(let code):
                throw Failure.transport("connect_error_\(code)")
            }
            let created = AICloseOnce<Int32>(fd, interrupt: { SocketCompat.shutdownReadWrite($0) },
                                             release: { SocketCompat.closeSocket($0) })
            holder = created
            var peer: String?
            if var peerAddress = SocketCompat.peerAddress(fd) {
                peer = SocketCompat.ipString(of: &peerAddress)
            }
            let verified = AIPolicyTarget.verify(configuredHost: host, resolvedAddresses: resolved, peerAddress: peer)
            if let denial = policy.evaluate(.nt4Read(target: verified)).denial {
                throw Failure.denied(denial)
            }
            // 实际连上的必须就是拨号的那个地址
            guard peer == destination else { throw Failure.protocolError("peer_mismatch") }
            let leftover = try performHandshake(fd, host: destination, port: port)
            return .success(Established(holder: created, leftover: leftover, target: verified))
        } catch {
            holder?.retireInterrupting()
            return .failure((error as? Failure) ?? .transport("connect_failed"))
        }
    }

    /// 只收 IPv4 字面量或 localhost，一律规整成点分十进制。带前导零的字面量这里照样规整，
    /// 但策略层不把它当回环（见 AIPolicy.isLoopbackAddress），只读策略下连之前就被拒。
    static func resolvedAddresses(for host: String) throws -> [String] {
        if let numeric = SocketCompat.parseIPv4(host) { return [SocketCompat.ipv4AddressString(numeric)] }
        // 策略层认 ::1 是回环；拨号这一层暂时只有 IPv4，所以它和带方括号的写法都在这里说清楚
        if host == "::1" || host == "[::1]" { throw Failure.invalidArgument("ipv6_not_supported") }
        guard host.lowercased() == "localhost" else { throw Failure.invalidArgument("hostname_not_supported") }
        let addresses = SocketCompat.resolveIPv4Hosts("localhost").compactMap { text in
            SocketCompat.parseIPv4(text).map(SocketCompat.ipv4AddressString)
        }
        guard !addresses.isEmpty else { throw Failure.invalidArgument("target_unresolvable") }
        return addresses
    }

    private func performHandshake(_ fd: Int32, host: String, port: UInt16) throws -> [UInt8] {
        guard let keyBytes = SocketCompat.secureRandomBytes(16) else { throw Failure.systemRandomUnavailable }
        let key = Data(keyBytes).base64EncodedString()
        // NT4 的连接路径是 /nt/<客户端名>：ntcore 一类服务端只认这个形式，不带名字的 /nt 会被拒
        var request = "GET /nt/\(options.clientName) HTTP/1.1\r\n"
        request += "Host: \(host):\(port)\r\n"
        request += "Upgrade: websocket\r\n"
        request += "Connection: Upgrade\r\n"
        request += "Sec-WebSocket-Key: \(key)\r\n"
        request += "Sec-WebSocket-Version: 13\r\n"
        request += "Sec-WebSocket-Protocol: \(NT4Client.subprotocol)\r\n\r\n"
        let budgetMs = max(1, Int(options.handshakeTimeout * 1000))
        let started = DispatchTime.now().uptimeNanoseconds
        guard SocketCompat.sendWithin(fd, Data(request.utf8), timeoutMs: budgetMs) else {
            throw Failure.transport("handshake_send_failed")
        }

        // 读到空行为止。空行之后可能已经跟着第一帧，留下交给读取循环。
        var received = Data()
        let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var headerEnd: Int?
        while headerEnd == nil {
            let remaining = budgetMs - NT4Client.elapsedMilliseconds(since: started)
            guard remaining > 0 else { throw Failure.timeout("handshake") }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let capacity = chunk.count
            let got = SocketCompat.receiveWithin(fd, &chunk, capacity, timeoutMs: remaining)
            if got == 0 { throw Failure.transport("closed_during_handshake") }
            if got == -2 { throw Failure.transport("handshake_read_failed") }
            guard got > 0 else { continue }
            received.append(contentsOf: chunk[0..<got])
            headerEnd = received.range(of: terminator).map { $0.lowerBound + terminator.count }
            guard received.count <= NT4Client.maximumHandshakeBytes else {
                throw Failure.protocolError("handshake_header_too_large")
            }
        }

        let end = headerEnd ?? 0
        let response = String(decoding: received.prefix(end), as: UTF8.self)
        let status = response.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard status.count >= 2, status[0].hasPrefix("HTTP/"), status[1] == "101" else {
            throw Failure.protocolError("handshake_rejected")
        }
        guard let accept = NT4Server.headerValue(response, "Sec-WebSocket-Accept"),
              accept == NT4Server.websocketAcceptKey(for: key) else {
            throw Failure.protocolError("bad_accept_key")
        }
        guard let upgrade = NT4Server.headerValue(response, "Upgrade"), upgrade.lowercased().contains("websocket") else {
            throw Failure.protocolError("not_a_websocket_upgrade")
        }
        let connection = (NT4Server.headerValue(response, "Connection") ?? "").lowercased()
        guard connection.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "upgrade" }) else {
            throw Failure.protocolError("connection_header_missing_upgrade")
        }
        if let negotiated = NT4Server.headerValue(response, "Sec-WebSocket-Protocol"), negotiated != NT4Client.subprotocol {
            throw Failure.protocolError("subprotocol_mismatch")
        }
        return [UInt8](received.suffix(from: end))
    }

    // MARK: 读取与订阅

    /// 订阅若干主题前缀（空串表示全部）。
    public func subscribe(prefixes: [String], policy: AIPolicy) throws {
        _ = try requireConnected(policy)
        _ = try registerSubscription(prefixes)
    }

    /// 登记并发送一条订阅，返回 subuid。
    private func registerSubscription(_ prefixes: [String]) throws -> Int64 {
        let cleaned = NT4Client.sanitizedPrefixes(prefixes)
        guard !cleaned.isEmpty else { throw Failure.invalidArgument("invalid_prefixes") }
        lock.lock()
        guard subscriptions.count < NT4Client.maximumSubscriptions else {
            lock.unlock()
            throw Failure.invalidArgument("too_many_subscriptions")
        }
        let subuid = nextSubscriptionID
        nextSubscriptionID += 1
        subscriptions[subuid] = cleaned
        lock.unlock()
        try sendText([.object([
            "method": "subscribe",
            "params": .object([
                "topics": .array(cleaned.map(AIJSON.string)),
                "subuid": .int(subuid),
                "options": .object(["pollingInterval": 0.1, "all": true, "topicOnly": false]),
            ]),
        ])])
        return subuid
    }

    /// 取消之前用同一组前缀建立的订阅。
    public func unsubscribe(prefixes: [String]) throws {
        let cleaned = NT4Client.sanitizedPrefixes(prefixes)
        guard !cleaned.isEmpty else { throw Failure.invalidArgument("invalid_prefixes") }
        lock.lock()
        let matches = subscriptions.filter { $0.value == cleaned }.map { $0.key }
        for subuid in matches { subscriptions.removeValue(forKey: subuid) }
        let connected: Bool
        if case .connected = storedState { connected = true } else { connected = false }
        lock.unlock()
        guard connected else { throw Failure.notConnected }
        for subuid in matches {
            try sendText([.object(["method": "unsubscribe", "params": .object(["subuid": .int(subuid)])])])
        }
    }

    /// 写一个主题的值。内核接口：只有策略允许 NT4 写、主题名在白名单前缀内、目标是核验过的才放行。
    /// Phase 1 没有任何 CLI 命令能走到这里。
    public func set(topic name: String, value: Value, policy: AIPolicy) throws {
        try set(topic: name, value: value, policy: policy, authorize: nil)
    }

    func set(topic name: String, value: Value, policy: AIPolicy, authorize: (() -> Bool)?) throws {
        guard AIPolicy.isValidTopicName(name) else { throw Failure.invalidArgument("invalid_topic") }
        let current = try requireConnected(policy)
        // 对端已经公告过这个主题、类型却与要写的值对不上：对端按协议会丢掉这条值，这里提前说清楚
        if let announced = announcedType(of: name), announced != value.typeName {
            throw Failure.invalidArgument("type_mismatch")
        }
        switch policy.evaluate(.nt4Write(topic: name, target: current)) {
        case .allowed:
            break
        case .requiresApproval:
            // 没有审批界面，一律不放行
            throw Failure.denied(AIDenial(code: .rejectedByApproval, reason: "approval_required"))
        case .denied(let denial):
            throw Failure.denied(denial)
        }
        lock.lock()
        var publisher = publishers[name]
        if publisher == nil {
            guard publishers.count < NT4Client.maximumPublishers else {
                lock.unlock()
                throw Failure.invalidArgument("too_many_publishers")
            }
            publisher = (pubuid: nextPublisherID, typeID: value.typeID)
            nextPublisherID += 1
            publishers[name] = publisher
        }
        let needsPublish = !published.contains(name)
        lock.unlock()
        guard let publisher else { return }
        guard publisher.typeID == value.typeID else { throw Failure.invalidArgument("type_mismatch") }
        if needsPublish {
            try sendText([.object([
                "method": "publish",
                "params": .object([
                    "name": .string(name),
                    "pubuid": .int(publisher.pubuid),
                    "type": .string(value.typeName),
                    "properties": .object([:]),
                ]),
            ])], authorize: authorize)
            lock.lock()
            published.insert(name)
            lock.unlock()
        }
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let payload = MsgPack.pack([publisher.pubuid, timestamp, value.typeID, value.packable] as [Any])
        try sendFrame(opcode: 0x2, payload: payload, authorize: authorize)
    }

    /// 当前已公告的主题，按名字排序。
    public func listTopics() -> [Topic] {
        lock.lock()
        defer { lock.unlock() }
        return topicsByID.values.sorted { $0.name < $1.name }
    }

    /// 对端给这个主题公告的类型（`double`、`int[]` 等）；没公告过返回 nil。
    public func announcedType(of name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return topicsByID.values.first { $0.name == name }?.type
    }

    /// 某个主题最近一次的值；没公告过或没收到过值返回 nil。
    public func get(topic name: String) -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        return latestByName[name]
    }

    /// 取走并清空到目前收到的值。读取循环不丢数据，缓冲区满了丢最旧的。
    public func drainSamples() -> [Sample] {
        sampleCondition.lock()
        defer { sampleCondition.unlock() }
        let taken = pendingSamples
        pendingSamples.removeAll(keepingCapacity: true)
        return taken
    }

    /// 等到有值可取，或超时。返回当下是否有值。
    @discardableResult
    public func waitForSamples(timeout: TimeInterval) -> Bool {
        sampleCondition.lock()
        defer { sampleCondition.unlock() }
        if pendingSamples.isEmpty {
            _ = sampleCondition.wait(until: Date(timeIntervalSinceNow: timeout))
        }
        return !pendingSamples.isEmpty
    }

    private func requireConnected(_ policy: AIPolicy) throws -> AIPolicyTarget {
        lock.lock()
        let current = target
        var connected = false
        if case .connected = storedState { connected = true }
        lock.unlock()
        guard connected, let current else { throw Failure.notConnected }
        if let denial = policy.evaluate(.nt4Read(target: current)).denial {
            throw Failure.denied(denial)
        }
        return current
    }

    static func sanitizedPrefixes(_ prefixes: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for prefix in prefixes.prefix(32) where prefix.utf8.count <= maximumTopicNameBytes {
            let cleaned = AIUntrustedData.escapeControlCharacters(in: prefix)
            if seen.insert(cleaned).inserted { result.append(cleaned) }
        }
        return result
    }

    // MARK: 发送

    private enum SendOutcome {
        case sent
        case closed
        case failed
    }

    /// 构造一个带掩码的客户端帧（RFC 6455 §5.1：客户端发出的帧必须掩码）。公开给行为测试核对字节。
    public static func maskedClientFrame(opcode: UInt8, payload: Data, mask: [UInt8]) -> Data {
        precondition(mask.count == 4)
        var out = Data([0x80 | (opcode & 0x0F)])
        let length = payload.count
        if length < 126 {
            out.append(UInt8(0x80 | length))
        } else if length <= 0xFFFF {
            out.append(0x80 | 126)
            out.append(UInt8(length >> 8))
            out.append(UInt8(length & 0xFF))
        } else {
            out.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((UInt64(length) >> UInt64(shift)) & 0xFF))
            }
        }
        out.append(contentsOf: mask)
        let bytes = [UInt8](payload)
        var masked = [UInt8](repeating: 0, count: bytes.count)
        for index in bytes.indices {
            masked[index] = bytes[index] ^ mask[index & 3]
        }
        out.append(contentsOf: masked)
        return out
    }

    private func buildMaskedFrame(opcode: UInt8, payload: Data) throws -> Data {
        guard let mask = options.maskingKey(), mask.count == 4 else { throw Failure.systemRandomUnavailable }
        return NT4Client.maskedClientFrame(opcode: opcode, payload: payload, mask: mask)
    }

    /// 同一条连接上的发送串行化：读取循环回 pong 与调用方发订阅可能同时发生。
    private func sendBytes(_ data: Data, authorize: (() -> Bool)? = nil) -> SendOutcome {
        lock.lock()
        let active = link
        lock.unlock()
        guard let active else { return .closed }
        return sendLock.withLock {
            guard authorize?() != false else { return .closed }
            guard active.withHandle({ SocketCompat.sendWithin($0, data, timeoutMs: NT4Client.sendTimeoutMs) }) == true else {
                return active.isClosed ? .closed : .failed
            }
            return .sent
        }
    }

    private func sendFrame(opcode: UInt8, payload: Data, authorize: (() -> Bool)? = nil) throws {
        let frame = try buildMaskedFrame(opcode: opcode, payload: payload)
        switch sendBytes(frame, authorize: authorize) {
        case .sent:
            return
        case .closed:
            throw Failure.notConnected
        case .failed:
            throw Failure.transport("send_failed")
        }
    }

    private func sendText(_ messages: [AIJSON], authorize: (() -> Bool)? = nil) throws {
        try sendFrame(opcode: 0x1, payload: AIJSON.encode(.array(messages)), authorize: authorize)
    }

    /// 读取循环里回控制帧。返回是否发出。
    private func replyControl(_ opcode: UInt8, payload: Data, on active: AICloseOnce<Int32>) -> Bool {
        guard let frame = try? buildMaskedFrame(opcode: opcode, payload: payload) else { return false }
        return sendLock.withLock {
            active.withHandle({ SocketCompat.sendWithin($0, frame, timeoutMs: NT4Client.sendTimeoutMs) }) == true
        }
    }

    // MARK: 读取循环

    private func readerLoop(_ active: AICloseOnce<Int32>, initial: [UInt8]) {
        var buffer = initial
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var fragmentOpcode: UInt8?
        var fragments = Data()
        while true {
            guard let frame = nextFrame(active, buffer: &buffer, chunk: &chunk) else { return }
            switch frame.opcode {
            case 0x8:
                // 对端关闭：回一个 close 帧再断
                _ = replyControl(0x8, payload: Data(), on: active)
                finish(.disconnected)
                return
            case 0x9:
                guard replyControl(0xA, payload: frame.payload, on: active) else {
                    abortReader(active, "send_failed", failure: .transport("send_failed"))
                    return
                }
            case 0xA:
                break
            case 0x1, 0x2:
                if frame.fin {
                    guard fragmentOpcode == nil else { return abortReader(active, "data_frame_inside_fragment") }
                    deliver(frame.opcode, frame.payload)
                } else {
                    guard fragmentOpcode == nil else { return abortReader(active, "nested_fragment") }
                    fragmentOpcode = frame.opcode
                    fragments = frame.payload
                }
            case 0x0:
                guard let started = fragmentOpcode else { return abortReader(active, "continuation_without_fragment") }
                guard fragments.count + frame.payload.count <= NT4Client.maximumFramePayloadBytes else {
                    return abortReader(active, "fragment_too_large", failure: .frameTooLarge(UInt64(fragments.count + frame.payload.count)))
                }
                fragments.append(frame.payload)
                if frame.fin {
                    fragmentOpcode = nil
                    deliver(started, fragments)
                    fragments = Data()
                }
            default:
                return abortReader(active, "unknown_opcode")
            }
        }
    }

    /// 读下一帧。连接结束（对端关闭、出错、超长帧）时更新状态并返回 nil。
    private func nextFrame(_ active: AICloseOnce<Int32>, buffer: inout [UInt8], chunk: inout [UInt8]) -> (fin: Bool, opcode: UInt8, payload: Data)? {
        let capacity = chunk.count
        while true {
            switch NT4Client.parseServerFrame(buffer) {
            case .needMore:
                guard let got = active.withHandle({ SocketCompat.receiveWithin($0, &chunk, capacity, timeoutMs: NT4Client.readerIdleMs) }) else {
                    return nil     // 已被本方关闭
                }
                if got > 0 {
                    buffer.append(contentsOf: chunk[0..<got])
                } else if got == 0 {
                    endLink(.transport("connection_closed"), reason: "connection_closed", on: active)
                    return nil
                } else if got == -2 {
                    endLink(.transport("connection_lost"), reason: "connection_lost", on: active)
                    return nil
                }
            case .failed(let problem):
                let failure = Failure.fromFrameProblem(problem)
                endLink(failure, reason: NT4Client.reason(of: failure), on: active)
                return nil
            case .frame(let fin, let opcode, let payload, let consumed):
                buffer.removeFirst(consumed)
                return (fin, opcode, payload)
            }
        }
    }

    private func abortReader(_ active: AICloseOnce<Int32>, _ reason: String, failure: Failure? = nil) {
        endLink(failure ?? .protocolError(reason), reason: reason, on: active)
    }

    private func endLink(_ failure: Failure, reason: String, on active: AICloseOnce<Int32>) {
        // 是本方先关的就不改状态，保持 disconnected
        guard !active.isClosed else { return }
        lock.lock()
        storedFailure = failure
        lock.unlock()
        finish(.failed(reason: reason))
    }

    private func deliver(_ opcode: UInt8, _ payload: Data) {
        if opcode == 0x1 {
            handleText(payload)
        } else {
            handleBinary(payload)
        }
    }

    private func finish(_ next: State) {
        lock.lock()
        let retiring = link
        link = nil
        target = nil
        storedState = next
        topicsByID.removeAll()
        latestByName.removeAll()
        subscriptions.removeAll()
        publishers.removeAll()
        published.removeAll()
        serverTimestampMicros = 0
        lock.unlock()
        retiring?.retireInterrupting()
        // 让等着取值的调用方醒来
        sampleCondition.lock()
        pendingSamples.removeAll(keepingCapacity: true)
        sampleCondition.broadcast()
        sampleCondition.unlock()
        onStateChange?(next)
    }

    // MARK: 文本帧

    private func handleText(_ payload: Data) {
        guard let message = try? AIJSON.decode(payload, maxDepth: 16), let entries = message.arrayValue else { return }
        for entry in entries.prefix(NT4Client.maximumMessageEntries) {
            guard let method = entry["method"].stringValue else { continue }
            let params = entry["params"]
            switch method {
            case "announce": applyAnnounce(params)
            case "unannounce": applyUnannounce(params)
            case "properties": applyProperties(params)
            default: continue
            }
        }
    }

    private func applyAnnounce(_ params: AIJSON) {
        guard let name = params["name"].stringValue, AIPolicy.isValidTopicName(name),
              name.utf8.count <= NT4Client.maximumTopicNameBytes,
              let identifier = params["id"].intValue, identifier >= 0, identifier <= Int64(UInt32.max),
              let type = params["type"].stringValue, type.utf8.count <= 32 else { return }
        // 规范要求 announce 带 properties；缺了按空对象处理，带了但不是对象才忽略这条公告
        let properties = params["properties"]
        if !properties.isNull, properties.objectValue == nil { return }
        let topic = Topic(name: name, id: UInt32(identifier), type: type,
                          properties: properties.objectValue.map { .object($0) } ?? .object([:]))
        lock.lock()
        if topicsByID[topic.id] == nil, topicsByID.count >= NT4Client.maximumTopics {
            lock.unlock()
            return
        }
        topicsByID[topic.id] = topic
        lock.unlock()
        onAnnounce?(topic)
    }

    private func applyUnannounce(_ params: AIJSON) {
        guard let name = params["name"].stringValue, let identifier = params["id"].intValue,
              identifier >= 0, identifier <= Int64(UInt32.max) else { return }
        lock.lock()
        let existing = topicsByID[UInt32(identifier)]
        // 名字对不上说明这条公告已经过期，不动
        if let existing, existing.name == name {
            topicsByID.removeValue(forKey: UInt32(identifier))
            latestByName.removeValue(forKey: name)
        }
        lock.unlock()
        if let existing, existing.name == name {
            onUnannounce?(existing)
        }
    }

    private func applyProperties(_ params: AIJSON) {
        guard let name = params["name"].stringValue, let props = params["props"].objectValue else { return }
        lock.lock()
        for (id, topic) in topicsByID where topic.name == name {
            topicsByID[id] = Topic(name: topic.name, id: topic.id, type: topic.type, properties: .object(props))
        }
        lock.unlock()
    }

    // MARK: 二进制帧

    private func handleBinary(_ payload: Data) {
        let bytes = [UInt8](payload)
        var offset = 0
        lock.lock()
        var serverTime = serverTimestampMicros
        lock.unlock()
        while offset < bytes.count {
            guard let total = NT4Client.msgpackValueLength(bytes, from: offset), total > 0 else { break }
            serverTime = applyBinaryArray(bytes, at: offset, length: total, serverTime: serverTime)
            offset += total
        }
        lock.lock()
        serverTimestampMicros = serverTime
        lock.unlock()
    }

    /// 处理一条顶层 msgpack 数组，返回更新后的服务端时间戳。不是数组、是空数组或结构不对就跳过。
    private func applyBinaryArray(_ bytes: [UInt8], at offset: Int, length: Int, serverTime: Int64) -> Int64 {
        var timestamp = serverTime
        // 空数组（0x90、0xDC 0x00 0x00、0xDD 0x00 0x00 0x00 0x00）也是合法的 msgpack，只是没有第一个元素：
        // 按结构不对处理，跳过。对端发一个字节就能让进程崩的事在这里堵住
        guard let elements = NT4Client.msgpackArrayElements(bytes, at: offset, length: length),
              let head = elements.first else { return timestamp }
        if NT4Client.msgpackArrayElements(bytes, at: head.offset, length: head.length) != nil {
            // 标准写法：[ts] 设置时间戳，[topicId, value] 用当前时间戳
            for element in elements {
                guard let inner = NT4Client.msgpackArrayElements(bytes, at: element.offset, length: element.length) else { continue }
                if inner.count == 1, let announced = NT4Client.decodeInt(bytes, inner[0]) {
                    timestamp = announced
                } else if inner.count == 2, let identifier = NT4Client.decodeInt(bytes, inner[0]),
                          let value = NT4Client.decodeValue(bytes, inner[1], declaredType: declaredTopicType(identifier)) {
                    deliverValue(topicID: identifier, timestampMicros: timestamp, value: value)
                }
            }
        } else if elements.count == 3 || elements.count == 4 {
            // DS 侧 NT4Server 转发的写法：[topicId, ts, value] 与 [topicId, ts, typeId, value]
            guard let identifier = NT4Client.decodeInt(bytes, elements[0]),
                  let stamp = NT4Client.decodeInt(bytes, elements[1]),
                  let value = NT4Client.decodeValue(bytes, elements[elements.count - 1],
                                                   declaredType: declaredTopicType(identifier)) else { return timestamp }
            timestamp = stamp
            deliverValue(topicID: identifier, timestampMicros: stamp, value: value)
        }
        return timestamp
    }

    /// 某个主题公告的类型（解空数组时要知道元素类型）。
    private func declaredTopicType(_ identifier: Int64) -> String? {
        guard identifier >= 0, identifier <= Int64(UInt32.max) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return topicsByID[UInt32(identifier)]?.type
    }

    private func deliverValue(topicID: Int64, timestampMicros: Int64, value: Value) {
        guard topicID >= 0, topicID <= Int64(UInt32.max) else { return }
        let identifier = UInt32(topicID)
        lock.lock()
        let name = topicsByID[identifier]?.name
        let sample = Sample(topicID: identifier, topicName: name, timestampMicros: timestampMicros, value: value)
        if let name { latestByName[name] = sample }
        let handlers = Array(observers.values)
        lock.unlock()
        sampleCondition.lock()
        pendingSamples.append(sample)
        if pendingSamples.count > NT4Client.maximumSampleBuffer { pendingSamples.removeFirst() }
        sampleCondition.signal()
        sampleCondition.unlock()
        onSample?(sample)
        for handler in handlers { handler(sample) }
    }

    // MARK: msgpack 与帧的纯函数

    enum FrameProblem: Equatable {
        case masked
        case reservedBitsSet
        case tooLarge(UInt64)
        case badControlFrame
        case unknownOpcode
    }

    enum ParsedFrame: Equatable {
        case needMore
        case failed(FrameProblem)
        case frame(fin: Bool, opcode: UInt8, payload: Data, consumed: Int)
    }

    /// 解服务端发来的一个帧。字节不够返回 needMore，由调用方读够了再试。
    static func parseServerFrame(_ bytes: [UInt8]) -> ParsedFrame {
        guard bytes.count >= 2 else { return .needMore }
        let first = bytes[0]
        let second = bytes[1]
        let fin = first & 0x80 != 0
        let opcode = first & 0x0F
        let masked = second & 0x80 != 0
        var length = Int(second & 0x7F)
        var headerSize = 2
        if length == 126 {
            guard bytes.count >= 4 else { return .needMore }
            length = Int(bytes[2]) << 8 | Int(bytes[3])
            headerSize = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return .needMore }
            var extended: UInt64 = 0
            for index in 0..<8 {
                extended = extended << 8 | UInt64(bytes[2 + index])
            }
            // 先按 UInt64 校验再转 Int：超长的 64 位长度直接转 Int 会溢出
            guard extended <= UInt64(maximumFramePayloadBytes) else { return .failed(.tooLarge(extended)) }
            length = Int(extended)
            headerSize = 10
        }
        guard !masked else { return .failed(.masked) }
        guard first & 0x70 == 0 else { return .failed(.reservedBitsSet) }
        if opcode >= 0x8 {
            // 控制帧不分片，负载不超过 125 字节
            guard opcode == 0x8 || opcode == 0x9 || opcode == 0xA else { return .failed(.unknownOpcode) }
            guard fin, length <= 125 else { return .failed(.badControlFrame) }
        } else {
            guard opcode == 0x0 || opcode == 0x1 || opcode == 0x2 else { return .failed(.unknownOpcode) }
        }
        guard bytes.count >= headerSize + length else { return .needMore }
        let payload = Data(bytes[headerSize..<(headerSize + length)])
        return .frame(fin: fin, opcode: opcode, payload: payload, consumed: headerSize + length)
    }

    /// 从 offset 起一个 msgpack 值的总字节数。越界、嵌套超过 16 层、遇到不认识的类型返回 nil。
    /// 只算长度不解值：既有解包器每读一个元素都会复制整段数据，大帧下是平方级的开销。
    static func msgpackValueLength(_ bytes: [UInt8], from offset: Int, depth: Int = 0) -> Int? {
        guard depth <= 16, offset >= 0, offset < bytes.count else { return nil }
        let mark = bytes[offset]
        func be(at header: Int, _ count: Int) -> Int? {
            guard offset + header + count <= bytes.count else { return nil }
            var value = 0
            for index in 0..<count {
                value = value << 8 | Int(bytes[offset + header + index])
            }
            return value
        }
        func sequence(items: Int, header: Int, stride: Int = 1) -> Int? {
            var cursor = offset + header
            for _ in 0..<(items * stride) {
                guard let size = msgpackValueLength(bytes, from: cursor, depth: depth + 1) else { return nil }
                cursor += size
            }
            return cursor - offset
        }
        switch mark {
        case 0x00...0x7F, 0xC0, 0xC2, 0xC3, 0xE0...0xFF: return 1
        case 0xCC, 0xD0: return 2
        case 0xCD, 0xD1: return 3
        case 0xCA, 0xCE, 0xD2: return 5
        case 0xCB, 0xCF, 0xD3: return 9
        case 0xA0...0xBF: return 1 + Int(mark & 0x1F)
        case 0xD9: return be(at: 1, 1).map { 2 + $0 }
        case 0xDA: return be(at: 1, 2).map { 3 + $0 }
        case 0xDB: return be(at: 1, 4).map { 5 + $0 }
        case 0xC4: return be(at: 1, 1).map { 2 + $0 }
        case 0xC5: return be(at: 1, 2).map { 3 + $0 }
        case 0xC6: return be(at: 1, 4).map { 5 + $0 }
        case 0x90...0x9F: return sequence(items: Int(mark & 0x0F), header: 1)
        case 0xDC: return be(at: 1, 2).flatMap { sequence(items: $0, header: 3) }
        case 0xDD: return be(at: 1, 4).flatMap { sequence(items: $0, header: 5) }
        case 0x80...0x8F: return sequence(items: Int(mark & 0x0F), header: 1, stride: 2)
        case 0xDE: return be(at: 1, 2).flatMap { sequence(items: $0, header: 3, stride: 2) }
        case 0xDF: return be(at: 1, 4).flatMap { sequence(items: $0, header: 5, stride: 2) }
        case 0xD4: return 3
        case 0xD5: return 4
        case 0xD6: return 6
        case 0xD7: return 10
        case 0xD8: return 18
        case 0xC7: return be(at: 1, 1).map { 3 + $0 }
        case 0xC8: return be(at: 1, 2).map { 4 + $0 }
        case 0xC9: return be(at: 1, 4).map { 6 + $0 }
        default: return nil     // 0xC1 在 msgpack 里未定义
        }
    }

    /// 数组的元素（各自的偏移与长度）。不是数组、元素越界或有剩余字节返回 nil。
    static func msgpackArrayElements(_ bytes: [UInt8], at offset: Int, length: Int) -> [(offset: Int, length: Int)]? {
        guard offset >= 0, length > 0, offset + length <= bytes.count else { return nil }
        let mark = bytes[offset]
        var count = 0
        var first = offset
        switch mark {
        case 0x90...0x9F:
            count = Int(mark & 0x0F)
            first += 1
        case 0xDC:
            guard length >= 3 else { return nil }
            count = Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
            first += 3
        case 0xDD:
            guard length >= 5 else { return nil }
            count = (0..<4).reduce(0) { $0 << 8 | Int(bytes[offset + 1 + $1]) }
            first += 5
        default:
            return nil
        }
        var elements: [(offset: Int, length: Int)] = []
        var cursor = first
        for _ in 0..<count {
            guard let size = msgpackValueLength(bytes, from: cursor), size > 0, cursor + size <= offset + length else { return nil }
            elements.append((offset: cursor, length: size))
            cursor += size
        }
        guard cursor == offset + length else { return nil }
        return elements
    }

    static func decodeInt(_ bytes: [UInt8], _ element: (offset: Int, length: Int)) -> Int64? {
        guard element.length > 0, element.offset >= 0, element.offset + element.length <= bytes.count else { return nil }
        let mark = bytes[element.offset]
        let isInteger = (0x00...0x7F).contains(mark) || (0xCC...0xCF).contains(mark)
            || (0xD0...0xD3).contains(mark) || (0xE0...0xFF).contains(mark)
        guard isInteger else { return nil }
        let slice = Data(bytes[element.offset..<(element.offset + element.length)])
        return (try? MsgPack.unpackFirst(slice)) as? Int64
    }

    /// 解一个叶子值。float32 在这里按 Float 解：既有解包器会把它提升成 Double，类型就丢了。
    static func decodeValue(_ bytes: [UInt8], _ element: (offset: Int, length: Int),
                            declaredType: String? = nil) -> Value? {
        guard element.length > 0, element.offset >= 0, element.offset + element.length <= bytes.count else { return nil }
        let mark = bytes[element.offset]
        let slice = Data(bytes[element.offset..<(element.offset + element.length)])
        switch mark {
        case 0xC2, 0xC3:
            return .boolean(mark == 0xC3)
        case 0xCA:
            guard element.length == 5 else { return nil }
            let bits = (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[element.offset + 1 + $1]) }
            return .float(Float(bitPattern: bits))
        case 0xCB:
            guard element.length == 9 else { return nil }
            let bits = (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(bytes[element.offset + 1 + $1]) }
            return .double(Double(bitPattern: bits))
        case 0x00...0x7F, 0xCC...0xCF, 0xD0...0xD3, 0xE0...0xFF:
            return decodeInt(bytes, element).map(Value.int)
        case 0xA0...0xBF, 0xD9, 0xDA, 0xDB:
            return ((try? MsgPack.unpackFirst(slice)) as? String).map(Value.string)
        case 0xC4, 0xC5, 0xC6:
            return ((try? MsgPack.unpackFirst(slice)) as? Data).map(Value.raw)
        case 0x90...0x9F, 0xDC, 0xDD:
            return NT4Client.decodeArray(bytes, element: element, declaredType: declaredType)
        default:
            return nil
        }
    }

    /// 解一个数组值。元素必须全是同一种类型，混了、超长或有解不出的元素都返回 nil（这一条消息按协议忽略）。
    /// double[] 里出现整数按 double 收（数值不丢）；float[] 里出现 float64 按 float32 收。
    /// 空数组看不出元素类型，按这个主题公告的类型还原；公告的类型不是数组时返回 nil。
    static func decodeArray(_ bytes: [UInt8], element: (offset: Int, length: Int), declaredType: String?) -> Value? {
        guard let items = msgpackArrayElements(bytes, at: element.offset, length: element.length),
              items.count <= Value.maximumArrayElements else { return nil }
        if items.isEmpty {
            switch declaredType {
            case "boolean[]": return .booleanArray([])
            case "double[]": return .doubleArray([])
            case "int[]": return .intArray([])
            case "float[]": return .floatArray([])
            case "string[]": return .stringArray([])
            default: return nil
            }
        }
        var booleans: [Bool] = []
        var doubles: [Double] = []
        var ints: [Int64] = []
        var floats: [Float] = []
        var strings: [String] = []
        for item in items {
            switch bytes[item.offset] {
            case 0xC2, 0xC3:
                booleans.append(bytes[item.offset] == 0xC3)
            case 0xCB:
                guard let value = decodeValue(bytes, item), case .double(let number) = value else { return nil }
                doubles.append(number); floats.append(Float(number))
            case 0xCA:
                guard let value = decodeValue(bytes, item), case .float(let number) = value else { return nil }
                floats.append(number)
            case 0x00...0x7F, 0xCC...0xCF, 0xD0...0xD3, 0xE0...0xFF:
                guard let number = decodeInt(bytes, item) else { return nil }
                doubles.append(Double(number)); ints.append(number); floats.append(Float(number))
            case 0xA0...0xBF, 0xD9, 0xDA, 0xDB:
                guard let value = decodeValue(bytes, item), case .string(let text) = value else { return nil }
                strings.append(text)
            default:
                return nil
            }
        }
        if booleans.count == items.count { return .booleanArray(booleans) }
        if ints.count == items.count { return .intArray(ints) }
        if doubles.count == items.count { return .doubleArray(doubles) }
        if floats.count == items.count { return .floatArray(floats) }
        if strings.count == items.count { return .stringArray(strings) }
        return nil
    }

    private static func numericJSON(type: String, _ value: Double) -> AIJSON {
        if value.isNaN { return ["type": .string(type), "value": .null, "nonFinite": "nan"] }
        if value.isInfinite {
            return ["type": .string(type), "value": .null, "nonFinite": value > 0 ? "infinity" : "-infinity"]
        }
        return ["type": .string(type), "value": .double(value)]
    }

    /// 主题属性整体来自对端：字符串逐个转义控制字符，层数、个数与总字节都有上限。
    static func sanitizedProperties(_ properties: AIJSON) -> AIJSON {
        func walk(_ value: AIJSON, depth: Int) -> AIJSON {
            switch value {
            case .string(let text):
                return .string(AIUntrustedData.escapeControlCharacters(in: String(text.prefix(1024))))
            case .array(let items):
                guard depth < 8 else { return .null }
                return .array(items.prefix(64).map { walk($0, depth: depth + 1) })
            case .object(let fields):
                guard depth < 8 else { return .null }
                var object: [String: AIJSON] = [:]
                for (key, item) in fields.sorted(by: { $0.key < $1.key }).prefix(64) {
                    object[AIUntrustedData.escapeControlCharacters(in: String(key.prefix(256)))] = walk(item, depth: depth + 1)
                }
                return .object(object)
            default:
                return value
            }
        }
        let result = walk(properties, depth: 0)
        let encoded = AIJSON.encodeToString(result)
        if encoded.utf8.count > maximumPropertiesBytes {
            return ["truncated": true, "originalBytes": .int(Int64(encoded.utf8.count))]
        }
        return result
    }

    static func elapsedMilliseconds(since start: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        return now > start ? Int((now - start) / 1_000_000) : 0
    }

    static func reason(of failure: Failure) -> String {
        switch failure {
        case .denied(let denial): return "denied_\(denial.reason)"
        case .invalidArgument(let detail), .transport(let detail), .timeout(let detail), .protocolError(let detail):
            return detail
        case .notConnected: return "not_connected"
        case .alreadyConnected: return "already_connected"
        case .frameTooLarge: return "frame_too_large"
        case .systemRandomUnavailable: return "system_random_unavailable"
        }
    }
}

extension NT4Client.Failure {
    static func fromFrameProblem(_ problem: NT4Client.FrameProblem) -> NT4Client.Failure {
        switch problem {
        case .tooLarge(let length): return .frameTooLarge(length)
        case .masked: return .protocolError("server_frame_masked")
        case .reservedBitsSet: return .protocolError("reserved_bits_set")
        case .badControlFrame: return .protocolError("bad_control_frame")
        case .unknownOpcode: return .protocolError("unknown_opcode")
        }
    }
}
