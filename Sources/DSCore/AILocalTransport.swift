import Foundation

// MARK: - 本机 IPC 传输层（AI CLI Phase 1，ADR-0022）
//
// 只在当前用户的本机范围内可达：macOS / Linux 用 Unix Domain Socket（目录 0700、套接字 0600），
// Windows 用命名管道（ACL 只许当前登录用户）。不监听任何网卡，不占任何 TCP / UDP 端口，
// 浏览器里的网页（CSRF）与 DNS Rebinding 都够不着。
//
// 底层系统调用都在 SocketCompat（LocalSocket / LocalPipe）；本文件管的是端点可不可信与怎样分帧：
// - 目录必须是当前用户自己的 0700 目录：不替调用方改权限，不对就拒绝；
// - 路径上有符号链接或别的东西时不清理、不连接；只清理自己留下的、已经没人监听的套接字；
// - 客户端连上之后核对对端用户与对端路径。

/// 一条本机字节流。
public protocol AILocalStream: AnyObject {
    /// >0 读到的字节数；0 对端有序关闭；-1 到时间仍无数据；-2 硬错误
    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int
    func write(_ data: Data, timeoutMs: Int) -> Bool
    var peerDescription: String { get }
    func close()
}

// MARK: 端点

/// 本机 IPC 的端点。macOS / Linux 是套接字文件路径，Windows 是管道名（\\.\pipe\…）。
public struct AILocalEndpoint: Sendable, Equatable, CustomStringConvertible {
    public let address: String

    public init(address: String) {
        self.address = address
    }

    public enum Defect: Error, Sendable, Equatable, CustomStringConvertible {
        case empty
        case relativePath
        case tooLong(limit: Int)
        case containsNUL
        case notAPipeName
        case dottedPathComponent

        public var description: String {
            switch self {
            case .empty: return "端点为空"
            case .relativePath: return "套接字路径必须是绝对路径"
            case .tooLong(let limit): return "端点超过系统长度上限 \(limit) 字节"
            case .containsNUL: return "端点含 NUL 字符"
            case .notAPipeName: return "Windows 端点必须是 \\\\.\\pipe\\ 开头的管道名"
            case .dottedPathComponent: return "端点路径含 . 或 .."
            }
        }
    }

    public static let socketFileName = "ai-cli.sock"
    public static let tokenFileName = "ai-cli.token"
    /// 无头宿主（AI CLI Phase 2，ADR-0023）用的是另一个端点，不占桌面宿主的
    public static let headlessSocketFileName = "ai-cli-headless.sock"
    public static let headlessTokenFileName = "ai-cli-headless.token"
    public static let headlessTokenEnvironment = "MATCHSTICKS_DS_AI_IPC_HEADLESS_TOKEN"
    public static let headlessPipeSuffix = "-Headless"
    public static let directoryEnvironment = "MATCHSTICKS_DS_AI_IPC_DIR"
    public static let pipeEnvironment = "MATCHSTICKS_DS_AI_IPC_PIPE"
    public static let tokenEnvironment = "MATCHSTICKS_DS_AI_IPC_TOKEN"
    public static let defaultPipeName = "\\\\.\\pipe\\MatchSticks-DriverStation-AI-CLI"

    public var description: String { address }

    /// 检查地址能不能当端点用。
    public func validated() throws {
        guard !address.isEmpty else { throw Defect.empty }
        guard !address.utf8.contains(0) else { throw Defect.containsNUL }
        #if os(Windows)
        guard address.hasPrefix("\\\\.\\pipe\\"), address.count > "\\\\.\\pipe\\".count, address.count <= 256 else {
            throw Defect.notAPipeName
        }
        #else
        guard address.hasPrefix("/") else { throw Defect.relativePath }
        guard !address.hasSuffix("/"),
              !address.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." }) else {
            throw Defect.dottedPathComponent
        }
        guard address.utf8.count < SocketCompat.LocalSocket.pathCapacity else {
            throw Defect.tooLong(limit: SocketCompat.LocalSocket.pathCapacity - 1)
        }
        #endif
    }

    #if os(Windows)
    /// 默认管道名。环境变量 MATCHSTICKS_DS_AI_IPC_PIPE 可换成别的名字（测试隔离）。
    public static func `default`(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> AILocalEndpoint {
        if let name = environment(pipeEnvironment), !name.isEmpty { return AILocalEndpoint(address: name) }
        return AILocalEndpoint(address: defaultPipeName)
    }

    /// 令牌文件的默认位置：用户自己目录下的 MatchSticks-DriverStation/ai-cli.token。
    /// 环境变量 MATCHSTICKS_DS_AI_IPC_TOKEN 可换成别的路径（测试隔离）。
    public func tokenFilePath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        if let path = environment(Self.tokenEnvironment), !path.isEmpty { return path }
        let base = environment("LOCALAPPDATA") ?? ""
        if base.isEmpty { return Self.tokenFileName }
        return base + "\\MatchSticks-DriverStation\\" + Self.tokenFileName
    }

    /// 无头宿主的端点：管道名加 -Headless。
    public static func headless(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> AILocalEndpoint {
        AILocalEndpoint(address: `default`(environment: environment).address + headlessPipeSuffix)
    }

    /// 无头宿主的令牌文件：与桌面令牌同一个目录下的 ai-cli-headless.token。
    /// 环境变量 MATCHSTICKS_DS_AI_IPC_HEADLESS_TOKEN 可换成别的路径。
    public func headlessTokenFilePath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        if let path = environment(Self.headlessTokenEnvironment), !path.isEmpty { return path }
        let desktop = tokenFilePath(environment: environment)
        // 与桌面令牌同一个目录；拿不到用户目录时和桌面令牌一样只给文件名
        let base = (desktop as NSString).deletingLastPathComponent
        return base.isEmpty ? Self.headlessTokenFileName : base + "\\" + Self.headlessTokenFileName
    }
    #else
    /// 默认端点。顺序：
    /// 1. 环境变量 MATCHSTICKS_DS_AI_IPC_DIR 指定的目录（测试隔离、自定义）；
    /// 2. XDG_RUNTIME_DIR 下的 matchsticks-ds/（登录会话自带的 0700 目录）；
    /// 3. /tmp/matchsticks-ds-ai-ipc-<uid>/（/tmp 是 sticky 的，靠属主核对防抢注）。
    public static func `default`(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        userID: UInt32 = SocketCompat.LocalSocket.currentUserID
    ) -> AILocalEndpoint {
        if let directory = environment(directoryEnvironment), !directory.isEmpty {
            return AILocalEndpoint(address: normalizedPath(directory) + "/" + socketFileName)
        }
        if let runtime = environment("XDG_RUNTIME_DIR"), runtime.hasPrefix("/") {
            return AILocalEndpoint(address: normalizedPath(runtime) + "/matchsticks-ds/" + socketFileName)
        }
        return AILocalEndpoint(address: "/tmp/matchsticks-ds-ai-ipc-\(userID)/" + socketFileName)
    }

    /// 无头宿主的端点：与桌面端点同一个目录下的另一个套接字。
    public static func headless(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        userID: UInt32 = SocketCompat.LocalSocket.currentUserID
    ) -> AILocalEndpoint {
        let desktop = `default`(environment: environment, userID: userID)
        return AILocalEndpoint(address: desktop.directory + "/" + headlessSocketFileName)
    }

    /// 无头宿主的令牌文件：套接字旁边的 ai-cli-headless.token。环境变量 MATCHSTICKS_DS_AI_IPC_HEADLESS_TOKEN 可换成别的路径。
    public func headlessTokenFilePath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        if let path = environment(Self.headlessTokenEnvironment), !path.isEmpty { return path }
        return directory + "/" + Self.headlessTokenFileName
    }

    /// 套接字路径所在目录。
    public var directory: String {
        var parts = address.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "/" }
        parts.removeLast()
        return "/" + parts.joined(separator: "/")
    }

    /// 令牌文件的默认位置：套接字旁边的 ai-cli.token。
    public func tokenFilePath(
        environment: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> String {
        if let path = environment(Self.tokenEnvironment), !path.isEmpty { return path }
        return directory + "/" + Self.tokenFileName
    }

    /// 只做词法规整：去掉多余的斜杠与 .，消掉 ..。不碰符号链接，留给属主与类型核对。
    static func normalizedPath(_ path: String) -> String {
        var parts: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(String(component))
        }
        return "/" + parts.joined(separator: "/")
    }
    #endif
}

// MARK: 流的实现

#if !os(Windows)
final class AIUnixDomainStream: AILocalStream, @unchecked Sendable {
    private let holder: AICloseOnce<Int32>
    let peerDescription: String

    init(fd: Int32, peer: String) {
        holder = AICloseOnce(fd, interrupt: { SocketCompat.shutdownReadWrite($0) },
                             release: { SocketCompat.closeSocket($0) })
        peerDescription = peer
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int {
        holder.withHandle { SocketCompat.receiveWithin($0, buffer, count, timeoutMs: timeoutMs) } ?? -2
    }

    func write(_ data: Data, timeoutMs: Int) -> Bool {
        holder.withHandle { SocketCompat.sendWithin($0, data, timeoutMs: timeoutMs) } ?? false
    }

    func close() {
        holder.retireInterrupting()
    }
}
#else
final class AINamedPipeStream: AILocalStream, @unchecked Sendable {
    private let holder: AICloseOnce<SocketCompat.LocalPipe.PipeHandle>
    let peerDescription: String

    init(pipe: SocketCompat.LocalPipe.PipeHandle, peer: String) {
        holder = AICloseOnce(pipe, interrupt: { SocketCompat.LocalPipe.cancelPendingIO($0) },
                             release: { SocketCompat.LocalPipe.release($0) })
        peerDescription = peer
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int) -> Int {
        holder.withHandle { SocketCompat.LocalPipe.read($0, into: buffer, count: count, timeoutMs: timeoutMs) } ?? -2
    }

    func write(_ data: Data, timeoutMs: Int) -> Bool {
        holder.withHandle { SocketCompat.LocalPipe.write($0, data, timeoutMs: timeoutMs) } ?? false
    }

    func close() {
        holder.retireInterrupting()
    }
}
#endif

// MARK: 监听

/// 本机 IPC 的监听器。一个端点同一时间只能有一个监听器。
public final class AILocalListener: @unchecked Sendable {
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case invalidEndpoint(AILocalEndpoint.Defect)
        /// 目录不存在、不是自己的、权限不是 0700，或是符号链接
        case directoryUntrusted(String)
        case endpointIsSymlink(String)
        /// 路径上已经有别的东西，或另一个宿主正在监听
        case endpointOccupied(String)
        /// 建好之后核对不过（属主、类型、权限）
        case endpointUnverified(String)
        case system(String)

        public var description: String {
            switch self {
            case .invalidEndpoint(let defect): return defect.description
            case .directoryUntrusted(let detail): return "端点目录不可信：\(detail)"
            case .endpointIsSymlink(let path): return "端点路径是符号链接，不动它：\(path)"
            case .endpointOccupied(let detail): return "端点已被占用：\(detail)"
            case .endpointUnverified(let detail): return "端点建好之后核对不过：\(detail)"
            case .system(let detail): return "系统调用失败：\(detail)"
            }
        }
    }

    public enum Accepted {
        case stream(AILocalStream)
        /// 连上了但不是本用户的连接（带原因），已经关掉
        case rejected(String)
        case none
    }

    public let endpoint: AILocalEndpoint
    private let lock = NSLock()
    #if !os(Windows)
    private var listener: AICloseOnce<Int32>?
    #else
    private var pending: AICloseOnce<SocketCompat.LocalPipe.PipeHandle>?
    /// stop() 之后为 false。接收循环可能还没看到 stop() 就又调了一次 accept，靠它挡住「再建一个实例」
    private var accepting = true
    #endif

    /// 绑定端点。端点被占、目录不可信时抛错，不会改动路径上已有的东西。
    public init(endpoint: AILocalEndpoint) throws {
        try endpoint.validated()
        self.endpoint = endpoint
        #if os(Windows)
        let (handle, error) = SocketCompat.LocalPipe.createInstance(name: endpoint.address, firstInstance: true)
        guard let handle, error == 0 else {
            if error == 5 { throw Failure.endpointOccupied("pipe_name_in_use_or_access_denied") }
            throw Failure.system("create_pipe_\(error)")
        }
        pending = AICloseOnce(handle, interrupt: { SocketCompat.LocalPipe.cancelPendingIO($0) },
                              release: { SocketCompat.LocalPipe.release($0) })
        #else
        let fd = try AILocalListener.bindUnixSocket(at: endpoint.address)
        listener = AICloseOnce(fd, interrupt: { SocketCompat.shutdownReadWrite($0) },
                               release: { SocketCompat.closeSocket($0) })
        #endif
    }

    deinit {
        stop()
    }

    public var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        #if os(Windows)
        return accepting
        #else
        return listener != nil
        #endif
    }

    /// 等一条连接。到时间没有连接返回 .none；连接来自别的用户返回 .rejected；监听器出错才抛错。
    public func accept(timeoutMs: Int) throws -> Accepted {
        #if os(Windows)
        guard let instance = try pendingInstance() else { return .none }
        let outcome = instance.withHandle {
            SocketCompat.LocalPipe.waitForConnection($0, isStopping: { [weak self] in self?.isListening != true })
        }
        switch outcome {
        case .connected:
            // 句柄归谁，在锁内一次定下：监听器还在听、这个实例还是「待连接」的那一个，所有权就转给这条连接；
            // 否则是 stop() 先一步把它收走了（接下来会关掉它），这条连接随实例作废，句柄不再碰
            lock.lock()
            let claimed = accepting && pending === instance
            if claimed { pending = nil }
            lock.unlock()
            guard claimed else { return .none }
            let stream = AINamedPipeStream(pipe: instance.handle, peer: endpoint.address)
            // 接走一条连接之后，名字上要立刻有下一个实例在听。留到下一轮再建的话，两条连接之间这个管道名上
            // 没有任何实例，别的进程可以在这个空档里抢占它，第二个监听器也能建得起来。
            // stop() 恰好插在中间时不建：pendingInstance 看得到监听器已停，不会把它复活
            do {
                _ = try pendingInstance()
            } catch {
                stream.close()
                throw error
            }
            return .stream(stream)
        case .stopped, .none, .vanished:
            return .none
        case .failed(let code):
            throw Failure.system("connect_named_pipe_\(code)")
        }
        #else
        guard let listener, isListening else { return .none }
        let taken: (fd: Int32, retry: Bool, error: Int32)? = listener.withHandle { fd in
            // 分片等待：stop() 最多 250 毫秒后被看到
            guard SocketCompat.waitReadable(fd, timeoutMs: min(max(1, timeoutMs), 250)) else {
                return (fd: -1, retry: true, error: 0)
            }
            return SocketCompat.LocalSocket.acceptClient(fd)
        }
        guard let taken, isListening else { return .none }
        if taken.fd < 0 {
            if taken.retry { return .none }
            throw Failure.system("accept_\(taken.error)")
        }
        // 接受之后再核对一次路径：监听期间路径被人换掉的话，这条连接不是冲我们来的
        if let defect = AILocalListener.trustedSocketDefect(at: endpoint.address) {
            SocketCompat.closeSocket(taken.fd)
            throw Failure.endpointUnverified(defect)
        }
        let uid = SocketCompat.LocalSocket.currentUserID
        if let peer = SocketCompat.LocalSocket.peerUserID(taken.fd), peer != uid {
            SocketCompat.closeSocket(taken.fd)
            return .rejected("peer_user_\(peer)")
        }
        return .stream(AIUnixDomainStream(fd: taken.fd, peer: "\(endpoint.address) uid=\(uid)"))
        #endif
    }

    /// 停止监听并摘掉端点。
    public func stop() {
        #if os(Windows)
        lock.lock()
        accepting = false
        let current = pending
        pending = nil
        lock.unlock()
        current?.retireInterrupting()
        #else
        lock.lock()
        let current = listener
        listener = nil
        lock.unlock()
        // #261 只由仍持有监听器的第一次 stop 摘除路径，析构不得再次删除后继宿主的端点。
        guard let current else { return }
        defer { current.retireInterrupting() }
        // 先摘路径再关闭句柄，避免关闭后、摘除前被另一个宿主当作失效端点重建。
        if let status = SocketCompat.LocalSocket.status(of: endpoint.address), status.kind == .socket,
           status.ownerID == SocketCompat.LocalSocket.currentUserID {
            _ = SocketCompat.LocalSocket.remove(endpoint.address)
        }
        #endif
    }

    #if os(Windows)
    /// 取当前待连接的管道实例；上一条已被接走的话这里新建一个。监听器已停返回 nil；建不出来就抛错，不让调用循环空转。
    private func pendingInstance() throws -> AICloseOnce<SocketCompat.LocalPipe.PipeHandle>? {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return nil }
        if pending != nil { return pending }
        let (handle, error) = SocketCompat.LocalPipe.createInstance(name: endpoint.address, firstInstance: false)
        guard let handle, error == 0 else { throw Failure.system("create_pipe_\(error)") }
        // 句柄在这里已经解过可选；泛型参数写明，持有者存的仍是「可为空的句柄」，和 pending 一致
        let created: AICloseOnce<SocketCompat.LocalPipe.PipeHandle> =
            AICloseOnce(handle, interrupt: { SocketCompat.LocalPipe.cancelPendingIO($0) },
                        release: { SocketCompat.LocalPipe.release($0) })
        pending = created
        return created
    }
    #else
    /// 端点路径是不是「当前用户的 0600 套接字」。不是就返回原因。
    static func trustedSocketDefect(at address: String) -> String? {
        guard let status = SocketCompat.LocalSocket.status(of: address) else { return "missing" }
        guard status.kind == .socket else { return "not_a_socket" }
        guard status.ownerID == SocketCompat.LocalSocket.currentUserID else { return "owned_by_another_user" }
        guard status.permissionBits == 0o600 else { return "permissions_\(String(status.permissionBits, radix: 8))" }
        return nil
    }

    /// 目录必须是当前用户自己的 0700 目录。不存在就建；已存在但不合要求直接拒绝，不改它的权限。
    static func prepareDirectory(_ path: String) throws {
        if SocketCompat.LocalSocket.makePrivateDirectory(path) != 0 {
            let code = SocketCompat.lastError
            guard code == SocketCompat.eexist else { throw Failure.system("mkdir_\(code)") }
        }
        guard let status = SocketCompat.LocalSocket.status(of: path) else {
            throw Failure.directoryUntrusted("cannot_stat")
        }
        guard status.kind == .directory else {
            throw Failure.directoryUntrusted(status.kind == .symbolicLink ? "symbolic_link" : "not_a_directory")
        }
        guard status.ownerID == SocketCompat.LocalSocket.currentUserID else {
            throw Failure.directoryUntrusted("owned_by_another_user")
        }
        guard status.permissionBits & 0o700 == 0o700, status.permissionBits & ~0o700 == 0 else {
            throw Failure.directoryUntrusted("permissions_\(String(status.permissionBits, radix: 8))_need_700")
        }
    }

    private enum Probe {
        /// 没人监听
        case stale
        /// 有活着的监听器
        case inUse
        case unknown
    }

    /// 试连一下，判断旧套接字后面还有没有监听器。
    private static func probe(_ address: String) -> Probe {
        guard let local = SocketCompat.LocalSocket.address(path: address) else { return .unknown }
        let fd = SocketCompat.LocalSocket.streamSocket()
        guard fd >= 0, SocketCompat.setNonBlocking(fd) else {
            if fd >= 0 { SocketCompat.closeSocket(fd) }
            return .unknown
        }
        defer { SocketCompat.closeSocket(fd) }
        var endpointAddress = local
        if SocketCompat.LocalSocket.connectSocket(fd, localAddress: &endpointAddress) == 0 { return .inUse }
        let pending = SocketCompat.lastError
        if pending == SocketCompat.econnrefused { return .stale }
        guard SocketCompat.connectPending(pending) else { return .unknown }
        switch SocketCompat.waitForConnect(fd, timeoutMs: 300) {
        case .ready:
            return SocketCompat.getSocketError(fd) == 0 ? .inUse : .unknown
        case .failed(let code):
            return code == SocketCompat.econnrefused ? .stale : .unknown
        case .timedOut:
            return .unknown
        }
    }

    /// 路径上已经有东西时决定能不能清理。只清自己留下的、已经没人监听的套接字。
    static func staleEndpointDefect(_ address: String) throws -> Failure? {
        guard let status = SocketCompat.LocalSocket.status(of: address) else { return nil }
        switch status.kind {
        case .symbolicLink:
            return .endpointIsSymlink(address)
        case .socket:
            break
        default:
            return .endpointOccupied("path_taken_by_non_socket")
        }
        guard status.ownerID == SocketCompat.LocalSocket.currentUserID else {
            return .endpointOccupied("owned_by_another_user")
        }
        switch probe(address) {
        case .stale:
            guard SocketCompat.LocalSocket.remove(address) else {
                return .system("unlink_\(SocketCompat.lastError)")
            }
            return nil
        case .inUse:
            return .endpointOccupied("host_already_listening")
        case .unknown:
            return .endpointOccupied("listener_state_unknown")
        }
    }

    private static func bindUnixSocket(at address: String) throws -> Int32 {
        try prepareDirectory((address as NSString).deletingLastPathComponent)
        if let failure = try staleEndpointDefect(address) { throw failure }
        guard let local = SocketCompat.LocalSocket.address(path: address) else {
            throw Failure.system("endpoint_address_invalid")
        }
        let fd = SocketCompat.LocalSocket.streamSocket()
        guard fd >= 0 else { throw Failure.system("socket_\(SocketCompat.lastError)") }
        guard SocketCompat.setNonBlocking(fd) else {
            let code = SocketCompat.lastError
            SocketCompat.closeSocket(fd)
            throw Failure.system("nonblocking_\(code)")
        }
        var endpointAddress = local
        if SocketCompat.LocalSocket.bindSocket(fd, localAddress: &endpointAddress) != 0 {
            let code = SocketCompat.lastError
            SocketCompat.closeSocket(fd)
            if code == SocketCompat.eaddrinuse { throw Failure.endpointOccupied("bind_address_in_use") }
            throw Failure.system("bind_\(code)")
        }
        func abandon(_ reason: String) -> Failure {
            SocketCompat.closeSocket(fd)
            if let status = SocketCompat.LocalSocket.status(of: address), status.kind == .socket,
               status.ownerID == SocketCompat.LocalSocket.currentUserID {
                _ = SocketCompat.LocalSocket.remove(address)
            }
            return .endpointUnverified(reason)
        }
        guard SocketCompat.LocalSocket.setPermissions(address, bits: 0o600) else {
            throw abandon("chmod_\(SocketCompat.lastError)")
        }
        if let defect = trustedSocketDefect(at: address) { throw abandon(defect) }
        if SocketCompat.listenSocket(fd, backlog: 8) != 0 {
            let code = SocketCompat.lastError
            throw abandon("listen_\(code)")
        }
        return fd
    }
    #endif
}

// MARK: 客户端拨号

public enum AILocalDialer {
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case invalidEndpoint(AILocalEndpoint.Defect)
        /// 端点不存在：宿主没在跑
        case hostNotRunning
        /// 端点在，但不是本用户可以信任的东西（符号链接、不是套接字、别人的）
        case endpointUntrusted(String)
        case refused
        case timedOut
        case system(String)
        /// 连上的对端不是要连的那个端点或那个用户
        case peerMismatch

        public var description: String {
            switch self {
            case .invalidEndpoint(let defect): return defect.description
            case .hostNotRunning: return "宿主没在运行（端点不存在）"
            case .endpointUntrusted(let detail): return "端点不可信：\(detail)"
            case .refused: return "宿主拒绝了连接"
            case .timedOut: return "连接宿主超时"
            case .system(let detail): return "系统调用失败：\(detail)"
            case .peerMismatch: return "连上的对端与端点不符"
            }
        }
    }

    public static func connect(to endpoint: AILocalEndpoint, timeoutMs: Int) throws -> AILocalStream {
        try endpoint.validated()
        #if os(Windows)
        let (handle, error) = SocketCompat.LocalPipe.openClient(name: endpoint.address, timeoutMs: timeoutMs)
        guard let handle, error == 0 else {
            // 数值与分类见 LocalPipeOpenError：2 是名字上没有管道（宿主没在跑），231 是实例始终都忙（被拒）
            switch SocketCompat.LocalPipeOpenError.outcome(afterRetries: error) {
            case .hostNotRunning: throw Failure.hostNotRunning
            case .refused: throw Failure.refused
            case .system: throw Failure.system("open_pipe_\(error)")
            }
        }
        return AINamedPipeStream(pipe: handle, peer: endpoint.address)
        #else
        guard let status = SocketCompat.LocalSocket.status(of: endpoint.address) else { throw Failure.hostNotRunning }
        let uid = SocketCompat.LocalSocket.currentUserID
        guard status.kind == .socket, status.ownerID == uid else {
            throw Failure.endpointUntrusted(status.kind == .symbolicLink ? "symbolic_link" : "not_own_socket")
        }
        guard let local = SocketCompat.LocalSocket.address(path: endpoint.address) else {
            throw Failure.system("endpoint_address_invalid")
        }
        let fd = SocketCompat.LocalSocket.streamSocket()
        guard fd >= 0 else { throw Failure.system("socket_\(SocketCompat.lastError)") }
        guard SocketCompat.setNonBlocking(fd) else {
            let code = SocketCompat.lastError
            SocketCompat.closeSocket(fd)
            throw Failure.system("nonblocking_\(code)")
        }
        var endpointAddress = local
        if SocketCompat.LocalSocket.connectSocket(fd, localAddress: &endpointAddress) != 0 {
            let pending = SocketCompat.lastError
            let inProgress = SocketCompat.connectPending(pending)
            if !inProgress {
                SocketCompat.closeSocket(fd)
                switch pending {
                case SocketCompat.econnrefused: throw Failure.refused
                case SocketCompat.enetunreach, SocketCompat.ehostunreach: throw Failure.refused
                default: throw Failure.system("connect_\(pending)")
                }
            }
            switch SocketCompat.waitForConnect(fd, timeoutMs: timeoutMs) {
            case .ready:
                break
            case .timedOut:
                SocketCompat.closeSocket(fd)
                throw Failure.timedOut
            case .failed(let code):
                SocketCompat.closeSocket(fd)
                if code == SocketCompat.econnrefused { throw Failure.refused }
                throw Failure.system("connect_\(code)")
            }
        }
        guard SocketCompat.getSocketError(fd) == 0 else {
            SocketCompat.closeSocket(fd)
            throw Failure.refused
        }
        // 连上之后核对：对端用户是自己，对端路径就是拨号的端点（路径在连接途中被换掉时对不上）
        var mismatch: Failure?
        if let peer = SocketCompat.LocalSocket.peerUserID(fd), peer != uid { mismatch = .endpointUntrusted("peer_user_\(peer)") }
        if mismatch == nil, let peerPath = SocketCompat.LocalSocket.peerPath(fd), peerPath != endpoint.address {
            mismatch = .peerMismatch
        }
        if let mismatch {
            SocketCompat.closeSocket(fd)
            throw mismatch
        }
        return AIUnixDomainStream(fd: fd, peer: "\(endpoint.address) uid=\(uid)")
        #endif
    }
}

// MARK: 按行分帧

/// 一行一帧（NDJSON）。单行有字节上限，超限的行整条丢掉并报出来，不会把内存吃光。
public final class AILineFramer {
    public enum Outcome: Equatable {
        case line(Data)
        case timedOut
        case closed
        /// 超过上限的那一行已经丢弃，调用方应当断开
        case tooLarge(limit: Int)
        case failed
    }

    private let stream: AILocalStream
    public let maximumLineBytes: Int
    private var buffer: [UInt8] = []
    /// buffer 开头这么多个字节找过了，里面没有换行符。下一回只从这儿往后找（#279）。
    /// 缓冲一变它就跟着变：交出一行之后剩下的字节都在换行符后面、还没找过，回到 0；整块丢弃时也回到 0
    private var searched = 0
    #if DEBUG
    /// 每找完一段就调一次，参数是这一段找过的字节数。只给测试用：数扫描量、模拟慢机器上扫描要花的时间。
    var hookAfterSearchForTest: ((Int) -> Void)?
    #endif

    public init(stream: AILocalStream, maximumLineBytes: Int = 1 << 20) {
        self.stream = stream
        self.maximumLineBytes = max(1024, maximumLineBytes)
    }

    /// 读一行（不含换行符）。到时间没凑齐返回 .timedOut，已读到的字节留着。
    public func readLine(timeoutMs: Int) -> Outcome {
        let started = DispatchTime.now().uptimeNanoseconds
        let budget = max(1, timeoutMs)
        while true {
            if let index = searchForNewline() {
                // 换行符在上限之后：这一行已经超限。读到换行符要先比上限再返回，
                // 读块有 65_536 字节，超限的那一行常常是带着换行符一起进来的（#178）
                guard index <= maximumLineBytes else {
                    discardBuffer()
                    return .tooLarge(limit: maximumLineBytes)
                }
                let line = Data(buffer[0..<index])
                buffer.removeSubrange(0...index)
                searched = 0
                return .line(line)
            }
            // 还没见到换行符：缓冲已经超过上限才拒。正好等于上限的那一行是合法的（writeLine 也放行它），
            // 只是换行符还没到，再读一块（#180）
            guard buffer.count <= maximumLineBytes else {
                discardBuffer()
                return .tooLarge(limit: maximumLineBytes)
            }
            let spent = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
            guard budget - spent > 0 else { return .timedOut }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let capacity = chunk.count
            let got = stream.read(into: &chunk, count: capacity, timeoutMs: budget - spent)
            if got > 0 {
                buffer.append(contentsOf: chunk[0..<got])
            } else if got == 0 {
                return .closed
            } else if got == -2 {
                return .failed
            }
        }
    }

    /// 只在还没找过的那一段里找换行符，找到返回它在 buffer 里的下标。
    ///
    /// 找过的开头不会再找：审批等待期每 20 毫秒调一回 readLine，缓冲里压着接近上限的半行时，
    /// 从头重找会把这一回的时间花光，到不了读流那一步，新字节读不进来，超限和对端关闭都发现不了（#279）。
    /// 每个字节只找一次，单段不超过一个读块
    private func searchForNewline() -> Int? {
        if let index = buffer[searched...].firstIndex(of: 0x0A) {
            noteSearched(index + 1 - searched)
            return index
        }
        noteSearched(buffer.count - searched)
        searched = buffer.count
        return nil
    }

    /// 超限的行整块丢掉：缓冲清空，扫描位置跟着归零
    private func discardBuffer() {
        buffer.removeAll(keepingCapacity: false)
        searched = 0
    }

    /// 记一笔「这一段找过了」。只在调试构建里通知测试钩子。
    private func noteSearched(_ count: Int) {
        #if DEBUG
        if count > 0 { hookAfterSearchForTest?(count) }
        #endif
    }

    /// 写一行：末尾补换行。帧里不许带换行，也不许超过上限。
    public func writeLine(_ data: Data, timeoutMs: Int) -> Bool {
        guard !data.contains(0x0A), data.count <= maximumLineBytes else { return false }
        return stream.write(data + Data([0x0A]), timeoutMs: timeoutMs)
    }
}

// MARK: 令牌文件

/// 会话令牌落盘：宿主写、CLI 读。两边都只认「当前用户的 0600 普通文件」。
public enum AITokenFile {
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case directoryUntrusted(String)
        case existingFileUntrusted(String)
        case cannotWrite(String)
        case cannotRead(String)
        /// 不是普通文件、不是自己的、别人能读、长度不对
        case untrusted(String)

        public var description: String {
            switch self {
            case .directoryUntrusted(let detail): return "令牌目录不可信：\(detail)"
            case .existingFileUntrusted(let detail): return "已有的令牌文件不可信：\(detail)"
            case .cannotWrite(let detail): return "令牌写不进去：\(detail)"
            case .cannotRead(let detail): return "令牌读不出来：\(detail)"
            case .untrusted(let detail): return "令牌文件不可信：\(detail)"
            }
        }
    }

    /// 写令牌。已有文件必须是自己的普通文件，先删掉再新建，不往符号链接后面写。
    public static func write(_ token: [UInt8], toPath path: String) throws {
        guard !token.isEmpty, token.count <= 4096 else { throw Failure.untrusted("bad_token_length") }
        #if os(Windows)
        // 令牌放在用户自己的 %LOCALAPPDATA% 下；目录不在就建一个。访问权限不靠目录继承，见下面的 createPrivateFile
        let directory = (path as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: directory) {
            let created = (try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)) != nil
            guard created else { throw Failure.directoryUntrusted("missing") }
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: path) {
            // 已有的必须是普通文件；不管是什么都先删掉再新建，不往重解析点后面写
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw Failure.existingFileUntrusted("not_own_regular_file")
            }
            let removed = (try? FileManager.default.removeItem(atPath: path)) != nil
            guard removed else { throw Failure.cannotWrite("unlink_failed") }
        }
        #else
        // 目录检查与监听器共用一套规则；错误换成本类型自己的，调用方按 AITokenFile.Failure 捕获才接得住
        do {
            try AILocalListener.prepareDirectory((path as NSString).deletingLastPathComponent)
        } catch let failure as AILocalListener.Failure {
            if case .directoryUntrusted(let detail) = failure { throw Failure.directoryUntrusted(detail) }
            throw Failure.directoryUntrusted("\(failure)")
        }
        if let status = SocketCompat.LocalSocket.status(of: path) {
            guard status.kind == .regular, status.ownerID == SocketCompat.LocalSocket.currentUserID else {
                throw Failure.existingFileUntrusted(status.kind == .symbolicLink ? "symbolic_link" : "not_own_regular_file")
            }
            guard SocketCompat.LocalSocket.remove(path) else { throw Failure.cannotWrite("unlink_\(SocketCompat.lastError)") }
        }
        #endif
        #if os(Windows)
        // 建文件时就带上只许当前登录用户的 ACL，并且不继承目录；读的时候逐文件核对（见 readDefect）
        let failure = SocketCompat.LocalPipe.createPrivateFile(atPath: path, contents: Data(token))
        guard failure == 0 else { throw Failure.cannotWrite("create_file_\(failure)") }
        #else
        let written = FileManager.default.createFile(atPath: path, contents: Data(token),
                                                     attributes: [.posixPermissions: 0o600])
        guard written else { throw Failure.cannotWrite("create_failed") }
        #endif
        if let defect = readDefect(atPath: path, expectedBytes: token.count) {
            #if os(Windows)
            try? FileManager.default.removeItem(atPath: path)
            #else
            _ = SocketCompat.LocalSocket.remove(path)
            #endif
            throw Failure.untrusted(defect)
        }
    }

    /// 读令牌，顺便核对它没被别人碰过。
    public static func read(atPath path: String, expectedBytes: Int) throws -> [UInt8] {
        if let defect = readDefect(atPath: path, expectedBytes: expectedBytes) { throw Failure.untrusted(defect) }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count == expectedBytes else {
            throw Failure.cannotRead("read_failed")
        }
        return [UInt8](data)
    }

    #if os(Windows)
    /// 令牌文件得是普通文件，长度也得对，ACL 还得是建它时写上去的那一把：只许当前登录用户、不继承目录。
    /// 别的样子的文件（包括只靠目录继承权限的）都不认。原因标识与 POSIX 分支一致，调用方按同一个字符串判断。
    private static func readDefect(atPath path: String, expectedBytes: Int) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return "missing" }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return "not_a_regular_file" }
        guard let size = (attributes[.size] as? NSNumber)?.int64Value else { return "missing" }
        guard size == Int64(expectedBytes) else { return "bad_length" }
        // 读不出来（打不开文件）也按不合格算：读不到 ACL 就不能说它可信
        guard let sid = SocketCompat.LocalPipe.currentUserSID(),
              let audit = SocketCompat.LocalPipe.auditDacl(ofFileAt: path),
              audit.isProtected, audit.grants(only: sid) else { return "acl_not_private" }
        return nil
    }
    #else
    /// 令牌文件必须是当前用户的 0600 普通文件，长度也得对。
    private static func readDefect(atPath path: String, expectedBytes: Int) -> String? {
        guard let status = SocketCompat.LocalSocket.status(of: path) else { return "missing" }
        guard status.kind == .regular else { return status.kind == .symbolicLink ? "symbolic_link" : "not_a_regular_file" }
        guard status.ownerID == SocketCompat.LocalSocket.currentUserID else { return "owned_by_another_user" }
        guard status.permissionBits & 0o077 == 0 else { return "readable_by_others" }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value,
              size == Int64(expectedBytes) else {
            return "bad_length"
        }
        return nil
    }
    #endif
}
