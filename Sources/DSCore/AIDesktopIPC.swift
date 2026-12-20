import Foundation

public struct AIDesktopConfiguration: Sendable {
    let endpoint: AILocalEndpoint
    let tokenFile: String
    let auditDirectory: URL
    let ntPort: UInt16
    public let clock: any AIMonotonicClock
    private let cli: AICLIPath?

    public init(endpoint: AILocalEndpoint = .default(), tokenFile: String? = nil, auditDirectory: URL? = nil,
                ntPort: UInt16 = NT4Client.defaultPort, clock: any AIMonotonicClock = AISystemMonotonicClock(),
                cli: AICLIPath? = nil) {
        self.cli = cli
        self.endpoint = endpoint
        self.tokenFile = tokenFile ?? endpoint.tokenFilePath()
        self.auditDirectory = auditDirectory ?? AppSupportDirectory.applicationSupportBaseURL()
            .appendingPathComponent(AppSupportDirectory.name).appendingPathComponent("AI")
        self.ntPort = ntPort
        self.clock = clock
    }

    public func cliReport(_ action: AICLIPath.Action) throws -> AIJSON {
        if action == .health {
            do {
                return try (cli ?? AICLIPath.bundled()).perform(.health)
            } catch let denial as AIDenial {
                return AICLIPath.healthReport(installed: false, available: false, onPath: false,
                                              shadowed: false, pathIssue: denial.reason)
            } catch {
                return AICLIPath.healthReport(installed: false, available: false, onPath: false,
                                              shadowed: false, pathIssue: "unsafe_cli_path")
            }
        }
        return try (cli ?? AICLIPath.bundled()).perform(action)
    }

    public func audit(create: Bool) throws -> AIAuditLog {
        let fm = FileManager.default
        if create && !fm.fileExists(atPath: auditDirectory.path) {
            #if os(Windows)
            try fm.createDirectory(at: auditDirectory, withIntermediateDirectories: true)
            #else
            try fm.createDirectory(at: auditDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            #endif
        }
        guard !AISafePath.isSymbolicLink(auditDirectory) else { throw AIDesktopServer.unavailable }
        return try AIAuditLog(directory: auditDirectory)
    }
}

public extension AIAuditLog {
    /// 以序号为排他游标，新写入不会挤乱下一页。导出与展示共用同一页，桌面调用者自行选保存位置。
    ///
    /// 次序是序号降序，同号的按写入先后倒序。游标只认序号，同号的几条必须落在同一页里：拆到两页的话，
    /// 下一页从同一个序号往前取，后一条永远取不到。所以取满一页之后，与页末同号的记录一并带上，页可以比 limit 长。
    /// 新写的日志序号唯一，走不到这一步；旧版本轮转后从 1 重编留下的文件里有重号（#368），那些记录不改，靠这里取全。
    func desktopPage(before: Int64?, limit: Int, export: Bool) throws -> AIJSON {
        guard (1...100).contains(limit), (before ?? 1) > 0 else {
            throw AIDenial(code: .invalidArgument, reason: "invalid_page")
        }
        // 通用 read 按墙钟排序。桌面分页只能按游标所用的序号排序，避免校时后漏项。
        let ordered = try readInAppendOrder().enumerated().sorted { lhs, rhs in
            lhs.element.sequence != rhs.element.sequence ? lhs.element.sequence > rhs.element.sequence : lhs.offset > rhs.offset
        }.map(\.element)
        var page: [AIAuditRecord] = []
        var hasMore = false
        for record in ordered where (before.map { record.sequence < $0 } ?? true) {
            if page.count >= limit, record.sequence != page.last?.sequence {
                hasMore = true
                break
            }
            page.append(record)
        }
        var result: [String: AIJSON] = ["nextBefore": hasMore ? .int(page[limit - 1].sequence) : .null]
        if export {
            result["jsonl"] = .string(page.map { $0.json.description + "\n" }.joined())
        } else {
            result["records"] = .array(page.map(\.json))
        }
        return .object(result)
    }
}

public enum AIDesktopReply {
    case wait(String), result(AIJSON), write(AIDesktopWrite)
}

/// 反向通道只接收已经握手的请求。没有改策略、批准、暂停、切断或复位入口。
public protocol AIDesktopDelegate: AnyObject {
    func aiAttach(_ server: AIDesktopServer, session: String, client: String) -> Bool
    func aiDetach(_ server: AIDesktopServer, session: String)
    func aiFailed(_ server: AIDesktopServer)
    func aiStatus(_ server: AIDesktopServer) -> AIJSON
    func aiRequest(_ server: AIDesktopServer, session: String, method: String, params: AIJSON,
                   waiting: String?) throws -> AIDesktopReply
    func aiCanWrite(_ server: AIDesktopServer, write: AIDesktopWrite) -> Bool
    func aiWritten(_ server: AIDesktopServer, write: AIDesktopWrite, sent: Bool, previous: AIJSON)
}

/// 每次监听使用新实例。旧监听器的回调无法进入新的控制会话。宿主只能在桥锁之外调用 start/stop。
public final class AIDesktopServer: @unchecked Sendable {
    public static let unavailable = AIDenial(code: .unavailable, reason: "desktop_unavailable")
    fileprivate weak var delegate: (any AIDesktopDelegate)?
    public let audit: AIAuditLog
    private let host: AIIPCHost
    private let tokenFile: String
    private let ntPort: UInt16
    private let network = NSLock()
    private var nt: NT4Client?
    private var lastWritten: [String: AIJSON] = [:]
    private let lock = NSLock()
    private var closed = false

    public init(configuration: AIDesktopConfiguration, control: AIDesktopControl, audit: AIAuditLog,
                delegate: any AIDesktopDelegate) throws {
        self.delegate = delegate
        self.audit = audit
        tokenFile = configuration.tokenFile
        ntPort = configuration.ntPort
        let backend = AIDesktopBackend()
        var options = AIIPCHost.Options()
        options.tokenFilePath = configuration.tokenFile
        host = try AIIPCHost(endpoint: configuration.endpoint, policy: control.policy, leaseGuard: control.leases,
                             auditLog: audit, source: backend, control: backend, options: options)
        backend.server = self
    }

    public var listening: Bool { host.isRunning }
    public var tokenReady: Bool {
        guard let bytes = try? AITokenFile.read(atPath: tokenFile, expectedBytes: host.token.count) else { return false }
        return AIConstantTime.equal(host.token, bytes)
    }
    public func start() throws {
        guard audit.append(session: "-", action: "desktop.start", decision: .event) else { throw Self.unavailable }
        try host.start()
    }

    public func interrupt() {
        lock.lock()
        closed = true
        let client = nt
        nt = nil
        lock.unlock()
        host.interruptDesktop()
        client?.disconnect()
    }

    // 不在桥锁内等网络。连接只拨固定回环，握手后、发送前再核对授权代次和真实对端。
    fileprivate func send(_ write: AIDesktopWrite) throws -> AIJSON {
        var before: AIJSON = .null
        var sent = false
        defer { delegate?.aiWritten(self, write: write, sent: sent, previous: before) }
        network.lock()
        defer { network.unlock() }
        guard delegate?.aiCanWrite(self, write: write) == true else { throw Self.unavailable }
        lock.lock()
        let existing = nt
        lock.unlock()
        let client: NT4Client
        if let existing, existing.isConnected {
            client = existing
        } else {
            var options = NT4Client.Options()
            options.subscribeOnConnect = ["/"]
            client = NT4Client(options: options)
            try client.connect(host: AIControlPlane.loopbackHost, port: ntPort, policy: write.policy)
            lock.lock()
            guard !closed else { lock.unlock(); client.disconnect(); throw Self.unavailable }
            nt = client
            lock.unlock()
            lastWritten.removeAll()
            host.attachNT4(client)
        }
        guard client.currentTarget?.verifiedLoopback == true else { throw Self.unavailable }
        let previous = client.get(topic: write.topic)?.value.json ?? lastWritten[write.topic] ?? .null
        before = AIAuditRecord.boundedParameters(previous, maximumBytes: 12_288)
        try client.set(topic: write.topic, value: write.value, policy: write.policy, authorize: { [weak self] in
            guard let self else { return false }
            return self.delegate?.aiCanWrite(self, write: write) == true
        })
        sent = true
        lastWritten[write.topic] = write.value.json
        return ["topic": .string(write.topic), "type": .string(write.value.typeName), "value": write.value.json["value"]]
    }
}

/// 服务端保留原调用。等待期间不占桥锁，不从对端接收审批标志或令牌。
final class AIDesktopBackend: AIIPCControlBackend, AIIPCDataSource {
    weak var server: AIDesktopServer?
    var controlCeiling: AIPermissionLevel { .simOnly }
    var controlSchema: AIJSON {
        ["ceiling":"sim-only", "loopbackOnly":true, "desktop":true,
         "supported":["mode.set","enable","lease.renew","disable","input.set","input.clear","nt.set"],
         "approvalSeconds":.double(AIApprovalQueue.pendingTTL)]
    }
    func attach(_ session: String, client: String) -> Bool {
        guard let server else { return false }
        return server.delegate?.aiAttach(server, session: session, client: client) == true
    }
    func sessionEnded(_ session: String) {
        if let server { server.delegate?.aiDetach(server, session: session) }
    }
    func listenerFailed() { if let server { server.delegate?.aiFailed(server) } }
    func auditWriteFailed() { listenerFailed() }
    func statusSnapshot() -> AIJSON {
        guard let server else { return .null }
        return server.delegate?.aiStatus(server) ?? .null
    }
    var logRoot: URL? { nil }
    func consoleTail(lines: Int) -> [AIJSON] { [] }
    func startControlStream(_ method: String, params: AIJSON, session: String) throws -> AIIPCControlStream {
        throw AIDesktopServer.unavailable
    }
    func handleControl(_ method: String, params: AIJSON, session: String) throws -> AIJSON {
        throw AIDesktopServer.unavailable
    }

    func perform(_ method: String, params: AIJSON, session: String, connected: () -> Bool) throws -> AIJSON {
        guard let server, let delegate = server.delegate else { throw AIDesktopServer.unavailable }
        var waiting: String?
        while true {
            let reply = try delegate.aiRequest(server, session: session, method: method, params: params, waiting: waiting)
            switch reply {
            case .result(let result): return result
            case .wait(let id):
                if waiting == nil {
                    guard server.audit.append(session: session, action: "approval.request",
                                              parameters: ["id":.string(id),"method":.string(method),"params":params],
                                              decision: .event) else { auditWriteFailed(); throw AIDesktopServer.unavailable }
                }
                waiting = id
                guard connected() else {
                    sessionEnded(session)
                    throw AIDenial(code: .abortedByHuman, reason: "approval_connection_closed")
                }
            case .write(let write):
                do { return try server.send(write) }
                catch { throw AIDenial(code: .unavailable, reason: "nt_write_failed") }
            }
        }
    }
}
